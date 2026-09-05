import Foundation
import RobotKit

/// Tier 3 executor: run a command as a child process.
///
/// Deterministic, observable, and with an unambiguous success signal — an exit code. For a great
/// many tasks this is the correct answer and the UI never needs to be touched at all, which is
/// the whole argument for the tier ordering.
public struct ShellCommandExecutor: ActionExecutor {
    public let identifier = "shell-command"
    public let tier: ExecutionTier = .commandLine

    private let runner: ProcessRunner

    public init(runner: ProcessRunner) {
        self.runner = runner
    }

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        guard case .runCommand(let command) = intent else { return nil }

        guard command.useShell || ProcessRunner.which(command.executable) != nil else {
            return ExecutorBid(confidence: 0.1, detail: "executable not found: \(command.executable)")
        }

        return ExecutorBid(
            confidence: 1.0,
            detail: command.describedText,
            resolvedTarget: command.describedText,
            // The intent already classified the command line; repeating it here means the
            // executor's own view of the risk is what the approval gate sees, even if a caller
            // constructed the intent by hand.
            riskAdjustment: command.inferredRisk
        )
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        guard case .runCommand(let command) = intent else {
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
        try await context.control.checkpoint()

        let result = try await runner.run(command)

        guard result.succeeded else {
            throw RobotError.processFailed(
                command: result.command,
                exitCode: result.exitCode,
                stderr: result.timedOut ? "timed out after \(command.timeout)s" : result.standardError
            )
        }

        return ActionOutcome(
            detail: "exit 0 in \(String(format: "%.0f", result.duration * 1000))ms",
            output: .process(
                stdout: result.standardOutput,
                stderr: result.standardError,
                exitCode: result.exitCode
            ),
            observedChanges: [.processCompleted(command: result.command, exitCode: result.exitCode)]
        )
    }
}
