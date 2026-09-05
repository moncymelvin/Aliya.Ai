import CoreVideo
import Foundation
import Testing
@testable import RobotKit
@testable import RobotRealtime

/// A frame source that plays back frames a test drew.
///
/// The whole reason `FrameSource` is a protocol. Everything above it — differencing, tracking,
/// the controller's drop policy, the metrics — is deterministic logic that should be tested
/// deterministically, at speed, without a display and without depending on what happens to be on
/// screen. The real source is exercised separately, against the real screen.
final class ScriptedFrameSource: FrameSource, @unchecked Sendable {

    private let frames: [CVPixelBuffer]
    private let regionRect: RobotRect
    private let interval: Duration
    /// Concurrent, so a slow handler does not hold up the next frame.
    ///
    /// This is the case the controller's drop policy exists for: a source that produces on a
    /// schedule regardless of whether anyone is ready. A serial queue would make the handler and
    /// the schedule the same thing, and the property being tested would be untestable.
    private let queue = DispatchQueue(label: "scripted-frames", qos: .userInteractive, attributes: .concurrent)
    private var stopped = false
    /// The highest frame index already handed over.
    ///
    /// The frames are scheduled concurrently, which is the point — a real capture source does not
    /// wait for the pipeline — but a loaded machine can then run two due blocks in either order,
    /// and a frame arriving after a later one made the scene appear to change back. That is not a
    /// property of the controller, it is an artefact of the test source, and a real `SCStream`
    /// does not do it: it drops late frames rather than delivering them out of turn. So does this.
    private var highestDelivered = 0
    private let lock = NSLock()

    init(frames: [CVPixelBuffer], region: RobotRect, interval: Duration = .milliseconds(5)) {
        self.frames = frames
        self.regionRect = region
        self.interval = interval
    }

    var region: RobotRect { get async { regionRect } }

    /// Deliver on a schedule, not in lockstep with the handler.
    ///
    /// This matters: `SCStream` produces frames whether or not the pipeline is ready for them,
    /// and the drop policy only exists because of that. A source that waited for the handler to
    /// return before producing the next frame could never drop one, and would quietly make the
    /// most important property here untestable.
    func start(handler: @escaping @Sendable (CVPixelBuffer, FrameInfo) -> Void) async throws {
        let region = self.regionRect
        let step = interval.milliseconds
        for (index, frame) in frames.enumerated() {
            queue.asyncAfter(deadline: .now() + .milliseconds(Int(step) * index)) { [weak self] in
                guard let self else { return }
                let deliver = lock.withLock { () -> Bool in
                    guard !stopped, index + 1 > highestDelivered else { return false }
                    highestDelivered = index + 1
                    return true
                }
                guard deliver else { return }
                handler(frame, FrameInfo(
                    sequence: UInt64(index + 1),
                    timestamp: Date(),
                    region: region,
                    pixelWidth: CVPixelBufferGetWidth(frame),
                    pixelHeight: CVPixelBufferGetHeight(frame)
                ))
            }
        }
    }

    func stop() async {
        lock.withLock { stopped = true }
    }
}

/// Paint BGRA pixel buffers a test can reason about.
enum TestFrames {

    static func buffer(width: Int, height: Int, draw: (inout [UInt8], Int, Int) -> Void) -> CVPixelBuffer {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        // Mid grey everywhere, so a drawn shape is a clear difference in both directions.
        for index in stride(from: 0, to: pixels.count, by: 4) {
            pixels[index] = 100; pixels[index + 1] = 100; pixels[index + 2] = 100; pixels[index + 3] = 255
        }
        draw(&pixels, width, height)

        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer
        )
        guard let buffer else { fatalError("could not create a pixel buffer") }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            for x in 0..<width {
                let source = (y * width + x) * 4
                let destination = y * bytesPerRow + x * 4
                base[destination] = pixels[source]
                base[destination + 1] = pixels[source + 1]
                base[destination + 2] = pixels[source + 2]
                base[destination + 3] = pixels[source + 3]
            }
        }
        return buffer
    }

    /// A bright square, which is what every test here uses as "a thing".
    static func square(at origin: (x: Int, y: Int), size: Int, width: Int, height: Int) -> CVPixelBuffer {
        buffer(width: width, height: height) { pixels, bufferWidth, bufferHeight in
            for y in origin.y..<min(bufferHeight, origin.y + size) {
                for x in origin.x..<min(bufferWidth, origin.x + size) {
                    let index = (y * bufferWidth + x) * 4
                    pixels[index] = 255; pixels[index + 1] = 255; pixels[index + 2] = 255
                }
            }
        }
    }

    static var blank: CVPixelBuffer { buffer(width: 640, height: 400) { _, _, _ in } }
}

