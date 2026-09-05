import Darwin
import Foundation
import RobotIPC
import RobotKit
@testable import RobotDaemon

/// A backend with no robot behind it.
///
/// The integration tests below exercise a *real* socket, real peer-identity extraction and the
/// real policy. What they deliberately do not exercise is accessibility permissions and a SQLite
/// store, because the subject is the security boundary, not the robot behind it. Substituting the
/// backend is what keeps these tests hermetic without weakening the part being tested.
actor StubBackend: DaemonBackend {
    private(set) var pauseCount = 0
    private(set) var stopReasons: [String] = []
    private(set) var observedScopes: [ObserveScope] = []
    private var mode: ControlModeWire = .running
    private var state: ComputerState

    var findResult: [ElementMatch] = []
    var observeError: RobotError?

    init(state: ComputerState = StubBackend.sampleState()) {
        self.state = state
    }

    func facts() async -> BackendFacts {
        let counts = state.counts
        return BackendFacts(
            accessProfile: "guarded",
            applicationCount: counts.applications,
            windowCount: counts.windows,
            elementCount: counts.elements,
            generation: 41822,
            permissions: [
                PermissionStatus(kind: .accessibility, isGranted: true, canPrompt: false, detail: "granted"),
            ]
        )
    }

    func controlStatus() async -> ControlStatusResult { ControlStatusResult(mode: mode) }

    func pause() async -> ControlStatusResult {
        pauseCount += 1
        mode = .paused
        return ControlStatusResult(mode: mode)
    }

    func resume() async -> ControlStatusResult {
        mode = .running
        return ControlStatusResult(mode: mode)
    }

    func stop(reason: String) async -> ControlStatusResult {
        stopReasons.append(reason)
        mode = .stopped
        return ControlStatusResult(mode: mode, reason: reason)
    }

    func reset() async -> ControlStatusResult {
        mode = .running
        return ControlStatusResult(mode: mode)
    }

    func snapshot(scope: ObserveScope?, includeElements: Bool) async throws -> StateSnapshotResult {
        var result = state
        if let scope { result = result.scoped(to: scope) }
        if !includeElements { result = result.withoutElements() }
        return StateSnapshotResult(generation: 41822, state: result, elementsOmitted: !includeElements)
    }

    func observe(scope: ObserveScope, includeElements: Bool) async throws -> StateSnapshotResult {
        observedScopes.append(scope)
        if let observeError { throw observeError }
        return try await snapshot(scope: scope, includeElements: includeElements)
    }

    func find(query: ElementQuery, refresh: Bool) async throws -> StateFindResult {
        StateFindResult(matches: findResult, generation: 41822, searched: state.elements.count)
    }

    func setFindResult(_ matches: [ElementMatch]) { findResult = matches }
    func setObserveError(_ error: RobotError?) { observeError = error }

    // MARK: Action

    private(set) var performedIntents: [RobotIntent] = []
    var performResult: ActionResult?
    /// Ask before acting, the way the real engine's approval policy does.
    ///
    /// Set by tests that need an action to require a decision from the very client that asked
    /// for it — the shape that deadlocks a connection whose read loop awaits each request.
    private var approvalGate: (@Sendable (ApprovalRequest) async -> ApprovalDecision)?

    func setPerformResult(_ result: ActionResult?) { performResult = result }

    func setApprovalGate(_ gate: @escaping @Sendable (ApprovalRequest) async -> ApprovalDecision) {
        approvalGate = gate
    }

    func perform(intent: RobotIntent, taskID: String?, dryRun: Bool, deadline: Date?, excludingExecutors: [String]) async throws -> ActionResultPayload {
        if let approvalGate {
            let decision = await approvalGate(ApprovalRequest(
                intent: intent, risk: intent.riskLevel,
                resolvedTarget: intent.describedText, taskID: taskID
            ))
            if case .denied(let reason) = decision {
                performedIntents.append(intent)
                return ActionResultPayload(
                    result: ActionResult(
                        intentDescription: intent.describedText, success: false,
                        error: .approvalDenied(intent: intent.describedText,
                                               risk: intent.riskLevel, reason: reason)
                    ),
                    generation: 41822, wasDryRun: dryRun
                )
            }
        }
        performedIntents.append(intent)
        let result = performResult ?? ActionResult(
            intentDescription: intent.describedText, success: true,
            executionMethod: ExecutionMethod(executorID: "stub", tier: .nativeAPI, detail: "stub"),
            duration: 0.01, confidence: 1, riskLevel: intent.riskLevel
        )
        return ActionResultPayload(result: result, generation: 41822, wasDryRun: dryRun)
    }

    func waitFor(condition: StateCondition, timeout: TimeInterval) async throws -> ActionResultPayload {
        ActionResultPayload(
            result: ActionResult(intentDescription: "wait for \(condition.describedText)", success: true),
            generation: 41822
        )
    }

    // MARK: Tasks — deliberately slow, so a test can prove a task outlives its client

    private var tasks: [String: (goal: String, phase: TaskPhase, started: Date)] = [:]
    private var taskResults: [String: TaskResultPayload] = [:]
    private var taskWork: [String: Task<Void, Never>] = [:]
    private(set) var disconnectedSessions: [String] = []
    var taskDuration: TimeInterval = 0.2

    func setTaskDuration(_ seconds: TimeInterval) { taskDuration = seconds }

    func startTask(goal: String, allowExternalReasoning: Bool, originSessionID: String?) async throws -> TaskStartResult {
        let taskID = UUID().uuidString
        tasks[taskID] = (goal, .running, Date())
        let duration = taskDuration
        taskWork[taskID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            await self?.finishTask(taskID, goal: goal)
        }
        return TaskStartResult(taskID: taskID)
    }

    private func finishTask(_ taskID: String, goal: String) {
        guard tasks[taskID] != nil else { return }
        tasks[taskID]?.phase = .finished
        taskResults[taskID] = TaskResultPayload(
            goal: goal, taskID: taskID, success: true, strategy: .parsedIntent,
            durationSeconds: taskDuration, trace: ["stub completed"]
        )
    }

    func awaitTask(taskID: String, timeout: TimeInterval?) async throws -> TaskResultPayload {
        guard tasks[taskID] != nil else {
            throw RPCError(code: .taskNotFound, message: "no such task", data: ["taskID": .string(taskID)])
        }
        let deadline = Date().addingTimeInterval(timeout ?? 30)
        while Date() < deadline {
            if let result = taskResults[taskID] { return result }
            try? await Task.sleep(for: .milliseconds(20))
        }
        throw RPCError(code: .internalError, message: "timed out waiting for task")
    }

    func cancelTask(taskID: String) async throws {
        taskWork[taskID]?.cancel()
        tasks[taskID]?.phase = .cancelled
    }

    func listTasks() async throws -> TaskListResult {
        TaskListResult(tasks: tasks.map { id, entry in
            TaskSummary(taskID: id, goal: entry.goal, phase: entry.phase, startedAt: entry.started)
        })
    }


    // MARK: Menus

    var menuItems: [MenuItemDescriptor] = []
    func setMenuItems(_ items: [MenuItemDescriptor]) { menuItems = items }

    func describeMenu(application: ApplicationSelector, path: [String]) async throws -> MenuDescribeResult {
        MenuDescribeResult(path: path, items: menuItems)
    }

    // MARK: Screen

    var screenText: TextRecognitionResult = TextRecognitionResult()
    func setScreenText(_ result: TextRecognitionResult) { screenText = result }
    func readScreen(target: CaptureTarget) async throws -> TextRecognitionResult { screenText }

    var editorState = EditorWorkspaceState(editor: "stub")
    func setEditorWorkspace(_ state: EditorWorkspaceState) { editorState = state }
    func editorWorkspace() async throws -> EditorWorkspaceState { editorState }

    // MARK: Simulators

    var simulatorDevices: [SimulatorDevice] = []
    func setSimulatorDevices(_ devices: [SimulatorDevice]) { simulatorDevices = devices }
    func simulatorList() async throws -> SimulatorListResult { SimulatorListResult(devices: simulatorDevices) }
    func simulatorApplications(device: String?) async throws -> SimulatorApplicationsResult {
        SimulatorApplicationsResult()
    }
    func simulatorLog(device: String?, lastSeconds: Int) async throws -> SimulatorLogResult {
        SimulatorLogResult()
    }

    func runSkill(id: String, goal: String?) async throws -> TaskResultPayload {
        TaskResultPayload(
            goal: goal ?? id, taskID: "test", success: true, strategy: .storedSkill,
            durationSeconds: 0
        )
    }

    // MARK: Introspection & screen

    func captureScreen(target: CaptureTarget, maximumLongestEdge: Int) async throws -> ScreenCaptureResult {
        ScreenCaptureResult(pngBase64: "", pixelWidth: 0, pixelHeight: 0,
                            region: RobotRect(x: 0, y: 0, width: 0, height: 0))
    }
    func realtimeStatus() async -> RealtimeStatusResult { RealtimeStatusResult(active: false) }

    // MARK: Browser

    var browserTabList: [BrowserTab] = []
    var browserPageState = BrowserPageState(tab: BrowserTabID(windowIndex: 1, tabIndex: 1))
    func setBrowserTabs(_ tabs: [BrowserTab]) { browserTabList = tabs }
    func setBrowserPage(_ page: BrowserPageState) { browserPageState = page }

    func browserTabs() async throws -> BrowserTabsResult { BrowserTabsResult(tabs: browserTabList) }
    func browserPage(tab: BrowserTabID?) async throws -> BrowserPageState { browserPageState }
    func browserAccess() async -> BrowserAccessResult {
        BrowserAccessResult(browser: "stub", level: .document)
    }

    // MARK: Terminal sessions

    var terminalSessions: [TerminalSessionInfo] = []
    var terminalOutput: TerminalOutput?

    func setTerminalOutput(_ output: TerminalOutput?) { terminalOutput = output }
    func setTerminalSessions(_ sessions: [TerminalSessionInfo]) { terminalSessions = sessions }

    func readTerminal(session: TerminalSessionID, cursor: Int?) async throws -> TerminalOutput {
        guard let terminalOutput else {
            throw RobotError.invalidArgument("no terminal session named \(session)")
        }
        return terminalOutput
    }

    func listTerminals() async -> TerminalListResult {
        TerminalListResult(sessions: terminalSessions)
    }

    func clientDisconnected(sessionID: String) async {
        disconnectedSessions.append(sessionID)
    }

    func taskPhase(_ taskID: String) -> TaskPhase? { tasks[taskID]?.phase }

    // MARK: Skills

    private var skills: [String: JSONValue] = [:]
    private var skillSummaries: [String: SkillSummary] = [:]

    func listSkills(status: String?) async throws -> SkillsListResult {
        let all = skillSummaries.values.filter { status == nil || $0.status == status }
        return SkillsListResult(skills: all.sorted { $0.name < $1.name })
    }

    func skillDocument(id: String) async throws -> SkillDocumentResult {
        guard let document = skills[id], let summary = skillSummaries[id] else {
            throw RPCError(code: .invalidParams, message: "no skill with that id", data: ["id": .string(id)])
        }
        return SkillDocumentResult(summary: summary, document: document)
    }

    func saveSkill(document: JSONValue, trusted: Bool) async throws -> SkillsSaveResult {
        guard let id = document["id"]?.stringValue, let name = document["name"]?.stringValue else {
            throw RPCError.invalidParams("a skill document needs id and name")
        }
        let claimed = document["status"]?.stringValue ?? "candidate"
        let downgraded = claimed == "active" && !trusted
        let summary = SkillSummary(
            id: id, name: name, description: "", status: downgraded ? "candidate" : claimed,
            version: 1, successCount: 0, failureCount: 0, confidence: 0.5,
            triggerPhrases: [], updatedAt: Date()
        )
        skills[id] = document
        skillSummaries[id] = summary
        return SkillsSaveResult(summary: summary, downgradedToCandidate: downgraded)
    }

    func deleteSkill(id: String) async throws {
        skills[id] = nil
        skillSummaries[id] = nil
    }

    func skillRuns(skillID: String, limit: Int) async throws -> SkillRunsResult {
        SkillRunsResult(runs: [])
    }

    // MARK: Logs

    func tailLog(limit: Int, minimumLevel: LogLevel, taskID: String?) async throws -> LogTailResult {
        LogTailResult(events: [
            LogEvent(level: .info, category: "stub", message: "hello", taskID: taskID),
        ])
    }


    // MARK: Events

    private var stateContinuation: AsyncStream<[StateEvent]>.Continuation?
    private var taskContinuation: AsyncStream<TaskEventPayload>.Continuation?
    private var history: [StateEvent] = []
    private var generation: UInt64 = 100
    /// Small on purpose, so a test can force history overflow without emitting hundreds of
    /// events.
    var historyLimit = 8

    func setHistoryLimit(_ limit: Int) { historyLimit = limit }

    func stateEvents() async -> AsyncStream<[StateEvent]> {
        let (stream, continuation) = AsyncStream<[StateEvent]>.makeStream(bufferingPolicy: .bufferingNewest(512))
        stateContinuation = continuation
        return stream
    }

    func taskEvents() async -> AsyncStream<TaskEventPayload> {
        let (stream, continuation) = AsyncStream<TaskEventPayload>.makeStream(bufferingPolicy: .bufferingNewest(512))
        taskContinuation = continuation
        return stream
    }

    func events(since generation: UInt64) async -> [StateEvent] {
        history.filter { $0.generation > generation }
    }

    func currentGeneration() async -> UInt64 { generation }

    func oldestReplayableGeneration() async -> UInt64 {
        history.first?.generation ?? (generation &+ 1)
    }

    /// Emit several changes as one mutation, sharing a generation — the shape the real graph
    /// produces when, say, an application is activated.
    @discardableResult
    func emitStateChanges(_ changes: [StateChange]) -> UInt64 {
        generation &+= 1
        let events = changes.map {
            StateEvent(change: $0, source: .accessibility, generation: generation)
        }
        history.append(contentsOf: events)
        if history.count > historyLimit {
            history.removeFirst(history.count - historyLimit)
        }
        stateContinuation?.yield(events)
        return generation
    }

    /// Emit a state change, advancing the generation as the real graph would.
    @discardableResult
    func emitStateChange(_ change: StateChange) -> UInt64 {
        generation &+= 1
        let event = StateEvent(change: change, source: .accessibility, generation: generation)
        history.append(event)
        if history.count > historyLimit {
            history.removeFirst(history.count - historyLimit)
        }
        stateContinuation?.yield([event])
        return generation
    }

    /// Advance the generation *without* publishing, so a subscriber's cursor falls out of
    /// history — the condition that must produce a gap rather than a partial replay.
    func advanceHistoryPastRetention(by count: Int) {
        for index in 0..<count {
            generation &+= 1
            let windowID = WindowID(
                application: ApplicationID(bundleIdentifier: "com.example.App"),
                discriminator: "overflow\(index)"
            )
            history.append(StateEvent(
                change: .windowOpened(windowID, title: "overflow \(index)"),
                source: .accessibility, generation: generation
            ))
        }
        if history.count > historyLimit {
            history.removeFirst(history.count - historyLimit)
        }
    }

    func emitTaskEvent(_ event: TaskEventPayload) {
        taskContinuation?.yield(event)
    }

    static func sampleState() -> ComputerState {
        let appID = ApplicationID(bundleIdentifier: "com.example.App")
        let windowID = WindowID(application: appID, discriminator: "n1")
        var state = ComputerState(
            generation: 41822,
            applications: [appID: ApplicationNode(
                id: appID, name: "App", bundleIdentifier: appID.rawValue,
                processIdentifier: 99, isActive: true, windows: [windowID]
            )],
            windows: [windowID: WindowNode(id: windowID, applicationID: appID, title: "Main", isFocused: true)],
            frontmostApplication: appID,
            focusedWindow: windowID
        )
        let element = UIElementNode(
            id: ElementID(rawValue: "e1"), role: .button, rawRole: "AXButton", label: "Continue",
            applicationID: appID, windowID: windowID
        )
        state.elements = [element.id: element]
        return state
    }
}

