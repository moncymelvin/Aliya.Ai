import Foundation
import RobotDaemon
import RobotIPC
import RobotKit
import Testing
@testable import RobotClient

/// Event delivery through the real daemon, over a real socket.
///
/// The backend is stubbed so that generations, history depth and overflow are controllable —
/// forcing a history eviction against a live accessibility stream would mean waiting for
/// hundreds of real UI changes. Everything between the broker and the client's projection is
/// real: the socket, the framing, the broker's per-client cursors and queues.
@Suite("Event streaming end to end", .serialized)
struct EventStreamingTests {

    private func withSubscribedClient(
        kinds: Set<EventKind> = [.state, .task],
        minimumLogLevel: LogLevel? = nil,
        _ body: (RemoteRobot, ClientStubBackend, TestDaemon) async throws -> Void
    ) async throws {
        let daemon = try await TestDaemon.start()
        let remote = RemoteRobot(connection: daemon.connection())
        do {
            try await remote.connect()
            _ = try await remote.currentState()
            try await remote.subscribe(kinds: kinds, minimumLogLevel: minimumLogLevel)
            try await body(remote, daemon.backend, daemon)
        } catch {
            await remote.shutdown(); await daemon.stop(); throw error
        }
        await remote.shutdown()
        await daemon.stop()
    }

    private func window(_ discriminator: String) -> WindowID {
        WindowID(application: ApplicationID(bundleIdentifier: "com.example.App"), discriminator: discriminator)
    }

    private func eventually(
        _ what: String, timeout: TimeInterval = 3, _ condition: () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out waiting for \(what)")
    }

    // MARK: Delivery

    @Test("A state change published by the daemon reaches the client's projection")
    func stateEventReachesClient() async throws {
        try await withSubscribedClient { remote, backend, _ in
            let before = await remote.projection.currentGeneration()
            let generation = await backend.emitStateChange(.windowOpened(window("n9"), title: "New"))

            try await eventually("the event to arrive") {
                await remote.projection.currentGeneration() == generation
            }
            #expect(await remote.projection.currentGeneration() > before)
            #expect(await remote.projection.isCurrent)
        }
    }

    @Test("Subscribers receive the change itself, not just a cursor bump")
    func subscribersSeeTheChange() async throws {
        try await withSubscribedClient { remote, backend, _ in
            let stream = await remote.stateEvents()
            let collector = Task { () -> StateEvent? in
                var iterator = stream.makeAsyncIterator()
                return await iterator.next()
            }
            try await Task.sleep(for: .milliseconds(50))
            await backend.emitStateChange(.modalPresented(window("n10"), title: "Confirm"))

            let event = try #require(await collector.value)
            #expect(event.change.isSignificant)
            #expect(event.change.describedText.contains("Confirm"))
        }
    }

    @Test("Every change in one mutation reaches the client, not just the first")
    func allChangesInAMutationArrive() async throws {
        // A generation identifies one `apply`, not one change: activating an application yields
        // a deactivation, an activation and a focus change that all share it. Deduplicating by
        // generation would keep the first and silently drop the rest — verified against a real
        // daemon, where exactly this happens on every app switch.
        try await withSubscribedClient { remote, backend, _ in
            let received = Received<StateEvent>()
            let stream = await remote.stateEvents()
            let collector = Task {
                for await event in stream { await received.append(event) }
            }
            try await Task.sleep(for: .milliseconds(50))

            let appID = ApplicationID(bundleIdentifier: "com.example.App")
            await backend.emitStateChanges([
                .applicationDeactivated(appID, name: "Old"),
                .applicationActivated(appID, name: "New"),
                .windowFocusChanged(self.window("n1"), previous: nil),
            ])

            try await eventually("all three changes") { await received.count == 3 }
            collector.cancel()
            #expect(await received.count == 3)
        }
    }

    @Test("Task events reach a subscriber")
    func taskEventsReachClient() async throws {
        try await withSubscribedClient(kinds: [.task]) { remote, backend, _ in
            let received = Received<TaskEventPayload>()
            await remote.onTaskEvent { event in await received.append(event) }

            await backend.emitTaskEvent(TaskEventPayload(taskID: "t1", phase: .running, message: "step one"))
            await backend.emitTaskEvent(TaskEventPayload(taskID: "t1", phase: .finished))

            try await eventually("both task events") { await received.count == 2 }
            #expect(await received.values.first?.message == "step one")
            #expect(await received.values.last?.phase == .finished)
        }
    }

    // MARK: Filtering

    @Test("A client that asked only for task events receives no state events")
    func kindFilteringIsHonoured() async throws {
        try await withSubscribedClient(kinds: [.task]) { remote, backend, _ in
            let before = await remote.projection.currentGeneration()
            await backend.emitStateChange(.windowOpened(window("n11"), title: "Ignored"))
            await backend.emitTaskEvent(TaskEventPayload(taskID: "t", phase: .finished))

            // Give the unwanted event every chance to arrive before concluding it did not.
            try await Task.sleep(for: .milliseconds(250))
            #expect(await remote.projection.currentGeneration() == before)
        }
    }

    @Test("Log events respect the requested minimum level")
    func logLevelFilteringIsHonoured() async throws {
        let daemon = try await TestDaemon.start()
        defer { Task { await daemon.stop() } }
        let remote = RemoteRobot(connection: daemon.connection())
        try await remote.connect()

        let received = Received<LogEvent>()
        await remote.onLogEvent { event in await received.append(event) }
        try await remote.subscribe(kinds: [.log], minimumLogLevel: .warning)

        await daemon.publishLogs([
            LogEvent(level: .debug, category: "t", message: "chatter"),
            LogEvent(level: .error, category: "t", message: "a real problem"),
        ])

        try await eventually("the error to arrive") { await received.count >= 1 }
        try await Task.sleep(for: .milliseconds(150))
        #expect(await received.count == 1, "debug records should have been filtered out")
        #expect(await received.values.first?.message == "a real problem")
        await remote.shutdown()
    }

