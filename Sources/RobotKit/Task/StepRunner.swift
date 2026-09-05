import Foundation

/// Runs one step of a task: act, verify, and recover if it did not take.
///
/// The engine already chooses *how* to perform an intent and falls down the tiers when a higher
/// one declines. What it does not do — and should not — is decide whether the action achieved
/// anything. An `AXPress` that returns success has pressed something; whether the dialog closed is
/// a question about the world, and answering it needs another look at the world.
///
/// So this is the layer that closes the loop:
///
///   act → observe → verify → classify → recover, bounded.
///
/// Two rules hold it honest. A step with no sound expectation is reported as *unverified*, never
/// as verified — the absence of evidence is not evidence. And a refusal (a person's no, a missing
/// permission, a safety rule) is never retried, because retrying past a control is how a control
/// stops being one.
public struct StepRunner: Sendable {
    private let engine: ActionEngine
    private let runtime: any RobotEnvironment
    private let policy: RecoveryPolicy
    private let logger: RobotLogger

    public init(
        engine: ActionEngine,
        runtime: any RobotEnvironment,
        policy: RecoveryPolicy = RecoveryPolicy(),
        logger: RobotLogger = .disabled
    ) {
        self.engine = engine
        self.runtime = runtime
        self.policy = policy
        self.logger = logger
    }

    /// What a step produced: the record, and every action result behind it.
    public struct Outcome: Sendable {
        public var record: StepRecord
        public var results: [ActionResult]
        /// Set when local recovery gave up but a wider view might help.
        public var escalationReason: String?

        public var succeeded: Bool { record.succeeded }
        public var lastResult: ActionResult? { results.last }
    }

    /// Perform one intent, verify it, and retry within the policy's bounds.
    public func run(
        _ intent: RobotIntent,
        index: Int = 0,
        expectation: StepExpectation? = nil,
        taskID: String? = nil,
        progress: (@Sendable (String) async -> Void)? = nil
    ) async -> Outcome {
        let started = Date()
        let expected = expectation ?? StepExpectation.infer(for: intent)
        let log = taskID.map { logger.taggedWithTask($0) } ?? logger

        var record = StepRecord(index: index, intent: intent.describedText, expected: expected.describedText)
        var results: [ActionResult] = []
        var excluded: Set<String> = []
        var escalation: String?
        // The failure the step is really about. A retry that excluded the failing executor can
        // end with "nothing could bid", which is true of the retry and misleading about the step.
        var primaryFailure: FailureKind?

        while true {
            let attemptStarted = Date()
            let result = await engine.perform(intent, taskID: taskID, excludingExecutors: excluded)
            results.append(result)

            var attempt = StepAttempt(
                executorID: result.executionMethod?.executorID ?? result.attempts.last?.executorID,
                tier: result.executionMethod?.tier ?? result.attempts.last?.tier,
                succeeded: result.success,
                durationSeconds: Date().timeIntervalSince(attemptStarted)
            )

            // The action itself.
            var failure: FailureKind? = result.success ? nil : result.error.map(FailureKind.init)
            var verification: VerificationOutcome = .notChecked
            var observed = ""

            // The world, if there is anything to ask about it.
            if result.success {
                let check = await verify(expected, taskID: taskID)
                verification = check.outcome
                observed = check.observed
                if check.outcome == .failed { failure = .verificationFailed }
            }

            attempt.failure = failure
            attempt.errorDescription = result.error?.description

            if failure == nil {
                attempt.recovery = nil
                record.attempts.append(attempt)
                record.succeeded = true
                record.verification = verification
                record.observed = observed
                record.durationSeconds = Date().timeIntervalSince(started)
                log.info("step", "step succeeded", [
                    "intent": intent.describedText,
                    "verification": verification.rawValue,
                    "attempts": "\(record.attempts.count)",
                ])
                return Outcome(record: record, results: results, escalationReason: nil)
            }

            let kind = failure ?? .internalFailure
            let decision = policy.decide(
                kind: kind,
                attemptsSoFar: record.attempts.count + 1,
                lastExecutor: attempt.executorID,
                triedExecutors: excluded
            )
            attempt.recovery = decision
            record.attempts.append(attempt)
            if kind != .executionUnavailable || excluded.isEmpty || primaryFailure == nil {
                primaryFailure = kind
            }
            record.failure = primaryFailure
            // A later attempt that never got as far as checking must not erase what an earlier
            // one observed: "not checked" is a weaker statement than "checked and it was not so".
            if verification != .notChecked {
                record.verification = verification
                record.observed = observed
            }

            log.notice("step", "step failed", [
                "intent": intent.describedText,
                "failure": kind.rawValue,
                "recovery": decision.describedText,
            ])
            await progress?("\(intent.describedText) — \(kind.rawValue); \(decision.describedText)")

            switch decision {
            case .giveUp:
                record.succeeded = false
                record.durationSeconds = Date().timeIntervalSince(started)
                return Outcome(record: record, results: results, escalationReason: nil)

            case .escalate(let reason):
                record.succeeded = false
                record.durationSeconds = Date().timeIntervalSince(started)
                escalation = reason
                return Outcome(record: record, results: results, escalationReason: escalation)

            case .retry(let delay):
                await sleep(delay)
                // Look again before trying again: the whole reason a transient failure is worth
                // retrying is that the screen may have changed, and acting on the old reading
                // would repeat the same mistake with more confidence.
                _ = try? await runtime.refreshState(.frontmostWindow)

            case .retryWithoutExecutor(let executor, let delay):
                excluded.insert(executor)
                await sleep(delay)
                _ = try? await runtime.refreshState(.frontmostWindow)
            }
        }
    }

