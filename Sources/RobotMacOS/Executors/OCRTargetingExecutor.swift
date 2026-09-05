import ApplicationServices
import Foundation
import RobotKit

/// Tier 6 executor: act on something the robot can only *see*.
///
/// This is the first tier that infers a target from pixels rather than reading it from structure,
/// and it exists for applications accessibility cannot describe — a canvas, a game, a remote
/// desktop, an Electron app with accessibility switched off. It runs only after the structured
/// tiers have declined, which is what the tier ordering in `ActionEngine` guarantees.
///
/// The flow is deliberate:
///
/// ```
/// accessibility declined  →  capture this window  →  recognise text locally
///                         →  match semantically   →  validate the target
///                         →  click                →  the engine verifies
/// ```
///
/// **Validation is the part that matters.** A recognised word plus a click is how an OCR agent
/// clicks the wrong thing confidently. Before clicking, this checks that the point lies inside
/// the window it came from, that the match is strong enough, and — where accessibility works at
/// all — that macOS reports *something* at that point. Nothing about this involves a network.
public struct OCRTargetingExecutor: ActionExecutor {
    public let identifier = "ocr-targeting"
    public let tier: ExecutionTier = .ocrTargeting

    /// How good a text match has to be before the robot will click it.
    ///
    /// Higher than the accessibility finder's threshold, because there is no second signal here:
    /// an accessibility match is corroborated by role, actions and hierarchy, and a recognised
    /// word is corroborated by nothing at all.
    public static let minimumScore = 0.72

    private let provider: OCRPerceptionProvider
    private let input: InputSynthesizer
    private let permissions: PermissionManager
    private let logger: RobotLogger

    public init(
        provider: OCRPerceptionProvider,
        input: InputSynthesizer,
        permissions: PermissionManager = PermissionManager(),
        logger: RobotLogger = .disabled
    ) {
        self.provider = provider
        self.input = input
        self.permissions = permissions
        self.logger = logger
    }

    // MARK: - Bidding

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        guard let query = Self.query(of: intent) else { return nil }
        guard permissions.screenRecordingStatus().isGranted else { return nil }
        guard let text = query.text, !text.isEmpty else { return nil }

