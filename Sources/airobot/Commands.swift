import AppKit
import Foundation
import RobotAdapters
import RobotClient
import RobotEngine
import RobotKit
import RobotMacOS
import RobotRealtime
import RobotSkills

extension AIRobotCLI {

    // MARK: - Permissions & diagnostics

    static func permissionsCommand(_ arguments: Arguments) throws {
        let manager = PermissionManager()

        if arguments.has("request") {
            print("Requesting Accessibility permission (a system prompt may appear)...")
            _ = manager.requestAccessibility(prompt: true)
            if arguments.has("screen") {
                print("Requesting Screen Recording permission...")
                _ = manager.requestScreenRecording()
            }
        }

        print(Style.bold("Permissions"))
        for status in manager.coreStatuses() {
            let marker = status.isGranted ? Style.green("✓") : Style.red("✗")
            print("  \(marker) \(status.kind.rawValue): \(status.detail)")
        }

        if !manager.hasMinimumPermissions {
            print("")
            print(Style.yellow("Accessibility permission is required for everything except `apps` and `exec`."))
            print(manager.responsibleProcessAdvice())
            if let url = PermissionManager.settingsURL(for: .accessibility) {
                print("Open: \(url.absoluteString)")
            }
            print("Then run: airobot permissions --request")
        }
    }

    static func doctorCommand(_ arguments: Arguments) async throws {
        print(Style.bold("AIRobot environment check"))
        print("")

        let manager = PermissionManager()
        for status in manager.coreStatuses() {
            let marker = status.isGranted ? Style.green("✓") : Style.yellow("○")
            print("  \(marker) \(status.kind.rawValue): \(status.detail)")
        }
        if !manager.hasMinimumPermissions {
            print("    \(Style.dim(manager.responsibleProcessAdvice()))")
        }

        print("")
        print(Style.bold("Editors"))
        let editors = EditorAdapter.knownEditors
        var anyEditor = false
        for editor in editors where editor.isInstalled {
            anyEditor = true
            let cli = editor.hasCLI ? Style.green("CLI at \(editor.cliPath)") : Style.yellow("no CLI in bundle (will use `open -a`)")
            print("  \(Style.green("✓")) \(editor.name) — \(cli)")
        }
        if !anyEditor {
            print("  \(Style.yellow("○")) none of \(editors.map(\.name).joined(separator: ", ")) is installed")
        }

        print("")
        print(Style.bold("Tools"))
        for tool in ["xcodebuild", "swift", "git", "node", "npm", "cargo", "go"] {
            if let path = ProcessRunner.which(tool) {
                print("  \(Style.green("✓")) \(tool) — \(Style.dim(path))")
            } else {
                print("  \(Style.dim("○ \(tool) — not on PATH"))")
            }
        }

        print("")
        print(Style.bold("Reasoning"))
        if ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] != nil {
            print("  \(Style.green("✓")) ANTHROPIC_API_KEY is set — external reasoning is available")
        } else {
            print("  \(Style.dim("○ no ANTHROPIC_API_KEY — the robot runs local-only (this is a supported mode)")) ")
        }

