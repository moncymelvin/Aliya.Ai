#!/bin/bash
#
# Acceptance item 1, the product test: "open Postman and execute the topmost API".
#
# This drives the user's own Postman with the user's own collection, and it really does send the
# request — that is what the test is. The request that goes out is whichever one is topmost in
# the first expanded collection; the robot decides which that is by looking, not by being told.
#
# Postman publishes a proper accessibility tree, so every step here is the structured tier: no
# OCR, no coordinates, no screenshots. The response is read back from Postman's own status
# element, which is the same thing a person reads.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

if [ ! -d "/Applications/Postman.app" ]; then
    echo "Postman is not installed on this machine — nothing to drive."
    echo "SKIPPED: install Postman to run the product acceptance test."
    exit 0
fi

DIR="$(mktemp -d /tmp/airobot-postman.XXXXXX)"
SOCKET="$DIR/control.sock"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    rm -rf "$DIR"
}
trap cleanup EXIT

"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/skills.sqlite" \
    --approval-timeout 30 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

python3 Scripts/postman-check.py "$SOCKET" || {
    echo; echo "daemon log:"; tail -30 "$DIR/daemon.log"; exit 1;
}