@Suite("Frame downscaling")
struct FrameDownscalerTests {

    @Test("The aspect ratio survives, and the longest edge is respected")
    func targetSize() {
        #expect(FrameDownscaler.targetSize(width: 1600, height: 1000, longestEdge: 320) == (320, 200))
        #expect(FrameDownscaler.targetSize(width: 1000, height: 1600, longestEdge: 320) == (200, 320))
        // Already small enough: leave it alone rather than upscaling.
        #expect(FrameDownscaler.targetSize(width: 200, height: 100, longestEdge: 320) == (200, 100))
    }

    @Test("A BGRA frame becomes a luminance buffer of the right shape")
    func downscale() throws {
        let buffer = try #require(FrameDownscaler(targetLongestEdge: 160)
            .downscale(TestFrames.square(at: (x: 0, y: 0), size: 320, width: 640, height: 400)))

        #expect(buffer.width == 160)
        #expect(buffer.height == 100)
        #expect(buffer.pixels.count == 160 * 100)
        // The white square occupied the top-left quarter, so that corner is bright and the
        // opposite one is the mid grey the frame was filled with.
        #expect(buffer[10, 10] > 200)
        #expect(buffer[150, 90] < 150)
    }

    @Test("Downscaling is fast enough to run every frame")
    func downscaleIsCheap() throws {
        // The budget at 60 Hz is 16ms for everything. Downscaling is the first step and must be a
        // small fraction of it — if this regresses, the frame rate follows.
        let downscaler = FrameDownscaler(targetLongestEdge: 320)
        let frame = TestFrames.square(at: (x: 100, y: 100), size: 200, width: 1920, height: 1200)
        _ = downscaler.downscale(frame)

        let started = ContinuousClock.now
        for _ in 0..<30 { _ = downscaler.downscale(frame) }
        let each = started.duration(to: .now).milliseconds / 30
        #expect(each < 8, "downscaling a 1920×1200 frame took \(each)ms")
    }
}

@Suite("Frame differencing")
struct DifferenceProcessorTests {

    private func info(_ sequence: UInt64 = 1) -> FrameInfo {
        FrameInfo(
            sequence: sequence, timestamp: Date(),
            region: RobotRect(x: 0, y: 0, width: 640, height: 400),
            pixelWidth: 640, pixelHeight: 400
        )
    }

    private func buffer(_ pixelBuffer: CVPixelBuffer) -> FrameBuffer {
        FrameDownscaler(targetLongestEdge: 160).downscale(pixelBuffer)!
    }

    @Test("The first frame reports nothing, because there is nothing to compare to")
    func firstFrameIsQuiet() {
        let processor = DifferenceProcessor()
        #expect(processor.process(buffer(TestFrames.blank), info: info()).isEmpty)
        #expect(processor.lastChangeRatio == 0)
    }

    @Test("An identical frame reports nothing")
    func identicalFrames() {
        let processor = DifferenceProcessor()
        let frame = TestFrames.square(at: (x: 100, y: 100), size: 80, width: 640, height: 400)
        _ = processor.process(buffer(frame), info: info(1))
        #expect(processor.process(buffer(frame), info: info(2)).isEmpty)
        #expect(processor.lastChangeRatio == 0)
    }

    @Test("A square that appears is reported where it appeared")
    func changeIsLocated() throws {
        let processor = DifferenceProcessor()
        _ = processor.process(buffer(TestFrames.blank), info: info(1))
        let changes = processor.process(
            buffer(TestFrames.square(at: (x: 320, y: 200), size: 120, width: 640, height: 400)),
            info: info(2)
        )

        let region = try #require(changes.first)
        #expect(changes.count == 1, "one square should be one region, not several")
        // Reported in screen coordinates, not buffer coordinates: the whole pipeline works in
        // points, and a controller that had to convert would convert differently each time.
        #expect(region.frame.minX > 280 && region.frame.minX < 340)
        #expect(region.frame.minY > 160 && region.frame.minY < 220)
        #expect(processor.lastChangeRatio > 0.01)
    }