        print("")
        print(Style.bold("Storage"))
        print("  database: \(SkillStore.defaultDatabasePath())")
        print("  log:      \(RobotConfiguration.defaultLogPath())")
    }

    // MARK: - Observation

    static func appsCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let state = try await robot.observe(.applicationsAndWindows)
        let applications = state.applications.values.sorted { $0.name < $1.name }

        if arguments.has("json") {
            try printJSON(applications)
            return
        }

        print(Style.bold(pad("APPLICATION", 28) + pad("BUNDLE", 40) + pad("PID", 8) + "WINDOWS"))
        for app in applications {
            let marker = app.isActive ? Style.green("●") : " "
            let accessibility = app.supportsAccessibility ? "" : Style.yellow(" (no AX)")
            print(marker + " " + pad(app.name, 26) + pad(app.bundleIdentifier ?? "—", 40)
                + pad("\(app.processIdentifier)", 8) + "\(app.windows.count)" + accessibility)
        }
    }

    static func windowsCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let state: ComputerState
        if arguments.positional.isEmpty {
            state = try await robot.observe(.applicationsAndWindows)
        } else {
            state = try await robot.observe(.application(.parse(arguments.joinedPositional)))
        }

        for app in state.applications.values.sorted(by: { $0.name < $1.name }) {
            let windows = state.windows(of: app.id)
            guard !windows.isEmpty else { continue }
            print(Style.bold(app.name))
            for window in windows {
                var flags: [String] = []
                if window.isFocused { flags.append(Style.green("focused")) }
                if window.isMain { flags.append("main") }
                if window.isModal { flags.append(Style.yellow("MODAL")) }
                if window.isMinimized { flags.append(Style.dim("minimized")) }
                let frame = window.frame.map { String(format: "%.0f,%.0f %.0fx%.0f", $0.minX, $0.minY, $0.size.width, $0.size.height) } ?? "—"
                print("  \(window.title ?? Style.dim("(untitled)"))  \(Style.dim(frame))  \(flags.joined(separator: " "))")
                print("    \(Style.dim(window.id.rawValue))")
            }
        }
    }

    static func treeCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let scope: ObserveScope = arguments.positional.isEmpty
            ? .frontmostWindow
            : .application(.parse(arguments.joinedPositional))

        let state = try await robot.observe(scope)

        if arguments.has("json") {
            try printJSON(Array(state.elements.values))
            return
        }

        let interactiveOnly = arguments.has("interactive")

        for window in state.windows.values.sorted(by: { ($0.title ?? "") < ($1.title ?? "") }) {
            let elements = state.elements(in: window.id)
            guard !elements.isEmpty else { continue }

            let app = state.application(window.applicationID)?.name ?? window.applicationID.rawValue
            print(Style.bold("\(app) — \(window.title ?? "(untitled)")") + Style.dim("  \(elements.count) elements"))

            let roots = elements.filter { $0.parent == nil }.sorted { $0.indexInParent < $1.indexInParent }
            for root in roots {
                printSubtree(root, state: state, indent: 1, interactiveOnly: interactiveOnly)
            }
            print("")
        }
    }

    private static func printSubtree(
        _ node: UIElementNode,
        state: ComputerState,
        indent: Int,
        interactiveOnly: Bool
    ) {
        let show = !interactiveOnly || node.isInteractable
        if show {
            let padding = String(repeating: "  ", count: indent)
            var line = "\(padding)\(node.compactDescription)"
            if let frame = node.frame, !frame.isEmpty {
                line += Style.dim(String(format: "  [%.0f,%.0f %.0fx%.0f]", frame.minX, frame.minY, frame.size.width, frame.size.height))
            }
            print(line)
        }
        for child in state.children(of: node.id).sorted(by: { $0.indexInParent < $1.indexInParent }) {
            printSubtree(child, state: state, indent: show ? indent + 1 : indent, interactiveOnly: interactiveOnly)
        }
    }

    static func stateCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let scope: ObserveScope = arguments.has("full") ? .frontmostWindow : .applicationsAndWindows
        let state = try await robot.observe(scope)

        if arguments.has("json") {
            try printJSON(ComputerStateSummary(from: state))
            return
        }
        print(state.summary(maxElementsPerWindow: arguments.integer("elements") ?? 25))
    }

    // MARK: - Finding

    static func findCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let phrase = try arguments.requirePositional("airobot find <query> [--app NAME] [--json]")

        var query = ElementQuery.parse(phrase)
        query.limit = arguments.integer("limit") ?? 10
        if let minimum = arguments.double("min-score") { query.minimumScore = minimum }
        if arguments.has("all") {
            query.requireEnabled = false
            query.requireVisible = false
            query.minimumScore = 0.2
        }

        if let app = arguments.flag("app") {
            let state = try await robot.observe(.application(.parse(app)))
            if let node = state.findApplication(matching: .parse(app)) {
                query.applicationID = node.id
            }
        } else {
            _ = try await robot.observe(.frontmostWindow)
        }

        let matches = try await robot.find(query)
        guard !matches.isEmpty else {
            print(Style.yellow("no element matched \(query.describedText)"))
            exitCode = 1
            finish()
            return
        }

        if arguments.has("json") {
            try printJSON(matches)
            return
        }

        let state = try await robot.currentState()
        for (index, match) in matches.enumerated() {
            let score = String(format: "%.2f", match.score)
            let marker = index == 0 ? Style.green("→") : " "
            print("\(marker) \(Style.bold(score)) \(match.element.compactDescription)")
            print("    \(Style.dim("\(match.strategy.rawValue): \(match.explanation)"))")
            if let window = match.element.windowID.flatMap({ state.window($0) }) {
                print("    \(Style.dim("in \(window.title ?? "untitled window")"))")
            }
            if let frame = match.element.frame {
                print("    \(Style.dim(String(format: "at %.0f,%.0f %.0fx%.0f", frame.minX, frame.minY, frame.size.width, frame.size.height)))")
            }
            if !match.element.actions.isEmpty {
                print("    \(Style.dim("actions: " + match.element.actions.map(\.name).joined(separator: ", ")))")
            }
        }
    }

    // MARK: - Acting

    static func pressCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let phrase = try arguments.requirePositional("airobot press <target> [--app NAME] [--exclude EXECUTORS]")
        var query = ElementQuery.parse(phrase)

        if let app = arguments.flag("app") {
            let state = try await robot.observe(.application(.parse(app)))
            query.applicationID = state.findApplication(matching: .parse(app))?.id
        } else {
            _ = try await robot.observe(.frontmostWindow)
        }

        // `--exclude a,b,c` bars named executors from bidding. The honest use is a web control
        // whose click lives in a JavaScript handler that a synthesized AXPress does not fire:
        // excluding `accessibility-action` lets the press fall to a real hardware click.
        if let exclude = arguments.flag("exclude") {
            let executors = Set(
                exclude.split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            )
            report(try await robot.perform(.press(query), excludingExecutors: executors, taskID: nil))
        } else {
            report(try await robot.perform(.press(query)))
        }
        finish()
    }

    static func typeCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let text = try arguments.requirePositional("airobot type <text> [--into FIELD]")
        _ = try? await robot.observe(.frontmostWindow)

        if let field = arguments.flag("into") {
            report(try await robot.perform(.setText(ElementQuery.parse(field), text: text)))
        } else {
            report(try await robot.perform(.typeText(text)))
        }
        finish()
    }

    static func keyCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let chord = try arguments.requirePositional("airobot key <chord>   e.g. cmd+shift+p")
        guard let stroke = KeyStroke.parse(chord) else {
            throw CLIError.failed("could not parse key chord \"\(chord)\"")
        }
        report(try await robot.perform(.pressKey(stroke)))
        finish()
    }

    static func launchCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let name = try arguments.requirePositional("airobot launch <application>")
        report(try await robot.perform(.launchApplication(.parse(name)), taskID: nil))
        finish()
    }

    static func focusCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let name = try arguments.requirePositional("airobot focus <application>")
        report(try await robot.perform(.focusApplication(.parse(name)), taskID: nil))
        finish()
    }

    static func openCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let path = try arguments.requirePositional("airobot open <path> [--with EDITOR]")
        let expanded = (path as NSString).expandingTildeInPath
        let editor = arguments.flag("with").map { ApplicationSelector.parse($0) }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory) else {
            throw CLIError.failed("path does not exist: \(expanded)")
        }

        let intent: RobotIntent = isDirectory.boolValue
            ? .openProject(path: expanded, editor: editor)
            : .openFile(path: expanded, application: editor)
        report(try await robot.perform(intent))
        finish()
    }

    static func projectCommand(_ robot: any RobotControlling, _ arguments: Arguments, build: Bool) async throws {
        let path = try arguments.requirePositional(build ? "airobot build <path>" : "airobot run-project <path>")
        let expanded = (path as NSString).expandingTildeInPath

        if let project = ProjectDetector.detect(at: expanded) {
            print(Style.dim("detected \(project.kind.rawValue) project \"\(project.displayName)\" at \(project.rootPath)"))
        }

        report(try await robot.perform(build ? .buildProject(path: expanded) : .runProject(path: expanded)))
        finish()
    }

    static func execCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let line = try arguments.requirePositional("airobot exec <command...>")
        let timeout = arguments.double("timeout") ?? 120
        report(try await robot.perform(.runCommand(.shell(line, workingDirectory: arguments.flag("cwd"), timeout: timeout))))
        finish()
    }

    static func waitCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let phrase = try arguments.requirePositional("airobot wait <target> [--timeout SECONDS]")
        let timeout = arguments.double("timeout") ?? 30
        report(try await robot.waitFor(.elementExists(ElementQuery.parse(phrase)), timeout: timeout))
        finish()
    }

    // MARK: - Live view

    /// Stream state changes as they happen.
    ///
    /// The visible proof that perception is event-driven: switch applications, open a window,
    /// type in a field, and lines appear — with no polling loop anywhere in the picture.
    static func watchCommand(_ session: RobotSession, _ arguments: Arguments) async throws {
        let robot = session.robot
        let seconds = arguments.double("seconds") ?? 60
        print(Style.bold("Watching state changes for \(Int(seconds))s — switch apps or open a window."))
        print(Style.dim("Press ctrl-C to stop early."))
        print("")

        let stream = await robot.stateEvents()
        let deadline = Date().addingTimeInterval(seconds)

        let printer = Task {
            for await event in stream {
                let time = RobotTimestamp.string(from: event.timestamp).suffix(12)
                let marker = event.change.isSignificant ? Style.yellow("●") : Style.dim("·")
                print("\(Style.dim(String(time))) \(marker) \(Style.dim("[\(event.source.name)]")) \(event.change.describedText)")
            }
        }

        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(250))
        }
        printer.cancel()
        print("")
        print(Style.dim("stopped watching"))
    }

    // MARK: - Tasks and skills

    static func taskCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let goal = try arguments.requirePositional("airobot task <goal...>")
        let result = try await robot.run(goal: goal, allowExternalReasoning: !arguments.has("local-only"))
        print(result.describedText)
        if !result.success { exitCode = 1 }
        finish()
    }

