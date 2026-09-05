import Foundation

/// Permission to drive an application from pixels, for a bounded time.
///
/// A frame-rate control loop cannot ask for approval per action — that would be a prompt sixty
/// times a second, which is not a safety control but a denial of service. So the unit of approval
/// is the *session*: one clearly-described, bounded, revocable grant, approved once.
///
/// ```
///   "drive the window \"Target\" with mouse and keyboard for up to 60 seconds,
///    at most 20 actions a second, using only the arrow keys and space"
/// ```
///
/// That is a question a person can actually answer. "May I click at 412,318?", asked sixty times
/// a second, is not.
///
/// Inside the grant, four things still hold, and all four are cheap enough to check every frame:
/// the kill switch, the region (input outside it is refused, so a loop cannot wander into another
/// application), the key allowlist (so a policy cannot press ⌘Q), and the rate limit.
public struct VisualControlGrant: Sendable, Hashable, Codable {

    /// Where input may be synthesized, in screen points. Nothing outside is permitted.
    ///
    /// The most important field. A visual policy works from coordinates it inferred from pixels,
    /// and a mistake in that inference is a click in the wrong place — which, unbounded, could be
    /// any window on the machine.
    public var region: RobotRect
    /// Hard stop. The session ends when this elapses whatever the policy wants.
    public var maximumSeconds: Double
    /// Ceiling on synthesized actions per second.
    public var maximumActionsPerSecond: Int
    /// Keys the policy may press. Empty means none — a mouse-only grant.
    ///
    /// An allowlist rather than a denylist: the set of dangerous chords is not enumerable, and a
    /// policy that can press any key can quit the application, close the window, or open a
    /// terminal.
    public var allowedKeys: [String]
    /// Whether the policy may click, as opposed to only moving the pointer.
    public var allowsClicking: Bool
    /// What is being driven, for the approval prompt and the log.
    public var describedTarget: String

    public init(
        region: RobotRect,
        maximumSeconds: Double = 60,
        maximumActionsPerSecond: Int = 20,
        allowedKeys: [String] = [],
        allowsClicking: Bool = true,
        describedTarget: String = "the focused window"
    ) {
        self.region = region
        self.maximumSeconds = max(0, min(600, maximumSeconds))
        self.maximumActionsPerSecond = max(1, min(120, maximumActionsPerSecond))
        self.allowedKeys = allowedKeys
        self.allowsClicking = allowsClicking
        self.describedTarget = describedTarget
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            region: try container.decode(RobotRect.self, forKey: .region),
            maximumSeconds: try container.decode(Double.self, forKey: .maximumSeconds, default: 60),
            maximumActionsPerSecond: try container.decode(Int.self, forKey: .maximumActionsPerSecond, default: 20),
            allowedKeys: try container.decode([String].self, forKey: .allowedKeys, default: []),
            allowsClicking: try container.decode(Bool.self, forKey: .allowsClicking, default: true),
            describedTarget: try container.decode(String.self, forKey: .describedTarget, default: "the focused window")
        )
    }

    public var describedText: String {
        var parts = ["drive \(describedTarget)"]
        parts.append("for up to \(Int(maximumSeconds))s")
        parts.append("at most \(maximumActionsPerSecond) actions/s")
        parts.append(allowsClicking ? "mouse" : "no clicking")
        if !allowedKeys.isEmpty { parts.append("keys: \(allowedKeys.joined(separator: ","))") }
        return parts.joined(separator: ", ")
    }

    /// Whether a point is inside the region this grant covers.
    public func permits(point: RobotPoint) -> Bool { region.contains(point) }

    public func permits(key: String) -> Bool {
        allowedKeys.contains { $0.caseInsensitiveCompare(key) == .orderedSame }
    }
}

/// Something a fast controller wants done to the machine.
///
/// Deliberately tiny. A visual control loop runs inside a frame budget, and a vocabulary large
/// enough to express arbitrary automation would be one the safety layer could not check cheaply.
public enum ControlAction: Sendable, Hashable {
    case moveMouse(to: RobotPoint)
    case click(at: RobotPoint)
    case pressKey(String)
    case holdKey(String)
    case releaseKey(String)

    public var describedText: String {
        switch self {
        case .moveMouse(let point): return "move to \(Int(point.x)),\(Int(point.y))"
        case .click(let point): return "click at \(Int(point.x)),\(Int(point.y))"
        case .pressKey(let key): return "press \(key)"
        case .holdKey(let key): return "hold \(key)"
        case .releaseKey(let key): return "release \(key)"
        }
    }
}

/// Something worth thinking about, as opposed to reacting to.
///
/// The boundary between the fast loop and the slow one. The loop handles frames; these are the
/// handful of moments where "what should the strategy be" is a real question — and they arrive at
/// human timescales, seconds apart, which is what makes it affordable to answer them with
/// something expensive.
///
/// A model is *never* consulted per frame, and this type is why: it is the only thing that
/// crosses out of the realtime subsystem toward anything that can reason.
public enum StrategicSignal: Sendable, Hashable, Codable {
    /// The scene changed wholesale — a new screen, a level, a menu.
    case sceneChanged(changeRatio: Double)
    /// Something is on screen the policy has no rule for.
    case unknownObject(kind: String, at: RobotRect)
    /// Something the policy was tracking is gone.
    case objectLost(kind: String)
    /// Nothing has changed for a long time, and the policy expected it to.
    case stalled(seconds: Double)
    /// The policy ran but nothing it did had any effect.
    case strategyFailed(reason: String)
    /// The session's time or action budget ran out.
    case budgetExhausted(reason: String)

    public var describedText: String {
        switch self {
        case .sceneChanged(let ratio): return "scene changed (\(Int(ratio * 100))%)"
        case .unknownObject(let kind, _): return "unknown object: \(kind)"
        case .objectLost(let kind): return "lost: \(kind)"
        case .stalled(let seconds): return "stalled for \(String(format: "%.1f", seconds))s"
        case .strategyFailed(let reason): return "strategy failed: \(reason)"
        case .budgetExhausted(let reason): return "budget exhausted: \(reason)"
        }
    }
}
