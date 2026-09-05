#!/bin/bash
#
# Phase 7 acceptance: persistent shell sessions against a real daemon.
#
# A session's whole reason to exist is the state between commands, and that cannot be shown from
# inside one process that also owns the shell. Everything here is real: a real `airobotd`, a real
# `forkpty`, the machine's own zsh configuration, and the real safety floor in the way.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p7.XXXXXX)"
SOCKET="$DIR/control.sock"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    rm -rf "$DIR"
}
trap cleanup EXIT

"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/daemon.sqlite" >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!

for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

python3 Scripts/terminal-check.py "$SOCKET" || {
    echo; echo "daemon log:"; tail -40 "$DIR/daemon.log"; exit 1;
}