static func skillsCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        switch arguments.positional.first ?? "list" {
        case "list":
            let skills = try await robot.listSkills(status: arguments.flag("status"))
            guard !skills.isEmpty else { print(Style.dim("no skills stored yet")); return }
            for skill in skills {
                print("\(Style.bold(skill.name))  v\(skill.version) [\(skill.status)] "
                    + "\(skill.successCount)✓/\(skill.failureCount)✗ conf \(String(format: "%.2f", skill.confidence))")
                if !skill.triggerPhrases.isEmpty {
                    print("  \(Style.dim("triggers: " + skill.triggerPhrases.joined(separator: " | ")))")
                }
                print("  \(Style.dim(skill.id))")
            }

        case "show":
            guard arguments.positional.count >= 2 else { throw CLIError.usage("airobot skills show <id>") }
            let document = try await robot.skillDocument(id: arguments.positional[1])
            try printJSON(document.document)

        case "run":
            guard arguments.positional.count >= 2 else { throw CLIError.usage("airobot skills run <id> [--goal TEXT]") }
            let outcome = try await robot.runSkill(id: arguments.positional[1], goal: arguments.flag("goal"))
            print(outcome.describedText)
            if !outcome.success { exitCode = 1 }
            finish()

        case "runs":
            guard arguments.positional.count >= 2 else { throw CLIError.usage("airobot skills runs <id>") }
            let runs = try await robot.skillRuns(skillID: arguments.positional[1], limit: arguments.integer("limit") ?? 20)
            guard !runs.isEmpty else { print(Style.dim("no runs recorded")); return }
            for run in runs {
                let marker = run.succeeded ? Style.green("✓") : Style.red("✗")
                let kind = run.failure.map { "  [\($0.rawValue)]" } ?? ""
                print("\(marker) v\(run.skillVersion)  \(String(format: "%.1fs", run.durationSeconds))\(Style.dim(kind))")
                print("  \(Style.dim(run.detail))")
            }

        case "failures":
            guard arguments.positional.count >= 2 else { throw CLIError.usage("airobot skills failures <id>") }
            let failures = try await robot.skillFailures(skillID: arguments.positional[1])
            guard !failures.isEmpty else { print(Style.dim("no failures recorded")); return }
            for failure in failures {
                print("\(Style.red("✗")) \(failure.describedText)")
                if !failure.lastDetail.isEmpty { print("  \(Style.dim(failure.lastDetail))") }
            }

        case "delete":
            guard arguments.positional.count >= 2 else { throw CLIError.usage("airobot skills delete <id>") }
            try await robot.deleteSkill(id: arguments.positional[1])
            print(Style.green("deleted"))

        case "stats":
            let all = try await robot.listSkills(status: nil)
            let byStatus = Dictionary(grouping: all, by: \.status).map { "\($0.value.count) \($0.key)" }.sorted()
            print("skills: \(all.count)" + (byStatus.isEmpty ? "" : "  (\(byStatus.joined(separator: ", ")))"))

        default:
            throw CLIError.usage("airobot skills [list|show|run|runs|failures|delete|stats]")
        }
    }


    static func logCommand(_ session: RobotSession, _ arguments: Arguments) async throws {
        let robot = session.robot
        if arguments.has("actions") {
            // The durable action log has no RPC method yet, so it is only reachable from an
            // embedded robot. Say so rather than silently showing the text log instead.
            print(Style.yellow("the action log is not available over the daemon protocol yet; "
                + "run with --embedded to read it locally"))
            return
        }

        let events = try await robot.recentLogs(limit: arguments.integer("limit") ?? 100, minimumLevel: .debug)
        for event in events { print(event.formatted) }
    }

    // MARK: - The MVP demonstration

    /// The proof from the specification, end to end.
    ///
    /// "Open the editor and open a specified project", then "run that project using the best
    /// available method" — and, critically, print *how* each step was carried out so it is
    /// visible that neither one went near a Run button.
    static func demoCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let path = try arguments.requirePositional("airobot demo <project-path> [--with EDITOR]")
        let expanded = (path as NSString).expandingTildeInPath

        guard FileManager.default.fileExists(atPath: expanded) else {
            throw CLIError.failed("no such path: \(expanded)")
        }

        print(Style.bold("AIRobot v0.1 demonstration"))
        print(Style.dim("Target: \(expanded)"))
        print("")

        if let project = ProjectDetector.detect(at: expanded) {
            print("\(Style.bold("Detected")) \(project.kind.rawValue) project \"\(project.displayName)\"")
            if let runCommand = ProjectDetector.runCommand(for: project) {
                print("  \(Style.dim("run command: \(runCommand.describedText)"))")
            } else {
                print("  \(Style.dim("no conventional run command for this project type"))")
            }
            print("")
        }

        print(Style.bold("Step 1 — open the project in an editor"))
        let editor = arguments.flag("with").map { ApplicationSelector.parse($0) }
        let openResult = try await robot.perform(.openProject(path: expanded, editor: editor))
        report(openResult)
        print("")

        guard openResult.success else {
            print(Style.yellow("Stopping: the project could not be opened."))
            exitCode = 1
            finish()
            return
        }

        print(Style.bold("Step 2 — observe the resulting state"))
        let state = try await robot.observe(.frontmostWindow)
        print("  frontmost: \(state.frontmostApplicationNode?.name ?? "unknown")")
        print("  window:    \(state.focusedWindowNode?.title ?? "unknown")")
        print("  elements:  \(state.elements.count) in the state graph")
        print("")

        print(Style.bold("Step 3 — run the project using the best available method"))
        let runResult = try await robot.perform(.runProject(path: expanded))
        report(runResult)
        print("")

        print(Style.bold("How it was done"))
        for (label, result) in [("open", openResult), ("run", runResult)] {
            guard let method = result.executionMethod else {
                print("  \(label): \(Style.red("not executed"))")
                continue
            }
            let structured = method.tier.isPixelDerived
                ? Style.red("pixel-derived — this is the fallback path")
                : Style.green("structured — no UI interaction was needed")
            print("  \(label): tier \(method.tier.rawValue) (\(method.tier)) — \(structured)")
        }

        if !runResult.success { exitCode = 1 }
        finish()
    }

    // MARK: - JSON

    static func printJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        print(String(data: data, encoding: .utf8) ?? "{}")
    }

    // MARK: - Usage

    static func printUsage() {
        print("""
        \(Style.bold("airobot")) — local macOS computer-control robot (v0.1)

        \(Style.bold("SETUP"))
          permissions [--request] [--screen]   show or request macOS privacy permissions
          doctor                               check permissions, editors, tools and storage

        \(Style.bold("OBSERVE"))
          apps [--json]                        running applications
          windows [app]                        windows, with focus and modal flags
          tree [app] [--interactive] [--json]  the normalized UI element tree
          state [--full] [--json]              compact summary of the current state
          watch [--seconds N]                  live stream of state changes (event-driven)

        \(Style.bold("FIND"))
          find <query> [--app NAME] [--all]    resolve a semantic query, with scores and reasons

        \(Style.bold("ACT"))
          press <target> [--app NAME]          press a button, menu item or link
          type <text> [--into FIELD]           type text, optionally into a named field
          key <chord>                          send a key chord, e.g. cmd+shift+p
          launch <application>                 launch or activate an application
          focus <application>                  bring an application to the front
          open <path> [--with EDITOR]          open a file or project
          build <path>                         build the project at a path
          run-project <path>                   run the project at a path
          exec <command...> [--cwd DIR]        run a shell command
          wait <target> [--timeout SECONDS]    wait for an element to appear

        \(Style.bold("TASKS"))
          task <goal...> [--local-only]        accomplish a goal (skill, parse, explore, reason)
          skills [list|show <id>|delete <id>|stats]
          log [--actions] [--limit N]          recent structured logs or the action log
          demo <project-path> [--with EDITOR]  the v0.1 proof: open a project, then run it

        \(Style.bold("GLOBAL FLAGS"))
          --yes                  pre-approve actions up to HIGH risk (no prompts)
          --approve LEVEL        auto-approve up to low|medium|high
          --floor TIER           lowest executor tier allowed, e.g. --floor ax-action
          --no-reasoning         never consult an external model
          --verbose / --quiet    logging level
          --json                 machine-readable output where supported

        Without \(Style.bold("--yes")), anything above LOW risk asks for confirmation on the terminal.
        """)
    }

    // MARK: - credentials

