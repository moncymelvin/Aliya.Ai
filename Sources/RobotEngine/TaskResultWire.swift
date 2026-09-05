import Foundation
import RobotIPC
import RobotKit
import RobotSkills

/// Conversions between the engine's task types and the protocol's.
///
/// One place, deliberately. Both the daemon and the in-process client path need this mapping,
/// and two copies would drift the moment a field is added.
extension TaskResult {
    public var payload: TaskResultPayload {
        TaskResultPayload(
            goal: goal,
            taskID: taskID,
            success: success,
            strategy: strategy.wire,
            results: results,
            skillRun: skillRun?.summary,
            analysis: analysis,
            error: error,
            durationSeconds: duration,
            trace: trace,
            steps: steps
        )
    }
}

extension TaskStrategy {
    public var wire: TaskStrategyWire {
        switch self {
        case .storedSkill: return .storedSkill
        case .parsedIntent: return .parsedIntent
        case .localExploration: return .localExploration
        case .externalReasoning: return .externalReasoning
        case .unresolved: return .unresolved
        }
    }
}

extension SkillRunRecord {
    /// Reduced to what a client needs. The full record repeats every step's `ActionResult`, and
    /// those are already in `TaskResultPayload.results`.
    public var summary: SkillRunSummary {
        SkillRunSummary(
            id: id,
            skillID: skillID,
            skillVersion: skillVersion,
            succeeded: succeeded,
            failedStepID: failedStepID,
            failure: failure,
            detail: detail,
            durationSeconds: duration
        )
    }
}

extension Skill {
    public var summary: SkillSummary {
        SkillSummary(
            id: id, name: name, description: description, status: status.rawValue,
            version: version, successCount: successCount, failureCount: failureCount,
            confidence: confidence, triggerPhrases: triggerPhrases, updatedAt: updatedAt
        )
    }
}
