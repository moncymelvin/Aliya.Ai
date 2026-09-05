import Foundation
import RobotKit
import RobotSkills

/// How a goal was ultimately handled.
public enum TaskStrategy: String, Sendable, Codable {
    /// Matched a stored skill and replayed it.
    case storedSkill
    /// Parsed directly into a known intent.
    case parsedIntent
    /// Resolved by looking at the current screen.
    case localExploration
    /// Escalated to an external model.
    case externalReasoning
    /// Nothing could handle it.
    case unresolved
}

public struct TaskResult: Sendable {
    public var goal: String
    public var taskID: String
    public var success: Bool
    public var strategy: TaskStrategy
    public var results: [ActionResult]
    public var skillRun: SkillRunRecord?
    /// Present when an external model was consulted.
    public var analysis: String?
    public var error: RobotError?
    public var duration: TimeInterval
    /// A readable account of what was tried, in order. This is the debugging surface for
    /// "why did it do that".
    public var trace: [String]
    /// One record per verified step. Empty for a task that never got as far as acting.
    public var steps: [StepRecord] = []

    public var describedText: String {
        var lines = ["\(success ? "SUCCESS" : "FAILED") [\(strategy.rawValue)] \(goal) (\(String(format: "%.1f", duration))s)"]
        lines.append(contentsOf: trace.map { "  · \($0)" })
        for result in results {
            lines.append("  " + result.describedText.replacingOccurrences(of: "\n", with: "\n  "))
        }
        if let analysis { lines.append("  analysis: \(analysis)") }
        if let error { lines.append("  error: \(error.description)") }
        return lines.joined(separator: "\n")
    }
}

