import Foundation
import RobotKit

/// Tier 2 executor: routes intents to whichever application adapter claims them.
///
/// A single executor rather than one per adapter, so that adding an adapter never means
/// touching the action engine. Adapters bid; this picks the best bid and delegates.
public struct AdapterActionExecutor: ActionExecutor {
    public let identifier = "application-adapter"
    public let tier: ExecutionTier = .applicationAdapter

    private let registry: AdapterRegistry
    private let logger: RobotLogger

    public init(registry: AdapterRegistry, logger: RobotLogger = .disabled) {
        self.registry = registry
        self.logger = logger
    }

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        guard let winner = await bestAdapter(for: intent, context: context) else { return nil }
        var bid = winner.bid
        bid.detail = "[\(winner.adapter.identifier)] \(bid.detail)"
        return bid
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        guard let winner = await bestAdapter(for: intent, context: context) else {
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
        logger.debug("adapter-executor", "delegating", [
            "adapter": winner.adapter.identifier,
            "intent": intent.describedText,
        ])
        var outcome = try await winner.adapter.execute(intent, context: context)
        outcome.detail = "[\(winner.adapter.identifier)] \(outcome.detail)"
        return outcome
    }

    private func bestAdapter(
        for intent: RobotIntent,
        context: ActionContext
    ) async -> (adapter: any ApplicationAdapter, bid: ExecutorBid)? {
        var best: (adapter: any ApplicationAdapter, bid: ExecutorBid)?

        for adapter in await registry.all() {
            guard await adapter.isAvailable() else { continue }
            guard let bid = await adapter.bid(for: intent, context: context), bid.confidence > 0 else { continue }
            if best == nil || bid.confidence > best!.bid.confidence {
                best = (adapter, bid)
            }
        }
        return best
    }
}
