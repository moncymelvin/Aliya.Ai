import Darwin
import Foundation
import RobotKit

/// A shell running on a real pseudo-terminal.
///
/// Not `Process` with pipes. A pipe is not a terminal: `isatty` is false, so the shell disables
/// job control, programs switch to block buffering, `ssh` refuses to prompt, and anything with a
/// progress bar or a pager behaves differently from what a person would see. A pty is what makes
/// an interactive session actually interactive, and interactive sessions are the entire reason
/// this type exists rather than another call to `ProcessRunner`.
///
/// An actor around a file descriptor and a child process. The read loop runs on a dispatch
/// source rather than a thread, because a blocking `read` per session would cost a thread per
/// session and there is no upper bound on sessions a person might open.
public actor PTYSession {

    public let id: TerminalSessionID
    public let options: TerminalSessionOptions
    public nonisolated let startedAt: Date

    private let logger: RobotLogger
    /// What the shell inherits before the options' policy and overrides are applied. Captured at
    /// construction — see `ProcessRunner.baseEnvironment` for why it is not read at launch.
    private let baseEnvironment: [String: String]
    private var masterDescriptor: Int32 = -1
    private var childPID: pid_t = -1
    private var readSource: DispatchSourceRead?

    /// Everything the session has produced, oldest first, capped at `scrollbackBytes`.
    private var scrollback = Data()
    /// Bytes dropped off the front of `scrollback` because it was full.
    private var droppedBytes = 0
    /// Total bytes ever produced. The read cursor is expressed in these coordinates, so a
    /// cursor stays meaningful after a drop and the caller can be told it missed something.
    private var totalBytes = 0

    private var lastActivity: Date
    private var exitStatus: Int32?
    private var isTerminated = false
    /// Woken whenever new output arrives, so `waitForQuiet` does not poll.
    private var outputWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        id: TerminalSessionID,
        options: TerminalSessionOptions = TerminalSessionOptions(),
        logger: RobotLogger = .disabled,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.id = id
        self.options = options
        self.logger = logger
        self.baseEnvironment = baseEnvironment
        self.startedAt = Date()
        self.lastActivity = Date()
    }

    // MARK: - Lifecycle

    /// Fork a shell onto a new pty.
    ///
    /// `forkpty` rather than `posix_spawn`: the child needs the slave side as its controlling
    /// terminal, which is what makes it a session leader and gives it job control.
    public func start() throws {
        guard childPID < 0 else { return }

        // Everything the child will need is built **here**, before the fork.
        //
        // After `fork()` in a multi-threaded process, only async-signal-safe functions are
        // defined. `setenv`, `strdup`, anything that allocates, and every Swift construct that
        // might — a dictionary iteration, a `withCString` — can take a lock another thread was
        // holding at the moment of the fork, and the child then deadlocks forever, before
        // `exec`, with no output and no exit. That is not theoretical: it is what this code did,
        // intermittently, and it looked like "the shell produced nothing".
        //
        // So the parent does the allocating and the child does nothing but `chdir`, `close` and
        // `execve`.
        let arguments = ([options.shell] + options.arguments).map { strdup($0) }
        var argv: [UnsafeMutablePointer<CChar>?] = arguments + [nil]

        // Sanitized, not inherited wholesale. See `EnvironmentPolicy` — including what this
        // does *not* protect against for a login shell that sources the user's own profile.
        var environment = options.environmentPolicy.sanitized(baseEnvironment)
        for (key, value) in options.environment { environment[key] = value }
        // A terminal type the shell recognises, without the capabilities that would fill the
        // scrollback with cursor-positioning noise it cannot use.
        environment["TERM"] = environment["TERM"] ?? "xterm-256color"
        let environmentStrings = environment.map { strdup("\($0.key)=\($0.value)") }
        var envp: [UnsafeMutablePointer<CChar>?] = environmentStrings + [nil]

        let shellPath = strdup(options.shell)
        let directoryPath = options.workingDirectory.map { strdup($0) } ?? nil
        let descriptorLimit = min(getdtablesize(), 4096)

        defer {
            for pointer in arguments { free(pointer) }
            for pointer in environmentStrings { free(pointer) }
            free(shellPath)
            if let directoryPath { free(directoryPath) }
        }

        var size = winsize(
            ws_row: UInt16(options.rows), ws_col: UInt16(options.columns),
            ws_xpixel: 0, ws_ypixel: 0
        )
        var master: Int32 = -1
        let pid = forkpty(&master, nil, nil, &size)

        guard pid >= 0 else {
            throw RobotError.internalError("forkpty failed: \(String(cString: strerror(errno)))")
        }

        if pid == 0 {
            // --- Child. Async-signal-safe calls only, and then exec.
            if let directoryPath { _ = chdir(directoryPath) }

            // Close everything above stdin/stdout/stderr before handing the process to the shell.
            //
            // `fork` duplicates *every* open descriptor, so without this the shell — and every
            // command a person runs in it — inherits the daemon's control socket, its log file
            // and its database. A shell holding an open descriptor to the socket that authorizes
            // the robot is a hole; it also keeps that socket alive after the daemon has closed
            // it. `forkpty` has already wired 0, 1 and 2 to the pty, so everything above is ours
            // and none of it belongs here.
            var descriptor = Int32(3)
            while descriptor < descriptorLimit {
                _ = Darwin.close(descriptor)
                descriptor += 1
            }

            execve(shellPath, &argv, &envp)
            // Only reached if execve failed. `_exit`, not `exit`: atexit handlers belong to the
            // parent, and running them here would flush the parent's buffers a second time.
            _exit(127)
        }

        // --- Parent
        childPID = pid
        masterDescriptor = master

        // Non-blocking, so the read source drains without ever parking a thread.
        let flags = fcntl(master, F_GETFL, 0)
        _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
        // And not inherited by anything this process spawns later.
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)

        startReading()
        logger.info("terminal", "session opened", [
            "session": id.rawValue, "shell": options.shell, "pid": "\(pid)",
        ])
    }

    private func startReading() {
        let source = DispatchSource.makeReadSource(
            fileDescriptor: masterDescriptor,
            queue: DispatchQueue(label: "com.airobot.pty.\(id.rawValue)")
        )
        source.setEventHandler { [weak self, descriptor = masterDescriptor] in
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            guard count > 0 else {
                // A read of 0, or EIO, usually means the slave side is gone — but not always,
                // and not immediately: there is a window around the child's `exec` where the
                // master can report either while the shell is very much alive. Declaring the
                // session dead on that evidence alone closed sessions that had just opened.
                //
                // The child process is the authority on whether the child is still there, so
                // ask it rather than inferring from a descriptor.
                if count == 0 || (count < 0 && errno != EAGAIN && errno != EINTR) {
                    Task { await self?.endIfChildExited() }
                }
                return
            }
            let data = Data(buffer[0..<count])
            Task { await self?.appendOutput(data) }
        }
        source.resume()
        readSource = source
    }

    private func appendOutput(_ data: Data) {
        scrollback.append(data)
        totalBytes += data.count
        lastActivity = Date()

        if scrollback.count > options.scrollbackBytes {
            let excess = scrollback.count - options.scrollbackBytes
            scrollback.removeFirst(excess)
            droppedBytes += excess
        }
        wakeOutputWaiters()
    }

    /// End the session only if the shell really has exited.
    private func endIfChildExited() {
        guard !isTerminated, childPID > 0 else { return }
        var status: Int32 = 0
        let reaped = waitpid(childPID, &status, WNOHANG)
        if reaped == childPID {
            exitStatus = (status & 0x7F) == 0 ? (status >> 8) & 0xFF : -(status & 0x7F)
            childEnded()
            return
        }
        if reaped < 0, errno == ECHILD {
            // Already reaped elsewhere; the process is gone either way.
            childEnded()
        }
        // Otherwise the shell is still running and the read hiccuped. Nothing to do.
    }

    private func childEnded() {
        guard !isTerminated else { return }
        isTerminated = true
        readSource?.cancel()
        readSource = nil

        var status: Int32 = 0
        if childPID > 0, waitpid(childPID, &status, WNOHANG) == childPID {
            exitStatus = (status & 0x7F) == 0 ? (status >> 8) & 0xFF : -(status & 0x7F)
        }
        if masterDescriptor >= 0 {
            Darwin.close(masterDescriptor)
            masterDescriptor = -1
        }
        logger.info("terminal", "session ended", [
            "session": id.rawValue, "exit": exitStatus.map(String.init) ?? "unknown",
        ])
        wakeOutputWaiters()
    }

    /// Close the session: SIGHUP, a grace period, then SIGKILL.
    ///
    /// The grace period matters — a shell that is hung up on gets to run its `zshexit`, flush,
    /// and reap its own children, and killing it outright orphans whatever it started.
    public func terminate(graceSeconds: Double = 1.0) async {
        guard !isTerminated, childPID > 0 else {
            childEnded()
            return
        }
        kill(childPID, SIGHUP)

        let deadline = ContinuousClock.now + .milliseconds(Int(graceSeconds * 1000))
        while ContinuousClock.now < deadline {
            var status: Int32 = 0
            if waitpid(childPID, &status, WNOHANG) == childPID {
                exitStatus = (status & 0x7F) == 0 ? (status >> 8) & 0xFF : -(status & 0x7F)
                childEnded()
                return
            }
            try? await Task.sleep(for: .milliseconds(20))
        }

        kill(childPID, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(childPID, &status, 0)
        exitStatus = -SIGKILL
        childEnded()
    }

    // MARK: - Writing

    public func write(_ text: String, submit: Bool) throws {
        try writeBytes(Array((submit ? text + "\n" : text).utf8))
    }

    public func send(_ signal: TerminalSignal) throws {
        try writeBytes([signal.controlCharacter])
    }

    private func writeBytes(_ bytes: [UInt8]) throws {
        guard !isTerminated, masterDescriptor >= 0 else {
            throw RobotError.invalidArgument("terminal session \(id) has ended")
        }
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { buffer -> Int in
                Darwin.write(masterDescriptor, buffer.baseAddress!.advanced(by: offset), bytes.count - offset)
            }
            if written > 0 {
                offset += written
                continue
            }
            if written < 0, errno == EAGAIN || errno == EINTR {
                // The pty buffer is full because the shell has not read yet. Yielding is correct;
                // spinning on a non-blocking descriptor is not.
                usleep(2000)
                continue
            }
            throw RobotError.internalError("write to terminal \(id) failed: \(String(cString: strerror(errno)))")
        }
        lastActivity = Date()
    }

    // MARK: - Reading

    /// Everything produced after `cursor`.
    ///
    /// The cursor counts total bytes ever produced, not a position in the buffer, so it stays
    /// meaningful after old output is dropped — and a cursor that points at dropped output comes
    /// back marked `truncated` rather than silently starting somewhere else.
    public func read(since cursor: Int? = nil) -> TerminalOutput {
        let oldest = totalBytes - scrollback.count
        let requested = cursor ?? oldest
        let truncated = requested < oldest
        let start = max(0, min(scrollback.count, requested - oldest))
        let slice = scrollback.suffix(from: scrollback.startIndex.advanced(by: start))

        // Rendered, not raw. What comes off a pty is a rendering protocol — cursor moves,
        // colour, line redraws — and a caller asking what a command printed wants the text a
        // person would see. See `TerminalTextRenderer`.
        return TerminalOutput(
            session: id,
            text: TerminalTextRenderer.plainText(from: String(decoding: slice, as: UTF8.self)),
            cursor: totalBytes,
            truncated: truncated,
            ended: isTerminated
        )
    }

    /// Wait until the session has said *something* past `cursor`, or `timeout` elapses.
    ///
    /// Needed because "quiet" and "has not started yet" look identical from outside. A shell that
    /// takes a second to source its rc files has produced nothing, which trivially satisfies any
    /// quiet window — so a session was being reported ready before it could accept input, and the
    /// first command of every session was typed into a shell that was not listening yet.
    @discardableResult
    public func waitForOutput(after cursor: Int, timeout: Duration = .seconds(10)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if totalBytes > cursor || isTerminated { return true }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [weak self] in await self?.parkUntilOutput() }
                group.addTask { try? await Task.sleep(for: .milliseconds(50)) }
                await group.next()
                group.cancelAll()
                await self.wakeOutputWaiters()
            }
        }
        return totalBytes > cursor
    }

    /// Wait until the session has produced nothing for `quiet`, or `timeout` elapses.
    ///
    /// The honest substitute for prompt detection. Matching a prompt means guessing at somebody's
    /// `PS1`, and getting it wrong means either returning half a build log or hanging. "It has
    /// stopped talking" is a weaker claim, but it is one that is actually true — and it is why
    /// `runCommand` remains the right tool whenever the work really is one command: a child
    /// process has an exit code, and a shell session has only silence.
    @discardableResult
    public func waitForQuiet(
        quiet: Duration = .milliseconds(400),
        timeout: Duration = .seconds(30)
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if isTerminated { return true }
            let sinceLast = Date().timeIntervalSince(lastActivity)
            let quietSeconds = Double(quiet.components.seconds)
                + Double(quiet.components.attoseconds) / 1e18
            if sinceLast >= quietSeconds { return true }

            let remaining = quietSeconds - sinceLast
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [weak self] in await self?.parkUntilOutput() }
                group.addTask { try? await Task.sleep(for: .milliseconds(Int(remaining * 1000) + 10)) }
                await group.next()
                group.cancelAll()
                // The parked continuation is resumed by `wakeOutputWaiters`, including from the
                // timeout path below, so nothing is left waiting forever.
                await self.wakeOutputWaiters()
            }
        }
        return false
    }

    private func parkUntilOutput() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            outputWaiters.append(continuation)
        }
    }

    private func wakeOutputWaiters() {
        let parked = outputWaiters
        outputWaiters.removeAll()
        for continuation in parked { continuation.resume() }
    }

    // MARK: - Facts

    public func info() -> TerminalSessionInfo {
        TerminalSessionInfo(
            id: id,
            shell: options.shell,
            processIdentifier: childPID,
            isRunning: !isTerminated,
            exitStatus: exitStatus,
            startedAt: startedAt,
            lastActivityAt: lastActivity,
            totalOutputBytes: totalBytes,
            outputCursor: totalBytes,
            workingDirectory: options.workingDirectory
        )
    }

    public func isIdle(longerThan seconds: Double, now: Date = Date()) -> Bool {
        now.timeIntervalSince(lastActivity) > seconds
    }

    public func hasEnded() -> Bool { isTerminated }
}
