#!/usr/bin/env bash
# Builds AIRobot for Windows from macOS or Linux: runs the core tests, then publishes
# self-contained airobot.exe files for x64 and ARM64 into dist/.
set -euo pipefail
cd "$(dirname "$0")"

if ! command -v dotnet >/dev/null 2>&1; then
  echo "The .NET 8 SDK is required: https://dotnet.microsoft.com/download/dotnet/8.0" >&2
  exit 1
fi

dotnet test tests/AIRobot.Core.Tests -c Release
for rid in win-x64 win-arm64; do
  dotnet publish src/AIRobot.Cli -c Release -r "$rid" -o "dist/$rid"
  rm -f "dist/$rid"/*.pdb
done
echo
echo "Built:"
ls -lh dist/*/airobot.exe
echo "Copy the exe for your PC's processor to the Windows machine and run: airobot.exe doctor"
