import Foundation

/// What could be established about the process at the other end of a local connection.
///
/// Produced by the daemon's platform code in M2 (`getpeereid`, `LOCAL_PEERPID`, and the Security
/// framework), and consumed by `PeerIdentityPolicy` here. The split is deliberate: extracting the
/// identity needs a live socket and a system framework, while *deciding* on one is pure logic —
/// and the decision is the part that must be right, so it is the part that gets tested.
public struct PeerIdentity: Sendable, Hashable, Codable {

    /// The result of evaluating the peer's code signature.
    public enum SignatureState: String, Sendable, Hashable, Codable, CaseIterable {
        /// A valid signature was found and verified.
        case valid
        /// A signature was found and is broken, revoked, or does not verify.
        case invalid
        /// The binary carries no signature at all.
        case unsigned
        /// The signature could not be evaluated — the process exited mid-check, the Security
        /// framework returned an unexpected status, or the pid could not be resolved.
        ///
        /// Distinct from `unsigned` because they warrant different messages to the operator,
        /// though both fail closed.
        case indeterminate
    }

    /// Effective user id of the connecting process.
    public var userIdentifier: UInt32
    public var processIdentifier: Int32
    public var signatureState: SignatureState
    /// Apple Developer Team ID from the signature, when present.
    public var teamIdentifier: String?
    /// The signing identifier — usually the bundle id of the connecting binary.
    public var signingIdentifier: String?
    /// Whether the peer satisfied the designated requirement the daemon pinned.
    ///
    /// `nil` means the check was not performed or could not complete, which the policy treats as
    /// a failure rather than as an absence of evidence.
    public var satisfiesDesignatedRequirement: Bool?
    /// Path to the peer's executable, for the log. Never used for an authorization decision —
    /// a path is trivially forged by anything that can write to disk.
    public var executablePath: String?

    public init(
        userIdentifier: UInt32,
        processIdentifier: Int32,
        signatureState: SignatureState,
        teamIdentifier: String? = nil,
        signingIdentifier: String? = nil,
        satisfiesDesignatedRequirement: Bool? = nil,
        executablePath: String? = nil
    ) {
        self.userIdentifier = userIdentifier
        self.processIdentifier = processIdentifier
        self.signatureState = signatureState
        self.teamIdentifier = teamIdentifier
        self.signingIdentifier = signingIdentifier
        self.satisfiesDesignatedRequirement = satisfiesDesignatedRequirement
        self.executablePath = executablePath
    }

    /// A one-line rendering for the audit log.
    public var describedText: String {
        var parts = ["uid=\(userIdentifier)", "pid=\(processIdentifier)", "sig=\(signatureState.rawValue)"]
        if let teamIdentifier { parts.append("team=\(teamIdentifier)") }
        if let signingIdentifier { parts.append("id=\(signingIdentifier)") }
        if let satisfiesDesignatedRequirement {
            parts.append("dr=\(satisfiesDesignatedRequirement)")
        }
        if let executablePath { parts.append("path=\(executablePath)") }
        return parts.joined(separator: " ")
    }
}

/// Why a peer was refused.
public enum PeerDenialReason: String, Sendable, Hashable, Codable, CaseIterable {
    case userMismatch
    case signatureInvalid
    case signatureUnsigned
    case signatureIndeterminate
    case designatedRequirementNotSatisfied
    case teamNotAllowed
    case signingIdentifierNotAllowed
}

public enum PeerAuthorizationDecision: Sendable, Hashable {
    case allow
    case deny(reason: PeerDenialReason, detail: String)

    public var isAllowed: Bool {
        if case .allow = self { return true }
        return false
    }

    public var denialReason: PeerDenialReason? {
        if case .deny(let reason, _) = self { return reason }
        return nil
    }

    /// The error a refused peer is told, and the only thing it is told.
    ///
    /// Deliberately vague on the wire while the daemon's own log records the full detail: telling
    /// an unauthorized caller precisely which check it failed is free reconnaissance for anything
    /// probing the socket.
    public var rpcError: RPCError? {
        guard case .deny = self else { return nil }
        return RPCError(code: .unauthorized, message: "client is not authorized to control this robot")
    }
}

