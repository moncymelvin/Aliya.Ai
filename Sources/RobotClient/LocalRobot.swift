import Foundation
import RobotEngine
import RobotIPC
import RobotKit
import RobotSkills

/// The in-process robot behind the shared contract.
///
/// A wrapper rather than a conformance on `Robot` itself, so `RobotEngine` needs no knowledge of
/// the client abstraction. It also gives the two paths one place to be compared: everything here
/// is a direct call, and `RemoteRobot` does the same thing over a socket. If the two ever
/// disagree, it is visible in these two files rather than spread through the CLI.
public struct LocalRobot: RobotControlling {
    public let mode: RobotExecutionMode = .embedded
    public let robot: Robot
    private let accessProfileName: String

    public init(robot: Robot, accessProfileName: String = "guarded") {
        self.robot = robot
        self.accessProfileName = accessProfileName
    }

    // MARK: Observation

    public func observe(_ scope: ObserveScope) async throws -> ComputerState {
        do {
            return try await robot.observe(scope)
        } catch let error as RobotError {
            throw RobotClientError.actionFailed(error)
        }
    }

    public func currentState() async throws -> ComputerState {
        await robot.getState()
    }

    public func find(_ query: ElementQuery) async throws -> [ElementMatch] {
        do {
            return try await robot.find(query)
        } catch let error as RobotError {
            throw RobotClientError.actionFailed(error)
        }
    }

    // MARK: Action

    /// Note this never throws for a *robot* failure: an action that did not work is a result
    /// with `success == false`, not an error. Only transport-shaped problems throw, and in this
    /// path there are none.
    public func perform(_ intent: RobotIntent, taskID: String?) async throws -> ActionResult {
        await robot.perform(intent, taskID: taskID)
    }

    public func perform(
        _ intent: RobotIntent, excludingExecutors: Set<String>, taskID: String?
    ) async throws -> ActionResult {
        await robot.perform(intent, excludingExecutors: excludingExecutors, taskID: taskID)
    }

    public func waitFor(_ condition: StateCondition, timeout: TimeInterval) async throws -> ActionResult {
        await robot.waitFor(condition, timeout: timeout)
    }

    // MARK: Tasks

    public func startTask(goal: String, allowExternalReasoning: Bool) async throws -> String {
        await robot.startTask(goal: goal, allowExternalReasoning: allowExternalReasoning)
    }

    public func awaitTask(_ taskID: String, timeout: TimeInterval?) async throws -> TaskResultPayload {
        do {
            return try await robot.awaitTask(taskID, timeout: timeout).payload
        } catch let error as RobotError {
            if case .invalidArgument = error { throw RobotClientError.taskNotFound(taskID: taskID) }
            if case .timeout(_, let seconds) = error { throw RobotClientError.timedOut(seconds: seconds) }
            throw RobotClientError.actionFailed(error)
        }
    }

    public func cancelTask(_ taskID: String) async throws {
        await robot.cancelTask(taskID)
    }

    public func listTasks() async throws -> [TaskSummary] {
        await robot.taskSummaries()
    }

    // MARK: Control

    public func controlStatus() async throws -> ControlStatusResult {
        ControlStatusResult(mode: Self.wire(await robot.controlMode()))
    }

    public func pause() async throws -> ControlStatusResult {
        await robot.pause()
        return try await controlStatus()
    }

    public func resume() async throws -> ControlStatusResult {
        await robot.resume()
        return try await controlStatus()
    }

    public func stop(reason: String) async throws -> ControlStatusResult {
        await robot.emergencyStop(reason: reason)
        var status = try await controlStatus()
        status.reason = reason
        return status
    }

    public func resetControl() async throws -> ControlStatusResult {
        await robot.resetControl()
        return try await controlStatus()
    }

    private static func wire(_ mode: RobotControl.Mode) -> ControlModeWire {
        switch mode {
        case .running: return .running
        case .paused: return .paused
        case .stopped: return .stopped
        }
    }

    // MARK: Introspection

    public func info() async throws -> DaemonInfoResult {
        let state = await robot.getState()
        let counts = state.counts
        return DaemonInfoResult(
            daemonVersion: "embedded",
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            startedAt: Date(),
            uptimeSeconds: 0,
            accessProfile: accessProfileName,
            connectedClients: 1,
            applicationCount: counts.applications,
            windowCount: counts.windows,
            elementCount: counts.elements,
            generation: await robot.runtime.currentGeneration(),
            permissions: await robot.permissionStatuses(),
            reasoning: await robot.reasoningStatus()
        )
    }

