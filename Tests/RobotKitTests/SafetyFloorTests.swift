import Foundation
import Testing
@testable import RobotKit

/// The rules that hold when everything else has been talked around.
///
/// These are the checks that matter when a model has suggested something, a user has clicked
/// yes, and the profile is permissive: the floor is the last thing standing, so it is tested for
/// what it refuses rather than for what it allows.
@Suite("Local safety floor")
struct SafetyFloorTests {

    private func command(_ line: String) -> RobotIntent {
        .runCommand(ShellCommand.shell(line))
    }

    private func direct(_ executable: String, _ arguments: [String] = []) -> RobotIntent {
        .runCommand(ShellCommand(executable: executable, arguments: arguments))
    }

    private func verdict(
        _ floor: LocalSafetyFloor,
        _ intent: RobotIntent,
        risk: RiskLevel? = nil,
        tier: ExecutionTier = .commandLine
    ) async -> SafetyVerdict {
        await floor.evaluate(
            intent: intent, risk: risk ?? intent.riskLevel, tier: tier, resolvedTarget: nil, attempt: 0
        )
    }

    private func refusal(_ verdict: SafetyVerdict) -> RobotError? {
        guard case .refuse(let error) = verdict else { return nil }
        return error
    }

    // MARK: The floor

    @Test("The unconditionally destructive commands are refused under every profile")
    func destructiveCommandsAreAlwaysRefused() async throws {
        let lines = [
            "rm -rf /",
            "rm  -rf  /",                       // spacing is not a way around it
            "sudo rm -rf / --no-preserve-root",
            "diskutil eraseDisk JHFS+ Empty disk0",
            "dd if=/dev/zero of=/dev/disk0",
            "csrutil disable",
            "security delete-keychain login.keychain",
            ":(){:|:&};:",
        ]
        // `trusted` is the most permissive profile that exists. If it refuses these, nothing can
        // allow them.
        for profile in AccessProfile.presets where profile.allowsShellCommands {
            let floor = LocalSafetyFloor(profile: profile)
            for line in lines {
                let error = refusal(await verdict(floor, command(line)))
                #expect(error != nil, "\(profile.name) allowed \"\(line)\"")
                if case .refusedBySafetyPolicy(_, let rule, _)? = error {
                    #expect(rule == "denied-command", "\(line) was refused for the wrong reason: \(rule)")
                }
            }
        }
    }

    @Test("Writing into a protected path is refused; reading from it is not")
    func protectedPathsBlockWritesOnly() async throws {
        let floor = LocalSafetyFloor(profile: .trusted)

        #expect(refusal(await verdict(floor, direct("/bin/rm", ["/System/Library/Fonts/Helvetica.ttc"]))) != nil)
        #expect(refusal(await verdict(floor, direct("/bin/mv", ["/tmp/x", "/usr/bin/x"]))) != nil)
        #expect(refusal(await verdict(floor, command("chmod 777 ~/.ssh"))) != nil)

        // Looking is always allowed. A robot that cannot read `/System` cannot tell you what
        // version of anything you are running.
        #expect(refusal(await verdict(floor, direct("/bin/cat", ["/System/Library/CoreServices/SystemVersion.plist"]))) == nil)
        #expect(refusal(await verdict(floor, direct("/bin/ls", ["/usr/bin"]))) == nil)
    }

    @Test("A protected root does not match a path that merely starts with its name")
    func protectedRootMatchesPathsNotPrefixes() {
        #expect(SafetyFloor.path("/System/Library", isInside: "/System"))
        #expect(!SafetyFloor.path("/SystemDemo/thing", isInside: "/System"))
        #expect(SafetyFloor.path("/usr/bin/../bin/ls", isInside: "/usr/bin"))
        #expect(!SafetyFloor.path("/usr/local/bin/tool", isInside: "/usr/bin"))
    }

    // MARK: The profile

