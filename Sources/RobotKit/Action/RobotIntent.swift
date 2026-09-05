import Foundation

/// What the robot has been asked to accomplish, stated without reference to how.
///
/// This is the boundary the spec draws: planners, skills and the reasoning gateway all speak
/// intents, and only the action engine knows that "press Continue" might resolve to an
/// accessibility action, an adapter call, or — as a last resort — a synthesized click.
///
/// The set is deliberately small. Growing it is cheap; shrinking a public surface after skills
/// have been persisted against it is not.
public enum RobotIntent: Sendable, Hashable {
    // MARK: Application lifecycle
    case launchApplication(ApplicationSelector)
    case focusApplication(ApplicationSelector)
    case quitApplication(ApplicationSelector, force: Bool)
    case hideApplication(ApplicationSelector)

    // MARK: Documents & navigation
    case openFile(path: String, application: ApplicationSelector?)
    case openURL(String, application: ApplicationSelector?)

    // MARK: UI interaction
    case press(ElementQuery)
    case setText(ElementQuery, text: String)
    case clearText(ElementQuery)
    case select(ElementQuery)
    case focusElement(ElementQuery)
    case scroll(ElementQuery?, direction: ScrollDirection, amount: Int)

    // MARK: Raw input (last-resort tier; still expressed as an intent so it is logged and gated)
    case typeText(String)
    case pressKey(KeyStroke)
    /// A click at an exact screen point — for a surface with no structure to name: a game
    /// canvas, a custom-drawn control. `clicks` is 1 for a tap, 2 for a double-click.
    case pointerClick(x: Double, y: Double, clicks: Int)
    /// A press-drag-release from one point to another over `seconds` — the gesture a rope pull,
    /// a slider, or a swipe is made of.
    case pointerDrag(fromX: Double, fromY: Double, toX: Double, toY: Double, seconds: Double)

    // MARK: Process
    case runCommand(ShellCommand)

    // MARK: Project-level, resolved by adapters
    case openProject(path: String, editor: ApplicationSelector?)
    case runProject(path: String)
    case buildProject(path: String)
    /// Run a project's tests and report which ones failed.
    ///
    /// Distinct from `runCommand` with a test command in it: this one knows what a test run *is*,
    /// so the result carries the failures rather than a wall of console output.
    case testProject(path: String)

    // MARK: Simulator
    /// Drive an iOS simulator through `simctl`. See `SimulatorAction`.
    case simulator(SimulatorAction)

    // MARK: Browser
    /// Point a tab at a URL. Distinct from `openURL`, which opens a *new* tab.
    case navigateBrowser(url: String, tab: BrowserTabID?)
    case activateBrowserTab(BrowserTabID)
    case closeBrowserTab(BrowserTabID)

    // MARK: Visual control
    /// Drive an application from pixels for a bounded time, under a named local policy.
    ///
    /// The unit of approval is the *session*, not the action: a frame-rate loop cannot ask about
    /// each click, so it asks once about a clearly-described, bounded, revocable grant. The policy
    /// is named rather than supplied, because a policy is code that runs on this machine — it is
    /// not something a caller, or a model, gets to define.
    case beginVisualControl(grant: VisualControlGrant, policy: String)

    // MARK: Menus
    /// Choose a menu item by its path: `["File", "Export…"]`.
    ///
    /// A path rather than an element query, because a menu is a tree the robot must not
    /// materialise. Walking every descendant of an application's menu bar means thousands of
    /// nodes for something like Xcode, none of which are on screen; resolving one path touches
    /// only the items along it.
    case selectMenuItem(application: ApplicationSelector, path: [String])

    // MARK: Terminal sessions
    /// Open a shell that stays open between actions. See `TerminalSessionID`.
    case openTerminal(session: TerminalSessionID, options: TerminalSessionOptions)
    /// Type into an open session. `submit` appends a newline — the difference between filling in
    /// a prompt and answering it.
    case writeTerminal(session: TerminalSessionID, text: String, submit: Bool)
    /// Send a signal by its conventional key: "interrupt" (^C), "eof" (^D), "quit" (^\).
    case signalTerminal(session: TerminalSessionID, signal: TerminalSignal)
    case closeTerminal(session: TerminalSessionID)

