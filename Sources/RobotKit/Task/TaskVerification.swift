import Foundation

/// What a step is supposed to have achieved, and how long the machine may take to show it.
///
/// Expectations are `StateCondition`s — the same closed, inspectable vocabulary skills and the
/// reasoning gateway already use — so a step's success criterion can be persisted, sent over the
/// wire, and read by a person before it runs. Nothing here can execute code.
public struct StepExpectation: Sendable, Hashable, Codable {
    public var condition: StateCondition
    /// How long the world may take to catch up. A press is instant; a launch is not.
    public var timeoutSeconds: Double
    /// How to say the expectation in words, for the trace and the audit log.
    public var describedText: String

    public init(condition: StateCondition, timeoutSeconds: Double = 3, describedText: String? = nil) {
        self.condition = condition
        self.timeoutSeconds = max(0, timeoutSeconds)
        self.describedText = describedText ?? condition.describedText
    }

    /// Nothing to check.
    ///
    /// Used deliberately and often: for most intents there is no sound expectation to derive, and
    /// inventing one would produce confident verification of something that was never verified.
    public static let none = StepExpectation(
        condition: .always, timeoutSeconds: 0, describedText: "nothing specific"
    )

    public var checksAnything: Bool {
        if case .always = condition { return false }
        return true
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let condition = try container.decode(StateCondition.self, forKey: .condition)
        self.init(
            condition: condition,
            timeoutSeconds: try container.decode(Double.self, forKey: .timeoutSeconds, default: 3),
            describedText: try container.decodeIfPresent(String.self, forKey: .describedText)
        )
    }
}

/// Whether the expectation held.
///
/// `notChecked` and `verified` are kept apart on purpose. A step that had nothing to check is not
/// a verified step, and a report that conflated the two would claim evidence it does not have.
public enum VerificationOutcome: String, Sendable, Hashable, Codable {
    case verified
    case failed
    case notChecked
    /// The state could not be read at all — a permissions failure, a screen that would not
    /// observe. Not the same as "the expectation did not hold".
    case unverifiable

    public var isFailure: Bool { self == .failed }
}

/// Why a step failed, in the terms recovery cares about.
///
/// The classification exists so that recovery is a decision about a *category* rather than a
/// growing list of special cases against error text. Two properties do all the work: whether
/// trying the same thing again could plausibly succeed, and whether a different executor could.
public enum FailureKind: String, Sendable, Hashable, Codable {
    /// The thing to act on was not on screen. Re-observing may find it; it may also be arriving.
    case targetNotFound
    /// Several equally good candidates. Retrying changes nothing; it needs a better query.
    case targetAmbiguous
    /// Found, but it cannot do what was asked.
    case targetNotActionable
    /// The element or application went away between resolving and acting.
    case targetChanged
    /// The action itself failed at the executor.
    case actionFailed
    /// macOS refused: accessibility, screen recording, automation.
    case permissionDenied
    /// A person said no.
    case approvalDenied
    /// The safety floor said no, or the profile does not allow it.
    case refusedBySafety
    /// Rate limited or the breaker is open. Time alone may fix it.
    case throttled
    case timedOut
    case applicationUnavailable
    case commandFailed
    case cancelled
    case invalidRequest
    case reasoningUnavailable
    /// Nothing could bid on the intent.
    case executionUnavailable
    /// The action reported success but the expectation did not hold.
    case verificationFailed
    case internalFailure

    public init(_ error: RobotError) {
        switch error {
        case .elementNotFound, .windowNotFound: self = .targetNotFound
        case .ambiguousMatch: self = .targetAmbiguous
        case .elementNotActionable: self = .targetNotActionable
        case .targetChanged: self = .targetChanged
        case .actionFailed, .accessibilityAPIError, .menuPathNotFound: self = .actionFailed
        case .permissionDenied: self = .permissionDenied
        case .approvalDenied: self = .approvalDenied
        case .refusedBySafetyPolicy: self = .refusedBySafety
        case .rateLimited, .circuitOpen: self = .throttled
        case .timeout: self = .timedOut
        case .applicationNotFound, .applicationLaunchFailed, .adapterUnavailable:
            self = .applicationUnavailable
        case .processFailed: self = .commandFailed
        case .cancelled, .paused: self = .cancelled
        case .invalidArgument, .conditionNotMet: self = .invalidRequest
        case .reasoningUnavailable, .reasoningRejected: self = .reasoningUnavailable
        case .noExecutorAvailable: self = .executionUnavailable
        case .internalError: self = .internalFailure
        }
    }

