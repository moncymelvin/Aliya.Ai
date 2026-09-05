#!/bin/bash
#
# Safety acceptance: approval inversion (phase 5) and the access profile plus safety floor
# (phase 6), against a real daemon.
#
# Not a `swift test` case: this runs a real robot, with the real command guard and the real
# action engine, and the point is that the approval question travels out of the daemon over a
# real socket to a client written in another language. A Swift mock of both ends would prove
# only that Swift agrees with itself.
#
# The commands it runs are deliberately inert (`/usr/bin/true`), except the one that must be
# refused (`rm -rf /`), which is refused by the guard and never executed.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p5.XXXXXX)"
SOCKET="$DIR/control.sock"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    rm -rf "$DIR"
}
trap cleanup EXIT

# A short approval deadline, so the "nobody answered" case takes seconds rather than half a
# minute. It is the same code path either way — only the number differs.
"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/daemon.sqlite" --approval-timeout 3 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!

for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

python3 Scripts/safety-check.py "$SOCKET" || {
    echo; echo "daemon log:"; tail -40 "$DIR/daemon.log"; exit 1;
}

# Second daemon, second profile. The read-only profile is the one a person should try first, and
# "it refuses to change anything" is a claim worth checking against a running daemon rather than
# against a unit test's idea of one.
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
RO_SOCKET="$DIR/read-only.sock"
"$BINARY" --socket "$RO_SOCKET" --lock "$DIR/read-only.lock" --database "$DIR/read-only.sqlite" --profile read-only \
    --approval-timeout 3 >"$DIR/read-only.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$RO_SOCKET" ] && break; sleep 0.2; done
[ -S "$RO_SOCKET" ] || { echo "read-only daemon did not start; see $DIR/read-only.log"; exit 1; }

echo
python3 Scripts/safety-check.py "$RO_SOCKET" read-only || {
    echo; echo "daemon log:"; tail -40 "$DIR/read-only.log"; exit 1;
}

# Third daemon, with a deliberately tight profile read from a file. The rate limit and the
# breaker are numbers; the only way to know they are wired to anything is to hit them.
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
cat > "$DIR/tight.json" <<'JSON'
{
  "name": "tight",
  "autoApproveUpTo": "low",
  "allowsShellCommands": true,
  "rateLimit": { "actionsPerMinute": 100, "riskyActionsPerMinute": 6 },
  "circuitBreaker": { "failureThreshold": 2, "cooldownSeconds": 60 }
}
JSON
FLOOR_SOCKET="$DIR/floor.sock"
"$BINARY" --socket "$FLOOR_SOCKET" --lock "$DIR/floor.lock" --database "$DIR/floor.sqlite" --profile-file "$DIR/tight.json" \
    --approval-timeout 3 >"$DIR/floor.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$FLOOR_SOCKET" ] && break; sleep 0.2; done
[ -S "$FLOOR_SOCKET" ] || { echo "tight daemon did not start; see $DIR/floor.log"; exit 1; }

echo
python3 Scripts/safety-check.py "$FLOOR_SOCKET" floor || {
    echo; echo "daemon log:"; tail -40 "$DIR/floor.log"; exit 1;
}
