import Foundation
import RobotEngine
import RobotIPC
import RobotKit
import RobotSkills

/// The real backend: a `Robot` behind the daemon's protocol.
///
/// Deliberately thin. Everything it does is translate between the wire vocabulary and the
/// engine's — no policy, no decisions. Policy that matters lives in the robot (approval, tiers)
/// or at the socket boundary (peer identity); putting any of it here would mean a second place
/// to check when asking "what is allowed".
public struct RobotBackend: DaemonBackend {
    private let robot: Robot

    public init(robot: Robot) {
        self.robot = robot
    }

    public func facts() async -> BackendFacts {
        let state = await robot.getState()
        let counts = state.counts
        return BackendFacts(
            // Read from the safety floor rather than remembered here. A daemon that reports a
            // profile it is not actually enforcing is worse than one that reports nothing.
            accessProfile: await robot.safety.currentProfile().name,
            applicationCount: counts.applications,
            windowCount: counts.windows,
            elementCount: counts.elements,
            generation: await robot.runtime.currentGeneration(),
            permissions: await robot.permissionStatuses(),
            reasoning: await robot.reasoningStatus()
        )
    }

    // MARK: Control

    public func controlStatus() async -> ControlStatusResult {
        ControlStatusResult(mode: Self.wire(await robot.controlMode()))
    }

    public func pause() async -> ControlStatusResult {
        await robot.pause()
        return await controlStatus()
    }

    public func resume() async -> ControlStatusResult {
        await robot.resume()
        return await controlStatus()
    }

    public func stop(reason: String) async -> ControlStatusResult {
        await robot.emergencyStop(reason: reason)
        var status = await controlStatus()
        status.reason = reason
        return status
    }

    public func reset() async -> ControlStatusResult {
        await robot.resetControl()
        return await controlStatus()
    }

    private static func wire(_ mode: RobotControl.Mode) -> ControlModeWire {
        switch mode {
        case .running: return .running
        case .paused: return .paused
        case .stopped: return .stopped
        }
    }

    // MARK: State

    public func snapshot(scope: ObserveScope?, includeElements: Bool) async throws -> StateSnapshotResult {
        var state = await robot.getState()
        if let scope { state = state.scoped(to: scope) }
        if !includeElements { state = state.withoutElements() }
        return StateSnapshotResult(
            generation: await robot.runtime.currentGeneration(),
            state: state,
            elementsOmitted: !includeElements
        )
    }

    public func observe(scope: ObserveScope, includeElements: Bool) async throws -> StateSnapshotResult {
        var state = try await robot.observe(scope)
        state = state.scoped(to: scope)
        if !includeElements { state = state.withoutElements() }
        return StateSnapshotResult(
            generation: await robot.runtime.currentGeneration(),
            state: state,
            elementsOmitted: !includeElements
        )
    }

    public func find(query: ElementQuery, refresh: Bool) async throws -> StateFindResult {
        if refresh {
            _ = try await robot.observe(.frontmostWindow)
        }
        let matches = try await robot.find(query)
        let state = await robot.getState()
        return StateFindResult(
            matches: matches,
            generation: await robot.runtime.currentGeneration(),
            // The same number that appears in `elementNotFound`, and the first thing to look at
            // when a query finds nothing.
            searched: state.elements.count
        )
    }
}

// MARK: - Action

extension RobotBackend {

    public func perform(
        intent: RobotIntent,
        taskID: String?,
        dryRun: Bool,
        deadline: Date?,
        excludingExecutors: [String] = []
    ) async throws -> ActionResultPayload {
        guard !dryRun else {
            // Dry run belongs to the engine, not here — resolving an intent without executing it
            // requires the bid/approval path. Refusing plainly beats pretending, because a
            // caller that believes nothing happened when something did is the worse failure.
            throw RPCError(
                code: .methodNotAllowed,
                message: "dry run is not implemented by this daemon build",
                data: ["intent": .string(intent.describedText)]
            )
        }
        let result = excludingExecutors.isEmpty
            ? await robot.perform(intent, taskID: taskID)
            : await robot.perform(intent, excludingExecutors: Set(excludingExecutors), taskID: taskID)
        return ActionResultPayload(result: result, generation: await robot.runtime.currentGeneration())
    }

    public func waitFor(condition: StateCondition, timeout: TimeInterval) async throws -> ActionResultPayload {
        let result = await robot.waitFor(condition, timeout: timeout)
        return ActionResultPayload(result: result, generation: await robot.runtime.currentGeneration())
    }
}

// MARK: - Tasks

extension RobotBackend {

    public func startTask(
        goal: String,
        allowExternalReasoning: Bool,
        originSessionID: String?
    ) async throws -> TaskStartResult {
        let taskID = await robot.startTask(
            goal: goal,
            allowExternalReasoning: allowExternalReasoning,
            originSessionID: originSessionID
        )
        return TaskStartResult(taskID: taskID)
    }

    public func awaitTask(taskID: String, timeout: TimeInterval?) async throws -> TaskResultPayload {
        try await robot.awaitTask(taskID, timeout: timeout).payload
    }

    public func cancelTask(taskID: String) async throws {
        await robot.cancelTask(taskID)
    }

    public func listTasks() async throws -> TaskListResult {
        TaskListResult(tasks: await robot.taskSummaries())
    }

    // MARK: Menus