    public func recentLogs(limit: Int, minimumLevel: LogLevel) async throws -> [LogEvent] {
        robot.recentLogs(limit: limit, minimumLevel: minimumLevel)
    }

    public func connectedClients() async throws -> [ConnectedClientInfo] { [] }

    public func realtimeStatus() async throws -> RealtimeStatusResult {
        await robot.realtimeStatus()
    }

    public func captureScreen(
        _ target: CaptureTarget, maximumLongestEdge: Int
    ) async throws -> ScreenCaptureResult {
        try await robot.captureScreen(target, maximumLongestEdge: maximumLongestEdge)
    }

    public func simulators() async throws -> [SimulatorDevice] { try await robot.simulators() }
    public func simulatorApplications(device: String?) async throws -> [SimulatorApplication] {
        try await robot.simulatorApplications(device: device)
    }
    public func simulatorLog(device: String?, lastSeconds: Int) async throws -> String {
        try await robot.simulatorLog(device: device, lastSeconds: lastSeconds)
    }

    public func editorWorkspace() async throws -> EditorWorkspaceState {
        try await robot.editorWorkspace()
    }

    // MARK: Browser

    public func browserTabs() async throws -> [BrowserTab] { try await robot.browserTabs() }
    public func browserPage(_ tab: BrowserTabID?) async throws -> BrowserPageState {
        try await robot.browserPage(tab)
    }
    public func browserAccess() async throws -> (browser: String, level: BrowserAccessLevel, advice: String?) {
        await robot.browserAccess()
    }

    // MARK: Menus

    public func describeMenu(_ application: ApplicationSelector, path: [String]) async throws -> [MenuItemDescriptor] {
        try await robot.describeMenu(application, path: path)
    }

    public func readScreen(_ target: CaptureTarget) async throws -> TextRecognitionResult {
        try await robot.readScreen(target)
    }

    // MARK: Terminal sessions

    public func readTerminal(_ session: TerminalSessionID, since cursor: Int?) async throws -> TerminalOutput {
        try await robot.readTerminal(session, since: cursor)
    }

    public func listTerminals() async throws -> [TerminalSessionInfo] {
        await robot.terminalSessions()
    }

    // MARK: Skills

    public func listSkills(status: String?) async throws -> [SkillSummary] {
        let wanted = status.flatMap { Skill.Status(rawValue: $0) }
        if status != nil, wanted == nil {
            throw RobotClientError.invalidRequest(detail: "unknown skill status \"\(status ?? "")\"")
        }
        return try await robot.skillStore.allSkills(status: wanted).map(\.summary)
    }

    public func skillDocument(id: String) async throws -> SkillDocumentResult {
        guard let skill = try await robot.skillStore.skill(id: id) else {
            throw RobotClientError.invalidRequest(detail: "no skill with id \(id)")
        }
        return SkillDocumentResult(summary: skill.summary, document: try JSONValue(encoding: skill))
    }

    public func saveSkill(document: JSONValue, trusted: Bool) async throws -> SkillsSaveResult {
        var skill: Skill
        do {
            skill = try document.decoded(as: Skill.self)
        } catch {
            throw RobotClientError.invalidRequest(detail: "not a valid skill document: \(error)")
        }
        // Same rule as the daemon path: a document's own claim to be proven grants nothing.
        var downgraded = false
        if skill.status == .active, !trusted {
            skill.status = .candidate
            downgraded = true
        }
        try await robot.skillStore.save(skill)
        return SkillsSaveResult(summary: skill.summary, downgradedToCandidate: downgraded)
    }

    public func deleteSkill(id: String) async throws {
        try await robot.skillStore.deleteSkill(id: id)
    }

    public func skillRuns(skillID: String, limit: Int) async throws -> [SkillRunSummary] {
        try await robot.skillStore.runs(forSkill: skillID, limit: limit).map(\.summary)
    }

    public func runSkill(id: String, goal: String?) async throws -> TaskResultPayload {
        try await robot.runSkill(id: id, goal: goal).payload
    }

    public func skillFailures(skillID: String) async throws -> [SkillFailure] {
        try await robot.skillStore.failures(forSkill: skillID)
    }

    // MARK: Events

    public func stateEvents() async -> AsyncStream<StateEvent> {
        await robot.stateEvents()
    }

    // MARK: Lifecycle

    public func shutdown() async {
        await robot.shutdown()
    }
}
