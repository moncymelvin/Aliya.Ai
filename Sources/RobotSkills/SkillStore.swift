import Foundation
import RobotKit

/// Persistent storage for skills, their run history, and the action log.
///
/// The revision rule from the spec lives here: a successful skill is never silently overwritten.
/// Changing a proven workflow produces a *candidate* revision that has to earn its own record
/// before it can supersede the original.
public actor SkillStore {
    private let database: SQLiteDatabase
    private let logger: RobotLogger
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(databasePath: String, logger: RobotLogger = .disabled) async throws {
        self.database = try SQLiteDatabase(path: databasePath, logger: logger)
        self.logger = logger

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder

        try await database.configure()
        try await createSchema()
    }

    /// Default location: `~/Library/Application Support/AIRobot/robot.sqlite`.
    public static func defaultDatabasePath() -> String {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("AIRobot/robot.sqlite").path
    }

    private func createSchema() async throws {
        // Denormalized on purpose: the full skill lives in `payload` as JSON so the schema never
        // has to change when the domain model gains a field, while the columns that queries
        // actually filter and sort on are materialized alongside it.
        try await database.execute("""
        CREATE TABLE IF NOT EXISTS skills (
            id             TEXT PRIMARY KEY,
            name           TEXT NOT NULL,
            description    TEXT NOT NULL DEFAULT '',
            version        INTEGER NOT NULL DEFAULT 1,
            status         TEXT NOT NULL DEFAULT 'candidate',
            parent_id      TEXT,
            success_count  INTEGER NOT NULL DEFAULT 0,
            failure_count  INTEGER NOT NULL DEFAULT 0,
            confidence     REAL NOT NULL DEFAULT 0.5,
            created_at     REAL NOT NULL,
            updated_at     REAL NOT NULL,
            payload        BLOB NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_skills_status ON skills(status);
        CREATE INDEX IF NOT EXISTS idx_skills_name ON skills(name);

        CREATE TABLE IF NOT EXISTS skill_triggers (
            skill_id  TEXT NOT NULL REFERENCES skills(id) ON DELETE CASCADE,
            phrase    TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_triggers_skill ON skill_triggers(skill_id);

        CREATE TABLE IF NOT EXISTS skill_runs (
            id           TEXT PRIMARY KEY,
            skill_id     TEXT NOT NULL,
            skill_version INTEGER NOT NULL,
            goal         TEXT NOT NULL DEFAULT '',
            started_at   REAL NOT NULL,
            duration     REAL NOT NULL,
            succeeded    INTEGER NOT NULL,
            detail       TEXT NOT NULL DEFAULT '',
            payload      BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_runs_skill ON skill_runs(skill_id, started_at DESC);

        CREATE TABLE IF NOT EXISTS action_log (
            id         INTEGER PRIMARY KEY AUTOINCREMENT,
            timestamp  REAL NOT NULL,
            task_id    TEXT,
            intent     TEXT NOT NULL,
            succeeded  INTEGER NOT NULL,
            executor   TEXT,
            tier       INTEGER,
            risk       INTEGER NOT NULL DEFAULT 0,
            error      TEXT,
            duration   REAL NOT NULL DEFAULT 0,
            payload    BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_action_log_time ON action_log(timestamp DESC);
        CREATE INDEX IF NOT EXISTS idx_action_log_task ON action_log(task_id);
        """)
    }

    // MARK: - Skills

    public func save(_ skill: Skill) async throws {
        var stored = skill
        stored.updatedAt = Date()
        let payload = try encoder.encode(stored)

        try await database.run("""
            INSERT INTO skills (id, name, description, version, status, parent_id,
                                success_count, failure_count, confidence, created_at, updated_at, payload)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                description = excluded.description,
                version = excluded.version,
                status = excluded.status,
                parent_id = excluded.parent_id,
                success_count = excluded.success_count,
                failure_count = excluded.failure_count,
                confidence = excluded.confidence,
                updated_at = excluded.updated_at,
                payload = excluded.payload
            """, [
                .text(stored.id), .text(stored.name), .text(stored.description),
                .int(stored.version), .text(stored.status.rawValue),
                .optionalText(stored.parentID),
                .int(stored.successCount), .int(stored.failureCount), .real(stored.confidence),
                .date(stored.createdAt), .date(stored.updatedAt), .blob(payload),
            ])

        try await database.run("DELETE FROM skill_triggers WHERE skill_id = ?", [.text(stored.id)])
        for phrase in stored.triggerPhrases {
            try await database.run(
                "INSERT INTO skill_triggers (skill_id, phrase) VALUES (?, ?)",
                [.text(stored.id), .text(phrase)]
            )
        }

        logger.info("skills", "saved skill", ["id": stored.id, "name": stored.name, "version": "\(stored.version)"])
    }

    public func skill(id: String) async throws -> Skill? {
        let rows = try await database.blobColumn("SELECT payload FROM skills WHERE id = ?", [.text(id)])
        return try rows.first.map { try decoder.decode(Skill.self, from: $0) }
    }

    public func allSkills(status: Skill.Status? = nil) async throws -> [Skill] {
        let rows: [Data]
        if let status {
            rows = try await database.blobColumn(
                "SELECT payload FROM skills WHERE status = ? ORDER BY confidence DESC, name ASC",
                [.text(status.rawValue)]
            )
        } else {
            rows = try await database.blobColumn("SELECT payload FROM skills ORDER BY confidence DESC, name ASC")
        }
        return try rows.map { try decoder.decode(Skill.self, from: $0) }
    }

    public func deleteSkill(id: String) async throws {
        try await database.run("DELETE FROM skill_triggers WHERE skill_id = ?", [.text(id)])
        try await database.run("DELETE FROM skills WHERE id = ?", [.text(id)])
        logger.notice("skills", "deleted skill", ["id": id])
    }

    // MARK: - Matching

    /// Skills whose trigger phrases match a goal.
    ///
    /// Only `active` skills are considered: a candidate revision is never selected automatically,
    /// which is the mechanism preventing an unproven rewrite of a working workflow from quietly
    /// taking over.
    public func match(goal: String, minimumScore: Double = 0.6) async throws -> [SkillMatch] {
        let candidates = try await allSkills(status: .active)
        var matches: [SkillMatch] = []

        for skill in candidates {
            var best: (score: Double, phrase: String)?

            for phrase in skill.triggerPhrases {
                let score = StringMatching.fuzzyScore(query: goal, candidate: phrase)
                if best == nil || score > best!.score { best = (score, phrase) }
            }
            // The name is an implicit trigger, discounted slightly against a phrase the author
            // wrote deliberately.
            let nameScore = StringMatching.fuzzyScore(query: goal, candidate: skill.name) * 0.9
            if best == nil || nameScore > best!.score { best = (nameScore, skill.name) }

            guard let best, best.score >= minimumScore else { continue }

            // A skill that has failed repeatedly should lose to one that works, even if its
            // trigger phrase is a slightly better textual match.
            let combined = best.score * (0.7 + 0.3 * skill.confidence)

            matches.append(SkillMatch(
                skill: skill,
                score: combined,
                matchedPhrase: best.phrase,
                explanation: "trigger \"\(best.phrase)\" @\(String(format: "%.2f", best.score)), skill confidence \(String(format: "%.2f", skill.confidence))"
            ))
        }

        return matches.sorted { $0.score > $1.score }
    }

    // MARK: - Run outcomes

    /// Record a run and update the skill's confidence.
    ///
    /// Promotion is deliberate and conservative: a candidate becomes active only after it has
    /// actually worked. Demotion is likewise gradual — a single failure does not retire a skill
    /// with a long good record, but a run of them will.
    public func recordRun(_ record: SkillRunRecord) async throws {
        let payload = try encoder.encode(record)
        try await database.run("""
            INSERT INTO skill_runs (id, skill_id, skill_version, goal, started_at, duration, succeeded, detail, payload)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [
                .text(record.id), .text(record.skillID), .int(record.skillVersion),
                .text(record.goal), .date(record.startedAt), .real(record.duration),
                .bool(record.succeeded), .text(record.detail), .blob(payload),
            ])

        guard var skill = try await skill(id: record.skillID) else { return }

        if record.succeeded {
            skill.successCount += 1
        } else {
            skill.failureCount += 1
        }
        skill.recomputeConfidence()

        // Candidate → active, on evidence rather than on one lucky run.
        if skill.hasEarnedValidation {
            skill.status = .active
            logger.notice("skills", "candidate validated", [
                "id": skill.id, "name": skill.name, "runs": "\(skill.successCount)",
            ])
            try await save(skill)
            // The revision has earned its place, so the version it was derived from steps aside.
            try await supersedeAncestors(of: skill)
            return
        }

        // A candidate that fails is retired rather than kept around to be tried again: it was a
        // proposal, and the proposal was wrong.
        if skill.status == .candidate, skill.failureCount >= 2 {
            skill.status = .deprecated
            logger.notice("skills", "candidate abandoned after repeated failure", [
                "id": skill.id, "name": skill.name, "failures": "\(skill.failureCount)",
            ])
        }

        if skill.status == .active, skill.confidence < 0.3, skill.totalRuns >= 4 {
            skill.status = .deprecated
            logger.warning("skills", "deprecated unreliable skill", [
                "id": skill.id,
                "name": skill.name,
                "confidence": String(format: "%.2f", skill.confidence),
            ])
        }

        try await save(skill)
    }

    /// Retire the version a validated revision replaced, and its ancestors.
    ///
    /// Walking the chain rather than only the immediate parent: a revision of a revision leaves
    /// two older versions behind, and an old one still marked active would go on being matched.
    private func supersedeAncestors(of skill: Skill) async throws {
        var ancestorID = skill.parentID
        var seen: Set<String> = [skill.id]

        while let id = ancestorID, seen.insert(id).inserted {
            guard var ancestor = try await self.skill(id: id) else { return }
            ancestorID = ancestor.parentID
            guard ancestor.status == .active || ancestor.status == .candidate else { continue }
            ancestor.status = .superseded
            ancestor.updatedAt = Date()
            try await save(ancestor)
            logger.notice("skills", "superseded by a validated revision", [
                "superseded": ancestor.id,
                "version": "\(ancestor.version)",
                "by": skill.id,
                "newVersion": "\(skill.version)",
            ])
        }
    }

    /// What has gone wrong with a skill, grouped by step.
    ///
    /// Read from the run records rather than kept as a separate counter, so it cannot drift from
    /// what actually happened.
    public func failures(forSkill id: String, limit: Int = 100) async throws -> [SkillFailure] {
        let records = try await runs(forSkill: id, limit: limit).filter { !$0.succeeded }
        guard let skill = try await skill(id: id) else { return [] }

        var byStep: [String: SkillFailure] = [:]
        for record in records {
            let key = record.failedStepID ?? "unknown"
            let description = skill.steps.first { $0.id == record.failedStepID }?.description ?? ""
            if var existing = byStep[key] {
                existing.occurrences += 1
                if record.startedAt > existing.lastSeen {
                    existing.lastSeen = record.startedAt
                    existing.lastDetail = record.detail
                    existing.kind = record.failure ?? existing.kind
                }
                byStep[key] = existing
            } else {
                byStep[key] = SkillFailure(
                    stepID: record.failedStepID,
                    stepDescription: description,
                    kind: record.failure,
                    occurrences: 1,
                    lastSeen: record.startedAt,
                    lastDetail: record.detail
                )
            }
        }
        return byStep.values.sorted { ($0.occurrences, $0.lastSeen) > ($1.occurrences, $1.lastSeen) }
    }

    /// Every version of a skill, oldest first — the revision history.
    public func lineage(of id: String) async throws -> [Skill] {
        var chain: [Skill] = []
        var seen: Set<String> = []
        var current = try await skill(id: id)
        while let skill = current, seen.insert(skill.id).inserted {
            chain.append(skill)
            current = skill.parentID.flatMap { parent in chain.first { $0.id == parent } } ?? nil
            if let parentID = skill.parentID, !seen.contains(parentID) {
                current = try await self.skill(id: parentID)
            } else {
                current = nil
            }
        }
        return chain.reversed()
    }

    public func runs(forSkill id: String, limit: Int = 20) async throws -> [SkillRunRecord] {
        let rows = try await database.blobColumn(
            "SELECT payload FROM skill_runs WHERE skill_id = ? ORDER BY started_at DESC LIMIT ?",
            [.text(id), .int(limit)]
        )
        return try rows.map { try decoder.decode(SkillRunRecord.self, from: $0) }
    }

    /// Create a new candidate revision of an existing skill.
    ///
    /// The original is left untouched and active. This is the spec's rule made concrete: a
    /// changed workflow is a proposal, not a replacement.
    public func createCandidateRevision(of original: Skill, steps: [SkillStep], reason: String) async throws -> Skill {
        var revision = original
        revision.id = UUID().uuidString
        revision.parentID = original.id
        revision.version = original.version + 1
        revision.steps = steps
        revision.status = .candidate
        revision.successCount = 0
        revision.failureCount = 0
        revision.confidence = 0.5
        revision.createdAt = Date()
        revision.updatedAt = Date()
        revision.description = original.description.isEmpty
            ? "Revision: \(reason)"
            : "\(original.description)\n\nRevision v\(revision.version): \(reason)"

        try await save(revision)
        logger.notice("skills", "created candidate revision", [
            "parent": original.id,
            "revision": revision.id,
            "version": "\(revision.version)",
            "reason": reason,
        ])
        return revision
    }

    // MARK: - Action log

    /// Append one action result to the durable log.
    ///
    /// The spec asks for action logging under safety, and this is it: a permanent, queryable
    /// record of everything the robot did to the computer, what it used to do it, and whether
    /// it worked. Distinct from the text log, which rotates and is for humans.
    public func logAction(_ unredacted: ActionResult, taskID: String?) async throws {
        // Redacted on the way in, because this record is permanent. A terminal transcript
        // captured in `output` outlives the session that produced it, and a token inside it would
        // outlive every reason anyone had to run the command.
        let result = unredacted.redacted()
        let payload = (try? encoder.encode(result)) ?? Data()
        try await database.run("""
            INSERT INTO action_log (timestamp, task_id, intent, succeeded, executor, tier, risk, error, duration, payload)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [
                .date(result.timestamp), .optionalText(taskID), .text(result.intentDescription),
                .bool(result.success),
                .optionalText(result.executionMethod?.executorID),
                result.executionMethod.map { .int($0.tier.rawValue) } ?? .null,
                .int(result.riskLevel.rawValue),
                .optionalText(result.error?.description),
                .real(result.duration),
                .blob(payload),
            ])
    }

    public func recentActions(limit: Int = 50) async throws -> [ActionResult] {
        let rows = try await database.blobColumn(
            "SELECT payload FROM action_log ORDER BY timestamp DESC LIMIT ?",
            [.int(limit)]
        )
        return try rows.map { try decoder.decode(ActionResult.self, from: $0) }
    }

    public func statistics() async throws -> (skills: Int, runs: Int, actions: Int) {
        let skills = try await database.intColumn("SELECT COUNT(*) FROM skills").first ?? 0
        let runs = try await database.intColumn("SELECT COUNT(*) FROM skill_runs").first ?? 0
        let actions = try await database.intColumn("SELECT COUNT(*) FROM action_log").first ?? 0
        return (skills, runs, actions)
    }

    public func close() async {
        await database.close()
    }
}
