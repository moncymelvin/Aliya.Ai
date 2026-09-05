import Foundation
import RobotKit

/// The outcome of running a child process.
public struct ProcessResult: Sendable, Codable, Hashable {
    public var command: String
    public var exitCode: Int32
    public var standardOutput: String
    public var standardError: String
    public var duration: TimeInterval
    public var timedOut: Bool

    public var succeeded: Bool { exitCode == 0 && !timedOut }

    public init(
        command: String,
        exitCode: Int32,
        standardOutput: String,
        standardError: String,
        duration: TimeInterval,
        timedOut: Bool
    ) {
        self.command = command
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.duration = duration
        self.timedOut = timedOut
    }
}

/// Runs child processes with async/await, a timeout, and no deadlocks.
///
/// Two failure modes this exists to avoid, both of which are easy to hit with a naive `Process`
/// wrapper and both of which hang the robot rather than failing it:
///
///  1. **Pipe deadlock.** A process writing more than the ~64 KB pipe buffer blocks forever if
///     the parent waits for exit before reading. Both pipes are drained concurrently here,
///     while the process runs.
///  2. **No timeout.** A build that never finishes, or a command waiting on stdin that will
///     never arrive, would hang the task tree indefinitely. Every run has a deadline, and
///     hitting it terminates the process rather than abandoning it.
public struct ProcessRunner: Sendable {
    private let logger: RobotLogger
    /// What a child inherits before the command's own policy and overrides are applied.
    ///
    /// Captured once at construction rather than read from `ProcessInfo` at each launch. Reading
    /// process-global state from deep inside a component makes the behaviour that matters here —
    /// *which* variables reach a child — impossible to test without `setenv`, and `setenv` races
    /// every concurrent reader of `environ` in the process. That race is a segfault, not a flake.
    private let baseEnvironment: [String: String]

    public init(
        logger: RobotLogger = .disabled,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.logger = logger
        self.baseEnvironment = baseEnvironment
    }

    public func run(_ command: ShellCommand) async throws -> ProcessResult {
        let started = Date()
        let description = command.describedText

        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments

        if let workingDirectory = command.workingDirectory {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: workingDirectory, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw RobotError.invalidArgument("working directory does not exist: \(workingDirectory)")
            }
            process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
        }

        // Always set explicitly, never inherited by default.
        //
        // Foundation's `Process` hands the parent's whole environment to the child unless told
        // otherwise, which on a developer's machine means every command the robot runs receives
        // the user's API tokens. What a command needs, it is given by name. See
        // `EnvironmentPolicy` for what this does and does not protect against.
        var environment = command.environmentPolicy.sanitized(baseEnvironment)
        for (key, value) in command.environment { environment[key] = value }
        process.environment = environment

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        // Never inherit stdin. A command that decides to prompt would otherwise consume the
        // parent's input — the CLI's own terminal — and hang there.
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw RobotError.processFailed(
                command: description,
                exitCode: -1,
                stderr: "failed to launch: \(error.localizedDescription)"
            )
        }

        logger.debug("process", "launched", ["command": description, "pid": "\(process.processIdentifier)"])

        // Drain both pipes concurrently with the process running, then wait for exit. Reading
        // to end-of-file is itself the completion signal: the pipes close when the child dies.
        async let stdoutData = readToEnd(outputPipe.fileHandleForReading)
        async let stderrData = readToEnd(errorPipe.fileHandleForReading)

        let timedOut = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await waitForExit(process)
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(command.timeout))
                return true
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }

        if timedOut, process.isRunning {
            logger.warning("process", "timed out, terminating", [
                "command": description,
                "timeout": "\(command.timeout)",
            ])
            process.terminate()
            // SIGTERM is a request. Give it a moment, then insist.
            try? await Task.sleep(for: .milliseconds(500))
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }

        let output = String(data: await stdoutData, encoding: .utf8) ?? ""
        let errorOutput = String(data: await stderrData, encoding: .utf8) ?? ""
        let duration = Date().timeIntervalSince(started)

        let result = ProcessResult(
            command: description,
            exitCode: process.isRunning ? -1 : process.terminationStatus,
            standardOutput: output,
            standardError: errorOutput,
            duration: duration,
            timedOut: timedOut
        )

        logger.debug("process", "finished", [
            "command": description,
            "exit": "\(result.exitCode)",
            "ms": String(format: "%.0f", duration * 1000),
            "timedOut": "\(timedOut)",
        ])

        return result
    }

    /// Run and throw unless the command exits zero.
    @discardableResult
    public func runExpectingSuccess(_ command: ShellCommand) async throws -> ProcessResult {
        let result = try await run(command)
        guard result.succeeded else {
            throw RobotError.processFailed(
                command: result.command,
                exitCode: result.exitCode,
                stderr: result.timedOut
                    ? "timed out after \(command.timeout)s"
                    : (result.standardError.isEmpty ? result.standardOutput : result.standardError)
            )
        }
        return result
    }

    /// Locate an executable using the caller's `PATH`.
    public static func which(_ executable: String) -> String? {
        if executable.hasPrefix("/") {
            return FileManager.default.isExecutableFile(atPath: executable) ? executable : nil
        }
        let path = ProcessInfo.processInfo.environment["PATH"]
            ?? "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        for directory in path.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(executable).path
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
}

/// Read a file handle to EOF off the calling task's thread.
private func readToEnd(_ handle: FileHandle) async -> Data {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            let data = (try? handle.readToEnd()) ?? Data()
            try? handle.close()
            continuation.resume(returning: data)
        }
    }
}

/// Await process exit without blocking a cooperative-pool thread.
///
/// `Process.waitUntilExit()` blocks its thread; calling it directly from an async context can
/// starve the concurrency pool. `terminationHandler` is the non-blocking equivalent.
private func waitForExit(_ process: Process) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let box = ResumeOnce(continuation)
        process.terminationHandler = { _ in box.resume() }
        // The process may already have exited before the handler was installed.
        if !process.isRunning { box.resume() }
    }
}

/// Guards a continuation against the race between `terminationHandler` firing and the
/// already-exited check. Resuming a continuation twice is a crash, not a warning.
private final class ResumeOnce: @unchecked Sendable {
    private var continuation: CheckedContinuation<Void, Never>?
    private let lock = NSLock()

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func resume() {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}
