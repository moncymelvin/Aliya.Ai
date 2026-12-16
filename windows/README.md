# AIRobot for Windows

AIRobot lets an AI assistant (Claude Desktop or Claude Code) see and operate a Windows 10/11 PC. Claude reasons about the goal. AIRobot reads the screen, acts, asks you before risky steps, and checks the result. It is the Windows counterpart of the macOS AIRobot in this repository. It offers the same MCP tool names, plus tools that are specific to Windows.

It does not take screenshots and guess at pixels. It reads each app's **UI Automation** tree, which is the accessibility layer screen readers use. That tree covers Win32, WinForms, WPF, UWP/WinUI, Office, Electron apps, and web pages in Chrome and Edge. It then acts through the control's own patterns: Invoke, Value, Toggle, Select, Expand. Real mouse and keyboard input is the fallback, and OCR is the last resort.

## Quick start (on the Windows PC)

1. Copy `airobot.exe` to a permanent folder, for example `C:\Tools\AIRobot\airobot.exe`.
   - Use `win-x64` for Intel/AMD PCs and `win-arm64` for Snapdragon/ARM PCs.
   - No .NET install is needed: the exe is self-contained.
2. Open PowerShell in that folder and run the self-check:
   ```powershell
   .\airobot.exe doctor
   ```
3. Register it with Claude Desktop:
   ```powershell
   .\airobot.exe install-claude                # default profile: trusted
   .\airobot.exe install-claude --profile full --allow-screenshots   # maximum autonomy
   ```
4. Quit Claude Desktop from the tray icon, open it again, and ask: *"What windows do I have open?"*

For **Claude Code**, `install-claude` also prints the line to run:
`claude mcp add airobot --scope user -- "C:\Tools\AIRobot\airobot.exe" mcp --profile trusted`

> Windows SmartScreen may warn about an unsigned exe the first time. Choose **More info → Run anyway**, or sign the exe with your certificate.

## Try it without Claude

Every tool can be called from the command line. This is the quickest way to test on a new machine:

```powershell
.\airobot.exe state                                   # windows + controls of the window in front
.\airobot.exe tools                                   # what Claude can use
.\airobot.exe do launch_application '{"application":"Notepad"}'
.\airobot.exe do perform '{"action":"type","text":"Hello from AIRobot"}'
.\airobot.exe do perform '{"action":"menu","path":["File","Save as"]}'
.\airobot.exe ps "Get-Process | Sort-Object CPU -Descending | Select-Object -First 5"
.\airobot.exe run "open Notepad, then type 'hi there', then press ctrl+s"
```

From the command line, risky actions ask with a `y/N` prompt. Under Claude, they ask with a dialog that stays on top.

## What it can do

| Tool | Purpose |
|---|---|
| `computer_state` | The windows (front to back) and the controls of the window being worked in, each with an id (`e12`) |
| `find` | Which controls match a description such as "the Send button" or "search field" |
| `perform` | `press`, `type`, `key`, `open_url`, `menu`, `scroll`, `focus_element`, `select`, `toggle`, `expand`, `collapse`, `right_click`, `double_click`, `hover` |
| `launch_application` | Open an app by name (Start menu, Store apps, shortcuts, PATH), a path, or a URI such as `ms-settings:display`. If it is already running, bring it forward |
| `window` | List, focus, minimize, maximize, restore, close, move and resize windows |
| `powershell` | Run a PowerShell, `pwsh` or `cmd` command and get its exit code and output. `elevated: true` runs it as Administrator after the UAC prompt |
| `terminal` | Persistent shell sessions: the working directory and variables survive between calls. Long commands can be read later or interrupted |
| `wait_for` | Wait until a control appears or disappears, an app comes to the front, or a window opens |
| `process` | List processes, or kill one (asks first; core Windows processes are never killed) |
| `clipboard` | Read or set the clipboard text |
| `system_info` | Windows version, displays, drives, battery, whether AIRobot is elevated |
| `read_screen` | OCR with screen positions, for games, canvases and remote desktops |
| `pointer` | Click, drag or scroll at exact coordinates, for surfaces with no accessibility |
| `screenshot` | An image of the screen. Only offered with `--allow-screenshots` |
| `task_start` / `task_status` / `task_cancel` | Run simple multi-step goals in the background |
| `skill_save` / `skill_list` / `skill_run` | Save a sequence of tool calls and replay it later |

Through `powershell`, Claude can manage files, the registry, services, scheduled tasks, network settings, `winget` packages, WMI/CIM, event logs, and anything else Windows exposes from a command.

## Safety

Every action passes through the same pipeline: **safety floor → profile and rate limit → your approval if needed → run → verify**.

