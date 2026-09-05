import Foundation
import RobotIPC
import RobotKit

/// What went wrong, distinguished by *where*.
///
/// The distinction this type exists to preserve: a transport failure is not a robot failure. If
/// the socket dies mid-request, the action may well have happened — reporting that as "the press
/// failed" would be a lie, and a caller that retries on it could press the button twice. Every
/// case below answers a different question for the caller, and only `actionFailed` means the
/// robot tried and did not succeed.
public enum RobotClientError: Error, Sendable, CustomStringConvertible {
    /// No daemon is listening. Nothing was attempted.
    case daemonUnavailable(path: String, detail: String)
    /// The connection dropped. Whether the request took effect is *unknown*.
    case connectionLost(detail: String, requestInFlight: Bool)
    /// Client and daemon speak different protocol versions.
    case protocolMismatch(peerVersion: Int, thisVersion: Int)
    /// The peer refused us — code signature or uid.
    case unauthorized(detail: String)
    /// The daemon does not serve this method.
    case methodUnavailable(method: String, detail: String)
    /// A macOS privacy permission is missing.
    case permissionDenied(permission: String, detail: String)
    /// A human or a policy refused the action. It did not happen.
    case actionRejected(intent: String, risk: String?, reason: String)
    /// The robot tried and did not succeed.
    case actionFailed(RobotError)
    /// The daemon restarted while a task was in flight; it was recorded, not resumed.
    case taskInterrupted(taskID: String)
    case taskNotFound(taskID: String)
    /// The robot is paused or stopped.
    case notRunning(detail: String)
    case rateLimited(detail: String)
    /// A well-formed answer that made no sense for the request.
    case malformedResponse(detail: String)
    case invalidRequest(detail: String)
    case timedOut(seconds: Double)
    case internalFailure(detail: String)

    public var description: String {
        switch self {
        case .daemonUnavailable(let path, let detail):
            return "no daemon listening at \(path): \(detail)"
        case .connectionLost(let detail, let inFlight):
            return inFlight
                ? "connection lost with a request in flight — the action may or may not have happened: \(detail)"
                : "connection lost: \(detail)"
        case .protocolMismatch(let peer, let ours):
            return "protocol mismatch: daemon speaks \(peer), this client speaks \(ours)"
        case .unauthorized(let detail):
            return "not authorized to control this robot: \(detail)"
        case .methodUnavailable(let method, let detail):
            return "\(method) is not available: \(detail)"
        case .permissionDenied(let permission, let detail):
            return "permission required: \(permission) — \(detail)"
        case .actionRejected(let intent, let risk, let reason):
            return "action rejected\(risk.map { " [\($0)]" } ?? ""): \(intent) — \(reason)"
        case .actionFailed(let error):
            return error.description
        case .taskInterrupted(let taskID):
            return "task \(taskID) was interrupted by a daemon restart and was not resumed"
        case .taskNotFound(let taskID):
            return "no task with id \(taskID)"
        case .notRunning(let detail):
            return "robot is not running: \(detail)"
        case .rateLimited(let detail):
            return "rate limited: \(detail)"
        case .malformedResponse(let detail):
            return "malformed response: \(detail)"
        case .invalidRequest(let detail):
            return "invalid request: \(detail)"
        case .timedOut(let seconds):
            return "timed out after \(String(format: "%.1f", seconds))s"
        case .internalFailure(let detail):
            return "internal failure: \(detail)"
        }
    }

    /// Whether retrying the identical call is safe.
    ///
    /// `connectionLost` with a request in flight is deliberately *not* retryable: the request
    /// may have taken effect, and repeating it could act twice.
    public var isSafeToRetry: Bool {
        switch self {
        case .daemonUnavailable, .timedOut, .rateLimited:
            return true
        case .connectionLost(_, let inFlight):
            return !inFlight
        default:
            return false
        }
    }

    /// Whether the caller should give up rather than reconnect.
    public var isFatal: Bool {
        switch self {
        case .protocolMismatch, .unauthorized: return true
        default: return false
        }
    }

    /// Translate a wire error into the client's vocabulary.
    public static func from(_ error: RPCError) -> RobotClientError {
        switch error.errorCode {
        case .protocolVersionMismatch:
            return .protocolMismatch(
                peerVersion: error.data?["peerVersion"]?.intValue ?? -1,
                thisVersion: ProtocolVersion.current
            )
        case .unauthorized:
            return .unauthorized(detail: error.message)
        case .methodNotFound, .methodNotAllowed:
            return .methodUnavailable(
                method: error.data?["method"]?.stringValue ?? "unknown",
                detail: error.message
            )
        case .permissionDenied:
            return .permissionDenied(
                permission: error.data?["permission"]?.stringValue ?? "unknown",
                detail: error.data?["detail"]?.stringValue ?? error.message
            )
        case .approvalDenied, .approvalUnavailable:
            return .actionRejected(
                intent: error.data?["intent"]?.stringValue ?? "action",
                risk: error.data?["risk"]?.stringValue,
                reason: error.data?["reason"]?.stringValue ?? error.message
            )
        case .controlNotRunning:
            return .notRunning(detail: error.data?["reason"]?.stringValue ?? error.message)
        case .rateLimited:
            return .rateLimited(detail: error.message)
        case .taskNotFound:
            return .taskNotFound(taskID: error.data?["taskID"]?.stringValue ?? "unknown")
        case .invalidParams, .invalidRequest:
            return .invalidRequest(detail: error.data?["detail"]?.stringValue ?? error.message)
        case .notReady:
            return .daemonUnavailable(path: "", detail: error.message)
        default:
            return .internalFailure(detail: error.description)
        }
    }
}
