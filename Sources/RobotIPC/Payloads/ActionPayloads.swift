import Foundation
import RobotKit

public struct ActionPerformParams: Sendable, Hashable, Codable {
    public var intent: RobotIntent
    /// Correlates this action with a task in the audit log.
    public var taskID: String?
    /// Resolve the intent and report which executor would win, without executing.
    ///
    /// Part of the protocol from the start rather than bolted on later, because dry run is only
    /// useful if every caller can reach it — a containment feature that half the clients cannot
    /// invoke is not a containment feature.
    public var dryRun: Bool
    public var deadlineSeconds: Double?
    /// Executors barred from bidding on this action. A narrowing used where a higher tier
    /// reports success without effect — a JavaScript web link that swallows an `AXPress` — so
    /// the action falls to one that works. Never a way to widen what is permitted.
    public var excludingExecutors: [String]

    public init(
        intent: RobotIntent, taskID: String? = nil, dryRun: Bool = false,
        deadlineSeconds: Double? = nil, excludingExecutors: [String] = []
    ) {
        self.intent = intent
        self.taskID = taskID
        self.dryRun = dryRun
        self.deadlineSeconds = deadlineSeconds
        self.excludingExecutors = excludingExecutors
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        intent = try container.decode(RobotIntent.self, forKey: .intent)
        taskID = try container.decodeIfPresent(String.self, forKey: .taskID)
        dryRun = try container.decode(Bool.self, forKey: .dryRun, default: false)
        deadlineSeconds = try container.decodeIfPresent(Double.self, forKey: .deadlineSeconds)
        excludingExecutors = try container.decode([String].self, forKey: .excludingExecutors, default: [])
    }
}

public struct ActionWaitForParams: Sendable, Hashable, Codable {
    public var condition: StateCondition
    public var timeoutSeconds: Double

    public init(condition: StateCondition, timeoutSeconds: Double = 30) {
        self.condition = condition
        self.timeoutSeconds = timeoutSeconds
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        condition = try container.decode(StateCondition.self, forKey: .condition)
        timeoutSeconds = try container.decode(Double.self, forKey: .timeoutSeconds, default: 30)
    }
}

public struct ActionResultPayload: Sendable, Codable {
    public var result: ActionResult
    /// The generation after the action, so a client can align its projection without waiting for
    /// the event batch to arrive.
    public var generation: UInt64
    /// True when this was a dry run and nothing was actually done.
    public var wasDryRun: Bool

    public init(result: ActionResult, generation: UInt64, wasDryRun: Bool = false) {
        self.result = result
        self.generation = generation
        self.wasDryRun = wasDryRun
    }

    /// Written out because synthesized decoding ignores initializer defaults. Every field with
    /// a documented default is genuinely optional on the wire, and a peer built against an older
    /// or newer version of this type must still be readable.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            result: try container.decode(ActionResult.self, forKey: .result),
            generation: try container.decode(UInt64.self, forKey: .generation, default: 0),
            wasDryRun: try container.decode(Bool.self, forKey: .wasDryRun, default: false)
        )
    }
}
