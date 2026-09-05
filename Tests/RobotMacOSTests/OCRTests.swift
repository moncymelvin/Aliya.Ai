import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import RobotKit
@testable import RobotMacOS

/// Turning Vision's normalised, bottom-left-origin boxes into screen points.
///
/// This conversion is where an OCR pipeline quietly goes wrong: it produces plausible
/// coordinates that are consistently off, and the robot clicks somewhere near the right thing.
/// It happens once, in one function, and it is pinned here.
@Suite("OCR coordinate conversion")
struct OCRCoordinateTests {

    private func frame(region: RobotRect, pixels: Int = 100) -> ScreenCapturer.Frame {
        // The image itself is never inspected by the conversion, only the region it maps to.
        let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return ScreenCapturer.Frame(
            image: context.makeImage()!, region: region, scale: 1, timestamp: Date()
        )
    }

    @Test("A box in the top-left of the image maps to the top-left of the region")
    func topLeft() {
        // Vision's origin is bottom-left, so the *top* of the image is high y in its coordinates.
        let region = RobotRect(x: 100, y: 200, width: 400, height: 300)
        let rect = OCREngine.screenRect(
            of: CGRect(x: 0, y: 0.9, width: 0.1, height: 0.1), in: frame(region: region)
        )
        #expect(rect.minX == 100)
        #expect(rect.minY == 200)
        #expect(rect.size.width == 40)
        #expect(rect.size.height == 30)
    }

    @Test("A box in the bottom-right maps to the bottom-right")
    func bottomRight() {
        let region = RobotRect(x: 100, y: 200, width: 400, height: 300)
        let rect = OCREngine.screenRect(
            of: CGRect(x: 0.9, y: 0, width: 0.1, height: 0.1), in: frame(region: region)
        )
        #expect(rect.minX == 460)
        #expect(rect.maxY == 500)
    }

    @Test("The vertical flip uses the box's top edge, not its bottom")
    func flipUsesTheRightEdge() {
        // Using `1 - minY` instead of `1 - maxY` shifts every result down by its own height —
        // a small, consistent error that looks like "OCR is a bit imprecise" and is not.
        let region = RobotRect(x: 0, y: 0, width: 100, height: 100)
        let rect = OCREngine.screenRect(
            of: CGRect(x: 0, y: 0.4, width: 1, height: 0.2), in: frame(region: region)
        )
        #expect(abs(rect.minY - 40) < 0.001)
        #expect(abs(rect.maxY - 60) < 0.001)
    }

    @Test("A centred box stays centred")
    func centred() {
        let region = RobotRect(x: 500, y: 500, width: 200, height: 200)
        let rect = OCREngine.screenRect(
            of: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2), in: frame(region: region)
        )
        #expect(rect.center.x == 600)
        #expect(rect.center.y == 600)
    }
}

/// Matching a phrase against what was read.
@Suite("OCR matching")
struct OCRMatchingTests {

    private func result(_ pairs: [(String, Double)]) -> TextRecognitionResult {
        TextRecognitionResult(observations: pairs.enumerated().map { index, pair in
            TextObservation(
                text: pair.0,
                frame: RobotRect(x: 0, y: Double(index) * 20, width: 100, height: 18),
                confidence: pair.1
            )
        })
    }

    @Test("An exact reading wins")
    func exact() {
        let match = result([("Cancel", 0.9), ("Send", 0.95), ("Send Later", 0.9)]).bestMatch(for: "Send")
        #expect(match?.observation.text == "Send")
    }

    @Test("A confident reading beats a doubtful reading of the same word")
    func confidenceBreaksTies() {
        // Both say the word; one of them is much less sure it did.
        let match = result([("Send", 0.35), ("Send", 0.98)]).bestMatch(for: "Send")
        #expect(match?.observation.confidence == 0.98)
    }

    @Test("Nothing close enough matches nothing")
    func noMatch() {
        // Refusing is much better than clicking something else: this tier has no second signal.
        #expect(result([("Cancel", 0.9), ("Quit", 0.9)]).bestMatch(for: "Send") == nil)
        #expect(result([]).bestMatch(for: "Send") == nil)
    }

