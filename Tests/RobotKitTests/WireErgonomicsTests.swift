import Foundation
import Testing
@testable import RobotKit

/// The shapes a client in another language has to read and write for the M4/M5 surface.
///
/// The rule these pin down: no Swift compiler-generated label — `_0`, `_1` — appears anywhere in
/// a payload. A discriminated object with named fields is what a reader in any language expects,
/// and it is what a bridge author can write without knowing how the Swift compiler names an
/// unlabelled associated value.
@Suite("Wire ergonomics for associated-value enums")
struct WireErgonomicsTests {
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private func json<T: Codable>(_ value: T) throws -> String {
        String(data: try encoder.encode(WireErgonomicsBox(v: value)), encoding: .utf8) ?? ""
    }

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try decoder.decode(WireErgonomicsBox<T>.self, from: try encoder.encode(WireErgonomicsBox(v: value))).v
    }

    private func decode<T: Codable>(_ type: T.Type, _ text: String) throws -> T {
        try decoder.decode(WireErgonomicsBox<T>.self, from: Data(#"{"v":\#(text)}"#.utf8)).v
    }

    // MARK: RobotIntent

    @Test("An intent is a flat, discriminated object")
    func intentShape() throws {
        let text = try json(RobotIntent.press(ElementQuery(text: "Continue")))
        #expect(text.contains(#""intent":"press""#))
        #expect(text.contains(#""query""#))
        #expect(!text.contains("_0"))
    }

    @Test("Every intent round trips")
    func intentsRoundTrip() throws {
        let intents: [RobotIntent] = [
            .launchApplication(.bundleIdentifier("com.apple.Safari")),
            .focusApplication(.name("Safari")),
            .quitApplication(.frontmost, force: true),
            .hideApplication(.name("Safari")),
            .openFile(path: "/tmp/x", application: .name("TextEdit")),
            .openFile(path: "/tmp/x", application: nil),
            .openURL("https://example.com", application: nil),
            .press(ElementQuery.parse("continue button")),
            .setText(ElementQuery.parse("name field"), text: "Ada"),
            .clearText(ElementQuery(text: "name")),
            .select(ElementQuery(text: "row")),
            .focusElement(ElementQuery(text: "field")),
            .scroll(ElementQuery(text: "list"), direction: .down, amount: 5),
            .scroll(nil, direction: .up, amount: 1),
            .typeText("hello"),
            .pressKey(KeyStroke(key: "p", modifiers: [.command, .shift])),
            .runCommand(.shell("swift build")),
            .openProject(path: "/tmp", editor: .name("Cursor")),
            .runProject(path: "/tmp"),
            .buildProject(path: "/tmp"),
            .waitFor(.noModalPresented, timeout: 12),
            .verify(.elementExists(ElementQuery(text: "Done"))),
            .observe(.frontmostWindow),
        ]
        for intent in intents {
            #expect(try roundTrip(intent) == intent, "\(intent.describedText) did not round trip")
            #expect(!(try json(intent)).contains("_0"), "\(intent.describedText) leaked a synthesized label")
        }
    }

    @Test("An intent can be written by hand")
    func intentIsHandWritable() throws {
        // What a browser or editor bridge author actually types.
        let intent = try decode(RobotIntent.self, #"""
        {"intent":"setText","query":{"text":"Email","roleHints":["textField"],
         "requireEnabled":true,"requireVisible":true,"requireActionable":false,
         "minimumScore":0.55,"limit":10},"text":"ada@example.com"}
        """#)
        guard case .setText(let query, let text) = intent else {
            Issue.record("expected setText, got \(intent)")
            return
        }
        #expect(query.text == "Email")
        #expect(query.roleHints == [.textField])
        #expect(text == "ada@example.com")
    }

    @Test("The legacy intent form still decodes")
    func legacyIntentDecodes() throws {
        // The exact shape skills were persisted with before this change.
        let intent = try decode(RobotIntent.self, #"{"launchApplication":{"_0":{"name":{"_0":"Notes"}}}}"#)
        #expect(intent == .launchApplication(.name("Notes")))

        let press = try decode(RobotIntent.self, #"{"press":{"_0":{"roleHints":[{"button":{}}],"requireEnabled":true,"requireVisible":true,"requireActionable":true,"minimumScore":0.55,"limit":10,"text":"Continue"}}}"#)
        guard case .press(let query) = press else {
            Issue.record("expected press, got \(press)")
            return
        }
        #expect(query.text == "Continue")
        #expect(query.roleHints == [.button])
    }

    // MARK: StateCondition

    @Test("Conditions are discriminated objects and nest cleanly")
    func conditionShape() throws {
        let condition = StateCondition.all([
            .applicationFrontmost(.bundleIdentifier("com.example.App")),
            .not(.noModalPresented),
            .elementValueEquals(ElementQuery(text: "name"), "Ada"),
        ])
        let text = try json(condition)
        #expect(text.contains(#""condition":"all""#))
        #expect(text.contains(#""negated""#))
        #expect(!text.contains("_0"))
        #expect(try roundTrip(condition) == condition)
    }

    @Test("Every condition round trips")
    func conditionsRoundTrip() throws {
        let conditions: [StateCondition] = [
            .applicationRunning(.name("Safari")), .applicationNotRunning(.name("Safari")),
            .applicationFrontmost(.frontmost),
            .windowExists(titleContains: "Settings"), .windowFocused(titleContains: "Settings"),
            .noModalPresented, .always,
            .elementExists(ElementQuery(text: "a")), .elementNotExists(ElementQuery(text: "a")),
            .elementEnabled(ElementQuery(text: "a")), .elementFocused(ElementQuery(text: "a")),
            .elementValueEquals(ElementQuery(text: "a"), "b"),
            .elementValueContains(ElementQuery(text: "a"), "b"),
            .any([.always, .noModalPresented]), .not(.always),
        ]
        for condition in conditions {
            #expect(try roundTrip(condition) == condition, "\(condition.describedText) did not round trip")
            #expect(!(try json(condition)).contains("_0"))
        }
    }

    @Test("The legacy condition form still decodes, nesting included")
    func legacyConditionDecodes() throws {
        let condition = try decode(StateCondition.self, #"{"all":{"_0":[{"noModalPresented":{}},{"not":{"_0":{"always":{}}}}]}}"#)
        #expect(condition == .all([.noModalPresented, .not(.always)]))
    }

    // MARK: StateChange

    @Test("Every state change round trips without synthesized labels")
    func stateChangesRoundTrip() throws {
        let appID = ApplicationID(bundleIdentifier: "com.example.App")
        let windowID = WindowID(application: appID, discriminator: "n1")
        let elementID = ElementID(rawValue: "e1")
        let frame = RobotRect(x: 1, y: 2, width: 3, height: 4)

        let changes: [StateChange] = [
            .applicationLaunched(appID, name: "App"), .applicationTerminated(appID, name: "App"),
            .applicationActivated(appID, name: "App"), .applicationDeactivated(appID, name: "App"),
            .applicationHidden(appID, name: "App"), .applicationUnhidden(appID, name: "App"),
            .windowOpened(windowID, title: "Main"), .windowClosed(windowID, title: nil),
            .windowFocusChanged(windowID, previous: nil),
            .windowTitleChanged(windowID, title: "New", previous: "Old"),
            .windowMoved(windowID, frame: frame), .windowResized(windowID, frame: frame),
            .windowMinimized(windowID), .windowDeminiaturized(windowID),
            .modalPresented(windowID, title: "Confirm"), .modalDismissed(windowID, title: nil),
            .elementAppeared(elementID, summary: "button"), .elementDisappeared(elementID, summary: "button"),
            .elementValueChanged(elementID, value: .string("Ada"), previous: nil),
            .elementEnabledChanged(elementID, isEnabled: false),
            .elementFocusChanged(elementID, previous: nil),
            .elementTitleChanged(elementID, title: "A", previous: "B"),
            .processCompleted(command: "swift build", exitCode: 0),
            .fileChanged(path: "/tmp/x"),
            .adapterEvent(adapter: "editor", kind: "opened", detail: "/tmp"),
        ]
        for change in changes {
            #expect(try roundTrip(change) == change, "\(change.describedText) did not round trip")
            #expect(!(try json(change)).contains("_0"), "\(change.describedText) leaked a synthesized label")
        }
    }

    @Test("Identifiers are plain strings, not one-field objects")
    func identifiersAreStrings() throws {
        // The helper wraps values in {"v": …}, so compare against that.
        #expect(try json(ApplicationID(bundleIdentifier: "com.apple.Safari")) == #"{"v":"com.apple.Safari"}"#)
        #expect(try json(ElementID(rawValue: "e1")) == #"{"v":"e1"}"#)
        #expect(!(try json(WindowID(rawValue: "com.x/win:n1"))).contains("rawValue"))
        // And the one-field object still decodes, for anything already stored.
        #expect(try decode(ApplicationID.self, #"{"rawValue":"com.x"}"#) == ApplicationID(rawValue: "com.x"))
    }

    @Test("The state graph's dictionaries are JSON objects, not alternating arrays")
    func stateDictionariesAreObjects() throws {
        // Swift emits a JSON object only when the key type is String, Int, or
        // CodingKeyRepresentable. Without that conformance the applications map arrives as
        // ["com.apple.Safari", {…}, …] — walkable two elements at a time, and nothing else.
        let state = Fixtures.onboardingState()
        let data = try encoder.encode(state)
        let object = try #require(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let applications = try #require(object["applications"] as? [String: Any])
        #expect(applications.keys.contains("com.example.Onboarding"))

        let elements = try #require(object["elements"] as? [String: Any])
        #expect(elements.keys.contains("continue"))

        // And it still decodes.
        let decoded = try decoder.decode(ComputerState.self, from: data)
        #expect(decoded.applications.count == state.applications.count)
        #expect(decoded.elements.count == state.elements.count)
    }

    @Test("A state event reads naturally")
    func stateEventShape() throws {
        let windowID = WindowID(application: ApplicationID(bundleIdentifier: "com.x"), discriminator: "n1")
        let event = StateEvent(
            change: .modalPresented(windowID, title: "Confirm"),
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            source: .accessibility, generation: 41823
        )
        let text = try json(event)
        #expect(text.contains(#""change":"modalPresented""#))
        #expect(text.contains(#""source":"accessibility""#))
        #expect(!text.contains("_0"))
    }

    @Test("The legacy state change form still decodes")
    func legacyStateChangeDecodes() throws {
        // The exact shape the action log was persisted with: a synthesized case body, and an
        // identifier wrapped in its own `rawValue` object.
        let change = try decode(
            StateChange.self,
            #"{"windowOpened":{"_0":{"rawValue":"com.x/win:n1"},"title":"Main"}}"#
        )
        #expect(change == .windowOpened(WindowID(rawValue: "com.x/win:n1"), title: "Main"))
    }

    // MARK: RobotError and ActionOutput

    @Test("Every error round trips without synthesized labels")
    func errorsRoundTrip() throws {
        let errors: [RobotError] = [
            .permissionDenied(.accessibility, detail: "not granted"),
            .applicationNotFound("Safari"),
            .applicationLaunchFailed("Safari", reason: "gone"),
            .windowNotFound("Settings"),
            .elementNotFound(query: "continue", searched: 812),
            .ambiguousMatch(query: "delete", candidates: ["a", "b"]),
            .elementNotActionable(element: "text", requested: "press"),
            .actionFailed(element: "button", action: "AXPress", reason: "refused"),
            .accessibilityAPIError(code: -25204, detail: "cannotComplete"),
            .timeout(waitingFor: "window", seconds: 30),
            .conditionNotMet("element exists"),
            .processFailed(command: "swift build", exitCode: 1, stderr: "boom"),
            .adapterUnavailable("editor", reason: "not installed"),
            .noExecutorAvailable(intent: "press"),
            .approvalDenied(intent: "press", risk: .high, reason: "declined"),
            .cancelled(reason: "stopped"), .paused,
            .invalidArgument("bad"), .reasoningUnavailable("no key"),
            .reasoningRejected("hallucinated"), .internalError("boom"),
        ]
        for error in errors {
            #expect(try roundTrip(error) == error, "\(error.description) did not round trip")
            #expect(!(try json(error)).contains("_0"), "\(error.description) leaked a synthesized label")
        }
    }

    @Test("The legacy error form still decodes")
    func legacyErrorDecodes() throws {
        let error = try decode(RobotError.self, #"{"elementNotFound":{"query":"continue","searched":12}}"#)
        #expect(error == .elementNotFound(query: "continue", searched: 12))
        #expect(try decode(RobotError.self, #"{"paused":{}}"#) == .paused)
    }

    @Test("Action outputs round trip and read naturally")
    func actionOutputsRoundTrip() throws {
        let outputs: [ActionOutput] = [
            .none, .text("done"),
            .process(stdout: "ok", stderr: "", exitCode: 0),
            .elements([]),
        ]
        for output in outputs {
            #expect(try roundTrip(output) == output)
            #expect(!(try json(output)).contains("_0"))
        }
        #expect(try json(ActionOutput.process(stdout: "ok", stderr: "", exitCode: 0)).contains(#""exitCode":0"#))
    }

    // MARK: The whole surface

    @Test("A complete action result contains no compiler-generated labels")
    func completeResultIsClean() throws {
        // The blunt end-to-end check: everything a client receives after an action, in one
        // payload.
        let windowID = WindowID(application: ApplicationID(bundleIdentifier: "com.x"), discriminator: "n1")
        let result = ActionResult(
            intentDescription: "press \"Continue\"",
            success: false,
            error: .ambiguousMatch(query: "Continue", candidates: ["a", "b"]),
            executionMethod: ExecutionMethod(executorID: "ax", tier: .accessibilityAction, detail: "AXPress"),
            resultingStateChanges: [.modalPresented(windowID, title: "Confirm")],
            output: .process(stdout: "out", stderr: "err", exitCode: 2),
            duration: 0.5, confidence: 0.9,
            attempts: [ExecutionAttempt(
                executorID: "adapter", tier: .applicationAdapter, succeeded: false,
                error: .adapterUnavailable("editor", reason: "absent")
            )],
            riskLevel: .medium
        )
        let text = try json(result)
        #expect(!text.contains("_0"), "action result leaks synthesized enum labels")
        #expect(text.contains(#""error":"ambiguousMatch""#))
        #expect(text.contains(#""change":"modalPresented""#))
        #expect(text.contains(#""output":"process""#))
    }

    @Test("A skill's steps and conditions contain no compiler-generated labels")
    func skillPayloadIsClean() throws {
        // Skills are persisted and shared as files, so their shape is a contract with anyone
        // who writes one by hand.
        struct Step: Codable {
            var intent: RobotIntent
            var verification: StateCondition?
        }
        let step = Step(
            intent: .press(ElementQuery.parse("Get Started button")),
            verification: .elementExists(ElementQuery(text: "Child's name"))
        )
        let text = try json(step)
        #expect(!text.contains("_0"))
        #expect(text.contains(#""intent":"press""#))
        #expect(text.contains(#""condition":"elementExists""#))
        #expect(try roundTrip(step).intent == step.intent)
    }
}

private struct WireErgonomicsBox<V: Codable>: Codable {
    var v: V
}
