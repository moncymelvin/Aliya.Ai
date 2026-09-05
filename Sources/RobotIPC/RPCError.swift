import Foundation

/// Error codes carried on the wire.
///
/// The `-32700…-32600` range is JSON-RPC's own and keeps its defined meanings. The
/// `-32000…-32099` range is reserved by the spec for the application, and this is where the
/// robot's own conditions live.
///
/// These are codes rather than strings because clients branch on them: a CLI retries on
/// `notReady`, prints setup guidance on `permissionDenied`, and exits non-zero on
/// `approvalDenied`. Matching on message text would break the first time the wording improved.
public enum RPCErrorCode: Int, Sendable, Hashable, Codable, CaseIterable {
    // JSON-RPC 2.0
    case parseError = -32700
    case invalidRequest = -32600
    case methodNotFound = -32601
    case invalidParams = -32602
    case internalError = -32603

    // AIRobot
    /// The peer failed identity validation — wrong uid, or a code signature that did not satisfy
    /// the pinned requirement.
    case unauthorized = -32000
    /// Client and daemon speak incompatible protocol major versions.
    case protocolVersionMismatch = -32001
    /// The daemon is starting, or is in safe mode after a crash loop.
    case notReady = -32002
    /// A macOS privacy permission the operation needs has not been granted.
    case permissionDenied = -32003
    /// A human, or the active profile, refused the action.
    case approvalDenied = -32004
    /// The action needed approval and no approval-capable client was connected.
    case approvalUnavailable = -32005
    /// The robot is paused or stopped.
    case controlNotRunning = -32006
    /// Rate limit or task budget exceeded.
    case rateLimited = -32007
    /// No task with that identifier.
    case taskNotFound = -32008
    /// A single message exceeded the size limit.
    case frameTooLarge = -32009
    /// A method was called before `daemon.hello` completed.
    case handshakeRequired = -32010
    /// The method exists but is not legal in this direction, or not on this transport.
    case methodNotAllowed = -32011
    /// The target of an action could not be resolved: no such element, no such menu path.
    ///
    /// Distinct from `internalError` because it is the caller's problem to act on, not the
    /// daemon's to fix — and the data carries what *was* available, which is the only thing that
    /// makes it actionable.
    case targetNotFound = -32012
    /// Refused by the safety floor or the access profile. Not retryable and not negotiable.
    case refusedBySafetyPolicy = -32013

    public var isRetryable: Bool {
        switch self {
        case .notReady, .rateLimited, .internalError: return true
        default: return false
        }
    }
}

public struct RPCError: Error, Sendable, Hashable, Codable, CustomStringConvertible {
    public var code: Int
    public var message: String
    /// Structured detail. Kept as a free-form document so an endpoint can attach whatever the
    /// caller needs without a protocol revision.
    public var data: JSONValue?

    public init(code: RPCErrorCode, message: String, data: [String: JSONValue]? = nil) {
        self.code = code.rawValue
        self.message = message
        self.data = data.map { JSONValue.object($0) }
    }

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public var errorCode: RPCErrorCode? { RPCErrorCode(rawValue: code) }

    public var description: String {
        var text = "[\(code)] \(message)"
        if let data, case .object(let fields) = data, !fields.isEmpty {
            let rendered = fields.sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
            text += " (\(rendered))"
        }
        return text
    }

    // MARK: Common constructors

    public static func methodNotFound(_ method: String) -> RPCError {
        RPCError(code: .methodNotFound, message: "unknown method", data: ["method": .string(method)])
    }

    public static func invalidParams(_ detail: String, method: String? = nil) -> RPCError {
        var fields: [String: JSONValue] = ["detail": .string(detail)]
        if let method { fields["method"] = .string(method) }
        return RPCError(code: .invalidParams, message: "invalid params", data: fields)
    }

    public static func invalidRequest(_ detail: String) -> RPCError {
        RPCError(code: .invalidRequest, message: "invalid request", data: ["detail": .string(detail)])
    }

    public static func handshakeRequired() -> RPCError {
        RPCError(code: .handshakeRequired, message: "daemon.hello must be the first message on a connection")
    }
}
