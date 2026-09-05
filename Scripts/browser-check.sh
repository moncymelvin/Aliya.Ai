#!/bin/bash
#
# Phase 12 acceptance: structured browser control.
#
# Drives whichever supported browser is running, through the browser's own scripting interface.
# No listening socket is opened and no extension is installed. Page access needs a permission the
# user grants once from a menu; without it this reports exactly that and checks that the robot
# degrades honestly rather than guessing.
#
# Opens and closes two tabs on example.com / example.org.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p12.XXXXXX)"
SOCKET="$DIR/control.sock"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    rm -rf "$DIR"
}
trap cleanup EXIT

"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/daemon.sqlite" --approval-timeout 15 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

python3 Scripts/browser-check.py "$SOCKET" || {
    echo; echo "daemon log:"; tail -40 "$DIR/daemon.log"; exit 1;
}