    @Test("Two separate changes are two regions")
    func separateChangesStaySeparate() {
        let processor = DifferenceProcessor()
        _ = processor.process(buffer(TestFrames.blank), info: info(1))

        let frame = TestFrames.buffer(width: 640, height: 400) { pixels, width, _ in
            for (originX, originY) in [(40, 40), (500, 300)] {
                for y in originY..<(originY + 60) {
                    for x in originX..<(originX + 60) {
                        let index = (y * width + x) * 4
                        pixels[index] = 255; pixels[index + 1] = 255; pixels[index + 2] = 255
                    }
                }
            }
        }
        // Two regions, not one bounding box around both — a controller acting on "what changed"
        // needs to know there are two places, not one large one.
        #expect(processor.process(buffer(frame), info: info(2)).count == 2)
    }

    @Test("Below the noise threshold, nothing is reported")
    func noiseIsIgnored() {
        // Antialiasing, dithering and video compression all move pixels by a few levels every
        // frame. A differencer that reported those would report change continuously.
        let processor = DifferenceProcessor(pixelThreshold: 12)
        let first = TestFrames.buffer(width: 640, height: 400) { _, _, _ in }
        let second = TestFrames.buffer(width: 640, height: 400) { pixels, _, _ in
            for index in stride(from: 0, to: pixels.count, by: 4) { pixels[index] = 104 }
        }
        _ = processor.process(buffer(first), info: info(1))
        #expect(processor.process(buffer(second), info: info(2)).isEmpty)
    }

    @Test("Adjacent changed cells merge; distant ones do not")
    func merging() {
        // 4 columns, 3 rows. Cells 0,1 are adjacent; cell 11 is on its own.
        let merged = DifferenceProcessor.merge(cells: [0, 1, 11], columns: 4, rows: 3)
        #expect(merged.count == 2)
        #expect(merged.first?.width == 2, "adjacent cells should become one rectangle")
    }
}

@Suite("Template matching")
struct TemplateProcessorTests {

    private func info() -> FrameInfo {
        FrameInfo(
            sequence: 1, timestamp: Date(),
            region: RobotRect(x: 0, y: 0, width: 640, height: 400),
            pixelWidth: 640, pixelHeight: 400
        )
    }

    private func buffer(_ pixelBuffer: CVPixelBuffer) -> FrameBuffer {
        FrameDownscaler(targetLongestEdge: 160).downscale(pixelBuffer)!
    }

