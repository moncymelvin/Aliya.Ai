import Foundation
import RobotIPC
import RobotKit

/// Robot-level facts the daemon reports without needing a full state snapshot.
public struct BackendFacts: Sendable {
    public var accessProfile: String
    public var applicationCount: Int
    public var windowCount: Int
    public var elementCount: Int
    public var generation: UInt64
    public var permissions: [PermissionStatus]
    public var reasoning: ReasoningStatus

    public init(
        accessProfile: String,
        applicationCount: Int,
        windowCount: Int,
        elementCount: Int,
        generation: UInt64,
        permissions: [PermissionStatus],
        reasoning: ReasoningStatus = ReasoningStatus()
    ) {
        self.accessProfile = accessProfile
        self.applicationCount = applicationCount
        self.windowCount = windowCount
        self.elementCount = elementCount
        self.generation = generation
        self.permissions = permissions
        self.reasoning = reasoning
    }
}

/// What the router needs from the robot.
///
/// A protocol rather than a direct dependency on `Robot` for one reason that matters here: it
/// lets the socket and peer-identity boundary be integration-tested against a *real* socket
/// without also standing up accessibility permissions, a SQLite store and an event observer. The
/// security boundary is what these tests are for; the robot behind it is not the subject.
///
/// M3 introduces `RobotControlling` for the CLI and GUI; this is the daemon-side subset and the
/// two will be reconciled then.
public protocol DaemonBackend: Sendable {
    func facts() async -> BackendFacts

    func controlStatus() async -> ControlStatusResult
    func pause() async -> ControlStatusResult
    func resume() async -> ControlStatusResult
    func stop(reason: String) async -> ControlStatusResult
    func reset() async -> ControlStatusResult

    func snapshot(scope: ObserveScope?, includeElements: Bool) async throws -> StateSnapshotResult
    func observe(scope: ObserveScope, includeElements: Bool) async throws -> StateSnapshotResult
    func find(query: ElementQuery, refresh: Bool) async throws -> StateFindResult

    func perform(intent: RobotIntent, taskID: String?, dryRun: Bool, deadline: Date?, excludingExecutors: [String]) async throws -> ActionResultPayload
    func waitFor(condition: StateCondition, timeout: TimeInterval) async throws -> ActionResultPayload

    /// Starts the goal and returns immediately. The task belongs to the daemon from that moment,
    /// so the client that asked may disconnect without stopping it.
    func startTask(goal: String, allowExternalReasoning: Bool, originSessionID: String?) async throws -> TaskStartResult
    func awaitTask(taskID: String, timeout: TimeInterval?) async throws -> TaskResultPayload
    func cancelTask(taskID: String) async throws
    func listTasks() async throws -> TaskListResult
    /// Told when a client goes away, so it can be recorded against any task it started.
    func clientDisconnected(sessionID: String) async

    func listSkills(status: String?) async throws -> SkillsListResult
    func skillDocument(id: String) async throws -> SkillDocumentResult
    func saveSkill(document: JSONValue, trusted: Bool) async throws -> SkillsSaveResult
    func deleteSkill(id: String) async throws
    func skillRuns(skillID: String, limit: Int) async throws -> SkillRunsResult
    func runSkill(id: String, goal: String?) async throws -> TaskResultPayload

    func tailLog(limit: Int, minimumLevel: LogLevel, taskID: String?) async throws -> LogTailResult

    // MARK: Terminal sessions

    // MARK: Menus

    func describeMenu(application: ApplicationSelector, path: [String]) async throws -> MenuDescribeResult

    /// Recognise text on screen. Never called on a normal path — see `OCRTargetingExecutor`.
    func readScreen(target: CaptureTarget) async throws -> TextRecognitionResult

    // MARK: Browser

    func browserTabs() async throws -> BrowserTabsResult
    func browserPage(tab: BrowserTabID?) async throws -> BrowserPageState
    func browserAccess() async -> BrowserAccessResult

    func editorWorkspace() async throws -> EditorWorkspaceState

    // MARK: Screen & realtime

    func captureScreen(target: CaptureTarget, maximumLongestEdge: Int) async throws -> ScreenCaptureResult
    func realtimeStatus() async -> RealtimeStatusResult

    // MARK: Simulators

    func simulatorList() async throws -> SimulatorListResult
    func simulatorApplications(device: String?) async throws -> SimulatorApplicationsResult
    func simulatorLog(device: String?, lastSeconds: Int) async throws -> SimulatorLogResult

    func readTerminal(session: TerminalSessionID, cursor: Int?) async throws -> TerminalOutput
    func listTerminals() async -> TerminalListResult

    // MARK: Events

    /// The live state-change stream, grouped by mutation.
    ///
    /// Grouped rather than per-event because a generation identifies one `apply`: activating an
    /// application produces several changes sharing it, and a client deduplicating by generation
    /// would keep the first and drop the rest.
    func stateEvents() async -> AsyncStream<[StateEvent]>
    func taskEvents() async -> AsyncStream<TaskEventPayload>
    /// Replay for a subscriber catching up.
    func events(since generation: UInt64) async -> [StateEvent]
    func currentGeneration() async -> UInt64
    /// Earliest generation still replayable. A subscriber resuming before this has a gap.
    func oldestReplayableGeneration() async -> UInt64
}

extension DaemonBackend {
    public func clientDisconnected(sessionID: String) async {}
}

extension ComputerState {
    /// A copy with element trees dropped.
    ///
    /// The application and window skeleton is a few kilobytes; the element trees for a busy
    /// machine are megabytes. Most clients want the former, and sending the latter by default
    /// would make every window list cost a multi-megabyte transfer.
    public func withoutElements() -> ComputerState {
        var trimmed = self
        trimmed.elements = [:]
        trimmed.focusedElement = nil
        for id in trimmed.windows.keys {
            trimmed.windows[id]?.rootElement = nil
        }
        return trimmed
    }

    /// A copy restricted to one application, or one window.
    public func scoped(to scope: ObserveScope) -> ComputerState {
        switch scope {
        case .applicationsAndWindows:
            return withoutElements()

        case .frontmostWindow:
            guard let windowID = focusedWindow else { return withoutElements() }
            return scoped(to: .window(windowID))

        case .applicationWindows(let selector):
            guard let application = findApplication(matching: selector) else { return ComputerState() }
            var trimmed = self
            trimmed.applications = [application.id: application]
            trimmed.windows = windows.filter { $0.value.applicationID == application.id }
            trimmed.elements = [:]
            trimmed.focusedElement = nil
            for id in trimmed.windows.keys { trimmed.windows[id]?.rootElement = nil }
            return trimmed

        case .application(let selector):
            guard let application = findApplication(matching: selector) else { return ComputerState() }
            var trimmed = self
            trimmed.applications = [application.id: application]
            trimmed.windows = windows.filter { $0.value.applicationID == application.id }
            trimmed.elements = elements.filter { $0.value.applicationID == application.id }
            return trimmed

        case .window(let windowID):
            guard let window = windows[windowID] else { return ComputerState() }
            var trimmed = self
            trimmed.windows = [windowID: window]
            trimmed.applications = applications.filter { $0.key == window.applicationID }
            trimmed.elements = elements.filter { $0.value.windowID == windowID }
            return trimmed
        }
    }
}
