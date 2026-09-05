import Foundation
import Testing
@testable import RobotKit
@testable import RobotMacOS

/// Whether a child process actually receives the robot's credentials.
///
/// Everything here runs a real process. The policy is easy to get right in a unit test and easy
/// to get wrong in the one line that builds the environment, which is exactly the line these
/// exercise.
@Suite("Child processes do not inherit credentials", .serialized)
struct EnvironmentIsolationTests {

    /// A synthetic credential-shaped variable. Never actually exported into this process:
    /// `setenv` races every concurrent reader of `environ`, and that race is a segfault rather
    /// than a flake. The base environment is injected instead — which is also the reason
    /// `ProcessRunner` and `PTYSession` take one.
    private static let name = "AIROBOT_TEST_ACCESS_TOKEN"
    private static let value = "synthetic-child-env-value-55231"

    private var baseEnvironment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment[Self.name] = Self.value
        return environment
    }

    @Test("A command run by the robot does not see the credential")
    func commandDoesNotInherit() async throws {
        let runner = ProcessRunner(baseEnvironment: baseEnvironment)
        let result = try await runner.run(.shell("printenv \(Self.name) || echo ABSENT"))
        #expect(result.standardOutput.contains("ABSENT"))
        #expect(!result.standardOutput.contains(Self.value))
    }

    @Test("A command still sees the ordinary environment")
    func commandKeepsOrdinaryVariables() async throws {
        // A sanitizer that removed too much would break every tool the robot runs, which is how
        // a security control ends up switched off.
        let runner = ProcessRunner(baseEnvironment: baseEnvironment)
        let result = try await runner.run(.shell("echo \"$HOME|$PATH\""))
        #expect(result.standardOutput.contains(NSHomeDirectory()))
        #expect(result.standardOutput.contains("/usr/bin"))
    }

    @Test("A caller that asks for a credential by name gets it")
    func explicitRequestIsHonoured() async throws {
        var command = ShellCommand.shell("printenv \(Self.name) || echo ABSENT")
        command.environmentPolicy = EnvironmentPolicy(alwaysKept: [Self.name])
        let result = try await ProcessRunner(baseEnvironment: baseEnvironment).run(command)
        #expect(result.standardOutput.contains(Self.value))
    }

    @Test("A shell session does not receive the credential from the daemon")
    func shellDoesNotInherit() async throws {
        // `-f` skips the user's own profile: this is testing what the *robot* hands over, not
        // what a `.zshrc` sets for itself. See the next test for that.
        let session = PTYSession(
            id: "env-isolation",
            options: TerminalSessionOptions(shell: "/bin/zsh", arguments: ["-f", "-i"]),
            baseEnvironment: baseEnvironment
        )
        try await session.start()
        defer { Task { await session.terminate() } }

        await session.waitForOutput(after: 0, timeout: .seconds(10))
        try await session.write("printenv \(Self.name) || echo ABSENT", submit: true)
        await session.waitForQuiet(quiet: .milliseconds(400), timeout: .seconds(10))

        let text = await session.read(since: 0).text
        #expect(text.contains("ABSENT"), "expected the variable to be absent; got:\n\(text)")
        #expect(!text.contains(Self.value))
    }

    @Test("A login shell can set it again for itself, and that is a documented limitation")
    func loginShellCanReintroduceIt() async throws {
        // The honest half of the story. Sanitising what the robot *hands over* does not remove a
        // secret from the machine: a login shell sources the user's profile, and if that file
        // exports a token then the token is back. The control that still holds in that case is
        // redaction — the value is a registered literal, so it never reaches a log or a model.
        //
        // Proven with a profile this test writes, never the user's own.
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("airobot-env-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "export \(Self.name)=\(Self.value)\n"
            .write(to: directory.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)

        let session = PTYSession(
            id: "env-reintroduced",
            options: TerminalSessionOptions(
                shell: "/bin/zsh",
                arguments: ["-i"],
                environment: ["ZDOTDIR": directory.path]
            )
        )
        try await session.start()
        defer { Task { await session.terminate() } }

        await session.waitForOutput(after: 0, timeout: .seconds(10))
        try await session.write("printenv \(Self.name) || echo ABSENT", submit: true)
        await session.waitForQuiet(quiet: .milliseconds(400), timeout: .seconds(10))

        let text = await session.read(since: 0).text
        #expect(text.contains(Self.value),
                "the limitation is real and this test documents it; got:\n\(text)")

        // And the control that still applies: the value never survives into a log.
        let redactor = SecretRedactor(literals: [Self.value])
        #expect(!redactor.redact(text).contains(Self.value))
    }
}

/// Registering what this machine's secrets are, at start-up.
@Suite("Secret bootstrap", .serialized)
struct SecretBootstrapTests {

    @Test("Credential-shaped variables are registered, and only their names are reported")
    func registersNamesNotValues() {
        // Asserted on the return value rather than on the process registry: other suites start
        // real daemons, which register this machine's own environment into the same global.
        // Pinning the global's exact contents would be testing the scheduler.
        let names = SecretBootstrap.registerEnvironmentSecrets([
            "PATH": "/usr/bin",
            "FIGMA_ACCESS_TOKEN": "figd_synthetic0123456789abcdef",
            "SSH_AUTH_SOCK": "/tmp/agent.sock",
        ])

        #expect(names == ["FIGMA_ACCESS_TOKEN"])
        #expect(!SecretRegistry.redact("value figd_synthetic0123456789abcdef").contains("figd_synthetic"))
        #expect(SecretRegistry.knownSecretNames().contains("FIGMA_ACCESS_TOKEN"))
        // And no value is reachable through the reporting surface.
        #expect(!SecretRegistry.knownSecretNames().joined().contains("figd_"))
    }

    @Test("An empty value is not registered")
    func emptyValuesAreSkipped() {
        #expect(SecretBootstrap.registerEnvironmentSecrets(["SOME_EMPTY_TOKEN": ""]).isEmpty)
    }
}
