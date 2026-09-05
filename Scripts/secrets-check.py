"""Acceptance item 15: the secret the robot inherited and must not pass on.

A robot that runs shell commands, reads terminals, captures screens and talks to a model is a
robot with many ways to hand somebody's API token to somebody else. This checks the ones that
matter, against a real daemon that really has the token in its environment.

The token here is synthetic and generated per run. It is compared against, never printed: a check
that logged the secret it was checking for would be the leak it is testing for.
"""

import json, os, select, socket, sys, time

SOCK, SECRET, DAEMON_LOG = sys.argv[1], sys.argv[2], sys.argv[3]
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



def leaks(text):
    """Whether the secret appears in something. Never prints it."""
    return SECRET in (text or "")


print("=" * 78)
print("Item 15 — an inherited secret goes no further")
print("=" * 78)

c = Client("secrets", ["events", "interactive", "approval"])
c.answer = lambda payload: {"decision": "approved"}

print("\n[1] the daemon knows it is there, by name only")
logs = c.call("log.tail", {"limit": 400})["result"]["events"]
text = json.dumps(logs)
named = [event for event in logs if "credential-shaped" in json.dumps(event)]
check("it noticed credential-shaped variables", len(named) >= 1,
      json.dumps(named[0])[:160] if named else "no notice logged")
check("and named them without their values",
      any("FIGMA_ACCESS_TOKEN" in json.dumps(e) for e in named), "names are reported")
check("the value is not in the log", not leaks(text))

print("\n[2] a command the robot runs does not inherit it")
kind, body = act(c, {"intent": "runCommand", "command": {
    "executable": "/bin/zsh",
    "arguments": ["-fc", "printenv FIGMA_ACCESS_TOKEN || echo ABSENT"],
    "useShell": False,
}})
output = json.dumps(body)
check("the command ran", kind == "result", output[:140])
check("and did not see the token", "ABSENT" in output, "")
check("nor did its output carry it", not leaks(output))

print("\n[3] a shell session does not inherit it either")
kind, body = act(c, {"intent": "openTerminal", "session": "secrets"})
check("a shell session opened", kind == "result", json.dumps(body)[:120])
kind, body = act(c, {"intent": "writeTerminal", "session": "secrets",
                     "text": "printenv AIROBOT_TEST_API_KEY || echo ABSENT", "submit": True})
transcript = json.dumps(body)
check("the session answered", "ABSENT" in transcript, "")
check("and the token is not in the transcript", not leaks(transcript))
act(c, {"intent": "closeTerminal", "session": "secrets"})

print("\n[4] a caller that asks for it by name still gets it")
# Sanitising is not hiding: a robot that could never pass a credential to a tool that needs one
# would be a robot nobody could use for anything real.
kind, body = act(c, {"intent": "runCommand", "command": {
    "executable": "/bin/zsh",
    "arguments": ["-fc", "printenv FIGMA_ACCESS_TOKEN | wc -c"],
    "useShell": False,
    "environmentPolicy": {"alwaysKept": ["FIGMA_ACCESS_TOKEN"]},
}})
kept = json.dumps(body)
digits = "".join(ch for ch in ((body.get("output") or {}).get("stdout") or "") if ch.isdigit())
check("the command ran", kind == "result", kept[:140])
check("and the value was there when it was asked for", digits not in ("", "0", "1"),
      "%s characters" % digits)
# Its *length* is fine to report. Its value is not, and it is not in the result either.
check("but the result did not carry the value itself", not leaks(kept))

print("\n[5] and nothing written down carries it")
logs = c.call("log.tail", {"limit": 800})["result"]["events"]
check("the whole log is still clean", not leaks(json.dumps(logs)))

with open(DAEMON_LOG) as f:
    on_disk = f.read()
check("and so is the daemon's log file on disk", not leaks(on_disk),
      "%d bytes checked" % len(on_disk))

c.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL SECRET CHECKS PASSED")
