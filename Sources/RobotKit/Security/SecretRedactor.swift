import Foundation

/// Removes credentials from text before it is written down or sent anywhere.
///
/// The robot reads the screen, the terminal and the process environment, and all three routinely
/// contain secrets that nobody put there deliberately: a token exported in a shell profile, an
/// API key pasted into a field, a `Bearer` header in a response body a person happened to leave
/// on screen. Any of it can end up in a log file that lives for months, in the durable action
/// log, or — worst — in the context sent to an external model.
///
/// This is a deterministic filter, not a classifier. It knows three things:
///
///  1. **Literals** — the exact values of the secrets this process can see, registered at
///     startup from the environment and from the credential store. This is the strongest rule:
///     it catches a token wherever it surfaces, including terminal output produced by a shell
///     that set it again from the user's own profile.
///  2. **Shapes** — the published prefixes and formats that only ever belong to credentials
///     (JWTs, `ghp_`, `AKIA…`, PEM private keys, `Authorization:` headers, credentials in a URL).
///  3. **Assignments** — `NAME=value` and `NAME: value` where the *name* is credential-shaped.
///
/// What it deliberately does not do is guess from entropy. "Long and random-looking" describes
/// element identifiers, content hashes, session ids and UUIDs, and a filter that ate those would
/// make logs useless while still missing a short password.
public struct SecretRedactor: Sendable {

    /// What replaces a secret. Distinctive on purpose: seeing it in a log should be an answer,
    /// not a mystery.
    public static let placeholder = "«redacted»"

    /// Exact values to remove wherever they appear.
    private let literals: [String]
    private let rules: [Rule]

    struct Rule: Sendable {
        let expression: NSRegularExpression
        /// The capture group holding the secret. 0 replaces the whole match.
        let secretGroup: Int
    }

    public init(literals: [String] = [], usesDefaultRules: Bool = true) {
        // Longest first: redacting a short value that happens to be a prefix of a longer one
        // would leave the tail of the longer one behind.
        self.literals = literals
            .filter { $0.count >= Self.minimumLiteralLength }
            .sorted { $0.count > $1.count }
        self.rules = usesDefaultRules ? Self.defaultRules : []
    }

    /// Values shorter than this are not redacted as literals.
    ///
    /// A four-character "secret" is either not one or is so common as a substring that removing
    /// it everywhere would corrupt unrelated text — `PATH`, a port number, a one-word password
    /// that appears inside other words.
    static let minimumLiteralLength = 8

    // MARK: - Redacting

    public func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text

        for literal in literals where result.contains(literal) {
            result = result.replacingOccurrences(of: literal, with: Self.placeholder)
        }

