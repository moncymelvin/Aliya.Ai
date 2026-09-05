import Foundation
import SQLite3
import RobotKit

/// A minimal SQLite wrapper.
///
/// Hand-rolled rather than pulled from a package, for a reason that matters for this product: an
/// agent with accessibility permission and the ability to run arbitrary commands is a serious
/// piece of software to install, and every third-party dependency is more code with that same
/// reach. SQLite ships with macOS; the ~200 lines here are the entire cost of using it directly.
public actor SQLiteDatabase {
    /// Owns the `sqlite3*` so it is closed when the database is deallocated.
    ///
    /// A separate class rather than a stored property plus `deinit`, because an actor's `deinit`
    /// is nonisolated and cannot touch isolated state. The box's own `deinit` can.
    private final class Handle {
        var pointer: OpaquePointer?

        init(_ pointer: OpaquePointer?) { self.pointer = pointer }

        deinit {
            if let pointer { sqlite3_close_v2(pointer) }
        }

        func close() {
            if let pointer { sqlite3_close_v2(pointer) }
            pointer = nil
        }
    }

    private let box: Handle
    private var handle: OpaquePointer? { box.pointer }
    private let path: String
    private let logger: RobotLogger

    /// SQLite wants to know that a Swift `String` passed as a bound value will not be freed
    /// before the statement runs. `SQLITE_TRANSIENT` tells it to take its own copy.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(path: String, logger: RobotLogger = .disabled) throws {
        self.path = path
        self.logger = logger

        if path != ":memory:" {
            let directory = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close_v2(handle)
            throw RobotError.internalError("could not open database at \(path): \(message)")
        }
        self.box = Handle(handle)
    }

    public func close() {
        box.close()
    }

    /// Enable the pragmas this workload wants.
    ///
    /// WAL so a reader (the debug UI listing skills) never blocks a writer (a task recording its
    /// result), and foreign keys because they are off by default in SQLite and silently ignored.
    public func configure() throws {
        try execute("PRAGMA journal_mode = WAL;")
        try execute("PRAGMA foreign_keys = ON;")
        try execute("PRAGMA busy_timeout = 3000;")
    }

    public func execute(_ sql: String) throws {
        guard let handle else { throw RobotError.internalError("database is closed") }
        var errorMessage: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(errorMessage)
            throw RobotError.internalError("SQL failed: \(message)\n\(sql)")
        }
    }

    /// Run a statement with bound parameters and no result rows.
    public func run(_ sql: String, _ parameters: [SQLiteValue] = []) throws {
        let statement = try prepare(sql, parameters)
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE || result == SQLITE_ROW else {
            throw RobotError.internalError("SQL step failed: \(lastErrorMessage())\n\(sql)")
        }
    }

    /// Fetch one BLOB column from every row.
    ///
    /// Row-mapping closures cannot cross an actor boundary without being `Sendable`, and the
    /// natural callers here are methods on another actor. Returning plain `Data` keeps decoding
    /// on the caller's side, where its own isolation applies.
    public func blobColumn(_ sql: String, _ parameters: [SQLiteValue] = [], column: Int32 = 0) throws -> [Data] {
        try query(sql, parameters) { $0.data(column) }
    }

    public func intColumn(_ sql: String, _ parameters: [SQLiteValue] = [], column: Int32 = 0) throws -> [Int] {
        try query(sql, parameters) { $0.int(column) }
    }

    public func textColumn(_ sql: String, _ parameters: [SQLiteValue] = [], column: Int32 = 0) throws -> [String] {
        try query(sql, parameters) { $0.string(column) ?? "" }
    }

    /// Run a query and map each row.
    public func query<T>(
        _ sql: String,
        _ parameters: [SQLiteValue] = [],
        row transform: (SQLiteRow) throws -> T
    ) throws -> [T] {
        let statement = try prepare(sql, parameters)
        defer { sqlite3_finalize(statement) }

        var results: [T] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw RobotError.internalError("SQL step failed: \(lastErrorMessage())\n\(sql)")
            }
            results.append(try transform(SQLiteRow(statement: statement)))
        }
        return results
    }

    /// Run `body` inside a transaction, rolling back if it throws.
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE;")
        do {
            let value = try body()
            try execute("COMMIT;")
            return value
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    private func prepare(_ sql: String, _ parameters: [SQLiteValue]) throws -> OpaquePointer? {
        guard let handle else { throw RobotError.internalError("database is closed") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw RobotError.internalError("SQL prepare failed: \(lastErrorMessage())\n\(sql)")
        }

        for (offset, parameter) in parameters.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch parameter {
            case .null:
                code = sqlite3_bind_null(statement, index)
            case .integer(let value):
                code = sqlite3_bind_int64(statement, index, value)
            case .real(let value):
                code = sqlite3_bind_double(statement, index, value)
            case .text(let value):
                code = sqlite3_bind_text(statement, index, value, -1, Self.transient)
            case .blob(let data):
                code = data.isEmpty
                    ? sqlite3_bind_zeroblob(statement, index, 0)
                    : data.withUnsafeBytes { buffer in
                        sqlite3_bind_blob(statement, index, buffer.baseAddress, Int32(buffer.count), Self.transient)
                    }
            }
            guard code == SQLITE_OK else {
                sqlite3_finalize(statement)
                throw RobotError.internalError("SQL bind failed at index \(index): \(lastErrorMessage())")
            }
        }
        return statement
    }

    private func lastErrorMessage() -> String {
        guard let handle else { return "database is closed" }
        return String(cString: sqlite3_errmsg(handle))
    }
}

public enum SQLiteValue: Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    public static func int(_ value: Int) -> SQLiteValue { .integer(Int64(value)) }
    public static func bool(_ value: Bool) -> SQLiteValue { .integer(value ? 1 : 0) }
    public static func date(_ value: Date) -> SQLiteValue { .real(value.timeIntervalSince1970) }
    public static func optionalText(_ value: String?) -> SQLiteValue { value.map { .text($0) } ?? .null }
}

/// Typed column access for one result row.
public struct SQLiteRow {
    private let statement: OpaquePointer?

    init(statement: OpaquePointer?) {
        self.statement = statement
    }

    public func string(_ index: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: pointer)
    }

    public func int(_ index: Int32) -> Int {
        Int(sqlite3_column_int64(statement, index))
    }

    public func double(_ index: Int32) -> Double {
        sqlite3_column_double(statement, index)
    }

    public func bool(_ index: Int32) -> Bool {
        sqlite3_column_int64(statement, index) != 0
    }

    public func date(_ index: Int32) -> Date {
        Date(timeIntervalSince1970: sqlite3_column_double(statement, index))
    }

    public func data(_ index: Int32) -> Data {
        guard let pointer = sqlite3_column_blob(statement, index) else { return Data() }
        let count = Int(sqlite3_column_bytes(statement, index))
        return Data(bytes: pointer, count: count)
    }
}
