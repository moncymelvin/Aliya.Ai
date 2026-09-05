import Foundation
import RobotKit
import Security

/// Named credentials, kept in the login keychain rather than in the environment.
///
/// The environment is the wrong place for a secret and always has been: it is inherited by every
/// child process, it is visible to anything that can read `/proc`-equivalents for the user, it
/// ends up in crash reports, and on a developer's machine it is populated by a shell profile that
/// nobody audits. The robot needs credentials — a reasoning provider's API key, and later
/// whatever an adapter needs — so it should ask for them by name from somewhere that requires an
/// explicit grant.
///
/// The keychain gives that: values are encrypted at rest, access is scoped to this application,
/// and macOS asks the user the first time an unfamiliar binary reads one. Nothing here prints,
/// logs or returns a value except to the caller that asked for it by name, and every value read
/// is registered with `SecretRegistry` so it is redacted everywhere else.
public struct CredentialStore: Sendable {

    /// Keychain service name. One namespace for everything the robot stores.
    public static let service = "com.airobot.credentials"

    private let service: String

    public init(service: String = CredentialStore.service) {
        self.service = service
    }

    // MARK: - Reading

    /// Fetch a credential by name, or nil if it is not stored.
    ///
    /// The value is registered as a redaction literal on the way out, so that even if a caller
    /// later puts it somewhere careless it does not survive into a log or a model prompt.
    public func value(for name: String) -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = withUnsafeMutablePointer(to: &item) {
            SecItemCopyMatching(query as CFDictionary, $0)
        }
        query.removeAll()

        guard status == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }

        SecretRegistry.register([name: value])
        return value
    }

    /// The names stored, never the values.
    public func names() -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var items: CFTypeRef?
        let status = withUnsafeMutablePointer(to: &items) {
            SecItemCopyMatching(query as CFDictionary, $0)
        }
        guard status == errSecSuccess, let entries = items as? [[String: Any]] else { return [] }
        return entries.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    // MARK: - Writing

    /// Store or replace a credential.
    ///
    /// `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`: a robot that can act on the machine has no
    /// business having its credentials synced to another one, and there is no case where it needs
    /// to read them while the machine is locked — it cannot see the screen then either.
    public func set(_ value: String, for name: String) throws {
        guard !value.isEmpty else { throw RobotError.invalidArgument("a credential cannot be empty") }
        let data = Data(value.utf8)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]

        let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updated == errSecSuccess {
            SecretRegistry.register([name: value])
            return
        }
        guard updated == errSecItemNotFound else {
            throw RobotError.internalError("keychain update failed (\(updated))")
        }

        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(insert as CFDictionary, nil)
        guard added == errSecSuccess else {
            throw RobotError.internalError("keychain add failed (\(added))")
        }
        SecretRegistry.register([name: value])
    }

    @discardableResult
    public func remove(_ name: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
        ]
        return SecItemDelete(query as CFDictionary) == errSecSuccess
    }

    // MARK: - Resolution

    /// Look a credential up in the keychain, then in the environment.
    ///
    /// The environment remains a fallback because a great deal of tooling supplies keys that way
    /// and refusing to read them would just mean the robot did not work. What it does *not* do is
    /// stay quiet about it: an environment-sourced credential is registered for redaction and
    /// reported by `doctor` as living somewhere every child process can see.
    public func resolve(_ name: String, environmentFallback: Bool = true) -> (value: String, source: Source)? {
        if let value = value(for: name) { return (value, .keychain) }
        guard environmentFallback,
              let value = ProcessInfo.processInfo.environment[name],
              !value.isEmpty else { return nil }
        SecretRegistry.register([name: value])
        return (value, .environment)
    }

    public enum Source: String, Sendable {
        case keychain
        case environment
    }
}