    @Test("A template cut from one frame is found in the next")
    func findsItself() throws {
        // The intended workflow: show the robot the thing once, then let it find it again.
        let first = buffer(TestFrames.square(at: (x: 200, y: 120), size: 80, width: 640, height: 400))
        let template = try #require(VisualTemplate.extract(
            from: first, rect: RobotRect(x: 52, y: 32, width: 14, height: 14), name: "marker"
        ))

        let processor = TemplateProcessor(templates: [template])
        let found = processor.process(first, info: info())
        #expect(found.count == 1)
        #expect(found.first?.kind == "template:marker")
        #expect((found.first?.confidence ?? 0) > 0.95)
    }

    @Test("A template that is not there is not found")
    func absentTemplate() {
        // The property that matters most: a matcher that always finds something is worse than no
        // matcher, because a controller will act on it.
        let processor = TemplateProcessor(templates: [
            VisualTemplate(name: "absent", width: 8, height: 8, pixels: [UInt8](repeating: 0, count: 64))
        ])
        #expect(processor.process(buffer(TestFrames.blank), info: info()).isEmpty)
    }

    @Test("The reported position follows the thing when it moves")
    func tracksPosition() throws {
        let first = buffer(TestFrames.square(at: (x: 100, y: 100), size: 60, width: 640, height: 400))
        let template = try #require(VisualTemplate.extract(
            from: first, rect: RobotRect(x: 28, y: 28, width: 12, height: 12), name: "block"
        ))
        let processor = TemplateProcessor(templates: [template])

        let before = try #require(processor.process(first, info: info()).first)
        let after = try #require(processor.process(
            buffer(TestFrames.square(at: (x: 400, y: 100), size: 60, width: 640, height: 400)),
            info: info()
        ).first)

        #expect(after.frame.minX > before.frame.minX + 200,
                "the match should have moved with the square: \(before.frame) → \(after.frame)")
    }

    @Test("Searching is fast enough for a realtime loop")
    func searchIsCheap() throws {
        let frame = buffer(TestFrames.square(at: (x: 300, y: 200), size: 60, width: 1920, height: 1200))
        let template = try #require(VisualTemplate.extract(
            from: frame, rect: RobotRect(x: 30, y: 30, width: 16, height: 16), name: "speed"
        ))
        let processor = TemplateProcessor(templates: [template])

        // The *fastest* of many iterations, not the mean. This measures the algorithm's cost, not
        // the scheduler's mood: the whole suite runs 80-odd concurrent test suites, so any single
        // iteration can be preempted mid-search and the mean picks up that contention. The
        // minimum is what the search actually costs when it gets a core, which is the property
        // under test — and it still fails hard if the coarse-to-fine pass regresses to the
        // exhaustive 15.5ms it replaced.
        var best = Double.greatestFiniteMagnitude
        for _ in 0..<40 {
            let started = ContinuousClock.now
            _ = processor.process(frame, info: info())
            best = min(best, started.duration(to: .now).milliseconds)
        }
        // The budget at 60 Hz is 16ms for the whole pipeline, so one processor gets a fraction of
        // it. An exhaustive search measured 15.5ms here before the coarse-to-fine pass.
        #expect(best < 6, "a full-frame template search took \(best)ms at best")
    }
}

@Suite("Object tracking")
struct ObjectTrackerTests {

    private func observation(_ kind: String, x: Double, y: Double) -> VisualObservation {
        VisualObservation(kind: kind, frame: RobotRect(x: x, y: y, width: 40, height: 40))
    }

    @Test("A new observation appears; the same one next frame does not appear again")
    func appearance() {
        let tracker = ObjectTracker()
        let start = Date()

        let first = tracker.update(with: [observation("thing", x: 100, y: 100)], at: start)
        #expect(first.count == 1)
        guard case .objectAppeared(let object) = first[0] else {
            Issue.record("expected an appearance, got \(first[0])")
            return
        }

        // Same place, one frame later: continuity, not a second object.
        let second = tracker.update(with: [observation("thing", x: 100, y: 100)], at: start.addingTimeInterval(0.016))
        #expect(second.isEmpty, "an object that stayed put should produce no events")
        #expect(tracker.current().count == 1)
        #expect(tracker.current().first?.id == object.id, "identity should survive between frames")
        #expect(tracker.current().first?.age == 2)
    }

    @Test("Movement is reported, with a velocity")
    func movement() {
        let tracker = ObjectTracker()
        let start = Date()
        _ = tracker.update(with: [observation("ball", x: 100, y: 100)], at: start)
        let events = tracker.update(
            with: [observation("ball", x: 160, y: 100)], at: start.addingTimeInterval(0.1)
        )

        guard case .objectMoved(let object, let from)? = events.first else {
            Issue.record("expected a movement, got \(events)")
            return
        }
        #expect(from.x == 120)
        // 60 points in 0.1s.
        #expect(abs(object.velocity.x - 600) < 1)
        #expect(abs(object.velocity.y) < 1)
    }

    @Test("Jitter below the threshold is not movement")
    func jitterIsIgnored() {
        // Detectors wobble by a pixel or two every frame. Reporting that as motion would make
        // "did it move" useless.
        let tracker = ObjectTracker(configuration: .init(minimumMovement: 6))
        let start = Date()
        _ = tracker.update(with: [observation("thing", x: 100, y: 100)], at: start)
        let events = tracker.update(
            with: [observation("thing", x: 102, y: 101)], at: start.addingTimeInterval(0.016)
        )
        #expect(events.isEmpty)
    }