    public func describeMenu(application: ApplicationSelector, path: [String]) async throws -> MenuDescribeResult {
        MenuDescribeResult(path: path, items: try await robot.describeMenu(application, path: path))
    }

    public func readScreen(target: CaptureTarget) async throws -> TextRecognitionResult {
        try await robot.readScreen(target)
    }

    // MARK: Browser

    public func browserTabs() async throws -> BrowserTabsResult {
        BrowserTabsResult(tabs: try await robot.browserTabs())
    }

    public func browserPage(tab: BrowserTabID?) async throws -> BrowserPageState {
        try await robot.browserPage(tab)
    }

    public func browserAccess() async -> BrowserAccessResult {
        let access = await robot.browserAccess()
        return BrowserAccessResult(browser: access.browser, level: access.level, advice: access.advice)
    }

    public func editorWorkspace() async throws -> EditorWorkspaceState {
        try await robot.editorWorkspace()
    }

    // MARK: Screen & realtime

    public func captureScreen(target: CaptureTarget, maximumLongestEdge: Int) async throws -> ScreenCaptureResult {
        try await robot.captureScreen(target, maximumLongestEdge: maximumLongestEdge)
    }

    public func realtimeStatus() async -> RealtimeStatusResult {
        await robot.realtimeStatus()
    }

    // MARK: Simulators

    public func simulatorList() async throws -> SimulatorListResult {
        SimulatorListResult(devices: try await robot.simulators())
    }

    public func simulatorApplications(device: String?) async throws -> SimulatorApplicationsResult {
        SimulatorApplicationsResult(applications: try await robot.simulatorApplications(device: device))
    }

    public func simulatorLog(device: String?, lastSeconds: Int) async throws -> SimulatorLogResult {
        SimulatorLogResult(text: try await robot.simulatorLog(device: device, lastSeconds: lastSeconds))
    }

    // MARK: Terminal sessions

    public func readTerminal(session: TerminalSessionID, cursor: Int?) async throws -> TerminalOutput {
        try await robot.readTerminal(session, since: cursor)
    }

    public func listTerminals() async -> TerminalListResult {
        TerminalListResult(sessions: await robot.terminalSessions())
    }

    public func clientDisconnected(sessionID: String) async {
        await robot.tasks.clientDisconnected(sessionID: sessionID)
    }
}

// MARK: - Skills

extension RobotBackend {

    public func listSkills(status: String?) async throws -> SkillsListResult {
        let wanted = status.flatMap { Skill.Status(rawValue: $0) }
        if status != nil, wanted == nil {
            throw RPCError.invalidParams("unknown skill status \"\(status ?? "")\"")
        }
        let skills = try await robot.skillStore.allSkills(status: wanted)
        return SkillsListResult(skills: skills.map(\.summary))
    }

    public func skillDocument(id: String) async throws -> SkillDocumentResult {
        guard let skill = try await robot.skillStore.skill(id: id) else {
            throw RPCError(code: .invalidParams, message: "no skill with that id",
                           data: ["id": .string(id)])
        }
        return SkillDocumentResult(summary: skill.summary, document: try JSONValue(encoding: skill))
    }

    public func saveSkill(document: JSONValue, trusted: Bool) async throws -> SkillsSaveResult {
        var skill: Skill
        do {
            skill = try document.decoded(as: Skill.self)
        } catch {
            throw RPCError.invalidParams("not a valid skill document: \(error)")
        }

        // See `Skill.asUntrustedImport`: a document's claims about its own status and history
        // are discarded unless the caller explicitly vouched for it.
        var downgraded = false
        if !trusted {
            downgraded = skill.claimsTrust
            skill = skill.asUntrustedImport()
        }
        try await robot.skillStore.save(skill)
        return SkillsSaveResult(summary: skill.summary, downgradedToCandidate: downgraded)
    }

    public func deleteSkill(id: String) async throws {
        try await robot.skillStore.deleteSkill(id: id)
    }

    public func runSkill(id: String, goal: String?) async throws -> TaskResultPayload {
        try await robot.runSkill(id: id, goal: goal).payload
    }

    public func skillRuns(skillID: String, limit: Int) async throws -> SkillRunsResult {
        let runs = try await robot.skillStore.runs(forSkill: skillID, limit: limit)
        return SkillRunsResult(
            runs: runs.map(\.summary),
            failures: try await robot.skillStore.failures(forSkill: skillID)
        )
    }
}

// MARK: - Logs

extension RobotBackend {
    public func tailLog(limit: Int, minimumLevel: LogLevel, taskID: String?) async throws -> LogTailResult {
        var events = robot.recentLogs(limit: limit, minimumLevel: minimumLevel)
        if let taskID {
            events = events.filter { $0.taskID == taskID }
        }
        return LogTailResult(events: events)
    }
}

// MARK: - Events

extension RobotBackend {
    public func stateEvents() async -> AsyncStream<[StateEvent]> {
        await robot.stateEventBatches()
    }

    public func taskEvents() async -> AsyncStream<TaskEventPayload> {
        await robot.taskEvents()
    }

    public func events(since generation: UInt64) async -> [StateEvent] {
        await robot.events(since: generation)
    }

    public func currentGeneration() async -> UInt64 {
        await robot.currentGeneration()
    }

    public func oldestReplayableGeneration() async -> UInt64 {
        await robot.oldestReplayableGeneration()
    }
}
