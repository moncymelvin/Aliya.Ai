import Foundation
import RobotIPC
import RobotKit

/// The daemon, behind the same contract as an in-process robot.
///
/// Every method here is a message. Nothing is decided locally: target resolution, approval, tier
/// selection and execution all happen in the daemon, and this type's entire job is to say what
/// was wanted and report what came back — without ever dressing a transport failure up as a
/// robot failure.
public final class RemoteRobot: RobotControlling {
    public let mode: RobotExecutionMode = .daemon

    public let connection: RobotConnection
    public let projection: ComputerStateProjection
    private let logger: RobotLogger
    /// Subscription preferences and out-of-band handlers.
    ///
    /// Held in an actor rather than as plain properties because notifications arrive on the
    /// connection's pump while callers mutate these from wherever they happen to be.
    private let subscriptionState = SubscriptionState()

    public init(
        connection: RobotConnection,
        projection: ComputerStateProjection = ComputerStateProjection(),
        logger: RobotLogger = .disabled
    ) {
        self.connection = connection
        self.projection = projection
        self.logger = logger
    }

    /// Connect, handshake, and arrange for the projection to survive a reconnection.
    @discardableResult
    public func connect() async throws -> HelloResult {
        let projection = self.projection
        let logger = self.logger

        await connection.onNotification { [weak self] method, params in
            await self?.handle(notification: method, params: params)
        }
        await connection.onReconnect { [weak self] _ in
            // The projection is behind by definition after a drop. It resumes from its own
            // cursor; nothing here decides what was missed.
            await projection.markDisconnected()
            logger.info("client", "resubscribing after reconnection")
            await self?.resubscribe()
        }

        return try await connection.connect()
    }

    // MARK: Subscription

    /// Subscribe to the daemon's event stream, resuming from the projection's cursor.
    @discardableResult
    public func subscribe(
        kinds: Set<EventKind> = [.state, .task],
        minimumLogLevel: LogLevel? = nil
    ) async throws -> EventsSubscribeResult {
        await subscriptionState.setPreferences(kinds: kinds, minimumLogLevel: minimumLogLevel)
        return try await subscribeReportingResult()
    }

    /// Subscribe and hand back what the daemon said, including whether we were behind.
    @discardableResult
    public func subscribeReportingResult() async throws -> EventsSubscribeResult {
        let (kinds, level) = await subscriptionState.preferences()
        let since = await projection.currentGeneration()

        let result = try await connection.send(
            .eventsSubscribe,
            params: EventsSubscribeParams(
                kinds: kinds,
                sinceGeneration: since > 0 ? since : nil,
                minimumLogLevel: level
            ),
            expecting: EventsSubscribeResult.self
        )
        if result.gapped {
            await projection.apply(gap: EventGapPayload(
                expectedGeneration: since, currentGeneration: result.generation, reason: .historyEvicted
            ))
            await resyncProjection()
        }
        return result
    }

    public func unsubscribe() async throws {
        try await connection.send(.eventsUnsubscribe, params: EmptyPayload())
    }

    /// Called for each task event. A GUI showing a running task's progress uses this.
    public func onTaskEvent(_ handler: @escaping @Sendable (TaskEventPayload) async -> Void) async {
        await subscriptionState.setTaskHandler(handler)
    }

    public func onLogEvent(_ handler: @escaping @Sendable (LogEvent) async -> Void) async {
        await subscriptionState.setLogHandler(handler)
    }

    /// Answer the daemon when it asks a human to approve something.
    ///
    /// The daemon has no way to reach a person; this client does. Install this before doing
    /// anything risky, or every risky action the daemon attempts — including ones started by a
    /// different client — will be denied for want of an approver.
    ///
    /// Set it before `connect()` where possible: the daemon can ask the moment the handshake
    /// declares the `approval` capability.
    public func onApprovalRequest(
        _ handler: @escaping @Sendable (ApprovalRequestPayload) async -> ApprovalDecisionWire
    ) async {
        await connection.onApprovalRequest(handler)
    }

