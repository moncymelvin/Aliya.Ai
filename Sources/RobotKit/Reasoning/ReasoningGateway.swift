import Foundation

/// The only door between the robot and an external model.
///
/// Two jobs, both about containment:
///
///  1. **Outbound** — build the smallest useful context. Screenshots never leave; the UI tree is
///     summarized rather than dumped; history is truncated. Every field is size-capped.
///  2. **Inbound** — treat the response as untrusted. A recommendation is a *string* until this
///     gateway has checked it against the allowed vocabulary, resolved its target in the current
///     state, and confirmed its risk is within policy. Anything that fails is dropped, with the
///     reason recorded.
///
/// The spec's rule that "the local robot must validate any recommended actions before executing
/// them" lives here, and it is not advisory: `validate` is the only way to turn a
/// `ProposedAction` into a `RobotIntent`.
public struct ReasoningGateway: Sendable {

    public struct Policy: Sendable {
        /// The highest risk an externally-proposed action may carry.
        ///
        /// `.medium` by default. A model that has never seen the user's screen suggesting a HIGH
        /// or CRITICAL action — deleting files, submitting a form — should not be able to reach
        /// the approval gate at all, let alone pass it.
        public var maximumProposedRisk: RiskLevel
        /// Whether a model may propose running shell commands. Off by default, because
        /// "run this command" is arbitrary code execution by another name.
        public var allowShellCommands: Bool
        /// Cap on actions taken from one response, so a single call cannot queue up a long
        /// unsupervised run.
        public var maximumActionsPerResponse: Int
        /// Character budget for the state summary.
        public var maximumStateCharacters: Int
        /// How many prior attempts to include.
        public var maximumAttempts: Int

        public init(
            maximumProposedRisk: RiskLevel = .medium,
            allowShellCommands: Bool = false,
            maximumActionsPerResponse: Int = 5,
            maximumStateCharacters: Int = 6000,
            maximumAttempts: Int = 8
        ) {
            self.maximumProposedRisk = maximumProposedRisk
            self.allowShellCommands = allowShellCommands
            self.maximumActionsPerResponse = maximumActionsPerResponse
            self.maximumStateCharacters = maximumStateCharacters
            self.maximumAttempts = maximumAttempts
        }
    }

    /// One rejected proposal and why. Surfaced so a mismatch between what the model suggests and
    /// what the robot will do is visible rather than silent.
    public struct Rejection: Sendable, Hashable {
        public var action: ProposedAction
        public var reason: String
    }

    public struct ValidatedPlan: Sendable {
        public var analysis: String
        public var intents: [RobotIntent]
        public var rejected: [Rejection]
        public var confidence: Double
        public var blocked: String?
        public var providerDescription: String
    }

    private let provider: any ReasoningProvider
    private let policy: Policy
    private let finder: SemanticElementFinder
    private let logger: RobotLogger

    public init(
        provider: any ReasoningProvider,
        policy: Policy = Policy(),
        finder: SemanticElementFinder = SemanticElementFinder(),
        logger: RobotLogger = .disabled,
        redactor: SecretRedactor? = nil
    ) {
        self.provider = provider
        self.policy = policy
        self.finder = finder
        self.logger = logger
        self.redactor = redactor
    }

    /// The filter applied to everything outbound. Nil means the process-wide one.
    private let redactor: SecretRedactor?

    public var providerIdentifier: String { provider.identifier }
    /// The model the provider would use, in the provider's own words.
    public var providerDescription: String { provider.modelDescription }
    /// The risk ceiling this gateway will not propose past, whatever a model returns.
    public var maximumProposedRisk: RiskLevel { policy.maximumProposedRisk }

    public func isAvailable() async -> Bool { await provider.isAvailable() }

    /// The intents an external model may propose.
    ///
    /// Read-only and low-risk by default. This list is both the prompt's vocabulary and the
    /// validator's allowlist, so the two can never drift apart.
    public static func defaultAvailableActions(includeShell: Bool) -> [ReasoningContext.AvailableAction] {
        var actions: [ReasoningContext.AvailableAction] = [
            .init(name: "observe", description: "Re-read the current screen state", parameters: []),
            .init(name: "focus_application", description: "Bring an application to the front", parameters: ["application"]),
            .init(name: "launch_application", description: "Start an application", parameters: ["application"]),
            .init(name: "press", description: "Press a button, menu item or link by its visible name", parameters: ["target"]),
            .init(name: "set_text", description: "Put text into a named field", parameters: ["target", "text"]),
            .init(name: "select", description: "Select a row, tab or list item", parameters: ["target"]),
            .init(name: "scroll", description: "Scroll a container", parameters: ["target", "direction"]),
            .init(name: "open_file", description: "Open a file or folder", parameters: ["path", "application"]),
            .init(name: "open_url", description: "Open a URL", parameters: ["url"]),
            .init(name: "wait_for", description: "Wait until an element with this name appears", parameters: ["target"]),
            .init(name: "verify", description: "Check that an element with this name exists", parameters: ["target"]),
            .init(name: "build_project", description: "Build the project at a path", parameters: ["path"]),
            .init(name: "run_project", description: "Run the project at a path", parameters: ["path"]),
        ]
        if includeShell {
            actions.append(.init(
                name: "run_command",
                description: "Run a shell command and capture its output",
                parameters: ["command"]
            ))
        }
        return actions
    }

