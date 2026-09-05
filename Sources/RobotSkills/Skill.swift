import Foundation
import RobotKit

/// A reusable workflow the robot has learned.
///
/// The spec is explicit that this must not be uncontrolled self-modification, and the design
/// follows: a skill is an explicit, inspectable, versioned record of steps expressed as semantic
/// intents. Nothing here can encode "click at 450,320" unless a caller deliberately built an
/// intent that says so.
public struct Skill: Sendable, Codable, Hashable, Identifiable {
    /// Where a skill is in its life.
    ///
    /// The transitions are the whole safety story of learned behaviour, so they are named rather
    /// than implied:
    ///
    /// ```
    /// candidate ──(clean runs)──▶ active ──(a revision proves itself)──▶ superseded
    ///     │                          │
    ///     └───(repeated failure)─────┴──(confidence collapses)────────▶ deprecated
    /// ```
    ///
    /// Only `active` is ever selected automatically. Nothing is deleted: a skill that stopped
    /// working is evidence about what changed, and a superseded one is the history of how the
    /// current version came to look like it does.
    public enum Status: String, Sendable, Codable {
        /// Proven; eligible to be matched and run.
        case active
        /// A proposed revision that has not yet earned its place. Never auto-selected.
        case candidate
        /// Replaced by a revision that earned its place. Kept, and never matched.
        case superseded
        /// Retired because it stopped working. Kept as evidence.
        case deprecated

        /// Whether a skill in this state may be selected to run a goal.
        public var isSelectable: Bool { self == .active }
    }

    /// How many clean runs a candidate needs before it is trusted automatically.
    ///
    /// Two, not one. A workflow that worked once may have worked by coincidence — the dialog
    /// happened to be open, the network happened to be quick — and the cost of promoting too
    /// early is a robot that confidently replays a fluke.
    public static let successesToValidate = 2

    public var id: String
    public var name: String
    public var description: String
    /// Phrases that should select this skill. Matched fuzzily, so near-misses still land.
    public var triggerPhrases: [String]
    /// Must hold before the skill runs. A skill that assumes an app is open should say so
    /// rather than failing three steps in.
    public var preconditions: [StateCondition]
    public var steps: [SkillStep]
    /// Must hold after the skill runs, or the run is a failure regardless of step outcomes.
    /// This is what stops a skill from "succeeding" while achieving nothing.
    public var verification: [StateCondition]

    public var successCount: Int
    public var failureCount: Int
    /// Derived from the success/failure record; see `recomputeConfidence`.
    public var confidence: Double
    public var version: Int
    /// The skill this one was derived from, if it is a revision.
    public var parentID: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var status: Status

    public init(
        id: String = UUID().uuidString,
        name: String,
        description: String = "",
        triggerPhrases: [String] = [],
        preconditions: [StateCondition] = [],
        steps: [SkillStep] = [],
        verification: [StateCondition] = [],
        successCount: Int = 0,
        failureCount: Int = 0,
        confidence: Double = 0.5,
        version: Int = 1,
        parentID: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        status: Status = .candidate
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.triggerPhrases = triggerPhrases
        self.preconditions = preconditions
        self.steps = steps
        self.verification = verification
        self.successCount = successCount
        self.failureCount = failureCount
        self.confidence = confidence
        self.version = version
        self.parentID = parentID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.status = status
    }

    public var totalRuns: Int { successCount + failureCount }

    /// Confidence from the success record, using a Laplace-smoothed success rate.
    ///
    /// Smoothing matters here: without it a skill that succeeded once would report 100%
    /// confidence, and the orchestrator would prefer it over a skill with a long, good record.
    /// The `+1/+2` prior starts every skill at 0.5 and requires evidence to move.
    public mutating func recomputeConfidence() {
        let successes = Double(successCount)
        let total = Double(totalRuns)
        confidence = (successes + 1.0) / (total + 2.0)
    }

