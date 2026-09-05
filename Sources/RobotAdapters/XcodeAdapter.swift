import Foundation
import RobotKit
import RobotMacOS

/// One diagnostic parsed out of an `xcodebuild` log.
public struct BuildDiagnostic: Sendable, Codable, Hashable {
    public enum Severity: String, Sendable, Codable { case error, warning, note }

    public var severity: Severity
    public var message: String
    public var file: String?
    public var line: Int?
    public var column: Int?

    public var describedText: String {
        var text = "\(severity.rawValue): \(message)"
        if let file {
            text += " (\((file as NSString).lastPathComponent)"
            if let line { text += ":\(line)" }
            text += ")"
        }
        return text
    }
}

/// Minimal Xcode adapter, built on `xcodebuild` rather than on Xcode's UI.
///
/// The spec says to start with a few useful capabilities and to prefer command-line tools where
/// they are more reliable. They are, decisively: `xcodebuild` reports structured build settings,
/// a real exit code, and machine-parseable diagnostics, where the UI offers a progress bar and a
/// navigator pane that has to be scraped.
///
/// Running an iOS scheme goes through the Simulator adapter: build for a simulator destination,
/// read the built product out of the build settings, install it and launch it. The two adapters
/// are separate because they are separately useful — a simulator is worth driving without an
/// Xcode project, and a project is worth building without a simulator — but `runProject` on an
/// iOS scheme needs both, and composes them rather than reimplementing either.
public struct XcodeAdapter: ApplicationAdapter {
    public let identifier = "xcode"
    public let supportedBundleIdentifiers = ["com.apple.dt.Xcode"]

    private let runner: ProcessRunner
    private let launcher: ApplicationLauncher
    private let logger: RobotLogger
    private let simulator: SimulatorAdapter

    public init(runner: ProcessRunner, launcher: ApplicationLauncher, logger: RobotLogger = .disabled) {
        self.runner = runner
        self.launcher = launcher
        self.logger = logger
        self.simulator = SimulatorAdapter(runner: runner, logger: logger)
    }

    /// Where a scheme's product is meant to run.
    ///
    /// Everything downstream — which destination to pass to `xcodebuild`, which build settings
    /// describe the product, how to launch it — follows from this one answer, so it is worked out
    /// once, from the scheme's own supported platforms, rather than guessed at each step.
    enum Destination: Sendable {
        case macOS
        case simulator(SimulatorDevice)

        var xcodebuildValue: String {
            switch self {
            case .macOS: return "platform=macOS"
            case .simulator(let device): return "platform=iOS Simulator,id=\(device.udid)"
            }
        }

        var describedText: String {
            switch self {
            case .macOS: return "macOS"
            case .simulator(let device): return device.describedText
            }
        }
    }

    public func capabilities() -> AdapterCapabilities {
        AdapterCapabilities(
            canObserve: true,
            canOpenFiles: true,
            canRunProject: true,
            canBuildProject: true,
            canExecuteCommands: false,
            supportedIntents: ["buildProject", "runProject", "testProject", "openProject"],
            notes: "xcodebuild-driven: builds, tests and runs — on the Mac, or on a simulator "
                + "through the simulator adapter. Diagnostics and test failures are parsed, not "
                + "screenshotted."
        )
    }

    public func isAvailable() async -> Bool {
        FileManager.default.isExecutableFile(atPath: "/usr/bin/xcodebuild")
    }

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        switch intent {
        case .buildProject(let path), .runProject(let path), .testProject(let path):
            guard let project = ProjectDetector.detect(at: path),
                  project.kind == .xcodeProject || project.kind == .xcodeWorkspace,
                  let primary = project.primaryFile else { return nil }
            let verb: String
            switch intent {
            case .buildProject: verb = "build"
            case .testProject: verb = "test"
            default: verb = "build and run"
            }
            return ExecutorBid(
                confidence: 0.95,
                detail: "xcodebuild \(verb) \((primary as NSString).lastPathComponent)",
                resolvedTarget: primary,
                // Building is inert; running launches something and testing can run arbitrary
                // test code, which is a different question to ask a person about.
                riskAdjustment: { if case .buildProject = intent { return .low } else { return .medium } }()
            )

        case .openProject(let path, let editor):
            // Only when no other editor was named — "open my project" for an .xcodeproj means
            // Xcode, but "open my project in Cursor" means Cursor.
            guard editor == nil,
                  let project = ProjectDetector.detect(at: path),
                  project.kind == .xcodeProject || project.kind == .xcodeWorkspace,
                  let primary = project.primaryFile else { return nil }
            return ExecutorBid(confidence: 0.9, detail: "open \(primary) in Xcode", resolvedTarget: primary)

        default:
            return nil
        }
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        try await context.control.checkpoint()

