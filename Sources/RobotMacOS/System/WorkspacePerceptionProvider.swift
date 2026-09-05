import AppKit
import Foundation
import RobotKit

/// Process-level perception: which applications exist, which one is in front.
///
/// Split from the accessibility provider for two reasons. It needs no permission, so it keeps
/// working — and keeps the UI informative — before the user has granted anything. And
/// `NSWorkspace` genuinely pushes these events, so the robot learns that an app launched or
/// quit without asking anyone.
public actor WorkspacePerceptionProvider: PerceptionProvider {
    public nonisolated let identifier = "workspace"
    public nonisolated let source: PerceptionSource = .workspace

    private let logger: RobotLogger
    private var observerTokens: [NSObjectProtocol] = []
    private var continuation: AsyncStream<StateUpdate>.Continuation?

    public init(logger: RobotLogger = .disabled) {
        self.logger = logger
    }

    public nonisolated func capabilities() -> PerceptionCapabilities {
        PerceptionCapabilities(
            observesApplications: true,
            observesWindows: false,
            observesElementTree: false,
            observesText: false,
            supportsSubscription: true,
            requiredPermissions: [],
            observationCost: .cheap
        )
    }

    public func isAvailable() async -> Bool { true }

    public func observe(_ scope: ObserveScope) async throws -> [StateUpdate] {
        let running = WorkspaceReader.runningApplications(regularOnly: true)
        let frontmost = WorkspaceReader.frontmostApplication()?.applicationID
        return [.applications(running.map { $0.toNode() }, frontmost: frontmost)]
    }

    public func startObserving() async throws -> AsyncStream<StateUpdate> {
        let (stream, continuation) = AsyncStream<StateUpdate>.makeStream(bufferingPolicy: .bufferingNewest(128))
        self.continuation = continuation

        let center = NSWorkspace.shared.notificationCenter

        // Every one of these carries the affected application in `userInfo`, so the handler can
        // emit a precise change instead of triggering a full re-scan of every running process.
        let interesting: [(Notification.Name, @Sendable (SystemApplicationInfo) -> StateChange)] = [
            (NSWorkspace.didLaunchApplicationNotification, { .applicationLaunched($0.applicationID, name: $0.localizedName) }),
            (NSWorkspace.didTerminateApplicationNotification, { .applicationTerminated($0.applicationID, name: $0.localizedName) }),
            (NSWorkspace.didActivateApplicationNotification, { .applicationActivated($0.applicationID, name: $0.localizedName) }),
            (NSWorkspace.didDeactivateApplicationNotification, { .applicationDeactivated($0.applicationID, name: $0.localizedName) }),
            (NSWorkspace.didHideApplicationNotification, { .applicationHidden($0.applicationID, name: $0.localizedName) }),
            (NSWorkspace.didUnhideApplicationNotification, { .applicationUnhidden($0.applicationID, name: $0.localizedName) }),
        ]

        for (name, makeChange) in interesting {
            let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                // Extract Sendable values here, on the delivering thread: `NSRunningApplication`
                // is a live reference and must not escape into a Task.
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                else { return }
                let info = SystemApplicationInfo(
                    processIdentifier: app.processIdentifier,
                    bundleIdentifier: app.bundleIdentifier,
                    localizedName: app.localizedName ?? "pid \(app.processIdentifier)",
                    bundlePath: app.bundleURL?.path,
                    isActive: app.isActive,
                    isHidden: app.isHidden,
                    isTerminated: app.isTerminated,
                    isRegular: app.activationPolicy == .regular,
                    launchDate: app.launchDate
                )
                let change = makeChange(info)
                Task { await self?.emit(change: change, info: info) }
            }
            observerTokens.append(token)
        }

        logger.debug("workspace", "subscribed to workspace notifications", ["count": "\(observerTokens.count)"])
        return stream
    }

    private func emit(change: StateChange, info: SystemApplicationInfo) {
        switch change {
        case .applicationTerminated(let id, _):
            continuation?.yield(.removeApplication(id))
        case .applicationLaunched, .applicationActivated, .applicationDeactivated,
             .applicationHidden, .applicationUnhidden:
            // Re-issuing the application list keeps `frontmost` and the hidden flags coherent;
            // it is a handful of cheap property reads, not an accessibility walk.
            let running = WorkspaceReader.runningApplications(regularOnly: true)
            let frontmost = WorkspaceReader.frontmostApplication()?.applicationID
            continuation?.yield(.applications(running.map { $0.toNode() }, frontmost: frontmost))
        default:
            continuation?.yield(.externalEvent(change, source: .workspace))
        }
        logger.trace("workspace", change.describedText, ["app": info.localizedName])
    }

    public func stopObserving() async {
        let center = NSWorkspace.shared.notificationCenter
        for token in observerTokens { center.removeObserver(token) }
        observerTokens.removeAll()
        continuation?.finish()
        continuation = nil
    }
}
