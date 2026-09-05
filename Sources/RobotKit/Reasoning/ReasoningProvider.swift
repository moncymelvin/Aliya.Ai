import Foundation

/// What the robot sends when it needs help thinking.
///
/// Note what is not in here: no screenshots, no full UI tree, no transcript of everything that
/// has ever happened. The spec is emphatic on this and it is also simply correct — the external
/// model is a consultant being briefed, not an operator watching a screen. Everything here is
/// deliberately compact and structured.
public struct ReasoningContext: Sendable, Codable {
    /// What the user actually asked for.
    public var goal: String
    /// A bounded, human-readable rendering of the current world.
    public var currentState: String
    /// What has already been tried, and how it went.
    public var attempts: [AttemptSummary]
    /// The intents the robot is willing to carry out. The model may only choose from these.
    public var availableActions: [AvailableAction]
    /// Errors encountered so far — usually the reason we are asking at all.
    public var errors: [String]
    /// Recent state changes, most recent last.
    public var recentEvents: [String]
    /// Anything task-specific worth knowing (build log excerpt, page URL).
    public var notes: [String: String]

    public init(
        goal: String,
        currentState: String,
        attempts: [AttemptSummary] = [],
        availableActions: [AvailableAction] = [],
        errors: [String] = [],
        recentEvents: [String] = [],
        notes: [String: String] = [:]
    ) {
        self.goal = goal
        self.currentState = currentState
        self.attempts = attempts
        self.availableActions = availableActions
        self.errors = errors
        self.recentEvents = recentEvents
        self.notes = notes
    }

    /// Written out because synthesized decoding ignores initializer defaults, and this type is
    /// filled in from a *model's* JSON. A response carrying only `analysis` and `nextActions` is
    /// a perfectly good response, and rejecting it for want of `confidence` would turn a working
    /// answer into a parse failure.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            goal: try container.decode(String.self, forKey: .goal),
            currentState: try container.decode(String.self, forKey: .currentState, default: ""),
            attempts: try container.decode([AttemptSummary].self, forKey: .attempts, default: []),
            availableActions: try container.decode([AvailableAction].self, forKey: .availableActions, default: []),
            errors: try container.decode([String].self, forKey: .errors, default: []),
            recentEvents: try container.decode([String].self, forKey: .recentEvents, default: []),
            notes: try container.decode([String: String].self, forKey: .notes, default: [:])
        )
    }

    public struct AttemptSummary: Sendable, Codable, Hashable {
        public var intent: String
        public var succeeded: Bool
        public var method: String?
        public var error: String?

        public init(intent: String, succeeded: Bool, method: String? = nil, error: String? = nil) {
            self.intent = intent
            self.succeeded = succeeded
            self.method = method
            self.error = error
        }

        public init(_ result: ActionResult) {
            self.intent = result.intentDescription
            self.succeeded = result.success
            self.method = result.executionMethod?.describedText
            self.error = result.error?.description
        }
    }

    /// One action the model is permitted to recommend.
    public struct AvailableAction: Sendable, Codable, Hashable {
        public var name: String
        public var description: String
        public var parameters: [String]

        public init(name: String, description: String, parameters: [String] = []) {
            self.name = name
            self.description = description
            self.parameters = parameters
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                name: try container.decode(String.self, forKey: .name),
                description: try container.decode(String.self, forKey: .description, default: ""),
                parameters: try container.decode([String].self, forKey: .parameters, default: [])
            )
        }
    }
}

/// An action the model proposes, in the constrained vocabulary it was given.
///
/// Deliberately a flat bag of strings rather than a `RobotIntent`. An external model's output is
/// untrusted input: it is parsed and validated into an intent by `ReasoningGateway`, and
/// anything that does not survive that translation is discarded. Letting a provider construct a
/// `RobotIntent` directly would be handing it the keys.
public struct ProposedAction: Sendable, Codable, Hashable {
    public var intent: String
    public var target: String?
    public var text: String?
    public var path: String?
    public var application: String?
    public var url: String?
    public var command: String?
    public var reason: String?

    public init(
        intent: String,
        target: String? = nil,
        text: String? = nil,
        path: String? = nil,
        application: String? = nil,
        url: String? = nil,
        command: String? = nil,
        reason: String? = nil
    ) {
        self.intent = intent
        self.target = target
        self.text = text
        self.path = path
        self.application = application
        self.url = url
        self.command = command
        self.reason = reason
    }
}

public struct ReasoningResponse: Sendable, Codable {
    public var analysis: String
    public var recommendedGoal: String?
    public var nextActions: [ProposedAction]
    public var confidence: Double
    /// Set when the model believes the goal cannot be achieved and says why. Treated as a stop
    /// signal rather than as a failure to parse.
    public var blocked: String?
    /// Which provider and model answered, for the log.
    public var providerDescription: String

    public init(
        analysis: String,
        recommendedGoal: String? = nil,
        nextActions: [ProposedAction] = [],
        confidence: Double = 0,
        blocked: String? = nil,
        providerDescription: String = ""
    ) {
        self.analysis = analysis
        self.recommendedGoal = recommendedGoal
        self.nextActions = nextActions
        self.confidence = min(1, max(0, confidence))
        self.blocked = blocked
        self.providerDescription = providerDescription
    }

    /// The most important lenient decoder in the system.
    ///
    /// This is a *model's* output. It will omit fields, and the right response to a model that
    /// returned `{"analysis":"…","nextActions":[…]}` is to use it, not to report a parse error
    /// and escalate again. Everything the robot actually acts on — the proposed intents — is
    /// still validated against live state and policy afterwards; leniency here buys nothing
    /// dangerous.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            analysis: try container.decode(String.self, forKey: .analysis, default: ""),
            recommendedGoal: try container.decodeIfPresent(String.self, forKey: .recommendedGoal),
            nextActions: try container.decode([ProposedAction].self, forKey: .nextActions, default: []),
            confidence: try container.decode(Double.self, forKey: .confidence, default: 0),
            blocked: try container.decodeIfPresent(String.self, forKey: .blocked),
            providerDescription: try container.decode(String.self, forKey: .providerDescription, default: "")
        )
    }
}

/// The robot's only interface to external reasoning.
///
/// One method, provider-agnostic types, and it lives in the core module while every
/// implementation lives elsewhere. That arrangement is what the spec's "the robot core must not
/// depend on any provider" means in practice — and because module dependencies are declared in
/// `Package.swift`, it is enforced by the build rather than by discipline.
public protocol ReasoningProvider: Sendable {
    var identifier: String { get }
    var modelDescription: String { get }

    func isAvailable() async -> Bool
    func reason(about context: ReasoningContext) async throws -> ReasoningResponse
}

/// The provider used when none is configured.
///
/// Refuses rather than pretending. A local-first robot has to work with no external model at
/// all, and the honest failure — "there is no reasoning provider" — is what tells the caller
/// that the local path ran out of ideas.
public struct UnavailableReasoningProvider: ReasoningProvider {
    public let identifier = "none"
    public let modelDescription = "no external reasoning provider configured"

    public init() {}

    public func isAvailable() async -> Bool { false }

    public func reason(about context: ReasoningContext) async throws -> ReasoningResponse {
        throw RobotError.reasoningUnavailable(
            "No reasoning provider is configured. The robot handles known tasks locally; "
                + "set one up to let it ask for help with unfamiliar situations."
        )
    }
}
