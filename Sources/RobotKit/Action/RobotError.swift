import Foundation

/// Every way an action can fail, as data rather than as a message.
///
/// `Codable` because failures travel: into the action log, into a skill's failure record, and
/// into the reasoning gateway's context when the robot escalates. "What went wrong" has to
/// survive that trip in a form the receiver can branch on.
public enum RobotError: Error, Sendable, Hashable, CustomStringConvertible {
    case permissionDenied(RobotPermissionKind, detail: String)
    case applicationNotFound(String)
    case applicationLaunchFailed(String, reason: String)
    case windowNotFound(String)
    case elementNotFound(query: String, searched: Int)
    /// Several candidates scored close enough that picking one would be a guess. Reported rather
    /// than resolved, because guessing is how an agent presses the wrong button.
    case ambiguousMatch(query: String, candidates: [String])
    case elementNotActionable(element: String, requested: String)
    case actionFailed(element: String, action: String, reason: String)
    case accessibilityAPIError(code: Int32, detail: String)
    case timeout(waitingFor: String, seconds: Double)
    case conditionNotMet(String)
    case processFailed(command: String, exitCode: Int32, stderr: String)
    case adapterUnavailable(String, reason: String)
    case noExecutorAvailable(intent: String)
    case approvalDenied(intent: String, risk: RiskLevel, reason: String)
    /// The screen moved between deciding what to act on and acting on it.
    case targetChanged(intent: String, approved: String, now: String)
    /// A menu path could not be resolved. Carries what *was* available at the failing level,
    /// which is the only thing that makes the failure actionable.
    case menuPathNotFound(application: String, path: [String], failedAt: Int, candidates: [String])
    /// Refused by the local safety layer — a floor rule or the access profile.
    case refusedBySafetyPolicy(intent: String, rule: String, detail: String)
    /// Too many actions too fast.
    case rateLimited(intent: String, limit: Int, window: String)
    /// This action has failed repeatedly and the breaker is open.
    case circuitOpen(intent: String, failures: Int, retryInSeconds: Double)
    case cancelled(reason: String)
    case paused
    case invalidArgument(String)
    case reasoningUnavailable(String)
    case reasoningRejected(String)
    case internalError(String)

    public var description: String {
        switch self {
        case .permissionDenied(let kind, let detail):
            return "permission denied: \(kind.rawValue) — \(detail)"
        case .applicationNotFound(let name):
            return "application not found: \(name)"
        case .applicationLaunchFailed(let name, let reason):
            return "failed to launch \(name): \(reason)"
        case .windowNotFound(let title):
            return "window not found: \(title)"
        case .elementNotFound(let query, let searched):
            return "element not found for \(query) (searched \(searched) elements)"
        case .ambiguousMatch(let query, let candidates):
            return "ambiguous match for \(query): \(candidates.joined(separator: " | "))"
        case .elementNotActionable(let element, let requested):
            return "element \(element) cannot \(requested)"
        case .actionFailed(let element, let action, let reason):
            return "action \(action) on \(element) failed: \(reason)"
        case .accessibilityAPIError(let code, let detail):
            return "accessibility error \(code): \(detail)"
        case .timeout(let waitingFor, let seconds):
            return "timed out after \(String(format: "%.1f", seconds))s waiting for \(waitingFor)"
        case .conditionNotMet(let condition):
            return "condition not met: \(condition)"
        case .processFailed(let command, let code, let stderr):
            return "command failed (\(code)): \(command)\n\(stderr.prefix(500))"
        case .adapterUnavailable(let adapter, let reason):
            return "adapter \(adapter) unavailable: \(reason)"
        case .noExecutorAvailable(let intent):
            return "no executor can handle: \(intent)"
        case .menuPathNotFound(let application, let path, let failedAt, let candidates):
            let reached = path.prefix(failedAt).joined(separator: " → ")
            let missing = failedAt < path.count ? path[failedAt] : "?"
            let available = candidates.prefix(12).joined(separator: ", ")
            return "no menu item \"\(missing)\" in \(application)"
                + (reached.isEmpty ? "" : " under \(reached)")
                + (candidates.isEmpty ? "" : "; available: \(available)")
        case .refusedBySafetyPolicy(let intent, let rule, let detail):
            return "\(intent) refused by the safety policy [\(rule)]: \(detail)"
        case .rateLimited(let intent, let limit, let window):
            return "\(intent) refused: rate limit of \(limit) per \(window) reached"
        case .circuitOpen(let intent, let failures, let retryInSeconds):
            return "\(intent) refused: \(failures) consecutive failures, retry in \(String(format: "%.0f", retryInSeconds))s"
        case .targetChanged(let intent, let approved, let now):
            return "target changed before \(intent) could run: approved \(approved), now \(now)"
        case .approvalDenied(let intent, let risk, let reason):
            return "approval denied for \(risk) action \(intent): \(reason)"
        case .cancelled(let reason):
            return "cancelled: \(reason)"
        case .paused:
            return "robot is paused"
        case .invalidArgument(let detail):
            return "invalid argument: \(detail)"
        case .reasoningUnavailable(let detail):
            return "reasoning provider unavailable: \(detail)"
        case .reasoningRejected(let detail):
            return "reasoning output rejected: \(detail)"
        case .internalError(let detail):
            return "internal error: \(detail)"
        }
    }

