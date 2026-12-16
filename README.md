# AIRobot

A local-first macOS computer-control runtime. It understands and operates a Mac through
structured data — the accessibility tree, native APIs, command-line tools — and treats an
external LLM as a consultant it can call, not as the thing driving the mouse.

> **Windows:** a native Windows 10/11 counterpart lives in [`windows/`](windows/README.md). It uses UI
> Automation, `SendInput`, PowerShell sessions and Windows OCR, and has the same MCP tool surface,
> shipped as a single `airobot.exe`.

**Version 0.1.** The local robot can detect applications and windows, read and normalize the
accessibility tree, resolve elements semantically, perform accessibility actions, type, press
keys, launch and focus applications, wait on state conditions, run commands, and execute stored
skills — all without any model in the loop.

```
$ airobot demo ~/dev/HelloRobot --with cursor

Step 1 — open the project in an editor
✓ open project /Users/you/dev/HelloRobot
  via native-api application-lifecycle — opened 1 path(s) with Cursor.app

Step 2 — wait for the editor window, then observe
✓ wait for window exists containing "HelloRobot" (<= 20s)
  via native-api synchronization — satisfied after 0.9s (1 checks)
  frontmost: Cursor
  window:    HelloRobot
  elements:  307 in the state graph

Step 3 — run the project using the best available method
✓ run project /Users/you/dev/HelloRobot
  via app-adapter application-adapter — [project] /usr/bin/swift run exited 0 in 0.6s

How it was done
  open: tier 1 (native-api) — structured — no UI interaction was needed
  run:  tier 2 (app-adapter) — structured — no UI interaction was needed
```

Neither step went looking for a Run button.

---

## The idea

Most computer-use agents work by screenshotting the screen, asking a model what to click, and
clicking there. That is expensive, slow, and unreliable in a specific way: the model is guessing
at pixels when the operating system already knows exactly what every control is.

This one inverts that. The local software is the body: it maintains a normalized model of the
computer, resolves "press Continue" to a specific control, and carries the action out through the
most structured mechanism available. The model is an optional brain, consulted with a compact
description of the situation when the local layer genuinely does not know what to do — and
everything it suggests is validated against reality before anything happens.

### The execution hierarchy

Every action resolves through the most structured mechanism that can carry it out:

| Tier | Mechanism | Example |
|---|---|---|
| 1 | Native API | `NSWorkspace.openApplication` |
| 2 | Application adapter | `code /path/to/project`, `xcodebuild -scheme App build` |
| 3 | Command line | a child process with a real exit code |
| 4 | Browser DOM | *(bridge planned)* |
| 5 | Accessibility action | `AXPress` on the specific button |
| 6 | OCR targeting | *(not implemented)* |
| 7 | Visual targeting | *(not implemented)* |
| 8 | Raw input | synthesized click at coordinates |

The engine sorts bids by tier first and confidence only within a tier, so a raw-input executor
that is certain it can click still loses to an accessibility executor that is merely plausible.
Every attempt is recorded, so a fallback is always explainable.

---

## Getting started

Requires macOS 14+ and Swift 6.

```bash
swift build
swift test                                    # 96 tests, no permissions needed

./.build/debug/airobot doctor                 # what's granted, what's installed
./.build/debug/airobot permissions --request  # ask for Accessibility
```

Accessibility permission is required for everything except `apps`, `exec` and `doctor`.

### As an app bundle

```bash
Scripts/build-app.sh          # builds build/AIRobot.app, ad-hoc signed
open build/AIRobot.app
```

macOS grants permissions to a *code identity*. An ad-hoc signature changes on every rebuild, so
the grant is dropped each time. For a grant that sticks:

```bash
CODESIGN_IDENTITY="Developer ID Application: You (TEAMID)" Scripts/build-app.sh
```

A self-signed certificate from Keychain Access works and needs no Apple account.

---

## Using it

### Observe

```bash
airobot apps                        # running applications
airobot windows Safari              # windows, with focus and modal flags
airobot tree Notes --interactive    # the normalized element tree
airobot state                       # compact summary
airobot watch --seconds 30          # live state changes — switch apps and see them arrive
```

### Find

```bash
airobot find "continue button"
airobot find "Sign In" --app Safari
```

Every match reports its score, the strategy that produced it, and why:

```
→ 0.99 button "New Note"
    caseInsensitiveLabel: label matches ignoring case; role hint matched
    in Search – Found 85 notes
    at 799,107 45x52
```

### Act

```bash
airobot press "Continue"
airobot type "Ada" --into "name field"
airobot key cmd+shift+p
airobot open ~/dev/myproject --with cursor
airobot run-project ~/dev/myproject
airobot exec "git status"
airobot wait "Success" --timeout 30
```

Anything above LOW risk asks for confirmation on the terminal. `--yes` pre-approves up to HIGH;
`--approve medium` sets the threshold explicitly. Critical actions are never auto-approved.

### Tasks and skills

```bash
airobot task "open ~/dev/myproject"       # skill → parse → explore → reason
airobot task "..." --local-only           # never consult an external model

airobot skills import examples/skills/open-notes.json
airobot skills list
airobot skills runs <id>
```

A task reports which strategy resolved it and every step it took.

### External reasoning

Off unless `ANTHROPIC_API_KEY` is set. When it is, the robot consults a model only after a stored
skill, a direct parse and on-screen exploration have all failed — and validates everything it
suggests against the live state before executing any of it. `--no-reasoning` disables it entirely.

---

## Safety

The robot can read every window and synthesize any keystroke. The defaults reflect that.

- **Risk levels** on every intent: LOW (read, focus) / MEDIUM (type, press) / HIGH (delete,
  submit) / CRITICAL (credentials, money, permanent deletion).
- **Approval gate** before execution, showing the *resolved target* — not "press a button" but
  "press button \"Delete Account\" in window \"Settings\"".
- **Pause and emergency stop.** Every executor calls a checkpoint before touching the computer;
  that is the only mechanism, deliberately, because a kill switch spread across a dozen bespoke
  places is one that eventually misses a place. `⌘⇧.` in the app.
- **Execution floor.** `--floor ax-action` refuses to fall back to clicking coordinates, and
  reports a failure instead.
- **Durable action log** in SQLite: what was done, how, whether it worked.
- **Redaction.** Text that looks like a secret never reaches the logs.

---

## Layout

```
Sources/
  RobotKit/        domain core — imports nothing but Foundation
  RobotMacOS/      the only module that touches macOS APIs
  RobotAdapters/   application knowledge (shell, editors, Xcode, projects)
  RobotSkills/     persisted workflows, SQLite
  RobotReasoning/  external model providers
  RobotEngine/     composition root, orchestrator, runtime
  airobot/         CLI
  AIRobotApp/      SwiftUI debug and control surface
```

`RobotKit` declares no dependencies, so the domain core *cannot* acquire a reference to a vendor
API without a visible edit to `Package.swift`. That is the point.

Design decisions, the permission model, and known limitations are in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

---

## What is not built yet

- OCR and visual perception (tiers 6 and 7): protocol and tiers exist, no provider.
- Browser and VS Code bridges: adapter protocol ready, extensions not written.
- iOS Simulator: `XcodeAdapter` builds iOS schemes and says explicitly that it cannot launch
  them, rather than approximating.
- Action log retention.
