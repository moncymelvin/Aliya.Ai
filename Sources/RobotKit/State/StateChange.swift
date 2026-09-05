import Foundation

/// A semantic difference between two observations of the world.
///
/// The robot is event-driven: it reacts to *changes*, not to a re-read of everything. These are
/// the events, normalized so that a change learned from an `AXObserver` notification and the same
/// change learned from a diff of two snapshots are indistinguishable downstream.
public enum StateChange: Sendable, Hashable {
    case applicationLaunched(ApplicationID, name: String)
    case applicationTerminated(ApplicationID, name: String)
    case applicationActivated(ApplicationID, name: String)
    case applicationDeactivated(ApplicationID, name: String)
    case applicationHidden(ApplicationID, name: String)
    case applicationUnhidden(ApplicationID, name: String)

    case windowOpened(WindowID, title: String?)
    case windowClosed(WindowID, title: String?)
    case windowFocusChanged(WindowID?, previous: WindowID?)
    case windowTitleChanged(WindowID, title: String?, previous: String?)
    case windowMoved(WindowID, frame: RobotRect?)
    case windowResized(WindowID, frame: RobotRect?)
    case windowMinimized(WindowID)
    case windowDeminiaturized(WindowID)

    /// A sheet, alert or modal dialog appeared. Called out separately from `windowOpened`
    /// because it is an interrupt, not an incidental change.
    case modalPresented(WindowID, title: String?)
    case modalDismissed(WindowID, title: String?)

    case elementAppeared(ElementID, summary: String)
    case elementDisappeared(ElementID, summary: String)
    case elementValueChanged(ElementID, value: ElementValue?, previous: ElementValue?)
    case elementEnabledChanged(ElementID, isEnabled: Bool)
    case elementFocusChanged(ElementID?, previous: ElementID?)
    case elementTitleChanged(ElementID, title: String?, previous: String?)

    case processCompleted(command: String, exitCode: Int32)
    case fileChanged(path: String)
    /// An adapter observed something only it can see (a build finishing, a page navigating).
    case adapterEvent(adapter: String, kind: String, detail: String)

    public var category: String {
        switch self {
        case .applicationLaunched, .applicationTerminated, .applicationActivated,
             .applicationDeactivated, .applicationHidden, .applicationUnhidden:
            return "application"
        case .windowOpened, .windowClosed, .windowFocusChanged, .windowTitleChanged,
             .windowMoved, .windowResized, .windowMinimized, .windowDeminiaturized:
            return "window"
        case .modalPresented, .modalDismissed:
            return "modal"
        case .elementAppeared, .elementDisappeared, .elementValueChanged,
             .elementEnabledChanged, .elementFocusChanged, .elementTitleChanged:
            return "element"
        case .processCompleted:
            return "process"
        case .fileChanged:
            return "file"
        case .adapterEvent:
            return "adapter"
        }
    }

    /// Changes that should interrupt or re-plan a running task.
    public var isSignificant: Bool {
        switch self {
        case .modalPresented, .applicationTerminated, .windowClosed, .applicationLaunched,
             .windowOpened, .applicationActivated, .processCompleted:
            return true
        default:
            return false
        }
    }

    public var describedText: String {
        switch self {
        case .applicationLaunched(_, let name): return "application launched: \(name)"
        case .applicationTerminated(_, let name): return "application terminated: \(name)"
        case .applicationActivated(_, let name): return "application activated: \(name)"
        case .applicationDeactivated(_, let name): return "application deactivated: \(name)"
        case .applicationHidden(_, let name): return "application hidden: \(name)"
        case .applicationUnhidden(_, let name): return "application unhidden: \(name)"
        case .windowOpened(_, let t): return "window opened: \(t ?? "untitled")"
        case .windowClosed(_, let t): return "window closed: \(t ?? "untitled")"
        case .windowFocusChanged(let w, _): return "window focus changed: \(w?.rawValue ?? "none")"
        case .windowTitleChanged(_, let t, let p): return "window title: \(p ?? "nil") -> \(t ?? "nil")"
        case .windowMoved(let w, _): return "window moved: \(w.rawValue)"
        case .windowResized(let w, _): return "window resized: \(w.rawValue)"
        case .windowMinimized(let w): return "window minimized: \(w.rawValue)"
        case .windowDeminiaturized(let w): return "window restored: \(w.rawValue)"
        case .modalPresented(_, let t): return "MODAL presented: \(t ?? "untitled")"
        case .modalDismissed(_, let t): return "modal dismissed: \(t ?? "untitled")"
        case .elementAppeared(_, let s): return "element appeared: \(s)"
        case .elementDisappeared(_, let s): return "element disappeared: \(s)"
        case .elementValueChanged(_, let v, let p):
            return "value: \(p?.stringValue ?? "nil") -> \(v?.stringValue ?? "nil")"
        case .elementEnabledChanged(_, let e): return "element \(e ? "enabled" : "disabled")"
        case .elementFocusChanged(let e, _): return "element focus: \(e?.rawValue ?? "none")"
        case .elementTitleChanged(_, let t, let p): return "element title: \(p ?? "nil") -> \(t ?? "nil")"
        case .processCompleted(let c, let code): return "process completed (\(code)): \(c)"
        case .fileChanged(let p): return "file changed: \(p)"
        case .adapterEvent(let a, let k, let d): return "[\(a)] \(k): \(d)"
        }
    }
}

/// A change plus when it was seen and who saw it.
public struct StateEvent: Sendable, Codable, Hashable {
    public var change: StateChange
    public var timestamp: Date
    public var source: PerceptionSource
    public var generation: UInt64

    public init(change: StateChange, timestamp: Date = Date(), source: PerceptionSource, generation: UInt64 = 0) {
        self.change = change
        self.timestamp = timestamp
        self.source = source
        self.generation = generation
    }
}
