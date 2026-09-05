import Foundation
import Testing
@testable import RobotKit

/// Reading a test runner's output.
///
/// Every sample here is real output, captured from the runner it claims to be from. A parser
/// tested against invented output is a parser tested against the author's memory of the format.
@Suite("Reading test output")
struct TestReportTests {

    @Test("swift-testing failures come back with names, locations and messages")
    func swiftTesting() throws {
        let output = """
        ◇ Test "addition works" started.
        ✔ Test "addition works" passed after 0.001 seconds.
        ◇ Test "this one is wrong" started.
        ✘ Test "this one is wrong" recorded an issue at ThingTests.swift:5:43: Expectation failed: (add(2, 2) → 4) == 5
        ✘ Test "this one is wrong" failed after 0.001 seconds with 1 issue.
        ✘ Test "so is this" recorded an issue at ThingTests.swift:6:40: Expectation failed: (add(1, 1) → 2) == 3
        ✘ Test "so is this" failed after 0.001 seconds with 1 issue.
        ✘ Test run with 3 tests in 0 suites failed after 0.001 seconds with 2 issues.
        """
        let report = TestOutputParser.parse(
            command: "swift test", exitCode: 1,
            standardOutput: output, standardError: "", duration: 0.7
        )

        #expect(!report.succeeded)
        #expect(report.total == 3)
        #expect(report.failed == 2)
        #expect(report.failures.count == 2, "one test failing is one failure, not two lines")

        let first = try #require(report.failures.first { $0.name == "this one is wrong" })
        #expect(first.location == "ThingTests.swift:5")
        #expect(first.message.contains("Expectation failed"))
        // The run summary is not a test.
        #expect(!report.failures.contains { $0.name.contains("run with") })
    }

    @Test("A passing swift run reports the count and no failures")
    func swiftTestingPassing() {
        let report = TestOutputParser.parse(
            command: "swift test", exitCode: 0,
            standardOutput: "✔ Test run with 550 tests in 72 suites passed after 5.055 seconds.",
            standardError: "", duration: 9.5
        )
        #expect(report.succeeded)
        #expect(report.total == 550)
        #expect(report.failures.isEmpty)
        #expect(report.describedText == "550 test(s) passed")
    }

    @Test("XCTest failures are recognised too")
    func xctest() {
        let output = """
        Test Case '-[ThingTests testAddition]' started.
        Test Case '-[ThingTests testAddition]' failed (0.001 seconds).
        """
        let report = TestOutputParser.parse(
            command: "swift test", exitCode: 1,
            standardOutput: output, standardError: "", duration: 1
        )
        #expect(report.failures.count == 1)
        #expect(report.failures.first?.name.contains("testAddition") == true)
    }

