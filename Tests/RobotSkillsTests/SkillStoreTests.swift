import Foundation
import RobotKit
import Testing
@testable import RobotSkills

@Suite("Skill store", .serialized)
struct SkillStoreTests {

    /// Each test gets its own on-disk database.
    ///
    /// Not `:memory:` — the point is to exercise the real file, WAL mode and schema creation,
    /// which is where a storage layer actually goes wrong.
    private func makeStore() async throws -> (SkillStore, URL) {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("airobot-tests-\(UUID().uuidString)")
        let path = directory.appendingPathComponent("robot.sqlite").path
        return (try await SkillStore(databasePath: path), directory)
    }

    private func sampleSkill(name: String = "test onboarding", status: Skill.Status = .active) -> Skill {
        Skill(
            name: name,
            description: "Runs the onboarding flow",
            triggerPhrases: ["test onboarding", "run onboarding test"],
            preconditions: [.applicationRunning(.name("Onboarding"))],
            steps: [
                SkillStep(intent: .launchApplication(.name("Onboarding"))),
                SkillStep(
                    intent: .press(ElementQuery.parse("Get Started button")),
                    verification: .elementExists(ElementQuery(text: "Child's name"))
                ),
                SkillStep(intent: .setText(ElementQuery.parse("name field"), text: "Ada")),
            ],
            verification: [.elementExists(ElementQuery(text: "Welcome"))],
            status: status
        )
    }

    @Test("A skill survives a round trip through storage")
    func skillRoundTrip() async throws {
        let (store, directory) = try await makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let original = sampleSkill()
        try await store.save(original)

        let loaded = try #require(await store.skill(id: original.id))
        #expect(loaded.name == original.name)
        #expect(loaded.steps.count == 3)
        #expect(loaded.preconditions == original.preconditions)
        // The intents inside the steps have to survive, or a stored skill is just a description.
        #expect(loaded.steps[1].intent == original.steps[1].intent)
        await store.close()
    }

    @Test("Trigger phrases match a goal fuzzily")
    func triggerMatching() async throws {
        let (store, directory) = try await makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        try await store.save(sampleSkill())

        let exact = try await store.match(goal: "test onboarding")
        #expect(exact.first?.matchedPhrase == "test onboarding")

        let fuzzy = try await store.match(goal: "run the onboarding test")
        #expect(!fuzzy.isEmpty)

        let unrelated = try await store.match(goal: "reconcile the quarterly accounts")
        #expect(unrelated.isEmpty)
        await store.close()
    }

    @Test("A candidate revision is never matched automatically")
    func candidatesAreNotMatched() async throws {
        // The spec's rule: a changed workflow is a proposal, not a replacement.
        let (store, directory) = try await makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        try await store.save(sampleSkill(status: .candidate))
        #expect(try await store.match(goal: "test onboarding").isEmpty)
        await store.close()
    }

    @Test("Confidence moves with the success record and starts neutral")
    func confidenceTracksOutcomes() async throws {
        let (store, directory) = try await makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let skill = sampleSkill()
        try await store.save(skill)

        // A single success must not imply certainty, which is what an unsmoothed rate would say.
        try await store.recordRun(run(skill, succeeded: true))
        let afterOne = try #require(await store.skill(id: skill.id))
        #expect(afterOne.confidence > 0.5)
        #expect(afterOne.confidence < 0.8)

        for _ in 0..<8 { try await store.recordRun(run(skill, succeeded: true)) }
        let afterMany = try #require(await store.skill(id: skill.id))
        #expect(afterMany.confidence > afterOne.confidence)
        #expect(afterMany.successCount == 9)
        await store.close()
    }

    @Test("A proven candidate is promoted; a persistently failing skill is retired")
    func promotionAndDemotion() async throws {
        let (store, directory) = try await makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        // One good run is not evidence: it may have worked by coincidence.
        let candidate = sampleSkill(name: "candidate skill", status: .candidate)
        try await store.save(candidate)
        try await store.recordRun(run(candidate, succeeded: true))
        #expect(try await store.skill(id: candidate.id)?.status == .candidate)

        try await store.recordRun(run(candidate, succeeded: true))
        #expect(try await store.skill(id: candidate.id)?.status == .active)

        let failing = sampleSkill(name: "failing skill")
        try await store.save(failing)
        for _ in 0..<6 { try await store.recordRun(run(failing, succeeded: false)) }
        #expect(try await store.skill(id: failing.id)?.status == .deprecated)
        await store.close()
    }

