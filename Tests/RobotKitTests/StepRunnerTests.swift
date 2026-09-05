import Foundation
import Testing
@testable import RobotKit

/// An environment whose state can be changed mid-test, so verification has something real to see.
///
/// The point of the step runner is that it looks at the world *after* acting. A fake that always
/// returns the same state could only ever test half of it.
actor MutableEnvironment: RobotEnvironment {
    nonisolated let finder = SemanticElementFinder()
    nonisolated let logger = RobotLogger.disabled
    nonisolated let control = RobotControl()

    private var state: ComputerState
    private var generation: UInt64 = 0
    private(set) var refreshCount = 0
    /// Applied on the nth refresh, to model an application that catches up a moment later.
    private var pendingMutation: (afterRefreshes: Int, change: @Sendable (inout ComputerState) -> Void)?

    init(state: ComputerState = Fixtures.onboardingState()) {
        self.state = state
    }

    func mutate(_ change: @Sendable (inout ComputerState) -> Void) {
        change(&state)
    }

    func mutate(afterRefreshes count: Int, _ change: @escaping @Sendable (inout ComputerState) -> Void) {
        pendingMutation = (count, change)
    }

    func snapshot() async -> ComputerState { state }
    func currentGeneration() async -> UInt64 { generation }
    func changes(since generation: UInt64) async -> [StateEvent] { [] }
    func apply(_ update: StateUpdate) async -> [StateChange] { generation &+= 1; return [] }

    func refreshState(_ scope: ObserveScope) async throws -> ComputerState {
        refreshCount += 1
        if let pending, refreshCount >= pending.afterRefreshes {
            pending.change(&state)
            pendingMutation = nil
        }
        return state
    }

    private var pending: (afterRefreshes: Int, change: @Sendable (inout ComputerState) -> Void)? {
        pendingMutation
    }
}

/// An executor that fails a fixed number of times and then works.
struct FlakyExecutor: ActionExecutor {
    let identifier: String
    let tier: ExecutionTier
    let error: RobotError
    let failuresBeforeSuccess: Int
    let counter: Counter

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int {
            lock.lock(); defer { lock.unlock() }
            value += 1
            return value
        }
        var count: Int {
            lock.lock(); defer { lock.unlock() }
            return value
        }
    }

    func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        ExecutorBid(confidence: 1.0, detail: "\(identifier) will try", resolvedTarget: "target")
    }

    func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        if counter.next() <= failuresBeforeSuccess { throw error }
        return ActionOutcome(detail: "\(identifier) did it")
    }
}

@Suite struct FailureClassificationTests {

    @Test("errors are classified by what recovery should do about them")
    func classification() {
        #expect(FailureKind(.elementNotFound(query: "Continue", searched: 40)) == .targetNotFound)
        #expect(FailureKind(.ambiguousMatch(query: "Save", candidates: ["a", "b"])) == .targetAmbiguous)
        #expect(FailureKind(.approvalDenied(intent: "x", risk: .high, reason: "no")) == .approvalDenied)
        #expect(FailureKind(.permissionDenied(.accessibility, detail: "")) == .permissionDenied)
        #expect(FailureKind(.refusedBySafetyPolicy(intent: "x", rule: "r", detail: "")) == .refusedBySafety)
        #expect(FailureKind(.rateLimited(intent: "x", limit: 5, window: "1m")) == .throttled)
        #expect(FailureKind(.timeout(waitingFor: "window", seconds: 3)) == .timedOut)
        #expect(FailureKind(.noExecutorAvailable(intent: "x")) == .executionUnavailable)
    }

    /// The distinction the whole recovery design rests on.
    @Test("a refusal is never transient and never retried")
    func refusalsAreNotFailures() {
        for kind in [FailureKind.approvalDenied, .refusedBySafety, .permissionDenied, .cancelled] {
            #expect(kind.isRefusal)
            #expect(!kind.isTransient)
            #expect(!kind.warrantsEscalation)

            let decision = RecoveryPolicy().decide(kind: kind, attemptsSoFar: 1, lastExecutor: "ax")
            guard case .giveUp = decision else {
                Issue.record("\(kind) produced \(decision) instead of giving up")
                continue
            }
        }
    }

    @Test("a transient failure is retried with growing backoff")
    func transientRetries() {
        let policy = RecoveryPolicy(maximumAttempts: 3, initialBackoffSeconds: 0.4)
        guard case .retry(let first) = policy.decide(kind: .targetNotFound, attemptsSoFar: 1, lastExecutor: "ax"),
              case .retry(let second) = policy.decide(kind: .targetNotFound, attemptsSoFar: 2, lastExecutor: "ax") else {
            Issue.record("expected retries")
            return
        }
        #expect(first == 0.4)
        #expect(second == 0.8)

        // And it stops.
        let exhausted = policy.decide(kind: .targetNotFound, attemptsSoFar: 3, lastExecutor: "ax")
        guard case .escalate = exhausted else {
            Issue.record("expected escalation after the attempt budget, got \(exhausted)")
            return
        }
    }

