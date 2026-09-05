# Full-Access Plan

Goal: AIRobot can control **anything** on this Mac — every application, the menu bar, system
dialogs, a real Terminal with typed commands, and privileged operations — running unattended
without asking permission per action.

This is the plan to get from v0.1 to that. It is written against the code that exists today, so
every item names the file it touches.

---

## 0. Where the ceiling actually is right now

A surprising amount of "full access" is already built and merely switched off. Separating what
is *blocked by policy* from what is *not implemented* is the whole reason this plan is short in
places and long in others.

| Capability | Status today | What stands in the way |
|---|---|---|
| Run arbitrary shell commands | **Works** — `airobot exec "..."` | Policy: needs `--yes`, and CRITICAL is hard-refused |
| Press / type / click anything | **Works** | Policy: MEDIUM+ needs approval |
| Read any app's UI | **Works** | Nothing |
| Launch / quit / focus any app | **Works** | Nothing |
| LLM proposing shell commands | Implemented, **disabled** | `ReasoningGateway.Policy.allowShellCommands = false` |
| Menu bar navigation | **Not implemented** | `AXRoleMapping.shouldSkipChildren` skips menus |
| Persistent shell session (`cd`, ssh, REPLs) | **Not implemented** | Every `exec` is a fresh process |
| Visible Terminal.app control | **Not implemented** | No AppleScript path |
| `sudo` / root | **Not implemented** | No privileged helper |
| Screenshot / OCR | **Not implemented** | Tiers 6–7 have no provider |
| Full Disk Access | **Not granted** | No API exists — manual only |
| Always-on daemon | **Not implemented** | Every CLI call boots a fresh engine |

So: **Phase A is a day of policy work that unlocks most of it.** The rest is real engineering,
and Phase G is the part that must not be skipped.

### Verified facts about this machine

Checked against the live system, not assumed:

- `forkpty`, `IsSecureEventInputEnabled()`, `IOHIDCheckAccess()` — all callable from Swift.
- `ScreenCaptureKit` and `Vision` present in the macOS 26.4 SDK.
- **SIP is enabled** — a hard boundary on several things below.
- **Full Disk Access is not granted**, and there is no API to request it.
- `sudo` requires a password; the account is in `admin`.
- **Real Apple signing identities are installed** (`Apple Development: Melvin Moncy (38K2DBZSYB)`).
  This matters more than it sounds — see Phase B.

---

## Phase A — The access model

**Effort: ~1 day. Unlocks: arbitrary shell, unattended keystrokes, LLM-proposed commands.**

Today's safety is one knob (`autoApproveUpTo`) plus a hard-coded refusal of CRITICAL in
`ThresholdApprovalPolicy`. Replace it with an explicit, named profile so "full access" is a
deliberate, auditable state rather than a pile of flags.

**New: `Sources/RobotKit/Safety/AccessProfile.swift`**

```swift
public struct AccessProfile: Sendable, Codable {
    public var name: String                    // "guarded" | "trusted" | "unrestricted"
    public var autoApproveUpTo: RiskLevel
    public var allowShellCommands: Bool        // from an LLM, not from the user
    public var maximumProposedRisk: RiskLevel  // ceiling on LLM proposals
    public var deepestPermittedTier: ExecutionTier
    public var allowPrivilegedExecution: Bool  // Phase D
    public var enforceDenylist: Bool           // Phase G — default true even unrestricted
    public var protectedPaths: [String]        // Phase G
    public var maximumActionsPerMinute: Int    // Phase G
}
```

Three shipped profiles:

