import Foundation
import Testing
@testable import RobotKit

/// An in-memory environment. No permissions, no system calls, no real applications — which is
/// the whole reason the executor protocol takes an environment rather than reaching for one.
actor FakeEnvironment: RobotEnvironment {
    nonisolated let finder = SemanticElementFinder()
    nonisolated let logger = RobotLogger.disabled
    nonisolated let control: RobotControl

    private var state: ComputerState
    private var generation: UInt64 = 0
    private(set) var refreshCount = 0

    init(state: ComputerState = Fixtures.onboardingState(), control: RobotControl = RobotControl()) {
        self.state = state
        self.control = control
    }

    func snapshot() async -> ComputerState { state }
    func currentGeneration() async -> UInt64 { generation }
    func changes(since generation: UInt64) async -> [StateEvent] { [] }

    func apply(_ update: StateUpdate) async -> [StateChange] {
        generation &+= 1
        return []
    }

    func refreshState(_ scope: ObserveScope) async throws -> ComputerState {
        refreshCount += 1
        return state
    }
}

/// An executor that records what it was asked to do and answers however the test needs.
struct ScriptedExecutor: ActionExecutor {
    let identifier: String
    let tier: ExecutionTier
    let bidConfidence: Double
    let failure: RobotError?
    let riskAdjustment: RiskLevel?
    let record: Recorder

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var executed: [String] = []

        func note(_ id: String) {
            lock.lock(); defer { lock.unlock() }
            executed.append(id)
        }

        var calls: [String] {
            lock.lock(); defer { lock.unlock() }
            return executed
        }
    }

    init(
        identifier: String,
        tier: ExecutionTier,
        bidConfidence: Double = 1.0,
        failure: RobotError? = nil,
        riskAdjustment: RiskLevel? = nil,
        record: Recorder
    ) {
        self.identifier = identifier
        self.tier = tier
        self.bidConfidence = bidConfidence
        self.failure = failure
        self.riskAdjustment = riskAdjustment
        self.record = record
    }

    func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        guard bidConfidence > 0 else { return nil }
        return ExecutorBid(
            confidence: bidConfidence,
            detail: "\(identifier) plan",
            resolvedTarget: "target",
            riskAdjustment: riskAdjustment
        )
    }

    func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        record.note(identifier)
        if let failure { throw failure }
        return ActionOutcome(detail: "\(identifier) did it")
    }
}

@Suite("Action engine resolution")
struct ActionEngineTests {
    let intent = RobotIntent.press(ElementQuery(text: "Continue"))

    private func makeEngine(
        environment: FakeEnvironment,
        policy: any ApprovalPolicy = UnrestrictedApprovalPolicy(justification: "test")
    ) -> ActionEngine {
        ActionEngine(environment: environment, approvalPolicy: policy)
    }

    @Test("The most structured tier wins even when a lower tier is more confident")
    func tierBeatsConfidence() async {
        // This is the spec's central rule. A raw-input executor that is certain it can click
        // must still lose to an accessibility executor that is merely plausible.
        let recorder = ScriptedExecutor.Recorder()
        let environment = FakeEnvironment()
        let engine = makeEngine(environment: environment)

        await engine.register(ScriptedExecutor(identifier: "raw", tier: .rawInput, bidConfidence: 1.0, record: recorder))
        await engine.register(ScriptedExecutor(identifier: "ax", tier: .accessibilityAction, bidConfidence: 0.6, record: recorder))
        await engine.register(ScriptedExecutor(identifier: "adapter", tier: .applicationAdapter, bidConfidence: 0.5, record: recorder))

        let result = await engine.perform(intent)

        #expect(result.success)
        #expect(recorder.calls == ["adapter"])
        #expect(result.executionMethod?.tier == .applicationAdapter)
    }

    @Test("Confidence orders executors within one tier")
    func confidenceOrdersWithinTier() async {
        let recorder = ScriptedExecutor.Recorder()
        let engine = makeEngine(environment: FakeEnvironment())

        await engine.register(ScriptedExecutor(identifier: "weak", tier: .accessibilityAction, bidConfidence: 0.3, record: recorder))
        await engine.register(ScriptedExecutor(identifier: "strong", tier: .accessibilityAction, bidConfidence: 0.9, record: recorder))

        _ = await engine.perform(intent)
        #expect(recorder.calls == ["strong"])
    }

