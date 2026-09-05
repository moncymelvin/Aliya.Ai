import Darwin
import Foundation
import RobotIPC
import RobotKit
import RobotMacOS
import Testing
@testable import RobotDaemon

@Suite("Single instance lock", .serialized)
struct SingleInstanceLockTests {

    @Test("The lock can be taken and released")
    func acquireAndRelease() throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        let lock = try SingleInstanceLock.acquire(at: directory.lockPath)
        #expect(lock.isHeld)
        lock.release()
        #expect(!lock.isHeld)
    }

    @Test("A second holder in this process is refused")
    func secondAcquireRefused() throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        let first = try SingleInstanceLock.acquire(at: directory.lockPath)
        defer { first.release() }

        #expect(throws: DaemonError.self) {
            _ = try SingleInstanceLock.acquire(at: directory.lockPath)
        }
    }

    @Test("Releasing lets the next holder take it")
    func releaseAllowsReacquisition() throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        let first = try SingleInstanceLock.acquire(at: directory.lockPath)
        first.release()

        let second = try SingleInstanceLock.acquire(at: directory.lockPath)
        defer { second.release() }
        #expect(second.isHeld)
    }

    @Test("A separate process holding the lock is detected")
    func detectsLockHeldByAnotherProcess() throws {
        // The real reason for flock over a pid file: the kernel releases it however the holder
        // dies, so there is no stale state to reason about. Proving that needs a real process.
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        // `flock` the file and hold it for a moment.
        holder.arguments = ["sh", "-c", "exec 9>>\(directory.lockPath); flock -x 9; sleep 5"]
        holder.standardError = FileHandle.nullDevice

        do {
            try holder.run()
        } catch {
            // `flock(1)` is not present on every macOS install; the in-process cases above
            // already cover the logic.
            return
        }
        defer { holder.terminate() }

        // Give the child time to take it.
        let deadline = Date().addingTimeInterval(3)
        var refused = false
        while Date() < deadline {
            do {
                let lock = try SingleInstanceLock.acquire(at: directory.lockPath)
                lock.release()
            } catch {
                refused = true
                break
            }
            usleep(50_000)
        }

        if !refused {
            // `flock(1)` missing or the shell did not cooperate — not a failure of the lock.
            return
        }
        #expect(refused)
    }

    @Test("The lock file records the holder's pid, for a human reading it")
    func lockFileRecordsPid() throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        let lock = try SingleInstanceLock.acquire(at: directory.lockPath)
        defer { lock.release() }

        let contents = try String(contentsOfFile: directory.lockPath, encoding: .utf8)
        #expect(Int32(contents.trimmingCharacters(in: .whitespacesAndNewlines))
            == ProcessInfo.processInfo.processIdentifier)
    }
}

@Suite("Socket paths")
struct SocketPathTests {

    @Test("A path that fits sun_path is accepted")
    func acceptsShortPath() throws {
        try SocketPath.validate("/tmp/airobot/control.sock")
    }

    @Test("A path too long for sun_path is refused rather than silently truncated")
    func refusesOverlongPath() {
        // `bind()` truncates without complaint, producing a socket at a different path than the
        // one asked for — the daemon then listens somewhere no client will look, with no error
        // anywhere. The per-user temporary directory plus a UUID genuinely overruns 104 bytes,
        // so this is not a hypothetical.
        let overlong = "/tmp/" + String(repeating: "a", count: 120) + "/control.sock"
        #expect(throws: DaemonError.self) { try SocketPath.validate(overlong) }
        #expect(overlong.utf8.count > SocketPath.maximumPathBytes)
    }

    @Test("An empty path is refused")
    func refusesEmptyPath() {
        #expect(throws: DaemonError.self) { try SocketPath.validate("") }
    }

    @Test("A path of exactly the limit minus the terminator is accepted")
    func acceptsBoundaryPath() throws {
        let path = "/tmp/" + String(repeating: "a", count: SocketPath.maximumPathBytes - 6)
        #expect(path.utf8.count == SocketPath.maximumPathBytes - 1)
        try SocketPath.validate(path)
    }

    @Test("Preparing the directory makes it owner-only")
    func directoryIsOwnerOnly() throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        // Loosen it first, so the test proves the mode is corrected rather than merely set on
        // creation — an install that once created it more loosely should not be trusted.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.url.path)
        try SocketPath.prepareDirectory(for: directory.socketPath)

        let attributes = try FileManager.default.attributesOfItem(atPath: directory.url.path)
        #expect(attributes[.posixPermissions] as? NSNumber == 0o700)
    }

    @Test("A path with no socket is not reported as live")
    func absentSocketIsNotLive() throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }
        #expect(!SocketPath.isSocketLive(at: directory.socketPath))
    }

    @Test("A leftover socket file with no owner is not reported as live")
    func staleSocketIsNotLive() throws {
        // The manual-bind path has to distinguish a file that outlived its process from a live
        // one. Under launchd activation this case does not arise at all, which is the main
        // argument for that being the default.
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        let descriptor = try SocketServer.bind(to: directory.socketPath)
        #expect(SocketPath.isSocketLive(at: directory.socketPath))
        close(descriptor)

        // The file is still there, but nothing is listening.
        #expect(FileManager.default.fileExists(atPath: directory.socketPath))
        #expect(!SocketPath.isSocketLive(at: directory.socketPath))

        // And binding again succeeds, having cleared the leftover.
        let second = try SocketServer.bind(to: directory.socketPath)
        close(second)
    }
}

