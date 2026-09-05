import ApplicationServices
import Foundation
import RobotKit
import RobotMacOS

/// Knows what VS Code is working on, and answers "run the tests" without touching it.
///
/// The useful insight about editors is that the editor is usually the wrong thing to automate.
/// "Open my project and run the tests" has two halves: opening is a CLI invocation (`code path`),
/// and running the tests is a command the *project* defines. Neither needs a Run button found,
/// hovered and clicked, and doing it through the UI would be slower, less reliable, and would
/// tell the robot far less about what happened than an exit code and parsed output.
///
/// What the editor is genuinely the authority on is *what is open*, and it publishes that: VS Code
/// records its open folders in its own storage, and its window titles name the active file. Both
/// are read-only and need no extension.
///
/// ## The limitation, stated plainly
///
/// Diagnostics, the debug session, task status and the integrated terminal's contents are inside
/// the editor and are not published anywhere this can read. Reaching them needs an extension —
/// a real piece of work with its own install step — and this adapter deliberately does not
/// pretend otherwise. What it does instead is answer the questions it *can* answer deterministically
/// and leave the rest to the accessibility tier, which for an Electron application is workable.
public struct VSCodeAdapter: ApplicationAdapter {

    public let identifier = "vscode"
    public var supportedBundleIdentifiers: [String] { Self.editors.map(\.bundle) }

    /// VS Code and the editors built from it, which share its layout and its CLI.
    static let editors: [(name: String, bundle: String, support: String, cli: String)] = [
        ("Visual Studio Code", "com.microsoft.VSCode", "Code", "code"),
        ("Cursor", "com.todesktop.230313mzl4w4u92", "Cursor", "cursor"),
        ("VSCodium", "com.visualstudio.code.oss", "VSCodium", "codium"),
        ("Windsurf", "com.exafunction.windsurf", "Windsurf", "windsurf"),
    ]

    private let runner: ProcessRunner
    private let logger: RobotLogger

    public init(runner: ProcessRunner = ProcessRunner(), logger: RobotLogger = .disabled) {
        self.runner = runner
        self.logger = logger
    }

    public func capabilities() -> AdapterCapabilities {
        AdapterCapabilities(
            canObserve: true,
            canOpenFiles: true,
            canRunProject: true,
            canBuildProject: true,
            canReadDocument: true,
            canNavigate: true,
            supportedIntents: ["openProject", "openFile", "testProject", "buildProject", "runProject"],
            notes: "Opens through the editor's CLI and runs through the project's own tooling. "
                + "Reads what is open from the editor's own storage. Diagnostics and debug state "
                + "would need an extension and are not claimed."
        )
    }

    public func isAvailable() async -> Bool { installedEditor() != nil }

    /// The running editor, else the first installed one.
    func installedEditor() -> (name: String, bundle: String, support: String, cli: String)? {
        if let frontmost = WorkspaceReader.frontmostApplication()?.applicationID.rawValue,
           let match = Self.editors.first(where: { $0.bundle == frontmost }) {
            return match
        }
        for editor in Self.editors
        where WorkspaceReader.application(matching: .bundleIdentifier(editor.bundle)) != nil {
            return editor
        }
        return Self.editors.first { NSWorkspaceHelper.isInstalled(bundle: $0.bundle) }
    }

    // MARK: - Reading what is open

    /// What the editor is working on, from its own records and its window titles.
    public func workspace() async throws -> EditorWorkspaceState {
        guard let editor = installedEditor() else {
            throw RobotError.adapterUnavailable(identifier, reason: "no VS Code-family editor is installed")
        }

        var state = EditorWorkspaceState(editor: editor.name)
        state.openFolders = Self.openFolders(supportDirectory: editor.support)

        // Window titles are the live answer; the storage file is the durable one, and it lags —
        // VS Code writes it periodically and on quit, so a folder opened five seconds ago is not
        // in it yet. Titles name the folder but not its path, so the two are combined: titles say
        // *which* project, storage says *where* it is.
        if let application = WorkspaceReader.application(matching: .bundleIdentifier(editor.bundle)) {
            let titles = Self.windowTitles(pid: application.processIdentifier)
            for title in titles {
                guard let name = Self.projectName(inTitle: title) else { continue }
                // A window naming a folder that storage has not caught up with is still a folder
                // that is open.
                if !state.openFolders.contains(where: { ($0 as NSString).lastPathComponent == name }) {
                    state.openFolders.append(name)
                }
            }

            if let front = Self.frontWindowTitle(pid: application.processIdentifier) {
                let parts = front.components(separatedBy: " — ")
                var file = parts.first?.trimmingCharacters(in: .whitespaces) ?? ""
                if file.hasPrefix("●") {
                    state.hasUnsavedChanges = true
                    file = String(file.dropFirst()).trimmingCharacters(in: .whitespaces)
                }
                if !file.isEmpty, parts.count > 1 { state.activeFile = file }
                if let name = Self.projectName(inTitle: front) {
                    state.activeFolder = state.openFolders.first {
                        ($0 as NSString).lastPathComponent == name
                    } ?? name
                }
            }
        }
        state.activeFolder = state.activeFolder ?? state.openFolders.first

        if let folder = state.activeFolder, let project = ProjectDetector.detect(at: folder) {
            state.projectKind = project.kind.rawValue
            state.testCommand = ProjectDetector.testCommand(for: project)?.describedText
        }
        return state
    }

