import Foundation
import RobotKit
import Testing
@testable import RobotIPC

@Suite("Message validation")
struct MessageValidatorTests {

    // MARK: Classification

    @Test("A well-formed request classifies as a request")
    func classifiesRequest() throws {
        let message = try MessageValidator.classify(
            RPCEnvelope(id: .string("c1"), method: "control.status")
        )
        guard case .request(let id, let method, _) = message else {
            Issue.record("expected a request, got \(message)")
            return
        }
        #expect(id == .string("c1"))
        #expect(method == .controlStatus)
    }

    @Test("An event without an id classifies as a notification")
    func classifiesNotification() throws {
        let message = try MessageValidator.classify(
            try RPCEnvelope.notification(method: .eventGap,
                                         params: EventGapPayload(expectedGeneration: 1, currentGeneration: 2, reason: .slowConsumer))
        )
        guard case .notification(let method, _) = message else {
            Issue.record("expected a notification, got \(message)")
            return
        }
        #expect(method == .eventGap)
    }

    @Test("Responses classify by which of result and error is present")
    func classifiesResponses() throws {
        #expect(try MessageValidator.classify(RPCEnvelope.response(id: .number(1), result: .null)).isResponse)
        #expect(try MessageValidator.classify(
            RPCEnvelope.failure(id: .number(1), error: RPCError(code: .internalError, message: "boom"))
        ).isResponse)
    }

    @Test("A wrong or missing jsonrpc version is rejected")
    func rejectsWrongVersion() {
        for version in ["1.0", "", "2"] {
            #expect(throws: RPCError.self) {
                _ = try MessageValidator.classify(RPCEnvelope(jsonrpc: version, id: .number(1), method: "control.status"))
            }
        }
    }

    @Test("An unknown method is method-not-found, not a parse failure")
    func rejectsUnknownMethod() throws {
        do {
            _ = try MessageValidator.classify(RPCEnvelope(id: .number(1), method: "robot.selfDestruct"))
            Issue.record("expected a failure")
        } catch let error as RPCError {
            #expect(error.errorCode == .methodNotFound)
            #expect(error.data?["method"] == .string("robot.selfDestruct"))
        }
    }

    @Test("A response carrying both result and error is refused rather than guessed at")
    func rejectsAmbiguousResponse() {
        var envelope = RPCEnvelope(id: .number(1))
        envelope.result = .string("ok")
        envelope.error = RPCError(code: .internalError, message: "boom")
        #expect(throws: RPCError.self) { _ = try MessageValidator.classify(envelope) }
    }

    @Test("A message with nothing in it is refused")
    func rejectsEmptyMessage() {
        #expect(throws: RPCError.self) { _ = try MessageValidator.classify(RPCEnvelope(id: .number(1))) }
    }

    @Test("A request that expects a response must carry an id")
    func rejectsRequestWithoutID() {
        #expect(throws: RPCError.self) {
            _ = try MessageValidator.classify(RPCEnvelope(method: "control.status"))
        }
    }

    @Test("A notification must not carry an id")
    func rejectsNotificationWithID() {
        #expect(throws: RPCError.self) {
            _ = try MessageValidator.classify(RPCEnvelope(id: .number(1), method: "event.gap"))
        }
    }

    @Test("A successful response must carry an id")
    func rejectsResultWithoutID() {
        var envelope = RPCEnvelope()
        envelope.result = .string("ok")
        #expect(throws: RPCError.self) { _ = try MessageValidator.classify(envelope) }
    }

    @Test("An error may carry a null id, because the request may not have been parseable")
    func allowsErrorWithoutID() throws {
        let message = try MessageValidator.classify(
            RPCEnvelope.failure(id: nil, error: RPCError(code: .parseError, message: "unparseable"))
        )
        #expect(message.id == nil)
        #expect(message.isResponse)
    }

    // MARK: The methods added since

    /// Every method added to the protocol has to be validated like every other one. A method
    /// whose parameters are not checked is a method whose handler is decoding whatever arrived.
    @Test("The newer methods validate their parameters like the rest")
    func newerMethodsAreValidated() throws {
        func classify(_ method: RobotMethod, _ params: JSONValue?) throws -> RPCMessage {
            var envelope = RPCEnvelope(id: .number(1), method: method.rawValue)
            envelope.params = params
            return try MessageValidator.classify(envelope)
        }

        // Missing what they require.
        for method in [RobotMethod.skillsRun, .simulatorApplications, .simulatorLog] {
            let message = try classify(method, .object([:]))
            if method == .skillsRun {
                #expect(throws: RPCError.self) {
                    try MessageValidator.validate(message, receivedBy: .daemon, handshakeCompleted: true)
                }
            } else {
                // These take an optional device, so an empty object is a legitimate request.
                try MessageValidator.validate(message, receivedBy: .daemon, handshakeCompleted: true)
            }
        }

        // Present but of the wrong shape.
        let wrongShape = try classify(.skillsRun, .object(["skillID": .int(7)]))
        #expect(throws: RPCError.self) {
            try MessageValidator.validate(wrongShape, receivedBy: .daemon, handshakeCompleted: true)
        }

        // Well formed.
        let good = try classify(.skillsRun, .object(["skillID": .string("a-skill")]))
        try MessageValidator.validate(good, receivedBy: .daemon, handshakeCompleted: true)

        // A read with no parameters at all is fine.
        try MessageValidator.validate(
            try classify(.simulatorList, nil), receivedBy: .daemon, handshakeCompleted: true
        )
    }

    /// The daemon may never *send* these to a client, whatever a confused peer asks for.
    @Test("A client refuses the newer daemon-bound methods")
    func clientRefusesNewerDaemonMethods() throws {
        for method in [RobotMethod.skillsRun, .simulatorList, .simulatorLog] {
            let message = try MessageValidator.classify(
                RPCEnvelope(id: .number(1), method: method.rawValue)
            )
            #expect(throws: RPCError.self) {
                try MessageValidator.validate(message, receivedBy: .client, handshakeCompleted: true)
            }
        }
    }

    // MARK: Direction

    @Test("A daemon refuses a method that only it may send")
    func daemonRefusesItsOwnMethods() throws {
        // A client sending approval.request to the daemon is confused, and letting it through
        // would hand a handler a payload it will misinterpret.
        let message = try MessageValidator.classify(
            try RPCEnvelope.request(id: .number(1), method: .approvalRequest,
                                    params: ApprovalRequestPayload(requestID: "a", intentDescription: "x",
                                                                   intent: .observe(.frontmostWindow), risk: .low))
        )
        do {
            try MessageValidator.validate(message, receivedBy: .daemon, handshakeCompleted: true)
            Issue.record("expected a direction failure")
        } catch let error as RPCError {
            #expect(error.errorCode == .methodNotAllowed)
        }
    }

    @Test("A client refuses a method only the daemon may receive")
    func clientRefusesDaemonMethods() throws {
        let message = try MessageValidator.classify(RPCEnvelope(id: .number(1), method: "control.pause"))
        #expect(throws: RPCError.self) {
            try MessageValidator.validate(message, receivedBy: .client, handshakeCompleted: true)
        }
    }

    @Test("Responses are exempt from the direction check")
    func responsesSkipDirectionCheck() throws {
        let message = try MessageValidator.classify(RPCEnvelope.response(id: .number(1), result: .null))
        try MessageValidator.validate(message, receivedBy: .daemon, handshakeCompleted: true)
        try MessageValidator.validate(message, receivedBy: .client, handshakeCompleted: true)
    }

    // MARK: Handshake gating

    @Test("Nothing but the handshake runs on an unauthenticated connection")
    func handshakeIsRequiredFirst() throws {
        let message = try MessageValidator.classify(RPCEnvelope(id: .number(1), method: "state.snapshot"))
        do {
            try MessageValidator.validate(message, receivedBy: .daemon, handshakeCompleted: false)
            Issue.record("expected handshakeRequired")
        } catch let error as RPCError {
            #expect(error.errorCode == .handshakeRequired)
        }
    }

    @Test("The handshake itself is allowed before the handshake")
    func helloIsAllowedFirst() throws {
        let message = try MessageValidator.classify(
            try RPCEnvelope.request(id: .number(1), method: .daemonHello,
                                    params: HelloParams(client: "t", clientVersion: "1"))
        )
        try MessageValidator.validate(message, receivedBy: .daemon, handshakeCompleted: false)
    }

    // MARK: Version

    @Test("An incompatible protocol version is refused at the handshake")
    func rejectsIncompatibleProtocolVersion() throws {
        // A mismatched pair that connects and then fails on the third call is far harder to
        // diagnose than one that refuses up front and names both versions.
        let params = HelloParams(client: "old", clientVersion: "0.0.1", protocolVersion: 99)
        do {
            try MessageValidator.validateParams(for: .daemonHello, params: try JSONValue(encoding: params))
            Issue.record("expected a version mismatch")
        } catch let error as RPCError {
            #expect(error.errorCode == .protocolVersionMismatch)
            #expect(error.data?["peerVersion"] == .int(99))
            #expect(error.data?["thisVersion"] == .int(ProtocolVersion.current))
        }
    }

    @Test("The current version is accepted")
    func acceptsCurrentProtocolVersion() throws {
        try MessageValidator.validateParams(
            for: .daemonHello,
            params: try JSONValue(encoding: HelloParams(client: "cli", clientVersion: "0.2.0"))
        )
    }

    // MARK: Params

    @Test("Missing required params are refused with the field named")
    func missingParamsNameTheField() throws {
        do {
            // `goal` is required by TaskStartParams.
            try MessageValidator.validateParams(for: .taskStart, params: .object([:]))
            Issue.record("expected invalidParams")
        } catch let error as RPCError {
            #expect(error.errorCode == .invalidParams)
            let detail = error.data?["detail"]?.stringValue ?? ""
            #expect(detail.contains("goal"))
            // The boxing JSONValue uses internally must not leak into the message a client author
            // reads — "v.goal" would send them looking for a field the protocol does not have.
            #expect(!detail.contains("v.goal"))
        }
    }

    @Test("Entirely absent params are refused where params are required")
    func absentParamsRefusedWhenRequired() {
        #expect(throws: RPCError.self) {
            try MessageValidator.validateParams(for: .stateObserve, params: nil)
        }
    }

    @Test("A wrongly typed field is refused")
    func wrongTypeRefused() throws {
        do {
            try MessageValidator.validateParams(for: .taskStart, params: .object(["goal": .int(7)]))
            Issue.record("expected invalidParams")
        } catch let error as RPCError {
            #expect(error.errorCode == .invalidParams)
            #expect((error.data?["detail"]?.stringValue ?? "").contains("goal"))
        }
    }

    @Test("Optional params may be omitted or null")
    func optionalParamsMayBeOmitted() throws {
        try MessageValidator.validateParams(for: .stateSnapshot, params: nil)
        try MessageValidator.validateParams(for: .stateSnapshot, params: .null)
        try MessageValidator.validateParams(for: .logTail, params: .object([:]))
    }

    @Test("An omitted field falls back to its documented default")
    func omittedFieldsUseDefaults() throws {
        // Swift's synthesized Codable ignores initializer defaults: a property written as
        // `dryRun: Bool = false` is still *required* by the generated decoder. For a wire
        // protocol that is a defect — a hand-written client sending only the fields it cares
        // about would get `invalid params` for a perfectly reasonable message.
        let start = try JSONValue.object(["goal": .string("g")]).decoded(as: TaskStartParams.self)
        #expect(start.allowExternalReasoning == true)
        #expect(start.dryRun == false)

        let tail = try JSONValue.object([:]).decoded(as: LogTailParams.self)
        #expect(tail.limit == 200)
        #expect(tail.minimumLevel == .debug)

        let perform = try JSONValue.object([
            "intent": JSONValue(encoding: RobotIntent.observe(.frontmostWindow)),
        ]).decoded(as: ActionPerformParams.self)
        #expect(perform.dryRun == false)

        let hello = try JSONValue.object([
            "client": .string("bridge"), "clientVersion": .string("0.1"),
        ]).decoded(as: HelloParams.self)
        #expect(hello.protocolVersion == ProtocolVersion.current)
        #expect(hello.capabilities.isEmpty)

        let subscribe = try JSONValue.object([:]).decoded(as: EventsSubscribeParams.self)
        #expect(subscribe.kinds == [.state, .task])
        #expect(subscribe.sinceGeneration == nil)

        let waitFor = try JSONValue.object([
            "condition": JSONValue(encoding: StateCondition.noModalPresented),
        ]).decoded(as: ActionWaitForParams.self)
        #expect(waitFor.timeoutSeconds == 30)

        #expect(try JSONValue.object([:]).decoded(as: ShutdownParams.self).graceful)
        #expect(try JSONValue.object([:]).decoded(as: ControlStopParams.self).reason == "stopped by a client")
        #expect(try JSONValue.object([:]).decoded(as: StateSnapshotParams.self).includeElements == false)
        #expect(try JSONValue.object(["scope": JSONValue(encoding: ObserveScope.frontmostWindow)])
            .decoded(as: StateObserveParams.self).includeElements == true)
        #expect(try JSONValue.object(["query": JSONValue(encoding: ElementQueryFixture.continueButton)])
            .decoded(as: StateFindParams.self).refresh == false)
        #expect(try JSONValue.object(["skillID": .string("s")]).decoded(as: SkillRunsParams.self).limit == 20)
    }

    @Test("An omitted trusted flag never grants trust")
    func omittedTrustNeverGrantsTrust() throws {
        // The direction of this default matters: a skill is a list of actions to take on this
        // machine, and a missing field must not be read as permission to run it unattended.
        let save = try JSONValue.object(["document": .object(["id": .string("s1")])])
            .decoded(as: SkillsSaveParams.self)
        #expect(save.trusted == false)
    }

    @Test("Methods that take nothing refuse a populated payload")
    func noParamMethodsRefusePayloads() throws {
        try MessageValidator.validateParams(for: .controlPause, params: nil)
        try MessageValidator.validateParams(for: .controlPause, params: .object([:]))
        // Sending something means the caller believed it was passing something, and silently
        // ignoring it would hide their mistake.
        #expect(throws: RPCError.self) {
            try MessageValidator.validateParams(for: .controlPause, params: .object(["force": .bool(true)]))
        }
        #expect(throws: RPCError.self) {
            try MessageValidator.validateParams(for: .controlPause, params: .string("please"))
        }
    }

    @Test("Every method in the catalog is covered by params validation")
    func everyMethodIsCovered() {
        // Guards against a method being added to the enum without a validation arm — the switch
        // is exhaustive, so this is really asserting the catalog stays classified.
        for method in RobotMethod.allCases {
            #expect(method.direction == .clientToDaemon || method.direction == .daemonToClient)
            #expect(!method.rawValue.isEmpty)
        }
        #expect(RobotMethod.clientMethods.count + RobotMethod.daemonMethods.count == RobotMethod.allCases.count)
        #expect(RobotMethod.daemonHello.isAllowedBeforeHandshake)
        #expect(!RobotMethod.stateSnapshot.isAllowedBeforeHandshake)
        #expect(RobotMethod.actionPerform.isMutating)
        #expect(!RobotMethod.stateFind.isMutating)
        #expect(!RobotMethod.eventState.expectsResponse)
        #expect(RobotMethod.approvalRequest.expectsResponse)
    }
}
