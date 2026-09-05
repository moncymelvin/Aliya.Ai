"""Phase 13 acceptance: "open my project and run the tests", without touching the editor's UI.

The point of this phase is that the editor is usually the wrong thing to automate. Opening is a
CLI invocation; running the tests is a command the project itself defines. Neither needs a Run
button found and clicked, and doing it deterministically tells the robot far more about what
happened than a screenshot of a terminal panel would.
"""

import json, os, select, socket, subprocess, sys, time

SOCK, PROJECT = sys.argv[1], sys.argv[2]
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

    def call(self, method, params=None, timeout=300):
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


def act(client, intent, timeout=300):
    response = client.call("action.perform", {"intent": intent}, timeout=timeout)
    if "error" in response:
        return ("error", response["error"])
    result = response["result"]["result"]
    if result.get("success") is False:
        return ("error", result.get("error", {}))
    return ("result", result)


print("=" * 78)
print("Phase 13 — the editor, without the editor's UI")
print("=" * 78)

c = Client("phase13", ["events", "interactive", "approval"])

print("\n[1] the robot knows what the editor is working on")
state = c.call("editor.workspace")["result"]
check("an editor was found", bool(state.get("editor")), json.dumps(state)[:120])
check("its open folders are known", len(state.get("openFolders", [])) >= 1,
      "%d folder(s)" % len(state.get("openFolders", [])))
check("read from the editor's own records, not from pixels",
      all(f.startswith("/") for f in state.get("openFolders", [])),
      ", ".join(state.get("openFolders", [])[:2]))

print("\n[2] opening a project is a CLI invocation, not a File menu")
kind, body = act(c, {"intent": "openProject", "path": PROJECT})
check("the project opened", kind == "result", json.dumps(body)[:140])
if kind == "result":
    method = body.get("executionMethod") or {}
    # Tier 2 is the adapter tier. Tier 5+ would mean it resorted to clicking.
    check("through an adapter, not the screen", method.get("tier", 99) <= 3, json.dumps(method)[:110])

time.sleep(3)
state = c.call("editor.workspace")["result"]
check("and the editor now has it open",
      any(os.path.realpath(f) == os.path.realpath(PROJECT) for f in state.get("openFolders", [])),
      ", ".join(state.get("openFolders", [])[:3]))

print("\n[3] the project's own test command is recognised")
check("the kind is identified", state.get("projectKind") not in (None, "unknown"),
      str(state.get("projectKind")))
check("and so is how to test it", bool(state.get("testCommand")), str(state.get("testCommand")))

print("\n[4] running the tests reports which ones failed")
started = time.time()
kind, body = act(c, {"intent": "testProject", "path": PROJECT}, timeout=600)
elapsed = time.time() - started
check("the run completed", kind == "result", json.dumps(body)[:140])

report = None
if kind == "result":
    text = (body.get("output") or {}).get("text")
    try:
        report = json.loads(text) if text else None
    except (ValueError, TypeError):
        report = None

check("and produced a structured report", report is not None,
      (str(text)[:100] if kind == "result" else ""))
if report:
    # The fixture has exactly two failing tests, on purpose.
    check("it did not pass", not report["succeeded"], json.dumps(report)[:100])
    check("the failure count is right", report.get("failed") == 2, str(report.get("failed")))
    check("each failure is named", len(report["failures"]) == 2,
          ", ".join(f["name"] for f in report["failures"]))
    check("with the file and line", all(f.get("location") for f in report["failures"]),
          json.dumps([f.get("location") for f in report["failures"]]))
    check("and the runner's own message",
          all("Expectation failed" in f.get("message", "") for f in report["failures"]))
    # The summary line is not a test.
    check("the run summary is not reported as a failing test",
          not any("run with" in f["name"] for f in report["failures"]))

check("through a deterministic command, not a UI", elapsed < 300, "%.0fs" % elapsed)
if kind == "result":
    method = body.get("executionMethod") or {}
    check("at the adapter tier", method.get("tier", 99) <= 3, json.dumps(method)[:110])

print("\n[5] and running the project runs the project, not a Run button")
started = time.time()
kind, body = act(c, {"intent": "runProject", "path": PROJECT}, timeout=600)
elapsed = time.time() - started
check("the project ran", kind == "result", json.dumps(body)[:140])
if kind == "result":
    output = (body.get("output") or {})
    text = output.get("stdout") or output.get("text") or ""
    # The program's own output, read back — not "the run command exited 0".
    check("and its output came back", "fixture ran: 2 + 2 = 4" in text, text.strip()[:80])
    method = body.get("executionMethod") or {}
    check("through the project's own tooling", method.get("tier", 99) <= 3, json.dumps(method)[:110])
print("        (%.0fs)" % elapsed)

c.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL EDITOR CHECKS PASSED")
