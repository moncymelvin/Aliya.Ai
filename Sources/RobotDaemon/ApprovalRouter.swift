import Foundation
import RobotIPC
import RobotKit

/// Puts an approval decision in front of a human, through whichever connected client can reach
/// one.
///
/// This is the inversion the daemon exists to make possible. In the embedded robot the approval
/// handler is a closure the host supplies; a daemon has no host, so the question has to travel
/// out over the same socket the request came in on, as a JSON-RPC *request* from daemon to
/// client. Everything else in the protocol runs the other way.
///
/// Three rules are structural rather than conventional here:
///
///  - **No approval-capable client means denial.** Not a pause, not a queue, not an
///    auto-approval. A robot that can type into anything must refuse when nobody is watching.
///  - **Expiry is denial.** A client that takes the prompt and never answers has denied it.
///  - **The asking client is not privileged.** Approval goes to whoever is best placed to show
///    a human, which may not be the client that requested the action — that is the whole point
///    when the requester is a script.
public actor ApprovalRouter {

    /// One connected client that can show a prompt.
    struct Endpoint: Sendable {
        let sessionID: String
        let client: String
        let capabilities: Set<ClientCapability>
        let connectedAt: Date
        /// Sends the request and waits for the client's answer. Returns nil if the connection
        /// died before answering.
        let ask: @Sendable (ApprovalRequestPayload) async -> ApprovalDecisionWire?
    }

    private var endpoints: [String: Endpoint] = [:]
    private let logger: RobotLogger
    private let timeout: Duration
    /// Session grants, keyed by task then by action signature.
    ///
    /// Scoped to a task on purpose: "yes, press buttons in this dialog" is an answer about the
    /// job in hand. Letting it outlive the task would turn one impatient click into a standing
    /// permission for everything that came after.
    private var sessionGrants: [String: Set<String>] = [:]

    public init(timeout: Duration = .seconds(30), logger: RobotLogger = .disabled) {
        self.timeout = timeout
        self.logger = logger
    }

    // MARK: - Endpoint registry

    func register(_ endpoint: Endpoint) {
        endpoints[endpoint.sessionID] = endpoint
        logger.info("approval", "approval-capable client registered", [
            "session": endpoint.sessionID,
            "client": endpoint.client,
            "interactive": endpoint.capabilities.contains(.interactive) ? "true" : "false",
        ])
    }

    func unregister(sessionID: String) {
        guard endpoints.removeValue(forKey: sessionID) != nil else { return }
        logger.info("approval", "approval-capable client gone", ["session": sessionID])
    }

    public func endpointCount() -> Int { endpoints.count }

    /// Forget every grant made during a task. Called when the task ends, however it ended.
    public func endTask(_ taskID: String) {
        guard sessionGrants.removeValue(forKey: taskID) != nil else { return }
        logger.debug("approval", "cleared task session grants", ["task": taskID])
    }

    public func clearAllGrants() {
        sessionGrants.removeAll()
    }

    // MARK: - Deciding

    /// The handler the robot's approval policy calls.
    public func decide(_ request: ApprovalRequest) async -> ApprovalDecision {
        let signature = Self.signature(for: request)

        // A grant made earlier in this same task, for this same shape of action.
        if request.risk != .critical,
           let taskID = request.taskID,
           sessionGrants[taskID]?.contains(signature) == true {
            logger.debug("approval", "approved from a grant made earlier in this task", [
                "task": taskID, "signature": signature,
            ])
            return .approved
        }

        guard let endpoint = preferredEndpoint() else {
            // Deliberately not an error the caller can mistake for "allowed": the engine turns
            // this into `approvalDenied` and stops.
            logger.warning("approval", "no approval-capable client connected; denying", [
                "intent": request.intent.describedText,
                "risk": "\(request.risk)",
            ])
            return .denied(reason: "no approval-capable client is connected")
        }

        let requestID = UUID().uuidString
        let payload = ApprovalRequestPayload(
            requestID: requestID,
            intentDescription: request.intent.describedText,
            intent: request.intent,
            risk: request.risk,
            tier: request.tier,
            resolvedTarget: request.resolvedTarget,
            executorPlan: request.context,
            taskID: request.taskID,
            expiresInMilliseconds: Int(
                timeout.components.seconds * 1000 + timeout.components.attoseconds / 1_000_000_000_000_000
            )
        )

        logger.notice("approval", "asking a human", [
            "session": endpoint.sessionID,
            "client": endpoint.client,
            "intent": request.intent.describedText,
            "risk": "\(request.risk)",
            "target": request.resolvedTarget ?? "—",
        ])

        // The deadline is enforced by the connection, which is the only thing that can end the
        // wait — see `ConnectionHandler.askForApproval`. `expiresInMilliseconds` above is that
        // same deadline, told to the client so its prompt can count down honestly.
        guard let wire = await endpoint.ask(payload) else {
            logger.warning("approval", "no usable answer; denying", [
                "session": endpoint.sessionID,
                "intent": request.intent.describedText,
            ])
            return .denied(reason: "approval expired without an answer")
        }

        switch wire {
        case .approved:
            return .approved
        case .approvedForSession:
            // Without a task there is nothing to scope the grant to, so it approves once. A
            // grant that outlived every task would be indistinguishable from turning the gate off.
            guard let taskID = request.taskID else {
                logger.notice("approval", "session grant made outside a task; approving once only", [
                    "intent": request.intent.describedText,
                ])
                return .approved
            }
            sessionGrants[taskID, default: []].insert(signature)
            logger.notice("approval", "granted for the rest of the task", [
                "task": taskID, "signature": signature,
            ])
            return .approved
        case .denied(let reason):
            logger.notice("approval", "denied by the human", [
                "intent": request.intent.describedText, "reason": reason,
            ])
            return .denied(reason: reason)
        }
    }

    /// Whoever is best placed to put this in front of a person.
    ///
    /// An interactive client outranks a background one; ties go to the longest-connected, which
    /// in practice is the GUI a person left running rather than a script that just started.
    private func preferredEndpoint() -> Endpoint? {
        endpoints.values
            .sorted { left, right in
                let leftInteractive = left.capabilities.contains(.interactive)
                let rightInteractive = right.capabilities.contains(.interactive)
                if leftInteractive != rightInteractive { return leftInteractive }
                return left.connectedAt < right.connectedAt
            }
            .first
    }

    /// A stable key for "this kind of action".
    ///
    /// Mirrors `SessionApprovalPolicy.signature` deliberately: granting "you may press this
    /// button" must not silently grant "you may press buttons anywhere".
    static func signature(for request: ApprovalRequest) -> String {
        switch request.intent {
        case .press: return "press:\(request.resolvedTarget ?? "?")"
        case .setText, .typeText, .clearText: return "text-input"
        case .pressKey(let stroke): return "key:\(stroke.describedText)"
        case .runCommand(let command): return "command:\(command.executable)"
        case .quitApplication(let selector, _): return "quit:\(selector)"
        default: return "intent:\(request.intent.describedText)"
        }
    }

}
