#!/bin/bash
#
# Phase 4 acceptance: event streaming against a *real* daemon.
#
# Not a `swift test` case, deliberately. Forcing a history overflow needs real application
# switches, and this script moves the frontmost application — acceptable for an operator running
# it knowingly, not for a unit test suite that should be invisible. It restores focus afterwards.
#
# Walks the twelve steps: subscribe, observe a real change, disconnect, change again, reconnect,
# replay, overflow history, verify the gap, re-snapshot, and confirm delivery resumes.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p4.XXXXXX)"
SOCKET="$DIR/control.sock"
FRONTMOST="$(osascript -e 'tell application "System Events" to name of first application process whose frontmost is true' 2>/dev/null || true)"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    [ -n "${UNATTENDED_PID:-}" ] && kill "$UNATTENDED_PID" 2>/dev/null || true
    [ -n "$FRONTMOST" ] && osascript -e "tell application \"$FRONTMOST\" to activate" >/dev/null 2>&1 || true
    rm -rf "$DIR"
}
trap cleanup EXIT

# A deliberately tiny history, so overflow needs a handful of switches rather than hundreds.
"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/daemon.sqlite" --history 6 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!

for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }
echo "[1] daemon started (pid $DAEMON_PID, history=6)"

# A second daemon, on the profile that permits unattended work. Steps 13 and 14 are about a task
# outliving the client that asked for it, and under the default profile a task that needs approval
# is correctly denied the moment there is nobody to ask — which is a different (and also correct)
# story, told against the first daemon.
UNATTENDED_SOCKET="$DIR/unattended.sock"
"$BINARY" --socket "$UNATTENDED_SOCKET" --lock "$DIR/unattended.lock" \
    --database "$DIR/unattended.sqlite" --profile trusted >"$DIR/unattended.log" 2>&1 &
UNATTENDED_PID=$!
for _ in $(seq 1 60); do [ -S "$UNATTENDED_SOCKET" ] && break; sleep 0.2; done
[ -S "$UNATTENDED_SOCKET" ] || { echo "second daemon did not start; see $DIR/unattended.log"; exit 1; }

python3 Scripts/phase4-event-check.py "$SOCKET" "$UNATTENDED_SOCKET"
