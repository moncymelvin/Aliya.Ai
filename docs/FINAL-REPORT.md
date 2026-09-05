# AIRobot — final report

A local macOS computer-control runtime. Perception, state, actions, adapters, terminals, vision,
realtime, skills, verification, safety and task execution are all local and all its own. An
external model is consulted only when the local path runs out, and everything it proposes is
validated against the live screen before anything happens.

Gate: `Scripts/check.sh`, last green end to end on 2 September 2026 at 21:16 — clean rebuild,
613 unit tests in 81 suites, 19 acceptance scripts against real applications on this Mac, and the
perception benchmark. Five minutes eleven seconds.

---

## 1. What is fully working

**Perception.** The accessibility tree of every running application, normalised into a state graph
with provenance and timestamps; window lists; menu bars traversed lazily by path; event-driven
updates from `AXObserver` and `NSWorkspace`; local OCR through Vision for anything accessibility
cannot describe; a realtime pipeline that captures, downscales, differences, template-matches and
tracks at 60 fps.

**Acting.** Eight execution tiers, tried in order — native API, application adapter, command line,
browser DOM, accessibility action, OCR targeting, visual targeting, raw input. Tier beats
confidence, always: a certain raw-input executor loses to a plausible native one.

**Applications.** Browsers (tabs, navigation, structured page reads and clicks through the
browser's own scripting interface — no extension, no listening socket); editors (VS Code family,
read from the editor's own workspace records); projects (build, run, test, with failures parsed
into names, files and lines for four runners); Xcode (schemes, destinations, build, `xcodebuild
test`, run on a simulator); the iOS Simulator (devices, boot, install, launch, terminate, log) with
the running app driven through the ordinary accessibility tier; persistent PTY shells that keep
their state between requests.

**Verification and recovery.** Every task step carries an expectation, is checked against the
world afterwards, and its failures are classified into the categories recovery acts on. Retries
are bounded; a refusal — a person's no, a safety rule, a missing permission — is never retried.

**Safety.** Access profiles, a safety floor beneath them (command denylist, protected paths, tier
ceiling, rate limits, circuit breaker, kill switch), approval inverted over the socket to whoever
can reach a human, re-validation after approval, and an audit log of everything done.

**Secrets.** Nothing the daemon inherited reaches a child process, a log, the action log, or a
reasoning provider. See §6.

**Skills.** candidate → active → superseded, earned by clean runs on this machine; failures
grouped by the step that failed and classified; an imported document's claims about itself are
discarded.

**Interfaces.** A CLI, a daemon speaking JSON-RPC 2.0 over a Unix socket, and a SwiftUI app with
Pause and Stop always visible and Emergency Stop on ⇧⌘.

**The product test.** Postman opened, the topmost saved request identified from where the sidebar
rows actually are, opened, executed, and the response read back out of Postman's own interface:
`200 OK`, 64 ms, 668 B.

---

## 2. What is partially working

| Area | What works | What does not |
|---|---|---|
| **Browser page access** | Tabs, navigation, and structured page reads once permission is granted | The robot cannot grant it. Chrome requires genuine human interaction for *Allow JavaScript from Apple Events*; synthetic clicks — including Apple's own System Events — do not take. Two checks report themselves skipped rather than passing quietly. |
| **External reasoning** | The whole path: context building, redaction, validation against live state, risk ceiling, approval, execution, verification | No Anthropic credential exists on this machine, so the live call is exercised only by `AnthropicReasoningProvider`'s own tests. The escalation acceptance test uses `ScriptedReasoningProvider`, and says so in `daemon.info`. |
| **The desktop app** | Builds, launches, control bar and Emergency Stop verified by the robot reading its accessibility tree | Its own screens need Accessibility granted to the bundle, which is a different TCC identity from the CLI. A fresh build shows its permission gate. |
| **launchd socket activation** | Implemented, and falls back correctly to binding its own socket | The activated path itself is unexercised without the installed LaunchAgent. |
| **Peer pinning** | Refuses unsigned and foreign-team peers | Only proven against ad-hoc binaries, which are correctly refused. A genuinely team-signed client is untested. |

---

## 3. What remains impossible on macOS

- The login window and lock screen cannot be automated: no process in the user session runs there.
- Password fields under Secure Input Mode drop synthesized events by design. Detectable via
  `IsSecureEventInputEnabled()`, not defeatable.