    @Test("a failure at one executor is retried without that executor")
    func alternativeExecutor() {
        let decision = RecoveryPolicy().decide(
            kind: .actionFailed, attemptsSoFar: 1, lastExecutor: "menu"
        )
        guard case .retryWithoutExecutor(let excluded, _) = decision else {
            Issue.record("expected an executor to be excluded, got \(decision)")
            return
        }
        #expect(excluded == "menu")
    }

    /// Once an executor has been excluded, excluding it again would loop.
    @Test("the same executor is not excluded twice")
    func doesNotExcludeTwice() {
        let decision = RecoveryPolicy().decide(
            kind: .actionFailed, attemptsSoFar: 2, lastExecutor: "menu", triedExecutors: ["menu"]
        )
        guard case .escalate = decision else {
            Issue.record("expected escalation, got \(decision)")
            return
        }
    }

    @Test("escalation is refused when the policy forbids it")
    func escalationCanBeDisabled() {
        let policy = RecoveryPolicy(maximumAttempts: 1, allowsEscalation: false)
        guard case .giveUp = policy.decide(kind: .targetNotFound, attemptsSoFar: 1, lastExecutor: nil) else {
            Issue.record("expected to give up")
            return
        }
    }
}

@Suite struct StepRunnerTests {

    private func engine(
        _ executors: [any ActionExecutor], environment: MutableEnvironment
    ) async -> ActionEngine {
        let engine = ActionEngine(environment: environment, approvalPolicy: UnrestrictedApprovalPolicy(justification: "test"))
        for executor in executors { await engine.register(executor) }
        return engine
    }

    @Test("a step with nothing to verify is reported as unverified, not as verified")
    func honestAboutTheUnverifiable() async {
        let environment = MutableEnvironment()
        let engine = await engine(
            [ScriptedExecutor(identifier: "ax", tier: .accessibilityAction, record: .init())],
            environment: environment
        )
        let runner = StepRunner(engine: engine, runtime: environment)

        let outcome = await runner.run(.press(ElementQuery(text: "Continue")))
        #expect(outcome.succeeded)
        #expect(outcome.record.verification == .notChecked)
        #expect(outcome.record.attempts.count == 1)
    }

    @Test("an expectation that holds is verified")
    func verifies() async {
        let environment = MutableEnvironment()
        let engine = await engine(
            [ScriptedExecutor(identifier: "ax", tier: .accessibilityAction, record: .init())],
            environment: environment
        )
        let runner = StepRunner(engine: engine, runtime: environment)

        let outcome = await runner.run(
            .press(ElementQuery(text: "Continue")),
            expectation: StepExpectation(
                condition: .elementExists(ElementQuery(text: "Go Back")), timeoutSeconds: 1
            )
        )
        #expect(outcome.succeeded)
        #expect(outcome.record.verification == .verified)
    }

    /// The case the whole phase exists for: the executor says it worked, and it did not.
    @Test("an action that reports success but changes nothing fails verification")
    func catchesTheLie() async {
        let environment = MutableEnvironment()
        let engine = await engine(
            [ScriptedExecutor(identifier: "ax", tier: .accessibilityAction, record: .init())],
            environment: environment
        )
        let runner = StepRunner(
            engine: engine, runtime: environment,
            policy: RecoveryPolicy(maximumAttempts: 2, initialBackoffSeconds: 0)
        )

        let outcome = await runner.run(
            .press(ElementQuery(text: "Continue")),
            expectation: StepExpectation(
                condition: .windowExists(titleContains: "Thanks for signing up"), timeoutSeconds: 0.2
            )
        )
        #expect(!outcome.succeeded)
        #expect(outcome.record.verification == .failed)
        #expect(outcome.record.failure == .verificationFailed)
        #expect(outcome.record.observed.contains("not"))
        // Reported as an action that succeeded, which is exactly why verification is separate.
        #expect(outcome.results.first?.success == true)
    }

    @Test("a transient failure is retried and can succeed on the second attempt")
    func retriesAndRecovers() async {
        let environment = MutableEnvironment()
        let counter = FlakyExecutor.Counter()
        let engine = await engine([FlakyExecutor(
            identifier: "ax", tier: .accessibilityAction,
            error: .elementNotFound(query: "Continue", searched: 12),
            failuresBeforeSuccess: 1, counter: counter
        )], environment: environment)
        let runner = StepRunner(
            engine: engine, runtime: environment,
            policy: RecoveryPolicy(maximumAttempts: 3, initialBackoffSeconds: 0)
        )

        let outcome = await runner.run(.press(ElementQuery(text: "Continue")))
        #expect(outcome.succeeded)
        #expect(outcome.record.attempts.count == 2)
        #expect(outcome.record.attempts.first?.failure == .targetNotFound)
        #expect(counter.count == 2)
        // It looked again before trying again.
        #expect(await environment.refreshCount >= 1)
    }

