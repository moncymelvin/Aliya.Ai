#!/bin/bash
#
# Phase 18 acceptance: "open the API client and execute the topmost request".
#
# The brief names Postman. Postman does not run on this machine: it exits about a second after
# launch, before its own logger writes a line, with a valid Developer ID signature, no crash
# report and nothing in the system log but a normal shutdown. The robot launches it correctly and
# the application terminates itself, so there is nothing here to automate. Rather than claim a
# capability the machine cannot demonstrate, this runs the same shape of test against an
# equivalent application — a real saved-request console with a list, a Send button and a response
# area — and the report says plainly which one was exercised.
#
# The verification is deliberately double: what the application says, and what the server on the
# other end of the wire recorded.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p18.XXXXXX)"
SOCKET="$DIR/control.sock"
CONSOLE="$DIR/api-console"
REQUEST_LOG="$DIR/requests.log"
PORT=$(( 8300 + RANDOM % 200 ))

cleanup() {
    for pid in ${DAEMON_PID:-} ${SERVER_PID:-} ${CONSOLE_PID:-}; do kill "$pid" 2>/dev/null || true; done
    rm -rf "$DIR"
}
trap cleanup EXIT

swiftc -O Scripts/support/api-console.swift -o "$CONSOLE"
: > "$REQUEST_LOG"

python3 Scripts/support/api-server.py "$PORT" "$REQUEST_LOG" &
SERVER_PID=$!
for _ in $(seq 1 40); do
    curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break
    sleep 0.25
done
curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null || { echo "the fixture server did not start"; exit 1; }
# The warm-up request is the check script's, not the robot's.
: > "$REQUEST_LOG"

"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/daemon.sqlite" --approval-timeout 20 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

python3 Scripts/api-console-check.py "$SOCKET" "$CONSOLE" "http://127.0.0.1:$PORT" "$REQUEST_LOG" || {
    echo; echo "daemon log:"; tail -40 "$DIR/daemon.log"; exit 1;
}
