import Foundation
import RobotKit

/// How a goal was resolved. Mirrors the orchestrator's strategy enum.
///
/// Duplicated deliberately: `TaskResult` and `TaskStrategy` live in `RobotEngine`, which depends
/// on this module. Importing it here would be a dependency cycle, and — more importantly — the
/// wire vocabulary should be fixed by the protocol rather than tracking an internal type's
/// renames. The daemon maps between them in one place.
public enum TaskStrategyWire: String, Sendable, Hashable, Codable, CaseIterable {
    case storedSkill
    case parsedIntent
    case localExploration
    case externalReasoning
    case unresolved
}

/// A skill run, reduced to what a client actually needs.
///
/// The engine's `SkillRunRecord` also carries every step's `ActionResult`; those are already in
/// `TaskResultPayload.results`, so repeating them here would double the size of a task response
/// for no benefit.
public struct SkillRunSummary: Sendable, Hashable, Codable {
    public var id: String
    public var skillID: String
    public var skillVersion: Int
    public var succeeded: Bool
    public var failedStepID: String?
    /// What kind of failure it was, in the vocabulary recovery uses.
    public var failure: FailureKind?
    public var detail: String
    public var durationSeconds: Double

    public init(
        id: String,
        skillID: String,
        skillVersion: Int,
        succeeded: Bool,
        failedStepID: String? = nil,
        failure: FailureKind? = nil,
        detail: String,
        durationSeconds: Double
    ) {
        self.id = id
        self.skillID = skillID
        self.skillVersion = skillVersion
        self.succeeded = succeeded
        self.failedStepID = failedStepID
        self.failure = failure
        self.detail = detail
        self.durationSeconds = durationSeconds
    }
}

public struct TaskResultPayload: Sendable, Codable {
    public var goal: String
    public var taskID: String
    public var success: Bool
    public var strategy: TaskStrategyWire
    public var results: [ActionResult]
    public var skillRun: SkillRunSummary?
    public var analysis: String?
    public var error: RobotError?
    public var durationSeconds: Double
    /// The human-readable account of what was tried, in order.
    public var trace: [String]
    /// One record per step: what was expected, what was observed, whether it verified, and every
    /// attempt behind it. `results` says what the robot did; this says whether it worked.
    public var steps: [StepRecord]

    public init(
        goal: String,
        taskID: String,
        success: Bool,
        strategy: TaskStrategyWire,
        results: [ActionResult] = [],
        skillRun: SkillRunSummary? = nil,
        analysis: String? = nil,
        error: RobotError? = nil,
        durationSeconds: Double,
        trace: [String] = [],
        steps: [StepRecord] = []
    ) {
        self.goal = goal
        self.taskID = taskID
        self.success = success
        self.strategy = strategy
        self.results = results
        self.skillRun = skillRun
        self.analysis = analysis
        self.error = error
        self.durationSeconds = durationSeconds
        self.trace = trace
        self.steps = steps
    }

    /// Written out because synthesized decoding ignores initializer defaults. Every field with
    /// a documented default is genuinely optional on the wire.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            goal: try container.decode(String.self, forKey: .goal),
            taskID: try container.decode(String.self, forKey: .taskID),
            success: try container.decode(Bool.self, forKey: .success),
            strategy: try container.decode(TaskStrategyWire.self, forKey: .strategy),
            results: try container.decode([ActionResult].self, forKey: .results, default: []),
            skillRun: try container.decodeIfPresent(SkillRunSummary.self, forKey: .skillRun),
            analysis: try container.decodeIfPresent(String.self, forKey: .analysis),
            error: try container.decodeIfPresent(RobotError.self, forKey: .error),
            durationSeconds: try container.decode(Double.self, forKey: .durationSeconds, default: 0),
            trace: try container.decode([String].self, forKey: .trace, default: []),
            steps: try container.decode([StepRecord].self, forKey: .steps, default: [])
        )
    }
}

