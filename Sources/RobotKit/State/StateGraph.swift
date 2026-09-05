import Foundation

/// The single owner of the robot's model of the computer.
///
/// An actor, because perception providers push updates from several threads at once — an
/// `AXObserver` callback on the main run loop, a background tree walk, an adapter's process
/// watcher — and a torn read of the world is the kind of bug that produces a click on the
/// wrong button.
///
/// The graph never rebuilds itself wholesale. Every `apply` is scoped to an application, a
/// window or an element, diffs against what is already known, and emits only the semantic
/// differences.
public actor StateGraph {
    private var state: ComputerState
    private var generation: UInt64 = 0
    /// Whether the graph has ever been populated.
    ///
    /// The first observation is a baseline, not news. Without this the robot reports every
    /// application on the machine as having just launched the moment it starts, which is both
    /// wrong and — because launch events are significant — enough to make an orchestrator
    /// re-plan for no reason.
    private var hasBaseline = false
    /// Applications that were already running when the graph was first populated, and whose
    /// first window list is therefore also baseline rather than news. An application that
    /// launches later is not in this set, so its windows are reported normally.
    private var baselineApplications: Set<ApplicationID> = []
    private var applicationsWithKnownWindows: Set<ApplicationID> = []

    /// Bounded ring of recent events, for the debug surface and for reasoning context.
    private var history: [StateEvent] = []
    private let historyLimit: Int

    private var subscribers: [UUID: AsyncStream<StateEvent>.Continuation] = [:]
    private var batchSubscribers: [UUID: AsyncStream<[StateEvent]>.Continuation] = [:]
    private let logger: RobotLogger

    public init(logger: RobotLogger = .disabled, historyLimit: Int = 500) {
        self.state = ComputerState()
        self.logger = logger
        self.historyLimit = historyLimit
    }

    // MARK: - Reading

    /// An immutable snapshot. Callers hold this while they reason; the graph moves on.
    public func snapshot() -> ComputerState { state }

    public func currentGeneration() -> UInt64 { generation }

    public func recentEvents(limit: Int = 50) -> [StateEvent] {
        Array(history.suffix(limit))
    }

    public func events(since generation: UInt64) -> [StateEvent] {
        history.filter { $0.generation > generation }
    }

    /// The earliest generation still replayable from history.
    ///
    /// A subscriber resuming from before this has missed events that no longer exist, and must
    /// be told so rather than handed a partial replay it would mistake for a complete one.
    /// With an empty history nothing can be replayed, so only future generations are available.
    public func oldestRetainedGeneration() -> UInt64 {
        history.first?.generation ?? (generation &+ 1)
    }

    public func historyCount() -> Int { history.count }

    // MARK: - Subscribing

    /// Stream of state events.
    ///
    /// `.bufferingNewest` on purpose: a slow consumer must never apply back-pressure to
    /// perception. Dropping old UI events is correct — the state graph is the source of truth,
    /// the stream is only a notification channel.
    public func subscribe() -> AsyncStream<StateEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<StateEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(256)
        )
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }

    /// Changes grouped by the mutation that produced them.
    ///
    /// A generation identifies one `apply`, not one change — activating an application yields a
    /// deactivation, an activation and a focus change that all share it. A consumer deduplicating
    /// by generation would therefore keep the first and silently drop the rest, so anything that
    /// tracks a cursor must consume whole mutations rather than individual events.
    public func subscribeToBatches() -> AsyncStream<[StateEvent]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<[StateEvent]>.makeStream(
            bufferingPolicy: .bufferingNewest(256)
        )
        batchSubscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeBatchSubscriber(id) }
        }
        return stream
    }

    private func removeBatchSubscriber(_ id: UUID) {
        batchSubscribers[id] = nil
    }

    // MARK: - Writing

    @discardableResult
    public func apply(_ update: StateUpdate) -> [StateChange] {
        // Tentative: committed only if this update actually changed something.
        //
        // The generation is a client's resume cursor, so it has to count *mutations*. Bumping it
        // on every call would advance it on the backstop's no-op refreshes too, leaving a client
        // that has missed nothing looking arbitrarily far behind — and inflating the apparent
        // distance to a gap.
        let nextGeneration = generation &+ 1
        generation = nextGeneration
        var changes: [StateChange] = []
        var source: PerceptionSource = .accessibility

        switch update {
        case .applications(let apps, let frontmost):
            source = .workspace
            changes = applyApplications(apps, frontmost: frontmost)

        case .windows(let appID, let windows):
            changes = applyWindows(appID: appID, windows: windows)

        case .elementTree(let windowID, let root, let nodes):
            changes = applyElementTree(windowID: windowID, root: root, nodes: nodes)

        case .elementPatch(let id, let patch):
            changes = applyElementPatch(id: id, patch: patch)

        case .focus(let windowID, let elementID):
            changes = applyFocus(window: windowID, element: elementID)

        case .removeApplication(let appID):
            source = .workspace
            changes = removeApplication(appID)

        case .removeWindow(let windowID):
            changes = removeWindow(windowID)

        case .externalEvent(let change, let eventSource):
            source = eventSource
            changes = [change]
        }

        state.timestamp = Date()

        guard !changes.isEmpty else {
            // Nothing happened: roll the generation back so it stays a mutation counter.
            generation = nextGeneration &- 1
            return []
        }
        state.generation = generation
        publish(changes, source: source)
        return changes
    }

    private func publish(_ changes: [StateChange], source: PerceptionSource) {
        let now = Date()
        var batch: [StateEvent] = []
        batch.reserveCapacity(changes.count)

        for change in changes {
            let event = StateEvent(change: change, timestamp: now, source: source, generation: generation)
            history.append(event)
            batch.append(event)
            for continuation in subscribers.values {
                continuation.yield(event)
            }
            logger.debug("state", change.describedText, ["source": source.name, "gen": "\(generation)"])
        }

        for continuation in batchSubscribers.values {
            continuation.yield(batch)
        }
        if history.count > historyLimit {
            history.removeFirst(history.count - historyLimit)
        }
    }

    // MARK: - Applications

    private func applyApplications(_ apps: [ApplicationNode], frontmost: ApplicationID?) -> [StateChange] {
        var changes: [StateChange] = []
        let incoming = Dictionary(apps.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let isBaseline = !hasBaseline
        hasBaseline = true
        if isBaseline { baselineApplications = Set(incoming.keys) }

        for (id, existing) in state.applications where incoming[id] == nil {
            changes.append(.applicationTerminated(id, name: existing.name))
            purgeApplication(id)
        }

        for app in apps {
            if let existing = state.applications[app.id] {
                // Windows are owned by `applyWindows`, not by the application list. Carry them
                // forward, or an app-list refresh would silently forget every open window.
                var merged = app
                merged.windows = existing.windows
                state.applications[app.id] = merged

                if existing.state != app.state, app.state == .hidden {
                    changes.append(.applicationHidden(app.id, name: app.name))
                } else if existing.state == .hidden, app.state != .hidden {
                    changes.append(.applicationUnhidden(app.id, name: app.name))
                }
            } else {
                state.applications[app.id] = app
                if !isBaseline {
                    changes.append(.applicationLaunched(app.id, name: app.name))
                }
            }
        }

        if state.frontmostApplication != frontmost {
            if let previous = state.frontmostApplication, let node = state.applications[previous] {
                changes.append(.applicationDeactivated(previous, name: node.name))
                state.applications[previous]?.isActive = false
            }
            state.frontmostApplication = frontmost
            if let frontmost, let node = state.applications[frontmost] {
                state.applications[frontmost]?.isActive = true
                if !isBaseline {
                    changes.append(.applicationActivated(frontmost, name: node.name))
                }
            }
            // Keyboard focus follows the frontmost application, so the system-wide focused
            // window has to be recomputed whenever the front app changes.
            recomputeFocusedWindow(into: &changes)
        }

        return changes
    }

    /// The focused window, system-wide.
    ///
    /// Every running application reports a focused window of its own — that is what
    /// `AXFocusedWindow` means — so "the focused window" is only meaningful relative to the
    /// application that is in front. Treating each app's answer as the global one makes the
    /// robot's idea of the focused window depend on which app happened to be observed last.
    private func recomputeFocusedWindow(into changes: inout [StateChange]) {
        guard let frontmost = state.frontmostApplication else {
            if state.focusedWindow != nil {
                changes.append(.windowFocusChanged(nil, previous: state.focusedWindow))
                state.focusedWindow = nil
            }
            return
        }

        let candidates = state.windows.values.filter { $0.applicationID == frontmost && $0.isVisible }
        // A modal owns focus while it is up, whatever the app says about its main window.
        let focused = candidates.first { $0.isModal }
            ?? candidates.first { $0.isFocused }
            ?? candidates.first { $0.isMain }

        guard state.focusedWindow != focused?.id else { return }
        changes.append(.windowFocusChanged(focused?.id, previous: state.focusedWindow))
        if let previous = state.focusedWindow { state.windows[previous]?.isFocused = false }
        state.focusedWindow = focused?.id
    }

    private func removeApplication(_ id: ApplicationID) -> [StateChange] {
        guard let app = state.applications[id] else { return [] }
        purgeApplication(id)
        return [.applicationTerminated(id, name: app.name)]
    }

    private func purgeApplication(_ id: ApplicationID) {
        for window in state.windows.values where window.applicationID == id {
            state.elements = state.elements.filter { $0.value.windowID != window.id }
            state.windows[window.id] = nil
            if state.focusedWindow == window.id { state.focusedWindow = nil }
        }
        state.elements = state.elements.filter { $0.value.applicationID != id }
        state.applications[id] = nil
        if state.frontmostApplication == id { state.frontmostApplication = nil }
    }

    // MARK: - Windows

    private func applyWindows(appID: ApplicationID, windows: [WindowNode]) -> [StateChange] {
        var changes: [StateChange] = []
        let isBaseline = baselineApplications.contains(appID)
            && applicationsWithKnownWindows.insert(appID).inserted
        let incoming = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let existingIDs = Set(state.windows.values.filter { $0.applicationID == appID }.map(\.id))

        for id in existingIDs where incoming[id] == nil {
            let closed = state.windows[id]
            changes.append(closed?.isModal == true
                ? .modalDismissed(id, title: closed?.title)
                : .windowClosed(id, title: closed?.title))
            evictWindow(id)
        }

        for window in windows {
            if let existing = state.windows[window.id] {
                var merged = window
                // Element trees are owned by `applyElementTree`; don't drop one because a
                // window-list refresh didn't happen to carry it.
                merged.rootElement = window.rootElement ?? existing.rootElement
                state.windows[window.id] = merged

                if existing.title != window.title {
                    changes.append(.windowTitleChanged(window.id, title: window.title, previous: existing.title))
                }
                if let old = existing.frame, let new = window.frame, old != new {
                    if old.size != new.size {
                        changes.append(.windowResized(window.id, frame: new))
                    } else {
                        changes.append(.windowMoved(window.id, frame: new))
                    }
                }
                if !existing.isMinimized, window.isMinimized {
                    changes.append(.windowMinimized(window.id))
                } else if existing.isMinimized, !window.isMinimized {
                    changes.append(.windowDeminiaturized(window.id))
                }
            } else {
                state.windows[window.id] = window
                if !isBaseline {
                    changes.append(window.isModal
                        ? .modalPresented(window.id, title: window.title)
                        : .windowOpened(window.id, title: window.title))
                }
            }
        }

        state.applications[appID]?.windows = windows.map(\.id)
        recomputeFocusedWindow(into: &changes)
        return changes
    }

    private func removeWindow(_ id: WindowID) -> [StateChange] {
        guard let window = state.windows[id] else { return [] }
        evictWindow(id)
        return [window.isModal ? .modalDismissed(id, title: window.title) : .windowClosed(id, title: window.title)]
    }

    private func evictWindow(_ id: WindowID) {
        state.elements = state.elements.filter { $0.value.windowID != id }
        if let appID = state.windows[id]?.applicationID {
            state.applications[appID]?.windows.removeAll { $0 == id }
        }
        state.windows[id] = nil
        if state.focusedWindow == id { state.focusedWindow = nil }
    }

    // MARK: - Elements

    private func applyElementTree(windowID: WindowID, root: ElementID?, nodes: [UIElementNode]) -> [StateChange] {
        var changes: [StateChange] = []
        let incoming = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let existing = state.elements.filter { $0.value.windowID == windowID }

        for (id, node) in existing where incoming[id] == nil {
            changes.append(.elementDisappeared(id, summary: node.compactDescription))
            state.elements[id] = nil
            if state.focusedElement == id { state.focusedElement = nil }
        }

        for node in nodes {
            if let previous = existing[node.id] {
                if previous.value != node.value {
                    changes.append(.elementValueChanged(node.id, value: node.value, previous: previous.value))
                }
                if previous.isEnabled != node.isEnabled {
                    changes.append(.elementEnabledChanged(node.id, isEnabled: node.isEnabled))
                }
                if previous.label != node.label {
                    changes.append(.elementTitleChanged(node.id, title: node.label, previous: previous.label))
                }
            } else {
                changes.append(.elementAppeared(node.id, summary: node.compactDescription))
            }
            state.elements[node.id] = node
        }

        state.windows[windowID]?.rootElement = root

        if let focused = nodes.first(where: { $0.isFocused })?.id, state.focusedElement != focused {
            changes.append(.elementFocusChanged(focused, previous: state.focusedElement))
            state.focusedElement = focused
        }

        return changes
    }

    private func applyElementPatch(id: ElementID, patch: ElementPatch) -> [StateChange] {
        guard var node = state.elements[id] else { return [] }
        var changes: [StateChange] = []

        if let newLabel = patch.label, newLabel != node.label {
            changes.append(.elementTitleChanged(id, title: newLabel, previous: node.label))
            node.label = newLabel
        }
        if let newValue = patch.value, newValue != node.value {
            changes.append(.elementValueChanged(id, value: newValue, previous: node.value))
            node.value = newValue
        }
        if let enabled = patch.isEnabled, enabled != node.isEnabled {
            changes.append(.elementEnabledChanged(id, isEnabled: enabled))
            node.isEnabled = enabled
        }
        if let focused = patch.isFocused, focused != node.isFocused {
            node.isFocused = focused
            if focused {
                changes.append(.elementFocusChanged(id, previous: state.focusedElement))
                if let previous = state.focusedElement, previous != id {
                    state.elements[previous]?.isFocused = false
                }
                state.focusedElement = id
            } else if state.focusedElement == id {
                state.focusedElement = nil
            }
        }
        if let visible = patch.isVisible { node.isVisible = visible }
        if let selected = patch.isSelected { node.isSelected = selected }
        if let frame = patch.frame { node.frame = frame }
        if let provenance = patch.provenance { node.provenance = provenance }

        state.elements[id] = node
        return changes
    }

    private func applyFocus(window: WindowID?, element: ElementID?) -> [StateChange] {
        var changes: [StateChange] = []
        if state.focusedWindow != window {
            changes.append(.windowFocusChanged(window, previous: state.focusedWindow))
            if let previous = state.focusedWindow { state.windows[previous]?.isFocused = false }
            state.focusedWindow = window
            if let window { state.windows[window]?.isFocused = true }
        }
        if state.focusedElement != element {
            changes.append(.elementFocusChanged(element, previous: state.focusedElement))
            if let previous = state.focusedElement { state.elements[previous]?.isFocused = false }
            state.focusedElement = element
            if let element { state.elements[element]?.isFocused = true }
        }
        return changes
    }

    // MARK: - Testing / bootstrap

    /// Install a complete state directly. Only for tests and for restoring a captured snapshot;
    /// production paths go through `apply`.
    public func replaceState(_ newState: ComputerState) {
        generation &+= 1
        state = newState
        state.generation = generation
        hasBaseline = true
        baselineApplications = Set(newState.applications.keys)
        applicationsWithKnownWindows = Set(newState.windows.values.map(\.applicationID))
    }
}