    // MARK: - Outbound

    /// Assemble a size-bounded context from the current world and what has been tried.
    public func buildContext(
        goal: String,
        state: ComputerState,
        attempts: [ActionResult],
        events: [StateEvent],
        notes: [String: String] = [:]
    ) -> ReasoningContext {
        var summary = state.summary(maxElementsPerWindow: 20)
        if summary.count > policy.maximumStateCharacters {
            // Truncate the tail rather than the head: the frontmost application is written first
            // and is what the model most needs.
            summary = String(summary.prefix(policy.maximumStateCharacters))
                + "\n... state summary truncated ..."
        }

        let recentAttempts = attempts.suffix(policy.maximumAttempts).map(ReasoningContext.AttemptSummary.init)
        let errors = attempts.compactMap(\.error).map(\.description).suffix(5)

        // Everything outbound is redacted, without exception.
        //
        // The state summary carries element *values*, which is how a token pasted into a text
        // field or a `Bearer` header left on screen would otherwise reach a model. Errors carry
        // captured stderr. Notes are whatever a caller passed. None of it was written with an
        // external service in mind, and the model is the one destination from which a leak cannot
        // be taken back.
        //
        // Note also what is *not* here and never will be: the process environment. There is no
        // path from `ProcessInfo.processInfo.environment` into a `ReasoningContext`, and
        // `ReasoningRedactionTests` fails if one appears.
        let redactor = self.redactor ?? SecretRegistry.redactor
        return ReasoningContext(
            goal: redactor.redact(goal),
            currentState: redactor.redact(summary),
            attempts: recentAttempts.map { attempt in
                var redacted = attempt
                redacted.intent = redactor.redact(attempt.intent)
                redacted.method = attempt.method.map(redactor.redact)
                redacted.error = attempt.error.map(redactor.redact)
                return redacted
            },
            availableActions: Self.defaultAvailableActions(includeShell: policy.allowShellCommands),
            errors: errors.map(redactor.redact),
            recentEvents: events.suffix(15).map { redactor.redact($0.change.describedText) },
            notes: redactor.redact(notes)
        )
    }

    // MARK: - Round trip

    /// Ask for reasoning and return only what survives validation.
    public func consult(
        goal: String,
        state: ComputerState,
        attempts: [ActionResult],
        events: [StateEvent],
        notes: [String: String] = [:]
    ) async throws -> ValidatedPlan {
        guard await provider.isAvailable() else {
            throw RobotError.reasoningUnavailable("provider \(provider.identifier) is not available")
        }

        let context = buildContext(goal: goal, state: state, attempts: attempts, events: events, notes: notes)

        logger.info("reasoning", "consulting external provider", [
            "provider": provider.identifier,
            "model": provider.modelDescription,
            "goal": goal,
            "stateChars": "\(context.currentState.count)",
            "attempts": "\(context.attempts.count)",
        ])

        let response = try await provider.reason(about: context)
        return validate(response, against: state)
    }

    // MARK: - Inbound validation

    /// Turn proposals into intents, dropping everything that does not check out.
    public func validate(_ response: ReasoningResponse, against state: ComputerState) -> ValidatedPlan {
        var intents: [RobotIntent] = []
        var rejected: [Rejection] = []

        let allowed = Set(Self.defaultAvailableActions(includeShell: policy.allowShellCommands).map(\.name))

        for action in response.nextActions {
            guard intents.count < policy.maximumActionsPerResponse else {
                rejected.append(Rejection(action: action, reason: "exceeded the per-response action limit"))
                continue
            }

            let normalizedName = action.intent.lowercased().replacingOccurrences(of: "-", with: "_")
            guard allowed.contains(normalizedName) else {
                rejected.append(Rejection(action: action, reason: "\"\(action.intent)\" is not an allowed action"))
                continue
            }

            switch translate(action, named: normalizedName, state: state) {
            case .success(let intent):
                guard intent.riskLevel <= policy.maximumProposedRisk else {
                    rejected.append(Rejection(
                        action: action,
                        reason: "risk \(intent.riskLevel) exceeds the proposal ceiling \(policy.maximumProposedRisk)"
                    ))
                    continue
                }
                intents.append(intent)
            case .failure(let reason):
                rejected.append(Rejection(action: action, reason: reason))
            }
        }

        for rejection in rejected {
            logger.warning("reasoning", "rejected proposed action", [
                "intent": rejection.action.intent,
                "target": rejection.action.target ?? "",
                "reason": rejection.reason,
            ])
        }

        logger.info("reasoning", "validated plan", [
            "accepted": "\(intents.count)",
            "rejected": "\(rejected.count)",
            "confidence": String(format: "%.2f", response.confidence),
        ])

        return ValidatedPlan(
            analysis: response.analysis,
            intents: intents,
            rejected: rejected,
            confidence: response.confidence,
            blocked: response.blocked,
            providerDescription: response.providerDescription
        )
    }