/// Decides how to accomplish a goal, cheapest and most certain path first.
///
/// The escalation order is the whole design in one place:
///
///   1. a stored skill — proven, deterministic, free;
///   2. a directly parsed intent — deterministic, free;
///   3. local exploration of what is actually on screen — cheap, no network;
///   4. an external model — slow, costs money, and only sees what we choose to tell it.
///
/// Each step is tried only because the one before it could not answer. That ordering is what
/// makes the external model an escalation mechanism rather than the operating system.
public actor TaskOrchestrator {
    private let engine: ActionEngine
    private let runtime: RobotRuntime
    private let skillStore: SkillStore
    private let skillRunner: SkillRunner
    private let parser: IntentParser
    private let gateway: ReasoningGateway
    private let logger: RobotLogger
    /// Every action a task takes goes through this: act, verify, recover, bounded.
    private let steps: StepRunner

    /// A stored skill below this confidence is not replayed blind.
    private let skillThreshold: Double
    /// A parsed intent below this confidence falls through to exploration.
    private let parseThreshold: Double
    /// An element match below this is not acted on without more evidence.
    private let explorationThreshold: Double
    /// How many consult-execute rounds an escalated task may take.
    private let maximumReasoningRounds: Int

    public init(
        engine: ActionEngine,
        runtime: RobotRuntime,
        skillStore: SkillStore,
        skillRunner: SkillRunner,
        parser: IntentParser,
        gateway: ReasoningGateway,
        logger: RobotLogger = .disabled,
        skillThreshold: Double = 0.7,
        parseThreshold: Double = 0.8,
        explorationThreshold: Double = 0.85,
        maximumReasoningRounds: Int = 3,
        recovery: RecoveryPolicy = RecoveryPolicy()
    ) {
        self.steps = StepRunner(engine: engine, runtime: runtime, policy: recovery, logger: logger)
        self.engine = engine
        self.runtime = runtime
        self.skillStore = skillStore
        self.skillRunner = skillRunner
        self.parser = parser
        self.gateway = gateway
        self.logger = logger
        self.skillThreshold = skillThreshold
        self.parseThreshold = parseThreshold
        self.explorationThreshold = explorationThreshold
        self.maximumReasoningRounds = maximumReasoningRounds
    }

    /// Accomplish a goal.
    ///
    /// `taskID` is a parameter rather than something minted here because the caller may already
    /// have published it: a client that starts a task is handed an identifier immediately, and a
    /// result carrying a *different* one would be impossible to correlate with the events, the
    /// audit log, or the task it asked for.
    /// Reports progress as it happens.
    ///
    /// A long task that says nothing until it finishes is indistinguishable from a hung one, so
    /// each decision and each action is announced as it lands.
    public typealias ProgressReporter = @Sendable (_ message: String?, _ result: ActionResult?) async -> Void

    public func run(
        goal: String,
        allowExternalReasoning: Bool = true,
        taskID: String = UUID().uuidString,
        progress: ProgressReporter? = nil
    ) async -> TaskResult {
        let started = Date()
        let log = logger.taggedWithTask(taskID)
        var trace: [String] = []

        log.info("task", "starting", ["goal": goal, "taskID": taskID])

        // 1 — a skill that has done this before.
        if let match = try? await skillStore.match(goal: goal).first, match.score >= skillThreshold {
            trace.append("matched skill \"\(match.skill.name)\" (\(match.explanation))")
            log.info("task", "using stored skill", ["skill": match.skill.name, "score": String(format: "%.2f", match.score)])

            await progress?("matched skill \"\(match.skill.name)\"", nil)
            let record = await skillRunner.run(match.skill, goal: goal, environment: runtime, taskID: taskID)
            return TaskResult(
                goal: goal, taskID: taskID, success: record.succeeded, strategy: .storedSkill,
                results: record.stepResults, skillRun: record,
                error: record.succeeded ? nil : .conditionNotMet(record.detail),
                duration: Date().timeIntervalSince(started), trace: trace,
                // A skill's own steps carry their own pre- and postconditions, which the runner
                // has already checked; they are reported in the same shape as any other step.
                steps: record.stepResults.enumerated().map { index, result in
                    StepRecord(
                        index: index,
                        intent: result.intentDescription,
                        expected: "the skill's own postcondition",
                        verification: result.success ? .verified : .failed,
                        attempts: [StepAttempt(
                            executorID: result.executionMethod?.executorID,
                            tier: result.executionMethod?.tier,
                            succeeded: result.success,
                            failure: result.error.map(FailureKind.init),
                            errorDescription: result.error?.description,
                            durationSeconds: result.duration
                        )],
                        succeeded: result.success,
                        failure: result.error.map(FailureKind.init),
                        durationSeconds: result.duration
                    )
                }
            )
        }
        trace.append("no stored skill matched")

        // 2 — a goal the parser recognizes outright.
        if let parsed = parser.parse(goal), parsed.confidence >= parseThreshold {
            trace.append("parsed as \(parsed.rule): \(parsed.intent.describedText)")
            log.info("task", "parsed directly", ["rule": parsed.rule])

            await progress?("parsed as \(parsed.rule)", nil)
            let outcome = await perform(parsed.intent, index: 0, taskID: taskID, progress: progress)
            trace.append(outcome.record.describedText)

            if outcome.succeeded {
                return TaskResult(
                    goal: goal, taskID: taskID, success: true, strategy: .parsedIntent,
                    results: outcome.results, duration: Date().timeIntervalSince(started),
                    trace: trace, steps: [outcome.record]
                )
            }

            // A failure here is not the end: exploration or reasoning may still find a way, and
            // the failed attempt — with its classification — is useful context for both.
            return await escalate(
                goal: goal, taskID: taskID, started: started, trace: trace,
                priorResults: outcome.results, priorSteps: [outcome.record],
                allowExternalReasoning: allowExternalReasoning,
                progress: progress
            )
        }
        trace.append("no deterministic parse")

        return await escalate(
            goal: goal, taskID: taskID, started: started, trace: trace,
            priorResults: [], priorSteps: [], allowExternalReasoning: allowExternalReasoning,
            progress: progress
        )
    }

    // MARK: - One step

    /// Perform one intent through the step runner, logging it and reporting progress.
    ///
    /// Every action a task takes goes through here, which is what makes "was it verified" a
    /// property of the task record rather than something each strategy has to remember.
    private func perform(
        _ intent: RobotIntent,
        index: Int,
        taskID: String,
        progress: ProgressReporter?
    ) async -> StepRunner.Outcome {
        var report: (@Sendable (String) async -> Void)?
        if let progress {
            report = { message in await progress(message, nil) }
        }
        let outcome = await steps.run(intent, index: index, taskID: taskID, progress: report)
        for result in outcome.results {
            try? await skillStore.logAction(result, taskID: taskID)
            await progress?(nil, result)
        }
        return outcome
    }

    // MARK: - Escalation

    private func escalate(
        goal: String,
        taskID: String,
        started: Date,
        trace: [String],
        priorResults: [ActionResult],
        priorSteps: [StepRecord],
        allowExternalReasoning: Bool,
        progress: ProgressReporter? = nil
    ) async -> TaskResult {
        var trace = trace
        var results = priorResults
        var steps = priorSteps
        let log = logger.taggedWithTask(taskID)

        // 3 — look at what is actually on screen.
        let state: ComputerState
        if let refreshed = try? await runtime.refreshState(.frontmostWindow) {
            state = refreshed
        } else {
            state = await runtime.snapshot()
        }
        let query = ElementQuery.parse(goal)
        let matches = runtime.finder.find(query, in: state)

        if let best = matches.first, best.score >= explorationThreshold {
            // Only act unprompted when one candidate clearly stands out. Two near-equal matches
            // means the goal was ambiguous, and guessing is exactly what must not happen.
            let runnerUp = matches.count > 1 ? matches[1].score : 0
            if best.score - runnerUp > 0.08 {
                trace.append("exploration found \(best.element.compactDescription) @\(String(format: "%.2f", best.score))")
                log.info("task", "resolved by exploration", ["element": best.element.compactDescription])

                await progress?("resolved by exploration: \(best.element.compactDescription)", nil)
                let outcome = await perform(
                    .press(query), index: steps.count, taskID: taskID, progress: progress
                )
                results.append(contentsOf: outcome.results)
                steps.append(outcome.record)
                trace.append(outcome.record.describedText)

                if outcome.succeeded {
                    return TaskResult(
                        goal: goal, taskID: taskID, success: true, strategy: .localExploration,
                        results: results, duration: Date().timeIntervalSince(started),
                        trace: trace, steps: steps
                    )
                }
            } else {
                trace.append("exploration found \(matches.count) near-equal candidates; too ambiguous to act on")
            }
        } else {
            trace.append("exploration found no confident match on screen")
        }

        // 4 — ask for help.
        guard allowExternalReasoning, await gateway.isAvailable() else {
            trace.append(allowExternalReasoning
                ? "no reasoning provider configured"
                : "external reasoning disabled for this task")
            return TaskResult(
                goal: goal, taskID: taskID, success: false, strategy: .unresolved,
                results: results,
                error: steps.last?.failure.map { .conditionNotMet("\($0.rawValue)") }
                    ?? .noExecutorAvailable(intent: goal),
                duration: Date().timeIntervalSince(started), trace: trace, steps: steps
            )
        }

        return await reason(
            goal: goal, taskID: taskID, started: started,
            trace: trace, results: results, steps: steps, progress: progress
        )
    }

    private func reason(
        goal: String,
        taskID: String,
        started: Date,
        trace: [String],
        results: [ActionResult],
        steps: [StepRecord],
        progress: ProgressReporter? = nil
    ) async -> TaskResult {
        var trace = trace
        var results = results
        var steps = steps
        var analysis: String?
        let log = logger.taggedWithTask(taskID)

        for round in 1...maximumReasoningRounds {
            let state = await runtime.snapshot()
            let events = await runtime.recentEvents(limit: 20)

            let plan: ReasoningGateway.ValidatedPlan
            do {
                plan = try await gateway.consult(goal: goal, state: state, attempts: results, events: events)
            } catch {
                let robotError = (error as? RobotError) ?? .reasoningUnavailable("\(error)")
                trace.append("reasoning failed: \(robotError.description)")
                return TaskResult(
                    goal: goal, taskID: taskID, success: false, strategy: .externalReasoning,
                    results: results, analysis: analysis, error: robotError,
                    duration: Date().timeIntervalSince(started), trace: trace, steps: steps
                )
            }

            analysis = plan.analysis
            trace.append("round \(round): \(plan.analysis)")
            for rejection in plan.rejected {
                trace.append("  rejected \"\(rejection.action.intent)\": \(rejection.reason)")
            }

            if let blocked = plan.blocked {
                trace.append("provider reports the goal is blocked: \(blocked)")
                return TaskResult(
                    goal: goal, taskID: taskID, success: false, strategy: .externalReasoning,
                    results: results, analysis: analysis,
                    error: .conditionNotMet(blocked),
                    duration: Date().timeIntervalSince(started), trace: trace, steps: steps
                )
            }

            guard !plan.intents.isEmpty else {
                trace.append("round \(round): no executable actions survived validation")
                return TaskResult(
                    goal: goal, taskID: taskID, success: false, strategy: .externalReasoning,
                    results: results, analysis: analysis,
                    error: .reasoningRejected("no proposed action was valid in the current state"),
                    duration: Date().timeIntervalSince(started), trace: trace, steps: steps
                )
            }

            var allSucceeded = true
            await progress?("reasoning: \(plan.analysis)", nil)
            for intent in plan.intents {
                let outcome = await perform(
                    intent, index: steps.count, taskID: taskID, progress: progress
                )
                results.append(contentsOf: outcome.results)
                steps.append(outcome.record)
                if !outcome.succeeded {
                    allSucceeded = false
                    trace.append("  " + outcome.record.describedText)
                    // Stop the batch: later steps were planned against a state that no longer
                    // holds. The next round re-consults with the failure as context.
                    break
                }
            }

            if allSucceeded {
                log.info("task", "reasoning plan completed", ["round": "\(round)", "actions": "\(plan.intents.count)"])
                return TaskResult(
                    goal: goal, taskID: taskID, success: true, strategy: .externalReasoning,
                    results: results, analysis: analysis,
                    duration: Date().timeIntervalSince(started), trace: trace, steps: steps
                )
            }
        }

        trace.append("gave up after \(maximumReasoningRounds) reasoning rounds")
        return TaskResult(
            goal: goal, taskID: taskID, success: false, strategy: .externalReasoning,
            results: results, analysis: analysis,
            error: .conditionNotMet("goal not achieved within \(maximumReasoningRounds) reasoning rounds"),
            duration: Date().timeIntervalSince(started), trace: trace, steps: steps
        )
    }
}