    private func handle(notification method: RobotMethod, params: JSONValue?) async {
        guard let params else { return }
        switch method {
        case .eventState:
            guard let batch = try? params.decoded(as: StateEventBatch.self) else { return }
            if await !projection.apply(events: batch) {
                await resyncProjection()
            }
        case .eventGap:
            guard let gap = try? params.decoded(as: EventGapPayload.self) else { return }
            await projection.apply(gap: gap)
            await resyncProjection()
        case .eventTask:
            guard let event = try? params.decoded(as: TaskEventPayload.self) else { return }
            await subscriptionState.deliverTask(event)
        case .eventLog:
            guard let batch = try? params.decoded(as: LogEventBatch.self) else { return }
            await subscriptionState.deliverLogs(batch.events)
        default:
            logger.debug("client", "unhandled notification", ["method": method.rawValue])
        }
    }

    /// Re-subscribe after a reconnection, from the projection's cursor.
    ///
    /// Tolerates a daemon that does not serve events: the projection then stays fed by explicit
    /// observations instead, which is a degradation worth taking silently because the caller
    /// asked for state, not for a subscription.
    public func resubscribe() async {
        do {
            _ = try await subscribeReportingResult()
        } catch let error as RobotClientError {
            if case .methodUnavailable = error {
                logger.debug("client", "daemon does not serve events yet; projection will use snapshots")
                return
            }
            logger.warning("client", "could not subscribe to events", ["error": error.description])
        } catch {
            logger.warning("client", "could not subscribe to events", ["error": "\(error)"])
        }
    }

    /// Re-download a snapshot after a gap.
    ///
    /// Coalesced: while a resync is outstanding the projection rejects every event, and each
    /// rejection would otherwise request another snapshot. On a busy machine that is a storm of
    /// multi-megabyte transfers to fix one hole.
    private func resyncProjection() async {
        guard await subscriptionState.beginResync() else { return }
        defer { Task { await subscriptionState.endResync() } }
        guard let result = try? await requestSnapshot(scope: nil, includeElements: true) else { return }
        await projection.apply(snapshot: result)
    }

    private func requestSnapshot(scope: ObserveScope?, includeElements: Bool) async throws -> StateSnapshotResult {
        try await connection.send(
            .stateSnapshot,
            params: StateSnapshotParams(scope: scope, includeElements: includeElements),
            expecting: StateSnapshotResult.self
        )
    }

    // MARK: Observation

    public func observe(_ scope: ObserveScope) async throws -> ComputerState {
        let result = try await connection.send(
            .stateObserve,
            params: StateObserveParams(scope: scope, includeElements: true),
            expecting: StateSnapshotResult.self
        )
        await projection.apply(snapshot: result)
        return result.state
    }

    public func currentState() async throws -> ComputerState {
        let result = try await requestSnapshot(scope: nil, includeElements: true)
        await projection.apply(snapshot: result)
        return result.state
    }

    public func find(_ query: ElementQuery) async throws -> [ElementMatch] {
        try await connection.send(
            .stateFind,
            params: StateFindParams(query: query),
            expecting: StateFindResult.self
        ).matches
    }

    // MARK: Action

    public func perform(_ intent: RobotIntent, taskID: String?) async throws -> ActionResult {
        try await connection.send(
            .actionPerform,
            params: ActionPerformParams(intent: intent, taskID: taskID),
            expecting: ActionResultPayload.self
        ).result
    }

    public func waitFor(_ condition: StateCondition, timeout: TimeInterval) async throws -> ActionResult {
        try await connection.send(
            .actionWaitFor,
            params: ActionWaitForParams(condition: condition, timeoutSeconds: timeout),
            expecting: ActionResultPayload.self
        ).result
    }

    // MARK: Tasks

    public func startTask(goal: String, allowExternalReasoning: Bool) async throws -> String {
        try await connection.send(
            .taskStart,
            params: TaskStartParams(goal: goal, allowExternalReasoning: allowExternalReasoning),
            expecting: TaskStartResult.self
        ).taskID
    }

    public func awaitTask(_ taskID: String, timeout: TimeInterval?) async throws -> TaskResultPayload {
        try await connection.send(
            .taskAwait,
            params: TaskAwaitParams(taskID: taskID, timeoutSeconds: timeout),
            expecting: TaskResultPayload.self
        )
    }