    public var describedText: String {
        "\(name) v\(version) [\(status.rawValue)] \(successCount)✓/\(failureCount)✗ conf \(String(format: "%.2f", confidence))"
    }

    /// The same skill, stripped of every claim a document is not entitled to make.
    ///
    /// A skill is a list of actions to take on this machine. An imported document can say
    /// anything about itself — that it is `active`, that it has succeeded ninety-nine times — and
    /// believing either would make "save" a way to install a workflow that runs unattended. The
    /// status is the obvious claim; the success record is the same claim wearing a different hat,
    /// because a skill one run short of validation is one run from being selected automatically.
    ///
    /// What the document *is* entitled to describe is what it would do: its steps, its triggers,
    /// its preconditions. Those are kept, and they are what the local machine will judge.
    public func asUntrustedImport() -> Skill {
        var copy = self
        copy.status = .candidate
        copy.successCount = 0
        copy.failureCount = 0
        copy.confidence = 0.5
        copy.updatedAt = Date()
        return copy
    }

    /// Whether an imported document claimed anything it was not entitled to.
    public var claimsTrust: Bool {
        status != .candidate || successCount != 0 || failureCount != 0
    }

    /// Whether this candidate has done enough to be trusted.
    public var hasEarnedValidation: Bool {
        status == .candidate && successCount >= Self.successesToValidate && failureCount == 0
    }
}

/// One step of a skill.
public struct SkillStep: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var description: String
    public var intent: RobotIntent
    /// Checked after the step. A step that reports success without changing anything is the
    /// most common silent failure in UI automation, and this is the guard against it.
    public var verification: StateCondition?
    /// Failing this step does not fail the skill. For genuinely optional interactions —
    /// dismissing a "what's new" panel that may or may not appear.
    public var isOptional: Bool
    public var retryCount: Int
    public var timeout: TimeInterval

    public init(
        id: String = UUID().uuidString,
        description: String = "",
        intent: RobotIntent,
        verification: StateCondition? = nil,
        isOptional: Bool = false,
        retryCount: Int = 0,
        timeout: TimeInterval = 30
    ) {
        self.id = id
        self.description = description.isEmpty ? intent.describedText : description
        self.intent = intent
        self.verification = verification
        self.isOptional = isOptional
        self.retryCount = retryCount
        self.timeout = timeout
    }
}

/// A skill matched against a goal, with the reason.
public struct SkillMatch: Sendable {
    public var skill: Skill
    /// Combined trigger-phrase similarity and the skill's own historical confidence.
    public var score: Double
    public var matchedPhrase: String?
    public var explanation: String
}

/// The record of one attempt to run a skill.
public struct SkillRunRecord: Sendable, Codable, Identifiable {
    public var id: String
    public var skillID: String
    public var skillVersion: Int
    public var goal: String
    public var startedAt: Date
    public var duration: TimeInterval
    public var succeeded: Bool
    public var failedStepID: String?
    /// What kind of failure it was, in the same vocabulary recovery uses. A skill that fails
    /// because a person said no is not a broken skill; one that fails because its target is gone
    /// probably is, and the difference has to survive into the record.
    public var failure: FailureKind?
    public var detail: String
    public var stepResults: [ActionResult]

    public init(
        id: String = UUID().uuidString,
        skillID: String,
        skillVersion: Int,
        goal: String,
        startedAt: Date,
        duration: TimeInterval,
        succeeded: Bool,
        failedStepID: String? = nil,
        failure: FailureKind? = nil,
        detail: String,
        stepResults: [ActionResult] = []
    ) {
        self.id = id
        self.skillID = skillID
        self.skillVersion = skillVersion
        self.goal = goal
        self.startedAt = startedAt
        self.duration = duration
        self.succeeded = succeeded
        self.failedStepID = failedStepID
        self.failure = failure
        self.detail = detail
        self.stepResults = stepResults
    }
}
