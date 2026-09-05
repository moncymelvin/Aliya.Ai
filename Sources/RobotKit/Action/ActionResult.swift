import Foundation

/// The mechanism used to carry out an intent, ordered from most to least trustworthy.
///
/// This ordering *is* the spec's execution priority, and the action engine sorts bids by it.
/// Making it a `Comparable` enum rather than a convention means a new executor cannot
/// accidentally jump the queue: it has to declare which tier it belongs to.
public enum ExecutionTier: Int, Sendable, Codable, Comparable, CaseIterable, CustomStringConvertible {
    /// Native macOS API. Deterministic, no UI involved. `NSWorkspace.openApplication`, etc.
    case nativeAPI = 1
    /// An application-specific adapter that knows a real API or protocol for this app.
    case applicationAdapter = 2
    /// Command line / process control.
    case commandLine = 3
    /// Browser DOM through an extension bridge.
    case browserDOM = 4
    /// An accessibility action the element itself advertises (`AXPress`).
    case accessibilityAction = 5
    /// Coordinates derived from recognized text.
    case ocrTargeting = 6
    /// Coordinates derived from local visual matching.
    case visualTargeting = 7
    /// Synthesized mouse and keyboard events at raw coordinates. The floor.
    case rawInput = 8

    public static func < (lhs: ExecutionTier, rhs: ExecutionTier) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String {
        switch self {
        case .nativeAPI: return "native-api"
        case .applicationAdapter: return "app-adapter"
        case .commandLine: return "cli"
        case .browserDOM: return "browser-dom"
        case .accessibilityAction: return "ax-action"
        case .ocrTargeting: return "ocr"
        case .visualTargeting: return "vision"
        case .rawInput: return "raw-input"
        }
    }

    /// True for tiers that infer a target from pixels rather than from structure. Results
    /// produced this way are reported with lower confidence, and a policy can refuse them.
    public var isPixelDerived: Bool {
        self == .ocrTargeting || self == .visualTargeting || self == .rawInput
    }
}

/// Which executor did the work, at which tier, and how.
public struct ExecutionMethod: Sendable, Codable, Hashable {
    public var executorID: String
    public var tier: ExecutionTier
    /// Specifics: the AX action name, the command line, the adapter call.
    public var detail: String

    public init(executorID: String, tier: ExecutionTier, detail: String) {
        self.executorID = executorID
        self.tier = tier
        self.detail = detail
    }

    public var describedText: String { "\(executorID) [\(tier)] \(detail)" }
}

/// A single try by a single executor — including the ones that failed.
///
/// Keeping the failures is the whole answer to the spec's "why did fallback occur". Without
/// this, a result that says "clicked at 450,320" gives no way to know that the accessibility
/// path was attempted first and why it did not work.
public struct ExecutionAttempt: Sendable, Codable, Hashable {
    public var executorID: String
    public var tier: ExecutionTier
    public var succeeded: Bool
    public var error: RobotError?
    public var detail: String
    public var duration: TimeInterval

    public init(
        executorID: String,
        tier: ExecutionTier,
        succeeded: Bool,
        error: RobotError? = nil,
        detail: String = "",
        duration: TimeInterval = 0
    ) {
        self.executorID = executorID
        self.tier = tier
        self.succeeded = succeeded
        self.error = error
        self.detail = detail
        self.duration = duration
    }

    /// Written out because synthesized decoding ignores initializer defaults. Every field with
    /// a documented default is genuinely optional on the wire, and a peer built against an older
    /// or newer version of this type must still be readable.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            executorID: try container.decode(String.self, forKey: .executorID),
            tier: try container.decode(ExecutionTier.self, forKey: .tier),
            succeeded: try container.decode(Bool.self, forKey: .succeeded),
            error: try container.decodeIfPresent(RobotError.self, forKey: .error),
            detail: try container.decode(String.self, forKey: .detail, default: ""),
            duration: try container.decode(TimeInterval.self, forKey: .duration, default: 0)
        )
    }
}

/// Structured payload an action can return beyond success/failure.
public enum ActionOutput: Sendable, Hashable {
    case none
    case text(String)
    case elements([UIElementNode])
    case process(stdout: String, stderr: String, exitCode: Int32)
    case state(ComputerStateSummary)

    public var textValue: String? {
        switch self {
        case .text(let t): return t
        case .process(let out, _, _): return out
        default: return nil
        }
    }
}

/// A size-bounded rendering of the world, safe to log or send to a model.
public struct ComputerStateSummary: Sendable, Codable, Hashable {
    public var frontmostApplication: String?
    public var focusedWindowTitle: String?
    public var applicationCount: Int
    public var windowCount: Int
    public var elementCount: Int
    public var text: String