    /// Could the identical attempt succeed a moment later?
    ///
    /// True only where the machine is plausibly still catching up — a window that has not opened
    /// yet, a rate limit that will lapse. Everything else is deterministic: retrying it is a way
    /// of failing three times instead of once.
    public var isTransient: Bool {
        switch self {
        case .targetNotFound, .targetChanged, .timedOut, .throttled, .applicationUnavailable:
            return true
        default:
            return false
        }
    }

    /// Would a different executor plausibly do better?
    ///
    /// The engine already falls through the tiers within one attempt, so this is about the
    /// narrower case where one executor accepted the work and then failed at it — a menu item
    /// pressed structurally that did not take, say, where the accessibility tier might.
    public var suggestsAnotherExecutor: Bool {
        switch self {
        case .actionFailed, .targetNotActionable, .verificationFailed: return true
        default: return false
        }
    }

    /// A refusal, not a failure. Retrying is not merely useless; it is wrong.
    ///
    /// This is the one property that must never be loosened to make a demo pass: retrying past a
    /// person's "no", a permission the user has not granted, or a safety refusal turns a control
    /// into a speed bump.
    public var isRefusal: Bool {
        switch self {
        case .approvalDenied, .refusedBySafety, .permissionDenied, .cancelled: return true
        default: return false
        }
    }

    /// Is this the kind of failure an external model could plausibly get past?
    public var warrantsEscalation: Bool {
        switch self {
        case .targetNotFound, .targetAmbiguous, .targetNotActionable, .actionFailed,
             .executionUnavailable, .verificationFailed:
            return true
        default:
            return false
        }
    }
}

/// What to do about a failed step.
public enum RecoveryAction: Sendable, Hashable, Codable {
    /// Try the same thing again, after re-reading the screen.
    case retry(afterSeconds: Double)
    /// Try again, but not with the executor that just failed.
    case retryWithoutExecutor(String, afterSeconds: Double)
    /// Local recovery is exhausted; a wider view might help.
    case escalate(reason: String)
    /// Stop. Either it is a refusal, or nothing left would change the answer.
    case giveUp(reason: String)

    public var describedText: String {
        switch self {
        case .retry(let delay): return "retry after \(String(format: "%.1f", delay))s"
        case .retryWithoutExecutor(let executor, let delay):
            return "retry without \(executor) after \(String(format: "%.1f", delay))s"
        case .escalate(let reason): return "escalate: \(reason)"
        case .giveUp(let reason): return "give up: \(reason)"
        }
    }
}

/// How many times, and in what way, a failing step is retried.
///
/// Bounded on purpose and bounded low. A robot that retries indefinitely is a robot that hammers
/// an application which has already said no, and the second identical attempt is far less likely
/// to work than the first was.
public struct RecoveryPolicy: Sendable, Hashable, Codable {
    /// Total attempts per step, including the first.
    public var maximumAttempts: Int
    /// The wait before the first retry. Doubles each time, so 0.4 → 0.8 → 1.6.
    public var initialBackoffSeconds: Double
    /// Whether exhausted local recovery may escalate to reasoning.
    public var allowsEscalation: Bool

    public init(
        maximumAttempts: Int = 3,
        initialBackoffSeconds: Double = 0.4,
        allowsEscalation: Bool = true
    ) {
        self.maximumAttempts = max(1, maximumAttempts)
        self.initialBackoffSeconds = max(0, initialBackoffSeconds)
        self.allowsEscalation = allowsEscalation
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            maximumAttempts: try container.decode(Int.self, forKey: .maximumAttempts, default: 3),
            initialBackoffSeconds: try container.decode(Double.self, forKey: .initialBackoffSeconds, default: 0.4),
            allowsEscalation: try container.decode(Bool.self, forKey: .allowsEscalation, default: true)
        )
    }

    /// The decision, from the category of failure and how many attempts have already been made.
    ///
    /// - Parameters:
    ///   - attemptsSoFar: including the one that just failed, so the first call sees 1.
    ///   - lastExecutor: the executor that failed, if one got far enough to be named.
    ///   - triedExecutors: executors already excluded, so the same one is not excluded twice.
    public func decide(
        kind: FailureKind,
        attemptsSoFar: Int,
        lastExecutor: String?,
        triedExecutors: Set<String> = []
    ) -> RecoveryAction {
        if kind.isRefusal {
            return .giveUp(reason: "\(kind.rawValue) is a refusal, not a failure")
        }
        guard attemptsSoFar < maximumAttempts else {
            return allowsEscalation && kind.warrantsEscalation
                ? .escalate(reason: "\(kind.rawValue) after \(attemptsSoFar) attempts")
                : .giveUp(reason: "\(kind.rawValue) after \(attemptsSoFar) attempts")
        }

        let delay = initialBackoffSeconds * pow(2, Double(attemptsSoFar - 1))

        if kind.suggestsAnotherExecutor, let lastExecutor, !triedExecutors.contains(lastExecutor) {
            return .retryWithoutExecutor(lastExecutor, afterSeconds: delay)
        }
        if kind.isTransient {
            return .retry(afterSeconds: delay)
        }
        return allowsEscalation && kind.warrantsEscalation
            ? .escalate(reason: "\(kind.rawValue) will not fix itself by being repeated")
            : .giveUp(reason: "\(kind.rawValue) will not fix itself by being repeated")
    }
}

