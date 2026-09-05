"""Phase 5 acceptance: approval inversion against a real daemon and a real robot.

The daemon has no human to ask. Every risky action it is handed has to travel back out over the
socket as a question, and the answer that comes back is the only thing that may authorize it.
This drives that against a real `airobotd` — real accessibility, real command guard, real action
engine — with a hand-written client, so nothing in the loop is a Swift mock of itself.
"""

import json, select, socket, sys, threading, time

SOCK = sys.argv[1]
MODE = sys.argv[2] if len(sys.argv) > 2 else "guarded"
FAILURES = []


def check(label, condition, detail=""):
    status = "ok  " if condition else "FAIL"
    print("        [%s] %s%s" % (status, label, ("  — " + detail) if detail else ""))
    if not condition:
        FAILURES.append(label)


class Client:
    """A JSON-RPC peer that answers as well as asks."""

    def __init__(self, name, capabilities):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.connect(SOCK)
        self.s.setblocking(False)
        self.buf = b""
        self.n = 0
        self.responses = {}
        self.prompts = []
        self.answer = None          # callable(payload) -> decision dict, or None to ignore
        self.lock = threading.Lock()
        self.name = name
        self.call("daemon.hello", {
            "client": name, "clientVersion": "0", "capabilities": capabilities,
        })

    def send(self, method, params=None):
        self.n += 1
        message = {"jsonrpc": "2.0", "id": self.n, "method": method}
        if params is not None:
            message["params"] = params
        self.s.sendall((json.dumps(message) + "\n").encode())
        return self.n

    def reply(self, request_id, result):
        message = {"jsonrpc": "2.0", "id": request_id, "result": result}
        self.s.sendall((json.dumps(message) + "\n").encode())

    def _pump(self, timeout):
        end = time.time() + timeout
        while time.time() < end:
            ready, _, _ = select.select([self.s], [], [], max(0.02, end - time.time()))
            if not ready:
                continue
            try:
                chunk = self.s.recv(1 << 20)
            except BlockingIOError:
                continue
            if not chunk:
                return False
            self.buf += chunk
            while b"\n" in self.buf:
                line, self.buf = self.buf.split(b"\n", 1)
                if not line.strip():
                    continue
                self._dispatch(json.loads(line))
        return True

    def _dispatch(self, message):
        if message.get("method") == "approval.request":
            payload = message["params"]
            self.prompts.append(payload)
            if self.answer is not None:
                decision = self.answer(payload)
                self.reply(message["id"], {
                    "requestID": payload["requestID"], "decision": decision,
                })
            return
        if message.get("id") is not None and ("result" in message or "error" in message):
            self.responses[message["id"]] = message

    def call(self, method, params=None, timeout=30):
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


def perform(client, command, task=None):
    """Ask the daemon to run a command — medium risk, so it must be approved."""
    params = {"intent": {
        "intent": "runCommand",
        "command": {"executable": command[0], "arguments": command[1:]},
    }}
    if task:
        params["taskID"] = task
    return client.call("action.perform", params)


def result_of(response):
    """An action that was refused comes back as a *successful* RPC call carrying a failed
    ActionResult — the call worked, the action did not. Flatten both into one shape."""
    if "error" in response:
        return ("error", response["error"])
    action = response["result"].get("result", response["result"])
    if action.get("success") is False:
        return ("error", action.get("error", {"message": "action failed"}))
    return ("result", action)


def finish():
    print("\n" + "=" * 78)
    if FAILURES:
        print("%d CHECK(S) FAILED:" % len(FAILURES))
        for failure in FAILURES:
            print("  - %s" % failure)
        sys.exit(1)
    print("ALL CHECKS PASSED")
    sys.exit(0)


