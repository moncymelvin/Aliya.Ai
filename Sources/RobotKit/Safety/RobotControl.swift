import Foundation

/// The stop button.
///
/// Every executor calls `checkpoint()` before it does anything to the computer. That is the
/// entire mechanism, and it is deliberately the only one: a kill switch that depends on
/// cooperative polling in a dozen bespoke places is a kill switch that eventually misses a place.
///
/// `pause` blocks the caller until resumed; `stop` throws immediately and keeps throwing until
/// explicitly reset, so a stopped robot cannot be restarted by a stray in-flight task.
public actor RobotControl {
    public enum Mode: String, Sendable, Codable {
        case running
        case paused
        case stopped
    }

    private var mode: Mode = .running
    private var stopReason: String = ""
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let logger: RobotLogger

    public init(logger: RobotLogger = .disabled) {
        self.logger = logger
    }

    public func currentMode() -> Mode { mode }
    public func reason() -> String { stopReason }

    /// Called by every executor immediately before acting.
    ///
    /// Throws `.cancelled` when stopped, suspends while paused, returns when running.
    public func checkpoint() async throws {
        while true {
            switch mode {
            case .running:
                return
            case .stopped:
                throw RobotError.cancelled(reason: stopReason.isEmpty ? "stopped by user" : stopReason)
            case .paused:
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    waiters.append(continuation)
                }
                // Loop again: resuming from pause must re-check, because the robot could have
                // been stopped while this task was parked.
            }
        }
    }

    public func pause() {
        guard mode == .running else { return }
        mode = .paused
        logger.notice("control", "robot paused")
    }

    public func resume() {
        guard mode == .paused else { return }
        mode = .running
        logger.notice("control", "robot resumed")
        releaseWaiters()
    }

    /// Emergency stop. Everything in flight throws at its next checkpoint.
    public func stop(reason: String = "emergency stop") {
        mode = .stopped
        stopReason = reason
        logger.critical("control", "EMERGENCY STOP", ["reason": reason])
        releaseWaiters()
    }

    /// Clear a stop. Separate from `resume` on purpose: recovering from an emergency stop should
    /// be a deliberate act, not something a background task can do by calling resume.
    public func reset() {
        mode = .running
        stopReason = ""
        logger.notice("control", "control reset to running")
        releaseWaiters()
    }

    private func releaseWaiters() {
        let parked = waiters
        waiters.removeAll()
        for continuation in parked { continuation.resume() }
    }
}
