import Foundation
import RobotIPC
import RobotKit
import Testing
@testable import RobotDaemon

/// Approval running backwards, over a real Unix socket.
///
/// Everything else in the protocol is client → daemon. Approval is the one thing the daemon asks
/// *for*, and it has to work against a real connection: the failure modes that matter here —
/// a client that never answers, one that answers something else, one that dies mid-prompt — do
/// not exist in a mock that always returns.
///
/// The robot is substituted (`StubBackend`); the socket, the framing, the peer check, the
/// connection handler and the router are all real.
// Serialized: each case stands up a real daemon with a real listening socket, and ten of those
// racing each other measures the machine rather than the code.
@Suite("Approval inversion over a real socket", .serialized)
struct ApprovalInversionTests {

    private func withDaemon(
        timeout: Duration = .seconds(2),
        _ body: (String, ApprovalRouter) async throws -> Void
    ) async throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        var configuration = DaemonConfiguration(
            socketPath: directory.socketPath,
            lockPath: directory.lockPath,
            logFilePath: nil
        )
        configuration.databasePath = directory.url.appendingPathComponent("robot.sqlite").path

        let router = ApprovalRouter(timeout: timeout)
        let runtime = try await DaemonRuntime.start(
            configuration: configuration,
            backend: StubBackend(),
            approvals: router,
            installSignalHandlers: false
        )
        do {
            try await body(directory.socketPath, router)
        } catch {
            await runtime.shutdown(graceful: false)
            throw error
        }
        await runtime.shutdown(graceful: true)
    }

    private func request(
        _ text: String = "Delete Account",
        risk: RiskLevel = .high,
        taskID: String? = nil
    ) -> ApprovalRequest {
        ApprovalRequest(
            intent: .press(ElementQuery(text: text)),
            risk: risk,
            tier: .accessibilityAction,
            resolvedTarget: "button \"\(text)\"",
            taskID: taskID
        )
    }

    /// Read messages until an `approval.request` arrives, answering nothing else.
    private func nextApproval(_ client: TestSocketClient) throws -> (RPCID, ApprovalRequestPayload) {
        for _ in 0..<8 {
            guard let envelope = try client.receive() else { break }
            guard envelope.method == RobotMethod.approvalRequest.rawValue, let id = envelope.id else { continue }
            let payload = try #require(envelope.params).decoded(as: ApprovalRequestPayload.self)
            return (id, payload)
        }
        throw TestClientError.failed("no approval.request arrived")
    }

    private func answer(
        _ client: TestSocketClient,
        id: RPCID,
        requestID: String,
        _ decision: ApprovalDecisionWire
    ) throws {
        try client.send(try RPCEnvelope.response(
            id: id,
            result: ApprovalResponsePayload(requestID: requestID, decision: decision)
        ))
    }

    @Test("A human's yes travels back and becomes the decision")
    func approvalRoundTrip() async throws {
        try await withDaemon { path, router in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            let hello = try client.handshake(client: "gui", capabilities: [.approval, .interactive])
            #expect(hello.requests.contains(RobotMethod.approvalRequest.rawValue))

            try await eventually("the router to see the client") { await router.endpointCount() == 1 }

            async let decision = router.decide(request())
            let (id, payload) = try nextApproval(client)

            // The prompt has to carry enough to be worth answering: what, how risky, and against
            // what. An approval prompt without the target is a rubber stamp.
            #expect(payload.risk == .high)
            #expect(payload.resolvedTarget == "button \"Delete Account\"")
            #expect(payload.intent == .press(ElementQuery(text: "Delete Account")))

            try answer(client, id: id, requestID: payload.requestID, .approved)
            #expect(await decision == .approved)
        }
    }

    @Test("A human's no is carried back with their reason")
    func denialCarriesReason() async throws {
        try await withDaemon { path, router in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            _ = try client.handshake(client: "gui", capabilities: [.approval, .interactive])
            try await eventually("registration") { await router.endpointCount() == 1 }

            async let decision = router.decide(request())
            let (id, payload) = try nextApproval(client)
            try answer(client, id: id, requestID: payload.requestID, .denied(reason: "not that one"))

            #expect(await decision == .denied(reason: "not that one"))
        }
    }

    @Test("With nobody able to ask, the answer is no")
    func noApproverMeansDenied() async throws {
        try await withDaemon { path, router in
            // Connected, but it never said it could show a prompt.
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            _ = try client.handshake(client: "script", capabilities: [.events])

            #expect(await router.endpointCount() == 0)
            let decision = await router.decide(request())
            guard case .denied(let reason) = decision else {
                Issue.record("expected a denial, got \(decision)")
                return
            }
            #expect(reason.contains("no approval-capable client"))
        }
    }

    @Test("A prompt nobody answers expires as a denial, never as an approval")
    func silenceIsDenial() async throws {
        try await withDaemon(timeout: .milliseconds(300)) { path, router in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            _ = try client.handshake(client: "gui", capabilities: [.approval, .interactive])
            try await eventually("registration") { await router.endpointCount() == 1 }

            // The client reads the prompt and simply does not answer — a stuck UI, a user who
            // walked away. Waiting forever would hang the robot; approving would be unthinkable.
            let decision = await router.decide(request())
            guard case .denied(let reason) = decision else {
                Issue.record("expected a denial, got \(decision)")
                return
            }
            #expect(reason.contains("expired"))
        }
    }

    @Test("A client that refuses the prompt is a denial, not a crash")
    func refusedPromptIsDenial() async throws {
        try await withDaemon { path, router in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            _ = try client.handshake(client: "confused", capabilities: [.approval])
            try await eventually("registration") { await router.endpointCount() == 1 }

            async let decision = router.decide(request())
            let (id, _) = try nextApproval(client)
            try client.send(RPCEnvelope.failure(
                id: id, error: RPCError(code: .methodNotFound, message: "I cannot ask anyone")
            ))

            guard case .denied = await decision else {
                Issue.record("a refused prompt must deny")
                return
            }
        }
    }

    @Test("An answer to a different question is not accepted")
    func mismatchedAnswerIsRejected() async throws {
        try await withDaemon(timeout: .milliseconds(400)) { path, router in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            _ = try client.handshake(client: "gui", capabilities: [.approval, .interactive])
            try await eventually("registration") { await router.endpointCount() == 1 }

            async let decision = router.decide(request())
            let (id, _) = try nextApproval(client)
            // Correct envelope id, wrong requestID: a client replaying an old answer, or a
            // confused one. Taking it would let a stale yes authorize a new action.
            try answer(client, id: id, requestID: "some-other-request", .approved)

            guard case .denied = await decision else {
                Issue.record("an answer to another question must not approve this one")
                return
            }
        }
    }

    @Test("An approver that disconnects mid-prompt denies rather than hanging")
    func disconnectDuringPromptDenies() async throws {
        try await withDaemon(timeout: .seconds(5)) { path, router in
            let client = try TestSocketClient(path: path)
            _ = try client.handshake(client: "gui", capabilities: [.approval, .interactive])
            try await eventually("registration") { await router.endpointCount() == 1 }

            async let decision = router.decide(request())
            _ = try nextApproval(client)
            client.close()

            // Deliberately shorter than the router's own timeout: this must be resolved by the
            // connection ending, not by waiting the prompt out.
            guard case .denied = await decision else {
                Issue.record("a dead approver must deny")
                return
            }
            #expect(await router.endpointCount() == 0)
        }
    }

    @Test("Approve-for-session lasts for the task and no longer")
    func sessionGrantIsTaskScoped() async throws {
        try await withDaemon(timeout: .milliseconds(400)) { path, router in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            _ = try client.handshake(client: "gui", capabilities: [.approval, .interactive])
            try await eventually("registration") { await router.endpointCount() == 1 }

            async let first = router.decide(request(taskID: "task-1"))
            let (id, payload) = try nextApproval(client)
            try answer(client, id: id, requestID: payload.requestID, .approvedForSession)
            #expect(await first == .approved)

            // Same shape of action, same task: answered from the grant, no second prompt.
            #expect(await router.decide(request(taskID: "task-1")) == .approved)

            // A different task is a different job. The grant does not follow it there — if it
            // did, one impatient click would authorize everything that came after.
            async let other = router.decide(request(taskID: "task-2"))
            let (otherID, otherPayload) = try nextApproval(client)
            try answer(client, id: otherID, requestID: otherPayload.requestID, .denied(reason: "no"))
            guard case .denied = await other else {
                Issue.record("a grant must not cross tasks")
                return
            }

            // And it ends with the task.
            await router.endTask("task-1")
            let afterEnd = await router.decide(request(taskID: "task-1"))
            guard case .denied = afterEnd else {
                Issue.record("a grant must not outlive its task, got \(afterEnd)")
                return
            }
        }
    }

    @Test("A critical action is asked every single time")
    func criticalIsNeverCached() async throws {
        try await withDaemon(timeout: .milliseconds(400)) { path, router in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            _ = try client.handshake(client: "gui", capabilities: [.approval, .interactive])
            try await eventually("registration") { await router.endpointCount() == 1 }

            async let first = router.decide(request(risk: .critical, taskID: "t"))
            let (id, payload) = try nextApproval(client)
            try answer(client, id: id, requestID: payload.requestID, .approvedForSession)
            #expect(await first == .approved)

            // The grant exists, but critical never reads it: the second one prompts again.
            async let second = router.decide(request(risk: .critical, taskID: "t"))
            let (id2, payload2) = try nextApproval(client)
            try answer(client, id: id2, requestID: payload2.requestID, .denied(reason: "changed my mind"))
            guard case .denied = await second else {
                Issue.record("critical actions must never be served from a grant")
                return
            }
        }
    }

    @Test("The interactive client is asked, not the background one")
    func interactiveClientIsPreferred() async throws {
        try await withDaemon { path, router in
            let background = try TestSocketClient(path: path)
            defer { background.close() }
            _ = try background.handshake(client: "script", capabilities: [.approval])
            try await eventually("first registration") { await router.endpointCount() == 1 }

            let gui = try TestSocketClient(path: path)
            defer { gui.close() }
            _ = try gui.handshake(client: "gui", capabilities: [.approval, .interactive])
            try await eventually("second registration") { await router.endpointCount() == 2 }

            async let decision = router.decide(request())
            // The GUI gets the prompt even though the script connected first: a person is
            // sitting in front of one of these.
            let (id, payload) = try nextApproval(gui)
            try answer(gui, id: id, requestID: payload.requestID, .approved)
            #expect(await decision == .approved)
        }
    }

    private func eventually(
        _ description: String,
        timeout: TimeInterval = 3,
        _ condition: () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out waiting for \(description)")
    }
}

