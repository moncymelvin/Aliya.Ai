import Foundation
import Testing
@testable import RobotIPC

@Suite("Loopback transport")
struct LoopbackTransportTests {

    @Test("A message sent by one end arrives at the other")
    func deliversInBothDirections() async throws {
        let pair = LoopbackTransportPair()

        try await pair.client.send(Data("from client".utf8))
        #expect(String(decoding: try #require(await pair.daemon.receive()), as: UTF8.self) == "from client")

        try await pair.daemon.send(Data("from daemon".utf8))
        #expect(String(decoding: try #require(await pair.client.receive()), as: UTF8.self) == "from daemon")
    }

    @Test("Messages keep their order")
    func preservesOrder() async throws {
        let pair = LoopbackTransportPair()
        for index in 0..<10 {
            try await pair.client.send(Data("\(index)".utf8))
        }
        for index in 0..<10 {
            let received = try #require(await pair.daemon.receive())
            #expect(String(decoding: received, as: UTF8.self) == "\(index)")
        }
    }

    @Test("A reader waiting before the write still receives it")
    func receiveBeforeSendStillDelivers() async throws {
        // A test that awaits a response before the peer sends it must not depend on scheduling
        // order, or it becomes the kind of test that fails once a week on CI.
        let pair = LoopbackTransportPair()
        async let received = pair.daemon.receive()
        try await Task.sleep(for: .milliseconds(10))
        try await pair.client.send(Data("late".utf8))
        let delivered = try #require(try await received)
        #expect(String(decoding: delivered, as: UTF8.self) == "late")
    }

    @Test("Closing one end ends the peer's stream")
    func closePropagates() async throws {
        let pair = LoopbackTransportPair()
        await pair.client.close()
        #expect(try await pair.daemon.receive() == nil)
    }

    @Test("A read already waiting when the peer closes resolves instead of hanging")
    func pendingReceiveResolvesOnClose() async throws {
        let pair = LoopbackTransportPair()
        async let pending = pair.daemon.receive()
        try await Task.sleep(for: .milliseconds(10))
        await pair.client.close()
        #expect(try await pending == nil)
    }

    @Test("Sending after close fails rather than silently vanishing")
    func sendAfterCloseThrows() async throws {
        let pair = LoopbackTransportPair()
        await pair.client.close()
        await #expect(throws: RPCTransportError.self) {
            try await pair.client.send(Data("too late".utf8))
        }
    }

    @Test("Closing twice is harmless")
    func closeIsIdempotent() async throws {
        let pair = LoopbackTransportPair()
        await pair.client.close()
        await pair.client.close()
        #expect(try await pair.client.receive() == nil)
    }

    @Test("Queued messages sent before a close are still delivered")
    func bufferedMessagesSurviveClose() async throws {
        let pair = LoopbackTransportPair()
        try await pair.client.send(Data("first".utf8))
        try await pair.client.send(Data("second".utf8))
        await pair.client.close()

        #expect(String(decoding: try #require(await pair.daemon.receive()), as: UTF8.self) == "first")
        #expect(String(decoding: try #require(await pair.daemon.receive()), as: UTF8.self) == "second")
        #expect(try await pair.daemon.receive() == nil)
    }

    @Test("Envelopes travel end to end and classify on arrival")
    func envelopesTravelEndToEnd() async throws {
        let pair = LoopbackTransportPair()

        let request = try RPCEnvelope.request(
            id: .string("c1"), method: .taskStart, params: TaskStartParams(goal: "run the tests")
        )
        try await pair.client.send(request)

        let received = try #require(await pair.daemon.receiveEnvelope())
        let message = try MessageValidator.classify(received)
        try MessageValidator.validate(message, receivedBy: .daemon, handshakeCompleted: true)
        #expect(message.method == .taskStart)
        #expect(try message.params?.decoded(as: TaskStartParams.self).goal == "run the tests")

        try await pair.daemon.send(RPCEnvelope.response(id: .string("c1"), result: try JSONValue(encoding: TaskStartResult(taskID: "t1"))))
        let response = try #require(await pair.client.receiveEnvelope())
        #expect(try MessageValidator.classify(response).id == .string("c1"))
    }

    @Test("A full handshake and approval round trip works with no socket")
    func handshakeAndApprovalRoundTrip() async throws {
        // The whole point of the loopback: the protocol's behaviour is a property of the
        // protocol, and proving it should not need a daemon, a socket or a TCC grant.
        let pair = LoopbackTransportPair()

        try await pair.client.send(try RPCEnvelope.request(
            id: .number(1), method: .daemonHello,
            params: HelloParams(client: "gui", clientVersion: "0.2.0", capabilities: [.approval, .events])
        ))
        let hello = try #require(await pair.daemon.receiveEnvelope())
        let helloParams = try #require(hello.params).decoded(as: HelloParams.self)
        #expect(helloParams.capabilities.contains(.approval))

        try await pair.daemon.send(try RPCEnvelope.response(
            id: .number(1),
            result: HelloResult(daemonVersion: "0.2.0", sessionID: "s1", accessProfile: "guarded")
        ))
        _ = try #require(await pair.client.receiveEnvelope())

        // Daemon asks the client to approve; the client answers. This is the direction a
        // request/response-only protocol could not express.
        try await pair.daemon.send(try RPCEnvelope.request(
            id: .string("s7"), method: .approvalRequest,
            params: ApprovalRequestPayload(
                requestID: "a1", intentDescription: "press \"Delete\"",
                intent: .press(ElementQueryFixture.continueButton), risk: .high,
                resolvedTarget: "button \"Delete\" in window \"Settings\""
            )
        ))
        let ask = try #require(await pair.client.receiveEnvelope())
        let askMessage = try MessageValidator.classify(ask)
        try MessageValidator.validate(askMessage, receivedBy: .client, handshakeCompleted: true)
        #expect(askMessage.method == .approvalRequest)

        try await pair.client.send(try RPCEnvelope.response(
            id: .string("s7"),
            result: ApprovalResponsePayload(requestID: "a1", decision: .denied(reason: "not now"))
        ))
        let answer = try #require(await pair.daemon.receiveEnvelope())
        let decision = try #require(answer.result).decoded(as: ApprovalResponsePayload.self)
        #expect(decision.decision == .denied(reason: "not now"))
        #expect(!decision.decision.isApproval)
    }
}
