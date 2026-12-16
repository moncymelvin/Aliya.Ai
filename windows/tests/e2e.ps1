# End-to-end test: drives real Windows apps through airobot.exe, the same way Claude does over MCP.
# Needs an interactive desktop (a normal PC, or a GitHub Windows runner).
#   pwsh windows/tests/e2e.ps1 windows/dist/win-x64/airobot.exe
param([Parameter(Mandatory)][string]$Exe, [string]$OutDir = "$env:TEMP\airobot-e2e")

$ErrorActionPreference = "Continue"
$Exe = (Resolve-Path $Exe).Path
New-Item -ItemType Directory -Force $OutDir | Out-Null
$saved = Join-Path $OutDir "airobot-e2e.txt"
Remove-Item $saved -ErrorAction SilentlyContinue
$script:failures = @()
$script:passes = 0

function J([hashtable]$h) { $h | ConvertTo-Json -Compress -Depth 5 }

function Step([string]$Name, [string[]]$CliArgs, [string]$Expect = "", [switch]$ExpectFail) {
    $out = & $Exe @CliArgs "--profile" "full" "--allow-screenshots" 2>&1 | Out-String
    $code = $LASTEXITCODE
    $codeOk = if ($ExpectFail) { $code -ne 0 } else { $code -eq 0 }
    $textOk = (-not $Expect) -or ($out -match $Expect)
    if ($codeOk -and $textOk) { $script:passes++; Write-Host "PASS  $Name" -ForegroundColor Green }
    else { $script:failures += $Name; Write-Host "FAIL  $Name (exit $code; expected /$Expect/)" -ForegroundColor Red }
    Write-Host (($out.Trim() -split "`r?`n" | Select-Object -First 25 | ForEach-Object { "      $_" }) -join "`n")
    return $out
}

function Do-Tool([string]$Name, [string]$Tool, [hashtable]$ToolArgs, [string]$Expect = "", [switch]$ExpectFail) {
    Step $Name @("do", $Tool, (J $ToolArgs)) $Expect -ExpectFail:$ExpectFail
}

Get-Process notepad -ErrorAction SilentlyContinue | Stop-Process -Force

# --- perception and launching ---
Do-Tool "launch Notepad" launch_application @{ application = "Notepad" } "Notepad" | Out-Null
Start-Sleep 1
Do-Tool "window list shows Notepad" window @{ operation = "list" } "(?i)notepad" | Out-Null
Do-Tool "computer_state reads Notepad's controls" computer_state @{ application = "notepad" } "(?i)(edit|document)" | Out-Null
Do-Tool "find the text area" find @{ query = "text editor"; application = "notepad" } "(?i)(edit|document)" | Out-Null

# --- typing (Unicode) and verification by reading back ---
Do-Tool "type at the keyboard focus" perform @{ action = "type"; text = "Hello from AIRobot ✓ héllo 你好" } "typed" | Out-Null
Do-Tool "typed text is visible in the field" computer_state @{ application = "notepad"; detail = $true } "Hello from AIRobot" | Out-Null
Do-Tool "replace the field's text by name" perform @{ action = "type"; target = "text editor"; text = "Replaced by AIRobot"; application = "notepad" } "(?i)(verified|typed)" | Out-Null
Do-Tool "field now holds the replacement" computer_state @{ application = "notepad"; detail = $true } "Replaced by AIRobot" | Out-Null

# --- keys and menus ---
Do-Tool "key chord ctrl+end" perform @{ action = "key"; chord = "ctrl+end" } "pressed" | Out-Null
Do-Tool "menu Edit > Time/Date" perform @{ action = "menu"; path = @("Edit", "Time/Date"); application = "notepad" } "(?i)chose" | Out-Null
Do-Tool "menu inserted the date" computer_state @{ application = "notepad"; detail = $true } "20\d\d" | Out-Null