    private enum Translation {
        case success(RobotIntent)
        case failure(String)
    }

    private func translate(_ action: ProposedAction, named name: String, state: ComputerState) -> Translation {
        /// A target must be findable in the world we can actually see. This is the check that
        /// stops a hallucinated "Confirm Purchase" button from being turned into a real press.
        enum TargetResolution {
            case resolved(ElementQuery)
            case rejected(String)
        }

        func requireResolvableTarget() -> TargetResolution {
            guard let target = action.target, !target.trimmingCharacters(in: .whitespaces).isEmpty else {
                return .rejected("missing required parameter \"target\"")
            }
            let query = ElementQuery.parse(target)
            guard finder.findOne(query, in: state) != nil else {
                return .rejected("no element matching \"\(target)\" exists in the current state")
            }
            return .resolved(query)
        }

        switch name {
        case "observe":
            return .success(.observe(.frontmostWindow))

        case "focus_application":
            guard let app = action.application ?? action.target else {
                return .failure("missing required parameter \"application\"")
            }
            return .success(.focusApplication(.parse(app)))

        case "launch_application":
            guard let app = action.application ?? action.target else {
                return .failure("missing required parameter \"application\"")
            }
            return .success(.launchApplication(.parse(app)))

        case "press":
            switch requireResolvableTarget() {
            case .resolved(let query): return .success(.press(query))
            case .rejected(let reason): return .failure(reason)
            }

        case "set_text":
            guard let text = action.text else { return .failure("missing required parameter \"text\"") }
            switch requireResolvableTarget() {
            case .resolved(let query): return .success(.setText(query, text: text))
            case .rejected(let reason): return .failure(reason)
            }

        case "select":
            switch requireResolvableTarget() {
            case .resolved(let query): return .success(.select(query))
            case .rejected(let reason): return .failure(reason)
            }

        case "scroll":
            let direction = ScrollDirection(rawValue: (action.text ?? "down").lowercased()) ?? .down
            let query = action.target.map { ElementQuery.parse($0) }
            return .success(.scroll(query, direction: direction, amount: 3))

        case "open_file":
            guard let path = action.path ?? action.target else {
                return .failure("missing required parameter \"path\"")
            }
            let expanded = (path as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expanded) else {
                return .failure("path does not exist: \(expanded)")
            }
            return .success(.openFile(path: expanded, application: action.application.map { .parse($0) }))

        case "open_url":
            guard let url = action.url ?? action.target, URL(string: url)?.scheme != nil else {
                return .failure("missing or malformed parameter \"url\"")
            }
            return .success(.openURL(url, application: nil))

        case "wait_for":
            guard let target = action.target else { return .failure("missing required parameter \"target\"") }
            // Not required to exist yet — that is the point of waiting for it.
            return .success(.waitFor(.elementExists(ElementQuery.parse(target)), timeout: 20))

        case "verify":
            guard let target = action.target else { return .failure("missing required parameter \"target\"") }
            return .success(.verify(.elementExists(ElementQuery.parse(target))))

        case "build_project", "run_project":
            guard let path = action.path ?? action.target else {
                return .failure("missing required parameter \"path\"")
            }
            let expanded = (path as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expanded) else {
                return .failure("path does not exist: \(expanded)")
            }
            return .success(name == "build_project" ? .buildProject(path: expanded) : .runProject(path: expanded))

        case "run_command":
            guard policy.allowShellCommands else {
                return .failure("shell commands from external reasoning are disabled by policy")
            }
            guard let line = action.command, !line.trimmingCharacters(in: .whitespaces).isEmpty else {
                return .failure("missing required parameter \"command\"")
            }
            return .success(.runCommand(.shell(line)))

        default:
            return .failure("unhandled action \"\(name)\"")
        }
    }
}
