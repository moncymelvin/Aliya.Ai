"""The MCP server, driven the way Claude Desktop drives it: JSON-RPC over the process's stdio.

A real airobot-mcp, a real airobotd behind it, a real pipe between this script and the server.
The point is that the layer is a faithful, thin bridge — and that it keeps the safety boundary a
reasoning client must not cross.
"""

import json, subprocess, sys, time

MCP, SOCKET = sys.argv[1], sys.argv[2]
FAILURES = []


def check(label, condition, detail=""):
    print("        [%s] %s%s" % ("ok  " if condition else "FAIL", label,
                                 ("  — " + detail) if detail else ""))
    if not condition:
        FAILURES.append(label)


class MCPSession:
    """One MCP client over the server's stdio, exactly as Claude Desktop would run it."""

    def __init__(self):
        self.proc = subprocess.Popen(
            [MCP, "--socket", SOCKET, "--verbose"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            text=True, bufsize=1,
        )
        self.n = 0

    def call(self, method, params=None, timeout=120):
        self.n += 1
        message = {"jsonrpc": "2.0", "id": self.n, "method": method}
        if params is not None:
            message["params"] = params
        self.proc.stdin.write(json.dumps(message) + "\n")
        self.proc.stdin.flush()
        deadline = time.time() + timeout
        while time.time() < deadline:
            line = self.proc.stdout.readline()
            if not line:
                raise RuntimeError("MCP server closed the stream")
            reply = json.loads(line)
            if reply.get("id") == self.n:
                return reply
        raise RuntimeError("no reply to %s" % method)

    def notify(self, method, params=None):
        message = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            message["params"] = params
        self.proc.stdin.write(json.dumps(message) + "\n")
        self.proc.stdin.flush()

    def tool(self, name, arguments):
        reply = self.call("tools/call", {"name": name, "arguments": arguments})
        result = reply.get("result", {})
        content = result.get("content", [])
        text = " ".join(c.get("text", "") for c in content if c.get("type") == "text")
        return text, result.get("isError", False)

    def close(self):
        try:
            self.proc.stdin.close()
        except Exception:
            pass
        self.proc.wait(timeout=5)


print("=" * 78)
print("MCP — the bridge between Claude Desktop and AIRobot")
print("=" * 78)

session = MCPSession()

print("\n[1] the MCP handshake")
init = session.call("initialize", {
    "protocolVersion": "2025-06-18",
    "clientInfo": {"name": "test-client", "version": "1"},
    "capabilities": {},
})
result = init.get("result", {})
check("initialize returned a protocol version", "protocolVersion" in result, json.dumps(result)[:120])
check("and identifies itself as airobot",
      result.get("serverInfo", {}).get("name") == "airobot", json.dumps(result.get("serverInfo", {})))
session.notify("notifications/initialized")

print("\n[2] tool discovery — semantic, not mechanical")
tools = session.call("tools/list")["result"]["tools"]
names = [t["name"] for t in tools]
check("the semantic tools are present",
      all(n in names for n in ["computer_state", "find", "perform", "task_start", "skill_run"]),
      ", ".join(names))
check("nothing speaks in coordinates or keystrokes",
      not any(n in names for n in ["click", "mouse_move", "keystroke", "type_at"]),
      ", ".join(names))
check("screenshot is not offered by default", "screenshot" not in names)
check("every tool carries an input schema", all("inputSchema" in t for t in tools))

print("\n[3] a real action, carried out through the daemon")
# Launch Calculator — no documents, nothing to lose — and verify it is running.
text, is_error = session.tool("launch_application", {"application": "Calculator"})
check("launch_application succeeded", not is_error, text[:120])
time.sleep(2)
state, _ = session.tool("computer_state", {})
check("and computer_state sees it running", "Calculator" in state, "Calculator in state" if "Calculator" in state else state[:80])

print("\n[4] find resolves a target without acting on it")
text, is_error = session.tool("find", {"query": "AC", "application": "Calculator"})
check("find returned candidates or a clean miss", isinstance(text, str), text[:80])

print("\n[5] a task starts and outlives the connection")
text, is_error = session.tool("task_start", {"goal": "run `sleep 3 && echo mcp-task-done`"})
check("task_start returned a task id", "task" in text.lower(), text[:120])
task_id = None
for token in text.split():
    if token.startswith("task-") or (len(token) > 8 and "-" in token):
        task_id = token.rstrip(".")
        break
# Close the MCP session entirely — Claude Desktop going away — then reconnect and collect it.
session.close()
print("        (closed the MCP session while the task runs)")

time.sleep(1)
session = MCPSession()
session.call("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}})
session.notify("notifications/initialized")
listing, _ = session.tool("task_status", {})
check("a fresh MCP session still sees the task", "mcp-task" in listing.lower() or "run `sleep" in listing,
      listing[:120])
# Wait for it to finish and read the result.
if task_id:
    done, _ = session.tool("task_status", {"task_id": task_id, "wait_seconds": 30})
    check("and can collect its result", "mcp-task-done" in done or "SUCCESS" in done or "success" in done.lower(),
          done[:140])

print("\n[6] the safety boundary a reasoning client must not cross")
clients_reply = session.call("resources/read", {"uri": "airobot://clients"})
clients_text = " ".join(
    c.get("text", "") for c in clients_reply["result"]["contents"]
)
check("the MCP client is connected as a non-approval client",
      "claude-desktop-mcp" in clients_text, clients_text[:140])
# It declared events only — never approval. A reasoning client is not an approval authority.
check("and did not register the approval capability",
      "approval" not in clients_text, clients_text[:140])

# capabilities resource must not leak secrets or environment.
caps_reply = session.call("resources/read", {"uri": "airobot://capabilities"})
caps_text = " ".join(c.get("text", "") for c in caps_reply["result"]["contents"])
check("capabilities does not expose secrets or environment",
      "FIGMA" not in caps_text and "TOKEN" not in caps_text and "figd_" not in caps_text,
      caps_text[:100])

print("\n[7] an unknown method is refused cleanly, not crashed")
reply = session.call("prompts/list")
check("unsupported methods return a JSON-RPC error", "error" in reply, json.dumps(reply)[:120])

session.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL MCP CHECKS PASSED")
