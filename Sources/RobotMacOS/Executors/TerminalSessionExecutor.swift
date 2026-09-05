import Foundation
import RobotKit

/// Tier 3 executor: the persistent-shell counterpart to `ShellCommandExecutor`.
///
/// Same tier, because both are the command line — but they answer different questions. A
/// one-shot command is right when the work is one command; a session is right when the *state*
/// between commands is the point: a directory changed into, a virtualenv activated, an `ssh`
/// connection held open, an installer waiting for an answer.
public struct TerminalSessionExecutor: ActionExecutor {
    public let identifier = "terminal-session"
    public let tier: ExecutionTier = .commandLine

    private let registry: TerminalSessionRegistry
    /// How long to keep collecting output after a submitted line before answering.
    private let collectionTimeout: Duration
    private let quietPeriod: Duration

    public init(
        registry: TerminalSessionRegistry,
        collectionTimeout: Duration = .seconds(30),
        quietPeriod: Duration = .milliseconds(400)
    ) {
        self.registry = registry
        self.collectionTimeout = collectionTimeout
        self.quietPeriod = quietPeriod
    }

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        switch intent {
        case .openTerminal(let session, let options):
            return ExecutorBid(
                confidence: 1.0,
                detail: "open \(options.shell) as \(session)",
                resolvedTarget: "terminal \(session)"
            )

        case .writeTerminal(let session, let text, let submit):
            return ExecutorBid(
                confidence: 1.0,
                detail: submit ? "run `\(text)` in \(session)" : "type into \(session)",
                resolvedTarget: "terminal \(session)",
                // The intent already classified the line; repeating it means the executor's own
                // view of the risk is what the gate sees, even for a hand-built intent.
                riskAdjustment: submit ? TerminalInputRisk.risk(of: text) : .medium
            )

        case .signalTerminal(let session, let signal):
            return ExecutorBid(
                confidence: 1.0,
                detail: "send \(signal) to \(session)",
                resolvedTarget: "terminal \(session)"
            )

        case .closeTerminal(let session):
            return ExecutorBid(
                confidence: 1.0,
                detail: "close \(session)",
                resolvedTarget: "terminal \(session)"
            )

        default:
            return nil
        }
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        try await context.control.checkpoint()

        switch intent {
        case .openTerminal(let session, let options):
            let info = try await registry.open(session, options: options)
            return ActionOutcome(
                detail: "opened \(session) (\(options.shell), pid \(info.processIdentifier))",
                output: .text("terminal \(session) ready")
            )

        case .writeTerminal(let session, let text, let submit):
            guard submit else {
                try await registry.write(session, text: text, submit: false)
                return ActionOutcome(detail: "typed into \(session) without submitting")
            }
            let output = try await registry.writeAndCollect(
                session, text: text, submit: true,
                quiet: quietPeriod, timeout: collectionTimeout
            )
            return ActionOutcome(
                detail: output.truncated
                    ? "ran in \(session); still producing output when the wait ended"
                    : "ran in \(session)",
                output: .text(output.text),
                observedChanges: [.processCompleted(command: text, exitCode: output.ended ? -1 : 0)]
            )

        case .signalTerminal(let session, let signal):
            try await registry.signal(session, signal)
            return ActionOutcome(detail: "sent \(signal) to \(session)")

        case .closeTerminal(let session):
            try await registry.close(session)
            return ActionOutcome(detail: "closed \(session)")

        default:
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
    }
}