static func credentialsCommand(_ arguments: Arguments) async throws {
        let store = CredentialStore()
        let positional = arguments.positional
        switch positional.first ?? "list" {
        case "list":
            let names = store.names()
            if names.isEmpty {
                print(Style.dim("no credentials stored"))
                print(Style.dim("  airobot credentials set NAME   (reads the value from stdin)"))
                return
            }
            print(Style.bold("STORED CREDENTIALS") + Style.dim("   (names only — values are never printed)"))
            for name in names { print("  \(name)") }

        case "set":
            guard let name = positional.dropFirst().first else {
                throw CLIError.usage("airobot credentials set NAME   (the value is read from stdin)")
            }
            if isatty(FileHandle.standardInput.fileDescriptor) == 1 {
                FileHandle.standardError.write(Data("value for \(name) (input is not echoed): ".utf8))
            }
            guard let value = readSecretLine(), !value.isEmpty else {
                throw CLIError.usage("no value supplied on stdin")
            }
            try store.set(value, for: name)
            print("\(Style.green("✓")) stored \(name) in the login keychain")

        case "capture-clipboard":
            // Move a secret from the system clipboard into the keychain without it ever passing
            // through a shell, a pipe, or this process's stdout — the value is read, stored, and
            // the clipboard wiped, all inside the trusted binary. Only its length and format
            // marker are printed, never the value.
            guard let name = positional.dropFirst().first else {
                throw CLIError.usage("airobot credentials capture-clipboard NAME")
            }
            guard let value = NSPasteboard.general.string(forType: .string), !value.isEmpty else {
                throw CLIError.failed("the clipboard is empty — nothing to capture")
            }
            try store.set(value, for: name)
            NSPasteboard.general.clearContents()
            let marker = value.hasPrefix("figd_") ? ", figd_ prefix ✓" : ""
            print("\(Style.green("✓")) captured \(name) into the login keychain — \(value.count) chars\(marker); clipboard wiped")

        case "delete", "remove":
            guard let name = positional.dropFirst().first else {
                throw CLIError.usage("airobot credentials delete NAME")
            }
            print(store.remove(name)
                ? "\(Style.green("✓")) removed \(name)"
                : Style.yellow("no credential named \(name)"))

        default:
            throw CLIError.usage("airobot credentials <list|set NAME|capture-clipboard NAME|delete NAME>")
        }
    }

    // MARK: - status

static func statusCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let info = try await robot.info()
        if arguments.has("json") {
            try printJSON(info)
            return
        }

        print(Style.bold("Runtime"))
        print("  " + pad("version", 22) + info.daemonVersion
            + (info.daemonVersion == "embedded" ? Style.dim("  (no daemon — this process)") : ""))
        print("  " + pad("access profile", 22) + info.accessProfile)
        if info.daemonVersion != "embedded" {
            print("  " + pad("pid", 22) + "\(info.processIdentifier)")
            print("  " + pad("uptime", 22) + String(format: "%.0fs", info.uptimeSeconds))
            print("  " + pad("clients", 22) + "\(info.connectedClients)")
        }
        if info.isSafeMode {
            print("  " + Style.yellow("safe mode — observation and autonomous work are off"))
        }

        print("")
        print(Style.bold("Perception"))
        print("  " + pad("applications", 22) + "\(info.applicationCount)")
        print("  " + pad("windows", 22) + "\(info.windowCount)")
        print("  " + pad("elements", 22) + "\(info.elementCount)")
        print("  " + pad("generation", 22) + "\(info.generation)")

        print("")
        print(Style.bold("Permissions"))
        for status in info.permissions {
            let marker = status.isGranted ? Style.green("✓") : Style.yellow("○")
            print("  \(marker) \(pad(status.kind.rawValue, 20))\(Style.dim(status.detail))")
        }

        print("")
        print(Style.bold("Reasoning"))
        let reasoning = info.reasoning
        let marker = reasoning.available ? Style.green("✓") : Style.dim("○")
        print("  \(marker) \(reasoning.describedText)")
        if reasoning.provider == "scripted" {
            print("  " + Style.yellow("answers come from a script, not a model"))
        }
        if !reasoning.available {
            print("  " + Style.dim("the robot runs local-only; goals it cannot resolve locally are reported, not guessed"))
        }
        finish()
    }

    // MARK: - mcpConfig

