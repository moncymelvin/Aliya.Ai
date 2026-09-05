import CoreVideo
import Foundation
import RobotKit

/// The realtime loop.
///
/// ```
///   capture  →  downscale  →  processors  →  track  →  world state  →  events
/// ```
///
/// Everything in that chain is local, deterministic and measured. **No external model runs inside
/// it, and none can**: this module does not depend on `RobotReasoning`, so there is no code path
/// from a frame to a network call. A strategic layer sits *above* this loop and is woken by its
/// events — an object appeared, the screen went still, something was lost — at human timescales
/// rather than frame timescales.
///
/// The loop runs on the capture queue rather than hopping to an actor per frame. At 60 Hz an
/// actor hop costs a meaningful fraction of the frame budget and, worse, makes the queue depth
/// unbounded: frames pile up behind a slow processor instead of being dropped. Dropping is the
/// correct behaviour — a frame from 200 ms ago has no value — and it only happens if the pipeline
/// declines to queue work it cannot do in time.
public final class RealtimeController: @unchecked Sendable {

    public struct Configuration: Sendable {
        public var capture: RealtimeCaptureConfiguration
        /// Change ratio above which `regionsChanged` is emitted. Below it, the frame is noise.
        public var changeThreshold: Double
        /// Consecutive still frames before `becameStable` is emitted.
        public var stableFrameCount: Int
        public var tracker: ObjectTracker.Configuration

        public init(
            capture: RealtimeCaptureConfiguration = RealtimeCaptureConfiguration(),
            changeThreshold: Double = 0.002,
            stableFrameCount: Int = 8,
            tracker: ObjectTracker.Configuration = .init()
        ) {
            self.capture = capture
            self.changeThreshold = changeThreshold
            self.stableFrameCount = stableFrameCount
            self.tracker = tracker
        }
    }

    private let configuration: Configuration
    private let source: any FrameSource
    private let downscaler: FrameDownscaler
    private let tracker: ObjectTracker
    private let metrics = MetricsRecorder()
    private let logger: RobotLogger

    private var processors: [any FrameProcessor]
    private let difference: DifferenceProcessor

    private let stateLock = NSLock()
    private var world = RealtimeWorldState()
    private var running = false
    /// Set while a frame is being processed. A frame that arrives meanwhile is dropped rather
    /// than queued, because by the time the pipeline got to it, it would be stale.
    private var busy = false
    private var lastSequence: UInt64 = 0

    private let eventLock = NSLock()
    private var eventContinuations: [UUID: AsyncStream<RealtimeEvent>.Continuation] = [:]

    public init(
        configuration: Configuration = Configuration(),
        source: (any FrameSource)? = nil,
        processors: [any FrameProcessor] = [],
        logger: RobotLogger = .disabled
    ) {
        self.configuration = configuration
        self.logger = logger
        self.source = source ?? ScreenCaptureSource(configuration: configuration.capture, logger: logger)
        self.downscaler = FrameDownscaler(targetLongestEdge: configuration.capture.analysisLongestEdge)
        self.tracker = ObjectTracker(configuration: configuration.tracker)

        // Differencing is always present and always first. Everything else is optional, and
        // several of the optional ones want to know what changed before deciding where to look.
        let difference = DifferenceProcessor()
        self.difference = difference
        self.processors = [difference] + processors
    }

    // MARK: - Lifecycle

    public func addProcessor(_ processor: any FrameProcessor) {
        stateLock.withLock { processors.append(processor) }
    }

    public func start() async throws {
        guard !stateLock.withLock({ running }) else { return }
        stateLock.withLock {
            running = true
            world = RealtimeWorldState()
            lastSequence = 0
        }
        tracker.reset()
        for processor in processors { processor.reset() }
        metrics.begin(configuredFPS: configuration.capture.framesPerSecond)

        if let screen = source as? ScreenCaptureSource {
            screen.idleHandler = { [weak self] in self?.metrics.recordIdentical() }
        }
        try await source.start { [weak self] pixelBuffer, info in
            self?.handle(pixelBuffer, info: info)
        }
    }

    public func stop() async {
        stateLock.withLock { running = false }
        await source.stop()

        // Taken out from under the lock *before* finishing them. `finish()` runs the stream's
        // termination handler synchronously, that handler takes this same lock to deregister
        // itself, and `NSLock` is not recursive — so finishing while holding it deadlocks.
        let continuations = eventLock.withLock { () -> [AsyncStream<RealtimeEvent>.Continuation] in
            let values = Array(eventContinuations.values)
            eventContinuations.removeAll()
            return values
        }
        for continuation in continuations { continuation.finish() }
    }

    public func currentState() -> RealtimeWorldState {
        stateLock.withLock { world }
    }

    public func currentMetrics() -> RealtimeMetrics {
        metrics.snapshot()
    }

