import json, select, socket, subprocess, sys, time

SOCK = sys.argv[1]
UNATTENDED_SOCK = sys.argv[2] if len(sys.argv) > 2 else SOCK

class Client:
    def __init__(self, sock=None):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.connect(sock or SOCK); self.s.setblocking(False)
        self.buf = b""; self.n = 0; self.events = []; self.responses = {}
    def send(self, m, p=None):
        self.n += 1
        msg = {"jsonrpc":"2.0","id":self.n,"method":m}
        if p is not None: msg["params"] = p
        self.s.sendall((json.dumps(msg)+"\n").encode()); return self.n
    def _pump(self, timeout):
        end = time.time()+timeout
        while time.time() < end:
            r,_,_ = select.select([self.s], [], [], max(0.02, end-time.time()))
            if not r: continue
            try: chunk = self.s.recv(1<<20)
            except BlockingIOError: continue
            if not chunk: return False
            self.buf += chunk
            while b"\n" in self.buf:
                line, self.buf = self.buf.split(b"\n", 1)
                if not line.strip(): continue
                m = json.loads(line)
                if m.get("id") is not None and ("result" in m or "error" in m):
                    self.responses[m["id"]] = m
                elif str(m.get("method","")).startswith("event."):
                    self.events.append(m)
        return True
    def call(self, method, params=None, timeout=20):
        rid = self.send(method, params)
        end = time.time()+timeout
        while time.time() < end:
            if rid in self.responses: return self.responses.pop(rid)
            self._pump(0.2)
        raise RuntimeError("no response to %s" % method)
    def drain(self, seconds): self._pump(seconds)
    def close(self): self.s.close()

def switch(app):
    subprocess.run(["open","-a",app], check=False); time.sleep(1.1)

def switch_until_change(client, apps, seconds=6):
    """Activate applications until the daemon actually reports a change.

    `open -a` on an application with no windows sometimes changes nothing at all, and a check
    that assumed otherwise would be asserting about the state of somebody's desktop rather than
    about event delivery.
    """
    start = client.call("daemon.info")["result"]["generation"]
    deadline = time.time() + seconds
    index = 0
    while time.time() < deadline:
        app = apps[index % len(apps)]
        index += 1
        subprocess.run(["osascript", "-e", 'tell application "%s" to activate' % app], check=False,
                       capture_output=True)
        client.drain(1.2)
        if client.call("daemon.info")["result"]["generation"] > start:
            return True
    return False

def changes(events):
    out = []
    for e in events:
        if e["method"] == "event.state":
            for ev in e["params"]["events"]:
                out.append((ev["generation"], ev["change"]["change"]))
    return out

c = Client()
c.call("daemon.hello", {"client":"phase4","clientVersion":"0"})
gen0 = c.call("state.snapshot")["result"]["generation"]
sub = c.call("events.subscribe", {"kinds":["state"], "sinceGeneration": gen0})
print("[2][3] subscribed at generation %s (gapped=%s)" % (sub["result"]["generation"], sub["result"]["gapped"]))

# Establish a known frontmost application first, so the measured switch is a real change.
switch("Terminal"); c.drain(1.5); c.events.clear()
switch("Finder"); c.drain(2.5)
ch = changes(c.events)
print("[4][5] activating Finder produced %d change(s):" % len(ch))
for g,name in ch[:5]: print("        gen %s  %s" % (g,name))
assert len(ch) >= 2, "expected the whole mutation, not just its first change"
cursor = max(g for g,_ in ch)

c.close(); print("[6] disconnected at cursor %s" % cursor)
switch("Terminal"); print("[7] state changed while disconnected")

