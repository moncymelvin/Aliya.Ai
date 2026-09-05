import Foundation
import Testing
@testable import RobotKit

/// Keeping credentials out of logs, out of the action record, and out of anything sent to a model.
///
/// Every secret in this file is synthetic. Real tokens do not appear in this repository, in its
/// tests, or in its documentation — a test that pins a real credential is a test that publishes
/// one.
// Serialized: the registry case mutates process-wide state, and a parallel sibling reading it
// mid-reset would be testing the scheduler.
@Suite("Secret redaction", .serialized)
struct SecretRedactionTests {

    private let redactor = SecretRedactor()

    private func redacted(_ text: String) -> String { redactor.redact(text) }
    private func isClean(_ text: String, of secret: String) -> Bool { !redacted(text).contains(secret) }

    // MARK: Names

    @Test("Credential-shaped names are recognised")
    func credentialNames() {
        for name in [
            "FIGMA_ACCESS_TOKEN", "ANTHROPIC_API_KEY", "AWS_SECRET_ACCESS_KEY",
            "GITHUB_TOKEN", "NPM_TOKEN", "DB_PASSWORD", "STRIPE_SECRET",
            "MY_CLIENT_SECRET", "SERVICE_CREDENTIALS", "SIGNING_KEY", "GH_PAT",
            "session_key", "Authorization",
        ] {
            #expect(SecretRedactor.isCredentialName(name), "\(name) should be treated as a credential")
        }
    }

    @Test("Names that merely contain a credential word are not credentials")
    func nonCredentialNames() {
        // Every one of these was a false positive at some point. Stripping them from a child's
        // environment breaks real tools, which is how a security control ends up disabled.
        for name in [
            "PATH", "SSH_AUTH_SOCK", "NODE_TLS_REJECT_UNAUTHORIZED", "VSCODE_CODE_CACHE_PATH",
            "SSH_KEY_PATH", "TOKEN_FILE", "CREDENTIALS_DIR", "AUTHOR", "PATTERN",
            "HOME", "LANG", "TERM_SESSION_ID",
        ] {
            #expect(!SecretRedactor.isCredentialName(name), "\(name) should not be treated as a credential")
        }
    }

    // MARK: Literals

    @Test("A registered value is removed wherever it appears")
    func registeredLiteral() {
        // The strongest rule, and the one that covers a secret the robot never chose to have:
        // a shell profile exports it, the daemon inherits it, so the daemon can recognise it.
        let secret = "synthetic-value-9d41f7c2a8"
        let local = SecretRedactor(literals: [secret])
        let output = local.redact("connecting with \(secret) to the API")
        #expect(!output.contains(secret))
        #expect(output.contains(SecretRedactor.placeholder))
        #expect(output.hasPrefix("connecting with "))
    }

    @Test("A short value is not treated as a literal")
    func shortLiteralsAreIgnored() {
        // Redacting every occurrence of a four-character string would corrupt unrelated text
        // without protecting anything worth protecting.
        let local = SecretRedactor(literals: ["abc", "PATH"])
        #expect(local.redact("the PATH is /usr/bin") == "the PATH is /usr/bin")
    }

    @Test("Overlapping literals are removed longest-first")
    func longestLiteralWins() {
        let short = "synthetic-prefix"
        let long = "synthetic-prefix-and-more-9d41"
        let local = SecretRedactor(literals: [short, long])
        let output = local.redact("value=\(long)")
        #expect(!output.contains("and-more"), "a shorter literal must not leave the tail of a longer one behind")
    }

    // MARK: Shapes

    @Test("Assignments to credential-shaped names lose their value")
    func assignments() {
        #expect(isClean("FIGMA_ACCESS_TOKEN=figd_syntheticvalue0123456789abcdef", of: "figd_synthetic"))
        #expect(isClean("export DB_PASSWORD='hunter2-synthetic'", of: "hunter2"))
        #expect(isClean(#"{"api_key": "synthetic0123456789"}"#, of: "synthetic0123456789"))
        // The name survives, so the log still says what was being set.
        #expect(redacted("DB_PASSWORD=hunter2-synthetic").hasPrefix("DB_PASSWORD="))
    }

