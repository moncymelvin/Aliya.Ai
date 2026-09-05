import AppKit
import Foundation

/// The list of running applications, kept correct in a process that does not run an AppKit
/// event loop.
///
/// `NSWorkspace.shared.runningApplications` is not always current in a command-line process: in a
/// long-running `airobot` session it was observed to keep returning the roster as it stood when
/// the process started, so an application launched a second later was invisible to every
/// subsequent observation — including the one that verifies "did the application I just launched
/// actually start". The daemon, which does run an event loop, was unaffected. Both are the same
/// code, so the roster cannot depend on which of them is running it.
///
/// The fix is to stop relying on that array alone. Workspace *notifications* do arrive in both
/// processes — that is how the state graph learns about launches — so this keeps the applications
/// those notifications announce and merges them with whatever `NSWorkspace` reports. Terminated
/// entries are dropped on every read, so the extra bookkeeping cannot outlive the process it
/// describes.
///
/// This is deliberately a process-wide singleton: the notifications are process-wide, and one
/// subscription that starts on first use is cheaper and less error-prone than threading a roster
/// through every reader.
final class ApplicationRoster: @unchecked Sendable {
    static let shared = ApplicationRoster()

    private let lock = NSLock()
    private var observed: [pid_t: NSRunningApplication] = [:]
    private var subscribed = false

    private init() {}

    /// Every running application, from `NSWorkspace` and from what has been seen launching.
    func applications() -> [NSRunningApplication] {
        subscribe()

        var byProcess: [pid_t: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            byProcess[app.processIdentifier] = app
        }

        lock.lock()
        observed = observed.filter { !$0.value.isTerminated }
        for (pid, app) in observed where byProcess[pid] == nil {
            byProcess[pid] = app
        }
        lock.unlock()

        return Array(byProcess.values)
    }

    /// One application by process identifier, without consulting the cached array at all.
    func application(processIdentifier pid: pid_t) -> NSRunningApplication? {
        NSRunningApplication(processIdentifier: pid)
    }

    private func subscribe() {
        lock.lock()
        let alreadySubscribed = subscribed
        subscribed = true
        lock.unlock()
        guard !alreadySubscribed else { return }

        let center = NSWorkspace.shared.notificationCenter
        // `queue: nil` — delivered on the posting thread, so this works in a process whose main
        // run loop never runs.
        center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: nil
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            self?.lock.lock()
            self?.observed[app.processIdentifier] = app
            self?.lock.unlock()
        }
        center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: nil
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            self?.lock.lock()
            self?.observed[app.processIdentifier] = nil
            self?.lock.unlock()
        }
    }
}
