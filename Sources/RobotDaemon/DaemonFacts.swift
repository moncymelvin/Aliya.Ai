import Foundation
import RobotIPC
import RobotKit

/// Daemon-level facts and the shutdown signal.
///
/// Separate from the backend because these are properties of the *process*, not of the robot:
/// how long it has been up, how many clients are attached, whether it came up in safe mode.
public actor DaemonFacts {
    public nonisolated let daemonVersion: String
    public nonisolated let startedAt: Date
    public nonisolated let processIdentifier: Int32
    /// True when the daemon came up after repeated crashes: socket serving, but no autonomous
    /// work. Wired in M6; reported from the start so clients can render it without a protocol
    /// change later.
    public nonisolated let isSafeMode: Bool
    /// Methods this build actually serves, so a newer client can degrade rather than discover
    /// gaps one failed call at a time.
    public nonisolated let implementedMethods: [RobotMethod]

    private var clientCount = 0
    /// Who has completed a handshake, by session. Identity only — the roster exists so a control
    /// surface can show "Claude Desktop is connected" from the daemon's own records.
    private var clients: [String: ConnectedClientInfo] = [:]
    private var shutdownHandler: (@Sendable (Bool) async -> Void)?

    public init(
        daemonVersion: String,
        startedAt: Date = Date(),
        processIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier,
        isSafeMode: Bool = false,
        implementedMethods: [RobotMethod]
    ) {
        self.daemonVersion = daemonVersion
        self.startedAt = startedAt
        self.processIdentifier = processIdentifier
        self.isSafeMode = isSafeMode
        self.implementedMethods = implementedMethods
    }

    public func connectedClientCount() -> Int { clientCount }

    public func setConnectedClientCount(_ count: Int) { clientCount = count }

    public func registerClient(_ info: ConnectedClientInfo) { clients[info.sessionID] = info }

    public func unregisterClient(sessionID: String) { clients[sessionID] = nil }

    /// Everyone who has completed a handshake, oldest connection first.
    public func connectedClients() -> [ConnectedClientInfo] {
        clients.values.sorted { $0.connectedAt < $1.connectedAt }
    }

    public func onShutdown(_ handler: @escaping @Sendable (Bool) async -> Void) {
        shutdownHandler = handler
    }

    public func requestShutdown(graceful: Bool) async {
        await shutdownHandler?(graceful)
    }

    public nonisolated func info(backend: BackendFacts, connectedClients: Int) -> DaemonInfoResult {
        DaemonInfoResult(
            daemonVersion: daemonVersion,
            processIdentifier: processIdentifier,
            startedAt: startedAt,
            uptimeSeconds: Date().timeIntervalSince(startedAt),
            accessProfile: backend.accessProfile,
            isSafeMode: isSafeMode,
            connectedClients: connectedClients,
            applicationCount: backend.applicationCount,
            windowCount: backend.windowCount,
            elementCount: backend.elementCount,
            generation: backend.generation,
            permissions: backend.permissions,
            reasoning: backend.reasoning
        )
    }

    /// Everything the daemon serves today.
    ///
    /// A client reads this list and degrades rather than discovering a gap one failed call at a
    /// time. Client-to-daemon methods only — see `requestedMethods` for the other direction.
    public static let implementedMethods: [RobotMethod] = [
        .daemonHello, .daemonInfo, .daemonShutdown, .daemonClients,
        .controlStatus, .controlPause, .controlResume, .controlStop, .controlReset,
        .stateSnapshot, .stateObserve, .stateFind,
        .actionPerform, .actionWaitFor,
        .taskStart, .taskAwait, .taskCancel, .taskList,
        .skillsList, .skillsGet, .skillsSave, .skillsDelete, .skillsRuns, .skillsRun,
        .logTail,
        .eventsSubscribe, .eventsUnsubscribe,
        .terminalRead, .terminalList,
        .menuDescribe, .screenRead,
        .browserTabs, .browserPage, .browserAccess,
        .editorWorkspace,
        .screenCapture, .realtimeState,
        .simulatorList, .simulatorApplications, .simulatorLog,
    ]

    /// Methods this daemon may send *to* a client.
    ///
    /// Kept apart from `implementedMethods`, which answers "what may I call". A client that
    /// found `approval.request` in that list would be invited to call something it can only
    /// receive. This answers the different and equally necessary question: what will this daemon
    /// ask of me, and does declaring a capability therefore mean anything.
    public static let requestedMethods: [RobotMethod] = [.approvalRequest]
}
