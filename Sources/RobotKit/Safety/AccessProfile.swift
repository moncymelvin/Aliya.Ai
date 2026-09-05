import Foundation

/// How much of the machine the robot is allowed to touch.
///
/// A profile is a statement of intent by the person running the robot: read-only while they are
/// still deciding whether to trust it, guarded for everyday use, trusted when they are watching
/// it work on something they set up themselves. It is deliberately a small, readable value —
/// somebody has to be able to look at it and know what the robot can do.
///
/// A profile can only *narrow*. Nothing here can loosen `SafetyFloor`, and nothing here can
/// auto-approve a critical action. Those are not options that were left out; they are the reason
/// there is a floor at all.
public struct AccessProfile: Sendable, Hashable, Codable {

    public var name: String
    /// Risk at or below which the robot proceeds without asking.
    ///
    /// Settable only through `setAutoApproveUpTo`, so there is no path — initializer, decoder or
    /// direct assignment — that produces a profile which auto-approves a critical action.
    public private(set) var autoApproveUpTo: RiskLevel
    /// The lowest-fidelity tier this profile permits. `.rawInput` allows everything.
    public var deepestPermittedTier: ExecutionTier
    /// Whether `runCommand` is available at all.
    public var allowsShellCommands: Bool
    /// Whether the reasoning gateway may be consulted, which means talking to a network service.
    public var allowsExternalReasoning: Bool
    /// The highest risk an externally-proposed action may carry.
    ///
    /// Separate from `autoApproveUpTo`, and lower in every preset. A model that has never seen
    /// the screen suggesting a HIGH action should not reach the approval gate at all — the
    /// question of whether a human *would* say yes is not the question.
    public var maximumProposedRisk: RiskLevel
    /// Command shapes refused in addition to the floor's.
    public var deniedCommandPatterns: [String]
    /// Paths that may not be modified, in addition to the floor's.
    public var protectedPaths: [String]
    public var rateLimit: RateLimit
    public var circuitBreaker: CircuitBreakerSettings

    public init(
        name: String,
        autoApproveUpTo: RiskLevel = .low,
        deepestPermittedTier: ExecutionTier = .rawInput,
        allowsShellCommands: Bool = true,
        allowsExternalReasoning: Bool = false,
        maximumProposedRisk: RiskLevel = .medium,
        deniedCommandPatterns: [String] = [],
        protectedPaths: [String] = [],
        rateLimit: RateLimit = RateLimit(),
        circuitBreaker: CircuitBreakerSettings = CircuitBreakerSettings()
    ) {
        self.name = name
        // A profile that could auto-approve a critical action would be a profile that turns the
        // gate off. Clamped here rather than checked at the call site, so there is no
        // construction path that produces one.
        self.autoApproveUpTo = min(autoApproveUpTo, .high)
        self.deepestPermittedTier = deepestPermittedTier
        self.allowsShellCommands = allowsShellCommands
        self.allowsExternalReasoning = allowsExternalReasoning
        self.maximumProposedRisk = min(maximumProposedRisk, .medium)
        self.deniedCommandPatterns = deniedCommandPatterns
        self.protectedPaths = protectedPaths
        self.rateLimit = rateLimit
        self.circuitBreaker = circuitBreaker
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Through the same initializer, so a profile that arrives as JSON is clamped exactly like
        // one written in Swift. Decoding straight into the stored properties would be a way
        // around the rules above.
        self.init(
            name: try container.decode(String.self, forKey: .name),
            autoApproveUpTo: try container.decode(RiskLevel.self, forKey: .autoApproveUpTo, default: .low),
            deepestPermittedTier: try container.decode(ExecutionTier.self, forKey: .deepestPermittedTier, default: .rawInput),
            allowsShellCommands: try container.decode(Bool.self, forKey: .allowsShellCommands, default: true),
            allowsExternalReasoning: try container.decode(Bool.self, forKey: .allowsExternalReasoning, default: false),
            maximumProposedRisk: try container.decode(RiskLevel.self, forKey: .maximumProposedRisk, default: .medium),
            deniedCommandPatterns: try container.decode([String].self, forKey: .deniedCommandPatterns, default: []),
            protectedPaths: try container.decode([String].self, forKey: .protectedPaths, default: []),
            rateLimit: try container.decode(RateLimit.self, forKey: .rateLimit, default: RateLimit()),
            circuitBreaker: try container.decode(CircuitBreakerSettings.self, forKey: .circuitBreaker, default: CircuitBreakerSettings())
        )
    }

