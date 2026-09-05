import Foundation
import RobotKit
import Testing
@testable import RobotDaemon

/// What a scope is allowed to put on the wire.
///
/// `applicationWindows` exists so that "what windows does this app have" does not drag an
/// element tree per window along with it — the difference between a tenth of a second and half
/// a minute on a document-heavy application. If `scoped(to:)` let elements through, every
/// client would silently pay for the tree the scope was created to avoid.
@Suite("Scoping a snapshot")
struct StateScopingTests {

    private var state: ComputerState { StubBackend.sampleState() }

    @Test("Application windows carries the windows and none of the elements")
    func applicationWindowsDropsElements() {
        let scoped = state.scoped(to: .applicationWindows(.bundleIdentifier("com.example.App")))
        #expect(scoped.applications.count == 1)
        #expect(scoped.windows.count == 1)
        #expect(scoped.elements.isEmpty)
        #expect(scoped.focusedElement == nil)
        #expect(scoped.windows.values.allSatisfy { $0.rootElement == nil })
    }

    @Test("The full application scope still carries its elements")
    func applicationScopeKeepsElements() {
        let scoped = state.scoped(to: .application(.bundleIdentifier("com.example.App")))
        #expect(scoped.elements.count == 1)
    }

    @Test("An application that is not running scopes to nothing")
    func unknownApplicationScopesToEmpty() {
        let scoped = state.scoped(to: .applicationWindows(.bundleIdentifier("com.example.Absent")))
        #expect(scoped.applications.isEmpty)
        #expect(scoped.windows.isEmpty)
        #expect(scoped.elements.isEmpty)
    }
}