    public init(from state: ComputerState, maxElementsPerWindow: Int = 25) {
        self.frontmostApplication = state.frontmostApplicationNode?.name
        self.focusedWindowTitle = state.focusedWindowNode?.title
        self.applicationCount = state.applications.count
        self.windowCount = state.windows.count
        self.elementCount = state.elements.count
        self.text = state.summary(maxElementsPerWindow: maxElementsPerWindow)
    }
}

/// What an executor hands back when it succeeds.
public struct ActionOutcome: Sendable {
    public var detail: String
    public var output: ActionOutput
    public var confidence: Double
    /// Changes the executor itself observed. Merged with changes the engine diffs from the
    /// state graph, so an adapter that knows something happened can say so directly.
    public var observedChanges: [StateChange]

    public init(
        detail: String,
        output: ActionOutput = .none,
        confidence: Double = 1.0,
        observedChanges: [StateChange] = []
    ) {
        self.detail = detail
        self.output = output
        self.confidence = confidence
        self.observedChanges = observedChanges
    }
}

/// The complete record of one intent's execution.
public struct ActionResult: Sendable, Codable {
    public var intentDescription: String
    public var success: Bool
    public var error: RobotError?
    public var executionMethod: ExecutionMethod?
    public var resultingStateChanges: [StateChange]
    public var output: ActionOutput
    public var timestamp: Date
    public var duration: TimeInterval
    public var confidence: Double
    public var attempts: [ExecutionAttempt]
    public var riskLevel: RiskLevel

    public init(
        intentDescription: String,
        success: Bool,
        error: RobotError? = nil,
        executionMethod: ExecutionMethod? = nil,
        resultingStateChanges: [StateChange] = [],
        output: ActionOutput = .none,
        timestamp: Date = Date(),
        duration: TimeInterval = 0,
        confidence: Double = 0,
        attempts: [ExecutionAttempt] = [],
        riskLevel: RiskLevel = .low
    ) {
        self.intentDescription = intentDescription
        self.success = success
        self.error = error
        self.executionMethod = executionMethod
        self.resultingStateChanges = resultingStateChanges
        self.output = output
        self.timestamp = timestamp
        self.duration = duration
        self.confidence = confidence
        self.attempts = attempts
        self.riskLevel = riskLevel
    }

    /// Written out because synthesized decoding ignores initializer defaults. Every field with
    /// a documented default is genuinely optional on the wire, and a peer built against an older
    /// or newer version of this type must still be readable.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            intentDescription: try container.decode(String.self, forKey: .intentDescription),
            success: try container.decode(Bool.self, forKey: .success),
            error: try container.decodeIfPresent(RobotError.self, forKey: .error),
            executionMethod: try container.decodeIfPresent(ExecutionMethod.self, forKey: .executionMethod),
            resultingStateChanges: try container.decode([StateChange].self, forKey: .resultingStateChanges, default: []),
            output: try container.decode(ActionOutput.self, forKey: .output, default: .none),
            timestamp: try container.decode(Date.self, forKey: .timestamp, default: Date()),
            duration: try container.decode(TimeInterval.self, forKey: .duration, default: 0),
            confidence: try container.decode(Double.self, forKey: .confidence, default: 0),
            attempts: try container.decode([ExecutionAttempt].self, forKey: .attempts, default: []),
            riskLevel: try container.decode(RiskLevel.self, forKey: .riskLevel, default: .low)
        )
    }

    public static func failure(
        intent: RobotIntent,
        error: RobotError,
        attempts: [ExecutionAttempt] = [],
        duration: TimeInterval = 0
    ) -> ActionResult {
        ActionResult(
            intentDescription: intent.describedText,
            success: false,
            error: error,
            duration: duration,
            confidence: 0,
            attempts: attempts,
            riskLevel: intent.riskLevel
        )
    }

    /// A one-line summary for the terminal and the log.
    public var describedText: String {
        var line = success ? "OK" : "FAIL"
        line += "  \(intentDescription)"
        if let method = executionMethod { line += "  via \(method.describedText)" }
        if let error { line += "  error: \(error.description)" }
        line += "  (\(String(format: "%.0f", duration * 1000))ms, conf \(String(format: "%.2f", confidence)))"
        if attempts.count > 1 {
            let failed = attempts.filter { !$0.succeeded }
            if !failed.isEmpty {
                line += "\n  fell back past: " + failed.map { "\($0.executorID)(\($0.error?.description ?? "no bid"))" }
                    .joined(separator: ", ")
            }
        }
        return line
    }
}
