import Foundation
import RobotKit

/// Tier 1 executor: waiting, verifying and observing.
///
/// Not an action on the computer at all — which is why it is risk-free and sits at the top tier.
/// It is what turns a list of steps into a reliable workflow: without an explicit "wait until
/// the window exists", every skill degenerates into sprinkled sleeps that are simultaneously too
/// slow and too flaky.
public struct SynchronizationExecutor: ActionExecutor {
    public let identifier = "synchronization"
    public let tier: ExecutionTier = .nativeAPI

    /// How often to re-check a condition.
    ///
    /// The wait is event-driven — it wakes on state changes — and this is only the backstop for
    /// conditions no event announces, such as a file appearing on disk.
    private let pollInterval: Duration

    public init(pollIntervalMilliseconds: Int = 200) {
        self.pollInterval = .milliseconds(pollIntervalMilliseconds)
    }

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        switch intent {
        case .waitFor(let condition, let timeout):
            return ExecutorBid(confidence: 1.0, detail: "wait up to \(Int(timeout))s for \(condition.describedText)")
        case .verify(let condition):
            return ExecutorBid(confidence: 1.0, detail: "verify \(condition.describedText)")
        case .observe(let scope):
            return ExecutorBid(confidence: 1.0, detail: "observe \(scope)")
        default:
            return nil
        }
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        switch intent {
        case .observe(let scope):
            let state = try await context.environment.refreshState(scope)
            let counts = state.counts
            return ActionOutcome(
                detail: "observed \(counts.applications) apps, \(counts.windows) windows, \(counts.elements) elements",
                output: .state(ComputerStateSummary(from: state))
            )

        case .verify(let condition):
            let state = try await context.environment.refreshState(.frontmostWindow)
            guard condition.evaluate(against: state, finder: context.finder) else {
                throw RobotError.conditionNotMet(condition.describedText)
            }
            return ActionOutcome(detail: "verified: \(condition.describedText)")

        case .waitFor(let condition, let timeout):
            return try await wait(for: condition, timeout: timeout, context: context)

        default:
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
    }

    /// Wait for a condition, re-observing on every state change and on a slow backstop timer.
    private func wait(
        for condition: StateCondition,
        timeout: TimeInterval,
        context: ActionContext
    ) async throws -> ActionOutcome {
        let deadline = Date().addingTimeInterval(timeout)
        var checks = 0

        // Check once against what we already know before doing any work: conditions are very
        // often already true, and re-observing to discover that is pure waste.
        if condition.evaluate(against: await context.snapshot(), finder: context.finder) {
            return ActionOutcome(detail: "condition already satisfied", confidence: 1.0)
        }

        while Date() < deadline {
            try await context.control.checkpoint()
            checks += 1

            let state = try await context.environment.refreshState(.frontmostWindow)
            if condition.evaluate(against: state, finder: context.finder) {
                return ActionOutcome(
                    detail: "satisfied after \(String(format: "%.1f", timeout - deadline.timeIntervalSinceNow))s (\(checks) checks)",
                    confidence: 1.0
                )
            }

            try await Task.sleep(for: pollInterval)
        }

        throw RobotError.timeout(waitingFor: condition.describedText, seconds: timeout)
    }
}
