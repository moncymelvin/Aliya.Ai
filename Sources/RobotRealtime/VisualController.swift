import Foundation
import RobotKit
import RobotMacOS

/// Decides what to do about what is on screen, locally and quickly.
///
/// Called once per frame with the world state the realtime pipeline just built. It must be fast —
/// it runs inside the frame budget — and it must be pure enough to be testable: given a world
/// state, the actions it returns should be a function of that state and its own memory, not of
/// anything it goes and asks.
///
/// **No implementation of this may consult an external model.** That is not a convention: this
/// module has no dependency on `RobotReasoning`, so there is no code path from here to a network.
/// Strategy that needs thinking is expressed by returning `signals`, which a slower layer above
/// picks up at human timescales.
public protocol ControlPolicy: AnyObject, Sendable {
    var identifier: String { get }

    /// What to do about this frame. Returning nothing is normal and common.
    func decide(_ world: RealtimeWorldState) -> [ControlAction]

    /// Anything the layer above should think about. Emitted rarely, by construction.
    func signals(for world: RealtimeWorldState) -> [StrategicSignal]

    func reset()
}

public extension ControlPolicy {
    func signals(for world: RealtimeWorldState) -> [StrategicSignal] { [] }
    func reset() {}
}

/// Runs a policy against the realtime pipeline, inside a grant.
///
/// ```
///   frame → local perception → local world state → policy → input → frame
/// ```
///
/// Everything in that loop is on this machine and none of it can reach a network. What crosses
/// out of it is `StrategicSignal`, at human timescales — a scene change, a lost object, a stall —
/// and a layer above may spend a model call on those. A frame never reaches one.
///
/// The safety story is the grant. Per-action approval is impossible at frame rate, so the session
/// is approved once and then constrained continuously: the kill switch is checked every frame,
/// input outside the granted region is refused, keys outside the allowlist are refused, the rate
/// is capped, and the whole thing stops itself at a deadline.
public actor VisualControlSession {

    public struct Outcome: Sendable {
        public var actionsPerformed: Int
        public var actionsRefused: Int
        public var frames: Int
        public var duration: Double
        public var signals: [StrategicSignal]
        public var endedBecause: String
        public var metrics: RealtimeMetrics
    }

    private let grant: VisualControlGrant
    private let policy: any ControlPolicy
    private let controller: RealtimeController
    private let input: InputSynthesizer
    private let control: RobotControl
    private let logger: RobotLogger

    private var performed = 0
    private var refused = 0
    private var frames = 0
    private var signalLog: [StrategicSignal] = []
    private var heldKeys: Set<String> = []
    /// Timestamps of recent actions, for the rate cap.
    private var recentActions: [ContinuousClock.Instant] = []

    public init(
        grant: VisualControlGrant,
        policy: any ControlPolicy,
        controller: RealtimeController,
        input: InputSynthesizer = InputSynthesizer(),
        control: RobotControl,
        logger: RobotLogger = .disabled
    ) {
        self.grant = grant
        self.policy = policy
        self.controller = controller
        self.input = input
        self.control = control
        self.logger = logger
    }

    /// Run until the grant expires, the policy asks to stop, or the kill switch is thrown.
    public func run() async throws -> Outcome {
        policy.reset()
        try await controller.start()
        defer { Task { await controller.stop() } }

        let started = ContinuousClock.now
        let deadline = started + .milliseconds(Int(grant.maximumSeconds * 1000))
        var reason = "the grant expired"

        logger.notice("visual", "control session started", [
            "grant": grant.describedText,
            "policy": policy.identifier,
        ])

        while ContinuousClock.now < deadline {
            // The kill switch, every frame. It is one actor read, and it is the only thing that
            // can stop a loop that is otherwise doing exactly what it was told to.
            do {
                try await control.checkpoint()
            } catch {
                reason = "stopped by the operator"
                break
            }

            let world = controller.currentState()
            guard world.frame != nil else {
                try await Task.sleep(for: .milliseconds(8))
                continue
            }
            frames += 1

            for signal in policy.signals(for: world) {
                signalLog.append(signal)
                logger.notice("visual", "strategic signal", ["signal": signal.describedText])
            }

            for action in policy.decide(world) {
                guard await perform(action) else { continue }
            }

            // Paced to roughly the frame interval. Spinning would not produce a newer world state
            // — the pipeline updates it on capture — and would burn a core for nothing.
            try await Task.sleep(for: .milliseconds(8))
        }

        await releaseHeldKeys()
        if reason == "the grant expired" {
            signalLog.append(.budgetExhausted(reason: "the \(Int(grant.maximumSeconds))s grant elapsed"))
        }

        let outcome = Outcome(
            actionsPerformed: performed,
            actionsRefused: refused,
            frames: frames,
            duration: started.duration(to: .now).seconds,
            signals: signalLog,
            endedBecause: reason,
            metrics: controller.currentMetrics()
        )
        logger.notice("visual", "control session ended", [
            "reason": reason,
            "actions": "\(performed)",
            "refused": "\(refused)",
            "frames": "\(frames)",
        ])
        return outcome
    }

    // MARK: - Doing it

    /// Carry out one action, if the grant allows it.
    private func perform(_ action: ControlAction) async -> Bool {
        guard withinRate() else {
            refused += 1
            return false
        }
        guard permitted(action) else {
            refused += 1
            // Logged every time. A policy repeatedly asking for something outside its grant is
            // either broken or trying, and both are worth seeing.
            logger.warning("visual", "action refused by the grant", [
                "action": action.describedText,
                "grant": grant.describedText,
            ])
            return false
        }

        do {
            switch action {
            case .moveMouse(let point):
                try input.moveMouse(to: point)
            case .click(let point):
                try await input.click(at: point)
            case .pressKey(let key):
                guard let stroke = KeyStroke.parse(key) else { return false }
                try await input.press(stroke)
            case .holdKey(let key):
                guard let stroke = KeyStroke.parse(key) else { return false }
                try await input.holdKey(stroke)
                heldKeys.insert(key)
            case .releaseKey(let key):
                guard let stroke = KeyStroke.parse(key) else { return false }
                try await input.releaseKey(stroke)
                heldKeys.remove(key)
            }
        } catch {
            logger.debug("visual", "action failed", [
                "action": action.describedText, "error": "\(error)",
            ])
            return false
        }

        performed += 1
        recentActions.append(.now)
        return true
    }

    /// Whether the grant permits this action at all.
    func permitted(_ action: ControlAction) -> Bool {
        switch action {
        case .moveMouse(let point):
            return grant.permits(point: point)
        case .click(let point):
            return grant.allowsClicking && grant.permits(point: point)
        case .pressKey(let key), .holdKey(let key), .releaseKey(let key):
            return grant.permits(key: key)
        }
    }

    private func withinRate() -> Bool {
        let now = ContinuousClock.now
        recentActions.removeAll { $0.duration(to: now) > .seconds(1) }
        return recentActions.count < grant.maximumActionsPerSecond
    }

    /// Let go of anything the policy was holding.
    ///
    /// Not optional. A session that ends while holding an arrow key leaves the key held, and the
    /// application keeps receiving it long after the robot has stopped.
    private func releaseHeldKeys() async {
        for key in heldKeys {
            guard let stroke = KeyStroke.parse(key) else { continue }
            try? await input.releaseKey(stroke)
        }
        heldKeys.removeAll()
    }
}
