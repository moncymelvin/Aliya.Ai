import Foundation
import RobotClient
import RobotIPC
import RobotKit

/// The tools the MCP server exposes to Claude Desktop, and what each one does.
///
/// Every tool is a thin translation: parse the model's arguments, call one method on
/// `RobotControlling`, format the answer. There is no computer-control logic here and there
/// cannot be — this module does not link `RobotMacOS`, so an `AXUIElement`, a `CGEvent`, a pty or
/// a capture stream is not reachable from this file. The body is the daemon's; this is a mouth.
///
/// The design rule the whole layer follows: **semantic, not mechanical.** There is no `click(x,y)`
/// and no `type_keystroke`. Claude says "press the Send button" or "open Postman and run the top
/// request"; the daemon decides which pixel that is, through which tier, and whether it worked.
public struct MCPTools: Sendable {
    let robot: any RobotControlling
    /// Whether the `screenshot` tool is offered at all. Off unless the operator opted in: a pixel
    /// image is the one read redaction cannot clean, so it is not a capability a reasoning client
    /// gets by default.
    let allowScreenshots: Bool
    let logger: RobotLogger

    public init(
        robot: any RobotControlling,
        allowScreenshots: Bool = false,
        logger: RobotLogger = .disabled
    ) {
        self.robot = robot
        self.allowScreenshots = allowScreenshots
        self.logger = logger
    }

    /// One tool: its name, one-line description, JSON-Schema for its arguments, and how to run it.
    public struct Tool: Sendable {
        public var name: String
        public var description: String
        public var schema: JSONValue
        public var run: @Sendable (JSONValue?) async -> MCPWire.ToolReply
    }

    public func all() -> [Tool] {
        var tools = [
            computerState, find, perform, launchApplication, terminal,
            taskStart, taskStatus, taskCancel, skillList, skillRun, waitFor, readScreen,
            realtimeState, pointer,
        ]
        if allowScreenshots { tools.append(screenshot) }
        return tools
    }

    // MARK: - Schema helpers

