import Foundation

/// Where a piece of world knowledge came from.
///
/// Every node in the state graph carries this. It is what lets the action engine say
/// "I know about this button from the accessibility tree, so I can press it natively"
/// versus "I only know about this text because OCR read it off a screenshot, so the best
/// I can do is click coordinates" — and to report that distinction honestly in results.
public enum PerceptionSource: Hashable, Sendable {
    /// macOS Accessibility (AX) API.
    case accessibility
    /// NSWorkspace / process-level system information.
    case workspace
    /// Text recognized from pixels.
    case ocr
    /// Local visual matching (template / change detection).
    case vision
    /// Browser DOM, via an extension bridge.
    case dom
    /// An application-specific adapter, identified by its name.
    case adapter(String)
    /// Output of a child process.
    case process
    /// Constructed by the robot itself (tests, synthesized state).
    case synthetic

    public var name: String {
        switch self {
        case .accessibility: return "accessibility"
        case .workspace: return "workspace"
        case .ocr: return "ocr"
        case .vision: return "vision"
        case .dom: return "dom"
        case .adapter(let id): return "adapter:\(id)"
        case .process: return "process"
        case .synthetic: return "synthetic"
        }
    }

    /// Baseline trust in this source, before any per-observation adjustment.
    ///
    /// Structured sources outrank pixel-derived ones. This ordering is the numeric expression of
    /// the observation hierarchy: a DOM node is more trustworthy than an OCR guess, always.
    public var baseConfidence: Double {
        switch self {
        case .adapter: return 0.98
        case .dom: return 0.95
        case .accessibility: return 0.92
        case .workspace: return 0.95
        case .process: return 0.95
        case .ocr: return 0.60
        case .vision: return 0.50
        case .synthetic: return 1.0
        }
    }
}

/// Source, confidence and time for one observation.
public struct Provenance: Hashable, Sendable, Codable {
    public var source: PerceptionSource
    public var confidence: Double
    public var timestamp: Date

    public init(source: PerceptionSource, confidence: Double? = nil, timestamp: Date = Date()) {
        self.source = source
        self.confidence = min(1.0, max(0.0, confidence ?? source.baseConfidence))
        self.timestamp = timestamp
    }

    public var age: TimeInterval { Date().timeIntervalSince(timestamp) }

    /// Confidence decayed by staleness. UI state goes out of date fast; a five-second-old
    /// observation of a button is a weaker claim than a fresh one, and callers deciding whether
    /// to re-observe should be able to see that.
    public func decayedConfidence(halfLife: TimeInterval = 5.0, now: Date = Date()) -> Double {
        let elapsed = max(0, now.timeIntervalSince(timestamp))
        guard halfLife > 0 else { return confidence }
        return confidence * pow(0.5, elapsed / halfLife)
    }
}

// MARK: - PerceptionSource wire form

extension PerceptionSource: Codable {

    /// The same string `name` already uses: `"accessibility"`, `"adapter:editor"`.
    ///
    /// Provenance appears on every node in the state graph, so its encoding is the single most
    /// repeated shape in a snapshot. A plain string is both smaller and legible.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(name)
    }

    public init(from decoder: any Decoder) throws {
        if let container = try? decoder.singleValueContainer(),
           let name = try? container.decode(String.self) {
            self = PerceptionSource.named(name)
            return
        }

        let (name, container, key) = try WireCoding.legacyCase(decoder)
        if name == "adapter" {
            self = .adapter(try WireCoding.legacyPayload(String.self, from: container, key: key))
        } else {
            self = PerceptionSource.named(name)
        }
    }

    /// Parse a source name. An unrecognised one becomes an adapter rather than being lost.
    public static func named(_ name: String) -> PerceptionSource {
        if name.hasPrefix("adapter:") {
            return .adapter(String(name.dropFirst("adapter:".count)))
        }
        switch name {
        case "accessibility": return .accessibility
        case "workspace": return .workspace
        case "ocr": return .ocr
        case "vision": return .vision
        case "dom": return .dom
        case "process": return .process
        case "synthetic": return .synthetic
        default: return .adapter(name)
        }
    }
}
