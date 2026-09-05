import Foundation
import RobotKit
@testable import RobotIPC

/// Small RobotKit values for protocol tests.
///
/// The protocol layer needs real domain payloads to prove they survive the wire, but it has no
/// business building a whole computer state — these are the smallest values that exercise the
/// encoding.
enum ElementQueryFixture {
    static let continueButton = ElementQuery.parse("continue button")
}

enum NodeFixture {
    static let applicationID = ApplicationID(bundleIdentifier: "com.example.App")
    static let windowID = WindowID(application: applicationID, discriminator: "n1")

    static func element(id: String = "e1", label: String = "Continue") -> UIElementNode {
        UIElementNode(
            id: ElementID(rawValue: id),
            role: .button,
            rawRole: "AXButton",
            label: label,
            frame: RobotRect(x: 10, y: 20, width: 100, height: 30),
            actions: [ElementAction(name: "AXPress", kind: .press)],
            applicationID: applicationID,
            windowID: windowID,
            provenance: Provenance(source: .accessibility, timestamp: Date(timeIntervalSince1970: 1_700_000_000))
        )
    }

    static func state() -> ComputerState {
        var state = ComputerState(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            generation: 42,
            applications: [
                applicationID: ApplicationNode(
                    id: applicationID, name: "App", bundleIdentifier: applicationID.rawValue,
                    processIdentifier: 1234, isActive: true, windows: [windowID]
                ),
            ],
            windows: [
                windowID: WindowNode(id: windowID, applicationID: applicationID, title: "Main", isFocused: true),
            ],
            frontmostApplication: applicationID,
            focusedWindow: windowID
        )
        let node = element()
        state.elements = [node.id: node]
        return state
    }

    static func actionResult(success: Bool = true) -> ActionResult {
        ActionResult(
            intentDescription: "press \"Continue\"",
            success: success,
            error: success ? nil : .elementNotFound(query: "Continue", searched: 12),
            executionMethod: ExecutionMethod(executorID: "accessibility-action", tier: .accessibilityAction, detail: "AXPress"),
            resultingStateChanges: [.windowOpened(windowID, title: "Next")],
            output: .text("done"),
            timestamp: Date(timeIntervalSince1970: 1_700_000_000.5),
            duration: 0.125,
            confidence: 0.97,
            attempts: [ExecutionAttempt(executorID: "application-adapter", tier: .applicationAdapter, succeeded: false,
                                        error: .adapterUnavailable("editor", reason: "not installed"), detail: "", duration: 0.01)],
            riskLevel: .medium
        )
    }
}
