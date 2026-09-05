import ApplicationServices
import Foundation
import RobotKit
import RobotMacOS

/// Keeps the state graph current by listening rather than polling.
///
/// This is where the spec's fourth principle is implemented. Two event sources feed it:
///
///  - `NSWorkspace`, for applications launching, quitting and coming to the front;
///  - `AXObserver`, for windows opening, sheets appearing, focus moving and values changing.
///
/// Each notification triggers the *narrowest* re-read that can answer it: a value change re-reads
/// one element, a window notification re-reads one application's window list, and a full tree
/// walk happens only when something is about to be acted on. A polling loop is available as a
/// backstop, but it runs at a low frequency and exists for apps that emit no notifications at
/// all, not as the primary mechanism.
public actor PerceptionCoordinator {
    private let runtime: RobotRuntime
    private let accessibility: AccessibilityPerceptionProvider
    private let workspace: WorkspacePerceptionProvider
    private let axObserver: AXEventObserver
    private let logger: RobotLogger

    private var tasks: [Task<Void, Never>] = []
    private var isRunning = false

    /// Backstop re-scan interval. Deliberately slow — this is a safety net for applications that
    /// emit no accessibility notifications, not the way the robot normally learns things.
    private let backstopInterval: Duration

    public init(
        runtime: RobotRuntime,
        accessibility: AccessibilityPerceptionProvider,
        workspace: WorkspacePerceptionProvider,
        axObserver: AXEventObserver,
        logger: RobotLogger = .disabled,
        backstopIntervalSeconds: Int = 15
    ) {
        self.runtime = runtime
        self.accessibility = accessibility
        self.workspace = workspace
        self.axObserver = axObserver
        self.logger = logger
        self.backstopInterval = .seconds(backstopIntervalSeconds)
    }

    public func start() async {
        guard !isRunning else { return }
        isRunning = true

        // Establish a baseline before subscribing, so the first event has something to diff
        // against and does not arrive as a flood of "everything appeared".
        _ = try? await runtime.refreshState(.applicationsAndWindows)

        await startWorkspaceStream()
        await startAccessibilityStream()
        startBackstop()

        logger.info("perception", "coordinator started", [
            "observedProcesses": "\(axObserver.observedProcesses().count)",
        ])
    }

    public func stop() async {
        isRunning = false
        for task in tasks { task.cancel() }
        tasks.removeAll()
        axObserver.stop()
        await workspace.stopObserving()
        logger.info("perception", "coordinator stopped")
    }

    // MARK: - Workspace events

    private func startWorkspaceStream() async {
        guard let stream = try? await workspace.startObserving() else { return }

        let task = Task { [runtime, accessibility, axObserver, logger] in
            for await update in stream {
                if Task.isCancelled { break }
                let changes = await runtime.apply(update)

                for change in changes {
                    switch change {
                    case .applicationLaunched(let id, let name):
                        // A new application needs its own AX subscription, or the robot would
                        // learn nothing about it until the next backstop sweep.
                        if let info = WorkspaceReader.runningApplications(regularOnly: true)
                            .first(where: { $0.applicationID == id }) {
                            _ = axObserver.observe(processIdentifier: info.processIdentifier)
                            logger.debug("perception", "now observing new application", ["app": name])
                        }
                    case .applicationTerminated(let id, let name):
                        await accessibility.forgetApplication(id)
                        logger.debug("perception", "released application state", ["app": name])
                    case .applicationActivated(let id, _):
                        // The frontmost app is the one the user is looking at and the one most
                        // likely to be acted on next, so its windows are worth having now.
                        if let info = WorkspaceReader.runningApplications(regularOnly: true)
                            .first(where: { $0.applicationID == id }) {
                            _ = axObserver.observe(processIdentifier: info.processIdentifier)
                            if let updates = try? await accessibility.observeWindows(
                                processIdentifier: info.processIdentifier
                            ) {
                                for update in updates { _ = await runtime.apply(update) }
                            }
                        }
                    default:
                        break
                    }
                }
            }
        }
        tasks.append(task)
    }

    // MARK: - Accessibility events

    private func startAccessibilityStream() async {
        // Subscribe to everything currently running; new applications are picked up by the
        // workspace stream above.
        for info in WorkspaceReader.runningApplications(regularOnly: true) {
            _ = axObserver.observe(processIdentifier: info.processIdentifier)
        }

        let stream = axObserver.start()

        let task = Task { [runtime, accessibility, logger] in
            for await event in stream {
                if Task.isCancelled { break }
                await Self.handle(
                    event,
                    runtime: runtime,
                    accessibility: accessibility,
                    logger: logger
                )
            }
        }
        tasks.append(task)
    }

    /// Translate one accessibility notification into the narrowest state update that covers it.
    private static func handle(
        _ event: AXNotificationEvent,
        runtime: RobotRuntime,
        accessibility: AccessibilityPerceptionProvider,
        logger: RobotLogger
    ) async {
        // Any notification at all means this application's UI moved under us, so the element
        // trees we captured for it are no longer safe to reuse. Dropping them here is what keeps
        // the perception cache a de-duplicator of bursts rather than a stale picture of the
        // screen; the narrow update below is still applied on top.
        if let applicationID = await accessibility.applicationID(forProcess: event.processIdentifier) {
            await accessibility.invalidateTrees(for: applicationID)
        }

        switch event.notification {
        case kAXValueChangedNotification, kAXTitleChangedNotification:
            // One element, a handful of attribute reads. This is the cheapest possible response
            // and the one that fires most often.
            if let update = await accessibility.patchUpdate(for: event.element) {
                _ = await runtime.apply(update)
            }

        case kAXFocusedUIElementChangedNotification:
            if let identity = await accessibility.identify(event.element) {
                _ = await runtime.apply(.focus(window: identity.window, element: identity.id))
            }

        case kAXWindowCreatedNotification, kAXUIElementDestroyedNotification,
             kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
             kAXWindowMovedNotification, kAXWindowResizedNotification,
             kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
             kAXSheetCreatedNotification, kAXDrawerCreatedNotification:
            // Window-level structure changed: re-read this application's window list only.
            guard let updates = try? await accessibility.observeWindows(
                processIdentifier: event.processIdentifier
            ) else { return }
            for update in updates {
                let changes = await runtime.apply(update)
                for change in changes where change.isSignificant {
                    logger.notice("perception", change.describedText, ["source": "ax-event"])
                }
            }

        case kAXApplicationActivatedNotification, kAXApplicationDeactivatedNotification:
            // The workspace stream is authoritative for frontmost-application changes and will
            // deliver the same fact with better information; nothing to do here.
            break

        default:
            logger.trace("perception", "unhandled notification", [
                "notification": event.notification,
                "pid": "\(event.processIdentifier)",
            ])
        }
    }

    // MARK: - Backstop

    /// A slow application/window sweep, for apps that emit nothing.
    ///
    /// Applications and windows only — never element trees. A periodic full tree walk is the
    /// expensive mistake this whole design is built to avoid.
    private func startBackstop() {
        let interval = backstopInterval
        let task = Task { [runtime, logger] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { break }
                do {
                    _ = try await runtime.refreshState(.applicationsAndWindows)
                } catch {
                    logger.trace("perception", "backstop refresh failed", ["error": "\(error)"])
                }
            }
        }
        tasks.append(task)
    }
}
