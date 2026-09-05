"""Phase 20: where the time goes, layer by layer.

A robot that takes four seconds to press a button is not a robot anybody will use, and "it feels
slow" is not a bug report. So every layer between a client's request and the machine changing has
a budget, and this measures each of them separately against a real daemon on a real screen.

The budgets are ceilings, not targets: they are set well above the median so that a failure means
something is actually wrong rather than that the machine was briefly busy. What matters is the
shape — transport in single-digit milliseconds, cached reads under a tenth of a second, live
accessibility reads under a second, and only the pixel path in seconds.
"""

import json, select, socket, statistics, sys, time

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

    def _pump(self, timeout, awaiting=None):
        """Read whatever has arrived, and stop as soon as the awaited answer is among it.

        The shared harness in the other checks drains for the whole timeout, which is fine when
        the question is "did this work" and useless when the question is "how long did it take":
        every call would measure the drain interval instead of the daemon.
        """
        end = time.time() + timeout
        while time.time() < end:
            remaining = max(0.0, end - time.time())
            ready, _, _ = select.select([self.s], [], [], remaining)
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
            if awaiting is not None and awaiting in self.responses:
                return True
        return True

    def call(self, method, params=None, timeout=300):
        request = self.send(method, params)
        end = time.time() + timeout
        while time.time() < end:
            if request in self.responses:
                return self.responses.pop(request)
            if self._pump(min(0.5, max(0.01, end - time.time())), awaiting=request) is False:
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



# layer → (budget for the median, budget for the slowest, how many samples)
BUDGETS = {
    "transport round trip":      (0.010, 0.100, 20),
    "daemon info":               (0.100, 0.400, 5),
    "cached state snapshot":     (0.050, 0.400, 10),
    "scoped observation":        (0.600, 2.000, 5),
    "semantic find (cached)":    (0.050, 0.300, 10),
    "semantic find (refresh)":   (0.800, 2.500, 5),
    "menu bar read":             (0.400, 1.500, 5),
    # The median is the steady-state cost. The worst case is budgeted an order of magnitude
    # higher because the first action after the daemon starts pays for one browser permission
    # probe — an AppleScript round trip that cannot be answered any other way — and hiding that
    # behind a warm-up would be hiding a cost a person actually experiences.
    "action through the engine": (0.400, 1.600, 5),
    "application activation":    (2.500, 4.000, 3),
    "screen read (OCR)":         (2.000, 5.000, 3),
}

RESULTS = []


def measure(label, call, samples=None):
    budget_median, budget_worst, count = BUDGETS[label]
    times = []
    last = None
    for _ in range(samples or count):
        started = time.monotonic()
        last = call()
        times.append(time.monotonic() - started)
    median = statistics.median(times)
    worst = max(times)
    RESULTS.append((label, median, worst, budget_median, budget_worst))
    ok = median <= budget_median and worst <= budget_worst
    print("        [%s] %-26s median %6.1f ms   worst %7.1f ms   (budget %.0f / %.0f ms)" % (
        "ok  " if ok else "FAIL", label, median * 1000, worst * 1000,
        budget_median * 1000, budget_worst * 1000,
    ))
    if not ok:
        FAILURES.append(label)
    return last


print("=" * 78)
print("Phase 20 — the latency budget, layer by layer")
print("=" * 78)

c = Client("phase20", ["events", "interactive", "approval"])
c.answer = lambda payload: {"decision": "approved"}

print("\n[1] the transport itself")
# `control.status` reads one enum. Anything slower than this is the daemon thinking, not the
# socket moving bytes.
measure("transport round trip", lambda: c.call("control.status"))
# `daemon.info` is the introspection call: permissions, counts, and whether reasoning is
# reachable. Measured separately because it is not what a busy client calls in a loop.
measure("daemon info", lambda: c.call("daemon.info"))

print("\n[2] reading the world")
# The graph as it stands: no accessibility calls at all, which is why the budget is a tenth of
# what a live read gets.
measure("cached state snapshot", lambda: c.call("state.snapshot"))
measure("scoped observation", lambda: c.call("state.observe", {
    "scope": {"application": {"name": "unknown-ui"}}, "includeElements": True,
}))

print("\n[3] finding something in it")
measure("semantic find (cached)", lambda: c.call("state.find", {
    "query": {"text": "Engage Cascade"}, "refresh": False,
}))
measure("semantic find (refresh)", lambda: c.call("state.find", {
    "query": {"text": "Engage Cascade"}, "refresh": True,
}))

print("\n[4] the menu bar, which is famously slow to walk")
measure("menu bar read", lambda: c.call("menu.describe", {"application": {"name": "Finder"}}))

print("\n[5] acting")
# Pressing a real button, through the whole path: bids from every executor, the safety floor,
# approval, execution. The fixture's Purge control resets it, so the measurement can repeat.
measure("action through the engine", lambda: c.call("action.perform", {
    "intent": {"intent": "press", "query": {"text": "Purge Manifold"}},
}))
# Measured apart from the rest, and budgeted in seconds rather than milliseconds, because it is
# macOS's price rather than the robot's: a background process has no activation rights, so
# bringing another application to the front goes through LaunchServices and costs about 1.6s.
measure("application activation", lambda: c.call("action.perform", {
    "intent": {"intent": "focusApplication", "application": {"name": "unknown-ui"}},
}))

print("\n[6] the pixel path")
measure("screen read (OCR)", lambda: c.call("screen.read", {"target": "focusedWindow"}))

print("\n[7] what the numbers say")
total = sum(median for _, median, _, _, _ in RESULTS)
print("        the whole set of layers, once each: %.0f ms" % (total * 1000))
# The interactive path a person actually waits on: find the thing, then act on it.
interactive = dict((label, median) for label, median, _, _, _ in RESULTS)
press = interactive["semantic find (refresh)"] + interactive["action through the engine"]
check("finding and acting stays under a second and a half", press < 1.5, "%.0f ms" % (press * 1000))
check("nothing structured falls back to the pixel path for speed",
      interactive["screen read (OCR)"] > interactive["scoped observation"],
      "OCR %.0f ms vs accessibility %.0f ms" % (
          interactive["screen read (OCR)"] * 1000, interactive["scoped observation"] * 1000))

c.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d LAYER(S) OVER BUDGET:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("EVERY LAYER IS WITHIN ITS LATENCY BUDGET")