    @Test("An object survives a missed frame and is declared gone only after several")
    func toleratesMissedFrames() {
        // A detector that flickers for one frame is far more likely to have missed the object
        // than the object is to have left and come back.
        let tracker = ObjectTracker(configuration: .init(missingFramesBeforeGone: 3))
        var now = Date()
        _ = tracker.update(with: [observation("thing", x: 100, y: 100)], at: now)

        for _ in 0..<3 {
            now = now.addingTimeInterval(0.016)
            #expect(tracker.update(with: [], at: now).isEmpty)
            #expect(tracker.current().count == 1, "it should still be tracked while coasting")
        }

        now = now.addingTimeInterval(0.016)
        let events = tracker.update(with: [], at: now)
        guard case .objectDisappeared? = events.first else {
            Issue.record("expected a disappearance, got \(events)")
            return
        }
        #expect(tracker.current().isEmpty)
    }

    @Test("Two objects of the same kind keep separate identities")
    func multipleObjects() {
        let tracker = ObjectTracker()
        let start = Date()
        _ = tracker.update(
            with: [observation("enemy", x: 100, y: 100), observation("enemy", x: 500, y: 100)],
            at: start
        )
        #expect(tracker.current().count == 2)

        // Both move a little. Each should claim the detection nearest to it, not swap.
        _ = tracker.update(
            with: [observation("enemy", x: 110, y: 100), observation("enemy", x: 490, y: 100)],
            at: start.addingTimeInterval(0.016)
        )
        let objects = tracker.current().sorted { $0.frame.minX < $1.frame.minX }
        #expect(objects.count == 2)
        #expect(objects[0].frame.minX == 110)
        #expect(objects[1].frame.minX == 490)
        #expect(objects[0].age == 2 && objects[1].age == 2, "neither should have been re-created")
    }

    @Test("A different kind is never confused with an existing object")
    func kindsDoNotMix() {
        let tracker = ObjectTracker()
        let start = Date()
        _ = tracker.update(with: [observation("ball", x: 100, y: 100)], at: start)
        let events = tracker.update(
            with: [observation("paddle", x: 100, y: 100)], at: start.addingTimeInterval(0.016)
        )
        // Same place, different thing: an appearance, not a continuation.
        #expect(events.contains { if case .objectAppeared = $0 { return true } else { return false } })
    }
}

@Suite("The realtime loop", .serialized)
struct RealtimeControllerTests {

    private let region = RobotRect(x: 0, y: 0, width: 640, height: 400)

    /// A sequence: blank, blank, then a square appears and stays.
    private func script() -> [CVPixelBuffer] {
        let blank = TestFrames.blank
        let square = TestFrames.square(at: (x: 300, y: 180), size: 100, width: 640, height: 400)
        return [blank, blank, square, square, square, square, square, square, square, square,
                square, square, square, square, square]
    }

    private func controller(
        frames: [CVPixelBuffer],
        interval: Duration = .milliseconds(8),
        configuration: RealtimeController.Configuration = .init(stableFrameCount: 3)
    ) -> RealtimeController {
        RealtimeController(
            configuration: configuration,
            source: ScriptedFrameSource(frames: frames, region: region, interval: interval)
        )
    }