    /// A candidate that fails was a wrong proposal, and is not kept around to be tried again.
    @Test("A candidate that fails twice is abandoned rather than retried forever")
    func candidateAbandoned() async throws {
        let (store, directory) = try await makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let candidate = sampleSkill(name: "hopeful skill", status: .candidate)
        try await store.save(candidate)
        try await store.recordRun(run(candidate, succeeded: false))
        #expect(try await store.skill(id: candidate.id)?.status == .candidate)
        try await store.recordRun(run(candidate, succeeded: false))
        #expect(try await store.skill(id: candidate.id)?.status == .deprecated)
        await store.close()
    }

    /// The lifecycle the whole design turns on: a revision that proves itself replaces the
    /// version it came from, and the old one stops being matched but is not deleted.
    @Test("A validated revision supersedes the version it came from")
    func revisionSupersedes() async throws {
        let (store, directory) = try await makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let original = sampleSkill(name: "open the report")
        try await store.save(original)
        try await store.recordRun(run(original, succeeded: true))
        #expect(try await store.skill(id: original.id)?.status == .active)

        let revision = try await store.createCandidateRevision(
            of: original,
            steps: original.steps + [SkillStep(intent: .press(ElementQuery.parse("Confirm button")))],
            reason: "a confirmation step appeared"
        )

        // While the revision is unproven, the original is what runs.
        let matchesBefore = try await store.match(goal: "open the report")
        #expect(matchesBefore.map(\.skill.id) == [original.id])

        try await store.recordRun(run(revision, succeeded: true))
        try await store.recordRun(run(revision, succeeded: true))

        let promoted = try #require(await store.skill(id: revision.id))
        let replaced = try #require(await store.skill(id: original.id))
        #expect(promoted.status == .active)
        #expect(replaced.status == .superseded)
        // Kept, not deleted: the history of how the current version came to look like it does.
        #expect(replaced.version == 1)
        #expect(promoted.version == 2)

        let matchesAfter = try await store.match(goal: "open the report")
        #expect(matchesAfter.map(\.skill.id) == [revision.id])

        let lineage = try await store.lineage(of: revision.id)
        #expect(lineage.map(\.version) == [1, 2])
        await store.close()
    }

    @Test("Failures are grouped by the step that failed")
    func failureRecords() async throws {
        let (store, directory) = try await makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        var skill = sampleSkill(name: "flaky skill")
        let failingStep = skill.steps[0]
        try await store.save(skill)

        for _ in 0..<3 {
            var record = run(skill, succeeded: false)
            record.failedStepID = failingStep.id
            record.failure = .targetNotFound
            record.detail = "the Continue button is gone"
            try await store.recordRun(record)
        }
        var other = run(skill, succeeded: false)
        other.failedStepID = "some-other-step"
        other.failure = .approvalDenied
        try await store.recordRun(other)

        let failures = try await store.failures(forSkill: skill.id)
        #expect(failures.count == 2)
        let worst = try #require(failures.first)
        #expect(worst.stepID == failingStep.id)
        #expect(worst.occurrences == 3)
        #expect(worst.kind == .targetNotFound)
        #expect(worst.lastDetail.contains("Continue"))
        // A refusal is recorded as a refusal, not as the skill being broken.
        #expect(failures.last?.kind == .approvalDenied)

        skill = try #require(await store.skill(id: skill.id))
        #expect(skill.failureCount == 4)
        await store.close()
    }

