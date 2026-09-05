import AppKit
import Foundation
import Testing
@testable import RobotMacOS

/// A regression test for a bug that only appeared in a real process, doing real work.
///
/// `NSWorkspace.shared.runningApplications` was observed to keep returning the roster as it stood
/// when an `airobot` command started: an application launched a moment later never appeared, so
/// "launch Calculator" could not verify that Calculator was running. The daemon — the same code
/// with an event loop — was fine, which is exactly the kind of difference a unit test against a
/// fake would never show.
///
/// Calculator is the fixture because it has no documents to lose and quitting it cannot destroy
/// anyone's work.
@Suite(.serialized) struct ApplicationRosterTests {

    private let bundleIdentifier = "com.apple.calculator"

    private func isRunning() -> Bool {
        WorkspaceReader.runningApplications(regularOnly: true)
            .contains { $0.bundleIdentifier == bundleIdentifier }
    }

    private func quitCalculator() async {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier) {
            app.terminate()
        }
        for _ in 0..<40 where isRunning() {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    @Test("an application launched during the session becomes visible to the reader")
    func seesApplicationsLaunchedLater() async throws {
        let wasRunning = isRunning()
        if wasRunning { await quitCalculator() }
        // Read once first: the stale-array bug only showed up after the roster had been read, so
        // a test that reads only after launching would have passed against the broken code.
        #expect(!isRunning())

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        _ = try await NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: "/System/Applications/Calculator.app"),
            configuration: configuration
        )

        var appeared = false
        for _ in 0..<50 {
            if isRunning() { appeared = true; break }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        #expect(appeared, "an application launched during the session must appear in the roster")

        // And it disappears again when it quits.
        await quitCalculator()
        #expect(!isRunning())
    }

    /// Finder is always running, which makes it the one safe fixture for "resolve by pid".
    @Test("a process identifier resolves without consulting the cached list")
    func resolvesByProcessIdentifier() throws {
        let finder = try #require(
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        )
        let resolved = ApplicationRoster.shared.application(processIdentifier: finder.processIdentifier)
        #expect(resolved?.processIdentifier == finder.processIdentifier)
        #expect(resolved?.bundleIdentifier == "com.apple.finder")

        // A pid that is not running at all resolves to nothing rather than to something wrong.
        #expect(ApplicationRoster.shared.application(processIdentifier: 999_999) == nil)
    }
}