    /// Events, as they happen.
    ///
    /// Buffered shallowly and dropping the oldest: a consumer that falls behind should see recent
    /// events, not a backlog of stale ones. This is a realtime stream, and old news is not news.
    public func events() -> AsyncStream<RealtimeEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<RealtimeEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(64)
        )
        eventLock.withLock { eventContinuations[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            // Runs synchronously from `finish()` as well as from a consumer walking away, so it
            // must never be reached while this lock is already held. See `stop()`.
            guard let self else { return }
            eventLock.withLock { _ = eventContinuations.removeValue(forKey: id) }
        }
        return stream
    }

    // MARK: - The loop

    private func handle(_ pixelBuffer: CVPixelBuffer, info: FrameInfo) {
        let arrived = ContinuousClock.now
        metrics.recordCapture(0)

        let shouldProcess: Bool = stateLock.withLock {
            guard running, !busy else { return false }
            busy = true
            return true
        }
        guard shouldProcess else {
            // Not a failure: a frame that arrives while the previous one is still being processed
            // is already out of date, and queueing it would make every subsequent frame later.
            metrics.recordDropped()
            let dropped = stateLock.withLock { () -> UInt64 in
                let gap = info.sequence > lastSequence ? info.sequence - lastSequence - 1 : 0
                return gap
            }
            if dropped > 0 { emit(.framesDropped(count: Int(dropped))) }
            return
        }
        defer { stateLock.withLock { busy = false; lastSequence = info.sequence } }

        // Everything downstream maps its coordinates through `info.region`, so the crop and the
        // relabelling have to happen together: the analysis buffer covers the region of interest,
        // and the frame now says so.
        var info = info
        var crop: FrameDownscaler.PixelRect?
        if let interest = configuration.capture.regionOfInterest,
           let pixels = Self.pixelRect(of: interest, in: info) {
            crop = pixels
            info.region = interest
        }

        let downscaleStart = ContinuousClock.now
        guard let buffer = downscaler.downscale(pixelBuffer, crop: crop) else { return }
        let downscaleMilliseconds = downscaleStart.duration(to: .now).milliseconds

        var observations: [VisualObservation] = []
        var perProcessor: [String: Double] = [:]
        let processingStart = ContinuousClock.now

        let active = stateLock.withLock { processors }
        for processor in active {
            guard info.sequence % UInt64(max(1, processor.frameInterval)) == 0 else { continue }
            let start = ContinuousClock.now
            observations.append(contentsOf: processor.process(buffer, info: info))
            perProcessor[processor.identifier] = start.duration(to: .now).milliseconds
        }
        let processingMilliseconds = processingStart.duration(to: .now).milliseconds

        // Change regions are state, not tracked objects: they are where something happened, not
        // a thing that persists. Everything else goes to the tracker.
        let changes = observations.filter { $0.kind == "change" }
        let trackable = observations.filter { $0.kind != "change" }
        let trackerEvents = tracker.update(with: trackable, at: info.timestamp)

        let ratio = difference.lastChangeRatio
        let changed = ratio >= configuration.changeThreshold

        var emitted: [RealtimeEvent] = trackerEvents
        let stable: Int = stateLock.withLock {
            let previousStable = world.stableFrames
            let stableNow = changed ? 0 : previousStable + 1
            world = RealtimeWorldState(
                frame: info,
                objects: tracker.current(),
                changedRegions: changes.map(\.frame),
                changeRatio: ratio,
                stableFrames: stableNow
            )
            return stableNow
        }

        if changed {
            emitted.append(.regionsChanged(changes.map(\.frame), ratio: ratio))
        } else if stable == configuration.stableFrameCount {
            // Once, on the transition. A `becameStable` every frame while nothing happens is not
            // an event, it is a heartbeat, and a controller would have to filter it out again.
            emitted.append(.becameStable(frames: stable))
        }

        metrics.recordFrame(
            downscale: downscaleMilliseconds,
            processing: processingMilliseconds,
            endToEnd: arrived.duration(to: .now).milliseconds,
            perProcessor: perProcessor
        )

        for event in emitted { emit(event) }
    }

    /// Where a screen region falls inside a captured frame, in that frame's pixels.
    ///
    /// Returns nil when the region does not overlap the frame at all, which is a caller error
    /// worth failing on rather than silently analysing the whole screen instead.
    static func pixelRect(of region: RobotRect, in info: FrameInfo) -> FrameDownscaler.PixelRect? {
        let captured = info.region
        guard captured.size.width > 0, captured.size.height > 0 else { return nil }

        let scaleX = Double(info.pixelWidth) / captured.size.width
        let scaleY = Double(info.pixelHeight) / captured.size.height

        let x = (region.minX - captured.minX) * scaleX
        let y = (region.minY - captured.minY) * scaleY
        let width = region.size.width * scaleX
        let height = region.size.height * scaleY

        guard x + width > 0, y + height > 0,
              x < Double(info.pixelWidth), y < Double(info.pixelHeight) else { return nil }

        return FrameDownscaler.PixelRect(
            x: Int(x.rounded()), y: Int(y.rounded()),
            width: Int(width.rounded()), height: Int(height.rounded())
        )
    }

    private func emit(_ event: RealtimeEvent) {
        let continuations = eventLock.withLock { Array(eventContinuations.values) }
        for continuation in continuations { continuation.yield(event) }
    }
}

extension NSLock {
    /// Scoped locking, for the synchronous paths. Deliberately not used from `async` contexts.
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