    // MARK: Synchronization
    case waitFor(StateCondition, timeout: TimeInterval)
    case verify(StateCondition)
    case observe(ObserveScope)

    public var describedText: String {
        switch self {
        case .launchApplication(let s): return "launch \(s)"
        case .focusApplication(let s): return "focus \(s)"
        case .quitApplication(let s, let force): return "\(force ? "force-quit" : "quit") \(s)"
        case .hideApplication(let s): return "hide \(s)"
        case .openFile(let p, let a): return "open file \(p)\(a.map { " with \($0)" } ?? "")"
        case .openURL(let u, let a): return "open url \(u)\(a.map { " with \($0)" } ?? "")"
        case .press(let q): return "press \(q.describedText)"
        case .setText(let q, let t): return "set text of \(q.describedText) to \"\(t.redactedPreview)\""
        case .clearText(let q): return "clear text of \(q.describedText)"
        case .select(let q): return "select \(q.describedText)"
        case .focusElement(let q): return "focus element \(q.describedText)"
        case .scroll(let q, let d, let n): return "scroll \(d) x\(n)\(q.map { " in \($0.describedText)" } ?? "")"
        case .typeText(let t): return "type \"\(t.redactedPreview)\""
        case .pressKey(let k): return "key \(k.describedText)"
        case .pointerClick(let x, let y, let n):
            return "click at \(Int(x)),\(Int(y))\(n > 1 ? " x\(n)" : "")"
        case .pointerDrag(let fx, let fy, let tx, let ty, _):
            return "drag \(Int(fx)),\(Int(fy)) → \(Int(tx)),\(Int(ty))"
        case .runCommand(let c): return "run `\(c.describedText)`"
        case .openProject(let p, _): return "open project \(p)"
        case .runProject(let p): return "run project \(p)"
        case .buildProject(let p): return "build project \(p)"
        case .testProject(let p): return "test project \(p)"
        case .simulator(let action): return "simulator: \(action.describedText)"
        case .navigateBrowser(let url, let tab):
            return "navigate \(tab.map { "tab \($0)" } ?? "the active tab") to \(url)"
        case .activateBrowserTab(let tab): return "activate browser tab \(tab)"
        case .closeBrowserTab(let tab): return "close browser tab \(tab)"
        case .beginVisualControl(let grant, let policy):
            return "visual control [\(policy)]: \(grant.describedText)"
        case .selectMenuItem(let app, let path):
            return "menu \(path.joined(separator: " → ")) in \(app)"
        case .openTerminal(let s, let o): return "open terminal \(s) (\(o.shell))"
        case .writeTerminal(let s, let t, let submit):
            return "write to terminal \(s): \"\(t.redactedPreview)\"\(submit ? " ⏎" : "")"
        case .signalTerminal(let s, let signal): return "send \(signal) to terminal \(s)"
        case .closeTerminal(let s): return "close terminal \(s)"
        case .waitFor(let c, let t): return "wait for \(c.describedText) (<= \(Int(t))s)"
        case .verify(let c): return "verify \(c.describedText)"
        case .observe(let scope): return "observe \(scope)"
        }
    }

    /// How much damage this could do if it goes wrong.
    ///
    /// Deliberately conservative and computed from the intent alone, so the approval gate can
    /// run *before* anything resolves an element or touches the system. Executors may raise a
    /// risk further once they know specifics (a shell command is classified by inspecting it),
    /// but they may never lower it.
    /// Whether this intent only looks at the machine.
    ///
    /// Observational intents are exempt from re-validation before execution: there is no target
    /// to act on, so there is nothing for the screen to change out from under.
    public var isObservational: Bool {
        switch self {
        case .observe, .verify, .waitFor: return true
        default: return false
        }
    }

