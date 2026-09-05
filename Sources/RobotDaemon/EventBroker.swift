import Foundation
import RobotIPC
import RobotKit

/// Fans the daemon's event streams out to subscribed clients.
///
/// One subscription to the robot, many clients. Each client has its own cursor, its own filter,
/// and its own bounded outbound queue — so one slow consumer cannot delay perception or another
/// client, which is the property the whole design turns on.
///
/// The contract with a client is deliberately narrow: contiguous generations may be applied
/// incrementally, and anything else is a gap that demands a fresh snapshot. The broker never
/// tries to patch over a hole, because a client that silently diverges will confidently address
/// a window that has closed.
public actor EventBroker {

    /// How many undelivered notifications a client may accumulate.
    ///
    /// Past this the client is declared behind: its queue is dropped, a single `event.gap`
    /// replaces it, and it re-snapshots. Buffering further would trade an honest gap for
    /// unbounded memory and ever-staler events.
    public static let defaultQueueDepth = 256

    private struct Subscriber {
        let sessionID: String
        var kinds: Set<EventKind>
        var minimumLogLevel: LogLevel?
        /// Last generation this client is known to have received.
        var cursor: UInt64
        /// Set while a gap notification is queued but not yet sent.
        ///
        /// Cleared as soon as the gap is on its way. It exists only to avoid queuing a second
        /// gap behind the first — *not* to stop delivery, which would starve a client whose
        /// recovery is to re-snapshot rather than to resubscribe.
        var isGapped: Bool
        var queue: [RPCEnvelope]
        var pump: Task<Void, Never>?
        let send: @Sendable (RPCEnvelope) async -> Bool
        var waiter: CheckedContinuation<RPCEnvelope?, Never>?
        var isClosed: Bool
    }

    private var subscribers: [String: Subscriber] = [:]
    private let backend: any DaemonBackend
    private let logger: RobotLogger
    private let queueDepth: Int
    private var sourceTasks: [Task<Void, Never>] = []
    private var isRunning = false

    /// Told when a task ends, so task-scoped approval grants end with it.
    private let approvals: ApprovalRouter?

    public init(
        backend: any DaemonBackend,
        logger: RobotLogger = .disabled,
        queueDepth: Int = EventBroker.defaultQueueDepth,
        approvals: ApprovalRouter? = nil
    ) {
        self.backend = backend
        self.logger = logger
        self.queueDepth = queueDepth
        self.approvals = approvals
    }

    // MARK: - Lifecycle

    public func start() async {
        guard !isRunning else { return }
        isRunning = true

        let stateStream = await backend.stateEvents()
        sourceTasks.append(Task { [weak self] in
            for await batch in stateStream {
                await self?.publish(state: batch)
            }
        })

        let taskStream = await backend.taskEvents()
        sourceTasks.append(Task { [weak self, approvals] in
            for await event in taskStream {
                // Approvals granted "for the rest of this task" end with the task. Doing it here
                // rather than in the orchestrator means it happens however the task ended —
                // finished, cancelled, or interrupted by a daemon restart.
                switch event.phase {
                case .finished, .cancelled, .interrupted:
                    await approvals?.endTask(event.taskID)
                case .accepted, .running:
                    break
                }
                await self?.publish(task: event)
            }
        })

        logger.info("events", "broker started")
    }

    public func stop() {
        isRunning = false
        for task in sourceTasks { task.cancel() }
        sourceTasks.removeAll()
        for id in subscribers.keys { closeSubscriber(id) }
        subscribers.removeAll()
    }

    public func subscriberCount() -> Int { subscribers.count }

    // MARK: - Subscription

    /// Register a client and replay whatever it missed.
    ///
    /// Returns `gapped: true` when the requested cursor is older than anything still in history.
    /// Reporting that in the very first response is deliberate: a client that learns it is behind
    /// only later has already acted on a stale projection.
    public func subscribe(
        sessionID: String,
        kinds: Set<EventKind>,
        sinceGeneration: UInt64?,
        minimumLogLevel: LogLevel?,
        send: @escaping @Sendable (RPCEnvelope) async -> Bool
    ) async -> EventsSubscribeResult {
        closeSubscriber(sessionID)

        let current = await backend.currentGeneration()
        let oldest = await backend.oldestReplayableGeneration()

        var replayed: [StateEvent] = []
        var gapped = false
        var cursor = current

        if let since = sinceGeneration {
            if since + 1 < oldest {
                // The client has been away longer than the history ring.
                gapped = true
                cursor = current
            } else {
                replayed = await backend.events(since: since)
                cursor = since
            }
        }

        var subscriber = Subscriber(
            sessionID: sessionID, kinds: kinds, minimumLogLevel: minimumLogLevel,
            cursor: cursor, isGapped: gapped, queue: [], pump: nil,
            send: send, waiter: nil, isClosed: false
        )
        subscribers[sessionID] = subscriber
        startPump(sessionID)

        if gapped {
            enqueue(
                sessionID,
                try? RPCEnvelope.notification(method: .eventGap, params: EventGapPayload(
                    expectedGeneration: sinceGeneration ?? 0,
                    currentGeneration: current,
                    reason: .historyEvicted
                ))
            )
            // Delivery resumes immediately. The client re-snapshots on its own and its
            // projection discards anything it cannot apply; withholding events until it
            // resubscribed would leave it silently starved.
            subscribers[sessionID]?.isGapped = false
        } else if kinds.contains(.state), !replayed.isEmpty {
            enqueue(
                sessionID,
                try? RPCEnvelope.notification(method: .eventState, params: StateEventBatch(
                    events: replayed, generation: replayed.map(\.generation).max() ?? cursor
                ))
            )
            subscriber.cursor = replayed.map(\.generation).max() ?? cursor
            subscribers[sessionID]?.cursor = subscriber.cursor
        }

        logger.info("events", "client subscribed", [
            "session": sessionID,
            "kinds": kinds.map(\.rawValue).sorted().joined(separator: ","),
            "since": sinceGeneration.map(String.init) ?? "now",
            "replayed": "\(replayed.count)",
            "gapped": "\(gapped)",
        ])

        return EventsSubscribeResult(
            generation: subscribers[sessionID]?.cursor ?? current,
            replayed: replayed.count,
            gapped: gapped
        )
    }

    public func unsubscribe(sessionID: String) {
        guard subscribers[sessionID] != nil else { return }
        closeSubscriber(sessionID)
        subscribers[sessionID] = nil
        logger.debug("events", "client unsubscribed", ["session": sessionID])
    }

    // MARK: - Publishing

    private func publish(state events: [StateEvent]) {
        guard let generation = events.map(\.generation).max() else { return }
        let batch = StateEventBatch(events: events, generation: generation)
        guard let envelope = try? RPCEnvelope.notification(method: .eventState, params: batch) else { return }

        for (id, subscriber) in subscribers where subscriber.kinds.contains(.state) {
            guard !subscriber.isGapped else { continue }
            subscribers[id]?.cursor = generation
            enqueue(id, envelope)
        }
    }

    private func publish(task event: TaskEventPayload) {
        guard let envelope = try? RPCEnvelope.notification(method: .eventTask, params: event) else { return }
        for (id, subscriber) in subscribers where subscriber.kinds.contains(.task) {
            enqueue(id, envelope)
        }
    }

    /// Forward log records. Called from the relay sink the robot writes into.
    public func publish(logs events: [LogEvent]) {
        guard !events.isEmpty else { return }
        for (id, subscriber) in subscribers where subscriber.kinds.contains(.log) {
            let filtered = subscriber.minimumLogLevel.map { level in
                events.filter { $0.level >= level }
            } ?? events
            guard !filtered.isEmpty else { continue }
            guard let envelope = try? RPCEnvelope.notification(
                method: .eventLog, params: LogEventBatch(events: filtered)
            ) else { continue }
            enqueue(id, envelope)
        }
    }

    // MARK: - Per-client queueing

    private func enqueue(_ sessionID: String, _ envelope: RPCEnvelope?) {
        guard let envelope, var subscriber = subscribers[sessionID], !subscriber.isClosed else { return }

        // Hand straight to a waiting pump rather than queueing, so a keeping-up client never
        // pays for the buffer.
        if let waiter = subscriber.waiter {
            subscriber.waiter = nil
            subscribers[sessionID] = subscriber
            waiter.resume(returning: envelope)
            return
        }

        guard subscriber.queue.count < queueDepth else {
            // The client is too slow. Drop what it has not read and tell it once — an honest
            // gap beats unbounded memory and events that are stale by the time they arrive.
            logger.warning("events", "client fell behind; dropping queue and signalling a gap", [
                "session": sessionID, "dropped": "\(subscriber.queue.count)",
            ])
            subscriber.queue.removeAll()
            subscriber.isGapped = true
            subscribers[sessionID] = subscriber

            if let gap = try? RPCEnvelope.notification(method: .eventGap, params: EventGapPayload(
                expectedGeneration: subscriber.cursor,
                currentGeneration: subscriber.cursor,
                reason: .slowConsumer
            )) {
                subscribers[sessionID]?.queue = [gap]
            }
            subscribers[sessionID]?.isGapped = false
            return
        }

        subscriber.queue.append(envelope)
        subscribers[sessionID] = subscriber
    }

    private func startPump(_ sessionID: String) {
        let pump = Task { [weak self] in
            while let envelope = await self?.nextEnvelope(sessionID) {
                guard let delivered = await self?.deliver(sessionID, envelope), delivered else {
                    await self?.unsubscribe(sessionID: sessionID)
                    return
                }
            }
        }
        subscribers[sessionID]?.pump = pump
    }

    private func nextEnvelope(_ sessionID: String) async -> RPCEnvelope? {
        guard var subscriber = subscribers[sessionID], !subscriber.isClosed else { return nil }
        if !subscriber.queue.isEmpty {
            let envelope = subscriber.queue.removeFirst()
            subscribers[sessionID] = subscriber
            return envelope
        }
        return await withCheckedContinuation { continuation in
            subscribers[sessionID]?.waiter = continuation
        }
    }

    private func deliver(_ sessionID: String, _ envelope: RPCEnvelope) async -> Bool {
        guard let send = subscribers[sessionID]?.send else { return false }
        return await send(envelope)
    }

    private func closeSubscriber(_ sessionID: String) {
        guard var subscriber = subscribers[sessionID] else { return }
        subscriber.isClosed = true
        let waiter = subscriber.waiter
        subscriber.waiter = nil
        subscriber.pump?.cancel()
        subscribers[sessionID] = subscriber
        waiter?.resume(returning: nil)
    }
}

/// A log sink that forwards to a broker installed later.
///
/// The robot's logger is built during `Robot.bootstrap`, before the broker exists. A relay lets
/// the sink be attached up front and pointed at the broker once there is one, rather than
/// polling for records after the fact and both missing and repeating them.
public final class EventRelayLogSink: LogSink, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable ([LogEvent]) -> Void)?

    public init() {}

    public func setHandler(_ handler: @escaping @Sendable ([LogEvent]) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        self.handler = handler
    }

    public func write(_ event: LogEvent) {
        lock.lock()
        let handler = self.handler
        lock.unlock()
        handler?([event])
    }
}
