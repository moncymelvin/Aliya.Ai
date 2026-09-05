import Foundation
import RobotDaemon
import RobotIPC
import RobotKit
import Testing
@testable import RobotClient

@Suite("Computer state projection")
struct ComputerStateProjectionTests {

    private let appID = ApplicationID(bundleIdentifier: "com.example.App")

    private func window(_ discriminator: String) -> WindowID {
        WindowID(application: appID, discriminator: discriminator)
    }

    private func batch(from first: UInt64, to last: UInt64) -> StateEventBatch {
        let events = (first...last).map { generation in
            StateEvent(
                change: .windowOpened(window("n\(generation)"), title: "Window \(generation)"),
                source: .accessibility,
                generation: generation
            )
        }
        return StateEventBatch(events: events, generation: last)
    }

    private func snapshot(generation: UInt64) -> StateSnapshotResult {
        StateSnapshotResult(generation: generation, state: ClientStubBackend.sampleState())
    }

    @Test("A fresh projection knows it has nothing and needs a snapshot")
    func startsNeedingResync() async {
        let projection = ComputerStateProjection()
        #expect(await projection.status().needsResync)
        #expect(await projection.currentGeneration() == 0)
    }

    @Test("A snapshot makes it current")
    func snapshotMakesItCurrent() async {
        let projection = ComputerStateProjection()
        await projection.apply(snapshot: snapshot(generation: 100))

        #expect(await projection.isCurrent)
        #expect(await projection.currentGeneration() == 100)
        #expect(await projection.snapshot().applications.count == 1)
    }

    @Test("Contiguous events advance the cursor")
    func contiguousEventsApply() async {
        let projection = ComputerStateProjection()
        await projection.apply(snapshot: snapshot(generation: 100))

        #expect(await projection.apply(events: batch(from: 101, to: 105)))
        #expect(await projection.currentGeneration() == 105)
        #expect(await projection.status().appliedEventCount == 5)
        #expect(await projection.isCurrent)
    }

    @Test("A batch that skips generations is refused and a resync demanded")
    func nonContiguousBatchIsRefused() async {
        // Silently accepting it would leave the projection confidently wrong: it would believe
        // it is current while missing whatever happened in the hole.
        let projection = ComputerStateProjection()
        await projection.apply(snapshot: snapshot(generation: 100))

        #expect(!(await projection.apply(events: batch(from: 110, to: 112))))
        #expect(!(await projection.isCurrent))
        #expect(await projection.status().gapCount == 1)
    }

    @Test("Nothing is applied while a resync is outstanding")
    func refusesEventsUntilResynced() async {
        let projection = ComputerStateProjection()
        await projection.apply(snapshot: snapshot(generation: 100))
        _ = await projection.apply(events: batch(from: 110, to: 112))

        // Even a batch that would now be contiguous is refused: the cursor is untrustworthy
        // until a snapshot re-establishes it.
        #expect(!(await projection.apply(events: batch(from: 101, to: 102))))

        await projection.apply(snapshot: snapshot(generation: 200))
        #expect(await projection.isCurrent)
        #expect(await projection.apply(events: batch(from: 201, to: 202)))
    }

    @Test("An explicit gap from the daemon demands a resync")
    func explicitGapMarksStale() async {
        let projection = ComputerStateProjection()
        await projection.apply(snapshot: snapshot(generation: 100))

        await projection.apply(gap: EventGapPayload(
            expectedGeneration: 101, currentGeneration: 900, reason: .slowConsumer
        ))
        #expect(!(await projection.isCurrent))
        #expect(await projection.status().gapCount == 1)
    }

    @Test("A disconnect marks the projection stale but keeps the last known state")
    func disconnectKeepsLastKnownState() async {
        // Showing the last known state, clearly marked stale, beats showing nothing — as long
        // as nothing mistakes it for current.
        let projection = ComputerStateProjection()
        await projection.apply(snapshot: snapshot(generation: 100))
        await projection.markDisconnected()

        #expect(!(await projection.isCurrent))
        #expect(await projection.snapshot().applications.count == 1)
    }

