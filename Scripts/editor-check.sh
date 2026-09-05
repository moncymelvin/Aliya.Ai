#!/bin/bash
#
# Phase 13 acceptance: "open my project and run the tests".
#
# Uses a throwaway Swift package with two deliberately failing tests, so the report has something
# specific to be right about. Opening goes through the editor's CLI and testing goes through the
# project's own tooling — neither touches the editor's UI.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
BINARY=".build/${CONFIG}/airobotd"
[ -x "$BINARY" ] || { echo "build first: swift build${CONFIG:+ -c $CONFIG}"; exit 1; }

DIR="$(mktemp -d /tmp/airobot-p13.XXXXXX)"
SOCKET="$DIR/control.sock"
PROJECT="$DIR/Fixture"

cleanup() {
    [ -n "${DAEMON_PID:-}" ] && kill "$DAEMON_PID" 2>/dev/null || true
    rm -rf "$DIR"
}
trap cleanup EXIT

mkdir -p "$PROJECT/Sources/Fixture" "$PROJECT/Tests/FixtureTests"
cat > "$PROJECT/Package.swift" <<'PKG'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "Fixture",
    targets: [
        .target(name: "Fixture"),
        .executableTarget(name: "FixtureTool", dependencies: ["Fixture"]),
        .testTarget(name: "FixtureTests", dependencies: ["Fixture"]),
    ]
)
PKG
echo 'public func add(_ a: Int, _ b: Int) -> Int { a + b }' > "$PROJECT/Sources/Fixture/Fixture.swift"
# An executable too, so "open my project and run it" has something to run.
mkdir -p "$PROJECT/Sources/FixtureTool"
cat > "$PROJECT/Sources/FixtureTool/main.swift" <<'TOOL'
import Fixture
print("fixture ran: 2 + 2 = \(add(2, 2))")
TOOL
cat > "$PROJECT/Tests/FixtureTests/FixtureTests.swift" <<'TESTS'
import Testing
@testable import Fixture

@Test("addition works") func addition() { #expect(add(2, 2) == 4) }
@Test("this one is wrong") func wrong() { #expect(add(2, 2) == 5) }
@Test("so is this") func alsoWrong() { #expect(add(1, 1) == 3) }
TESTS

"$BINARY" --socket "$SOCKET" --lock "$DIR/daemon.lock" --database "$DIR/daemon.sqlite" --approval-timeout 20 >"$DIR/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 60); do [ -S "$SOCKET" ] && break; sleep 0.2; done
[ -S "$SOCKET" ] || { echo "daemon did not start; see $DIR/daemon.log"; exit 1; }

python3 Scripts/editor-check.py "$SOCKET" "$PROJECT" || {
    echo; echo "daemon log:"; tail -40 "$DIR/daemon.log"; exit 1;
}
