import AppKit
import Foundation
import RobotKit
import RobotMacOS

/// Adapter for VS Code and its forks.
///
/// The spec's proof task is "open VS Code and open a specified project". This adapter is the
/// reason that resolves to one CLI invocation instead of a sequence of clicks through a File >
/// Open dialog: `code /path/to/project` opens a folder as a workspace, works whether or not the
/// app is running, and either succeeds or returns a non-zero exit code.
///
/// ## Editor family, not one application
///
/// VS Code, Cursor, VSCodium and Windsurf all ship the same launcher binary inside their bundle
/// under a different name. Treating them as a family means the robot works with whichever the
/// user actually has installed, and `preferredOrder` decides ties.
///
/// The CLI is located inside the app bundle rather than on `PATH`, because "Shell Command:
/// Install 'code' command in PATH" is an optional step most users never run.
public struct EditorAdapter: ApplicationAdapter {

    /// One member of the VS Code family.
    public struct Editor: Sendable, Hashable {
        public var name: String
        public var bundleIdentifier: String
        public var bundleName: String
        /// Name of the launcher inside `Contents/Resources/app/bin`.
        public var cliName: String

        public init(name: String, bundleIdentifier: String, bundleName: String, cliName: String) {
            self.name = name
            self.bundleIdentifier = bundleIdentifier
            self.bundleName = bundleName
            self.cliName = cliName
        }

        /// Where this editor actually lives.
        ///
        /// Assuming `/Applications` is wrong often enough to matter: editors get installed per
        /// user, kept on another volume, managed by Homebrew Cask, or — as on the machine this
        /// was developed against — run from a Downloads folder under App Translocation, where
        /// the *running* path is a read-only temporary mount. Launch Services knows the real
        /// answer in all of those cases, so ask it first.
        public var bundlePath: String? {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
                return url.path
            }
            // Launch Services may not know an app that has never been opened from Finder.
            // A running instance can still tell us where it came from.
            if let running = WorkspaceReader.runningApplications(regularOnly: false)
                .first(where: { $0.bundleIdentifier == bundleIdentifier })?.bundlePath,
               !running.contains("/AppTranslocation/") {
                return running
            }
            let conventional = "/Applications/\(bundleName).app"
            return FileManager.default.fileExists(atPath: conventional) ? conventional : nil
        }

        /// The launcher binary inside the bundle, if it is there.
        public var cliPath: String? {
            guard let bundlePath else { return nil }
            let path = "\(bundlePath)/Contents/Resources/app/bin/\(cliName)"
            return FileManager.default.isExecutableFile(atPath: path) ? path : nil
        }