/// Decides whether a local peer may drive the robot.
///
/// ## What is actually verified
///
/// 1. **Effective user id** must equal the daemon's own. Filesystem permissions on the socket
///    already enforce this; checking it again costs nothing and does not depend on a directory
///    mode having been set correctly at install time.
/// 2. **Code signature validity.** A peer whose signature is invalid, absent, or could not be
///    evaluated is refused unless `allowUnsignedPeers` is explicitly set.
/// 3. **Designated requirement**, when `requiresDesignatedRequirement` is set: the peer must have
///    satisfied the requirement the daemon pinned. A `nil` answer — the check did not run, or did
///    not complete — is a failure, not a pass.
/// 4. **Team identifier**, when `allowedTeamIdentifiers` is non-empty.
/// 5. **Signing identifier**, when `allowedSigningIdentifiers` is non-empty.
///
/// Every check fails closed. The policy never infers permission from missing evidence, because
/// the failure mode of this component is a local process gaining control of a robot that can read
/// every window and synthesize every keystroke — socket permissions stop other *users*, and
/// nothing but this stops other *processes running as you*.
///
/// What is deliberately *not* used: the peer's executable path or process name. Both are trivially
/// forged by anything that can write a file, so they are recorded for the log and ignored for the
/// decision.
public struct PeerIdentityPolicy: Sendable, Hashable {
    public var expectedUserIdentifier: UInt32
    public var allowedTeamIdentifiers: Set<String>
    public var allowedSigningIdentifiers: Set<String>
    public var requiresDesignatedRequirement: Bool
    /// Permit peers that are unsigned or whose signature cannot be evaluated.
    ///
    /// For development only, and named so that enabling it is a visible act. `swift run` produces
    /// unsigned binaries, so without this there is no way to talk to a locally built daemon.
    public var allowUnsignedPeers: Bool

    public init(
        expectedUserIdentifier: UInt32,
        allowedTeamIdentifiers: Set<String> = [],
        allowedSigningIdentifiers: Set<String> = [],
        requiresDesignatedRequirement: Bool = true,
        allowUnsignedPeers: Bool = false
    ) {
        self.expectedUserIdentifier = expectedUserIdentifier
        self.allowedTeamIdentifiers = allowedTeamIdentifiers
        self.allowedSigningIdentifiers = allowedSigningIdentifiers
        self.requiresDesignatedRequirement = requiresDesignatedRequirement
        self.allowUnsignedPeers = allowUnsignedPeers
    }

    /// Production policy: same user, valid signature, pinned to a Team ID and the designated
    /// requirement.
    public static func pinned(
        userIdentifier: UInt32,
        teamIdentifier: String,
        signingIdentifiers: Set<String> = []
    ) -> PeerIdentityPolicy {
        PeerIdentityPolicy(
            expectedUserIdentifier: userIdentifier,
            allowedTeamIdentifiers: [teamIdentifier],
            allowedSigningIdentifiers: signingIdentifiers,
            requiresDesignatedRequirement: true,
            allowUnsignedPeers: false
        )
    }

    /// Development policy: same user only. Accepts the unsigned binaries `swift run` produces.
    public static func development(userIdentifier: UInt32) -> PeerIdentityPolicy {
        PeerIdentityPolicy(
            expectedUserIdentifier: userIdentifier,
            requiresDesignatedRequirement: false,
            allowUnsignedPeers: true
        )
    }

    public func evaluate(_ peer: PeerIdentity) -> PeerAuthorizationDecision {
        guard peer.userIdentifier == expectedUserIdentifier else {
            return .deny(
                reason: .userMismatch,
                detail: "peer uid \(peer.userIdentifier) != expected \(expectedUserIdentifier)"
            )
        }

        switch peer.signatureState {
        case .valid:
            break
        case .invalid:
            // Never waived, even in development. An invalid signature is a positive signal of
            // something wrong, not merely an absence of one.
            return .deny(reason: .signatureInvalid, detail: "peer code signature did not verify")
        case .unsigned:
            guard allowUnsignedPeers else {
                return .deny(reason: .signatureUnsigned, detail: "peer binary is unsigned")
            }
        case .indeterminate:
            guard allowUnsignedPeers else {
                return .deny(
                    reason: .signatureIndeterminate,
                    detail: "peer code signature could not be evaluated"
                )
            }
        }

        if requiresDesignatedRequirement {
            guard peer.satisfiesDesignatedRequirement == true else {
                return .deny(
                    reason: .designatedRequirementNotSatisfied,
                    detail: peer.satisfiesDesignatedRequirement == nil
                        ? "designated requirement was not evaluated"
                        : "peer did not satisfy the designated requirement"
                )
            }
        }

        if !allowedTeamIdentifiers.isEmpty {
            guard let team = peer.teamIdentifier, allowedTeamIdentifiers.contains(team) else {
                return .deny(
                    reason: .teamNotAllowed,
                    detail: "team \(peer.teamIdentifier ?? "<none>") is not in the allowed set"
                )
            }
        }

        if !allowedSigningIdentifiers.isEmpty {
            guard let identifier = peer.signingIdentifier,
                  allowedSigningIdentifiers.contains(identifier) else {
                return .deny(
                    reason: .signingIdentifierNotAllowed,
                    detail: "signing identifier \(peer.signingIdentifier ?? "<none>") is not in the allowed set"
                )
            }
        }

        return .allow
    }
}