/// One attempt at one step.
public struct StepAttempt: Sendable, Hashable, Codable {
    public var executorID: String?
    public var tier: ExecutionTier?
    public var succeeded: Bool
    public var failure: FailureKind?
    public var errorDescription: String?
    /// What was decided afterwards. Nil on the attempt that ended the step.
    public var recovery: RecoveryAction?
    public var durationSeconds: Double

    public init(
        executorID: String? = nil,
        tier: ExecutionTier? = nil,
        succeeded: Bool,
        failure: FailureKind? = nil,
        errorDescription: String? = nil,
        recovery: RecoveryAction? = nil,
        durationSeconds: Double = 0
    ) {
        self.executorID = executorID
        self.tier = tier
        self.succeeded = succeeded
        self.failure = failure
        self.errorDescription = errorDescription
        self.recovery = recovery
        self.durationSeconds = durationSeconds
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            executorID: try container.decodeIfPresent(String.self, forKey: .executorID),
            tier: try container.decodeIfPresent(ExecutionTier.self, forKey: .tier),
            succeeded: try container.decode(Bool.self, forKey: .succeeded, default: false),
            failure: try container.decodeIfPresent(FailureKind.self, forKey: .failure),
            errorDescription: try container.decodeIfPresent(String.self, forKey: .errorDescription),
            recovery: try container.decodeIfPresent(RecoveryAction.self, forKey: .recovery),
            durationSeconds: try container.decode(Double.self, forKey: .durationSeconds, default: 0)
        )
    }
}

/// One step of a task: what was meant to happen, what was tried, and what was observed.
///
/// This is the record the spec asks for — goal, plan, step, expected, observed, verification,
/// result — at the granularity of a single action. A task's record is a list of these.
public struct StepRecord: Sendable, Hashable, Codable {
    public var index: Int
    /// The intent, in the words the audit log uses.
    public var intent: String
    public var expected: String
    /// What the world looked like afterwards, in as much as the expectation asked about.
    public var observed: String
    public var verification: VerificationOutcome
    public var attempts: [StepAttempt]
    public var succeeded: Bool
    public var failure: FailureKind?
    public var durationSeconds: Double

    public init(
        index: Int,
        intent: String,
        expected: String = StepExpectation.none.describedText,
        observed: String = "",
        verification: VerificationOutcome = .notChecked,
        attempts: [StepAttempt] = [],
        succeeded: Bool = false,
        failure: FailureKind? = nil,
        durationSeconds: Double = 0
    ) {
        self.index = index
        self.intent = intent
        self.expected = expected
        self.observed = observed
        self.verification = verification
        self.attempts = attempts
        self.succeeded = succeeded
        self.failure = failure
        self.durationSeconds = durationSeconds
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            index: try container.decode(Int.self, forKey: .index, default: 0),
            intent: try container.decode(String.self, forKey: .intent, default: ""),
            expected: try container.decode(String.self, forKey: .expected, default: ""),
            observed: try container.decode(String.self, forKey: .observed, default: ""),
            verification: try container.decode(VerificationOutcome.self, forKey: .verification, default: .notChecked),
            attempts: try container.decode([StepAttempt].self, forKey: .attempts, default: []),
            succeeded: try container.decode(Bool.self, forKey: .succeeded, default: false),
            failure: try container.decodeIfPresent(FailureKind.self, forKey: .failure),
            durationSeconds: try container.decode(Double.self, forKey: .durationSeconds, default: 0)
        )
    }

    public var describedText: String {
        var line = "step \(index): \(intent) — \(succeeded ? "ok" : "failed")"
        if attempts.count > 1 { line += " after \(attempts.count) attempts" }
        switch verification {
        case .verified: line += "; verified \(expected)"
        case .failed: line += "; expected \(expected), observed \(observed)"
        case .unverifiable: line += "; could not verify \(expected)"
        case .notChecked: break
        }
        if let failure, !succeeded { line += " [\(failure.rawValue)]" }
        return line
    }
}
