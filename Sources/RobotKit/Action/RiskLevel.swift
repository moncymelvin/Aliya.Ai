import Foundation

/// How much an action could cost if it turns out to be wrong.
///
/// This drives the approval gate. The categories come straight from the spec, and the ordering
/// is what lets a policy be stated as a single threshold instead of an enumeration of cases.
public enum RiskLevel: Int, Sendable, Comparable, CaseIterable, CustomStringConvertible {
    /// Reading, focusing, navigating. Reversible and invisible.
    case low = 0
    /// Typing, pressing, modifying a file. Reversible with effort.
    case medium = 1
    /// Deleting, sending, submitting. Visible to other people or hard to undo.
    case high = 2
    /// Money, credentials, permanent destruction. Never auto-approved.
    case critical = 3

    public static func < (lhs: RiskLevel, rhs: RiskLevel) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String {
        switch self {
        case .low: return "LOW"
        case .medium: return "MEDIUM"
        case .high: return "HIGH"
        case .critical: return "CRITICAL"
        }
    }

    /// The name this level travels under.
    public var wireName: String {
        switch self {
        case .low: return "low"
        case .medium: return "medium"
        case .high: return "high"
        case .critical: return "critical"
        }
    }
}

// MARK: - Wire form

extension RiskLevel: Codable {

    /// `"medium"`, not `1`.
    ///
    /// The raw value orders the cases — that is what makes `risk <= threshold` mean something —
    /// but it is an implementation detail of the ordering, not a contract. A client reading
    /// `"risk": 1` out of an approval prompt has to know the ordinal mapping to show a person
    /// what they are being asked; a client reading `"risk": "high"` does not. Numbers are still
    /// accepted on the way in, so anything written against the older shape keeps working.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let name = try? container.decode(String.self) {
            guard let value = RiskLevel.allCases.first(where: { $0.wireName == name.lowercased() }) else {
                throw DecodingError.dataCorrupted(DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "unknown risk level \"\(name)\""
                ))
            }
            self = value
            return
        }
        let raw = try container.decode(Int.self)
        guard let value = RiskLevel(rawValue: raw) else {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "unknown risk level \(raw)"
            ))
        }
        self = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireName)
    }
}
