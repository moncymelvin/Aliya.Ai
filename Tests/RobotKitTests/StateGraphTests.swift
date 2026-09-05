import Foundation
import Testing
@testable import RobotKit

@Suite("State graph")
struct StateGraphTests {

    private func node(_ bundle: String, name: String, pid: Int32, active: Bool = false) -> ApplicationNode {
        ApplicationNode(
            id: ApplicationID(bundleIdentifier: bundle), name: name,
            bundleIdentifier: bundle, processIdentifier: pid, isActive: active
        )
    }

    @Test("The first observation is a baseline, not a flood of launch events")
    func firstObservationIsBaseline() async {
        // Otherwise the robot announces that every application on the machine just launched the
        // moment it starts, and launch events are significant enough to make a planner re-plan.
        let graph = StateGraph()
        let changes = await graph.apply(.applications(
            [node("com.a", name: "A", pid: 1), node("com.b", name: "B", pid: 2)],
            frontmost: ApplicationID(bundleIdentifier: "com.a")
        ))
        #expect(changes.isEmpty)
        #expect(await graph.snapshot().applications.count == 2)
        #expect(await graph.snapshot().frontmostApplication?.rawValue == "com.a")
    }

    @Test("A genuinely new application produces a launch event")
    func newApplicationProducesLaunchEvent() async {
        let graph = StateGraph()
        _ = await graph.apply(.applications([node("com.a", name: "A", pid: 1)], frontmost: nil))

        let changes = await graph.apply(.applications(
            [node("com.a", name: "A", pid: 1), node("com.b", name: "B", pid: 2)],
            frontmost: nil
        ))
        #expect(changes.contains { if case .applicationLaunched(_, let name) = $0 { return name == "B" } else { return false } })
    }

    @Test("A disappeared application is reported as terminated and its windows evicted")
    func terminationEvictsWindows() async {
        let graph = StateGraph()
        let a = ApplicationID(bundleIdentifier: "com.a")
        _ = await graph.apply(.applications([node("com.a", name: "A", pid: 1)], frontmost: a))
        _ = await graph.apply(.windows(application: a, windows: [
            WindowNode(id: WindowID(application: a, discriminator: "n1"), applicationID: a, title: "One"),
        ]))
        #expect(await graph.snapshot().windows.count == 1)

        let changes = await graph.apply(.applications([], frontmost: nil))
        #expect(changes.contains { if case .applicationTerminated = $0 { return true } else { return false } })
        #expect(await graph.snapshot().windows.isEmpty)
    }

    @Test("The focused window follows the frontmost application, not whichever app was seen last")
    func focusedWindowFollowsFrontmostApplication() async {
        // Every application reports a focused window of its own — that is what AXFocusedWindow
        // means — so treating each app's answer as the global one makes the robot's idea of the
        // focused window depend on observation order.
        let graph = StateGraph()
        let a = ApplicationID(bundleIdentifier: "com.a")
        let b = ApplicationID(bundleIdentifier: "com.b")
        _ = await graph.apply(.applications(
            [node("com.a", name: "A", pid: 1, active: true), node("com.b", name: "B", pid: 2)],
            frontmost: a
        ))

        let windowA = WindowID(application: a, discriminator: "n1")
        let windowB = WindowID(application: b, discriminator: "n1")
        _ = await graph.apply(.windows(application: a, windows: [
            WindowNode(id: windowA, applicationID: a, title: "A window", isFocused: true, isMain: true),
        ]))
        // B is observed *after* A and also claims a focused window.
        _ = await graph.apply(.windows(application: b, windows: [
            WindowNode(id: windowB, applicationID: b, title: "B window", isFocused: true, isMain: true),
        ]))

        #expect(await graph.snapshot().focusedWindow == windowA)
    }

    @Test("A modal owns focus while it is presented")
    func modalTakesFocus() async {
        let graph = StateGraph()
        let a = ApplicationID(bundleIdentifier: "com.a")
        _ = await graph.apply(.applications([node("com.a", name: "A", pid: 1, active: true)], frontmost: a))

        let main = WindowID(application: a, discriminator: "n1")
        let sheet = WindowID(application: a, discriminator: "n2")
        _ = await graph.apply(.windows(application: a, windows: [
            WindowNode(id: main, applicationID: a, title: "Main", isFocused: true, isMain: true),
        ]))
        let changes = await graph.apply(.windows(application: a, windows: [
            WindowNode(id: main, applicationID: a, title: "Main", isFocused: true, isMain: true),
            WindowNode(id: sheet, applicationID: a, title: "Confirm", isModal: true, indexInApplication: 1),
        ]))

        #expect(changes.contains { if case .modalPresented = $0 { return true } else { return false } })
        #expect(await graph.snapshot().focusedWindow == sheet)
        #expect(await graph.snapshot().hasModalWindow)
    }