extension TaskResultPayload {
    /// A readable account for a terminal or a log.
    public var describedText: String {
        var lines = [
            "\(success ? "SUCCESS" : "FAILED") [\(strategy.rawValue)] \(goal) "
                + "(\(String(format: "%.1f", durationSeconds))s)",
        ]
        lines.append(contentsOf: trace.map { "  · \($0)" })
        for result in results {
            lines.append("  " + result.describedText.replacingOccurrences(of: "\n", with: "\n  "))
        }
        // Verification is reported separately from what was done, and unverified steps are said
        // to be unverified rather than quietly counted as successes.
        let checked = steps.filter { $0.verification != .notChecked }
        if !checked.isEmpty {
            let verified = checked.filter { $0.verification == .verified }.count
            lines.append("  verified \(verified)/\(steps.count) step(s)")
        } else if !steps.isEmpty {
            lines.append("  \(steps.count) step(s), none independently verifiable")
        }
        for step in steps where step.verification == .failed || !step.succeeded {
            lines.append("  ! " + step.describedText)
        }
        if let analysis { lines.append("  analysis: \(analysis)") }
        if let error { lines.append("  error: \(error.description)") }
        return lines.joined(separator: "\n")
    }
}

public struct TaskStartParams: Sendable, Hashable, Codable {
    public var goal: String
    public var allowExternalReasoning: Bool
    public var dryRun: Bool

    public init(goal: String, allowExternalReasoning: Bool = true, dryRun: Bool = false) {
        self.goal = goal
        self.allowExternalReasoning = allowExternalReasoning
        self.dryRun = dryRun
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        goal = try container.decode(String.self, forKey: .goal)
        allowExternalReasoning = try container.decode(Bool.self, forKey: .allowExternalReasoning, default: true)
        dryRun = try container.decode(Bool.self, forKey: .dryRun, default: false)
    }
}

/// `task.start` returns as soon as the task is accepted, not when it finishes.
///
/// This is what makes a task outlive the client that asked for it: the work lives in the
/// daemon's orchestrator, and a disconnect is invisible to it. A client that wants to block
/// calls `task.await` afterwards; one that wants progress subscribes to `event.task`.
public struct TaskStartResult: Sendable, Hashable, Codable {
    public var taskID: String
    public var acceptedAt: Date

    public init(taskID: String, acceptedAt: Date = Date()) {
        self.taskID = taskID
        self.acceptedAt = acceptedAt
    }
}

public struct TaskAwaitParams: Sendable, Hashable, Codable {
    public var taskID: String
    /// Give up waiting after this long. The task itself keeps running — only the wait ends.
    public var timeoutSeconds: Double?

    public init(taskID: String, timeoutSeconds: Double? = nil) {
        self.taskID = taskID
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct TaskIdentifierParams: Sendable, Hashable, Codable {
    public var taskID: String

    public init(taskID: String) {
        self.taskID = taskID
    }
}

public enum TaskPhase: String, Sendable, Hashable, Codable, CaseIterable {
    case accepted
    case running
    case finished
    case cancelled
    /// The daemon restarted while this task was in flight. Recorded, never resumed — the world
    /// has moved on, and replaying a half-finished workflow blind is how a form gets submitted
    /// twice.
    case interrupted
}

public struct TaskSummary: Sendable, Hashable, Codable {
    public var taskID: String
    public var goal: String
    public var phase: TaskPhase
    public var startedAt: Date
    public var stepCount: Int
    /// The client that started it, if it is still connected.
    public var originSessionID: String?

    public init(
        taskID: String,
        goal: String,
        phase: TaskPhase,
        startedAt: Date,
        stepCount: Int = 0,
        originSessionID: String? = nil
    ) {
        self.taskID = taskID
        self.goal = goal
        self.phase = phase
        self.startedAt = startedAt
        self.stepCount = stepCount
        self.originSessionID = originSessionID
    }

    /// Written out because synthesized decoding ignores initializer defaults. Every field with
    /// a documented default is genuinely optional on the wire.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            taskID: try container.decode(String.self, forKey: .taskID),
            goal: try container.decode(String.self, forKey: .goal),
            phase: try container.decode(TaskPhase.self, forKey: .phase),
            startedAt: try container.decode(Date.self, forKey: .startedAt),
            stepCount: try container.decode(Int.self, forKey: .stepCount, default: 0),
            originSessionID: try container.decodeIfPresent(String.self, forKey: .originSessionID)
        )
    }
}

public struct TaskListResult: Sendable, Hashable, Codable {
    public var tasks: [TaskSummary]

    public init(tasks: [TaskSummary]) {
        self.tasks = tasks
    }
}