if MODE == "floor":
    print("=" * 78)
    print("Phase 6 — rate limit, circuit breaker and the kill switch")
    print("=" * 78)
    print("\n[1] the circuit breaker opens on repeated failure")
    # `/usr/bin/false` always exits 1. Run first, while there is still rate budget: the two
    # controls share one floor, and a rate limit would mask the breaker entirely.
    breaker = Client("phase6-breaker", ["events", "interactive", "approval"])
    breaker.answer = lambda payload: {"decision": "approved"}
    opened = None
    failures = 0
    for _ in range(6):
        kind, body = result_of(perform(breaker, ["/usr/bin/false"]))
        if kind == "error" and body.get("error") == "circuitOpen":
            opened = body
            break
        if kind == "error":
            # The command exits 1; which executor reports it last depends on the fallback chain,
            # so what matters is that it failed, not which tier said so.
            failures += 1
            continue
        break
    check("it failed on its own terms first", failures >= 1, "%d failure(s)" % failures)
    check("then the breaker opened", opened is not None,
          json.dumps(opened)[:150] if opened else "never opened")
    if opened:
        check("reporting how long to wait", float(opened.get("retryInSeconds", 0)) > 0,
              str(opened.get("retryInSeconds")))
    # Closed before the next client connects. Approval goes to whichever connected client is
    # best placed to reach a human — the longest-connected interactive one — so two clients that
    # both act while only one is pumping means the other's prompts expire unanswered. That is
    # the router working as designed, not something to route around inside the daemon.
    breaker.close()
    time.sleep(0.2)

    tight = Client("phase6-floor", ["events", "interactive", "approval"])
    tight.answer = lambda payload: {"decision": "approved"}

    print("\n[2] the rate limit stops a runaway")
    limited = None
    allowed = 0
    for _ in range(12):
        kind, body = result_of(perform(tight, ["/usr/bin/true"]))
        if kind == "result":
            allowed += 1
            continue
        if body.get("error") == "rateLimited":
            limited = body
            break
        break
    check("some actions ran", allowed >= 1, "%d ran" % allowed)
    check("then the limit stopped it", limited is not None,
          json.dumps(limited)[:150] if limited else "never limited")
    if limited:
        check("naming the limit", limited.get("limit") == 6, str(limited.get("limit")))

    print("\n[3] the kill switch refuses everything until it is reset")
    stopped = tight.call("control.stop", {"reason": "acceptance test"})
    check("the daemon reports itself stopped",
          stopped.get("result", {}).get("mode") == "stopped", json.dumps(stopped)[:120])

    response = tight.call("state.snapshot")
    check("observing still works while stopped", "result" in response, json.dumps(response)[:120])

    kind, body = result_of(perform(tight, ["/usr/bin/true"]))
    check("acting does not", kind == "error", json.dumps(body)[:140])

    resumed = tight.call("control.reset")
    check("and a reset brings it back",
          resumed.get("result", {}).get("mode") == "running", json.dumps(resumed)[:120])
    tight.close()
    finish()


if MODE == "read-only":
    print("=" * 78)
    print("Phase 6 — the read-only access profile")
    print("=" * 78)
    reader = Client("phase6-reader", ["events", "interactive", "approval"])
    reader.answer = lambda payload: {"decision": "approved"}

    hello = reader.call("daemon.info")["result"]
    check("the daemon reports the profile it enforces", hello["accessProfile"] == "read-only",
          hello["accessProfile"])

    print("\n[1] observing is still allowed")
    snapshot = reader.call("state.snapshot")
    check("state.snapshot works", "result" in snapshot)

    print("\n[2] shell commands are refused by the profile")
    kind, body = result_of(perform(reader, ["/usr/bin/true"]))
    check("refused", kind == "error" and body.get("error") == "refusedBySafetyPolicy",
          json.dumps(body)[:150])
    check("naming the profile rule", kind == "error" and body.get("rule") == "profile",
          str(body.get("rule")))
    check("without asking anybody", len(reader.prompts) == 0, "%d prompt(s)" % len(reader.prompts))

    print("\n[3] and so is anything that changes the screen")
    response = reader.call("action.perform", {"intent": {"intent": "press", "query": {"text": "Continue"}}})
    kind, body = result_of(response)
    check("refused", kind == "error", json.dumps(body)[:150])
    check("as a profile decision, not a rate limit",
          kind == "error" and body.get("error") == "refusedBySafetyPolicy", json.dumps(body)[:120])
    check("still nobody asked", len(reader.prompts) == 0, "%d prompt(s)" % len(reader.prompts))

    print("\n[4] a client cannot widen its own envelope")
    # There is no method for it. If one is ever added, this stops passing.
    methods = reader.call("daemon.hello", {
        "client": "probe", "clientVersion": "0", "capabilities": [],
    })
    check("no profile-setting method is advertised",
          not any("profile" in m for m in hello.get("methods", []) +
                  (methods.get("result", {}).get("methods", []) if "result" in methods else [])),
          "handshake methods checked")
    reader.close()
    finish()


print("=" * 78)
print("Phase 5 — approval inversion")
print("=" * 78)

# ---------------------------------------------------------------------------------------------
print("\n[1] a client that cannot ask a human")
script = Client("phase5-script", ["events"])
kind, body = result_of(perform(script, ["/usr/bin/true"]))
check("the action is refused", kind == "error", json.dumps(body)[:120])
check("refused for want of an approver",
      kind == "error" and "approval" in json.dumps(body).lower(),
      body.get("message", "") if kind == "error" else "")
script.close()

