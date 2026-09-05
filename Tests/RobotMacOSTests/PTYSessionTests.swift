import Foundation
import Testing
@testable import RobotKit
@testable import RobotMacOS

/// A real shell, on a real pseudo-terminal.
///
/// Nothing here is mocked, because there is nothing worth mocking: the whole point of a pty is
/// the behaviour a pipe does not have. A fake would agree with whatever this file asserted and
/// prove nothing about `forkpty`, job control, or what `zsh` does when it is hung up on.
///
/// Serialized: each case forks a shell, and a dozen at once measures the machine.
@Suite("Persistent shell sessions", .serialized)
struct PTYSessionTests {

    private func options(_ extra: (inout TerminalSessionOptions) -> Void = { _ in }) -> TerminalSessionOptions {
        // `-f` skips the user's rc files: this must test the robot, not whatever is in somebody's
        // .zshrc. `-i` keeps it interactive so job control and the prompt behave normally.
        var value = TerminalSessionOptions(shell: "/bin/zsh", arguments: ["-f", "-i"])
        extra(&value)
        return value
    }

    /// Wait for the session's accumulated output to contain `needle`.
    private func expect(
        _ session: PTYSession,
        contains needle: String,
        within timeout: Duration = .seconds(10)
    ) async -> String {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let text = await session.read(since: 0).text
            if text.contains(needle) { return text }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return await session.read(since: 0).text
    }

    @Test("A command runs and its output comes back")
    func runsACommand() async throws {
        let session = PTYSession(id: "test-basic", options: options())
        try await session.start()
        defer { Task { await session.terminate() } }

        try await session.write("echo hello-from-the-robot", submit: true)
        let text = await expect(session, contains: "hello-from-the-robot")
        #expect(text.contains("hello-from-the-robot"))

        await session.terminate()
        #expect(await session.hasEnded())
    }

    @Test("State survives between commands — which is the entire reason this exists")
    func stateSurvivesBetweenCommands() async throws {
        let session = PTYSession(id: "test-state", options: options())
        try await session.start()
        defer { Task { await session.terminate() } }

        // A one-shot `runCommand` cannot express this: each command would be its own process,
        // and the variable and the directory would not survive the first one.
        try await session.write("cd /tmp && MARKER=persisted", submit: true)
        _ = await session.waitForQuiet(quiet: .milliseconds(300), timeout: .seconds(5))
        try await session.write("echo \"$MARKER in $PWD\"", submit: true)

        let text = await expect(session, contains: "persisted in")
        #expect(text.contains("persisted in /tmp") || text.contains("persisted in /private/tmp"),
                "expected the variable and the directory to survive; got:\n\(text)")
    }

    @Test("The shell knows it is on a terminal")
    func isATerminal() async throws {
        // The difference between this and a pipe. Every interactive program branches on it.
        let session = PTYSession(id: "test-tty", options: options())
        try await session.start()
        defer { Task { await session.terminate() } }

        try await session.write("test -t 0 && echo IS-A-TTY || echo NOT-A-TTY", submit: true)
        let text = await expect(session, contains: "-A-TTY")
        #expect(text.contains("IS-A-TTY"), "a pty that is not a tty is a pipe with extra steps:\n\(text)")
    }

    @Test("An interrupt stops a running command without killing the shell")
    func interruptStopsTheCommandNotTheShell() async throws {
        let session = PTYSession(id: "test-interrupt", options: options())
        try await session.start()
        defer { Task { await session.terminate() } }

        // The quotes matter: a terminal echoes what is typed, so a plain marker would appear in
        // the output whether or not the command ever ran. Written this way, the echo shows
        // `INT'ERRUPTED'` and only an actual execution produces `INTERRUPTED`.
        try await session.write("sleep 30; echo INT'ERRUPTED'", submit: true)
        try await Task.sleep(for: .milliseconds(400))
        try await session.send(.interrupt)

        try await Task.sleep(for: .milliseconds(400))
        try await session.write("echo STILL-ALIVE", submit: true)

        let text = await expect(session, contains: "STILL-ALIVE")
        #expect(text.contains("STILL-ALIVE"), "the shell should have survived the interrupt:\n\(text)")
        #expect(!text.contains("INTERRUPTED"), "the interrupted command carried on:\n\(text)")
        #expect(!(await session.hasEnded()))
    }

    @Test("Reading is incremental: a cursor returns only what is new")
    func cursorReturnsOnlyNewOutput() async throws {
        let session = PTYSession(id: "test-cursor", options: options())
        try await session.start()
        defer { Task { await session.terminate() } }

        try await session.write("echo first-line", submit: true)
        _ = await expect(session, contains: "first-line")
        let cursor = await session.read().cursor

        try await session.write("echo second-line", submit: true)
        _ = await expect(session, contains: "second-line")

        let delta = await session.read(since: cursor)
        #expect(delta.text.contains("second-line"))
        #expect(!delta.text.contains("first-line"), "the cursor did not advance:\n\(delta.text)")
    }

    @Test("Output beyond the scrollback is dropped, and the drop is reported")
    func scrollbackOverflowIsReported() async throws {
        // Silently returning a hole is worse than saying there is one: a caller parsing a build
        // log needs to know it is looking at the tail.
        let session = PTYSession(id: "test-scrollback", options: options { $0.scrollbackBytes = 4096 })
        try await session.start()
        defer { Task { await session.terminate() } }

        try await session.write("for i in $(seq 1 2000); do echo line-$i-padding-padding; done", submit: true)
        _ = await session.waitForQuiet(quiet: .milliseconds(500), timeout: .seconds(20))

        let output = await session.read(since: 0)
        #expect(output.truncated, "4KB of scrollback should not have held 2000 lines")
        #expect(output.text.contains("line-2000"), "the newest output should survive, not the oldest")
    }

    @Test("A session that ends is reported as ended, with its exit status")
    func exitIsObserved() async throws {
        let session = PTYSession(id: "test-exit", options: options())
        try await session.start()

        try await session.write("exit 3", submit: true)
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline, await !session.hasEnded() {
            try await Task.sleep(for: .milliseconds(40))
        }

        #expect(await session.hasEnded())
        #expect(await session.read().ended)
        #expect(await session.info().exitStatus == 3)
    }

    @Test("Writing to a session that has ended is an error, not a silent no-op")
    func writeAfterEndFails() async throws {
        let session = PTYSession(id: "test-write-after-end", options: options())
        try await session.start()
        await session.terminate()

        await #expect(throws: RobotError.self) {
            try await session.write("echo nope", submit: true)
        }
    }
}

