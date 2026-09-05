import Foundation

/// Which side of the connection is receiving.
public enum PeerRole: String, Sendable, Hashable, Codable {
    case daemon
    case client

    /// The direction of methods this role legitimately receives.
    var acceptedDirection: RobotMethod.Direction {
        switch self {
        case .daemon: return .clientToDaemon
        case .client: return .daemonToClient
        }
    }
}

/// Turns a permissive wire envelope into a validated message, or a precise error.
///
/// Two steps, deliberately separate. *Classification* asks whether the combination of fields is
/// a legal JSON-RPC message at all; *validation* asks whether this particular peer may send this
/// particular method right now, with these params. Keeping them apart means a malformed envelope
/// and an unauthorized-but-well-formed call produce different error codes, and a caller can tell
/// a broken client from a confused one.
///
/// Stateless on purpose: every decision is a pure function of its inputs, so the whole surface is
/// testable without a connection, a daemon, or a permission.
public enum MessageValidator {

    // MARK: Classification

    /// Decide what kind of message this envelope is.
    public static func classify(_ envelope: RPCEnvelope) throws -> RPCMessage {
        guard envelope.jsonrpc == RPCEnvelope.version else {
            throw RPCError.invalidRequest(
                "jsonrpc must be \"\(RPCEnvelope.version)\", got \"\(envelope.jsonrpc)\""
            )
        }

        let hasMethod = envelope.method != nil
        let hasResult = envelope.result != nil
        let hasError = envelope.error != nil

        // A response carrying both a result and an error is ambiguous, and guessing which one
        // the sender meant is exactly the kind of leniency that hides a bug in the peer.
        guard !(hasResult && hasError) else {
            throw RPCError.invalidRequest("a response may carry result or error, not both")
        }

        if hasMethod {
            guard !hasResult, !hasError else {
                throw RPCError.invalidRequest("a request may not carry result or error")
            }
            guard let rawMethod = envelope.method else {
                throw RPCError.invalidRequest("missing method")
            }
            guard let method = RobotMethod(rawValue: rawMethod) else {
                throw RPCError.methodNotFound(rawMethod)
            }

            if let id = envelope.id {
                guard method.expectsResponse else {
                    throw RPCError.invalidRequest("\(rawMethod) is a notification and must not carry an id")
                }
                return .request(id: id, method: method, params: envelope.params)
            } else {
                guard !method.expectsResponse else {
                    throw RPCError.invalidRequest("\(rawMethod) expects a response and requires an id")
                }
                return .notification(method: method, params: envelope.params)
            }
        }

        if hasError {
            // An error may carry a null id when the request could not be parsed well enough to
            // recover one — that is the one case JSON-RPC allows.
            guard let error = envelope.error else {
                throw RPCError.invalidRequest("missing error")
            }
            return .failure(id: envelope.id, error: error)
        }

        if hasResult {
            guard let id = envelope.id else {
                throw RPCError.invalidRequest("a successful response requires an id")
            }
            guard let result = envelope.result else {
                throw RPCError.invalidRequest("missing result")
            }
            return .success(id: id, result: result)
        }

        throw RPCError.invalidRequest("message has neither method, result nor error")
    }

    // MARK: Validation

    /// Check that this message is legal for the receiving role at this point in the connection.
    public static func validate(
        _ message: RPCMessage,
        receivedBy role: PeerRole,
        handshakeCompleted: Bool
    ) throws {
        guard let method = message.method else {
            // Responses need no direction check: they are answers to something this side asked.
            return
        }

        guard method.direction == role.acceptedDirection else {
            throw RPCError(
                code: .methodNotAllowed,
                message: "method is not valid in this direction",
                data: [
                    "method": .string(method.rawValue),
                    "receivedBy": .string(role.rawValue),
                    "expectedDirection": .string("\(method.direction)"),
                ]
            )
        }

        // Nothing but the handshake runs on an unauthenticated connection, so that peer identity
        // is settled before the daemon does any work on a peer's behalf.
        if role == .daemon, !handshakeCompleted, !method.isAllowedBeforeHandshake {
            throw RPCError.handshakeRequired()
        }

        try validateParams(for: method, params: message.params)
    }

