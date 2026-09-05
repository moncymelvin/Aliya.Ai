import Foundation
import RobotAdapters
import RobotClient
import RobotEngine
import RobotKit
import RobotMacOS
import RobotReasoning
import RobotSkills

@main
struct AIRobotCLI {

    static func main() async {
        // Line-buffer stdout even when it is a pipe. Without this, output written before a
        // crash or a ctrl-C is lost in the libc buffer, which makes diagnosing a failure in a
        // long-running observation needlessly hard.
        setvbuf(stdout, nil, _IOLBF, 0)

        let arguments = Arguments(Array(CommandLine.arguments.dropFirst()))

        do {
            try await run(arguments)
        } catch let error as CLIError {
            FileHandle.standardError.write(Data(("airobot: \(error.description)\n").utf8))
            exit(2)
        } catch let error as RobotError {
            FileHandle.standardError.write(Data(("airobot: \(error.description)\n").utf8))
            exit(1)
        } catch {
            FileHandle.standardError.write(Data(("airobot: \(error)\n").utf8))
            exit(1)
        }
    }

    // MARK: - Dispatch

    static func run(_ arguments: Arguments) async throws {
        switch arguments.command {
        case "help", "--help", "-h":
            printUsage()

        // These three need no robot and no permission, so they work on a fresh install.
        case "permissions":
            try permissionsCommand(arguments)
        case "doctor":
            try await doctorCommand(arguments)
        case "credentials", "credential":
            try await credentialsCommand(arguments)
        // Talks to the Figma REST API directly, using the token from the keychain. Needs no
        // robot and no macOS permission: it is the robot's own command-line/native tier reaching
        // a documented HTTP API — the download half of a task whose UI half drives the browser.
        case "figma":
            try await figmaCommand(arguments)
        // Prints the Claude Desktop MCP configuration. Needs no robot: it just tells you where
        // the pieces are.
        case "mcp-config":
            try mcpConfigCommand(arguments)
        case "version":
            print("airobot 0.1.0")

        default:
            let session = try await makeSession(arguments)
            defer { Task { await session.shutdown() } }
            try await dispatch(arguments, session: session)
        }
    }

    static func dispatch(_ arguments: Arguments, session: RobotSession) async throws {
        let robot = session.robot
        switch arguments.command {
        case "apps": try await appsCommand(robot, arguments)
        case "windows": try await windowsCommand(robot, arguments)
        case "tree": try await treeCommand(robot, arguments)
        case "state": try await stateCommand(robot, arguments)
        case "find": try await findCommand(robot, arguments)
        case "press", "click": try await pressCommand(robot, arguments)
        case "type": try await typeCommand(robot, arguments)
        case "key": try await keyCommand(robot, arguments)
        case "launch": try await launchCommand(robot, arguments)
        case "focus": try await focusCommand(robot, arguments)
        case "open": try await openCommand(robot, arguments)
        case "build": try await projectCommand(robot, arguments, build: true)
        case "run-project": try await projectCommand(robot, arguments, build: false)
        case "menu": try await menuCommand(robot, arguments)
        case "read": try await readCommand(robot, arguments)
        case "mouse": try await mouseCommand(arguments)
        case "ropeclimb": try await ropeClimbCommand(arguments)
        case "realtime": try await realtimeCommand(arguments)
        case "play": try await playCommand(robot, arguments)
        case "browser": try await browserCommand(robot, arguments)
        case "workspace": try await workspaceCommand(robot, arguments)
        case "sim", "simulator": try await simulatorCommand(robot, arguments)
        case "status": try await statusCommand(robot, arguments)
        case "test": try await testCommand(robot, arguments)
        case "exec": try await execCommand(robot, arguments)
        case "terminal", "term": try await terminalCommand(session, arguments)
        case "wait": try await waitCommand(robot, arguments)
        case "watch": try await watchCommand(session, arguments)
        case "task": try await taskCommand(robot, arguments)
        case "skills": try await skillsCommand(robot, arguments)
        case "log": try await logCommand(session, arguments)
        case "demo": try await demoCommand(robot, arguments)
        default:
            throw CLIError.usage("unknown command \"\(arguments.command)\" — run `airobot help`")
        }
    }

    // MARK: - Construction

    /// Decide how to reach the robot, and say so when it is not what was asked for.
    ///
    /// The rule that matters: the mode is never switched silently. `--daemon` fails rather than
    /// falling back, `--embedded` never probes, and the default prints exactly one line when it
    /// falls back. Debugging against an in-process robot while believing you are talking to the
    /// daemon costs hours; one line of output prevents it.
    static func makeSession(_ arguments: Arguments) async throws -> RobotSession {
        if arguments.has("daemon"), arguments.has("embedded") {
            throw CLIError.usage("--daemon and --embedded are mutually exclusive")
        }

        let preference: RobotExecutionPreference =
            arguments.has("daemon") ? .daemon : (arguments.has("embedded") ? .embedded : .auto)

        var options = RobotSessionFactory.Options(
            preference: preference,
            socketPath: arguments.flag("socket") ?? SocketLocation.defaultSocketPath,
            clientName: "airobot-cli",
            clientVersion: "0.3.0",
            capabilities: [.events, .interactive, .approval],
            // A one-shot command should fail rather than sit in a retry loop; `watch` is the
            // exception, since it is meant to keep running across a daemon restart.
            reconnect: arguments.command == "watch"
                ? RobotConnection.ReconnectPolicy()
                : RobotConnection.ReconnectPolicy(maximumAttempts: 2),
            embeddedConfiguration: embeddedConfiguration(arguments),
            // `--yes` cannot lower the *daemon's* auto-approval threshold — that is the daemon's
            // policy, not the CLI's — so over a daemon it means "answer the prompts yes" rather
            // than "do not prompt".
            approvalHandler: arguments.has("yes")
                ? { _ in .approved }
                : interactiveApproval
        )
        options.embeddedConfiguration.startEventObservation = (arguments.command == "watch")

        let session = try await RobotSessionFactory.connect(options)

        if let warning = session.warning {
            FileHandle.standardError.write(Data((warning + "\n").utf8))
        }
        return session
    }

