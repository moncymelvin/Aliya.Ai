import Foundation
import RobotKit
import Testing
@testable import RobotIPC

@Suite("Payload round trips")
struct PayloadRoundTripTests {

    /// Encode a payload the way it will actually travel — through `JSONValue`, into an envelope,
    /// out to bytes and back — rather than testing `Codable` in isolation. The boxing that keeps
    /// conversions at object depth is part of the path, so it should be part of the test.
    private func roundTrip<T: Codable & Sendable>(_ payload: T, as type: T.Type = T.self) throws -> T {
        let envelope = try RPCEnvelope.request(id: .number(1), method: .daemonInfo, params: payload)
        let decoded = try RPCCodec.decode(RPCCodec.encode(envelope))
        let params = try #require(decoded.params)
        return try params.decoded(as: T.self)
    }

    @Test("Handshake payloads survive")
    func handshake() throws {
        let params = HelloParams(
            client: "airobot-cli", clientVersion: "0.2.0",
            capabilities: [.approval, .events, .interactive]
        )
        #expect(try roundTrip(params) == params)

        let result = HelloResult(
            daemonVersion: "0.2.0", sessionID: "s-1", accessProfile: "guarded",
            permissions: [PermissionStatus(kind: .accessibility, isGranted: true, canPrompt: false, detail: "granted")]
        )
        let decoded = try roundTrip(result)
        #expect(decoded.sessionID == result.sessionID)
        #expect(decoded.permissions.first?.kind == .accessibility)
        #expect(decoded.methods.contains("state.find"))
    }