/// The deadlock that only exists once a request can require an answer from its own caller.
///
/// A connection whose read loop awaits each request cannot read the approval answer, because the
/// answer arrives on the connection the loop is no longer reading. Nothing catches this except a
/// test that drives a real request needing a real approval over a real socket.
@Suite("A request that needs its own client's approval", .serialized)
struct SelfApprovingRequestTests {

    @Test("action.perform completes when the approval comes from the same connection")
    func performAwaitsApprovalOnTheSameConnection() async throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        var configuration = DaemonConfiguration(
            socketPath: directory.socketPath, lockPath: directory.lockPath, logFilePath: nil
        )
        configuration.databasePath = directory.url.appendingPathComponent("robot.sqlite").path

        let router = ApprovalRouter(timeout: .seconds(4))
        let backend = StubBackend()
        await backend.setApprovalGate { request in await router.decide(request) }

        let runtime = try await DaemonRuntime.start(
            configuration: configuration, backend: backend,
            approvals: router, installSignalHandlers: false
        )
        defer { Task { await runtime.shutdown(graceful: false) } }

        let client = try TestSocketClient(path: directory.socketPath, timeout: 10)
        defer { client.close() }
        _ = try client.handshake(client: "gui", capabilities: [.approval, .interactive])

        // Sent, not `call`ed: the answer to this cannot arrive until we have answered the prompt
        // it provokes, so waiting for it first would be the deadlock under test.
        let requestID = "perform-1"
        try client.send(try RPCEnvelope.request(
            id: .string(requestID), method: .actionPerform,
            params: ActionPerformParams(intent: .press(ElementQuery(text: "Send")))
        ))

        var answered = false
        var performResult: ActionResultPayload?

        for _ in 0..<10 {
            guard let envelope = try client.receive() else { break }
            if envelope.method == RobotMethod.approvalRequest.rawValue, let id = envelope.id {
                let payload = try #require(envelope.params).decoded(as: ApprovalRequestPayload.self)
                try client.send(try RPCEnvelope.response(
                    id: id,
                    result: ApprovalResponsePayload(requestID: payload.requestID, decision: .approved)
                ))
                answered = true
                continue
            }
            if envelope.id == .string(requestID), let result = envelope.result {
                performResult = try result.decoded(as: ActionResultPayload.self)
                break
            }
        }

        #expect(answered, "the daemon never asked, so the inversion did not happen at all")
        let result = try #require(performResult, "action.perform never answered — the read loop was blocked")
        #expect(result.result.success)
        #expect(await backend.performedIntents.count == 1)
    }
}
