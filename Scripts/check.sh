#!/bin/bash
#
# The whole check: build, unit tests, and every real-machine acceptance script.
#
# Rebuilds from clean by default. SwiftPM's incremental build has been observed to keep stale
# object files after a stored property is added to a public type in RobotKit, which produces
# failures — and segfaults — that look like logic bugs and are not. Twenty seconds of rebuild is
# cheaper than an hour spent debugging a phantom.
set -uo pipefail
cd "$(dirname "$0")/.."

CLEAN=${CLEAN:-1}
FAILED=0

step() { printf "\n\033[1m== %s\033[0m\n" "$1"; }
check() { if [ "$1" -eq 0 ]; then printf "   \033[32mok\033[0m %s\n" "$2"; else printf "   \033[31mFAIL\033[0m %s\n" "$2"; FAILED=1; fi }

if [ "$CLEAN" = "1" ]; then
    step "clean"
    rm -rf .build/arm64-apple-macosx/debug
fi

# Every acceptance script starts a daemon and kills it again, but an interrupted run leaves one
# behind — and a dozen live capture clients was enough to make ScreenCaptureKit stop answering
# altogether. Start from a quiet machine.
pkill -f "airobotd --socket /tmp/airobot-" 2>/dev/null || true
# And the fixtures they drive. Every one of these is a capture client or a window in the way.
for fixture in target-game unknown-ui api-console opaque-window motion-window api-server.py; do
    pkill -f "$fixture" 2>/dev/null || true
done

step "build"
swift build >/dev/null 2>&1; check $? "debug"
swift build -c release >/dev/null 2>&1; check $? "release"

step "unit tests"
swift test >/tmp/airobot-check-tests.log 2>&1
check $? "$(grep -oE 'Test run with [0-9]+ tests in [0-9]+ suites' /tmp/airobot-check-tests.log | head -1)"
grep -E "✘ Test " /tmp/airobot-check-tests.log | head -5

step "acceptance (real daemons, real machine)"
for script in phase4-event-check safety-check terminal-check menu-check ocr-check realtime-check game-check browser-check editor-check simulator-check xcode-check recovery-check escalation-check postman-check api-console-check skills-check latency-check secrets-check app-check mcp-check; do
    [ -x "Scripts/$script.sh" ] || continue
    out=$("Scripts/$script.sh" 2>&1)
    if echo "$out" | grep -qiE "(ALL .*PASSED|WITHIN ITS LATENCY BUDGET)"; then check 0 "$script"; else check 1 "$script"; echo "$out" | tail -12; fi
done

step "performance"
out=$(Scripts/perception-benchmark.sh 2>&1)
if echo "$out" | grep -q "ALL MEASUREMENTS WITHIN BUDGET"; then check 0 "perception benchmark"; else check 1 "perception benchmark"; echo "$out" | tail -8; fi

printf "\n"
[ "$FAILED" -eq 0 ] && printf "\033[32mEVERYTHING PASSED\033[0m\n" || printf "\033[31mSOMETHING FAILED\033[0m\n"
exit $FAILED