    @Test("retries are bounded and end in escalation")
    func boundedRetries() async {
        let environment = MutableEnvironment()
        let counter = FlakyExecutor.Counter()
        let engine = await engine([FlakyExecutor(
            identifier: "ax", tier: .accessibilityAction,
            error: .elementNotFound(query: "Nothing", searched: 12),
            failuresBeforeSuccess: .max, counter: counter
        )], environment: environment)
        let runner = StepRunner(
            engine: engine, runtime: environment,
            policy: RecoveryPolicy(maximumAttempts: 3, initialBackoffSeconds: 0)
        )

        let outcome = await runner.run(.press(ElementQuery(text: "Nothing")))
        #expect(!outcome.succeeded)
        #expect(counter.count == 3)
        #expect(outcome.record.attempts.count == 3)
        #expect(outcome.escalationReason != nil)
    }

    /// A person's "no" is not a transient failure, and one attempt is all it gets.
    @Test("a denied approval is not retried")
    func doesNotRetryARefusal() async {
        let environment = MutableEnvironment()
        let counter = FlakyExecutor.Counter()
        let engine = ActionEngine(
            environment: environment,
            approvalPolicy: DelegatedApprovalPolicy { _ in .denied(reason: "the person said no") }
        )
        await engine.register(FlakyExecutor(
            identifier: "ax", tier: .accessibilityAction,
            error: .internalError("unused"), failuresBeforeSuccess: 0, counter: counter
        ))
        let runner = StepRunner(
            engine: engine, runtime: environment,
            policy: RecoveryPolicy(maximumAttempts: 3, initialBackoffSeconds: 0)
        )

        let outcome = await runner.run(.quitApplication(.name("Onboarding"), force: false))
        #expect(!outcome.succeeded)
        #expect(outcome.record.failure == .approvalDenied)
        #expect(outcome.record.attempts.count == 1)
        #expect(outcome.escalationReason == nil)
        #expect(counter.count == 0)
    }

    @Test("a step that verifies only after the application catches up still verifies")
    func waitsForTheWorld() async {
        let environment = MutableEnvironment()
        await environment.mutate(afterRefreshes: 2) { state in
            let windowID = WindowID(application: ApplicationID(rawValue: "com.example.onboarding"), discriminator: "n9")
            state.windows[windowID] = WindowNode(
                id: windowID,
                applicationID: ApplicationID(rawValue: "com.example.onboarding"),
                title: "Thanks for signing up",
                frame: RobotRect(x: 0, y: 0, width: 100, height: 100)
            )
        }
        let engine = await engine(
            [ScriptedExecutor(identifier: "ax", tier: .accessibilityAction, record: .init())],
            environment: environment
        )
        let runner = StepRunner(engine: engine, runtime: environment)

        let outcome = await runner.run(
            .press(ElementQuery(text: "Continue")),
            expectation: StepExpectation(
                condition: .windowExists(titleContains: "Thanks"), timeoutSeconds: 2
            )
        )
        #expect(outcome.succeeded)
        #expect(outcome.record.verification == .verified)
    }
}

@Suite struct StepExpectationTests {

    @Test("expectations are inferred only where they are sound")
    func inference() {
        #expect(StepExpectation.infer(for: .launchApplication(.name("Notes"))).checksAnything)
        #expect(StepExpectation.infer(for: .focusApplication(.name("Notes"))).checksAnything)
        #expect(StepExpectation.infer(for: .quitApplication(.name("Notes"), force: false)).checksAnything)
        #expect(StepExpectation.infer(for: .setText(ElementQuery(text: "Name"), text: "Ada")).checksAnything)

        // A press has no general consequence, and inventing one would manufacture both false
        // failures and false confidence.
        #expect(!StepExpectation.infer(for: .press(ElementQuery(text: "Continue"))).checksAnything)
        #expect(!StepExpectation.infer(for: .pressKey(KeyStroke(key: "return"))).checksAnything)
        #expect(!StepExpectation.infer(for: .typeText("hello")).checksAnything)
        #expect(!StepExpectation.infer(for: .runCommand(ShellCommand(executable: "/bin/ls"))).checksAnything)
    }

    /// Long text is not read back: a field may truncate, wrap or reformat it.
    @Test("typing is only verified for text short enough to read back")
    func longTextIsNotVerified() {
        let long = String(repeating: "x", count: 500)
        #expect(!StepExpectation.infer(for: .setText(ElementQuery(text: "Notes"), text: long)).checksAnything)
        #expect(!StepExpectation.infer(for: .setText(ElementQuery(text: "Notes"), text: "")).checksAnything)
    }

    @Test("the record survives the wire")
    func recordWireForm() throws {
        let record = StepRecord(
            index: 2,
            intent: "press \"Continue\"",
            expected: "window exists: Thanks",
            observed: "not window exists: Thanks",
            verification: .failed,
            attempts: [StepAttempt(
                executorID: "ax", tier: .accessibilityAction, succeeded: true,
                failure: .verificationFailed, recovery: .retry(afterSeconds: 0.4),
                durationSeconds: 0.2
            )],
            succeeded: false,
            failure: .verificationFailed,
            durationSeconds: 1.4
        )
        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(StepRecord.self, from: data)
        #expect(decoded == record)
        #expect(decoded.describedText.contains("expected window exists: Thanks"))
    }
}
