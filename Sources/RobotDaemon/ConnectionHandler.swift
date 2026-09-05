import Foundation
import RobotIPC
import RobotKit

/// Facts about one connected client.
public struct ClientSession: Sendable, Hashable {
    public var sessionID: String
    public var peer: PeerIdentity
    public var client: String
    public var clientVersion: String
    public var capabilities: Set<ClientCapability>
    public var connectedAt: Date
}

/// Drives one client connection: handshake, then dispatch, until the peer goes away.
///
/// One of these per connection, each owning its own transport. Nothing here is shared between
/// connections except the backend and the daemon's own facts, so a misbehaving client can only
/// break itself.
public actor ConnectionHandler {

    private let transport: any MessageTransport
    private let backend: any DaemonBackend
    private let facts: DaemonFacts
    private let broker: EventBroker?
    private let approvals: ApprovalRouter?
    private let peer: PeerIdentity
    private let sessionID: String
    private let logger: RobotLogger
    private let handshakeTimeout: TimeInterval

    private var session: ClientSession?
    private var isFinished = false

    /// Requests this daemon has sent *to* the client and is waiting on.
    ///
    /// Only approval travels this way. The correlation is by JSON-RPC id, same as the other
    /// direction; what is different is that a dead connection has to resume these rather than
    /// leave the robot blocked forever on a human who is no longer reachable.
    private var pendingOutbound: [String: CheckedContinuation<RPCMessage, Never>] = [:]
    private var nextOutboundID: Int = 1

    /// Requests being served concurrently on this connection.
    ///
    /// Bounded, because "run each request in its own task" without a ceiling is an invitation to
    /// spawn work faster than it completes. Over the limit the client is told plainly rather
    /// than quietly queued.
    private static let maximumInFlightRequests = 32
    private var inFlight = 0

    private func requestFinished() { inFlight -= 1 }

    /// Called when the connection ends, so the server can drop it from its registry.
    private let onFinish: @Sendable (String) async -> Void

    public init(
        transport: any MessageTransport,
        backend: any DaemonBackend,
        facts: DaemonFacts,
        broker: EventBroker? = nil,
        approvals: ApprovalRouter? = nil,
        peer: PeerIdentity,
        sessionID: String = UUID().uuidString,
        handshakeTimeout: TimeInterval = 10,
        logger: RobotLogger = .disabled,
        onFinish: @escaping @Sendable (String) async -> Void = { _ in }
    ) {
        self.transport = transport
        self.backend = backend
        self.facts = facts
        self.broker = broker
        self.approvals = approvals
        self.peer = peer
        self.sessionID = sessionID
        self.handshakeTimeout = handshakeTimeout
        self.logger = logger
        self.onFinish = onFinish
    }

    public var currentSession: ClientSession? { session }
    public var identifier: String { sessionID }

    // MARK: - Run loop

    public func run() async {
        logger.info("daemon", "client connected", [
            "session": sessionID,
            "peer": peer.describedText,
        ])

        // A peer that connects and then says nothing holds a connection slot indefinitely.
        // The handshake deadline is what stops that from being a way to exhaust the daemon.
        let deadline = Task { [handshakeTimeout, weak self] in
            try? await Task.sleep(for: .seconds(handshakeTimeout))
            guard !Task.isCancelled else { return }
            await self?.failHandshakeDeadline()
        }

        while !isFinished {
            let envelope: RPCEnvelope?
            do {
                envelope = try await transport.receiveEnvelope()
            } catch let error as RPCTransportError {
                // A malformed or oversized stream cannot be resynchronised — the framer has no
                // way to find the next real boundary — so the connection ends.
                logger.warning("daemon", "transport failure, closing connection", [
                    "session": sessionID,
                    "error": error.description,
                ])
                await respondBestEffort(RPCEnvelope.failure(id: nil, error: error.rpcError))
                break
            } catch {
                logger.warning("daemon", "unexpected transport error", [
                    "session": sessionID, "error": "\(error)",
                ])
                break
            }

            guard let envelope else { break }   // clean end of stream

            if session != nil { deadline.cancel() }
            await handle(envelope)
        }

        deadline.cancel()
        await finish()
    }

    private func failHandshakeDeadline() async {
        guard session == nil, !isFinished else { return }
        logger.warning("daemon", "handshake deadline expired", ["session": sessionID])
        await respondBestEffort(RPCEnvelope.failure(
            id: nil,
            error: RPCError(code: .handshakeRequired, message: "handshake not completed in time")
        ))
        await finish()
    }

    private func finish() async {
        guard !isFinished else { return }
        isFinished = true
        await broker?.unsubscribe(sessionID: sessionID)
        await approvals?.unregister(sessionID: sessionID)
        // A human behind a dead socket cannot answer. Resuming these as failures is what turns
        // "the approver disappeared" into a denial rather than into a robot that waits forever.
        for (_, continuation) in pendingOutbound {
            continuation.resume(returning: .failure(
                id: nil,
                error: RPCError(code: .approvalUnavailable, message: "approving client disconnected")
            ))
        }
        pendingOutbound.removeAll()
        await transport.close()
        // Tasks this client started keep running; the backend is told only so it can record the
        // fact against them.
        await backend.clientDisconnected(sessionID: sessionID)
        logger.info("daemon", "client disconnected", ["session": sessionID])
        await onFinish(sessionID)
    }

    /// Ask the connection to stop, from outside — daemon shutdown.
    public func shutdown() async {
        await finish()
    }

    // MARK: - Dispatch

    private func handle(_ envelope: RPCEnvelope) async {
        let message: RPCMessage
        do {
            message = try MessageValidator.classify(envelope)
            try MessageValidator.validate(
                message,
                receivedBy: .daemon,
                handshakeCompleted: session != nil
            )
        } catch let error as RPCError {
            await respondBestEffort(RPCEnvelope.failure(id: envelope.id, error: error))
            return
        } catch {
            await respondBestEffort(RPCEnvelope.failure(
                id: envelope.id,
                error: RPCError(code: .internalError, message: "\(error)")
            ))
            return
        }

        switch message {
        case .request(let id, let method, let params):
            // The handshake is answered inline. Everything after it is gated on `session`
            // being set, so letting a second request overtake it would decide that gate against
            // a half-finished handshake.
            if method == .daemonHello {
                if let response = await respond(to: method, params: params, id: id) {
                    await respondBestEffort(response)
                }
                return
            }

            // Everything else runs off the read loop.
            //
            // Not an optimisation — a correctness requirement. `action.perform` can need this
            // client to approve something, and that answer arrives as a message on this very
            // connection. Awaiting the action inside the loop that has to read the answer is a
            // deadlock, and it is the exact shape of deadlock that only appears once approval
            // starts travelling backwards.
            guard inFlight < Self.maximumInFlightRequests else {
                await respondBestEffort(RPCEnvelope.failure(id: id, error: RPCError(
                    code: .internalError,
                    message: "too many requests in flight on this connection",
                    data: ["limit": .int(Self.maximumInFlightRequests)]
                )))
                return
            }
            inFlight += 1
            Task { [weak self] in
                guard let self else { return }
                if let response = await self.respond(to: method, params: params, id: id) {
                    await self.respondBestEffort(response)
                }
                await self.requestFinished()
            }

        case .notification(let method, _):
            logger.debug("daemon", "ignoring unexpected notification", [
                "session": sessionID, "method": method.rawValue,
            ])

        case .success(let id, _), .failure(let id?, _):
            guard let continuation = pendingOutbound.removeValue(forKey: id.description) else {
                logger.debug("daemon", "answer to a request we are not waiting on", [
                    "session": sessionID, "id": id.description,
                ])
                return
            }
            continuation.resume(returning: message)

        case .failure(nil, let error):
            logger.debug("daemon", "connection-level error from client", [
                "session": sessionID, "error": error.description,
            ])
        }
    }

    private func respond(to method: RobotMethod, params: JSONValue?, id: RPCID) async -> RPCEnvelope? {
        do {
            switch method {
            case .daemonHello:
                return try await handleHello(params: params, id: id)

            case .menuDescribe:
                let request = try require(params, MenuDescribeParams.self)
                return try RPCEnvelope.response(
                    id: id,
                    result: try await backend.describeMenu(
                        application: request.application, path: request.path
                    )
                )

            case .screenRead:
                let request = try params.map { try $0.decoded(as: ScreenReadParams.self) } ?? ScreenReadParams()
                return try RPCEnvelope.response(
                    id: id, result: try await backend.readScreen(target: request.target)
                )

            case .browserTabs:
                return try RPCEnvelope.response(id: id, result: try await backend.browserTabs())

            case .browserPage:
                let request = try params.map { try $0.decoded(as: BrowserPageParams.self) } ?? BrowserPageParams()
                return try RPCEnvelope.response(
                    id: id, result: try await backend.browserPage(tab: request.tab)
                )

            case .simulatorList:
                return try RPCEnvelope.response(id: id, result: try await backend.simulatorList())

            case .simulatorApplications:
                let request = try params.map { try $0.decoded(as: SimulatorDeviceParams.self) }
                    ?? SimulatorDeviceParams()
                return try RPCEnvelope.response(
                    id: id, result: try await backend.simulatorApplications(device: request.device)
                )

            case .simulatorLog:
                let request = try params.map { try $0.decoded(as: SimulatorDeviceParams.self) }
                    ?? SimulatorDeviceParams()
                return try RPCEnvelope.response(
                    id: id,
                    result: try await backend.simulatorLog(
                        device: request.device, lastSeconds: request.lastSeconds
                    )
                )

            case .editorWorkspace:
                return try RPCEnvelope.response(id: id, result: try await backend.editorWorkspace())

            case .browserAccess:
                return try RPCEnvelope.response(id: id, result: await backend.browserAccess())

            case .terminalRead:
                let request = try require(params, TerminalReadParams.self)
                return try RPCEnvelope.response(
                    id: id,
                    result: try await backend.readTerminal(session: request.session, cursor: request.cursor)
                )

            case .terminalList:
                return try RPCEnvelope.response(id: id, result: await backend.listTerminals())

            case .daemonClients:
                return try RPCEnvelope.response(
                    id: id, result: ConnectedClientsResult(clients: await facts.connectedClients())
                )

            case .screenCapture:
                let request = try params.map { try $0.decoded(as: ScreenCaptureParams.self) }
                    ?? ScreenCaptureParams()
                return try RPCEnvelope.response(
                    id: id,
                    result: try await backend.captureScreen(
                        target: request.target, maximumLongestEdge: request.maximumLongestEdge
                    )
                )

            case .realtimeState:
                return try RPCEnvelope.response(id: id, result: await backend.realtimeStatus())

            case .daemonInfo:
                let backendFacts = await backend.facts()
                let clients = await facts.connectedClientCount()
                return try RPCEnvelope.response(
                    id: id,
                    result: facts.info(backend: backendFacts, connectedClients: clients)
                )

            case .daemonShutdown:
                let request = try params.map { try $0.decoded(as: ShutdownParams.self) } ?? ShutdownParams()
                logger.notice("daemon", "shutdown requested by client", [
                    "session": sessionID,
                    "graceful": "\(request.graceful)",
                    "reason": request.reason ?? "",
                ])
                // Answer first. Shutdown closes this very connection, so triggering it before
                // the reply is on the wire leaves the caller unable to tell success from a crash.
                await respondBestEffort(try RPCEnvelope.response(id: id, result: EmptyPayload()))
                // Detached: the shutdown path tears down this connection, and waiting for it
                // from inside the connection's own handler would be waiting on ourselves.
                Task { [facts] in await facts.requestShutdown(graceful: request.graceful) }
                return nil

            case .controlStatus:
                return try RPCEnvelope.response(id: id, result: await backend.controlStatus())
            case .controlPause:
                return try RPCEnvelope.response(id: id, result: await backend.pause())
            case .controlResume:
                return try RPCEnvelope.response(id: id, result: await backend.resume())
            case .controlReset:
                return try RPCEnvelope.response(id: id, result: await backend.reset())
            case .controlStop:
                let request = try params.map { try $0.decoded(as: ControlStopParams.self) } ?? ControlStopParams()
                return try RPCEnvelope.response(id: id, result: await backend.stop(reason: request.reason))

            case .stateSnapshot:
                let request = try params.map { try $0.decoded(as: StateSnapshotParams.self) } ?? StateSnapshotParams()
                let result = try await backend.snapshot(scope: request.scope, includeElements: request.includeElements)
                return try RPCEnvelope.response(id: id, result: result)

            case .stateObserve:
                let request = try require(params, StateObserveParams.self)
                let result = try await backend.observe(scope: request.scope, includeElements: request.includeElements)
                return try RPCEnvelope.response(id: id, result: result)

            case .stateFind:
                let request = try require(params, StateFindParams.self)
                let result = try await backend.find(query: request.query, refresh: request.refresh)
                return try RPCEnvelope.response(id: id, result: result)

            case .actionPerform:
                let request = try require(params, ActionPerformParams.self)
                let result = try await backend.perform(
                    intent: request.intent,
                    taskID: request.taskID,
                    dryRun: request.dryRun,
                    deadline: request.deadlineSeconds.map { Date().addingTimeInterval($0) },
                    excludingExecutors: request.excludingExecutors
                )
                return try RPCEnvelope.response(id: id, result: result)

            case .actionWaitFor:
                let request = try require(params, ActionWaitForParams.self)
                let result = try await backend.waitFor(
                    condition: request.condition, timeout: request.timeoutSeconds
                )
                return try RPCEnvelope.response(id: id, result: result)

            case .taskStart:
                let request = try require(params, TaskStartParams.self)
                // The session is recorded as the origin, never as an owner: a task outlives the
                // connection that started it.
                let result = try await backend.startTask(
                    goal: request.goal,
                    allowExternalReasoning: request.allowExternalReasoning,
                    originSessionID: sessionID
                )
                return try RPCEnvelope.response(id: id, result: result)

            case .taskAwait:
                let request = try require(params, TaskAwaitParams.self)
                let result = try await backend.awaitTask(
                    taskID: request.taskID, timeout: request.timeoutSeconds
                )
                return try RPCEnvelope.response(id: id, result: result)

            case .taskCancel:
                let request = try require(params, TaskIdentifierParams.self)
                try await backend.cancelTask(taskID: request.taskID)
                return try RPCEnvelope.response(id: id, result: EmptyPayload())

            case .taskList:
                return try RPCEnvelope.response(id: id, result: try await backend.listTasks())

            case .skillsList:
                let request = try params.map { try $0.decoded(as: SkillsListParams.self) } ?? SkillsListParams()
                return try RPCEnvelope.response(id: id, result: try await backend.listSkills(status: request.status))

            case .skillsRun:
                let request = try require(params, SkillRunParams.self)
                return try RPCEnvelope.response(
                    id: id,
                    result: try await backend.runSkill(id: request.skillID, goal: request.goal)
                )

            case .skillsGet:
                let request = try require(params, SkillIdentifierParams.self)
                return try RPCEnvelope.response(id: id, result: try await backend.skillDocument(id: request.id))

            case .skillsSave:
                let request = try require(params, SkillsSaveParams.self)
                let result = try await backend.saveSkill(document: request.document, trusted: request.trusted)
                return try RPCEnvelope.response(id: id, result: result)

            case .skillsDelete:
                let request = try require(params, SkillIdentifierParams.self)
                try await backend.deleteSkill(id: request.id)
                return try RPCEnvelope.response(id: id, result: EmptyPayload())

            case .skillsRuns:
                let request = try require(params, SkillRunsParams.self)
                let result = try await backend.skillRuns(skillID: request.skillID, limit: request.limit)
                return try RPCEnvelope.response(id: id, result: result)

            case .eventsSubscribe:
                guard let broker else {
                    return RPCEnvelope.failure(id: id, error: RPCError(
                        code: .methodNotFound,
                        message: "method is not implemented by this daemon build",
                        data: ["method": .string(method.rawValue)]
                    ))
                }
                let request = try require(params, EventsSubscribeParams.self)
                let result = await broker.subscribe(
                    sessionID: sessionID,
                    kinds: request.kinds,
                    sinceGeneration: request.sinceGeneration,
                    minimumLogLevel: request.minimumLogLevel,
                    send: { [weak self] envelope in
                        await self?.deliverNotification(envelope) ?? false
                    }
                )
                return try RPCEnvelope.response(id: id, result: result)

            case .eventsUnsubscribe:
                await broker?.unsubscribe(sessionID: sessionID)
                return try RPCEnvelope.response(id: id, result: EmptyPayload())

            case .logTail:
                let request = try params.map { try $0.decoded(as: LogTailParams.self) } ?? LogTailParams()
                let result = try await backend.tailLog(
                    limit: request.limit, minimumLevel: request.minimumLevel, taskID: request.taskID
                )
                return try RPCEnvelope.response(id: id, result: result)

            default:
                // Declared in the catalog, not yet served by this build. Reported as such rather
                // than as "unknown", so a newer client can tell a missing feature from a typo.
                return RPCEnvelope.failure(id: id, error: RPCError(
                    code: .methodNotFound,
                    message: "method is not implemented by this daemon build",
                    data: ["method": .string(method.rawValue)]
                ))
            }
        } catch let error as RPCError {
            return RPCEnvelope.failure(id: id, error: error)
        } catch let error as RobotError {
            return RPCEnvelope.failure(id: id, error: Self.rpcError(for: error))
        } catch {
            logger.error("daemon", "handler failed", [
                "session": sessionID, "method": method.rawValue, "error": "\(error)",
            ])
            return RPCEnvelope.failure(id: id, error: RPCError(code: .internalError, message: "\(error)"))
        }
    }

    private func handleHello(params: JSONValue?, id: RPCID) async throws -> RPCEnvelope {
        guard session == nil else {
            throw RPCError.invalidRequest("handshake already completed for this connection")
        }
        let hello = try require(params, HelloParams.self)

        guard ProtocolVersion.isCompatible(hello.protocolVersion) else {
            throw ProtocolVersion.mismatchError(peerVersion: hello.protocolVersion)
        }

        let established = ClientSession(
            sessionID: sessionID,
            peer: peer,
            client: hello.client,
            clientVersion: hello.clientVersion,
            capabilities: hello.capabilities,
            connectedAt: Date()
        )
        session = established

        if hello.capabilities.contains(.approval) {
            await approvals?.register(ApprovalRouter.Endpoint(
                sessionID: sessionID,
                client: hello.client,
                capabilities: hello.capabilities,
                connectedAt: established.connectedAt,
                ask: { [weak self] payload in
                    await self?.askForApproval(payload)
                }
            ))
        }

        await facts.registerClient(ConnectedClientInfo(
            client: hello.client,
            clientVersion: hello.clientVersion,
            sessionID: sessionID,
            capabilities: hello.capabilities.map(\.rawValue).sorted(),
            connectedAt: established.connectedAt
        ))

        logger.info("daemon", "handshake completed", [
            "session": sessionID,
            "client": hello.client,
            "version": hello.clientVersion,
            "capabilities": hello.capabilities.map(\.rawValue).sorted().joined(separator: ","),
        ])

        let backendFacts = await backend.facts()
        return try RPCEnvelope.response(id: id, result: HelloResult(
            daemonVersion: facts.daemonVersion,
            sessionID: sessionID,
            accessProfile: backendFacts.accessProfile,
            permissions: backendFacts.permissions,
            methods: facts.implementedMethods.map(\.rawValue).sorted(),
            // Only advertised when there is a router behind it. A daemon that says it will ask,
            // and then cannot, is worse than one that says nothing.
            requests: approvals == nil ? [] : DaemonFacts.requestedMethods.map(\.rawValue).sorted()
        ))
    }

    // MARK: - Asking the client

    /// Send `approval.request` and wait for this client's answer.
    ///
    /// Returns nil when the client refuses the method, answers with something unreadable, or
    /// goes away — all of which the router turns into a denial. There is no path here that
    /// produces an approval the client did not send.
    func askForApproval(_ payload: ApprovalRequestPayload) async -> ApprovalDecisionWire? {
        guard !isFinished else { return nil }

        let id = RPCID.number(nextOutboundID)
        nextOutboundID += 1

        let envelope: RPCEnvelope
        do {
            envelope = try RPCEnvelope.request(id: id, method: .approvalRequest, params: payload)
        } catch {
            logger.warning("daemon", "could not encode approval request", ["error": "\(error)"])
            return nil
        }

        // The deadline lives here rather than around the call, because the wait itself is a
        // continuation that nothing else can cancel: racing it against a sleep in a task group
        // would leave the group waiting on a child that never returns. Resuming the continuation
        // *is* the timeout.
        let expiry = Task { [weak self, expires = payload.expiresInMilliseconds] in
            try? await Task.sleep(for: .milliseconds(expires))
            guard !Task.isCancelled else { return }
            await self?.resumeOutbound(id: id.description, with: .failure(
                id: nil,
                error: RPCError(code: .approvalUnavailable, message: "approval expired without an answer")
            ))
        }
        defer { expiry.cancel() }

        let answer: RPCMessage = await withCheckedContinuation { continuation in
            pendingOutbound[id.description] = continuation
            Task {
                do {
                    try await transport.send(envelope)
                } catch {
                    logger.debug("daemon", "approval request could not be sent", [
                        "session": sessionID, "error": "\(error)",
                    ])
                    await resumeOutbound(id: id.description, with: .failure(
                        id: nil,
                        error: RPCError(code: .approvalUnavailable,
                                        message: "could not reach the approving client")
                    ))
                }
            }
        }

        switch answer {
        case .success(_, let result):
            guard let decoded = try? result.decoded(as: ApprovalResponsePayload.self),
                  decoded.requestID == payload.requestID else {
                logger.warning("daemon", "approval answer did not match the question", [
                    "session": sessionID, "requestID": payload.requestID,
                ])
                return nil
            }
            return decoded.decision
        case .failure(_, let error):
            logger.notice("daemon", "client refused the approval prompt", [
                "session": sessionID, "error": error.description,
            ])
            return nil
        default:
            return nil
        }
    }

    private func resumeOutbound(id: String, with message: RPCMessage) {
        guard let continuation = pendingOutbound.removeValue(forKey: id) else { return }
        continuation.resume(returning: message)
    }

    private func require<T: Decodable>(_ params: JSONValue?, _ type: T.Type) throws -> T {
        guard let params else {
            throw RPCError.invalidParams("params are required")
        }
        return try params.decoded(as: T.self)
    }

    /// Push a notification. Returns false when the connection can no longer take it, which the
    /// broker treats as the client having gone.
    private func deliverNotification(_ envelope: RPCEnvelope) async -> Bool {
        guard !isFinished else { return false }
        do {
            try await transport.send(envelope)
            return true
        } catch {
            logger.debug("daemon", "notification delivery failed", [
                "session": sessionID, "error": "\(error)",
            ])
            return false
        }
    }

    private func respondBestEffort(_ envelope: RPCEnvelope) async {
        do {
            try await transport.send(envelope)
        } catch {
            // The peer has gone or stopped reading. Nothing to do but end the connection; the
            // run loop notices on its next read.
            logger.debug("daemon", "could not send response", ["session": sessionID, "error": "\(error)"])
        }
    }

    /// Translate a robot-level failure into a wire error a client can branch on.
    static func rpcError(for error: RobotError) -> RPCError {
        switch error {
        case .permissionDenied(let kind, let detail):
            return RPCError(code: .permissionDenied, message: "permission required",
                            data: ["permission": .string(kind.rawValue), "detail": .string(detail)])
        case .approvalDenied(let intent, let risk, let reason):
            return RPCError(code: .approvalDenied, message: "approval denied",
                            data: ["intent": .string(intent), "risk": .string(risk.description),
                                   "reason": .string(reason)])
        case .menuPathNotFound(let application, let path, let failedAt, let candidates):
            return RPCError(code: .targetNotFound, message: error.description, data: [
                "application": .string(application),
                "path": .array(path.map { .string($0) }),
                "failedAt": .int(failedAt),
                "candidates": .array(candidates.map { .string($0) }),
            ])
        case .elementNotFound(let query, let searched):
            return RPCError(code: .targetNotFound, message: error.description, data: [
                "query": .string(query), "searched": .int(searched),
            ])
        case .refusedBySafetyPolicy(let intent, let rule, let detail):
            return RPCError(code: .refusedBySafetyPolicy, message: error.description, data: [
                "intent": .string(intent), "rule": .string(rule), "detail": .string(detail),
            ])
        case .rateLimited(let intent, let limit, let window):
            return RPCError(code: .rateLimited, message: error.description, data: [
                "intent": .string(intent), "limit": .int(limit), "window": .string(window),
            ])
        case .cancelled(let reason):
            return RPCError(code: .controlNotRunning, message: "robot is not running",
                            data: ["reason": .string(reason)])
        case .paused:
            return RPCError(code: .controlNotRunning, message: "robot is paused")
        case .invalidArgument(let detail):
            return RPCError.invalidParams(detail)
        default:
            return RPCError(code: .internalError, message: error.description)
        }
    }
}
