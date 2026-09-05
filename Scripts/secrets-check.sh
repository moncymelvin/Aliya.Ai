#!/bin/bash
#
# Acceptance item 15: an inherited secret reaches neither a child process, nor the log, nor
# anything that would be sent to a reasoning provider.
#
# The daemon is started with a credential-shaped variable in its environment — a synthetic one,
# generated here and never written down anywhere — and then asked to do the things that would
# leak it. Nothing in this script, in the repository, or in any log it produces contains a real
# secret.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-secrets.XXXXXX)"
SOCKET="$DIR/control.sock"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    rm -rf "$DIR"
}
trap cleanup EXIT

# Synthetic, unique per run, and shaped like the real thing so the redactor has to earn it.
SECRET="figd_$(python3 -c 'import secrets; print(secrets.token_urlsafe(30)[:40])')"
export FIGMA_ACCESS_TOKEN="$SECRET"
export AIROBOT_TEST_API_KEY="$SECRET"

# The daemon inherits this environment, exactly as it would from a login shell that exported a
# token in `.zshrc`.
"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/skills.sqlite" \
    --profile trusted --approval-timeout 15 --verbose >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

python3 Scripts/secrets-check.py "$SOCKET" "$SECRET" "$DIR/daemon.log" || {
    echo; echo "daemon log (redacted by construction):"; tail -20 "$DIR/daemon.log"; exit 1;
}