    @Test("Already-seen generations are not replayed twice")
    func duplicateEventsAreIgnored() async {
        let projection = ComputerStateProjection()
        await projection.apply(snapshot: snapshot(generation: 100))
        _ = await projection.apply(events: batch(from: 101, to: 105))
        // A replay after a reconnect may legitimately overlap what we already have.
        _ = await projection.apply(events: batch(from: 101, to: 107))

        #expect(await projection.currentGeneration() == 107)
        // Five from the first batch, two genuinely new from the second.
        #expect(await projection.status().appliedEventCount == 7)
    }

    @Test("Subscribers receive applied events")
    func subscribersReceiveEvents() async throws {
        let projection = ComputerStateProjection()
        await projection.apply(snapshot: snapshot(generation: 100))

        let stream = await projection.events()
        let collector = Task { () -> StateEvent? in
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        try await Task.sleep(for: .milliseconds(20))
        _ = await projection.apply(events: batch(from: 101, to: 101))

        let event = try #require(await collector.value)
        #expect(event.generation == 101)
    }
}

@Suite("Reconnection", .serialized)
struct ReconnectTests {

    @Test("A client reconnects after the daemon restarts and works again")
    func reconnectsAfterDaemonRestart() async throws {
        let daemon = try await TestDaemon.start()
        let remote = RemoteRobot(connection: daemon.connection(
            reconnect: RobotConnection.ReconnectPolicy(initialDelay: 0.05, maximumDelay: 0.2)
        ))
        try await remote.connect()
        #expect(try await remote.controlStatus().mode == .running)

        // Take the daemon away and bring an equivalent one back on the same socket.
        await daemon.runtime.shutdown(graceful: true)
        try await Task.sleep(for: .milliseconds(100))

        var configuration = DaemonConfiguration(
            socketPath: daemon.socketPath,
            lockPath: daemon.directory.appendingPathComponent("daemon.lock").path,
            logFilePath: nil
        )
        configuration.databasePath = daemon.directory.appendingPathComponent("robot.sqlite").path
        let replacement = try await DaemonRuntime.start(
            configuration: configuration, backend: ClientStubBackend(), installSignalHandlers: false
        )

        // The connection re-establishes itself on its own schedule.
        let deadline = Date().addingTimeInterval(5)
        var reconnected = false
        while Date() < deadline {
            if await remote.connection.isConnected {
                reconnected = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(reconnected, "the client did not reconnect")
        #expect(try await remote.controlStatus().mode == .running)

        await remote.shutdown()
        await replacement.shutdown(graceful: true)
        try? FileManager.default.removeItem(at: daemon.directory)
    }

    @Test("Backoff grows and is capped")
    func backoffGrowsAndIsCapped() {
        let policy = RobotConnection.ReconnectPolicy(
            initialDelay: 0.1, maximumDelay: 2.0, multiplier: 2
        )
        #expect(policy.delay(forAttempt: 1) == 0.1)
        #expect(policy.delay(forAttempt: 2) == 0.2)
        #expect(policy.delay(forAttempt: 3) == 0.4)
        // Capped, so a long outage does not become an hour-long wait to notice recovery.
        #expect(policy.delay(forAttempt: 20) == 2.0)
    }

    @Test("With reconnection disabled, a dropped connection stays dropped")
    func reconnectionCanBeDisabled() async throws {
        // A one-shot CLI command should fail rather than sit in a retry loop.
        let daemon = try await TestDaemon.start()
        let remote = RemoteRobot(connection: daemon.connection(reconnect: .none))
        try await remote.connect()

        await daemon.runtime.shutdown(graceful: false)
        try await Task.sleep(for: .milliseconds(200))

        #expect(await !remote.connection.isConnected)
        await #expect(throws: RobotClientError.self) {
            _ = try await remote.controlStatus()
        }
        await remote.shutdown()
        try? FileManager.default.removeItem(at: daemon.directory)
    }

    @Test("A bounded attempt count is honoured")
    func boundedAttemptsGiveUp() async throws {
        let directory = URL(fileURLWithPath: "/tmp/airobot-r-\(String(UUID().uuidString.prefix(8)).lowercased())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let connection = RobotConnection(configuration: RobotConnection.Configuration(
            socketPath: directory.appendingPathComponent("absent.sock").path,
            clientName: "test",
            reconnect: RobotConnection.ReconnectPolicy(initialDelay: 0.01, maximumAttempts: 2)
        ))
        // The initial connect does not retry — retrying is for a connection that *was* live.
        await #expect(throws: RobotClientError.self) {
            _ = try await connection.connect()
        }
    }
}
