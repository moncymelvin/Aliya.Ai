import Foundation

/// Run an operation, or fail with a timeout if it does not finish in time.
///
/// ## Why not a task group
///
/// The obvious implementation — race the operation against a sleeping child in a
/// `withThrowingTaskGroup` — does not work for the case this exists for. A task group waits for
/// every child to finish before it returns, even when one of them has thrown, so a child that is
/// stuck forever keeps the group stuck forever: the timeout fires, and nothing happens.
///
/// That is precisely the situation here. ScreenCaptureKit has been observed to accept a request
/// and never call back — the stream reports an error through its delegate and the `async` call
/// that started it simply never returns — and a bridged Objective-C continuation cannot be
/// cancelled from outside. So the operation is started in a detached task and *abandoned* if it
/// runs late. It goes on running; Swift prints a leaked-continuation warning when its context is
/// discarded, and that warning is the honest record of what happened.
///
/// This is about the caller getting an answer, not about stopping the work. A robot that reports
/// "the capture timed out" is usable. One that hangs is not.
///
/// - Parameters:
///   - seconds: how long the operation may take.
///   - what: what is being waited for, for the error message.
///   - operation: the work. It must be safe to abandon.
public func withDeadline<T: Sendable>(
    seconds: Double,
    describing what: String,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let gate = DeadlineGate<T>()

    let work = Task.detached {
        do {
            gate.finish(.success(try await operation()))
        } catch {
            gate.finish(.failure(error))
        }
    }
    let timer = Task.detached {
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        gate.finish(.failure(RobotError.timeout(waitingFor: what, seconds: seconds)))
    }
    defer {
        timer.cancel()
        // Deliberately *not* cancelling `work`: a bridged framework call ignores cancellation,
        // and cancelling a task whose continuation never resumes changes nothing.
        _ = work
    }

    return try await gate.value()
}

/// Whichever finishes first wins, and the loser is ignored.
private final class DeadlineGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, any Error>?
    private var continuation: CheckedContinuation<T, any Error>?

    func finish(_ outcome: Result<T, any Error>) {
        let waiting: CheckedContinuation<T, any Error>? = lock.withLock {
            guard result == nil else { return nil }
            result = outcome
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: outcome)
    }

    func value() async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let settled: Result<T, any Error>? = lock.withLock {
                if let result { return result }
                self.continuation = continuation
                return nil
            }
            if let settled { continuation.resume(with: settled) }
        }
    }
}
