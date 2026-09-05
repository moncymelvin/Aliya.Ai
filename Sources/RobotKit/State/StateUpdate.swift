import Foundation

/// An incremental change to push into the state graph.
///
/// Everything here is scoped — one app's windows, one window's subtree, one element's value —
/// because rebuilding the whole world on every observation is exactly what this design is
/// trying to avoid. A full accessibility walk of a large app is expensive; a value-changed
/// notification for one text field is not, and both arrive through this same door.
public enum StateUpdate: Sendable {
    /// Replace the known application set. Applications absent from the list are treated as
    /// terminated.
    case applications([ApplicationNode], frontmost: ApplicationID?)

    /// Replace the window list for one application. Windows absent from the list are closed,
    /// and their elements are evicted with them.
    case windows(application: ApplicationID, windows: [WindowNode])

    /// Replace the element subtree for one window. `nodes` must be a closed set: every
    /// `parent`/`children` reference either resolves inside `nodes` or is the window root.
    case elementTree(window: WindowID, root: ElementID?, nodes: [UIElementNode])

    /// Targeted single-element update, typically from an `AXObserver` notification. Cheap.
    case elementPatch(ElementID, ElementPatch)

    /// Focus moved. Sent on its own because focus changes far more often than structure does.
    case focus(window: WindowID?, element: ElementID?)

    /// Drop an application and everything beneath it.
    case removeApplication(ApplicationID)

    /// Drop a window and its elements.
    case removeWindow(WindowID)

    /// An event with no structural consequence — a completed process, a changed file — that
    /// still belongs in the event stream so waiters and the debug UI see it.
    case externalEvent(StateChange, source: PerceptionSource)
}

/// Fields of an element that can change without the tree changing shape.
public struct ElementPatch: Sendable {
    public var label: String??
    public var value: ElementValue??
    public var isEnabled: Bool?
    public var isFocused: Bool?
    public var isVisible: Bool?
    public var isSelected: Bool??
    public var frame: RobotRect??
    public var provenance: Provenance?

    public init(
        label: String?? = nil,
        value: ElementValue?? = nil,
        isEnabled: Bool? = nil,
        isFocused: Bool? = nil,
        isVisible: Bool? = nil,
        isSelected: Bool?? = nil,
        frame: RobotRect?? = nil,
        provenance: Provenance? = nil
    ) {
        self.label = label
        self.value = value
        self.isEnabled = isEnabled
        self.isFocused = isFocused
        self.isVisible = isVisible
        self.isSelected = isSelected
        self.frame = frame
        self.provenance = provenance
    }
}
