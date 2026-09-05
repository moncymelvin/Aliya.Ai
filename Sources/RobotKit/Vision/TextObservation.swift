import Foundation

/// What may be captured, and how much of it.
///
/// Scoped on purpose. Capturing the whole screen when the question is about one window costs
/// several times as much to capture and to recognise, and it drags in every other window's
/// content — including whatever happens to be on screen behind the one the robot cares about.
public enum CaptureTarget: Sendable, Hashable, Codable, CustomStringConvertible {
    /// The window that currently has focus. The usual answer.
    case focusedWindow
    /// One specific window the state graph already knows about.
    case window(WindowID)
    /// A rectangle in global screen coordinates.
    case region(RobotRect)
    /// A whole display, by index. The most expensive option and the least specific.
    case display(Int)

    public var description: String {
        switch self {
        case .focusedWindow: return "focused window"
        case .window(let id): return "window \(id)"
        case .region(let rect): return "region \(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.size.width))x\(Int(rect.size.height))"
        case .display(let index): return "display \(index)"
        }
    }

    /// `"focusedWindow"`, `{"window":"…"}`, `{"region":{…}}`, `{"display":0}`.
    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .focusedWindow:
            var container = encoder.singleValueContainer()
            try container.encode("focusedWindow")
        case .window(let id):
            var container = encoder.container(keyedBy: AnyCodingKey.self)
            try container.put(id, "window")
        case .region(let rect):
            var container = encoder.container(keyedBy: AnyCodingKey.self)
            try container.put(rect, "region")
        case .display(let index):
            var container = encoder.container(keyedBy: AnyCodingKey.self)
            try container.put(index, "display")
        }
    }

    public init(from decoder: any Decoder) throws {
        if let container = try? decoder.singleValueContainer(),
           let name = try? container.decode(String.self) {
            guard name == "focusedWindow" else {
                throw DecodingError.dataCorrupted(DecodingError.Context(
                    codingPath: decoder.codingPath, debugDescription: "unknown capture target \"\(name)\""
                ))
            }
            self = .focusedWindow
            return
        }
        let container = try decoder.container(keyedBy: AnyCodingKey.self)
        if let id = try container.optional(WindowID.self, "window") { self = .window(id); return }
        if let rect = try container.optional(RobotRect.self, "region") { self = .region(rect); return }
        if let index = try container.optional(Int.self, "display") { self = .display(index); return }
        throw DecodingError.dataCorrupted(DecodingError.Context(
            codingPath: decoder.codingPath, debugDescription: "unrecognised capture target"
        ))
    }
}

/// One piece of text read off the screen.
///
/// The frame is in **global screen coordinates**, already converted out of whatever the capture
/// and the recogniser used internally, because every consumer — the finder, the click executor,
/// a log line a person reads — works in those. Getting that conversion wrong is the classic way
/// an OCR pipeline ends up clicking somewhere plausible and wrong, so it happens once, here.
public struct TextObservation: Sendable, Hashable, Codable {
    public var text: String
    public var frame: RobotRect
    /// The recogniser's own confidence, 0...1.
    public var confidence: Double
    /// When it was read. Pixels go stale faster than anything else the robot knows.
    public var timestamp: Date
    /// Which window it was read from, when the capture was window-scoped.
    public var windowID: WindowID?
    public var applicationID: ApplicationID?

    public init(
        text: String,
        frame: RobotRect,
        confidence: Double,
        timestamp: Date = Date(),
        windowID: WindowID? = nil,
        applicationID: ApplicationID? = nil
    ) {
        self.text = text
        self.frame = frame
        self.confidence = min(1, max(0, confidence))
        self.timestamp = timestamp
        self.windowID = windowID
        self.applicationID = applicationID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            text: try container.decode(String.self, forKey: .text),
            frame: try container.decode(RobotRect.self, forKey: .frame, default: .zero),
            confidence: try container.decode(Double.self, forKey: .confidence, default: 0),
            timestamp: try container.decode(Date.self, forKey: .timestamp, default: Date()),
            windowID: try container.decodeIfPresent(WindowID.self, forKey: .windowID),
            applicationID: try container.decodeIfPresent(ApplicationID.self, forKey: .applicationID)
        )
    }

    /// Where a click aimed at this text should land.
    public var center: RobotPoint { frame.center }

    public var describedText: String {
        "\"\(text)\" at \(Int(frame.minX)),\(Int(frame.minY)) (\(Int(confidence * 100))%)"
    }
}

/// The result of one recognition pass.
public struct TextRecognitionResult: Sendable, Hashable, Codable {
    public var observations: [TextObservation]
    /// The region that was captured, in global screen coordinates.
    public var capturedRegion: RobotRect
    public var timestamp: Date
    /// Wall-clock cost, split so a benchmark can say which half is slow.
    public var captureSeconds: Double
    public var recognitionSeconds: Double

    public init(
        observations: [TextObservation] = [],
        capturedRegion: RobotRect = .zero,
        timestamp: Date = Date(),
        captureSeconds: Double = 0,
        recognitionSeconds: Double = 0
    ) {
        self.observations = observations
        self.capturedRegion = capturedRegion
        self.timestamp = timestamp
        self.captureSeconds = captureSeconds
        self.recognitionSeconds = recognitionSeconds
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            observations: try container.decode([TextObservation].self, forKey: .observations, default: []),
            capturedRegion: try container.decode(RobotRect.self, forKey: .capturedRegion, default: .zero),
            timestamp: try container.decode(Date.self, forKey: .timestamp, default: Date()),
            captureSeconds: try container.decode(Double.self, forKey: .captureSeconds, default: 0),
            recognitionSeconds: try container.decode(Double.self, forKey: .recognitionSeconds, default: 0)
        )
    }

    public var totalSeconds: Double { captureSeconds + recognitionSeconds }

    /// The best match for a phrase, scored the same way the element finder scores labels.
    ///
    /// Deliberately the same scoring: "the thing on screen that says Send" should mean the same
    /// whether the robot learned about it from accessibility or from pixels, and a second
    /// matching algorithm would be a second set of surprises.
    public func bestMatch(for query: String, minimumScore: Double = 0.6) -> (observation: TextObservation, score: Double)? {
        let normalizedQuery = StringMatching.normalize(query)
        guard !normalizedQuery.isEmpty else { return nil }

        var best: (TextObservation, Double)?
        for observation in observations {
            let candidate = StringMatching.normalize(observation.text)
            guard !candidate.isEmpty else { continue }
            var score = candidate == normalizedQuery
                ? 1.0
                : StringMatching.fuzzyScore(query: normalizedQuery, candidate: candidate)
            // A confident reading of the right word beats a doubtful reading of the same word,
            // and a badly-read one should not reach the acting threshold at all. The weighting is
            // deliberately strong: this tier has no second signal, so the recogniser's own doubt
            // is the only corroboration there is.
            score *= (0.35 + 0.65 * observation.confidence)
            guard score >= minimumScore else { continue }
            if let current = best, current.1 >= score { continue }
            best = (observation, score)
        }
        return best.map { (observation: $0.0, score: $0.1) }
    }
}