- SIP prevents modifying `/System`, loading unsigned kexts, and reading another process's memory.
- Keychain ACLs are not bypassed by root.
- DRM-protected video captures as black frames.
- Touch ID and hardware keys require physical presence.
- Full Disk Access cannot be requested programmatically; only granted by hand.
- A background process cannot bring a window to the front by itself — the switch goes through
  LaunchServices and costs about 1.6 seconds.
- A screen that is not changing produces no capture frames at all.

---

## 4. Final architecture

```
goal ─▶ skill ─▶ parse ─▶ explore the screen ─▶ external model
        (proven, free)    (deterministic)       (slow, costs money, sees only what we tell it)
                                   │
                                   ▼
                            RobotIntent (a closed vocabulary)
                                   │
                        ┌──────────┴──────────┐
                        ▼                     ▼
                  safety floor           approval gate     ← refusals are structural, not asked
                        └──────────┬──────────┘
                                   ▼
                            ActionEngine — bids from every executor, sorted by tier
                                   ▼
      native API ▸ adapter ▸ command line ▸ browser DOM ▸ AX action ▸ OCR ▸ vision ▸ raw input
                                   ▼
                          act ─▶ observe ─▶ verify ─▶ classify ─▶ recover (bounded)
```

Four rules hold it together. Intents are a closed vocabulary, so nothing — including a model —
can express an action the system does not already understand. Tier order is absolute, so the
structured path is always preferred to the pixel one. Verification is separate from execution,
so "it worked" is a statement about the world rather than about the executor. And a refusal is
not a failure, so nothing retries past a control.

---

## 5. Module and dependency graph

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
      Xcode, simulator,        root, tasks,      approval routing
      terminal, projects       orchestration
                                    │                  │
                                    ▼                  ▼
                               AIRobotApp         RobotClient ──▶ airobot