    // MARK: Replay and gaps

    @Test("A client that reconnects replays what it missed")
    func replayAfterReconnect() async throws {
        let daemon = try await TestDaemon.start()
        defer { Task { await daemon.stop() } }

        let first = RemoteRobot(connection: daemon.connection())
        try await first.connect()
        _ = try await first.currentState()
        try await first.subscribe()
        let cursor = await first.projection.currentGeneration()
        await first.shutdown()

        // Changes happen while nobody is listening.
        for index in 0..<3 {
            await daemon.backend.emitStateChange(.windowOpened(window("gone\(index)"), title: "\(index)"))
        }

        // A fresh client resumes from the old cursor and is told what it missed.
        let second = RemoteRobot(connection: daemon.connection())
        try await second.connect()
        await second.projection.resume(from: cursor)
        let result = try await second.subscribeReportingResult()

        #expect(!result.gapped, "three events should still be inside history")
        #expect(result.replayed == 3)
        try await eventually("the replay to be applied") {
            await second.projection.currentGeneration() >= cursor + 3
        }
        await second.shutdown()
    }

    @Test("A cursor older than history produces a gap, not a partial replay")
    func historyOverflowProducesGap() async throws {
        // The condition that matters: a client away longer than the ring must be told, not
        // handed the tail of what it missed and left believing it is current.
        let daemon = try await TestDaemon.start()
        defer { Task { await daemon.stop() } }
        await daemon.backend.setHistoryLimit(4)

        let remote = RemoteRobot(connection: daemon.connection())
        try await remote.connect()
        _ = try await remote.currentState()
        let staleCursor = await remote.projection.currentGeneration()

        // Push far more than the ring can hold.
        await daemon.backend.advanceHistoryPastRetention(by: 20)

        await remote.projection.resume(from: staleCursor)
        let result = try await remote.subscribeReportingResult()

        #expect(result.gapped, "the daemon should have reported a gap")
        #expect(result.replayed == 0)

        // And the client recovers by re-snapshotting rather than continuing from a hole.
        try await eventually("the client to re-snapshot") { await remote.projection.isCurrent }
        #expect(await remote.projection.status().gapCount >= 1)
        await remote.shutdown()
    }

    @Test("After a gap the client is current again and resumes applying events")
    func recoveryAfterGapResumesDelivery() async throws {
        let daemon = try await TestDaemon.start()
        defer { Task { await daemon.stop() } }
        await daemon.backend.setHistoryLimit(4)

        let remote = RemoteRobot(connection: daemon.connection())
        try await remote.connect()
        _ = try await remote.currentState()
        await daemon.backend.advanceHistoryPastRetention(by: 20)
        await remote.projection.resume(from: 1)
        _ = try await remote.subscribeReportingResult()
        try await eventually("recovery") { await remote.projection.isCurrent }

        // A subsequent change flows normally.
        let generation = await daemon.backend.emitStateChange(.windowOpened(window("after"), title: "After"))
        try await eventually("post-recovery delivery") {
            await remote.projection.currentGeneration() == generation
        }
        await remote.shutdown()
    }

    // MARK: Independence and teardown

    @Test("Two clients keep independent cursors")
    func clientsAreIndependent() async throws {
        let daemon = try await TestDaemon.start()
        defer { Task { await daemon.stop() } }

        let a = RemoteRobot(connection: daemon.connection())
        let b = RemoteRobot(connection: daemon.connection())
        try await a.connect(); try await b.connect()
        _ = try await a.currentState(); _ = try await b.currentState()
        try await a.subscribe()
        // b subscribes to tasks only, so a state change must move a and not b.
        try await b.subscribe(kinds: [.task])

        let generation = await daemon.backend.emitStateChange(.windowOpened(window("solo"), title: "Solo"))
        try await eventually("a to receive it") { await a.projection.currentGeneration() == generation }
        #expect(await b.projection.currentGeneration() != generation)

        #expect(await daemon.runtime.eventSubscriberCount() == 2)
        await a.shutdown(); await b.shutdown()
    }

    @Test("Unsubscribing stops delivery without closing the connection")
    func unsubscribeStopsDelivery() async throws {
        try await withSubscribedClient { remote, backend, _ in
            try await remote.unsubscribe()
            let before = await remote.projection.currentGeneration()
            await backend.emitStateChange(.windowOpened(window("quiet"), title: "Quiet"))

            try await Task.sleep(for: .milliseconds(250))
            #expect(await remote.projection.currentGeneration() == before)
            // The connection is still usable.
            #expect(try await remote.controlStatus().mode == .running)
        }
    }

    @Test("A disconnecting subscriber is dropped by the broker")
    func disconnectDropsSubscriber() async throws {
        let daemon = try await TestDaemon.start()
        defer { Task { await daemon.stop() } }

        let remote = RemoteRobot(connection: daemon.connection())
        try await remote.connect()
        try await remote.subscribe()
        try await eventually("registration") { await daemon.runtime.eventSubscriberCount() == 1 }

        await remote.shutdown()
        try await eventually("deregistration") { await daemon.runtime.eventSubscriberCount() == 0 }
    }
}

/// A thread-safe collector for events arriving out of band.
actor Received<T: Sendable> {
    private(set) var values: [T] = []
    func append(_ value: T) { values.append(value) }
    var count: Int { values.count }
}
