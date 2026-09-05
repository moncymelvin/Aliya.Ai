import AppKit
import CoreGraphics
import Foundation
import RobotKit
import ScreenCaptureKit

/// Pixels, when and only when structure will not do.
///
/// Screen capture is the most expensive and least trustworthy thing the robot can do, and it is
/// the reason the whole tier hierarchy exists: an accessibility label is a fact, a recognised
/// word is a guess. So this is never on a normal path. It runs when the structured tiers have
/// already declined, and it captures the *smallest* thing that can answer the question — a
/// window, not a screen.
///
/// Everything stays on this machine. Frames are never sent anywhere; the only thing that leaves
/// this type is `TextObservation`, and even that is redacted before it can reach a model.
public actor ScreenCapturer {

    private let logger: RobotLogger
    private let permissions: PermissionManager
    /// Cached so that repeated captures do not re-enumerate every window on the system, which is
    /// a surprisingly expensive call.
    private var cachedContent: (content: SCShareableContent, at: ContinuousClock.Instant)?
    private let contentLifetime: Duration

    public init(
        logger: RobotLogger = .disabled,
        permissions: PermissionManager = PermissionManager(),
        contentLifetime: Duration = .milliseconds(500)
    ) {
        self.logger = logger
        self.permissions = permissions
        self.contentLifetime = contentLifetime
    }

    /// One frame, plus the region of the screen it corresponds to.
    public struct Frame: Sendable {
        public let image: CGImage
        /// Where this image sits in global screen coordinates — points, top-left origin, which is
        /// what every other part of the robot works in.
        public let region: RobotRect
        /// Pixels per point. A Retina display gives 2, and forgetting it is how a click lands at
        /// half the intended coordinates.
        public let scale: Double
        public let timestamp: Date
    }

    // MARK: - Capture

    public func capture(_ target: CaptureTarget, windowNumber: CGWindowID? = nil) async throws -> Frame {
        try permissions.requireScreenRecording()
        Self.connectToWindowServer()

        switch target {
        case .display(let index):
            return try await captureDisplay(index: index)
        case .region(let rect):
            return try await captureRegion(rect)
        case .focusedWindow, .window:
            guard let number = windowNumber else {
                // The caller resolves a `WindowID` to a window number; this type deals in what
                // the window server understands.
                throw RobotError.invalidArgument("capturing a window needs its window number")
            }
            return try await captureWindow(number: number)
        }
    }

    private func shareableContent() async throws -> SCShareableContent {
        if let cached = cachedContent, cached.at.duration(to: .now) < contentLifetime {
            return cached.content
        }
        let content = try await RobotKit.withDeadline(
            seconds: Self.captureTimeout, describing: "the window list"
        ) {
            Transferred(value: try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: true
            ))
        }.value
        cachedContent = (content, .now)
        return content
    }

    /// How long a capture may take before the robot gives up on it.
    ///
    /// A capture normally takes a quarter of a second. It can also never return: with a dozen
    /// capture-using processes alive at once, ScreenCaptureKit was observed to accept the request
    /// and simply never call back, which left the caller suspended forever and the client's
    /// request unanswered. There is no cancelling that call — the framework owns it — but there
    /// is no excuse for a robot that hangs instead of reporting. Ten seconds is forty times the
    /// normal cost and still short enough that a person notices an answer rather than a freeze.
    static let captureTimeout: Double = 10

    /// A value moved between concurrency domains that the framework does not declare as safe to
    /// move. `SCShareableContent`, `SCContentFilter` and `CGImage` are all immutable once handed
    /// back; the compiler simply has no way to know that about a C or Objective-C type.
    private struct Transferred<T>: @unchecked Sendable {
        let value: T
    }

    /// One screenshot, bounded.
    ///
    /// The filter and configuration are boxed by the caller: they are built here, used once, and
    /// never touched again, but the compiler cannot see that across the isolation boundary.
    private static func captureImage(
        _ inputs: Transferred<(SCContentFilter, SCStreamConfiguration)>, describing what: String
    ) async throws -> CGImage {
        let image: Transferred<CGImage> = try await RobotKit.withDeadline(
            seconds: captureTimeout, describing: what
        ) {
            Transferred(value: try await SCScreenshotManager.captureImage(
                contentFilter: inputs.value.0, configuration: inputs.value.1
            ))
        }
        return image.value
    }

    private func captureDisplay(index: Int) async throws -> Frame {
        let content = try await shareableContent()
        guard index >= 0, index < content.displays.count else {
            throw RobotError.invalidArgument("no display at index \(index)")
        }
        let display = content.displays[index]
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.width = display.width
        configuration.height = display.height
        configuration.captureResolution = .best
        configuration.showsCursor = false

        let started = Date()
        let image = try await Self.captureImage(
            Transferred(value: (filter, configuration)), describing: "a display capture"
        )
        let bounds = display.frame
        return Frame(
            image: image,
            region: RobotRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height),
            scale: bounds.width > 0 ? Double(image.width) / Double(bounds.width) : 1,
            timestamp: started
        )
    }

    private func captureWindow(number: CGWindowID) async throws -> Frame {
        let content = try await shareableContent()
        guard let window = content.windows.first(where: { $0.windowID == number }) else {
            throw RobotError.windowNotFound("window number \(number) is not on screen")
        }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        // Ask for the window at its backing scale so text is recognised at the resolution it was
        // rendered at. Downscaling first is the single easiest way to make OCR worse.
        let scale = NSScreen.main?.backingScaleFactor ?? 1
        configuration.width = Int(window.frame.width * scale)
        configuration.height = Int(window.frame.height * scale)
        configuration.captureResolution = .best
        configuration.showsCursor = false
        configuration.ignoreGlobalClipDisplay = true

        let started = Date()
        let image = try await Self.captureImage(
            Transferred(value: (filter, configuration)), describing: "a window capture"
        )
        let frame = window.frame
        return Frame(
            image: image,
            region: RobotRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height),
            scale: frame.width > 0 ? Double(image.width) / Double(frame.width) : Double(scale),
            timestamp: started
        )
    }

    private func captureRegion(_ rect: RobotRect) async throws -> Frame {
        // ScreenCaptureKit has no region filter, so capture the display the region sits on and
        // crop. Cropping a captured image is cheap; capturing repeatedly is not.
        let content = try await shareableContent()
        guard let display = content.displays.first(where: { display in
            let bounds = display.frame
            return rect.minX >= bounds.minX && rect.minX < bounds.maxX
                && rect.minY >= bounds.minY && rect.minY < bounds.maxY
        }) ?? content.displays.first else {
            throw RobotError.invalidArgument("no display contains \(rect)")
        }

        let full = try await captureDisplay(index: content.displays.firstIndex(of: display) ?? 0)
        let scale = full.scale
        let cropped = CGRect(
            x: (rect.minX - full.region.minX) * scale,
            y: (rect.minY - full.region.minY) * scale,
            width: rect.size.width * scale,
            height: rect.size.height * scale
        )
        guard let image = full.image.cropping(to: cropped) else {
            throw RobotError.internalError("could not crop the captured display to \(rect)")
        }
        return Frame(image: image, region: rect, scale: scale, timestamp: full.timestamp)
    }

    /// Connect this process to the window server.
    ///
    /// `airobot` and `airobotd` are command-line tools: they have no `NSApplication`, and
    /// CoreGraphics refuses to do anything graphical until something has connected — the failure
    /// is an assertion inside CGS, not a returned error, so it takes the process down. One call
    /// to `NSApplicationLoad` sets it up without turning either of them into an app that appears
    /// in the Dock.
    private static let connected = ConnectionFlag()

    private final class ConnectionFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        func ensure() {
            lock.lock()
            let alreadyDone = done
            done = true
            lock.unlock()
            guard !alreadyDone else { return }
            // Touching `NSApplication.shared` is what establishes the connection. It must happen
            // on the main thread, and the process still does not become a Dock application
            // unless it activates.
            if Thread.isMainThread {
                _ = NSApplication.shared
            } else {
                DispatchQueue.main.sync { _ = NSApplication.shared }
            }
        }
    }

    public static func connectToWindowServer() {
        connected.ensure()
    }

    // MARK: - Window numbers

    /// The window server's number for an accessibility window, which is what capture needs.
    ///
    /// Accessibility and ScreenCaptureKit name windows differently and neither will translate for
    /// the other. `_AXWindowNumber` is the bridge — undocumented, present since forever, and the
    /// only one there is. When it is missing the caller falls back to matching by frame.
    public nonisolated func windowNumber(for element: AXElement) -> CGWindowID? {
        guard let value = AXBridge.integer(element, AXBridge.windowNumberAttribute) else { return nil }
        return CGWindowID(value)
    }

    /// Find a capturable window by its on-screen rectangle, for applications that do not publish
    /// a window number.
    public func windowNumber(matching frame: RobotRect, applicationPID: pid_t?) async -> CGWindowID? {
        guard let content = try? await shareableContent() else { return nil }
        var best: (id: CGWindowID, distance: Double)?
        for window in content.windows {
            if let applicationPID, window.owningApplication?.processID != applicationPID { continue }
            let candidate = window.frame
            let distance = abs(candidate.minX - frame.minX) + abs(candidate.minY - frame.minY)
                + abs(candidate.width - frame.size.width) + abs(candidate.height - frame.size.height)
            guard distance < 8 else { continue }
            if let current = best, current.distance <= distance { continue }
            best = (window.windowID, distance)
        }
        return best?.id
    }
}