    @Test("A read-only profile has no shell at all")
    func readOnlyProfileRefusesCommands() async throws {
        let floor = LocalSafetyFloor(profile: .readOnly)
        let error = refusal(await verdict(floor, command("echo hello")))
        guard case .refusedBySafetyPolicy(_, let rule, _)? = error else {
            Issue.record("expected a profile refusal, got \(String(describing: error))")
            return
        }
        #expect(rule == "profile")
    }

    @Test("A read-only profile refuses to change anything, and says so as a profile rule")
    func readOnlyRefusesRiskyActions() async throws {
        // Not "you are going too fast" — that would tell somebody to wait for something that
        // never becomes available.
        let floor = LocalSafetyFloor(profile: .readOnly)
        let error = refusal(await verdict(floor, .press(ElementQuery(text: "Go")), tier: .accessibilityAction))
        guard case .refusedBySafetyPolicy(_, let rule, let detail)? = error else {
            Issue.record("expected a profile refusal, got \(String(describing: error))")
            return
        }
        #expect(rule == "profile")
        #expect(detail.contains("does not take actions that change anything"))
    }

    @Test("A profile that stops above raw input refuses an executor below it")
    func tierCeilingIsEnforced() async throws {
        var profile = AccessProfile.trusted
        profile.deepestPermittedTier = .accessibilityAction
        let floor = LocalSafetyFloor(profile: profile)
        let allowed = await verdict(floor, .press(ElementQuery(text: "Continue")), tier: .accessibilityAction)
        #expect(refusal(allowed) == nil)

        let refused = refusal(await verdict(floor, .press(ElementQuery(text: "Continue")), tier: .rawInput))
        guard case .refusedBySafetyPolicy(_, let rule, _)? = refused else {
            Issue.record("expected a tier refusal, got \(String(describing: refused))")
            return
        }
        #expect(rule == "profile-tier")
    }

    @Test("No profile can auto-approve a critical action, however it is built")
    func criticalIsNeverAutoApproved() throws {
        // Through the initializer, through the setter, and through the decoder — the three ways
        // a profile can come into existence.
        #expect(AccessProfile(name: "x", autoApproveUpTo: .critical).autoApproveUpTo == .high)

        var profile = AccessProfile.trusted
        profile.setAutoApproveUpTo(.critical)
        #expect(profile.autoApproveUpTo == .high)

        let json = #"{"name":"loose","autoApproveUpTo":"critical"}"#
        let decoded = try JSONDecoder().decode(AccessProfile.self, from: Data(json.utf8))
        #expect(decoded.autoApproveUpTo == .high)
    }

    // MARK: Rate limiting

    @Test("Risky actions are capped per minute, and the cap is per risk")
    func riskyActionsAreRateLimited() async throws {
        var profile = AccessProfile.trusted
        profile.rateLimit = RateLimit(actionsPerMinute: 100, riskyActionsPerMinute: 3)
        let floor = LocalSafetyFloor(profile: profile)

        for index in 0..<3 {
            #expect(refusal(await verdict(floor, .press(ElementQuery(text: "Go")), tier: .accessibilityAction)) == nil,
                    "press \(index) should have been allowed")
        }
        let refused = refusal(await verdict(floor, .press(ElementQuery(text: "Go")), tier: .accessibilityAction))
        guard case .rateLimited(_, let limit, _)? = refused else {
            Issue.record("expected a rate limit, got \(String(describing: refused))")
            return
        }
        #expect(limit == 3)

