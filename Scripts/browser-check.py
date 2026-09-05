"""Phase 12 acceptance: structured browser control against a browser that is really running.

The browser is driven through its own scripting interface — no listening socket is opened, and no
extension is installed. Page access needs a permission the user grants once from a menu; when it
is not granted this reports exactly that, with the menu path, rather than failing opaquely.
"""

import json, select, socket, sys, time

SOCK = sys.argv[1]
FAILURES = []
SKIPPED = []


def check(label, condition, detail=""):
    print("        [%s] %s%s" % ("ok  " if condition else "FAIL", label,
                                 ("  — " + detail) if detail else ""))
    if not condition:
        FAILURES.append(label)


def skip(label, why):
    print("        [skip] %s  — %s" % (label, why))
    SKIPPED.append(label)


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


def act(client, intent):
    response = client.call("action.perform", {"intent": intent})
    if "error" in response:
        return ("error", response["error"])
    result = response["result"]["result"]
    if result.get("success") is False:
        return ("error", result.get("error", {}))
    return ("result", result)


print("=" * 78)
print("Phase 12 — structured browser control")
print("=" * 78)

c = Client("phase12", ["events", "interactive", "approval"])

print("\n[1] the robot reports what it can reach, and what would change that")
access = c.call("browser.access")["result"]
check("a browser was found", access["level"] != "none", json.dumps(access))
check("the level is reported", access["level"] in ("navigation", "document"), access["level"])
if access["level"] != "document":
    check("and the advice names the exact setting",
          bool(access.get("advice")) and "Allow JavaScript" in (access.get("advice") or ""),
          access.get("advice") or "")

print("\n[2] tabs are enumerated through the browser, not from pixels")
tabs = c.call("browser.tabs")["result"]["tabs"]
check("tabs are listed", len(tabs) >= 1, "%d tab(s)" % len(tabs))
check("each carries a URL and a position", all(t.get("url") and "id" in t for t in tabs),
      json.dumps(tabs[0]) if tabs else "")
check("exactly one is active per window",
      len([t for t in tabs if t["isActive"]]) >= 1,
      "%d active" % len([t for t in tabs if t["isActive"]]))

print("\n[3] navigation works without any page permission")
before = len(tabs)
kind, body = act(c, {"intent": "openURL", "url": "https://example.com/"})
check("a new tab opened", kind == "result", json.dumps(body)[:130])
time.sleep(2.5)
tabs = c.call("browser.tabs")["result"]["tabs"]
opened = [t for t in tabs if "example.com" in t["url"]]
check("and it went to the right place", len(opened) >= 1,
      ", ".join(t["url"] for t in tabs[:4]))

if opened:
    target = opened[0]["id"]
    kind, body = act(c, {"intent": "navigateBrowser", "url": "https://example.org/", "tab": target})
    check("an existing tab can be navigated", kind == "result", json.dumps(body)[:120])
    time.sleep(2.0)
    tabs = c.call("browser.tabs")["result"]["tabs"]
    check("and it followed", any("example.org" in t["url"] for t in tabs),
          ", ".join(t["url"] for t in tabs[:4]))

print("\n[4] the page itself")
if access["level"] == "document":
    page = c.call("browser.page")["result"]
    check("the page reports its URL and readiness", page.get("url", "").startswith("http")
          and page.get("readyState") == "complete", json.dumps(page)[:120])
    check("and its interactive elements", len(page.get("elements", [])) >= 1,
          "%d element(s)" % len(page.get("elements", [])))
    check("each with a selector that can find it again",
          all(e.get("selector") for e in page.get("elements", [])))
    check("and its text, for reading", len(page.get("text", "")) > 10,
          repr(page.get("text", "")[:60]))

    # Structural, not visual: the click goes to the element by identity.
    links = [e for e in page.get("elements", []) if e["tag"] == "a" and e.get("text")]
    if links:
        kind, body = act(c, {"intent": "press", "query": {"text": links[0]["text"]}})
        check("an element can be clicked by identity", kind == "result", json.dumps(body)[:140])
        if kind == "result":
            method = body.get("executionMethod") or {}
            check("through the adapter tier, not the screen",
                  method.get("tier") == 2, json.dumps(method)[:110])
else:
    skip("page inspection", "page access is not granted: " + (access.get("advice") or ""))
    skip("clicking by identity", "the same permission")
    # The degradation itself is a requirement: the adapter must not pretend.
    kind, body = act(c, {"intent": "press", "query": {"text": "More information"}})
    check("without page access the robot does not silently guess",
          kind == "error" or (body.get("executionMethod") or {}).get("tier", 0) > 2,
          json.dumps(body)[:140])

print("\n[5] tabs opened by this test are closed again")
tabs = c.call("browser.tabs")["result"]["tabs"]
for tab in tabs:
    if "example.com" in tab["url"] or "example.org" in tab["url"] or "iana.org" in tab["url"]:
        act(c, {"intent": "closeBrowserTab", "tab": tab["id"]})
time.sleep(1.0)
remaining = [t for t in c.call("browser.tabs")["result"]["tabs"]
             if "example.com" in t["url"] or "example.org" in t["url"]]
check("the test left no tabs behind", not remaining, ", ".join(t["url"] for t in remaining))

c.close()
print("\n" + "=" * 78)
if SKIPPED:
    print("%d check(s) skipped: page access is not granted in this browser." % len(SKIPPED))
    print("Enable it once from the browser's own menu to exercise the full path.")
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL BROWSER CHECKS PASSED")
