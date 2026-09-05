#!/bin/bash
#
# Phase 22 acceptance: the desktop client, checked by the robot itself.
#
# The claim being tested is the one the specification is most insistent about: a person watching
# the robot must be able to stop it without hunting. So the app is built, launched, and then read
# through the same accessibility tier the robot uses on any other application — Pause and Stop in
# the window, Emergency Stop in the menu with a keyboard shortcut.
#
# What this cannot check on a fresh machine is the app's own screens: an ad-hoc–signed bundle is a
# different TCC identity, so it shows its permission gate until somebody grants Accessibility to
# it in System Settings. That is stated rather than worked around.
set -euo pipefail
cd "$(dirname "$0")/.."

CLI=".build/release/airobot"
[ -x "$CLI" ] || { echo "build first: swift build -c release"; exit 1; }

cleanup() {
    osascript -e 'tell application "Aliya" to quit' >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "==> building the app bundle"
./Scripts/build-app.sh >/dev/null

# Quit any installed copy first: `open` on the same bundle id would merely activate it, and the
# check must exercise the build it just produced.
osascript -e 'tell application "Aliya" to quit' >/dev/null 2>&1 || true
pkill -f "Aliya.app/Contents/MacOS" 2>/dev/null || true
sleep 1
open build/Aliya.app
for _ in $(seq 1 40); do
    "$CLI" windows Aliya >/dev/null 2>&1 && break
    sleep 0.5
done

python3 Scripts/app-check.py "$CLI"
