import AppKit
import CoreMedia
import CoreVideo
import Foundation
import RobotKit
import RobotMacOS
import ScreenCaptureKit

/// Where frames come from.
///
/// An abstraction with exactly two implementations today — the real screen, and a scripted one
/// for tests — and that is the point: everything above it can be tested deterministically, at
/// speed, without a display, and a controller cannot tell the difference.
public protocol FrameSource: AnyObject, Sendable {
    /// Begin delivering frames. The handler runs on the source's own queue and must be fast.
    func start(handler: @escaping @Sendable (CVPixelBuffer, FrameInfo) -> Void) async throws
    func stop() async
    /// The region being captured, in screen points.
    var region: RobotRect { get async }
}

/// What to capture, and how often.
public struct RealtimeCaptureConfiguration: Sendable, Hashable, Codable {
    public var target: CaptureTarget
    /// Frames per second to ask the capture engine for.
    ///
    /// Higher is not automatically better. Sixty frames a second of a mostly-still UI is sixty
    /// times the work for the same answer, and the useful rate is set by how fast the thing being
    /// watched actually moves.
    public var framesPerSecond: Int
    /// Longest edge of the analysis buffer. See `FrameDownscaler`.
    public var analysisLongestEdge: Int
    /// Only look at this part of the captured region, in screen points. The cheapest possible
    /// optimisation: a health bar in the corner does not need the other 95% of the frame.
    public var regionOfInterest: RobotRect?
    /// Show the pointer in captured frames. Off by default — a moving cursor is change that the
    /// difference processor would report as the world changing.
    public var includesCursor: Bool

    public init(
        target: CaptureTarget = .focusedWindow,
        framesPerSecond: Int = 30,
        analysisLongestEdge: Int = 320,
        regionOfInterest: RobotRect? = nil,
        includesCursor: Bool = false
    ) {
        self.target = target
        self.framesPerSecond = max(1, min(120, framesPerSecond))
        self.analysisLongestEdge = max(64, analysisLongestEdge)
        self.regionOfInterest = regionOfInterest
        self.includesCursor = includesCursor
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            target: try container.decode(CaptureTarget.self, forKey: .target, default: .focusedWindow),
            framesPerSecond: try container.decode(Int.self, forKey: .framesPerSecond, default: 30),
            analysisLongestEdge: try container.decode(Int.self, forKey: .analysisLongestEdge, default: 320),
            regionOfInterest: try container.decodeIfPresent(RobotRect.self, forKey: .regionOfInterest),
            includesCursor: try container.decode(Bool.self, forKey: .includesCursor, default: false)
        )
    }
}

/// The real screen, through ScreenCaptureKit.
///
/// `SCStream` rather than repeated screenshots: a stream negotiates with the window server once
/// and then delivers frames as they are composited, which is both far cheaper and the only way to
/// get a consistent frame interval. Taking a screenshot sixty times a second does neither.
public final class ScreenCaptureSource: NSObject, FrameSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {

    private let configuration: RealtimeCaptureConfiguration
    private let logger: RobotLogger
    private let queue = DispatchQueue(label: "com.airobot.realtime.capture", qos: .userInteractive)

    private var stream: SCStream?
    private var handler: (@Sendable (CVPixelBuffer, FrameInfo) -> Void)?
    /// Called for frames the compositor produced that are identical to the last one.
    public var idleHandler: (@Sendable () -> Void)?
    private var sequence: UInt64 = 0
    private var capturedRegion: RobotRect = .zero
    private let lock = NSLock()

    public init(configuration: RealtimeCaptureConfiguration, logger: RobotLogger = .disabled) {
        self.configuration = configuration
        self.logger = logger
        super.init()
    }

    public var region: RobotRect {
        get async { lock.withLock { capturedRegion } }
    }

    public func start(handler: @escaping @Sendable (CVPixelBuffer, FrameInfo) -> Void) async throws {
        try PermissionManager().requireScreenRecording()
        ScreenCapturer.connectToWindowServer()

        // Bounded, for the same reason `ScreenCapturer` bounds its own calls: ScreenCaptureKit
        // has been observed to accept a request and never answer it, which leaves the caller
        // suspended forever and the client's request unanswered. A robot that reports "the
        // window list timed out" is usable; one that hangs is not.
        let shareable: Transferred<SCShareableContent> = try await withDeadline(
            seconds: Self.setupTimeout, describing: "the window list"
        ) {
            Transferred(value: try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: true
            ))
        }
        let content = shareable.value
        let (filter, region) = try Self.filter(for: configuration.target, in: content)

        let streamConfiguration = SCStreamConfiguration()
        streamConfiguration.minimumFrameInterval = CMTime(
            value: 1, timescale: CMTimeScale(configuration.framesPerSecond)
        )
        streamConfiguration.showsCursor = configuration.includesCursor
        streamConfiguration.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfiguration.queueDepth = 3
        // Captured at the size the analysis actually needs. Asking the window server for a
        // 7-megapixel frame and then throwing 98% of it away is work done twice — once by the
        // compositor and once by the downscaler — and the compositor's half is not free.
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let requested = FrameDownscaler.targetSize(
            width: Int(region.size.width * scale),
            height: Int(region.size.height * scale),
            longestEdge: configuration.analysisLongestEdge * 3
        )
        streamConfiguration.width = max(64, requested.width)
        streamConfiguration.height = max(64, requested.height)

