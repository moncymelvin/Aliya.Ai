import Foundation
import RobotKit
import RobotMacOS

/// The concrete `RobotEnvironment`: owns the state graph and knows how to refresh it.
///
/// Everything that needs to know what the computer looks like goes through this one object, and
/// it is the only thing in the system that holds both a perception provider and the state graph.
/// That is deliberate: it means "how the world is observed" and "what the world looks like" have
/// exactly one seam between them.
public actor RobotRuntime: RobotEnvironment {
    public nonisolated let finder: SemanticElementFinder
    public nonisolated let logger: RobotLogger
    public nonisolated let control: RobotControl

    private let graph: StateGraph
    private let accessibility: AccessibilityPerceptionProvider
    private let workspace: WorkspacePerceptionProvider

    /// Guards against two callers refreshing the same scope at once.
    ///
    /// Without it, a `waitFor` polling the frontmost window and an executor re-observing after a
    /// failed lookup would both walk the same tree simultaneously — twice the cost for one
    /// answer, and two sets of diffs racing into the graph.
    private var inFlightRefresh: [String: Task<ComputerState, Error>] = [:]

    public init(
        graph: StateGraph,
        accessibility: AccessibilityPerceptionProvider,
        workspace: WorkspacePerceptionProvider,
        control: RobotControl,
        finder: SemanticElementFinder,
        logger: RobotLogger
    ) {
        self.graph = graph
        self.accessibility = accessibility
        self.workspace = workspace
        self.control = control
        self.finder = finder
        self.logger = logger
    }

    public func snapshot() async -> ComputerState {
        await graph.snapshot()
    }

    public func currentGeneration() async -> UInt64 {
        await graph.currentGeneration()
    }

    public func changes(since generation: UInt64) async -> [StateEvent] {
        await graph.events(since: generation)
    }

    public func apply(_ update: StateUpdate) async -> [StateChange] {
        await graph.apply(update)
    }

    public func refreshState(_ scope: ObserveScope) async throws -> ComputerState {
        let key = scopeKey(scope)

        if let existing = inFlightRefresh[key] {
            return try await existing.value
        }

        let task = Task<ComputerState, Error> { [accessibility, graph, workspace] in
            let updates: [StateUpdate]
            if await accessibility.isAvailable() {
                updates = try await accessibility.observe(scope)
            } else {
                // No accessibility permission: the robot is blind to UI but can still see which
                // applications exist. Reporting that honestly beats failing outright, and it is
                // what lets the status screen be useful before anything has been granted.
                updates = try await workspace.observe(scope)
            }
            for update in updates {
                await graph.apply(update)
            }
            return await graph.snapshot()
        }

        inFlightRefresh[key] = task
        defer { inFlightRefresh[key] = nil }

        return try await task.value
    }

    private func scopeKey(_ scope: ObserveScope) -> String {
        switch scope {
        case .applicationsAndWindows: return "apps"
        case .frontmostWindow: return "frontmost"
        case .applicationWindows(let selector): return "appwin:\(selector)"
        case .application(let selector): return "app:\(selector)"
        case .window(let id): return "win:\(id.rawValue)"
        }
    }

    /// Subscribe to the state event stream.
    public func stateEvents() async -> AsyncStream<StateEvent> {
        await graph.subscribe()
    }

    /// Changes grouped by the mutation that produced them. See `StateGraph.subscribeToBatches`.
    public func stateEventBatches() async -> AsyncStream<[StateEvent]> {
        await graph.subscribeToBatches()
    }

    public func recentEvents(limit: Int = 50) async -> [StateEvent] {
        await graph.recentEvents(limit: limit)
    }

    public func oldestRetainedGeneration() async -> UInt64 {
        await graph.oldestRetainedGeneration()
    }
}
