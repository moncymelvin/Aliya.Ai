"""Phase 19: what happens to a skill between being proposed and being trusted.

A skill is a list of actions this machine will take without being asked again, so the interesting
question is not whether skills can be stored — it is what it takes for one to be trusted, what
happens when one stops working, and what happens to the old version when a better one appears.
Every state change here is driven by real runs against a real application.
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


def skill_document(name, steps, triggers):
    return {
        "id": name.replace(" ", "-"),
        "name": name,
        "description": "acceptance fixture",
        "triggerPhrases": triggers,
        "preconditions": [],
        "steps": steps,
        "verification": [],
        "status": "candidate",
        "version": 1,
        "successCount": 0,
        "failureCount": 0,
        "confidence": 0.5,
        "createdAt": "2026-09-02T00:00:00Z",
        "updatedAt": "2026-09-02T00:00:00Z",
    }


def step(target, verification=None):
    body = {
        "id": "step-" + target.replace(" ", "-").lower(),
        "description": "press " + target,
        "intent": {"intent": "press", "query": {"text": target}},
        "isOptional": False,
        "retryCount": 0,
        "timeout": 20,
    }
    if verification:
        body["verification"] = verification
    return body


def find(client, skill_id):
    for summary in client.call("skills.list", {})["result"]["skills"]:
        if summary["id"] == skill_id:
            return summary
    return None


print("=" * 78)
print("Phase 19 — a skill's life")
print("=" * 78)

c = Client("phase19", ["events", "interactive", "approval"])
c.answer = lambda payload: {"decision": "approved"}

print("\n[1] a proposed skill is stored as a candidate, whatever the document claims")
document = skill_document(
    "bring the reactor to steady state",
    [step("Engage Cascade"), step("Stabilise Core")],
    ["reactor steady state", "steady state"],
)
document["status"] = "active"          # the document lies about being proven
document["successCount"] = 99
response = c.call("skills.save", {"document": document})
if "error" in response:
    print("        skills.save rejected the document: " + json.dumps(response["error"])[:400])
saved = response.get("result", {"summary": {"id": "", "status": "", "successCount": -1}})
check("it was saved", saved.get("summary", {}).get("id") == document["id"], json.dumps(saved)[:140])
check("as a candidate, not as the document claimed",
      saved["summary"]["status"] == "candidate", saved["summary"]["status"])
check("and the daemon says it downgraded it", saved.get("downgradedToCandidate") is True, json.dumps(saved)[:160])
check("its claimed success record was not believed",
      saved["summary"]["successCount"] == 0, str(saved["summary"]["successCount"]))

print("\n[2] an unproven skill is never selected automatically")
started = c.call("task.start", {"goal": "reactor steady state", "allowExternalReasoning": False})
task_id = started["result"]["taskID"]
result = c.call("task.await", {"taskID": task_id, "timeoutSeconds": 90}, timeout=100)["result"]
trace = " | ".join(result.get("trace", []))
check("the goal did not run the candidate", result.get("strategy") != "storedSkill",
      str(result.get("strategy")))
check("and the robot said no skill matched", "no stored skill" in trace, trace[:140])
check("the application was not touched", status(c) == "Reactor: dormant", str(status(c)))

print("\n[3] a person can run it deliberately — that is the only way it is ever tried")
first = c.call("skills.run", {"skillID": document["id"]}, timeout=120)["result"]
check("the first deliberate run succeeded", first.get("success") is True,
      json.dumps(first.get("error") or {})[:140])
check("and the application reached steady state", status(c) == "Reactor: steady state",
      str(status(c)))
check("one good run is not enough to trust it",
      find(c, document["id"])["status"] == "candidate", find(c, document["id"])["status"])

# Put the fixture back to where it started before running it again.
c.call("action.perform", {"intent": {"intent": "press", "query": {"text": "Purge Manifold"}}})
time.sleep(1)
check("the fixture is back to dormant", status(c) == "Reactor: dormant", str(status(c)))

second = c.call("skills.run", {"skillID": document["id"]}, timeout=120)["result"]
check("the second run succeeded too", second.get("success") is True,
      json.dumps(second.get("error") or {})[:140])
summary = find(c, document["id"])
check("now it is trusted", summary["status"] == "active", summary["status"])
check("its confidence reflects the record", summary["confidence"] > 0.5,
      "%.2f after %d run(s)" % (summary["confidence"], summary["successCount"]))

print("\n[4] once trusted, it is selected for the goal by itself")
c.call("action.perform", {"intent": {"intent": "press", "query": {"text": "Purge Manifold"}}})
time.sleep(1)
started = c.call("task.start", {"goal": "reactor steady state", "allowExternalReasoning": False})
result = c.call("task.await", {"taskID": started["result"]["taskID"], "timeoutSeconds": 120},
                timeout=140)["result"]
check("the goal ran the stored skill", result.get("strategy") == "storedSkill",
      str(result.get("strategy")))
check("and it worked", result.get("success") is True, json.dumps(result.get("error") or {})[:140])
check("the application is at steady state again", status(c) == "Reactor: steady state", str(status(c)))

print("\n[5] a failing skill records where and why it failed")
broken = skill_document(
    "press a control that is not there",
    [step("Engage Cascade"), step("Detonate Core")],
    ["detonate the core"],
)
c.call("skills.save", {"document": broken})
for _ in range(2):
    c.call("skills.run", {"skillID": broken["id"]}, timeout=120)
    time.sleep(0.5)

failures = c.call("skills.runs", {"skillID": broken["id"], "limit": 10})["result"]
check("the failures are grouped by step", len(failures.get("failures", [])) >= 1,
      json.dumps(failures.get("failures"))[:200])
if failures.get("failures"):
    worst = failures["failures"][0]
    check("naming the step that failed", "Detonate" in json.dumps(worst), json.dumps(worst)[:160])
    check("and classifying why", worst.get("kind") in ("targetNotFound", "executionUnavailable"),
          str(worst.get("kind")))
    check("with a count, not just the last one", worst.get("occurrences") == 2,
          str(worst.get("occurrences")))
check("a candidate that failed twice is abandoned",
      find(c, broken["id"])["status"] == "deprecated", find(c, broken["id"])["status"])

print("\n[6] a revision that proves itself replaces the version it came from")
revision = skill_document(
    "bring the reactor to steady state",
    [step("Purge Manifold"), step("Engage Cascade"), step("Stabilise Core")],
    ["reactor steady state", "steady state"],
)
revision["id"] = document["id"] + "-v2"
revision["parentID"] = document["id"]
revision["version"] = 2
c.call("skills.save", {"document": revision})

check("the original is still the one that runs",
      find(c, document["id"])["status"] == "active", find(c, document["id"])["status"])

for _ in range(2):
    outcome = c.call("skills.run", {"skillID": revision["id"]}, timeout=120)["result"]
    check("the revision ran cleanly", outcome.get("success") is True,
          json.dumps(outcome.get("error") or {})[:140])

check("the revision is now trusted", find(c, revision["id"])["status"] == "active",
      find(c, revision["id"])["status"])
check("and the version it came from stepped aside",
      find(c, document["id"])["status"] == "superseded", find(c, document["id"])["status"])
check("which is kept, not deleted", find(c, document["id"]) is not None)

started = c.call("task.start", {"goal": "reactor steady state", "allowExternalReasoning": False})
result = c.call("task.await", {"taskID": started["result"]["taskID"], "timeoutSeconds": 120},
                timeout=140)["result"]
check("and the goal now runs the revision",
      (result.get("skillRun") or {}).get("skillID") == revision["id"],
      json.dumps(result.get("skillRun") or {})[:160])

c.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL SKILL LIFECYCLE CHECKS PASSED")
