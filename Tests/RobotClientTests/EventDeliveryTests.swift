import Foundation
import RobotIPC
import RobotKit
import Testing
@testable import RobotClient

/// A daemon written for the test, driven over an in-memory transport.
///
/// The events the client has to cope with — batches, replays, gaps — are not served by the
/// daemon until M4, but the *client* handles them now. A scripted peer lets that behaviour be
/// pinned down today, against the same protocol the real daemon will speak.
actor ScriptedDaemon {
    private let transport: any MessageTransport
    private var readLoop: Task<Void, Never>?
    private(set) var receivedMethods: [String] = []
    private(set) var subscribeCursors: [UInt64?] = []

    /// What `events.subscribe` should answer. A gapped answer is the daemon saying "you have
    /// been away longer than my history".
    var subscribeReply: EventsSubscribeResult = EventsSubscribeResult(generation: 100, replayed: 0, gapped: false)
    var servesEvents = true

    init(transport: any MessageTransport) {
        self.transport = transport
    }

    func setSubscribeReply(_ reply: EventsSubscribeResult) { subscribeReply = reply }
    func setServesEvents(_ serves: Bool) { servesEvents = serves }

    func start() {
        readLoop = Task { [weak self] in
            while let envelope = try? await self?.transport.receiveEnvelope() ?? nil {
                await self?.handle(envelope)
            }
        }
    }

    func stop() async {
        readLoop?.cancel()
        await transport.close()
    }

    private func handle(_ envelope: RPCEnvelope) async {
        guard let method = envelope.method, let id = envelope.id else { return }
        receivedMethods.append(method)

        switch RobotMethod(rawValue: method) {
        case .daemonHello:
            try? await transport.send(try RPCEnvelope.response(id: id, result: HelloResult(
                daemonVersion: "test", sessionID: "s1", accessProfile: "guarded",
                methods: servesEvents
                    ? [RobotMethod.eventsSubscribe.rawValue, RobotMethod.stateSnapshot.rawValue]
                    : [RobotMethod.stateSnapshot.rawValue]
            )))

        case .eventsSubscribe:
            guard servesEvents else {
                try? await transport.send(RPCEnvelope.failure(id: id, error: RPCError(
                    code: .methodNotFound, message: "method is not implemented by this daemon build"
                )))
                return
            }
            let params = try? envelope.params?.decoded(as: EventsSubscribeParams.self)
            subscribeCursors.append(params?.sinceGeneration)
            try? await transport.send(try RPCEnvelope.response(id: id, result: subscribeReply))

        case .stateSnapshot:
            try? await transport.send(try RPCEnvelope.response(id: id, result: StateSnapshotResult(
                generation: 500, state: ClientStubBackend.sampleState()
            )))

        default:
            try? await transport.send(RPCEnvelope.failure(
                id: id, error: RPCError.methodNotFound(method)
            ))
        }
    }

    /// Push a batch of state changes to the client.
    func emit(events batch: StateEventBatch) async {
        try? await transport.send(try RPCEnvelope.notification(method: .eventState, params: batch))
    }

    func emit(gap: EventGapPayload) async {
        try? await transport.send(try RPCEnvelope.notification(method: .eventGap, params: gap))
    }
}

@Suite("Event delivery to a client", .serialized)
struct EventDeliveryTests {

    private func makePair() -> (RemoteRobot, ScriptedDaemon) {
        let pair = LoopbackTransportPair()
        let daemon = ScriptedDaemon(transport: pair.daemon)
        let connection = RobotConnection(configuration: RobotConnection.Configuration(
            socketPath: "loopback",
            clientName: "test",
            requestTimeout: 5,
            reconnect: .none,
            makeTransport: { _ in pair.client }
        ))
        return (RemoteRobot(connection: connection), daemon)
    }

    private func batch(from first: UInt64, to last: UInt64) -> StateEventBatch {
        let windowID = WindowID(application: ApplicationID(bundleIdentifier: "com.example.App"), discriminator: "n1")
        return StateEventBatch(
            events: (first...last).map {
                StateEvent(change: .windowOpened(windowID, title: "w\($0)"), source: .accessibility, generation: $0)
            },
            generation: last
        )
    }

