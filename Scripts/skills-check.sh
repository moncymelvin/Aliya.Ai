#!/bin/bash
#
# Phase 19 acceptance: the life of a learned skill.
#
# candidate → (two clean runs, deliberately started) → active → (a revision proves itself) →
# superseded. Against a real application, through the socket, with a real SQLite store.
#
# The rule the whole design rests on: an unproven skill is never selected automatically. A
# candidate runs only because a person asked for it by name.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p19.XXXXXX)"
SOCKET="$DIR/control.sock"
FIXTURE="$DIR/unknown-ui"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    [ -n "${FIXTURE_PID:-}" ] && kill "$FIXTURE_PID" 2>/dev/null || true
    rm -rf "$DIR"
}
trap cleanup EXIT

swiftc -O Scripts/support/unknown-ui.swift -o "$FIXTURE"
"$FIXTURE" >/dev/null 2>&1 &
FIXTURE_PID=$!
sleep 3

# A private store, so the check neither reads nor writes the skills this machine has learned.
"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --profile trusted \
    --database "$DIR/skills.sqlite" --approval-timeout 20 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

python3 Scripts/skills-check.py "$SOCKET" || {
    echo; echo "daemon log:"; tail -40 "$DIR/daemon.log"; exit 1;
}
