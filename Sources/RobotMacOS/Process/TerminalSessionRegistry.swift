import Foundation
import RobotKit

/// The open shells, by name.
///
/// Bounded and self-reaping. A forgotten session is a live shell holding a process, a pty and
/// whatever the last command left running, so sessions expire on idleness rather than
/// accumulating until something notices.
public actor TerminalSessionRegistry {

    public struct Configuration: Sendable {
        /// How many sessions may exist at once.
        public var maximumSessions: Int
        /// How often to look for expired ones.
        public var reapInterval: Duration

        public init(maximumSessions: Int = 8, reapInterval: Duration = .seconds(30)) {
            self.maximumSessions = max(1, maximumSessions)
            self.reapInterval = reapInterval
        }
    }

    private var sessions: [TerminalSessionID: PTYSession] = [:]
    private let configuration: Configuration
    private let logger: RobotLogger
    private let baseEnvironment: [String: String]
    private var reaper: Task<Void, Never>?

    public init(
        configuration: Configuration = Configuration(),
        logger: RobotLogger = .disabled,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.configuration = configuration
        self.logger = logger
        self.baseEnvironment = baseEnvironment
    }

    public func start() {
        guard reaper == nil else { return }
        reaper = Task { [weak self, interval = configuration.reapInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                await self?.reap()
            }
        }
    }

    public func stop() async {
        reaper?.cancel()
        reaper = nil
        for session in sessions.values { await session.terminate() }
        sessions.removeAll()
    }

    // MARK: - Sessions

    /// Open a session, or return the existing one under that name.
    ///
    /// Idempotent on purpose: a skill that says "open a shell called build and run make" should
    /// work the second time it runs, and re-opening should not silently discard the shell the
    /// first run left behind.
    @discardableResult
    public func open(
        _ id: TerminalSessionID,
        options: TerminalSessionOptions = TerminalSessionOptions()
    ) async throws -> TerminalSessionInfo {
        if let existing = sessions[id] {
            if await !existing.hasEnded() { return await existing.info() }
            sessions[id] = nil
        }

        guard sessions.count < configuration.maximumSessions else {
            throw RobotError.invalidArgument(
                "too many terminal sessions open (\(configuration.maximumSessions)); close one first"
            )
        }

        let session = PTYSession(id: id, options: options, logger: logger, baseEnvironment: baseEnvironment)
        try await session.start()
        // Wait for the shell to finish starting before calling the session open.
        //
        // A login shell sources rc files and prints a prompt — which on a real machine takes
        // about a second — and anything written before that lands in the pty's input buffer and
        // is executed after the caller has stopped listening. "Opened" has to mean "ready to be
        // typed into", or the first command of every session silently produces nothing.
        //
        // The first wait is for it to say anything at all: a shell that has not started yet is
        // trivially quiet, which is exactly the trap.
        await session.waitForOutput(after: 0, timeout: .seconds(10))
        await session.waitForQuiet(quiet: .milliseconds(250), timeout: .seconds(10))
        sessions[id] = session
        return await session.info()
    }

    public func session(_ id: TerminalSessionID) throws -> PTYSession {
        guard let session = sessions[id] else {
            throw RobotError.invalidArgument("no terminal session named \(id)")
        }
        return session
    }

    public func write(_ id: TerminalSessionID, text: String, submit: Bool) async throws {
        try await session(id).write(text, submit: submit)
    }

    public func signal(_ id: TerminalSessionID, _ signal: TerminalSignal) async throws {
        try await session(id).send(signal)
    }

    public func read(_ id: TerminalSessionID, since cursor: Int? = nil) async throws -> TerminalOutput {
        try await session(id).read(since: cursor)
    }

    /// Write, then wait for the session to stop producing output, then read what it produced.
    ///
    /// The shape almost every caller actually wants, and the one place the read-cursor bookkeeping
    /// is easy to get right: the cursor is taken *before* the write, so nothing that the command
    /// produced can be missed.
    public func writeAndCollect(
        _ id: TerminalSessionID,
        text: String,
        submit: Bool = true,
        quiet: Duration = .milliseconds(400),
        timeout: Duration = .seconds(30)
    ) async throws -> TerminalOutput {
        let target = try session(id)
        let before = await target.info().outputCursor
        try await target.write(text, submit: submit)
        // Something, then silence. Waiting only for silence would answer before the shell had
        // even echoed the line.
        await target.waitForOutput(after: before, timeout: timeout)
        let settled = await target.waitForQuiet(quiet: quiet, timeout: timeout)
        var output = await target.read(since: before)

        // Drop the terminal's echo of what we just typed.
        //
        // It is not output, it is our own input coming back — and on a shell with syntax
        // highlighting it comes back *rewritten*, redrawn character by character with cursor
        // moves, which no renderer flattens back to exactly what was sent. Since the caller knows
        // precisely what it wrote, the honest thing is to remove it rather than to return a
        // mangled copy of it and call that output.
        if submit {
            output.text = Self.strippingEcho(of: text, from: output.text)
        }

        if !settled {
            // Said plainly rather than implied by a short read: a caller parsing a build log
            // needs to know it is looking at the middle of one.
            logger.notice("terminal", "still producing output when the wait ended", [
                "session": id.rawValue,
            ])
        }
        output.truncated = output.truncated || !settled
        return output
    }

    /// Remove the leading echo of `input` from a transcript.
    ///
    /// The echo may span several lines when the input is longer than the terminal is wide, so
    /// this consumes lines until it has accounted for the input's length rather than assuming
    /// one. Nothing is removed if the transcript does not begin with something echo-shaped.
    static func strippingEcho(of input: String, from transcript: String) -> String {
        guard !input.isEmpty else { return transcript }
        var lines = transcript.components(separatedBy: "\n")
        var consumed = 0
        var dropped = 0
        while dropped < lines.count, consumed < input.count {
            consumed += lines[dropped].count
            dropped += 1
        }
        guard dropped > 0, consumed >= input.count - 1 else { return transcript }
        lines.removeFirst(dropped)
        return lines.joined(separator: "\n")
    }

    public func close(_ id: TerminalSessionID) async throws {
        guard let session = sessions.removeValue(forKey: id) else {
            throw RobotError.invalidArgument("no terminal session named \(id)")
        }
        await session.terminate()
    }

    public func list() async -> [TerminalSessionInfo] {
        var infos: [TerminalSessionInfo] = []
        for session in sessions.values {
            infos.append(await session.info())
        }
        return infos.sorted { $0.startedAt < $1.startedAt }
    }

    public func count() -> Int { sessions.count }

    // MARK: - Reaping

    private func reap() async {
        for (id, session) in sessions {
            let ended = await session.hasEnded()
            let idle = await session.isIdle(longerThan: session.options.idleTimeoutSeconds)
            guard ended || (session.options.idleTimeoutSeconds > 0 && idle) else { continue }
            logger.notice("terminal", "closing session", [
                "session": id.rawValue, "reason": ended ? "shell exited" : "idle",
            ])
            await session.terminate()
            sessions[id] = nil
        }
    }
}
