import Foundation
import RobotDaemon
import RobotIPC
import RobotKit
import Testing
@testable import RobotClient

@Suite("Remote robot over a real socket", .serialized)
struct RemoteRobotTests {

    private func withRemote(
        _ body: (RemoteRobot, ClientStubBackend, TestDaemon) async throws -> Void
    ) async throws {
        let daemon = try await TestDaemon.start()
        let remote = RemoteRobot(connection: daemon.connection())
        do {
            try await remote.connect()
            try await body(remote, daemon.backend, daemon)
        } catch {
            await remote.shutdown()
            await daemon.stop()
            throw error
        }
        await remote.shutdown()
        await daemon.stop()
    }

    @Test("The handshake reports who we are talking to")
    func handshakeSucceeds() async throws {
        let daemon = try await TestDaemon.start()
        defer { Task { await daemon.stop() } }

        let remote = RemoteRobot(connection: daemon.connection())
        let hello = try await remote.connect()

        #expect(hello.daemonVersion == DaemonRuntime.version)
        #expect(hello.protocolVersion == ProtocolVersion.current)
        #expect(hello.accessProfile == "guarded")
        #expect(remote.mode == .daemon)
        #expect(await remote.connection.isConnected)
        await remote.shutdown()
    }

    @Test("Observation and lookup go through the daemon")
    func observationAndFind() async throws {
        try await withRemote { remote, _, _ in
            let state = try await remote.observe(.applicationsAndWindows)
            #expect(state.applications.count == 1)

            let matches = try await remote.find(ElementQuery.parse("continue button"))
            #expect(matches.first?.element.label == "Continue")
            // The element crossing the wire carries no handle — only a description the daemon
            // can resolve again later.
            #expect(matches.first?.element.id.rawValue == "e1")
        }
    }

    @Test("Actions are executed by the daemon, not decided locally")
    func actionsAreRemote() async throws {
        try await withRemote { remote, backend, _ in
            let result = try await remote.perform(.press(ElementQuery.parse("continue button")))
            #expect(result.success)
            #expect(result.executionMethod?.executorID == "stub")

            let recorded = await backend.performedIntents
            #expect(recorded.count == 1)
            // The daemon received the *intent*, not a resolved element — target resolution
            // stayed on its side.
            if case .press(let query) = recorded[0] {
                #expect(query.text == "continue")
            } else {
                Issue.record("expected a press intent, got \(recorded[0])")
            }
        }
    }

    @Test("Control methods round trip")
    func controlRoundTrip() async throws {
        try await withRemote { remote, _, _ in
            #expect(try await remote.pause().mode == .paused)
            #expect(try await remote.resume().mode == .running)
            let stopped = try await remote.stop(reason: "test")
            #expect(stopped.mode == .stopped)
            #expect(stopped.reason == "test")
            #expect(try await remote.resetControl().mode == .running)
        }
    }

    @Test("Skills go through the protocol as documents")
    func skillsRoundTrip() async throws {
        try await withRemote { remote, _, _ in
            let document = JSONValue.object([
                "id": .string("s1"), "name": .string("open notes"), "status": .string("active"),
            ])
            // A document's own claim to be proven grants nothing.
            let saved = try await remote.saveSkill(document: document, trusted: false)
            #expect(saved.downgradedToCandidate)
            #expect(saved.summary.status == "candidate")

            #expect(try await remote.listSkills(status: nil).count == 1)
            #expect(try await remote.skillDocument(id: "s1").document == document)

            try await remote.deleteSkill(id: "s1")
            #expect(try await remote.listSkills(status: nil).isEmpty)
        }
    }

    @Test("Logs and daemon info are reachable")
    func introspection() async throws {
        try await withRemote { remote, _, _ in
            let info = try await remote.info()
            #expect(info.daemonVersion == DaemonRuntime.version)
            #expect(info.connectedClients >= 1)
            #expect(try await remote.recentLogs(limit: 10, minimumLevel: .debug).count == 1)
        }
    }

    // MARK: Tasks

    @Test("Starting a task returns immediately, long before it finishes")
    func taskStartsAsynchronously() async throws {
        try await withRemote { remote, backend, _ in
            await backend.setTaskDuration(1.0)

            let started = Date()
            let taskID = try await remote.startTask(goal: "slow goal", allowExternalReasoning: false)
            let elapsed = Date().timeIntervalSince(started)

            #expect(!taskID.isEmpty)
            // The call returned when the work was *scheduled*, not when it was done.
            #expect(elapsed < 0.5, "task.start took \(elapsed)s — it should not wait for the work")
            #expect(await backend.taskPhase(taskID) == .running)

            let result = try await remote.awaitTask(taskID, timeout: 5)
            #expect(result.success)
            #expect(result.taskID == taskID)
        }
    }