@Suite("The session registry", .serialized)
struct TerminalSessionRegistryTests {

    private var options: TerminalSessionOptions {
        TerminalSessionOptions(shell: "/bin/zsh", arguments: ["-f", "-i"])
    }

    @Test("Write-and-collect returns exactly what the command produced")
    func writeAndCollect() async throws {
        let registry = TerminalSessionRegistry()
        defer { Task { await registry.stop() } }

        _ = try await registry.open("collect", options: options)
        // The banner and prompt from opening the shell must not appear in the answer: the
        // cursor is taken before the write, not after the shell started.
        _ = try await registry.writeAndCollect("collect", text: "true", timeout: .seconds(10))

        let output = try await registry.writeAndCollect(
            "collect", text: "echo collected-output", timeout: .seconds(10)
        )
        #expect(output.text.contains("collected-output"))
    }

    @Test("Opening a name that is already open returns the same session")
    func openIsIdempotent() async throws {
        // A skill that opens "build" and runs make must work the second time it runs, and must
        // not silently discard the shell the first run left behind.
        let registry = TerminalSessionRegistry()
        defer { Task { await registry.stop() } }

        let first = try await registry.open("build", options: options)
        let second = try await registry.open("build", options: options)
        #expect(first.processIdentifier == second.processIdentifier)
        #expect(await registry.count() == 1)
    }

    @Test("The session limit is enforced")
    func sessionLimit() async throws {
        let registry = TerminalSessionRegistry(configuration: .init(maximumSessions: 2))
        defer { Task { await registry.stop() } }

        _ = try await registry.open("one", options: options)
        _ = try await registry.open("two", options: options)
        await #expect(throws: RobotError.self) {
            _ = try await registry.open("three", options: self.options)
        }
    }

    @Test("Reading or writing an unknown session is an error")
    func unknownSessionIsAnError() async throws {
        let registry = TerminalSessionRegistry()
        defer { Task { await registry.stop() } }

        await #expect(throws: RobotError.self) {
            _ = try await registry.read("never-opened")
        }
        await #expect(throws: RobotError.self) {
            try await registry.write("never-opened", text: "x", submit: true)
        }
    }

    @Test("Closing terminates the shell")
    func closingTerminates() async throws {
        let registry = TerminalSessionRegistry()
        defer { Task { await registry.stop() } }

        let info = try await registry.open("closing", options: options)
        try await registry.close("closing")
        #expect(await registry.count() == 0)

        // The process is genuinely gone, not merely forgotten by the registry.
        let alive = kill(info.processIdentifier, 0) == 0
        #expect(!alive, "pid \(info.processIdentifier) is still running after close")
    }
}

@Suite("Echo stripping")
struct TerminalEchoTests {
    @Test("The echoed command is removed, and only the echo")
    func stripsOneEchoedLine() {
        let stripped = TerminalSessionRegistry.strippingEcho(
            of: "echo hello", from: "echo hello\nhello\nprompt %"
        )
        #expect(stripped == "hello\nprompt %")
    }

    @Test("An echo that wrapped over several lines is removed whole")
    func stripsWrappedEcho() {
        // A line longer than the terminal is wide comes back as several lines of echo. Removing
        // one of them would leave the rest looking like output.
        let input = String(repeating: "x", count: 30)
        let transcript = String(repeating: "x", count: 20) + "\n" + String(repeating: "x", count: 10)
            + "\nreal output"
        #expect(TerminalSessionRegistry.strippingEcho(of: input, from: transcript) == "real output")
    }

    @Test("A transcript that does not start with the echo is left alone")
    func leavesUnrelatedTranscripts() {
        #expect(TerminalSessionRegistry.strippingEcho(of: "echo hello", from: "") == "")
        #expect(TerminalSessionRegistry.strippingEcho(of: "", from: "output") == "output")
    }
}
