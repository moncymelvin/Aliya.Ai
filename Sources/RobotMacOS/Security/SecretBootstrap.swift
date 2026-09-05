import Foundation
import RobotKit

/// Teach the redactor what this machine's secrets are, once, at start-up.
///
/// Everything after this point — every log line, every reasoning prompt, every action-log entry —
/// runs through `SecretRedactor` with these values registered as literals. That is what makes the
/// control work for a secret the robot never chose to have: a token exported in the user's shell
/// profile is inherited by the daemon, so the daemon knows its value, so the daemon can remove it
/// from anything it writes down — including terminal output produced by a shell that set it again
/// from that same profile.
public enum SecretBootstrap {

    /// Register every credential-shaped variable in this process's environment.
    ///
    /// Returns the names found, for reporting. **Never the values**: they go into the redactor
    /// and nowhere else.
    @discardableResult
    public static func registerEnvironmentSecrets(
        _ environment: [String: String] = ProcessInfo.processInfo.environment,
        logger: RobotLogger = .disabled
    ) -> [String] {
        let secrets = environment.filter { name, value in
            SecretRedactor.isCredentialName(name) && !value.isEmpty
        }
        guard !secrets.isEmpty else { return [] }

        SecretRegistry.register(secrets)
        let names = secrets.keys.sorted()

        // The names, deliberately. Somebody reading the log should be able to see that their
        // shell profile is handing credentials to everything it starts, and act on it, without
        // the log itself becoming the next place the credential leaks.
        logger.notice("security", "credential-shaped variables found in the environment", [
            "names": names.joined(separator: ","),
            "note": "values are redacted from logs and from reasoning context; child processes do not inherit them",
        ])
        return names
    }
}
