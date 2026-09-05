import Foundation

// MARK: - RobotIntent wire form

extension RobotIntent: Codable {

    /// A flat, discriminated object: `{"intent":"press","query":{…}}`.
    ///
    /// The synthesized form would be `{"press":{"_0":{…}}}`, where `_0` is a compiler-generated
    /// label. An intent is the most-written value in the whole protocol — every action, every
    /// skill step, every proposal an external model returns — so it is the one shape that most
    /// needs to be obvious to someone writing a client by hand.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: AnyCodingKey.self)

        switch self {
        case .launchApplication(let application):
            try container.put("launchApplication", "intent")
            try container.put(application, "application")
        case .focusApplication(let application):
            try container.put("focusApplication", "intent")
            try container.put(application, "application")
        case .quitApplication(let application, let force):
            try container.put("quitApplication", "intent")
            try container.put(application, "application")
            try container.put(force, "force")
        case .hideApplication(let application):
            try container.put("hideApplication", "intent")
            try container.put(application, "application")

        case .openFile(let path, let application):
            try container.put("openFile", "intent")
            try container.put(path, "path")
            try container.putIfPresent(application, "application")
        case .openURL(let url, let application):
            try container.put("openURL", "intent")
            try container.put(url, "url")
            try container.putIfPresent(application, "application")

        case .press(let query):
            try container.put("press", "intent")
            try container.put(query, "query")
        case .setText(let query, let text):
            try container.put("setText", "intent")
            try container.put(query, "query")
            try container.put(text, "text")
        case .clearText(let query):
            try container.put("clearText", "intent")
            try container.put(query, "query")
        case .select(let query):
            try container.put("select", "intent")
            try container.put(query, "query")
        case .focusElement(let query):
            try container.put("focusElement", "intent")
            try container.put(query, "query")
        case .scroll(let query, let direction, let amount):
            try container.put("scroll", "intent")
            try container.putIfPresent(query, "query")
            try container.put(direction, "direction")
            try container.put(amount, "amount")

        case .typeText(let text):
            try container.put("typeText", "intent")
            try container.put(text, "text")
        case .pressKey(let stroke):
            try container.put("pressKey", "intent")
            try container.put(stroke, "key")

        case .runCommand(let command):
            try container.put("runCommand", "intent")
            try container.put(command, "command")

        case .pointerClick(let x, let y, let clicks):
            try container.put("pointerClick", "intent")
            try container.put(x, "x"); try container.put(y, "y"); try container.put(clicks, "clicks")
        case .pointerDrag(let fx, let fy, let tx, let ty, let seconds):
            try container.put("pointerDrag", "intent")
            try container.put(fx, "fromX"); try container.put(fy, "fromY")
            try container.put(tx, "toX"); try container.put(ty, "toY")
            try container.put(seconds, "seconds")

        case .simulator(let action):
            try container.put("simulator", "intent")
            try container.put(action, "action")

        case .navigateBrowser(let url, let tab):
            try container.put("navigateBrowser", "intent")
            try container.put(url, "url")
            try container.putIfPresent(tab, "tab")
        case .activateBrowserTab(let tab):
            try container.put("activateBrowserTab", "intent")
            try container.put(tab, "tab")
        case .closeBrowserTab(let tab):
            try container.put("closeBrowserTab", "intent")
            try container.put(tab, "tab")

        case .beginVisualControl(let grant, let policy):
            try container.put("beginVisualControl", "intent")
            try container.put(grant, "grant")
            try container.put(policy, "policy")

        case .selectMenuItem(let application, let path):
            try container.put("selectMenuItem", "intent")
            try container.put(application, "application")
            try container.put(path, "path")

        case .openTerminal(let session, let options):
            try container.put("openTerminal", "intent")
            try container.put(session, "session")
            try container.put(options, "options")
        case .writeTerminal(let session, let text, let submit):
            try container.put("writeTerminal", "intent")
            try container.put(session, "session")
            try container.put(text, "text")
            try container.put(submit, "submit")
        case .signalTerminal(let session, let signal):
            try container.put("signalTerminal", "intent")
            try container.put(session, "session")
            try container.put(signal, "signal")
        case .closeTerminal(let session):
            try container.put("closeTerminal", "intent")
            try container.put(session, "session")

        case .openProject(let path, let editor):
            try container.put("openProject", "intent")
            try container.put(path, "path")
            try container.putIfPresent(editor, "editor")
        case .runProject(let path):
            try container.put("runProject", "intent")
            try container.put(path, "path")
        case .testProject(let path):
            try container.put("testProject", "intent")
            try container.put(path, "path")
        case .buildProject(let path):
            try container.put("buildProject", "intent")
            try container.put(path, "path")

        case .waitFor(let condition, let timeout):
            try container.put("waitFor", "intent")
            try container.put(condition, "condition")
            try container.put(timeout, "timeout")
        case .verify(let condition):
            try container.put("verify", "intent")
            try container.put(condition, "condition")
        case .observe(let scope):
            try container.put("observe", "intent")
            try container.put(scope, "scope")
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: AnyCodingKey.self)

