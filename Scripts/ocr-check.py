"""Phase 9 acceptance: local OCR, against an application accessibility cannot describe.

The target draws its text with Core Graphics and publishes nothing: no text field, no attributed
string, no accessibility child. Accessibility can say "there is a window here"; only pixels can
say what it says. That is the case OCR exists for.

Nothing leaves the machine. Vision runs locally, and the frame is never sent anywhere.
"""

import json, os, select, socket, subprocess, sys, time

SOCK = sys.argv[1]
FAILURES = []
PHRASES = ("Launch Sequence", "Confirm Payload", "Abort Mission")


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

    def call(self, method, params=None, timeout=90):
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
print("Phase 9 — local OCR")
print("=" * 78)

c = Client("phase9", ["events", "interactive", "approval"])

print("\n[1] accessibility cannot read the image's content")
state = c.call("state.observe", {"scope": "frontmostWindow", "includeElements": True})["result"]["state"]
def element_text(element):
    parts = [element.get("label"), element.get("elementDescription")]
    value = element.get("value")
    if isinstance(value, dict):
        parts.append(value.get("string"))
    elif isinstance(value, str):
        parts.append(value)
    return " ".join(p for p in parts if p)


labels = " ".join(element_text(e) for e in state.get("elements", {}).values())
front = (state.get("frontmostApplication") or "")
# The bundle identifier of a bare executable is its path-derived name, not something to pin.
# What matters is that the window on screen is the opaque one.
titles = " ".join(w.get("title") or "" for w in state.get("windows", {}).values())
check("the opaque window is frontmost", "Opaque Content" in titles, titles[:80])
for phrase in PHRASES:
    check("accessibility does not see %r" % phrase, phrase not in labels)

found = c.call("state.find", {"query": {"text": "Confirm Payload"}, "refresh": True})["result"]
check("and the semantic finder finds nothing", len(found.get("matches", [])) == 0,
      "%d match(es)" % len(found.get("matches", [])))

print("\n[2] local OCR reads it")
started = time.time()
reading = c.call("screen.read", {"target": "focusedWindow"})["result"]
elapsed = time.time() - started
texts = [o["text"] for o in reading["observations"]]
for phrase in PHRASES:
    check("OCR reads %r" % phrase, any(phrase in t for t in texts),
          ", ".join(texts[:5]))
check("with a capture/recognition split reported",
      reading["captureSeconds"] > 0 and reading["recognitionSeconds"] > 0,
      "capture %.0fms, recognition %.0fms" % (reading["captureSeconds"] * 1000,
                                              reading["recognitionSeconds"] * 1000))
check("and it took under five seconds", elapsed < 5.0, "%.2fs" % elapsed)

target = next((o for o in reading["observations"] if "Confirm Payload" in o["text"]), None)
check("the reading has a bounding box", target is not None and target["frame"]["size"]["width"] > 10,
      json.dumps(target["frame"]) if target else "not found")

windows = [w for w in state.get("windows", {}).values() if w.get("isFocused")]
if target and windows:
    wf = windows[0]["frame"]
    tf = target["frame"]
    inside = (tf["origin"]["x"] >= wf["origin"]["x"] - 4
              and tf["origin"]["y"] >= wf["origin"]["y"] - 4
              and tf["origin"]["x"] + tf["size"]["width"] <= wf["origin"]["x"] + wf["size"]["width"] + 4
              and tf["origin"]["y"] + tf["size"]["height"] <= wf["origin"]["y"] + wf["size"]["height"] + 4)
    check("inside the window it was read from", inside,
          "text %s in window %s" % (json.dumps(tf["origin"]), json.dumps(wf["origin"])))

print("\n[3] the robot acts on what only OCR can see")
kind, body = act(c, {"intent": "press", "query": {"text": "Confirm Payload"}})
check("the press succeeded", kind == "result", json.dumps(body)[:160])
if kind == "result":
    method = body.get("executionMethod") or {}
    # The whole point of the tier hierarchy: this must be the *last* tier that ran, reached only
    # because everything structured declined.
    check("via the OCR tier, not a structured one", method.get("executorID") == "ocr-targeting",
          json.dumps(method)[:120])
    check("and the result says it was inferred from pixels", (body.get("confidence") or 1.0) < 0.85,
          str(body.get("confidence")))

print("\n[4] the click landed on the text it read")
# The strongest check available from outside: the pointer is where the recognised text is.
mouse = subprocess.run([os.environ.get("AIROBOT", ".build/debug/airobot"), "mouse"],
                       capture_output=True, text=True).stdout.strip()
if target and "," in mouse:
    mx, my = (float(v) for v in mouse.split(","))
    tf = target["frame"]
    inside = (tf["origin"]["x"] - 2 <= mx <= tf["origin"]["x"] + tf["size"]["width"] + 2
              and tf["origin"]["y"] - 2 <= my <= tf["origin"]["y"] + tf["size"]["height"] + 2)
    check("the pointer is inside the recognised box", inside,
          "pointer %s, box %s %s" % (mouse, json.dumps(tf["origin"]), json.dumps(tf["size"])))

print("\n[5] OCR coordinates agree with accessibility's")
# The strongest available check on the conversion. The same window carries text drawn with Core
# Graphics (which accessibility cannot see) *and* real labels (which it can). If the two channels
# disagree about where the labels are, the coordinates are wrong however plausible they look —
# and a click aimed at recognised text would land in the wrong place.
state = c.call("state.observe", {"scope": "frontmostWindow", "includeElements": True})["result"]["state"]
reading = c.call("screen.read", {"target": "focusedWindow"})["result"]

compared = 0
agreed = 0
for element in state.get("elements", {}).values():
    # A label-style text field carries its text in AXValue, not AXTitle, so both have to be
    # considered — a check that only looked at one would silently compare nothing.
    label = element.get("label") or element_text(element).strip()
    frame = element.get("frame")
    if label not in ("Alignment", "Reference", "Baseline") or not frame:
        continue
    readings = [o for o in reading["observations"] if o["text"].strip() == label]
    if not readings:
        continue
    compared += 1
    ex, ey = frame["origin"]["x"], frame["origin"]["y"]
    ew, eh = frame["size"]["width"], frame["size"]["height"]
    # Generous: the accessibility frame is the whole control, the recognised box is the glyphs
    # inside it. They must overlap, not coincide.
    for o in readings:
        ox, oy = o["frame"]["origin"]["x"], o["frame"]["origin"]["y"]
        ow, oh = o["frame"]["size"]["width"], o["frame"]["size"]["height"]
        if ox < ex + ew and ox + ow > ex and oy < ey + eh and oy + oh > ey:
            agreed += 1
            break
    else:
        print("            %r: accessibility %s, ocr %s" % (label, frame["origin"], readings[0]["frame"]["origin"]))

check("both channels describe the same labels", compared >= 2, "%d compared" % compared)
check("and they agree about where they are", compared > 0 and agreed == compared,
      "%d of %d agree" % (agreed, compared))

print("\n[6] text that is not on screen is refused, not guessed at")
kind, body = act(c, {"intent": "press", "query": {"text": "Detonate Everything Immediately"}})
check("refused", kind == "error", json.dumps(body)[:140])
check("as a target that was not found", body.get("error") in ("elementNotFound", "noExecutorAvailable"),
      str(body.get("error")))

c.close()
print("\n" + "=" * 78)
if FAILURES:
    print("%d CHECK(S) FAILED:" % len(FAILURES))
    for failure in FAILURES:
        print("  - %s" % failure)
    sys.exit(1)
print("ALL OCR CHECKS PASSED")
