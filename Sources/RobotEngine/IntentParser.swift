import Foundation
import RobotKit
import RobotAdapters
import RobotMacOS

/// Turns a plain-language instruction into an intent, with no model involved.
///
/// This is the spec's decision rule made operational: before anything is sent to an external
/// LLM, try to solve it deterministically. A surprising share of real instructions — "open
/// Safari", "press Continue", "run ~/dev/myapp" — are unambiguous and can be parsed by pattern
/// in microseconds.
///
/// Deliberately conservative. Returning `nil` costs one fallthrough to the orchestrator's next
/// strategy; returning a *wrong* intent costs a wrong action on a real computer. Every rule here
/// requires an explicit verb, and none of them guess.
public struct IntentParser: Sendable {

    public struct ParsedIntent: Sendable {
        public var intent: RobotIntent
        /// How sure the parser is. Below the orchestrator's threshold, this is treated as a
        /// hint to explore rather than an instruction to execute.
        public var confidence: Double
        public var rule: String
    }

    private let logger: RobotLogger

    public init(logger: RobotLogger = .disabled) {
        self.logger = logger
    }

    public func parse(_ instruction: String) -> ParsedIntent? {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()

        for rule in Self.rules {
            guard let match = rule.match(trimmed, lowered) else { continue }
            logger.debug("parser", "matched rule", ["rule": rule.name, "intent": match.describedText])
            return ParsedIntent(intent: match, confidence: rule.confidence, rule: rule.name)
        }
        return nil
    }

    // MARK: - Rules

    private struct Rule: Sendable {
        let name: String
        let confidence: Double
        let match: @Sendable (_ original: String, _ lowered: String) -> RobotIntent?
    }