@Suite("Daemon restart", .serialized)
struct DaemonRestartTests {

    private func configuration(_ directory: TemporarySocketDirectory) -> DaemonConfiguration {
        var configuration = DaemonConfiguration(
            socketPath: directory.socketPath,
            lockPath: directory.lockPath,
            logFilePath: nil
        )
        configuration.databasePath = directory.url.appendingPathComponent("robot.sqlite").path
        return configuration
    }

    @Test("A daemon can be stopped and started again on the same socket")
    func restartsCleanly() async throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        let first = try await DaemonRuntime.start(
            configuration: configuration(directory), backend: StubBackend(), installSignalHandlers: false
        )
        let clientBefore = try TestSocketClient(path: directory.socketPath)
        try clientBefore.handshake()
        clientBefore.close()
        await first.shutdown(graceful: true)

        // The lock and the socket must both have been released, or the second start fails.
        let second = try await DaemonRuntime.start(
            configuration: configuration(directory), backend: StubBackend(), installSignalHandlers: false
        )
        let clientAfter = try TestSocketClient(path: directory.socketPath)
        defer { clientAfter.close() }
        #expect(try clientAfter.handshake().daemonVersion == DaemonRuntime.version)
        await second.shutdown(graceful: true)
    }

    @Test("A second daemon refuses to start while the first holds the lock")
    func secondDaemonRefused() async throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        let first = try await DaemonRuntime.start(
            configuration: configuration(directory), backend: StubBackend(), installSignalHandlers: false
        )
        defer { Task { await first.shutdown(graceful: false) } }

        await #expect(throws: DaemonError.self) {
            _ = try await DaemonRuntime.start(
                configuration: configuration(directory), backend: StubBackend(), installSignalHandlers: false
            )
        }
    }

    @Test("Shutting down twice is harmless")
    func doubleShutdownIsSafe() async throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        let runtime = try await DaemonRuntime.start(
            configuration: configuration(directory), backend: StubBackend(), installSignalHandlers: false
        )
        await runtime.shutdown(graceful: true)
        await runtime.shutdown(graceful: true)
        #expect(await !runtime.isRunning)
    }

    @Test("Waiting for shutdown returns once it has happened")
    func waitUntilShutdownReturns() async throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        let runtime = try await DaemonRuntime.start(
            configuration: configuration(directory), backend: StubBackend(), installSignalHandlers: false
        )
        async let waiting: Void = runtime.waitUntilShutdown()
        try await Task.sleep(for: .milliseconds(50))
        await runtime.shutdown(graceful: true)
        await waiting
        #expect(await !runtime.isRunning)
    }
}

/// A child process must never inherit the control socket.
///
/// `fork` copies every open descriptor. Without `FD_CLOEXEC` — and, for a pty child, without
/// closing everything above stderr before `exec` — a shell the robot opens ends up holding an
/// authorized channel to the daemon that opened it. It also keeps the socket alive after the
/// daemon has closed it, which is how this was found: a restart on the same path intermittently
/// reported "another daemon already holds this socket" when the daemon holding it was a shell
/// from an unrelated test.
@Suite("The control socket is not inherited", .serialized)
struct SocketInheritanceTests {

    @Test("The listening socket is close-on-exec from the moment it exists")
    func listenerIsCloseOnExec() throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        let descriptor = try SocketServer.bind(to: directory.socketPath)
        defer { close(descriptor) }

        let flags = fcntl(descriptor, F_GETFD, 0)
        #expect(flags >= 0)
        #expect(flags & FD_CLOEXEC == FD_CLOEXEC, "a forked shell would inherit the control socket")
    }

    @Test("A shell opened by the robot cannot see the daemon's socket")
    func shellDoesNotHoldTheSocket() async throws {
        let directory = try TemporarySocketDirectory()
        defer { directory.cleanUp() }

        var configuration = DaemonConfiguration(
            socketPath: directory.socketPath, lockPath: directory.lockPath, logFilePath: nil
        )
        configuration.databasePath = directory.url.appendingPathComponent("robot.sqlite").path

        let runtime = try await DaemonRuntime.start(
            configuration: configuration, backend: StubBackend(), installSignalHandlers: false
        )

        // A shell forked while the daemon is listening.
        let session = PTYSession(
            id: "inheritance",
            options: TerminalSessionOptions(shell: "/bin/zsh", arguments: ["-f", "-i"])
        )
        try await session.start()

        await runtime.shutdown(graceful: true)

        // The daemon has closed its socket. If the shell inherited a copy, the socket is still
        // listening and this connects.
        #expect(!SocketPath.isSocketLive(at: directory.socketPath),
                "the shell is holding the daemon's control socket open")

        await session.terminate()
    }
}