    // MARK: - Verification

    /// Poll the expectation until it holds or its time runs out.
    ///
    /// Polling rather than waiting once: an application that has been told to do something takes
    /// an unpredictable few hundred milliseconds to show it, and a single check immediately after
    /// the action would report "not verified" for most things that in fact worked.
    private func verify(
        _ expectation: StepExpectation, taskID: String?
    ) async -> (outcome: VerificationOutcome, observed: String) {
        guard expectation.checksAnything else { return (.notChecked, "") }

        let deadline = Date().addingTimeInterval(expectation.timeoutSeconds)
        var sawState = false

        // What to go and look at, decided by what is being asked. A newly launched application
        // does not appear in a frontmost-window refresh, and an element does not appear in an
        // application list; asking the wrong one produces a confident wrong answer.
        var scopes: [ObserveScope] = []
        if expectation.condition.requiresApplicationsAndWindows { scopes.append(.applicationsAndWindows) }
        if expectation.condition.requiresElements { scopes.append(.frontmostWindow) }
        if scopes.isEmpty { scopes = [.frontmostWindow] }

        repeat {
            var state = await runtime.snapshot()
            for scope in scopes {
                if let refreshed = try? await runtime.refreshState(scope) {
                    state = refreshed
                    sawState = true
                }
            }
            sawState = sawState || !state.applications.isEmpty

            if expectation.condition.evaluate(against: state, finder: runtime.finder) {
                return (.verified, expectation.describedText)
            }
            if Date() >= deadline { break }
            await sleep(0.15)
        } while Date() < deadline

        // "Could not look" and "looked and it was not so" are different answers.
        return sawState
            ? (.failed, "not \(expectation.describedText)")
            : (.unverifiable, "the state could not be read")
    }

    private func sleep(_ seconds: Double) async {
        guard seconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

extension StepExpectation {

    /// The expectation an intent implies, where one is sound.
    ///
    /// Kept deliberately small. There is a real temptation to give every intent an expectation so
    /// that every step reports "verified" — but a press has no general consequence, and asserting
    /// one would manufacture both false failures and false confidence. Where nothing can be said,
    /// this says nothing, and the step is reported as unverified.
    public static func infer(for intent: RobotIntent) -> StepExpectation {
        switch intent {
        case .launchApplication(let selector):
            return StepExpectation(
                condition: .applicationRunning(selector), timeoutSeconds: 20,
                describedText: "\(selector.description) is running"
            )

        case .focusApplication(let selector):
            return StepExpectation(
                condition: .applicationFrontmost(selector), timeoutSeconds: 6,
                describedText: "\(selector.description) is frontmost"
            )

        case .quitApplication(let selector, _):
            return StepExpectation(
                condition: .applicationNotRunning(selector), timeoutSeconds: 15,
                describedText: "\(selector.description) has quit"
            )

        case .setText(let field, let text):
            // Only for text short enough to read back, and never for a field that may not show
            // it: a password field and a search box that filters as you type both legitimately
            // fail this check.
            guard !text.isEmpty, text.count <= 200 else { return .none }
            return StepExpectation(
                condition: .elementValueContains(field, text), timeoutSeconds: 3,
                describedText: "\(field.describedText) contains what was typed"
            )

        default:
            return .none
        }
    }
}
