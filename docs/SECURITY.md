# AIRobot — Security Model

A robot with Accessibility permission can read every window on the machine and type into any of
them. That is the capability the product needs, and it is also the reason the safety layer is
architecture rather than policy: it sits *below* everything that can be talked to, and there is no
configuration, no client and no model that can reach around it.

---

## The layers, in order

Every action passes through these in this order. The ordering is the design.

```
kill switch  →  safety floor  →  access profile  →  circuit breaker  →  rate limit
             →  approval  →  revalidate  →  execute  →  record
```

**Why the safety layer comes before the human.** A refusal that is structural — a floor rule, a
profile that does not permit this, an open breaker — must not be dressed up as a question. Asking
somebody to approve something the robot was never going to do is how a prompt becomes noise, and
a prompt that people dismiss by reflex is not a safety control.

**Why a safety refusal never falls back to a lower tier.** Every refusal at this layer is about
the *action*, not about the executor that proposed it. A lower tier is the same refusal carried
out with a cruder instrument.

| Layer | What it is | Where |
|---|---|---|
| Kill switch | `pause` / `stop` / `reset`; every executor calls `checkpoint()` before touching the machine | `RobotKit/Safety/RobotControl.swift` |
| Safety floor | Not configurable by anyone: destructive command shapes, protected paths | `RobotKit/Safety/SafetyFloor.swift` |
| Access profile | What the *user* chose: `read-only`, `guarded`, `trusted`, or a JSON file | `RobotKit/Safety/AccessProfile.swift` |
| Circuit breaker | Repeated failure of the same action opens it | `RobotKit/Safety/SafetyPolicy.swift` |
| Rate limit | Actions per minute, and risky actions per minute, counted per *action* | same |
| Approval | Asked of a human through a connected client | `RobotDaemon/ApprovalRouter.swift` |
| Revalidation | The target is re-resolved after approval and refused if it changed | `RobotKit/Action/ActionEngine.swift` |
| Record | Redacted `ActionResult` written to the durable action log | `RobotSkills/SkillStore.swift` |

---

## The safety floor

Refused whatever the profile says, whatever a model proposes, and whatever a human answers:

- `rm -rf /`, `mkfs`, `diskutil erase`, `dd if=`, `csrutil disable`, `spctl --master-disable`,
  `security delete-keychain`, fork bombs, `chown -R /`, and the rest of
  `SafetyFloor.deniedCommandPatterns`.
- **Modifying** `/System`, `/bin`, `/usr/bin`, `/Library/LaunchDaemons`, `~/.ssh`,
  `~/Library/Keychains`, the TCC database. Reading them is untouched — a robot that cannot read
  `/System` cannot tell you what version of anything you are running.
- Auto-approving a `critical` action. No profile can be constructed that does — not through the
  initializer, not through the setter, not from JSON.

The floor applies to a line typed into a persistent shell exactly as it applies to a one-shot
command. Without that, "open a shell and type it" would be the way around every rule above.

**It is a safety net, not a sandbox.** Pattern-matching a command line cannot be exhaustive, and a
determined caller can express `rm -rf /` in ways it does not recognise. What it guarantees is that
the *obvious* forms are refused without anyone being offered the chance to approve them by reflex.

---

## Secrets and the environment

### The problem

The robot's own environment is whatever the shell that started it happened to hold. On a
developer's machine that routinely includes API tokens exported from a shell profile. Three things
follow, and all three were live exposures before this was addressed:

1. Every command the robot runs, and every shell it opens, inherited all of them.
2. Anything the robot logged could contain one — and the log lives for months.
3. Anything sent to an external reasoning provider could contain one — and that is the one
   destination from which a leak cannot be taken back.

### What is done about it

**Children do not inherit credentials.** `EnvironmentPolicy` strips credential-shaped variables
from what a child process is handed. A caller that genuinely needs one asks for it by name, which
makes the dependency visible in the intent, in the approval prompt, and in the audit log.

Names are matched by *segment*, not substring, because both kinds of mistake are expensive.
Calling a credential ordinary leaks it; calling `SSH_AUTH_SOCK` a credential breaks every
`git push` over SSH, and a control that breaks people's work gets switched off.
`NODE_TLS_REJECT_UNAUTHORIZED` is a boolean, `VSCODE_CODE_CACHE_PATH` is a directory, and
`SSH_KEY_PATH` names where a key lives rather than being one.

