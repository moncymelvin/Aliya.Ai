import Darwin
import Foundation

/// Runs blocking accessibility reads across several applications at once.
///
/// Every `AXUIElement` call is a synchronous IPC round trip into the target application —
/// measured at roughly 9 ms here. Reading thirty applications one after another therefore costs
/// seconds, and it costs them for no reason: the applications are separate processes, and a call
/// into Finder has nothing to wait for behind a call into Xcode.
///
/// Deliberately *not* a `TaskGroup`. These calls block their thread, and blocking Swift's
/// cooperative pool starves every other task in the process — including the daemon's socket
/// handling. `concurrentPerform` on a dedicated queue keeps the blocking where it belongs.
enum AXConcurrency {
    private static let queue = DispatchQueue(
        label: "com.airobot.ax-read",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Map over inputs concurrently, preserving order.
    static func map<Input: Sendable, Output: Sendable>(
        _ inputs: [Input],
        _ body: @escaping @Sendable (Input) -> Output
    ) async -> [Output] {
        guard !inputs.isEmpty else { return [] }
        // One item is not worth a queue hop.
        if inputs.count == 1 { return [body(inputs[0])] }

        return await withCheckedContinuation { continuation in
            queue.async {
                let results = ResultBox<Output>(count: inputs.count)
                DispatchQueue.concurrentPerform(iterations: inputs.count) { index in
                    results.set(index, body(inputs[index]))
                }
                continuation.resume(returning: results.collect())
            }
        }
    }

    /// Ordered, lock-protected collection point for concurrent workers.
    private final class ResultBox<Value>: @unchecked Sendable {
        private var storage: [Value?]
        private let lock = NSLock()

        init(count: Int) {
            storage = Array(repeating: nil, count: count)
        }

        func set(_ index: Int, _ value: Value) {
            lock.lock()
            storage[index] = value
            lock.unlock()
        }

        func collect() -> [Value] {
            lock.lock()
            defer { lock.unlock() }
            return storage.compactMap { $0 }
        }
    }
}
