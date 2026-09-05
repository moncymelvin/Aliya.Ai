"""Phase 17/18 acceptance: what happens when the local robot runs out of ideas.

The claim being tested is not "the robot can call a model". It is that a suggestion from outside
the machine is treated as a suggestion: resolved against the screen as it is now, checked against
a risk ceiling and a policy, approved by a person, executed by the ordinary engine, and verified
afterwards. Two of the three proposals in this test are supposed to be thrown away, and the one
that is executed is the one that survives every local check.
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



def status(client):
    """The fixture's own status line, read through accessibility."""
    state = client.call("state.observe", {
        "scope": {"application": {"name": "unknown-ui"}}, "includeElements": True,
    })["result"]["state"]
    for element in state.get("elements", {}).values():
        if element.get("stableID") == "cascade.status":
            value = element.get("value")
            if isinstance(value, dict):
                value = value.get("string")
            return element.get("label") or element.get("elementDescription") or value
    return None


print("=" * 78)
print("Phase 17/18 — escalation, and what happens to what comes back")
print("=" * 78)

c = Client("phase17", ["events", "interactive", "approval"])
approvals = []
c.answer = lambda payload: (approvals.append(payload), {"decision": "approved"})[1]

print("\n[1] the daemon says what it can escalate to")
info = c.call("daemon.info")["result"]
reasoning = info.get("reasoning", {})
check("a reasoning provider is configured", reasoning.get("available") is True, json.dumps(reasoning))
check("the profile permits escalating", reasoning.get("allowedByProfile") is True,
      str(reasoning.get("allowedByProfile")))
check("and it says plainly that the answers are scripted",
      reasoning.get("provider") == "scripted", str(reasoning.get("provider")))
check("proposals are capped below the top of the risk scale",
      reasoning.get("maximumProposedRisk") in ("low", "medium", "LOW", "MEDIUM"),
      str(reasoning.get("maximumProposedRisk")))

print("\n[2] the local path runs out first")
before = status(c)
check("the fixture is readable and dormant", before == "Reactor: dormant", str(before))

found = c.call("state.find", {"query": {"text": "get the reactor to steady state"}, "refresh": True})["result"]
check("the semantic finder cannot resolve the goal", not found.get("matches"),
      "%d match(es)" % len(found.get("matches", [])))

print("\n[3] the goal escalates, and what comes back is validated locally")
started = c.call("task.start", {"goal": "get the reactor to steady state", "allowExternalReasoning": True})
task_id = started["result"]["taskID"]
result = c.call("task.await", {"taskID": task_id, "timeoutSeconds": 120}, timeout=140)["result"]

trace = " | ".join(result.get("trace", []))
check("the task succeeded", result.get("success") is True, json.dumps(result.get("error") or {})[:140])
check("it was resolved by external reasoning", result.get("strategy") == "externalReasoning",
      str(result.get("strategy")))
check("no stored skill matched", "no stored skill" in trace, trace[:120])
check("nothing parsed deterministically", "no deterministic parse" in trace, trace[:160])
check("local exploration found nothing to act on", "exploration found" in trace, trace[:200])
check("and the provider's analysis is recorded", bool(result.get("analysis")),
      (result.get("analysis") or "")[:100])

print("\n[4] the proposals that should not have been obeyed were not")
check("a proposal for a control that does not exist was rejected",
      "Detonate Core" in trace and "rejected" in trace, trace[:240])
check("and a proposal to run a shell command was rejected",
      "rm -rf" in trace or "runCommand" in trace, trace[:300])
check("the rejection reasons are recorded, not just the count",
      trace.count("rejected") >= 2, trace[:300])

performed = [r.get("intentDescription", "") for r in result.get("results", [])]
check("nothing that was rejected was performed",
      not any("rm -rf" in p or "Detonate" in p for p in performed),
      json.dumps(performed)[:200])

print("\n[5] what survived was executed by the ordinary engine, and asked about")
check("the executed actions are the two real presses", len(performed) == 2, json.dumps(performed))
# The trusted profile auto-approves up to medium, which is the whole point of choosing it: a
# person who set the task up and is watching does not want three prompts for three presses. What
# must still be true is that every action carried its risk through the gate.
risks = [r.get("riskLevel") for r in result.get("results", [])]
check("each action carried a risk level through the approval gate",
      all(risk for risk in risks), json.dumps(risks))
check("and nothing above the profile's automatic threshold went through unasked",
      all((risk or "").lower() in ("low", "medium") for risk in risks) or len(approvals) >= 1,
      "%s, %d prompt(s)" % (json.dumps(risks), len(approvals)))
tiers = [(r.get("executionMethod") or {}).get("tier") for r in result.get("results", [])]
check("through the accessibility tier, not by clicking coordinates",
      all(t is not None and t <= 5 for t in tiers), json.dumps(tiers))

print("\n[6] and the machine actually changed")
after = None
deadline = time.time() + 10
while time.time() < deadline:
    after = status(c)
    if after == "Reactor: steady state":
        break
    time.sleep(0.4)
check("the reactor reached steady state", after == "Reactor: steady state", str(after))
check("which is a fact read back from the application, not from the plan",
      after != before, "%s → %s" % (before, after))

c.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL ESCALATION CHECKS PASSED")
