import Foundation
import RobotKit
import RobotMacOS

/// Runs and builds projects whose type has a conventional command.
///
/// This is the concrete answer to the spec's example: asked to "run the project", the robot
/// should not go looking for a Run button. It should notice `Package.swift` and run
/// `swift run`. When it finds no convention it can trust, it declines rather than guessing —
/// executing an invented command on someone's machine is a worse outcome than a clear failure.
public struct GenericProjectAdapter: ApplicationAdapter {
    public let identifier = "project"
    public let supportedBundleIdentifiers: [String] = []

    private let runner: ProcessRunner
    private let logger: RobotLogger

    public init(runner: ProcessRunner, logger: RobotLogger = .disabled) {
        self.runner = runner
        self.logger = logger
    }

    public func capabilities() -> AdapterCapabilities {
        AdapterCapabilities(
            canRunProject: true,
            canBuildProject: true,
            canExecuteCommands: true,
            supportedIntents: ["runProject", "buildProject"],
            notes: "Detects Swift/Node/Rust/Go/Make/Flutter projects and uses their conventional command."
        )
    }

    public func canHandle(_ application: ApplicationNode) -> Bool { true }

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        switch intent {
        case .runProject(let path):
            guard let project = ProjectDetector.detect(at: path),
                  let command = ProjectDetector.runCommand(for: project) else { return nil }
            return ExecutorBid(
                confidence: 0.9,
                detail: "\(project.kind.rawValue): `\(command.describedText)` in \(project.rootPath)",
                resolvedTarget: project.rootPath,
                riskAdjustment: .medium
            )

        case .buildProject(let path):
            guard let project = ProjectDetector.detect(at: path),
                  let command = ProjectDetector.buildCommand(for: project) else { return nil }
            return ExecutorBid(
                confidence: 0.9,
                detail: "\(project.kind.rawValue): `\(command.describedText)` in \(project.rootPath)",
                resolvedTarget: project.rootPath,
                riskAdjustment: .medium
            )

        case .testProject(let path):
            guard let project = ProjectDetector.detect(at: path),
                  let command = ProjectDetector.testCommand(for: project) else { return nil }
            return ExecutorBid(
                confidence: 0.95,
                detail: "\(project.kind.rawValue): `\(command.describedText)` in \(project.rootPath)",
                resolvedTarget: project.rootPath,
                riskAdjustment: .medium
            )

        default:
            return nil
        }
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        try await context.control.checkpoint()

        enum Job: String { case run, build, test }
        let path: String
        let job: Job
        switch intent {
        case .runProject(let p): (path, job) = (p, .run)
        case .buildProject(let p): (path, job) = (p, .build)
        case .testProject(let p): (path, job) = (p, .test)
        default: throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }

        guard let project = ProjectDetector.detect(at: path) else {
            throw RobotError.invalidArgument("no project found at \(path)")
        }
        let builder: (ProjectDescriptor) -> ShellCommand? = {
            switch job {
            case .run: return ProjectDetector.runCommand
            case .build: return ProjectDetector.buildCommand
            case .test: return ProjectDetector.testCommand
            }
        }()
        guard let command = builder(project) else {
            throw RobotError.adapterUnavailable(
                identifier,
                reason: "no conventional \(job.rawValue) command for a \(project.kind.rawValue) project"
            )
        }

        logger.info("project", "\(job.rawValue)ning project", [
            "kind": project.kind.rawValue,
            "command": command.describedText,
        ])

        let result = try await runner.run(command)

        // A test run that fails is not an error — it is the answer. Reporting it as a thrown
        // failure would send the engine down to a lower tier to try clicking a Run button, which
        // is exactly the wrong response to "two tests failed".
        if job == .test {
            let report = TestOutputParser.parse(
                command: result.command,
                exitCode: result.exitCode,
                standardOutput: result.standardOutput,
                standardError: result.standardError,
                duration: result.duration
            )
            let encoded = (try? JSONEncoder().encode(report)).map { String(decoding: $0, as: UTF8.self) }
            return ActionOutcome(
                detail: "\(report.describedText) — \(command.describedText) in "
                    + "\(String(format: "%.1f", result.duration))s",
                output: .text(encoded ?? report.describedText),
                confidence: 1.0,
                observedChanges: [.processCompleted(command: result.command, exitCode: result.exitCode)]
            )
        }

        guard result.succeeded else {
            throw RobotError.processFailed(
                command: result.command,
                exitCode: result.exitCode,
                stderr: result.timedOut
                    ? "timed out after \(command.timeout)s"
                    : String((result.standardError.isEmpty ? result.standardOutput : result.standardError).suffix(2000))
            )
        }

        return ActionOutcome(
            detail: "\(command.describedText) exited 0 in \(String(format: "%.1f", result.duration))s",
            output: .process(stdout: result.standardOutput, stderr: result.standardError, exitCode: result.exitCode),
            observedChanges: [.processCompleted(command: result.command, exitCode: result.exitCode)]
        )
    }
}
