import Foundation
import RobotIPC
import RobotKit
@testable import RobotClient
import RobotClient
@testable import RobotMCP

/// A `RobotControlling` that records what it was asked and answers however the test needs.
///
/// The MCP layer's whole job is translation, so the thing worth testing is that a tool call
/// becomes the right robot call with the right arguments — and that nothing about computer
/// control leaks into the adapter. This stub is the far side of that translation.
final class StubRobot: RobotControlling, @unchecked Sendable {
    let lock = NSLock()
    private(set) var performed: [RobotIntent] = []
    private(set) var observedScopes: [ObserveScope] = []
    private(set) var startedGoals: [(goal: String, external: Bool)] = []
    private(set) var ranSkills: [String] = []

    /// Set to make the next `perform` come back as a refusal, a failure, or a success.
    var nextResult: (RobotIntent) -> ActionResult = { intent in
        ActionResult(intentDescription: intent.describedText, success: true,
                     executionMethod: ExecutionMethod(executorID: "stub", tier: .accessibilityAction, detail: "ok"))
    }
    var throwOnPerform: (any Error)?
    var stateToReturn = ComputerState()
    var matchesToReturn: [ElementMatch] = []
    var tasksToReturn: [TaskSummary] = []
    var taskResultToReturn = TaskResultPayload(
        goal: "g", taskID: "t", success: true, strategy: .parsedIntent, durationSeconds: 1
    )
    var realtimeToReturn = RealtimeStatusResult(active: false)
    var clientsToReturn: [ConnectedClientInfo] = []

    var mode: RobotExecutionMode { .daemon }

    func observe(_ scope: ObserveScope) async throws -> ComputerState {
        lock.withLock { observedScopes.append(scope) }
        return stateToReturn
    }
    func currentState() async throws -> ComputerState { stateToReturn }
    func find(_ query: ElementQuery) async throws -> [ElementMatch] { matchesToReturn }

    func perform(_ intent: RobotIntent, taskID: String?) async throws -> ActionResult {
        if let error = throwOnPerform { throw error }
        lock.withLock { performed.append(intent) }
        return nextResult(intent)
    }
    func waitFor(_ condition: StateCondition, timeout: TimeInterval) async throws -> ActionResult {
        ActionResult(intentDescription: "wait", success: true)
    }

    func startTask(goal: String, allowExternalReasoning: Bool) async throws -> String {
        lock.withLock { startedGoals.append((goal, allowExternalReasoning)) }
        return "task-123"
    }
    func awaitTask(_ taskID: String, timeout: TimeInterval?) async throws -> TaskResultPayload { taskResultToReturn }
    func cancelTask(_ taskID: String) async throws {}
    func listTasks() async throws -> [TaskSummary] { tasksToReturn }

    func controlStatus() async throws -> ControlStatusResult { ControlStatusResult(mode: .running) }
    func pause() async throws -> ControlStatusResult { ControlStatusResult(mode: .paused) }
    func resume() async throws -> ControlStatusResult { ControlStatusResult(mode: .running) }
    func stop(reason: String) async throws -> ControlStatusResult { ControlStatusResult(mode: .stopped) }
    func resetControl() async throws -> ControlStatusResult { ControlStatusResult(mode: .running) }

    func info() async throws -> DaemonInfoResult {
        DaemonInfoResult(daemonVersion: "test", processIdentifier: 1, startedAt: Date(),
                         uptimeSeconds: 0, accessProfile: "guarded")
    }
    func recentLogs(limit: Int, minimumLevel: LogLevel) async throws -> [LogEvent] { [] }

    func connectedClients() async throws -> [ConnectedClientInfo] { clientsToReturn }
    func realtimeStatus() async throws -> RealtimeStatusResult { realtimeToReturn }
    func captureScreen(_ target: CaptureTarget, maximumLongestEdge: Int) async throws -> ScreenCaptureResult {
        ScreenCaptureResult(pngBase64: "UE5H", pixelWidth: 10, pixelHeight: 10,
                            region: RobotRect(x: 0, y: 0, width: 10, height: 10))
    }

    func simulators() async throws -> [SimulatorDevice] { [] }
    func simulatorApplications(device: String?) async throws -> [SimulatorApplication] { [] }
    func simulatorLog(device: String?, lastSeconds: Int) async throws -> String { "" }
    func editorWorkspace() async throws -> EditorWorkspaceState { EditorWorkspaceState(editor: "none") }
    func browserTabs() async throws -> [BrowserTab] { [] }
    func browserPage(_ tab: BrowserTabID?) async throws -> BrowserPageState { BrowserPageState(tab: BrowserTabID(windowIndex: 0, tabIndex: 0)) }
    func browserAccess() async throws -> (browser: String, level: BrowserAccessLevel, advice: String?) {
        ("none", .none, nil)
    }
    func describeMenu(_ application: ApplicationSelector, path: [String]) async throws -> [MenuItemDescriptor] { [] }
    func readScreen(_ target: CaptureTarget) async throws -> TextRecognitionResult {
        TextRecognitionResult(observations: [
            RobotKit.TextObservation(text: "recognised line", frame: RobotRect(x: 0, y: 0, width: 1, height: 1), confidence: 1)
        ], capturedRegion: RobotRect(x: 0, y: 0, width: 1, height: 1))
    }
    func readTerminal(_ session: TerminalSessionID, since cursor: Int?) async throws -> TerminalOutput {
        TerminalOutput(session: session, text: "terminal output", cursor: 1)
    }
    func listTerminals() async throws -> [TerminalSessionInfo] { [] }
    func listSkills(status: String?) async throws -> [SkillSummary] {
        [SkillSummary(id: "s1", name: "open the report", description: "", status: status ?? "active",
                      version: 1, successCount: 3, failureCount: 0, confidence: 0.8,
                      triggerPhrases: ["report"], updatedAt: Date())]
    }
    func skillDocument(id: String) async throws -> SkillDocumentResult {
        SkillDocumentResult(summary: SkillSummary(id: id, name: "x", description: "", status: "active",
                            version: 1, successCount: 0, failureCount: 0, confidence: 0.5,
                            triggerPhrases: [], updatedAt: Date()), document: .null)
    }
    func saveSkill(document: JSONValue, trusted: Bool) async throws -> SkillsSaveResult {
        SkillsSaveResult(summary: SkillSummary(id: "s", name: "x", description: "", status: "candidate",
                         version: 1, successCount: 0, failureCount: 0, confidence: 0.5,
                         triggerPhrases: [], updatedAt: Date()), downgradedToCandidate: false)
    }
    func deleteSkill(id: String) async throws {}
    func skillRuns(skillID: String, limit: Int) async throws -> [SkillRunSummary] { [] }
    func skillFailures(skillID: String) async throws -> [SkillFailure] { [] }
    func runSkill(id: String, goal: String?) async throws -> TaskResultPayload {
        lock.withLock { ranSkills.append(id) }
        return taskResultToReturn
    }
    func stateEvents() async -> AsyncStream<StateEvent> { AsyncStream { $0.finish() } }
    func shutdown() async {}
}
