"""Phase 16 acceptance: does the robot know whether what it did actually worked?

An executor reporting success means it performed an action, not that the action achieved
anything. This checks the layer that closes that gap: every step carries an expectation, the
expectation is evaluated against the world afterwards, failures are classified into the categories
recovery acts on, retries are bounded, and refusals are not retried at all.

The last of those is the one that matters most. A robot that retries past a person's "no" has
turned a control into a speed bump.
"""

import json, select, socket, sys, time

SOCK, READ_ONLY_SOCK = sys.argv[1], sys.argv[2]
FAILURES = []


def check(label, condition, detail=""):
    print("        [%s] %s%s" % ("ok  " if condition else "FAIL", label,
                                 ("  — " + detail) if detail else ""))
    if not condition:
        FAILURES.append(label)


class Client:
    def __init__(self, name, capabilities, sock=None):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.connect(sock or SOCK)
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



def task(client, goal, timeout=180, external=False):
    """Start a goal and wait for it. Tasks outlive the connection, so starting and awaiting are
    two calls; this check only ever wants the finished result."""
    started = client.call("task.start", {"goal": goal, "allowExternalReasoning": external})
    if "error" in started:
        return None, started["error"]
    task_id = started["result"]["taskID"]
    finished = client.call(
        "task.await", {"taskID": task_id, "timeoutSeconds": timeout}, timeout=timeout + 10
    )
    if "error" in finished:
        return None, finished["error"]
    return finished["result"], None


print("=" * 78)
print("Phase 16 — did it actually work?")
print("=" * 78)

c = Client("phase16", ["events", "interactive", "approval"])
approvals = []
c.answer = lambda payload: (approvals.append(payload), {"decision": "approved"})[1]

print("\n[1] a step is verified against the world, not against its own report")
result, error = task(c, "launch Calculator")
check("the task succeeded", result is not None and result["success"], json.dumps(error or {})[:140])
steps = (result or {}).get("steps", [])
check("it recorded a step", len(steps) == 1, json.dumps(steps)[:120])
if steps:
    step = steps[0]
    check("with an expectation stated in advance", "running" in step.get("expected", ""),
          step.get("expected"))
    check("which was checked against the machine", step.get("verification") == "verified",
          step.get("verification"))
    check("in one attempt", len(step.get("attempts", [])) == 1,
          "%d attempt(s)" % len(step.get("attempts", [])))

print("\n[2] what cannot be verified is reported as unverified, not as verified")
result, error = task(c, "focus Calculator")
focus_steps = (result or {}).get("steps", [])
check("focusing is verifiable", any(s.get("verification") == "verified" for s in focus_steps),
      json.dumps([s.get("verification") for s in focus_steps]))

# A press has no general consequence, so nothing is claimed about it.
result, error = task(c, "press AC")
press_steps = (result or {}).get("steps", [])
check("a press is not claimed to be verified",
      all(s.get("verification") in ("notChecked", "unverifiable") for s in press_steps),
      json.dumps([s.get("verification") for s in press_steps]))
check("and no step claims a verification it did not make",
      not any(s.get("verification") == "verified" and not s.get("expected") for s in press_steps),
      json.dumps(press_steps)[:120])

print("\n[3] a failure is classified, retried a bounded number of times, and then stops")
started = time.time()
result, error = task(c, "press A Button That Does Not Exist Anywhere")
elapsed = time.time() - started
check("the task failed", result is not None and not result["success"], json.dumps(error or {})[:140])
missing_steps = (result or {}).get("steps", [])
check("a step was recorded for it", len(missing_steps) >= 1, json.dumps(missing_steps)[:160])
if missing_steps:
    step = missing_steps[0]
    attempts = step.get("attempts", [])
    check("the failure was classified", step.get("failure") in ("targetNotFound", "executionUnavailable"),
          str(step.get("failure")))
    check("it was retried", len(attempts) > 1, "%d attempt(s)" % len(attempts))
    check("but not indefinitely", len(attempts) <= 3, "%d attempt(s)" % len(attempts))
    check("each attempt recorded what it decided next",
          all(a.get("recovery") for a in attempts[:-1]),
          json.dumps([a.get("recovery") for a in attempts])[:140])
check("and it gave up in seconds, not minutes", elapsed < 60, "%.1fs" % elapsed)

print("\n[4a] a safety refusal is not retried, and is not dressed up as a question")
ro = Client("phase16-readonly", ["events", "interactive", "approval"], sock=READ_ONLY_SOCK)
prompts = []
ro.answer = lambda payload: (prompts.append(payload), {"decision": "approved"})[1]

# The read-only profile does not permit shell commands at all. A structural refusal must not be
# turned into an approval prompt: a question a person cannot usefully answer is noise.
result, error = task(ro, "run `echo hello`")
check("the task did not succeed", result is not None and not result["success"], json.dumps(error or {})[:140])
safety_steps = (result or {}).get("steps", [])
if safety_steps:
    step = safety_steps[0]
    check("classified as a safety refusal", step.get("failure") == "refusedBySafety",
          str(step.get("failure")))
    check("attempted exactly once", len(step.get("attempts", [])) == 1,
          "%d attempt(s)" % len(step.get("attempts", [])))
    check("and gave up rather than retrying",
          "giveUp" in json.dumps(step.get("attempts", [])),
          json.dumps([a.get("recovery") for a in step.get("attempts", [])])[:140])
check("nobody was asked to approve it", not prompts,
      "%d prompt(s)" % len(prompts))

print("\n[5] a person's no is not retried either")
# Both connected clients deny: approvals are routed to whichever interactive client the daemon
# ranks first, so a check that only changes one of them would be testing the ranking.
denied = []
answer = lambda payload: (denied.append(payload), {"decision": "denied", "reason": "not now"})[1]
c.answer = answer
ro.answer = answer

result, error = task(c, "quit Calculator")
check("the task did not succeed", result is not None and not result["success"], json.dumps(error or {})[:140])
refusal_steps = (result or {}).get("steps", [])
check("a step was recorded", len(refusal_steps) >= 1, json.dumps(refusal_steps)[:160])
if refusal_steps:
    step = refusal_steps[0]
    check("classified as a refusal, not as a failure",
          step.get("failure") == "approvalDenied", str(step.get("failure")))
    check("attempted exactly once", len(step.get("attempts", [])) == 1,
          "%d attempt(s)" % len(step.get("attempts", [])))
    check("and no retry was even considered",
          all(a.get("recovery", {}).get("giveUp") is not None
              or "giveUp" in json.dumps(a.get("recovery"))
              for a in step.get("attempts", [])),
          json.dumps([a.get("recovery") for a in step.get("attempts", [])])[:140])

# The refusal must still hold: Calculator is still running.
state = c.call("state.snapshot")["result"]["state"]
check("and the application it refused to quit is still running",
      any("alculator" in (a.get("name") or "") for a in state.get("applications", {}).values()),
      ", ".join(sorted(a.get("name", "") for a in state.get("applications", {}).values())[:6]))

print("\n[6] the record is complete enough to explain itself afterwards")
if refusal_steps:
    step = refusal_steps[0]
    check("the step names the intent it refused", bool(step.get("intent")), str(step.get("intent"))[:80])
    check("and the attempt carries the error text a person would read",
          any(a.get("errorDescription") for a in step.get("attempts", [])),
          json.dumps([a.get("errorDescription") for a in step.get("attempts", [])])[:140])

ro.close()
c.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL RECOVERY CHECKS PASSED")
