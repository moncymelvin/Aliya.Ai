import Foundation
import RobotKit

/// The daemon asking a human, through a client, to approve an action.
///
/// This is the one place the protocol runs daemon → client as a *request* rather than a
/// notification, and it is why the envelope is JSON-RPC rather than a simpler request/response
/// scheme. A daemon has no host process to hand a closure to, so approval has to travel.
///
/// The fields mirror `RobotKit.ApprovalRequest` rather than reusing it, so that the wire contract
/// is owned by the protocol and an internal refactor cannot silently change what a human is
/// shown before they press "allow".
public struct ApprovalRequestPayload: Sendable, Hashable, Codable {
    public var requestID: String
    /// What is about to happen, in the same words the audit log will record.
    public var intentDescription: String
    /// The machine-readable intent, so a client can render it richly rather than parsing prose.
    public var intent: RobotIntent
    public var risk: RiskLevel
    public var tier: ExecutionTier?
    /// The specific thing that will be acted on: "button \"Delete Account\" in window
    /// \"Settings\"". Without this an approval prompt is a rubber stamp.
    public var resolvedTarget: String?
    public var executorPlan: String?
    public var taskID: String?
    /// How long the daemon will wait. On expiry the action is denied — never allowed.
    public var expiresInMilliseconds: Int

    public init(
        requestID: String,
        intentDescription: String,
        intent: RobotIntent,
        risk: RiskLevel,
        tier: ExecutionTier? = nil,
        resolvedTarget: String? = nil,
        executorPlan: String? = nil,
        taskID: String? = nil,
        expiresInMilliseconds: Int = 30_000
    ) {
        self.requestID = requestID
        self.intentDescription = intentDescription
        self.intent = intent
        self.risk = risk
        self.tier = tier
        self.resolvedTarget = resolvedTarget
        self.executorPlan = executorPlan
        self.taskID = taskID
        self.expiresInMilliseconds = expiresInMilliseconds
    }

    /// Written out because synthesized decoding ignores initializer defaults; a daemon that
    /// predates a field here must still be readable by a newer client.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            requestID: try container.decode(String.self, forKey: .requestID),
            intentDescription: try container.decode(String.self, forKey: .intentDescription),
            intent: try container.decode(RobotIntent.self, forKey: .intent),
            risk: try container.decode(RiskLevel.self, forKey: .risk),
            tier: try container.decodeIfPresent(ExecutionTier.self, forKey: .tier),
            resolvedTarget: try container.decodeIfPresent(String.self, forKey: .resolvedTarget),
            executorPlan: try container.decodeIfPresent(String.self, forKey: .executorPlan),
            taskID: try container.decodeIfPresent(String.self, forKey: .taskID),
            expiresInMilliseconds: try container.decode(Int.self, forKey: .expiresInMilliseconds, default: 30_000)
        )
    }
}

/// A human's answer.
///
/// There is no "defer" or "ask later": every path that is not an explicit approval is a denial.
/// An action that cannot get a decision must not proceed, and it must not proceed in some
/// weakened form either — the daemon never silently downgrades an action because approval was
/// unavailable.
public enum ApprovalDecisionWire: Sendable, Hashable, Codable {
    case approved
    case approvedForSession
    case denied(reason: String)

    private enum CodingKeys: String, CodingKey {
        case decision, reason
    }

    private enum Kind: String, Codable {
        case approved, approvedForSession, denied
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .decision) {
        case .approved:
            self = .approved
        case .approvedForSession:
            self = .approvedForSession
        case .denied:
            self = .denied(reason: try container.decodeIfPresent(String.self, forKey: .reason) ?? "denied")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .approved:
            try container.encode(Kind.approved, forKey: .decision)
        case .approvedForSession:
            try container.encode(Kind.approvedForSession, forKey: .decision)
        case .denied(let reason):
            try container.encode(Kind.denied, forKey: .decision)
            try container.encode(reason, forKey: .reason)
        }
    }

    public var isApproval: Bool {
        switch self {
        case .approved, .approvedForSession: return true
        case .denied: return false
        }
    }
}

public extension ApprovalRequestPayload {
    /// The domain form of the same question.
    ///
    /// The wire type and `RobotKit.ApprovalRequest` are deliberately separate — the protocol
    /// owns what a human is shown — but a client that already knows how to render one prompt
    /// should not have to write a second one. The conversion is explicit and in one place so a
    /// field added on either side is a visible omission here rather than a silent one.
    var asApprovalRequest: ApprovalRequest {
        ApprovalRequest(
            intent: intent,
            risk: risk,
            tier: tier,
            resolvedTarget: resolvedTarget,
            taskID: taskID,
            context: executorPlan
        )
    }
}

public extension ApprovalDecision {
    var wireForm: ApprovalDecisionWire {
        switch self {
        case .approved: return .approved
        case .approvedForSession: return .approvedForSession
        case .denied(let reason): return .denied(reason: reason)
        }
    }
}

public struct ApprovalResponsePayload: Sendable, Hashable, Codable {
    public var requestID: String
    public var decision: ApprovalDecisionWire

    public init(requestID: String, decision: ApprovalDecisionWire) {
        self.requestID = requestID
        self.decision = decision
    }
}
