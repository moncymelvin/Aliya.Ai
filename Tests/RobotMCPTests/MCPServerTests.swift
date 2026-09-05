import Foundation
import Testing
import RobotIPC
import RobotKit
@testable import RobotClient
@testable import RobotMCP

/// The MCP server, exercised the way Claude Desktop would drive it: JSON-RPC lines in, JSON-RPC
/// lines out, against a stub robot that records what it was asked.
@Suite struct MCPServerTests {

    private func server(_ robot: StubRobot, allowScreenshots: Bool = false) -> MCPServer {
        MCPServer(robot: robot, allowScreenshots: allowScreenshots)
    }

    private func send(_ server: MCPServer, _ object: [String: JSONValue]) async -> JSONValue? {
        let line = MCPWire.encode(.object(object.merging(["jsonrpc": .string("2.0")]) { a, _ in a }))
        guard let reply = await server.handleLine(line) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: Data(reply.utf8))
    }

    private func result(_ value: JSONValue?) -> JSONValue? {
        guard case .object(let object)? = value else { return nil }
        return object["result"]
    }

    private func toolText(_ value: JSONValue?) -> String? {
        guard case .object(let object)? = result(value),
              case .array(let content)? = object["content"],
              case .object(let first)? = content.first,
              case .string(let text)? = first["text"] else { return nil }
        return text
    }

    private func isToolError(_ value: JSONValue?) -> Bool {
        guard case .object(let object)? = result(value), case .bool(true)? = object["isError"] else { return false }
        return true
    }

    // MARK: - Handshake and discovery

    @Test("initialize returns a protocol version and server info")
    func initialize() async {
        let reply = await send(server(StubRobot()), [
            "id": .int(1), "method": .string("initialize"),
            "params": .object(["protocolVersion": .string("2025-06-18")]),
        ])
        guard case .object(let result)? = result(reply) else { Issue.record("no result"); return }
        #expect(result["protocolVersion"] == .string("2025-06-18"))
        if case .object(let info)? = result["serverInfo"] {
            #expect(info["name"] == .string("airobot"))
        } else {
            Issue.record("no serverInfo")
        }
    }

    @Test("an unknown requested protocol version falls back to the server's preferred one")
    func protocolFallback() async {
        let reply = await send(server(StubRobot()), [
            "id": .int(1), "method": .string("initialize"),
            "params": .object(["protocolVersion": .string("1999-01-01")]),
        ])
        guard case .object(let result)? = result(reply) else { Issue.record("no result"); return }
        #expect(result["protocolVersion"] == .string(MCPWire.preferredProtocolVersion))
    }

    @Test("tools/list advertises the semantic tools, and no mechanical ones")
    func toolsList() async {
        let reply = await send(server(StubRobot()), ["id": .int(2), "method": .string("tools/list")])
        guard case .object(let result)? = result(reply), case .array(let tools)? = result["tools"] else {
            Issue.record("no tools"); return
        }
        let names = tools.compactMap { tool -> String? in
            if case .object(let object) = tool, case .string(let name)? = object["name"] { return name }
            return nil
        }
        #expect(names.contains("computer_state"))
        #expect(names.contains("perform"))
        #expect(names.contains("task_start"))
        #expect(names.contains("skill_run"))
        // Nothing that speaks in coordinates or keystrokes.
        #expect(!names.contains("click"))
        #expect(!names.contains("mouse_move"))
        #expect(!names.contains("keystroke"))
        // Every tool carries a schema.
        for tool in tools {
            guard case .object(let object) = tool, object["inputSchema"] != nil else {
                Issue.record("a tool has no inputSchema"); return
            }
        }
    }

    @Test("the screenshot tool is offered only when explicitly allowed")
    func screenshotIsOptIn() async {
        func names(_ allow: Bool) async -> [String] {
            let reply = await send(server(StubRobot(), allowScreenshots: allow),
                                   ["id": .int(1), "method": .string("tools/list")])
            guard case .object(let result)? = result(reply), case .array(let tools)? = result["tools"] else { return [] }
            return tools.compactMap { if case .object(let o) = $0, case .string(let n)? = o["name"] { return n }; return nil }
        }
        #expect(!(await names(false)).contains("screenshot"))
        #expect((await names(true)).contains("screenshot"))
    }

    // MARK: - Tool translation

    @Test("perform:press becomes a press intent on the robot")
    func performPress() async {
        let robot = StubRobot()
        _ = await send(server(robot), [
            "id": .int(3), "method": .string("tools/call"),
            "params": .object([
                "name": .string("perform"),
                "arguments": .object(["action": .string("press"), "target": .string("Send")]),
            ]),
        ])
        let performed = robot.lock.withLock { robot.performed }
        #expect(performed.count == 1)
        if case .press(let query)? = performed.first {
            #expect(query.text == "Send")
        } else {
            Issue.record("expected a press intent, got \(String(describing: performed.first))")
        }
    }

    @Test("launch_application becomes a launch intent by name")
    func launch() async {
        let robot = StubRobot()
        _ = await send(server(robot), [
            "id": .int(4), "method": .string("tools/call"),
            "params": .object([
                "name": .string("launch_application"),
                "arguments": .object(["application": .string("Postman")]),
            ]),
        ])
        let performed = robot.lock.withLock { robot.performed }
        if case .launchApplication(let selector)? = performed.first {
            #expect(selector == .name("Postman"))
        } else {
            Issue.record("expected a launch intent")
        }
    }

    @Test("a refused action comes back as a tool error, not a protocol error")
    func refusalIsAToolError() async {
        let robot = StubRobot()
        robot.nextResult = { intent in
            ActionResult.failure(
                intent: intent,
                error: .refusedBySafetyPolicy(intent: intent.describedText, rule: "profile",
                                              detail: "read-only profile does not permit this")
            )
        }
        let reply = await send(server(robot), [
            "id": .int(5), "method": .string("tools/call"),
            "params": .object([
                "name": .string("perform"),
                "arguments": .object(["action": .string("press"), "target": .string("Delete")]),
            ]),
        ])
        // A JSON-RPC *result* with isError, so the model reads it — not a JSON-RPC error, which
        // the client would swallow.
        #expect(result(reply) != nil)
        #expect(isToolError(reply))
        #expect(toolText(reply)?.lowercased().contains("refus") == true)
    }

    @Test("task_start never asks the daemon for external reasoning")
    func taskStartIsLocalOnly() async {
        let robot = StubRobot()
        let reply = await send(server(robot), [
            "id": .int(6), "method": .string("tools/call"),
            "params": .object([
                "name": .string("task_start"),
                "arguments": .object(["goal": .string("test the onboarding flow")]),
            ]),
        ])
        let started = robot.lock.withLock { robot.startedGoals }
        #expect(started.count == 1)
        #expect(started.first?.external == false)   // Claude is the brain; the daemon does not call a model.
        #expect(toolText(reply)?.contains("task-123") == true)
    }

    @Test("skill_run runs the named skill")
    func skillRun() async {
        let robot = StubRobot()
        _ = await send(server(robot), [
            "id": .int(7), "method": .string("tools/call"),
            "params": .object([
                "name": .string("skill_run"),
                "arguments": .object(["skill_id": .string("open-the-report")]),
            ]),
        ])
        #expect(robot.lock.withLock { robot.ranSkills } == ["open-the-report"])
    }

    @Test("an unknown tool is method-not-found")
    func unknownTool() async {
        let reply = await send(server(StubRobot()), [
            "id": .int(8), "method": .string("tools/call"),
            "params": .object(["name": .string("delete_everything")]),
        ])
        guard case .object(let object)? = reply, case .object(let error)? = object["error"] else {
            Issue.record("expected an error"); return
        }
        #expect(error["code"] == .int(MCPWire.methodNotFound))
    }

    @Test("a missing required argument is a readable tool error")
    func missingArgument() async {
        let reply = await send(server(StubRobot()), [
            "id": .int(9), "method": .string("tools/call"),
            "params": .object(["name": .string("find"), "arguments": .object([:])]),
        ])
        #expect(isToolError(reply))
        #expect(toolText(reply)?.contains("query") == true)
    }

    @Test("the daemon being unavailable is reported, not hidden")
    func daemonUnavailable() async {
        let robot = StubRobot()
        robot.throwOnPerform = RobotClientError.daemonUnavailable(path: "/tmp/x", detail: "no socket")
        let reply = await send(server(robot), [
            "id": .int(10), "method": .string("tools/call"),
            "params": .object([
                "name": .string("perform"),
                "arguments": .object(["action": .string("press"), "target": .string("Send")]),
            ]),
        ])
        #expect(isToolError(reply))
        #expect(toolText(reply)?.lowercased().contains("daemon") == true)
    }

    @Test("read_screen returns recognised text")
    func readScreen() async {
        let reply = await send(server(StubRobot()), [
            "id": .int(11), "method": .string("tools/call"),
            "params": .object(["name": .string("read_screen"), "arguments": .object([:])]),
        ])
        #expect(toolText(reply)?.contains("recognised line") == true)
    }

    @Test("an unsupported method is method-not-found, not a crash")
    func unsupportedMethod() async {
        let reply = await send(server(StubRobot()), ["id": .int(12), "method": .string("prompts/list")])
        guard case .object(let object)? = reply, case .object(let error)? = object["error"] else {
            Issue.record("expected an error"); return
        }
        #expect(error["code"] == .int(MCPWire.methodNotFound))
    }

    @Test("a notification gets no reply")
    func notificationsAreSilent() async {
        let reply = await server(StubRobot()).handleLine(
            MCPWire.encode(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]))
        )
        #expect(reply == nil)
    }

    // MARK: - Resources

    @Test("resources/list offers read-only state, and no secrets")
    func resourcesList() async {
        let reply = await send(server(StubRobot()), ["id": .int(13), "method": .string("resources/list")])
        guard case .object(let result)? = result(reply), case .array(let resources)? = result["resources"] else {
            Issue.record("no resources"); return
        }
        let uris = resources.compactMap { r -> String? in
            if case .object(let o) = r, case .string(let uri)? = o["uri"] { return uri }
            return nil
        }
        #expect(uris.contains("airobot://state"))
        #expect(uris.contains("airobot://capabilities"))
        // Nothing that would expose secrets, environment, or tokens.
        #expect(!uris.contains { $0.contains("secret") || $0.contains("env") || $0.contains("token") })
    }

    @Test("reading the clients resource lists who is attached")
    func clientsResource() async {
        let robot = StubRobot()
        robot.clientsToReturn = [ConnectedClientInfo(client: "claude-desktop-mcp", clientVersion: "0.1.0")]
        let reply = await send(server(robot), [
            "id": .int(14), "method": .string("resources/read"),
            "params": .object(["uri": .string("airobot://clients")]),
        ])
        guard case .object(let result)? = result(reply), case .array(let contents)? = result["contents"],
              case .object(let first)? = contents.first, case .string(let text)? = first["text"] else {
            Issue.record("no content"); return
        }
        #expect(text.contains("claude-desktop-mcp"))
    }
}
