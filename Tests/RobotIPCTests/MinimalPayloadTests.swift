import Foundation
import RobotKit
import Testing
@testable import RobotIPC

/// What a client in another language has to write to be understood.
///
/// Swift's synthesized `Codable` **ignores default values written in an initializer**: a
/// property declared `var limit: Int = 10` is still *required* by the generated `init(from:)`.
/// Between two Swift programs that is invisible. In a protocol implemented by hand — a browser
/// bridge, an editor extension, a Python harness — it means a message that should have been
/// accepted comes back as `invalid params`, naming a field the documentation called optional.
///
/// Each case here is the smallest JSON that ought to work. They are written as literals rather
/// than round-tripped from Swift values on purpose: a round trip encodes every field and would
/// pass whether or not the defaults are honoured.
@Suite("The smallest message a client can send")
struct MinimalPayloadTests {

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    @Test("A press needs only the text to look for")
    func minimalPress() throws {
        let params = try decode(ActionPerformParams.self, #"""
        {"intent":{"intent":"press","query":{"text":"Continue"}}}
        """#)
        guard case .press(let query) = params.intent else {
            Issue.record("expected a press, got \(params.intent)")
            return
        }
        #expect(query.text == "Continue")
        #expect(query.roleHints.isEmpty)
        #expect(query.requireEnabled)
        #expect(query.limit == 10)
        #expect(!params.dryRun)
    }

    @Test("A command needs only its executable")
    func minimalCommand() throws {
        let params = try decode(ActionPerformParams.self, #"""
        {"intent":{"intent":"runCommand","command":{"executable":"/usr/bin/true"}}}
        """#)
        guard case .runCommand(let command) = params.intent else {
            Issue.record("expected a command, got \(params.intent)")
            return
        }
        #expect(command.executable == "/usr/bin/true")
        #expect(command.arguments.isEmpty)
        #expect(!command.useShell)
    }

    @Test("A keystroke needs only its key")
    func minimalKeyStroke() throws {
        let params = try decode(ActionPerformParams.self, #"""
        {"intent":{"intent":"pressKey","key":{"key":"return"}}}
        """#)
        guard case .pressKey(let stroke) = params.intent else {
            Issue.record("expected a keystroke, got \(params.intent)")
            return
        }
        #expect(stroke.key == "return")
        #expect(stroke.modifiers.isEmpty)
    }

    @Test("A find needs only a query")
    func minimalFind() throws {
        let params = try decode(StateFindParams.self, #"{"query":{"text":"Save"}}"#)
        #expect(params.query.text == "Save")
    }

    @Test("A subscription needs nothing at all")
    func minimalSubscribe() throws {
        let params = try decode(EventsSubscribeParams.self, "{}")
        #expect(!params.kinds.isEmpty, "an empty subscription should mean the default set, not silence")
    }

    @Test("A handshake needs a name and a version")
    func minimalHello() throws {
        let hello = try decode(HelloParams.self, #"{"client":"my-bridge","clientVersion":"1.0"}"#)
        #expect(hello.protocolVersion == ProtocolVersion.current)
        #expect(hello.capabilities.isEmpty)
    }

    @Test("A handshake result from a daemon that predates a field still decodes")
    func forwardCompatibleHelloResult() throws {
        // No `requests`, no `permissions` — a daemon built before either existed.
        let result = try decode(HelloResult.self, #"""
        {"protocolVersion":1,"daemonVersion":"0.1.0","sessionID":"s1","accessProfile":"guarded",
         "methods":["daemon.hello"]}
        """#)
        #expect(result.requests.isEmpty)
        #expect(result.permissions.isEmpty)
    }

    @Test("An approval answer needs the request it answers and the decision")
    func minimalApprovalResponse() throws {
        let approved = try decode(ApprovalResponsePayload.self, #"""
        {"requestID":"r1","decision":{"decision":"approved"}}
        """#)
        #expect(approved.decision == .approved)

        let denied = try decode(ApprovalResponsePayload.self, #"""
        {"requestID":"r1","decision":{"decision":"denied"}}
        """#)
        #expect(denied.decision == .denied(reason: "denied"), "a denial without a reason is still a denial")
    }

    @Test("An approval prompt without an expiry still reads")
    func minimalApprovalRequest() throws {
        let prompt = try decode(ApprovalRequestPayload.self, #"""
        {"requestID":"r1","intentDescription":"press \"Send\"",
         "intent":{"intent":"press","query":{"text":"Send"}},"risk":"high"}
        """#)
        #expect(prompt.expiresInMilliseconds == 30_000)
        #expect(prompt.risk == .high)
    }

    @Test("A model's answer is used even when it omits half the envelope")
    func minimalReasoningResponse() throws {
        // This is a *model's* output. Rejecting a usable answer because `confidence` was missing
        // would turn a working response into a parse error and another round trip.
        let response = try decode(ReasoningResponse.self, #"""
        {"analysis":"the dialog is asking to confirm",
         "nextActions":[{"intent":"press","target":"Confirm"}]}
        """#)
        #expect(response.nextActions.count == 1)
        #expect(response.confidence == 0)
        #expect(response.providerDescription.isEmpty)
    }

    @Test("A task result from an older daemon still reads")
    func minimalTaskResult() throws {
        let payload = try decode(TaskResultPayload.self, #"""
        {"goal":"open notes","taskID":"t1","success":true,"strategy":"parsedIntent"}
        """#)
        #expect(payload.results.isEmpty)
        #expect(payload.trace.isEmpty)
        #expect(payload.durationSeconds == 0)
    }

    @Test("An action result needs only what happened")
    func minimalActionResult() throws {
        let result = try decode(ActionResult.self, #"""
        {"intentDescription":"press \"Send\"","success":true}
        """#)
        #expect(result.riskLevel == .low)
        #expect(result.attempts.isEmpty)
        #expect(result.duration == 0)
    }

    @Test("An access profile needs only a name")
    func minimalAccessProfile() throws {
        let profile = try decode(AccessProfile.self, #"{"name":"custom"}"#)
        #expect(profile.autoApproveUpTo == .low)
        #expect(profile.allowsShellCommands)
        #expect(!profile.allowsExternalReasoning)
        #expect(profile.rateLimit.riskyActionsPerMinute == 30)
    }
}
