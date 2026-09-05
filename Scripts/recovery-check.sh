#!/bin/bash
#
# Phase 16 acceptance: verification and recovery.
#
# Three claims, each against a real daemon on the real machine:
#   1. a step is verified against the world, not against the executor's own report;
#   2. a failure is classified, retried a bounded number of times, and then stops;
#   3. a refusal — a person's no, a safety rule — is never retried.
#
# Calculator is the fixture application: it has no documents, so launching and quitting it cannot
# destroy anyone's work.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p16.XXXXXX)"
SOCKET="$DIR/control.sock"
RO_SOCKET="$DIR/read-only.sock"

cleanup() {
    for pid in ${DAEMON_PID:-} ${RO_PID:-}; do kill "$pid" 2>/dev/null || true; done
    osascript -e 'tell application "Calculator" to quit' >/dev/null 2>&1 || true
    rm -rf "$DIR"
}
trap cleanup EXIT

osascript -e 'tell application "Calculator" to quit' >/dev/null 2>&1 || true

"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/daemon.sqlite" --approval-timeout 20 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!
# A second daemon under the read-only profile, for the refusal case. A refusal has to be shown
# against a profile that really refuses, not against a mock that says it would.
"$BINARY" --socket "$RO_SOCKET" --lock "$DIR/read-only.lock" --database "$DIR/read-only.sqlite" --profile read-only \
    --approval-timeout 5 >"$DIR/read-only.log" 2>&1 &
RO_PID=$!

for _ in $(seq 1 60); do [ -S "$SOCKET" ] && [ -S "$RO_SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }
[ -S "$RO_SOCKET" ] || { echo "read-only daemon did not start; see $DIR/read-only.log"; exit 1; }

python3 Scripts/recovery-check.py "$SOCKET" "$RO_SOCKET" || {
    echo; echo "daemon log:"; tail -40 "$DIR/daemon.log"; exit 1;
}