        // Reading is not what the limit is protecting against, and it still has headroom.
        #expect(refusal(await verdict(floor, .observe(.frontmostWindow), risk: .low, tier: .nativeAPI)) == nil)
    }

    @Test("The window slides: a minute later the budget is back")
    func rateLimitWindowSlides() async throws {
        // A deterministic clock, because a test that sleeps for a minute is a test nobody runs.
        let now = Clock()
        var profile = AccessProfile.trusted
        profile.rateLimit = RateLimit(actionsPerMinute: 100, riskyActionsPerMinute: 1)
        let floor = LocalSafetyFloor(profile: profile, clock: { now.value })

        #expect(refusal(await verdict(floor, .press(ElementQuery(text: "Go")), tier: .accessibilityAction)) == nil)
        #expect(refusal(await verdict(floor, .press(ElementQuery(text: "Go")), tier: .accessibilityAction)) != nil)

        now.advance(by: 61)
        #expect(refusal(await verdict(floor, .press(ElementQuery(text: "Go")), tier: .accessibilityAction)) == nil)
    }

    @Test("Falling back to a lower tier is one action, not several")
    func fallbackDoesNotSpendTheRateBudgetTwice() async throws {
        // Otherwise the limit means something different depending on how many executors happened
        // to bid on the intent, which is not something a person setting it can reason about.
        var profile = AccessProfile.trusted
        profile.rateLimit = RateLimit(actionsPerMinute: 100, riskyActionsPerMinute: 2)
        let floor = LocalSafetyFloor(profile: profile)
        let intent = RobotIntent.press(ElementQuery(text: "Go"))

        for attempt in 0..<4 {
            let verdict = await floor.evaluate(
                intent: intent, risk: .medium, tier: .accessibilityAction,
                resolvedTarget: nil, attempt: attempt
            )
            #expect(refusal(verdict) == nil, "attempt \(attempt) of one action was refused")
        }

        // Two *actions* have now been spent... no: one. A second and third should still run.
        #expect(refusal(await verdict(floor, intent, risk: .medium, tier: .accessibilityAction)) == nil)
        #expect(refusal(await verdict(floor, intent, risk: .medium, tier: .accessibilityAction)) != nil)
    }

    // MARK: Circuit breaker

    @Test("Repeated failures open the breaker, and it closes after the cooldown")
    func breakerOpensAndRecovers() async throws {
        let now = Clock()
        var profile = AccessProfile.trusted
        profile.circuitBreaker = CircuitBreakerSettings(failureThreshold: 3, cooldownSeconds: 30)
        let floor = LocalSafetyFloor(profile: profile, clock: { now.value })
        let intent = RobotIntent.press(ElementQuery(text: "Retry"))

        for _ in 0..<3 {
            #expect(refusal(await verdict(floor, intent, tier: .accessibilityAction)) == nil)
            await floor.record(intent: intent, tier: .accessibilityAction, succeeded: false)
        }

        let refused = refusal(await verdict(floor, intent, tier: .accessibilityAction))
        guard case .circuitOpen(_, let failures, _)? = refused else {
            Issue.record("expected an open breaker, got \(String(describing: refused))")
            return
        }
        #expect(failures == 3)

        // A different action is unaffected: the breaker is about this loop, not about the robot.
        #expect(refusal(await verdict(floor, .press(ElementQuery(text: "Something Else")), tier: .accessibilityAction)) == nil)

        now.advance(by: 31)
        #expect(refusal(await verdict(floor, intent, tier: .accessibilityAction)) == nil, "cooldown should let one through")

        // And that one attempt failing re-opens it immediately, rather than granting another
        // full run of attempts.
        await floor.record(intent: intent, tier: .accessibilityAction, succeeded: false)
        #expect(refusal(await verdict(floor, intent, tier: .accessibilityAction)) != nil)
    }

    @Test("A success clears the failure count")
    func successResetsTheBreaker() async throws {
        var profile = AccessProfile.trusted
        profile.circuitBreaker = CircuitBreakerSettings(failureThreshold: 2, cooldownSeconds: 30)
        let floor = LocalSafetyFloor(profile: profile)
        let intent = RobotIntent.press(ElementQuery(text: "Flaky"))

        await floor.record(intent: intent, tier: .accessibilityAction, succeeded: false)
        await floor.record(intent: intent, tier: .accessibilityAction, succeeded: true)
        await floor.record(intent: intent, tier: .accessibilityAction, succeeded: false)

        #expect(refusal(await verdict(floor, intent, tier: .accessibilityAction)) == nil)
    }

    /// A clock a test can move.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_700_000_000)

        var value: Date {
            lock.lock(); defer { lock.unlock() }
            return current
        }

        func advance(by seconds: TimeInterval) {
            lock.lock(); defer { lock.unlock() }
            current = current.addingTimeInterval(seconds)
        }
    }
}