    @Test("A recoverable failure falls through to the next tier, and the attempt is recorded")
    func fallsBackAndRecordsWhy() async {
        let recorder = ScriptedExecutor.Recorder()
        let engine = makeEngine(environment: FakeEnvironment())

        await engine.register(ScriptedExecutor(
            identifier: "ax", tier: .accessibilityAction,
            failure: .elementNotActionable(element: "button", requested: "press"),
            record: recorder
        ))
        await engine.register(ScriptedExecutor(identifier: "raw", tier: .rawInput, record: recorder))

        let result = await engine.perform(intent)

        #expect(result.success)
        #expect(recorder.calls == ["ax", "raw"])
        #expect(result.attempts.count == 2)
        // "Why did fallback occur" has to be answerable from the result alone.
        #expect(result.attempts.first?.succeeded == false)
        #expect(result.attempts.first?.error != nil)
    }

    @Test("An unrecoverable failure stops rather than trying cruder approaches")
    func unrecoverableFailureDoesNotFallBack() async {
        // Ambiguity means we could not tell which element was meant. Clicking coordinates
        // instead would be picking one at random.
        let recorder = ScriptedExecutor.Recorder()
        let engine = makeEngine(environment: FakeEnvironment())

        await engine.register(ScriptedExecutor(
            identifier: "ax", tier: .accessibilityAction,
            failure: .ambiguousMatch(query: "Continue", candidates: ["a", "b"]),
            record: recorder
        ))
        await engine.register(ScriptedExecutor(identifier: "raw", tier: .rawInput, record: recorder))

        let result = await engine.perform(intent)

        #expect(!result.success)
        #expect(recorder.calls == ["ax"])
    }

    @Test("A permission failure stops immediately")
    func permissionFailureStops() async {
        let recorder = ScriptedExecutor.Recorder()
        let engine = makeEngine(environment: FakeEnvironment())

        await engine.register(ScriptedExecutor(
            identifier: "ax", tier: .accessibilityAction,
            failure: .permissionDenied(.accessibility, detail: "not granted"),
            record: recorder
        ))
        await engine.register(ScriptedExecutor(identifier: "raw", tier: .rawInput, record: recorder))

        let result = await engine.perform(intent)
        #expect(!result.success)
        #expect(recorder.calls == ["ax"])
    }

    @Test("With no bids the engine reports that plainly")
    func noExecutorAvailable() async {
        let engine = makeEngine(environment: FakeEnvironment())
        let result = await engine.perform(intent)
        #expect(!result.success)
        if case .noExecutorAvailable = result.error {} else {
            Issue.record("expected noExecutorAvailable, got \(String(describing: result.error))")
        }
    }

    @Test("The execution floor blocks pixel-derived tiers when it is raised")
    func executionFloorBlocksLowTiers() async {
        // An operator running unattended can insist the robot never resorts to clicking
        // coordinates: it should report a failure instead.
        let recorder = ScriptedExecutor.Recorder()
        let engine = makeEngine(environment: FakeEnvironment())
        await engine.setDeepestPermittedTier(.accessibilityAction)
        await engine.register(ScriptedExecutor(identifier: "raw", tier: .rawInput, record: recorder))

        let result = await engine.perform(intent)
        #expect(!result.success)
        #expect(recorder.calls.isEmpty)
    }

    @Test("A denied approval blocks the action and does not try a lower tier")
    func deniedApprovalIsFinal() async {
        // Falling back after a denial would be routing around the human who just said no.
        let recorder = ScriptedExecutor.Recorder()
        let engine = makeEngine(
            environment: FakeEnvironment(),
            policy: ThresholdApprovalPolicy(maximumAutoApproved: .low)
        )
        await engine.register(ScriptedExecutor(identifier: "ax", tier: .accessibilityAction, record: recorder))
        await engine.register(ScriptedExecutor(identifier: "raw", tier: .rawInput, record: recorder))

        let result = await engine.perform(.setText(ElementQuery(text: "name"), text: "value"))

        #expect(!result.success)
        #expect(recorder.calls.isEmpty)
        if case .approvalDenied = result.error {} else {
            Issue.record("expected approvalDenied, got \(String(describing: result.error))")
        }
    }

