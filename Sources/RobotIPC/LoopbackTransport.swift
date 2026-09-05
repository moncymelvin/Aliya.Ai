import Foundation

/// An in-memory transport pair.
///
/// Lets the entire client-to-daemon conversation — handshake, requests, notifications, the
/// approval round trip — be exercised in a unit test with no socket, no daemon process and no
/// macOS permission. The protocol's correctness is a property of the protocol, and testing it
/// should not require a running computer-control robot.
public struct LoopbackTransportPair: Sendable {
    public let client: any MessageTransport
    public let daemon: any MessageTransport

    public init(maximumQueuedMessages: Int = 1024) {
        let clientToDaemon = LoopbackChannel(capacity: maximumQueuedMessages)
        let daemonToClient = LoopbackChannel(capacity: maximumQueuedMessages)
        client = LoopbackEndpoint(outbound: clientToDaemon, inbound: daemonToClient)
        daemon = LoopbackEndpoint(outbound: daemonToClient, inbound: clientToDaemon)
    }
}

/// One direction of a loopback pair: an async queue with a bounded backlog.
actor LoopbackChannel {
    private var queued: [Data] = []
    private var waiters: [CheckedContinuation<Data?, Never>] = []
    private var isClosed = false
    private let capacity: Int

    init(capacity: Int) {
        self.capacity = capacity
    }

    func send(_ message: Data) throws {
        guard !isClosed else { throw RPCTransportError.closed }

        // Hand straight to a waiting reader rather than queueing, so a test that awaits a
        // response before the peer sends it does not depend on scheduling order.
        if let waiter = waiters.first {
            waiters.removeFirst()
            waiter.resume(returning: message)
            return
        }

        guard queued.count < capacity else {
            throw RPCTransportError.messageTooLarge(bytes: queued.count, limit: capacity)
        }
        queued.append(message)
    }

    func receive() async -> Data? {
        if !queued.isEmpty {
            return queued.removeFirst()
        }
        if isClosed {
            return nil
        }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        let pending = waiters
        waiters.removeAll()
        // Everything blocked on a read observes end-of-stream rather than hanging.
        for continuation in pending { continuation.resume(returning: nil) }
    }
}

struct LoopbackEndpoint: MessageTransport {
    let outbound: LoopbackChannel
    let inbound: LoopbackChannel

    func send(_ message: Data) async throws {
        try await outbound.send(message)
    }

    func receive() async throws -> Data? {
        await inbound.receive()
    }

    func close() async {
        // Close both directions: the peer sees end-of-stream, and this side's own pending read
        // resolves instead of waiting for a message that will never come.
        await outbound.close()
        await inbound.close()
    }
}
