import Darwin
import Foundation

/// A `MessageTransport` over a connected Unix socket.
///
/// Lives beside the protocol rather than in the daemon because both ends need it: the daemon
/// wraps a descriptor it accepted, the client wraps one it connected. One implementation means
/// a framing or blocking mistake cannot be made on one side only.
///
/// This is where NDJSON framing lives — and the only place it lives. A stream socket delivers
/// bytes with no message boundaries, so one is imposed here; the protocol above never sees it,
/// which is what lets the same methods run over a WebSocket later with no framing at all.
///
/// Reads are driven by a `DispatchSourceRead` rather than a thread per connection: a control
/// socket may hold a GUI, a CLI and two bridges open for hours, and four parked threads to do
/// nothing is a poor trade.
public final class UnixSocketTransport: MessageTransport, @unchecked Sendable {

    private let descriptor: Int32
    private let queue: DispatchQueue
    private var readSource: DispatchSourceRead?

    private let lock = NSLock()
    private var framer: NDJSONFramer
    private var pending: [Data] = []
    private var waiters: [CheckedContinuation<Data?, any Error>] = []
    private var isClosed = false
    private var failure: (any Error)?

    /// How long a write may block before the peer is treated as wedged.
    ///
    /// A client that stops reading must not be able to stall the daemon. Local writes of a few
    /// kilobytes complete immediately; anything that cannot finish in this window is a client
    /// problem, and the connection is torn down rather than allowed to hold a queue.
    private let writeDeadline: TimeInterval

    public init(
        descriptor: Int32,
        maximumFrameBytes: Int = RPCCodec.maximumMessageBytes,
        writeDeadline: TimeInterval = 5,
        label: String = "com.airobot.daemon.connection"
    ) {
        self.descriptor = descriptor
        self.framer = NDJSONFramer(maximumFrameBytes: maximumFrameBytes)
        self.writeDeadline = writeDeadline
        self.queue = DispatchQueue(label: label)

        // Non-blocking so the read source never stalls its queue, and so a partial write reports
        // EAGAIN instead of parking.
        let flags = fcntl(descriptor, F_GETFL, 0)
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
        // Writing to a socket whose peer has gone would otherwise raise SIGPIPE and kill the
        // daemon. One disconnecting client must never do that.
        var noSignal: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))

        startReading()
    }

    // MARK: - Reading

    private func startReading() {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in
            self?.drainReadable()
        }
        source.setCancelHandler { [descriptor] in
            // Qualified: unqualified `close` resolves to this type's own method.
            Darwin.close(descriptor)
        }
        readSource = source
        source.resume()
    }

    private func drainReadable() {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { pointer in
                read(descriptor, pointer.baseAddress, pointer.count)
            }

            if bytesRead > 0 {
                let chunk = Data(buffer[0..<bytesRead])
                do {
                    let frames = try appendToFramer(chunk)
                    for frame in frames { deliver(frame) }
                } catch {
                    // An oversized or malformed stream is not recoverable: the framer has no way
                    // to find the next real boundary.
                    finish(with: error)
                    return
                }
                continue
            }

            if bytesRead == 0 {
                finish(with: nil)   // clean end of stream
                return
            }

            switch errno {
            case EAGAIN, EWOULDBLOCK:
                return              // drained for now; the source fires again
            case EINTR:
                continue
            default:
                finish(with: RPCTransportError.malformedMessage(
                    detail: "read failed: \(String(cString: strerror(errno)))"
                ))
                return
            }
        }
    }

    private func appendToFramer(_ chunk: Data) throws -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        return try framer.append(chunk)
    }

    private func deliver(_ frame: Data) {
        lock.lock()
        if let waiter = waiters.first {
            waiters.removeFirst()
            lock.unlock()
            waiter.resume(returning: frame)
            return
        }
        pending.append(frame)
        lock.unlock()
    }

    private func finish(with error: (any Error)?) {
        lock.lock()
        guard !isClosed else { lock.unlock(); return }
        isClosed = true
        failure = error
        let parked = waiters
        waiters.removeAll()
        let hasPending = !pending.isEmpty
        lock.unlock()

        // Anything already buffered is still delivered; only waiters with nothing to give are
        // resolved now.
        if !hasPending {
            for waiter in parked {
                if let error {
                    waiter.resume(throwing: error)
                } else {
                    waiter.resume(returning: nil)
                }
            }
        } else {
            for waiter in parked { waiter.resume(returning: nil) }
        }

        readSource?.cancel()
        readSource = nil
    }

    public func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !pending.isEmpty {
                let frame = pending.removeFirst()
                lock.unlock()
                continuation.resume(returning: frame)
                return
            }
            if isClosed {
                let error = failure
                lock.unlock()
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: nil)
                }
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    // MARK: - Writing

    public func send(_ message: Data) async throws {
        let framed = try NDJSONFramer.frame(message)

        // `withLock` rather than lock()/unlock(): the bare calls are unavailable from an async
        // context in Swift 6, because a suspension between them would hold the lock across an
        // await.
        guard lock.withLock({ !isClosed }) else { throw RPCTransportError.closed }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            // Serialised on the connection's own queue: two concurrent sends must not interleave
            // halves of two messages into one stream.
            queue.async { [self] in
                do {
                    try writeAll(framed)
                    continuation.resume()
                } catch {
                    finish(with: error)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func writeAll(_ data: Data) throws {
        var offset = 0
        let deadline = Date().addingTimeInterval(writeDeadline)

        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }

            while offset < buffer.count {
                let written = write(descriptor, base.advanced(by: offset), buffer.count - offset)

                if written > 0 {
                    offset += written
                    continue
                }

                switch errno {
                case EINTR:
                    continue
                case EAGAIN, EWOULDBLOCK:
                    guard Date() < deadline else {
                        throw RPCTransportError.timedOut(seconds: writeDeadline)
                    }
                    // Wait for the socket to become writable rather than spinning.
                    var descriptorSet = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&descriptorSet, 1, 50)
                default:
                    throw RPCTransportError.malformedMessage(
                        detail: "write failed: \(String(cString: strerror(errno)))"
                    )
                }
            }
        }
    }

    // MARK: - Closing

    public func close() async {
        finish(with: nil)
    }

    /// Synchronous close, for teardown paths that are not async.
    public func closeNow() {
        finish(with: nil)
    }

    public var isOpen: Bool {
        lock.withLock { !isClosed }
    }

    // MARK: - Connecting

    /// Connect to a listening Unix socket.
    ///
    /// Throws rather than returning nil, so a caller can tell "nothing is listening" from any
    /// other failure. That difference decides whether a CLI quietly falls back to embedded mode
    /// or reports a real problem, and conflating them would hide a broken daemon behind a
    /// working-looking fallback.
    public static func connect(to path: String, writeDeadline: TimeInterval = 5) throws -> UnixSocketTransport {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)

        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else {
            throw RPCTransportError.connectFailed(
                path: path,
                detail: "socket path is \(bytes.count) bytes; sun_path holds \(capacity - 1)"
            )
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw RPCTransportError.connectFailed(path: path, detail: String(cString: strerror(errno)))
        }

        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(descriptor, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw RPCTransportError.connectFailed(path: path, detail: String(cString: strerror(code)))
        }

        return UnixSocketTransport(descriptor: descriptor, writeDeadline: writeDeadline, label: "com.airobot.client")
    }
}
