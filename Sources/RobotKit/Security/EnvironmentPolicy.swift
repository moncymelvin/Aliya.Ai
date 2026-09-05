import Foundation

/// What a child process is allowed to inherit.
///
/// The robot's own environment is whatever the shell that started it happened to hold, and on a
/// developer's machine that routinely includes API tokens exported from a profile. Passing all
/// of it to every command the robot runs means every command — including one proposed by a
/// model, or one that turns out to phone home — is handed the user's credentials.
///
/// So: **credentials are not inherited by default.** A caller that needs one asks for it by name,
/// which makes the dependency visible in the intent, in the audit log, and in the approval prompt.
///
/// ## The limitation, stated plainly
///
/// This controls what is *handed* to a child. It cannot control what the child then does for
/// itself. An interactive login shell sources the user's `.zshrc`, and if that file exports a
/// token the token is back — sanitising the inherited copy did not remove it from the machine.
/// The control that still holds in that case is `SecretRedactor`: the value is registered as a
/// literal at start-up, so it is removed from logs and from anything sent to a model wherever it
/// resurfaces. Any child process can also read `/etc/*`, the user's dotfiles and the keychain
/// prompt like any other process the user runs; a sandbox is the only thing that changes that,
/// and the robot does not have one.
public struct EnvironmentPolicy: Sendable, Hashable, Codable {

    /// Whether credential-shaped variables are passed to children.
    public var inheritsCredentials: Bool
    /// Variables always removed, whatever their name looks like.
    public var alwaysRemoved: Set<String>
    /// Variables always kept, even if the name looks credential-shaped.
    public var alwaysKept: Set<String>

    public init(
        inheritsCredentials: Bool = false,
        alwaysRemoved: Set<String> = [],
        alwaysKept: Set<String> = []
    ) {
        self.inheritsCredentials = inheritsCredentials
        self.alwaysRemoved = alwaysRemoved
        self.alwaysKept = alwaysKept
    }

    /// Written out because synthesized decoding ignores initializer defaults, and because the
    /// permissive value must be the one a caller has to spell out.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            inheritsCredentials: try container.decode(Bool.self, forKey: .inheritsCredentials, default: false),
            alwaysRemoved: try container.decode(Set<String>.self, forKey: .alwaysRemoved, default: []),
            alwaysKept: try container.decode(Set<String>.self, forKey: .alwaysKept, default: [])
        )
    }

    /// The default: no credentials, and never the robot's own reasoning key.
    ///
    /// `ANTHROPIC_API_KEY` is called out by name rather than left to the pattern, because the
    /// robot's own credential reaching a command the robot ran would be the most embarrassing
    /// version of this bug.
    public static let `default` = EnvironmentPolicy(
        inheritsCredentials: false,
        alwaysRemoved: ["ANTHROPIC_API_KEY", "AIROBOT_REASONING_KEY"]
    )

    /// Everything, for a caller that has decided it wants that.
    public static let inheritEverything = EnvironmentPolicy(inheritsCredentials: true)

    /// Apply the policy to an environment.
    public func sanitized(_ environment: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(environment.count)
        for (name, value) in environment {
            if alwaysRemoved.contains(name) { continue }
            if alwaysKept.contains(name) {
                result[name] = value
                continue
            }
            if !inheritsCredentials, SecretRedactor.isCredentialName(name) { continue }
            result[name] = value
        }
        return result
    }

    /// The names this policy would strip from an environment. For reporting, never the values.
    public func removedNames(from environment: [String: String]) -> [String] {
        environment.keys.filter { name in
            if alwaysRemoved.contains(name) { return true }
            if alwaysKept.contains(name) { return false }
            return !inheritsCredentials && SecretRedactor.isCredentialName(name)
        }.sorted()
    }
}