        switch intent {
        case .openProject(let path, _):
            guard let project = ProjectDetector.detect(at: path), let primary = project.primaryFile else {
                throw RobotError.invalidArgument("no Xcode project or workspace at \(path)")
            }
            let detail = try await launcher.open(paths: [primary], with: .bundleIdentifier("com.apple.dt.Xcode"))
            return ActionOutcome(detail: detail, output: .text(primary))

        case .buildProject(let path):
            let (project, scheme) = try await resolveScheme(at: path)
            let destination = try await destination(project: project, scheme: scheme)
            return try await build(
                project: project, scheme: scheme, destination: destination, context: context
            )

        case .runProject(let path):
            let (project, scheme) = try await resolveScheme(at: path)
            let destination = try await destination(project: project, scheme: scheme)
            _ = try await build(
                project: project, scheme: scheme, destination: destination, context: context
            )
            try await context.control.checkpoint()
            return try await run(
                project: project, scheme: scheme, destination: destination, context: context
            )

        case .testProject(let path):
            let (project, scheme) = try await resolveScheme(at: path)
            let destination = try await destination(project: project, scheme: scheme)
            return try await test(
                project: project, scheme: scheme, destination: destination, context: context
            )

        default:
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
    }

    // MARK: - Schemes

    /// Find the project and decide which scheme to use.
    ///
    /// With more than one scheme and no obvious match by name, this fails with the list rather
    /// than picking the first. Building the wrong scheme wastes minutes and produces a confusing
    /// result; asking is cheaper.
    private func resolveScheme(at path: String) async throws -> (ProjectDescriptor, String) {
        guard let project = ProjectDetector.detect(at: path),
              let primary = project.primaryFile,
              project.kind == .xcodeProject || project.kind == .xcodeWorkspace else {
            throw RobotError.invalidArgument("no Xcode project or workspace at \(path)")
        }

        let schemes = try await listSchemes(project: project, primaryFile: primary)
        guard !schemes.isEmpty else {
            throw RobotError.adapterUnavailable(identifier, reason: "no schemes in \((primary as NSString).lastPathComponent)")
        }
        if schemes.count == 1 { return (project, schemes[0]) }

        let projectName = (primary as NSString).deletingPathExtension as NSString
        if let match = schemes.first(where: { $0 == projectName.lastPathComponent }) {
            return (project, match)
        }
        throw RobotError.ambiguousMatch(query: "scheme for \(project.displayName)", candidates: schemes)
    }