    @Test("Authorization headers lose their token, in either direction")
    func authorizationHeaders() {
        #expect(isClean("Authorization: Bearer synthetic-token-abcdef123456", of: "synthetic-token"))
        #expect(isClean("authorization: Basic c3ludGhldGljOnN5bnRoZXRpYw==", of: "c3ludGhldGlj"))
    }

    @Test("JSON web tokens are removed whole")
    func jsonWebTokens() {
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJzeW50aGV0aWMifQ.c3ludGhldGljc2lnbmF0dXJl"
        #expect(isClean("token \(jwt) used", of: "eyJhbGci"))
    }

    @Test("Published vendor prefixes are removed")
    func vendorPrefixes() {
        // Each of these is documented by its issuer as the shape of a credential, so a match is
        // never a false positive on ordinary prose. The values are synthetic.
        let samples = [
            "sk-ant-synthetic0123456789abcdefghij",
            "ghp_synthetic0123456789abcdefghijklmn",
            "github_pat_synthetic0123456789abcdefghij",
            "glpat-synthetic0123456789ab",
            "xoxb-synthetic-0123456789-abcdef",
            "figd_synthetic0123456789abcdef",
            "AKIASYNTHETIC0123456",   // AWS keys are the prefix plus exactly sixteen characters
            "AIzaSynthetic0123456789abcdefghijklmno",
            "sk_live_synthetic0123456789abcd",
        ]
        for sample in samples {
            #expect(isClean("value \(sample) here", of: String(sample.prefix(12))),
                    "\(sample.prefix(6))… was not redacted")
        }
    }

    @Test("A private key block is removed entirely, not just its header")
    func privateKeyBlocks() {
        let key = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        c3ludGhldGljIGtleSBtYXRlcmlhbCB0aGF0IGlzIG5vdCByZWFs
        -----END OPENSSH PRIVATE KEY-----
        """
        #expect(isClean("key:\n\(key)\n", of: "c3ludGhldGlj"))
    }

    @Test("Credentials in a URL are removed but the host survives")
    func urlCredentials() {
        let output = redacted("cloning https://user:synthetic-pass-123@github.com/org/repo.git")
        #expect(!output.contains("synthetic-pass"))
        #expect(output.contains("github.com/org/repo.git"), "the useful part of the URL should survive")
        #expect(output.contains("user:"))
    }

    // MARK: What must not be redacted

    @Test("Ordinary text is untouched")
    func ordinaryTextSurvives() {
        // A redactor that eats normal output makes logs useless, and useless logs get disabled.
        let samples = [
            "press \"Continue\" in window \"Settings\"",
            "com.apple.Notes/win:h1fbyqigcj40ck",
            "exit 0 in 8ms",
            "/Users/someone/Documents/project/Sources/main.swift",
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            "2026-08-29T02:29:44Z INFO engine performing intent",
        ]
        for sample in samples {
            #expect(redacted(sample) == sample, "redactor damaged ordinary text: \(sample)")
        }
    }

    // MARK: Fields

    @Test("A field named like a credential is blanked whatever it holds")
    func credentialFields() {
        let fields = redactor.redact([
            "api_key": "synthetic-value",
            "intent": "press \"Send\"",
            "command": "curl -H 'Authorization: Bearer synthetic-token-abc123'",
        ])
        #expect(fields["api_key"] == SecretRedactor.placeholder)
        #expect(fields["intent"] == "press \"Send\"")
        #expect(fields["command"]?.contains("synthetic-token") == false)
    }

    // MARK: The registry

    @Test("The process registry redacts registered values and reports names only")
    func registry() {
        SecretRegistry.reset()
        defer { SecretRegistry.reset() }

        SecretRegistry.register(["SOME_SERVICE_TOKEN": "synthetic-registry-value-4471"])
        #expect(SecretRegistry.knownSecretNames() == ["SOME_SERVICE_TOKEN"])
        #expect(!SecretRegistry.redact("using synthetic-registry-value-4471").contains("4471"))
        // Names are reportable; values are not stored anywhere they can be read back.
        #expect(!SecretRegistry.knownSecretNames().joined().contains("4471"))
    }
}
