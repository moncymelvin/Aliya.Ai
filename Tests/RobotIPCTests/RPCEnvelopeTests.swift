import Foundation
import Testing
@testable import RobotIPC

@Suite("RPC envelope")
struct RPCEnvelopeTests {

    private func roundTrip(_ envelope: RPCEnvelope) throws -> RPCEnvelope {
        try RPCCodec.decode(RPCCodec.encode(envelope))
    }

    @Test("A request round trips")
    func requestRoundTrip() throws {
        let envelope = try RPCEnvelope.request(
            id: .string("c1"),
            method: .taskStart,
            params: TaskStartParams(goal: "run the tests")
        )
        let decoded = try roundTrip(envelope)
        #expect(decoded == envelope)
        #expect(decoded.method == "task.start")
        #expect(decoded.id == .string("c1"))
    }

    @Test("A notification round trips and carries no id")
    func notificationRoundTrip() throws {
        let envelope = try RPCEnvelope.notification(
            method: .eventGap,
            params: EventGapPayload(expectedGeneration: 10, currentGeneration: 900, reason: .historyEvicted)
        )
        let decoded = try roundTrip(envelope)
        #expect(decoded == envelope)
        #expect(decoded.id == nil)
    }

    @Test("A successful response round trips")
    func successResponseRoundTrip() throws {
        let envelope = try RPCEnvelope.response(
            id: .number(7),
            result: ControlStatusResult(mode: .paused, reason: "user pressed pause")
        )
        let decoded = try roundTrip(envelope)
        #expect(decoded == envelope)
        #expect(decoded.id == .number(7))
        #expect(decoded.error == nil)
    }

    @Test("An error response round trips with its structured data")
    func errorResponseRoundTrip() throws {
        let envelope = RPCEnvelope.failure(
            id: .string("c9"),
            error: RPCError(code: .invalidParams, message: "invalid params", data: ["method": .string("task.start")])
        )
        let decoded = try roundTrip(envelope)
        #expect(decoded == envelope)
        #expect(decoded.error?.errorCode == .invalidParams)
        #expect(decoded.error?.data?["method"] == .string("task.start"))
    }

    @Test("A result of JSON null is distinguishable from an absent result")
    func nullResultIsNotAnAbsentResult() throws {
        // `decodeIfPresent` cannot tell these apart, and the difference decides whether the
        // message is a successful response at all.
        let withNull = try roundTrip(RPCEnvelope.response(id: .number(1), result: .null))
        #expect(withNull.result == .some(.null))
        #expect(try MessageValidator.classify(withNull).isResponse)

        let neither = try roundTrip(RPCEnvelope(id: .number(1), method: "control.status"))
        #expect(neither.result == nil)
    }

    @Test("Both id forms are accepted")
    func idAcceptsStringsAndNumbers() throws {
        #expect(try roundTrip(RPCEnvelope.response(id: .string("abc"), result: .null)).id == .string("abc"))
        #expect(try roundTrip(RPCEnvelope.response(id: .number(-3), result: .null)).id == .number(-3))
    }

    @Test("Malformed JSON is reported as a parse failure, not a crash")
    func malformedJSONIsAParseError() {
        for broken in [#"{"jsonrpc":"#, "not json at all", "", "[1,2,3", #"{"a":}"#] {
            #expect(throws: RPCTransportError.self) {
                _ = try RPCCodec.decode(Data(broken.utf8))
            }
        }
    }

    @Test("Timestamps keep millisecond precision")
    func timestampsKeepMilliseconds() throws {
        // Foundation's built-in .iso8601 truncates to whole seconds, which would make two events
        // in the same second indistinguishable in a client's feed.
        let moment = Date(timeIntervalSince1970: 1_700_000_000.123)
        let envelope = try RPCEnvelope.response(id: .number(1), result: TaskStartResult(taskID: "t", acceptedAt: moment))
        let decoded = try roundTrip(envelope).result?.decoded(as: TaskStartResult.self)
        let delta = abs((decoded?.acceptedAt.timeIntervalSince1970 ?? 0) - moment.timeIntervalSince1970)
        #expect(delta < 0.002)
    }

    @Test("A timestamp without a fractional part still decodes")
    func acceptsWholeSecondTimestamps() throws {
        // A hand-written client using a plain ISO-8601 formatter must still interoperate.
        let json = Data(#"{"jsonrpc":"2.0","id":1,"result":{"taskID":"t","acceptedAt":"2026-08-28T10:00:00Z"}}"#.utf8)
        let decoded = try RPCCodec.decode(json).result?.decoded(as: TaskStartResult.self)
        #expect(decoded?.taskID == "t")
    }
}