    @Test("An element tree diff reports value changes rather than replacing silently")
    func elementDiffReportsValueChange() async {
        let graph = StateGraph()
        var state = Fixtures.onboardingState()
        await graph.replaceState(state)

        var field = state.elements[ElementID(rawValue: "name-field")]!
        field.value = .string("Ada")
        state.elements[field.id] = field

        let changes = await graph.apply(.elementTree(
            window: Fixtures.windowID,
            root: ElementID(rawValue: "root"),
            nodes: Array(state.elements.values)
        ))

        #expect(changes.contains {
            if case .elementValueChanged(let id, let value, _) = $0 {
                return id.rawValue == "name-field" && value?.stringValue == "Ada"
            }
            return false
        })
    }

    @Test("A targeted patch updates one element without touching the rest")
    func elementPatchIsScoped() async {
        let graph = StateGraph()
        await graph.replaceState(Fixtures.onboardingState())
        let before = await graph.snapshot().elements.count

        let changes = await graph.apply(.elementPatch(
            ElementID(rawValue: "submit"),
            ElementPatch(isEnabled: true)
        ))

        #expect(changes.count == 1)
        #expect(await graph.snapshot().elements.count == before)
        #expect(await graph.snapshot().element(ElementID(rawValue: "submit"))?.isEnabled == true)
    }

    @Test("Subscribers receive events as they are applied")
    func subscribersReceiveEvents() async throws {
        let graph = StateGraph()
        _ = await graph.apply(.applications([node("com.a", name: "A", pid: 1)], frontmost: nil))

        let stream = await graph.subscribe()
        let collector = Task { () -> StateEvent? in
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }

        _ = await graph.apply(.applications(
            [node("com.a", name: "A", pid: 1), node("com.b", name: "B", pid: 2)],
            frontmost: nil
        ))

        let event = try #require(await collector.value)
        #expect(event.change.category == "application")
    }

    @Test("The generation counts mutations, not calls")
    func generationCountsMutationsOnly() async {
        // The generation is a client's resume cursor. Advancing it on a refresh that changed
        // nothing — which the 15-second backstop does constantly — would leave a client that has
        // missed nothing looking arbitrarily far behind, and inflate the apparent distance to a
        // gap until replay stops working. Observed doing exactly that against a real daemon.
        let graph = StateGraph()
        let a = ApplicationID(bundleIdentifier: "com.a")
        _ = await graph.apply(.applications([node("com.a", name: "A", pid: 1)], frontmost: a))
        let afterBaseline = await graph.currentGeneration()

        // The same observation again: nothing has changed.
        let repeated = await graph.apply(.applications([node("com.a", name: "A", pid: 1)], frontmost: a))
        #expect(repeated.isEmpty)
        #expect(await graph.currentGeneration() == afterBaseline, "a no-op refresh must not advance the cursor")

        // A real change does advance it, by exactly one.
        _ = await graph.apply(.applications(
            [node("com.a", name: "A", pid: 1), node("com.b", name: "B", pid: 2)], frontmost: a
        ))
        #expect(await graph.currentGeneration() == afterBaseline + 1)
    }

    @Test("Changes from one mutation share a generation and arrive together")
    func mutationsArriveAsOneBatch() async throws {
        // Activating an application yields a deactivation, an activation and a focus change.
        // A consumer deduplicating by generation would keep the first and drop the rest, so the
        // batch stream exists to deliver them as the single mutation they are.
        let graph = StateGraph()
        let a = ApplicationID(bundleIdentifier: "com.a")
        let b = ApplicationID(bundleIdentifier: "com.b")
        _ = await graph.apply(.applications(
            [node("com.a", name: "A", pid: 1, active: true), node("com.b", name: "B", pid: 2)],
            frontmost: a
        ))

        let stream = await graph.subscribeToBatches()
        let collector = Task { () -> [StateEvent]? in
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        try await Task.sleep(for: .milliseconds(20))

        _ = await graph.apply(.applications(
            [node("com.a", name: "A", pid: 1), node("com.b", name: "B", pid: 2, active: true)],
            frontmost: b
        ))

        let batch = try #require(await collector.value)
        #expect(batch.count >= 2, "a switch produces several changes")
        #expect(Set(batch.map(\.generation)).count == 1, "one mutation, one generation")
    }

    @Test("Replay bounds report what can still be delivered")
    func replayBoundsAreReported() async {
        let graph = StateGraph(historyLimit: 3)
        let a = ApplicationID(bundleIdentifier: "com.a")
        _ = await graph.apply(.applications([node("com.a", name: "A", pid: 1)], frontmost: a))

        for index in 2...8 {
            _ = await graph.apply(.applications(
                (1...index).map { node("com.\($0)", name: "A\($0)", pid: Int32($0)) }, frontmost: a
            ))
        }

        let oldest = await graph.oldestRetainedGeneration()
        let current = await graph.currentGeneration()
        #expect(oldest > 1, "early history should have been evicted")
        #expect(oldest <= current)
        // Anything older than the ring is unreplayable, which is what produces a gap.
        #expect(await graph.events(since: 0).count <= 3)
    }

    @Test("Ancestor walking survives a malformed tree with a parent cycle")
    func ancestorWalkIsCycleSafe() {
        // Real accessibility trees are occasionally malformed. An unbounded walk would hang the
        // finder rather than return a wrong answer, which is a much worse failure.
        var state = Fixtures.onboardingState()
        var a = state.elements[ElementID(rawValue: "continue")]!
        var b = state.elements[ElementID(rawValue: "back")]!
        a.parent = b.id
        b.parent = a.id
        state.elements[a.id] = a
        state.elements[b.id] = b

        let ancestors = state.ancestors(of: a.id)
        #expect(ancestors.count <= 2)
    }
}
