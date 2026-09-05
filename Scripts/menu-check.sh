#!/bin/bash
#
# Phase 8 acceptance: menu traversal against a real daemon and a real application.
#
# Finder is the target: always running, stable menus, and the action this performs — open a new
# window, then close it — is visible, verifiable and undone before the script exits.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p8.XXXXXX)"
SOCKET="$DIR/control.sock"
FRONTMOST="$(osascript -e 'tell application "System Events" to name of first application process whose frontmost is true' 2>/dev/null || true)"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    [ -n "$FRONTMOST" ] && osascript -e "tell application \"$FRONTMOST\" to activate" >/dev/null 2>&1 || true
    rm -rf "$DIR"
}
trap cleanup EXIT

"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/daemon.sqlite" --approval-timeout 10 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!

for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

python3 Scripts/menu-check.py "$SOCKET" || {
    echo; echo "daemon log:"; tail -40 "$DIR/daemon.log"; exit 1;
}
