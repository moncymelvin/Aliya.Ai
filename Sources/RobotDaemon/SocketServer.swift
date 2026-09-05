import Darwin
import Foundation
import RobotIPC
import RobotKit
import Security

/// Accepts connections on the control socket and vets every one of them.
///
/// The vetting happens *before* any protocol work: identity is established from the connected
/// descriptor, the policy decides, and a refused peer never reaches the framer, let alone the
/// router. That ordering is the point — an unauthorized caller should not be able to reach code
/// that parses its input.
public actor SocketServer {

    public struct Configuration: Sendable {
        public var policy: PeerIdentityPolicy
        /// Requirement a peer must satisfy. Nil means the check is not performed, which the
        /// policy only tolerates when `requiresDesignatedRequirement` is false.
        public var requirementText: String?
        public var maximumConnections: Int
        public var handshakeTimeout: TimeInterval

        public init(
            policy: PeerIdentityPolicy,
            requirementText: String? = nil,
            maximumConnections: Int = 32,
            handshakeTimeout: TimeInterval = 10
        ) {
            self.policy = policy
            self.requirementText = requirementText
            self.maximumConnections = maximumConnections
            self.handshakeTimeout = handshakeTimeout
        }
    }

    private let listeningDescriptor: Int32
    private let ownsDescriptor: Bool
    private let configuration: Configuration
    private let requirement: SecRequirement?
    private let backend: any DaemonBackend
    private let facts: DaemonFacts
    private let broker: EventBroker?
    private let approvals: ApprovalRouter?
    private let logger: RobotLogger

    private var connections: [String: ConnectionHandler] = [:]
    private var acceptSource: DispatchSourceRead?
    private var isStopped = false
    private let acceptQueue = DispatchQueue(label: "com.airobot.daemon.accept")

    public init(
        listeningDescriptor: Int32,
        ownsDescriptor: Bool,
        configuration: Configuration,
        backend: any DaemonBackend,
        facts: DaemonFacts,
        broker: EventBroker? = nil,
        approvals: ApprovalRouter? = nil,
        logger: RobotLogger = .disabled
    ) throws {
        self.listeningDescriptor = listeningDescriptor
        self.ownsDescriptor = ownsDescriptor
        self.configuration = configuration
        self.backend = backend
        self.facts = facts
        self.broker = broker
        self.approvals = approvals
        self.logger = logger

        if let text = configuration.requirementText {
            guard let parsed = PeerIdentityExtractor.makeRequirement(text) else {
                throw DaemonError.socketSetupFailed("SecRequirementCreateWithString(\(text))", errno: 0)
            }
            self.requirement = parsed
        } else {
            self.requirement = nil
        }
    }

    // MARK: - Listening descriptors

    /// Bind and listen on a path. Used for development and tests; production uses launchd.
    public static func bind(to path: String, backlog: Int32 = 16) throws -> Int32 {
        try SocketPath.validate(path)
        try SocketPath.prepareDirectory(for: path)

        // Only meaningful on this path: launchd owns the socket in production, so there is never
        // a leftover file to reason about.
        if FileManager.default.fileExists(atPath: path) {
            guard !SocketPath.isSocketLive(at: path) else {
                throw DaemonError.alreadyRunning(lockPath: path)
            }
            try? FileManager.default.removeItem(atPath: path)
        }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw DaemonError.socketSetupFailed("socket", errno: errno)
        }
        // Immediately, not later in `start()`. macOS has no atomic `SOCK_CLOEXEC`, so the window
        // cannot be closed entirely, but anything forked after this line — a shell session, a
        // command the robot runs — must not inherit the control socket. A child holding it both
        // leaks an authorized channel and keeps the socket alive after the daemon closes it.
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard SocketPath.fillPath(path, into: &address) else {
            close(descriptor)
            throw DaemonError.invalidSocketPath(path, reason: "does not fit in sun_path")
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        // Create the socket with owner-only permissions from the outset. Setting the mode after
        // bind() leaves a window in which it is world-connectable.
        let previousMask = umask(0o077)
        defer { umask(previousMask) }

        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.bind(descriptor, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            close(descriptor)
            throw DaemonError.socketSetupFailed("bind(\(path))", errno: code)
        }

        guard listen(descriptor, backlog) == 0 else {
            let code = errno
            close(descriptor)
            throw DaemonError.socketSetupFailed("listen", errno: code)
        }

        // Belt and braces: correct the mode even if the umask was overridden somewhere.
        chmod(path, 0o600)
        return descriptor
    }

    // MARK: - Lifecycle

    public func start() {
        guard acceptSource == nil, !isStopped else { return }

        // Non-blocking, and not optional.
        //
        // The event handler below drains the backlog in a loop, and on a *blocking* listener the
        // call after the last pending connection parks the dispatch queue's thread inside
        // `accept()` — forever, since nothing else is coming. That leaks a thread per daemon and,
        // worse, leaves the source's queue permanently occupied, so its cancel handler can never
        // run and the socket cannot be shut down cleanly. The descriptor may also have come from
        // launchd, whose flags are not ours to assume, so this is set here rather than at bind.
        let flags = fcntl(listeningDescriptor, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(listeningDescriptor, F_SETFL, flags | O_NONBLOCK) }

        // Never inherited across an exec. The daemon forks shells and runs commands; a child
        // process holding the control socket both leaks authority and keeps the socket alive
        // after the daemon has closed it.
        _ = fcntl(listeningDescriptor, F_SETFD, FD_CLOEXEC)

        let source = DispatchSource.makeReadSource(fileDescriptor: listeningDescriptor, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            // The accept itself is synchronous; everything after it hops onto the actor.
            while let accepted = SocketServer.acceptOne(self.listeningDescriptor) {
                Task { await self.admit(accepted) }
            }
        }
        acceptSource = source
        source.resume()

        logger.info("daemon", "listening for control connections", [
            "policy": configuration.policy.allowUnsignedPeers ? "development" : "pinned",
            "requirement": configuration.requirementText ?? "<none>",
        ])
    }

    private nonisolated static func acceptOne(_ listeningDescriptor: Int32) -> Int32? {
        var address = sockaddr()
        var length = socklen_t(MemoryLayout<sockaddr>.size)
        let accepted = accept(listeningDescriptor, &address, &length)
        guard accepted >= 0 else { return nil }
        return accepted
    }

    public func stop() async {
        guard !isStopped else { return }
        isStopped = true

        // The listening descriptor is closed inside the source's cancel handler, and `stop()`
        // waits for that handler to run.
        //
        // Closing it alongside `cancel()` is undefined: cancellation is asynchronous, and a
        // `close()` racing it can leave the socket still accepting after `stop()` has returned.
        // That surfaces as "another daemon already holds this socket" when the next one starts
        // on the same path — intermittently, which is the worst way for it to surface. GCD runs
        // the cancel handler exactly once, after the source has given the descriptor back.
        if let source = acceptSource {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                source.setCancelHandler { [ownsDescriptor, descriptor = listeningDescriptor] in
                    if ownsDescriptor { close(descriptor) }
                    continuation.resume()
                }
                source.cancel()
            }
        } else if ownsDescriptor {
            close(listeningDescriptor)
        }
        acceptSource = nil

        let open = connections.values
        connections.removeAll()
        for connection in open {
            await connection.shutdown()
        }
        await facts.setConnectedClientCount(0)

        logger.info("daemon", "stopped listening")
    }

    public func connectionCount() -> Int { connections.count }

    // MARK: - Admission

    private func admit(_ descriptor: Int32) async {
        guard !isStopped else {
            close(descriptor)
            return
        }

        guard connections.count < configuration.maximumConnections else {
            logger.warning("daemon", "refusing connection: too many clients", [
                "limit": "\(configuration.maximumConnections)",
            ])
            close(descriptor)
            return
        }

        // Identity first. Nothing the peer sent has been read at this point, and nothing will be
        // unless it passes.
        let peer = PeerIdentityExtractor.identity(forConnectedSocket: descriptor, requirement: requirement)
        let decision = configuration.policy.evaluate(peer)

        guard decision.isAllowed else {
            let reason = decision.denialReason ?? .signatureIndeterminate
            var detail = "denied"
            if case .deny(_, let text) = decision { detail = text }
            // Full detail to our own log; the peer is told only "unauthorized".
            logger.warning("daemon", "rejected connection", [
                "peer": peer.describedText,
                "reason": reason.rawValue,
                "detail": detail,
            ])
            await refuse(descriptor: descriptor, with: decision.rpcError)
            return
        }

        // Same reasoning as the listener: an accepted connection is an authorized channel, and
        // no child process has any business holding one.
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)

        let sessionID = UUID().uuidString
        let transport = UnixSocketTransport(descriptor: descriptor)
        let handler = ConnectionHandler(
            transport: transport,
            backend: backend,
            facts: facts,
            broker: broker,
            approvals: approvals,
            peer: peer,
            sessionID: sessionID,
            handshakeTimeout: configuration.handshakeTimeout,
            logger: logger,
            onFinish: { [weak self] id in
                await self?.removeConnection(id)
            }
        )
        connections[sessionID] = handler
        await facts.setConnectedClientCount(connections.count)

        Task { await handler.run() }
    }

    /// Tell a refused peer why, then close.
    ///
    /// Sending the error rather than closing silently is a deliberate trade: the message is
    /// already vague enough to leak nothing, and a legitimate client that is misconfigured —
    /// wrong build, wrong signature — otherwise sees an unexplained disconnect.
    private func refuse(descriptor: Int32, with error: RPCError?) async {
        defer { close(descriptor) }
        guard let error else { return }
        guard let encoded = try? RPCCodec.encode(RPCEnvelope.failure(id: nil, error: error)),
              let framed = try? NDJSONFramer.frame(encoded) else { return }

        framed.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, base.advanced(by: offset), buffer.count - offset)
                guard written > 0 else { break }
                offset += written
            }
        }
    }

    private func removeConnection(_ sessionID: String) async {
        connections[sessionID] = nil
        await facts.setConnectedClientCount(connections.count)
        await facts.unregisterClient(sessionID: sessionID)
    }
}
