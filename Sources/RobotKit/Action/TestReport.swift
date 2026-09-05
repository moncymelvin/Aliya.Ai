import Foundation

/// One test that failed, as the runner described it.
public struct TestFailure: Sendable, Hashable, Codable {
    public var name: String
    /// Where it failed, when the runner said: `Tests/Foo.swift:42`.
    public var location: String?
    /// The runner's own message, trimmed.
    public var message: String

    public init(name: String, location: String? = nil, message: String = "") {
        self.name = name
        self.location = location
        self.message = message
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            name: try container.decode(String.self, forKey: .name, default: ""),
            location: try container.decodeIfPresent(String.self, forKey: .location),
            message: try container.decode(String.self, forKey: .message, default: "")
        )
    }

    public var describedText: String {
        location.map { "\(name) (\($0))" } ?? name
    }
}

/// What happened when the tests ran.
///
/// "Run the tests and report failures" is a request about the *failures*, not about the output.
/// A wall of console text is not a report: something has to read it and say which tests failed
/// and where. That reading is deterministic — every runner announces failures in a documented
/// shape — so it is done here, locally, and never by asking a model to summarise a log.
public struct TestReport: Sendable, Hashable, Codable {
    public var command: String
    public var succeeded: Bool
    public var exitCode: Int32
    public var total: Int?
    public var failed: Int?
    public var failures: [TestFailure]
    public var durationSeconds: Double
    /// The tail of the runner's output, for a person who wants to look.
    public var output: String

    public init(
        command: String,
        succeeded: Bool,
        exitCode: Int32 = 0,
        total: Int? = nil,
        failed: Int? = nil,
        failures: [TestFailure] = [],
        durationSeconds: Double = 0,
        output: String = ""
    ) {
        self.command = command
        self.succeeded = succeeded
        self.exitCode = exitCode
        self.total = total
        self.failed = failed
        self.failures = failures
        self.durationSeconds = durationSeconds
        self.output = output
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            command: try container.decode(String.self, forKey: .command, default: ""),
            succeeded: try container.decode(Bool.self, forKey: .succeeded, default: false),
            exitCode: try container.decode(Int32.self, forKey: .exitCode, default: 0),
            total: try container.decodeIfPresent(Int.self, forKey: .total),
            failed: try container.decodeIfPresent(Int.self, forKey: .failed),
            failures: try container.decode([TestFailure].self, forKey: .failures, default: []),
            durationSeconds: try container.decode(Double.self, forKey: .durationSeconds, default: 0),
            output: try container.decode(String.self, forKey: .output, default: "")
        )
    }

    public var describedText: String {
        if succeeded {
            return total.map { "\($0) test(s) passed" } ?? "tests passed"
        }
        let count = failed ?? failures.count
        return count > 0 ? "\(count) test(s) failed" : "the test run failed (exit \(exitCode))"
    }
}

/// Reads a test runner's output.
///
/// One parser per runner, matched on the shapes each one documents. Deliberately conservative:
/// when it cannot tell, it reports the exit code and the output rather than inventing a count.
/// A wrong "0 failures" is far worse than an honest "it failed and here is what it said".
public enum TestOutputParser {

    public static func parse(
        command: String,
        exitCode: Int32,
        standardOutput: String,
        standardError: String,
        duration: Double
    ) -> TestReport {
        let combined = standardOutput + "\n" + standardError
        var report = TestReport(
            command: command,
            succeeded: exitCode == 0,
            exitCode: exitCode,
            durationSeconds: duration,
            output: String(combined.suffix(4000))
        )

        // swift-testing and XCTest report separately and can both appear in one run — Xcode 16
        // executes both in the same `xcodebuild test`. Their counts are of disjoint sets of tests,
        // so they add; a run with only one of them is the ordinary case of the same code.
        let swift = parseSwift(combined)
        let xctest = parseXCTest(combined)
        if swift != nil || xctest != nil {
            report.total = sum(swift?.total, xctest?.total)
            report.failed = sum(swift?.failed, xctest?.failed)
            var seen = Set<String>()
            report.failures = ((swift?.failures ?? []) + (xctest?.failures ?? []))
                .filter { seen.insert($0.name).inserted }
        } else if let go = parseGo(combined) {
            report.failures = go
            report.failed = go.count
        } else if let jest = parseJavaScript(combined) {
            report.total = jest.total
            report.failed = jest.failed
        } else if let pytest = parsePytest(combined) {
            report.total = pytest.total
            report.failed = pytest.failed
        }
        return report
    }