    @Test("Revising a skill leaves the original active and untouched")
    func revisionDoesNotOverwrite() async throws {
        let (store, directory) = try await makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let original = sampleSkill()
        try await store.save(original)
        try await store.recordRun(run(original, succeeded: true))

        let revision = try await store.createCandidateRevision(
            of: original,
            steps: original.steps + [SkillStep(intent: .press(ElementQuery.parse("Finish button")))],
            reason: "the flow gained a confirmation step"
        )

        #expect(revision.id != original.id)
        #expect(revision.parentID == original.id)
        #expect(revision.version == original.version + 1)
        #expect(revision.status == .candidate)
        // A revision starts with a clean record; it has not earned the parent's history.
        #expect(revision.successCount == 0)

        let reloadedOriginal = try #require(await store.skill(id: original.id))
        #expect(reloadedOriginal.status == .active)
        #expect(reloadedOriginal.steps.count == 3)
        await store.close()
    }

    @Test("Actions are logged durably and read back newest first")
    func actionLogPersists() async throws {
        let (store, directory) = try await makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        for index in 0..<5 {
            try await store.logAction(ActionResult(
                intentDescription: "action \(index)",
                success: index.isMultiple(of: 2),
                executionMethod: ExecutionMethod(executorID: "test", tier: .accessibilityAction, detail: "d"),
                timestamp: Date().addingTimeInterval(Double(index)),
                riskLevel: .medium
            ), taskID: "task-1")
        }

        let logged = try await store.recentActions(limit: 10)
        #expect(logged.count == 5)
        #expect(logged.first?.intentDescription == "action 4")

        let statistics = try await store.statistics()
        #expect(statistics.actions == 5)
        await store.close()
    }

    @Test("Deleting a skill removes its triggers too")
    func deletionCascades() async throws {
        let (store, directory) = try await makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let skill = sampleSkill()
        try await store.save(skill)
        try await store.deleteSkill(id: skill.id)

        #expect(try await store.skill(id: skill.id) == nil)
        #expect(try await store.match(goal: "test onboarding").isEmpty)
        await store.close()
    }

    private func run(_ skill: Skill, succeeded: Bool) -> SkillRunRecord {
        SkillRunRecord(
            skillID: skill.id, skillVersion: skill.version, goal: "test",
            startedAt: Date(), duration: 1, succeeded: succeeded,
            detail: succeeded ? "ok" : "failed"
        )
    }
}

@Suite("Skill recording")
struct SkillRecorderTests {

    @Test("A candidate is built only from actions that changed something")
    func recorderSkipsScaffolding() throws {
        // Observations and waits were scaffolding for the exploratory run; replaying them would
        // bake one session's timing into a permanent workflow.
        let intents: [RobotIntent] = [
            .observe(.frontmostWindow),
            .launchApplication(.name("Onboarding")),
            .waitFor(.noModalPresented, timeout: 5),
            .press(ElementQuery.parse("Continue button")),
        ]
        let results = intents.map {
            ActionResult(intentDescription: $0.describedText, success: true,
                         executionMethod: ExecutionMethod(executorID: "x", tier: .accessibilityAction, detail: ""))
        }

        let skill = try #require(SkillRecorder.makeCandidate(
            name: "onboard", goal: "run onboarding", intents: intents, results: results
        ))

        #expect(skill.steps.count == 2)
        #expect(skill.status == .candidate)
        #expect(skill.triggerPhrases.contains("run onboarding"))
    }

    @Test("Failed actions are not recorded as steps")
    func recorderSkipsFailures() {
        let intents: [RobotIntent] = [.press(ElementQuery(text: "A")), .press(ElementQuery(text: "B"))]
        let results = [
            ActionResult(intentDescription: "a", success: false, error: .elementNotFound(query: "A", searched: 1)),
            ActionResult(intentDescription: "b", success: false, error: .elementNotFound(query: "B", searched: 1)),
        ]
        #expect(SkillRecorder.makeCandidate(name: "x", goal: "y", intents: intents, results: results) == nil)
    }

    @Test("Steps that ran through a pixel-derived tier are given a retry")
    func pixelDerivedStepsGetRetries() throws {
        // That path is the least reliable one, and its failures are often transient.
        let intents: [RobotIntent] = [.press(ElementQuery(text: "A"))]
        let results = [
            ActionResult(intentDescription: "a", success: true,
                         executionMethod: ExecutionMethod(executorID: "raw", tier: .rawInput, detail: "")),
        ]
        let skill = try #require(SkillRecorder.makeCandidate(name: "x", goal: "y", intents: intents, results: results))
        #expect(skill.steps[0].retryCount == 1)
    }
}
