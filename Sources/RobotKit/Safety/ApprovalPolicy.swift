import Foundation

/// A request to do something, presented for approval before it happens.
public struct ApprovalRequest: Sendable {
    public var intent: RobotIntent
    public var risk: RiskLevel
    /// The tier that will carry it out, if already decided. Nil when approval is sought before
    /// executor selection.
    public var tier: ExecutionTier?
    /// The concrete target, once resolved: "button \"Delete Account\" in window \"Settings\"".
    /// This is what makes an approval prompt meaningful rather than a rubber stamp.
    public var resolvedTarget: String?
    public var taskID: String?
    public var context: String?

    public init(
        intent: RobotIntent,
        risk: RiskLevel,
        tier: ExecutionTier? = nil,
        resolvedTarget: String? = nil,
        taskID: String? = nil,
        context: String? = nil
    ) {
        self.intent = intent
        self.risk = risk
        self.tier = tier
        self.resolvedTarget = resolvedTarget
        self.taskID = taskID
        self.context = context
    }

    public var describedText: String {
        var line = "[\(risk)] \(intent.describedText)"
        if let resolvedTarget { line += " -> \(resolvedTarget)" }
        if let tier { line += " via \(tier)" }
        return line
    }
}

public enum ApprovalDecision: Sendable, Equatable {
    case approved
    case denied(reason: String)
    /// Approved, and don't ask again for this shape of action during this session.
    case approvedForSession
}

public protocol ApprovalPolicy: Sendable {
    var identifier: String { get }
    func decide(_ request: ApprovalRequest) async -> ApprovalDecision
}

/// Approve anything at or below a threshold; refuse the rest.
///
/// The default threshold is `.low`, and that default matters: a robot with accessibility
/// permission can empty a bank account, so the out-of-the-box behaviour has to be that anything
/// which types, presses or deletes needs a human to say yes.
public struct ThresholdApprovalPolicy: ApprovalPolicy {
    public let identifier = "threshold"
    public let maximumAutoApproved: RiskLevel

    public init(maximumAutoApproved: RiskLevel = .low) {
        self.maximumAutoApproved = maximumAutoApproved
    }

    public func decide(_ request: ApprovalRequest) async -> ApprovalDecision {
        // Critical is never auto-approved, whatever the threshold says. A configuration mistake
        // should not be able to authorize a credential change or a permanent deletion.
        if request.risk == .critical {
            return .denied(reason: "critical actions always require explicit interactive approval")
        }
        return request.risk <= maximumAutoApproved
            ? .approved
            : .denied(reason: "risk \(request.risk) exceeds auto-approval threshold \(maximumAutoApproved)")
    }
}

/// Approve everything, including critical actions.
///
/// For tests and for headless runs the operator has explicitly opted into. Constructing this
/// requires naming a justification, so it cannot be reached for absent-mindedly and so the log
/// records who decided to disable the gate.
public struct UnrestrictedApprovalPolicy: ApprovalPolicy {
    public let identifier = "unrestricted"
    public let justification: String

    public init(justification: String) {
        self.justification = justification
    }

    public func decide(_ request: ApprovalRequest) async -> ApprovalDecision { .approved }
}

/// Delegates the decision to a supplied async handler — a SwiftUI sheet, a terminal prompt.
public struct DelegatedApprovalPolicy: ApprovalPolicy {
    public let identifier: String
    private let handler: @Sendable (ApprovalRequest) async -> ApprovalDecision

    public init(identifier: String = "delegated", handler: @escaping @Sendable (ApprovalRequest) async -> ApprovalDecision) {
        self.identifier = identifier
        self.handler = handler
    }

    public func decide(_ request: ApprovalRequest) async -> ApprovalDecision {
        await handler(request)
    }
}

/// Auto-approves below a threshold and escalates the rest to a fallback policy, remembering
/// "approve for session" answers so a long workflow does not re-prompt for the same shape of
/// action on every step.
public actor SessionApprovalPolicy: ApprovalPolicy {
    public nonisolated let identifier = "session"

    private let automatic: RiskLevel
    private let escalation: any ApprovalPolicy
    private var sessionApprovals: Set<String> = []
    private let logger: RobotLogger

    public init(automaticBelow: RiskLevel = .low, escalation: any ApprovalPolicy, logger: RobotLogger = .disabled) {
        self.automatic = automaticBelow
        self.escalation = escalation
        self.logger = logger
    }

    public func decide(_ request: ApprovalRequest) async -> ApprovalDecision {
        if request.risk <= automatic { return .approved }
        if request.risk == .critical {
            // Never cached, never automatic. Always a fresh human decision.
            return await escalation.decide(request)
        }

        let key = signature(for: request)
        if sessionApprovals.contains(key) {
            logger.debug("approval", "auto-approved from session grant", ["signature": key])
            return .approved
        }

        let decision = await escalation.decide(request)
        if case .approvedForSession = decision {
            sessionApprovals.insert(key)
            return .approved
        }
        return decision
    }

    /// A stable key for "this kind of action", ignoring the specific text typed or element
    /// matched. Granting "you may press buttons in Xcode" must not silently grant
    /// "you may press buttons anywhere".
    private func signature(for request: ApprovalRequest) -> String {
        switch request.intent {
        case .press: return "press:\(request.resolvedTarget ?? "?")"
        case .setText, .typeText, .clearText: return "text-input"
        case .pressKey(let stroke): return "key:\(stroke.describedText)"
        case .runCommand(let command): return "command:\(command.executable)"
        case .quitApplication(let selector, _): return "quit:\(selector)"
        default: return "intent:\(request.intent.describedText)"
        }
    }

    public func clearSessionGrants() {
        sessionApprovals.removeAll()
    }
}
