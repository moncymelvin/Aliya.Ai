# Phase 1 — Always-On Runtime: architecture proposal

**Status: awaiting approval. No code has been written.**

Answers the nine pre-work questions, then proposes a Phase 1 plan. Phase 2 (IPC) is designed
here too, because point 5 asks for the socket protocol and because a daemon with no IPC has no
observable behaviour — they must land together.

Scope discipline: this touches `RobotEngine` (lifecycle only), adds three new targets, and
changes `airobot` / `AIRobotApp` to be clients. `RobotKit`, `RobotMacOS`, `RobotAdapters`,
`RobotSkills` and `RobotReasoning` are **not** modified. Consistent with rule 12, the daemon runs
as an unprivileged LaunchAgent in the user's GUI session — no root anywhere in this phase.

---

## 1. Repository inspection

Unchanged since v0.1 shipped: 75 Swift files, 8 modules, 96 tests passing.

| Component | Kind | Holds | Process-local? |
|---|---|---|---|
| `StateGraph` | actor | the world model, event ring (800), subscriber continuations | no — pure values |
| `AccessibilityPerceptionProvider` | actor | `applicationElements`, `windowElements`, `elementIndex` → **`AXElement` handles** | **yes, absolutely** |
| `AXEventObserver` | class + own thread | `AXObserver` refs, `CFRunLoopSource`s | **yes** |
| `WorkspacePerceptionProvider` | actor | `NSWorkspace` notification tokens | **yes** |
| `PerceptionCoordinator` | actor | 3 long-lived `Task`s | yes |
| `ActionEngine` | actor | executor registry | no |
| Executors | structs | `ProcessRunner`, `ApplicationLauncher`, `InputSynthesizer` | partly |
| `AdapterRegistry` | actor | adapters | no |
| `SkillStore` | actor | `sqlite3*` (WAL) | handle yes, data no |
| `RobotControl` | actor | mode + parked continuations | yes |
| `SessionApprovalPolicy` | actor | session grants + **a host-supplied closure** | **yes** |
| `RingBufferLogSink` | class + lock | 4000 log records | yes |
| `TaskOrchestrator` | actor | none (stateless per call) | no |

## 2. Current runtime lifecycle

Three distinct lifecycles exist today, and none of them is a daemon.