    public func cancelTask(_ taskID: String) async throws {
        try await connection.send(.taskCancel, params: TaskIdentifierParams(taskID: taskID))
    }

    public func listTasks() async throws -> [TaskSummary] {
        try await connection.send(.taskList, params: EmptyPayload(), expecting: TaskListResult.self).tasks
    }

    // MARK: Control

    public func controlStatus() async throws -> ControlStatusResult {
        try await connection.send(.controlStatus, params: EmptyPayload(), expecting: ControlStatusResult.self)
    }

    public func pause() async throws -> ControlStatusResult {
        try await connection.send(.controlPause, params: EmptyPayload(), expecting: ControlStatusResult.self)
    }

    public func resume() async throws -> ControlStatusResult {
        try await connection.send(.controlResume, params: EmptyPayload(), expecting: ControlStatusResult.self)
    }

    public func stop(reason: String) async throws -> ControlStatusResult {
        try await connection.send(
            .controlStop, params: ControlStopParams(reason: reason), expecting: ControlStatusResult.self
        )
    }

    public func resetControl() async throws -> ControlStatusResult {
        try await connection.send(.controlReset, params: EmptyPayload(), expecting: ControlStatusResult.self)
    }

    // MARK: Introspection

    public func info() async throws -> DaemonInfoResult {
        try await connection.send(.daemonInfo, params: EmptyPayload(), expecting: DaemonInfoResult.self)
    }

    public func recentLogs(limit: Int, minimumLevel: LogLevel) async throws -> [LogEvent] {
        try await connection.send(
            .logTail,
            params: LogTailParams(limit: limit, minimumLevel: minimumLevel),
            expecting: LogTailResult.self
        ).events
    }

    public func connectedClients() async throws -> [ConnectedClientInfo] {
        try await connection.send(
            .daemonClients, params: EmptyPayload(), expecting: ConnectedClientsResult.self
        ).clients
    }

    public func realtimeStatus() async throws -> RealtimeStatusResult {
        try await connection.send(.realtimeState, params: EmptyPayload(), expecting: RealtimeStatusResult.self)
    }

    public func captureScreen(
        _ target: CaptureTarget, maximumLongestEdge: Int
    ) async throws -> ScreenCaptureResult {
        try await connection.send(
            .screenCapture,
            params: ScreenCaptureParams(target: target, maximumLongestEdge: maximumLongestEdge),
            expecting: ScreenCaptureResult.self
        )
    }

    public func simulators() async throws -> [SimulatorDevice] {
        try await connection.send(
            .simulatorList, params: EmptyPayload(), expecting: SimulatorListResult.self
        ).devices
    }

    public func simulatorApplications(device: String?) async throws -> [SimulatorApplication] {
        try await connection.send(
            .simulatorApplications, params: SimulatorDeviceParams(device: device),
            expecting: SimulatorApplicationsResult.self
        ).applications
    }

    public func simulatorLog(device: String?, lastSeconds: Int) async throws -> String {
        try await connection.send(
            .simulatorLog, params: SimulatorDeviceParams(device: device, lastSeconds: lastSeconds),
            expecting: SimulatorLogResult.self
        ).text
    }

    public func editorWorkspace() async throws -> EditorWorkspaceState {
        try await connection.send(
            .editorWorkspace, params: EmptyPayload(), expecting: EditorWorkspaceState.self
        )
    }

    // MARK: Browser

    public func browserTabs() async throws -> [BrowserTab] {
        try await connection.send(
            .browserTabs, params: EmptyPayload(), expecting: BrowserTabsResult.self
        ).tabs
    }

    public func browserPage(_ tab: BrowserTabID?) async throws -> BrowserPageState {
        try await connection.send(
            .browserPage, params: BrowserPageParams(tab: tab), expecting: BrowserPageState.self
        )
    }

    public func browserAccess() async throws -> (browser: String, level: BrowserAccessLevel, advice: String?) {
        let result = try await connection.send(
            .browserAccess, params: EmptyPayload(), expecting: BrowserAccessResult.self
        )
        return (result.browser, result.level, result.advice)
    }

    // MARK: Menus

    public func describeMenu(_ application: ApplicationSelector, path: [String]) async throws -> [MenuItemDescriptor] {
        try await connection.send(
            .menuDescribe,
            params: MenuDescribeParams(application: application, path: path),
            expecting: MenuDescribeResult.self
        ).items
    }

