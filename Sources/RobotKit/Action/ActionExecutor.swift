import Foundation

/// What an executor needs from the rest of the robot in order to do its job.
///
/// A protocol rather than a concrete type so that `RobotKit` — where executors are declared —
/// never has to know how state is actually produced. The macOS implementation lives in
/// `RobotMacOS`; tests supply a fake with a hand-built `ComputerState` and no permissions at all.
public protocol RobotEnvironment: Sendable {
    var finder: SemanticElementFinder { get }
    var logger: RobotLogger { get }
    var control: RobotControl { get }

    /// The world as last observed. Cheap — no system calls.
    func snapshot() async -> ComputerState

    /// Re-observe a scope and return the updated world. Expensive; scope it tightly.
    func refreshState(_ scope: ObserveScope) async throws -> ComputerState

    func apply(_ update: StateUpdate) async -> [StateChange]
    func currentGeneration() async -> UInt64
    func changes(since generation: UInt64) async -> [StateEvent]
}

/// Everything an executor is handed for one execution.
public struct ActionContext: Sendable {
    public let environment: any RobotEnvironment
    public let taskID: String?
    /// Absolute deadline for the whole intent, if the caller set one.
    public let deadline: Date?

    public init(environment: any RobotEnvironment, taskID: String? = nil, deadline: Date? = nil) {
        self.environment = environment
        self.taskID = taskID
        self.deadline = deadline
    }

    public var finder: SemanticElementFinder { environment.finder }
    public var logger: RobotLogger {
        guard let taskID else { return environment.logger }
        return environment.logger.taggedWithTask(taskID)
    }
    public var control: RobotControl { environment.control }

    public func snapshot() async -> ComputerState { await environment.snapshot() }

    public var remainingTime: TimeInterval? {
        guard let deadline else { return nil }
        return max(0, deadline.timeIntervalSinceNow)
    }
}

/// An executor's claim that it can carry out an intent, and on what terms.
///
/// Returning `nil` from `bid` means "not my job" and costs nothing. Returning a bid is a
/// commitment the engine may act on, so `detail` has to be specific enough to put in front of a
/// human in an approval prompt.
public struct ExecutorBid: Sendable {
    /// How likely this executor is to succeed, 0...1. Used to order executors *within* a tier;
    /// it never lets one tier outrank another.
    public var confidence: Double
    /// What this executor intends to do, in concrete terms.
    public var detail: String
    /// The specific thing that will be acted on, once resolved.
    public var resolvedTarget: String?
    /// An executor may raise the risk of an intent once it knows the specifics — but never
    /// lower it. The engine enforces that.
    public var riskAdjustment: RiskLevel?

    public init(
        confidence: Double,
        detail: String,
        resolvedTarget: String? = nil,
        riskAdjustment: RiskLevel? = nil
    ) {
        self.confidence = min(1.0, max(0.0, confidence))
        self.detail = detail
        self.resolvedTarget = resolvedTarget
        self.riskAdjustment = riskAdjustment
    }
}

/// One way of making something happen on the computer.
///
/// The contract that keeps the design honest: an executor declares its tier statically, so
/// "prefer deterministic tools before UI manipulation" is enforced by the engine's sort rather
/// than by each executor remembering to be humble.
public protocol ActionExecutor: Sendable {
    /// Stable identifier, reported in results and logs.
    var identifier: String { get }
    /// Where this executor sits in the execution priority.
    var tier: ExecutionTier { get }

    /// Can this executor handle the intent, and how well? Must be cheap and side-effect free.
    func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid?

    /// Do it. Throws `RobotError` on failure; the engine decides whether to fall back.
    func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome
}
