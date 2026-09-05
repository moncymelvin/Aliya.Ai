import Foundation
import RobotKit
import RobotMacOS
import RobotReasoning

/// Where the robot gets an external reasoning provider, and its credential.
///
/// The composition root, not the provider, decides where a key comes from: `RobotReasoning`
/// depends on nothing but `RobotKit` and has no business reaching into the keychain, and
/// `CredentialStore` lives in the macOS layer. Keeping the lookup here is what lets the provider
/// stay replaceable — a different vendor's provider is constructed the same way, from the same
/// named credential, without either module knowing about the other.
public enum ReasoningProviderFactory {

    /// The credential the built-in provider uses.
    public static let anthropicKeyName = "ANTHROPIC_API_KEY"

    /// Resolve a provider, preferring the keychain over the environment.
    ///
    /// Returns nil when no credential is available, which is the correct outcome rather than an
    /// error: external reasoning is optional, and a robot with no key should run locally rather
    /// than refuse to start.
    public static func anthropic(
        model: String = "claude-opus-5",
        store: CredentialStore = CredentialStore(),
        logger: RobotLogger = .disabled
    ) -> AnthropicReasoningProvider? {
        guard let resolved = store.resolve(anthropicKeyName) else { return nil }

        if resolved.source == .environment {
            // Worth saying once. A key in the environment is inherited by every process the
            // user's shell starts, not just this one.
            logger.notice("reasoning", "using a credential from the environment", [
                "credential": anthropicKeyName,
                "advice": "airobot credentials set \(anthropicKeyName) moves it into the keychain",
            ])
        }

        let resolvedModel = ProcessInfo.processInfo.environment["AIROBOT_REASONING_MODEL"] ?? model
        return AnthropicReasoningProvider(apiKey: resolved.value, model: resolvedModel, logger: logger)
    }
}
