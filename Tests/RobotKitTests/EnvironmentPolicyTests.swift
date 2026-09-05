import Foundation
import Testing
@testable import RobotKit

/// What a child process inherits.
@Suite("Environment policy")
struct EnvironmentPolicyTests {

    private let environment: [String: String] = [
        "PATH": "/usr/bin:/bin",
        "HOME": "/Users/someone",
        "SSH_AUTH_SOCK": "/private/tmp/ssh-agent.sock",
        "FIGMA_ACCESS_TOKEN": "figd_synthetic0123456789abcdef",
        "ANTHROPIC_API_KEY": "sk-ant-synthetic0123456789abcdefghij",
        "DB_PASSWORD": "synthetic-password",
        "NODE_TLS_REJECT_UNAUTHORIZED": "0",
    ]

    @Test("By default a child gets the environment without the credentials")
    func defaultStripsCredentials() {
        let sanitized = EnvironmentPolicy.default.sanitized(environment)

        #expect(sanitized["PATH"] == "/usr/bin:/bin")
        #expect(sanitized["HOME"] == "/Users/someone")
        // Removing this would break every `git push` over SSH — the kind of collateral damage
        // that gets a security control switched off.
        #expect(sanitized["SSH_AUTH_SOCK"] != nil)
        #expect(sanitized["NODE_TLS_REJECT_UNAUTHORIZED"] != nil)

        #expect(sanitized["FIGMA_ACCESS_TOKEN"] == nil)
        #expect(sanitized["DB_PASSWORD"] == nil)
        #expect(sanitized["ANTHROPIC_API_KEY"] == nil)
    }

    @Test("The robot's own reasoning key is never inherited, even when credentials are")
    func reasoningKeyIsAlwaysRemoved() {
        // A command the robot ran receiving the robot's own key would be the most embarrassing
        // version of this bug.
        let sanitized = EnvironmentPolicy.inheritEverything.sanitized(environment)
        #expect(sanitized["FIGMA_ACCESS_TOKEN"] != nil, "inheritEverything means everything else")
        let strict = EnvironmentPolicy(
            inheritsCredentials: true, alwaysRemoved: EnvironmentPolicy.default.alwaysRemoved
        )
        #expect(strict.sanitized(environment)["ANTHROPIC_API_KEY"] == nil)
    }

    @Test("An explicitly kept name survives the policy")
    func explicitKeepWins() {
        // How a caller that genuinely needs one asks for it: by name, visibly.
        let policy = EnvironmentPolicy(alwaysKept: ["FIGMA_ACCESS_TOKEN"])
        let sanitized = policy.sanitized(environment)
        #expect(sanitized["FIGMA_ACCESS_TOKEN"] != nil)
        #expect(sanitized["DB_PASSWORD"] == nil)
    }

    @Test("The report names what would be removed, and only names")
    func reportIsNamesOnly() {
        let removed = EnvironmentPolicy.default.removedNames(from: environment)
        #expect(removed == ["ANTHROPIC_API_KEY", "DB_PASSWORD", "FIGMA_ACCESS_TOKEN"])
        // The values must not be reachable from the report — that is the whole point of it.
        #expect(!removed.joined().contains("figd_"))
        #expect(!removed.joined().contains("synthetic"))
    }

    @Test("A client that says nothing about credentials does not get them")
    func decodingDefaultsToDeny() throws {
        // The permissive value has to be spelled out, over a protocol where spelling it out is
        // visible in the audit log.
        let quiet = try JSONDecoder().decode(EnvironmentPolicy.self, from: Data("{}".utf8))
        #expect(!quiet.inheritsCredentials)

        let loud = try JSONDecoder().decode(
            EnvironmentPolicy.self, from: Data(#"{"inheritsCredentials":true}"#.utf8)
        )
        #expect(loud.inheritsCredentials)
    }

    @Test("A shell command inherits no credentials unless asked")
    func shellCommandDefault() throws {
        #expect(!ShellCommand(executable: "/bin/ls").environmentPolicy.inheritsCredentials)
        let decoded = try JSONDecoder().decode(
            ShellCommand.self, from: Data(#"{"executable":"/bin/ls"}"#.utf8)
        )
        #expect(!decoded.environmentPolicy.inheritsCredentials)
    }

    @Test("A terminal session inherits no credentials unless asked")
    func terminalSessionDefault() throws {
        #expect(!TerminalSessionOptions().environmentPolicy.inheritsCredentials)
        let decoded = try JSONDecoder().decode(
            TerminalSessionOptions.self, from: Data(#"{"shell":"/bin/zsh"}"#.utf8)
        )
        #expect(!decoded.environmentPolicy.inheritsCredentials)
    }
}