static func mcpConfigCommand(_ arguments: Arguments) throws {
        // The binary next to this one, resolved from the running executable's own location so the
        // path is right whether it is in .build, /usr/local/bin, or an app bundle's Helpers.
        let executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let mcpURL = executableURL.deletingLastPathComponent().appendingPathComponent("airobot-mcp")
        // Prefer the copy next to this binary, then the installed app bundle, then /usr/local/bin.
        let bundled = "/Applications/Aliya.app/Contents/Helpers/airobot-mcp"
        let mcpPath = FileManager.default.isExecutableFile(atPath: mcpURL.path) ? mcpURL.path
            : (FileManager.default.isExecutableFile(atPath: bundled) ? bundled
               : "/usr/local/bin/airobot-mcp")

        let allowScreenshots = arguments.has("allow-screenshots")
        var args = "[]"
        if allowScreenshots { args = "[\"--allow-screenshots\"]" }

        let configPath = ("~/Library/Application Support/Claude/claude_desktop_config.json" as NSString)
            .expandingTildeInPath

        if arguments.has("json") {
            print("""
            {
              "mcpServers": {
                "airobot": {
                  "command": "\(mcpPath)",
                  "args": \(args)
                }
              }
            }
            """)
            return
        }

        print(Style.bold("AIRobot — Claude Desktop MCP configuration"))
        print("")
        print("Add this to \(Style.dim(configPath)):")
        print("")
        print("""
          {
            "mcpServers": {
              "airobot": {
                "command": "\(mcpPath)",
                "args": \(args)
              }
            }
          }
        """)
        print("")
        print(Style.bold("Before it will work:"))
        print("  1. The daemon must be running: \(Style.dim("airobotd")) (or install the LaunchAgent).")
        print("  2. Grant Accessibility and Screen Recording: \(Style.dim("airobot permissions --request")).")
        print("  3. Restart Claude Desktop. It launches airobot-mcp over stdio.")
        print("")
        print("Test the connection without Claude Desktop:")
        print("  \(Style.dim("echo '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}' | \(mcpPath)"))")
        print("")
        print(Style.dim("--allow-screenshots adds the pixel-capture tool (off by default: an image "
            + "is the one read redaction cannot clean)."))
        if !FileManager.default.isExecutableFile(atPath: mcpURL.path) {
            print("")
            print(Style.yellow("Note: airobot-mcp was not found next to this binary. "
                + "Install it (Scripts/build-app.sh --install) or adjust the command path above."))
        }
    }

    // MARK: - simulator

static func simulatorCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let positional = arguments.positional
        let device = arguments.flag("device")

        switch positional.first ?? "list" {
        case "list":
            let devices = try await robot.simulators()
            if arguments.has("json") {
                try printJSON(devices)
                return
            }
            print(pad("DEVICE", 30) + pad("RUNTIME", 16) + "STATE")
            for device in devices {
                let state = device.isBooted ? Style.green("Booted") : Style.dim(device.state)
                print(pad(device.name, 30) + pad(device.runtime, 16) + state)
            }

        case "apps":
            let apps = try await robot.simulatorApplications(device: device)
            guard !apps.isEmpty else {
                print(Style.dim("no user applications installed"))
                return
            }
            for app in apps { print(pad(app.name, 30) + Style.dim(app.bundleIdentifier)) }

        case "log":
            print(try await robot.simulatorLog(device: device, lastSeconds: arguments.integer("seconds") ?? 60))

        case "boot":
            report(try await robot.perform(.simulator(.boot(device: device ?? positional.dropFirst().first)), taskID: nil))
        case "shutdown":
            report(try await robot.perform(.simulator(.shutdown(device: device)), taskID: nil))
        case "install":
            guard let path = positional.dropFirst().first else {
                throw CLIError.usage("airobot sim install <path-to.app> [--device NAME]")
            }
            report(try await robot.perform(.simulator(.install(appPath: path, device: device)), taskID: nil))
        case "uninstall":
            guard let bundle = positional.dropFirst().first else {
                throw CLIError.usage("airobot sim uninstall <bundle-id> [--device NAME]")
            }
            report(try await robot.perform(.simulator(.uninstall(bundleIdentifier: bundle, device: device)), taskID: nil))
        case "launch":
            guard let bundle = positional.dropFirst().first else {
                throw CLIError.usage("airobot sim launch <bundle-id> [--device NAME]")
            }
            report(try await robot.perform(.simulator(.launch(bundleIdentifier: bundle, device: device)), taskID: nil))
        case "terminate":
            guard let bundle = positional.dropFirst().first else {
                throw CLIError.usage("airobot sim terminate <bundle-id> [--device NAME]")
            }
            report(try await robot.perform(.simulator(.terminate(bundleIdentifier: bundle, device: device)), taskID: nil))

        default:
            throw CLIError.usage("airobot sim <list|apps|log|boot|shutdown|install|uninstall|launch|terminate>")
        }
        finish()
    }

    // MARK: - workspace

static func workspaceCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let state = try await robot.editorWorkspace()
        if arguments.has("json") {
            try printJSON(state)
            return
        }
        print(Style.bold(state.editor))
        print("  active folder   \(state.activeFolder ?? Style.dim("none"))")
        print("  active file     \(state.activeFile ?? Style.dim("none"))"
            + (state.hasUnsavedChanges ? Style.yellow("  (unsaved changes)") : ""))
        print("  project kind    \(state.projectKind ?? Style.dim("not recognised"))")
        print("  tests           \(state.testCommand.map { "`\($0)`" } ?? Style.dim("no conventional test command")))")
        if state.openFolders.count > 1 {
            print("")
            print(Style.dim("  also open:"))
            for folder in state.openFolders.dropFirst().prefix(6) { print("    \(Style.dim(folder))") }
        }
    }

    // MARK: - test

static func testCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        var path = arguments.joinedPositional
        if path.isEmpty {
            // No path: the folder the editor has in front, which is what "run the tests" means
            // when a person says it while looking at their editor.
            path = (try? await robot.editorWorkspace().activeFolder) ?? FileManager.default.currentDirectoryPath
            print(Style.dim("testing \(path)"))
        }
        let result = try await robot.perform(.testProject(path: path), taskID: nil)
        report(result)

        // The failures, rather than the log. That is what "report failures" means.
        if let text = result.output.textValue,
           let data = text.data(using: .utf8),
           let testReport = try? JSONDecoder().decode(TestReport.self, from: data) {
            if arguments.has("json") {
                try printJSON(testReport)
                return
            }
            print("")
            let headline = testReport.succeeded ? Style.green(testReport.describedText) : Style.red(testReport.describedText)
            print(headline + Style.dim("  \(String(format: "%.1fs", testReport.durationSeconds))"))
            for failure in testReport.failures.prefix(arguments.integer("limit") ?? 20) {
                print("  \(Style.red("✗")) \(failure.describedText)")
                if !failure.message.isEmpty {
                    print("     \(Style.dim(String(failure.message.prefix(160))))")
                }
            }
            if testReport.failures.count > 20 {
                print(Style.dim("  … \(testReport.failures.count - 20) more"))
            }
        }
        finish()
    }

    // MARK: - menu

