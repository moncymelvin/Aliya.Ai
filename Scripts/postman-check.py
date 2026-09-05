"""The product test: open Postman and execute the topmost API.

Everything here is the robot's: launching the application, reading its collections, working out
which request is topmost from where the rows actually are, opening it, sending it, and reading
the response status out of Postman's own interface. The check's job is to ask and to verify.

This sends a real HTTP request — whichever one is at the top of the first expanded collection in
the user's workspace. That is the test, not a side effect of it.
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



BUNDLE = "com.postmanlabs.mac"


def elements(client, refresh=True):
    scope = {"application": {"bundleIdentifier": BUNDLE}}
    state = client.call("state.observe", {"scope": scope, "includeElements": True})["result"]["state"]
    return state, list(state.get("elements", {}).values())


def title(client):
    state, _ = elements(client)
    for window in state.get("windows", {}).values():
        if window.get("title"):
            return window["title"]
    return ""


def text_of(element):
    value = element.get("value")
    if isinstance(value, dict):
        value = value.get("string")
    return element.get("label") or element.get("elementDescription") or value or ""


def top(element):
    return (element.get("frame") or {}).get("origin", {}).get("y", 1e9)


def left(element):
    return (element.get("frame") or {}).get("origin", {}).get("x", 1e9)


def wait_for(client, predicate, seconds=25):
    deadline = time.time() + seconds
    while time.time() < deadline:
        _, found = elements(client)
        match = predicate(found)
        if match:
            return match
        time.sleep(0.6)
    return None


print("=" * 78)
print("Item 1 — open Postman and execute the topmost API")
print("=" * 78)

c = Client("postman", ["events", "interactive", "approval"])
approvals = []
c.answer = lambda payload: (approvals.append(payload), {"decision": "approved"})[1]

print("\n[1] the robot opens Postman")
kind, body = act(c, {"intent": "launchApplication", "application": {"bundleIdentifier": BUNDLE}})
check("it launched or activated it", kind == "result", json.dumps(body)[:140])

running = wait_for(c, lambda found: found or None, seconds=40)
check("and its window is readable", bool(running), "%d element(s)" % len(running or []))
check("through accessibility, not pixels", len(running or []) > 50,
      "%d elements published" % len(running or []))

print("\n[2] it finds the requests in the sidebar and picks the topmost")
# The sidebar is the narrow column on the left. A *collection* row carries a disclosure control,
# and Postman names that control after the collection — "dropdown toggle button Python App Api" —
# so the collections can be told from the requests without knowing anything about this workspace.
# Of what is left, the topmost by frame is the topmost request.
collections = {
    text_of(element).replace("dropdown toggle button", "").strip()
    for element in running
    if element.get("role") == "popUpButton" and "dropdown toggle button" in text_of(element)
}
sidebar = [
    element for element in running
    if element.get("role") == "link" and left(element) < 260 and top(element) > 250
    and text_of(element).strip() and text_of(element).strip() not in collections
]
sidebar.sort(key=top)
print("        collections: %s" % (", ".join(sorted(collections)) or "none expanded"))
check("the sidebar lists requests", len(sidebar) >= 1,
      ", ".join(text_of(e) for e in sidebar[:4]))
if not sidebar:
    print("\nNo request rows are visible. Expand a collection in Postman's sidebar and run again.")
    print("SKIPPED: nothing to execute.")
    sys.exit(0)

topmost = text_of(sidebar[0]).strip()
container = sidebar[0].get("parent")
print("        topmost request: %s" % topmost)

print("\n[3] it opens that request")
# Scoped to the row's own container. A request that is already open appears twice — once in the
# sidebar and once as a tab — and the robot refuses an ambiguous target rather than picking one,
# which is correct and unhelpful here: the check knows which row it means, so it says so.
query = {"text": topmost}
if container:
    query["withinElement"] = container
kind, body = act(c, {"intent": "press", "query": query})
check("the row was pressed", kind == "result", json.dumps(body)[:140])
method = (body.get("executionMethod") or {}) if kind == "result" else {}
check("through the accessibility tier", (method.get("tier") or 99) <= 5, json.dumps(method)[:110])

opened = wait_for(c, lambda found: topmost in title(c) or None, seconds=20)
check("and Postman is now showing it", opened is not None, title(c)[:70])

_, current = elements(c)
verb = next((text_of(e) for e in current
             if text_of(e).strip() in ("GET", "POST", "PUT", "PATCH", "DELETE")
             and e.get("role") in ("textField", "staticText", "comboBox")), "")
url = next((text_of(e) for e in current if text_of(e).startswith("http")), "")
print("        it is a %s to %s" % (verb or "request", url or "the saved address"))

print("\n[4] an ambiguous target is refused rather than guessed at")
# "Send" matches both the button and the "Send options" menu next to it. The robot says so.
kind, body = act(c, {"intent": "press", "query": {"text": "Send"}})
check("the robot refused to guess", kind == "error", json.dumps(body)[:160])
check("and said what the candidates were",
      "ambiguous" in json.dumps(body).lower(), json.dumps(body)[:160])

print("\n[5] it sends the request")
# Postman keeps the previous response on screen, so "there is a status" proves nothing on its
# own. The *time* is what changes per send, and it is what tells one response from another.
before_timing = next((text_of(e) for e in current if text_of(e).startswith("Response time")), None)
kind, body = act(c, {"intent": "press", "query": {"text": "Send", "roleHints": ["button"]}})
check("Send was pressed", kind == "result", json.dumps(body)[:140])
check("a person was asked first", len(approvals) >= 1, "%d approval(s)" % len(approvals))

print("\n[6] and the robot reads the response Postman got")
status = wait_for(
    c,
    lambda found: next((text_of(e) for e in found if text_of(e).startswith("Response status")), None),
    seconds=45,
)
check("a response came back", status is not None, str(status))
if status:
    check("with a status code", any(ch.isdigit() for ch in status), status)
    _, after = elements(c)
    timing = next((text_of(e) for e in after if text_of(e).startswith("Response time")), "")
    size = next((text_of(e) for e in after if text_of(e).startswith("Response size")), "")
    print("        %s · %s · %s" % (status, timing, size))
    check("read from Postman's own interface, not inferred",
          "Response status" in status, status)
    check("and it is this send's response, not the one left on screen",
          before_timing is None or timing != before_timing,
          "before %s, now %s" % (before_timing or "nothing", timing))

c.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL POSTMAN CHECKS PASSED")
