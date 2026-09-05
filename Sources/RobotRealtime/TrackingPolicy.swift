import Foundation
import RobotKit

/// Chase the thing and click it.
///
/// The simplest policy that is genuinely useful, and the one the acceptance test uses: find the
/// tracked object of a given kind, aim slightly ahead of where it is going, and click. It is a
/// hundred lines of arithmetic with no model in it, and it plays a target-clicking game faster
/// than a person.
///
/// The point is not that this policy is clever. It is that the *shape* is right: perception is
/// local, the decision is local, the action is local, and the loop closes in about a millisecond.
/// A cleverer policy — including one backed by a local model — replaces this class and nothing
/// else changes.
public final class ChaseAndClickPolicy: ControlPolicy, @unchecked Sendable {

    public let identifier = "chase-and-click"

    /// Which tracked objects to chase.
    private let kind: String
    /// How long to wait after clicking before clicking again, so one target is not clicked twice.
    private let cooldown: Duration
    /// How much of the object's velocity to lead by, in seconds.
    ///
    /// Aiming where the target *is* means clicking where it *was*: there is a real delay between
    /// the frame being captured and the click landing, and a target crossing at 500 points a
    /// second moves a third of its own width in that time.
    private let leadSeconds: Double

    private let lock = NSLock()
    private var lastClick: ContinuousClock.Instant?
    private var lastTargetID: Int?
    private var framesWithoutTarget = 0
    private var clicks = 0

    public init(
        kind: String = "luminance:bright",
        cooldown: Duration = .milliseconds(120),
        leadSeconds: Double = 0.05
    ) {
        self.kind = kind
        self.cooldown = cooldown
        self.leadSeconds = leadSeconds
    }

    public var clickCount: Int {
        lock.withLock { clicks }
    }

    public func reset() {
        lock.withLock {
            lastClick = nil
            lastTargetID = nil
            framesWithoutTarget = 0
            clicks = 0
        }
    }

    public func decide(_ world: RealtimeWorldState) -> [ControlAction] {
        // The biggest one, because a detector on a noisy frame produces small spurious regions and
        // the target is the thing that is actually there.
        let candidates = world.objects(ofKind: kind)
            .filter { $0.missingFor == 0 && $0.age >= 2 }
            .sorted { $0.frame.area > $1.frame.area }

        guard let target = candidates.first else {
            lock.withLock { framesWithoutTarget += 1 }
            return []
        }

        return lock.withLock { () -> [ControlAction] in
            framesWithoutTarget = 0
            if let lastClick, lastClick.duration(to: .now) < cooldown { return [] }

            let aim = RobotPoint(
                x: target.center.x + target.velocity.x * leadSeconds,
                y: target.center.y + target.velocity.y * leadSeconds
            )
            lastClick = .now
            lastTargetID = target.id
            clicks += 1
            return [.click(at: aim)]
        }
    }

    public func signals(for world: RealtimeWorldState) -> [StrategicSignal] {
        lock.withLock { () -> [StrategicSignal] in
            // The one thing this policy genuinely cannot handle: the thing it chases is not there.
            // Something above it has to decide whether the game ended, a menu appeared, or the
            // window moved — and that is a question worth a moment of real thought, seconds apart
            // rather than sixty times a second.
            guard framesWithoutTarget == 120 else { return [] }
            return [.objectLost(kind: kind)]
        }
    }
}

/// Notices when the world changes enough to be worth thinking about.
///
/// Composed with a policy rather than built into one: every policy wants "the scene changed
/// wholesale" and "nothing has happened for a while", and none of them should have to implement
/// it. These are the moments that cross out of the fast loop.
public final class SceneSignalPolicy: ControlPolicy, @unchecked Sendable {

    public let identifier = "scene-signals"

    private let sceneChangeThreshold: Double
    private let stallSeconds: Double
    private let lock = NSLock()
    private var lastSignalAt: ContinuousClock.Instant?
    private var stableSince: ContinuousClock.Instant?
    private var knownKinds: Set<String> = []

    public init(sceneChangeThreshold: Double = 0.35, stallSeconds: Double = 4) {
        self.sceneChangeThreshold = sceneChangeThreshold
        self.stallSeconds = stallSeconds
    }

    public func reset() {
        lock.withLock {
            lastSignalAt = nil
            stableSince = nil
            knownKinds.removeAll()
        }
    }

    /// Watches only. A signal policy never acts.
    public func decide(_ world: RealtimeWorldState) -> [ControlAction] { [] }

    public func signals(for world: RealtimeWorldState) -> [StrategicSignal] {
        lock.withLock { () -> [StrategicSignal] in
            var signals: [StrategicSignal] = []
            let now = ContinuousClock.now

            // Rate-limited hard. These are meant to be rare enough that something expensive can
            // be spent on each one; a signal every frame would be a frame stream by another name.
            let quiet = lastSignalAt.map { $0.duration(to: now) > .seconds(1) } ?? true

            if world.changeRatio >= sceneChangeThreshold, quiet {
                signals.append(.sceneChanged(changeRatio: world.changeRatio))
                lastSignalAt = now
            }

            for object in world.objects where !knownKinds.contains(object.kind) {
                knownKinds.insert(object.kind)
                if object.age >= 3, quiet {
                    signals.append(.unknownObject(kind: object.kind, at: object.frame))
                    lastSignalAt = now
                }
            }

            if world.changeRatio > 0 {
                stableSince = nil
            } else if stableSince == nil {
                stableSince = now
            } else if let since = stableSince,
                      since.duration(to: now) > .seconds(Int(stallSeconds)),
                      quiet {
                signals.append(.stalled(seconds: since.duration(to: now).seconds))
                lastSignalAt = now
                stableSince = now
            }

            return signals
        }
    }
}

/// Runs several policies as one.
public final class CompositePolicy: ControlPolicy, @unchecked Sendable {
    public let identifier = "composite"
    private let policies: [any ControlPolicy]

    public init(_ policies: [any ControlPolicy]) {
        self.policies = policies
    }

    public func decide(_ world: RealtimeWorldState) -> [ControlAction] {
        policies.flatMap { $0.decide(world) }
    }

    public func signals(for world: RealtimeWorldState) -> [StrategicSignal] {
        policies.flatMap { $0.signals(for: world) }
    }

    public func reset() {
        for policy in policies { policy.reset() }
    }
}