    @Test("Subscribing resumes from the projection's cursor")
    func subscribeUsesTheCursor() async throws {
        let (remote, daemon) = makePair()
        await daemon.start()
        try await remote.connect()

        // Establish a cursor, then resubscribe as a reconnection would.
        _ = try await remote.currentState()
        await remote.resubscribe()

        let cursors = await daemon.subscribeCursors
        #expect(cursors.last == 500, "resubscribe should resume from the projection's generation")
        await remote.shutdown()
        await daemon.stop()
    }

    @Test("Pushed events advance the projection")
    func eventsAdvanceTheProjection() async throws {
        let (remote, daemon) = makePair()
        await daemon.start()
        try await remote.connect()
        _ = try await remote.currentState()

        await daemon.emit(events: batch(from: 501, to: 505))
        try await Task.sleep(for: .milliseconds(100))

        #expect(await remote.projection.currentGeneration() == 505)
        #expect(await remote.projection.isCurrent)
        await remote.shutdown()
        await daemon.stop()
    }

    @Test("A gap notification triggers a re-snapshot rather than silent divergence")
    func gapTriggersResnapshot() async throws {
        let (remote, daemon) = makePair()
        await daemon.start()
        try await remote.connect()
        _ = try await remote.currentState()

        await daemon.emit(gap: EventGapPayload(
            expectedGeneration: 501, currentGeneration: 9000, reason: .slowConsumer
        ))
        try await Task.sleep(for: .milliseconds(150))

        // The client asked for a fresh snapshot on its own initiative, and is current again.
        let methods = await daemon.receivedMethods
        #expect(methods.filter { $0 == RobotMethod.stateSnapshot.rawValue }.count >= 2)
        #expect(await remote.projection.isCurrent)
        #expect(await remote.projection.status().gapCount == 1)

        await remote.shutdown()
        await daemon.stop()
    }

    @Test("A batch that skips generations is treated as a gap")
    func nonContiguousBatchResnapshots() async throws {
        let (remote, daemon) = makePair()
        await daemon.start()
        try await remote.connect()
        _ = try await remote.currentState()

        // Jump well past the cursor: something in between was missed.
        await daemon.emit(events: batch(from: 900, to: 902))
        try await Task.sleep(for: .milliseconds(150))

        #expect(await remote.projection.status().gapCount == 1)
        #expect(await remote.projection.isCurrent, "the client should have re-snapshotted")
        await remote.shutdown()
        await daemon.stop()
    }

    @Test("A gapped subscribe answer is honoured")
    func gappedSubscribeAnswerResnapshots() async throws {
        let (remote, daemon) = makePair()
        await daemon.setSubscribeReply(EventsSubscribeResult(generation: 9000, replayed: 0, gapped: true))
        await daemon.start()
        try await remote.connect()
        _ = try await remote.currentState()

        await remote.resubscribe()
        try await Task.sleep(for: .milliseconds(150))

        #expect(await remote.projection.status().gapCount >= 1)
        #expect(await remote.projection.isCurrent)
        await remote.shutdown()
        await daemon.stop()
    }

    @Test("A daemon that does not serve events yet degrades quietly")
    func unservedEventsDegradeQuietly() async throws {
        // The caller asked for state, not for a subscription. Failing the whole connection
        // because the daemon is a build behind would be the wrong trade.
        let (remote, daemon) = makePair()
        await daemon.setServesEvents(false)
        await daemon.start()
        let hello = try await remote.connect()

        #expect(!hello.methods.contains(RobotMethod.eventsSubscribe.rawValue))
        await remote.resubscribe()

        // Still usable.
        let state = try await remote.currentState()
        #expect(state.applications.count == 1)
        await remote.shutdown()
        await daemon.stop()
    }

    @Test("Subscribers see events the projection accepted")
    func subscribersSeeEvents() async throws {
        let (remote, daemon) = makePair()
        await daemon.start()
        try await remote.connect()
        _ = try await remote.currentState()

        let stream = await remote.stateEvents()
        let collector = Task { () -> StateEvent? in
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        try await Task.sleep(for: .milliseconds(50))
        await daemon.emit(events: batch(from: 501, to: 501))

        let event = try #require(await collector.value)
        #expect(event.generation == 501)
        await remote.shutdown()
        await daemon.stop()
    }
}
