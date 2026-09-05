import ApplicationServices
import Foundation
import RobotKit

/// One notification delivered by the accessibility system.
public struct AXNotificationEvent: Sendable {
    public var processIdentifier: pid_t
    public var notification: String
    public var element: AXElement
    public var timestamp: Date
}

/// Subscribes to accessibility notifications so the robot learns about changes instead of
/// polling for them.
///
/// This is how the spec's "do not constantly poll the entire screen" requirement is actually
/// met. A poll loop that re-walks the frontmost window even once a second costs more CPU than
/// the rest of the robot combined and still misses anything that happens between ticks; an
/// `AXObserver` tells us the moment a sheet appears or a value changes, and we re-read only the
/// part of the tree that moved.
///
/// ## Why it owns a thread
///
/// `AXObserver` delivers callbacks by way of a `CFRunLoopSource`, which needs a running run
/// loop. Attaching to the main run loop would work inside the SwiftUI app and silently do
/// nothing in a headless CLI, so this class runs its own thread with its own run loop and works
/// identically in both.
public final class AXEventObserver: @unchecked Sendable {

    /// Notifications subscribed to for every observed application.
    ///
    /// Chosen for signal rather than completeness: each one maps onto a `StateChange` the
    /// orchestrator can act on. `AXValueChanged` on a whole application is deliberately included
    /// even though it is the chattiest — it is the only way to know a text field or a progress
    /// indicator moved without polling.
    public static let defaultNotifications: [String] = [
        kAXApplicationActivatedNotification,
        kAXApplicationDeactivatedNotification,
        kAXApplicationHiddenNotification,
        kAXApplicationShownNotification,
        kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXWindowMovedNotification,
        kAXWindowResizedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXTitleChangedNotification,
        kAXValueChangedNotification,
        kAXFocusedUIElementChangedNotification,
        kAXSheetCreatedNotification,
        kAXDrawerCreatedNotification,
        kAXMenuOpenedNotification,
        kAXMenuClosedNotification,
        kAXSelectedChildrenChangedNotification,
        kAXRowCountChangedNotification,
    ]

    private let lock = NSLock()
    private var observers: [pid_t: AXObserver] = [:]
    private var continuation: AsyncStream<AXNotificationEvent>.Continuation?
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private let logger: RobotLogger
    private let readySemaphore = DispatchSemaphore(value: 0)

    public init(logger: RobotLogger = .disabled) {
        self.logger = logger
    }

    deinit {
        stop()
    }

    // MARK: - Lifecycle

    /// Start the observer thread and return the event stream.
    public func start() -> AsyncStream<AXNotificationEvent> {
        let (stream, continuation) = AsyncStream<AXNotificationEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(512)
        )

        lock.lock()
        self.continuation = continuation
        let alreadyRunning = thread != nil
        lock.unlock()

        guard !alreadyRunning else { return stream }

        let thread = Thread { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.runLoop = CFRunLoopGetCurrent()
            self.lock.unlock()
            self.readySemaphore.signal()

            // A run loop with no sources exits immediately. The port keeps it alive so that
            // observer sources added later have somewhere to be scheduled.
            let keepAlive = Port()
            RunLoop.current.add(keepAlive, forMode: .default)
            while !Thread.current.isCancelled {
                RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 1.0))
            }
        }
        thread.name = "com.airobot.ax-observer"
        thread.qualityOfService = .userInitiated

        lock.lock()
        self.thread = thread
        lock.unlock()

        thread.start()
        // Block briefly so the first `observe` call has a run loop to schedule onto.
        _ = readySemaphore.wait(timeout: .now() + 2.0)

        logger.debug("ax-observer", "observer thread started")
        return stream
    }

    public func stop() {
        lock.lock()
        let observersToRemove = observers
        let loop = runLoop
        let currentThread = thread
        observers.removeAll()
        continuation?.finish()
        continuation = nil
        runLoop = nil
        thread = nil
        lock.unlock()

        if let loop {
            for observer in observersToRemove.values {
                CFRunLoopRemoveSource(loop, AXObserverGetRunLoopSource(observer), .defaultMode)
            }
            CFRunLoopStop(loop)
        }
        currentThread?.cancel()
    }

    // MARK: - Subscription

    /// Subscribe to one application's notifications.
    ///
    /// Failures here are expected and non-fatal: an application that does not implement a given
    /// notification returns `notificationUnsupported`, and one that has just quit returns
    /// `invalidUIElement`. Neither is a reason to stop observing the rest.
    @discardableResult
    public func observe(
        processIdentifier pid: pid_t,
        notifications: [String] = AXEventObserver.defaultNotifications
    ) -> Bool {
        lock.lock()
        if observers[pid] != nil {
            lock.unlock()
            return true
        }
        let loop = runLoop
        lock.unlock()

        guard let loop else {
            logger.warning("ax-observer", "cannot observe: observer thread not started", ["pid": "\(pid)"])
            return false
        }

        var observer: AXObserver?
        let createResult = AXObserverCreate(pid, axObserverCallback, &observer)
        guard createResult == .success, let observer else {
            logger.warning("ax-observer", "AXObserverCreate failed", [
                "pid": "\(pid)",
                "error": AXBridge.describe(createResult),
            ])
            return false
        }

        let appElement = AXBridge.application(pid: pid)
        let context = Unmanaged.passUnretained(self).toOpaque()

        var registered = 0
        for notification in notifications {
            let result = AXObserverAddNotification(observer, appElement.raw, notification as CFString, context)
            if result == .success {
                registered += 1
            } else if result != .notificationUnsupported {
                logger.trace("ax-observer", "notification not registered", [
                    "pid": "\(pid)",
                    "notification": notification,
                    "error": AXBridge.describe(result),
                ])
            }
        }

        guard registered > 0 else {
            logger.debug("ax-observer", "no notifications registered; app likely has AX disabled", ["pid": "\(pid)"])
            return false
        }

        CFRunLoopAddSource(loop, AXObserverGetRunLoopSource(observer), .defaultMode)

        lock.lock()
        observers[pid] = observer
        lock.unlock()

        logger.debug("ax-observer", "observing application", [
            "pid": "\(pid)",
            "notifications": "\(registered)",
        ])
        return true
    }

    public func stopObserving(processIdentifier pid: pid_t) {
        lock.lock()
        let observer = observers.removeValue(forKey: pid)
        let loop = runLoop
        lock.unlock()

        guard let observer, let loop else { return }
        CFRunLoopRemoveSource(loop, AXObserverGetRunLoopSource(observer), .defaultMode)
        logger.debug("ax-observer", "stopped observing", ["pid": "\(pid)"])
    }

    public func observedProcesses() -> [pid_t] {
        lock.lock()
        defer { lock.unlock() }
        return Array(observers.keys)
    }

    // MARK: - Callback plumbing

    fileprivate func deliver(element: AXElement, notification: String) {
        let pid = AXBridge.processIdentifier(of: element) ?? -1
        lock.lock()
        let continuation = self.continuation
        lock.unlock()
        continuation?.yield(AXNotificationEvent(
            processIdentifier: pid,
            notification: notification,
            element: element,
            timestamp: Date()
        ))
    }
}

/// The C callback. Recovers the observer from `refcon` without retaining it — the observer owns
/// the registration, so it necessarily outlives any callback it can receive.
private let axObserverCallback: AXObserverCallback = { _, element, notification, refcon in
    guard let refcon else { return }
    let observer = Unmanaged<AXEventObserver>.fromOpaque(refcon).takeUnretainedValue()
    observer.deliver(element: AXElement(element), notification: notification as String)
}
