import Foundation
import RobotIPC
import RobotKit

/// The contract a caller programs against, whether the robot is in this process or another.
///
/// The whole point is that the CLI, the GUI and anything written later should not care. That
/// only holds if the abstraction stays stable, so it is deliberately narrow: it is the set of
/// things the *protocol* can express, and nothing that only an in-process robot could offer.
///
/// What is conspicuously absent is as important as what is present. There is no way to obtain an
/// `AXElement`, resolve an `ElementID` to a handle, or reach the accessibility layer. Those live
/// in the daemon and cannot cross a process boundary — an `ElementID` a caller holds is a
/// reference into a snapshot, not authorization to act on anything. Targets are described; the
/// daemon resolves them.
public protocol RobotControlling: Sendable {

    /// Whether this is talking to a separate daemon or running the robot in-process.
    var mode: RobotExecutionMode { get }

    // MARK: Observation

    /// Re-observe a scope. Expensive; scope it tightly.
    func observe(_ scope: ObserveScope) async throws -> ComputerState
    /// The world as last observed. Cheap.
    func currentState() async throws -> ComputerState
    func find(_ query: ElementQuery) async throws -> [ElementMatch]

    // MARK: Action

    func perform(_ intent: RobotIntent, taskID: String?) async throws -> ActionResult
    /// Perform an intent while barring named executors from bidding — e.g. excluding
    /// `accessibility-action` so a press on a JavaScript-driven web control (a Figma scope
    /// checkbox, a YouTube result) falls through to a real hardware click the page actually
    /// honours. Backends that do not model executor tiers perform the intent normally (see the
    /// default in the extension below), so narrowing never turns "done" into "failed".
    func perform(_ intent: RobotIntent, excludingExecutors: Set<String>, taskID: String?) async throws -> ActionResult
    func waitFor(_ condition: StateCondition, timeout: TimeInterval) async throws -> ActionResult

    // MARK: Tasks

    /// Begin a goal. Returns as soon as it is scheduled — never when it finishes.
    func startTask(goal: String, allowExternalReasoning: Bool) async throws -> String
    /// Wait for an outcome. The timeout bounds the wait, not the task.
    func awaitTask(_ taskID: String, timeout: TimeInterval?) async throws -> TaskResultPayload
    func cancelTask(_ taskID: String) async throws
    func listTasks() async throws -> [TaskSummary]

    // MARK: Control

    func controlStatus() async throws -> ControlStatusResult
    func pause() async throws -> ControlStatusResult
    func resume() async throws -> ControlStatusResult
    func stop(reason: String) async throws -> ControlStatusResult
    func resetControl() async throws -> ControlStatusResult

    // MARK: Introspection

    func info() async throws -> DaemonInfoResult
    func recentLogs(limit: Int, minimumLevel: LogLevel) async throws -> [LogEvent]

    // MARK: Introspection & screen

    /// Who is attached to the daemon right now. Empty for an embedded robot: there is no socket,
    /// so there is nobody to list.
    func connectedClients() async throws -> [ConnectedClientInfo]
    /// The realtime loop as a compact summary. Inactive is the ordinary state, not an error.
    func realtimeStatus() async throws -> RealtimeStatusResult
    /// An actual image of the screen — the rare, explicit escalation. See `ScreenCaptureParams`.
    func captureScreen(_ target: CaptureTarget, maximumLongestEdge: Int) async throws -> ScreenCaptureResult

    // MARK: Simulators

    func simulators() async throws -> [SimulatorDevice]
    func simulatorApplications(device: String?) async throws -> [SimulatorApplication]
    func simulatorLog(device: String?, lastSeconds: Int) async throws -> String

    /// What the editor is working on. A read.
    func editorWorkspace() async throws -> EditorWorkspaceState

    // MARK: Browser

    func browserTabs() async throws -> [BrowserTab]
    func browserPage(_ tab: BrowserTabID?) async throws -> BrowserPageState
    func browserAccess() async throws -> (browser: String, level: BrowserAccessLevel, advice: String?)