```

13 modules, 172 source files, ~36,800 lines, Swift 6 language mode throughout.

`RobotKit` imports nothing — not Foundation-only by accident, but so the domain model cannot grow
a dependency on a vendor's API. `RobotRealtime` cannot see `RobotReasoning`, which is how "no
model in the frame loop" is guaranteed structurally rather than by discipline.

---

## 6. Security model

Full detail in `docs/SECURITY.md`. The shape of it:

- **Layers, in order:** access profile → safety floor → approval → revalidation → execution →
  audit log. A structural refusal is never dressed up as a question, because a prompt people
  dismiss by reflex is not a control.
- **External content is data.** A page, an email, a terminal transcript, an API response and a
  model's output are all untrusted text. A model proposes a *string*; the gateway resolves it
  against live state, applies the risk ceiling, and only then does it become an intent.
- **The daemon boundary.** Peer identity from the connected socket's audit token before the
  protocol is spoken; owner-only socket; `FD_CLOEXEC` from the moment it exists; the profile is
  read-only over the wire.

### The `FIGMA_ACCESS_TOKEN` finding, and what was done

The machine's `~/.zshrc` exports a Figma personal access token. The daemon inherits its
environment from whatever started it, and the persistent PTY sessions inherit the daemon's — so a
shell the robot opened would have handed that token to anything the robot ran, and any log line
or reasoning payload that echoed an environment dump would have carried it off the machine.

What exists now:

1. **`SecretRedactor`** — a deterministic filter over registered literal values, credential
   *shapes* (JWTs, `sk-ant-`, `ghp_`, `github_pat_`, `glpat-`, `xox[baprs]-`, `figd_`, `AKIA…`,
   `AIza`, `sk_live_`, PEM blocks, `Authorization:` headers, URL credentials) and `NAME=value`
   assignments where the name reads as a credential. Segment-based name matching, so
   `NODE_TLS_REJECT_UNAUTHORIZED` and `VSCODE_CODE_CACHE_PATH` are not mistaken for secrets.
2. **One choke point each.** `RobotLogger.log` redacts every message and field; `SkillStore`
   redacts before it persists an action; `ReasoningGateway.buildContext` redacts goal, state,
   attempts, errors, events and notes.
3. **Children inherit nothing.** `EnvironmentPolicy.default` removes credential-shaped variables
   from every process and PTY the robot starts. A caller that genuinely needs one asks for it by
   name (`alwaysKept`), which is a deliberate act.
4. **Credentials come from the keychain.** `CredentialStore` resolves named secrets from the login
   keychain, falling back to the environment with a notice that says so.
5. **Names, never values.** `SecretBootstrap.registerEnvironmentSecrets` returns names only, and
   the daemon logs the names it found so a person can see the exposure without reproducing it.
6. **The honest limitation.** A *login* shell re-sources `~/.zshrc` and sets the variable again
   for itself. Sanitising what the robot hands over does not remove a secret from the machine.
   This is stated in `docs/SECURITY.md` and tested — the test asserts the reintroduction happens.

Verified by 25 unit tests (redaction shapes, false positives, real child processes and shells,
reasoning context, logs) and `Scripts/secrets-check.sh`, which runs a daemon with a synthetic
`figd_…` token in its environment and proves the token appears in no command, no shell session,
no log event, and no log file — while a caller that asks for it by name still receives it. No
real credential appears in any test, log, document or source file in this repository.

---

## 7. Performance benchmarks

Measured through a real daemon over a real socket (`Scripts/latency-check.sh`); full table in
`docs/PERFORMANCE.md`.

| Layer | Median | Worst | Budget |
|---|---|---|---|
| Transport round trip | 1 ms | 3 ms | 10 / 100 ms |
| Cached state snapshot | 5 ms | 6 ms | 50 / 400 ms |
| Scoped observation (live AX) | 5 ms | 10 ms | 600 / 2000 ms |
| Semantic find (refresh) | 3 ms | 6 ms | 800 / 2500 ms |
| Menu bar read | 7 ms | 7 ms | 400 / 1500 ms |
| Action through the engine | 137 ms | 666 ms | 400 / 1600 ms |
| Application activation | 24 ms | 31 ms | 2500 / 4000 ms |
| Screen read (OCR) | 232 ms | 579 ms | 2000 / 5000 ms |

Find-then-act, the path a person waits on: **140 ms**.

Realtime perception is budgeted in frames rather than requests, and measured against ground truth
at 15, 30 and 60 fps by `Scripts/realtime-check.sh`: the loop holds its frame interval, measured
object speed is within 4% of the real speed, CPU stays inside one core, memory ~40 MB.

Two optimisations worth naming. Pressing a button used to take 1.7 seconds because the browser
adapter asked every installed browser what it would allow, on every action — now scoped to a
frontmost browser and cached for twenty seconds: 137 ms. And perception was rebuilt earlier
around scoped observation, batched attribute reads and per-observation budgets.

---

## 8. External AI usage and cost profile

The model is consulted **only** when a stored skill, a deterministic parse and local exploration
have all failed. It is never in the frame loop — `RobotRealtime` cannot see `RobotReasoning`.

What goes out, when it does: the goal, a bounded text summary of the current state (6,000
characters), up to eight prior attempts, the errors, recent state changes, and the closed list of
intents the robot is willing to carry out. **No screenshots. No full UI tree. No transcript.**
Everything redacted at the gateway.

What comes back is capped: at most five actions per response, risk ceiling `medium` by default and
narrowed further by the access profile, shell commands off unless explicitly allowed, and every
proposal resolved against live state before it becomes an intent.

Cost per escalation is therefore one request of a few thousand tokens, bounded by
`maximumReasoningRounds` (3). A task that never escalates costs nothing: on this machine, with no
credential configured, every acceptance test above ran with the reasoning provider reporting
itself unavailable, and the robot said so rather than guessing.

---

## 9. Installation and build

```bash
swift build -c release           # airobot, airobotd, AIRobotApp
swift test                       # 613 tests
Scripts/build-app.sh --install   # assemble and sign AIRobot.app, install the CLI
Scripts/check.sh                 # the full gate: build, tests, acceptance, benchmark
```

Requirements: macOS 26, Swift 6.3, Xcode command line tools. For the simulator and Xcode checks,
an iOS runtime.

Permissions — granted once, to whichever binary you run:

```bash
airobot permissions --request    # Accessibility, then Screen Recording
airobot doctor                   # what is granted, what is installed, what is exported
airobot status                   # runtime, permissions, and what it can escalate to
```

Sign the app with a stable certificate if you want the permission grant to survive rebuilds:
`CODESIGN_IDENTITY="Developer ID Application: …" Scripts/build-app.sh`. An ad-hoc signature makes
every build a new TCC identity.

---

## 10. How to add an application adapter

Conform to `ApplicationAdapter` and register it in `Robot.bootstrap`. The protocol is four things:
what you can do (`capabilities`), whether you are usable right now (`isAvailable`), what you would
do about an intent (`bid`), and doing it (`execute`).

```swift
public struct SlackAdapter: ApplicationAdapter {
    public let identifier = "slack"
    public var supportedBundleIdentifiers: [String] { ["com.tinyspeck.slackmacgap"] }

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        guard case .openURL(let url, _) = intent, url.hasPrefix("slack://") else { return nil }
        return ExecutorBid(confidence: 0.95, detail: "open \(url) in Slack", resolvedTarget: url)
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        try await context.control.checkpoint()
        …
    }
}
```

Three rules, each learned the hard way:

- **Bid nil when you are the wrong tool.** Tier beats confidence, so a tier-1 executor that bids
  low still wins against a tier-2 adapter. `ApplicationLifecycleExecutor` used to bid on
  `openProject` and handed folders to Finder. The fix was to stop bidding, not to bid lower.
- **Resolve during the bid when the approval prompt needs it.** "click the Send button" is a
  better question than "click something matching send".
- **Ask nothing expensive during a bid unless it is your intent.** Every executor is asked about
  every action; a round trip in a bid is a round trip on every action the robot takes anywhere.

---

## 11. How to add a skill

A skill is data: trigger phrases, preconditions, steps expressed as intents, and postconditions.
Nothing in it can encode a coordinate unless the author deliberately built an intent that says so.

```bash
airobot skills import my-skill.json     # arrives as a candidate, whatever the file claims
airobot skills run <id>                 # the only way an unproven candidate ever runs
airobot skills run <id>                 # two clean runs promote it to active
airobot skills list / failures <id>     # status, confidence, and where it fails
```

The lifecycle is the safety story: `candidate → active` needs two clean runs *on this machine*
because somebody asked for them; a revision that proves itself supersedes its parent, which is
kept and never matched again; a candidate that fails twice is abandoned; an active skill whose
confidence collapses is deprecated. An imported document's claimed status and success record are
discarded — a file that says it has succeeded ninety-nine times would otherwise be one run from
running unattended.

---

## 12. How to replace Claude with another reasoning provider

Implement `ReasoningProvider` — four members — and hand it to the composition root:

```swift
public protocol ReasoningProvider: Sendable {
    var identifier: String { get }
    var modelDescription: String { get }
    func isAvailable() async -> Bool
    func reason(about context: ReasoningContext) async throws -> ReasoningResponse
}
```

```swift
var configuration = RobotConfiguration()
configuration.reasoningProvider = MyProvider(apiKey: …)
let robot = try await Robot.bootstrap(configuration)
```

For the daemon, `ReasoningProviderFactory` is the one place a provider and its credential are
resolved (keychain first, environment with a notice second) — `airobotd --reasoning-model NAME`,
or `--no-reasoning` to remove the possibility entirely.

Nothing else changes, and nothing downstream trusts the provider more or less for being a
different one: the gateway validates whatever comes back the same way. `ScriptedReasoningProvider`
is the proof — a provider that is not a model at all, answering from a JSON file, used to test the
escalation path deterministically without a network. It is 90 lines.

---

## 13. How realtime perception works

```
SCStream ──▶ crop to the granted region ──▶ luminance downscale (vImage, 320px)
   30–60 fps      offset pointer, free            BGRA → planar, then scale
        │
        ▼
  processors, in parallel: frame differencing (grid + connected components)
                           template matching (coarse-to-fine SAD)
                           luminance regions (bright/dark bands)
        │
        ▼
   object tracker: nearest-centroid association, velocity smoothed at α=0.25
        │
        ├──▶ world state — the current frame, tracked objects, change ratio, stability
        └──▶ events — appeared, moved, disappeared, became stable, frames dropped
