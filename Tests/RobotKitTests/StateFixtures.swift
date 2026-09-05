import Foundation
@testable import RobotKit

/// Hand-built `ComputerState` values for tests.
///
/// The point of keeping the domain core free of platform imports is exactly this: the finder,
/// the state graph, conditions and the reasoning validator can all be tested against a world we
/// construct, with no permission prompt, no running application, and no flakiness.
enum Fixtures {

    static let appID = ApplicationID(bundleIdentifier: "com.example.Onboarding")
    static let windowID = WindowID(application: appID, discriminator: "n1")

    static func element(
        id: String,
        role: ElementRole,
        label: String? = nil,
        value: ElementValue? = nil,
        stableID: String? = nil,
        placeholder: String? = nil,
        help: String? = nil,
        enabled: Bool = true,
        visible: Bool = true,
        focused: Bool = false,
        parent: String? = nil,
        depth: Int = 1,
        pressable: Bool = true,
        frame: RobotRect = RobotRect(x: 0, y: 0, width: 100, height: 30),
        window: WindowID? = windowID,
        application: ApplicationID = appID,
        source: PerceptionSource = .accessibility
    ) -> UIElementNode {
        UIElementNode(
            id: ElementID(rawValue: id),
            stableID: stableID,
            role: role,
            rawRole: "AX\(role)",
            label: label,
            value: value,
            placeholder: placeholder,
            frame: frame,
            isEnabled: enabled,
            isFocused: focused,
            isVisible: visible,
            actions: pressable && role.isActivatable ? [ElementAction(name: "AXPress", kind: .press)] : [],
            parent: parent.map { ElementID(rawValue: $0) },
            applicationID: application,
            windowID: window,
            depth: depth,
            path: ElementPath(steps: [.init(role: "AX\(role)", index: 0)]),
            provenance: Provenance(source: source)
        )
    }

    /// A small onboarding screen: a heading, two buttons, a name field with a separate label,
    /// and a disabled control. Enough shape to exercise every branch of the finder.
    static func onboardingState() -> ComputerState {
        var elements: [UIElementNode] = [
            element(id: "root", role: .window, label: "Welcome", depth: 0, pressable: false,
                    frame: RobotRect(x: 0, y: 0, width: 800, height: 600)),
            element(id: "heading", role: .staticText, label: "Welcome to Example", parent: "root",
                    pressable: false, frame: RobotRect(x: 40, y: 40, width: 300, height: 40)),
            element(id: "continue", role: .button, label: "Continue", parent: "root",
                    frame: RobotRect(x: 600, y: 520, width: 120, height: 32)),
            element(id: "continue-text", role: .staticText, label: "Continue", parent: "root",
                    pressable: false, frame: RobotRect(x: 40, y: 300, width: 90, height: 20)),
            element(id: "back", role: .button, label: "Go Back", parent: "root",
                    frame: RobotRect(x: 460, y: 520, width: 120, height: 32)),
            element(id: "name-label", role: .staticText, label: "Child's name", parent: "root",
                    pressable: false, frame: RobotRect(x: 40, y: 150, width: 120, height: 20)),
            element(id: "name-field", role: .textField, placeholder: "Enter a name", parent: "root",
                    frame: RobotRect(x: 180, y: 150, width: 260, height: 24)),
            element(id: "submit", role: .button, label: "Submit", enabled: false, parent: "root",
                    frame: RobotRect(x: 320, y: 520, width: 120, height: 32)),
            element(id: "save-as", role: .menuItem, label: "Save As\u{2026}", parent: "root",
                    frame: RobotRect(x: 0, y: 0, width: 200, height: 20)),
            element(id: "settings", role: .button, stableID: "settings-button", parent: "root",
                    frame: RobotRect(x: 740, y: 10, width: 40, height: 40)),
        ]

        // Wire children so hierarchy-based rules have something to walk.
        let childIDs = elements.dropFirst().map(\.id)
        elements[0].children = Array(childIDs)

        var state = ComputerState(
            applications: [
                appID: ApplicationNode(
                    id: appID, name: "Onboarding", bundleIdentifier: appID.rawValue,
                    processIdentifier: 4242, isActive: true, windows: [windowID]
                ),
            ],
            windows: [
                windowID: WindowNode(
                    id: windowID, applicationID: appID, title: "Welcome",
                    frame: RobotRect(x: 0, y: 0, width: 800, height: 600),
                    isFocused: true, isMain: true, rootElement: ElementID(rawValue: "root")
                ),
            ],
            frontmostApplication: appID,
            focusedWindow: windowID
        )
        state.elements = Dictionary(uniqueKeysWithValues: elements.map { ($0.id, $0) })
        return state
    }

    /// The same app with a confirmation sheet on top.
    static func stateWithModal() -> ComputerState {
        var state = onboardingState()
        let modalID = WindowID(application: appID, discriminator: "n2")
        state.windows[modalID] = WindowNode(
            id: modalID, applicationID: appID, title: "Are you sure?",
            frame: RobotRect(x: 200, y: 200, width: 400, height: 200),
            isFocused: true, isModal: true, indexInApplication: 1
        )
        let ok = element(id: "modal-ok", role: .button, label: "Continue",
                         frame: RobotRect(x: 480, y: 340, width: 100, height: 30), window: modalID)
        let cancel = element(id: "modal-cancel", role: .button, label: "Cancel",
                             frame: RobotRect(x: 360, y: 340, width: 100, height: 30), window: modalID)
        state.elements[ok.id] = ok
        state.elements[cancel.id] = cancel
        state.focusedWindow = modalID
        return state
    }
}
