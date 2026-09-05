# AIRobot — Architecture

Version 0.1. This document answers the ten questions the specification asks for in a first
response, and records the decisions the code embodies.

---

## 1. The repository, before

`/Users/fs/Documents/AIRobot` contained one file: `Req1-aug-27.md`. No git history, no build
system, no source. Nothing constrained the design, and nothing needed preserving.

Environment: macOS 26.4.1 (arm64), Swift 6.3.1, Xcode 26.4.1.

## 2. Is the structure suitable?

It was empty, so no. The decision that mattered was **SwiftPM package rather than an Xcode
project**, for three reasons:

- **Module boundaries become mechanical.** A SwiftPM target cannot import what its manifest does
  not declare. The specification's requirement that "the robot core must not depend on any
  provider" is therefore checked by the compiler, not by discipline. `RobotKit` declares no
  dependencies at all; it is *impossible* for a domain type to grow a reference to Anthropic's
  API without a visible edit to `Package.swift`.
- **`swift test` is a real loop.** 96 tests run in under a tenth of a second with no permissions,
  no running applications and no UI.
- **One tree, two processes.** The GUI app and the headless CLI link the same library.

The cost is that a `.app` bundle has to be assembled by hand — `Scripts/build-app.sh` does it —
because TCC grants permissions to signed bundles, not to loose executables.

## 3. Module structure

```
RobotKit          domain core. Imports Foundation and nothing else.
  ├── Model       ComputerState, ApplicationNode, WindowNode, UIElementNode, geometry, provenance
  ├── State       StateGraph (actor), StateUpdate, StateChange, StateCondition
  ├── Find        ElementQuery, SemanticElementFinder, StringMatching
  ├── Action      RobotIntent, ActionEngine, ActionExecutor, ActionResult, RiskLevel, RobotError
  ├── Safety      RobotControl (pause/stop), ApprovalPolicy
  ├── Perception  PerceptionProvider protocol
  ├── Adapter     ApplicationAdapter protocol, AdapterRegistry
  ├── Reasoning   ReasoningProvider protocol, ReasoningGateway (validation)
  └── Logging     structured logging, sinks

RobotMacOS        the only module that touches macOS system APIs
  ├── Permissions PermissionManager (TCC)
  ├── Accessibility  AXBridge, AXElement, AXRoleMapping, AccessibilityPerceptionProvider,
  │                  AXEventObserver
  ├── System      WorkspaceReader, WorkspacePerceptionProvider, ApplicationLauncher
  ├── Input       InputSynthesizer (CGEvent), KeyCodeMap
  ├── Process     ProcessRunner
  └── Executors   lifecycle, accessibility action, synchronization, input fallback, shell

RobotAdapters     application knowledge: Terminal (process), Editor (VS Code family),
                  Xcode (xcodebuild), GenericProject, ProjectDetector, AdapterActionExecutor

RobotSkills       Skill, SkillStep, SkillStore (SQLite), SkillRunner, SkillRecorder

RobotReasoning    AnthropicReasoningProvider. Nothing but RobotEngine may import this.

RobotEngine       composition root: RobotRuntime, PerceptionCoordinator, IntentParser,
                  TaskOrchestrator, Robot

airobot           headless CLI
AIRobotApp        SwiftUI debug and control surface
```

The dependency arrows only ever point *toward* `RobotKit`. It imports nothing, which is what
makes the rest of the design hold.

## 4. One app, a helper service, or several processes?

**One process now; a second one already exists for a different reason.**

The engine runs in-process because accessibility calls *are* in-process C calls: a helper would
add IPC latency and no capability. The two real arguments for splitting — a hung target
application, and blocking the UI — are addressed directly instead, by
`AXUIElementSetMessagingTimeout` and by keeping every tree walk on an actor rather than the main
thread.

The `airobot` CLI is a genuinely separate process that links the same library. That is not a
compromise; it is how the engine is tested and scripted without a GUI, and it proves the engine
carries no UI dependency.

**Splitting later is re-wiring, not a rewrite**, because `RobotEngine` is a library with no
AppKit surface. If crash isolation becomes worth its cost, `Robot` moves behind an XPC service
and the app talks to a proxy.

## 5. IPC

Nothing today, deliberately. When it is needed:

- **Engine ↔ future helper process: XPC.** Native, typed, launchd-managed, and the right
  mechanism for two processes of the same application.
- **Engine ↔ browser and VS Code extensions: a localhost WebSocket carrying JSON-RPC.**
  Not XPC — browser extensions and the VS Code extension host cannot speak it. The bridge binds
  to `127.0.0.1`, and every message carries a token generated at launch, because anything
  listening on a port on a developer's machine is reachable by every other process on it.

`ApplicationAdapter` is already shaped for this: `isAvailable()` exists precisely so an adapter
whose bridge is not connected can decline instead of failing.

## 6. Core data models

The full normalized state graph lives in `Sources/RobotKit/Model/`. The parts that carry the
design:

- **`ComputerState`** — an immutable value: applications, windows, elements, plus frontmost
  application, focused window and focused element. `StateGraph` owns the mutable copy and hands
  out snapshots, so no consumer can observe a half-applied update.
- **`UIElementNode`** — the specification's field list, plus `path` (a structural route from the
  window root) and `provenance`.
- **`Provenance`** — source, confidence, timestamp on *every* node. This is what lets the system
  say "I know about this button from the accessibility tree, so I can press it" versus "I only
  know this text from OCR, so the best I can do is click coordinates" — and report the
  difference honestly.
- **`ElementRole`** — a normalized vocabulary, not `AXRole`. A button from the accessibility
  tree, a `<button>` from a DOM bridge and a control from a simulator adapter all arrive as
  `.button`.
- **`ElementID`** — minted by the robot, because macOS has no durable element handle. Prefers
  `AXIdentifier` when the developer set one (genuinely stable), otherwise a structural path hash.
  `stableID` records which case applied, so a caller can tell a durable identity from a
  snapshot-scoped one.
- **`StateChange`** — semantic differences, so a change learned from an `AXObserver` notification
  and the same change learned from diffing two snapshots are indistinguishable downstream.

## 7. The first APIs

`Robot` is the entire public surface — seven primitives plus control and tasks:

```swift
observe(_ scope: ObserveScope) async throws -> ComputerState
getState() async -> ComputerState
find(_ query: ElementQuery) async throws -> [ElementMatch]
perform(_ intent: RobotIntent) async -> ActionResult
waitFor(_ condition: StateCondition, timeout: TimeInterval) async -> ActionResult
launch(_ application: ApplicationSelector) async -> ActionResult
focus(_ application: ApplicationSelector) async -> ActionResult

run(goal: String) async -> TaskResult
pause() / resume() / emergencyStop() / resetControl()
```

Kept small on purpose. Every public method is a contract that persisted skills and
externally-proposed plans depend on; a large surface makes the layer beneath it unchangeable.

## 8. macOS permissions

| Permission | Needed for | When requested | Info.plist key |
|---|---|---|---|
| **Accessibility** | reading any UI tree, every AX action, all synthesized input | at first launch | none — System Settings only |
| **Screen Recording** | screenshots, therefore OCR and visual fallback | only when a pixel path is first used | none |
| **Automation (Apple Events)** | driving another app via AppleScript (browser/Terminal adapters) | on first use of such an adapter | `NSAppleEventsUsageDescription` |
| **Input Monitoring** | not required — posting events needs Accessibility, not this | never | — |
| **Files & Folders** | reading and writing user documents | on access, by the system | — |

Two facts about TCC that shape the design and are documented in `PermissionManager`:

1. **Permission attaches to a code identity, not a path.** An ad-hoc signature changes hash on
   every rebuild, so the grant appears to evaporate. Sign with a stable certificate to avoid it.
2. **An unbundled CLI is attributed to whatever launched it.** Running `airobot` from a terminal
   means the *terminal* needs the grant. `Scripts/build-app.sh` ships the CLI inside the bundle
   so it runs under the app's identity instead.

Screen Recording is deliberately *not* requested at startup. It is the most invasive permission
and, by design, this robot should rarely need it.

## 9. Phase 1 checklist

