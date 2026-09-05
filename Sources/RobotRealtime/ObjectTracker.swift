import Foundation
import RobotKit

/// Follows observations from one frame to the next, so they become *things* rather than sightings.
///
/// Without this, every frame produces a fresh set of rectangles and a controller can only ask
/// "what is on screen now". With it, the controller can ask "what appeared", "what is moving and
/// how fast", "what has gone" — which is the difference between reacting to a frame and
/// understanding a scene.
///
/// The association is nearest-centroid with a gate, not a Kalman filter or the Hungarian
/// algorithm. Both would be more correct with many similar objects crossing paths; both cost more
/// than the entire rest of the frame budget, and a UI or a simple game rarely has that problem.
/// If it turns out to, the association step is one function and can be replaced without touching
/// anything else.
public final class ObjectTracker: @unchecked Sendable {

    public struct Configuration: Sendable {
        /// How far, in screen points, an object may move between frames and still be the same one.
        public var maximumMatchDistance: Double
        /// How many frames an object may go unseen before it is declared gone.
        ///
        /// Not zero: detectors flicker, and an object that vanishes for one frame and returns is
        /// far more likely to have been missed than to have left and come back.
        public var missingFramesBeforeGone: Int
        /// How far an object must move before it counts as having moved. Below this is jitter in
        /// the detector, not motion in the world.
        public var minimumMovement: Double
        /// How much of each frame's apparent motion to believe, 0...1.
        ///
        /// Detection is quantised: a region detector reports a box snapped to its grid, so an
        /// object crossing the screen smoothly appears to sit still for several frames and then
        /// jump a whole cell. The per-frame velocity that produces is alternately zero and
        /// enormous — measured at twice the truth on a target moving at a known speed — and
        /// neither number is the object's velocity. Smoothing recovers the average.
        public var velocitySmoothing: Double

        public init(
            maximumMatchDistance: Double = 120,
            missingFramesBeforeGone: Int = 4,
            minimumMovement: Double = 6,
            velocitySmoothing: Double = 0.25
        ) {
            self.maximumMatchDistance = maximumMatchDistance
            self.missingFramesBeforeGone = missingFramesBeforeGone
            self.minimumMovement = minimumMovement
            self.velocitySmoothing = min(1, max(0.01, velocitySmoothing))
        }
    }

    private let configuration: Configuration
    private var objects: [TrackedObject] = []
    private var nextID = 1
    private var lastTimestamp: Date?
    private let lock = NSLock()

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        objects.removeAll()
        nextID = 1
        lastTimestamp = nil
    }

    public func current() -> [TrackedObject] {
        lock.lock(); defer { lock.unlock() }
        return objects
    }

    /// Fold one frame's observations into the tracked set.
    ///
    /// Returns the events that follow — appearances, movements, disappearances — so the caller
    /// does not have to diff the world state itself.
    public func update(with observations: [VisualObservation], at timestamp: Date) -> [RealtimeEvent] {
        lock.lock()
        defer { lock.unlock() }

        let elapsed = lastTimestamp.map { timestamp.timeIntervalSince($0) } ?? 0
        lastTimestamp = timestamp

        var events: [RealtimeEvent] = []
        var unmatched = observations
        var updated: [TrackedObject] = []

        // Existing objects claim their nearest observation first, so a new detection near an
        // established object continues it rather than starting a rival.
        for var object in objects {
            let candidates = unmatched.enumerated().filter { $0.element.kind == object.kind }
            let nearest = candidates.min { left, right in
                object.center.distance(to: left.element.frame.center)
                    < object.center.distance(to: right.element.frame.center)
            }

            guard let nearest,
                  object.center.distance(to: nearest.element.frame.center) <= configuration.maximumMatchDistance else {
                object.missingFor += 1
                if object.missingFor > configuration.missingFramesBeforeGone {
                    events.append(.objectDisappeared(object))
                } else {
                    // Kept, and coasting. `missingFor` says how much to trust it.
                    updated.append(object)
                }
                continue
            }

            let observation = nearest.element
            unmatched.remove(at: unmatched.firstIndex { $0 == observation } ?? nearest.offset)

            let previousCenter = object.center
            let movement = previousCenter.distance(to: observation.frame.center)

            object.frame = observation.frame
            object.confidence = observation.confidence
            object.text = observation.text ?? object.text
            object.attributes = observation.attributes.isEmpty ? object.attributes : observation.attributes
            object.age += 1
            object.missingFor = 0
            object.lastSeen = timestamp
            if elapsed > 0 {
                let instantaneous = RobotPoint(
                    x: (observation.frame.center.x - previousCenter.x) / elapsed,
                    y: (observation.frame.center.y - previousCenter.y) / elapsed
                )
                let alpha = object.age <= 2 ? 1.0 : configuration.velocitySmoothing
                object.velocity = RobotPoint(
                    x: object.velocity.x * (1 - alpha) + instantaneous.x * alpha,
                    y: object.velocity.y * (1 - alpha) + instantaneous.y * alpha
                )
            }

            if movement >= configuration.minimumMovement {
                events.append(.objectMoved(object, from: previousCenter))
            }
            updated.append(object)
        }

        for observation in unmatched {
            let object = TrackedObject(
                id: nextID,
                kind: observation.kind,
                frame: observation.frame,
                confidence: observation.confidence,
                text: observation.text,
                attributes: observation.attributes,
                firstSeen: timestamp,
                lastSeen: timestamp
            )
            nextID += 1
            updated.append(object)
            events.append(.objectAppeared(object))
        }

        objects = updated
        return events
    }
}

extension RobotPoint {
    func distance(to other: RobotPoint) -> Double {
        let dx = x - other.x, dy = y - other.y
        return (dx * dx + dy * dy).squareRoot()
    }
}