/// A real client on a real Unix socket.
///
/// Deliberately built on raw `socket`/`connect`/`read`/`write` rather than on the daemon's own
/// transport: a test that drives the server with the server's own code cannot catch a framing or
/// blocking mistake that both sides make consistently.
final class TestSocketClient: @unchecked Sendable {
    private var descriptor: Int32
    private var framer = NDJSONFramer()
    private var buffered: [Data] = []

    init(path: String, timeout: TimeInterval = 5) throws {
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw TestClientError.failed("socket: \(errno)") }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard SocketPath.fillPath(path, into: &address) else {
            Darwin.close(descriptor)
            throw TestClientError.failed("path too long for sun_path: \(path)")
        }

        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(descriptor, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw TestClientError.failed("connect(\(path)): \(String(cString: strerror(code)))")
        }

        // Bounded reads, so a test can never hang the suite waiting for a message that will not
        // arrive.
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        // Writing into a socket the daemon has closed would otherwise raise SIGPIPE and take the
        // whole test process down with it.
        var noSignal: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { close() }

    func send(_ envelope: RPCEnvelope) throws {
        try sendRaw(NDJSONFramer.frame(RPCCodec.encode(envelope)))
    }

    /// Write bytes exactly as given — used to feed the server malformed and oversized input.
    func sendRaw(_ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, base.advanced(by: offset), buffer.count - offset)
                guard written > 0 else { throw TestClientError.failed("write: \(errno)") }
                offset += written
            }
        }
    }

    /// Read one complete message, or nil if the peer closed or the timeout elapsed.
    func receive() throws -> RPCEnvelope? {
        if !buffered.isEmpty {
            return try RPCCodec.decode(buffered.removeFirst())
        }
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                let frames = try framer.append(Data(chunk[0..<count]))
                buffered.append(contentsOf: frames)
                if !buffered.isEmpty {
                    return try RPCCodec.decode(buffered.removeFirst())
                }
                continue
            }
            return nil   // EOF or timeout
        }
    }

    /// Complete the handshake and return the daemon's answer.
    @discardableResult
    func handshake(
        client: String = "test-client",
        capabilities: Set<ClientCapability> = [.events]
    ) throws -> HelloResult {
        try send(try RPCEnvelope.request(
            id: .string("hello"), method: .daemonHello,
            params: HelloParams(client: client, clientVersion: "0.0.1", capabilities: capabilities)
        ))
        guard let response = try receive() else { throw TestClientError.failed("no handshake response") }
        guard let result = response.result else {
            throw TestClientError.failed("handshake failed: \(response.error?.description ?? "unknown")")
        }
        return try result.decoded(as: HelloResult.self)
    }

    func call<P: Encodable>(_ method: RobotMethod, params: P, id: String = UUID().uuidString) throws -> RPCEnvelope {
        try send(try RPCEnvelope.request(id: .string(id), method: method, params: params))
        guard let response = try receive() else { throw TestClientError.failed("no response to \(method.rawValue)") }
        return response
    }

    func call(_ method: RobotMethod, id: String = UUID().uuidString) throws -> RPCEnvelope {
        try call(method, params: EmptyPayload(), id: id)
    }

    func close() {
        if descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
    }
}

enum TestClientError: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        if case .failed(let text) = self { return text }
        return "failed"
    }
}

/// A short-lived directory for a socket.
///
/// `/tmp` rather than `NSTemporaryDirectory()` for a specific reason: the per-user temporary
/// directory is around 50 characters before anything is appended, and `sun_path` holds 104. A
/// UUID-named subdirectory plus `control.sock` overruns it, and `bind()` would silently truncate.
struct TemporarySocketDirectory {
    let url: URL

    init() throws {
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        url = URL(fileURLWithPath: "/tmp/airobot-t-\(suffix)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    var socketPath: String { url.appendingPathComponent("control.sock").path }
    var lockPath: String { url.appendingPathComponent("daemon.lock").path }

    func cleanUp() {
        try? FileManager.default.removeItem(at: url)
    }
}