    public var riskLevel: RiskLevel {
        switch self {
        case .observe, .verify, .waitFor, .focusApplication, .focusElement, .hideApplication, .scroll:
            return .low
        case .launchApplication, .openFile, .openURL, .openProject, .select:
            return .low
        case .press, .setText, .clearText, .typeText, .pressKey, .buildProject, .runProject,
             .testProject, .pointerClick, .pointerDrag:
            return .medium
        case .quitApplication(_, let force):
            return force ? .high : .medium
        case .runCommand(let command):
            return command.inferredRisk
        case .simulator(let action):
            return action.riskLevel
        case .navigateBrowser:
            // Following a link is how the web works, and a page can be closed again. It is not
            // free — a URL can act — but it is the same risk as `openURL`, which is `.low`.
            return .low
        case .activateBrowserTab:
            return .low
        case .closeBrowserTab:
            // Closing a tab can lose typed-in work that nothing else holds.
            return .medium
        case .beginVisualControl:
            // Synthesizing mouse and keyboard into an application at frame rate, from targets
            // inferred from pixels. High whatever the grant says, and never auto-approved.
            return .high
        case .selectMenuItem:
            // Pressing a menu item is a press. The executor raises this once it knows which item
            // it resolved to — "Move to Trash" and "Zoom" are not the same action.
            return .medium
        case .openTerminal:
            // Opening a shell does nothing by itself. What is typed into it is classified when
            // it is typed.
            return .medium
        case .writeTerminal(_, let text, let submit):
            // Text that is not submitted is sitting on a line, not running. Still not free —
            // a prompt may be waiting for a single keypress — but not the command's own risk.
            return submit ? max(.medium, TerminalInputRisk.risk(of: text)) : .medium
        case .signalTerminal:
            return .medium
        case .closeTerminal:
            return .medium
        }
    }
}

/// The control characters worth having a name for.
public enum TerminalSignal: String, Sendable, Codable, Hashable, CaseIterable, CustomStringConvertible {
    /// ^C — stop what is running.
    case interrupt
    /// ^D — end of input, which usually ends the shell too.
    case endOfFile
    /// ^\ — quit with a core dump.
    case quit
    /// ^Z — suspend.
    case suspend

    public var controlCharacter: UInt8 {
        switch self {
        case .interrupt: return 0x03
        case .endOfFile: return 0x04
        case .quit: return 0x1C
        case .suspend: return 0x1A
        }
    }

    public var description: String { rawValue }
}

public enum ScrollDirection: String, Sendable, Codable, Hashable {
    case up, down, left, right
}

/// What to (re)observe. Scoped, because reading a full accessibility tree for every app on the
/// system takes seconds and is almost never what is needed.
public enum ObserveScope: Sendable, Hashable, CustomStringConvertible {
    /// Applications and windows only — no element trees. Cheap; this is the default heartbeat.
    case applicationsAndWindows
    /// Full element tree for the frontmost application's focused window.
    case frontmostWindow
    /// Window list for one application — no element trees. The targeted counterpart to
    /// `applicationsAndWindows`: answers "what windows does Notes have" without walking Notes'
    /// element tree, or any other application's.
    case applicationWindows(ApplicationSelector)
    /// Full element tree for every window of one application.
    case application(ApplicationSelector)
    /// One specific window.
    case window(WindowID)

    public var description: String {
        switch self {
        case .applicationsAndWindows: return "apps+windows"
        case .frontmostWindow: return "frontmost window"
        case .applicationWindows(let s): return "windows of \(s)"
        case .application(let s): return "application \(s)"
        case .window(let w): return "window \(w)"
        }
    }
}

/// A key chord, e.g. cmd+shift+p.
public struct KeyStroke: Sendable, Codable, Hashable {
    public var key: String
    public var modifiers: Set<KeyModifier>

    public init(key: String, modifiers: Set<KeyModifier> = []) {
        self.key = key
        self.modifiers = modifiers
    }

    /// `{"key":"return"}` is a complete keystroke. Synthesized decoding would demand
    /// `modifiers` as well.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)
        modifiers = try container.decode(Set<KeyModifier>.self, forKey: .modifiers, default: [])
    }

    public var describedText: String {
        (modifiers.sorted { $0.rawValue < $1.rawValue }.map(\.rawValue) + [key]).joined(separator: "+")
    }

    /// Parse "cmd+shift+p", "ctrl+c", "return".
    public static func parse(_ text: String) -> KeyStroke? {
        let parts = text.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard let key = parts.last, !key.isEmpty else { return nil }
        var modifiers: Set<KeyModifier> = []
        for part in parts.dropLast() {
            guard let modifier = KeyModifier(alias: part) else { return nil }
            modifiers.insert(modifier)
        }
        return KeyStroke(key: key, modifiers: modifiers)
    }
}