        // A bid, not a resolution: capturing and recognising costs a quarter of a second, and
        // bidding happens for every executor on every action. The target is resolved in
        // `execute`, once this tier has actually been chosen — and the engine's revalidation
        // re-resolves it after approval anyway.
        return ExecutorBid(
            confidence: 0.45,
            detail: "read the screen and click \"\(text)\"",
            resolvedTarget: "text \"\(text)\" on screen",
            riskAdjustment: .medium
        )
    }

    private static func query(of intent: RobotIntent) -> ElementQuery? {
        switch intent {
        case .press(let query), .select(let query), .focusElement(let query):
            return query
        case .setText(let query, _):
            return query
        default:
            return nil
        }
    }

    // MARK: - Execution

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        guard let query = Self.query(of: intent), let phrase = query.text else {
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
        try permissions.requireScreenRecording()
        try await context.control.checkpoint()

        let state = await context.environment.snapshot()
        guard let window = Self.targetWindow(for: query, in: state) else {
            throw RobotError.windowNotFound("no visible window to read for \"\(phrase)\"")
        }

        let recognition = try await provider.recognize(window: window, element: nil, force: true)
        guard !recognition.observations.isEmpty else {
            throw RobotError.elementNotFound(
                query: "\(phrase) (read from the screen)", searched: 0
            )
        }

        guard let match = recognition.bestMatch(for: phrase, minimumScore: Self.minimumScore) else {
            throw RobotError.elementNotFound(
                query: "\(phrase) (read from the screen)",
                searched: recognition.observations.count
            )
        }

        let point = match.observation.center
        try Self.validate(point: point, in: window, observation: match.observation)

        logger.notice("ocr", "acting on recognised text", [
            "text": match.observation.text,
            "score": String(format: "%.2f", match.score),
            "at": "\(Int(point.x)),\(Int(point.y))",
            "window": window.title ?? window.id.rawValue,
        ])

        switch intent {
        case .press, .select:
            try await input.click(at: point)
        case .focusElement:
            try await input.click(at: point)
        case .setText(_, let text):
            // Click into the field, select everything already there, then type. Clearing by
            // selection rather than by backspaces: the robot does not know how much is there.
            try await input.click(at: point)
            try await input.press(KeyStroke(key: "a", modifiers: [.command]))
            try await input.type(text)
        default:
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }

        return ActionOutcome(
            detail: "clicked \"\(match.observation.text)\" read from the screen at "
                + "\(Int(point.x)),\(Int(point.y)) (match \(String(format: "%.2f", match.score)))",
            output: .text(match.observation.text),
            // Never full confidence. This tier inferred a target from pixels; saying so in the
            // result is what lets a caller — or a verification step — treat it accordingly.
            confidence: min(0.8, match.score * match.observation.confidence)
        )
    }

    // MARK: - Choosing where to look

    /// The window this query is about.
    ///
    /// Scoped rather than "the whole screen": recognising a display costs several times as much
    /// and drags in every other window's text, including whatever happens to be behind the one
    /// the robot cares about.
    static func targetWindow(for query: ElementQuery, in state: ComputerState) -> WindowNode? {
        if let windowID = query.windowID, let window = state.windows[windowID] { return window }
        if let applicationID = query.applicationID {
            return state.windows.values
                .filter { $0.applicationID == applicationID && $0.isVisible && !$0.isMinimized }
                .sorted { ($0.isFocused ? 0 : 1, $0.indexInApplication) < ($1.isFocused ? 0 : 1, $1.indexInApplication) }
                .first
        }
        if let focused = state.focusedWindow, let window = state.windows[focused] { return window }
        return state.windows.values.first { $0.isFocused && $0.isVisible }
    }

    /// Refuse a target that does not survive scrutiny.
    ///
    /// Three checks, each of which has caught a real mistake: a point outside the window it was
    /// read from (a stale capture, or a coordinate conversion off by a flip), a zero-sized box
    /// (a recogniser artefact), and a point macOS reports nothing at (the window moved between
    /// capture and click).
    static func validate(
        point: RobotPoint,
        in window: WindowNode,
        observation: TextObservation
    ) throws {
        guard observation.frame.size.width > 1, observation.frame.size.height > 1 else {
            throw RobotError.elementNotActionable(
                element: "text \"\(observation.text)\"",
                requested: "click (the recognised box has no area)"
            )
        }
        if let frame = window.frame {
            // A little slack: window frames and captured regions can disagree by a point at the
            // edges, and a label flush against the border is still inside the window.
            let padded = RobotRect(
                x: frame.minX - 2, y: frame.minY - 2,
                width: frame.size.width + 4, height: frame.size.height + 4
            )
            guard padded.contains(point) else {
                throw RobotError.elementNotActionable(
                    element: "text \"\(observation.text)\" at \(Int(point.x)),\(Int(point.y))",
                    requested: "click (the point is outside window \"\(window.title ?? "untitled")\")"
                )
            }
        }

        // The strongest available cross-check, and free: ask macOS what is at that point. An
        // application with no useful accessibility still answers *something* for a hit test, and
        // a point that hits nothing at all usually means the window moved since the capture.
        let systemWide = AXBridge.systemWide()
        AXBridge.setMessagingTimeout(systemWide, seconds: 0.5)
        if AXBridge.elementAtPosition(systemWide, x: Float(point.x), y: Float(point.y)) == nil {
            throw RobotError.elementNotActionable(
                element: "text \"\(observation.text)\" at \(Int(point.x)),\(Int(point.y))",
                requested: "click (nothing is at that point; the window may have moved since it was read)"
            )
        }
    }
}
