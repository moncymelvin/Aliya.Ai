#!/bin/bash
#
# Phase 9 acceptance: local OCR against an application accessibility cannot describe.
#
# The target is a window that draws its text with Core Graphics and publishes nothing through
# accessibility — a canvas, a game, a custom-drawn UI. That is the case OCR exists for, and a
# window this repository draws itself is reproducible on any Mac.
#
# Preview showing a PNG used to serve here and no longer does: macOS now runs its own on-device
# image description and hands the text back through accessibility, so it is no longer opaque.
#
# Needs Screen Recording permission. Everything runs locally; no frame leaves the machine.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
CLI=".build/${CONFIG}/airobot"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p9.XXXXXX)"
SOCKET="$DIR/control.sock"

FRONTMOST="$(osascript -e 'tell application "System Events" to name of first application process whose frontmost is true' 2>/dev/null || true)"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    if [ -n "${TARGET_PID:-}" ]; then kill "$TARGET_PID" 2>/dev/null; wait "$TARGET_PID" 2>/dev/null; fi
    [ -n "$FRONTMOST" ] && osascript -e "tell application \"$FRONTMOST\" to activate" >/dev/null 2>&1 || true
    rm -rf "$DIR"
}
trap cleanup EXIT

swiftc -O Scripts/support/opaque-window.swift -o "$DIR/opaque-window" 2>/dev/null

"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/daemon.sqlite" --approval-timeout 15 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

"$DIR/opaque-window" 90 --labelled "Launch Sequence" "Confirm Payload" "Abort Mission" >/dev/null 2>&1 &
TARGET_PID=$!
sleep 2

AIROBOT="$CLI" python3 Scripts/ocr-check.py "$SOCKET" || {
    echo; echo "daemon log:"; tail -40 "$DIR/daemon.log"; exit 1;
}