        for rule in rules {
            result = Self.apply(rule, to: result)
        }
        return result
    }

    /// Redact both the values and any credential-shaped keys' values in a field dictionary.
    public func redact(_ fields: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(fields.count)
        for (key, value) in fields {
            // A field explicitly named like a credential is redacted whole, whatever it holds:
            // the name is a stronger signal than anything in the value.
            result[key] = Self.isCredentialName(key) ? Self.placeholder : redact(value)
        }
        return result
    }

    private static func apply(_ rule: Rule, to text: String) -> String {
        let full = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = rule.expression.matches(in: text, options: [], range: full)
        guard !matches.isEmpty else { return text }

        var result = text
        // Back to front, so earlier ranges stay valid as later ones are replaced.
        for match in matches.reversed() {
            let group = match.range(at: min(rule.secretGroup, match.numberOfRanges - 1))
            guard group.location != NSNotFound, let range = Range(group, in: result) else { continue }
            result.replaceSubrange(range, with: placeholder)
        }
        return result
    }

    // MARK: - Names

    /// Whether a variable or field name is credential-shaped.
    ///
    /// Used both to decide what to strip from a child process's environment and to decide which
    /// log fields to blank without looking at their contents — so both kinds of mistake are
    /// expensive. Calling a credential ordinary leaks it; calling `SSH_AUTH_SOCK` a credential
    /// breaks every `git push` over SSH, and a control that breaks people's work gets turned off.
    ///
    /// The name is therefore matched by *segment*, not by substring. `NODE_TLS_REJECT_UNAUTHORIZED`
    /// contains "AUTH" and is a boolean; `VSCODE_CODE_CACHE_PATH` contains "_PAT" and is a
    /// directory. Neither is a secret, and a substring match called both of them one.
    public static func isCredentialName(_ name: String) -> Bool {
        let upper = name.uppercased()
        if nonCredentialNames.contains(upper) { return false }

        let segments = upper.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == "." }).map(String.init)
        guard !segments.isEmpty else { return false }

        // A name that ends by naming a *place* is not the secret, it is where the secret lives.
        // `SSH_KEY_PATH`, `TOKEN_FILE`, `CREDENTIALS_DIR` all point at something rather than
        // being something, and stripping them from an environment breaks the tool that reads them.
        if let last = segments.last, locatorSuffixes.contains(last) { return false }

        let joined = segments.joined(separator: "_")
        if unmistakableFragments.contains(where: { joined.contains($0) }) { return true }
        if segments.contains(where: { unmistakableSegments.contains($0) }) { return true }

        // "AUTH" on its own is ambiguous — it is in socket names, in flags, in library names. It
        // only means a credential when the name also says what kind.
        if segments.contains("AUTH") || segments.contains("AUTHORIZATION") {
            return segments.contains(where: { ["TOKEN", "KEY", "SECRET", "PASS", "HEADER"].contains($0) })
                || upper == "AUTHORIZATION"
        }
        return false
    }

    /// Segments that mean "credential" on their own.
    static let unmistakableSegments: Set<String> = [
        "SECRET", "SECRETS", "TOKEN", "PASSWORD", "PASSWD", "PASSPHRASE",
        "CREDENTIAL", "CREDENTIALS", "APIKEY", "PAT", "COOKIE", "SESSIONKEY",
    ]

    /// Multi-segment shapes that mean "credential" wherever they appear in a name.
    static let unmistakableFragments: [String] = [
        "PRIVATE_KEY", "PUBLIC_KEY_PASSWORD", "API_KEY", "ACCESS_KEY", "SECRET_KEY",
        "CLIENT_SECRET", "SIGNING_KEY", "ENCRYPTION_KEY", "LICENSE_KEY", "SESSION_KEY",
        "AUTH_TOKEN", "ACCESS_TOKEN", "REFRESH_TOKEN", "BEARER_TOKEN",
    ]

    /// Trailing segments that turn a name into a location rather than a value.
    static let locatorSuffixes: Set<String> = [
        "PATH", "DIR", "DIRECTORY", "FILE", "FILENAME", "HOME", "SOCK", "SOCKET", "PID",
    ]

    /// Names that would otherwise match but are not credentials.
    ///
    /// `SSH_AUTH_SOCK` is a socket path, and removing it from a child's environment breaks every
    /// `git push` over SSH — the kind of collateral damage that gets a security control switched
    /// off entirely.
    static let nonCredentialNames: Set<String> = [
        "SSH_AUTH_SOCK", "AUTH_SOCK", "XPC_SERVICE_NAME", "SSH_AGENT_PID",
        "AUTHORIZED_KEYS_FILE", "TERM_SESSION_ID", "GPG_AGENT_INFO",
        "NODE_TLS_REJECT_UNAUTHORIZED", "SECURITYSESSIONID",
    ]

    // MARK: - Shapes

    private static let defaultRules: [Rule] = {
        // (pattern, group holding the secret)
        let sources: [(String, Int)] = [
            // `NAME=value`, `NAME: value`, `"NAME": "value"` where the name is credential-shaped.
            // The name list is inlined rather than composed from `credentialNameFragments` so the
            // expression is a constant the compiler can check.
            // The optional quote after the name matters: `{"api_key": "…"}` is how a key most
            // often appears in captured output, and a pattern that only handled `NAME=value`
            // missed every JSON body.
            (#"(?i)\b([A-Z0-9_]*(?:SECRET|TOKEN|PASSWORD|PASSWD|PASSPHRASE|CREDENTIALS?|API[_-]?KEY|ACCESS[_-]?KEY|PRIVATE[_-]?KEY|CLIENT[_-]?SECRET)[A-Z0-9_]*)["']?\s*[:=]>?\s*["']?([^\s"',;}\]]{4,})["']?"#, 2),
            // HTTP authorization headers, in either direction.
            (#"(?i)\b(?:Authorization|Proxy-Authorization)\s*:\s*(?:Bearer|Basic|Token|Digest)\s+([^\s"']+)"#, 1),
            // JSON web tokens.
            (#"\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\b"#, 0),
            // Published vendor prefixes. Every one of these is documented by its issuer as the
            // shape of a credential, so a match is never a false positive on ordinary text.
            (#"\bsk-ant-[A-Za-z0-9_-]{16,}"#, 0),
            (#"\bsk-[A-Za-z0-9]{20,}"#, 0),
            (#"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{16,}"#, 0),
            (#"\bgithub_pat_[A-Za-z0-9_]{20,}"#, 0),
            (#"\bglpat-[A-Za-z0-9_-]{16,}"#, 0),
            (#"\bxox[baprs]-[A-Za-z0-9-]{10,}"#, 0),
            (#"\bfigd_[A-Za-z0-9_-]{16,}"#, 0),
            (#"\bnpm_[A-Za-z0-9]{30,}"#, 0),
            (#"\bdop_v1_[a-f0-9]{32,}"#, 0),
            (#"\bSG\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}"#, 0),
            (#"\b(?:AKIA|ASIA|ABIA|ACCA)[A-Z0-9]{16}\b"#, 0),
            (#"\bAIza[A-Za-z0-9_-]{30,}"#, 0),
            (#"\b(?:r|p|s)k_(?:live|test)_[A-Za-z0-9]{16,}"#, 0),
            // Private keys, whole block.
            (#"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#, 0),
            // Credentials embedded in a URL: scheme://user:password@host.
            (#"\b[a-zA-Z][a-zA-Z0-9+.-]*://[^\s:/@]+:([^\s@/]+)@"#, 1),
        ]

        return sources.compactMap { pattern, group in
            guard let expression = try? NSRegularExpression(pattern: pattern) else {
                // A pattern that will not compile is a programming error, but crashing the robot
                // over it would be worse than losing one rule.
                assertionFailure("SecretRedactor pattern failed to compile: \(pattern)")
                return nil
            }
            return Rule(expression: expression, secretGroup: group)
        }
    }()
}

/// The process-wide redactor.
///
/// A global because the alternative is threading a redactor through every logger, every executor
/// and every payload type — and a redactor that is merely *usually* applied is not a control.
/// Registration happens once during start-up, before the first log line.
public enum SecretRegistry {
    private static let state = Storage()

    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var redactor = SecretRedactor()
        private var registeredNames: Set<String> = []

        var current: SecretRedactor {
            lock.lock(); defer { lock.unlock() }
            return redactor
        }

        var names: [String] {
            lock.lock(); defer { lock.unlock() }
            return registeredNames.sorted()
        }

        func register(_ values: [String: String]) {
            lock.lock(); defer { lock.unlock() }
            for (name, _) in values { registeredNames.insert(name) }
            let literals = Set(existingLiterals + values.values.filter { !$0.isEmpty })
            existingLiterals = Array(literals)
            redactor = SecretRedactor(literals: existingLiterals)
        }

        func reset() {
            lock.lock(); defer { lock.unlock() }
            existingLiterals = []
            registeredNames = []
            redactor = SecretRedactor()
        }

        private var existingLiterals: [String] = []
    }

    /// Teach the redactor a set of secret values, by name.
    ///
    /// Only the *names* are remembered for reporting; the values become literals to remove and
    /// are never stored anywhere they can be read back.
    public static func register(_ values: [String: String]) {
        state.register(values)
    }

    /// The names of the secrets this process knows about. Never the values.
    public static func knownSecretNames() -> [String] { state.names }

    public static var redactor: SecretRedactor { state.current }

    public static func redact(_ text: String) -> String { state.current.redact(text) }
    public static func redact(_ fields: [String: String]) -> [String: String] { state.current.redact(fields) }

    /// For tests. Production code registers once and never clears.
    public static func reset() { state.reset() }
}

// MARK: - Redacting domain values

public extension ActionOutput {
    /// A copy with credentials removed from any text it carries.
    func redacted(using redactor: SecretRedactor) -> ActionOutput {
        switch self {
        case .none, .state:
            return self
        case .text(let text):
            return .text(redactor.redact(text))
        case .process(let stdout, let stderr, let exitCode):
            return .process(
                stdout: redactor.redact(stdout),
                stderr: redactor.redact(stderr),
                exitCode: exitCode
            )
        case .elements(let elements):
            return .elements(elements.map { $0.redacted(using: redactor) })
        }
    }
}

public extension UIElementNode {
    /// A copy with credentials removed from the text a person could read off it.
    ///
    /// A password manager's field, a token pasted into a search box, an `Authorization` header
    /// visible in a request builder — all of it is ordinary UI content that happens to be a
    /// secret, and all of it is carried in `label`, `value` and `elementDescription`.
    func redacted(using redactor: SecretRedactor) -> UIElementNode {
        var copy = self
        copy.label = label.map(redactor.redact)
        copy.elementDescription = elementDescription.map(redactor.redact)
        copy.placeholder = placeholder.map(redactor.redact)
        if case .string(let text) = value {
            copy.value = .string(redactor.redact(text))
        }
        // A secure text field's contents are never carried in the first place, but a field whose
        // *label* says it holds a credential is a strong signal about its value.
        if let label, SecretRedactor.isCredentialName(label), case .string = value {
            copy.value = .string(SecretRedactor.placeholder)
        }
        return copy
    }
}

public extension ActionResult {
    /// A copy safe to write down or hand to something outside this process.
    ///
    /// Used before the durable action log, which is a permanent record: a terminal transcript
    /// captured in `output` outlives the session that produced it, and a token in it would
    /// outlive the reason anyone had to run the command.
    func redacted(using redactor: SecretRedactor = SecretRegistry.redactor) -> ActionResult {
        var copy = self
        copy.intentDescription = redactor.redact(intentDescription)
        copy.output = output.redacted(using: redactor)
        copy.attempts = attempts.map { attempt in
            var redactedAttempt = attempt
            redactedAttempt.detail = redactor.redact(attempt.detail)
            return redactedAttempt
        }
        if let method = executionMethod {
            var redactedMethod = method
            redactedMethod.detail = redactor.redact(method.detail)
            copy.executionMethod = redactedMethod
        }
        return copy
    }
}
