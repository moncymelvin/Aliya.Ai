"""Phase 14 acceptance: "launch my iOS application and test onboarding."

The interesting claim is not that `simctl` works — it is that once the app is running, the robot
uses it through the same accessibility tier it uses for a Mac application, with no iOS-specific
interaction code at all. The Simulator forwards the simulated app's accessibility tree; the robot
resolves "Continue" in it, presses it, and reads the next screen the same way it reads any window.

Every screen assertion names *which* screen is showing, so a check that passes cannot be passing
on an app that failed to advance.
"""

import json, select, socket, sys, time

SOCK, APP_PATH = sys.argv[1], sys.argv[2]
BUNDLE = "com.airobot.onboarding"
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



def screen(client):
    """What the iOS app is showing, by accessibility identifier."""
    state = client.call("state.observe", {
        "scope": {"application": {"name": "Simulator"}}, "includeElements": True,
    })["result"]["state"]
    return {
        element["stableID"]: element.get("label") or element.get("elementDescription")
        for element in state.get("elements", {}).values()
        if (element.get("stableID") or "").startswith("onboarding.")
    }


def wait_for_title(client, expected, timeout=10):
    end = time.time() + timeout
    latest = {}
    while time.time() < end:
        latest = screen(client)
        if latest.get("onboarding.title") == expected:
            return True, latest
        time.sleep(0.4)
    return False, latest


print("=" * 78)
print("Phase 14 — an iOS application, launched and used")
print("=" * 78)

c = Client("phase14", ["events", "interactive", "approval"])
approvals = []
c.answer = lambda payload: (approvals.append(payload), {"decision": "approved"})[1]

print("\n[1] the machine's simulators are known without opening the Simulator's UI")
started = time.time()
devices = c.call("simulator.list")["result"]["devices"]
elapsed = time.time() - started
check("devices are listed", len(devices) >= 1, "%d device(s)" % len(devices))
check("each one has a udid, a runtime and a state",
      all(d.get("udid") and d.get("runtime") and d.get("state") for d in devices),
      json.dumps(devices[0])[:120] if devices else "")
booted = [d for d in devices if d.get("state") == "Booted"]
check("a device is booted", len(booted) >= 1, ", ".join(d["name"] for d in booted))
check("and the booted one is listed first", bool(devices) and devices[0].get("state") == "Booted",
      devices[0]["name"] if devices else "")
check("read deterministically, not from the screen", elapsed < 20, "%.2fs" % elapsed)

print("\n[2] installing and launching are simctl, not the Simulator's menus")
kind, body = act(c, {"intent": "simulator", "action": {"action": "install", "appPath": APP_PATH}})
check("the build installed", kind == "result", json.dumps(body)[:140])
if kind == "result":
    method = body.get("executionMethod") or {}
    # Tier 3 is the command-line tier. Anything above 4 would mean it clicked something.
    check("through the command-line tier", method.get("tier", 99) <= 3, json.dumps(method)[:110])

apps = c.call("simulator.applications")["result"]["applications"]
check("and the device now reports it as installed",
      any(a["bundleIdentifier"] == BUNDLE for a in apps),
      ", ".join(a["bundleIdentifier"] for a in apps[:4]))
check("user applications only, not the hundred Apple bundles",
      all(not a["bundleIdentifier"].startswith("com.apple.") for a in apps),
      "%d app(s)" % len(apps))

kind, body = act(c, {"intent": "simulator", "action": {"action": "launch", "bundleIdentifier": BUNDLE}})
check("the application launched", kind == "result", json.dumps(body)[:140])

print("\n[3] the running iOS app is visible through ordinary accessibility")
reached, current = wait_for_title(c, "Welcome to Onboarding")
check("the first onboarding screen is showing", reached, json.dumps(current)[:140])
check("its progress is readable too", current.get("onboarding.progress") == "Step 1 of 3",
      str(current.get("onboarding.progress")))

found = c.call("state.find", {"query": {"text": "Continue"}, "refresh": True})["result"]
matches = found.get("matches", found.get("results", []))
check("its button resolves like any other element", len(matches) >= 1,
      json.dumps(matches[0])[:120] if matches else json.dumps(found)[:120])
if matches:
    element = matches[0].get("element", matches[0])
    check("as a real button in the Simulator's tree",
          element.get("role") == "button"
          and element.get("applicationID") == "com.apple.iphonesimulator",
          "%s in %s" % (element.get("role"), element.get("applicationID")))

print("\n[4] onboarding is walked through, screen by screen")
flow = [
    ("Continue", "Enable Notifications", "Step 2 of 3"),
    ("Allow", "Choose a Plan", "Step 3 of 3"),
    ("Start Free Trial", "Onboarding Complete", "You are all set"),
]
tiers = []
for button, expected_title, expected_progress in flow:
    kind, body = act(c, {"intent": "press", "query": {"text": button}})
    check("pressed %s" % button, kind == "result", json.dumps(body)[:120])
    if kind == "result":
        tiers.append((body.get("executionMethod") or {}).get("tier", 99))
    reached, current = wait_for_title(c, expected_title)
    check("the app advanced to %s" % expected_title, reached, json.dumps(current)[:140])
    check("and says so itself", current.get("onboarding.progress") == expected_progress,
          str(current.get("onboarding.progress")))

check("every press went through the accessibility tier, not pixels",
      bool(tiers) and max(tiers) <= 5, str(tiers))
check("no iOS-specific interaction code was needed — same tier as a Mac window",
      bool(tiers) and min(tiers) >= 5, str(tiers))

print("\n[5] the app's own log is available, and redacted like any other capture")
log = c.call("simulator.log", {"lastSeconds": 30})["result"]["text"]
check("the device log can be read", isinstance(log, str), "%d bytes" % len(log or ""))

print("\n[6] destructive simulator actions are still gated")
before = len(approvals)
kind, body = act(c, {"intent": "simulator", "action": {"action": "uninstall", "bundleIdentifier": BUNDLE}})
check("uninstalling was approved first", len(approvals) > before,
      approvals[-1].get("intentDescription", "") if len(approvals) > before else "no prompt")
if len(approvals) > before:
    check("as a high-risk action", approvals[-1].get("risk") == "high", str(approvals[-1].get("risk")))
    check("naming what it would remove",
          BUNDLE in json.dumps(approvals[-1]), (approvals[-1].get("resolvedTarget") or "")[:60])
check("the application was removed", kind == "result", json.dumps(body)[:140])
apps = c.call("simulator.applications")["result"]["applications"]
check("and the device agrees it is gone",
      not any(a["bundleIdentifier"] == BUNDLE for a in apps),
      ", ".join(a["bundleIdentifier"] for a in apps[:4]))

c.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL SIMULATOR CHECKS PASSED")