    @Test("A doubtful reading cannot reach the acting threshold on its own")
    func lowConfidenceIsRejected() {
        let match = result([("Send", 0.2)]).bestMatch(for: "Send", minimumScore: OCRTargetingExecutor.minimumScore)
        #expect(match == nil, "a 20%-confident reading should not be enough to click")
    }
}

/// Validating a target before clicking it.
@Suite("OCR target validation")
struct OCRValidationTests {

    private let window = WindowNode(
        id: WindowID(application: ApplicationID(bundleIdentifier: "com.example.App"), discriminator: "w"),
        applicationID: ApplicationID(bundleIdentifier: "com.example.App"),
        title: "Main",
        frame: RobotRect(x: 100, y: 100, width: 800, height: 600)
    )

    private func observation(text: String = "Send", frame: RobotRect) -> TextObservation {
        TextObservation(text: text, frame: frame, confidence: 0.9)
    }

    @Test("A zero-area reading is refused")
    func zeroArea() {
        // A recogniser artefact, and one that would produce a click at an arbitrary point.
        #expect(throws: RobotError.self) {
            try OCRTargetingExecutor.validate(
                point: RobotPoint(x: 200, y: 200),
                in: window,
                observation: observation(frame: RobotRect(x: 200, y: 200, width: 0, height: 0))
            )
        }
    }

    @Test("A point outside the window it was read from is refused")
    func outsideTheWindow() {
        // A stale capture, or a coordinate conversion that flipped the wrong way. Either way the
        // click would land on something else entirely.
        #expect(throws: RobotError.self) {
            try OCRTargetingExecutor.validate(
                point: RobotPoint(x: 5000, y: 5000),
                in: window,
                observation: observation(frame: RobotRect(x: 4990, y: 4990, width: 40, height: 20))
            )
        }
    }
}

/// Reading the screen this machine actually has.
@Suite("OCR on real windows", .serialized)
struct OCRIntegrationTests {

    private var canCapture: Bool { PermissionManager().screenRecordingStatus().isGranted }

    @Test("Text is recognised from a real window, in screen coordinates")
    func realWindow() async throws {
        guard canCapture else {
            // Reported rather than silently skipped: a test that passes because it did nothing is
            // worse than one that says it could not run.
            Issue.record("Screen Recording is not granted; this test cannot run")
            return
        }

        // Finder's window has a title bar, a sidebar and a file list — plenty of real UI text.
        NSWorkspace.shared.runningApplications
            .first { $0.bundleIdentifier == "com.apple.finder" }?
            .activate()
        try await Task.sleep(for: .milliseconds(600))

        let accessibility = AccessibilityPerceptionProvider()
        let graph = StateGraph()
        for update in try await accessibility.observe(.frontmostWindow) { await graph.apply(update) }
        let state = await graph.snapshot()

        let windowID = try #require(state.focusedWindow, "expected a focused window")
        let window = try #require(state.windows[windowID])

        let provider = OCRPerceptionProvider()
        let result = try await provider.recognize(window: window, element: nil, force: true)

        #expect(!result.observations.isEmpty, "expected to read something from a Finder window")
        #expect(result.captureSeconds > 0)
        #expect(result.recognitionSeconds > 0)

        // Every reading must land inside the window it came from. This is the check that catches
        // a coordinate conversion that is subtly wrong — the results still look sensible in
        // isolation, and are consistently in the wrong place.
        let frame = try #require(window.frame)
        for observation in result.observations {
            #expect(observation.frame.minX >= frame.minX - 4, "\(observation.describedText) is left of the window")
            #expect(observation.frame.maxX <= frame.maxX + 4, "\(observation.describedText) is right of the window")
            #expect(observation.frame.minY >= frame.minY - 4, "\(observation.describedText) is above the window")
            #expect(observation.frame.maxY <= frame.maxY + 4, "\(observation.describedText) is below the window")
        }
    }

    // The check that OCR coordinates agree with accessibility's lives in
    // `Scripts/ocr-check.sh`, not here.
    //
    // It needs a window whose contents and position are known and stable for the length of the
    // comparison, and this suite runs alongside others that drive real applications: the focus
    // moves, windows scroll, and comparing an accessibility frame read at one instant against a
    // capture taken at another proves nothing. The acceptance script owns its environment and can
    // do it properly, against a fixture this repository draws.

}