    // MARK: - Presets

    /// Look, never touch. What a person should run first.
    public static let readOnly = AccessProfile(
        name: "read-only",
        autoApproveUpTo: .low,
        deepestPermittedTier: .accessibilityAction,
        allowsShellCommands: false,
        allowsExternalReasoning: false,
        maximumProposedRisk: .low,
        rateLimit: RateLimit(actionsPerMinute: 240, riskyActionsPerMinute: 0),
        circuitBreaker: CircuitBreakerSettings()
    )

    /// The default. Reads freely, asks before it changes anything.
    public static let guarded = AccessProfile(
        name: "guarded",
        autoApproveUpTo: .low,
        deepestPermittedTier: .rawInput,
        allowsShellCommands: true,
        allowsExternalReasoning: false,
        rateLimit: RateLimit(actionsPerMinute: 240, riskyActionsPerMinute: 30)
    )

    /// For a person who set up the task and is watching it run.
    ///
    /// Still not permission to do anything: high-risk actions are asked about, critical ones
    /// always, and the floor is untouched.
    public static let trusted = AccessProfile(
        name: "trusted",
        autoApproveUpTo: .medium,
        deepestPermittedTier: .rawInput,
        allowsShellCommands: true,
        allowsExternalReasoning: true,
        rateLimit: RateLimit(actionsPerMinute: 600, riskyActionsPerMinute: 120)
    )

    public static let presets: [AccessProfile] = [.readOnly, .guarded, .trusted]

    public static func named(_ name: String) -> AccessProfile? {
        presets.first { $0.name == name.lowercased() }
    }

    /// Raise or lower the auto-approval threshold, clamped below critical.
    public mutating func setAutoApproveUpTo(_ level: RiskLevel) {
        autoApproveUpTo = min(level, .high)
    }

    /// A copy of this profile under a different name — what a caller who tweaks a preset has.
    public func renamed(_ newName: String) -> AccessProfile {
        var copy = self
        copy.name = newName
        return copy
    }
}

/// How fast the robot may act.
///
/// Not a performance control. A robot that has misunderstood its instructions does damage in
/// proportion to how many actions it gets to take before somebody notices, and the number of
/// deliberate UI actions a *task* legitimately needs per minute is small.
public struct RateLimit: Sendable, Hashable, Codable {
    /// Ceiling on actions of any kind.
    public var actionsPerMinute: Int
    /// Ceiling on actions above `.low` — the ones that change something.
    public var riskyActionsPerMinute: Int

    public init(actionsPerMinute: Int = 240, riskyActionsPerMinute: Int = 30) {
        self.actionsPerMinute = max(0, actionsPerMinute)
        self.riskyActionsPerMinute = max(0, riskyActionsPerMinute)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            actionsPerMinute: try container.decode(Int.self, forKey: .actionsPerMinute, default: 240),
            riskyActionsPerMinute: try container.decode(Int.self, forKey: .riskyActionsPerMinute, default: 30)
        )
    }
}

/// When to stop trying.
///
/// A robot that fails the same action forty times in a row is not going to succeed on the
/// forty-first; it is stuck, and every attempt is another chance to press the wrong thing. The
/// breaker turns that into a clear refusal that a human or an orchestrator can act on.
public struct CircuitBreakerSettings: Sendable, Hashable, Codable {
    /// Consecutive failures of the same kind of action before the breaker opens.
    public var failureThreshold: Int
    /// How long it stays open.
    public var cooldownSeconds: Double

    public init(failureThreshold: Int = 5, cooldownSeconds: Double = 30) {
        self.failureThreshold = max(1, failureThreshold)
        self.cooldownSeconds = max(0, cooldownSeconds)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            failureThreshold: try container.decode(Int.self, forKey: .failureThreshold, default: 5),
            cooldownSeconds: try container.decode(Double.self, forKey: .cooldownSeconds, default: 30)
        )
    }
}