    @Test("xcodebuild's XCTest output names the tests, the files and the messages")
    func xcodebuildTest() throws {
        let output = """
        Test Suite 'All tests' started at 2026-09-02 16:41:03.412.
        Test Case '-[FixtureTests.FixtureTests testAdditionIsWrong]' started.
        /tmp/xcfix/FixtureTests/FixtureTests.swift:10: error: -[FixtureTests.FixtureTests testAdditionIsWrong] : XCTAssertEqual failed: ("4") is not equal to ("5") - two plus two is not five
        Test Case '-[FixtureTests.FixtureTests testAdditionIsWrong]' failed (0.459 seconds).
        Test Case '-[FixtureTests.FixtureTests testAdditionWorks]' started.
        Test Case '-[FixtureTests.FixtureTests testAdditionWorks]' passed (0.001 seconds).
        Test Case '-[FixtureTests.FixtureTests testSubtractionIsWrong]' started.
        /tmp/xcfix/FixtureTests/FixtureTests.swift:14: error: -[FixtureTests.FixtureTests testSubtractionIsWrong] : XCTAssertEqual failed: ("4") is not equal to ("3")
        Test Case '-[FixtureTests.FixtureTests testSubtractionIsWrong]' failed (0.001 seconds).
        Test Suite 'FixtureTests' failed at 2026-09-02 16:41:03.874.
        	 Executed 3 tests, with 2 failures (0 unexpected) in 0.460 (0.462) seconds
        	 Executed 3 tests, with 2 failures (0 unexpected) in 0.460 (0.463) seconds
        """
        let report = TestOutputParser.parse(
            command: "xcodebuild test", exitCode: 65,
            standardOutput: output, standardError: "", duration: 24
        )

        #expect(report.succeeded == false)
        // The count line is repeated once per suite and once for the run: three lines, three tests.
        #expect(report.total == 3)
        #expect(report.failed == 2)
        #expect(report.failures.map(\.name) == [
            "FixtureTests.testAdditionIsWrong", "FixtureTests.testSubtractionIsWrong",
        ])
        let first = try #require(report.failures.first)
        #expect(first.location == "/tmp/xcfix/FixtureTests/FixtureTests.swift:10")
        #expect(first.message.hasPrefix("XCTAssertEqual failed"))
        #expect(first.message.contains("two plus two is not five"))
    }

    /// Several failed assertions in one test are one failing test, not several.
    @Test("repeated failures within one test are joined")
    func xcodebuildRepeatedFailures() throws {
        let output = """
        /tmp/T.swift:3: error: -[T testMany] : XCTAssertEqual failed: ("1") is not equal to ("2")
        /tmp/T.swift:4: error: -[T testMany] : XCTAssertTrue failed
        Test Case '-[T testMany]' failed (0.002 seconds).
        	 Executed 1 test, with 2 failures (0 unexpected) in 0.002 (0.003) seconds
        """
        let report = TestOutputParser.parse(
            command: "xcodebuild test", exitCode: 65,
            standardOutput: output, standardError: "", duration: 1
        )
        #expect(report.failures.count == 1)
        let failure = try #require(report.failures.first)
        #expect(failure.name == "T.testMany")
        #expect(failure.location == "/tmp/T.swift:3")
        #expect(failure.message.contains("XCTAssertEqual failed"))
        #expect(failure.message.contains("XCTAssertTrue failed"))
    }

    /// A passing run must not be read as a failing one, and "0 failures" must survive.
    @Test("a passing xcodebuild run reports no failures")
    func xcodebuildPasses() {
        let output = """
        Test Case '-[T testWorks]' started.
        Test Case '-[T testWorks]' passed (0.001 seconds).
        	 Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.002) seconds
        """
        let report = TestOutputParser.parse(
            command: "xcodebuild test", exitCode: 0,
            standardOutput: output, standardError: "", duration: 1
        )
        #expect(report.succeeded)
        #expect(report.total == 1)
        #expect(report.failed == 0)
        #expect(report.failures.isEmpty)
    }

    /// Xcode 16 runs swift-testing and XCTest in the same invocation. Both sets count.
    @Test("a mixed run adds the two runners together")
    func mixedRunners() {
        let output = """
        ✘ Test "modern one" recorded an issue at Modern.swift:5:43: Expectation failed: 1 == 2
        ✘ Test run with 2 tests in 1 suites failed after 0.1 seconds with 1 issue.
        Test Case '-[Legacy testOld]' failed (0.001 seconds).
        	 Executed 3 tests, with 1 failure (0 unexpected) in 0.002 (0.003) seconds
        """
        let report = TestOutputParser.parse(
            command: "xcodebuild test", exitCode: 65,
            standardOutput: output, standardError: "", duration: 1
        )
        #expect(report.total == 5)
        #expect(report.failed == 2)
        #expect(report.failures.map(\.name).sorted() == ["Legacy.testOld", "modern one"])
    }

    @Test("go test failures are recognised")
    func goTest() {
        let output = """
        --- FAIL: TestAddition (0.00s)
            thing_test.go:12: expected 4, got 5
        --- FAIL: TestOther (0.00s)
        FAIL
        """
        let report = TestOutputParser.parse(
            command: "go test ./...", exitCode: 1,
            standardOutput: output, standardError: "", duration: 2
        )
        #expect(report.failed == 2)
        #expect(report.failures.map(\.name) == ["TestAddition", "TestOther"])
    }

    @Test("jest counts are read from its summary")
    func jest() {
        let output = """
        Tests:       2 failed, 10 passed, 12 total
        Snapshots:   0 total
        """
        let report = TestOutputParser.parse(
            command: "npm test", exitCode: 1,
            standardOutput: output, standardError: "", duration: 3
        )
        #expect(report.total == 12)
        #expect(report.failed == 2)
    }

    @Test("pytest counts are read from its last line")
    func pytest() {
        let report = TestOutputParser.parse(
            command: "pytest -q", exitCode: 1,
            standardOutput: "2 failed, 10 passed in 1.23s", standardError: "", duration: 1.3
        )
        #expect(report.total == 12)
        #expect(report.failed == 2)
    }

    @Test("Unrecognised output is reported honestly rather than guessed at")
    func unrecognised() {
        // A wrong "0 failures" is far worse than "it failed, and here is what it said".
        let report = TestOutputParser.parse(
            command: "make test", exitCode: 2,
            standardOutput: "make: *** No rule to make target `test'.  Stop.",
            standardError: "", duration: 0.1
        )
        #expect(!report.succeeded)
        #expect(report.total == nil)
        #expect(report.failed == nil)
        #expect(report.failures.isEmpty)
        #expect(report.describedText.contains("exit 2"))
        #expect(report.output.contains("No rule to make target"))
    }
}