    public func readScreen(_ target: CaptureTarget) async throws -> TextRecognitionResult {
        try await connection.send(
            .screenRead, params: ScreenReadParams(target: target), expecting: TextRecognitionResult.self
        )
    }

    // MARK: Terminal sessions

    public func readTerminal(_ session: TerminalSessionID, since cursor: Int?) async throws -> TerminalOutput {
        try await connection.send(
            .terminalRead,
            params: TerminalReadParams(session: session, cursor: cursor),
            expecting: TerminalOutput.self
        )
    }

    public func listTerminals() async throws -> [TerminalSessionInfo] {
        try await connection.send(
            .terminalList, params: EmptyPayload(), expecting: TerminalListResult.self
        ).sessions
    }

    // MARK: Skills

    public func listSkills(status: String?) async throws -> [SkillSummary] {
        try await connection.send(
            .skillsList, params: SkillsListParams(status: status), expecting: SkillsListResult.self
        ).skills
    }

    public func skillDocument(id: String) async throws -> SkillDocumentResult {
        try await connection.send(
            .skillsGet, params: SkillIdentifierParams(id: id), expecting: SkillDocumentResult.self
        )
    }

    public func saveSkill(document: JSONValue, trusted: Bool) async throws -> SkillsSaveResult {
        try await connection.send(
            .skillsSave,
            params: SkillsSaveParams(document: document, trusted: trusted),
            expecting: SkillsSaveResult.self
        )
    }

    public func deleteSkill(id: String) async throws {
        try await connection.send(.skillsDelete, params: SkillIdentifierParams(id: id))
    }

    public func skillRuns(skillID: String, limit: Int) async throws -> [SkillRunSummary] {
        try await connection.send(
            .skillsRuns,
            params: SkillRunsParams(skillID: skillID, limit: limit),
            expecting: SkillRunsResult.self
        ).runs
    }

    public func runSkill(id: String, goal: String?) async throws -> TaskResultPayload {
        try await connection.send(
            .skillsRun, params: SkillRunParams(skillID: id, goal: goal),
            expecting: TaskResultPayload.self
        )
    }

    public func skillFailures(skillID: String) async throws -> [SkillFailure] {
        try await connection.send(
            .skillsRuns,
            params: SkillRunsParams(skillID: skillID, limit: 100),
            expecting: SkillRunsResult.self
        ).failures
    }

    // MARK: Events

    public func stateEvents() async -> AsyncStream<StateEvent> {
        await projection.events()
    }

    // MARK: Lifecycle

    /// Disconnects this client. It does **not** stop the daemon, and it does not stop any task
    /// this client started — that is the point of them living there.
    public func shutdown() async {
        await connection.close()
    }
}

/// Subscription preferences and handlers for a `RemoteRobot`.
private actor SubscriptionState {
    private var kinds: Set<EventKind> = [.state, .task]
    private var minimumLogLevel: LogLevel?
    private var taskHandler: (@Sendable (TaskEventPayload) async -> Void)?
    private var logHandler: (@Sendable (LogEvent) async -> Void)?
    private var isResyncing = false

    /// Returns false when a resync is already under way.
    func beginResync() -> Bool {
        guard !isResyncing else { return false }
        isResyncing = true
        return true
    }

    func endResync() { isResyncing = false }

    func setPreferences(kinds: Set<EventKind>, minimumLogLevel: LogLevel?) {
        self.kinds = kinds
        self.minimumLogLevel = minimumLogLevel
    }

    func preferences() -> (Set<EventKind>, LogLevel?) { (kinds, minimumLogLevel) }

    func setTaskHandler(_ handler: @escaping @Sendable (TaskEventPayload) async -> Void) {
        taskHandler = handler
    }

    func setLogHandler(_ handler: @escaping @Sendable (LogEvent) async -> Void) {
        logHandler = handler
    }

    func deliverTask(_ event: TaskEventPayload) async {
        await taskHandler?(event)
    }

    func deliverLogs(_ events: [LogEvent]) async {
        guard let logHandler else { return }
        for event in events { await logHandler(event) }
    }
}