    @Test("An executor may raise an intent's risk but never lower it")
    func executorMayOnlyRaiseRisk() async {
        let recorder = ScriptedExecutor.Recorder()
        let engine = makeEngine(
            environment: FakeEnvironment(),
            policy: ThresholdApprovalPolicy(maximumAutoApproved: .medium)
        )
        // `.press` is MEDIUM; this executor knows the specific target is dangerous.
        await engine.register(ScriptedExecutor(
            identifier: "ax", tier: .accessibilityAction, riskAdjustment: .high, record: recorder
        ))

        let result = await engine.perform(intent)
        #expect(!result.success)
        #expect(result.riskLevel == .high)
        #expect(recorder.calls.isEmpty)
    }

    @Test("A pixel-derived success is reported with reduced confidence")
    func pixelDerivedConfidenceIsDiscounted() async {
        // "I clicked where I believe the button is" is a weaker claim than "I pressed it".
        let recorder = ScriptedExecutor.Recorder()
        let engine = makeEngine(environment: FakeEnvironment())
        await engine.register(ScriptedExecutor(identifier: "raw", tier: .rawInput, record: recorder))

        let result = await engine.perform(intent)
        #expect(result.success)
        #expect(result.confidence < 1.0)
    }

    @Test("A stopped robot refuses to act")
    func emergencyStopBlocksEverything() async {
        let recorder = ScriptedExecutor.Recorder()
        let control = RobotControl()
        let environment = FakeEnvironment(control: control)
        let engine = makeEngine(environment: environment)
        await engine.register(ScriptedExecutor(identifier: "ax", tier: .accessibilityAction, record: recorder))

        await control.stop(reason: "test")
        let result = await engine.perform(intent)

        #expect(!result.success)
        #expect(recorder.calls.isEmpty)
        if case .cancelled = result.error {} else {
            Issue.record("expected cancelled, got \(String(describing: result.error))")
        }
    }

    @Test("Resuming after a pause lets work proceed")
    func pauseThenResume() async {
        let recorder = ScriptedExecutor.Recorder()
        let control = RobotControl()
        let engine = makeEngine(environment: FakeEnvironment(control: control))
        await engine.register(ScriptedExecutor(identifier: "ax", tier: .accessibilityAction, record: recorder))

        await control.pause()
        let pending = Task { await engine.perform(intent) }

        // The task must be parked, not failed.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(recorder.calls.isEmpty)

        await control.resume()
        let result = await pending.value
        #expect(result.success)
    }
}

@Suite("Risk classification")
struct RiskTests {

    @Test("Reading and focusing are low risk; typing and pressing are not")
    func intentRiskLevels() {
        #expect(RobotIntent.observe(.frontmostWindow).riskLevel == .low)
        #expect(RobotIntent.focusApplication(.name("Safari")).riskLevel == .low)
        #expect(RobotIntent.press(ElementQuery(text: "OK")).riskLevel == .medium)
        #expect(RobotIntent.typeText("hello").riskLevel == .medium)
        #expect(RobotIntent.quitApplication(.name("Safari"), force: true).riskLevel == .high)
    }

    @Test("Obviously destructive commands are classified as such")
    func shellCommandRisk() {
        #expect(ShellCommand.shell("ls").inferredRisk == .low)
        #expect(ShellCommand.shell("git status").inferredRisk == .low)
        #expect(ShellCommand.shell("npm run build").inferredRisk == .medium)
        #expect(ShellCommand.shell("rm -rf build").inferredRisk == .high)
        #expect(ShellCommand.shell("sudo something").inferredRisk == .high)
        #expect(ShellCommand.shell("rm -rf /").inferredRisk == .critical)
    }