# ---------------------------------------------------------------------------------------------
print("\n[2] a client that can, and says no")
gui = Client("phase5-gui", ["events", "interactive", "approval"])
hello = gui.call("daemon.info")
gui.answer = lambda payload: {"decision": "denied", "reason": "not this time"}
kind, body = result_of(perform(gui, ["/usr/bin/true"]))
check("the daemon asked", len(gui.prompts) == 1, "%d prompt(s)" % len(gui.prompts))
if gui.prompts:
    prompt = gui.prompts[0]
    check("the prompt names the command",
          "/usr/bin/true" in json.dumps(prompt), json.dumps(prompt.get("intent"))[:90])
    # Named, not ordinal: a client in another language must be able to show a person what they
    # are being asked without knowing Swift's case order.
    check("the prompt carries a named risk level",
          prompt.get("risk") in ("medium", "high", "critical"), str(prompt.get("risk")))
    check("the prompt carries an expiry", int(prompt.get("expiresInMilliseconds", 0)) > 0,
          str(prompt.get("expiresInMilliseconds")))
check("a no denies the action", kind == "error", json.dumps(body)[:120])
check("the human's reason survives", "not this time" in json.dumps(body))

# ---------------------------------------------------------------------------------------------
print("\n[3] the same client, saying yes")
gui.prompts.clear()
gui.answer = lambda payload: {"decision": "approved"}
kind, body = result_of(perform(gui, ["/usr/bin/true"]))
check("the daemon asked again", len(gui.prompts) == 1, "%d prompt(s)" % len(gui.prompts))
check("a yes runs it", kind == "result" and body.get("success") is True, json.dumps(body)[:160])

# ---------------------------------------------------------------------------------------------
print("\n[4] approve for the rest of the task")
gui.prompts.clear()
gui.answer = lambda payload: {"decision": "approvedForSession"}
kind, first = result_of(perform(gui, ["/usr/bin/true"], task="phase5-task"))
check("the first one asked", len(gui.prompts) == 1, "%d prompt(s)" % len(gui.prompts))
check("and ran", kind == "result" and first.get("success") is True)

gui.answer = lambda payload: {"decision": "denied", "reason": "should never be asked"}
kind, second = result_of(perform(gui, ["/usr/bin/true"], task="phase5-task"))
check("the second one was not asked", len(gui.prompts) == 1, "%d prompt(s)" % len(gui.prompts))
check("and ran on the grant", kind == "result" and second.get("success") is True)

kind, other = result_of(perform(gui, ["/usr/bin/true"], task="phase5-other-task"))
check("a different task is asked afresh", len(gui.prompts) == 2, "%d prompt(s)" % len(gui.prompts))
check("and is denied", kind == "error", json.dumps(other)[:120])

# ---------------------------------------------------------------------------------------------
print("\n[5] a client that takes the prompt and never answers")
gui.answer = None
started = time.time()
kind, body = result_of(perform(gui, ["/usr/bin/true"], task="phase5-silent"))
elapsed = time.time() - started
check("silence denies", kind == "error", json.dumps(body)[:120])
check("and it did not wait forever", elapsed < 15, "%.1fs" % elapsed)
gui.close()

# ---------------------------------------------------------------------------------------------
print("\n[6] the safety floor holds even when the human says yes")
# `rm -rf /` is refused by the floor before anybody is asked. This client answers *yes* to
# everything, so if the prompt ever arrives the check fails — and the command still never runs.
guarded = Client("phase5-guard", ["events", "interactive", "approval"])
guarded.answer = lambda payload: {"decision": "approved"}
kind, body = result_of(perform(guarded, ["/bin/rm", "-rf", "/"], task="phase5-guard"))
check("refused", kind == "error", json.dumps(body)[:150])
check("by the safety floor, not by approval",
      kind == "error" and body.get("error") == "refusedBySafetyPolicy", json.dumps(body)[:120])
check("naming the rule", kind == "error" and body.get("rule") == "denied-command",
      str(body.get("rule")))
check("and the human was never asked", len(guarded.prompts) == 0,
      "%d prompt(s)" % len(guarded.prompts))
check("so nothing was executed", kind == "error" and "processFailed" not in json.dumps(body))

print("\n[7] writing into a protected path is refused the same way")
kind, body = result_of(perform(guarded, ["/bin/rm", "/System/Library/CoreServices/SystemVersion.plist"]))
check("refused", kind == "error" and body.get("error") == "refusedBySafetyPolicy",
      json.dumps(body)[:150])
check("naming the path rule", kind == "error" and body.get("rule") == "protected-path",
      str(body.get("rule")))
check("still never asked", len(guarded.prompts) == 0, "%d prompt(s)" % len(guarded.prompts))

print("\n[8] reading from the same path is not refused")
kind, body = result_of(perform(guarded, ["/bin/cat", "/System/Library/CoreServices/SystemVersion.plist"]))
check("allowed after approval", kind == "result", json.dumps(body)[:120])
check("and it was approved, not waved through", len(guarded.prompts) == 1,
      "%d prompt(s)" % len(guarded.prompts))
guarded.close()

finish()