    @Test("Daemon info survives, timestamps included")
    func daemonInfo() throws {
        let result = DaemonInfoResult(
            daemonVersion: "0.2.0", processIdentifier: 4321,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000.25),
            uptimeSeconds: 3600, accessProfile: "guarded",
            connectedClients: 2, applicationCount: 14, windowCount: 22, elementCount: 900, generation: 41822,
            reasoning: ReasoningStatus(
                available: true, provider: "anthropic", model: "claude-opus-5",
                allowedByProfile: true, maximumProposedRisk: "MEDIUM"
            )
        )
        let decoded = try roundTrip(result)
        #expect(decoded.generation == 41822)
        #expect(abs(decoded.startedAt.timeIntervalSince(result.startedAt)) < 0.002)
        #expect(decoded.reasoning == result.reasoning)
    }

    /// Three different reasons a robot cannot escalate, and a client that cannot tell them apart
    /// will blame the wrong one.
    @Test("Reasoning status distinguishes \"no key\" from \"not allowed\"")
    func reasoningStatus() throws {
        let noProvider = ReasoningStatus(allowedByProfile: true)
        #expect(try roundTrip(noProvider) == noProvider)
        #expect(noProvider.describedText.contains("no reasoning provider"))

        let forbidden = ReasoningStatus(available: false, provider: "anthropic", allowedByProfile: false)
        #expect(forbidden.describedText.contains("off for this profile"))

        let working = ReasoningStatus(
            available: true, provider: "anthropic", model: "claude-opus-5",
            allowedByProfile: true, maximumProposedRisk: "MEDIUM"
        )
        #expect(working.describedText.contains("claude-opus-5"))
        #expect(working.describedText.contains("MEDIUM"))

        // An older peer sends none of it; the default must be the cautious one.
        let empty = try JSONDecoder().decode(ReasoningStatus.self, from: Data("{}".utf8))
        #expect(!empty.available)
        #expect(!empty.allowedByProfile)
        #expect(empty.provider == "unavailable")
    }

    @Test("The MCP-facing introspection payloads survive")
    func introspection() throws {
        let clients = ConnectedClientsResult(clients: [
            ConnectedClientInfo(client: "claude-desktop-mcp", clientVersion: "0.1.0",
                                sessionID: "s1", capabilities: ["events"], connectedAt: Date(timeIntervalSince1970: 1_700_000_000)),
        ])
        #expect(try roundTrip(clients).clients.first?.client == "claude-desktop-mcp")

        let realtime = RealtimeStatusResult(
            active: true, framesProcessed: 400, framesDropped: 3, changeRatio: 0.12,
            stableFrames: 0, objects: [
                .init(id: 1, kind: "luminance:bright", frame: RobotRect(x: 10, y: 20, width: 30, height: 40),
                      velocityX: 100, velocityY: -50),
            ], p50LoopMilliseconds: 6.5, p95LoopMilliseconds: 12.0
        )
        let decodedRealtime = try roundTrip(realtime)
        #expect(decodedRealtime.objects.first?.velocityX == 100)
        #expect(decodedRealtime.p50LoopMilliseconds == 6.5)

        let capture = ScreenCaptureResult(pngBase64: "UE5H", pixelWidth: 640, pixelHeight: 480,
                                          region: RobotRect(x: 0, y: 0, width: 640, height: 480))
        #expect(try roundTrip(capture).pixelWidth == 640)

        // An older peer sends none of the realtime fields; the default is inactive, not a crash.
        let empty = try JSONDecoder().decode(RealtimeStatusResult.self, from: Data("{}".utf8))
        #expect(!empty.active)
    }

    @Test("Control payloads survive")
    func control() throws {
        let status = ControlStatusResult(mode: .stopped, reason: "emergency stop", isBusy: false, activeTaskCount: 1)
        #expect(try roundTrip(status) == status)
        #expect(try roundTrip(ControlStopParams(reason: "user")) == ControlStopParams(reason: "user"))
    }

    @Test("State payloads survive, including a whole ComputerState")
    func state() throws {
        let snapshot = StateSnapshotResult(generation: 7, state: NodeFixture.state())
        let decoded = try roundTrip(snapshot)
        #expect(decoded.generation == 7)
        #expect(decoded.state.applications.count == 1)
        #expect(decoded.state.frontmostApplicationNode?.name == "App")
        #expect(decoded.state.elements.values.first?.label == "Continue")
        #expect(decoded.state.elements.values.first?.role == .button)

        let params = StateSnapshotParams(scope: .application(.bundleIdentifier("com.example.App")), includeElements: true)
        #expect(try roundTrip(params) == params)

        let find = StateFindParams(query: ElementQueryFixture.continueButton, refresh: true)
        #expect(try roundTrip(find) == find)
    }

    @Test("An ElementMatch survives with its score and explanation")
    func elementMatch() throws {
        let result = StateFindResult(
            matches: [ElementMatch(element: NodeFixture.element(), score: 0.97,
                                   strategy: .roleAndLabel, explanation: "label == query; role hint matched")],
            generation: 9, searched: 812
        )
        let decoded = try roundTrip(result)
        #expect(decoded.matches.first?.strategy == .roleAndLabel)
        #expect(decoded.matches.first?.score == 0.97)
        #expect(decoded.searched == 812)
    }

    @Test("Action payloads survive, including the fallback trail")
    func action() throws {
        let params = ActionPerformParams(
            intent: .press(ElementQueryFixture.continueButton), taskID: "t1", dryRun: true, deadlineSeconds: 12
        )
        #expect(try roundTrip(params) == params)

        let result = ActionResultPayload(result: NodeFixture.actionResult(), generation: 11, wasDryRun: true)
        let decoded = try roundTrip(result)
        #expect(decoded.result.success)
        #expect(decoded.result.executionMethod?.tier == .accessibilityAction)
        // The record of which tiers were tried and why they failed is the whole answer to
        // "why did fallback occur", so it has to survive the wire intact.
        #expect(decoded.result.attempts.first?.error == .adapterUnavailable("editor", reason: "not installed"))
        #expect(decoded.result.resultingStateChanges.count == 1)
        #expect(decoded.wasDryRun)
    }

    @Test("A failed action carries its typed error across")
    func failedAction() throws {
        let decoded = try roundTrip(ActionResultPayload(result: NodeFixture.actionResult(success: false), generation: 1))
        #expect(decoded.result.error == .elementNotFound(query: "Continue", searched: 12))
    }

    @Test("waitFor conditions survive, nesting included")
    func waitForCondition() throws {
        let params = ActionWaitForParams(
            condition: .all([
                .applicationFrontmost(.bundleIdentifier("com.example.App")),
                .not(.noModalPresented),
                .elementExists(ElementQueryFixture.continueButton),
            ]),
            timeoutSeconds: 20
        )
        #expect(try roundTrip(params) == params)
    }

    @Test("Task payloads survive")
    func task() throws {
        #expect(try roundTrip(TaskStartParams(goal: "open project")) == TaskStartParams(goal: "open project"))
        #expect(try roundTrip(TaskIdentifierParams(taskID: "t1")) == TaskIdentifierParams(taskID: "t1"))

        let result = TaskResultPayload(
            goal: "open project", taskID: "t1", success: true, strategy: .storedSkill,
            results: [NodeFixture.actionResult()],
            skillRun: SkillRunSummary(id: "r1", skillID: "s1", skillVersion: 2, succeeded: true,
                                      detail: "completed 3 steps", durationSeconds: 1.5),
            analysis: nil, error: nil, durationSeconds: 1.6, trace: ["matched skill", "ran 3 steps"]
        )
        let decoded = try roundTrip(result)
        #expect(decoded.strategy == .storedSkill)
        #expect(decoded.skillRun?.skillVersion == 2)
        #expect(decoded.trace.count == 2)

        let list = TaskListResult(tasks: [
            TaskSummary(taskID: "t1", goal: "g", phase: .running, startedAt: Date(timeIntervalSince1970: 1), stepCount: 3),
        ])
        #expect(try roundTrip(list).tasks.first?.phase == .running)
    }

    @Test("Skills cross as opaque documents with a typed summary")
    func skills() throws {
        // The protocol deliberately does not know a skill's interior; the endpoint that owns the
        // schema decodes it.
        let document = JSONValue.object([
            "id": .string("s1"), "name": .string("open notes"),
            "steps": .array([.object(["intent": .object(["launchApplication": .object([:])])])]),
        ])
        let params = SkillsSaveParams(document: document, trusted: false)
        let decoded = try roundTrip(params)
        #expect(decoded.document == document)
        #expect(decoded.trusted == false)

        let summary = SkillSummary(
            id: "s1", name: "open notes", description: "", status: "active", version: 1,
            successCount: 3, failureCount: 1, confidence: 0.67,
            triggerPhrases: ["open notes"], updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        #expect(try roundTrip(SkillsListResult(skills: [summary])).skills.first?.confidence == 0.67)
        #expect(try roundTrip(SkillDocumentResult(summary: summary, document: document)).document == document)
    }

    @Test("Event payloads survive")
    func events() throws {
        let subscribe = EventsSubscribeParams(kinds: [.state, .log], sinceGeneration: 41822, minimumLogLevel: .warning)
        #expect(try roundTrip(subscribe) == subscribe)

        let batch = StateEventBatch(
            events: [StateEvent(change: .modalPresented(NodeFixture.windowID, title: "Confirm"),
                                timestamp: Date(timeIntervalSince1970: 1_700_000_000.75),
                                source: .accessibility, generation: 41823)],
            generation: 41823
        )
        let decoded = try roundTrip(batch)
        #expect(decoded.generation == 41823)
        #expect(decoded.events.first?.change.isSignificant == true)

        let gap = EventGapPayload(expectedGeneration: 1, currentGeneration: 900, reason: .slowConsumer)
        #expect(try roundTrip(gap) == gap)

        let taskEvent = TaskEventPayload(taskID: "t1", phase: .running, message: "pressed Continue",
                                         actionResult: NodeFixture.actionResult())
        #expect(try roundTrip(taskEvent).actionResult?.success == true)

        let logs = LogEventBatch(events: [LogEvent(level: .warning, category: "engine", message: "fell back",
                                                   fields: ["tier": "raw-input"], taskID: "t1")])
        #expect(try roundTrip(logs).events.first?.fields["tier"] == "raw-input")
    }

    @Test("Approval payloads survive in both directions")
    func approval() throws {
        let request = ApprovalRequestPayload(
            requestID: "a1",
            intentDescription: "press \"Delete Account\"",
            intent: .press(ElementQuery.parse("Delete Account button")),
            risk: .high,
            tier: .accessibilityAction,
            resolvedTarget: "button \"Delete Account\" in window \"Settings\"",
            executorPlan: "AXPress on button \"Delete Account\"",
            taskID: "t1"
        )
        let decoded = try roundTrip(request)
        #expect(decoded.risk == .high)
        #expect(decoded.resolvedTarget == request.resolvedTarget)

        for decision: ApprovalDecisionWire in [.approved, .approvedForSession, .denied(reason: "not now")] {
            let payload = ApprovalResponsePayload(requestID: "a1", decision: decision)
            #expect(try roundTrip(payload) == payload)
        }
    }

    @Test("A denial keeps its reason, and an approval is never inferred from a malformed answer")
    func approvalDecisionEncoding() throws {
        let denied = try roundTrip(ApprovalResponsePayload(requestID: "a1", decision: .denied(reason: "too risky")))
        #expect(denied.decision == .denied(reason: "too risky"))
        #expect(!denied.decision.isApproval)
        #expect(ApprovalDecisionWire.approved.isApproval)

        // An unknown decision string must fail to decode rather than defaulting to anything.
        let malformed = JSONValue.object(["requestID": .string("a1"), "decision": .object(["decision": .string("maybe")])])
        #expect(throws: (any Error).self) {
            _ = try malformed.decoded(as: ApprovalResponsePayload.self)
        }
    }

    @Test("Log payloads survive")
    func logs() throws {
        let params = LogTailParams(limit: 50, minimumLevel: .error, taskID: "t1")
        #expect(try roundTrip(params) == params)
    }

    @Test("Empty payloads survive")
    func empty() throws {
        #expect(try roundTrip(EmptyPayload()) == EmptyPayload())
    }
}
