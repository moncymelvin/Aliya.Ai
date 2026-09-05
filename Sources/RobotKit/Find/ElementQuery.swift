import Foundation

/// A description of the element a caller wants, in the caller's terms.
///
/// Note what is absent: coordinates. The whole contract of the finder is that callers — including
/// skills persisted months ago and plans returned by an LLM — describe elements semantically, and
/// the robot works out which pixels that means today.
public struct ElementQuery: Hashable, Sendable, Codable {
    /// Free text the user or skill supplied: "Continue", "continue button", "email field".
    public var text: String?
    /// Hard role requirement. A candidate with a different role is rejected outright.
    public var role: ElementRole?
    /// Soft role preferences, usually inferred from the query text ("... button" -> [.button]).
    public var roleHints: [ElementRole]
    /// Developer-assigned `AXIdentifier`. When set, this alone decides the match.
    public var stableID: String?
    /// The exact element, by the identity perception minted for it. When set, this alone decides
    /// the match — no scoring, no ambiguity. This is how "I already found it, now act on that
    /// one" works: a caller that has a `UIElementNode` presses *it*, not whatever a fresh text
    /// search happens to resolve to. The engine re-validates it against live state, so a handle
    /// that has gone stale is refused rather than mis-clicked.
    public var elementID: ElementID?
    public var valueContains: String?
    public var applicationID: ApplicationID?
    public var windowID: WindowID?
    /// Restrict the search to descendants of this element.
    public var withinElement: ElementID?
    /// Prefer candidates spatially near an element labelled with this text. This is how
    /// "the checkbox next to 'Remember me'" resolves without any vision.
    public var nearText: String?
    public var requireEnabled: Bool
    public var requireVisible: Bool
    /// Require that the element advertises a press-like action. Set automatically when the
    /// intent is a press, so unpressable static text can never win.
    public var requireActionable: Bool
    /// Pick the nth match (0-based) instead of the best one.
    public var index: Int?
    /// Matches scoring below this are discarded. Tuned so that a wrong click is much less likely
    /// than a reported "not found", which is the safer failure for an agent with real permissions.
    public var minimumScore: Double
    public var limit: Int

    public init(
        text: String? = nil,
        role: ElementRole? = nil,
        roleHints: [ElementRole] = [],
        stableID: String? = nil,
        elementID: ElementID? = nil,
        valueContains: String? = nil,
        applicationID: ApplicationID? = nil,
        windowID: WindowID? = nil,
        withinElement: ElementID? = nil,
        nearText: String? = nil,
        requireEnabled: Bool = true,
        requireVisible: Bool = true,
        requireActionable: Bool = false,
        index: Int? = nil,
        minimumScore: Double = 0.55,
        limit: Int = 10
    ) {
        self.text = text
        self.role = role
        self.roleHints = roleHints
        self.stableID = stableID
        self.elementID = elementID
        self.valueContains = valueContains
        self.applicationID = applicationID
        self.windowID = windowID
        self.withinElement = withinElement
        self.nearText = nearText
        self.requireEnabled = requireEnabled
        self.requireVisible = requireVisible
        self.requireActionable = requireActionable
        self.index = index
        self.minimumScore = minimumScore
        self.limit = limit
    }

