import Foundation

public enum LogLevel: Int, Sendable, Codable, Comparable, CustomStringConvertible {
    case trace = 0, debug, info, notice, warning, error, critical

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String {
        switch self {
        case .trace: return "TRACE"
        case .debug: return "DEBUG"
        case .info: return "INFO"
        case .notice: return "NOTICE"
        case .warning: return "WARN"
        case .error: return "ERROR"
        case .critical: return "CRIT"
        }
    }
}

/// One structured log record.
///
/// Structured rather than formatted, because the spec's observability requirements — "which
/// executor was chosen", "why fallback occurred" — are queries, not prose. `fields` is where the
/// answers live, and a JSONL sink makes them greppable.
public struct LogEvent: Sendable, Codable {
    public var timestamp: Date
    public var level: LogLevel
    public var category: String
    public var message: String
    public var fields: [String: String]
    /// Correlates every record produced while executing one user goal.
    public var taskID: String?

    public init(
        timestamp: Date = Date(),
        level: LogLevel,
        category: String,
        message: String,
        fields: [String: String] = [:],
        taskID: String? = nil
    ) {
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
        self.fields = fields
        self.taskID = taskID
    }

    public var formatted: String {
        let time = RobotTimestamp.string(from: timestamp)
        var line = "\(time) \(level) [\(category)] \(message)"
        if !fields.isEmpty {
            let rendered = fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            line += "  \(rendered)"
        }
        return line
    }
}

public protocol LogSink: Sendable {
    func write(_ event: LogEvent)
}

/// Fan-out logger. Value type so it can be copied into actors freely.
public struct RobotLogger: Sendable {
    public var minimumLevel: LogLevel
    public var taskID: String?
    private let sinks: [any LogSink]
    /// The filter applied to every record. Nil means the process-wide one, which is what
    /// production always wants; an explicit value exists so a test can be deterministic without
    /// mutating global state that another test is reading at the same time.
    private let redactor: SecretRedactor?

    public init(
        minimumLevel: LogLevel = .info,
        sinks: [any LogSink] = [],
        taskID: String? = nil,
        redactor: SecretRedactor? = nil
    ) {
        self.minimumLevel = minimumLevel
        self.sinks = sinks
        self.taskID = taskID
        self.redactor = redactor
    }

    /// A logger that discards everything. The default for library types, so nothing is forced
    /// to carry a logging dependency it did not ask for.
    public static let disabled = RobotLogger(minimumLevel: .critical, sinks: [])

    public static func console(level: LogLevel = .info) -> RobotLogger {
        RobotLogger(minimumLevel: level, sinks: [ConsoleLogSink()])
    }

    /// A copy of this logger that stamps every record with a task id.
    public func taggedWithTask(_ id: String) -> RobotLogger {
        RobotLogger(minimumLevel: minimumLevel, sinks: sinks, taskID: id, redactor: redactor)
    }

    public func log(
        _ level: LogLevel,
        _ category: String,
        _ message: String,
        _ fields: [String: String] = [:]
    ) {
        guard level >= minimumLevel, !sinks.isEmpty else { return }
        // Redacted here, at the one place every record passes through, rather than at each of the
        // several hundred call sites. A log file lives for months and is read by tools that were
        // never told it might hold a token; a redactor that is merely usually applied is not a
        // control. See `SecretRedactor`.
        let redactor = self.redactor ?? SecretRegistry.redactor
        let event = LogEvent(
            level: level,
            category: category,
            message: redactor.redact(message),
            fields: redactor.redact(fields),
            taskID: taskID
        )
        for sink in sinks { sink.write(event) }
    }

    public func trace(_ category: String, _ message: String, _ fields: [String: String] = [:]) {
        log(.trace, category, message, fields)
    }
    public func debug(_ category: String, _ message: String, _ fields: [String: String] = [:]) {
        log(.debug, category, message, fields)
    }
    public func info(_ category: String, _ message: String, _ fields: [String: String] = [:]) {
        log(.info, category, message, fields)
    }
    public func notice(_ category: String, _ message: String, _ fields: [String: String] = [:]) {
        log(.notice, category, message, fields)
    }
    public func warning(_ category: String, _ message: String, _ fields: [String: String] = [:]) {
        log(.warning, category, message, fields)
    }
    public func error(_ category: String, _ message: String, _ fields: [String: String] = [:]) {
        log(.error, category, message, fields)
    }
    public func critical(_ category: String, _ message: String, _ fields: [String: String] = [:]) {
        log(.critical, category, message, fields)
    }
}

public struct ConsoleLogSink: LogSink {
    private let useStderr: Bool

    public init(useStderr: Bool = true) { self.useStderr = useStderr }

    public func write(_ event: LogEvent) {
        let line = event.formatted + "\n"
        guard let data = line.data(using: .utf8) else { return }
        if useStderr {
            FileHandle.standardError.write(data)
        } else {
            FileHandle.standardOutput.write(data)
        }
    }
}

/// Append-only JSON-lines file sink.
///
/// One JSON object per line so the action log can be replayed, filtered with `jq`, or loaded by
/// the debug UI without a parser of its own.
public final class JSONLinesLogSink: LogSink, @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private var handle: FileHandle?

    public init?(url: URL) {
        self.url = url
        self.encoder = JSONEncoder()
        self.encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            self.handle = handle
        } catch {
            return nil
        }
    }

    deinit { try? handle?.close() }

    public func write(_ event: LogEvent) {
        guard let data = try? encoder.encode(event) else { return }
        lock.lock()
        defer { lock.unlock() }
        handle?.write(data)
        handle?.write(Data([0x0A]))
    }
}

/// In-memory ring of the most recent records, for the debug surface.
///
/// `@unchecked Sendable` with an explicit lock: the alternative is an actor, and log calls must
/// stay synchronous or every call site becomes `await`-infected.
public final class RingBufferLogSink: LogSink, @unchecked Sendable {
    private let capacity: Int
    private var buffer: [LogEvent] = []
    private let lock = NSLock()

    public init(capacity: Int = 2000) {
        self.capacity = capacity
        buffer.reserveCapacity(capacity)
    }

    public func write(_ event: LogEvent) {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(event)
        if buffer.count > capacity { buffer.removeFirst(buffer.count - capacity) }
    }

    public func events(limit: Int? = nil, minimumLevel: LogLevel = .trace) -> [LogEvent] {
        lock.lock()
        defer { lock.unlock() }
        let filtered = buffer.filter { $0.level >= minimumLevel }
        guard let limit else { return filtered }
        return Array(filtered.suffix(limit))
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        buffer.removeAll(keepingCapacity: true)
    }
}

/// Millisecond-precision ISO-8601 timestamps.
///
/// `Date.ISO8601FormatStyle` rather than `ISO8601DateFormatter`: the format style is a `Sendable`
/// value, so it can live in a `static let` and be used from any actor. The old formatter class
/// is a mutable reference type and cannot.
public enum RobotTimestamp {
    private static let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    public static func string(from date: Date) -> String {
        style.format(date)
    }
}
