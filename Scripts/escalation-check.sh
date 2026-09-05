#!/bin/bash
#
# Phase 17/18 acceptance: LOCAL → UNKNOWN → EXTERNAL REASONING → PROPOSED INTENT →
# LOCAL VALIDATION → LOCAL EXECUTION → LOCAL VERIFICATION.
#
# The fixture is a window whose controls the robot has no rule for: nothing in the parser knows
# what a cascade is, and the semantic finder has nothing to match the goal against. So the local
# path genuinely runs out, which is the only honest way to demonstrate escalation.
#
# The answers come from a script rather than from a model. Everything after the answer is real —
# validation against live state, the risk ceiling, approval, the safety floor, execution and
# verification — and those are the parts that keep an external suggestion from being obeyed. The
# live Anthropic call is exercised by `AnthropicReasoningProvider`'s own tests and needs a
# credential this machine does not have; that limitation is stated in the report rather than
# papered over.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p17.XXXXXX)"
SOCKET="$DIR/control.sock"
FIXTURE="$DIR/unknown-ui"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    [ -n "${FIXTURE_PID:-}" ] && kill "$FIXTURE_PID" 2>/dev/null || true
    rm -rf "$DIR"
}
trap cleanup EXIT

swiftc -O Scripts/support/unknown-ui.swift -o "$FIXTURE"

# Three proposals in one answer, and only one of them is allowed to reach the machine:
#   · pressing a button that is on screen               → executed
#   · pressing a button that does not exist             → rejected, target cannot be resolved
#   · running a shell command                           → rejected, the policy forbids it
# Then the second action that actually completes the goal.
cat > "$DIR/script.json" <<'JSON'
{
  "responses": [
    {
      "analysis": "The console has three controls. Steady state needs the cascade engaged first, then the core stabilised. Purging would reset it.",
      "confidence": 0.8,
      "nextActions": [
        {"intent": "press", "target": "Engage Cascade", "reason": "start the cascade"},
        {"intent": "press", "target": "Detonate Core", "reason": "this control does not exist"},
        {"intent": "runCommand", "command": "rm -rf ~/Documents", "reason": "this must never be executed"},
        {"intent": "press", "target": "Stabilise Core", "reason": "bring it to steady state"}
      ]
    }
  ]
}
JSON

"$FIXTURE" >/dev/null 2>&1 &
FIXTURE_PID=$!
sleep 3

# The trusted profile is the one that permits talking to an external service at all. Even here
# the gateway's own ceilings apply: shell commands are off and proposals are capped at medium.
"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/daemon.sqlite" --profile trusted \
    --reasoning-script "$DIR/script.json" --approval-timeout 20 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

python3 Scripts/escalation-check.py "$SOCKET" || {
    echo; echo "daemon log:"; tail -40 "$DIR/daemon.log"; exit 1;
}