    private func listSchemes(project: ProjectDescriptor, primaryFile: String) async throws -> [String] {
        let flag = project.kind == .xcodeWorkspace ? "-workspace" : "-project"
        let command = ShellCommand(
            executable: "/usr/bin/xcodebuild",
            arguments: ["-list", "-json", flag, primaryFile],
            workingDirectory: project.rootPath,
            timeout: 120
        )
        let result = try await runner.run(command)
        guard result.succeeded,
              let data = result.standardOutput.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RobotError.processFailed(
                command: result.command,
                exitCode: result.exitCode,
                stderr: result.standardError.isEmpty ? result.standardOutput : result.standardError
            )
        }
        let container = (json["workspace"] as? [String: Any]) ?? (json["project"] as? [String: Any])
        return (container?["schemes"] as? [String]) ?? []
    }

    // MARK: - Destination

    /// Which platform this scheme's product runs on, and on which device.
    ///
    /// Read from the scheme's own `SUPPORTED_PLATFORMS` rather than assumed: a project can hold a
    /// Mac app and an iOS app, and "run my project" means whichever one this scheme builds.
    private func destination(project: ProjectDescriptor, scheme: String) async throws -> Destination {
        let settings = try await buildSettings(project: project, scheme: scheme, destination: nil)
        let platforms = Set((settings["SUPPORTED_PLATFORMS"] ?? "").split(separator: " ").map(String.init))

        if platforms.contains("macosx") || platforms.isEmpty { return .macOS }
        guard platforms.contains("iphonesimulator") else {
            throw RobotError.adapterUnavailable(
                identifier,
                reason: "scheme \(scheme) supports \(platforms.sorted().joined(separator: ", ")) — "
                    + "the robot can build and run for macOS and the iOS Simulator, not for a device"
            )
        }
        let device = try await simulator.resolveDevice(nil)
        return .simulator(device)
    }

    // MARK: - Build

    private func build(
        project: ProjectDescriptor,
        scheme: String,
        destination: Destination,
        context: ActionContext
    ) async throws -> ActionOutcome {
        let result = try await xcodebuild(
            ["build"], project: project, scheme: scheme, destination: destination, timeout: 1800
        )
        let diagnostics = Self.parseDiagnostics(result.standardOutput + "\n" + result.standardError)

        guard result.succeeded else {
            let errors = diagnostics.filter { $0.severity == .error }
            // Surface the parsed diagnostics rather than 3,000 lines of build log. This is the
            // exact payload the reasoning gateway needs if the robot has to escalate.
            throw RobotError.processFailed(
                command: "xcodebuild \(scheme)",
                exitCode: result.exitCode,
                stderr: errors.isEmpty
                    ? String(result.standardError.suffix(2000))
                    : errors.prefix(20).map(\.describedText).joined(separator: "\n")
            )
        }

        let warnings = diagnostics.filter { $0.severity == .warning }.count
        return ActionOutcome(
            detail: "built scheme \(scheme) for \(destination.describedText) in "
                + "\(String(format: "%.1f", result.duration))s (\(warnings) warnings)",
            output: .text("BUILD SUCCEEDED: \(scheme)"),
            observedChanges: [.adapterEvent(adapter: identifier, kind: "buildSucceeded", detail: scheme)]
        )
    }

    // MARK: - Test

    /// `xcodebuild test`, reported as a structured list of failures.
    ///
    /// A failing test run is an answer, not an error: it returns an outcome rather than throwing,
    /// so the engine reports which tests failed instead of dropping a tier to look for a Run
    /// button. Only a run that could not happen at all — no simulator, no scheme — throws.
    private func test(
        project: ProjectDescriptor,
        scheme: String,
        destination: Destination,
        context: ActionContext
    ) async throws -> ActionOutcome {
        logger.info("xcode", "testing", ["scheme": scheme, "destination": destination.describedText])
        let result = try await xcodebuild(
            ["test"], project: project, scheme: scheme, destination: destination, timeout: 3600
        )

        let report = TestOutputParser.parse(
            command: "xcodebuild test -scheme \(scheme)",
            exitCode: result.exitCode,
            standardOutput: result.standardOutput,
            standardError: result.standardError,
            duration: result.duration
        )

        // A run that failed without naming a single test did not run the tests — it failed to
        // build them, or failed to find a device. Saying "0 tests failed" there would be a lie.
        if !report.succeeded, report.failures.isEmpty, report.total == nil {
            let errors = Self.parseDiagnostics(result.standardOutput + "\n" + result.standardError)
                .filter { $0.severity == .error }
            throw RobotError.processFailed(
                command: "xcodebuild test -scheme \(scheme)",
                exitCode: result.exitCode,
                stderr: errors.isEmpty
                    ? String((result.standardError.isEmpty ? result.standardOutput : result.standardError).suffix(2000))
                    : errors.prefix(20).map(\.describedText).joined(separator: "\n")
            )
        }

        let encoded = (try? JSONEncoder().encode(report)).map { String(decoding: $0, as: UTF8.self) }
        return ActionOutcome(
            detail: "\(report.describedText) — \(scheme) on \(destination.describedText) in "
                + "\(String(format: "%.1f", result.duration))s",
            output: .text(encoded ?? report.describedText),
            observedChanges: [.processCompleted(command: "xcodebuild test", exitCode: result.exitCode)]
        )
    }

    // MARK: - Run

    private func run(
        project: ProjectDescriptor,
        scheme: String,
        destination: Destination,
        context: ActionContext
    ) async throws -> ActionOutcome {
        let settings = try await buildSettings(project: project, scheme: scheme, destination: destination)

        guard let productsDirectory = settings["BUILT_PRODUCTS_DIR"],
              let productName = settings["FULL_PRODUCT_NAME"] else {
            throw RobotError.adapterUnavailable(identifier, reason: "could not read build settings for \(scheme)")
        }
        let productPath = (productsDirectory as NSString).appendingPathComponent(productName)
        guard FileManager.default.fileExists(atPath: productPath) else {
            throw RobotError.adapterUnavailable(identifier, reason: "built product not found at \(productPath)")
        }

        switch destination {
        case .macOS:
            let info = try await launcher.launch(.path(productPath))
            return ActionOutcome(
                detail: "launched \(productName) (pid \(info.processIdentifier))",
                output: .text(productPath),
                observedChanges: [.adapterEvent(adapter: identifier, kind: "launchedProduct", detail: productName)]
            )

        case .simulator(let device):
            guard let bundleIdentifier = settings["PRODUCT_BUNDLE_IDENTIFIER"] else {
                throw RobotError.adapterUnavailable(
                    identifier, reason: "scheme \(scheme) has no bundle identifier to launch"
                )
            }
            try await simulator.boot(device)
            // The device runs the app whether or not its window is open, but a person watching a
            // robot "run my app" expects to see it.
            _ = try? await launcher.launch(.bundleIdentifier("com.apple.iphonesimulator"))
            try await simulator.install(productPath, on: device)
            try await context.control.checkpoint()
            _ = try await simulator.launch(bundleIdentifier, on: device)

            return ActionOutcome(
                detail: "launched \(productName) on \(device.describedText)",
                output: .text(bundleIdentifier),
                observedChanges: [
                    .adapterEvent(adapter: identifier, kind: "launchedProduct", detail: bundleIdentifier),
                ]
            )
        }
    }

    // MARK: - xcodebuild

    private func xcodebuild(
        _ action: [String],
        project: ProjectDescriptor,
        scheme: String,
        destination: Destination?,
        timeout: TimeInterval
    ) async throws -> ProcessResult {
        let flag = project.kind == .xcodeWorkspace ? "-workspace" : "-project"
        var arguments = [flag, project.primaryFile ?? project.rootPath, "-scheme", scheme]
        if let destination {
            arguments += ["-destination", destination.xcodebuildValue]
        }
        arguments += action

        logger.info("xcode", "xcodebuild \(action.joined(separator: " "))", [
            "scheme": scheme,
            "project": project.displayName,
            "destination": destination?.describedText ?? "default",
        ])
        return try await runner.run(ShellCommand(
            executable: "/usr/bin/xcodebuild",
            arguments: arguments,
            workingDirectory: project.rootPath,
            timeout: timeout
        ))
    }

    private func buildSettings(
        project: ProjectDescriptor,
        scheme: String,
        destination: Destination?
    ) async throws -> [String: String] {
        let result = try await xcodebuild(
            ["-showBuildSettings", "-json"],
            project: project, scheme: scheme, destination: destination, timeout: 300
        )
        guard result.succeeded, let data = result.standardOutput.data(using: .utf8) else { return [:] }

        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let settings = array.first?["buildSettings"] as? [String: Any] else { return [:] }

        return settings.compactMapValues { $0 as? String }
    }

    // MARK: - Diagnostics

    /// Parse `file:line:col: severity: message` lines out of a build log.
    ///
    /// Both clang and the Swift compiler emit this shape, as do most build phase scripts, which
    /// makes one pattern enough. Lines that do not match are ignored rather than guessed at.
    public static func parseDiagnostics(_ log: String) -> [BuildDiagnostic] {
        var diagnostics: [BuildDiagnostic] = []
        var seen = Set<String>()

        for line in log.split(separator: "\n", omittingEmptySubsequences: true) {
            let text = String(line)
            guard let range = text.range(of: ": error: ")
                ?? text.range(of: ": warning: ")
                ?? text.range(of: ": note: ") else { continue }

            let prefix = String(text[text.startIndex..<range.lowerBound])
            let marker = String(text[range])
            let message = String(text[range.upperBound...]).trimmingCharacters(in: .whitespaces)

            let severity: BuildDiagnostic.Severity
            if marker.contains("error") { severity = .error }
            else if marker.contains("warning") { severity = .warning }
            else { severity = .note }

            // `prefix` is "path:line:column" when the diagnostic has a source location, and a
            // bare tool name otherwise.
            var file: String?
            var lineNumber: Int?
            var column: Int?
            let parts = prefix.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            if parts.count >= 3, let parsedLine = Int(parts[parts.count - 2]), let parsedColumn = Int(parts[parts.count - 1]) {
                lineNumber = parsedLine
                column = parsedColumn
                file = parts[0..<(parts.count - 2)].joined(separator: ":")
            } else if parts.count >= 2, let parsedLine = Int(parts[parts.count - 1]) {
                lineNumber = parsedLine
                file = parts[0..<(parts.count - 1)].joined(separator: ":")
            } else if prefix.contains("/") {
                file = prefix
            }

            let diagnostic = BuildDiagnostic(
                severity: severity,
                message: message,
                file: file,
                line: lineNumber,
                column: column
            )
            // xcodebuild repeats the same diagnostic once per target that compiled the file.
            let key = "\(severity.rawValue)|\(file ?? "")|\(lineNumber ?? 0)|\(message)"
            if seen.insert(key).inserted {
                diagnostics.append(diagnostic)
            }
        }
        return diagnostics
    }
}
