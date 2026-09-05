import Foundation

/// What the safety layer decided about one action.
public enum SafetyVerdict: Sendable, Equatable {
    case allow
    case refuse(RobotError)
}

/// The gate every action passes through before anyone is asked to approve it.
///
/// Ordering is the whole design. A refusal that is structural — a floor rule, a profile that
/// does not permit shell commands, a rate limit, an open breaker — has to happen *before* the
/// approval prompt, not after. Asking a person to approve something the robot was never going to
/// do teaches them that the prompt is noise, and a prompt people dismiss by reflex is not a
/// safety control.
public protocol SafetyPolicy: Sendable {
    /// Called once per candidate executor, before approval.
    ///
    /// `attempt` is the position in the fallback chain, so a policy can tell one action that is
    /// being retried at a lower tier from several separate actions. Rate limiting counts
    /// *actions*: falling back from the accessibility tier to raw input is one thing the robot
    /// did, not two.
    func evaluate(
        intent: RobotIntent,
        risk: RiskLevel,
        tier: ExecutionTier,
        resolvedTarget: String?,
        attempt: Int
    ) async -> SafetyVerdict

    /// Called after an attempt, so the breaker can learn.
    func record(intent: RobotIntent, tier: ExecutionTier, succeeded: Bool) async
}

/// A policy that permits everything. For tests, and for the embedded robot before a profile is
/// chosen — never for the daemon, which always has one.
public struct PermissiveSafetyPolicy: SafetyPolicy {
    public init() {}
    public func evaluate(intent: RobotIntent, risk: RiskLevel, tier: ExecutionTier, resolvedTarget: String?, attempt: Int) async -> SafetyVerdict { .allow }
    public func record(intent: RobotIntent, tier: ExecutionTier, succeeded: Bool) async {}
}