    /// Run the controller until it has processed `count` frames, collecting events.
    ///
    /// The collection has to be a separate task from the waiting. Draining the stream on the
    /// calling task and checking a deadline inside the loop body only checks it when an event
    /// arrives — and a scene where nothing happens produces no events, so the wait never ends.
    private func collect(
        _ controller: RealtimeController,
        forFrames count: Int,
        timeout: Duration = .seconds(5)
    ) async throws -> [RealtimeEvent] {
        let collected = Collected()
        let stream = controller.events()
        let consumer = Task {
            for await event in stream { collected.append(event) }
        }

        try await controller.start()

        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if (controller.currentState().frame?.sequence ?? 0) >= UInt64(count) { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        await controller.stop()
        // `stop` finishes the stream, so the consumer ends on its own.
        _ = await consumer.result
        return collected.events
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [RealtimeEvent] = []
        func append(_ event: RealtimeEvent) {
            lock.lock(); defer { lock.unlock() }
            storage.append(event)
        }
        var events: [RealtimeEvent] {
            lock.lock(); defer { lock.unlock() }
            return storage
        }
    }

    @Test("A change in the scene is reported, with where it happened")
    func reportsChange() async throws {
        let controller = controller(frames: script())
        let events = try await collect(controller, forFrames: 6)

        let changes = events.compactMap { event -> ([RobotRect], Double)? in
            if case .regionsChanged(let regions, let ratio) = event { return (regions, ratio) }
            return nil
        }
        #expect(!changes.isEmpty, "the square appearing should have been reported")
        let (regions, ratio) = try #require(changes.first)
        #expect(ratio > 0.01)
        // In screen coordinates, near where the square was drawn.
        let region = try #require(regions.first)
        #expect(region.minX > 250 && region.minX < 350, "reported at \(region)")
    }

    @Test("A still scene becomes stable, once")
    func becomesStable() async throws {
        // The most useful event in the whole set: "whatever was happening has finished". A
        // controller waiting for a load, an animation or a transition waits for this.
        let controller = controller(frames: script())
        let events = try await collect(controller, forFrames: 12)

        let stable = events.filter { if case .becameStable = $0 { return true } else { return false } }
        #expect(stable.count == 1, "stability is a transition, not a heartbeat: got \(stable.count)")
    }

    @Test("The world state carries the last frame and the change ratio")
    func worldState() async throws {
        let controller = controller(frames: script())
        _ = try await collect(controller, forFrames: 8)

        let state = controller.currentState()
        #expect(state.frame != nil)
        #expect(state.stableFrames > 0, "the tail of the script is still")
        #expect(state.changeRatio == 0, "nothing changed on the last frame")
    }

    @Test("Metrics are recorded for every stage, with percentiles")
    func metrics() async throws {
        // "Real-time" is a claim about measured latency. A loop that has not measured it has not
        // earned the word, so the measurement is part of the feature rather than a debug aid.
        let controller = controller(frames: script())
        _ = try await collect(controller, forFrames: 10)

        let metrics = controller.currentMetrics()
        #expect(metrics.framesProcessed > 5)
        #expect(metrics.downscaleMilliseconds.count > 0)
        #expect(metrics.endToEndMilliseconds.p50 > 0)
        #expect(metrics.endToEndMilliseconds.p99 >= metrics.endToEndMilliseconds.p50)
        #expect(metrics.processorMilliseconds["difference"] != nil)
        #expect(metrics.peakResidentMegabytes > 0)
        #expect(metrics.achievedFPS > 0)
    }

    @Test("Frames that arrive while the pipeline is busy are dropped, not queued")
    func dropsRatherThanQueues() async throws {
        // The alternative is a queue that grows without bound and a loop that falls further
        // behind: a frame from 200ms ago has no value, and processing it makes the next one late.
        final class SlowProcessor: FrameProcessor, @unchecked Sendable {
            let identifier = "slow"
            func process(_ buffer: FrameBuffer, info: FrameInfo) -> [VisualObservation] {
                Thread.sleep(forTimeInterval: 0.04)
                return []
            }
        }

        let controller = RealtimeController(
            configuration: .init(),
            source: ScriptedFrameSource(
                frames: Array(repeating: TestFrames.blank, count: 40),
                region: region,
                interval: .milliseconds(5)
            ),
            processors: [SlowProcessor()]
        )

        try await controller.start()
        try await Task.sleep(for: .milliseconds(500))
        await controller.stop()

        let metrics = controller.currentMetrics()
        #expect(metrics.framesDropped > 0, "a 40ms processor at 500 fps must drop frames")
        #expect(metrics.framesProcessed > 0, "and must still process some")
        #expect(metrics.framesProcessed < metrics.framesCaptured)
    }

    @Test("An added processor's observations become tracked objects")
    func processorsFeedTheTracker() async throws {
        // The extension point working end to end: a processor that knows nothing about tracking
        // produces observations, and they come out as objects with identity.
        final class FixedProcessor: FrameProcessor, @unchecked Sendable {
            let identifier = "fixed"
            func process(_ buffer: FrameBuffer, info: FrameInfo) -> [VisualObservation] {
                [VisualObservation(kind: "widget", frame: RobotRect(x: 10, y: 20, width: 30, height: 30))]
            }
        }

        let controller = RealtimeController(
            configuration: .init(),
            source: ScriptedFrameSource(
                frames: Array(repeating: TestFrames.blank, count: 6), region: region
            ),
            processors: [FixedProcessor()]
        )
        let events = try await collect(controller, forFrames: 4)

        #expect(events.contains { if case .objectAppeared = $0 { return true } else { return false } })
        let objects = controller.currentState().objects(ofKind: "widget")
        #expect(objects.count == 1, "one thing seen repeatedly is one object")
        #expect((objects.first?.age ?? 0) > 1)
    }
}

@Suite("Luminance regions")
struct LuminanceProcessorTests {

