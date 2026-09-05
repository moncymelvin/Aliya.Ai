#!/bin/bash
#
# Phase 10 acceptance: local realtime perception, measured against ground truth.
#
# A benchmark that watches "whatever is on screen" can only report that it produced numbers. This
# opens a window with a square moving at a *known* speed, so the measurement can be checked: if
# the pipeline says 300 points per second and the square is moving at 300 points per second, then
# capture, downscaling, detection, the buffer-to-screen coordinate conversion and the tracker are
# all right. If any one of them is wrong, the number is wrong.
#
# Everything is local. No frame leaves this machine, and this module cannot reach a network:
# `RobotRealtime` does not depend on `RobotReasoning`.
set -uo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
CLI=".build/${CONFIG}/airobot"
[ -x "$CLI" ] || { echo "build first: swift build -c $CONFIG"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p10.XXXXXX)"
FRONTMOST="$(osascript -e 'tell application "System Events" to name of first application process whose frontmost is true' 2>/dev/null || true)"

cleanup() {
    [ -n "${MOTION_PID:-}" ] && kill "$MOTION_PID" 2>/dev/null || true
    [ -n "$FRONTMOST" ] && osascript -e "tell application \"$FRONTMOST\" to activate" >/dev/null 2>&1 || true
    rm -rf "$DIR"
}
trap cleanup EXIT

swiftc -O Scripts/support/motion-window.swift -o "$DIR/motion-window" 2>/dev/null

FAILED=0
run_case() {
    local fps="$1" speed="$2"
    "$DIR/motion-window" 12 "$speed" >"$DIR/target-$fps-$speed.json" 2>/dev/null &
    MOTION_PID=$!
    sleep 1.6
    "$CLI" realtime --fps "$fps" --seconds 4 --track bright --json > "$DIR/report-$fps-$speed.json" 2>/dev/null
    kill "$MOTION_PID" 2>/dev/null || true
    wait "$MOTION_PID" 2>/dev/null || true
    MOTION_PID=""

    python3 Scripts/realtime-check.py "$DIR/report-$fps-$speed.json" "$fps" "$speed" || FAILED=1
}

echo "=============================================================================="
echo "Phase 10 — local realtime perception"
echo "=============================================================================="

run_case 15 200
run_case 30 300
run_case 60 500

echo
echo "=============================================================================="
if [ "$FAILED" -eq 0 ]; then
    echo "ALL REALTIME CHECKS PASSED"
else
    echo "SOME REALTIME CHECKS FAILED"
fi
exit $FAILED
