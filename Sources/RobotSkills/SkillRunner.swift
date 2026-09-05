import Foundation
import RobotKit

/// Executes a stored skill, step by step, through the action engine.
///
/// The runner never decides *how* to do anything — every step is an intent, and the engine picks
/// the executor. What the runner owns is the workflow-level concerns: preconditions, per-step
/// verification, retries, optional steps, and recording the outcome so the skill's confidence
/// reflects reality.
public struct SkillRunner: Sendable {
    private let engine: ActionEngine
    private let store: SkillStore
    private let logger: RobotLogger

    public init(engine: ActionEngine, store: SkillStore, logger: RobotLogger = .disabled) {
        self.engine = engine
        self.store = store
        self.logger = logger
    }

    public func run(
        _ skill: Skill,
        goal: String,
        environment: any RobotEnvironment,
        taskID: String = UUID().uuidString
    ) async -> SkillRunRecord {
        let started = Date()
        let log = logger.taggedWithTask(taskID)
        var results: [ActionResult] = []

        log.info("skill", "running skill", [
            "skill": skill.name,
            "version": "\(skill.version)",
            "steps": "\(skill.steps.count)",
        ])

        // Preconditions first, and refuse rather than proceed. A skill that assumes an app is
        // open will otherwise fail three steps in, having already changed something.
        let initialState = await environment.snapshot()
        for precondition in skill.preconditions {
            guard precondition.evaluate(against: initialState, finder: environment.finder) else {
                let detail = "precondition not met: \(precondition.describedText)"
                log.warning("skill", detail, ["skill": skill.name])
                return await finish(
                    skill: skill, goal: goal, started: started, succeeded: false,
                    failedStepID: nil, detail: detail, results: results
                )
            }
        }

        for step in skill.steps {
            var lastResult: ActionResult?
            var attempt = 0

            // `retryCount` is retries *of the whole step*, including its verification. UI is
            // timing-sensitive in ways no amount of care fully removes, and one retry converts
            // a large share of spurious failures into successes.
            while attempt <= step.retryCount {
                attempt += 1
                let result = await engine.perform(
                    step.intent,
                    taskID: taskID,
                    deadline: Date().addingTimeInterval(step.timeout)
                )
                lastResult = result
                try? await store.logAction(result, taskID: taskID)

                guard result.success else {
                    log.warning("skill", "step failed", [
                        "step": step.description,
                        "attempt": "\(attempt)",
                        "error": result.error?.description ?? "unknown",
                    ])
                    continue
                }

                guard let verification = step.verification else { break }

                let state = await environment.snapshot()
                if verification.evaluate(against: state, finder: environment.finder) {
                    break
                }

                // The action reported success but the world does not agree. This is the failure
                // mode verification exists to catch: a press that landed on the wrong element,
                // or a value that did not stick.
                log.warning("skill", "step verification failed", [
                    "step": step.description,
                    "expected": verification.describedText,
                ])
                lastResult = ActionResult(
                    intentDescription: step.intent.describedText,
                    success: false,
                    error: .conditionNotMet(verification.describedText),
                    executionMethod: result.executionMethod,
                    resultingStateChanges: result.resultingStateChanges,
                    timestamp: result.timestamp,
                    duration: result.duration,
                    confidence: 0,
                    attempts: result.attempts,
                    riskLevel: result.riskLevel
                )
            }

            if let lastResult { results.append(lastResult) }

            let stepSucceeded = lastResult?.success ?? false
            if !stepSucceeded, !step.isOptional {
                let detail = "step \"\(step.description)\" failed: \(lastResult?.error?.description ?? "no result")"
                return await finish(
                    skill: skill, goal: goal, started: started, succeeded: false,
                    failedStepID: step.id, detail: detail, results: results
                )
            }
            if !stepSucceeded, step.isOptional {
                log.info("skill", "optional step skipped", ["step": step.description])
            }
        }

        // Every step passed. That is not the same as the skill having worked — verify the
        // end state the skill claims to produce.
        let finalState = await environment.snapshot()
        for condition in skill.verification {
            guard condition.evaluate(against: finalState, finder: environment.finder) else {
                let detail = "final verification failed: \(condition.describedText)"
                log.warning("skill", detail, ["skill": skill.name])
                return await finish(
                    skill: skill, goal: goal, started: started, succeeded: false,
                    failedStepID: nil, detail: detail, results: results
                )
            }
        }

        return await finish(
            skill: skill, goal: goal, started: started, succeeded: true,
            failedStepID: nil,
            detail: "completed \(skill.steps.count) steps",
            results: results
        )
    }

    private func finish(
        skill: Skill,
        goal: String,
        started: Date,
        succeeded: Bool,
        failedStepID: String?,
        detail: String,
        results: [ActionResult]
    ) async -> SkillRunRecord {
        // Classified from the failing step's own error, so the record can tell "the button is
        // gone" from "a person said no" — the first means the skill needs revising, the second
        // means nothing about the skill at all.
        let failure: FailureKind? = succeeded
            ? nil
            : results.last(where: { !$0.success })?.error.map(FailureKind.init)

        let record = SkillRunRecord(
            skillID: skill.id,
            skillVersion: skill.version,
            goal: goal,
            startedAt: started,
            duration: Date().timeIntervalSince(started),
            succeeded: succeeded,
            failedStepID: failedStepID,
            failure: failure,
            detail: detail,
            stepResults: results
        )
        try? await store.recordRun(record)
        logger.info("skill", succeeded ? "skill succeeded" : "skill failed", [
            "skill": skill.name,
            "detail": detail,
            "seconds": String(format: "%.1f", record.duration),
        ])
        return record
    }
}

/// Turns a sequence of successful actions into a proposed skill.
///
/// The spec's learning model: a workflow is captured after it demonstrably worked, as an
/// explicit candidate a human can read, rather than a model silently updating its own behaviour.
public enum SkillRecorder {

    /// Build a candidate skill from results the robot has already carried out.
    ///
    /// Only successful, state-changing actions become steps. Observations and waits are dropped:
    /// they were scaffolding for the exploratory run, and replaying them would bake one session's
    /// timing into a permanent workflow.
    public static func makeCandidate(
        name: String,
        goal: String,
        intents: [RobotIntent],
        results: [ActionResult],
        verification: [StateCondition] = []
    ) -> Skill? {
        var steps: [SkillStep] = []

        for (intent, result) in zip(intents, results) where result.success {
            switch intent {
            case .observe, .verify, .waitFor:
                continue
            default:
                break
            }
            steps.append(SkillStep(
                description: intent.describedText,
                intent: intent,
                // A step carried out through a pixel-derived tier is worth retrying, because
                // that path is the least reliable one and its failures are often transient.
                retryCount: result.executionMethod?.tier.isPixelDerived == true ? 1 : 0
            ))
        }

        guard !steps.isEmpty else { return nil }

        return Skill(
            name: name,
            description: "Recorded from: \(goal)",
            triggerPhrases: [goal, name],
            steps: steps,
            verification: verification,
            status: .candidate
        )
    }
}