public enum KeyModifier: String, Sendable, Codable, Hashable, CaseIterable {
    case command, shift, option, control, function

    public init?(alias: String) {
        switch alias.lowercased() {
        case "cmd", "command", "meta", "super": self = .command
        case "shift": self = .shift
        case "opt", "option", "alt": self = .option
        case "ctrl", "control": self = .control
        case "fn", "function": self = .function
        default: return nil
        }
    }
}

/// A command to run as a child process.
///
/// Argument vector rather than a string by default, so nothing has to be quoted and nothing can
/// be injected. `useShell` exists because some real commands genuinely need a shell (pipes,
/// globs, `&&`) — but it is opt-in and it raises the inferred risk.
public struct ShellCommand: Sendable, Codable, Hashable {
    public var executable: String
    public var arguments: [String]
    public var workingDirectory: String?
    /// Variables to set for this command, on top of whatever the policy allows through.
    public var environment: [String: String]
    /// What the command inherits from the robot's own environment.
    ///
    /// Credentials are not inherited by default: a command the robot runs — including one a model
    /// proposed — has no business receiving the user's API tokens unless something asked for them
    /// by name. See `EnvironmentPolicy`.
    public var environmentPolicy: EnvironmentPolicy
    public var timeout: TimeInterval
    public var useShell: Bool

    public init(
        executable: String,
        arguments: [String] = [],
        workingDirectory: String? = nil,
        environment: [String: String] = [:],
        environmentPolicy: EnvironmentPolicy = .default,
        timeout: TimeInterval = 120,
        useShell: Bool = false
    ) {
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.environmentPolicy = environmentPolicy
        self.timeout = timeout
        self.useShell = useShell
    }

    /// Written out because synthesized decoding ignores initializer defaults.
    ///
    /// Only `executable` is genuinely required. A client in another language should be able to
    /// send `{"executable":"/usr/bin/true"}` and mean it — demanding five more fields it has no
    /// opinion about is the Swift compiler's shape leaking into the contract.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        executable = try container.decode(String.self, forKey: .executable)
        arguments = try container.decodeIfPresent([String].self, forKey: .arguments) ?? []
        workingDirectory = try container.decodeIfPresent(String.self, forKey: .workingDirectory)
        environment = try container.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        // A client that says nothing about credentials does not get them. The permissive value
        // has to be asked for, over a protocol where asking is visible in the audit log.
        environmentPolicy = try container.decodeIfPresent(EnvironmentPolicy.self, forKey: .environmentPolicy)
            ?? .default
        timeout = try container.decodeIfPresent(TimeInterval.self, forKey: .timeout) ?? 120
        useShell = try container.decodeIfPresent(Bool.self, forKey: .useShell) ?? false
    }

    /// Build a command that runs `line` through a login shell.
    public static func shell(_ line: String, workingDirectory: String? = nil, timeout: TimeInterval = 120) -> ShellCommand {
        ShellCommand(
            executable: "/bin/zsh",
            arguments: ["-lc", line],
            workingDirectory: workingDirectory,
            timeout: timeout,
            useShell: true
        )
    }

    public var describedText: String {
        useShell ? (arguments.last ?? executable) : ([executable] + arguments).joined(separator: " ")
    }

    /// Static risk classification of a command line.
    ///
    /// This is a safety net, not a sandbox: pattern-matching a command string cannot be
    /// exhaustive, and it is not the mechanism that keeps the system safe — the approval policy
    /// is. What it does is make sure the *obviously* destructive shapes never slip through as
    /// "medium" and get auto-approved by a permissive policy.
    public var inferredRisk: RiskLevel {
        let line = describedText.lowercased()

        let critical = [
            "rm -rf /", "mkfs", "diskutil erase", "dd if=", "shutdown", "reboot",
            "csrutil", "spctl --master-disable", "security delete-keychain",
            ":(){:|:&};:", "chown -r /", "chmod -r 777 /",
        ]
        if critical.contains(where: line.contains) { return .critical }

        let high = [
            "rm -rf", "rm -r", "sudo", "killall", "kill -9", "git push --force", "git reset --hard",
            "npm publish", "pod trunk push", "curl", "wget", "ssh ", "scp ", "defaults write",
            "launchctl", "pkill", "> /dev/", "truncate",
        ]
        if high.contains(where: line.contains) { return .high }

        let readOnly = [
            "ls", "pwd", "echo", "cat", "which", "whoami", "date", "git status", "git log",
            "git diff", "xcrun simctl list", "xcodebuild -list", "sw_vers", "uname", "env",
        ]
        if readOnly.contains(where: { line == $0 || line.hasPrefix($0 + " ") }) { return .low }

        return .medium
    }
}