    /// Confirm the params decode as the method's declared payload type.
    ///
    /// Doing this at the edge rather than inside each handler means a malformed call is rejected
    /// with `invalidParams` naming the field, instead of surfacing later as a nil that some
    /// handler quietly defaulted.
    public static func validateParams(for method: RobotMethod, params: JSONValue?) throws {
        switch method {
        case .daemonHello:
            let hello = try require(params, HelloParams.self, method)
            guard ProtocolVersion.isCompatible(hello.protocolVersion) else {
                throw ProtocolVersion.mismatchError(peerVersion: hello.protocolVersion)
            }
        case .daemonShutdown:
            try optional(params, ShutdownParams.self, method)
        case .controlStop:
            try optional(params, ControlStopParams.self, method)
        case .daemonInfo, .controlStatus, .controlPause, .controlResume, .controlReset,
             .taskList, .eventsUnsubscribe:
            try allowEmpty(params, method)

        case .stateSnapshot:
            try optional(params, StateSnapshotParams.self, method)
        case .stateObserve:
            _ = try require(params, StateObserveParams.self, method)
        case .stateFind:
            _ = try require(params, StateFindParams.self, method)

        case .actionPerform:
            _ = try require(params, ActionPerformParams.self, method)
        case .actionWaitFor:
            _ = try require(params, ActionWaitForParams.self, method)

        case .taskStart:
            _ = try require(params, TaskStartParams.self, method)
        case .taskAwait:
            _ = try require(params, TaskAwaitParams.self, method)
        case .taskCancel:
            _ = try require(params, TaskIdentifierParams.self, method)

        case .skillsList:
            try optional(params, SkillsListParams.self, method)
        case .skillsRun:
            _ = try require(params, SkillRunParams.self, method)
        case .skillsGet, .skillsDelete:
            _ = try require(params, SkillIdentifierParams.self, method)
        case .skillsSave:
            _ = try require(params, SkillsSaveParams.self, method)
        case .skillsRuns:
            _ = try require(params, SkillRunsParams.self, method)

        case .logTail:
            try optional(params, LogTailParams.self, method)

        case .eventsSubscribe:
            _ = try require(params, EventsSubscribeParams.self, method)

        case .menuDescribe:
            _ = try require(params, MenuDescribeParams.self, method)
        case .screenRead:
            try optional(params, ScreenReadParams.self, method)

        case .browserTabs, .browserAccess, .editorWorkspace, .simulatorList,
             .daemonClients, .realtimeState:
            break
        case .screenCapture:
            try optional(params, ScreenCaptureParams.self, method)
        case .simulatorApplications, .simulatorLog:
            try optional(params, SimulatorDeviceParams.self, method)
        case .browserPage:
            try optional(params, BrowserPageParams.self, method)

        case .terminalRead:
            _ = try require(params, TerminalReadParams.self, method)
        case .terminalList:
            break

        case .eventState:
            _ = try require(params, StateEventBatch.self, method)
        case .eventTask:
            _ = try require(params, TaskEventPayload.self, method)
        case .eventLog:
            _ = try require(params, LogEventBatch.self, method)
        case .eventGap:
            _ = try require(params, EventGapPayload.self, method)
        case .approvalRequest:
            _ = try require(params, ApprovalRequestPayload.self, method)
        }
    }

    // MARK: Helpers

    private static func require<T: Decodable>(
        _ params: JSONValue?,
        _ type: T.Type,
        _ method: RobotMethod
    ) throws -> T {
        guard let params else {
            throw RPCError.invalidParams("params are required", method: method.rawValue)
        }
        do {
            return try params.decoded(as: T.self)
        } catch let error as RPCError {
            throw error
        } catch {
            throw RPCError.invalidParams(describe(error), method: method.rawValue)
        }
    }

    private static func optional<T: Decodable>(
        _ params: JSONValue?,
        _ type: T.Type,
        _ method: RobotMethod
    ) throws {
        guard let params, !params.isNull else { return }
        do {
            _ = try params.decoded(as: T.self)
        } catch {
            throw RPCError.invalidParams(describe(error), method: method.rawValue)
        }
    }

    /// Methods that take nothing accept an absent payload, JSON null, or an empty object —
    /// but not a populated one, which would mean the caller believed it was passing something.
    private static func allowEmpty(_ params: JSONValue?, _ method: RobotMethod) throws {
        guard let params, !params.isNull else { return }
        guard let object = params.objectValue else {
            throw RPCError.invalidParams("expected no params", method: method.rawValue)
        }
        guard object.isEmpty else {
            throw RPCError.invalidParams(
                "expected no params, got keys: \(object.keys.sorted().joined(separator: ", "))",
                method: method.rawValue
            )
        }
    }

    /// Turn a `DecodingError` into a message that names the offending field.
    ///
    /// The default description is a multi-line dump of coding paths and context. What a client
    /// author needs is "missing required field goal", and what an operator reading a log needs is
    /// something that fits on one line.
    private static func describe(_ error: any Error) -> String {
        guard let decodingError = error as? DecodingError else { return "\(error)" }
        switch decodingError {
        case .keyNotFound(let key, let context):
            return "missing required field \"\(path(context) + key.stringValue)\""
        case .typeMismatch(let type, let context):
            return "field \"\(pathOrRoot(context))\" is not \(type)"
        case .valueNotFound(let type, let context):
            return "field \"\(pathOrRoot(context))\" was null but \(type) is required"
        case .dataCorrupted(let context):
            return context.codingPath.isEmpty
                ? context.debugDescription
                : "field \"\(pathOrRoot(context))\": \(context.debugDescription)"
        @unknown default:
            return "\(decodingError)"
        }
    }

    /// Render a coding path as a dotted field name.
    ///
    /// Drops the leading `v` that `JSONValue`'s boxing introduces — it is an implementation
    /// detail of staying at object depth, and a client author told their payload is missing
    /// "v.goal" would go looking for a field that does not exist in the protocol.
    private static func components(_ context: DecodingError.Context) -> [String] {
        var parts = context.codingPath.map(\.stringValue)
        if parts.first == "v" { parts.removeFirst() }
        return parts
    }

    private static func path(_ context: DecodingError.Context) -> String {
        let parts = components(context)
        return parts.isEmpty ? "" : parts.joined(separator: ".") + "."
    }

    private static func pathOrRoot(_ context: DecodingError.Context) -> String {
        let parts = components(context)
        return parts.isEmpty ? "<root>" : parts.joined(separator: ".")
    }
}
