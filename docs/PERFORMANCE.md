# Latency budget

Measured on this machine — Apple silicon, macOS 26.4, sixteen applications open — through a real
daemon over a real socket by `Scripts/latency-check.sh`. Perception through the CLI, including
process start, is measured separately by `Scripts/perception-benchmark.sh`.

The budgets are ceilings, not targets. They sit well above the median so that a failure means
something is wrong rather than that the machine was briefly busy, and each layer is measured on
its own so a regression can be attributed rather than guessed at.

| Layer | Median | Worst | Budget (median / worst) | What it is |
|---|---|---|---|---|
| Transport round trip | 1 ms | 3 ms | 10 / 100 ms | `control.status` — one enum, over the socket |
| Daemon info | 17 ms | 20 ms | 100 / 400 ms | permissions, counts, reasoning reachability |
| Cached state snapshot | 5 ms | 6 ms | 50 / 400 ms | the graph as it stands, no accessibility calls |
| Scoped observation | 5 ms | 10 ms | 600 / 2000 ms | one application's windows and element tree, live |
| Semantic find (cached) | 1 ms | 13 ms | 50 / 300 ms | resolve a description against the graph |
| Semantic find (refresh) | 3 ms | 6 ms | 800 / 2500 ms | the same, re-observing first |
| Menu bar read | 7 ms | 7 ms | 400 / 1500 ms | one application's menu bar, lazily |
| Action through the engine | 137 ms | 666 ms | 400 / 1600 ms | bids, safety, approval, `AXPress`, verification |
| Application activation | 24 ms | 31 ms | 2500 / 4000 ms | bring an application to the front |
| Screen read (OCR) | 232 ms | 579 ms | 2000 / 5000 ms | capture a window and recognise its text |

The interactive path a person waits on — find the thing, then act on it — is **140 ms**.

Realtime perception is budgeted separately, in frames rather than requests:
`Scripts/realtime-check.sh` holds the capture→decision loop to its frame interval at 15, 30 and
60 fps and reports p50/p95/p99 per stage.

---

## Three things this measurement found

### Pressing a button took 1.7 seconds, and none of it was the press

The engine asks every executor to bid on every action. The browser adapter answered that question
by asking each installed browser what it would allow — two AppleScript round trips per browser,
because the page-access permission has no API to query — and it did so whether or not the action
had anything to do with a browser.

Two fixes, both about *not asking*:

- Page interaction (`press`, `select`, `setText`, `clearText`) only bids when a browser is
  **frontmost**. Clicking a link in a browser the user is not looking at is not what "press
  Continue" means, so the expensive question is not worth asking.
- The access level is cached for twenty seconds. A permission granted in System Settings does not
  change between two keystrokes; re-proving it before every click is what cost the second and a
  half.

137 ms afterwards, against 1,700 ms before — and the first action after start still pays for one
probe, which the budget's worst case allows for rather than hides.

### A background process cannot bring a window to the front by itself

`NSRunningApplication.activate()` looks like the fast path and does nothing: a process that is not
itself in the foreground has no activation rights on macOS. Measured directly — the frontmost
application was still Finder 1.4 seconds after both `activate()` and `activate(options:)`.

`NSWorkspace.openApplication` works, because LaunchServices performs the activation on the
caller's behalf, and it costs about 1.6 seconds whether or not there is anything to launch. That
is the platform's price for the switch, not a slow implementation of it, and it is budgeted as
such: seconds, in its own row, with the reason written down in `ApplicationLauncher`.

### The visual grant was reading the whole screen

`ScreenCaptureKit` has no region filter, so a region capture is a *display* capture that the
caller is expected to crop. Nothing cropped it. A visual-control session granted a 900×652 window
was analysing the entire display, which is both wider than the grant it was given and the reason
it played badly: the brightest blob on the screen was often a white window somewhere else, and the
clicks it aimed there were refused by the grant it had — correctly, and silently.

The analysis buffer is now cropped to the granted region in the downscaler, where cropping is an
offset pointer and costs nothing, and the frame is relabelled so every coordinate downstream maps
through the region it actually covers. The same acceptance test that scored 1 point in eight
seconds now scores 64.

### A capture that never returns

With a dozen capture-using processes alive at once, ScreenCaptureKit accepted a screenshot request
and never called back. The caller stayed suspended forever, the client's request went unanswered,
and the daemon printed a leaked-continuation warning — an entire request path hung by something
outside the process.

Capture calls are now bounded: ten seconds, forty times the normal cost, after which the caller
gets `timeout` instead of silence. The abandoned framework call cannot be cancelled — it belongs
to ScreenCaptureKit — so this is about the caller getting an answer, not about stopping the work.
A robot that reports "capture timed out" is usable; one that hangs is not.

The obvious implementation of that bound does not work, which is worth writing down: racing the
call against a sleeping task inside `withThrowingTaskGroup` looks right and hangs anyway, because
a task group waits for every child to finish before it returns — including the child that is
stuck forever. `RobotKit.withDeadline` starts the work in a detached task and abandons it, which
is the only shape that actually returns.

The underlying condition is worth knowing about too: with several capture-using processes alive
at once — a dozen daemons left behind by interrupted test runs — new streams fail immediately
with `SCStreamErrorDomain -3805 "application connection being interrupted"` and screenshots come
back empty. `Scripts/check.sh` now clears stale daemons and fixtures before it starts, because a
suite that poisons its own environment is worse than no suite.

One more thing capture does that is easy to misread as a robot fault: **a screen that is not
changing stops producing frames.** ScreenCaptureKit marks them idle and the pipeline drops them,
which is correct and cheap — but the game fixture used to move its target only when it was hit,
so a session that was forbidden from clicking saw a perfectly static playfield and, quite
properly, nothing to do. The fixture now drifts the target continuously, like a real game.