extension String {
    /// A preview safe to put in a log line: truncated, and blanked entirely if it looks like a
    /// secret. Typing a password into a field must not leave that password in the action log.
    var redactedPreview: String {
        let looksSensitive = count >= 8 && !contains(" ") && rangeOfCharacter(from: .decimalDigits) != nil
            && rangeOfCharacter(from: CharacterSet.uppercaseLetters) != nil
        if looksSensitive { return "<redacted \(count) chars>" }
        if count <= 40 { return self }
        return String(prefix(37)) + "..."
    }
}

// MARK: - ObserveScope wire form

extension ObserveScope: Codable {

    /// `"applicationsAndWindows"`, `"frontmostWindow"`, `{"application": …}`, `{"window": "…"}`.
    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .applicationsAndWindows:
            var container = encoder.singleValueContainer()
            try container.encode("applicationsAndWindows")
        case .frontmostWindow:
            var container = encoder.singleValueContainer()
            try container.encode("frontmostWindow")
        case .applicationWindows(let selector):
            var container = encoder.container(keyedBy: AnyCodingKey.self)
            try container.encode(selector, forKey: AnyCodingKey(stringValue: "applicationWindows"))
        case .application(let selector):
            var container = encoder.container(keyedBy: AnyCodingKey.self)
            try container.encode(selector, forKey: AnyCodingKey(stringValue: "application"))
        case .window(let id):
            var container = encoder.container(keyedBy: AnyCodingKey.self)
            try container.encode(id, forKey: AnyCodingKey(stringValue: "window"))
        }
    }

    public init(from decoder: any Decoder) throws {
        if let container = try? decoder.singleValueContainer(),
           let name = try? container.decode(String.self) {
            switch name {
            case "applicationsAndWindows": self = .applicationsAndWindows; return
            case "frontmostWindow": self = .frontmostWindow; return
            default:
                throw DecodingError.dataCorrupted(DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "unknown observe scope \"\(name)\""
                ))
            }
        }

        let (name, container, key) = try WireCoding.legacyCase(decoder)
        switch name {
        case "applicationWindows":
            if let selector = try? container.decode(ApplicationSelector.self, forKey: key) {
                self = .applicationWindows(selector)
            } else {
                self = .applicationWindows(
                    try WireCoding.legacyPayload(ApplicationSelector.self, from: container, key: key)
                )
            }
        case "application":
            // Current form carries the selector directly; the legacy form nests it under `_0`.
            if let selector = try? container.decode(ApplicationSelector.self, forKey: key) {
                self = .application(selector)
            } else {
                self = .application(try WireCoding.legacyPayload(ApplicationSelector.self, from: container, key: key))
            }
        case "window":
            if let id = try? container.decode(WindowID.self, forKey: key) {
                self = .window(id)
            } else {
                self = .window(try WireCoding.legacyPayload(WindowID.self, from: container, key: key))
            }
        case "applicationsAndWindows":
            self = .applicationsAndWindows
        case "frontmostWindow":
            self = .frontmostWindow
        default:
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "unknown observe scope \"\(name)\""
            ))
        }
    }
}