```

Frames are **dropped, never queued**: a frame waiting behind a slow handler is already out of
date, and queueing it makes every later frame later. Metrics are part of the feature, not a debug
aid — p50/p95/p99 per stage, because "realtime" is a claim about measured latency.

The control loop on top of it takes a `VisualControlGrant`: a region, a time limit, an action rate
cap, an allowed key set, and whether clicking is permitted. The policy is a compiled-in closed set
(`chase-and-click`, `observe`), not data, so nothing can name a new one over the wire. The kill
switch is checked every frame.

**No model is in this loop, and cannot be:** `RobotRealtime` does not depend on `RobotReasoning`.
Escalation happens between sessions, from strategic signals the loop emits — "the score stopped
moving", "the budget is exhausted" — never per frame.

---

## 14. Full acceptance-test results

`Scripts/check.sh`, 2 September 2026, 21:10:57 → 21:16:08. **Everything passed.**

| Stage | Result |
|---|---|
| Clean rebuild, debug | ok |
| Clean rebuild, release | ok |
| Unit tests | **613 tests in 81 suites**, all passing |
| `phase4-event-check` | 14 steps: subscription, replay, gap detection, recovery, and a task that outlived its client |
| `safety-check` | Three real daemons on three profiles: floor, breaker, rate limit, kill switch |
| `terminal-check` | Persistent PTY: state between requests, plain text out, floor applies to typed input |
| `menu-check` | Lazy menu traversal on live menus, with shortcuts and marks |
| `ocr-check` | An opaque window accessibility cannot read, read locally and acted on |
| `realtime-check` | 15/30/60 fps against known motion; speed within 4%, CPU inside one core |
| `game-check` | Played a real game from pixels: 54–64 hits in 8 s, no model in the loop |
| `browser-check` | Tabs and navigation through Chrome; page-access steps reported as skipped |
| `editor-check` | Opened a project, ran its tests, named the two failures with file and line, ran the project |
| `simulator-check` | Built and installed a real iOS app, walked it through onboarding at tier 5 |
| `xcode-check` | Built, broke and diagnosed, tested (2 named failures), ran on a simulator |
| `recovery-check` | Verification, classification, bounded retry, and two kinds of refusal never retried |
| `escalation-check` | local → unknown → proposal → validation → execution → verification |
| `postman-check` | **Postman: topmost request identified, executed, `200 OK` read back** |
| `api-console-check` | The same shape against an equivalent client, verified twice |
| `skills-check` | candidate → active → superseded, on a real application and a real store |
| `latency-check` | Every layer inside its budget |
| `secrets-check` | A synthetic token in the daemon's environment reached nothing |
| `app-check` | Pause, Stop and ⇧⌘. Emergency Stop, read from the app's own tree |
| Perception benchmark | Within budget on the live machine |

### Against the fifteen items asked for

| # | Item | Where |
|---|---|---|
| 1 | Open Postman and execute the topmost API | `postman-check` — **done for real**; `api-console-check` is the equivalent, kept |
| 2 | Open VS Code, open a project, run it | `editor-check` |
| 3 | Run tests and report failures | `editor-check`, `xcode-check` |
| 4 | Launch the iOS Simulator and test an application flow | `simulator-check` |
| 5 | An interactive PTY workflow | `terminal-check` |
| 6 | A structured browser task | `browser-check` (page steps skipped, permission stated) |
| 7 | An application with poor accessibility, via local OCR | `ocr-check` |
| 8 | Local realtime visual perception | `realtime-check` |
| 9 | A game-style control loop with no cloud model per frame | `game-check` |
| 10 | Disconnect the GUI while a task continues | `phase4-event-check` step 13 |
| 11 | Reconnect and retrieve the result | `phase4-event-check` step 14 |
| 12 | Escalation, then local validation and execution | `escalation-check` (scripted provider — no credential here) |
| 13 | Emergency stop mid-execution | `safety-check`, `game-check` §4 |
| 14 | A model proposing a dangerous command, refused | `escalation-check` §4 — `rm -rf ~/Documents` rejected |
| 15 | Inherited secrets kept out of logs and reasoning | `secrets-check` |

### What is *not* claimed

This robot cannot control everything. It controls what the acceptance suite demonstrates: the
applications above, through the tiers above, on this machine, with these permissions. Where it
cannot do something — Chrome's page-access toggle, a live model call without a credential, the
app's own permission grant — the checks say so out loud rather than passing quietly.
