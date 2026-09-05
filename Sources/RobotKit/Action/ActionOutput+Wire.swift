import Foundation

// MARK: - ActionOutput wire form

extension ActionOutput: Codable {

    /// `{"output":"process","stdout":"…","stderr":"","exitCode":0}`.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: AnyCodingKey.self)
        switch self {
        case .none:
            try container.put("none", "output")
        case .text(let text):
            try container.put("text", "output")
            try container.put(text, "text")
        case .elements(let elements):
            try container.put("elements", "output")
            try container.put(elements, "elements")
        case .process(let stdout, let stderr, let exitCode):
            try container.put("process", "output")
            try container.put(stdout, "stdout")
            try container.put(stderr, "stderr")
            try container.put(exitCode, "exitCode")
        case .state(let summary):
            try container.put("state", "output")
            try container.put(summary, "state")
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: AnyCodingKey.self)

        guard let name = container.tag("output") else {
            let (legacyName, body) = try WireCoding.legacyBody(decoder)
            switch legacyName {
            case "none": self = .none
            case "text": self = .text(try WireCoding.legacyField(String.self, body, "_0"))
            case "elements": self = .elements(try WireCoding.legacyField([UIElementNode].self, body, "_0"))
            case "process":
                self = .process(
                    stdout: try WireCoding.legacyField(String.self, body, "stdout"),
                    stderr: try WireCoding.legacyField(String.self, body, "stderr"),
                    exitCode: try WireCoding.legacyField(Int32.self, body, "exitCode")
                )
            case "state": self = .state(try WireCoding.legacyField(ComputerStateSummary.self, body, "_0"))
            default:
                throw DecodingError.dataCorrupted(DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "unknown legacy action output \"\(legacyName)\""
                ))
            }
            return
        }

        switch name {
        case "none": self = .none
        case "text": self = .text(try container.optional(String.self, "text") ?? "")
        case "elements": self = .elements(try container.optional([UIElementNode].self, "elements") ?? [])
        case "process":
            self = .process(
                stdout: try container.optional(String.self, "stdout") ?? "",
                stderr: try container.optional(String.self, "stderr") ?? "",
                exitCode: try container.optional(Int32.self, "exitCode") ?? 0
            )
        case "state": self = .state(try container.required(ComputerStateSummary.self, "state"))
        default:
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "unknown action output \"\(name)\""
            ))
        }
    }
}