static func menuCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let positional = arguments.positional
        guard let name = positional.first else {
            throw CLIError.usage("airobot menu <application> [path...] [--select]")
        }
        let application = ApplicationSelector.parse(name)
        let path = Array(positional.dropFirst())

        if arguments.has("select") {
            guard !path.isEmpty else {
                throw CLIError.usage("airobot menu <application> <path...> --select")
            }
            report(try await robot.perform(.selectMenuItem(application: application, path: path), taskID: nil))
            finish()
            return
        }

        let items = try await robot.describeMenu(application, path: path)
        if arguments.has("json") {
            try printJSON(items)
            return
        }
        let heading = path.isEmpty ? name : "\(name): \(path.joined(separator: " → "))"
        print(Style.bold(heading) + Style.dim("  \(items.count) item(s)"))
        for item in items {
            let marker = item.isEnabled ? " " : Style.dim("·")
            let arrow = item.hasSubmenu ? Style.dim(" ▸") : ""
            let shortcut = item.keyboardShortcut.map { Style.dim("  \($0)") } ?? ""
            let mark = (item.markCharacter?.isEmpty == false) ? Style.green(" \(item.markCharacter!)") : ""
            print("  \(marker) \(item.title)\(arrow)\(shortcut)\(mark)")
        }
    }

    // MARK: - read

static func readCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let target: CaptureTarget
        if let window = arguments.flag("window") {
            target = .window(WindowID(rawValue: window))
        } else if let region = arguments.flag("region") {
            let parts = region.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard parts.count == 4 else { throw CLIError.usage("--region x,y,width,height") }
            target = .region(RobotRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3]))
        } else if let display = arguments.integer("display") {
            target = .display(display)
        } else {
            target = .focusedWindow
        }

        let result = try await robot.readScreen(target)
        if arguments.has("json") {
            try printJSON(result)
            return
        }

        print(Style.bold("\(result.observations.count) text observation(s)")
            + Style.dim("  capture \(Int(result.captureSeconds * 1000))ms, recognition \(Int(result.recognitionSeconds * 1000))ms"))
        for observation in result.observations.sorted(by: { $0.frame.minY < $1.frame.minY }) {
            let confidence = Int(observation.confidence * 100)
            let colour = confidence >= 80 ? Style.green : (confidence >= 50 ? Style.yellow : Style.dim)
            print("  \(colour("\(confidence)%"))  \(observation.text)")
            print("       \(Style.dim(describe(frame: observation.frame)))")
        }
    }

    // MARK: - realtime

    static func realtimeCommand(_ arguments: Arguments) async throws {
        let fps = arguments.integer("fps") ?? 30
        let seconds = arguments.double("seconds") ?? 5
        let edge = arguments.integer("analysis") ?? 320
        let band = arguments.flag("track") ?? "bright"

        var capture = RealtimeCaptureConfiguration(framesPerSecond: fps, analysisLongestEdge: edge)
        if let display = arguments.integer("display") { capture.target = .display(display) }

        // Difference detection is built in; add a luminance-band processor so bright (or dark)
        // regions are tracked as objects. "--track bright" is what the acceptance fixture uses.
        let lower: UInt8 = band == "dark" ? 0 : 190
        let upper: UInt8 = band == "dark" ? 60 : 255
        let luminance = LuminanceRegionProcessor(
            bands: [.init(name: band, lower: lower, upper: upper, minimumCells: 2)]
        )
        let controller = RealtimeController(
            configuration: .init(capture: capture), processors: [luminance]
        )
        let events = controller.events()

        let counts = EventCounts()
        let watcher = Task { for await event in events { counts.record(event) } }

        if !arguments.has("json") {
            print(Style.dim("watching \(capture.target) at \(fps) fps for \(Int(seconds))s…"))
        }
        try await controller.start()
        try await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
        await controller.stop()
        _ = await watcher.result

        let metrics = controller.currentMetrics()
        let median = counts.medianObservedSpeed()

        if arguments.has("json") {
            // The exact shape the acceptance check reads: metrics, event counts, and the median
            // observed object speed measured against ground-truth motion.
            let report = RealtimeReport(
                metrics: metrics, events: counts.snapshot(), medianObservedSpeed: median
            )
            try printJSON(report)
            return
        }

        print("")
        print(Style.bold("THROUGHPUT"))
        let achieved = metrics.achievedFPS
        let colour = achieved >= Double(fps) * 0.9 ? Style.green : (achieved >= Double(fps) * 0.6 ? Style.yellow : Style.red)
        print("  achieved            \(colour(String(format: "%.1f fps", achieved))) of \(fps) requested")
        print("  frames delivered    \(metrics.framesCaptured)")
        print("  frames processed    \(metrics.framesProcessed)")
        print("  declined (busy)     \(metrics.framesDropped)")

        print("")
        print(Style.bold("LATENCY (ms)"))
        print("  downscale           \(metrics.downscaleMilliseconds.describedText)")
        print("  processing          \(metrics.processingMilliseconds.describedText)")
        print("  end to end          \(metrics.endToEndMilliseconds.describedText)")

        print("")
        print(Style.bold("RESOURCES"))
        print(String(format: "  cpu                 %.0f%% of one core", metrics.averageCPUPercent))
        print(String(format: "  peak memory         %.0f MB", metrics.peakResidentMegabytes))

        print("")
        print(Style.bold("EVENTS"))
        for (name, count) in counts.snapshot().sorted(by: { $0.key < $1.key }) {
            print("  \(pad(name, 20))\(count)")
        }
        if let median { print(String(format: "  median object speed %.0f pt/s", median)) }
    }

    /// The JSON `airobot realtime --json` emits: the metrics, the event tally, and the median
    /// observed object speed. The acceptance check reads exactly these three.
    struct RealtimeReport: Encodable {
        var metrics: RealtimeMetrics
        var events: [String: Int]
        var medianObservedSpeed: Double?
    }

    /// Tallies realtime events by kind, and remembers observed object speeds so the median can be
    /// compared against ground-truth motion.
    final class EventCounts: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        private var speeds: [Double] = []

        func record(_ event: RealtimeEvent) {
            lock.lock(); defer { lock.unlock() }
            switch event {
            case .regionsChanged: counts["regionsChanged", default: 0] += 1
            case .objectAppeared: counts["objectAppeared", default: 0] += 1
            case .objectMoved(let object, _):
                counts["objectMoved", default: 0] += 1
                let speed = (object.velocity.x * object.velocity.x + object.velocity.y * object.velocity.y).squareRoot()
                if speed > 0 { speeds.append(speed) }
            case .objectDisappeared: counts["objectDisappeared", default: 0] += 1
            case .textChanged: counts["textChanged", default: 0] += 1
            case .becameStable: counts["becameStable", default: 0] += 1
            case .framesDropped: counts["framesDropped", default: 0] += 1
            }
        }

        func snapshot() -> [String: Int] { lock.withLock { counts } }

        func medianObservedSpeed() -> Double? {
            lock.withLock {
                guard !speeds.isEmpty else { return nil }
                let sorted = speeds.sorted()
                return sorted[sorted.count / 2]
            }
        }
    }



    // MARK: - browser

