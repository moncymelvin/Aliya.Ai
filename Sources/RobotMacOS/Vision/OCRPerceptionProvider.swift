import CoreGraphics
import Foundation
import RobotKit

/// Perception from pixels, as the last structured source rather than the first.
///
/// This exists for the applications accessibility cannot describe: a canvas, a game, a remote
/// desktop, an Electron app with accessibility switched off, a PDF rendered as an image. For
/// everything else it is strictly worse than the accessibility tree — slower, less certain, and
/// blind to anything that is not text — which is why nothing calls it until the structured tiers
/// have declined.
///
/// Its output joins the same state graph as everything else, carrying `PerceptionSource.ocr`, so
/// the finder can match it and every consumer can see where it came from. A caller never has to
/// ask "was this from pixels"; the provenance already says so, and the confidence already
/// reflects it.
public actor OCRPerceptionProvider: PerceptionProvider {

    public nonisolated let identifier = "ocr"
    public nonisolated let source: PerceptionSource = .ocr

    private let capturer: ScreenCapturer
    private let engine: OCREngine
    private let permissions: PermissionManager
    private let logger: RobotLogger

    /// The last recognition per window, so a targeting executor can reuse a fresh one instead of
    /// capturing again. Short-lived by design: pixels go stale faster than anything else here.
    private var recent: [WindowID: TextRecognitionResult] = [:]
    private let resultLifetime: Duration

    public init(
        capturer: ScreenCapturer = ScreenCapturer(),
        engine: OCREngine = OCREngine(),
        permissions: PermissionManager = PermissionManager(),
        logger: RobotLogger = .disabled,
        resultLifetime: Duration = .milliseconds(750)
    ) {
        self.capturer = capturer
        self.engine = engine
        self.permissions = permissions
        self.logger = logger
        self.resultLifetime = resultLifetime
    }

    public nonisolated func capabilities() -> PerceptionCapabilities {
        PerceptionCapabilities(
            observesApplications: false,
            observesWindows: false,
            observesElementTree: false,
            observesText: true,
            supportsSubscription: false,
            requiredPermissions: [.screenRecording],
            observationCost: .veryExpensive
        )
    }

    public func isAvailable() async -> Bool {
        permissions.screenRecordingStatus().isGranted
    }

    // MARK: - Recognition

    /// Read the text in a window, capturing only if the last reading is stale.
    public func recognize(
        window: WindowNode,
        element: AXElement?,
        force: Bool = false
    ) async throws -> TextRecognitionResult {
        if !force, let cached = recent[window.id],
           Date().timeIntervalSince(cached.timestamp) < resultLifetime.seconds {
            return cached
        }

        guard let frame = window.frame else {
            throw RobotError.windowNotFound("window \(window.id) has no frame to capture")
        }

        // Accessibility and the window server name windows differently and neither translates
        // for the other. `_AXWindowNumber` is the bridge; matching by frame is the fallback for
        // applications that do not publish it.
        var number: CGWindowID?
        if let element { number = capturer.windowNumber(for: element) }
        if number == nil {
            number = await capturer.windowNumber(
                matching: frame,
                applicationPID: WorkspaceReader.application(
                    matching: .bundleIdentifier(window.applicationID.rawValue)
                )?.processIdentifier
            )
        }

        let captureStarted = ContinuousClock.now
        let captured: ScreenCapturer.Frame
        if let number {
            captured = try await capturer.capture(.window(window.id), windowNumber: number)
        } else {
            // A window the capture layer cannot name is still a rectangle on a display.
            captured = try await capturer.capture(.region(frame))
        }
        let captureSeconds = captureStarted.duration(to: .now).seconds

        let recognitionStarted = ContinuousClock.now
        let observations = try engine.recognize(
            captured, windowID: window.id, applicationID: window.applicationID
        )
        let recognitionSeconds = recognitionStarted.duration(to: .now).seconds

        let result = TextRecognitionResult(
            observations: observations,
            capturedRegion: captured.region,
            timestamp: captured.timestamp,
            captureSeconds: captureSeconds,
            recognitionSeconds: recognitionSeconds
        )
        recent[window.id] = result

        logger.debug("ocr", "recognised window text", [
            "window": window.id.rawValue,
            "observations": "\(observations.count)",
            "capture": String(format: "%.0fms", captureSeconds * 1000),
            "recognition": String(format: "%.0fms", recognitionSeconds * 1000),
        ])
        return result
    }

    /// Read a rectangle of the screen directly.
    public func recognize(region: RobotRect) async throws -> TextRecognitionResult {
        let captureStarted = ContinuousClock.now
        let captured = try await capturer.capture(.region(region))
        let captureSeconds = captureStarted.duration(to: .now).seconds

        let recognitionStarted = ContinuousClock.now
        let observations = try engine.recognize(captured)
        let recognitionSeconds = recognitionStarted.duration(to: .now).seconds

        return TextRecognitionResult(
            observations: observations,
            capturedRegion: captured.region,
            timestamp: captured.timestamp,
            captureSeconds: captureSeconds,
            recognitionSeconds: recognitionSeconds
        )
    }

    public func forget(window: WindowID) {
        recent.removeValue(forKey: window)
    }

    public func forgetAll() {
        recent.removeAll()
    }

    // MARK: - PerceptionProvider

    /// Normalise recognised text into the state graph.
    ///
    /// Each reading becomes a `staticText` element carrying `PerceptionSource.ocr`, in the same
    /// window as everything else — so the ordinary finder can match it, and every consumer sees
    /// exactly how much to trust it without needing to know OCR exists.
    public func observe(_ scope: ObserveScope) async throws -> [StateUpdate] {
        try permissions.requireScreenRecording()

        // Only window-scoped observation makes sense here: recognising a whole display is
        // expensive and mixes every application's text into one window's state.
        guard case .window(let windowID) = scope else {
            throw RobotError.invalidArgument(
                "the OCR provider observes one window at a time; asked for \(scope)"
            )
        }
        guard let frame = knownWindows[windowID] else {
            throw RobotError.windowNotFound(windowID.rawValue)
        }
        let result = try await recognize(window: frame, element: nil)
        return [.elementTree(
            window: windowID,
            root: nil,
            nodes: Self.elements(from: result, window: frame)
        )]
    }

    /// Windows this provider has been told about, so `observe` can be called with a bare id.
    private var knownWindows: [WindowID: WindowNode] = [:]

    public func remember(_ window: WindowNode) {
        knownWindows[window.id] = window
    }

    public func startObserving() async throws -> AsyncStream<StateUpdate> {
        // Nothing to push. Pixels have no change notification worth the name — that is what the
        // realtime subsystem is for, and it is a different thing with a different budget.
        AsyncStream { $0.finish() }
    }

    public func stopObserving() async { forgetAll() }

    /// Turn recognised text into element nodes.
    static func elements(from result: TextRecognitionResult, window: WindowNode) -> [UIElementNode] {
        result.observations.enumerated().map { index, observation in
            UIElementNode(
                id: ElementID(rawValue: "\(window.id.rawValue)/ocr:\(index)"),
                role: .staticText,
                rawRole: "AXStaticText",
                label: observation.text,
                value: .string(observation.text),
                frame: observation.frame,
                isEnabled: true,
                isFocused: false,
                isVisible: true,
                actions: [],
                applicationID: window.applicationID,
                windowID: window.id,
                depth: 1,
                indexInParent: index,
                // The confidence is the recogniser's, scaled by how much OCR is worth in general.
                // A perfectly-read word is still a guess about what it *is*.
                provenance: Provenance(
                    source: .ocr,
                    confidence: observation.confidence * PerceptionSource.ocr.baseConfidence,
                    timestamp: observation.timestamp
                )
            )
        }
    }
}

extension Duration {
    /// Seconds as a `Double`, for comparing against `TimeInterval`.
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
