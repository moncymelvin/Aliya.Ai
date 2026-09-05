import Foundation
import RobotEngine
import RobotIPC
import RobotKit
import Testing
@testable import RobotClient

/// The rule under test: the execution mode is never switched silently.
@Suite("Execution mode selection", .serialized)
struct ModeSelectionTests {

    private func temporaryDirectory() throws -> URL {
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let url = URL(fileURLWithPath: "/tmp/airobot-m-\(suffix)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func options(
        preference: RobotExecutionPreference,
        socketPath: String,
        directory: URL
    ) -> RobotSessionFactory.Options {
        var embedded = RobotConfiguration(
            databasePath: directory.appendingPathComponent("robot.sqlite").path,
            logFilePath: nil
        )
        embedded.startEventObservation = false
        return RobotSessionFactory.Options(
            preference: preference,
            socketPath: socketPath,
            clientName: "test",
            reconnect: .none,
            embeddedConfiguration: embedded
        )
    }

    @Test("With a daemon present, auto uses it and says nothing")
    func autoPrefersTheDaemon() async throws {
        let daemon = try await TestDaemon.start()
        defer { Task { await daemon.stop() } }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let session = try await RobotSessionFactory.connect(
            options(preference: .auto, socketPath: daemon.socketPath, directory: directory)
        )
        #expect(session.mode == .daemon)
        #expect(session.warning == nil)
        #expect(session.handshake?.daemonVersion != nil)
        await session.shutdown()
    }

    @Test("With no daemon, auto falls back and warns in exactly the agreed words")
    func autoFallsBackWithOneWarning() async throws {
        // The wording is a constant shared by the CLI, the GUI and this test, so the three
        // cannot drift apart.
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let session = try await RobotSessionFactory.connect(
            options(
                preference: .auto,
                socketPath: directory.appendingPathComponent("absent.sock").path,
                directory: directory
            )
        )
        #expect(session.mode == .embedded)
        #expect(session.warning == "no daemon — running embedded")
        #expect(session.warning == RobotSessionFactory.embeddedFallbackWarning)
        #expect(session.handshake == nil)
        await session.shutdown()
    }

    @Test("--daemon fails rather than falling back")
    func daemonPreferenceFailsWhenAbsent() async throws {
        // A caller that asked for the daemon wants to know when it is absent, not to be quietly
        // handed something else.
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        await #expect(throws: RobotClientError.self) {
            _ = try await RobotSessionFactory.connect(
                self.options(
                    preference: .daemon,
                    socketPath: directory.appendingPathComponent("absent.sock").path,
                    directory: directory
                )
            )
        }
    }

    @Test("--daemon uses the daemon when it is there")
    func daemonPreferenceSucceeds() async throws {
        let daemon = try await TestDaemon.start()
        defer { Task { await daemon.stop() } }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let session = try await RobotSessionFactory.connect(
            options(preference: .daemon, socketPath: daemon.socketPath, directory: directory)
        )
        #expect(session.mode == .daemon)
        #expect(session.warning == nil)
        await session.shutdown()
    }

    @Test("--embedded runs in-process even when a daemon is available")
    func embeddedNeverProbes() async throws {
        // Asking for embedded is asking not to involve a daemon at all — including not probing
        // for one.
        let daemon = try await TestDaemon.start()
        defer { Task { await daemon.stop() } }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let session = try await RobotSessionFactory.connect(
            options(preference: .embedded, socketPath: daemon.socketPath, directory: directory)
        )
        #expect(session.mode == .embedded)
        #expect(session.warning == nil)
        #expect(session.robot is LocalRobot)
        await session.shutdown()
    }

    @Test("A daemon that refuses us is reported, never silently downgraded")
    func refusalDoesNotFallBack() async throws {
        // Only *absence* falls back. A daemon that is present and rejecting us — wrong protocol
        // version, unauthorized signature — is a real problem, and turning it into a quiet
        // embedded run would hide the one thing worth seeing.
        let fatal = RobotClientError.protocolMismatch(peerVersion: 99, thisVersion: 1)
        #expect(fatal.isFatal)

        let unauthorized = RobotClientError.unauthorized(detail: "signature")
        #expect(unauthorized.isFatal)

        // Absence, by contrast, is the one condition the factory is allowed to swallow.
        let absent = RobotClientError.daemonUnavailable(path: "/tmp/x", detail: "no listener")
        #expect(!absent.isFatal)
    }

    @Test("Discovery distinguishes 'never installed' from 'not running'")
    func discoveryDistinguishesAbsenceFromDeath() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // No file at all.
        let missing = DaemonDiscovery.probe(socketPath: directory.appendingPathComponent("nope.sock").path)
        guard case .notInstalled = missing else {
            Issue.record("expected notInstalled, got \(missing)")
            return
        }

        // A live one.
        let daemon = try await TestDaemon.start()
        #expect(DaemonDiscovery.probe(socketPath: daemon.socketPath).isAvailable)

        // A socket file whose owner has gone.
        await daemon.runtime.shutdown(graceful: true)
        let dead = DaemonDiscovery.probe(socketPath: daemon.socketPath)
        #expect(!dead.isAvailable)
        try? FileManager.default.removeItem(at: daemon.directory)
    }
}