static func browserCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let positional = arguments.positional
        switch positional.first ?? "tabs" {
        case "access":
            let access = try await robot.browserAccess()
            let marker = access.level == .document ? Style.green("✓") : Style.yellow("○")
            print("\(marker) \(access.browser): \(access.level.rawValue)")
            if let advice = access.advice { print("  \(Style.dim(advice))") }

        case "tabs":
            let tabs = try await robot.browserTabs()
            guard !tabs.isEmpty else {
                print(Style.dim("no tabs open"))
                return
            }
            for tab in tabs {
                let marker = tab.isActive ? Style.green("●") : " "
                print("\(marker) \(pad(tab.id.description, 8))\(pad(tab.title, 46))\(Style.dim(tab.url))")
            }

        case "page":
            let page = try await robot.browserPage(nil)
            if arguments.has("json") {
                try printJSON(page)
                return
            }
            print(Style.bold(page.title) + Style.dim("  \(page.url)  [\(page.readyState)]"))
            print(Style.dim("\(page.elements.count) interactive element(s)"))
            for element in page.elements.prefix(arguments.integer("limit") ?? 30) where element.isVisible {
                let state = element.isEnabled ? "" : Style.dim(" [disabled]")
                print("  \(pad("<\(element.tag)>", 12))\(element.text.prefix(60))\(state)")
            }
            if arguments.has("text") {
                print("")
                print(page.text)
            }

        case "enable-scripting":
            // Restore Chrome's "View ▸ Developer ▸ Allow JavaScript from Apple Events" — the
            // robot's own DOM access — which Chrome resets and which no scripted click can turn
            // on: Chrome ignores AppleScript/AX activation of this item by design. Real HID
            // events are what it accepts, and doing the whole menu dance in ONE process is what
            // keeps a fresh per-step init from blocking on the modal menu. Menus take keyboard
            // type-ahead, so no fragile coordinate hunting past the first click on "View".
            guard let xs = positional.dropFirst(1).first, let ys = positional.dropFirst(2).first,
                  let x = Double(xs), let y = Double(ys) else {
                throw CLIError.usage("airobot browser enable-scripting <viewMenuX> <viewMenuY>")
            }
            let input = InputSynthesizer()
            guard let rightArrow = KeyStroke.parse("right"),
                  let enter = KeyStroke.parse("return") else {
                throw CLIError.failed("could not build key strokes")
            }
            try await input.click(at: RobotPoint(x: x, y: y))        // open the View menu
            try await Task.sleep(for: .milliseconds(650))
            try await input.type("developer")                        // type-ahead to Developer
            try await Task.sleep(for: .milliseconds(450))
            try await input.press(rightArrow)                        // open its submenu
            try await Task.sleep(for: .milliseconds(550))
            try await input.type("allow")                            // type-ahead to the item
            try await Task.sleep(for: .milliseconds(450))
            try await input.press(enter)                             // select it — toggles
            print("sent the toggle sequence to Chrome's View ▸ Developer menu")

        case "enable-cdp":
            // Put Chrome into DevTools-protocol mode, permanently removing the robot's dependence
            // on a menu item Chrome will not let it tick. The port cannot be attached to a running
            // Chrome — it is a launch flag — so Chrome is asked to quit (it restores its tabs) and
            // relaunched with it. Loopback only.
            let port = arguments.integer("port") ?? 9222
            let probe = URL(string: "http://127.0.0.1:\(port)/json/version")!
            if let (_, response) = try? await URLSession.shared.data(from: probe),
               (response as? HTTPURLResponse)?.statusCode == 200 {
                print("Chrome is already listening on \(port)")
                finish()
                return
            }

            // Two things that look optional and are not:
            //
            // 1. A dedicated `--user-data-dir`. Chrome 136 and later flatly refuse to open the
            //    debugging port on the default profile — otherwise any local process could read
            //    the cookies of the browser you actually use. Passing our own profile is what
            //    makes the port open at all.
            // 2. Launching the executable directly. `open -a … --args` silently drops the flags
            //    when Chrome is already running, which looks exactly like Chrome ignoring them.
            //
            // Together they also mean the robot gets its *own* Chrome and never disturbs the one
            // the person is working in — nothing is quit, no tabs are lost.
            let profile = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("AIRobot/chrome-profile")
            try? FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)

            let binary = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
            guard FileManager.default.isExecutableFile(atPath: binary) else {
                throw CLIError.failed("Google Chrome is not installed at \(binary)")
            }
            let launch = "\"\(binary)\" --user-data-dir=\"\(profile.path)\""
                + " --remote-debugging-port=\(port) --no-first-run --no-default-browser-check"
                + " >/dev/null 2>&1 &"
            print("launching the robot's Chrome (your own windows are untouched)…")
            _ = try? await ProcessRunner().run(ShellCommand(
                executable: "/bin/sh", arguments: ["-c", launch]
            ))
            try await Task.sleep(for: .seconds(6))

            if let (_, response) = try? await URLSession.shared.data(from: probe),
               (response as? HTTPURLResponse)?.statusCode == 200 {
                print("✓ Chrome is listening on \(port) — page access no longer needs the menu setting")
            } else {
                print("Chrome relaunched but is not answering on \(port) yet; give it a moment")
            }

        case "menu-activate":
            // Test scaffold: open a top menu by clicking it, type-ahead to an item, press Return
            // — all real HID, one process. Proves whether synthetic activation reaches a given
            // menu item at all.
            let args = Array(positional.dropFirst())
            guard args.count >= 3, let x = Double(args[0]), let y = Double(args[1]) else {
                throw CLIError.usage("airobot browser menu-activate <x> <y> <typeahead...>")
            }
            let phrase = args.dropFirst(2).joined(separator: " ")
            let synth = InputSynthesizer()
            guard let enter = KeyStroke.parse("return") else { throw CLIError.failed("no return key") }
            try await synth.click(at: RobotPoint(x: x, y: y))
            try await Task.sleep(for: .milliseconds(650))
            try await synth.type(phrase)
            try await Task.sleep(for: .milliseconds(500))
            try await synth.press(enter)
            print("activated \"\(phrase)\"")

        case "open":
            guard let url = positional.dropFirst().first else {
                throw CLIError.usage("airobot browser open <url>")
            }
            report(try await robot.perform(.openURL(url, application: nil), taskID: nil))

        case "go", "navigate":
            guard let url = positional.dropFirst().first else {
                throw CLIError.usage("airobot browser go <url>")
            }
            report(try await robot.perform(.navigateBrowser(url: url, tab: nil), taskID: nil))

        case "activate":
            guard let id = positional.dropFirst().first, let tab = Self.parseTab(id) else {
                throw CLIError.usage("airobot browser activate w1t2")
            }
            report(try await robot.perform(.activateBrowserTab(tab), taskID: nil))

        case "close":
            guard let id = positional.dropFirst().first, let tab = Self.parseTab(id) else {
                throw CLIError.usage("airobot browser close w1t2")
            }
            report(try await robot.perform(.closeBrowserTab(tab), taskID: nil))

        default:
            throw CLIError.usage("airobot browser <access|tabs|page|open URL|go URL|activate ID|close ID>")
        }
        finish()
    }

    // MARK: - terminal

