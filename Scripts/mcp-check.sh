#!/bin/bash
#
# Acceptance: the MCP layer, end to end, against a real daemon.
#
# Claude Desktop launches `airobot-mcp` over stdio and speaks JSON-RPC. This drives the same
# binary the same way — a real MCP session over a pipe — while a real `airobotd` runs behind it.
# What it proves is that the adapter is a thin, honest bridge: tools discovered, a real action
# carried out through the daemon, a task started that outlives the connection, and the safety
# boundary intact (no approval capability, no external reasoning).
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
DAEMON=".build/${CONFIG}/airobotd"
MCP=".build/${CONFIG}/airobot-mcp"
[ -x "$DAEMON" ] || { echo "build first: swift build -c $CONFIG"; exit 1; }
[ -x "$MCP" ] || { echo "build first: swift build -c $CONFIG"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-mcp.XXXXXX)"
SOCKET="$DIR/control.sock"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    osascript -e 'tell application "Calculator" to quit' >/dev/null 2>&1 || true
    rm -rf "$DIR"
}
trap cleanup EXIT

"$DAEMON" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/skills.sqlite" \
    --profile trusted --approval-timeout 10 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

python3 Scripts/mcp-check.py "$MCP" "$SOCKET" || {
    echo; echo "daemon log:"; tail -20 "$DIR/daemon.log"; exit 1;
}