    @Test("Critical actions are never auto-approved, whatever the threshold says")
    func criticalIsNeverAutomatic() async {
        // A configuration mistake must not be able to authorize a credential change.
        let policy = ThresholdApprovalPolicy(maximumAutoApproved: .critical)
        let decision = await policy.decide(ApprovalRequest(
            intent: .runCommand(.shell("rm -rf /")),
            risk: .critical
        ))
        #expect(decision != .approved)
    }

    @Test("Text that looks like a secret is not written into logs")
    func sensitiveTextIsRedacted() {
        let intent = RobotIntent.typeText("Hunter2Password9")
        #expect(!intent.describedText.contains("Hunter2Password9"))
        #expect(intent.describedText.contains("redacted"))

        // Ordinary text is still legible — redacting everything would make the log useless.
        #expect(RobotIntent.typeText("hello there").describedText.contains("hello there"))
    }
}

// MARK: - Revalidation before execution

/// An executor whose resolved target is whatever the box says at the moment it is asked.
///
/// Real executors resolve against live state, so their answer changes when the screen does.
/// This reproduces that without an accessibility API.
struct ShiftingExecutor: ActionExecutor {
    let identifier = "shifting"
    let tier: ExecutionTier = .accessibilityAction
    let target: TargetBox
    let record: ScriptedExecutor.Recorder

    final class TargetBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        private var risk: RiskLevel?

        init(_ value: String?, risk: RiskLevel? = nil) {
            self.value = value
            self.risk = risk
        }

        var current: (target: String?, risk: RiskLevel?) {
            lock.lock(); defer { lock.unlock() }
            return (value, risk)
        }

        func set(_ newValue: String?, risk newRisk: RiskLevel? = nil) {
            lock.lock(); defer { lock.unlock() }
            value = newValue
            risk = newRisk
        }
    }

    func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        let (value, risk) = target.current
        guard let value else { return nil }
        return ExecutorBid(confidence: 0.9, detail: "press \(value)", resolvedTarget: value, riskAdjustment: risk)
    }

    func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        record.note(identifier)
        return ActionOutcome(detail: "pressed \(target.current.target ?? "?")")
    }
}

/// An approval policy that lets the world move while the human is thinking.
struct MovingWorldApprovalPolicy: ApprovalPolicy {
    let identifier = "moving-world"
    let onDecide: @Sendable () async -> Void
    var decision: ApprovalDecision = .approved
    let seen: SeenBox

    final class SeenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [ApprovalRequest] = []
        func note(_ request: ApprovalRequest) {
            lock.lock(); defer { lock.unlock() }
            requests.append(request)
        }
        var all: [ApprovalRequest] {
            lock.lock(); defer { lock.unlock() }
            return requests
        }
    }

    func decide(_ request: ApprovalRequest) async -> ApprovalDecision {
        seen.note(request)
        await onDecide()
        return decision
    }
}

@Suite("Revalidation between approval and execution")
struct RevalidationTests {
    let intent = RobotIntent.press(ElementQuery(text: "Cancel"))

    @Test("A target that changed while approval was pending is refused, not pressed")
    func changedTargetIsRefused() async {
        // The TOCTOU case that matters: a human approves pressing "Cancel", a sheet slides in,
        // and the element under that description is now "Delete". Executing here would be the
        // robot doing something nobody agreed to.
        let recorder = ScriptedExecutor.Recorder()
        let environment = FakeEnvironment()
        let box = ShiftingExecutor.TargetBox("Cancel")
        let policy = MovingWorldApprovalPolicy(
            onDecide: { box.set("Delete"); _ = await environment.apply(.focus(window: nil, element: nil)) },
            seen: .init()
        )
        let engine = ActionEngine(environment: environment, approvalPolicy: policy)
        await engine.register(ShiftingExecutor(target: box, record: recorder))

        let result = await engine.perform(intent)

        #expect(!result.success)
        #expect(recorder.calls.isEmpty)
        guard case .targetChanged(_, let approved, let now)? = result.error else {
            Issue.record("expected targetChanged, got \(String(describing: result.error))")
            return
        }
        #expect(approved == "Cancel")
        #expect(now == "Delete")
    }