# --- a dialog: File > Save As, fill the name, press Save ---
Do-Tool "menu File > Save As" perform @{ action = "menu"; path = @("File", "Save As"); application = "notepad" } "(?i)chose" | Out-Null
Do-Tool "wait for the Save As dialog" wait_for @{ element = "File name"; timeout_seconds = 15 } "(?i)condition met" | Out-Null
Do-Tool "type the file name into the dialog" perform @{ action = "type"; target = "File name"; text = $saved } "(?i)(set|typed)" | Out-Null
Do-Tool "press Save" perform @{ action = "press"; target = "Save button" } "(?i)(invoked|clicked)" | Out-Null
Start-Sleep 2
Step "Notepad actually wrote the file" @("ps", "Get-Content -LiteralPath '$saved' -Raw") "Replaced by AIRobot" | Out-Null

# --- windows ---
Do-Tool "maximize Notepad" window @{ operation = "maximize"; target = "notepad" } "maximized" | Out-Null
Do-Tool "restore Notepad" window @{ operation = "restore"; target = "notepad" } "restored" | Out-Null
Do-Tool "move and resize Notepad" window @{ operation = "move"; target = "notepad"; x = 100; y = 100; width = 900; height = 600 } "now at" | Out-Null

# --- pixels ---
Do-Tool "OCR reads Notepad's text" read_screen @{ region = "100,100,900,600" } "(?i)replaced" | Out-Null
$shot = Step "screenshot" @("do", "screenshot", (J @{ region = "screen" })) "image saved to"
if ($shot -match "image saved to (.+\.png)") { Copy-Item $Matches[1].Trim().TrimEnd(')') (Join-Path $OutDir "screenshot.png") -ErrorAction SilentlyContinue }

# --- clipboard, processes, system ---
Do-Tool "set the clipboard" clipboard @{ operation = "set"; text = "clip ✓ 42" } "clipboard" | Out-Null
Do-Tool "read the clipboard" clipboard @{ operation = "get" } "clip ✓ 42" | Out-Null
Do-Tool "list processes" process @{ operation = "list"; filter = "notepad" } "(?i)notepad" | Out-Null
Do-Tool "system info" system_info @{} "(?i)windows" | Out-Null

# --- shells ---
Do-Tool "PowerShell with exit code" powershell @{ command = "Write-Output 'out'; exit 3" } "\[exit 3" | Out-Null
Do-Tool "cmd shell" powershell @{ command = "echo hello from cmd"; shell = "cmd" } "hello from cmd" | Out-Null
Do-Tool "pwsh shell" powershell @{ command = '$PSVersionTable.PSVersion.Major'; shell = "pwsh" } "\b7\b" | Out-Null

# --- safety ---
Do-Tool "safety floor refuses Format-Volume" powershell @{ command = "Format-Volume -DriveLetter Z" } "Refused" -ExpectFail | Out-Null
Do-Tool "safety floor refuses typed destructive text" perform @{ action = "type"; text = "vssadmin delete shadows /all" } "Refused" -ExpectFail | Out-Null
Do-Tool "core processes are never killed" process @{ operation = "kill"; target = "csrss" } "Refused" -ExpectFail | Out-Null

# --- tasks ---
Step "task runner: multi-step goal" @("run", "switch to Notepad, then press ctrl+end, then type ' (task ran)'") "(?i)completed" | Out-Null

# --- close cleanly ---
Do-Tool "close Notepad" window @{ operation = "close"; target = "notepad" } "(?i)(closed|asked)" | Out-Null
Start-Sleep 1
if (Get-Process notepad -ErrorAction SilentlyContinue) {
    # The task above edited the document after saving, so Notepad may ask about unsaved changes.
    Do-Tool "answer the save prompt" perform @{ action = "press"; target = "Don't Save" } "(?i)(invoked|clicked)" | Out-Null
    Start-Sleep 1
}
Get-Process notepad -ErrorAction SilentlyContinue | Stop-Process -Force

Write-Host ""
Write-Host "$($script:passes) passed, $($script:failures.Count) failed"
if ($script:failures.Count) { $script:failures | ForEach-Object { Write-Host "  failed: $_" -ForegroundColor Red }; exit 1 }