| # | Item | State |
|---|---|---|
| 1 | SwiftPM package, module boundaries, Swift 6 language mode | done |
| 2 | Core domain models and the normalized state graph | done |
| 3 | `StateGraph` actor with incremental updates and semantic diffs | done |
| 4 | Permission management and diagnostics | done |
| 5 | Accessibility tree reading, normalized into the graph | done |
| 6 | Application and window discovery | done |
| 7 | Structured logging (console, JSONL, ring buffer) | done |
| 8 | Event-driven perception (`NSWorkspace` + `AXObserver`) | done |
| 9 | Action engine with tiered executor resolution and fallback traces | done |
| 10 | Semantic element finder, no model required | done |
| 11 | Safety: risk levels, approval policies, pause/stop | done |
| 12 | Terminal (process) adapter | done |
| 13 | Editor and Xcode adapters, project detection | done |
| 14 | Skill storage, matching, execution, revisioning (SQLite) | done |
| 15 | Task orchestrator with local-first escalation | done |
| 16 | Reasoning gateway with outbound compaction and inbound validation | done |
| 17 | CLI and SwiftUI debug surface | done |
| 18 | Tests: normalization, matching, action resolution, skills | done — 96 |

## 10. What I changed from the specification

Five things, each with the reason.

**a. The "Terminal Adapter" is a process runner, not Terminal.app control.** Every capability the
spec lists for it — execute, capture stdout, capture stderr, exit code, detect completion — is a
property of a child process. Driving Terminal.app through AppleScript would be worse at all five:
output must be scraped from a scrollback buffer, exit codes are not exposed at all, completion
has to be inferred from the prompt reappearing, and it needs an Automation grant that direct
execution does not. Controlling the *visible* Terminal is a genuinely different capability — for
when the user should see the command — and belongs in its own adapter.

**b. The MVP proof targets an editor family, not VS Code specifically.** VS Code was not installed
in `/Applications` on this machine; Cursor and Antigravity were, and VS Code turned out to be
running from `~/Downloads` under App Translocation. `EditorAdapter` resolves the bundle through
Launch Services and handles the whole VS Code family, so the proof runs against whichever editor
is actually present.

**c. `find()` reports ambiguity instead of resolving it.** When two candidates score within 0.04
of each other, the finder raises `ambiguousMatch` rather than picking one. For software that can
press buttons on a real machine, a reported failure is a far better outcome than a coin flip
between two "Delete" buttons.

**d. The default approval threshold is LOW, not "log and proceed".** Out of the box the robot
reads the screen and focuses windows unattended, and asks before it types, presses or runs
anything. Critical actions are never auto-approved regardless of configuration.

**e. Externally-proposed actions are validated against the live state, not just parsed.** The spec
says to validate recommended actions; concretely, a proposal naming an element that does not
exist in the current state is discarded, shell commands from a model are refused unless
explicitly enabled, and the risk ceiling for proposals is separate from (and below) the
approval threshold.

---

## How the pieces fit

### Observation is scoped and event-driven

`ObserveScope` has four levels, and the expensive one is never automatic:

| Scope | Cost | When |
|---|---|---|
| `.applicationsAndWindows` | a few AX calls per app | heartbeat, and the 15s backstop |
| `.frontmostWindow` | one tree walk | before acting, when a lookup misses |
| `.application(selector)` | a walk per window | explicit inspection |
| `.window(id)` | one tree walk | targeted |

`PerceptionCoordinator` subscribes to `NSWorkspace` notifications and to `AXObserver`, and maps
each notification to the narrowest re-read that answers it: a value change re-reads one element,
a window notification re-reads one application's window list. The slow sweep is a backstop for
applications that emit nothing — not the primary mechanism.

`AXEventObserver` owns its own thread and run loop, because `AXObserver` delivers through a
`CFRunLoopSource` and attaching to the main run loop would work in the app and silently do
nothing in the CLI.

### Action resolution

`ActionEngine.perform` collects bids from every executor, **sorts by tier first and confidence
only within a tier**, and walks down. That ordering is the specification's execution priority
made structural: a raw-input executor that is certain it can click still loses to an accessibility
executor that is merely plausible.

Every attempt — including the ones that failed — is recorded in `ActionResult.attempts`, so
"why did fallback occur" is answerable from the result alone:

```
✓ open project /path/to/HelloRobot
  via app-adapter application-adapter — [editor] code opened folder /path/to/HelloRobot
  tried native-api application-lifecycle: application not found: name:code
```

