#!/bin/bash
#
# Phase 14 acceptance: "launch my iOS application and test onboarding."
#
# Two halves, and the split is the point. Getting the app onto a device and running is simctl:
# deterministic, exit-coded, invisible. Using the app once it is running is the ordinary
# accessibility tier, because the Simulator forwards the simulated app's accessibility tree to the
# host — an iOS button is pressed exactly the way a Mac button is.
#
# The fixture is a real three-screen iOS app, built here from source so the check is not at the
# mercy of whatever happens to be installed.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

command -v xcrun >/dev/null || { echo "xcrun not found — Xcode command line tools are required"; exit 1; }
xcrun simctl help >/dev/null 2>&1 || { echo "simctl unavailable — install the iOS simulator runtime"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p14.XXXXXX)"
SOCKET="$DIR/control.sock"
APP="$DIR/Onboarding.app"
BUNDLE="com.airobot.onboarding"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    xcrun simctl terminate booted "$BUNDLE" >/dev/null 2>&1 || true
    xcrun simctl uninstall booted "$BUNDLE" >/dev/null 2>&1 || true
    rm -rf "$DIR"
}
trap cleanup EXIT

echo "building the iOS fixture…"
mkdir -p "$APP"
cp Scripts/support/onboarding/Info.plist "$APP/Info.plist"
xcrun -sdk iphonesimulator swiftc -parse-as-library \
    -target arm64-apple-ios16.0-simulator \
    -o "$APP/Onboarding" Scripts/support/onboarding/Onboarding.swift

# A device has to be running before anything can be installed on it, and booting one from cold
# takes long enough that doing it inside the timed section would measure the simulator, not the
# robot. The robot's own boot path is exercised separately, against the device it finds.
if ! xcrun simctl list devices booted | grep -q "("; then
    DEVICE="$(xcrun simctl list devices available | grep -m1 -o 'iPhone [^(]*(\([0-9A-F-]\{36\}\))' | grep -o '[0-9A-F-]\{36\}' || true)"
    [ -n "$DEVICE" ] || { echo "no iPhone simulator is available"; exit 1; }
    xcrun simctl boot "$DEVICE"
fi
open -a Simulator
sleep 3

"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/daemon.sqlite" --approval-timeout 20 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

python3 Scripts/simulator-check.py "$SOCKET" "$APP" || {
    echo; echo "daemon log:"; tail -40 "$DIR/daemon.log"; exit 1;
}
