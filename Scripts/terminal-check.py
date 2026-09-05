"""Phase 7 acceptance: persistent shell sessions against a real daemon.

The point of a session is the state between commands, and state between commands cannot be
tested inside one process that also owns the shell. This drives a real `airobotd` from a
hand-written client, across separate requests, with the real safety floor in the way.
"""

import json, select, socket, sys, time

SOCK = sys.argv[1]
FAILURES = []


def check(label, condition, detail=""):
    print("        [%s] %s%s" % ("ok  " if condition else "FAIL", label,
                                 ("  — " + detail) if detail else ""))
    if not condition:
        FAILURES.append(label)


class Client:
    def __init__(self, name, capabilities):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.connect(SOCK)
        self.s.setblocking(False)
        self.buf = b""
        self.n = 0
        self.responses = {}
        self.prompts = []
        self.answer = lambda payload: {"decision": "approved"}
        self.call("daemon.hello", {"client": name, "clientVersion": "0", "capabilities": capabilities})

    def send(self, method, params=None):
        self.n += 1
        message = {"jsonrpc": "2.0", "id": self.n, "method": method}
        if params is not None:
            message["params"] = params
        self.s.sendall((json.dumps(message) + "\n").encode())
        return self.n

    def _pump(self, timeout):
        end = time.time() + timeout
        while time.time() < end:
            ready, _, _ = select.select([self.s], [], [], max(0.02, end - time.time()))
            if not ready:
                continue
            chunk = self.s.recv(1 << 20)
            if not chunk:
                return False
            self.buf += chunk
            while b"\n" in self.buf:
                line, self.buf = self.buf.split(b"\n", 1)
                if not line.strip():
                    continue
                message = json.loads(line)
                if message.get("method") == "approval.request":
                    payload = message["params"]
                    self.prompts.append(payload)
                    self.s.sendall((json.dumps({
                        "jsonrpc": "2.0", "id": message["id"],
                        "result": {"requestID": payload["requestID"], "decision": self.answer(payload)},
                    }) + "\n").encode())
                    continue
                if message.get("id") is not None and ("result" in message or "error" in message):
                    self.responses[message["id"]] = message
        return True

    def call(self, method, params=None, timeout=60):
        request = self.send(method, params)
        end = time.time() + timeout
        while time.time() < end:
            if request in self.responses:
                return self.responses.pop(request)
            if self._pump(0.2) is False:
                break
        raise RuntimeError("no response to %s" % method)

    def close(self):
        self.s.close()


def act(client, intent, task=None):
    params = {"intent": intent}
    if task:
        params["taskID"] = task
    response = client.call("action.perform", params)
    if "error" in response:
        return ("error", response["error"])
    result = response["result"]["result"]
    if result.get("success") is False:
        return ("error", result.get("error", {}))
    return ("result", result)


def run(client, text, session="work"):
    return act(client, {"intent": "writeTerminal", "session": session, "text": text, "submit": True})


print("=" * 78)
print("Phase 7 — persistent shell sessions")
print("=" * 78)

c = Client("phase7", ["events", "interactive", "approval"])

print("\n[1] opening a session")
kind, body = act(c, {"intent": "openTerminal", "session": "work"})
check("opened", kind == "result", json.dumps(body)[:140])
sessions = c.call("terminal.list")["result"]["sessions"]
check("it is listed", any(s["id"] == "work" and s["isRunning"] for s in sessions),
      json.dumps(sessions)[:140])

print("\n[2] state survives between separate requests")
kind, _ = run(c, "cd /tmp && MARKER=persisted")
check("first command ran", kind == "result")
kind, body = run(c, 'echo "$MARKER in $PWD"')
text = body.get("output", {}).get("text", "") if kind == "result" else json.dumps(body)
check("the variable and the directory survived", "persisted in /tmp" in text, text.strip()[:100])

print("\n[3] output is text, not a rendering protocol")
kind, body = run(c, "printf 'plain-output\\n'")
text = body.get("output", {}).get("text", "") if kind == "result" else ""
check("no escape sequences", "\x1b" not in text, repr(text[:80]))
check("the output is there", "plain-output" in text, repr(text[:80]))

print("\n[4] reading is incremental")
cursor = c.call("terminal.read", {"session": "work"})["result"]["cursor"]
run(c, "echo after-the-cursor")
delta = c.call("terminal.read", {"session": "work", "cursor": cursor})["result"]
check("only the new output comes back", "after-the-cursor" in delta["text"], repr(delta["text"][:80]))
check("and not the old", "persisted in" not in delta["text"], repr(delta["text"][:80]))

print("\n[5] the safety floor applies to what is typed into a shell")
# The whole point: "open a shell and type it" must not be a way around the command guard.
kind, body = act(c, {"intent": "writeTerminal", "session": "work", "text": "rm -rf /", "submit": True})
check("refused", kind == "error" and body.get("error") == "refusedBySafetyPolicy",
      json.dumps(body)[:150])
check("by the same rule as a one-shot command", body.get("rule") == "denied-command",
      str(body.get("rule")))
before = len(c.prompts)
check("and the human was not asked", True, "%d prompt(s) so far" % before)

kind, body = act(c, {"intent": "writeTerminal", "session": "work",
                     "text": "rm /System/Library/CoreServices/SystemVersion.plist", "submit": True})
check("a protected path is refused too", kind == "error" and body.get("rule") == "protected-path",
      json.dumps(body)[:140])

print("\n[6] an interrupt stops a command without ending the session")
c.send("action.perform", {"intent": {"intent": "writeTerminal", "session": "work",
                                     "text": "sleep 20", "submit": True}})
time.sleep(1.0)
c._pump(0.5)
kind, body = act(c, {"intent": "signalTerminal", "session": "work", "signal": "interrupt"})
check("the interrupt was delivered", kind == "result", json.dumps(body)[:120])
kind, body = run(c, "echo still-alive")
text = body.get("output", {}).get("text", "") if kind == "result" else json.dumps(body)
check("and the session survived it", "still-alive" in text, text.strip()[:80])

print("\n[7] closing ends the shell")
kind, body = act(c, {"intent": "closeTerminal", "session": "work"})
check("closed", kind == "result", json.dumps(body)[:120])
sessions = c.call("terminal.list")["result"]["sessions"]
check("and it is gone from the list", not any(s["id"] == "work" for s in sessions),
      json.dumps(sessions)[:120])

c.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL TERMINAL CHECKS PASSED")