An error's `warrantsFallback` decides whether a lower tier gets a turn. Ambiguity, denied
approval and permission failures stop immediately; a stale handle or an unactionable element
falls through.

### The escalation ladder

`TaskOrchestrator.run(goal:)` tries, in order:

1. **a stored skill** — proven, deterministic, free;
2. **a direct parse** — `IntentParser`, pattern-based, no model;
3. **local exploration** — resolve the goal against what is on screen, and act only if one
   candidate clearly stands out;
4. **an external model** — through `ReasoningGateway`, with everything it returns validated.

Each step runs only because the one before it could not answer. That is what makes the external
model an escalation mechanism rather than the operating system.

### The reasoning boundary

Outbound: a bounded text summary of state, what was tried, the errors, and a fixed action
vocabulary. Never a screenshot, never the full tree, never unbounded history.

Inbound: a `ProposedAction` is a bag of strings until `ReasoningGateway.validate` has checked it
against the allowed vocabulary, resolved its target in the *current* state, and confirmed its
risk is within policy. Anything that fails is dropped with a recorded reason. A model that
invents a "Confirm Purchase" button cannot cause one to be pressed.

---

## Status, at the end of the phase plan

Thirteen modules, 172 source files, about 36,800 lines. 613 unit tests and 19 acceptance scripts,
all green through `Scripts/check.sh` in a little over five minutes.

```
                 ┌───────────┐
                 │ RobotKit  │  domain model, intents, engine, safety, verification,
                 └─────┬─────┘  secrets, conditions — imports nothing
        ┌──────────┬───┴───┬───────────┬─────────────┐
        ▼          ▼       ▼           ▼             ▼
  RobotMacOS   RobotIPC RobotSkills RobotReasoning RobotRealtime
   AX, input,   JSON-RPC  SQLite      providers      capture, diff,
   capture,     wire      lifecycle   + gateway      tracking, control
   processes                                          (no reasoning: structural)
        │          │        │            │             │
        └────┬─────┴────────┴──────┬─────┴─────────────┘
             ▼                     ▼
      RobotAdapters ─────────▶ RobotEngine ──▶ RobotDaemon ──▶ airobotd
      browser, editors,        composition       socket,
      Xcode, simulator,        root, tasks,      approval
      terminal, projects       orchestration     routing
                                    │                  │
                                    ▼                  ▼
                               AIRobotApp         RobotClient ──▶ airobot
                               SwiftUI            local + remote,   CLI
                                                  interchangeable
```

`RobotRealtime` deliberately does not depend on `RobotReasoning`. It is not a rule anybody has to
remember: there is no path from a captured frame to a network call, because the module that holds
the frames cannot see the module that makes the calls.

---

## Known limitations

Stated plainly rather than papered over.

- **Element path replay is not infallible.** It re-resolves a stale handle by walking sibling
  indices and verifying roles. A list that reorders between observations will defeat it, and the
  robot will report the element as not found — which is the safe failure.
- **`AXManualAccessibility` is a one-shot probe.** Electron applications ship with accessibility
  off. The robot asks once per application, when a window's tree comes back suspiciously empty.
  An app that ignores the request looks empty and is reported that way.
- **Browser page access cannot be granted by the robot.** Chrome requires genuine human
  interaction for *Allow JavaScript from Apple Events* — `defaults write` does not take, the
  robot's own menu traversal reports success without the setting changing, and Apple's own System
  Events click fails the same way. The robot reports the level it has and says what would change
  it.
- **A background process cannot bring a window to the front by itself.** `NSRunningApplication`
  `activate()` does nothing from `airobotd`; the switch goes through LaunchServices and costs
  about 1.6 seconds. That is the platform's price, and it is budgeted as such.
- **Screen capture can stop answering.** With many capture clients alive, ScreenCaptureKit accepts
  requests and never calls back. Every capture call is bounded and fails honestly; the underlying
  condition is not something the robot can fix.
- **A still screen produces no frames.** Correct, and worth knowing before blaming the robot for
  seeing nothing.
- **The action log grows without bound.** SQLite, no retention policy yet.
- **The app bundle's permissions are its own.** An ad-hoc–signed build is a different TCC identity
  from the CLI, so `AIRobot.app` shows its permission gate until Accessibility is granted to it.