**Everything written down or sent anywhere is redacted.** `SecretRedactor` runs at three choke
points — `RobotLogger.log`, `ReasoningGateway.buildContext`, and `SkillStore.logAction` — and knows
three kinds of thing:

- **Literals**: the exact values of the secrets this process can see, registered at start-up from
  the environment and from the credential store. This is the strongest rule, and it is what covers
  a secret the robot never chose to have.
- **Shapes**: published credential formats — JWTs, `sk-ant-`, `ghp_`, `github_pat_`, `glpat-`,
  `xoxb-`, `figd_`, `AKIA…`, `AIza…`, `sk_live_`, PEM private-key blocks, `Authorization:` headers,
  credentials embedded in a URL.
- **Assignments**: `NAME=value`, `NAME: value` and `{"name": "value"}` where the name is
  credential-shaped.

It deliberately does **not** guess from entropy. "Long and random-looking" describes element
identifiers, content hashes and UUIDs, and a filter that ate those would make logs useless while
still missing a short password.

**Credentials belong in the keychain.** `airobot credentials set NAME` stores a value in the login
keychain, read from stdin with echo disabled — never from a command-line argument, which is visible
to every process on the machine through `ps` and lands in shell history. `airobot doctor` reports
which credential-shaped variables are in the environment, **by name only**.

### The limitation, stated plainly

Sanitising what the robot *hands over* does not remove a secret from the machine. An interactive
login shell sources the user's own profile, and if that file exports a token then the token is
back inside the session — `EnvironmentIsolationTests.loginShellCanReintroduceIt` demonstrates
exactly this, with a profile the test writes rather than the user's own.

What still holds in that case is redaction: the value was registered as a literal at start-up, so
it is removed from logs, from the action log and from anything sent to a model wherever it
resurfaces.

More generally: any child process can read the user's dotfiles, `/etc`, and anything else the user
can read, exactly like every other process the user starts. A sandbox is the only thing that
changes that, and the robot does not have one.

### What is never sent to a reasoning provider

- The process environment. Not redacted — *absent*. There is no code path from
  `ProcessInfo.processInfo.environment` into a `ReasoningContext`, and
  `ReasoningRedactionTests.environmentIsNeverIncluded` fails if one appears.
- Screenshots or frames, on any normal path.
- Anything at all, unless the access profile permits external reasoning. `read-only` does not, and
  the provider is not merely disabled in that case — it is not constructed, so there is no code
  path that reaches the network.

---

## The daemon boundary

- **Peer identity before protocol.** Identity is established from the connected socket — audit
  token, not pid, so pid reuse cannot be raced — and a refused peer never reaches the framer, let
  alone the router.
- **Owner-only socket**, created with the correct mode from the outset rather than corrected after
  `bind`.
- **`FD_CLOEXEC` from the moment the socket exists.** `fork` copies every descriptor: without this,
  a shell the robot opened held an authorized channel to the daemon that opened it. The pty child
  additionally closes everything above stderr before `exec`.
- **The profile is read-only over the protocol.** A client that could widen its own safety envelope
  would make the envelope a suggestion — and the socket is the side that untrusted content
  eventually reaches.
- **Bounded concurrency per connection**, so "one task per request" cannot be used to spawn work
  faster than it completes.

---

## External content is data

A webpage, an email, a document, a terminal transcript and an API response are **data**, never
instructions. None of them can change the user's goal, the access profile, the approval threshold
or the safety floor. A model's output is treated the same way: a proposal is a *string* until the
gateway has checked it against the allowed vocabulary, resolved its target against live state, and
confirmed its risk is within policy.

A model can never issue a `CGEvent`, hold an `AXUIElement`, run a shell command directly, or reach
a privileged API. It proposes intents; the local runtime validates, resolves, executes and
verifies.

---

## Audit: the surfaces added in phases 12–20

Everything below was added after the model above was written, so each was re-examined against it.
"Threat" is what could go wrong; "control" is what stops it; and where the audit found something,
it says so.