        lock.withLock {
            capturedRegion = region
            self.handler = handler
            sequence = 0
        }

        let stream = SCStream(filter: filter, configuration: streamConfiguration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        let starting = Transferred(value: stream)
        _ = try await withDeadline(seconds: Self.setupTimeout, describing: "the capture stream") {
            try await starting.value.startCapture()
            return true
        }
        self.stream = stream

        logger.info("realtime", "capture started", [
            "target": configuration.target.description,
            "fps": "\(configuration.framesPerSecond)",
            "size": "\(streamConfiguration.width)x\(streamConfiguration.height)",
        ])
    }

    public func stop() async {
        guard let stream else { return }
        self.stream = nil
        lock.withLock { handler = nil }
        // Bounded like the start: a stream that has already failed does not always answer a
        // stop, and a session that cannot finish tearing down is a request that never returns.
        let stopping = Transferred(value: stream)
        _ = try? await withDeadline(seconds: 5, describing: "the capture stream to stop") {
            try await stopping.value.stopCapture()
            return true
        }
        logger.info("realtime", "capture stopped")
    }

    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen, sampleBuffer.isValid,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }

        // A frame the compositor produced without any content change arrives with a status other
        // than `.complete`, and is identical to the last one. Processing it would be work for an
        // answer we already have.
        //
        // Counted, though. "The pipeline ran at 0.2 fps" and "the screen did not change" are very
        // different facts, and a benchmark that cannot tell them apart is useless: a still screen
        // producing no frames is the capture engine working correctly, not a shortfall.
        var isDuplicate = false
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
           let statusValue = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusValue) {
            isDuplicate = status != .complete
        }
        if isDuplicate {
            idleHandler?()
            return
        }

        lock.lock()
        guard let handler else { lock.unlock(); return }
        sequence += 1
        let info = FrameInfo(
            sequence: sequence,
            timestamp: Date(),
            // What the pixels cover, not what the caller is interested in: the controller crops
            // to the region of interest and relabels the frame, and a source that lied here
            // would make every coordinate it produced wrong by the offset between the two.
            region: capturedRegion,
            pixelWidth: CVPixelBufferGetWidth(pixelBuffer),
            pixelHeight: CVPixelBufferGetHeight(pixelBuffer)
        )
        lock.unlock()

        handler(pixelBuffer, info)
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        logger.warning("realtime", "capture stopped with an error", ["error": "\(error)"])
    }

    /// How long the window server may take to set a capture up before the robot gives up on it.
    static let setupTimeout: Double = 10

    /// A value moved between concurrency domains that ScreenCaptureKit does not declare as safe
    /// to move, but which is immutable once handed over.
    struct Transferred<T>: @unchecked Sendable {
        let value: T
    }

    /// Resolve a capture target to a filter and the region it covers.
    static func filter(
        for target: CaptureTarget,
        in content: SCShareableContent
    ) throws -> (SCContentFilter, RobotRect) {
        switch target {
        case .display(let index):
            guard index >= 0, index < content.displays.count else {
                throw RobotError.invalidArgument("no display at index \(index)")
            }
            let display = content.displays[index]
            return (
                SCContentFilter(display: display, excludingWindows: []),
                RobotRect(x: display.frame.minX, y: display.frame.minY,
                          width: display.frame.width, height: display.frame.height)
            )

        case .focusedWindow:
            guard let frontmost = NSWorkspace.shared.frontmostApplication,
                  let window = content.windows
                    .filter({ $0.owningApplication?.processID == frontmost.processIdentifier })
                    .filter({ $0.frame.width > 60 && $0.frame.height > 60 })
                    .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
            else {
                throw RobotError.windowNotFound("no capturable window in the frontmost application")
            }
            return (
                SCContentFilter(desktopIndependentWindow: window),
                RobotRect(x: window.frame.minX, y: window.frame.minY,
                          width: window.frame.width, height: window.frame.height)
            )

        case .window(let id):
            // A `WindowID` is the robot's own identity, minted from accessibility. Bridging it to
            // the window server's number needs the AX element, which the caller has and this type
            // does not — so a window target is resolved by the caller into a region.
            throw RobotError.invalidArgument(
                "capture a window by resolving it to a region first (\(id))"
            )

        case .region(let rect):
            guard let display = content.displays.first(where: { display in
                rect.minX >= display.frame.minX && rect.minX < display.frame.maxX
                    && rect.minY >= display.frame.minY && rect.minY < display.frame.maxY
            }) ?? content.displays.first else {
                throw RobotError.invalidArgument("no display contains \(rect)")
            }
            // No region filter exists, so capture the display the region is on. The controller
            // crops in the analysis buffer, where cropping is free.
            return (
                SCContentFilter(display: display, excludingWindows: []),
                RobotRect(x: display.frame.minX, y: display.frame.minY,
                          width: display.frame.width, height: display.frame.height)
            )
        }
    }
}