    private static let rules: [Rule] = [
        Rule(name: "run-shell", confidence: 0.95) { original, lowered in
            // Backticks are an unambiguous marker that the user means a literal command; without
            // them, "run X" is far more likely to mean "run the project X".
            guard let start = original.firstIndex(of: "`"),
                  let end = original.lastIndex(of: "`"), start < end else { return nil }
            let command = String(original[original.index(after: start)..<end])
            guard !command.isEmpty else { return nil }
            return .runCommand(.shell(command))
        },

        Rule(name: "open-project-in-editor", confidence: 0.9) { original, lowered in
            // "open <path> in <editor>" / "open <path> with <editor>"
            guard lowered.hasPrefix("open ") else { return nil }
            let rest = String(original.dropFirst(5))
            for separator in [" in ", " with ", " using "] {
                guard let range = rest.range(of: separator, options: [.caseInsensitive, .backwards]) else { continue }
                let path = expand(String(rest[rest.startIndex..<range.lowerBound]))
                let editor = String(rest[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                guard FileManager.default.fileExists(atPath: path) else { continue }
                return isDirectory(path)
                    ? .openProject(path: path, editor: .parse(editor))
                    : .openFile(path: path, application: .parse(editor))
            }
            return nil
        },

        Rule(name: "open-path", confidence: 0.9) { original, lowered in
            guard lowered.hasPrefix("open ") else { return nil }
            let candidate = expand(String(original.dropFirst(5)))
            guard FileManager.default.fileExists(atPath: candidate) else { return nil }
            return isDirectory(candidate)
                ? .openProject(path: candidate, editor: nil)
                : .openFile(path: candidate, application: nil)
        },

        Rule(name: "open-url", confidence: 0.95) { original, lowered in
            for prefix in ["open ", "go to ", "navigate to ", "browse to "] where lowered.hasPrefix(prefix) {
                let rest = String(original.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("http://") || rest.hasPrefix("https://") {
                    return .openURL(rest, application: nil)
                }
                // A bare domain is still clearly a URL: "open example.com".
                if rest.contains("."), !rest.contains(" "), !rest.hasPrefix("/"),
                   !FileManager.default.fileExists(atPath: expand(rest)),
                   rest.split(separator: ".").count >= 2,
                   let tld = rest.split(separator: ".").last, tld.count >= 2,
                   tld.allSatisfy(\.isLetter) {
                    return .openURL("https://\(rest)", application: nil)
                }
            }
            return nil
        },

        Rule(name: "launch-application", confidence: 0.9) { original, lowered in
            for prefix in ["launch ", "start ", "open "] where lowered.hasPrefix(prefix) {
                let name = String(original.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !name.contains("/") else { continue }
                // Only claim this when an application by that name is genuinely installed;
                // otherwise "open settings" would try to launch a nonexistent app instead of
                // falling through to the UI-exploration path.
                guard WorkspaceReader.locateApplicationBundle(for: .parse(name)) != nil else { continue }
                return .launchApplication(.parse(name))
            }
            return nil
        },

        Rule(name: "focus-application", confidence: 0.9) { original, lowered in
            for prefix in ["focus ", "switch to ", "activate ", "bring "] where lowered.hasPrefix(prefix) {
                var name = String(original.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if name.lowercased().hasSuffix(" to the front") { name = String(name.dropLast(13)) }
                if name.lowercased().hasSuffix(" forward") { name = String(name.dropLast(8)) }
                guard !name.isEmpty else { continue }
                guard WorkspaceReader.application(matching: .parse(name)) != nil else { continue }
                return .focusApplication(.parse(name))
            }
            return nil
        },

        Rule(name: "quit-application", confidence: 0.9) { original, lowered in
            for prefix in ["quit ", "close app ", "exit "] where lowered.hasPrefix(prefix) {
                let name = String(original.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, WorkspaceReader.application(matching: .parse(name)) != nil else { continue }
                return .quitApplication(.parse(name), force: false)
            }
            return nil
        },

        Rule(name: "build-project", confidence: 0.9) { original, lowered in
            for prefix in ["build "] where lowered.hasPrefix(prefix) {
                let path = expand(String(original.dropFirst(prefix.count)))
                guard ProjectDetector.detect(at: path) != nil else { continue }
                return .buildProject(path: path)
            }
            return nil
        },

        Rule(name: "run-project", confidence: 0.9) { original, lowered in
            for prefix in ["run ", "start "] where lowered.hasPrefix(prefix) {
                let path = expand(String(original.dropFirst(prefix.count)))
                guard ProjectDetector.detect(at: path) != nil else { continue }
                return .runProject(path: path)
            }
            return nil
        },

        // Before `press-element`: "press key cmd+p" starts with "press ", so the general rule
        // would otherwise swallow it and look for a button labelled "key cmd+p".
        Rule(name: "press-key", confidence: 0.9) { original, lowered in
            for prefix in ["press key ", "key ", "hit "] where lowered.hasPrefix(prefix) {
                let text = String(original.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                guard let stroke = KeyStroke.parse(text) else { continue }
                return .pressKey(stroke)
            }
            return nil
        },

        Rule(name: "press-element", confidence: 0.85) { original, lowered in
            for prefix in ["press ", "click ", "tap ", "push "] where lowered.hasPrefix(prefix) {
                let target = unquote(String(original.dropFirst(prefix.count)))
                guard !target.isEmpty else { continue }
                return .press(ElementQuery.parse(target))
            }
            return nil
        },

        Rule(name: "type-into-field", confidence: 0.85) { original, lowered in
            // "type <text> into <field>" / "enter <text> in <field>"
            for prefix in ["type ", "enter ", "fill "] where lowered.hasPrefix(prefix) {
                let rest = String(original.dropFirst(prefix.count))
                for separator in [" into ", " in the ", " in "] {
                    guard let range = rest.range(of: separator, options: [.caseInsensitive, .backwards]) else { continue }
                    let text = unquote(String(rest[rest.startIndex..<range.lowerBound]))
                    let field = unquote(String(rest[range.upperBound...]))
                    guard !text.isEmpty, !field.isEmpty else { continue }
                    return .setText(ElementQuery.parse(field), text: text)
                }
            }
            return nil
        },

        Rule(name: "type-text", confidence: 0.75) { original, lowered in
            guard lowered.hasPrefix("type ") else { return nil }
            let text = unquote(String(original.dropFirst(5)))
            guard !text.isEmpty else { return nil }
            return .typeText(text)
        },

        Rule(name: "wait-for", confidence: 0.85) { original, lowered in
            for prefix in ["wait for ", "wait until "] where lowered.hasPrefix(prefix) {
                let target = unquote(String(original.dropFirst(prefix.count)))
                guard !target.isEmpty else { continue }
                return .waitFor(.elementExists(ElementQuery.parse(target)), timeout: 30)
            }
            return nil
        },

        Rule(name: "observe", confidence: 0.9) { _, lowered in
            let phrases = ["observe", "what is on screen", "what's on screen", "look at the screen",
                           "read the screen", "refresh state"]
            return phrases.contains(lowered) ? .observe(.frontmostWindow) : nil
        },
    ]

    // MARK: - Helpers

    private static func expand(_ raw: String) -> String {
        let trimmed = unquote(raw)
        return (trimmed as NSString).expandingTildeInPath
    }

    private static func unquote(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip a matched pair of quotes, straight or curly. UI labels frequently get pasted in
        // with the smart quotes macOS substitutes automatically.
        let pairs: [(Character, Character)] = [("\"", "\""), ("'", "'"), ("\u{201C}", "\u{201D}"), ("\u{2018}", "\u{2019}")]
        for (open, close) in pairs where text.count >= 2 && text.first == open && text.last == close {
            text = String(text.dropFirst().dropLast())
            break
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return false }
        return isDirectory.boolValue
    }
}
