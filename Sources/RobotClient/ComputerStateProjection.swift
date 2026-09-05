import Foundation
import RobotIPC
import RobotKit

/// A client's read-only copy of the daemon's world model.
///
/// A *projection*, not a state graph. It applies event batches while their generations run
/// contiguously and re-snapshots when they do not. It never observes anything itself, never
/// holds an `AXElement`, and cannot resolve an `ElementID` to anything actionable — all of that
/// is daemon-side and cannot cross a process boundary.
///
/// The consequence worth stating plainly: an `ElementID` a caller reads out of this is a
/// reference into a snapshot, not a durable handle and not authorization to act. Acting means
/// sending a query and letting the daemon resolve it against its own live state.
public actor ComputerStateProjection {

    public struct Status: Sendable, Hashable {
        /// The generation this projection is current to. This is the resume cursor, and the only
        /// synchronisation mechanism there is.
        public var generation: UInt64
        public var lastUpdated: Date
        /// True when the projection is known to be behind and awaiting a re-snapshot.
        public var needsResync: Bool
        public var appliedEventCount: Int
        public var gapCount: Int
    }

    private var state = ComputerState()
    private var generation: UInt64 = 0
    private var lastUpdated = Date()
    private var needsResync = true
    private var appliedEventCount = 0
    private var gapCount = 0
    private let logger: RobotLogger

    private var continuations: [UUID: AsyncStream<StateEvent>.Continuation] = [:]

    public init(logger: RobotLogger = .disabled) {
        self.logger = logger
    }

    public func status() -> Status {
        Status(
            generation: generation,
            lastUpdated: lastUpdated,
            needsResync: needsResync,
            appliedEventCount: appliedEventCount,
            gapCount: gapCount
        )
    }

    public func snapshot() -> ComputerState { state }
    public func currentGeneration() -> UInt64 { generation }
    public var isCurrent: Bool { !needsResync }

    /// Install a snapshot from the daemon. Clears any outstanding resync.
    public func apply(snapshot result: StateSnapshotResult) {
        state = result.state
        generation = result.generation
        lastUpdated = Date()
        needsResync = false
        logger.debug("projection", "snapshot applied", [
            "generation": "\(result.generation)",
            "elements": "\(result.state.elements.count)",
        ])
    }

    /// Apply a batch of changes.
    ///
    /// Returns false when the batch cannot be applied because the projection has fallen behind.
    /// The caller re-snapshots; nothing here tries to patch over the hole, because a projection
    /// that silently diverges will confidently address a window that has closed.
    @discardableResult
    public func apply(events batch: StateEventBatch) -> Bool {
        guard !needsResync else { return false }

        // Contiguity is judged on the batch's own generations, not on its size: a batch that
        // starts after where we are means something in between was missed.
        if let firstGeneration = batch.events.map(\.generation).min(), firstGeneration > generation + 1 {
            markGap(reason: .historyEvicted, expected: generation + 1, current: batch.generation)
            return false
        }

        for event in batch.events where event.generation > generation {
            publish(event)
            appliedEventCount += 1
        }
        generation = max(generation, batch.generation)
        lastUpdated = Date()
        return true
    }

    /// The daemon says we are behind.
    public func apply(gap: EventGapPayload) {
        markGap(reason: gap.reason, expected: gap.expectedGeneration, current: gap.currentGeneration)
    }

    private func markGap(reason: EventGapPayload.GapReason, expected: UInt64, current: UInt64) {
        needsResync = true
        gapCount += 1
        logger.notice("projection", "event gap; a re-snapshot is required", [
            "reason": reason.rawValue,
            "expected": "\(expected)",
            "current": "\(current)",
        ])
    }

    /// Adopt a cursor a caller already holds.
    ///
    /// For a client that persisted its generation across a restart and wants to resume from it
    /// rather than re-downloading a snapshot. If the daemon has since evicted that far back it
    /// answers `gapped`, and the client re-snapshots — so trusting the cursor here is safe.
    public func resume(from generation: UInt64) {
        self.generation = generation
        needsResync = false
        lastUpdated = Date()
    }

    /// Called when the connection drops.
    ///
    /// Marked stale rather than cleared: showing the last known state greyed out is more useful
    /// than showing nothing, as long as nothing mistakes it for current.
    public func markDisconnected() {
        needsResync = true
    }

    // MARK: Events out

    public func events() -> AsyncStream<StateEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<StateEvent>.makeStream(bufferingPolicy: .bufferingNewest(256))
        continuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    private func removeSubscriber(_ id: UUID) {
        continuations[id] = nil
    }

    private func publish(_ event: StateEvent) {
        for continuation in continuations.values {
            continuation.yield(event)
        }
    }
}