    // MARK: Menus

    /// What is directly inside a menu path. Selecting is `perform(.selectMenuItem(...))`.
    func describeMenu(_ application: ApplicationSelector, path: [String]) async throws -> [MenuItemDescriptor]

    /// Recognise the text in a window or region. Expensive, and needs Screen Recording.
    func readScreen(_ target: CaptureTarget) async throws -> TextRecognitionResult

    // MARK: Terminal sessions

    /// Read from an open shell session. Only reading lives here — opening, writing and closing
    /// are ordinary intents, so that everything the robot *does* passes the same approval,
    /// safety and audit path.
    func readTerminal(_ session: TerminalSessionID, since cursor: Int?) async throws -> TerminalOutput
    func listTerminals() async throws -> [TerminalSessionInfo]

    // MARK: Skills

    func listSkills(status: String?) async throws -> [SkillSummary]
    func skillDocument(id: String) async throws -> SkillDocumentResult
    func saveSkill(document: JSONValue, trusted: Bool) async throws -> SkillsSaveResult
    func deleteSkill(id: String) async throws
    func skillRuns(skillID: String, limit: Int) async throws -> [SkillRunSummary]
    /// Where a skill fails, grouped by step. A read.
    func skillFailures(skillID: String) async throws -> [SkillFailure]
    /// Run one skill deliberately, by identifier. The only path that runs an unproven candidate.
    func runSkill(id: String, goal: String?) async throws -> TaskResultPayload

    // MARK: Events

    /// State changes as they happen.
    ///
    /// In-process this is the state graph's own stream. Remotely it is the projection's, fed by
    /// `event.*` notifications — so a caller that subscribes before the daemon serves events
    /// gets a stream that is simply quiet, not one that lies. Callers that need to know check
    /// the handshake's advertised method list.
    func stateEvents() async -> AsyncStream<StateEvent>

    // MARK: Lifecycle

    func shutdown() async
}

public enum RobotExecutionMode: String, Sendable, Hashable, CustomStringConvertible {
    /// Talking to `airobotd` over the control socket.
    case daemon
    /// Running the robot inside this process.
    case embedded

    public var description: String { rawValue }
}

// MARK: - Convenience

extension RobotControlling {
    public func observe() async throws -> ComputerState {
        try await observe(.frontmostWindow)
    }

    public func find(_ phrase: String) async throws -> [ElementMatch] {
        try await find(ElementQuery.parse(phrase))
    }

    public func perform(_ intent: RobotIntent) async throws -> ActionResult {
        try await perform(intent, taskID: nil)
    }

    public func perform(
        _ intent: RobotIntent, excludingExecutors: Set<String>, taskID: String?
    ) async throws -> ActionResult {
        // A backend that does not model executor tiers honours the request by performing it
        // normally: narrowing is a refinement, and its absence must never change the outcome.
        try await perform(intent, taskID: taskID)
    }

    public func waitFor(_ condition: StateCondition) async throws -> ActionResult {
        try await waitFor(condition, timeout: 30)
    }

    public func launch(_ application: ApplicationSelector) async throws -> ActionResult {
        try await perform(.launchApplication(application), taskID: nil)
    }

    public func focus(_ application: ApplicationSelector) async throws -> ActionResult {
        try await perform(.focusApplication(application), taskID: nil)
    }

    /// Start a goal and wait for it.
    ///
    /// Built on `startTask` rather than a separate blocking call, so the behaviour is identical
    /// either way: the task exists in the robot from the moment it starts, and a caller giving
    /// up on the wait does not abandon the work.
    public func run(goal: String, allowExternalReasoning: Bool = true) async throws -> TaskResultPayload {
        let taskID = try await startTask(goal: goal, allowExternalReasoning: allowExternalReasoning)
        return try await awaitTask(taskID, timeout: nil)
    }
}
