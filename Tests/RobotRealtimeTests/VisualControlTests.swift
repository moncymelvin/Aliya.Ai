import Foundation
import Testing
@testable import RobotKit
@testable import RobotRealtime

/// The grant is the whole safety story for a frame-rate loop, so it is tested as such.
@Suite("Visual control grants")
struct VisualControlGrantTests {

    private let grant = VisualControlGrant(
        region: RobotRect(x: 100, y: 100, width: 400, height: 300),
        maximumSeconds: 30,
        maximumActionsPerSecond: 10,
        allowedKeys: ["left", "right", "space"],
        allowsClicking: true,
        describedTarget: "the test window"
    )

    @Test("Input outside the granted region is refused")
    func regionIsABound() {
        // The most important rule here. A visual policy works from coordinates it inferred from
        // pixels, and a mistake in that inference is a click somewhere else on the machine.
        #expect(grant.permits(point: RobotPoint(x: 200, y: 200)))
        #expect(!grant.permits(point: RobotPoint(x: 50, y: 200)))
        #expect(!grant.permits(point: RobotPoint(x: 200, y: 900)))
    }

    @Test("Keys are an allowlist, not a denylist")
    func keysAreAllowlisted() {
        // The set of dangerous chords is not enumerable, and a policy that can press any key can
        // quit the application it is driving.
        #expect(grant.permits(key: "left"))
        #expect(grant.permits(key: "SPACE"), "matching should not be case-sensitive")
        #expect(!grant.permits(key: "q"))
        #expect(!VisualControlGrant(region: .zero).permits(key: "a"), "no keys by default")
    }

    @Test("The bounds are clamped when the grant is built, not when it is used")
    func boundsAreClamped() {
        // A grant is data and can arrive over the wire. Clamping at construction means there is
        // no path — initializer or decoder — that produces one asking for an hour of control.
        let absurd = VisualControlGrant(
            region: .zero, maximumSeconds: 100_000, maximumActionsPerSecond: 10_000
        )
        #expect(absurd.maximumSeconds <= 600)
        #expect(absurd.maximumActionsPerSecond <= 120)
    }

    @Test("A grant decoded from the wire is clamped the same way")
    func decodingIsClamped() throws {
        let json = #"""
        {"region":{"origin":{"x":0,"y":0},"size":{"width":10,"height":10}},
         "maximumSeconds":99999,"maximumActionsPerSecond":9999}
        """#
        let decoded = try JSONDecoder().decode(VisualControlGrant.self, from: Data(json.utf8))
        #expect(decoded.maximumSeconds <= 600)
        #expect(decoded.maximumActionsPerSecond <= 120)
        #expect(decoded.allowedKeys.isEmpty, "keys must be asked for, never assumed")
    }

    @Test("The description says what a person is being asked to allow")
    func descriptionIsAnswerable() {
        // "May I click at 412,318?" sixty times a second is not a question anyone can answer.
        // This is.
        let text = grant.describedText
        #expect(text.contains("the test window"))
        #expect(text.contains("30s"))
        #expect(text.contains("10 actions/s"))
        #expect(text.contains("left,right,space"))
    }
}

@Suite("Control policies")
struct ControlPolicyTests {

    private func world(objects: [TrackedObject], changeRatio: Double = 0) -> RealtimeWorldState {
        RealtimeWorldState(
            frame: FrameInfo(
                sequence: 1, timestamp: Date(),
                region: RobotRect(x: 0, y: 0, width: 800, height: 600),
                pixelWidth: 800, pixelHeight: 600
            ),
            objects: objects,
            changeRatio: changeRatio
        )
    }

    private func object(
        id: Int = 1, kind: String = "luminance:bright",
        x: Double = 100, y: Double = 100,
        velocity: RobotPoint = RobotPoint(x: 0, y: 0), age: Int = 5
    ) -> TrackedObject {
        TrackedObject(
            id: id, kind: kind,
            frame: RobotRect(x: x, y: y, width: 60, height: 60),
            velocity: velocity, age: age
        )
    }

    @Test("With nothing to chase, nothing is done")
    func noTargetNoAction() {
        let policy = ChaseAndClickPolicy()
        #expect(policy.decide(world(objects: [])).isEmpty)
        // A brand-new detection is not yet a target: one frame of a blob is as likely to be noise.
        #expect(policy.decide(world(objects: [object(age: 1)])).isEmpty)
    }

    @Test("A stationary target is clicked in its centre")
    func clicksTheTarget() {
        let policy = ChaseAndClickPolicy()
        let actions = policy.decide(world(objects: [object(x: 200, y: 300)]))
        guard case .click(let point)? = actions.first else {
            Issue.record("expected a click, got \(actions)")
            return
        }
        #expect(point.x == 230)
        #expect(point.y == 330)
    }

    @Test("A moving target is led, because the click lands after the frame was taken")
    func leadsAMovingTarget() {
        // A target crossing at 500 points a second moves a third of its own width between the
        // capture and the click. Aiming where it *is* means clicking where it *was*.
        let policy = ChaseAndClickPolicy(leadSeconds: 0.05)
        let actions = policy.decide(world(objects: [
            object(x: 200, y: 300, velocity: RobotPoint(x: 500, y: 0))
        ]))
        guard case .click(let point)? = actions.first else {
            Issue.record("expected a click, got \(actions)")
            return
        }
        #expect(point.x == 255, "should lead by 25 points")
        #expect(point.y == 330)
    }

    @Test("The cooldown stops one target being clicked repeatedly")
    func cooldown() {
        let policy = ChaseAndClickPolicy(cooldown: .seconds(10))
        let scene = world(objects: [object()])
        #expect(policy.decide(scene).count == 1)
        #expect(policy.decide(scene).isEmpty, "the second frame is inside the cooldown")
    }

    @Test("The biggest candidate wins, because small ones are detector noise")
    func prefersTheLargest() {
        let policy = ChaseAndClickPolicy()
        let big = TrackedObject(
            id: 2, kind: "luminance:bright",
            frame: RobotRect(x: 400, y: 400, width: 200, height: 200), age: 5
        )
        let actions = policy.decide(world(objects: [object(x: 10, y: 10), big]))
        guard case .click(let point)? = actions.first else {
            Issue.record("expected a click")
            return
        }
        #expect(point.x == 500)
    }

    @Test("A scene change is signalled, and not repeatedly")
    func sceneChangeSignal() {
        // These cross out of the fast loop toward something that can think, so they have to be
        // rare by construction: a signal every frame is a frame stream by another name.
        let policy = SceneSignalPolicy(sceneChangeThreshold: 0.3)
        let big = world(objects: [], changeRatio: 0.8)
        #expect(policy.signals(for: big).contains { if case .sceneChanged = $0 { return true } else { return false } })
        #expect(policy.signals(for: big).isEmpty, "the second one is inside the rate limit")
    }

    @Test("A small change is not a scene change")
    func smallChangeIsNotASignal() {
        let policy = SceneSignalPolicy(sceneChangeThreshold: 0.3)
        #expect(policy.signals(for: world(objects: [], changeRatio: 0.05)).isEmpty)
    }

    @Test("A composite runs everything and gathers everything")
    func composite() {
        let chase = ChaseAndClickPolicy()
        let policy = CompositePolicy([chase, SceneSignalPolicy(sceneChangeThreshold: 0.3)])
        let scene = world(objects: [object()], changeRatio: 0.9)
        #expect(policy.decide(scene).count == 1)
        #expect(!policy.signals(for: scene).isEmpty)
    }
}