static func terminalCommand(_ session: RobotSession, _ arguments: Arguments) async throws {
        let robot = session.robot
        let positional = arguments.positional
        let subcommand = positional.first ?? "list"
        let name = TerminalSessionID(arguments.flag("session") ?? "default")

        switch subcommand {
        case "list":
            let sessions = try await robot.listTerminals()
            guard !sessions.isEmpty else {
                print(Style.dim("no open terminal sessions"))
                return
            }
            print(pad("SESSION", 20) + pad("SHELL", 22) + pad("PID", 9) + pad("STATE", 10) + "OUTPUT")
            for session in sessions.sorted(by: { $0.id.rawValue < $1.id.rawValue }) {
                let state = session.isRunning
                    ? Style.green("running")
                    : Style.dim("exited \(session.exitStatus.map(String.init) ?? "?")")
                print(pad(session.id.rawValue, 20) + pad(session.shell, 22)
                    + pad("\(session.processIdentifier)", 9) + pad(state, 10)
                    + "\(session.totalOutputBytes) bytes")
            }

        case "open":
            var options = TerminalSessionOptions()
            if let shell = arguments.flag("shell") { options.shell = shell }
            if let cwd = arguments.flag("cwd") { options.workingDirectory = cwd }
            report(try await robot.perform(.openTerminal(session: name, options: options), taskID: nil))

        case "run", "send":
            let text = positional.dropFirst().joined(separator: " ")
            guard !text.isEmpty else { throw CLIError.usage("airobot terminal run <text> [--session NAME]") }
            let result = try await robot.perform(
                .writeTerminal(session: name, text: text, submit: !arguments.has("no-submit")),
                taskID: nil
            )
            report(result)
            if let output = result.output.textValue, !output.isEmpty {
                print(output.hasSuffix("\\n") ? output : output + "\\n", terminator: "")
            }

        case "read":
            let output = try await robot.readTerminal(name, since: arguments.integer("since"))
            if output.truncated {
                FileHandle.standardError.write(Data(
                    (Style.yellow("  output was dropped before this point") + "\\n").utf8
                ))
            }
            print(output.text, terminator: output.text.hasSuffix("\\n") ? "" : "\\n")
            if arguments.has("cursor") { print(Style.dim("cursor: \(output.cursor)")) }

        case "signal", "interrupt":
            let named = subcommand == "interrupt" ? "interrupt" : (positional.dropFirst().first ?? "interrupt")
            guard let signal = TerminalSignal(rawValue: named) else {
                throw CLIError.usage("unknown signal \"\(named)\" — one of \(TerminalSignal.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            report(try await robot.perform(.signalTerminal(session: name, signal: signal), taskID: nil))

        case "close":
            report(try await robot.perform(.closeTerminal(session: name), taskID: nil))

        default:
            throw CLIError.usage("airobot terminal <list|open|run|read|signal|close> [--session NAME]")
        }
        finish()
    }

    // MARK: - mouse

static func mouseCommand(_ arguments: Arguments) async throws {
        let positional = arguments.positional
        switch positional.first {
        case "click":
            // A real click through the window server — indistinguishable from a hand on the
            // mouse. This is the tier below AX: some controls (Chrome's own security menu
            // items, canvas apps, JS-driven links) ignore or distrust scripted activation,
            // and the answer the robot's escalation ladder gives is not "a human must do it";
            // it is this.
            guard positional.count >= 3,
                  let x = Double(positional[1]), let y = Double(positional[2]) else {
                throw CLIError.usage("airobot mouse click <x> <y> [--double] [--right]")
            }
            try await InputSynthesizer().click(
                at: RobotPoint(x: x, y: y),
                button: arguments.has("right") ? .right : .left,
                clickCount: arguments.has("double") ? 2 : 1
            )
            print("clicked \(Int(x)),\(Int(y))")

        case "move":
            // Hover. Submenus open on hover, not click — driving a menu tree by real input means
            // moving over each parent to reveal its children, then clicking the leaf.
            guard positional.count >= 3,
                  let x = Double(positional[1]), let y = Double(positional[2]) else {
                throw CLIError.usage("airobot mouse move <x> <y>")
            }
            try InputSynthesizer().moveMouse(to: RobotPoint(x: x, y: y))
            print("moved \(Int(x)),\(Int(y))")

        default:
            let point = InputSynthesizer().mouseLocation()
            if arguments.has("json") {
                try printJSON(point)
                return
            }
            print("\(Int(point.x)),\(Int(point.y))")
        }
    }

    // MARK: - Formatting helpers

static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? String(text.prefix(width - 1)) + " " : text + String(repeating: " ", count: width - text.count)
    }

private static func readSecretLine() -> String? {
        let descriptor = FileHandle.standardInput.fileDescriptor
        guard isatty(descriptor) == 1 else { return readLine(strippingNewline: true) }

        var original = termios()
        guard tcgetattr(descriptor, &original) == 0 else { return readLine(strippingNewline: true) }
        var quiet = original
        quiet.c_lflag &= ~tcflag_t(ECHO)
        tcsetattr(descriptor, TCSAFLUSH, &quiet)
        defer {
            tcsetattr(descriptor, TCSAFLUSH, &original)
            FileHandle.standardError.write(Data("\n".utf8))
        }
        return readLine(strippingNewline: true)
    }

/// `w1t2` — the form `airobot browser tabs` prints.
    static func parseTab(_ text: String) -> BrowserTabID? {
        let parts = text.lowercased().dropFirst().split(separator: "t")
        guard parts.count == 2, let window = Int(parts[0]), let tab = Int(parts[1]) else { return nil }
        return BrowserTabID(windowIndex: window, tabIndex: tab)
    }

    /// A rect as a person reads it in the tree: "237,446 209x30".
    static func describe(frame: RobotRect?) -> String {
        guard let frame else { return "no frame" }
        return "\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.size.width))x\(Int(frame.size.height))"
    }

    // MARK: - play

static func playCommand(_ robot: any RobotControlling, _ arguments: Arguments) async throws {
        let seconds = arguments.double("seconds") ?? 15
        let policy = arguments.flag("policy") ?? "chase-and-click"
        let rate = arguments.integer("rate") ?? 15

        // The region is the focused window, resolved now: a grant has to name where input may go,
        // and "wherever the focused window happens to be later" is not a bound.
        let state = try await robot.observe(.applicationsAndWindows)
        guard let windowID = state.focusedWindow, let window = state.windows[windowID],
              let region = window.frame else {
            throw CLIError.usage("no focused window to drive")
        }

        let grant = VisualControlGrant(
            region: region,
            maximumSeconds: seconds,
            maximumActionsPerSecond: rate,
            allowedKeys: (arguments.flag("keys") ?? "").split(separator: ",").map(String.init),
            allowsClicking: !arguments.has("no-click"),
            describedTarget: "window \"\(window.title ?? "untitled")\""
        )

        print(Style.dim("grant: \(grant.describedText)"))
        report(try await robot.perform(.beginVisualControl(grant: grant, policy: policy), taskID: nil))
        finish()
    }
}