    @Test("A target that vanished while approval was pending is refused, not retried lower")
    func vanishedTargetIsRefused() async {
        let recorder = ScriptedExecutor.Recorder()
        let environment = FakeEnvironment()
        let box = ShiftingExecutor.TargetBox("Cancel")
        let policy = MovingWorldApprovalPolicy(
            onDecide: { box.set(nil); _ = await environment.apply(.focus(window: nil, element: nil)) },
            seen: .init()
        )
        let engine = ActionEngine(environment: environment, approvalPolicy: policy)
        await engine.register(ShiftingExecutor(target: box, record: recorder))
        // A lower tier that would happily press something must not be reached: it would be
        // acting on the same moved screen with a cruder instrument.
        await engine.register(ScriptedExecutor(identifier: "raw", tier: .rawInput, record: recorder))

        let result = await engine.perform(intent)

        #expect(!result.success)
        #expect(recorder.calls.isEmpty)
        if case .targetChanged? = result.error {} else {
            Issue.record("expected targetChanged, got \(String(describing: result.error))")
        }
    }

    @Test("A target that held is executed with no extra approval")
    func unchangedTargetProceeds() async {
        let recorder = ScriptedExecutor.Recorder()
        let environment = FakeEnvironment()
        let box = ShiftingExecutor.TargetBox("Cancel")
        let policy = MovingWorldApprovalPolicy(
            // The screen moved — a window resized, a value changed — but not this target.
            onDecide: { _ = await environment.apply(.focus(window: nil, element: nil)) },
            seen: .init()
        )
        let engine = ActionEngine(environment: environment, approvalPolicy: policy)
        await engine.register(ShiftingExecutor(target: box, record: recorder))

        let result = await engine.perform(intent)

        #expect(result.success)
        #expect(recorder.calls == ["shifting"])
        #expect(policy.seen.all.count == 1)
    }

    @Test("Risk that rose during approval is re-approved before anything runs")
    func risenRiskIsReapproved() async {
        // The element is the same, but the executor now knows it is a critical one. The first
        // approval was for a medium action; running it now would be spending a yes on a
        // question that was never asked.
        let recorder = ScriptedExecutor.Recorder()
        let environment = FakeEnvironment()
        let box = ShiftingExecutor.TargetBox("Cancel", risk: .medium)
        let policy = MovingWorldApprovalPolicy(
            onDecide: { box.set("Cancel", risk: .high); _ = await environment.apply(.focus(window: nil, element: nil)) },
            seen: .init()
        )
        let engine = ActionEngine(environment: environment, approvalPolicy: policy)
        await engine.register(ShiftingExecutor(target: box, record: recorder))

        let result = await engine.perform(intent)

        #expect(result.success)
        let risks = policy.seen.all.map(\.risk)
        #expect(risks == [.medium, .high])
        #expect(result.riskLevel == .high)
    }

    @Test("Observing is never revalidated — there is no target to move")
    func observationSkipsRevalidation() async {
        let recorder = ScriptedExecutor.Recorder()
        let environment = FakeEnvironment()
        let box = ShiftingExecutor.TargetBox("anything")
        let policy = MovingWorldApprovalPolicy(
            onDecide: { box.set("something else"); _ = await environment.apply(.focus(window: nil, element: nil)) },
            seen: .init()
        )
        let engine = ActionEngine(environment: environment, approvalPolicy: policy)
        await engine.register(ShiftingExecutor(target: box, record: recorder))

        let result = await engine.perform(.observe(.frontmostWindow))

        #expect(result.success)
        #expect(recorder.calls == ["shifting"])
    }
}

// MARK: - Order of the gates

/// A safety policy that records what it was asked and refuses on command.
struct ScriptedSafetyPolicy: SafetyPolicy {
    let refusal: RobotError?
    let seen: Box

    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var evaluated: [String] = []
        private var recorded: [(String, Bool)] = []