/// The local safety floor: profile rules and the floor beneath them, plus rate limiting and a
/// circuit breaker.
///
/// An actor, because the rate limiter and the breaker are shared mutable state consulted from
/// every action, and because "how many actions in the last minute" has to be one answer rather
/// than several racing ones.
///
/// Nothing in here consults a model, a network service, or a client. That is the point: the
/// safety layer is below everything that can be talked to.
public actor LocalSafetyFloor: SafetyPolicy {

    private var profile: AccessProfile
    private let logger: RobotLogger
    private let clock: @Sendable () -> Date

    /// Timestamps of recent actions, newest last. Bounded by the window, not by a count.
    private var recentActions: [(at: Date, risky: Bool)] = []

    private struct BreakerState {
        var consecutiveFailures = 0
        var openedAt: Date?
    }
    private var breakers: [String: BreakerState] = [:]

    public init(
        profile: AccessProfile = .guarded,
        logger: RobotLogger = .disabled,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.profile = profile
        self.logger = logger
        self.clock = clock
    }

    public func currentProfile() -> AccessProfile { profile }

    /// Change the profile.
    ///
    /// Deliberately not reachable over the protocol. A client that could widen the safety
    /// envelope from the socket would make the envelope a suggestion — and the socket is the
    /// side an untrusted webpage's contents eventually reach. The profile is chosen where the
    /// daemon is started.
    public func setProfile(_ newProfile: AccessProfile) {
        logger.notice("safety", "access profile changed", [
            "from": profile.name, "to": newProfile.name,
        ])
        profile = newProfile
    }

    // MARK: - Evaluation

    public func evaluate(
        intent: RobotIntent,
        risk: RiskLevel,
        tier: ExecutionTier,
        resolvedTarget: String?,
        attempt: Int
    ) async -> SafetyVerdict {
        if let refusal = floorVerdict(for: intent) { return refusal }
        if let refusal = profileVerdict(for: intent, tier: tier) { return refusal }
        if let refusal = breakerVerdict(for: intent, tier: tier) { return refusal }

        // Only the first candidate counts against the rate limit. The rest of the chain is the
        // same action being retried with a cruder instrument, and charging for each tier would
        // make the limit mean something different depending on how many executors happened to
        // bid.
        guard attempt == 0 else { return .allow }
        if let refusal = rateVerdict(for: intent, risk: risk) { return refusal }

        recentActions.append((clock(), risk > .low))
        return .allow
    }

    public func record(intent: RobotIntent, tier: ExecutionTier, succeeded: Bool) async {
        let key = breakerKey(intent, tier)
        var state = breakers[key] ?? BreakerState()
        if succeeded {
            if state.consecutiveFailures > 0 {
                logger.debug("safety", "breaker reset", ["key": key])
            }
            state = BreakerState()
        } else {
            state.consecutiveFailures += 1
            if state.consecutiveFailures >= profile.circuitBreaker.failureThreshold, state.openedAt == nil {
                state.openedAt = clock()
                logger.warning("safety", "circuit breaker opened", [
                    "key": key,
                    "failures": "\(state.consecutiveFailures)",
                    "cooldown": "\(profile.circuitBreaker.cooldownSeconds)s",
                ])
            }
        }
        breakers[key] = state
    }

    // MARK: - The floor

    /// Rules no profile can relax.
    private func floorVerdict(for intent: RobotIntent) -> SafetyVerdict? {
        switch intent {
        case .runCommand(let command):
            let line = command.describedText
            if let pattern = SafetyFloor.deniedPattern(in: line) {
                return refusal(intent, rule: "denied-command", detail:
                    "\"\(pattern)\" is refused unconditionally: it destroys something that cannot be undone")
            }
            if let (path, root) = protectedWrite(in: command) {
                return refusal(intent, rule: "protected-path", detail:
                    "\(path) is inside \(root), which the robot may not modify")
            }
            return nil

        case .writeTerminal(_, let text, let submit):
            // A line typed into a pty is arbitrary code execution by another name. Without this
            // case, "open a shell and type it" would be the way around every rule above.
            guard submit else { return nil }
            if let pattern = SafetyFloor.deniedPattern(in: text) {
                return refusal(intent, rule: "denied-command", detail:
                    "\"\(pattern)\" is refused unconditionally, in a shell session as anywhere else")
            }
            if let (path, root) = protectedWrite(in: ShellCommand.shell(text)) {
                return refusal(intent, rule: "protected-path", detail:
                    "\(path) is inside \(root), which the robot may not modify")
            }
            return nil

        case .openFile(let path, _), .openProject(let path, _), .runProject(let path), .buildProject(let path):
            // Opening is a read, so only the floor's *modification* rules would apply — but a
            // build writes into its project directory, and pointing one at a system path is
            // never what was meant.
            guard case .openFile = intent else {
                if let root = SafetyFloor.protectedRoot(containing: path, additional: profile.protectedPaths) {
                    return refusal(intent, rule: "protected-path", detail: "\(path) is inside \(root)")
                }
                return nil
            }
            return nil

        default:
            return nil
        }
    }

    /// An argument that names a protected path, handed to something that writes.
    private func protectedWrite(in command: ShellCommand) -> (path: String, root: String)? {
        let executable = (command.executable as NSString).lastPathComponent.lowercased()
        let words = command.useShell
            ? (command.arguments.last ?? "").split(separator: " ").map(String.init)
            : [executable] + command.arguments

        let mutating = words.contains { SafetyFloor.mutatingExecutables.contains($0.lowercased()) }
        guard mutating else { return nil }

        for word in words where word.hasPrefix("/") || word.hasPrefix("~") {
            if let root = SafetyFloor.protectedRoot(containing: word, additional: profile.protectedPaths) {
                return (word, root)
            }
        }
        return nil
    }

    // MARK: - The profile

    private func profileVerdict(for intent: RobotIntent, tier: ExecutionTier) -> SafetyVerdict? {
        // A shell session is a shell. A profile that says no to `runCommand` and yes to a pty
        // would not be saying anything at all.
        let shellLine: String?
        switch intent {
        case .runCommand(let command): shellLine = command.describedText
        case .openTerminal: shellLine = ""
        case .writeTerminal(_, let text, let submit): shellLine = submit ? text : ""
        case .signalTerminal, .closeTerminal: shellLine = ""
        default: shellLine = nil
        }

        if let line = shellLine {
            guard profile.allowsShellCommands else {
                return refusal(intent, rule: "profile", detail:
                    "the \(profile.name) profile does not permit shell commands")
            }
            let lowered = line.lowercased()
            if !lowered.isEmpty,
               let pattern = profile.deniedCommandPatterns.first(where: { lowered.contains($0.lowercased()) }) {
                return refusal(intent, rule: "profile-denylist", detail:
                    "\"\(pattern)\" is refused by the \(profile.name) profile")
            }
        }

        guard tier <= profile.deepestPermittedTier else {
            return refusal(intent, rule: "profile-tier", detail:
                "the \(profile.name) profile does not go below \(profile.deepestPermittedTier), and this needs \(tier)")
        }
        return nil
    }

    // MARK: - Rate limiting

    private func rateVerdict(for intent: RobotIntent, risk: RiskLevel) -> SafetyVerdict? {
        let now = clock()
        recentActions.removeAll { now.timeIntervalSince($0.at) > 60 }

        let total = recentActions.count
        let risky = recentActions.filter(\.risky).count
        let isRisky = risk > .low

        // A limit of zero is not a rate at all — it is the profile saying it does not do this.
        // Reporting it as "too fast" would tell somebody to wait for something that will never
        // become available.
        if isRisky, profile.rateLimit.riskyActionsPerMinute == 0 {
            return refusal(intent, rule: "profile", detail:
                "the \(profile.name) profile does not take actions that change anything")
        }
        if profile.rateLimit.actionsPerMinute == 0 {
            return refusal(intent, rule: "profile", detail:
                "the \(profile.name) profile does not take actions")
        }

        if total >= profile.rateLimit.actionsPerMinute {
            return .refuse(.rateLimited(
                intent: intent.describedText,
                limit: profile.rateLimit.actionsPerMinute,
                window: "minute"
            ))
        }
        if isRisky, risky >= profile.rateLimit.riskyActionsPerMinute {
            return .refuse(.rateLimited(
                intent: intent.describedText,
                limit: profile.rateLimit.riskyActionsPerMinute,
                window: "minute (risky actions)"
            ))
        }
        return nil
    }

    // MARK: - Circuit breaker

    private func breakerVerdict(for intent: RobotIntent, tier: ExecutionTier) -> SafetyVerdict? {
        let key = breakerKey(intent, tier)
        guard var state = breakers[key], let openedAt = state.openedAt else { return nil }

        let elapsed = clock().timeIntervalSince(openedAt)
        guard elapsed >= profile.circuitBreaker.cooldownSeconds else {
            return .refuse(.circuitOpen(
                intent: intent.describedText,
                failures: state.consecutiveFailures,
                retryInSeconds: profile.circuitBreaker.cooldownSeconds - elapsed
            ))
        }
        // Cooldown elapsed: let exactly one attempt through. If it fails, the breaker opens
        // again immediately rather than granting another full run of attempts.
        state.openedAt = nil
        state.consecutiveFailures = profile.circuitBreaker.failureThreshold - 1
        breakers[key] = state
        logger.notice("safety", "circuit breaker half-open", ["key": key])
        return nil
    }

    /// What counts as "the same action" for the breaker.
    ///
    /// The intent's shape and the tier, not the specific text — retrying the same failing press
    /// against a different label is a different problem, but hammering the same one through the
    /// same executor is the loop worth breaking.
    private func breakerKey(_ intent: RobotIntent, _ tier: ExecutionTier) -> String {
        switch intent {
        case .press(let query): return "press:\(query.text ?? "?"):\(tier)"
        case .setText(let query, _), .clearText(let query): return "text:\(query.text ?? "?"):\(tier)"
        case .runCommand(let command): return "command:\(command.executable):\(tier)"
        case .openTerminal(let session, _), .writeTerminal(let session, _, _),
             .signalTerminal(let session, _), .closeTerminal(let session):
            return "terminal:\(session):\(tier)"
        case .launchApplication(let selector): return "launch:\(selector):\(tier)"
        case .quitApplication(let selector, _): return "quit:\(selector):\(tier)"
        default: return "intent:\(intent.describedText):\(tier)"
        }
    }

    private func refusal(_ intent: RobotIntent, rule: String, detail: String) -> SafetyVerdict {
        logger.warning("safety", "refused", [
            "intent": intent.describedText, "rule": rule, "detail": detail,
        ])
        return .refuse(.refusedBySafetyPolicy(intent: intent.describedText, rule: rule, detail: detail))
    }
}
