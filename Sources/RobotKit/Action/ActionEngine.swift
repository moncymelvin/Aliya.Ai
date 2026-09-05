import Foundation

/// Turns an intent into something that happened, choosing how.
///
/// The engine is where the spec's central rule is actually enforced: given "press Continue", it
/// asks every executor what it could do, sorts the answers by tier, and takes the most
/// structured option that works — falling back down the tiers only when higher ones decline or
/// fail, and recording why each time.
///
/// Nothing else in the system decides how to act. Skills, the orchestrator and the reasoning
/// gateway all produce intents and hand them here.
public actor ActionEngine {
    private var executors: [any ActionExecutor] = []
    private let environment: any RobotEnvironment
    private let approvalPolicy: any ApprovalPolicy
    /// Consulted before approval, never after. See `SafetyPolicy`.
    private let safetyPolicy: any SafetyPolicy
    private let logger: RobotLogger

    /// The lowest tier the engine is permitted to use.
    ///
    /// Defaults to allowing everything down to raw input, but an operator running unattended can
    /// clamp this to, say, `.accessibilityAction` so the robot will report a failure rather than
    /// start clicking coordinates it inferred from pixels.
    public var deepestPermittedTier: ExecutionTier

    public init(
        environment: any RobotEnvironment,
        approvalPolicy: any ApprovalPolicy,
        safetyPolicy: any SafetyPolicy = PermissiveSafetyPolicy(),
        logger: RobotLogger = .disabled,
        deepestPermittedTier: ExecutionTier = .rawInput
    ) {
        self.environment = environment
        self.approvalPolicy = approvalPolicy
        self.safetyPolicy = safetyPolicy
        self.logger = logger
        self.deepestPermittedTier = deepestPermittedTier
    }

    public func register(_ executor: any ActionExecutor) {
        executors.append(executor)
        executors.sort { $0.tier < $1.tier }
        logger.debug("engine", "registered executor", ["id": executor.identifier, "tier": "\(executor.tier)"])
    }

    public func register(_ newExecutors: [any ActionExecutor]) {
        for executor in newExecutors { register(executor) }
    }

    public func registeredExecutors() -> [(id: String, tier: ExecutionTier)] {
        executors.map { (id: $0.identifier, tier: $0.tier) }
    }

    public func setDeepestPermittedTier(_ tier: ExecutionTier) {
        deepestPermittedTier = tier
        logger.notice("engine", "execution floor set", ["tier": "\(tier)"])
    }

    // MARK: - Execution

    /// - Parameter excludingExecutors: executors that must not be used for this attempt.
    ///   Recovery uses it to retry a step without the executor that just failed at it; nothing
    ///   else should. It narrows the engine's own choice, so a caller that passes the wrong thing
    ///   gets a worse execution, not a different one.
    public func perform(
        _ intent: RobotIntent,
        taskID: String? = nil,
        deadline: Date? = nil,
        excludingExecutors: Set<String> = []
    ) async -> ActionResult {
        let started = Date()
        let log = taskID.map { logger.taggedWithTask($0) } ?? logger
        let context = ActionContext(environment: environment, taskID: taskID, deadline: deadline)

        do {
            try await environment.control.checkpoint()
        } catch {
            return ActionResult.failure(
                intent: intent,
                error: (error as? RobotError) ?? .cancelled(reason: "\(error)"),
                duration: Date().timeIntervalSince(started)
            )
        }

        log.info("engine", "performing intent", [
            "intent": intent.describedText,
            "risk": "\(intent.riskLevel)",
        ])

        let candidates = await collectBids(
            for: intent, context: context, log: log, excluding: excludingExecutors
        )

        guard !candidates.isEmpty else {
            let error = RobotError.noExecutorAvailable(intent: intent.describedText)
            log.warning("engine", "no executor bid", ["intent": intent.describedText])
            return ActionResult.failure(intent: intent, error: error, duration: Date().timeIntervalSince(started))
        }

        var attempts: [ExecutionAttempt] = []
        let generationBefore = await environment.currentGeneration()
        // The state the bids were resolved against. Anything else is a different screen.
        let generationAtBid = generationBefore

        for (attemptIndex, candidate) in candidates.enumerated() {
            let executor = candidate.executor
            let bid = candidate.bid
            let attemptStart = Date()

            // An executor may raise risk once it knows what it is actually about to touch;
            // `max` is what makes "never lower" structural rather than a rule to remember.
            let effectiveRisk = max(intent.riskLevel, bid.riskAdjustment ?? .low)

            let request = ApprovalRequest(
                intent: intent,
                risk: effectiveRisk,
                tier: executor.tier,
                resolvedTarget: bid.resolvedTarget,
                taskID: taskID,
                context: bid.detail
            )

            var approvedRisk = effectiveRisk
            var executionBid = bid

            // The safety layer first, and always before the human.
            //
            // A refusal that is structural — a floor rule, a profile that does not allow this,
            // a rate limit, an open breaker — must not be dressed up as a question. Asking
            // somebody to approve something the robot was never going to do is how a prompt
            // becomes noise, and a prompt people dismiss by reflex is not a safety control.
            if case .refuse(let error) = await safetyPolicy.evaluate(
                intent: intent, risk: effectiveRisk, tier: executor.tier,
                resolvedTarget: bid.resolvedTarget, attempt: attemptIndex
            ) {
                log.warning("engine", "refused by safety policy", [
                    "intent": intent.describedText,
                    "executor": executor.identifier,
                    "error": error.description,
                ])
                attempts.append(ExecutionAttempt(
                    executorID: executor.identifier, tier: executor.tier, succeeded: false,
                    error: error, detail: "refused before approval",
                    duration: Date().timeIntervalSince(attemptStart)
                ))
                // No fallback. Every refusal here is about the *action*, not about this
                // executor, so a lower tier is the same refusal with a cruder instrument.
                return finish(intent: intent, success: false, error: error, method: nil,
                              outcome: nil, attempts: attempts, started: started,
                              risk: effectiveRisk, changes: [])
            }

            switch await approvalPolicy.decide(request) {
            case .approved, .approvedForSession:
                break
            case .denied(let reason):
                let error = RobotError.approvalDenied(
                    intent: intent.describedText,
                    risk: effectiveRisk,
                    reason: reason
                )
                log.warning("engine", "approval denied", [
                    "intent": intent.describedText,
                    "risk": "\(effectiveRisk)",
                    "reason": reason,
                    "executor": executor.identifier,
                ])
                attempts.append(ExecutionAttempt(
                    executorID: executor.identifier,
                    tier: executor.tier,
                    succeeded: false,
                    error: error,
                    detail: "approval denied",
                    duration: Date().timeIntervalSince(attemptStart)
                ))
                // A denial is a decision about the action, not about this executor. Trying a
                // lower tier would be routing around the human who just said no.
                return finish(
                    intent: intent,
                    success: false,
                    error: error,
                    method: nil,
                    outcome: nil,
                    attempts: attempts,
                    started: started,
                    risk: effectiveRisk,
                    changes: []
                )
            }

            // --- Revalidate ------------------------------------------------------------
            // Deciding what to act on and acting on it are separated by a human's reaction time
            // and by whatever the machine did in the meantime. The bid resolved a target; the
            // executor will resolve it again inside `execute`. If the state graph has moved
            // since the bid, re-resolve now and refuse if the answer is different — otherwise a
            // human who approved pressing "Cancel" can end up pressing whatever slid into its
            // place.
            if !intent.isObservational,
               await environment.currentGeneration() != generationAtBid {
                guard let fresh = await executor.bid(for: intent, context: context),
                      fresh.confidence > 0 else {
                    let error = RobotError.targetChanged(
                        intent: intent.describedText,
                        approved: bid.resolvedTarget ?? bid.detail,
                        now: "no longer available"
                    )
                    log.warning("engine", "target disappeared after approval", [
                        "intent": intent.describedText,
                        "approved": bid.resolvedTarget ?? bid.detail,
                        "executor": executor.identifier,
                    ])
                    attempts.append(ExecutionAttempt(
                        executorID: executor.identifier, tier: executor.tier, succeeded: false,
                        error: error, detail: "revalidation failed",
                        duration: Date().timeIntervalSince(attemptStart)
                    ))
                    // No fallback: a lower tier would be acting on the same moved screen with a
                    // cruder instrument.
                    return finish(intent: intent, success: false, error: error, method: nil,
                                  outcome: nil, attempts: attempts, started: started,
                                  risk: approvedRisk, changes: [])
                }

                if fresh.resolvedTarget != bid.resolvedTarget {
                    let error = RobotError.targetChanged(
                        intent: intent.describedText,
                        approved: bid.resolvedTarget ?? "(unresolved)",
                        now: fresh.resolvedTarget ?? "(unresolved)"
                    )
                    log.warning("engine", "target changed after approval", [
                        "intent": intent.describedText,
                        "approved": bid.resolvedTarget ?? "(unresolved)",
                        "now": fresh.resolvedTarget ?? "(unresolved)",
                        "executor": executor.identifier,
                    ])
                    attempts.append(ExecutionAttempt(
                        executorID: executor.identifier, tier: executor.tier, succeeded: false,
                        error: error, detail: "revalidation failed",
                        duration: Date().timeIntervalSince(attemptStart)
                    ))
                    return finish(intent: intent, success: false, error: error, method: nil,
                                  outcome: nil, attempts: attempts, started: started,
                                  risk: approvedRisk, changes: [])
                }

                // The target held, but the executor may have learned it is riskier than it
                // looked. Risk only ever goes up, and a higher risk needs its own decision.
                let freshRisk = max(intent.riskLevel, fresh.riskAdjustment ?? .low)
                if freshRisk > approvedRisk {
                    let reapproval = ApprovalRequest(
                        intent: intent, risk: freshRisk, tier: executor.tier,
                        resolvedTarget: fresh.resolvedTarget, taskID: taskID, context: fresh.detail
                    )
                    if case .denied(let reason) = await approvalPolicy.decide(reapproval) {
                        let error = RobotError.approvalDenied(
                            intent: intent.describedText, risk: freshRisk, reason: reason
                        )
                        log.warning("engine", "re-approval denied after risk rose", [
                            "intent": intent.describedText,
                            "was": "\(approvedRisk)", "now": "\(freshRisk)", "reason": reason,
                        ])
                        attempts.append(ExecutionAttempt(
                            executorID: executor.identifier, tier: executor.tier, succeeded: false,
                            error: error, detail: "re-approval denied",
                            duration: Date().timeIntervalSince(attemptStart)
                        ))
                        return finish(intent: intent, success: false, error: error, method: nil,
                                      outcome: nil, attempts: attempts, started: started,
                                      risk: freshRisk, changes: [])
                    }
                    approvedRisk = freshRisk
                }

                executionBid = fresh
            }

            do {
                try await environment.control.checkpoint()
                log.debug("engine", "attempting", [
                    "executor": executor.identifier,
                    "tier": "\(executor.tier)",
                    "plan": executionBid.detail,
                ])

                let outcome = try await executor.execute(intent, context: context)
                await safetyPolicy.record(intent: intent, tier: executor.tier, succeeded: true)

                attempts.append(ExecutionAttempt(
                    executorID: executor.identifier,
                    tier: executor.tier,
                    succeeded: true,
                    detail: outcome.detail,
                    duration: Date().timeIntervalSince(attemptStart)
                ))

                let observed = await environment.changes(since: generationBefore).map(\.change)
                let allChanges = outcome.observedChanges + observed

                let method = ExecutionMethod(
                    executorID: executor.identifier,
                    tier: executor.tier,
                    detail: outcome.detail
                )

                log.info("engine", "intent succeeded", [
                    "intent": intent.describedText,
                    "via": method.describedText,
                    "changes": "\(allChanges.count)",
                ])

                return finish(
                    intent: intent,
                    success: true,
                    error: nil,
                    method: method,
                    outcome: outcome,
                    attempts: attempts,
                    started: started,
                    risk: approvedRisk,
                    changes: allChanges
                )
            } catch {
                let robotError = (error as? RobotError) ?? .internalError("\(error)")
                await safetyPolicy.record(intent: intent, tier: executor.tier, succeeded: false)
                attempts.append(ExecutionAttempt(
                    executorID: executor.identifier,
                    tier: executor.tier,
                    succeeded: false,
                    error: robotError,
                    detail: executionBid.detail,
                    duration: Date().timeIntervalSince(attemptStart)
                ))

                // A stop or a pause is not a reason to try a different tier.
                if case .cancelled = robotError {
                    return finish(intent: intent, success: false, error: robotError, method: nil,
                                  outcome: nil, attempts: attempts, started: started,
                                  risk: effectiveRisk, changes: [])
                }
                if case .permissionDenied = robotError {
                    return finish(intent: intent, success: false, error: robotError, method: nil,
                                  outcome: nil, attempts: attempts, started: started,
                                  risk: effectiveRisk, changes: [])
                }

                guard robotError.warrantsFallback else {
                    log.warning("engine", "executor failed, not retrying", [
                        "executor": executor.identifier,
                        "error": robotError.description,
                    ])
                    return finish(intent: intent, success: false, error: robotError, method: nil,
                                  outcome: nil, attempts: attempts, started: started,
                                  risk: effectiveRisk, changes: [])
                }

                log.notice("engine", "executor failed, falling back", [
                    "executor": executor.identifier,
                    "tier": "\(executor.tier)",
                    "error": robotError.description,
                ])
            }
        }

        let lastError = attempts.last?.error ?? .noExecutorAvailable(intent: intent.describedText)
        return finish(intent: intent, success: false, error: lastError, method: nil, outcome: nil,
                      attempts: attempts, started: started, risk: intent.riskLevel, changes: [])
    }

    // MARK: - Bidding

    private struct Candidate {
        let executor: any ActionExecutor
        let bid: ExecutorBid
    }

    private func collectBids(
        for intent: RobotIntent,
        context: ActionContext,
        log: RobotLogger,
        excluding excluded: Set<String> = []
    ) async -> [Candidate] {
        var candidates: [Candidate] = []

        for executor in executors {
            guard !excluded.contains(executor.identifier) else {
                log.debug("engine", "executor excluded by caller", ["id": executor.identifier])
                continue
            }
            guard executor.tier <= deepestPermittedTier else {
                log.trace("engine", "executor below permitted floor", ["id": executor.identifier])
                continue
            }
            guard let bid = await executor.bid(for: intent, context: context) else { continue }
            guard bid.confidence > 0 else { continue }
            candidates.append(Candidate(executor: executor, bid: bid))
        }

        // Tier first, always. Confidence only orders executors that sit at the same tier —
        // a highly confident raw-input executor must never beat a plausible native one.
        candidates.sort { lhs, rhs in
            if lhs.executor.tier != rhs.executor.tier { return lhs.executor.tier < rhs.executor.tier }
            return lhs.bid.confidence > rhs.bid.confidence
        }

        log.debug("engine", "collected bids", [
            "intent": intent.describedText,
            "bids": candidates.map { "\($0.executor.identifier)@\($0.executor.tier)" }.joined(separator: ","),
        ])
        return candidates
    }

    // MARK: - Result assembly

    private func finish(
        intent: RobotIntent,
        success: Bool,
        error: RobotError?,
        method: ExecutionMethod?,
        outcome: ActionOutcome?,
        attempts: [ExecutionAttempt],
        started: Date,
        risk: RiskLevel,
        changes: [StateChange]
    ) -> ActionResult {
        // Reported confidence combines the executor's own confidence with a penalty for how far
        // down the tiers we had to go. A press that resolved through the accessibility tree is
        // a stronger claim to have "pressed Continue" than a click at inferred coordinates, and
        // the caller deserves to see that difference.
        var confidence = success ? (outcome?.confidence ?? 1.0) : 0.0
        if success, let tier = method?.tier, tier.isPixelDerived {
            confidence *= 0.75
        }
        if success, attempts.count > 1 {
            confidence *= 0.95
        }

        return ActionResult(
            intentDescription: intent.describedText,
            success: success,
            error: error,
            executionMethod: method,
            resultingStateChanges: changes,
            output: outcome?.output ?? .none,
            timestamp: started,
            duration: Date().timeIntervalSince(started),
            confidence: min(1.0, max(0.0, confidence)),
            attempts: attempts,
            riskLevel: risk
        )
    }
}