    static func embeddedConfiguration(_ arguments: Arguments) -> RobotConfiguration {
        let verbose = arguments.has("verbose")
        let autoApprove = riskLevel(named: arguments.flag("approve"))
            ?? (arguments.has("yes") ? .high : .low)

        var configuration = RobotConfiguration(
            logLevel: verbose ? .debug : (arguments.has("quiet") ? .warning : .info),
            logToConsole: verbose,
            accessProfile: AccessProfile.named(arguments.flag("profile") ?? "") ?? .guarded,
            autoApproveUpTo: autoApprove,
            approvalHandler: arguments.has("yes") ? nil : interactiveApproval
        )

        if let tier = arguments.flag("floor"), let parsed = executionTier(named: tier) {
            configuration.deepestPermittedTier = parsed
        }
        // Reasoning is opt-in and off unless a key is present. A local-first robot that silently
        // starts making network calls would be exactly the wrong default.
        if !arguments.has("no-reasoning"), let provider = ReasoningProviderFactory.anthropic() {
            configuration.reasoningProvider = provider
        }
        if let depth = arguments.integer("depth") {
            configuration.accessibilityConfiguration.maximumDepth = depth
        }
        if let limit = arguments.integer("limit"), arguments.command == "tree" {
            configuration.accessibilityConfiguration.maximumElementsPerWindow = limit
        }
        return configuration
    }

    /// Ask on the terminal before anything risky.
    ///
    /// The default policy is deny, so without this handler the CLI could only ever read. With
    /// it, the human stays in the loop for exactly the actions that can do damage.
    @Sendable
    static func interactiveApproval(_ request: ApprovalRequest) async -> ApprovalDecision {
        guard isatty(FileHandle.standardInput.fileDescriptor) == 1 else {
            return .denied(reason: "stdin is not a terminal; cannot ask for approval (use --yes to pre-approve)")
        }

        let colour = request.risk >= .high ? Style.red : Style.yellow
        print("")
        print(colour("  ⚠︎  \(request.risk) action requires approval"))
        print("     \(request.intent.describedText)")
        if let target = request.resolvedTarget { print("     target: \(target)") }
        if let context = request.context { print("     plan:   \(context)") }
        if let tier = request.tier { print("     via:    \(tier)") }
        print("     [y] allow once  [a] allow for this session  [n] deny")
        FileHandle.standardOutput.write(Data("     > ".utf8))

        guard let answer = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() else {
            return .denied(reason: "no answer")
        }
        switch answer {
        case "y", "yes": return .approved
        case "a", "all", "always": return .approvedForSession
        default: return .denied(reason: "declined by the user")
        }
    }

    static func riskLevel(named name: String?) -> RiskLevel? {
        switch name?.lowercased() {
        case "low": return .low
        case "medium": return .medium
        case "high": return .high
        case "critical": return .critical
        default: return nil
        }
    }

    static func executionTier(named name: String) -> ExecutionTier? {
        ExecutionTier.allCases.first { "\($0)" == name.lowercased() }
    }

    // MARK: - Output helpers

    static func report(_ result: ActionResult) {
        let marker = result.success ? Style.green("✓") : Style.red("✗")
        print("\(marker) \(result.intentDescription)")
        if let method = result.executionMethod {
            print("  \(Style.dim("via")) \(Style.cyan(method.tier.description)) \(method.executorID) — \(method.detail)")
        }
        // Show the tiers that declined or failed. This is the "why did fallback occur" answer,
        // and it is the difference between a debuggable automation and a mysterious one.
        let failures = result.attempts.filter { !$0.succeeded }
        for attempt in failures {
            print("  \(Style.dim("tried")) \(attempt.tier) \(attempt.executorID): \(attempt.error?.description ?? "no result")")
        }
        if let error = result.error {
            print("  \(Style.red("error")) \(error.description)")
        }
        if case .process(let stdout, let stderr, _) = result.output {
            if !stdout.isEmpty { print(stdout.trimmingCharacters(in: .newlines)) }
            if !stderr.isEmpty { FileHandle.standardError.write(Data(stderr.utf8)) }
        }
        if case .text(let text) = result.output, !text.isEmpty {
            print("  \(Style.dim(text))")
        }
        // Summarize rather than list. A single observation can produce hundreds of
        // element-appeared events, and burying the two changes that mattered under them defeats
        // the purpose of reporting changes at all.
        let changes = result.resultingStateChanges
        let notable = changes.filter(\.isSignificant)
        for change in notable.prefix(8) {
            print("  \(Style.dim("→ " + change.describedText))")
        }
        let remaining = changes.count - min(notable.count, 8)
        if remaining > 0 {
            let byCategory = Dictionary(grouping: changes.filter { !$0.isSignificant }, by: \.category)
                .map { "\($0.value.count) \($0.key)" }
                .sorted()
            print("  \(Style.dim("→ \(remaining) further changes: " + byCategory.joined(separator: ", ")))")
        }
        let footer = String(
            format: "%.0fms, confidence %.2f, risk %@",
            result.duration * 1000,
            result.confidence,
            result.riskLevel.description
        )
        print("  \(Style.dim(footer))")

        if !result.success { exitCode = 1 }
    }

    nonisolated(unsafe) static var exitCode: Int32 = 0

    static func finish() {
        if exitCode != 0 { exit(exitCode) }
    }
}
