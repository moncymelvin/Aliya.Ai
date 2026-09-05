import Foundation

/// A small argument parser.
///
/// Hand-rolled rather than adding `swift-argument-parser`. The reasoning is the same as for the
/// SQLite wrapper: this binary can be granted permission to read every window and synthesize
/// every keystroke on the machine, and its dependency list should be as close to empty as it can
/// reasonably be. The parser needed here is sixty lines.
struct Arguments {
    let command: String
    let positional: [String]
    private let flags: [String: String]
    private let switches: Set<String>

    init(_ raw: [String]) {
        var positional: [String] = []
        var flags: [String: String] = [:]
        var switches: Set<String> = []

        var index = 0
        var command: String?

        while index < raw.count {
            let argument = raw[index]
            if argument.hasPrefix("--") {
                let name = String(argument.dropFirst(2))
                // `--key value` when the next token is not itself a flag, `--switch` otherwise.
                if index + 1 < raw.count, !raw[index + 1].hasPrefix("--") {
                    flags[name] = raw[index + 1]
                    index += 2
                    continue
                }
                switches.insert(name)
            } else if command == nil {
                command = argument
            } else {
                positional.append(argument)
            }
            index += 1
        }

        self.command = command ?? "help"
        self.positional = positional
        self.flags = flags
        self.switches = switches
    }

    func flag(_ name: String) -> String? { flags[name] }
    func has(_ name: String) -> Bool { switches.contains(name) || flags[name] != nil }
    func integer(_ name: String) -> Int? { flags[name].flatMap(Int.init) }
    func double(_ name: String) -> Double? { flags[name].flatMap(Double.init) }

    /// The positional arguments joined — for commands whose argument is a phrase the shell has
    /// split on spaces ("airobot press Continue Setup").
    var joinedPositional: String {
        positional.joined(separator: " ")
    }

    func requirePositional(_ usage: String) throws -> String {
        guard !positional.isEmpty else { throw CLIError.usage(usage) }
        return joinedPositional
    }
}

enum CLIError: Error, CustomStringConvertible {
    case usage(String)
    case failed(String)

    var description: String {
        switch self {
        case .usage(let text): return "usage: \(text)"
        case .failed(let text): return text
        }
    }
}

/// ANSI styling, suppressed when stdout is not a terminal so that piped output stays clean.
enum Style {
    static let isTerminal = isatty(FileHandle.standardOutput.fileDescriptor) == 1

    static func bold(_ text: String) -> String { isTerminal ? "\u{001B}[1m\(text)\u{001B}[0m" : text }
    static func dim(_ text: String) -> String { isTerminal ? "\u{001B}[2m\(text)\u{001B}[0m" : text }
    static func green(_ text: String) -> String { isTerminal ? "\u{001B}[32m\(text)\u{001B}[0m" : text }
    static func red(_ text: String) -> String { isTerminal ? "\u{001B}[31m\(text)\u{001B}[0m" : text }
    static func yellow(_ text: String) -> String { isTerminal ? "\u{001B}[33m\(text)\u{001B}[0m" : text }
    static func cyan(_ text: String) -> String { isTerminal ? "\u{001B}[36m\(text)\u{001B}[0m" : text }
}
