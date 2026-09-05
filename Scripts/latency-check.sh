#!/bin/bash
#
# Phase 20: the latency budget, measured across every layer at once.
#
# `perception-benchmark.sh` measures perception through the CLI, including process start.
# This measures the *daemon* path a real client uses — transport, dispatch, perception, finding,
# acting, reading the screen — and holds each layer to its own budget, so a regression can be
# attributed to the layer that caused it rather than to "the robot got slower".
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build -c $CONFIG"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p20.XXXXXX)"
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

"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --profile trusted \
    --database "$DIR/skills.sqlite" --approval-timeout 10 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }
# The first observation of a machine warms every cache in the system; measuring it would measure
# the cold start, which is a different question.
sleep 2

python3 Scripts/latency-check.py "$SOCKET" || {
    echo; echo "daemon log:"; tail -30 "$DIR/daemon.log"; exit 1;
}
