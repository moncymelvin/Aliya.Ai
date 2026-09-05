import Foundation

/// A predicate over the world, expressed in the same semantic vocabulary as everything else.
///
/// Fully `Codable` and closure-free by design: conditions are persisted inside skills and are
/// returned by the reasoning gateway, and neither of those can carry a Swift closure. It also
/// means every condition the robot will ever evaluate is inspectable before it runs — which is
/// what allows a plan proposed by an external model to be validated rather than trusted.
public indirect enum StateCondition: Sendable, Hashable {
    case applicationRunning(ApplicationSelector)
    case applicationNotRunning(ApplicationSelector)
    case applicationFrontmost(ApplicationSelector)

    case windowExists(titleContains: String)
    case windowFocused(titleContains: String)
    case noModalPresented

    case elementExists(ElementQuery)
    case elementNotExists(ElementQuery)
    case elementEnabled(ElementQuery)
    case elementFocused(ElementQuery)
    case elementValueEquals(ElementQuery, String)
    case elementValueContains(ElementQuery, String)

    case all([StateCondition])
    case any([StateCondition])
    case not(StateCondition)
    /// Always true. Useful as a skill's "no precondition" without special-casing an optional.
    case always

    public func evaluate(against state: ComputerState, finder: SemanticElementFinder) -> Bool {
        switch self {
        case .applicationRunning(let selector):
            guard let app = state.findApplication(matching: selector) else { return false }
            return app.state != .terminated

        case .applicationNotRunning(let selector):
            guard let app = state.findApplication(matching: selector) else { return true }
            return app.state == .terminated

        case .applicationFrontmost(let selector):
            guard let app = state.findApplication(matching: selector) else { return false }
            return state.frontmostApplication == app.id

        case .windowExists(let needle):
            return state.windows.values.contains {
                ($0.title ?? "").localizedCaseInsensitiveContains(needle)
            }

        case .windowFocused(let needle):
            guard let focused = state.focusedWindowNode else { return false }
            return (focused.title ?? "").localizedCaseInsensitiveContains(needle)

        case .noModalPresented:
            return !state.hasModalWindow

        case .elementExists(let query):
            return finder.findOne(query, in: state) != nil

        case .elementNotExists(let query):
            return finder.findOne(query, in: state) == nil

        case .elementEnabled(let query):
            var relaxed = query
            // Ask the finder for the element regardless of enablement, then inspect it — the
            // question is "is it enabled", so filtering disabled candidates out first would
            // make the condition unanswerable rather than false.
            relaxed.requireEnabled = false
            guard let match = finder.findOne(relaxed, in: state) else { return false }
            return match.element.isEnabled

        case .elementFocused(let query):
            guard let match = finder.findOne(query, in: state) else { return false }
            return match.element.isFocused

        case .elementValueEquals(let query, let expected):
            guard let match = finder.findOne(query, in: state) else { return false }
            return match.element.value?.stringValue == expected

        case .elementValueContains(let query, let needle):
            guard let match = finder.findOne(query, in: state) else { return false }
            return (match.element.value?.stringValue ?? "").localizedCaseInsensitiveContains(needle)

        case .all(let conditions):
            return conditions.allSatisfy { $0.evaluate(against: state, finder: finder) }

        case .any(let conditions):
            return conditions.contains { $0.evaluate(against: state, finder: finder) }

        case .not(let condition):
            return !condition.evaluate(against: state, finder: finder)

        case .always:
            return true
        }
    }

    /// Whether answering this needs the application and window list.
    ///
    /// Verification asks the world a question, and the scope of the observation has to match the
    /// question: a freshly launched application does not appear in a frontmost-window refresh, so
    /// checking `applicationRunning` against one would say "no" about an application that is very
    /// much running. This is what tells the observer what to go and look at.
    public var requiresApplicationsAndWindows: Bool {
        switch self {
        case .applicationRunning, .applicationNotRunning, .applicationFrontmost,
             .windowExists, .windowFocused, .noModalPresented:
            return true
        case .elementExists, .elementNotExists, .elementEnabled, .elementFocused,
             .elementValueEquals, .elementValueContains, .always:
            return false
        case .all(let conditions), .any(let conditions):
            return conditions.contains(where: \.requiresApplicationsAndWindows)
        case .not(let condition):
            return condition.requiresApplicationsAndWindows
        }
    }

    /// Whether answering this needs element trees.
    public var requiresElements: Bool {
        switch self {
        case .elementExists, .elementNotExists, .elementEnabled, .elementFocused,
             .elementValueEquals, .elementValueContains:
            return true
        case .applicationRunning, .applicationNotRunning, .applicationFrontmost,
             .windowExists, .windowFocused, .noModalPresented, .always:
            return false
        case .all(let conditions), .any(let conditions):
            return conditions.contains(where: \.requiresElements)
        case .not(let condition):
            return condition.requiresElements
        }
    }

    public var describedText: String {
        switch self {
        case .applicationRunning(let s): return "app running: \(s)"
        case .applicationNotRunning(let s): return "app not running: \(s)"
        case .applicationFrontmost(let s): return "app frontmost: \(s)"
        case .windowExists(let t): return "window exists containing \"\(t)\""
        case .windowFocused(let t): return "window focused containing \"\(t)\""
        case .noModalPresented: return "no modal presented"
        case .elementExists(let q): return "element exists: \(q.describedText)"
        case .elementNotExists(let q): return "element absent: \(q.describedText)"
        case .elementEnabled(let q): return "element enabled: \(q.describedText)"
        case .elementFocused(let q): return "element focused: \(q.describedText)"
        case .elementValueEquals(let q, let v): return "\(q.describedText) == \"\(v)\""
        case .elementValueContains(let q, let v): return "\(q.describedText) contains \"\(v)\""
        case .all(let c): return "all(\(c.map(\.describedText).joined(separator: ", ")))"
        case .any(let c): return "any(\(c.map(\.describedText).joined(separator: ", ")))"
        case .not(let c): return "not(\(c.describedText))"
        case .always: return "always"
        }
    }
}
