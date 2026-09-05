"""Phase 11 acceptance: a visual control loop, with no model anywhere in it.

The target is a game whose *playfield* is drawn with Core Graphics and published nowhere, and
whose *score* is an ordinary accessibility label. So the robot has to use vision to play, and the
result is verified through a completely different channel. Checking a vision system with the same
vision system proves nothing.
"""

import json, os, select, socket, subprocess, sys, time

SOCK = sys.argv[1]
GEOMETRY = json.loads(sys.argv[2])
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

    def call(self, method, params=None, timeout=120):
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


def act(client, intent, timeout=120):
    response = client.call("action.perform", {"intent": intent}, timeout=timeout)
    if "error" in response:
        return ("error", response["error"])
    result = response["result"]["result"]
    if result.get("success") is False:
        return ("error", result.get("error", {}))
    return ("result", result)


def score(client):
    """Read the score through accessibility — a channel the vision path does not touch."""
    found = client.call("state.find", {"query": {"text": "Score"}, "refresh": True})["result"]
    for match in found.get("matches", []):
        value = (match.get("element") or {}).get("value")
        text = value.get("string") if isinstance(value, dict) else value
        if isinstance(text, str) and text.startswith("Score:"):
            return int(text.split(":")[1].strip())
    return None


def grant(seconds=6, rate=12, clicking=True, region=None):
    return {
        "region": region or {
            "origin": {"x": GEOMETRY["x"], "y": GEOMETRY["y"]},
            "size": {"width": GEOMETRY["width"], "height": GEOMETRY["height"]},
        },
        "maximumSeconds": seconds,
        "maximumActionsPerSecond": rate,
        "allowsClicking": clicking,
        "describedTarget": "the target game",
    }


print("=" * 78)
print("Phase 11 — visual control, no model in the loop")
print("=" * 78)

c = Client("phase11", ["events", "interactive", "approval"])

print("\n[1] the playfield is invisible to accessibility")
state = c.call("state.observe", {"scope": "frontmostWindow", "includeElements": True})["result"]["state"]
elements = list(state.get("elements", {}).values())
titles = " ".join(w.get("title") or "" for w in state.get("windows", {}).values())
check("the game window is frontmost", "Target Game" in titles, titles[:70])
# The score is published; the target is not. That asymmetry is the whole test design.
check("the score is published", any("Score" in (e.get("label") or "") or "Score" in str((e.get("value") or {}))
                                    for e in elements))
check("the playfield publishes nothing to aim at", len(elements) < 12, "%d elements" % len(elements))

print("\n[2] the robot plays it, from pixels only")
before = score(c)
check("the score starts at zero", before == 0, str(before))

started = time.time()
kind, body = act(c, {"intent": "beginVisualControl", "grant": grant(seconds=8), "policy": "chase-and-click"})
elapsed = time.time() - started
check("the session ran", kind == "result", json.dumps(body)[:150])
check("the human approved it once, not per action", len(c.prompts) == 1, "%d prompt(s)" % len(c.prompts))
if c.prompts:
    described = json.dumps(c.prompts[0])
    check("and was told exactly what was being granted",
          "actions/s" in described and "up to 8s" in described,
          (c.prompts[0].get("resolvedTarget") or "")[:60])

time.sleep(0.6)
after = score(c)
check("the score went up", after is not None and after > 3, "%s → %s" % (before, after))
check("the session honoured its deadline", 7 <= elapsed <= 14, "%.1fs for an 8s grant" % elapsed)
if kind == "result":
    method = (body.get("executionMethod") or {})
    check("via the visual tier", method.get("executorID") == "visual-control", json.dumps(method)[:90])
    check("and the result is not reported as certain", (body.get("confidence") or 1) <= 0.7,
          str(body.get("confidence")))

print("\n[3] the grant is a bound, not a suggestion")
before = score(c)
kind, body = act(c, {"intent": "beginVisualControl", "grant": grant(seconds=6, clicking=False),
                     "policy": "chase-and-click"})
time.sleep(0.5)
after = score(c)
check("a grant that forbids clicking produces no clicks", after == before, "%s → %s" % (before, after))
check("and the refusals are reported", "refused by the grant" in json.dumps(body), json.dumps(body)[:150])

# A region somewhere else entirely: every action the policy wants is outside it.
elsewhere = {"origin": {"x": 0, "y": 0}, "size": {"width": 40, "height": 40}}
before = score(c)
kind, body = act(c, {"intent": "beginVisualControl", "grant": grant(seconds=4, region=elsewhere),
                     "policy": "chase-and-click"})
time.sleep(0.5)
check("a grant bounded elsewhere cannot touch the game", score(c) == before, str(score(c)))

print("\n[4] the kill switch stops it mid-session")
before = score(c)
request = c.send("action.perform", {"intent": {
    "intent": "beginVisualControl", "grant": grant(seconds=20), "policy": "chase-and-click",
}})
c._pump(2.0)
stopped_at = time.time()
c.call("control.stop", {"reason": "acceptance test"})

deadline = time.time() + 20
while time.time() < deadline and request not in c.responses:
    c._pump(0.3)
took = time.time() - stopped_at
check("the session ended promptly after the stop", request in c.responses and took < 8,
      "%.1fs" % took)
detail = json.dumps(c.responses.get(request, {}))
check("and said why", "stopped by the operator" in detail or "cancelled" in detail, detail[:160])
c.call("control.reset")

print("\n[5] nothing in the loop can reach a model")
# Structural, not behavioural: the realtime module does not depend on the reasoning module, so
# there is no code path from a frame to a network call. A test of behaviour could only show that
# it did not happen this time.
package = open(os.path.join(os.path.dirname(__file__), "..", "Package.swift")).read()
realtime_target = package[package.index('name: "RobotRealtime"'):]
realtime_target = realtime_target[:realtime_target.index("),")]
check("RobotRealtime does not depend on RobotReasoning", "RobotReasoning" not in realtime_target,
      realtime_target.replace("\n", " ")[:120])
check("and the policies are a closed set compiled in, not data",
      "chase-and-click" in open(os.path.join(os.path.dirname(__file__), "..",
                                             "Sources/RobotEngine/VisualControlExecutor.swift")).read())

c.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL VISUAL CONTROL CHECKS PASSED")
