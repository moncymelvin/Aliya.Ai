#!/bin/bash
#
# Phase 11 acceptance: a visual control loop with no model anywhere in it.
#
# The target is a game this repository draws: the playfield is Core Graphics and publishes nothing
# through accessibility, while the score is an ordinary label. The robot must therefore play from
# pixels, and the result is verified through a channel the vision path never touches.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p11.XXXXXX)"
SOCKET="$DIR/control.sock"
FRONTMOST="$(osascript -e 'tell application "System Events" to name of first application process whose frontmost is true' 2>/dev/null || true)"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    if [ -n "${GAME_PID:-}" ]; then kill "$GAME_PID" 2>/dev/null; wait "$GAME_PID" 2>/dev/null; fi
    [ -n "$FRONTMOST" ] && osascript -e "tell application \"$FRONTMOST\" to activate" >/dev/null 2>&1 || true
    rm -rf "$DIR"
}
trap cleanup EXIT

swiftc -O Scripts/support/target-game.swift -o "$DIR/target-game" 2>/dev/null

"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/daemon.sqlite" --approval-timeout 15 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

"$DIR/target-game" 120 90 >"$DIR/geometry.json" 2>/dev/null &
GAME_PID=$!
sleep 2
GEOMETRY="$(head -1 "$DIR/geometry.json")"
[ -n "$GEOMETRY" ] || { echo "the game did not report its geometry"; exit 1; }

python3 Scripts/game-check.py "$SOCKET" "$GEOMETRY" || {
    echo; echo "daemon log:"; tail -40 "$DIR/daemon.log"; exit 1;
}
