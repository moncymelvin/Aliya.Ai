import Foundation

// MARK: - StateCondition wire form

extension StateCondition: Codable {

    /// `{"condition":"elementExists","query":{…}}`.
    ///
    /// Conditions are persisted inside every skill and returned by the reasoning gateway, so
    /// they are read and written by more than just Swift.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: AnyCodingKey.self)

        switch self {
        case .applicationRunning(let selector):
            try container.put("applicationRunning", "condition")
            try container.put(selector, "application")
        case .applicationNotRunning(let selector):
            try container.put("applicationNotRunning", "condition")
            try container.put(selector, "application")
        case .applicationFrontmost(let selector):
            try container.put("applicationFrontmost", "condition")
            try container.put(selector, "application")

        case .windowExists(let text):
            try container.put("windowExists", "condition")
            try container.put(text, "titleContains")
        case .windowFocused(let text):
            try container.put("windowFocused", "condition")
            try container.put(text, "titleContains")
        case .noModalPresented:
            try container.put("noModalPresented", "condition")

        case .elementExists(let query):
            try container.put("elementExists", "condition")
            try container.put(query, "query")
        case .elementNotExists(let query):
            try container.put("elementNotExists", "condition")
            try container.put(query, "query")
        case .elementEnabled(let query):
            try container.put("elementEnabled", "condition")
            try container.put(query, "query")
        case .elementFocused(let query):
            try container.put("elementFocused", "condition")
            try container.put(query, "query")
        case .elementValueEquals(let query, let value):
            try container.put("elementValueEquals", "condition")
            try container.put(query, "query")
            try container.put(value, "value")
        case .elementValueContains(let query, let value):
            try container.put("elementValueContains", "condition")
            try container.put(query, "query")
            try container.put(value, "value")

        case .all(let conditions):
            try container.put("all", "condition")
            try container.put(conditions, "conditions")
        case .any(let conditions):
            try container.put("any", "condition")
            try container.put(conditions, "conditions")
        case .not(let condition):
            try container.put("not", "condition")
            // Named `negated` rather than `condition`, which is already the discriminator.
            try container.put(condition, "negated")
        case .always:
            try container.put("always", "condition")
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: AnyCodingKey.self)

        guard let name = container.tag("condition") else {
            self = try StateCondition(legacyFrom: decoder)
            return
        }

        switch name {
        case "applicationRunning":
            self = .applicationRunning(try container.required(ApplicationSelector.self, "application"))
        case "applicationNotRunning":
            self = .applicationNotRunning(try container.required(ApplicationSelector.self, "application"))
        case "applicationFrontmost":
            self = .applicationFrontmost(try container.required(ApplicationSelector.self, "application"))
        case "windowExists":
            self = .windowExists(titleContains: try container.required(String.self, "titleContains"))
        case "windowFocused":
            self = .windowFocused(titleContains: try container.required(String.self, "titleContains"))
        case "noModalPresented":
            self = .noModalPresented
        case "elementExists":
            self = .elementExists(try container.required(ElementQuery.self, "query"))
        case "elementNotExists":
            self = .elementNotExists(try container.required(ElementQuery.self, "query"))
        case "elementEnabled":
            self = .elementEnabled(try container.required(ElementQuery.self, "query"))
        case "elementFocused":
            self = .elementFocused(try container.required(ElementQuery.self, "query"))
        case "elementValueEquals":
            self = .elementValueEquals(
                try container.required(ElementQuery.self, "query"),
                try container.required(String.self, "value")
            )
        case "elementValueContains":
            self = .elementValueContains(
                try container.required(ElementQuery.self, "query"),
                try container.required(String.self, "value")
            )
        case "all":
            self = .all(try container.required([StateCondition].self, "conditions"))
        case "any":
            self = .any(try container.required([StateCondition].self, "conditions"))
        case "not":
            self = .not(try container.required(StateCondition.self, "negated"))
        case "always":
            self = .always
        default:
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "unknown condition \"\(name)\""
            ))
        }
    }

    private init(legacyFrom decoder: any Decoder) throws {
        let (name, body) = try WireCoding.legacyBody(decoder)

        switch name {
        case "applicationRunning":
            self = .applicationRunning(try WireCoding.legacyField(ApplicationSelector.self, body, "_0"))
        case "applicationNotRunning":
            self = .applicationNotRunning(try WireCoding.legacyField(ApplicationSelector.self, body, "_0"))
        case "applicationFrontmost":
            self = .applicationFrontmost(try WireCoding.legacyField(ApplicationSelector.self, body, "_0"))
        case "windowExists":
            self = .windowExists(titleContains: try WireCoding.legacyField(String.self, body, "titleContains"))
        case "windowFocused":
            self = .windowFocused(titleContains: try WireCoding.legacyField(String.self, body, "titleContains"))
        case "noModalPresented":
            self = .noModalPresented
        case "elementExists":
            self = .elementExists(try WireCoding.legacyField(ElementQuery.self, body, "_0"))
        case "elementNotExists":
            self = .elementNotExists(try WireCoding.legacyField(ElementQuery.self, body, "_0"))
        case "elementEnabled":
            self = .elementEnabled(try WireCoding.legacyField(ElementQuery.self, body, "_0"))
        case "elementFocused":
            self = .elementFocused(try WireCoding.legacyField(ElementQuery.self, body, "_0"))
        case "elementValueEquals":
            self = .elementValueEquals(
                try WireCoding.legacyField(ElementQuery.self, body, "_0"),
                try WireCoding.legacyField(String.self, body, "_1")
            )
        case "elementValueContains":
            self = .elementValueContains(
                try WireCoding.legacyField(ElementQuery.self, body, "_0"),
                try WireCoding.legacyField(String.self, body, "_1")
            )
        case "all":
            self = .all(try WireCoding.legacyField([StateCondition].self, body, "_0"))
        case "any":
            self = .any(try WireCoding.legacyField([StateCondition].self, body, "_0"))
        case "not":
            self = .not(try WireCoding.legacyField(StateCondition.self, body, "_0"))
        case "always":
            self = .always
        default:
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "unknown legacy condition \"\(name)\""
            ))
        }
    }
}
