import Foundation
import RobotKit

/// Skills cross the wire as opaque documents.
///
/// A `Skill` is defined by `RobotSkills`, which sits above this module. Rather than import it —
/// or copy its schema and let the two drift — the protocol carries the document as JSON and lets
/// the endpoint that owns the schema decode it. The typed fields below are the ones the protocol
/// itself needs in order to list, sort and route, and they are the only ones it promises.
///
/// The same reasoning will apply to any future document type: the wire should know as little
/// about a payload's interior as it can get away with.
public struct SkillSummary: Sendable, Hashable, Codable {
    public var id: String
    public var name: String
    public var description: String
    public var status: String
    public var version: Int
    public var successCount: Int
    public var failureCount: Int
    public var confidence: Double
    public var triggerPhrases: [String]
    public var updatedAt: Date

    public init(
        id: String,
        name: String,
        description: String,
        status: String,
        version: Int,
        successCount: Int,
        failureCount: Int,
        confidence: Double,
        triggerPhrases: [String],
        updatedAt: Date
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.status = status
        self.version = version
        self.successCount = successCount
        self.failureCount = failureCount
        self.confidence = confidence
        self.triggerPhrases = triggerPhrases
        self.updatedAt = updatedAt
    }
}

public struct SkillsListParams: Sendable, Hashable, Codable {
    /// `active`, `candidate`, `deprecated`, or nil for all.
    public var status: String?

    public init(status: String? = nil) {
        self.status = status
    }
}

public struct SkillsListResult: Sendable, Hashable, Codable {
    public var skills: [SkillSummary]

    public init(skills: [SkillSummary]) {
        self.skills = skills
    }
}

public struct SkillIdentifierParams: Sendable, Hashable, Codable {
    public var id: String

    public init(id: String) {
        self.id = id
    }
}

public struct SkillDocumentResult: Sendable, Hashable, Codable {
    public var summary: SkillSummary
    /// The full skill, exactly as `RobotSkills` encodes it.
    public var document: JSONValue

    public init(summary: SkillSummary, document: JSONValue) {
        self.summary = summary
        self.document = document
    }
}

public struct SkillsSaveParams: Sendable, Hashable, Codable {
    public var document: JSONValue
    /// Import a skill as `active` rather than `candidate`.
    ///
    /// Off by default. A skill is a list of actions to take on this machine, and trusting a
    /// document's own claim that it is proven would make "save" a way to install an
    /// auto-runnable workflow.
    public var trusted: Bool

    public init(document: JSONValue, trusted: Bool = false) {
        self.document = document
        self.trusted = trusted
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        document = try container.decode(JSONValue.self, forKey: .document)
        // Defaults to false when omitted, which is the safe direction: an imported skill is a
        // list of actions to take on this machine, and a missing field must not grant trust.
        trusted = try container.decode(Bool.self, forKey: .trusted, default: false)
    }
}

public struct SkillsSaveResult: Sendable, Hashable, Codable {
    public var summary: SkillSummary
    /// True when the daemon downgraded the incoming status because `trusted` was not set.
    public var downgradedToCandidate: Bool

    public init(summary: SkillSummary, downgradedToCandidate: Bool) {
        self.summary = summary
        self.downgradedToCandidate = downgradedToCandidate
    }
}

/// Ask for one skill to be run, now, by identifier.
public struct SkillRunParams: Sendable, Hashable, Codable {
    public var skillID: String
    /// The goal to record the run against. Defaults to the skill's own name.
    public var goal: String?

    public init(skillID: String, goal: String? = nil) {
        self.skillID = skillID
        self.goal = goal
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        skillID = try container.decode(String.self, forKey: .skillID)
        goal = try container.decodeIfPresent(String.self, forKey: .goal)
    }
}

public struct SkillRunsParams: Sendable, Hashable, Codable {
    public var skillID: String
    public var limit: Int

    public init(skillID: String, limit: Int = 20) {
        self.skillID = skillID
        self.limit = limit
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        skillID = try container.decode(String.self, forKey: .skillID)
        limit = try container.decode(Int.self, forKey: .limit, default: 20)
    }
}

public struct SkillRunsResult: Sendable, Hashable, Codable {
    public var runs: [SkillRunSummary]
    /// The same failures, grouped by the step that failed and ordered by how often.
    ///
    /// Included alongside the runs rather than behind another method because they answer the
    /// question people actually ask of a skill that has started failing — *where* does it fail —
    /// and a client should not have to make a second call to find out.
    public var failures: [SkillFailure]

    public init(runs: [SkillRunSummary], failures: [SkillFailure] = []) {
        self.runs = runs
        self.failures = failures
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            runs: try container.decode([SkillRunSummary].self, forKey: .runs, default: []),
            failures: try container.decode([SkillFailure].self, forKey: .failures, default: [])
        )
    }
}