        public var isInstalled: Bool { bundlePath != nil }
        public var hasCLI: Bool { cliPath != nil }
    }

    /// Known family members, in preference order.
    public static let knownEditors: [Editor] = [
        Editor(name: "Visual Studio Code", bundleIdentifier: "com.microsoft.VSCode",
               bundleName: "Visual Studio Code", cliName: "code"),
        Editor(name: "Cursor", bundleIdentifier: "com.todesktop.230313mzl4w4u92",
               bundleName: "Cursor", cliName: "cursor"),
        Editor(name: "VSCodium", bundleIdentifier: "com.vscodium", bundleName: "VSCodium", cliName: "codium"),
        Editor(name: "Windsurf", bundleIdentifier: "com.exafunction.windsurf",
               bundleName: "Windsurf", cliName: "windsurf"),
        Editor(name: "Antigravity", bundleIdentifier: "com.google.antigravity",
               bundleName: "Antigravity", cliName: "antigravity"),
    ]

    public let identifier = "editor"
    public var supportedBundleIdentifiers: [String] { Self.knownEditors.map(\.bundleIdentifier) }

    private let runner: ProcessRunner
    private let launcher: ApplicationLauncher
    private let preferredEditors: [Editor]
    private let logger: RobotLogger

    public init(
        runner: ProcessRunner,
        launcher: ApplicationLauncher,
        preferredEditors: [Editor] = EditorAdapter.knownEditors,
        logger: RobotLogger = .disabled
    ) {
        self.runner = runner
        self.launcher = launcher
        self.preferredEditors = preferredEditors
        self.logger = logger
    }

    public func capabilities() -> AdapterCapabilities {
        AdapterCapabilities(
            canObserve: false,
            canOpenFiles: true,
            canRunProject: false,
            canBuildProject: false,
            canExecuteCommands: false,
            supportedIntents: ["openProject", "openFile", "launchApplication", "focusApplication"],
            notes: "Uses the launcher binary inside the editor's app bundle. Installed: "
                + (installedEditors().map(\.name).joined(separator: ", ").ifEmpty("none"))
        )
    }

    public func isAvailable() async -> Bool {
        !installedEditors().isEmpty
    }

    public func installedEditors() -> [Editor] {
        preferredEditors.filter(\.isInstalled)
    }

    /// Choose which editor to use.
    ///
    /// An explicit selector always wins — asking for Cursor and silently getting VS Code would
    /// be a bug, not a convenience. With no selector, prefer one that is already running (the
    /// user's project is probably already there), then fall back to install order.
    public func resolveEditor(_ selector: ApplicationSelector?) -> Editor? {
        let installed = installedEditors()
        guard !installed.isEmpty else { return nil }

        if let selector {
            switch selector {
            case .bundleIdentifier(let bundle):
                return installed.first { $0.bundleIdentifier == bundle }
            case .name(let name):
                let lowered = name.lowercased()
                // Also match the name the bundle actually carries on disk: several of these
                // editors have been renamed or acquired, so the label in `knownEditors` and the
                // name the user types can legitimately differ (Windsurf now ships as Devin).
                func installedName(_ editor: Editor) -> String {
                    editor.bundlePath
                        .map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased() }
                        ?? editor.name.lowercased()
                }
                return installed.first { $0.name.lowercased() == lowered || installedName($0) == lowered }
                    ?? installed.first { $0.name.lowercased().contains(lowered) || installedName($0).contains(lowered) }
                    ?? installed.first { $0.cliName == lowered }
            case .path(let path):
                let standardized = (path as NSString).standardizingPath
                return installed.first { $0.bundlePath == standardized }
            case .processIdentifier, .frontmost:
                guard let info = WorkspaceReader.application(matching: selector) else { return nil }
                return installed.first { $0.bundleIdentifier == info.bundleIdentifier }
            }
        }

        let running = Set(WorkspaceReader.runningApplications(regularOnly: true).compactMap(\.bundleIdentifier))
        return installed.first { running.contains($0.bundleIdentifier) } ?? installed.first
    }

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        switch intent {
        case .openProject(let path, let editorSelector):
            guard let editor = resolveEditor(editorSelector) else { return nil }
            let expanded = (path as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expanded) else { return nil }
            if editor.hasCLI {
                return ExecutorBid(
                    confidence: 1.0,
                    detail: "\(editor.cliName) \"\(expanded)\" (opens the folder as a workspace)",
                    resolvedTarget: "\(editor.name) <- \(expanded)"
                )
            }
            guard editor.bundlePath != nil else { return nil }
            // No launcher binary in the bundle: `open -a` still opens the folder, but the editor
            // decides whether that becomes a workspace or a new window, so bid lower.
            return ExecutorBid(
                confidence: 0.7,
                detail: "open -a \"\(editor.name)\" \"\(expanded)\" (no CLI in bundle)",
                resolvedTarget: "\(editor.name) <- \(expanded)"
            )

        case .openFile(let path, let editorSelector):
            guard let selector = editorSelector, let editor = resolveEditor(selector), editor.hasCLI else { return nil }
            let expanded = (path as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expanded) else { return nil }
            return ExecutorBid(
                confidence: 0.95,
                detail: "\(editor.cliName) \"\(expanded)\"",
                resolvedTarget: "\(editor.name) <- \(expanded)"
            )

        case .launchApplication(let selector), .focusApplication(let selector):
            // Only claim these when the caller named an editor by a nickname Launch Services
            // would not resolve, e.g. "cursor". Otherwise the native tier is a better answer.
            guard case .name(let name) = selector,
                  let editor = resolveEditor(selector),
                  let bundlePath = editor.bundlePath,
                  editor.name.lowercased() != name.lowercased() else { return nil }
            return ExecutorBid(
                confidence: 0.8,
                detail: "resolve \"\(name)\" to \(editor.name)",
                resolvedTarget: bundlePath
            )

        default:
            return nil
        }
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        try await context.control.checkpoint()

        switch intent {
        case .openProject(let path, let editorSelector):
            let expanded = (path as NSString).expandingTildeInPath
            guard let editor = resolveEditor(editorSelector) else {
                throw RobotError.adapterUnavailable(identifier, reason: "no supported editor is installed")
            }
            return try await open(path: expanded, in: editor, isFolder: true, context: context)

        case .openFile(let path, let editorSelector):
            let expanded = (path as NSString).expandingTildeInPath
            guard let editor = resolveEditor(editorSelector) else {
                throw RobotError.adapterUnavailable(identifier, reason: "no supported editor is installed")
            }
            return try await open(path: expanded, in: editor, isFolder: false, context: context)

        case .launchApplication(let selector), .focusApplication(let selector):
            guard let editor = resolveEditor(selector), let bundlePath = editor.bundlePath else {
                throw RobotError.applicationNotFound(selector.description)
            }
            let info = try await launcher.launch(.path(bundlePath))
            return ActionOutcome(detail: "launched \(info.localizedName)", output: .text(info.localizedName))

        default:
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
    }

    private func open(
        path: String,
        in editor: Editor,
        isFolder: Bool,
        context: ActionContext
    ) async throws -> ActionOutcome {
        guard let cliPath = editor.cliPath else {
            guard let bundlePath = editor.bundlePath else {
                throw RobotError.applicationNotFound(editor.name)
            }
            let detail = try await launcher.open(paths: [path], with: .path(bundlePath))
            return ActionOutcome(detail: detail, output: .text(path), confidence: 0.85)
        }

        // `--new-window` is deliberately not passed: reusing an open window is what a person
        // would expect, and forcing a new one loses their existing layout.
        let command = ShellCommand(
            executable: cliPath,
            arguments: [path],
            timeout: 60
        )
        let result = try await runner.run(command)

        guard result.succeeded else {
            throw RobotError.processFailed(
                command: result.command,
                exitCode: result.exitCode,
                stderr: result.standardError
            )
        }

        // The CLI returns as soon as it has handed the path to the running instance, before the
        // window exists. Bring the app forward so the caller's next step sees a focused editor.
        _ = try? await launcher.focus(.bundleIdentifier(editor.bundleIdentifier))

        return ActionOutcome(
            detail: "\(editor.cliName) opened \(isFolder ? "folder" : "file") \(path)",
            output: .text(path),
            observedChanges: [.adapterEvent(adapter: identifier, kind: "opened", detail: path)]
        )
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
