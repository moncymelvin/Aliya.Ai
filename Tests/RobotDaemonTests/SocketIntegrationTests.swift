import Darwin
import Foundation
import RobotIPC
import RobotKit
import Testing
@testable import RobotDaemon

/// End-to-end tests over a real Unix domain socket.
///
/// Every one of these binds an actual socket, connects an actual client with raw
/// `socket`/`connect`/`write`, and drives the real server — accept loop, real peer-identity
/// extraction against this process's real code signature, real framing. The only substitution is
/// the backend, because the subject here is the boundary, not the robot behind it.
///
/// A security boundary that has only ever been tested against a mock has not been tested.
@Suite("Socket integration", .serialized)
struct SocketIntegrationTests {

    // MARK: Harness

    private func withDaemon(
        pinnedTeam: String? = nil,
        maximumConnections: Int = 32,
        handshakeTimeout: TimeInterval = 10,
        _ body: (String, StubBackend, DaemonRuntime) async throws -> Void
    ) async throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        var configuration = DaemonConfiguration(
            socketPath: directory.socketPath,
            lockPath: directory.lockPath,
            logFilePath: nil,
            pinnedTeamIdentifier: pinnedTeam,
            maximumConnections: maximumConnections,
            handshakeTimeout: handshakeTimeout
        )
        configuration.databasePath = directory.url.appendingPathComponent("robot.sqlite").path