        guard let name = container.tag("intent") else {
            // No discriminator: a value persisted before this change.
            self = try RobotIntent(legacyFrom: decoder)
            return
        }

        switch name {
        case "launchApplication":
            self = .launchApplication(try container.required(ApplicationSelector.self, "application"))
        case "focusApplication":
            self = .focusApplication(try container.required(ApplicationSelector.self, "application"))
        case "quitApplication":
            self = .quitApplication(
                try container.required(ApplicationSelector.self, "application"),
                force: try container.optional(Bool.self, "force") ?? false
            )
        case "hideApplication":
            self = .hideApplication(try container.required(ApplicationSelector.self, "application"))

        case "openFile":
            self = .openFile(
                path: try container.required(String.self, "path"),
                application: try container.optional(ApplicationSelector.self, "application")
            )
        case "openURL":
            self = .openURL(
                try container.required(String.self, "url"),
                application: try container.optional(ApplicationSelector.self, "application")
            )

        case "press":
            self = .press(try container.required(ElementQuery.self, "query"))
        case "setText":
            self = .setText(
                try container.required(ElementQuery.self, "query"),
                text: try container.required(String.self, "text")
            )
        case "clearText":
            self = .clearText(try container.required(ElementQuery.self, "query"))
        case "select":
            self = .select(try container.required(ElementQuery.self, "query"))
        case "focusElement":
            self = .focusElement(try container.required(ElementQuery.self, "query"))
        case "scroll":
            self = .scroll(
                try container.optional(ElementQuery.self, "query"),
                direction: try container.optional(ScrollDirection.self, "direction") ?? .down,
                amount: try container.optional(Int.self, "amount") ?? 3
            )

        case "typeText":
            self = .typeText(try container.required(String.self, "text"))
        case "pressKey":
            self = .pressKey(try container.required(KeyStroke.self, "key"))
        case "pointerClick":
            self = .pointerClick(x: try container.required(Double.self, "x"),
                                 y: try container.required(Double.self, "y"),
                                 clicks: try container.required(Int.self, "clicks"))
        case "pointerDrag":
            self = .pointerDrag(fromX: try container.required(Double.self, "fromX"),
                                fromY: try container.required(Double.self, "fromY"),
                                toX: try container.required(Double.self, "toX"),
                                toY: try container.required(Double.self, "toY"),
                                seconds: try container.required(Double.self, "seconds"))

        case "runCommand":
            self = .runCommand(try container.required(ShellCommand.self, "command"))
        case "simulator":
            self = .simulator(try container.required(SimulatorAction.self, "action"))
        case "navigateBrowser":
            self = .navigateBrowser(
                url: try container.required(String.self, "url"),
                tab: try container.optional(BrowserTabID.self, "tab")
            )
        case "activateBrowserTab":
            self = .activateBrowserTab(try container.required(BrowserTabID.self, "tab"))
        case "closeBrowserTab":
            self = .closeBrowserTab(try container.required(BrowserTabID.self, "tab"))
        case "beginVisualControl":
            self = .beginVisualControl(
                grant: try container.required(VisualControlGrant.self, "grant"),
                policy: try container.optional(String.self, "policy") ?? "observe"
            )
        case "selectMenuItem":
            self = .selectMenuItem(
                application: try container.required(ApplicationSelector.self, "application"),
                path: try container.required([String].self, "path")
            )
        case "openTerminal":
            self = .openTerminal(
                session: try container.required(TerminalSessionID.self, "session"),
                options: try container.optional(TerminalSessionOptions.self, "options")
                    ?? TerminalSessionOptions()
            )
        case "writeTerminal":
            self = .writeTerminal(
                session: try container.required(TerminalSessionID.self, "session"),
                text: try container.required(String.self, "text"),
                // Defaulting to true because "type this and run it" is what almost every caller
                // means; a caller filling in a prompt says so explicitly.
                submit: try container.optional(Bool.self, "submit") ?? true
            )
        case "signalTerminal":
            self = .signalTerminal(
                session: try container.required(TerminalSessionID.self, "session"),
                signal: try container.optional(TerminalSignal.self, "signal") ?? .interrupt
            )
        case "closeTerminal":
            self = .closeTerminal(session: try container.required(TerminalSessionID.self, "session"))

        case "openProject":
            self = .openProject(
                path: try container.required(String.self, "path"),
                editor: try container.optional(ApplicationSelector.self, "editor")
            )
        case "runProject":
            self = .runProject(path: try container.required(String.self, "path"))
        case "buildProject":
            self = .buildProject(path: try container.required(String.self, "path"))
        case "testProject":
            self = .testProject(path: try container.required(String.self, "path"))

        case "waitFor":
            self = .waitFor(
                try container.required(StateCondition.self, "condition"),
                timeout: try container.optional(TimeInterval.self, "timeout") ?? 30
            )
        case "verify":
            self = .verify(try container.required(StateCondition.self, "condition"))
        case "observe":
            self = .observe(try container.optional(ObserveScope.self, "scope") ?? .frontmostWindow)

        default:
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "unknown intent \"\(name)\""
            ))
        }
    }

    /// Decode the synthesized shape, so skills stored before this change still load.
    private init(legacyFrom decoder: any Decoder) throws {
        let (name, body) = try WireCoding.legacyBody(decoder)

        switch name {
        case "launchApplication":
            self = .launchApplication(try WireCoding.legacyField(ApplicationSelector.self, body, "_0"))
        case "focusApplication":
            self = .focusApplication(try WireCoding.legacyField(ApplicationSelector.self, body, "_0"))
        case "quitApplication":
            self = .quitApplication(
                try WireCoding.legacyField(ApplicationSelector.self, body, "_0"),
                force: WireCoding.legacyOptionalField(Bool.self, body, "force") ?? false
            )
        case "hideApplication":
            self = .hideApplication(try WireCoding.legacyField(ApplicationSelector.self, body, "_0"))
        case "openFile":
            self = .openFile(
                path: try WireCoding.legacyField(String.self, body, "path"),
                application: WireCoding.legacyOptionalField(ApplicationSelector.self, body, "application")
            )
        case "openURL":
            self = .openURL(
                try WireCoding.legacyField(String.self, body, "_0"),
                application: WireCoding.legacyOptionalField(ApplicationSelector.self, body, "application")
            )
        case "press":
            self = .press(try WireCoding.legacyField(ElementQuery.self, body, "_0"))
        case "setText":
            self = .setText(
                try WireCoding.legacyField(ElementQuery.self, body, "_0"),
                text: try WireCoding.legacyField(String.self, body, "text")
            )
        case "clearText":
            self = .clearText(try WireCoding.legacyField(ElementQuery.self, body, "_0"))
        case "select":
            self = .select(try WireCoding.legacyField(ElementQuery.self, body, "_0"))
        case "focusElement":
            self = .focusElement(try WireCoding.legacyField(ElementQuery.self, body, "_0"))
        case "scroll":
            self = .scroll(
                WireCoding.legacyOptionalField(ElementQuery.self, body, "_0"),
                direction: WireCoding.legacyOptionalField(ScrollDirection.self, body, "direction") ?? .down,
                amount: WireCoding.legacyOptionalField(Int.self, body, "amount") ?? 3
            )
        case "typeText":
            self = .typeText(try WireCoding.legacyField(String.self, body, "_0"))
        case "pressKey":
            self = .pressKey(try WireCoding.legacyField(KeyStroke.self, body, "_0"))
        case "runCommand":
            self = .runCommand(try WireCoding.legacyField(ShellCommand.self, body, "_0"))
        case "openProject":
            self = .openProject(
                path: try WireCoding.legacyField(String.self, body, "path"),
                editor: WireCoding.legacyOptionalField(ApplicationSelector.self, body, "editor")
            )
        case "runProject":
            self = .runProject(path: try WireCoding.legacyField(String.self, body, "path"))
        case "buildProject":
            self = .buildProject(path: try WireCoding.legacyField(String.self, body, "path"))
        case "testProject":
            self = .testProject(path: try WireCoding.legacyField(String.self, body, "path"))
        case "waitFor":
            self = .waitFor(
                try WireCoding.legacyField(StateCondition.self, body, "_0"),
                timeout: WireCoding.legacyOptionalField(TimeInterval.self, body, "timeout") ?? 30
            )
        case "verify":
            self = .verify(try WireCoding.legacyField(StateCondition.self, body, "_0"))
        case "observe":
            self = .observe(WireCoding.legacyOptionalField(ObserveScope.self, body, "_0") ?? .frontmostWindow)
        default:
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "unknown legacy intent \"\(name)\""
            ))
        }
    }
}