- **Safety floor.** Some commands are refused under every profile, and no approval is offered for them:
  - formatting or wiping disks, `bcdedit`, deleting shadow copies;
  - disabling Defender, the firewall or UAC;
  - dumping credentials, clearing event logs;
  - deleting a drive root or a whole user profile;
  - writing into `C:\Windows`, `~\.ssh` or the credential stores.

  Text typed into a window is checked the same way, because typing into a terminal runs it.
- **Risk levels.**
  - *low*: reading, focusing, scrolling.
  - *medium*: typing, pressing ordinary buttons, ordinary commands.
  - *high*: delete, send, submit, kill, install or uninstall, service and registry changes, running as admin.
  - *critical*: payments, user accounts, shutdown or restart, download-and-execute.
- **Profiles** (`--profile`). These decide which risk levels need your OK:

  | Profile | Asks before |
  |---|---|
  | `read-only` | Refuses every change |
  | `guarded` | Medium and above |
  | `trusted` (default) | High and above |
  | `full` | Critical only |

  **Critical actions always ask, under every profile.**
- A dialog left unanswered for 2 minutes counts as **no**. After 5 consecutive failures, the circuit breaker stops repeating that same action for 30 seconds.
- **Redaction.** API keys, tokens, passwords and private keys are removed from everything sent back to the model. Shells start without the secret environment variables (`*_TOKEN`, `*_API_KEY`, `AWS_*`, …).
- **Controller exclusion.** Claude Desktop, and the terminal that is running Claude Code, are never used as the default target for typing. This stops text from landing in your own chat box. You can add more programs with `AIROBOT_CONTROLLERS=Code,WindowsTerminal`.

## Limits Windows imposes

- **Apps running as Administrator** (Task Manager, regedit, elevated terminals) cannot receive input from a non-elevated program. AIRobot can read them, says so, and refuses to act on them. If you need that, run Claude, and with it AIRobot, as Administrator.
- **The UAC prompt, the lock screen and Ctrl+Alt+Del** run on the secure desktop. No program can automate them. You approve UAC yourself.
- Tasks started with `task_start` live as long as the AIRobot process does. Claude Desktop restarts that process when it restarts.
- These macOS features are not ported yet: the SwiftUI control app, voice input, the realtime vision loop and the Xcode/Simulator adapters.

## Build from source

You need the .NET 8 SDK. It builds on Windows, macOS or Linux, but it **runs** only on Windows.

```bash
./build.sh            # macOS/Linux: tests + win-x64 and win-arm64 exes in dist/
.\build.ps1           # Windows
```

Or step by step:

```bash
dotnet test tests/AIRobot.Core.Tests
dotnet publish src/AIRobot.Cli -c Release -r win-x64 -o dist/win-x64
```

CI (`.github/workflows/windows.yml`) runs on a real Windows runner. It runs the tests (including live PowerShell sessions), publishes both exes, smoke-tests the MCP handshake, and uploads `airobot.exe` as a build artifact.

## Layout

```
src/AIRobot.Core   platform-neutral: model, element finder, safety, shells, MCP server, tasks, skills (tested on any OS)
src/AIRobot.Win    Windows only: UI Automation (FlaUI/UIA3), SendInput, windows, launcher, capture, OCR, clipboard, approval dialog
src/AIRobot.Cli    airobot.exe: the mcp / doctor / do / run / install-claude commands
tests/             xUnit tests for the core, using a fake desktop
```

Logs: `%LOCALAPPDATA%\AIRobot\logs`. Skills: `%LOCALAPPDATA%\AIRobot\skills\*.json`.

## First-run test checklist

The Windows layer compiles and the core is unit-tested, but the UI parts have not yet run on a real PC. On the first Windows machine, check:

1. `airobot doctor`: every line ✓ (OCR may need a language pack).
2. `airobot state` with Notepad in front: Notepad's menu and text area are listed with ids.
3. Launching: `launch_application` works for Notepad, Settings, a Store app (Calculator), and an installed app (Chrome or VS Code).
4. Typing: `perform type` into Notepad works, including non-English text such as `héllo ✓ 你好`.
5. Menus: `perform menu ["File","Save as"]` opens the dialog. Typing a name into `"File name"`, then pressing `Save`, saves the file.
6. Keys: `perform key "ctrl+a"`, then `"delete"`.
7. Windows: `window focus`, `minimize`, `maximize`, `move`.
8. Shells: `powershell "Get-Date"`, and `terminal run "$x = 5"` followed by `terminal run "$x * 2"`, which should return 10.
9. Elevation: `powershell` with `elevated: true` shows UAC and returns output.
10. Approval: pressing a "Delete" button shows the approval dialog. Cancel must refuse.
11. Claude Desktop: after `install-claude` and a restart, the tools appear and "open Notepad and write a haiku" works.

When something fails, send the output of `airobot doctor` and the newest log file from `%LOCALAPPDATA%\AIRobot\logs`.