        func note(_ intent: String) {
            lock.lock(); defer { lock.unlock() }
            evaluated.append(intent)
        }
        func noteOutcome(_ intent: String, _ succeeded: Bool) {
            lock.lock(); defer { lock.unlock() }
            recorded.append((intent, succeeded))
        }
        var evaluations: [String] {
            lock.lock(); defer { lock.unlock() }
            return evaluated
        }
        var outcomes: [(String, Bool)] {
            lock.lock(); defer { lock.unlock() }
            return recorded
        }
    }

    func evaluate(intent: RobotIntent, risk: RiskLevel, tier: ExecutionTier, resolvedTarget: String?, attempt: Int) async -> SafetyVerdict {
        seen.note(intent.describedText)
        if let refusal { return .refuse(refusal) }
        return .allow
    }

    func record(intent: RobotIntent, tier: ExecutionTier, succeeded: Bool) async {
        seen.noteOutcome(intent.describedText, succeeded)
    }
}

@Suite("Safety comes before approval")
struct SafetyOrderingTests {
    let intent = RobotIntent.press(ElementQuery(text: "Continue"))

    @Test("A refusal by the safety layer never reaches the human")
    func safetyRefusalDoesNotPrompt() async {
        // Asking somebody to approve something the robot was never going to do is how a prompt
        // becomes noise, and a prompt people dismiss by reflex is not a safety control.
        let recorder = ScriptedExecutor.Recorder()
        let asked = MovingWorldApprovalPolicy.SeenBox()
        let policy = MovingWorldApprovalPolicy(onDecide: {}, seen: asked)
        let safety = ScriptedSafetyPolicy(
            refusal: .refusedBySafetyPolicy(intent: "press", rule: "denied-command", detail: "no"),
            seen: .init()
        )
        let engine = ActionEngine(
            environment: FakeEnvironment(), approvalPolicy: policy, safetyPolicy: safety
        )
        await engine.register(ScriptedExecutor(identifier: "ax", tier: .accessibilityAction, record: recorder))

        let result = await engine.perform(intent)

        #expect(!result.success)
        #expect(asked.all.isEmpty, "the human was asked about something already refused")
        #expect(recorder.calls.isEmpty)
    }

    @Test("A refusal by the safety layer does not fall through to a cruder tier")
    func safetyRefusalDoesNotFallBack() async {
        let recorder = ScriptedExecutor.Recorder()
        let safety = ScriptedSafetyPolicy(
            refusal: .rateLimited(intent: "press", limit: 3, window: "minute"), seen: .init()
        )
        let engine = ActionEngine(
            environment: FakeEnvironment(),
            approvalPolicy: UnrestrictedApprovalPolicy(justification: "test"),
            safetyPolicy: safety
        )
        await engine.register(ScriptedExecutor(identifier: "ax", tier: .accessibilityAction, record: recorder))
        await engine.register(ScriptedExecutor(identifier: "raw", tier: .rawInput, record: recorder))

        let result = await engine.perform(intent)

        #expect(!result.success)
        #expect(recorder.calls.isEmpty, "a lower tier is the same refusal with a cruder instrument")
        #expect(safety.seen.evaluations.count == 1, "the second tier should not even be evaluated")
    }

    @Test("Outcomes are reported back, so the breaker can learn")
    func outcomesAreRecorded() async {
        let recorder = ScriptedExecutor.Recorder()
        let safety = ScriptedSafetyPolicy(refusal: nil, seen: .init())
        let engine = ActionEngine(
            environment: FakeEnvironment(),
            approvalPolicy: UnrestrictedApprovalPolicy(justification: "test"),
            safetyPolicy: safety
        )
        await engine.register(ScriptedExecutor(
            identifier: "ax", tier: .accessibilityAction,
            failure: .actionFailed(element: "x", action: "AXPress", reason: "nope"), record: recorder
        ))
        await engine.register(ScriptedExecutor(identifier: "raw", tier: .rawInput, record: recorder))

        let result = await engine.perform(intent)

        #expect(result.success)
        #expect(safety.seen.outcomes.map(\.1) == [false, true])
    }
}