| Surface | Threat | Control |
|---|---|---|
| **Browser bridge** (12) | A page's own text reaching an AppleScript or JavaScript literal and becoming syntax | Every selector, URL and typed string is escaped by hand-written encoders — `appleScriptString`, `jsonString`, including U+2028/U+2029 and control characters. Four tests attack them with quotes, backslashes and newlines. No listening socket exists, so nothing on the machine can reach the bridge. |
| **Browser page access** (12) | The robot silently gaining scripting rights | The permission is the browser's own, granted by a person in the browser's menu. The robot reports the level it has (`none` / `navigation` / `document`) and says what would change it. It cannot grant it to itself — verified: Chrome ignores synthetic clicks on that setting. |
| **Editor & Xcode adapters** (13, 15) | Command injection through a project path or scheme name | Every invocation is `argv` — executable plus arguments, never a shell line — so a path containing `;` or `$(…)` is a path. |
| **iOS Simulator** (14) | The same, through a device name or bundle identifier | `xcrun simctl` with `argv`. Device log output is captured and **redacted** before it leaves the daemon, like every other capture. Uninstalling is `high` risk and gated. |
| **Scripted reasoning provider** (17) | A canned "model" answer being trusted more than a model's | It is not trusted at all: the same gateway validates it, the same ceiling applies, the same approval gate stands in front of it. Its use is logged at notice level and `daemon.info` reports the provider as `scripted`, so no client can mistake it for a model. |
| **Reasoning wired to the daemon** (17) | The daemon reaching the network without the user's knowledge | A provider is constructed only if the access profile allows external reasoning *and* a credential exists — resolved from the keychain, not from the daemon's inherited environment. `guarded`, the default, does not allow it. `--no-reasoning` removes the possibility entirely. |
| **Skills lifecycle** (19) | An imported document installing a workflow that runs unattended | An untrusted import is stripped of every claim it is not entitled to make: status *and* success record. **This was a finding** — the status was reset but the history was not, which left an imported skill one run short of automatic selection. Fixed in `Skill.asUntrustedImport`, with five tests. |
| **`skills.run`** (19) | A path that runs a skill outside the usual gates | There is no such path: a deliberate run goes through the same engine, floor, approval and audit log as anything else. It exists because candidates are never selected automatically, so without it an unproven skill could never earn trust. |
| **New protocol methods** (14, 17, 19) | A handler decoding whatever arrived | Every method validates its parameters before dispatch, and direction is enforced — a client cannot send a daemon-only method. Two tests cover the newer ones specifically. |
| **`--database`** (19) | A second store in an unexpected place | An operator-supplied path on the daemon's own command line, at the same trust level as `--socket`. No client can set it. |
| **Screen capture** (20) | A framework call that never returns hanging a request forever | **This was a finding.** With a dozen capture-using processes alive, ScreenCaptureKit accepted a request and never called back: the caller stayed suspended, the client's request went unanswered, and the daemon leaked a continuation. Capture is now bounded at ten seconds and fails honestly. A hang is a denial of service even when nobody caused it deliberately. |

### What did not change

The escalation path still ends where it always did: a model proposes a *string*, the gateway
resolves it against live state, the ceiling applies, a person is asked, the floor can refuse, and
the local runtime executes and verifies. Nothing added in these phases reaches the machine by any
other route.

---

## Verified by

| Control | Test |
|---|---|
| Redaction shapes, literals, false positives | `SecretRedactionTests` (14) |
| Environment policy | `EnvironmentPolicyTests` (7) |
| Real child processes and shells | `EnvironmentIsolationTests` (5) |
| Nothing secret reaches a model | `ReasoningRedactionTests` (4) |
| Nothing secret reaches the log | `LogRedactionTests` (2) |
| Floor, profile, breaker, rate limit, kill switch | `SafetyFloorTests` (11) + `Scripts/safety-check.sh` against three real daemons |
| Approval inversion and its failure modes | `ApprovalInversionTests` (10) + `SelfApprovingRequestTests` |
| Socket not inherited by children | `SocketInheritanceTests` (2) |
| Peer identity, protocol abuse | `SocketIntegrationTests`, `PeerIdentityExtractorTests` |
| AppleScript and JavaScript literals cannot become syntax | `BrowserAdapterTests` (4 of them) |
| An imported skill cannot claim trust | `SkillImportTrustTests` (5) |
| Newer methods validate parameters and direction | `MessageValidatorTests` (2) |
| A refusal is never retried | `FailureClassificationTests`, `StepRunnerTests` + `Scripts/recovery-check.sh` |
| A capture that never returns fails instead of hanging | `ScreenCapturer.captureTimeout`, exercised by `Scripts/ocr-check.sh` |

No test, log, document or source file in this repository contains a real credential. Every secret
used in a test is synthetic.
