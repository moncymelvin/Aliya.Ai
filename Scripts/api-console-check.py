"""Phase 18: the product test — open an API client and execute the topmost saved request.

Every step is the robot's: launching the application, reading the list of saved requests out of
its accessibility tree, working out which one is topmost from where they actually are on screen,
selecting it, pressing Send, and reading the response. The check's own job is only to ask and to
verify — and to verify twice, because an application that displays "200 OK" has not necessarily
sent anything. The server on the other end keeps its own log.
"""

import json, os, select, socket, subprocess, sys, time

SOCK, CONSOLE, BASE_URL, REQUEST_LOG = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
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



def elements(client):
    state = client.call("state.observe", {
        "scope": {"application": {"name": "api-console"}}, "includeElements": True,
    })["result"]["state"]
    return list(state.get("elements", {}).values())


def field(client, identifier):
    for element in elements(client):
        if element.get("stableID") == identifier:
            value = element.get("value")
            if isinstance(value, dict):
                value = value.get("string")
            return value or element.get("label") or element.get("elementDescription")
    return None


def wait_for(client, identifier, predicate, seconds=15):
    deadline = time.time() + seconds
    latest = None
    while time.time() < deadline:
        latest = field(client, identifier)
        if latest is not None and predicate(latest):
            return True, latest
        time.sleep(0.4)
    return False, latest


def server_requests():
    if not os.path.exists(REQUEST_LOG):
        return []
    with open(REQUEST_LOG) as f:
        return [json.loads(line) for line in f if line.strip()]


print("=" * 78)
print("Phase 18 — open the API client and run the topmost request")
print("=" * 78)

c = Client("phase18", ["events", "interactive", "approval"])
approvals = []
c.answer = lambda payload: (approvals.append(payload), {"decision": "approved"})[1]

print("\n[1] the robot launches the application")
subprocess.Popen([CONSOLE, BASE_URL], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
running = False
deadline = time.time() + 20
while time.time() < deadline:
    state = c.call("state.snapshot")["result"]["state"]
    if any("api-console" in (a.get("name") or "") for a in state.get("applications", {}).values()):
        running = True
        break
    time.sleep(0.5)
check("the application is running and visible to the robot", running)

print("\n[2] it reads the saved requests out of the application itself")
rows = [e for e in elements(c) if (e.get("stableID") or "").startswith("console.request.")]
check("the saved requests are readable", len(rows) == 3, "%d row(s)" % len(rows))


def text(element):
    value = element.get("value")
    if isinstance(value, dict):
        value = value.get("string")
    return value or element.get("label") or ""


def top(element):
    return (element.get("frame") or {}).get("origin", {}).get("y", 1e9)


# Topmost by where it actually is, not by the order the tree happened to arrive in.
ordered = sorted(rows, key=top)
check("their order on screen is known from their frames",
      [text(r) for r in ordered] == ["GET /health", "GET /orders", "POST /orders"],
      json.dumps([text(r) for r in ordered]))
topmost = text(ordered[0]) if ordered else ""
check("the topmost request is identified", topmost == "GET /health", topmost)
check("nothing is selected yet", field(c, "console.url") == "No request selected",
      str(field(c, "console.url")))

print("\n[3] it selects that request")
response = c.call("action.perform", {"intent": {"intent": "select", "query": {"text": topmost}}})
result = response.get("result", {}).get("result", {})
check("the selection succeeded", result.get("success") is True, json.dumps(result.get("error") or {})[:140])
method = result.get("executionMethod") or {}
check("through whichever tier the application actually supports",
      method.get("tier") is not None, json.dumps(method)[:140])
selected, url = wait_for(c, "console.url", lambda value: "/health" in value)
check("and the application now shows the topmost request", selected, str(url))
check("which is the one the robot chose, not another row",
      url is not None and url.endswith("/health"), str(url))

print("\n[4] it sends the request")
before = len(server_requests())
response = c.call("action.perform", {"intent": {"intent": "press", "query": {"text": "Send"}}})
result = response.get("result", {}).get("result", {})
check("the Send button was pressed", result.get("success") is True,
      json.dumps(result.get("error") or {})[:140])
method = result.get("executionMethod") or {}
check("through the accessibility tier — it is a real button",
      (method.get("tier") or 99) <= 5, json.dumps(method)[:140])
check("and a person was asked first", len(approvals) >= 1, "%d approval(s)" % len(approvals))

print("\n[5] the response comes back, and the robot reads it")
arrived, status = wait_for(c, "console.status", lambda value: value.startswith("200"))
check("the application reports 200", arrived, str(status))
body = field(c, "console.response")
check("and the robot can read the response body", body is not None and "\"status\": \"ok\"" in body,
      str(body)[:120])

print("\n[6] and the server on the other end agrees")
requests = server_requests()
check("exactly one request arrived", len(requests) - before == 1,
      json.dumps(requests[before:]))
if len(requests) > before:
    sent = requests[before]
    check("it was the topmost one", (sent["method"], sent["path"]) == ("GET", "/health"),
          "%s %s" % (sent["method"], sent["path"]))
check("and none of the other saved requests were sent",
      not any(r["path"] == "/orders" for r in requests), json.dumps(requests))

c.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL API CONSOLE CHECKS PASSED")
