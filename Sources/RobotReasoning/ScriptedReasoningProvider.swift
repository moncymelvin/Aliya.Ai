import Foundation
import RobotKit

/// A reasoning provider that answers from a file instead of from a model.
///
/// Two reasons this exists, and neither is "to fake a demo".
///
/// The first is that the escalation path has to be testable. It is the most consequential path in
/// the system — an external service proposes actions that this machine then performs — and a test
/// of it that requires a live API key, a network and a non-deterministic model is a test that
/// will be run once and then skipped. With a scripted provider, every step *after* the model is
/// exercised for real: validation against live state, the risk ceiling, approval, the safety
/// floor, execution, and verification. Only the sentence generation is canned.
///
/// The second is the architectural claim the whole design rests on: the external model is
/// replaceable. A provider is 60 lines and one protocol; here is one that is not a model at all.
///
/// It is not a secret test hook. The daemon logs its use at notice level and `daemon.info`
/// reports the provider as `scripted`, so no client can mistake a scripted answer for a model's.
/// Nothing it proposes is trusted any more than a model's proposal: the same validation stands
/// between it and the machine.
public struct ScriptedReasoningProvider: ReasoningProvider {

    public let identifier = "scripted"
    public let modelDescription: String

    /// One canned answer per consultation, in order.
    private let responses: [ReasoningResponse]
    /// What to say once the script runs out. Blocked, rather than looping: a script that repeated
    /// its last answer forever would make a stuck robot look like a busy one.
    private let exhausted: ReasoningResponse
    private let cursor: Cursor

    private final class Cursor: @unchecked Sendable {
        private let lock = NSLock()
        private var index = 0
        func next() -> Int {
            lock.lock(); defer { lock.unlock() }
            defer { index += 1 }
            return index
        }
        var consulted: Int {
            lock.lock(); defer { lock.unlock() }
            return index
        }
    }

    public init(responses: [ReasoningResponse], describedAs description: String = "scripted") {
        self.responses = responses
        self.modelDescription = description
        self.exhausted = ReasoningResponse(
            analysis: "the script has no further answers",
            blocked: "the scripted provider ran out of responses",
            providerDescription: description
        )
        self.cursor = Cursor()
    }

    /// Read a script from JSON: `{"responses": [ … ]}`, or a bare array of responses.
    ///
    /// Each response is decoded by `ReasoningResponse`'s own lenient decoder — the same one that
    /// reads a real model's output — so a script cannot express anything a model could not.
    public init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url)
        let responses: [ReasoningResponse]
        if let wrapper = try? JSONDecoder().decode(Script.self, from: data) {
            responses = wrapper.responses
        } else {
            responses = try JSONDecoder().decode([ReasoningResponse].self, from: data)
        }
        self.init(
            responses: responses,
            describedAs: "scripted from \((url.lastPathComponent as NSString).lastPathComponent)"
        )
    }

    private struct Script: Codable {
        var responses: [ReasoningResponse]
    }

    /// How many times it has been consulted. The one thing a test wants to assert that a real
    /// provider cannot tell it.
    public var consultationCount: Int { cursor.consulted }

    public func isAvailable() async -> Bool { !responses.isEmpty }

    public func reason(about context: ReasoningContext) async throws -> ReasoningResponse {
        let index = cursor.next()
        guard index < responses.count else { return exhausted }
        var response = responses[index]
        if response.providerDescription.isEmpty {
            response.providerDescription = "\(identifier)/\(modelDescription)"
        }
        return response
    }
}
