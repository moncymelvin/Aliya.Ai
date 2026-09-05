import AppKit
import ApplicationServices
import Foundation
import RobotKit

/// Reads the computer through the macOS Accessibility API and normalizes it into the state graph.
///
/// This is the robot's primary sense. It is deliberately the *only* place in the system that
/// knows what an `AXUIElement` is: everything it produces is plain `Sendable` domain values.
///
/// An actor, because tree walks are slow (thousands of synchronous IPC calls into the target
/// app) and must never run on the main thread, while the element index they maintain is shared
/// mutable state that the action layer reads concurrently.
public actor AccessibilityPerceptionProvider: PerceptionProvider {

    public struct Configuration: Sendable {
        /// How deep to walk a window's tree.
        ///
        /// Real UI is rarely deeper than ~20 levels; web content inside a `WKWebView` can be
        /// much deeper, and walking all of it costs seconds for nodes no one will act on.
        public var maximumDepth: Int
        /// Hard cap on nodes captured per window.
        public var maximumElementsPerWindow: Int
        /// Cap on children read from any single container, so a 50,000-row table cannot stall
        /// an observation.
        public var maximumChildrenPerElement: Int
        /// Per-call AX timeout. Low on purpose: a hung app should cost milliseconds, not seconds.
        public var messagingTimeout: Float
        /// Per-call AX timeout for the background applications in a full sweep.
        ///
        /// Shorter than `messagingTimeout`, because a sweep is a breadth-first heartbeat over
        /// every running application and one unresponsive app must not set the floor for all of
        /// them. The frontmost application is exempt — it is the one the user is looking at, so
        /// it always gets the full timeout. Applications that miss the deadline keep their last
        /// known window list, whose provenance timestamp already says how old it is.
        public var bulkMessagingTimeout: Float
        /// Wall-clock ceiling for the element-tree walking in one observation.
        ///
        /// Some applications answer accessibility in microseconds and some in a hundred
        /// milliseconds *per element* — System Settings is the worst offender on this machine.
        /// Without a ceiling, one such window makes "find something on screen" take twenty
        /// seconds. The walk is breadth-first, so what a truncated read keeps is the shallow,
        /// control-bearing part of the window, and the truncation is logged rather than implied.
        ///
        /// The budget belongs to the whole observation, not to each window: an application with
        /// six windows must not cost six times the ceiling. Windows are walked focused-first, so
        /// the budget is spent on the window the caller is most likely to mean.
        public var maximumWalkDuration: Duration
        /// How long a captured element tree may be reused before it must be walked again.
        ///
        /// Short on purpose: this exists to stop a burst of observations of the same window
        /// from paying for the same walk several times over, not to keep a picture of the UI
        /// around. Any accessibility notification for the window drops it immediately.
        public var treeCacheLifetime: Duration
        /// Retry a window whose tree came back suspiciously empty after asking the app to turn
        /// on full accessibility. See `enableEnhancedAccessibility`.
        public var probeForDisabledAccessibility: Bool

        public init(
            maximumDepth: Int = 24,
            maximumElementsPerWindow: Int = 1500,
            maximumChildrenPerElement: Int = 200,
            messagingTimeout: Float = 1.5,
            bulkMessagingTimeout: Float = 0.4,
            maximumWalkDuration: Duration = .milliseconds(1500),
            treeCacheLifetime: Duration = .milliseconds(750),
            probeForDisabledAccessibility: Bool = true
        ) {
            self.maximumDepth = maximumDepth
            self.maximumElementsPerWindow = maximumElementsPerWindow
            self.maximumChildrenPerElement = maximumChildrenPerElement
            self.messagingTimeout = messagingTimeout
            self.bulkMessagingTimeout = bulkMessagingTimeout
            self.maximumWalkDuration = maximumWalkDuration
            self.treeCacheLifetime = treeCacheLifetime
            self.probeForDisabledAccessibility = probeForDisabledAccessibility
        }
    }

    /// A live handle plus everything needed to find the element again once the handle dies.
    private struct IndexEntry {
        var element: AXElement
        var path: ElementPath
        var windowID: WindowID
        var applicationID: ApplicationID
        var role: String
        var capturedAt: Date
    }

    public nonisolated let identifier = "accessibility"
    public nonisolated let source: PerceptionSource = .accessibility

    private let logger: RobotLogger
    private let permissions: PermissionManager
    private var configuration: Configuration

    private var applicationElements: [ApplicationID: AXElement] = [:]
    private var windowElements: [WindowID: AXElement] = [:]
    private var elementIndex: [ElementID: IndexEntry] = [:]
    /// Apps we have already asked to switch on full accessibility, so we ask at most once.
    private var enhancedAccessibilityAttempted: Set<ApplicationID> = []
    /// Which applications answered accessibility on the last full sweep.
    ///
    /// Remembered so the cheap paths can report it without spending a round trip per app
    /// re-establishing what a sweep already learned.
    private var accessibilityResponsive: [ApplicationID: Bool] = [:]
    /// The last window list successfully read for each application.
    ///
    /// Serves a sweep in which the application missed its deadline. The nodes keep their
    /// original `Provenance`, so a consumer sees genuinely old data as old rather than as a
    /// fresh observation — and an application that is merely slow does not blink out of the
    /// state graph and back every heartbeat.
    private var windowCache: [ApplicationID: [WindowNode]] = [:]

    /// A window's last element tree, with the moment it was captured.
    private struct CachedTree {
        var nodes: [UIElementNode]
        var capturedAt: ContinuousClock.Instant
        var wasTruncated: Bool
    }
    /// Element trees held only long enough to absorb a burst of observations of the same window.
    /// Dropped on any accessibility notification for the window — see `invalidateTree(for:)`.
    private var treeCache: [WindowID: CachedTree] = [:]

    public init(
        configuration: Configuration = Configuration(),
        logger: RobotLogger = .disabled,
        permissions: PermissionManager = PermissionManager()
    ) {
        self.configuration = configuration
        self.logger = logger
        self.permissions = permissions
    }

    public nonisolated func capabilities() -> PerceptionCapabilities {
        PerceptionCapabilities(
            observesApplications: true,
            observesWindows: true,
            observesElementTree: true,
            observesText: true,
            supportsSubscription: true,
            requiredPermissions: [.accessibility],
            observationCost: .expensive
        )
    }

    public func isAvailable() async -> Bool {
        permissions.hasMinimumPermissions
    }

    public func updateConfiguration(_ configuration: Configuration) {
        self.configuration = configuration
    }

    // MARK: - Observation

    public func observe(_ scope: ObserveScope) async throws -> [StateUpdate] {
        try permissions.requireAccessibility()

        // One budget for the whole observation. See `Configuration.maximumWalkDuration`.
        let deadline = ContinuousClock.now + configuration.maximumWalkDuration

        switch scope {
        case .applicationsAndWindows:
            return await observeApplicationsAndWindows()

        case .frontmostWindow:
            guard let info = WorkspaceReader.frontmostApplication() else { return [] }
            // Only the application actually in front. Sweeping all thirty first — which this
            // used to do — cost seconds of accessibility IPC to answer a question about one
            // window. The application list still refreshes, but from NSWorkspace, which needs
            // no accessibility and no round trips.
            var updates: [StateUpdate] = [applicationListUpdate()]
            let windows = readWindows(for: info)
            updates.append(.windows(application: info.applicationID, windows: windows))
            if let focused = windows.first(where: { $0.isFocused && $0.isVisible })
                ?? windows.first(where: { $0.isMain && $0.isVisible })
                ?? windows.first(where: { $0.isVisible }) {
                updates.append(contentsOf: observeWindowTree(focused, application: info, deadline: deadline))
            }
            return updates

        case .applicationWindows(let selector):
            guard let info = WorkspaceReader.application(matching: selector) else {
                throw RobotError.applicationNotFound(selector.description)
            }
            return [
                applicationListUpdate(),
                .windows(application: info.applicationID, windows: readWindows(for: info))
            ]

        case .application(let selector):
            guard let info = WorkspaceReader.application(matching: selector) else {
                throw RobotError.applicationNotFound(selector.description)
            }
            var updates: [StateUpdate] = [applicationListUpdate()]
            let windows = readWindows(for: info)
            updates.append(.windows(application: info.applicationID, windows: windows))
            // Focused first, then main, then the rest: the shared budget should be spent on the
            // window the caller most likely meant, not on whichever one the app listed first.
            let ordered = windows
                .filter { $0.isVisible && !$0.isMinimized }
                .sorted { left, right in
                    (left.isFocused ? 0 : left.isMain ? 1 : 2) < (right.isFocused ? 0 : right.isMain ? 1 : 2)
                }
            for window in ordered {
                // Checked between windows as well as inside the walk: an application with six
                // windows must not cost six budgets, and a slow one has already spent it.
                guard ContinuousClock.now < deadline else {
                    logger.notice("perception", "observation deadline reached before all windows", [
                        "app": info.localizedName,
                        "read": "\(updates.count - 2)",
                        "windows": "\(ordered.count)",
                    ])
                    break
                }
                updates.append(contentsOf: observeWindowTree(window, application: info, deadline: deadline))
            }
            return updates

        case .window(let windowID):
            guard let node = knownWindowNode(windowID),
                  let info = WorkspaceReader.application(matching: applicationSelector(for: node.applicationID)) else {
                throw RobotError.windowNotFound(windowID.rawValue)
            }
            return observeWindowTree(node, application: info, deadline: deadline)
        }
    }

    /// Re-read one application's window list, without touching element trees.
    ///
    /// The cheap response to a window-level notification. Re-observing everything because one
    /// window moved is exactly the polling behaviour the event path exists to replace.
    public func observeWindows(processIdentifier pid: pid_t) throws -> [StateUpdate] {
        try permissions.requireAccessibility()
        guard let info = WorkspaceReader.application(matching: .processIdentifier(pid)) else {
            return [.removeApplication(ApplicationID(processIdentifier: pid))]
        }
        return [.windows(application: info.applicationID, windows: readWindows(for: info))]
    }

    /// Targeted re-read of one element, identified by its live handle.
    public func patchUpdate(for element: AXElement) -> StateUpdate? {
        guard let (id, patch) = patch(for: element) else { return nil }
        return .elementPatch(id, patch)
    }

    /// The application list, from NSWorkspace alone.
    ///
    /// No accessibility calls at all, so it costs microseconds. Used by the scoped observations,
    /// which need the roster to be current but have no reason to re-read every application's
    /// windows to get it.
    private func applicationListUpdate() -> StateUpdate {
        let running = WorkspaceReader.runningApplications(regularOnly: true)
        let frontmost = WorkspaceReader.frontmostApplication()?.applicationID
        let nodes = running.map { info -> ApplicationNode in
            var node = info.toNode(supportsAccessibility: accessibilityResponsive[info.applicationID] ?? true)
            node.isActive = (node.id == frontmost)
            return node
        }
        return .applications(nodes, frontmost: frontmost)
    }

    /// Applications and their window lists — no element trees.
    ///
    /// The heartbeat. Every application is read concurrently: they are separate processes, and
    /// a call into Finder has nothing to wait for behind a call into Xcode. Serially this took
    /// several seconds on a busy machine, and it ran on every observation.
    private func observeApplicationsAndWindows() async -> [StateUpdate] {
        let running = WorkspaceReader.runningApplications(regularOnly: true)
        let frontmost = WorkspaceReader.frontmostApplication()?.applicationID
        let fullTimeout = configuration.messagingTimeout
        let bulkTimeout = configuration.bulkMessagingTimeout

        // Element handles are resolved on the actor; the reads themselves are not.
        let work = running.map { info -> (SystemApplicationInfo, AXElement, Float) in
            (info, applicationElement(for: info),
             info.applicationID == frontmost ? fullTimeout : bulkTimeout)
        }

        struct Reading: Sendable {
            let info: SystemApplicationInfo
            let responded: Bool
            let windows: [WindowNode]
            let elements: [WindowHandle]
        }

        let readings: [Reading] = await AXConcurrency.map(work) { item in
            let (info, element, timeout) = item
            AXBridge.setMessagingTimeout(element, seconds: timeout)
            // An application that will not answer for its role has accessibility switched off,
            // is hung, or is simply slower than this sweep's deadline. Either way there is
            // nothing to read from it right now.
            guard AXBridge.isAlive(element) else {
                return Reading(info: info, responded: false, windows: [], elements: [])
            }
            let read = Self.readWindowSnapshot(appElement: element, applicationID: info.applicationID)
            return Reading(info: info, responded: read.responded,
                           windows: read.windows, elements: read.elements)
        }

        var nodes: [ApplicationNode] = []
        var updates: [StateUpdate] = []
        nodes.reserveCapacity(readings.count)

        for reading in readings {
            let applicationID = reading.info.applicationID
            let windows: [WindowNode]
            let respondsAX: Bool

            if reading.responded {
                windows = reading.windows
                respondsAX = true
                windowCache[applicationID] = reading.windows
                for handle in reading.elements { windowElements[handle.id] = handle.element }
            } else if let cached = windowCache[applicationID] {
                // Missed the deadline, but it answered before: report what we last saw rather
                // than claiming the application lost its windows. The nodes carry their original
                // timestamps, so staleness is visible instead of implied.
                windows = cached
                respondsAX = accessibilityResponsive[applicationID] ?? true
            } else {
                windows = []
                respondsAX = false
            }

            accessibilityResponsive[applicationID] = respondsAX
            var node = reading.info.toNode(supportsAccessibility: respondsAX)
            node.isActive = (node.id == frontmost)
            node.windows = windows.map(\.id)
            nodes.append(node)
            updates.append(.windows(application: node.id, windows: windows))
        }

        // The application list has to be applied before the per-application window updates, or
        // the graph would attach windows to applications it has not heard of yet.
        updates.insert(.applications(nodes, frontmost: frontmost), at: 0)
        return updates
    }

    private func observeWindowTree(
        _ window: WindowNode,
        application info: SystemApplicationInfo,
        deadline: ContinuousClock.Instant
    ) -> [StateUpdate] {
        guard let windowElement = windowElements[window.id] else { return [] }

        if let cached = treeCache[window.id],
           cached.capturedAt.duration(to: .now) < configuration.treeCacheLifetime {
            return [.elementTree(window: window.id, root: cached.nodes.first?.id, nodes: cached.nodes)]
        }

        var nodes = walkTree(
            root: windowElement,
            windowID: window.id,
            applicationID: info.applicationID,
            deadline: deadline
        )
        var truncated = lastWalkWasTruncated

        // An "empty" window is the signature of an app that ships accessibility switched off —
        // Electron apps do this by default, and Chrome only builds its full tree on demand.
        // Both respond to a request, so ask once and re-walk rather than reporting a blank UI.
        //
        // An app that did not answer at all is a different case, and re-walking it only buys a
        // second helping of timeouts: `isAlive` separates the two.
        //
        // A walk that ran out of time is also not evidence of a disabled tree — it is evidence
        // of a slow one, and walking it a second time only spends the budget twice.
        if configuration.probeForDisabledAccessibility,
           nodes.count <= 2,
           !truncated,
           !enhancedAccessibilityAttempted.contains(info.applicationID),
           AXBridge.isAlive(windowElement) {
            enhancedAccessibilityAttempted.insert(info.applicationID)
            if enableEnhancedAccessibility(for: info) {
                logger.notice("perception", "requested enhanced accessibility, re-reading window", [
                    "app": info.localizedName,
                    "window": window.title ?? "untitled",
                ])
                nodes = walkTree(
                    root: windowElement,
                    windowID: window.id,
                    applicationID: info.applicationID,
                    deadline: deadline
                )
                truncated = lastWalkWasTruncated
            }
        }

        treeCache[window.id] = CachedTree(nodes: nodes, capturedAt: .now, wasTruncated: truncated)

        logger.debug("perception", "read window tree", [
            "app": info.localizedName,
            "window": window.title ?? "untitled",
            "elements": "\(nodes.count)",
            "truncated": truncated ? "true" : "false",
        ])
        return [.elementTree(window: window.id, root: nodes.first?.id, nodes: nodes)]
    }

    /// The identity of a running process, without an accessibility round trip.
    public nonisolated func applicationID(forProcess pid: pid_t) -> ApplicationID? {
        WorkspaceReader.application(matching: .processIdentifier(pid))?.applicationID
    }

    /// Drop a window's cached tree. Called whenever accessibility says the window changed.
    public func invalidateTree(for windowID: WindowID) {
        treeCache.removeValue(forKey: windowID)
    }

    /// Drop every cached tree belonging to one application.
    public func invalidateTrees(for applicationID: ApplicationID) {
        for (windowID, _) in treeCache where windowID.rawValue.hasPrefix(applicationID.rawValue + "/") {
            treeCache.removeValue(forKey: windowID)
        }
    }

    /// Drop every cached tree. The honest response to "something changed and I do not know what".
    public func invalidateAllTrees() {
        treeCache.removeAll()
    }

    // MARK: - Windows

    /// One application's window list, merged into the handle cache.
    private func readWindows(for info: SystemApplicationInfo) -> [WindowNode] {
        let appElement = applicationElement(for: info)
        AXBridge.setMessagingTimeout(appElement, seconds: configuration.messagingTimeout)
        let read = Self.readWindowSnapshot(appElement: appElement, applicationID: info.applicationID)

        guard read.responded else {
            // Same rule as the sweep: an application that did not answer has not lost its
            // windows, and the cached nodes carry the timestamps that say how old they are.
            logger.notice("perception", "application did not answer for its windows", [
                "app": info.localizedName,
                "servedFromCache": windowCache[info.applicationID] != nil ? "true" : "false",
            ])
            return windowCache[info.applicationID] ?? []
        }

        for handle in read.elements {
            windowElements[handle.id] = handle.element
        }
        accessibilityResponsive[info.applicationID] = true
        windowCache[info.applicationID] = read.windows
        return read.windows
    }

    /// A window handle paired with the identity the robot minted for it.
    struct WindowHandle: Sendable {
        let id: WindowID
        let element: AXElement
    }

    struct WindowSnapshot: Sendable {
        let windows: [WindowNode]
        let elements: [WindowHandle]
        let responded: Bool
    }

    /// Read one application's windows without touching actor state.
    ///
    /// `nonisolated static` so several applications can be read at once — see `AXConcurrency`.
    /// It returns handles rather than storing them, because the cache belongs to the actor and
    /// this runs outside it.
    nonisolated static func readWindowSnapshot(
        appElement: AXElement,
        applicationID: ApplicationID
    ) -> WindowSnapshot {
        let (rawWindows, error) = AXBridge.elementsResult(appElement, kAXWindowsAttribute as CFString)
        guard !rawWindows.isEmpty else {
            // An application with no windows answered; one that timed out did not. Reading that
            // off the error we already have costs nothing, where asking again costs a second
            // full timeout against an application that has just demonstrated it is not answering.
            let answered = error == .success || error == .noValue || error == .attributeUnsupported
            return WindowSnapshot(windows: [], elements: [], responded: answered)
        }

        let focusedWindow = AXBridge.element(appElement, kAXFocusedWindowAttribute as CFString)
        let mainWindow = AXBridge.element(appElement, kAXMainWindowAttribute as CFString)

        var nodes: [WindowNode] = []
        var handles: [WindowHandle] = []
        nodes.reserveCapacity(rawWindows.count)

        for (index, element) in rawWindows.enumerated() {
            let title = AXBridge.string(element, kAXTitleAttribute as CFString)
            let subrole = AXBridge.string(element, kAXSubroleAttribute as CFString)
            let rawRole = AXBridge.string(element, kAXRoleAttribute as CFString) ?? kAXWindowRole
            let minimized = AXBridge.bool(element, kAXMinimizedAttribute as CFString) ?? false
            let modalAttribute = AXBridge.bool(element, "AXModal" as CFString) ?? false
            let fullScreen = AXBridge.bool(element, AXBridge.fullScreenAttribute) ?? false

            let windowID = makeWindowID(element: element, application: applicationID, title: title, index: index)

            let isModal = modalAttribute
                || rawRole == kAXSheetRole
                || subrole == kAXDialogSubrole
                || subrole == kAXSystemDialogSubrole

            nodes.append(WindowNode(
                id: windowID,
                applicationID: applicationID,
                title: title,
                subrole: subrole,
                frame: AXBridge.frame(element),
                isFocused: focusedWindow.map { $0 == element } ?? false,
                isMain: mainWindow.map { $0 == element } ?? false,
                isVisible: !minimized,
                isMinimized: minimized,
                isFullScreen: fullScreen,
                isModal: isModal,
                indexInApplication: index,
                provenance: Provenance(source: .accessibility)
            ))
            handles.append(WindowHandle(id: windowID, element: element))
        }

        // Sheets and alerts are children of their parent window rather than entries in the
        // window list on some apps; pick them up so a modal is never invisible to the robot.
        for (index, element) in rawWindows.enumerated() {
            for sheet in AXBridge.elements(element, "AXSheets" as CFString) {
                let title = AXBridge.string(sheet, kAXTitleAttribute as CFString)
                let sheetID = makeWindowID(
                    element: sheet, application: applicationID,
                    title: title, index: rawWindows.count + index
                )
                handles.append(WindowHandle(id: sheetID, element: sheet))
                nodes.append(WindowNode(
                    id: sheetID,
                    applicationID: applicationID,
                    title: title,
                    subrole: kAXSheetRole,
                    frame: AXBridge.frame(sheet),
                    isFocused: true,
                    isMain: false,
                    isVisible: true,
                    isModal: true,
                    indexInApplication: rawWindows.count + index,
                    provenance: Provenance(source: .accessibility)
                ))
            }
        }

        return WindowSnapshot(windows: nodes, elements: handles, responded: true)
    }

    /// Mint a window identity.
    ///
    /// `_AXWindowNumber` is the CoreGraphics window id when the app exposes it — genuinely
    /// stable for the window's lifetime, and unique system-wide. Failing that, fall back to the
    /// title plus list position, which is stable enough to diff two consecutive observations.
    nonisolated static func makeWindowID(
        element: AXElement,
        application: ApplicationID,
        title: String?,
        index: Int
    ) -> WindowID {
        if let number = AXBridge.integer(element, AXBridge.windowNumberAttribute) {
            return WindowID(application: application, discriminator: "n\(number)")
        }
        let basis = "\(title ?? "")|\(index)"
        return WindowID(application: application, discriminator: "h\(stableHash(basis))")
    }

    private func knownWindowNode(_ id: WindowID) -> WindowNode? {
        guard let element = windowElements[id] else { return nil }
        guard let pid = AXBridge.processIdentifier(of: element),
              let info = WorkspaceReader.application(matching: .processIdentifier(pid)) else { return nil }
        let title = AXBridge.string(element, kAXTitleAttribute as CFString)
        return WindowNode(
            id: id,
            applicationID: info.applicationID,
            title: title,
            frame: AXBridge.frame(element),
            provenance: Provenance(source: .accessibility)
        )
    }

    // MARK: - Tree walking

    /// Iterative breadth-first walk of a window's UI tree.
    ///
    /// Breadth-first rather than depth-first on purpose: when the element budget runs out, what
    /// survives is the shallow, on-screen, interactive part of the UI rather than an exhaustive
    /// dive into the first container it happened to find.
    /// Attributes fetched for every node, in one batched call.
    ///
    /// The order is the contract between the request and `NodeAttributes` below — keep them in
    /// step.
    private nonisolated static var nodeAttributes: [CFString] {
        [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            "AXIdentifier" as CFString,
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXValueAttribute as CFString,
            kAXHelpAttribute as CFString,
            kAXPlaceholderValueAttribute as CFString,
            AXBridge.frameAttribute,
            kAXEnabledAttribute as CFString,
            kAXFocusedAttribute as CFString,
            kAXSelectedAttribute as CFString,
            kAXTitleUIElementAttribute as CFString,
            "AXVisibleChildren" as CFString,
            kAXChildrenAttribute as CFString,
        ]
    }

    /// One element's attributes, already copied out of the target application.
    private struct NodeAttributes {
        let rawRole: String
        let subrole: String?
        let stableID: String?
        let title: String?
        let elementDescription: String?
        let value: ElementValue?
        let help: String?
        let placeholder: String?
        let frame: RobotRect?
        let isEnabled: Bool
        let isFocused: Bool
        let isSelected: Bool?
        let titleElement: AXElement?
        let visibleChildren: [AXElement]
        let children: [AXElement]

        init(_ raw: [CFTypeRef?]) {
            rawRole = AXBridge.asString(raw[0]) ?? kAXUnknownRole
            subrole = AXBridge.asString(raw[1])
            stableID = AXBridge.asString(raw[2])
            title = AXBridge.asString(raw[3])
            elementDescription = AXBridge.asString(raw[4])
            value = AXBridge.asElementValue(raw[5], rawRole: AXBridge.asString(raw[0]) ?? kAXUnknownRole)
            help = AXBridge.asString(raw[6])
            placeholder = AXBridge.asString(raw[7])
            frame = AXBridge.asFrame(raw[8])
            isEnabled = AXBridge.asBool(raw[9]) ?? true
            isFocused = AXBridge.asBool(raw[10]) ?? false
            isSelected = AXBridge.asBool(raw[11])
            titleElement = AXBridge.asElement(raw[12])
            visibleChildren = AXBridge.asElements(raw[13])
            children = AXBridge.asElements(raw[14])
        }
    }

    /// Whether the most recent `walkTree` stopped early. Read by `observeWindowTree`, which is
    /// its only caller, immediately after the call.
    private var lastWalkWasTruncated = false

    private func walkTree(
        root: AXElement,
        windowID: WindowID,
        applicationID: ApplicationID,
        deadline: ContinuousClock.Instant
    ) -> [UIElementNode] {
        var nodes: [UIElementNode] = []
        var usedIDs: Set<ElementID> = []

        // The parent's path plus this element's index; the element's own path segment needs its
        // role, which arrives with the batched read rather than costing a round trip of its own.
        struct Frame {
            let element: AXElement
            let parent: ElementID?
            let depth: Int
            let indexInParent: Int
            let parentPath: ElementPath
        }

        var queue: [Frame] = [Frame(element: root, parent: nil, depth: 0, indexInParent: 0, parentPath: ElementPath())]
        var cursor = 0
        let attributeNames = Self.nodeAttributes
        let capturedAt = Date()
        var ranOutOfTime = false

        while cursor < queue.count, nodes.count < configuration.maximumElementsPerWindow {
            if ContinuousClock.now >= deadline {
                ranOutOfTime = true
                break
            }
            let frame = queue[cursor]
            cursor += 1

            let attributes = NodeAttributes(AXBridge.attributes(frame.element, attributeNames))
            let role = AXRoleMapping.role(for: attributes.rawRole, subrole: attributes.subrole)

            let path = frame.depth == 0
                ? ElementPath()
                : frame.parentPath.appending(role: attributes.rawRole, index: frame.indexInParent)

            var elementID = makeElementID(
                window: windowID,
                stableID: attributes.stableID,
                path: path,
                role: attributes.rawRole
            )
            // Two siblings can legitimately share an AXIdentifier (cells in a list). Keep IDs
            // unique within the snapshot or the state graph would silently collapse them.
            if usedIDs.contains(elementID) {
                var suffix = 2
                while usedIDs.contains(ElementID(rawValue: "\(elementID.rawValue)~\(suffix)")) { suffix += 1 }
                elementID = ElementID(rawValue: "\(elementID.rawValue)~\(suffix)")
            }
            usedIDs.insert(elementID)

            nodes.append(makeNode(
                element: frame.element,
                id: elementID,
                attributes: attributes,
                role: role,
                parent: frame.parent,
                depth: frame.depth,
                indexInParent: frame.indexInParent,
                path: path,
                windowID: windowID,
                applicationID: applicationID
            ))
            elementIndex[elementID] = IndexEntry(
                element: frame.element,
                path: path,
                windowID: windowID,
                applicationID: applicationID,
                role: attributes.rawRole,
                capturedAt: capturedAt
            )

            guard frame.depth < configuration.maximumDepth,
                  !AXRoleMapping.shouldSkipChildren(of: role, rawRole: attributes.rawRole) else { continue }

            for (childIndex, child) in children(from: attributes, of: frame.element).enumerated() {
                queue.append(Frame(
                    element: child,
                    parent: elementID,
                    depth: frame.depth + 1,
                    indexInParent: childIndex,
                    parentPath: path
                ))
            }
        }

        if cursor < queue.count {
            logger.notice("perception", ranOutOfTime ? "walk deadline reached" : "element budget exhausted", [
                "window": windowID.rawValue,
                "captured": "\(nodes.count)",
                "pending": "\(queue.count - cursor)",
            ])
        }
        lastWalkWasTruncated = cursor < queue.count

        // Children were discovered after their parents were appended, so wire the links now
        // that every id is known.
        var childrenByParent: [ElementID: [ElementID]] = [:]
        for node in nodes {
            guard let parent = node.parent else { continue }
            childrenByParent[parent, default: []].append(node.id)
        }
        for index in nodes.indices {
            nodes[index].children = childrenByParent[nodes[index].id] ?? []
        }

        return nodes
    }

    /// Which children to descend into, from the attributes already in hand.
    private func children(from attributes: NodeAttributes, of element: AXElement) -> [AXElement] {
        // `AXVisibleChildren` is what a scrolling list exposes for the rows actually on screen.
        // Preferring it turns an unbounded read of a large table into a bounded one, and the
        // rows it omits are ones the robot could not click anyway.
        if !attributes.visibleChildren.isEmpty {
            return Array(attributes.visibleChildren.prefix(configuration.maximumChildrenPerElement))
        }
        let all = attributes.children
        guard all.count > configuration.maximumChildrenPerElement else { return all }
        // The batched read already copied the whole array, so slice it rather than paying for a
        // second, bounded copy.
        return Array(all.prefix(configuration.maximumChildrenPerElement))
    }

    private func readChildren(of element: AXElement) -> [AXElement] {
        // `AXVisibleChildren` is what a scrolling list exposes for the rows actually on screen.
        // Preferring it turns an unbounded read of a large table into a bounded one, and the
        // rows it omits are ones the robot could not click anyway.
        let visible = AXBridge.elements(element, "AXVisibleChildren" as CFString)
        if !visible.isEmpty {
            return Array(visible.prefix(configuration.maximumChildrenPerElement))
        }

        if let total = AXBridge.count(element, kAXChildrenAttribute as CFString), total > configuration.maximumChildrenPerElement {
            return AXBridge.elements(
                element,
                kAXChildrenAttribute as CFString,
                offset: 0,
                maximum: configuration.maximumChildrenPerElement
            )
        }
        return AXBridge.elements(element, kAXChildrenAttribute as CFString)
    }

    private func makeNode(
        element: AXElement,
        id: ElementID,
        attributes: NodeAttributes,
        role: ElementRole,
        parent: ElementID?,
        depth: Int,
        indexInParent: Int,
        path: ElementPath,
        windowID: WindowID,
        applicationID: ApplicationID
    ) -> UIElementNode {
        // Many controls carry no title of their own and point at a separate label element
        // instead — an unlabelled text field next to a "Search:" static text. Following that
        // link is what makes those fields findable by the name a person would use. It is the
        // one attribute that can still cost a round trip, and only for unlabelled controls.
        var label = attributes.title
        if label?.isEmpty ?? true, let titleElement = attributes.titleElement {
            label = AXBridge.string(titleElement, kAXTitleAttribute as CFString)
                ?? AXBridge.string(titleElement, kAXValueAttribute as CFString)
        }
        if label?.isEmpty ?? true { label = attributes.elementDescription }

        // One extra round trip per element, and the only attribute that cannot ride along with
        // the batched read — so it is spent only where an action can plausibly exist.
        let actions = role.mayExposeActions
            ? AXBridge.actionNames(element).map {
                ElementAction(name: $0, kind: AXRoleMapping.actionKind(for: $0))
            }
            : []

        // "Visible" is not an attribute macOS provides directly. A zero-area frame, or one
        // entirely off every display, is the practical test — and it matters, because an
        // off-screen element will accept an AXPress that the user can never see.
        let isVisible = attributes.frame.map { rect in
            !rect.isEmpty && rect.maxX > -10_000 && rect.maxY > -10_000
        } ?? true

        return UIElementNode(
            id: id,
            stableID: attributes.stableID,
            role: role,
            rawRole: attributes.rawRole,
            subrole: attributes.subrole,
            label: label,
            value: attributes.value,
            elementDescription: attributes.elementDescription,
            help: attributes.help,
            placeholder: attributes.placeholder,
            frame: attributes.frame,
            isEnabled: attributes.isEnabled,
            isFocused: attributes.isFocused,
            isVisible: isVisible,
            isSelected: attributes.isSelected,
            actions: actions,
            parent: parent,
            children: [],
            applicationID: applicationID,
            windowID: windowID,
            depth: depth,
            indexInParent: indexInParent,
            path: path,
            metadata: [:],
            provenance: Provenance(source: .accessibility)
        )
    }


    private func makeElementID(
        window: WindowID,
        stableID: String?,
        path: ElementPath,
        role: String
    ) -> ElementID {
        if let stableID, !stableID.isEmpty {
            return ElementID(rawValue: "\(window.rawValue)/id:\(stableID)")
        }
        return ElementID(rawValue: "\(window.rawValue)/p:\(path.description)")
    }

    // MARK: - Handle resolution

    /// Turn an `ElementID` back into a live handle.
    ///
    /// Three steps, in order of cost:
    ///   1. the cached handle, if it still answers;
    ///   2. replay the structural path from the window root, verifying the role at each step;
    ///   3. give up, and let the caller re-observe.
    ///
    /// Step 2 is what makes a skill recorded last week still work today: the handle is long
    /// dead, but "third button inside the second group of the toolbar" usually still resolves.
    public func resolve(_ id: ElementID) -> AXElement? {
        guard let entry = elementIndex[id] else { return nil }

        if AXBridge.isAlive(entry.element) {
            return entry.element
        }

        logger.debug("perception", "handle stale, replaying path", ["element": id.rawValue])

        guard let windowElement = windowElements[entry.windowID] else { return nil }
        var cursor = windowElement

        for step in entry.path.steps {
            let children = AXBridge.elements(cursor, kAXChildrenAttribute as CFString)
            guard step.index < children.count else {
                logger.debug("perception", "path replay failed: index out of range", [
                    "element": id.rawValue,
                    "step": "\(step.role)[\(step.index)]",
                ])
                return nil
            }
            let candidate = children[step.index]
            let role = AXBridge.string(candidate, kAXRoleAttribute as CFString)
            guard role == step.role else {
                logger.debug("perception", "path replay failed: role mismatch", [
                    "element": id.rawValue,
                    "expected": step.role,
                    "found": role ?? "nil",
                ])
                return nil
            }
            cursor = candidate
        }

        elementIndex[id]?.element = cursor
        return cursor
    }

    /// Reverse lookup: which indexed element is this handle?
    ///
    /// Needed by the event path — an `AXObserver` notification hands back a raw handle, and the
    /// state graph speaks `ElementID`. Linear over the index, which is fine: it runs once per
    /// notification, not per node.
    public func identify(_ element: AXElement) -> (id: ElementID, window: WindowID, application: ApplicationID)? {
        guard let hit = elementIndex.first(where: { $0.value.element == element }) else { return nil }
        return (hit.key, hit.value.windowID, hit.value.applicationID)
    }

    public func windowID(containing element: AXElement) -> WindowID? {
        if let hit = windowElements.first(where: { $0.value == element }) { return hit.key }
        return identify(element)?.window
    }

    /// Re-read the mutable attributes of one already-indexed element.
    ///
    /// The whole point of the event-driven path: an `AXValueChanged` notification costs one
    /// element's worth of attribute reads here, instead of re-walking its window.
    public func patch(for element: AXElement) -> (ElementID, ElementPatch)? {
        guard let identity = identify(element) else { return nil }
        let patch = ElementPatch(
            label: .some(AXBridge.string(element, kAXTitleAttribute as CFString)),
            value: .some(AXBridge.value(element)),
            isEnabled: AXBridge.bool(element, kAXEnabledAttribute as CFString),
            isFocused: AXBridge.bool(element, kAXFocusedAttribute as CFString),
            frame: .some(AXBridge.frame(element)),
            provenance: Provenance(source: .accessibility)
        )
        return (identity.id, patch)
    }

    /// Forget everything cached for an application that has quit.
    public func forgetApplication(_ id: ApplicationID) {
        applicationElements[id] = nil
        enhancedAccessibilityAttempted.remove(id)
        let staleWindows = windowElements.keys.filter { $0.rawValue.hasPrefix(id.rawValue + "/") }
        for window in staleWindows { windowElements[window] = nil }
        elementIndex = elementIndex.filter { $0.value.applicationID != id }
    }

    /// Number of live index entries, for the debug surface.
    public func indexSize() -> Int { elementIndex.count }

    public func applicationElement(for id: ApplicationID) -> AXElement? {
        applicationElements[id]
    }

    public func windowElement(for id: WindowID) -> AXElement? {
        windowElements[id]
    }

    // MARK: - Focus

    /// The element with keyboard focus, system-wide.
    ///
    /// Read from the system-wide element rather than by searching the tree, which is both far
    /// cheaper and correct across application boundaries.
    public func focusedElementID() -> ElementID? {
        let systemWide = AXBridge.systemWide()
        AXBridge.setMessagingTimeout(systemWide, seconds: configuration.messagingTimeout)
        guard let focused = AXBridge.element(systemWide, kAXFocusedUIElementAttribute as CFString) else {
            return nil
        }
        return elementIndex.first { $0.value.element == focused }?.key
    }

    // MARK: - Helpers

    private func applicationElement(for info: SystemApplicationInfo) -> AXElement {
        let id = info.applicationID
        if let existing = applicationElements[id] { return existing }
        let element = AXBridge.application(pid: info.processIdentifier)
        AXBridge.setMessagingTimeout(element, seconds: configuration.messagingTimeout)
        applicationElements[id] = element
        return element
    }

    private func applicationSelector(for id: ApplicationID) -> ApplicationSelector {
        if id.rawValue.hasPrefix("pid:"), let pid = Int32(id.rawValue.dropFirst(4)) {
            return .processIdentifier(pid)
        }
        return .bundleIdentifier(id.rawValue)
    }

    /// Ask an application to build a full accessibility tree.
    ///
    /// Two real, documented switches, neither of which is a hack:
    ///   - `AXManualAccessibility` is the flag Electron reads to turn its accessibility tree on;
    ///     Electron apps ship with it off to save memory, which is why VS Code and friends look
    ///     empty to an AX client until asked.
    ///   - `AXEnhancedUserInterface` is the older AppKit/Chromium equivalent.
    ///
    /// Both are set only once per application and only when a window looked empty, because
    /// switching them on has a real cost inside the target app.
    private func enableEnhancedAccessibility(for info: SystemApplicationInfo) -> Bool {
        let element = applicationElement(for: info)
        var succeeded = false
        for attribute in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
            do {
                try AXBridge.setValue(element, attribute as CFString, kCFBooleanTrue)
                succeeded = true
                logger.debug("perception", "enabled \(attribute)", ["app": info.localizedName])
            } catch {
                continue
            }
        }
        return succeeded
    }

    /// FNV-1a. Deterministic across processes and runs, unlike `Hasher`, which is seeded per
    /// process — window ids have to be comparable between the CLI and the app.
    nonisolated static func stableHash(_ input: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x1000_0000_01b3
        }
        return String(hash, radix: 36)
    }
}
