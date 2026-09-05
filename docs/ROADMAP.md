# AIRobot — Roadmap

Status after M1–M3 and the wire-format ergonomics pass. Updated as phases land.

**Build state:** 642 tests passing, 20 acceptance scripts green, clean debug and release builds,
15 modules. The full gate — `Scripts/check.sh` — runs in about five and a half minutes and was
last green end to end at 23:35 on 2 September 2026, with the Claude-Desktop MCP layer and voice
input included.

---

## DONE

| Area | What exists | Verified by |
|---|---|---|
| **Domain core** (`RobotKit`) | State graph, semantic finder, intents, action engine, risk/approval, conditions, logging. Zero dependencies. | 100+ hermetic tests |
| **macOS perception** (`RobotMacOS`) | AX tree reading, normalization, `AXObserver` events, `NSWorkspace` events, permissions, CGEvent input, process runner | Real-system smoke tests |
| **Adapters** (`RobotAdapters`) | Shell/process, editor family (VS Code/Cursor/…), Xcode via `xcodebuild`, generic project detection | Unit + real invocation |
| **Skills** (`RobotSkills`) | SQLite store, matching, runner, revisioning, action log | 11 tests, real DB |
| **Protocol** (`RobotIPC`) | JSON-RPC 2.0, NDJSON framing, method catalog, validation, peer-identity policy, loopback transport | 98 tests |
| **Daemon** (`RobotDaemon`) | Socket server, launchd activation, single-instance lock, **audit-token peer pinning**, graceful lifecycle | 53 tests incl. real sockets |
| **Client** (`RobotClient`) | `RobotControlling`, `LocalRobot`, `RemoteRobot`, reconnect/backoff, `ComputerStateProjection`, mode selection | 41 tests |
| **CLI** | daemon/embedded selection with one-line warning, `--daemon`, `--embedded` | Real end-to-end |
| **Events** (Phase 4) | Daemon event broker: state/task/log fan-out, per-client cursors, bounded queues, gap emission, replay on reconnect, history overflow | `Scripts/phase4-event-check.sh` — 12 steps against a real spawned daemon |
| **Perception performance** | Scoped observation, concurrent per-application reads, batched attribute IPC, per-observation walk budget, window and tree caches | `Scripts/perception-benchmark.sh` — live machine, budgeted |
| **Approval inversion** (Phase 5) | `ApprovalRouter`, daemon→client requests, endpoint ranking, task-scoped grants, expiry-is-denial, concurrent request dispatch | 11 real-socket tests + `Scripts/safety-check.sh` |
| **Revalidate before execute** (Phase 5) | Re-resolve the target after approval; refuse on change, re-approve on risen risk | 5 hermetic engine tests |
| **Access profile + safety floor** (Phase 6) | `AccessProfile` (read-only / guarded / trusted, or a JSON file), `SafetyFloor`, `LocalSafetyFloor`: command denylist, protected paths, tier ceiling, rate limits, circuit breaker, kill switch | 14 hermetic tests + `Scripts/safety-check.sh` against three real daemons |
| **Wire leniency** | Every field with a documented default is genuinely optional on the wire | `MinimalPayloadTests` — 13 literal minimal messages |
| **Persistent shells** (Phase 7) | `PTYSession` on a real `forkpty`, session registry with idle reaping, terminal intents through the same approval/safety/audit path, `terminal.read`/`terminal.list`, `airobot terminal` | 17 real-shell tests + `Scripts/terminal-check.sh` |
| **Terminal rendering** | Pty output flattened to the text a person would see: escapes, carriage returns, backspaces, cursor moves, erase-to-EOL | 11 hermetic tests, inputs captured from a real shell |
| **Secrets** | `SecretRedactor`, `EnvironmentPolicy`, keychain `CredentialStore`; children inherit no credentials; logs, the action log and reasoning context are all redacted | 25 tests incl. real child processes and shells |
| **Menus** (Phase 8) | Lazy path traversal, fuzzy matching, per-component verification, detailed failure candidates, `menu.describe`, `airobot menu` | 13 tests against live menus + `Scripts/menu-check.sh` |
| **Local OCR** (Phase 9) | ScreenCaptureKit capture, Vision recognition, one coordinate conversion, `OCRPerceptionProvider`, `OCRTargetingExecutor`, `airobot read` | 10 tests + `Scripts/ocr-check.sh` against an opaque window |
| **Realtime perception** (Phase 10) | `RobotRealtime`: capture, vImage downscale, differencing, template matching, luminance regions, tracking, events, full metrics | 34 tests + `Scripts/realtime-check.sh` at 15/30/60 fps against known motion |
| **Visual control** (Phase 11) | `VisualControlGrant`, `ControlPolicy`, `VisualControlSession`, chase-and-click, strategic signals, `airobot play` | 13 tests + `Scripts/game-check.sh` — plays a real game from pixels |
| **Browser** (Phase 12) | `BrowserBridge` over the browser's own scripting interface, structured DOM reads, tab control, `browser.*` methods, `airobot browser` | 18 tests + `Scripts/browser-check.sh` against a real Chrome |
| **Editors** (Phase 13) | `VSCodeAdapter` reading the editor's own workspace records, project detection, test running, `TestOutputParser` for four runners | 21 tests + `Scripts/editor-check.sh` |
| **iOS Simulator** (Phase 14) | `SimulatorAdapter` over `simctl`: devices, boot/shutdown, install/launch/terminate, installed apps, device log; interaction through the ordinary accessibility tier | 17 tests + `Scripts/simulator-check.sh` — walks a real iOS app through onboarding |
| **Xcode** (Phase 15) | Schemes, destinations (macOS and simulator), build, `xcodebuild test` with parsed XCTest failures, run-on-simulator through the simulator adapter | 4 parser tests + `Scripts/xcode-check.sh` against a generated real project |
| **Verification & recovery** (Phase 16) | `StepExpectation` (a `StateCondition`), `VerificationOutcome`, `FailureKind`, `RecoveryPolicy`, `StepRunner`; every task step is acted, verified, classified and bounded-retried, and refusals are never retried | 18 tests + `Scripts/recovery-check.sh` against two real daemons |
| **Reasoning, wired** (Phase 17) | The daemon constructs a provider (keychain credential, profile-gated), `daemon.info` reports what it can escalate to and why not, `ScriptedReasoningProvider` makes the whole escalation path testable without a network, `airobot status` | 9 tests + `Scripts/escalation-check.sh` — local → unknown → proposal → validation → execution → verification against a real fixture |
| **The product test** (Phase 18) | Launch an API client, read its saved requests, pick the topmost from its on-screen order, select it, send it, read the response — verified twice, against the application and against the server's own log | `Scripts/api-console-check.sh` |
| **Skills, with a lifecycle** (Phase 19) | candidate → active (two clean deliberate runs) → superseded by a proven revision, or deprecated; failures grouped by step and classified; an imported document's claimed history is discarded; `skills.run` is the only path that runs an unproven candidate | 14 tests + `Scripts/skills-check.sh` against a real application and a real store |
| **Latency budget** (Phase 20) | Every layer measured through a real daemon and held to a ceiling; browser bidding no longer costs 1.5s per action; capture calls bounded | `Scripts/latency-check.sh`, `docs/PERFORMANCE.md` |
| **Security audit** (Phase 21) | Every surface added in phases 12–20 re-examined against the threat model; two findings fixed (an imported skill's claimed history; a capture that could hang a request forever) | `docs/SECURITY.md` audit table + 7 new tests |
| **Desktop client** (Phase 22) | State browser, event feed, task runner with per-step verification, skills with their lifecycle and failures, capabilities including what it can escalate to; Pause and Stop always visible, Emergency Stop on ⇧⌘. | `Scripts/app-check.sh` — the robot reads the app's own accessibility tree |
| **Aliya** (Phase 25) | The spoken persona: wake word ("Aliya", word-boundary matched across recogniser spellings), on-device STT+TTS, narrated flows ("play X on YouTube" — open, search, read the tree, press the matching link, verify), outcome spoken; app rebranded Aliya.AI with the same bundle identity so the TCC grant survives | 14 tests + `Scripts/app-check.sh`; docs/ALIYA.md |
| **Launcher litter fix** (Phase 25) | `focus()` on a bare executable used LaunchServices, which "opens" a Unix binary in a brand-new Terminal window — every activation measurement left one behind. Non-bundled processes are now raised via `kAXFrontmostAttribute` instead, which cannot launch anything | Full gate run with Terminal window count asserted unchanged |
| **Claude Desktop as the brain** (Phase 24) | `RobotMCP` + `airobot-mcp`: a thin MCP adapter exposing 13 semantic tools to Claude Desktop over stdio, no API key, no approval authority, structurally unable to touch AX/CGEvent/PTY/capture; `RobotVoice` (mic → on-device text → editable transcript) and a microphone in the app | 28 tests + `Scripts/mcp-check.sh` — a real MCP session over a pipe against a real daemon |
| **The product test, for real** (Phase 23) | Postman opened, the topmost saved request identified from the sidebar's own geometry, executed, and the response read back from Postman's interface — `200 OK`, 64 ms, 668 B | `Scripts/postman-check.sh` |
| **Wire format** | No Swift-synthesized shapes (`_0`, `{"rawValue":…}`, alternating-array dicts) anywhere on the surface | Verified with a hand-written Python client |

---

## IN PROGRESS

Nothing. Phases 4 through 24 are complete and verified against real daemons and the live machine.
The final gate is `Scripts/check.sh`: build, 642 unit tests, 20 acceptance scripts against real
applications, and the perception benchmark. Last run green end to end in 5 minutes 39 seconds.

---

## NEXT

Nothing outstanding from the phase plan. What is left is listed under BLOCKED and DEFERRED, and
each entry says what it is waiting for.

---

## Phase 5 — approval, inverted

A daemon has no host process to ask. Every risky action it is handed has to travel back out over
the socket as a JSON-RPC *request* from daemon to client — the only thing in the protocol that
runs that way, and the reason the envelope is JSON-RPC rather than something simpler.

Four rules are structural rather than conventional:

- **No approval-capable client means denial.** Not a pause, not a queue, not an auto-approval.
- **Expiry is denial.** A prompt nobody answers has been declined.
- **A grant belongs to a task.** "Yes, and stop asking" is an answer about the job in hand; it is
  cleared when the task ends, however it ends, and it never crosses into another task.
- **Critical is never served from a grant.** Every single time, a fresh decision.

### Two bugs this uncovered, both of which only a real socket could show

1. **The read loop deadlocked itself.** A connection that awaits each request cannot read the
   approval answer, because the answer arrives on the connection the loop stopped reading.
   Requests now dispatch off the loop, bounded at 32 in flight. `SelfApprovingRequestTests` fails
   against the old serial dispatch — verified by putting it back.
2. **The expiry raced a task group that could never finish.** Racing an uncancellable
   continuation against a sleep leaves the group waiting on a child that never returns. The
   deadline now lives in the connection, where resuming the continuation *is* the timeout.

### And two wire-contract leaks a Swift-only test cannot see

- `ShellCommand` demanded all six fields because synthesized decoding ignores initializer
  defaults. `{"executable":"/usr/bin/true"}` now works, as it always should have.
- `RiskLevel` travelled as `1`. It travels as `"medium"` now — the raw value orders the cases,
  which is not the same as being the contract. Numbers still decode.

### Revalidation before execution (TOCTOU)

Deciding what to act on and acting on it are separated by a human's reaction time. The bid
resolves a target; the executor resolves it again inside `execute`. If the state graph moved in
between, the engine re-resolves and **refuses** if the answer changed — a human who approved
pressing "Cancel" must not end up pressing whatever slid into its place. Risk that rose in the
meantime is re-approved rather than assumed. Observational intents are exempt: there is no target
for the screen to move.

---

## Phase 6 — the access profile, and the floor beneath it

Two layers, and the distinction between them is the whole design.

**The access profile** is a statement of intent by the person running the robot: `read-only`
while they are deciding whether to trust it, `guarded` for everyday use, `trusted` when they set
up the task themselves and are watching it. It sets the auto-approval threshold, the tier floor,
whether shell commands exist at all, whether an external model may be consulted and what risk it
may propose, the rate limits, and the breaker thresholds. It is chosen where the daemon starts
(`--profile`, or `--profile-file` for a custom one) and is **read-only over the protocol** — a
client that could widen its own envelope from the socket would make the envelope a suggestion,
and the socket is the side that untrusted content eventually reaches.

**The safety floor** is not configurable, by anyone, ever. `rm -rf /`, `mkfs`, `diskutil erase`,
`csrutil disable`, `security delete-keychain` and the rest are refused whatever the profile says
and whatever a human answers. Writing into `/System`, `/usr/bin`, `~/.ssh` or the keychain
directory is refused; reading from them is not. No profile can be constructed — in Swift, through
the setter, or from JSON — that auto-approves a critical action.

### Ordering

    kill switch → floor → profile → circuit breaker → rate limit → approval → revalidate → execute

The safety layer runs **before** the human, and that ordering is the point. Asking somebody to
approve something the robot was never going to do is how a prompt becomes noise, and a prompt
people dismiss by reflex is not a safety control. A safety refusal also never falls back to a
lower tier: every one of these refusals is about the *action*, so a cruder instrument is the same
refusal with worse aim.

### What the acceptance script proves against real daemons

`Scripts/safety-check.sh` starts three daemons — guarded, read-only, and a tight profile read
from JSON — and drives them from a hand-written Python client:

- `rm -rf /` is refused by the floor **with a client answering yes to everything**, and the human
  is never asked. Nothing is executed.
- `rm /System/…` is refused as a protected path; `cat /System/…` is allowed after approval.
- The read-only profile refuses shell commands and refuses to press anything, as a profile
  decision rather than as a rate limit — telling somebody to wait for something that will never
  become available is worse than telling them no.
- The circuit breaker opens after two real failures and says how long to wait.
- The rate limit stops a runaway, and falling back down the tiers counts as one action rather
  than several.
- `control.stop` refuses every action while still allowing observation, and `control.reset`
  restores it.

### One design correction this turned up

Rate limiting was charging one slot per *candidate executor*, so the same limit meant something
different depending on how many executors happened to bid. It now charges once per action.

---

## Phase 7 — persistent shells

`runCommand` remains the right tool whenever the work really is one command: a child process has
an exit code, and that is worth a great deal. A session is for the cases a sequence of
independent processes cannot express, where the *state between* commands is the point — a
directory changed into, an environment activated, an `ssh` connection held open, an installer
waiting for an answer.

It is a real pseudo-terminal, not `Process` with pipes. A pipe is not a terminal: `isatty` is
false, so the shell disables job control, programs switch to block buffering, `ssh` refuses to
prompt, and anything with a progress bar behaves differently from what a person would see.

Opening, writing, signalling and closing are ordinary intents through `action.perform`, so they
pass the same approval, safety and audit path as everything else. **Only reading is its own
method** — nothing changes by looking. That split matters: a shell reachable through a side door
would be a way around the command guard, and `Scripts/terminal-check.sh` checks that typing
`rm -rf /` into a session is refused by the same floor rule as running it, without anyone being
asked.

### Four bugs that only a real shell could show

1. **The forked child deadlocked before `exec`.** After `fork()` in a multi-threaded process only
   async-signal-safe calls are defined, and the child was calling `setenv` and allocating Swift
   strings. It hung intermittently, silently, with no output and no exit. Everything the child
   needs is now built in the parent; the child does `chdir`, `close` and `execve` and nothing else.
2. **A shell inherited the daemon's control socket.** `fork` copies every descriptor, so a shell
   the robot opened held an authorized channel to the daemon that opened it — and kept that socket
   alive after the daemon closed it, which is how it was found: an unrelated test's shell made
   "restart on the same socket" fail intermittently. Now `FD_CLOEXEC` from the moment the socket
   exists, and the pty child closes everything above stderr before exec.
3. **"Quiet" and "has not started yet" are indistinguishable.** A login shell takes about a second
   to source its rc files, during which it has produced nothing — which trivially satisfies any
   quiet window. Sessions were reported ready before they could accept input, so the first command
   of every session was typed into a shell that was not listening. A session is now open when it
   has said something *and then* gone quiet.
4. **`"\r\n"` is one grapheme in Swift.** Iterating `Character`s sees neither a carriage return
   nor a newline, and every line of a transcript collapsed into one. The renderer works over
   Unicode scalars.

### Output is text, not a rendering protocol

What comes off a pty is interleaved with cursor movement, colour, line redraws and the shell's own
autosuggestion rewriting the line as you type. `TerminalTextRenderer` reduces it to what a person
would see. It is a small terminal emulator — a single line being overwritten, which covers
prompts, progress output and shell redraws — not a full one: a full-screen program like `vim`
produces text it cannot meaningfully flatten, and it says so rather than pretending. The echo of
the command is stripped from collected output, because the caller knows exactly what it sent and
a syntax-highlighting shell echoes it back rewritten.

### The one weak claim, stated plainly

A session has no exit code. Collection ends when the shell stops producing output for a quiet
period, which is the heuristic every terminal-automation tool uses and is not the same as "the
command finished". `Scripts/terminal-check.sh` reports a collection that hit its timeout as
truncated rather than as complete. When exactness matters, `runCommand` is the answer.

---

## Perception performance — fixed, measured both ways

The reported "16 second" observation was never one problem. Profiling (`/usr/bin/sample`, not
guesswork) found five, and each was fixed on its own terms. Nothing here is a longer timeout;
one timeout was *shortened*, and only for the breadth-first sweep.

### What was wrong, and what replaced it

| # | Cause | Fix |
|---|---|---|
| 1 | `.frontmostWindow` swept every running application before looking at the one window it was asked about | Scoped observation. The application roster now refreshes from `NSWorkspace`, which needs no accessibility and no round trips |
| 2 | Applications were read one after another, though they are separate processes with nothing to wait for from each other | `AXConcurrency.map` — `DispatchQueue.concurrentPerform`, not a `TaskGroup`, because these are blocking IPC calls and would starve the cooperative pool |
| 3 | Listing an application's windows walked an element tree per window | New `ObserveScope.applicationWindows` — the targeted counterpart to `applicationsAndWindows` |
| 4 | ~15 synchronous round trips per element, one per attribute | `AXUIElementCopyMultipleAttributeValues`: one round trip per element. Action names cannot ride along, so they are read only for roles that can plausibly carry one |
| 5 | One busy application set the floor for the whole sweep, and a hung one cost two full timeouts | Short bulk timeout for background applications (the frontmost keeps the full one), single-round-trip liveness via the `AXError` we were already given, and a window-list cache that keeps its original provenance timestamps |

Plus two ceilings, because some applications answer accessibility in microseconds and some in
~100 ms *per element*:

- **A wall-clock budget per observation** (1.5 s), shared across the windows of a scope rather
  than granted to each. The walk is breadth-first and windows are ordered focused-first, so a
  truncated read keeps the shallow, control-bearing part of the window the caller meant. The
  truncation is logged, never implied.
- **A short-lived element-tree cache** (750 ms), dropped immediately on any accessibility
  notification for that application. It exists to absorb a burst of observations of the same
  window, not to keep a picture of the screen.

### Measured, same machine, 16 applications running

| Operation | Before | After |
|---|---|---|
| `apps` / `state` — every application and window, no trees | 3.6–4.3 s | **0.20 s** |
| `windows Notes` | 41 s | **0.11 s** |
| `windows Finder` | 27 s | **0.12 s** |
| `tree Code` — VS Code, 2,864 elements | 5.1 s | **0.37 s** |
| `tree System Settings` — ~100 ms per element in the app itself | 20.1 s | **1.35 s** (truncated at the budget, logged) |
| `tree Notes` | 41 s | **1.62 s** |
| `find` in the frontmost window | — | **0.13 s** |

The budget for a single application's element trees is arithmetic rather than a number somebody
liked: one accessibility messaging timeout to learn an unresponsive application will not answer
(1.5 s), plus the per-observation walk budget (1.5 s), plus process start. The deadline is checked
between windows as well as inside the walk, so an application with six windows cannot cost six
budgets.

`Scripts/perception-benchmark.sh` measures all of this against whatever is actually running and
fails if anything exceeds its budget. It is a real-machine acceptance test, not a unit test:
there is no way to fake how long macOS takes to answer.

### What is still slow, and why it is not a bug

- A targeted read of an application that is not answering costs one accessibility messaging
  timeout (1.5 s). There is no way to learn that an application will not answer without waiting
  for it. Afterwards it is served from cache, and the cached nodes carry the timestamps that say
  how old they are.
- System Settings answers accessibility at roughly 100 ms per element. Its tree is truncated at
  the budget rather than walked to completion.

---

## Phases 12–15 — the applications that are worth not clicking

Four adapters, one argument: when an application has a real interface, driving its window is the
worst available option. Each of these replaced a plausible screen-driving approach with a
deterministic one, and each turned up something that only a real application could show.

### Phase 12 — the browser

Structured page reads through the browser's own scripting interface rather than a screenshot, and
no listening socket: no extension, no local HTTP server, nothing another process on the machine
can reach. `BrowserAccessLevel` reports honestly what is reachable — `.none`, `.navigation` (tabs
and URLs, always available) or `.document` (interactive elements and clicking).

Chrome will not enable *Allow JavaScript from Apple Events* by synthetic means. `defaults write`
does not take, the robot's own menu traversal reports success without the setting changing, and
Apple's own System Events click fails the same way — Chrome requires genuine human interaction
for that one toggle. The check says so and asks, rather than pretending.

### Phase 13 — the editor

The editor's own records, not its window: `storage.json`'s `backupWorkspaces.folders` combined
with live window titles gives the open folders without reading a single pixel. Tests run through
the project's own tooling and the output is parsed into named failures with file and line.

One tier-discipline correction came out of this. `ApplicationLifecycleExecutor` was bidding on
`openProject` at tier 1, which beats an adapter at tier 2 regardless of confidence — so `open`
handed folders to Finder. The fix was to remove the bid, not to lower it: **where a lower tier is
the wrong tool, the answer is not to bid low; it is not to bid.**

### Phase 14 — the iOS Simulator

`simctl` for everything a person would do through the Simulator's menus, and the *ordinary
accessibility tier* for everything they would do inside the app. The Simulator forwards the
simulated app's accessibility tree to the host, so an iOS button is pressed through exactly the
same path as a Mac button — `Scripts/simulator-check.sh` walks a real three-screen iOS app through
onboarding, and every press is tier 5, the same tier a Mac window uses. No iOS-specific
interaction code exists in the robot.

One thing the bridge does not forward: an element that a screen-change notification was posted
*with* arrives on the host as `AXUnknown` with no title and no frame. The fixture posts
`.layoutChanged` with no argument instead. Worth knowing before blaming the robot for a label it
cannot see.

### Phase 15 — Xcode

Schemes read from the project, the destination worked out from the scheme's own
`SUPPORTED_PLATFORMS`, and then build, test or run. Running an iOS scheme composes the simulator
adapter rather than reimplementing it. A failing build returns parsed diagnostics — 211 bytes with
file and line, not three thousand lines of log. A failing test run returns which tests failed,
where, and what the assertion said; it returns an *outcome*, not an error, because "two tests
failed" is an answer and throwing would send the engine down a tier to look for a Run button.

The acceptance fixture is a generated `.xcodeproj` with a real app target and a real XCTest target
whose tests really fail. Checking a report that says "two tests failed, here and here" needs a
project where exactly that is true.

A parser bug this uncovered: `parseSwift` had a rudimentary XCTest branch that shadowed the newer
`parseXCTest`, so `xcodebuild test` produced failures named `-[Suite.Suite test]` with no location
and no message. The two parsers now cover disjoint runners and their results are merged, because
Xcode 16 runs swift-testing and XCTest in the same invocation and both sets of tests count.

---

## Phase 24 — Claude Desktop is the brain, AIRobot is the body

A product layer on top of the finished runtime, and an architectural commitment: the reasoning
lives in Claude Desktop, the computer control lives in AIRobot, and a local MCP server is the only
thing between them. Claude never uses its own computer-use feature and never needs permission to
click; the user grants *AIRobot* control, and Claude asks AIRobot to act.

### The adapter that cannot cheat

`RobotMCP` is a thin translation from MCP tool calls to `RobotControlling` method calls — and it
is built so it cannot be anything more. It does not link `RobotMacOS`, so an `AXUIElement`, a
`CGEvent`, a pty or a capture stream is simply not reachable from the module. The safety of "the
MCP layer holds no computer-control code" is structural, not a matter of discipline.

Two boundaries a reasoning client must not cross, both enforced here. `airobot-mcp` connects to
the daemon *without* the approval capability — a model is not an authority that can approve a
risky action on the user's behalf, so that decision stays with the daemon's policy and the human.
And `task_start` never asks the daemon for external reasoning: Claude is the brain, and a daemon
calling a model of its own would be a second brain arguing with the first. The server holds no API
key and, again, cannot construct a provider because it does not link the module that can.

### Semantic, not mechanical

Thirteen tools, all in the vocabulary of on-screen things: `perform` presses a *named* control,
`computer_state` returns a structured snapshot, `task_start` hands over a goal. There is no
`click(x,y)` and no `keystroke`. Claude reasons; AIRobot decides which pixel, through which tier,
and whether it worked. `screenshot` — actual pixels — is the one exception, and it is off unless
the operator opts in, because an image is the one read redaction cannot clean.

### The disconnect property, proved over a pipe

`Scripts/mcp-check.sh` runs a real MCP session over `airobot-mcp`'s stdio against a real daemon,
starts a task, **closes the MCP session entirely**, reconnects, and collects the result. The task
ran to completion with nobody attached, because the daemon owns it — which is the whole reason
`task_start` returns an id instead of blocking.

### Voice, decoupled from everything

`RobotVoice` is a `SpeechRecognizer` protocol with an on-device Apple implementation
(`requiresOnDeviceRecognition`, so audio never leaves the machine) and a scripted one for tests.
It does exactly one thing — turn speech into text — and knows nothing about Claude, about AIRobot,
or about what happens to the transcript next. The pipeline is a straight line: mic → local
speech-to-text → an editable transcript the user reviews → wherever they send it. A misheard
command is caught by eye before it acts, which is why review is on by default.

---

## Phase 23 — the gate, and what it took to make it honest

`Scripts/check.sh` is the whole thing: a clean rebuild, the unit suite, every acceptance script
against real applications on the real machine, and the perception benchmark. It takes about five
minutes and it takes over the screen, because the things it is checking are things that happen on
a screen.

Getting it green end to end turned up four faults that a passing test in isolation had hidden.

### The visual grant was reading the whole screen

ScreenCaptureKit has no region filter, so a "region" capture is a display capture the caller is
expected to crop — and nothing cropped it. A session granted one 900×652 window was analysing the
entire display: wider than the grant it had been given, and the reason it played the target game
so badly. The brightest thing on screen was often a white window somewhere else, and the clicks
it aimed there were refused by its own grant. Cropping now happens in the downscaler, where it is
an offset pointer and free, and the frame is relabelled so every coordinate downstream maps
through the region it actually covers. The same test went from 1 point in eight seconds to 64.

### A capture that never returned

With a dozen capture-using processes alive at once, ScreenCaptureKit accepted a screenshot request
and never called back. The caller stayed suspended forever, the client's request went unanswered,
and the daemon printed a leaked-continuation warning. Capture is bounded now — and the obvious
implementation of that bound does not work: racing the call against a sleeping task inside
`withThrowingTaskGroup` hangs anyway, because a task group waits for every child before returning,
including the one that is stuck. `RobotKit.withDeadline` starts the work detached and abandons it.

### A static screen stops producing frames

The target-game fixture moved its target only when it was hit, so a session forbidden from
clicking watched a perfectly still playfield — and macOS stops delivering frames for a screen that
is not changing. The robot correctly had nothing to do; the test incorrectly expected otherwise.
The fixture now drifts its target continuously, like a real game.

### Two daemons sharing one database

Several acceptance scripts started a second daemon without giving it its own store, so both
opened the user's real skills database — which made one of them slow to start, and meant the
suite wrote fixture skills into what the machine had actually learned. Every acceptance daemon
now gets a private database, and `check.sh` clears stale daemons and fixtures before it starts.

### Postman

Earlier in this work Postman 11.93.0 would not stay running: launched from a shell it exited about
a second later, before its own logger wrote a line, with a valid Developer ID signature, no crash
report, and nothing in the system log but a normal shutdown. The product test was therefore built
against an equivalent saved-request console, which is still in the suite as
`Scripts/api-console-check.sh`.

Once the machine's owner opened Postman themselves, it ran normally — and the real test was
written and now passes: `Scripts/postman-check.sh` opens Postman, reads its collections, works out
which request is topmost from where the rows are on screen, opens it, sends it, and reads the
response back out of Postman's own interface. What it could not do in one respect is worth
recording: the robot refused to press "Send" until the query was narrowed, because "Send" matched
both the button and the "Send options" menu beside it, and refusing an ambiguous target is the
behaviour rather than a shortcoming.

---

## BLOCKED

| Item | Blocker |
|---|---|
| launchd socket activation, end-to-end | Needs the installed LaunchAgent (Phase 6/M6 packaging). Implemented and falls back correctly; the activated path itself is unexercised. |
| Peer pinning against a genuinely team-signed client | Needs a signed build. Currently only proven against ad-hoc binaries, which are correctly *refused*. |
| Full Disk Access–dependent capabilities | No API exists to request it; manual grant only. |

---

## DEFERRED (with reasons)

| Item | Reason |
|---|---|
| Root / privileged execution | Explicitly out of scope by instruction. `sudoers` allowlist and an `SMAppService` helper are designed in `FULL-ACCESS-PLAN.md`. |
| Windows / Linux | macOS only. |
| Large local VLM | Phase 11 starts with deterministic techniques (differencing, template matching, tracking) behind an abstraction that admits a model later. |
| `log --actions` over the protocol | The durable action log has no RPC method yet; the CLI says so rather than showing different data silently. |
| Dry run in the daemon | Needs the engine's bid path; currently refused rather than faked. |

---

## Permanent macOS boundaries

Documented so no one spends a week on them:

- The login window and lock screen cannot be automated — no process in the user session runs there.
- Password fields under Secure Input Mode drop synthesized events by design. Detectable via
  `IsSecureEventInputEnabled()`, not defeatable.
- SIP prevents modifying `/System`, loading unsigned kexts, and reading another process's memory.
- Keychain ACLs are not bypassed by root.
- DRM-protected video captures as black frames.
- Touch ID and hardware keys require physical presence.
