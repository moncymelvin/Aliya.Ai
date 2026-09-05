import Foundation
import RobotKit
import RobotMacOS

/// Command execution as an adapter.
///
/// ## A note on the name
///
/// The specification calls this the "Terminal Adapter" and lists its capabilities as: execute
/// commands, capture stdout, capture stderr, get the exit code, detect process completion. Every
/// one of those is a property of a *child process*, not of Terminal.app — so that is what this
/// implements. Driving Terminal.app through AppleScript would be strictly worse for all five:
/// output would have to be scraped out of a scrollback buffer, exit codes are not exposed at
/// all, completion would have to be inferred from the prompt reappearing, and the whole path
/// needs Automation permission that direct execution does not.
///
/// Controlling the visible Terminal.app is a genuinely different capability — useful when the
/// user should *see* the command, or when a long-lived interactive shell session matters — and
/// it belongs in a separate adapter later.
public struct TerminalAdapter: ApplicationAdapter {
    public let identifier = "terminal"
    public let supportedBundleIdentifiers: [String] = ["com.apple.Terminal", "com.googlecode.iterm2"]

    private let runner: ProcessRunner
    private let defaultWorkingDirectory: String?

    public init(runner: ProcessRunner, defaultWorkingDirectory: String? = nil) {
        self.runner = runner
        self.defaultWorkingDirectory = defaultWorkingDirectory
    }

    public func capabilities() -> AdapterCapabilities {
        AdapterCapabilities(
            canObserve: false,
            canExecuteCommands: true,
            supportedIntents: ["runCommand"],
            notes: "Runs commands as child processes with captured stdout/stderr, exit code and a timeout."
        )
    }

    public func canHandle(_ application: ApplicationNode) -> Bool {
        // Command execution is not tied to any running application, so this adapter is always
        // applicable — it just doesn't need a target app to exist.
        true
    }

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        guard case .runCommand(let command) = intent else { return nil }
        guard command.useShell || ProcessRunner.which(command.executable) != nil else { return nil }
        return ExecutorBid(
            confidence: 0.95,
            detail: "run `\(command.describedText)`",
            resolvedTarget: command.describedText,
            riskAdjustment: command.inferredRisk
        )
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        guard case .runCommand(var command) = intent else {
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
        try await context.control.checkpoint()

        if command.workingDirectory == nil { command.workingDirectory = defaultWorkingDirectory }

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
            output: .process(stdout: result.standardOutput, stderr: result.standardError, exitCode: result.exitCode),
            observedChanges: [.processCompleted(command: result.command, exitCode: result.exitCode)]
        )
    }
}