    private func info() -> FrameInfo {
        FrameInfo(
            sequence: 1, timestamp: Date(),
            region: RobotRect(x: 0, y: 0, width: 640, height: 400),
            pixelWidth: 640, pixelHeight: 400
        )
    }

    @Test("A bright square is found where it is")
    func findsBrightRegion() throws {
        let buffer = FrameDownscaler(targetLongestEdge: 320)
            .downscale(TestFrames.square(at: (x: 200, y: 120), size: 120, width: 640, height: 400))!
        let processor = LuminanceRegionProcessor(
            bands: [.init(name: "bright", lower: 200, upper: 255, minimumCells: 2)]
        )
        let found = processor.process(buffer, info: info())

        let region = try #require(found.first, "expected the white square to be found")
        #expect(region.kind == "luminance:bright")
        // Reported in screen coordinates, near where it was drawn.
        #expect(region.frame.minX > 170 && region.frame.minX < 230, "at \(region.frame)")
        #expect(region.frame.minY > 90 && region.frame.minY < 150, "at \(region.frame)")
    }

    @Test("Nothing in the band is nothing found")
    func findsNothingWhenAbsent() {
        let buffer = FrameDownscaler(targetLongestEdge: 320).downscale(TestFrames.blank)!
        let processor = LuminanceRegionProcessor(
            bands: [.init(name: "bright", lower: 240, upper: 255, minimumCells: 2)]
        )
        #expect(processor.process(buffer, info: info()).isEmpty)
    }

    @Test("With no bands configured it does nothing at all")
    func noBandsIsNoWork() {
        let buffer = FrameDownscaler(targetLongestEdge: 320).downscale(TestFrames.blank)!
        #expect(LuminanceRegionProcessor().process(buffer, info: info()).isEmpty)
    }
}

@Suite("Processor configuration survives a reset")
struct ProcessorResetTests {

    private func info() -> FrameInfo {
        FrameInfo(
            sequence: 1, timestamp: Date(),
            region: RobotRect(x: 0, y: 0, width: 640, height: 400),
            pixelWidth: 640, pixelHeight: 400
        )
    }

    private var brightFrame: FrameBuffer {
        FrameDownscaler(targetLongestEdge: 320)
            .downscale(TestFrames.square(at: (x: 200, y: 120), size: 120, width: 640, height: 400))!
    }

    @Test("A luminance band still exists after the loop resets the processor")
    func luminanceBandsSurvive() {
        // The controller resets every processor when a session starts. A processor that discarded
        // its configuration there would be un-configured by the act of starting — which is what
        // happened: templates and bands vanished, and every detector silently found nothing while
        // reporting that it had run.
        let processor = LuminanceRegionProcessor(
            bands: [.init(name: "bright", lower: 200, upper: 255, minimumCells: 2)]
        )
        processor.reset()
        #expect(!processor.process(brightFrame, info: info()).isEmpty)
    }

    @Test("Templates still exist after a reset")
    func templatesSurvive() throws {
        let frame = brightFrame
        let template = try #require(VisualTemplate.extract(
            from: frame, rect: RobotRect(x: 105, y: 65, width: 14, height: 14), name: "marker"
        ))
        let processor = TemplateProcessor(templates: [template])
        processor.reset()
        #expect(processor.templateNames() == ["marker"])
        #expect(!processor.process(frame, info: info()).isEmpty)
    }

    @Test("Differencing does forget its previous frame, because that is derived state")
    func differencingForgets() {
        let processor = DifferenceProcessor()
        let blank = FrameDownscaler(targetLongestEdge: 320).downscale(TestFrames.blank)!
        _ = processor.process(blank, info: info())
        processor.reset()
        // After a reset the next frame is a first frame again: nothing to compare against.
        #expect(processor.process(brightFrame, info: info()).isEmpty)
    }
}