| | `guarded` (today's default) | `trusted` | `unrestricted` |
|---|---|---|---|
| Auto-approve up to | LOW | HIGH | CRITICAL |
| LLM may propose shell | no | no | yes |
| LLM risk ceiling | MEDIUM | MEDIUM | HIGH |
| Privileged execution | no | no | yes |
| Denylist enforced | yes | yes | **yes** (opt-out separately) |
| Rate limit | 60/min | 120/min | 600/min |

**Changes:**

- `ThresholdApprovalPolicy` — the `if request.risk == .critical { return .denied }` short-circuit
  becomes conditional on the profile. It is currently unconditional by design; that design
  changes here, deliberately and in one visible place.
- `Robot.bootstrap` — takes an `AccessProfile`; wires `ReasoningGateway.Policy` from it instead
  of using defaults.
- CLI — `--access unrestricted`, plus `AIROBOT_ACCESS` env var and
  `~/.config/airobot/config.json` so a daemon can start in a profile.
- App — a mode switch in `ControlBar` with a one-time confirmation, and a persistent visual
  indicator. When unrestricted, the status dot goes red and stays red.
- Every `ActionResult` records the profile in force. The audit log has to be able to answer
  "was it unattended when it did that".

**Recommendation:** make `unrestricted` **session-scoped** — it resets to `trusted` on relaunch
unless the config file pins it. A mode this powerful should be something you turn on, not
something you discover is still on.

---

## Phase B — Acquire every permission

**Effort: ~2 days.** Extends `Sources/RobotMacOS/Permissions/PermissionManager.swift`.

### The full matrix

| Permission | API to request | Notes |
|---|---|---|
| Accessibility | `AXIsProcessTrustedWithOptions` ✅ done | The one that matters most |
| Screen Recording | `CGRequestScreenCaptureAccess` ✅ done | Needed for Phase E |
| Input Monitoring | `IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)` | **New** — needed for the Phase G kill switch |
| Automation (per app) | Triggered on first Apple Event; preflight with `AEDeterminePermissionToAutomateTarget` ✅ done | One grant *per target app* |
| **Full Disk Access** | **No API exists** | Manual only. Detect, then guide |
| Developer Tools | `DevToolsSecurity -enable` (one-time, needs admin) | For `dtrace`, debugging, some `xcrun` paths |
| Camera / Microphone | `AVCaptureDevice.requestAccess` | Only if you want them |
| Contacts / Calendar / Reminders / Photos | Respective framework request APIs | Only if you want them |
| Removable & network volumes | System Settings only | Covered by FDA in practice |
| Login item / background | `SMAppService.register()` | Phase F |

### Full Disk Access — the one with no API

There is no programmatic request. The plan:

1. **Detect** by attempting a read of `~/Library/Application Support/com.apple.TCC/TCC.db`.
   `EPERM` means not granted. (Verified: currently not granted.)
2. **Guide** — `airobot permissions --setup` walks each permission in order, opens the exact
   System Settings pane, waits, and re-checks. This is the difference between a setup that takes
   two minutes and one the user abandons.
3. **Degrade honestly** — without FDA the robot cannot read Mail, Messages, Safari data, other
   apps' containers, or Time Machine backups. `PermissionManager` should report that as a
   capability gap rather than letting operations fail with a confusing `EPERM`.

### Signing — do this first, it makes everything else stick

You have `Apple Development: Melvin Moncy (38K2DBZSYB)` installed. Use it:

```bash
CODESIGN_IDENTITY="Apple Development: Melvin Moncy (38K2DBZSYB)" Scripts/build-app.sh
```

TCC keys grants to a **code identity**. The current ad-hoc signature changes hash on every
rebuild, so every permission has to be re-granted every time you rebuild — which, during
development of a permission-heavy app, is constantly. A stable certificate ends that.

Entitlements to add to the bundle (`Scripts/build-app.sh` gains an `AIRobot.entitlements`):

```xml
<key>com.apple.security.app-sandbox</key>            <false/>   <!-- must stay off -->
<key>com.apple.security.automation.apple-events</key><true/>    <!-- drive other apps -->
<key>com.apple.security.cs.allow-jit</key>           <false/>
<key>com.apple.security.cs.disable-library-validation</key><true/> <!-- future plugins -->
<key>com.apple.security.device.audio-input</key>     <true/>    <!-- if wanted -->
<key>com.apple.security.device.camera</key>          <true/>    <!-- if wanted -->
```

The sandbox line is the important one. An App Sandbox is fundamentally incompatible with
"control anything", and enabling it by accident would silently break most of this plan.

---

## Phase C — Real Terminal control

**Effort: ~4 days.** This is what you specifically asked for, and it is three separate
capabilities, not one.

### C.1 — Persistent PTY shell session *(the important one)*

Today every `exec` is a fresh `Process`. That means no `cd` persistence, no environment,
no `ssh`, no `python` REPL, no `vim`, no `top` — anything interactive is impossible.

**New: `Sources/RobotMacOS/Process/PTYSession.swift`**

`forkpty()` is verified callable from Swift. Spawn `/bin/zsh -l` under a pseudo-terminal and keep
it alive for the life of the session.

The hard part is not spawning it — it is **knowing when a command finished and what it returned**,
because a PTY gives you a byte stream, not a result. Two techniques, use both:

1. **Sentinel framing.** Write `<command>; printf '\x1e%s\x1e' $?` and parse for the record
   separators. Gives an exit code from an interactive shell, which is otherwise unavailable.
2. **OSC 133 shell integration.** Emit prompt markers from `PS1` so prompt boundaries are
   unambiguous even when a command prints something that looks like a sentinel.

Also needed:
- ANSI/VT escape stripping for clean captured output (keep the raw stream too — some tools only
  render usefully with escapes intact).
- `TIOCSWINSZ` to set terminal size; programs like `top` and `vim` need it.
- `SIGINT` delivery for `interrupt` (ctrl-C), and `SIGKILL` for a runaway.
- Idle/absolute timeouts.

**New intents** in `RobotIntent`:

```swift
case openShell(id: String, workingDirectory: String?)
case sendToShell(id: String, text: String, expectPrompt: Bool)
case readShell(id: String, timeout: TimeInterval)
case interruptShell(id: String)
case closeShell(id: String)
```

**New adapter** `ShellSessionAdapter` at tier `.commandLine`.

**Perception integration** — shell output becomes a state source. That lets you write
`waitFor(.shellOutputMatches(id, "Build succeeded"))` and have it behave exactly like waiting on
a UI element. This is what makes long builds and deploys scriptable.

### C.2 — Visible Terminal.app / iTerm2

For when the user should *see* the command run, or when a session must outlive the robot.

**New: `Sources/RobotAdapters/VisibleTerminalAdapter.swift`**

- Terminal.app: `tell application "Terminal" to do script "…" in window 1`;
  read back via `contents of selected tab of window 1`.
- iTerm2: `write text` / `text of session`.
- Drive it through an `osascript` subprocess rather than `NSAppleScript` — it avoids main-thread
  and `Sendable` problems entirely and isolates crashes in the scripting bridge.
- Needs an Automation grant per target app (Phase B).

**Be clear-eyed about this path:** no exit codes, output must be scraped from scrollback,
completion has to be inferred from the prompt reappearing. It is strictly worse than C.1 for
automation and strictly better for *visibility*. Ship both; default to C.1.

### C.3 — Menu bar and system UI

`AXRoleMapping.shouldSkipChildren` currently skips `menuBar` and `menu` subtrees, because walking
Xcode's full menu tree is thousands of nodes. Keep that default, and add **on-demand** menu
navigation:

**New: `Sources/RobotAdapters/MenuAdapter.swift`**

```swift
case selectMenuItem(application: ApplicationSelector, path: [String])  // ["File", "Save As…"]
```

Walk `kAXMenuBarAttribute` lazily, match each path component with the existing
`StringMatching.fuzzyScore` (so `"Save As"` finds `"Save As…"`), and `AXPress` the leaf.

This single adapter unlocks a large share of "control anything" — most macOS functionality is
reachable from a menu, including things with no on-screen control.

---

## Phase D — Privileged (root) execution

**Effort: ~3 days for the correct path.** This is the highest-risk item in the plan.

Four options, honestly compared:

| Approach | Verdict |
|---|---|
| `AuthorizationExecuteWithPrivileges` | **No.** Deprecated since 10.7, effectively removed |
| Password in Keychain + `SUDO_ASKPASS` | Works today, ~half a day. Admin password sits in the login keychain |
| `sudoers.d` allowlist with `NOPASSWD` | Cleanest for *known* operations. One-time manual setup, no secret stored |
| `SMAppService` privileged helper + XPC | **The right answer for general root.** Apple-sanctioned, one admin auth, no stored secret |

**Recommendation: (c) + (d).**

Start with a `/etc/sudoers.d/airobot` allowlist for the specific privileged operations you
actually need — it stores no secret and its blast radius is exactly the commands you listed.
Add the `SMAppService` helper when you need general root.

For the helper, the security-critical detail: **the helper must validate the code signature of
the connecting XPC peer** (`SecCodeCopyGuestWithAttributes` + a designated requirement pinned to
your Team ID). A privileged helper that accepts any connection is a local root escalation
available to every process on the machine — a much worse outcome than not having root at all.

**SIP is enabled**, so even as root the robot cannot modify `/System`, load unsigned kexts,
attach a debugger to protected processes, or disable SIP itself. That is a boundary this plan
does not try to cross, and shouldn't.

---

## Phase E — Perception for the last 10%

**Effort: ~4 days.** Fills execution tiers 6 and 7, which are currently declared but empty.

- **`ScreenCaptureProvider`** — `ScreenCaptureKit`, window-scoped via `SCContentFilter` so you
  capture one window rather than the whole display.
- **`OCRPerceptionProvider`** — `Vision` / `VNRecognizeTextRequest` → `DetectedText { text,
  frame, confidence }`, normalized into `UIElementNode` with `provenance.source = .ocr`. The
  finder already scores OCR-derived elements below accessibility ones; that machinery exists and
  is tested, it just has nothing feeding it.
- **`OCRTargetingExecutor`** (tier 6) — resolve a query against recognized text, click its centre.
- **`VisualMatchProvider`** (tier 7) — template matching and change detection for canvases,
  games, remote desktops, and anything drawing its own UI.
- **Secure Input detection** — `IsSecureEventInputEnabled()` (verified callable). When another
  app has secure input enabled, synthesized keystrokes are silently dropped. Detect it and fail
  loudly instead of appearing to type into a void.

Which apps this actually rescues: Java/Swing apps, Qt apps, remote desktop windows, games,
canvas-based editors, and anything with accessibility genuinely absent rather than merely
switched off.

---

## Phase F — Always-on

**Effort: ~3 days.**

Today every `airobot` invocation bootstraps a whole engine, re-observes the world, and exits.
For an always-available employee you want one long-lived engine and thin clients.

- **`airobotd`** — the engine as a `SMAppService.agent` LaunchAgent, started at login.
- **Control socket** — a Unix domain socket at `~/Library/Application Support/AIRobot/control.sock`
  carrying the same JSON-RPC the browser/VS Code bridges will use. CLI and app become clients.
  Unix socket rather than TCP: filesystem permissions do the access control, and nothing is
  reachable from the network.
- **Menu bar extra** — `NSStatusItem` showing the current profile and a stop button, always
  reachable regardless of what has focus.
- **Session recording** — every intent and result to JSONL, replayable. With full access this
  stops being a debugging nicety and becomes the only forensic record of what happened.

---

## Phase G — Containment *(ships with Phase A, not after)*

**Effort: ~3 days.** With approval-per-action gone, this is the entire safety story.

### G.1 — Kill switch that works while the robot is typing

The current `RobotControl` is cooperative — fine when a human drives each step, useless when the
robot is mid-loop synthesizing input faster than you can click.

**New: `Sources/RobotMacOS/Input/EmergencyStopMonitor.swift`**

- A `CGEventTap` at `.cgSessionEventTap` on its own thread with its own run loop (the same
  pattern `AXEventObserver` already uses).
- Chord: hold ⌃⌥⌘Esc for one second → `control.stop()`. Held, not tapped, so it cannot fire by
  accident.
- Requires Input Monitoring (Phase B).
- **Dead-man's switch**: violent mouse movement (>N cm in <300 ms) also stops. This is the
  reflex people actually have when a robot goes wrong, and it needs no memorised chord.
- The tap must be installed as *listen-only* so it can never itself block input.

### G.2 — Denylist that survives unrestricted mode

`ShellCommand.inferredRisk` already pattern-matches destructive commands. Promote it from a
*classifier* to an *enforcer*: `CommandGuard` refuses outright, regardless of profile, unless a
separate `--i-really-mean-it` flag is set for that single invocation.

Minimum set: `rm -rf /`, `rm -rf ~`, `diskutil erase*`, `dd of=/dev/*`, `mkfs*`,
`csrutil disable`, `spctl --master-disable`, `security delete-keychain`, fork bombs,
writes to `/System`, `chown -R /`, `chmod -R 777 /`.

This is not theatre. It is the difference between "the agent made a mistake" and "the machine
needs reinstalling".

### G.3 — Protected paths and an undo journal

- `protectedPaths` on the profile (default `~/.ssh`, `~/Library/Keychains`, `~/Documents`,
  anything under a VCS root with uncommitted changes). Operations touching these ask even in
  unrestricted mode.
- **Undo journal**: before any overwrite or delete performed by the robot, hard-link or copy the
  original into `~/Library/Application Support/AIRobot/undo/<task-id>/`. `airobot undo <task-id>`
  restores. Bounded by size and age.

### G.4 — Rate limits and budgets

- Max actions per minute (per profile).
- Max actions per task; max wall-clock per task.
- Consecutive-failure circuit breaker: N failures in a row → pause and require a human.
  A robot that has failed five times running is not going to succeed on the sixth; it is in a
  loop, and loops with root are how you lose a machine.

### G.5 — Dry run

`--dry-run` resolves every intent, runs the full bid/approval path, and reports the winning
executor and its plan **without executing**. Nearly free to build — `ExecutorBid.detail` already
describes exactly what would happen — and it is how you will sanity-check an autonomous plan
before letting it run for real.

---

## Coverage: what "anything" actually reaches

| Target | Mechanism | Phase |
|---|---|---|
| Native macOS apps | Accessibility | ✅ done |
| Electron (VS Code, Cursor, Slack) | AX + `AXManualAccessibility` | ✅ done |
| Menu bar items, app menus | On-demand menu walk | C.3 |
| System Settings | Accessibility | ✅ done |
| Finder | AX + AppleScript | ✅ / C.2 |
| Dock, Notification Centre, Spotlight | AX on their bundle IDs | ✅ done |
| Terminal — scripted | PTY session | C.1 |
| Terminal — visible | AppleScript | C.2 |
| Root operations | sudoers allowlist / XPC helper | D |
| Browsers | Extension bridge, or Chrome/Safari `do JavaScript` | 8 / C.2 |
| Xcode | `xcodebuild` + AX | ✅ partial |
| iOS Simulator | `simctl` + AX (Simulator forwards the app's tree) | 10 |
| Android Emulator | `adb shell`, `input tap`, `uiautomator dump` | new |
| Java / Qt / games / remote desktop | OCR + visual matching | E |
| Files, disks, system config | Shell + FDA + root | B / C / D |

---

## What is genuinely impossible

Stating these now so no one spends a week on them:

- **The login window and the lock screen.** No process in the user session runs there.
- **FileVault pre-boot.** Same reason.
- **Typing into password fields while Secure Input is active.** The OS drops synthesized events
  by design. Detectable (`IsSecureEventInputEnabled`), not defeatable.
- **Modifying `/System`, loading unsigned kexts, disabling SIP from code.** SIP is on, and
  turning it off requires Recovery.
- **Other apps' Keychain items** without their ACL — root does not bypass keychain ACLs.
- **Reading another process's memory.** Requires disabling SIP plus `task_for_pid` entitlements.
- **DRM-protected video** in screen captures — comes back black.
- **Anything requiring physical presence**: Touch ID, hardware security keys.

---

## Sequencing

| | Phase | Effort | Unlocks |
|---|---|---|---|
| 1 | **G** — containment (kill switch, denylist, rate limits, dry run) | 3 d | Makes A survivable |
| 2 | **A** — access profiles | 1 d | Unattended shell + keystrokes + LLM commands |
| 3 | **B** — permissions + stable signing | 2 d | FDA, Input Monitoring, grants that persist |
| 4 | **C** — PTY sessions, visible Terminal, menus | 4 d | Real terminal control; most of "anything" |
| 5 | **E** — screenshot + OCR + visual | 4 d | The apps with no accessibility tree |
| 6 | **D** — root | 3 d | System-level operations |
| 7 | **F** — daemon, socket, menu bar | 3 d | Always-on employee |

**~20 working days.** The first two weeks (G → A → B → C) get you the great majority of what you
asked for; you would have unattended full control of every app on the machine plus a real
terminal by the end of week two.

**G before A is the one ordering I would push back on changing.** Everything else can be
reordered to taste. Phases A and C are where the visible capability jump happens; G is what
means a bad LLM plan at 3am costs you a wasted hour instead of your home directory.

---

## First commit, if you want to start now

Smallest change that proves the whole path, in order:

1. `AccessProfile` + wire it through `Robot.bootstrap` and the CLI (`--access`).
2. `CommandGuard` with the hard denylist, enforced in `ShellCommandExecutor`.
3. `EmergencyStopMonitor` with the ⌃⌥⌘Esc hold.
4. `PTYSession` + `openShell`/`sendToShell`/`readShell` + `ShellSessionAdapter`.

That is roughly four days and it gets you: unattended arbitrary shell, a persistent interactive
terminal the robot can type into and read from, a hard floor under the destructive commands, and
a kill switch that works while it is running.