c2 = Client(); c2.call("daemon.hello", {"client":"phase4","clientVersion":"0"})
info = c2.call("daemon.info")["result"]
print("        daemon generation now %s (client cursor %s)" % (info["generation"], cursor))
sub2 = c2.call("events.subscribe", {"kinds":["state"], "sinceGeneration": cursor})
print("[8][9] reconnected: replayed=%s gapped=%s" % (sub2["result"]["replayed"], sub2["result"]["gapped"]))
c2.drain(1.0)
print("        replayed changes delivered: %d" % len(changes(c2.events)))
assert sub2["result"]["replayed"] > 0 and not sub2["result"]["gapped"]
c2.close()

for app in ["Finder","Terminal","Finder","Terminal","Finder"]: switch(app)
print("[10] history overflowed past the stale cursor")

c3 = Client(); c3.call("daemon.hello", {"client":"phase4","clientVersion":"0"})
sub3 = c3.call("events.subscribe", {"kinds":["state"], "sinceGeneration": cursor})
print("[11] stale cursor: gapped=%s replayed=%s" % (sub3["result"]["gapped"], sub3["result"]["replayed"]))
assert sub3["result"]["gapped"], "a cursor older than history must produce a gap"
c3.drain(1.0)
gaps = [e for e in c3.events if e["method"]=="event.gap"]
print("        event.gap notifications: %d reason=%s" % (len(gaps), gaps[0]["params"]["reason"] if gaps else "-"))
assert gaps

rs = c3.call("state.snapshot")
print("[12] re-snapshot at generation %s (%d apps)" % (rs["result"]["generation"], len(rs["result"]["state"]["applications"])))

before = len(changes(c3.events))
moved = switch_until_change(c3, ["Finder", "Terminal"])
assert moved, "the desktop never changed, so there was nothing to deliver"
c3.drain(1.5)
after = len(changes(c3.events))
print("[+]  delivery resumed after the gap: %d new change(s)" % (after - before))
assert after > before, "the client must keep receiving events after recovering"
# [13][14] A task outlives the connection that asked for it.
#
# The specification asks for this directly: disconnect the GUI while a task is running, reconnect,
# and get the result. It is also the reason `task.start` returns an identifier instead of
# blocking — a task is owned by the daemon, not by whoever happened to ask.
# Under the default profile, a task needing approval with nobody to ask is denied — not queued,
# not auto-approved. Worth asserting before the interesting case, because it is the reason the
# interesting case needs a profile that permits unattended work.
guarded = c3.call("task.start", {"goal": "run `sleep 1 && echo unattended`", "allowExternalReasoning": False})
guarded_result = c3.call(
    "task.await", {"taskID": guarded["result"]["taskID"], "timeoutSeconds": 30}, timeout=40
)["result"]
print("[13] with nobody to ask, an approval-needing task is denied: success=%s" % guarded_result["success"])
assert not guarded_result["success"]
assert "approval" in json.dumps(guarded_result).lower()
c3.close()

# The specification's own case: disconnect the GUI while a task runs, reconnect, get the result.
u1 = Client(UNATTENDED_SOCK)
u1.call("daemon.hello", {"client": "phase4-unattended", "clientVersion": "0"})
started = u1.call("task.start", {"goal": "run `sleep 4 && echo finished`", "allowExternalReasoning": False})
task_id = started["result"]["taskID"]
print("        started task %s and closed the connection while it runs" % task_id[:8])
u1.close()

time.sleep(1.0)
u2 = Client(UNATTENDED_SOCK)
u2.call("daemon.hello", {"client": "phase4-reconnect", "clientVersion": "0"})
listed = u2.call("task.list")["result"]["tasks"]
print("        the daemon still knows about %d task(s) after the client left" % len(listed))
assert any(t["taskID"] == task_id for t in listed), "the task must survive its client"

awaited = u2.call("task.await", {"taskID": task_id, "timeoutSeconds": 60}, timeout=70)["result"]
print("[14] reconnected and collected the result: success=%s" % awaited["success"])
assert awaited["success"], "the task should have completed while nobody was connected"
assert "finished" in json.dumps(awaited), "the result must carry what the task produced"
u2.close()
print("ALL 14 STEPS PASSED")
