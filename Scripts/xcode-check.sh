#!/bin/bash
#
# Phase 15 acceptance: an Xcode project built, tested and run — without touching Xcode's UI.
#
# The fixture is generated rather than checked in, and it is a real iOS app with a real XCTest
# target whose tests really fail: a report that says "two tests failed, here and here" has to be
# checked against a project where exactly that is true.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }
[ -x /usr/bin/xcodebuild ] || { echo "xcodebuild not found"; exit 1; }
xcrun simctl help >/dev/null 2>&1 || { echo "simctl unavailable"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p15.XXXXXX)"
SOCKET="$DIR/control.sock"
PROJECT="$DIR/project"
BUNDLE="com.airobot.xcodefixture"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    xcrun simctl terminate booted "$BUNDLE" >/dev/null 2>&1 || true
    xcrun simctl uninstall booted "$BUNDLE" >/dev/null 2>&1 || true
    rm -rf "$DIR"
}
trap cleanup EXIT

mkdir -p "$PROJECT"
python3 Scripts/support/xcode-fixture.py "$PROJECT" >/dev/null

# A device has to be running before an iOS product can be launched on one. Booting from cold is
# the simulator's time, not the robot's, so it happens here rather than inside the checks.
if ! xcrun simctl list devices booted | grep -q "("; then
    DEVICE="$(xcrun simctl list devices available | grep -m1 -o '[0-9A-F-]\{36\}' || true)"
    [ -n "$DEVICE" ] || { echo "no simulator is available"; exit 1; }
    xcrun simctl boot "$DEVICE"
fi
open -a Simulator
sleep 2

"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/daemon.sqlite" --approval-timeout 20 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

python3 Scripts/xcode-check.py "$SOCKET" "$PROJECT" || {
    echo; echo "daemon log:"; tail -40 "$DIR/daemon.log"; exit 1;
}
