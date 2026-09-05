"""Phase 8 acceptance: menu traversal against a real daemon and a real application.

Selecting a menu item is an action with a visible effect, so this proves it by *causing* one and
then undoing it: a new Finder window is opened through the menu, observed in the state graph, and
closed again through the menu. Nothing else on the machine is touched.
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


def finder_windows(client):
    result = client.call("state.observe", {
        "scope": {"applicationWindows": {"name": "Finder"}}, "includeElements": False,
    })["result"]["state"]
    return [w for w in result.get("windows", {}).values()
            if not w.get("isMinimized") and w.get("title")]


print("=" * 78)
print("Phase 8 — menu traversal")
print("=" * 78)

c = Client("phase8", ["events", "interactive", "approval"])

print("\n[1] the menu bar is readable without walking the tree")
started = time.time()
bar = c.call("menu.describe", {"application": {"name": "Finder"}})["result"]["items"]
elapsed = time.time() - started
titles = [item["title"] for item in bar]
check("the top-level menus are listed", "File" in titles and "View" in titles, ", ".join(titles[:6]))
check("every one of them opens a submenu", all(item["hasSubmenu"] for item in bar))
check("and it was cheap", elapsed < 1.0, "%.3fs" % elapsed)

print("\n[2] one level down carries shortcuts and enabled state")
items = c.call("menu.describe", {"application": {"name": "Finder"}, "path": ["File"]})["result"]["items"]
by_title = {item["title"]: item for item in items}
new_window = by_title.get("New Finder Window")
check("File lists its items", len(items) > 5, "%d items" % len(items))
check("with keyboard shortcuts",
      new_window is not None and new_window.get("keyboardShortcut") == "⌘N",
      json.dumps(new_window)[:90] if new_window else "not found")
check("and no empty separators", all(item["title"] for item in items))

print("\n[3] a nested path resolves lazily")
started = time.time()
sort = c.call("menu.describe", {"application": {"name": "Finder"}, "path": ["View", "Sort By"]})["result"]["items"]
elapsed = time.time() - started
check("View → Sort By lists its options", "Name" in [i["title"] for i in sort], ", ".join(i["title"] for i in sort[:5]))
check("a checked item reports its mark", any(i.get("markCharacter") for i in sort))
check("and it was cheap", elapsed < 1.0, "%.3fs" % elapsed)

print("\n[4] a path that is not there says what is")
response = c.call("menu.describe", {"application": {"name": "Finder"}, "path": ["File", "Not A Real Item"]})
error = response.get("error", {})
check("it fails rather than guessing", "error" in response, json.dumps(error)[:100])
check("as a target-not-found, not an internal error", error.get("code") == -32012, str(error.get("code")))
candidates = (error.get("data") or {}).get("candidates") or []
check("naming the candidates it did find", "New Finder Window" in candidates,
      ", ".join(candidates[:5]))
check("and where in the path it failed", (error.get("data") or {}).get("failedAt") == 1,
      str((error.get("data") or {}).get("failedAt")))

print("\n[5] selecting a menu item has the effect it claims")
before = finder_windows(c)
kind, body = act(c, {"intent": "selectMenuItem", "application": {"name": "Finder"},
                     "path": ["File", "New Finder Window"]})
check("the selection succeeded", kind == "result", json.dumps(body)[:140])
check("the human was asked first", len(c.prompts) >= 1, "%d prompt(s)" % len(c.prompts))
if c.prompts:
    target = c.prompts[-1].get("resolvedTarget") or ""
    # The prompt has to name the item that will actually be pressed, not the path that was asked
    # for: a fuzzy match choosing something else is exactly what a person needs to see.
    check("and told what would be pressed", "New Finder Window" in target, target)

time.sleep(1.2)
after = finder_windows(c)
check("a window actually opened", len(after) > len(before), "%d → %d" % (len(before), len(after)))

print("\n[6] and it can be undone the same way")
kind, body = act(c, {"intent": "selectMenuItem", "application": {"name": "Finder"},
                     "path": ["File", "Close Window"]})
check("the close succeeded", kind == "result", json.dumps(body)[:140])
time.sleep(1.2)
restored = finder_windows(c)
check("the window closed again", len(restored) <= len(before), "%d → %d" % (len(after), len(restored)))

print("\n[7] a fuzzy path resolves to the item a person meant")
resolved = c.call("menu.describe", {"application": {"name": "Finder"}, "path": ["fyle"]})["result"]["items"]
check("a misspelt menu still resolves", any(i["title"] == "New Finder Window" for i in resolved),
      ", ".join(i["title"] for i in resolved[:4]))

c.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL MENU CHECKS PASSED")