    private static func sum(_ first: Int?, _ second: Int?) -> Int? {
        guard first != nil || second != nil else { return nil }
        return (first ?? 0) + (second ?? 0)
    }

    /// `swift test` — swift-testing announces failures in a fixed shape.
    ///
    /// Three shapes matter, and telling them apart is the whole job:
    ///
    /// ```
    /// ✘ Test "name" recorded an issue at File.swift:5:43: Expectation failed: …
    /// ✘ Test "name" failed after 0.001 seconds with 1 issue.
    /// ✘ Test run with 3 tests in 0 suites failed after 0.001 seconds with 2 issues.
    /// ```
    ///
    /// XCTest's own shape — `Test Case '-[Suite test]' failed` — is `parseXCTest`'s, whether it
    /// came from SwiftPM or from `xcodebuild`; it is the same output either way.
    ///
    /// The first carries the message and the location; the second is the same test again; the
    /// third is the run's summary and is not a test at all. A parser that treated them alike
    /// would report the summary line as a failing test called "run with 3 tests".
    static func parseSwift(_ output: String) -> (total: Int?, failed: Int?, failures: [TestFailure])? {
        var byName: [String: TestFailure] = [:]
        var order: [String] = []
        var total: Int?
        var failed: Int?
        var sawSwift = false

        for line in output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            // The run summary. Checked first, because it also begins with the failure marker.
            if let range = line.range(of: "Test run with ") {
                sawSwift = true
                let rest = line[range.upperBound...]
                total = Int(rest.split(separator: " ").first ?? "")
                if rest.contains("failed"), let with = rest.range(of: " with ") {
                    failed = Int(rest[with.upperBound...].split(separator: " ").first ?? "")
                }
                continue
            }

            // swift-testing. The name is the first quoted run on the line.
            if let marker = line.range(of: "✘ Test \"") {
                sawSwift = true
                let rest = String(line[marker.upperBound...])
                guard let closing = rest.firstIndex(of: "\"") else { continue }
                let name = String(rest[..<closing])
                let tail = String(rest[rest.index(after: closing)...])
                order.append(byName[name] == nil ? name : "")

                // A `failed after …` line carries nothing the issue line did not, so it must not
                // overwrite one.
                guard tail.contains("recorded an issue") else {
                    if byName[name] == nil { byName[name] = TestFailure(name: name) }
                    continue
                }
                var location: String?
                if let at = tail.range(of: " at ") {
                    let after = tail[at.upperBound...]
                    let pieces = after.split(separator: ":")
                    if pieces.count >= 2 { location = "\(pieces[0]):\(pieces[1])" }
                }
                let message = tail.range(of: ": ").map {
                    String(tail[$0.upperBound...]).trimmingCharacters(in: .whitespaces)
                } ?? ""
                byName[name] = TestFailure(name: name, location: location, message: message)
                continue
            }

        }

