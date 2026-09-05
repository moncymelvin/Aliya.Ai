import Foundation
import RobotIPC
import RobotKit

/// Owns one logical connection to the daemon: framing, request correlation, and reconnection.
///
/// "Logical" because it survives the socket underneath it going away. A caller holds one of
/// these for the life of the process; the transport beneath may be replaced several times.
public actor RobotConnection {

    public struct ReconnectPolicy: Sendable {
        public var isEnabled: Bool
        public var initialDelay: TimeInterval
        public var maximumDelay: TimeInterval
        public var multiplier: Double
        /// Nil retries indefinitely — correct for a GUI that should reattach whenever the daemon
        /// comes back, wrong for a one-shot CLI command.
        public var maximumAttempts: Int?

        public init(
            isEnabled: Bool = true,
            initialDelay: TimeInterval = 0.1,
            maximumDelay: TimeInterval = 5,
            multiplier: Double = 2,
            maximumAttempts: Int? = nil
        ) {
            self.isEnabled = isEnabled
            self.initialDelay = initialDelay
            self.maximumDelay = maximumDelay
            self.multiplier = multiplier
            self.maximumAttempts = maximumAttempts
        }

        public static let none = ReconnectPolicy(isEnabled: false)

        func delay(forAttempt attempt: Int) -> TimeInterval {
            min(maximumDelay, initialDelay * pow(multiplier, Double(max(0, attempt - 1))))
        }
    }

    public struct Configuration: Sendable {
        public var socketPath: String
        public var clientName: String
        public var clientVersion: String
        public var capabilities: Set<ClientCapability>
        public var requestTimeout: TimeInterval
        public var reconnect: ReconnectPolicy
        /// How a connection is actually made.
        ///
        /// Defaults to a Unix socket, which is the only transport M3 ships. It is a parameter
        /// rather than a hard-coded call because the protocol above it is transport-agnostic by
        /// design: the browser and editor bridges will supply a WebSocket here and change
        /// nothing else. It also lets the event and reconnect paths be driven in-memory.
        public var makeTransport: @Sendable (String) throws -> any MessageTransport

        public init(
            socketPath: String = SocketLocation.defaultSocketPath,
            clientName: String,
            clientVersion: String = "0.3.0",
            capabilities: Set<ClientCapability> = [.events],
            requestTimeout: TimeInterval = 120,
            reconnect: ReconnectPolicy = ReconnectPolicy(),
            makeTransport: (@Sendable (String) throws -> any MessageTransport)? = nil
        ) {
            self.socketPath = socketPath
            self.clientName = clientName
            self.clientVersion = clientVersion
            self.capabilities = capabilities
            self.requestTimeout = requestTimeout
            self.reconnect = reconnect
            self.makeTransport = makeTransport ?? { path in
                try UnixSocketTransport.connect(to: path)
            }
        }
    }

    public enum State: Sendable, Hashable {
        case disconnected
        case connecting
        case connected(sessionID: String)
        case failed(String)
    }

    private let configuration: Configuration
    private let logger: RobotLogger

    private var transport: (any MessageTransport)?
    private var readLoop: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var pending: [String: CheckedContinuation<RPCMessage, any Error>] = [:]
    private var nextRequestNumber = 0
    private var handshake: HelloResult?
    private(set) public var state: State = .disconnected
    private var isClosedByCaller = false

    /// Called with each `event.*` notification.
    private var notificationHandler: (@Sendable (RobotMethod, JSONValue?) async -> Void)?
    /// Notifications are handed to a pump rather than awaited inline.
    ///
    /// A handler may legitimately need to *ask the daemon something* — re-snapshotting after an
    /// event gap is exactly that. Awaiting it from inside the read loop deadlocks: the response
    /// can only arrive through the very loop that is waiting. The pump keeps the loop free while
    /// still delivering notifications in order.
    private var notificationQueue: AsyncStream<(RobotMethod, JSONValue?)>.Continuation?
    private var notificationPump: Task<Void, Never>?
    /// Called after a *re*-connection, so a subscriber can resume from its cursor. The protocol
    /// already carries a generation; nothing here invents a second synchronisation mechanism.
    private var reconnectHandler: (@Sendable (HelloResult) async -> Void)?

    /// Puts an approval question in front of a human and returns their answer.
    ///
    /// The one thing the daemon asks *this* side for. A client that declares the `approval`
    /// capability without installing one of these will refuse every prompt, which the daemon
    /// turns into a denial — safe, but it means the robot can never do anything risky.
    private var approvalHandler: (@Sendable (ApprovalRequestPayload) async -> ApprovalDecisionWire)?
    /// Approval prompts are pumped for the same reason notifications are — a prompt handler that
    /// asks the daemon for context would otherwise deadlock the read loop — and serially,
    /// because two prompts racing for one terminal or one sheet is not a prompt.
    private var approvalQueue: AsyncStream<(RPCID, ApprovalRequestPayload)>.Continuation?
    private var approvalPump: Task<Void, Never>?

    public init(configuration: Configuration, logger: RobotLogger = .disabled) {
        self.configuration = configuration
        self.logger = logger
    }

    public var socketPath: String { configuration.socketPath }
    public var currentHandshake: HelloResult? { handshake }

    public var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    public func onNotification(_ handler: @escaping @Sendable (RobotMethod, JSONValue?) async -> Void) {
        notificationHandler = handler
        startNotificationPump()
    }

    private func startNotificationPump() {
        guard notificationPump == nil else { return }
        let (stream, continuation) = AsyncStream<(RobotMethod, JSONValue?)>.makeStream(
            bufferingPolicy: .bufferingNewest(512)
        )
        notificationQueue = continuation
        notificationPump = Task { [weak self] in
            for await (method, params) in stream {
                guard let handler = await self?.notificationHandler else { continue }
                await handler(method, params)
            }
        }
    }

    public func onReconnect(_ handler: @escaping @Sendable (HelloResult) async -> Void) {
        reconnectHandler = handler
    }

    public func onApprovalRequest(
        _ handler: @escaping @Sendable (ApprovalRequestPayload) async -> ApprovalDecisionWire
    ) {
        approvalHandler = handler
        startApprovalPump()
    }

    private func startApprovalPump() {
        guard approvalPump == nil else { return }
        let (stream, continuation) = AsyncStream<(RPCID, ApprovalRequestPayload)>.makeStream(
            bufferingPolicy: .bufferingNewest(32)
        )
        approvalQueue = continuation
        approvalPump = Task { [weak self] in
            for await (id, payload) in stream {
                await self?.answerApproval(id: id, payload: payload)
            }
        }
    }

    private func answerApproval(id: RPCID, payload: ApprovalRequestPayload) async {
        guard let handler = approvalHandler else { return }
        let decision = await handler(payload)
        let response = ApprovalResponsePayload(requestID: payload.requestID, decision: decision)
        do {
            try await transport?.send(RPCEnvelope.response(id: id, result: response))
        } catch {
            // The daemon will time the prompt out and deny. Saying so in the log beats a silent
            // "nothing happened".
            logger.warning("client", "could not return the approval decision", ["error": "\(error)"])
        }
    }

    // MARK: - Connecting

    @discardableResult
    public func connect() async throws -> HelloResult {
        if let handshake, isConnected { return handshake }
        isClosedByCaller = false
        return try await establish()
    }

    private func establish() async throws -> HelloResult {
        state = .connecting

        let socket: any MessageTransport
        do {
            socket = try configuration.makeTransport(configuration.socketPath)
        } catch {
            state = .disconnected
            throw RobotClientError.daemonUnavailable(
                path: configuration.socketPath,
                detail: (error as? RPCTransportError)?.description ?? "\(error)"
            )
        }

        transport = socket
        startReadLoop(socket)

        do {
            let result = try await performHandshake()
            handshake = result
            state = .connected(sessionID: result.sessionID)
            logger.info("client", "connected", [
                "daemon": result.daemonVersion,
                "session": result.sessionID,
                "profile": result.accessProfile,
            ])
            return result
        } catch {
            await teardown()
            state = .failed("\(error)")
            throw error
        }
    }

    private func performHandshake() async throws -> HelloResult {
        let params = HelloParams(
            client: configuration.clientName,
            clientVersion: configuration.clientVersion,
            capabilities: configuration.capabilities
        )
        return try await send(.daemonHello, params: params, expecting: HelloResult.self, allowWhileConnecting: true)
    }

    // MARK: - Reading

    private func startReadLoop(_ socket: any MessageTransport) {
        readLoop = Task { [weak self] in
            while true {
                guard let self else { return }
                do {
                    guard let envelope = try await socket.receiveEnvelope() else {
                        await self.connectionEnded(reason: "daemon closed the connection")
                        return
                    }
                    await self.dispatch(envelope)
                } catch {
                    await self.connectionEnded(reason: "\(error)")
                    return
                }
            }
        }
    }

    private func dispatch(_ envelope: RPCEnvelope) async {
        guard let message = try? MessageValidator.classify(envelope) else {
            logger.warning("client", "discarding unclassifiable message from daemon")
            return
        }

        switch message {
        case .success(let id, _), .failure(let id?, _):
            guard let continuation = pending.removeValue(forKey: id.description) else {
                logger.debug("client", "response for an unknown request", ["id": id.description])
                return
            }
            continuation.resume(returning: message)

        case .failure(nil, let error):
            // A protocol-level error with no id — a refused peer, or an unparseable request.
            // It belongs to the connection, not to any one request.
            logger.warning("client", "connection-level error", ["error": error.description])
            await failAllPending(with: RobotClientError.from(error), thenTeardown: error.errorCode == .unauthorized)

        case .notification(let method, let params):
            // Queued, never awaited here — see `notificationQueue`.
            notificationQueue?.yield((method, params))

        case .request(let id, let method, let params):
            // The only thing the daemon asks this side for.
            guard method == .approvalRequest, approvalHandler != nil else {
                let error = RPCError(
                    code: .methodNotFound,
                    message: "this client does not implement \(method.rawValue)"
                )
                try? await transport?.send(RPCEnvelope.failure(id: id, error: error))
                return
            }
            guard let payload = try? params?.decoded(as: ApprovalRequestPayload.self) else {
                try? await transport?.send(RPCEnvelope.failure(
                    id: id,
                    error: RPCError.invalidParams("approval.request params are not readable")
                ))
                return
            }
            // Queued, never awaited here — a prompt handler that asks the daemon for context
            // would be waiting on the very loop that has to deliver the answer.
            approvalQueue?.yield((id, payload))
        }
    }

    private func connectionEnded(reason: String) async {
        guard !isClosedByCaller else { return }
        logger.notice("client", "connection ended", ["reason": reason])

        // Pending requests were in flight. Whether they took effect is genuinely unknown, and
        // saying so is the only honest answer — a caller that retried a press on this could
        // press twice.
        await failAllPending(
            with: RobotClientError.connectionLost(detail: reason, requestInFlight: true),
            thenTeardown: true
        )

        guard configuration.reconnect.isEnabled else {
            state = .disconnected
            return
        }
        beginReconnecting()
    }

    /// Reconnect from a *fresh* task.
    ///
    /// Emphatically not inline: `connectionEnded` runs inside the read loop, and tearing down
    /// cancels that very task. Anything awaited afterwards — `Task.sleep`, the handshake's
    /// timeout child — is then born cancelled and fails instantly, so the loop spins forever and
    /// never reconnects. The failure is silent, which is what makes it worth spelling out here.
    private func beginReconnecting() {
        guard reconnectTask == nil else { return }
        reconnectTask = Task { [weak self] in
            await self?.reconnectLoop()
            await self?.clearReconnectTask()
        }
    }

    private func clearReconnectTask() {
        reconnectTask = nil
    }

    private func failAllPending(with error: RobotClientError, thenTeardown: Bool) async {
        let waiting = pending
        pending.removeAll()
        for continuation in waiting.values { continuation.resume(throwing: error) }
        if thenTeardown { await teardown() }
    }

    private func teardown() async {
        readLoop?.cancel()
        readLoop = nil
        await transport?.close()
        transport = nil
        handshake = nil
    }

    // MARK: - Reconnecting

    private func reconnectLoop() async {
        var attempt = 0
        while !isClosedByCaller {
            attempt += 1
            if let limit = configuration.reconnect.maximumAttempts, attempt > limit {
                state = .failed("gave up after \(limit) reconnection attempts")
                logger.warning("client", "giving up on reconnection", ["attempts": "\(limit)"])
                return
            }

            let delay = configuration.reconnect.delay(forAttempt: attempt)
            try? await Task.sleep(for: .seconds(delay))
            if isClosedByCaller { return }

            do {
                let result = try await establish()
                logger.info("client", "reconnected", ["attempt": "\(attempt)"])
                // The subscriber resumes from its own cursor. Nothing here decides what was
                // missed — that is the generation's job.
                await reconnectHandler?(result)
                return
            } catch let error as RobotClientError where error.isFatal {
                // A version mismatch or a refused signature will not fix itself by waiting.
                state = .failed(error.description)
                logger.error("client", "reconnection is hopeless", ["error": error.description])
                return
            } catch {
                logger.debug("client", "reconnection attempt failed", [
                    "attempt": "\(attempt)", "error": "\(error)",
                ])
            }
        }
    }

    // MARK: - Requests

    /// Send a request and decode its result.
    public func send<P: Encodable, R: Decodable>(
        _ method: RobotMethod,
        params: P,
        expecting: R.Type,
        allowWhileConnecting: Bool = false
    ) async throws -> R {
        let message = try await exchange(method, params: try JSONValue(encoding: params),
                                         allowWhileConnecting: allowWhileConnecting)
        switch message {
        case .success(_, let result):
            do {
                return try result.decoded(as: R.self)
            } catch {
                throw RobotClientError.malformedResponse(
                    detail: "could not decode \(R.self) from \(method.rawValue): \(error)"
                )
            }
        case .failure(_, let error):
            throw RobotClientError.from(error)
        default:
            throw RobotClientError.malformedResponse(detail: "expected a response to \(method.rawValue)")
        }
    }

    /// Send a request whose result is not needed.
    public func send<P: Encodable>(_ method: RobotMethod, params: P) async throws {
        _ = try await send(method, params: params, expecting: EmptyPayload.self)
    }

    private func exchange(
        _ method: RobotMethod,
        params: JSONValue?,
        allowWhileConnecting: Bool
    ) async throws -> RPCMessage {
        guard let transport else {
            throw RobotClientError.daemonUnavailable(path: configuration.socketPath, detail: "not connected")
        }
        if !allowWhileConnecting, !isConnected {
            throw RobotClientError.connectionLost(detail: "not connected", requestInFlight: false)
        }

        nextRequestNumber += 1
        let id = RPCID.string("c\(nextRequestNumber)")

        // Registered before the write, so a response that arrives while `send` is still
        // returning has somewhere to go.
        let response: RPCMessage = try await withThrowingTaskGroup(of: RPCMessage.self) { group in
            group.addTask { [weak self] in
                guard let self else { throw RobotClientError.internalFailure(detail: "connection went away") }
                return try await self.park(id: id, transport: transport, method: method, params: params)
            }
            group.addTask { [timeout = configuration.requestTimeout] in
                try await Task.sleep(for: .seconds(timeout))
                throw RobotClientError.timedOut(seconds: timeout)
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
        return response
    }

    private func park(
        id: RPCID,
        transport: any MessageTransport,
        method: RobotMethod,
        params: JSONValue?
    ) async throws -> RPCMessage {
        try await withCheckedThrowingContinuation { continuation in
            pending[id.description] = continuation
            Task {
                do {
                    try await transport.send(RPCEnvelope(id: id, method: method.rawValue, params: params))
                } catch {
                    if let waiting = await self.removePending(id.description) {
                        waiting.resume(throwing: RobotClientError.connectionLost(
                            detail: "\(error)", requestInFlight: false
                        ))
                    }
                }
            }
        }
    }

    private func removePending(_ id: String) -> CheckedContinuation<RPCMessage, any Error>? {
        pending.removeValue(forKey: id)
    }

    // MARK: - Closing

    public func close() async {
        isClosedByCaller = true
        reconnectTask?.cancel()
        reconnectTask = nil
        notificationQueue?.finish()
        notificationQueue = nil
        approvalQueue?.finish()
        approvalQueue = nil
        approvalPump?.cancel()
        approvalPump = nil
        notificationPump?.cancel()
        notificationPump = nil
        await failAllPending(
            with: RobotClientError.connectionLost(detail: "closed by the caller", requestInFlight: false),
            thenTeardown: true
        )
        state = .disconnected
    }
}

/// Where the control socket lives, for clients.
public enum SocketLocation {
    public static var defaultSocketPath: String {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("AIRobot/control.sock").path
    }
}
