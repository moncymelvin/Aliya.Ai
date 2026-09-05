import Foundation

/// A live shell session the robot keeps open between actions.
///
/// A one-shot `runCommand` is the right tool for most work and should stay the default: it is
/// deterministic, it has an exit code, and nothing survives it. But a great deal of real work is
/// not one-shot — `ssh`ing somewhere and then doing three things, activating a virtualenv,
/// running an interactive installer, watching a dev server's output while editing files. None of
/// that is expressible as a sequence of independent processes, because the *state* is the point.
///
/// The identity is a name, not a handle, so that a session survives a client reconnecting and
/// can be referred to in a skill.
public struct TerminalSessionID: Hashable, Sendable, Codable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// How to start a session.
public struct TerminalSessionOptions: Sendable, Hashable, Codable {
    /// Login shell by default, so the session sees the same PATH and aliases a person would.
    public var shell: String
    /// `-i -l` by default: **interactive** and login.
    ///
    /// `-i` is not optional. Without it zsh treats the pty as a script to read, executes nothing
    /// the way a person would expect, and the first command in every session silently produces
    /// no output — the terminal driver still echoes what was typed, which makes it look like it
    /// ran. Interactive is what a persistent session means.
    public var arguments: [String]
    public var workingDirectory: String?
    /// Variables to set for the session, on top of whatever the policy allows through.
    public var environment: [String: String]
    /// What the shell inherits from the robot's own environment.
    ///
    /// Credentials are not inherited by default. Note the honest limitation: a *login* shell
    /// sources the user's own profile, and if that file exports a token the token is back —
    /// sanitising the inherited copy did not remove it from the machine. What still holds in
    /// that case is redaction: the value is a registered literal, so it is removed from logs and
    /// from anything sent to a model wherever it resurfaces. See `EnvironmentPolicy`.
    public var environmentPolicy: EnvironmentPolicy
    public var columns: Int
    public var rows: Int
    /// Bytes of output kept for reading. Older output is dropped, and the drop is reported.
    public var scrollbackBytes: Int
    /// A session with nothing written to it for this long is closed.
    ///
    /// A forgotten shell is a live shell: it holds a process, a pty, and whatever the last
    /// command left behind. Sessions expire rather than accumulate.
    public var idleTimeoutSeconds: Double

    public init(
        shell: String = "/bin/zsh",
        arguments: [String] = ["-i", "-l"],
        workingDirectory: String? = nil,
        environment: [String: String] = [:],
        environmentPolicy: EnvironmentPolicy = .default,
        columns: Int = 120,
        rows: Int = 40,
        scrollbackBytes: Int = 256 * 1024,
        idleTimeoutSeconds: Double = 1800
    ) {
        self.shell = shell
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.environmentPolicy = environmentPolicy
        self.columns = max(20, columns)
        self.rows = max(5, rows)
        self.scrollbackBytes = max(4096, scrollbackBytes)
        self.idleTimeoutSeconds = max(0, idleTimeoutSeconds)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            shell: try container.decode(String.self, forKey: .shell, default: "/bin/zsh"),
            arguments: try container.decode([String].self, forKey: .arguments, default: ["-i", "-l"]),
            workingDirectory: try container.decodeIfPresent(String.self, forKey: .workingDirectory),
            environment: try container.decode([String: String].self, forKey: .environment, default: [:]),
            environmentPolicy: try container.decode(EnvironmentPolicy.self, forKey: .environmentPolicy, default: .default),
            columns: try container.decode(Int.self, forKey: .columns, default: 120),
            rows: try container.decode(Int.self, forKey: .rows, default: 40),
            scrollbackBytes: try container.decode(Int.self, forKey: .scrollbackBytes, default: 256 * 1024),
            idleTimeoutSeconds: try container.decode(Double.self, forKey: .idleTimeoutSeconds, default: 1800)
        )
    }
}

/// What a session looks like from outside.
public struct TerminalSessionInfo: Sendable, Hashable, Codable {
    public var id: TerminalSessionID
    public var shell: String
    public var processIdentifier: Int32
    public var isRunning: Bool
    public var exitStatus: Int32?
    public var startedAt: Date
    public var lastActivityAt: Date
    /// Total bytes the session has produced, including anything already dropped from scrollback.
    public var totalOutputBytes: Int
    /// Read cursor a caller can pass to `read` to get only what is new.
    public var outputCursor: Int
    public var workingDirectory: String?

    public init(
        id: TerminalSessionID,
        shell: String,
        processIdentifier: Int32,
        isRunning: Bool,
        exitStatus: Int32? = nil,
        startedAt: Date,
        lastActivityAt: Date,
        totalOutputBytes: Int = 0,
        outputCursor: Int = 0,
        workingDirectory: String? = nil
    ) {
        self.id = id
        self.shell = shell
        self.processIdentifier = processIdentifier
        self.isRunning = isRunning
        self.exitStatus = exitStatus
        self.startedAt = startedAt
        self.lastActivityAt = lastActivityAt
        self.totalOutputBytes = totalOutputBytes
        self.outputCursor = outputCursor
        self.workingDirectory = workingDirectory
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(TerminalSessionID.self, forKey: .id),
            shell: try container.decode(String.self, forKey: .shell, default: "/bin/zsh"),
            processIdentifier: try container.decode(Int32.self, forKey: .processIdentifier, default: 0),
            isRunning: try container.decode(Bool.self, forKey: .isRunning, default: false),
            exitStatus: try container.decodeIfPresent(Int32.self, forKey: .exitStatus),
            startedAt: try container.decode(Date.self, forKey: .startedAt, default: Date()),
            lastActivityAt: try container.decode(Date.self, forKey: .lastActivityAt, default: Date()),
            totalOutputBytes: try container.decode(Int.self, forKey: .totalOutputBytes, default: 0),
            outputCursor: try container.decode(Int.self, forKey: .outputCursor, default: 0),
            workingDirectory: try container.decodeIfPresent(String.self, forKey: .workingDirectory)
        )
    }
}

/// Output read from a session.
public struct TerminalOutput: Sendable, Hashable, Codable {
    public var session: TerminalSessionID
    public var text: String
    /// Pass this back to read only what arrives after it.
    public var cursor: Int
    /// True when output was produced faster than it was read and the oldest of it was dropped.
    ///
    /// Reported rather than hidden: a caller reasoning about a build log needs to know it is
    /// looking at a hole, not at the whole thing.
    public var truncated: Bool
    /// True when the shell has exited.
    public var ended: Bool

    public init(
        session: TerminalSessionID,
        text: String,
        cursor: Int,
        truncated: Bool = false,
        ended: Bool = false
    ) {
        self.session = session
        self.text = text
        self.cursor = cursor
        self.truncated = truncated
        self.ended = ended
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            session: try container.decode(TerminalSessionID.self, forKey: .session),
            text: try container.decode(String.self, forKey: .text, default: ""),
            cursor: try container.decode(Int.self, forKey: .cursor, default: 0),
            truncated: try container.decode(Bool.self, forKey: .truncated, default: false),
            ended: try container.decode(Bool.self, forKey: .ended, default: false)
        )
    }
}

/// Classify a raw line typed into a shell.
///
/// A one-shot command arrives as an argv the robot can inspect. A line typed into a pty is just
/// text, and the same rules have to be applied to it — otherwise "open a shell and type it"
/// would be a way around every guard that exists.
public enum TerminalInputRisk {
    public static func risk(of line: String) -> RiskLevel {
        // Reuse the one classifier rather than writing a second one that will drift from it.
        ShellCommand.shell(line).inferredRisk
    }
}