    @Test("A task keeps running after the client that started it disconnects")
    func taskSurvivesClientDisconnect() async throws {
        // The whole reason tasks live in the daemon: quitting a GUI must not abort a build.
        let daemon = try await TestDaemon.start()
        defer { Task { await daemon.stop() } }
        await daemon.backend.setTaskDuration(0.6)

        let first = RemoteRobot(connection: daemon.connection())
        try await first.connect()
        let taskID = try await first.startTask(goal: "survives me", allowExternalReasoning: false)
        await first.shutdown()

        // The daemon is told the client went away, and does nothing about the task.
        try await Task.sleep(for: .milliseconds(150))
        #expect(await daemon.backend.taskPhase(taskID) == .running)

        // A completely different client collects the outcome.
        let second = RemoteRobot(connection: daemon.connection())
        try await second.connect()
        let result = try await second.awaitTask(taskID, timeout: 5)
        #expect(result.success)
        #expect(await !daemon.backend.disconnectedSessions.isEmpty)
        await second.shutdown()
    }

    @Test("Tasks can be listed and cancelled")
    func taskListingAndCancellation() async throws {
        try await withRemote { remote, backend, _ in
            await backend.setTaskDuration(5)
            let taskID = try await remote.startTask(goal: "long", allowExternalReasoning: false)

            let listed = try await remote.listTasks()
            #expect(listed.contains { $0.taskID == taskID && $0.phase == .running })

            try await remote.cancelTask(taskID)
            #expect(await backend.taskPhase(taskID) == .cancelled)
        }
    }

    // MARK: Typed errors

    @Test("A daemon error arrives as a typed client error, not as prose")
    func typedRemoteErrors() async throws {
        try await withRemote { remote, _, _ in
            do {
                _ = try await remote.skillDocument(id: "nope")
                Issue.record("expected a failure")
            } catch let error as RobotClientError {
                guard case .invalidRequest = error else {
                    Issue.record("expected invalidRequest, got \(error)")
                    return
                }
            }
        }
    }

    @Test("A method the daemon does not serve is reported as unavailable, not as a failure")
    func unservedMethodIsDistinct() async throws {
        // Every client-to-daemon method is served now, so the honest remaining case is a method
        // that travels the other way: refused as not-allowed, which maps to the same client-side
        // "unavailable" rather than to an action failure.
        try await withRemote { remote, _, _ in
            do {
                _ = try await remote.connection.send(
                    .approvalRequest,
                    params: ApprovalRequestPayload(
                        requestID: "a", intentDescription: "x",
                        intent: .observe(.frontmostWindow), risk: .low
                    ),
                    expecting: EmptyPayload.self
                )
                Issue.record("expected a failure")
            } catch let error as RobotClientError {
                guard case .methodUnavailable = error else {
                    Issue.record("expected methodUnavailable, got \(error)")
                    return
                }
                // Not fatal: the client degrades rather than giving up on the daemon.
                #expect(!error.isFatal)
            }
        }
    }

    @Test("Connecting to nothing reports the daemon as unavailable")
    func daemonUnavailable() async throws {
        let connection = RobotConnection(configuration: RobotConnection.Configuration(
            socketPath: "/tmp/airobot-does-not-exist-\(UUID().uuidString).sock",
            clientName: "test", reconnect: .none
        ))
        do {
            _ = try await connection.connect()
            Issue.record("expected a failure")
        } catch let error as RobotClientError {
            guard case .daemonUnavailable = error else {
                Issue.record("expected daemonUnavailable, got \(error)")
                return
            }
            // The one condition that may fall back to embedded mode.
            #expect(error.isSafeToRetry)
            #expect(!error.isFatal)
        }
    }

    @Test("A protocol mismatch is fatal and never falls back")
    func protocolMismatchIsFatal() async throws {
        // Falling back to embedded on a version mismatch would hide exactly the thing worth
        // seeing: a daemon and a client from different builds.
        let error = RobotClientError.from(ProtocolVersion.mismatchError(peerVersion: 99))
        guard case .protocolMismatch(let peer, let ours) = error else {
            Issue.record("expected protocolMismatch, got \(error)")
            return
        }
        #expect(peer == 99)
        #expect(ours == ProtocolVersion.current)
        #expect(error.isFatal)
        #expect(!error.isSafeToRetry)
    }

    @Test("A transport failure is never dressed up as a robot failure")
    func transportClosureDuringRequest() async throws {
        // The distinction that matters: an action interrupted by a dead socket may well have
        // happened. Reporting it as "the action failed" would be a lie, and a caller that
        // retried on it could act twice.
        let daemon = try await TestDaemon.start()
        let remote = RemoteRobot(connection: daemon.connection(requestTimeout: 10))
        try await remote.connect()
        await daemon.backend.setTaskDuration(10)

        let taskID = try await remote.startTask(goal: "will be interrupted", allowExternalReasoning: false)

        async let pending = remote.awaitTask(taskID, timeout: 8)
        try await Task.sleep(for: .milliseconds(150))
        // Pull the daemon out from under the in-flight request.
        await daemon.runtime.shutdown(graceful: false)

        do {
            _ = try await pending
            Issue.record("expected the in-flight request to fail")
        } catch let error as RobotClientError {
            guard case .connectionLost(_, let inFlight) = error else {
                Issue.record("expected connectionLost, got \(error)")
                await remote.shutdown(); await daemon.stop()
                return
            }
            #expect(inFlight, "a request that was in flight must say so")
            // Explicitly not retryable: repeating it could act twice.
            #expect(!error.isSafeToRetry)
        }

        await remote.shutdown()
        await daemon.stop()
    }
}
