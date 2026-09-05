"""Phase 15 acceptance: an Xcode project, built, tested and run from the command line.

Xcode's UI is the wrong thing to automate and this check is the argument for that. Building
returns an exit code and diagnostics with file and line; testing returns which tests failed and
where; running produces a launched application whose window the robot can then read. Every one of
those is a fact. The same three things done through the UI would be a progress bar, a navigator
pane to scrape, and a guess.
"""

import json, os, select, socket, sys, time

SOCK, PROJECT = sys.argv[1], sys.argv[2]
BUNDLE = "com.airobot.xcodefixture"
SOURCE = os.path.join(PROJECT, "Fixture", "AppDelegate.swift")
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



def banner(client):
    """The fixture app's own label, read out of the Simulator's accessibility tree."""
    state = client.call("state.observe", {
        "scope": {"application": {"name": "Simulator"}}, "includeElements": True,
    })["result"]["state"]
    for element in state.get("elements", {}).values():
        if element.get("stableID") == "fixture.banner":
            return element.get("label") or element.get("elementDescription")
    return None


print("=" * 78)
print("Phase 15 — Xcode, without Xcode's UI")
print("=" * 78)

c = Client("phase15", ["events", "interactive", "approval"])

print("\n[1] the project builds, for a destination it worked out itself")
started = time.time()
kind, body = act(c, {"intent": "buildProject", "path": PROJECT}, timeout=1800)
elapsed = time.time() - started
check("the build succeeded", kind == "result", json.dumps(body)[:160])
if kind == "result":
    method = body.get("executionMethod") or {}
    check("through the command line, not the Build button", method.get("tier", 99) <= 3,
          json.dumps(method)[:110])
    detail = (method.get("detail") or "") + " " + (body.get("detail") or "")
    check("it names the scheme it built", "Fixture" in detail, detail[:110])
    # The scheme is an iOS one, so the only way to build it is against a simulator destination.
    check("and the simulator destination it chose", "iOS" in detail or "iPhone" in detail, detail[:110])
print("        (%.0fs)" % elapsed)

print("\n[2] a broken build is reported as diagnostics, with file and line")
original = open(SOURCE).read()
open(SOURCE, "w").write(original.replace("super.viewDidLoad()", "super.viewDidLoad(", 1))
try:
    kind, body = act(c, {"intent": "buildProject", "path": PROJECT}, timeout=1800)
    check("the build failed", kind == "error", json.dumps(body)[:110])
    message = json.dumps(body)
    check("the compiler's own message is reported", "error" in message.lower(), message[:160])
    check("with the file it is in", "AppDelegate.swift" in message, message[:160])
    check("not three thousand lines of build log", len(message) < 4000, "%d bytes" % len(message))
finally:
    open(SOURCE, "w").write(original)

print("\n[3] the tests run, and the failures are named")
started = time.time()
kind, body = act(c, {"intent": "testProject", "path": PROJECT}, timeout=3600)
elapsed = time.time() - started
check("the test run completed", kind == "result", json.dumps(body)[:160])

report = None
if kind == "result":
    text = (body.get("output") or {}).get("text")
    try:
        report = json.loads(text) if text else None
    except (ValueError, TypeError):
        report = None

check("and produced a structured report", report is not None)
if report:
    # The fixture has three tests, two of which fail on purpose.
    check("it did not pass", not report["succeeded"])
    check("the counts are right", (report.get("total"), report.get("failed")) == (3, 2),
          "%s total, %s failed" % (report.get("total"), report.get("failed")))
    names = sorted(f["name"] for f in report["failures"])
    check("both failing tests are named by their real names",
          names == ["FixtureTests.testAdditionIsWrong", "FixtureTests.testSubtractionIsWrong"],
          ", ".join(names))
    check("the passing test is not among them", "testAdditionWorks" not in json.dumps(names))
    check("each failure carries a file and line",
          all(f.get("location", "").endswith((":10", ":14")) for f in report["failures"]),
          json.dumps([f.get("location") for f in report["failures"]]))
    check("and the assertion's own message",
          all("XCTAssertEqual failed" in f.get("message", "") for f in report["failures"]),
          (report["failures"][0].get("message") or "")[:90] if report["failures"] else "")
print("        (%.0fs)" % elapsed)

print("\n[4] running it puts the app on a simulator and it comes up")
kind, body = act(c, {"intent": "runProject", "path": PROJECT}, timeout=1800)
check("the application launched", kind == "result", json.dumps(body)[:600])
if kind == "result":
    check("its bundle identifier is reported", (body.get("output") or {}).get("text") == BUNDLE,
          str((body.get("output") or {}).get("text")))
    method = body.get("executionMethod") or {}
    check("still without clicking anything", method.get("tier", 99) <= 3, json.dumps(method)[:110])

label = None
deadline = time.time() + 20
while time.time() < deadline and label is None:
    label = banner(c)
    if label is None:
        time.sleep(0.5)
check("and the robot can read the running app's own screen", label == "Fixture Running", str(label))

apps = c.call("simulator.applications")["result"]["applications"]
check("the device agrees the app is installed",
      any(a["bundleIdentifier"] == BUNDLE for a in apps),
      ", ".join(a["bundleIdentifier"] for a in apps[:4]))

c.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL XCODE CHECKS PASSED")