        let backend = StubBackend()
        let runtime = try await DaemonRuntime.start(
            configuration: configuration,
            backend: backend,
            installSignalHandlers: false
        )
        do {
            try await body(directory.socketPath, backend, runtime)
        } catch {
            await runtime.shutdown(graceful: false)
            throw error
        }
        await runtime.shutdown(graceful: true)
    }

    /// Wait for a condition that becomes true asynchronously, without a bare sleep.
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

    // MARK: Socket setup

    @Test("The socket is created owner-only, in an owner-only directory")
    func socketPermissionsAreRestrictive() async throws {
        // Filesystem permissions are the first line of access control. A socket in a
        // world-readable directory is connectable by every user on the machine.
        try await withDaemon { path, _, _ in
            let socketAttributes = try FileManager.default.attributesOfItem(atPath: path)
            let directoryAttributes = try FileManager.default
                .attributesOfItem(atPath: (path as NSString).deletingLastPathComponent)

            #expect(socketAttributes[.posixPermissions] as? NSNumber == 0o600)
            #expect(directoryAttributes[.posixPermissions] as? NSNumber == 0o700)
        }
    }

    @Test("A second daemon on a live socket refuses to start")
    func refusesToStartTwice() async throws {
        try await withDaemon { path, _, _ in
            #expect(SocketPath.isSocketLive(at: path))
            #expect(throws: DaemonError.self) {
                _ = try SocketServer.bind(to: path)
            }
        }
    }

    // MARK: Handshake

    @Test("A client can connect and complete the handshake")
    func handshakeSucceeds() async throws {
        try await withDaemon { path, _, _ in
            let client = try TestSocketClient(path: path)
            defer { client.close() }

            let result = try client.handshake()
            #expect(result.protocolVersion == ProtocolVersion.current)
            #expect(result.daemonVersion == DaemonRuntime.version)
            #expect(!result.sessionID.isEmpty)
            #expect(result.accessProfile == "guarded")
            // The daemon advertises what it actually serves, so a newer client can degrade
            // rather than discover gaps one failed call at a time.
            #expect(result.methods.contains("state.snapshot"))
            #expect(result.methods.contains("task.start"))
            #expect(result.methods.contains("events.subscribe"))
            // Only client-to-daemon methods are advertised. `approval.request` travels the other
            // way and is never something a client calls.
            #expect(!result.methods.contains("approval.request"))
            #expect(Set(result.methods) == Set(RobotMethod.clientMethods.map(\.rawValue)))
        }
    }

    @Test("Nothing but the handshake works on an unauthenticated connection")
    func methodsBeforeHandshakeAreRefused() async throws {
        try await withDaemon { path, _, _ in
            let client = try TestSocketClient(path: path)
            defer { client.close() }

            let response = try client.call(.controlStatus)
            #expect(response.error?.errorCode == .handshakeRequired)
            #expect(response.result == nil)
        }
    }

    @Test("An incompatible protocol version is refused at the handshake")
    func versionMismatchRefused() async throws {
        try await withDaemon { path, _, _ in
            let client = try TestSocketClient(path: path)
            defer { client.close() }

            let response = try client.call(
                .daemonHello,
                params: HelloParams(client: "old", clientVersion: "0.0.1", protocolVersion: 99)
            )
            #expect(response.error?.errorCode == .protocolVersionMismatch)
            #expect(response.error?.data?["peerVersion"] == .int(99))
        }
    }

    @Test("Handshaking twice on one connection is refused")
    func doubleHandshakeRefused() async throws {
        try await withDaemon { path, _, _ in
            let client = try TestSocketClient(path: path)
            defer { client.close() }

            try client.handshake()
            let second = try client.call(
                .daemonHello,
                params: HelloParams(client: "again", clientVersion: "0.0.1")
            )
            #expect(second.error?.errorCode == .invalidRequest)
        }
    }

    @Test("A silent client is disconnected when the handshake deadline passes")
    func handshakeDeadlineEnforced() async throws {
        // A peer that connects and says nothing would otherwise hold a connection slot forever,
        // which is a way to exhaust the daemon without ever authenticating.
        try await withDaemon(handshakeTimeout: 0.25) { path, _, runtime in
            let client = try TestSocketClient(path: path, timeout: 3)
            defer { client.close() }

            let response = try client.receive()
            #expect(response?.error?.errorCode == .handshakeRequired)
            try await eventually("the connection to be dropped") { await runtime.connectionCount() == 0 }
        }
    }

    // MARK: Methods

    @Test("daemon.info reports process and robot facts")
    func daemonInfo() async throws {
        try await withDaemon { path, _, _ in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            try client.handshake()

            let info = try #require(try client.call(.daemonInfo).result).decoded(as: DaemonInfoResult.self)
            #expect(info.daemonVersion == DaemonRuntime.version)
            #expect(info.processIdentifier == ProcessInfo.processInfo.processIdentifier)
            #expect(info.connectedClients == 1)
            #expect(info.generation == 41822)
            #expect(info.uptimeSeconds >= 0)
            #expect(!info.isSafeMode)
        }
    }

    @Test("Control methods reach the backend and report the new mode")
    func controlMethods() async throws {
        try await withDaemon { path, backend, _ in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            try client.handshake()

            let paused = try #require(try client.call(.controlPause).result).decoded(as: ControlStatusResult.self)
            #expect(paused.mode == .paused)
            #expect(await backend.pauseCount == 1)

            let resumed = try #require(try client.call(.controlResume).result).decoded(as: ControlStatusResult.self)
            #expect(resumed.mode == .running)

            let stopped = try #require(
                try client.call(.controlStop, params: ControlStopParams(reason: "test stop")).result
            ).decoded(as: ControlStatusResult.self)
            #expect(stopped.mode == .stopped)
            #expect(stopped.reason == "test stop")
            #expect(await backend.stopReasons == ["test stop"])

            let status = try #require(try client.call(.controlStatus).result).decoded(as: ControlStatusResult.self)
            #expect(status.mode == .stopped)
        }
    }

    @Test("state.snapshot omits element trees unless asked")
    func snapshotOmitsElementsByDefault() async throws {
        // The skeleton is kilobytes and the trees are megabytes; sending them by default would
        // make every window list an expensive transfer.
        try await withDaemon { path, _, _ in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            try client.handshake()

            let lean = try #require(
                try client.call(.stateSnapshot, params: StateSnapshotParams()).result
            ).decoded(as: StateSnapshotResult.self)
            #expect(lean.state.applications.count == 1)
            #expect(lean.state.elements.isEmpty)
            #expect(lean.elementsOmitted)

            let full = try #require(
                try client.call(.stateSnapshot, params: StateSnapshotParams(includeElements: true)).result
            ).decoded(as: StateSnapshotResult.self)
            #expect(full.state.elements.count == 1)
            #expect(!full.elementsOmitted)
            #expect(full.state.elements.values.first?.label == "Continue")
        }
    }

    @Test("state.observe passes the scope through to the backend")
    func observePassesScope() async throws {
        try await withDaemon { path, backend, _ in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            try client.handshake()

            _ = try client.call(
                .stateObserve,
                params: StateObserveParams(scope: .application(.bundleIdentifier("com.example.App")))
            )
            #expect(await backend.observedScopes == [.application(.bundleIdentifier("com.example.App"))])
        }
    }

    @Test("A robot error becomes a typed wire error a client can branch on")
    func robotErrorsMapToWireErrors() async throws {
        try await withDaemon { path, backend, _ in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            try client.handshake()

            await backend.setObserveError(.permissionDenied(.accessibility, detail: "not granted"))
            let response = try client.call(.stateObserve, params: StateObserveParams(scope: .frontmostWindow))

            #expect(response.error?.errorCode == .permissionDenied)
            #expect(response.error?.data?["permission"] == .string("accessibility"))
        }
    }

    @Test("state.find returns matches with their scores")
    func findReturnsMatches() async throws {
        try await withDaemon { path, backend, _ in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            try client.handshake()

            let element = UIElementNode(
                id: ElementID(rawValue: "e1"), role: .button, rawRole: "AXButton", label: "Continue",
                applicationID: ApplicationID(bundleIdentifier: "com.example.App")
            )
            await backend.setFindResult([
                ElementMatch(element: element, score: 0.97, strategy: .exactLabel, explanation: "label == query"),
            ])

            let result = try #require(
                try client.call(.stateFind, params: StateFindParams(query: ElementQuery.parse("continue button"))).result
            ).decoded(as: StateFindResult.self)

            #expect(result.matches.count == 1)
            #expect(result.matches[0].score == 0.97)
            #expect(result.matches[0].strategy == .exactLabel)
        }
    }

    @Test("An unknown method is method-not-found; a declared but unserved one says so")
    func unknownAndUnimplementedMethods() async throws {
        try await withDaemon { path, _, _ in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            try client.handshake()

            try client.send(RPCEnvelope(id: .string("x"), method: "robot.nonsense"))
            let unknown = try #require(try client.receive())
            #expect(unknown.error?.errorCode == .methodNotFound)

            // A method that exists but travels the other way is refused as not-allowed rather
            // than not-found, so a confused client can tell the two apart.
            try client.send(try RPCEnvelope.request(
                id: .string("y"), method: .approvalRequest,
                params: ApprovalRequestPayload(
                    requestID: "a", intentDescription: "x",
                    intent: .observe(.frontmostWindow), risk: .low
                )
            ))
            let wrongDirection = try #require(try client.receive())
            #expect(wrongDirection.error?.errorCode == .methodNotAllowed)
        }
    }

    @Test("Invalid params are rejected with the offending field named")
    func invalidParamsRejected() async throws {
        try await withDaemon { path, _, _ in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            try client.handshake()

            try client.send(RPCEnvelope(id: .string("x"), method: "state.observe", params: .object([:])))
            let response = try #require(try client.receive())
            #expect(response.error?.errorCode == .invalidParams)
            #expect((response.error?.data?["detail"]?.stringValue ?? "").contains("scope"))
        }
    }

    // MARK: Hostile input

    @Test("A malformed frame is refused and the connection ends")
    func malformedFrameClosesConnection() async throws {
        // The framer has no way to find the next real boundary in a corrupt stream, so
        // resynchronising is not an option — the connection has to end.
        try await withDaemon { path, _, runtime in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            try client.handshake()

            try client.sendRaw(Data("{not json at all\n".utf8))
            let response = try client.receive()
            #expect(response?.error?.errorCode == .parseError)
            try await eventually("the connection to be dropped") { await runtime.connectionCount() == 0 }
        }
    }

    @Test("An oversized frame is refused before it is buffered")
    func oversizedFrameRefused() async throws {
        // The guard is against a peer streaming without ever sending a newline; checking only
        // completed frames would mean discovering the problem after the allocation.
        try await withDaemon { path, _, runtime in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            try client.handshake()

            // Just over the 16 MB cap, and deliberately with no terminator.
            try? client.sendRaw(Data(repeating: 0x41, count: 17 * 1024 * 1024))

            try await eventually("the connection to be dropped", timeout: 15) {
                await runtime.connectionCount() == 0
            }
        }
    }

    @Test("A client that disconnects abruptly does not disturb the daemon")
    func abruptDisconnectIsSurvivable() async throws {
        try await withDaemon { path, _, runtime in
            let first = try TestSocketClient(path: path)
            try first.handshake()
            try await eventually("the first client to register") { await runtime.connectionCount() == 1 }
            first.close()
            try await eventually("the first client to be dropped") { await runtime.connectionCount() == 0 }

            // The daemon still serves.
            let second = try TestSocketClient(path: path)
            defer { second.close() }
            try second.handshake()
            #expect(try client_ok(second))
        }
    }

    private func client_ok(_ client: TestSocketClient) throws -> Bool {
        try client.call(.controlStatus).result != nil
    }

    // MARK: Concurrency and lifecycle

    @Test("Several clients are served at once, each with its own session")
    func concurrentClients() async throws {
        try await withDaemon { path, _, runtime in
            var clients: [TestSocketClient] = []
            var sessions: Set<String> = []
            defer { clients.forEach { $0.close() } }

            for index in 0..<4 {
                let client = try TestSocketClient(path: path)
                let hello = try client.handshake(client: "client-\(index)")
                sessions.insert(hello.sessionID)
                clients.append(client)
            }

            #expect(sessions.count == 4)
            try await eventually("all four clients to register") { await runtime.connectionCount() == 4 }

            // Each still works independently.
            for client in clients {
                #expect(try client.call(.controlStatus).result != nil)
            }
        }
    }

    @Test("Connections beyond the limit are refused without disturbing existing ones")
    func connectionLimitEnforced() async throws {
        try await withDaemon(maximumConnections: 2) { path, _, runtime in
            let first = try TestSocketClient(path: path)
            let second = try TestSocketClient(path: path)
            defer { first.close(); second.close() }
            try first.handshake()
            try second.handshake()
            try await eventually("two clients to register") { await runtime.connectionCount() == 2 }

            // The connect succeeds at the kernel level; the daemon then closes it.
            let third = try TestSocketClient(path: path, timeout: 2)
            defer { third.close() }
            #expect(try third.receive() == nil)

            // The established clients are untouched.
            #expect(try first.call(.controlStatus).result != nil)
        }
    }

    @Test("Shutting down closes client connections")
    func shutdownClosesConnections() async throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        var configuration = DaemonConfiguration(
            socketPath: directory.socketPath, lockPath: directory.lockPath, logFilePath: nil
        )
        configuration.databasePath = directory.url.appendingPathComponent("robot.sqlite").path

        let runtime = try await DaemonRuntime.start(
            configuration: configuration, backend: StubBackend(), installSignalHandlers: false
        )

        let client = try TestSocketClient(path: directory.socketPath, timeout: 3)
        defer { client.close() }
        try client.handshake()

        await runtime.shutdown(graceful: true)
        #expect(try client.receive() == nil)
        #expect(await runtime.connectionCount() == 0)
    }

    @Test("daemon.shutdown answers the caller before the daemon goes away")
    func shutdownRespondsFirst() async throws {
        // A client that asks for shutdown and never hears back cannot tell success from a crash.
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        var configuration = DaemonConfiguration(
            socketPath: directory.socketPath, lockPath: directory.lockPath, logFilePath: nil
        )
        configuration.databasePath = directory.url.appendingPathComponent("robot.sqlite").path

        let runtime = try await DaemonRuntime.start(
            configuration: configuration, backend: StubBackend(), installSignalHandlers: false
        )
        let client = try TestSocketClient(path: directory.socketPath, timeout: 3)
        defer { client.close() }
        try client.handshake()

        let response = try client.call(.daemonShutdown, params: ShutdownParams(graceful: true))
        #expect(response.result != nil)
        #expect(response.error == nil)

        try await eventually("the daemon to stop") { await !runtime.isRunning }
    }

    // MARK: Peer rejection — the security boundary

    @Test("A peer that fails the pinned policy is refused over a real socket")
    func unauthorizedPeerRefused() async throws {
        // The test binary is ad-hoc signed, so it genuinely cannot satisfy a Team ID requirement.
        // This is a real rejection of a real peer by real code-signature evaluation, not a stub
        // returning false.
        try await withDaemon(pinnedTeam: "ABCDE12345") { path, _, runtime in
            let client = try TestSocketClient(path: path, timeout: 3)
            defer { client.close() }

            let response = try client.receive()
            #expect(response?.error?.errorCode == .unauthorized)
            // The refusal names no check and carries no detail — the daemon's own log has that.
            #expect(response?.error?.data == nil)

            // And the connection is gone, before any protocol work happened on it.
            #expect(try client.receive() == nil)
            #expect(await runtime.connectionCount() == 0)
        }
    }

    @Test("A refused peer cannot reach any method, even the handshake")
    func unauthorizedPeerCannotCallMethods() async throws {
        try await withDaemon(pinnedTeam: "ABCDE12345") { path, backend, _ in
            let client = try TestSocketClient(path: path, timeout: 2)
            defer { client.close() }

            // Try anyway: the write may succeed into a closed socket's buffer, but nothing acts
            // on it.
            try? client.send(try RPCEnvelope.request(
                id: .string("1"), method: .controlPause, params: EmptyPayload()
            ))
            _ = try? client.receive()

            #expect(await backend.pauseCount == 0)
        }
    }

    @Test("The development policy admits this process, proving rejection is not blanket")
    func developmentPolicyAdmitsLocalPeer() async throws {
        // Without this, the rejection tests above would pass even if the server refused
        // everything for an unrelated reason.
        try await withDaemon(pinnedTeam: nil) { path, _, _ in
            let client = try TestSocketClient(path: path)
            defer { client.close() }
            #expect(try client.handshake().sessionID.isEmpty == false)
        }
    }
}
