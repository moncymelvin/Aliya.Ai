# Builds AIRobot for Windows: runs the tests, then publishes self-contained airobot.exe files
# for x64 and ARM64 into dist\. Add -Install to register the x64 build with Claude Desktop.
param([switch]$Install, [string]$AccessProfile = "trusted")
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) {
    throw "The .NET 8 SDK is required: winget install Microsoft.DotNet.SDK.8"
}

dotnet test tests/AIRobot.Core.Tests -c Release
if ($LASTEXITCODE) { exit $LASTEXITCODE }
foreach ($rid in "win-x64", "win-arm64") {
    dotnet publish src/AIRobot.Cli -c Release -r $rid -o "dist/$rid"
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
    Remove-Item "dist/$rid/*.pdb" -ErrorAction SilentlyContinue
}
Get-ChildItem dist/*/airobot.exe | Format-Table FullName, @{ n = "MB"; e = { [math]::Round($_.Length / 1MB, 1) } }

$arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "win-arm64" } else { "win-x64" }
& "dist/$arch/airobot.exe" doctor
if ($Install) { & "dist/$arch/airobot.exe" install-claude --profile $AccessProfile }