        guard sawSwift else { return nil }
        let failures = order.filter { !$0.isEmpty }.compactMap { byName[$0] }
        return (total, failed ?? (failures.isEmpty ? nil : failures.count), failures)
    }

    /// `go test ./...` — `--- FAIL: TestName (0.00s)`
    /// `xcodebuild test` — XCTest, as it is printed under Xcode rather than under SwiftPM.
    ///
    /// Three shapes again, and again telling them apart is the job:
    ///
    /// ```
    /// Test Case '-[FixtureTests.FixtureTests testWrong]' failed (0.459 seconds).
    /// /path/FixtureTests.swift:10: error: -[FixtureTests.FixtureTests testWrong] : XCTAssertEqual failed: …
    ///      Executed 3 tests, with 2 failures (0 unexpected) in 0.460 (0.462) seconds
    /// ```
    ///
    /// The first names a failing test; the second carries that test's message and location; the
    /// third is the count, repeated once per suite and once for the run, which is why the largest
    /// is taken rather than the last. A test with several failed assertions produces several
    /// `error:` lines: they are joined onto one failure rather than counted as several tests,
    /// because "3 tests failed" when three assertions failed in one test is a lie about scope.
    static func parseXCTest(_ output: String) -> (total: Int?, failed: Int?, failures: [TestFailure])? {
        var order: [String] = []
        var byName: [String: TestFailure] = [:]
        var total: Int?
        var failed: Int?
        var sawSomething = false

        func record(_ name: String) -> String {
            if byName[name] == nil {
                order.append(name)
                byName[name] = TestFailure(name: name)
            }
            return name
        }

        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)

            if line.hasPrefix("Test Case '") {
                sawSomething = true
                guard line.contains("' failed"), let name = Self.xctestName(in: line) else { continue }
                _ = record(name)
                continue
            }

            // `/path/File.swift:10: error: -[Suite test] : message`
            if let errorRange = line.range(of: ": error: -["),
               let name = Self.xctestName(in: String(line[errorRange.lowerBound...])) {
                sawSomething = true
                let location = String(line[line.startIndex..<errorRange.lowerBound])
                let remainder = String(line[errorRange.upperBound...])
                let message = remainder
                    .drop(while: { $0 != ":" })
                    .dropFirst()
                    .trimmingCharacters(in: .whitespaces)
                _ = record(name)
                var failure = byName[name] ?? TestFailure(name: name)
                if failure.location == nil, !location.isEmpty { failure.location = location }
                failure.message = failure.message.isEmpty
                    ? message
                    : failure.message + "\n" + message
                byName[name] = failure
                continue
            }

            // `Executed 3 tests, with 2 failures (0 unexpected) in 0.460 (0.462) seconds`
            if line.hasPrefix("Executed "), line.contains(" test") {
                sawSomething = true
                let words = line.split(separator: " ").map(String.init)
                if words.count > 1, let count = Int(words[1]) { total = max(total ?? 0, count) }
                if let index = words.firstIndex(where: { $0.hasPrefix("failure") }), index > 0,
                   let count = Int(words[index - 1]) {
                    failed = max(failed ?? 0, count)
                }
            }
        }

        guard sawSomething else { return nil }
        let failures = order.compactMap { byName[$0] }
        return (total, failed ?? (failures.isEmpty ? nil : failures.count), failures)
    }

    /// `-[FixtureTests.FixtureTests testWrong]` → `FixtureTests.testWrong`.
    ///
    /// The bundle name is repeated in front of the class under Xcode; keeping both would make
    /// every reported name read `FixtureTests.FixtureTests.testWrong`.
    private static func xctestName(in line: String) -> String? {
        guard let open = line.firstIndex(of: "["), let close = line[open...].firstIndex(of: "]") else {
            return nil
        }
        let inside = line[line.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
        let parts = inside.split(separator: " ").map(String.init)
        guard parts.count == 2 else { return inside.isEmpty ? nil : inside }
        var suite = parts[0]
        let components = suite.split(separator: ".").map(String.init)
        if components.count == 2, components[0] == components[1] { suite = components[0] }
        return "\(suite).\(parts[1])"
    }

    static func parseGo(_ output: String) -> [TestFailure]? {
        var failures: [TestFailure] = []
        for line in output.split(separator: "\n").map(String.init) where line.contains("--- FAIL:") {
            let name = line.components(separatedBy: "--- FAIL:").last?
                .split(separator: "(").first?
                .trimmingCharacters(in: .whitespaces) ?? line
            failures.append(TestFailure(name: name))
        }
        return failures.isEmpty ? nil : failures
    }

    /// jest / vitest — `Tests:       2 failed, 10 passed, 12 total`
    static func parseJavaScript(_ output: String) -> (total: Int?, failed: Int?)? {
        guard let line = output.split(separator: "\n").map(String.init)
            .first(where: { $0.contains("Tests:") && $0.contains("total") }) else { return nil }
        func number(before word: String) -> Int? {
            guard let range = line.range(of: word) else { return nil }
            let before = line[..<range.lowerBound].split(separator: " ").last ?? ""
            return Int(before.trimmingCharacters(in: CharacterSet(charactersIn: ", ")))
        }
        return (number(before: "total"), number(before: "failed") ?? 0)
    }

    /// pytest — `2 failed, 10 passed in 1.23s`
    static func parsePytest(_ output: String) -> (total: Int?, failed: Int?)? {
        guard let line = output.split(separator: "\n").map(String.init)
            .last(where: { ($0.contains(" passed") || $0.contains(" failed")) && $0.contains(" in ") })
        else { return nil }
        func count(_ word: String) -> Int? {
            guard let range = line.range(of: " \(word)") else { return nil }
            let before = line[..<range.lowerBound].split(separator: " ").last ?? ""
            return Int(before)
        }
        let failed = count("failed") ?? 0
        let passed = count("passed") ?? 0
        return (passed + failed, failed)
    }
}
