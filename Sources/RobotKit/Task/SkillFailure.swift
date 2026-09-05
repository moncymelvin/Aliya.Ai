import Foundation

/// What has gone wrong with one step of a skill, and how often.
///
/// The point of keeping this is not bookkeeping. A skill that fails at the same step for the same
/// reason three times is telling you something specific — the button was renamed, the dialog no
/// longer appears — and that is exactly the case where a revision is worth proposing. A bare
/// success rate cannot distinguish it from a skill that fails somewhere new every time.
public struct SkillFailure: Sendable, Codable, Hashable {
    public var stepID: String?
    public var stepDescription: String
    public var kind: FailureKind?
    public var occurrences: Int
    public var lastSeen: Date
    /// The most recent message, for a person reading the report.
    public var lastDetail: String

    public init(
        stepID: String?,
        stepDescription: String,
        kind: FailureKind? = nil,
        occurrences: Int = 1,
        lastSeen: Date = Date(),
        lastDetail: String = ""
    ) {
        self.stepID = stepID
        self.stepDescription = stepDescription
        self.kind = kind
        self.occurrences = occurrences
        self.lastSeen = lastSeen
        self.lastDetail = lastDetail
    }

    public var describedText: String {
        let where_ = stepDescription.isEmpty ? (stepID ?? "somewhere") : stepDescription
        return "\(occurrences)× at \(where_)\(kind.map { " [\($0.rawValue)]" } ?? "")"
    }
}