    private func schema(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
        var body: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
        ]
        if !required.isEmpty { body["required"] = .array(required.map(JSONValue.string)) }
        body["additionalProperties"] = .bool(false)
        return .object(body)
    }

    private func string(_ description: String) -> JSONValue {
        .object(["type": .string("string"), "description": .string(description)])
    }

    private func integer(_ description: String) -> JSONValue {
        .object(["type": .string("integer"), "description": .string(description)])
    }

    private func boolean(_ description: String) -> JSONValue {
        .object(["type": .string("boolean"), "description": .string(description)])
    }

    private func arg(_ params: JSONValue?, _ key: String) -> String? {
        guard case .object(let object)? = params else { return nil }
        if case .string(let value)? = object[key] { return value }
        return nil
    }

    private func intArg(_ params: JSONValue?, _ key: String) -> Int? {
        guard case .object(let object)? = params else { return nil }
        switch object[key] {
        case .int(let value): return value
        case .double(let value): return Int(value)
        default: return nil
        }
    }

    private func boolArg(_ params: JSONValue?, _ key: String) -> Bool? {
        guard case .object(let object)? = params, case .bool(let value)? = object[key] else { return nil }
        return value
    }

    /// Turn a client failure into a tool result the model can read and act on — never a protocol
    /// error, which the client would swallow. A refusal is information, not a fault.
    private func describe(_ error: any Error) -> MCPWire.ToolReply {
        if let clientError = error as? RobotClientError {
            switch clientError {
            case .daemonUnavailable:
                return .failure("AIRobot's daemon is not reachable. Start it with `airobotd`, or "
                    + "run `airobot doctor`. Nothing was done.")
            case .actionRejected(let intent, let risk, let reason):
                return .failure("Refused: \(reason)\(risk.map { " (risk \($0))" } ?? ""). "
                    + "The action was \(intent). This is a safety or approval decision, not a "
                    + "failure to carry it out — it will not be retried.")
            case .permissionDenied(let permission, let detail):
                return .failure("macOS has not granted \(permission): \(detail). "
                    + "Grant it in System Settings and run `airobot doctor`.")
            default:
                return .failure(clientError.description)
            }
        }
        return .failure("\(error)")
    }

    // MARK: - Perception

    var computerState: Tool {
        Tool(
            name: "computer_state",
            description: "A compact, semantic snapshot of the Mac: the frontmost application, the "
                + "open windows, and the interactive elements on screen. Use this to see what is "
                + "in front of the user before deciding what to do. Cheap; prefer it to a "
                + "screenshot.",
            schema: schema([
                "application": string("Restrict to one application, by name or bundle identifier. "
                    + "Omit for everything on screen."),
                "detail": boolean("Include the full element tree of the frontmost window. "
                    + "Default false — the window skeleton is usually enough."),
            ])
        ) { params in
            do {
                let scope: ObserveScope
                if let application = self.arg(params, "application") {
                    scope = .application(.parse(application))
                } else if self.boolArg(params, "detail") == true {
                    scope = .frontmostWindow
                } else {
                    scope = .applicationsAndWindows
                }
                let state = try await self.robot.observe(scope)
                return MCPWire.ToolReply(text: state.summary(maxElementsPerWindow: 40))
            } catch {
                return self.describe(error)
            }
        }
    }

    var find: Tool {
        Tool(
            name: "find",
            description: "Resolve a natural-language description of a UI target — \"the Send "
                + "button\", \"the search field\" — to the elements that match, with scores. Use "
                + "it to check something exists, or which of several things a phrase means, before "
                + "acting. It does not click anything.",
            schema: schema([
                "query": string("What to look for, in plain words."),
                "application": string("Restrict to one application, by name or bundle identifier."),
            ], required: ["query"])
        ) { params in
            guard let phrase = self.arg(params, "query") else {
                return .failure("`query` is required.")
            }
            do {
                var query = ElementQuery.parse(phrase)
                if let application = self.arg(params, "application") {
                    let state = try await self.robot.observe(.application(.parse(application)))
                    query.applicationID = state.findApplication(matching: .parse(application))?.id
                } else {
                    _ = try await self.robot.observe(.frontmostWindow)
                }
                let matches = try await self.robot.find(query)
                guard !matches.isEmpty else {
                    return MCPWire.ToolReply(text: "No element matched \"\(phrase)\".")
                }
                let lines = matches.prefix(8).enumerated().map { index, match in
                    "\(index == 0 ? "→" : " ") \(String(format: "%.2f", match.score)) "
                        + match.element.compactDescription
                }
                return MCPWire.ToolReply(text: lines.joined(separator: "\n"))
            } catch {
                return self.describe(error)
            }
        }
    }

    // MARK: - Acting

    var perform: Tool {
        Tool(
            name: "perform",
            description: "Carry out one semantic action on the Mac and report whether it worked. "
                + "This is the main way to act. Say what you want in terms of on-screen things — "
                + "press a named control, type into a named field, open a URL, choose a menu item "
                + "— not coordinates. AIRobot chooses how to do it (accessibility, the "
                + "application's own API, and so on), asks the user if it is risky, and verifies "
                + "the result. Actions the user or the safety policy declines come back as a "
                + "refusal, not a success.",
            schema: schema([
                "action": .object([
                    "type": .string("string"),
                    "description": .string("One of: press, type, key, open_url, menu, scroll, focus_element."),
                    "enum": .array(["press", "type", "key", "open_url", "menu", "scroll", "focus_element"].map(JSONValue.string)),
                ]),
                "target": string("The thing to act on, in plain words: \"Send\", \"the email "
                    + "field\". For press/type/scroll/focus_element."),
                "text": string("The text to type. For the `type` action."),
                "chord": string("A key chord like \"cmd+shift+p\" or \"return\". For the `key` action."),
                "url": string("The URL to open. For the `open_url` action."),
                "application": string("The application, for open_url or menu."),
                "path": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "description": .string("Menu path, e.g. [\"File\", \"New Window\"]. For the `menu` action."),
                ]),
                "direction": string("up, down, left or right. For the `scroll` action."),
            ], required: ["action"])
        ) { params in
            guard let action = self.arg(params, "action") else {
                return .failure("`action` is required.")
            }
            do {
                guard let intent = try self.intent(for: action, params: params) else {
                    return .failure("Unknown action \"\(action)\".")
                }
                // A press/type/scroll needs the current screen resolved first; the engine
                // re-validates the target after any approval, so this is a starting point.
                if action != "open_url", action != "menu" {
                    _ = try? await self.robot.observe(.frontmostWindow)
                }
                let result = try await self.robot.perform(intent, taskID: nil)
                return self.report(result)
            } catch {
                return self.describe(error)
            }
        }
    }

    private func intent(for action: String, params: JSONValue?) throws -> RobotIntent? {
        switch action {
        case "press":
            guard let target = arg(params, "target") else {
                throw RobotError.invalidArgument("`target` is required for press")
            }
            return .press(ElementQuery.parse(target))
        case "focus_element":
            guard let target = arg(params, "target") else {
                throw RobotError.invalidArgument("`target` is required for focus_element")
            }
            return .focusElement(ElementQuery.parse(target))
        case "type":
            guard let text = arg(params, "text") else {
                throw RobotError.invalidArgument("`text` is required for type")
            }
            if let field = arg(params, "target") {
                return .setText(ElementQuery.parse(field), text: text)
            }
            return .typeText(text)
        case "key":
            guard let chord = arg(params, "chord"), let stroke = KeyStroke.parse(chord) else {
                throw RobotError.invalidArgument("`chord` is required for key, e.g. \"cmd+s\"")
            }
            return .pressKey(stroke)
        case "open_url":
            guard let url = arg(params, "url") else {
                throw RobotError.invalidArgument("`url` is required for open_url")
            }
            return .openURL(url, application: arg(params, "application").map(ApplicationSelector.parse))
        case "menu":
            guard let application = arg(params, "application") else {
                throw RobotError.invalidArgument("`application` is required for menu")
            }
            guard case .object(let object)? = params, case .array(let steps)? = object["path"] else {
                throw RobotError.invalidArgument("`path` is required for menu")
            }
            let path = steps.compactMap { if case .string(let s) = $0 { return s } else { return nil } }
            return .selectMenuItem(application: .parse(application), path: path)
        case "scroll":
            let direction: ScrollDirection
            switch arg(params, "direction")?.lowercased() {
            case "up": direction = .up
            case "left": direction = .left
            case "right": direction = .right
            default: direction = .down
            }
            let query = arg(params, "target").map(ElementQuery.parse)
            return .scroll(query, direction: direction, amount: intArg(params, "amount") ?? 3)
        default:
            return nil
        }
    }

    var launchApplication: Tool {
        Tool(
            name: "launch_application",
            description: "Launch an application, or bring it to the front if it is already "
                + "running. Give a name (\"Postman\", \"Visual Studio Code\") or a bundle "
                + "identifier.",
            schema: schema([
                "application": string("The application name or bundle identifier."),
            ], required: ["application"])
        ) { params in
            guard let application = self.arg(params, "application") else {
                return .failure("`application` is required.")
            }
            do {
                let result = try await self.robot.perform(
                    .launchApplication(.parse(application)), taskID: nil
                )
                return self.report(result)
            } catch {
                return self.describe(error)
            }
        }
    }

    var terminal: Tool {
        Tool(
            name: "terminal",
            description: "Run a command in a persistent shell that AIRobot owns and keeps open "
                + "between calls, so working directory and environment survive. Operations: open, "
                + "run (a command line), read (new output), interrupt (^C), close. Goes through "
                + "the same safety policy as everything else — a dangerous command is refused, not "
                + "run. The shell does not inherit the user's secrets.",
            schema: schema([
                "operation": .object([
                    "type": .string("string"),
                    "enum": .array(["open", "run", "read", "interrupt", "close"].map(JSONValue.string)),
                    "description": .string("What to do."),
                ]),
                "session": string("Which shell. Defaults to \"default\"; use distinct names for "
                    + "parallel shells."),
                "command": string("The command line, for the `run` operation."),
            ], required: ["operation"])
        ) { params in
            let session = TerminalSessionID(self.arg(params, "session") ?? "default")
            do {
                switch self.arg(params, "operation") {
                case "open":
                    let result = try await self.robot.perform(
                        .openTerminal(session: session, options: TerminalSessionOptions()), taskID: nil
                    )
                    return self.report(result)
                case "run":
                    guard let command = self.arg(params, "command") else {
                        return .failure("`command` is required for run.")
                    }
                    let result = try await self.robot.perform(
                        .writeTerminal(session: session, text: command, submit: true), taskID: nil
                    )
                    return self.report(result)
                case "read":
                    let output = try await self.robot.readTerminal(session, since: self.intArg(params, "cursor"))
                    return MCPWire.ToolReply(text: output.text.isEmpty ? "(no new output)" : output.text)
                case "interrupt":
                    let result = try await self.robot.perform(
                        .signalTerminal(session: session, signal: .interrupt), taskID: nil
                    )
                    return self.report(result)
                case "close":
                    let result = try await self.robot.perform(.closeTerminal(session: session), taskID: nil)
                    return self.report(result)
                default:
                    return .failure("Unknown terminal operation. Use open, run, read, interrupt or close.")
                }
            } catch {
                return self.describe(error)
            }
        }
    }

    var waitFor: Tool {
        Tool(
            name: "wait_for",
            description: "Wait until something is true on screen — an element appears, an "
                + "application comes to the front — or a timeout elapses. Use it after an action "
                + "that takes a moment, instead of polling computer_state.",
            schema: schema([
                "element": string("Wait for an element matching this description to appear."),
                "application_frontmost": string("Wait for this application to be frontmost."),
                "timeout_seconds": integer("How long to wait. Default 15."),
            ])
        ) { params in
            let timeout = TimeInterval(self.intArg(params, "timeout_seconds") ?? 15)
            do {
                let condition: StateCondition
                if let element = self.arg(params, "element") {
                    condition = .elementExists(ElementQuery.parse(element))
                } else if let application = self.arg(params, "application_frontmost") {
                    condition = .applicationFrontmost(.parse(application))
                } else {
                    return .failure("Give either `element` or `application_frontmost`.")
                }
                let result = try await self.robot.waitFor(condition, timeout: timeout)
                return result.success
                    ? MCPWire.ToolReply(text: "Condition met.")
                    : .failure("Timed out after \(Int(timeout))s waiting for the condition.")
            } catch {
                return self.describe(error)
            }
        }
    }

    // MARK: - Tasks

    var taskStart: Tool {
        Tool(
            name: "task_start",
            description: "Hand AIRobot a goal to accomplish on its own, and get a task id back "
                + "immediately. Use this for anything multi-step or long-running — testing an app, "
                + "working through a flow — so you are not blocked while it runs. AIRobot decides "
                + "how, step by step, and verifies each one. The task keeps running even if this "
                + "connection drops, because the daemon owns it. Poll with task_status.",
            schema: schema([
                "goal": string("What to accomplish, in plain words."),
            ], required: ["goal"])
        ) { params in
            guard let goal = self.arg(params, "goal") else {
                return .failure("`goal` is required.")
            }
            do {
                // No external reasoning: Claude is the reasoning client. The daemon runs the goal
                // locally — skills, parsing, exploration — and reports honestly if it runs out
                // rather than reaching for a model of its own.
                let taskID = try await self.robot.startTask(goal: goal, allowExternalReasoning: false)
                return MCPWire.ToolReply(text: "Started task \(taskID).\nGoal: \(goal)\n"
                    + "Poll task_status with this id. It runs independently of this connection.")
            } catch {
                return self.describe(error)
            }
        }
    }

    var taskStatus: Tool {
        Tool(
            name: "task_status",
            description: "Check on a task started with task_start: its phase, and — if it has "
                + "finished — the step-by-step record of what was tried, what was verified, and "
                + "the outcome. Omit the id to list all known tasks.",
            schema: schema([
                "task_id": string("The task id. Omit to list every task."),
                "wait_seconds": integer("Block up to this long for the task to finish before "
                    + "answering. Default 0 — return the current state immediately."),
            ])
        ) { params in
            do {
                guard let taskID = self.arg(params, "task_id") else {
                    let tasks = try await self.robot.listTasks()
                    guard !tasks.isEmpty else { return MCPWire.ToolReply(text: "No tasks.") }
                    let lines = tasks.map { "\($0.taskID)  [\($0.phase.rawValue)]  \($0.goal)" }
                    return MCPWire.ToolReply(text: lines.joined(separator: "\n"))
                }
                let wait = self.intArg(params, "wait_seconds") ?? 0
                if wait > 0 {
                    let result = try await self.robot.awaitTask(taskID, timeout: TimeInterval(wait))
                    return MCPWire.ToolReply(text: result.describedText)
                }
                // Non-blocking: find it in the list, and if it is already finished, describe it.
                let tasks = try await self.robot.listTasks()
                guard let task = tasks.first(where: { $0.taskID == taskID }) else {
                    return .failure("No task with id \(taskID).")
                }
                if task.phase == .finished || task.phase == .cancelled {
                    let result = try await self.robot.awaitTask(taskID, timeout: 1)
                    return MCPWire.ToolReply(text: result.describedText)
                }
                return MCPWire.ToolReply(text: "Task \(taskID) is \(task.phase.rawValue) "
                    + "(\(task.stepCount) step(s) so far): \(task.goal)")
            } catch {
                return self.describe(error)
            }
        }
    }

    var taskCancel: Tool {
        Tool(
            name: "task_cancel",
            description: "Ask a running task to stop. It stops at the next safe point rather than "
                + "mid-action.",
            schema: schema(["task_id": string("The task id.")], required: ["task_id"])
        ) { params in
            guard let taskID = self.arg(params, "task_id") else {
                return .failure("`task_id` is required.")
            }
            do {
                try await self.robot.cancelTask(taskID)
                return MCPWire.ToolReply(text: "Asked task \(taskID) to stop.")
            } catch {
                return self.describe(error)
            }
        }
    }

    // MARK: - Skills

    var skillList: Tool {
        Tool(
            name: "skill_list",
            description: "List the workflows AIRobot has learned and can replay. Only `active` "
                + "skills run automatically; a `candidate` has not proven itself yet.",
            schema: schema(["status": string("Filter by status: active, candidate, superseded, deprecated.")])
        ) { params in
            do {
                let skills = try await self.robot.listSkills(status: self.arg(params, "status"))
                guard !skills.isEmpty else { return MCPWire.ToolReply(text: "No skills stored.") }
                let lines = skills.map {
                    "\($0.id)  [\($0.status)]  \($0.name)  "
                        + "(\($0.successCount)✓/\($0.failureCount)✗)"
                }
                return MCPWire.ToolReply(text: lines.joined(separator: "\n"))
            } catch {
                return self.describe(error)
            }
        }
    }

    var skillRun: Tool {
        Tool(
            name: "skill_run",
            description: "Run a stored skill by id. This is the only way an unproven candidate is "
                + "ever executed — a deliberate request. Two clean runs promote a candidate to "
                + "trusted.",
            schema: schema(["skill_id": string("The skill id, from skill_list.")], required: ["skill_id"])
        ) { params in
            guard let skillID = self.arg(params, "skill_id") else {
                return .failure("`skill_id` is required.")
            }
            do {
                let result = try await self.robot.runSkill(id: skillID, goal: nil)
                return MCPWire.ToolReply(text: result.describedText, isError: !result.success)
            } catch {
                return self.describe(error)
            }
        }
    }

    // MARK: - The pixel paths, explicit and rare

    private func doubleArg(_ params: JSONValue?, _ key: String) -> Double? {
        guard case .object(let object)? = params else { return nil }
        switch object[key] {
        case .double(let v): return v
        case .int(let v): return Double(v)
        // A model following the schema may send the number as a string ("1320"); accept it
        // rather than reject a coordinate that is plainly a number.
        case .string(let v): return Double(v.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    var pointer: Tool {
        Tool(
            name: "pointer",
            description: "Click or drag at exact screen coordinates (screen points, top-left "
                + "origin). This is the tier below the semantic tools: use it only for surfaces "
                + "with no accessibility — a game canvas, a custom-drawn control — where `find` and "
                + "`perform` have nothing to name. Read the coordinates off a `screenshot` first. "
                + "action \"click\" needs x,y (optional clicks); action \"drag\" needs x,y and "
                + "to_x,to_y (optional seconds, default 0.4).",
            schema: schema([
                "action": string("\"click\" or \"drag\"."),
                "x": string("Start/target X in screen points."),
                "y": string("Start/target Y in screen points."),
                "to_x": string("Drag end X (drag only)."),
                "to_y": string("Drag end Y (drag only)."),
                "clicks": string("1 for a tap, 2 for double-click (click only)."),
                "seconds": string("Drag duration in seconds (drag only, default 0.4)."),
            ], required: ["action", "x", "y"])
        ) { params in
            guard let x = self.doubleArg(params, "x"), let y = self.doubleArg(params, "y") else {
                return .failure("x and y are required.")
            }
            let intent: RobotIntent
            switch self.arg(params, "action") {
            case "drag":
                guard let tx = self.doubleArg(params, "to_x"), let ty = self.doubleArg(params, "to_y") else {
                    return .failure("drag needs to_x and to_y.")
                }
                intent = .pointerDrag(fromX: x, fromY: y, toX: tx, toY: ty,
                                      seconds: self.doubleArg(params, "seconds") ?? 0.4)
            case "click", nil, .some:
                intent = .pointerClick(x: x, y: y, clicks: self.intArg(params, "clicks") ?? 1)
            }
            do {
                let result = try await self.robot.perform(intent, taskID: nil)
                return self.report(result)
            } catch { return self.describe(error) }
        }
    }

        var readScreen: Tool {
        Tool(
            name: "read_screen",
            description: "Read the text on screen with local OCR, for an application whose "
                + "interface accessibility cannot describe — a canvas, a game, a remote desktop. "
                + "This is the visual fallback; prefer computer_state, which is structured and "
                + "much cheaper. Returns recognised text, not an image.",
            schema: schema(["region": string("Optional \"x,y,width,height\" in screen points. "
                + "Omit to read the focused window.")])
        ) { params in
            do {
                let target: CaptureTarget
                if let region = self.arg(params, "region"), let rect = Self.parseRect(region) {
                    target = .region(rect)
                } else {
                    target = .focusedWindow
                }
                let recognition = try await self.robot.readScreen(target)
                guard !recognition.observations.isEmpty else {
                    return MCPWire.ToolReply(text: "No text was recognised.")
                }
                let text = recognition.observations.map(\.text).joined(separator: "\n")
                return MCPWire.ToolReply(text: text)
            } catch {
                return self.describe(error)
            }
        }
    }

    var realtimeState: Tool {
        Tool(
            name: "realtime_state",
            description: "A compact summary of AIRobot's realtime visual perception loop, when one "
                + "is running: how much is changing, how stable the scene is, and the objects it "
                + "is tracking. For strategic decisions about a live/animated situation — you are "
                + "not meant to drive it frame by frame, and cannot: the loop runs locally.",
            schema: schema([:])
        ) { _ in
            do {
                let status = try await self.robot.realtimeStatus()
                var text = status.describedText
                for object in status.objects.prefix(12) {
                    text += "\n  #\(object.id) \(object.kind) at "
                        + "\(Int(object.frame.minX)),\(Int(object.frame.minY)) "
                        + "\(Int(object.frame.size.width))×\(Int(object.frame.size.height))"
                    if object.velocityX != 0 || object.velocityY != 0 {
                        text += String(format: " moving %.0f,%.0f pt/s", object.velocityX, object.velocityY)
                    }
                }
                return MCPWire.ToolReply(text: text)
            } catch {
                return self.describe(error)
            }
        }
    }

    var screenshot: Tool {
        Tool(
            name: "screenshot",
            description: "Capture an actual image of the screen. Use this only when nothing "
                + "structured can describe a genuinely visual situation — this is not the normal "
                + "way to see the screen, and it may show information (a password field's "
                + "surroundings, a document) that structured reads would not.",
            schema: schema(["region": string("Optional \"x,y,width,height\" in screen points. "
                + "Omit for the focused window.")])
        ) { params in
            do {
                let target: CaptureTarget
                if let region = self.arg(params, "region"), let rect = Self.parseRect(region) {
                    target = .region(rect)
                } else {
                    target = .focusedWindow
                }
                let capture = try await self.robot.captureScreen(target, maximumLongestEdge: 1280)
                return MCPWire.ToolReply(
                    text: "Captured \(capture.pixelWidth)×\(capture.pixelHeight).",
                    imagePNGBase64: capture.pngBase64
                )
            } catch {
                return self.describe(error)
            }
        }
    }

    // MARK: - Formatting

    private func report(_ result: ActionResult) -> MCPWire.ToolReply {
        if result.success {
            var text = "Done: \(result.intentDescription)."
            if let method = result.executionMethod {
                text += " (\(method.executorID), tier \(method.tier.rawValue))"
            }
            switch result.output {
            case .text(let value) where !value.isEmpty:
                text += "\n\(value)"
            case .process(let stdout, let stderr, let code):
                let body = stdout.isEmpty ? stderr : stdout
                text += "\n[exit \(code)] \(body)".trimmingCharacters(in: .whitespacesAndNewlines)
            default:
                break
            }
            return MCPWire.ToolReply(text: text)
        }
        if let error = result.error {
            return describe(RobotClientError.actionFailed(error))
        }
        return .failure("The action did not succeed: \(result.intentDescription)")
    }

    static func parseRect(_ text: String) -> RobotRect? {
        let parts = text.split(whereSeparator: { $0 == "," || $0 == " " })
            .compactMap { Double($0) }
        guard parts.count == 4 else { return nil }
        return RobotRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }
}