    /// Written out because synthesized decoding ignores initializer defaults.
    ///
    /// `{"text":"Continue"}` is the query a client in another language will write, and it is the
    /// query it should get. Demanding `roleHints`, `requireEnabled`, `minimumScore` and the rest
    /// is the Swift compiler's shape leaking into the protocol.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            text: try container.decodeIfPresent(String.self, forKey: .text),
            role: try container.decodeIfPresent(ElementRole.self, forKey: .role),
            roleHints: try container.decode([ElementRole].self, forKey: .roleHints, default: []),
            stableID: try container.decodeIfPresent(String.self, forKey: .stableID),
            elementID: try container.decodeIfPresent(ElementID.self, forKey: .elementID),
            valueContains: try container.decodeIfPresent(String.self, forKey: .valueContains),
            applicationID: try container.decodeIfPresent(ApplicationID.self, forKey: .applicationID),
            windowID: try container.decodeIfPresent(WindowID.self, forKey: .windowID),
            withinElement: try container.decodeIfPresent(ElementID.self, forKey: .withinElement),
            nearText: try container.decodeIfPresent(String.self, forKey: .nearText),
            requireEnabled: try container.decode(Bool.self, forKey: .requireEnabled, default: true),
            requireVisible: try container.decode(Bool.self, forKey: .requireVisible, default: true),
            requireActionable: try container.decode(Bool.self, forKey: .requireActionable, default: false),
            index: try container.decodeIfPresent(Int.self, forKey: .index),
            minimumScore: try container.decode(Double.self, forKey: .minimumScore, default: 0.55),
            limit: try container.decode(Int.self, forKey: .limit, default: 10)
        )
    }

    /// Build a query from a natural-language phrase, with no model involved.
    ///
    /// Handles the two patterns that cover almost all real usage:
    ///   - a trailing role word: "continue button", "email text field"
    ///   - a leading article: "the Continue button"
    ///
    /// Deliberately conservative. When the trailing word is the *only* word ("button"), it is
    /// kept as search text too, because `find("button")` most likely means "find me a button"
    /// but might mean an element actually labelled "Button".
    public static func parse(_ phrase: String) -> ElementQuery {
        var working = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        var hints: [ElementRole] = []

        for article in ["the ", "a ", "an "] where working.lowercased().hasPrefix(article) {
            working = String(working.dropFirst(article.count))
            break
        }

        var words = working.split(separator: " ").map(String.init)

        // Try the two trailing words first ("text field", "menu item"), then one.
        if words.count >= 3 {
            let pair = words.suffix(2).joined(separator: " ")
            let matched = ElementRole.roles(matchingSynonym: pair)
            if !matched.isEmpty {
                hints = matched
                words.removeLast(2)
            }
        }
        if hints.isEmpty, words.count >= 2 {
            let matched = ElementRole.roles(matchingSynonym: words[words.count - 1])
            if !matched.isEmpty {
                hints = matched
                words.removeLast()
            }
        }

        let remaining = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let searchText = remaining.isEmpty ? working : remaining

        return ElementQuery(
            text: searchText.isEmpty ? nil : searchText,
            roleHints: hints,
            requireActionable: hints.contains(where: \.isActivatable)
        )
    }

    public var describedText: String {
        var parts: [String] = []
        if let text { parts.append("\"\(text)\"") }
        if let stableID { parts.append("#\(stableID)") }
        if let role { parts.append("role=\(role)") }
        if !roleHints.isEmpty { parts.append("hints=[\(roleHints.map { "\($0)" }.joined(separator: ","))]") }
        if let nearText { parts.append("near=\"\(nearText)\"") }
        if let index { parts.append("[\(index)]") }
        return parts.isEmpty ? "<any element>" : parts.joined(separator: " ")
    }
}

/// Which rule produced a match. Reported in results so a failed automation can be diagnosed
/// without re-running it: "it matched by fuzzy label at 0.61" is actionable, "it clicked the
/// wrong thing" is not.
public enum MatchStrategy: String, Sendable, Codable, CaseIterable {
    case stableIdentifier
    case exactLabel
    case caseInsensitiveLabel
    case normalizedLabel
    case roleAndLabel
    case fuzzyLabel
    case valueMatch
    case descriptionMatch
    case placeholderMatch
    case helpMatch
    case contextualHierarchy
    case spatialProximity
    case roleOnly

    /// Confidence ceiling for this strategy, expressing the spec's resolution order as numbers.
    public var baseScore: Double {
        switch self {
        case .stableIdentifier: return 1.00
        case .exactLabel: return 0.99
        case .caseInsensitiveLabel: return 0.96
        case .normalizedLabel: return 0.93
        case .roleAndLabel: return 0.90
        case .fuzzyLabel: return 0.85
        case .descriptionMatch: return 0.82
        case .valueMatch: return 0.78
        case .placeholderMatch: return 0.75
        case .helpMatch: return 0.70
        case .contextualHierarchy: return 0.66
        case .spatialProximity: return 0.62
        case .roleOnly: return 0.50
        }
    }
}

/// One candidate, its score, and why.
public struct ElementMatch: Sendable, Codable {
    public var element: UIElementNode
    public var score: Double
    public var strategy: MatchStrategy
    /// Human-readable trace of the scoring decision, for the debug surface.
    public var explanation: String

    public init(element: UIElementNode, score: Double, strategy: MatchStrategy, explanation: String) {
        self.element = element
        self.score = score
        self.strategy = strategy
        self.explanation = explanation
    }
}