**CLI** — `AIRobotCLI.run` calls `makeRobot()` per invocation → `Robot.bootstrap` constructs the
entire graph → one command runs → `defer { Task { await robot.shutdown() } }` → process exits.
`startEventObservation` is set only for `watch` ([CLI.swift:117](../Sources/airobot/CLI.swift#L117)),
because for a one-shot command the subscription cost buys nothing. **Every invocation re-observes
the world from scratch** (~200 ms) and throws it away.

**GUI** — `RobotViewModel.start()` bootstraps once, holds the `Robot` for the app's life, runs an
event-stream task plus a 2 s poll task. Dies with the window.

**Embedded** — `Robot.bootstrap` is a public API; anything linking `RobotEngine` gets a full
runtime. This path must survive Phase 1 (see §7).

The consequence: **there is no continuity.** Skills and the action log persist in SQLite; the
world model, the AX subscriptions, the element index and all in-flight work do not.

## 3. What becomes daemon-owned — and the constraint that forces it

### The hard constraint

`AXUIElement` is a client-side handle to an element in another process. **There is no public API
to serialize one or reconstitute it in a different process.** `AccessibilityPerceptionProvider`
keeps `elementIndex: [ElementID: IndexEntry]`, where each entry holds a live `AXElement`
([AccessibilityPerceptionProvider.swift:65-67](../Sources/RobotMacOS/Accessibility/AccessibilityPerceptionProvider.swift#L65)).

Therefore: **the process that observes an element must be the process that acts on it.** A client
can hold a copy of `ComputerState` to render or to reason about, but `press(query)` has to execute
where the handles live. Perception and action cannot be split across the boundary.

This is not a preference. It settles the ownership question outright, and it also validates the
existing API shape: `RobotIntent` already describes *what*, never *which handle*, so the public
surface survives the move unchanged.

### Ownership after Phase 1

**Daemon-owned (moves, exclusively):** `StateGraph`, all three perception components,
`PerceptionCoordinator`, `ActionEngine` + every executor, `AdapterRegistry`, `SkillStore`,
`RobotControl`, `TaskOrchestrator`, `ReasoningGateway`, log sinks.

**Split:** `ApprovalPolicy` — the *policy* stays in the daemon; the *decision* is delegated to a
connected client (§5.4).

**Client-side only:** a read-only `ComputerState` projection, view state, terminal rendering.

### Two consequences worth deciding on now

**TCC identity.** `airobotd` is a new executable, so it gets its own Accessibility entry in
System Settings. That means one re-grant during migration — but afterwards **the CLI stops needing
a grant at all**, because it no longer touches AX. Today you must grant Accessibility to
Terminal.app to use `airobot`; after Phase 1 the grant lives on one stable, signed daemon. That is
a real usability and security improvement, not just a migration cost.

**Unbounded growth.** Every current host is short-lived, so nothing accumulates. A daemon running
for weeks will grow `elementIndex` without bound as windows come and go. This is a **new
requirement introduced by "always-on"**: element trees need a TTL (drop trees for windows not
touched in N minutes; keep the app/window skeleton, which is cheap). Folded into Phase 1 rather
than deferred to Phase 4, because a leak in a permanent process is not a nice-to-have.

## 4. LaunchAgent / SMAppService design

**LaunchAgent, not LaunchDaemon.** Accessibility, `CGEvent` posting and `NSWorkspace` all require
the user's GUI session. A LaunchDaemon runs outside it and can do none of them.

`SMAppService.agent(plistName:)` (macOS 13+, verified in the SDK). The header states the plist
**must** live in the calling app's `Contents/Library/LaunchAgents`, and that `BundleProgram` may
be used for a bundle-relative executable path so the app survives relocation.

```
AIRobot.app/Contents/
├── MacOS/AIRobot                       # GUI
├── Helpers/
│   ├── airobot                         # CLI (already there)
│   └── airobotd                        # NEW — the runtime
└── Library/LaunchAgents/
    └── com.airobot.daemon.plist        # NEW
```

```xml
<key>Label</key>                    <string>com.airobot.daemon</string>
<key>BundleProgram</key>            <string>Contents/Helpers/airobotd</string>
<key>RunAtLoad</key>                <true/>
<key>KeepAlive</key>
  <dict><key>SuccessfulExit</key>   <false/></dict>   <!-- restart on crash, not on clean exit -->
<key>LimitLoadToSessionType</key>   <string>Aqua</string>  <!-- GUI session: required for AX -->
<key>ProcessType</key>              <string>Interactive</string>
<key>ExitTimeOut</key>              <integer>10</integer>
<key>Sockets</key>
  <dict><key>Control</key>
    <dict>
      <key>SockPathName</key>       <string>…/AIRobot/control.sock</string>
      <key>SockPathMode</key>       <integer>0600</integer>
      <key>SockFamily</key>         <string>Unix</string>
    </dict>
  </dict>
```

Registration: `SMAppService.agent(plistName: "com.airobot.daemon.plist").register()`. The user
approves once in System Settings → Login Items. `status` reports `.enabled` / `.requiresApproval`
/ `.notRegistered`, which the GUI surfaces directly.

**Recommendation: use launchd socket activation** (the `Sockets` key above). launchd creates,
owns, permissions and cleans up the socket, and hands it over via `launch_activate_socket("Control", …)`
(verified present in `launch.h`). That eliminates the entire stale-socket problem class and
enables on-demand start. Keep a manual `bind()` path for `--embedded` and development runs.

`LimitLoadToSessionType: Aqua` is the line people forget; without it the agent can load in a
non-GUI context where every AX call fails with `apiDisabled` and the cause is invisible.

## 5. The control protocol

**Transport:** `SOCK_STREAM` Unix domain socket at
`~/Library/Application Support/AIRobot/control.sock`.
Parent directory `0700`, socket `0600`. Path length here is 58 bytes against `sun_path`'s 104
(verified) — comfortable, but the daemon should fail with a clear message rather than a truncated
bind if a long home directory ever pushes it over.

**Framing:** newline-delimited UTF-8 JSON (NDJSON), 16 MB line cap. JSON string escaping
guarantees no raw newline inside a message, so the framing is unambiguous, and the stream stays
readable with `nc`/`socat` during development — worth a lot when debugging a background process.

**Envelope: JSON-RPC 2.0.** Chosen specifically because it defines *bidirectional* requests. The
daemon needs to ask a client for approval (§5.4), which a request/response-only protocol cannot
express.

```jsonc
{"jsonrpc":"2.0","id":"c1","method":"action.perform","params":{…}}   // client → daemon
{"jsonrpc":"2.0","id":"c1","result":{…}}                             // daemon → client
{"jsonrpc":"2.0","method":"event.state","params":{…}}                // notification
{"jsonrpc":"2.0","id":"s7","method":"approval.request","params":{…}} // daemon → client request
```

### 5.1 Handshake and versioning

First message on every connection:

```jsonc
→ {"method":"daemon.hello","params":{
     "client":"airobot-cli","clientVersion":"0.2.0",
     "protocol":1,"capabilities":["events","approval"]}}
← {"result":{"protocol":1,"daemonVersion":"0.2.0","sessionId":"…",
     "accessProfile":"guarded","permissions":{…},"methods":[…]}}
```

Major-version mismatch → the daemon refuses with a typed error naming both versions. A client and
daemon from different builds of a fast-moving project **must not** half-work.

### 5.2 Method set (Phase 1)

| Group | Methods |
|---|---|
| daemon | `hello`, `info`, `shutdown` |
| control | `status`, `pause`, `resume`, `stop`, `reset` |
| state | `snapshot(scope?)`, `observe(scope)`, `find(query)` |
| action | `perform(intent, taskId?)`, `waitFor(condition, timeout)` |
| task | `start(goal, allowExternalReasoning) → taskId`, `await(taskId)`, `cancel(taskId)`, `list` |
| skills | `list`, `get`, `save`, `delete`, `runs` |
| log | `tail(limit, level)` |
| events | `subscribe(kinds, sinceGeneration?)`, `unsubscribe` |

Daemon → client: `event.state`, `event.task`, `event.log`, `event.gap`, `approval.request`.

`task.start` returns immediately with a `taskId`; progress arrives as `event.task`; `task.await`
optionally blocks for the result. The CLI uses start+await, the GUI uses start+events. This is
what makes "continue tasks independently of the UI client" true rather than aspirational — the
task lives in the daemon's `TaskOrchestrator` and a disconnect is invisible to it.

### 5.3 Events, resume and gaps

`StateGraph` already exposes `currentGeneration()` and `events(since:)`
([StateGraph.swift:47-55](../Sources/RobotKit/State/StateGraph.swift#L47)). That *is* the reconnect
cursor — no new machinery needed:

```jsonc
→ {"method":"events.subscribe","params":{"kinds":["state","task"],"sinceGeneration":41822}}
← {"result":{"generation":41837,"replayed":15}}
```

The history ring is bounded at 800. If a client has been away longer than the ring, the daemon
sends `event.gap` and the client re-snapshots. Explicit gaps beat silent divergence: a client that
believes it is current but has missed a window closing will confidently address an element that
no longer exists.

Backpressure follows the policy already used by `StateGraph.subscribe`
(`.bufferingNewest(256)`): a slow client **never** applies back-pressure to perception. Drop
notifications, never responses, and send `event.gap`.

### 5.4 Approval inversion — the biggest protocol consequence

Today approval is a closure the host process supplies
([Robot.swift](../Sources/RobotEngine/Robot.swift) `configuration.approvalHandler`). A daemon has
no host, so approval must invert into a **server → client request**:

```jsonc
← {"id":"s7","method":"approval.request","params":{
     "intent":"press \"Delete Account\"","risk":"HIGH",
     "resolvedTarget":"button \"Delete Account\" in window \"Settings\"",
     "tier":"ax-action","taskId":"…","expiresInMs":30000}}
→ {"id":"s7","result":{"decision":"approved"}}
```

- Clients declare `"approval"` in their handshake capabilities.
- The daemon routes to the highest-priority connected approver (GUI > CLI-with-a-tty > none).
- **No approver connected** → the profile's fallback. For `guarded` that is *deny*, which means an
  unattended daemon with no GUI can do nothing above LOW risk. That is correct, and it is exactly
  the coupling that Phase 6's `AccessProfile` exists to change deliberately.
- Timeout → deny, and the pending request is cancelled if the approver disconnects.

### 5.5 Authentication

Filesystem permissions stop *other users*. They do **not** stop other processes running as you —
and this daemon will eventually have full machine control.

1. `0700` directory + `0600` socket (baseline).
2. `getpeereid()` on accept; reject any uid ≠ ours. Cheap defence against a mis-set umask.
3. **Peer code-signature pinning** — `LOCAL_PEERPID` → `SecCodeCopyGuestWithAttributes` → validate
   against a designated requirement pinned to your Team ID. This is the only mechanism that stops
   an arbitrary local process from driving the robot.

(3) is a decision I want from you (§10). My recommendation is to build it in Phase 1 — it is
perhaps 80 lines, and retrofitting authentication after clients exist is materially harder.

## 6. Lifecycle and crash recovery

**Single instance.** `flock(LOCK_EX|LOCK_NB)` on `…/AIRobot/daemon.lock`. Held → exit 0 quietly;
launchd can legitimately race two starts. With socket activation, launchd guarantees this anyway —
the lock is belt-and-braces for manual runs.

**Stale socket** (manual-bind path only). If the file exists, attempt a connect: success → a live
instance, exit; `ECONNREFUSED` → stale, unlink and bind.

**What survives a crash.** The world model is *ephemeral and cheap* — one
`.applicationsAndWindows` observation rebuilds it in ~200 ms. **Do not persist the state graph.**
A restored stale world model is worse than no model: it looks authoritative and is wrong.
Durable: skills, the action log (SQLite WAL), and a new task journal.

**In-flight tasks.** Journal `task_started` / `task_step` / `task_finished`. On restart, any task
without a terminal row is marked `interrupted`. **Do not auto-resume.** The world has moved on;
replaying a half-finished UI workflow blind is how you get a double submit. Report it and let a
human or the orchestrator decide.

**Crash loop.** `KeepAlive: {SuccessfulExit: false}` plus launchd's 10 s throttle. On top of that,
a counter file: N crashes in M minutes → start in **safe mode** — socket up, event observation and
autonomous tasks off — so the daemon is inspectable instead of thrashing.

**Permission revoked at runtime.** `AXIsProcessTrusted()` can flip to false while running. Check on
the existing 15 s backstop tick; on loss, pause `RobotControl`, stop the AX observer cleanly, and
notify clients. Otherwise every action fails with `apiDisabled` and nothing says why.

**Graceful restart.** SIGTERM → stop accepting work → let the in-flight action finish (bounded
~5 s) → flush SQLite → close socket → exit 0. `ExitTimeOut: 10` gives room before SIGKILL.

**Client disconnect.** Nothing happens to running work, by design. Pending approvals owned by that
client resolve as denied. Its subscriptions are torn down.

**Memory.** Element-tree TTL, as described in §3.

## 7. CLI and GUI as clients

Introduce a shared protocol so callers do not care where the runtime lives:

```swift
public protocol RobotControlling: Sendable {
    func observe(_ scope: ObserveScope) async throws -> ComputerState
    func getState() async -> ComputerState
    func find(_ query: ElementQuery) async throws -> [ElementMatch]
    func perform(_ intent: RobotIntent, taskID: String?) async -> ActionResult
    func waitFor(_ condition: StateCondition, timeout: TimeInterval) async -> ActionResult
    func run(goal: String, allowExternalReasoning: Bool) async -> TaskResult
    // control, skills, logs, events…
}
```

`Robot` (existing, in-process) and `RemoteRobot` (new, socket) both conform. The CLI's command
bodies and the GUI's view model change by roughly one type name each — everything else is
untouched, because the existing API is already intent-shaped.

**CLI.** Try the socket; fall back to embedded with **one visible line** (`no daemon — running
embedded`). Silent fallback is the wrong default: you would eventually debug against an embedded
runtime while believing you were talking to the daemon. `--daemon` fails hard if absent;
`--embedded` forces in-process. New: `airobot daemon install|uninstall|status|restart|logs`.

**GUI.** Connects, registers as approval handler and event subscriber, renders from its projection.
If the daemon is not installed it offers to register it (and explains the Login Items approval).
Keeps the embedded path behind a developer setting.

**Embedded stays supported.** It is how the engine is tested, how a contributor runs without
installing an agent, and the fallback when SMAppService registration is refused.

## 8. How state ownership changes

| | Today | After Phase 1 |
|---|---|---|
| `StateGraph` | one per process, dies with it | **one, in the daemon** |
| World model lifetime | seconds (CLI) | days |
| `AXElement` handles | in whichever process observed | **daemon only, never crosses the boundary** |
| `ElementID` resolution | local | daemon only; clients send queries |
| AX subscriptions | per process, mostly absent | one set, continuous |
| Approval decision | host closure | daemon policy + client request |
| Skills / action log | per process, WAL-shared | daemon-owned single writer |
| Logs | per-process ring | daemon ring + `log.tail` / `event.log` |
| Client's view of state | authoritative | **read-only projection** with a generation cursor |

The client cache is a `ComputerStateProjection`: apply deltas while generations are contiguous,
re-snapshot on `event.gap`. Clients must never assume an `ElementID` they hold is still live —
they pass queries and let the daemon resolve, which the existing API already does.

## 9. Phase 1 implementation plan

### New targets

```
RobotIPC     protocol types, JSON-RPC envelope, NDJSON codec.   deps: RobotKit
RobotClient  RemoteRobot, connection, reconnect, projection.    deps: RobotIPC
airobotd     the runtime executable.                            deps: RobotEngine, RobotIPC
```

`airobot` and `AIRobotApp` gain a dependency on `RobotClient`. **`RobotKit` stays dependency-free**
— `RobotIPC` depends on it, never the reverse. Rule 9 is preserved by the package graph, as before.

### Milestones — reviewable independently

| | Milestone | Effort | Notes |
|---|---|---|---|
| M1 | `RobotIPC`: envelope, codec, method/param/result types, `LoopbackTransport` | 1.5 d | No behaviour change; pure addition |
| M2 | `airobotd`: socket server, single-instance lock, `daemon.*`, `control.*`, `state.*` | 1.5 d | Daemon usable via `nc` |
| M3 | `RobotClient` + `RobotControlling`; CLI switches, embedded fallback | 1.5 d | CLI works both ways |
| M4 | Events: `subscribe`/resume/gap, `event.state`/`task`/`log`; GUI switches | 1 d | GUI live off the daemon |
| M5 | Approval inversion end to end | 1 d | Includes no-approver and timeout paths |
| M6 | SMAppService packaging, `daemon install/status`, crash-loop safe mode, element TTL | 1.5 d | Ships as a login item |

**~8 days.** M1–M3 is the reviewable core (~4.5 d); M4–M6 makes it a product.

### Tests

`LoopbackTransport` lets the whole client↔daemon conversation be tested in-process with no socket
and no permissions, in the same style as the existing 96:

- codec round-trip for every message type; unknown-method and malformed-frame handling
- framing: split reads, multiple messages per read, oversized-line rejection
- handshake version mismatch refused
- subscribe → resume from generation → gap detection and re-snapshot
- approval: approved / denied / timeout / no approver connected / approver disconnects mid-request
- single-instance lock; stale-socket takeover
- graceful shutdown with an action in flight
- element-tree TTL eviction

Target: ~35 new tests, all hermetic.

### Explicitly not in Phase 1

Phase 3 query layer, Phase 4 freshness model, Phase 5 new intents, Phase 6 `AccessProfile`
(the hooks exist; the profile type lands with Phase 6), Phase 7 PTY, and everything after. No
changes to perception, action, adapters, skills or reasoning beyond moving who owns them.

## 10. Decisions I need before coding

1. **Socket activation via launchd, or self-managed bind?** Recommend launchd — it removes the
   stale-socket class entirely. Manual bind stays for dev.
2. **Peer code-signature pinning in Phase 1?** Recommend yes. ~80 lines now; much harder later.
3. **CLI fallback when no daemon:** warned-embedded (recommended), silent-embedded, or hard fail?
4. **Approval with no client connected:** deny under `guarded` — confirm that is what you want for
   an unattended daemon.
5. **Element-tree TTL default:** 5 minutes?
6. **Should `RobotIPC` be the same method set the future browser / VS Code bridges speak** (over
   WebSocket rather than a Unix socket)? Recommend yes — one protocol, two transports.

Answer these and I will start with M1.

---

### Appendix — verified against this machine, not assumed

- `SMAppService.agent(plistName:)`, macOS 13+; plist must be in `Contents/Library/LaunchAgents`;
  `BundleProgram` supports bundle-relative executables.
- `launch_activate_socket` present in `launch.h`.
- `sun_path` is 104 bytes; the proposed socket path is 58.
- `StateGraph.currentGeneration()` / `events(since:)` / `subscribe()` already exist.
- `AccessibilityPerceptionProvider` holds `AXElement` handles in three dictionaries — the
  constraint in §3.
- Repository unchanged since v0.1; 96 tests passing.