    /// Folders the editor has open, from the file it keeps them in.
    ///
    /// Read-only, and the editor's own record rather than a guess from window titles: a title says
    /// "AIRobot", a path says which AIRobot.
    static func openFolders(supportDirectory: String) -> [String] {
        let path = NSString(string: "~/Library/Application Support/\(supportDirectory)/User/globalStorage/storage.json")
            .expandingTildeInPath
        guard let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }

        var folders: [String] = []
        if let backup = json["backupWorkspaces"] as? [String: Any] {
            for entry in (backup["folders"] as? [[String: Any]]) ?? [] {
                if let uri = entry["folderUri"] as? String,
                   let url = URL(string: uri), url.isFileURL {
                    folders.append(url.path)
                }
            }
        }
        // Most recent first, which is what "my project" usually means.
        return Array(folders.reversed())
    }

    /// The folder a window title names.
    ///
    /// VS Code titles are `file.swift — ProjectName` or just `ProjectName`, with a leading dot
    /// when there are unsaved changes. The last dash-separated part is the folder.
    static func projectName(inTitle title: String) -> String? {
        let parts = title.components(separatedBy: " — ")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let last = parts.last, !last.isEmpty else { return nil }
        return last.hasPrefix("●") ? String(last.dropFirst()).trimmingCharacters(in: .whitespaces) : last
    }

    /// Every window's title.
    static func windowTitles(pid: pid_t) -> [String] {
        let application = AXBridge.application(pid: pid)
        AXBridge.setMessagingTimeout(application, seconds: 1.0)
        return AXBridge.elements(application, kAXWindowsAttribute as CFString)
            .compactMap { AXBridge.string($0, kAXTitleAttribute as CFString) }
    }

    /// The frontmost window's title, through accessibility.
    static func frontWindowTitle(pid: pid_t) -> String? {
        let application = AXBridge.application(pid: pid)
        AXBridge.setMessagingTimeout(application, seconds: 1.0)
        guard let window = AXBridge.element(application, kAXFocusedWindowAttribute as CFString)
            ?? AXBridge.elements(application, kAXWindowsAttribute as CFString).first else { return nil }
        return AXBridge.string(window, kAXTitleAttribute as CFString)
    }

    // MARK: - Acting

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        guard let editor = installedEditor() else { return nil }

        switch intent {
        case .openProject(let path, let requested):
            // Only when this editor is the one asked for, or none was.
            if let requested {
                let wanted = requested.description
                guard editor.name.localizedCaseInsensitiveContains(wanted)
                    || editor.cli.localizedCaseInsensitiveContains(wanted) else { return nil }
            }
            guard cliPath(for: editor) != nil else { return nil }
            return ExecutorBid(
                confidence: 0.95,
                detail: "`\(editor.cli) \(path)`",
                resolvedTarget: path
            )

        case .testProject(let path), .buildProject(let path), .runProject(let path):
            // Deliberately *not* claimed. The project adapter does this better: it knows the
            // project's own tooling, and going through the editor would mean finding a Run button
            // to do the same thing more slowly and with less information about the outcome.
            _ = path
            return nil

        default:
            return nil
        }
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        guard let editor = installedEditor(), let cli = cliPath(for: editor) else {
            throw RobotError.adapterUnavailable(identifier, reason: "no VS Code-family editor with a CLI")
        }
        try await context.control.checkpoint()

        guard case .openProject(let path, _) = intent else {
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
        let expanded = NSString(string: path).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else {
            throw RobotError.invalidArgument("no such path: \(expanded)")
        }

        let result = try await runner.run(ShellCommand(
            executable: cli, arguments: [expanded], timeout: 60
        ))
        guard result.succeeded else {
            throw RobotError.processFailed(
                command: result.command, exitCode: result.exitCode,
                stderr: String(result.standardError.suffix(500))
            )
        }
        return ActionOutcome(
            detail: "opened \(expanded) in \(editor.name)",
            output: .text(expanded),
            observedChanges: [.adapterEvent(adapter: identifier, kind: "opened", detail: expanded)]
        )
    }

    /// The editor's command-line tool, inside its own bundle.
    ///
    /// Preferred over whatever is on `PATH`: a machine with several of these installed has several
    /// of them on `PATH`, and the one in the bundle is unambiguously the one being asked about.
    func cliPath(for editor: (name: String, bundle: String, support: String, cli: String)) -> String? {
        if let bundlePath = NSWorkspaceHelper.path(forBundle: editor.bundle) {
            let inside = "\(bundlePath)/Contents/Resources/app/bin/\(editor.cli)"
            if FileManager.default.isExecutableFile(atPath: inside) { return inside }
        }
        return ProcessRunner.which(editor.cli)
    }

    // MARK: - Observing

    /// Nothing to add to the state graph.
    ///
    /// What this adapter knows — which folders are open, which file is in front — is not a window
    /// or an element, and forcing it into either would misrepresent it. It is exposed through
    /// `workspace()` instead, which is where a caller that wants it will look.
    public func observe(_ scope: ObserveScope) async throws -> [StateUpdate] { [] }
}

/// The two questions this adapter asks about installed applications.
enum NSWorkspaceHelper {
    static func path(forBundle bundle: String) -> String? {
        WorkspaceReader.locateApplicationBundle(for: .bundleIdentifier(bundle))?.path
    }

    static func isInstalled(bundle: String) -> Bool {
        path(forBundle: bundle) != nil
    }
}
