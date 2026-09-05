import Foundation
import RobotIPC
import RobotKit
import RobotSkills

/// Runs goals in the background and keeps their outcome available afterwards.
///
/// The reason this exists rather than callers simply awaiting `run(goal:)`: a task must outlive
/// the client that asked for it. A GUI that quits, or a CLI that is ctrl-C'd, should not abort a
/// build that is halfway through. `start` therefore returns an identifier immediately and the
/// work continues independently; whoever cares can `await` it, subscribe to its events, or
/// simply come back later and ask.
public actor TaskCoordinator {

    public struct Record: Sendable {
        public var id: String
        public var goal: String
        public var phase: TaskPhase
        public var startedAt: Date
        public var stepCount: Int
        /// Which client started it, when one did. Kept so a disconnect can be reported against
        /// the task, never so the task can be cancelled by it.
        public var originSessionID: String?
        public var result: TaskResult?

        public var summary: TaskSummary {
            TaskSummary(
                taskID: id, goal: goal, phase: phase, startedAt: startedAt,
                stepCount: stepCount, originSessionID: originSessionID
            )
        }
    }

    private var records: [String: Record] = [:]
    private var running: [String: Task<Void, Never>] = [:]
    private var waiters: [String: [CheckedContinuation<TaskResult, any Error>]] = [:]
    private let logger: RobotLogger
    /// Completed records are kept so a client that reconnects can still collect an outcome.
    private let completedLimit: Int
    private var subscribers: [UUID: AsyncStream<TaskEventPayload>.Continuation] = [:]

    public init(logger: RobotLogger = .disabled, completedLimit: Int = 64) {
        self.logger = logger
        self.completedLimit = completedLimit
    }

    /// Begin a goal. Returns as soon as the work is scheduled, never when it finishes.
    @discardableResult
    public func start(
        goal: String,
        originSessionID: String? = nil,
        taskID: String = UUID().uuidString,
        work: @escaping @Sendable () async -> TaskResult
    ) -> String {
        records[taskID] = Record(
            id: taskID, goal: goal, phase: .running, startedAt: Date(),
            stepCount: 0, originSessionID: originSessionID
        )
        logger.info("task", "started", ["taskID": taskID, "goal": goal])
        publish(TaskEventPayload(taskID: taskID, phase: .accepted, message: goal))

        running[taskID] = Task { [weak self] in
            let result = await work()
            await self?.complete(taskID, with: result)
        }
        return taskID
    }

    private func complete(_ taskID: String, with result: TaskResult) {
        running[taskID] = nil
        guard var record = records[taskID] else { return }

        // A task cancelled while in flight keeps that phase: the result it eventually produced
        // describes an abandoned run, not a finished one.
        if record.phase != .cancelled {
            record.phase = .finished
        }
        record.result = result
        record.stepCount = result.results.count
        records[taskID] = record

        let pending = waiters[taskID] ?? []
        waiters[taskID] = nil
        for continuation in pending { continuation.resume(returning: result) }

        logger.info("task", result.success ? "finished" : "failed", [
            "taskID": taskID,
            "strategy": result.strategy.rawValue,
            "seconds": String(format: "%.1f", result.duration),
        ])
        publish(TaskEventPayload(taskID: taskID, phase: record.phase, result: result.payload))
        pruneCompleted()
    }

    /// Wait for a task's outcome.
    ///
    /// The timeout bounds the *wait*, not the task: giving up on listening must never cancel
    /// work that is still making progress.
    public func awaitResult(_ taskID: String, timeout: TimeInterval? = nil) async throws -> TaskResult {
        guard let record = records[taskID] else {
            throw RobotError.invalidArgument("no task with id \(taskID)")
        }
        if let result = record.result { return result }

        return try await withThrowingTaskGroup(of: TaskResult.self) { group in
            group.addTask { [weak self] in
                guard let self else { throw RobotError.internalError("coordinator went away") }
                return try await self.park(taskID)
            }
            if let timeout {
                group.addTask {
                    try await Task.sleep(for: .seconds(timeout))
                    throw RobotError.timeout(waitingFor: "task \(taskID)", seconds: timeout)
                }
            }
            let outcome = try await group.next()!
            group.cancelAll()
            return outcome
        }
    }

    private func park(_ taskID: String) async throws -> TaskResult {
        if let result = records[taskID]?.result { return result }
        return try await withCheckedThrowingContinuation { continuation in
            waiters[taskID, default: []].append(continuation)
        }
    }

    /// Ask a task to stop.
    ///
    /// Cancellation is cooperative and bounded: the Swift task is cancelled and the phase
    /// recorded, but an action already inside an executor runs to completion. Tearing down
    /// mid-keystroke would leave the UI in a state nobody described.
    public func cancel(_ taskID: String) {
        guard var record = records[taskID], record.phase == .running else { return }
        running[taskID]?.cancel()
        record.phase = .cancelled
        records[taskID] = record
        logger.notice("task", "cancelled", ["taskID": taskID])
        publish(TaskEventPayload(taskID: taskID, phase: .cancelled))
    }

    /// Mark in-flight tasks as interrupted. Called when the daemon restarts.
    ///
    /// Deliberately not a resume: the world has moved on, and replaying a half-finished UI
    /// workflow blind is how a form gets submitted twice.
    public func markRunningAsInterrupted() {
        for (id, var record) in records where record.phase == .running {
            record.phase = .interrupted
            records[id] = record
            publish(TaskEventPayload(taskID: id, phase: .interrupted))
        }
    }

    /// Report progress from inside a running task.
    ///
    /// Called by the orchestrator as each action completes, so a client watching a long task
    /// sees it move rather than a silence followed by a verdict.
    public func reportProgress(_ taskID: String, message: String?, actionResult: ActionResult?) {
        guard var record = records[taskID], record.phase == .running else { return }
        if actionResult != nil {
            record.stepCount += 1
            records[taskID] = record
        }
        publish(TaskEventPayload(
            taskID: taskID, phase: .running, message: message, actionResult: actionResult
        ))
    }

    // MARK: - Subscription

    public func events() -> AsyncStream<TaskEventPayload> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<TaskEventPayload>.makeStream(
            bufferingPolicy: .bufferingNewest(256)
        )
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }

    private func publish(_ event: TaskEventPayload) {
        for continuation in subscribers.values {
            continuation.yield(event)
        }
    }

    public func summaries() -> [TaskSummary] {
        records.values
            .sorted { $0.startedAt > $1.startedAt }
            .map(\.summary)
    }

    public func record(_ taskID: String) -> Record? { records[taskID] }

    public func runningCount() -> Int {
        records.values.filter { $0.phase == .running }.count
    }

    /// Note that a client went away. The task keeps running — that is the point of it.
    public func clientDisconnected(sessionID: String) {
        for (id, record) in records where record.originSessionID == sessionID && record.phase == .running {
            logger.info("task", "origin client disconnected; task continues", [
                "taskID": id, "session": sessionID,
            ])
        }
    }

    private func pruneCompleted() {
        let finished = records.values
            .filter { $0.phase != .running }
            .sorted { $0.startedAt > $1.startedAt }
        guard finished.count > completedLimit else { return }
        for record in finished.dropFirst(completedLimit) {
            records[record.id] = nil
        }
    }
}