    /// Whether retrying the identical action could plausibly succeed.
    ///
    /// Used by the action engine to decide between retrying, falling back to a lower tier, and
    /// giving up — and by the orchestrator to decide whether a failure is worth escalating to
    /// an external model at all. Asking an LLM to reason about a denied permission is a waste
    /// of a round trip; asking it about a not-found element is not.
    public var isTransient: Bool {
        switch self {
        case .elementNotFound, .windowNotFound, .timeout, .conditionNotMet, .actionFailed,
             .accessibilityAPIError, .applicationNotFound:
            return true
        case .targetChanged:
            // The screen moved. The same action against freshly resolved state may well be the
            // right thing to do — but that is the caller's decision to retake, not a retry.
            return true
        case .menuPathNotFound:
            // A menu that is not there now may be there once the application is in a different
            // state — a document open, a selection made. Worth another look, unlike a floor rule.
            return true
        case .rateLimited, .circuitOpen:
            // Both clear on their own: waiting is a real recovery, which is exactly what
            // `isTransient` is asked about.
            return true
        case .refusedBySafetyPolicy:
            // Nothing about waiting or retrying changes a floor rule.
            return false
        case .permissionDenied, .approvalDenied, .cancelled, .paused, .invalidArgument,
             .noExecutorAvailable, .ambiguousMatch, .elementNotActionable, .adapterUnavailable,
             .applicationLaunchFailed, .processFailed, .reasoningUnavailable, .reasoningRejected,
             .internalError:
            return false
        }
    }

    /// Whether a *different* executor tier might succeed where this one failed.
    public var warrantsFallback: Bool {
        switch self {
        case .elementNotActionable, .actionFailed, .accessibilityAPIError, .adapterUnavailable,
             .elementNotFound, .processFailed:
            return true
        case .applicationNotFound, .applicationLaunchFailed:
            // Launch Services not knowing an application does not mean nothing does. An adapter
            // may resolve it by a nickname, or find it somewhere Launch Services has not
            // indexed — so a failure at the native tier has to let the lower tiers try.
            return true
        default:
            return false
        }
    }
}

/// The macOS privacy permissions the robot can need. Named here, in the pure core, so that
/// `RobotError` can describe a permission failure without `RobotKit` importing anything.
public enum RobotPermissionKind: String, Sendable, Codable, Hashable, CaseIterable {
    case accessibility
    case screenRecording
    case automation
    case inputMonitoring
    case fileAccess
}

public struct PermissionStatus: Sendable, Codable, Hashable {
    public var kind: RobotPermissionKind
    public var isGranted: Bool
    /// Whether asking would produce a system prompt. False once the user has answered — macOS
    /// only ever prompts once per permission per app identity, after which the only path is
    /// System Settings.
    public var canPrompt: Bool
    public var detail: String

    public init(kind: RobotPermissionKind, isGranted: Bool, canPrompt: Bool, detail: String) {
        self.kind = kind
        self.isGranted = isGranted
        self.canPrompt = canPrompt
        self.detail = detail
    }
}
