import Foundation
import RobotEngine
import RobotIPC
import RobotKit
import Testing
@testable import RobotClient

/// The two implementations of the shared contract, side by side.
///
/// The premise of `RobotControlling` is that a caller cannot tell which one it holds. These
/// tests are what keeps that true: every operation runs against both and the observable results
/// are compared.
///
/// The operations exercised are the ones that do not depend on what is on screen — control,
/// skills, tasks, introspection. Perception is deliberately excluded: an in-process robot and a
/// daemon looking at the same machine legitimately see different things at different moments,
/// and asserting otherwise would produce a test that fails for the wrong reason.
@Suite("Local and remote parity", .serialized)
struct ParityTests {

    private func makeLocal() async throws -> (LocalRobot, URL) {
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let directory = URL(fileURLWithPath: "/tmp/airobot-p-\(suffix)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var configuration = RobotConfiguration(
            databasePath: directory.appendingPathComponent("robot.sqlite").path,
            logFilePath: nil,
            // Enough to let a shell command through. Without it the parsed intent is denied,
            // the orchestrator escalates to on-screen exploration, and the test would depend on
            // an accessibility walk of whichever application happened to be frontmost — around
            // sixteen seconds with a large Electron app in front.
            autoApproveUpTo: .medium
        )
        configuration.startEventObservation = false
        return (LocalRobot(robot: try await Robot.bootstrap(configuration)), directory)
    }

    /// Run the same closure against both implementations.
    private func onBoth(
        _ body: (any RobotControlling, RobotExecutionMode) async throws -> Void
    ) async throws {
        let (local, directory) = try await makeLocal()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(local, .embedded)
        await local.shutdown()

        let daemon = try await TestDaemon.start()
        let remote = RemoteRobot(connection: daemon.connection())
        try await remote.connect()
        try await body(remote, .daemon)
        await remote.shutdown()
        await daemon.stop()
    }

    @Test("Both report which mode they are")
    func modeIsReported() async throws {
        try await onBoth { robot, expected in
            #expect(robot.mode == expected)
        }
    }

    @Test("Control behaves identically")
    func controlParity() async throws {
        try await onBoth { robot, mode in
            #expect(try await robot.pause().mode == .paused, "pause differed in \(mode)")
            #expect(try await robot.controlStatus().mode == .paused, "status differed in \(mode)")
            #expect(try await robot.resume().mode == .running, "resume differed in \(mode)")

            let stopped = try await robot.stop(reason: "parity")
            #expect(stopped.mode == .stopped, "stop differed in \(mode)")
            #expect(stopped.reason == "parity", "stop reason differed in \(mode)")

            #expect(try await robot.resetControl().mode == .running, "reset differed in \(mode)")
        }
    }

    @Test("Skills behave identically, including the trust rule")
    func skillsParity() async throws {
        try await onBoth { robot, mode in
            #expect(try await robot.listSkills(status: nil).isEmpty, "started non-empty in \(mode)")

            let document = JSONValue.object([
                "id": .string("parity-1"),
                "name": .string("parity skill"),
                "description": .string(""),
                "triggerPhrases": .array([.string("do the parity thing")]),
                "preconditions": .array([]),
                "steps": .array([]),
                "verification": .array([]),
                "successCount": .int(0),
                "failureCount": .int(0),
                "confidence": .double(0.5),
                "version": .int(1),
                "createdAt": .string("2026-08-28T10:00:00.000Z"),
                "updatedAt": .string("2026-08-28T10:00:00.000Z"),
                "status": .string("active"),
            ])

            // The same rule on both sides: a document's own claim to be proven grants nothing.
            let saved = try await robot.saveSkill(document: document, trusted: false)
            #expect(saved.downgradedToCandidate, "trust rule differed in \(mode)")
            #expect(saved.summary.status == "candidate", "status differed in \(mode)")
            #expect(saved.summary.name == "parity skill")

            #expect(try await robot.listSkills(status: nil).count == 1, "listing differed in \(mode)")
            #expect(try await robot.listSkills(status: "active").isEmpty, "filtering differed in \(mode)")

            try await robot.deleteSkill(id: "parity-1")
            #expect(try await robot.listSkills(status: nil).isEmpty, "deletion differed in \(mode)")
        }
    }

    @Test("Tasks start asynchronously in both modes")
    func taskParity() async throws {
        try await onBoth { robot, mode in
            let started = Date()
            let taskID = try await robot.startTask(goal: "run `true`", allowExternalReasoning: false)
            let elapsed = Date().timeIntervalSince(started)

            #expect(!taskID.isEmpty, "no task id in \(mode)")
            // Returning promptly is the contract, not an implementation detail of one side.
            #expect(elapsed < 1.0, "task.start blocked for \(elapsed)s in \(mode)")

            let listed = try await robot.listTasks()
            #expect(listed.contains { $0.taskID == taskID }, "task not listed in \(mode)")
        }
    }

    @Test("A task's outcome is retrievable in both modes")
    func taskOutcomeParity() async throws {
        try await onBoth { robot, mode in
            // Backticks make the parser resolve this deterministically as a shell command that
            // succeeds, so the orchestrator never escalates to on-screen exploration. A goal
            // that did would make this test depend on whichever application happened to be
            // frontmost, and on how large its UI tree is.
            let taskID = try await robot.startTask(goal: "run `true`", allowExternalReasoning: false)
            let result = try await robot.awaitTask(taskID, timeout: 15)
            #expect(result.taskID == taskID, "task id differed in \(mode)")
            #expect(!result.goal.isEmpty)
            #expect(!result.describedText.isEmpty)
        }
    }

    @Test("Introspection returns the same shape from both")
    func introspectionParity() async throws {
        try await onBoth { robot, mode in
            let info = try await robot.info()
            #expect(info.protocolVersion == ProtocolVersion.current, "protocol version differed in \(mode)")
            #expect(!info.accessProfile.isEmpty)
            #expect(info.processIdentifier > 0)

            _ = try await robot.recentLogs(limit: 5, minimumLevel: .debug)
        }
    }

    @Test("An unknown task id fails the same way in both modes")
    func unknownTaskParity() async throws {
        try await onBoth { robot, mode in
            do {
                _ = try await robot.awaitTask("no-such-task", timeout: 2)
                Issue.record("expected a failure in \(mode)")
            } catch let error as RobotClientError {
                guard case .taskNotFound = error else {
                    Issue.record("expected taskNotFound in \(mode), got \(error)")
                    return
                }
            }
        }
    }

    @Test("Both satisfy the same protocol, so a caller can hold either")
    func bothAreInterchangeable() async throws {
        // The point of the abstraction, expressed as a compile-time fact plus a runtime one.
        let (local, directory) = try await makeLocal()
        defer { try? FileManager.default.removeItem(at: directory) }

        let daemon = try await TestDaemon.start()
        let remote = RemoteRobot(connection: daemon.connection())
        try await remote.connect()

        let robots: [any RobotControlling] = [local, remote]
        for robot in robots {
            #expect(try await robot.controlStatus().mode == .running)
        }
        #expect(Set(robots.map(\.mode)) == [.embedded, .daemon])

        await local.shutdown()
        await remote.shutdown()
        await daemon.stop()
    }
}
