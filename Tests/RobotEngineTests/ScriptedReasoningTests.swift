import Foundation
import Testing
@testable import RobotKit
@testable import RobotReasoning

/// The provider that answers from a file, and the gateway's treatment of what it says.
///
/// The point of these is that the escalation path is testable without a network or a credential:
/// everything after the answer — validation, the risk ceiling, the policy — is the real code.
@Suite struct ScriptedReasoningProviderTests {

    private func write(_ json: String) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("airobot-script-\(UUID().uuidString.prefix(8)).json")
        try json.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test("answers come back in the order the script gives them")
    func answersInOrder() async throws {
        let provider = ScriptedReasoningProvider(responses: [
            ReasoningResponse(analysis: "first", nextActions: [ProposedAction(intent: "press", target: "One")]),
            ReasoningResponse(analysis: "second", nextActions: [ProposedAction(intent: "press", target: "Two")]),
        ])
        let context = ReasoningContext(goal: "do it", currentState: "")

        #expect(await provider.isAvailable())
        #expect(try await provider.reason(about: context).analysis == "first")
        #expect(try await provider.reason(about: context).analysis == "second")
        #expect(provider.consultationCount == 2)
    }

    /// A script that repeated its last answer forever would make a stuck robot look busy.
    @Test("a script that runs out says so rather than looping")
    func exhaustionIsBlocked() async throws {
        let provider = ScriptedReasoningProvider(responses: [ReasoningResponse(analysis: "only one")])
        let context = ReasoningContext(goal: "do it", currentState: "")
        _ = try await provider.reason(about: context)

        let exhausted = try await provider.reason(about: context)
        #expect(exhausted.blocked != nil)
        #expect(exhausted.nextActions.isEmpty)
    }

    @Test("an empty script is not an available provider")
    func emptyScriptIsUnavailable() async {
        #expect(await ScriptedReasoningProvider(responses: []).isAvailable() == false)
    }

    @Test("a script file is read through the same lenient decoder a model's output is")
    func readsAFile() async throws {
        let url = try write("""
        {"responses": [
          {"analysis": "sparse", "nextActions": [{"intent": "press", "target": "Go"}]}
        ]}
        """)
        defer { try? FileManager.default.removeItem(at: url) }

        let provider = try ScriptedReasoningProvider(contentsOf: url)
        let response = try await provider.reason(about: ReasoningContext(goal: "g", currentState: ""))
        #expect(response.analysis == "sparse")
        #expect(response.nextActions.first?.target == "Go")
        // Fields the script omitted take their documented defaults rather than failing to parse.
        #expect(response.confidence == 0)
        #expect(response.blocked == nil)
    }

    @Test("a bare array of responses is a script too")
    func readsABareArray() async throws {
        let url = try write("""
        [{"analysis": "one"}, {"analysis": "two"}]
        """)
        defer { try? FileManager.default.removeItem(at: url) }

        let provider = try ScriptedReasoningProvider(contentsOf: url)
        #expect(try await provider.reason(about: ReasoningContext(goal: "g", currentState: "")).analysis == "one")
    }

    @Test("it never claims to be a model")
    func identifiesItself() async throws {
        let url = try write(#"{"responses": [{"analysis": "x"}]}"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let provider = try ScriptedReasoningProvider(contentsOf: url)

        #expect(provider.identifier == "scripted")
        #expect(provider.modelDescription.contains("scripted"))
        let response = try await provider.reason(about: ReasoningContext(goal: "g", currentState: ""))
        #expect(response.providerDescription.contains("scripted"))
    }
}
