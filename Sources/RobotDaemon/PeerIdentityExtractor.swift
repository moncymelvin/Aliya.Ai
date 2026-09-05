import Darwin
import Foundation
import RobotIPC
import RobotKit
import Security

/// Establishes who is on the other end of a connected Unix socket.
///
/// This is the security boundary of the whole daemon. Everything above it — the router, the
/// action engine, the robot — assumes the peer has already been vetted, so a mistake here is not
/// a bug in one feature, it is unmediated control of a machine.
///
/// ## Why the audit token rather than the pid
///
/// The obvious implementation reads `LOCAL_PEERPID` and asks the Security framework about that
/// pid. It has a real hole: a pid identifies a *slot*, not a process. Between `accept()` and the
/// signature check the peer can exit and its pid be reused, and the daemon then validates a
/// different process than the one it is talking to. The window is small and entirely winnable by
/// something trying.
///
/// `LOCAL_PEERTOKEN` returns an `audit_token_t`, which identifies a specific process *instance*
/// — it carries a pidversion that a recycled pid will not match. `kSecGuestAttributeAudit`
/// accepts it directly. The pid is still read, but only for the log.
///
/// ## Failure is always closed
///
/// Every path that cannot establish something returns a state the policy refuses. There is no
/// branch here that treats missing evidence as permission.
public enum PeerIdentityExtractor {

    /// Read the peer's identity from a connected socket.
    ///
    /// Never throws: an identity that could not be established is expressed as
    /// `.indeterminate`, which `PeerIdentityPolicy` refuses unless explicitly configured for
    /// development. Throwing would invite a caller to `try?` it into an allow.
    public static func identity(
        forConnectedSocket fd: Int32,
        requirement: SecRequirement? = nil
    ) -> PeerIdentity {
        let uid = peerUserIdentifier(fd)
        let pid = peerProcessIdentifier(fd)

        guard let uid else {
            // Without a uid there is nothing to check the peer against at all.
            return PeerIdentity(
                userIdentifier: UInt32.max,
                processIdentifier: pid ?? -1,
                signatureState: .indeterminate
            )
        }

        guard let token = peerAuditToken(fd) else {
            return PeerIdentity(
                userIdentifier: uid,
                processIdentifier: pid ?? -1,
                signatureState: .indeterminate
            )
        }

        return codeIdentity(auditToken: token, uid: uid, pid: pid ?? -1, requirement: requirement)
    }

    // MARK: - Kernel-provided credentials

    /// Effective uid of the peer, straight from the kernel. Not forgeable by the peer.
    public static func peerUserIdentifier(_ fd: Int32) -> UInt32? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        return UInt32(uid)
    }

    /// Peer pid. Recorded for the audit log only — see the note above on pid reuse.
    public static func peerProcessIdentifier(_ fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 else { return nil }
        return pid
    }

    /// Peer audit token: the identity of a specific process instance.
    public static func peerAuditToken(_ fd: Int32) -> audit_token_t? {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        let result = withUnsafeMutablePointer(to: &token) { pointer in
            getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, pointer, &length)
        }
        guard result == 0, length == socklen_t(MemoryLayout<audit_token_t>.size) else { return nil }
        return token
    }

    // MARK: - Code signature

    /// Evaluate the peer's code signature.
    static func codeIdentity(
        auditToken: audit_token_t,
        uid: UInt32,
        pid: pid_t,
        requirement: SecRequirement?
    ) -> PeerIdentity {
        var identity = PeerIdentity(
            userIdentifier: uid,
            processIdentifier: pid,
            signatureState: .indeterminate
        )

        let tokenData = withUnsafeBytes(of: auditToken) { Data($0) }
        var code: SecCode?
        let guestStatus = SecCodeCopyGuestWithAttributes(
            nil,
            [kSecGuestAttributeAudit: tokenData] as CFDictionary,
            [],
            &code
        )

        guard guestStatus == errSecSuccess, let code else {
            // The process is gone, or the kernel would not vouch for it. Either way we cannot
            // say who it is.
            return identity
        }

        // Dynamic validity: this checks the *running* process, not merely the file on disk, so a
        // binary that was tampered with after launch does not pass.
        identity.signatureState = signatureState(for: SecCodeCheckValidity(code, [], nil))

        // Signing attributes come from the static code derived from the running one.
        var staticCode: SecStaticCode?
        if SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode {
            var information: CFDictionary?
            let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
            if SecCodeCopySigningInformation(staticCode, flags, &information) == errSecSuccess,
               let dictionary = information as? [String: Any] {
                identity.teamIdentifier = dictionary[kSecCodeInfoTeamIdentifier as String] as? String
                identity.signingIdentifier = dictionary[kSecCodeInfoIdentifier as String] as? String
            }
            identity.executablePath = executablePath(for: staticCode)
        }

        if let requirement {
            // `nil` would mean "not evaluated", which the policy treats as a failure. Recording
            // an explicit true/false here is what lets the policy distinguish "checked and
            // failed" from "never checked".
            identity.satisfiesDesignatedRequirement =
                SecCodeCheckValidity(code, [], requirement) == errSecSuccess
        }

        return identity
    }

    /// Map a `SecCodeCheckValidity` status onto the policy's vocabulary.
    ///
    /// The distinction that matters is between *unsigned* — a plain binary, which a development
    /// policy may accept — and *invalid*, which is positive evidence of tampering and is never
    /// waived.
    static func signatureState(for status: OSStatus) -> PeerIdentity.SignatureState {
        switch status {
        case errSecSuccess:
            return .valid
        case OSStatus(errSecCSUnsigned):
            return .unsigned
        case OSStatus(errSecCSSignatureFailed),
             OSStatus(errSecCSSignatureInvalid),
             OSStatus(errSecCSSignatureNotVerifiable),
             OSStatus(errSecCSSignatureUnsupported),
             OSStatus(errSecCSStaticCodeChanged),
             OSStatus(errSecCSBadObjectFormat):
            return .invalid
        default:
            // Anything unrecognised is "we do not know", never "probably fine".
            return .indeterminate
        }
    }

    private static func executablePath(for staticCode: SecStaticCode) -> String? {
        var url: CFURL?
        guard SecCodeCopyPath(staticCode, [], &url) == errSecSuccess else { return nil }
        return (url as URL?)?.path
    }

    // MARK: - Requirements

    /// Build the requirement a peer must satisfy.
    ///
    /// `anchor apple generic` establishes the certificate chain terminates at Apple's root, and
    /// the leaf OU check pins the Team ID. Together they mean a peer must be a binary signed by
    /// this developer account — not merely *a* validly signed binary, which every app on the
    /// machine is.
    public static func requirement(forTeamIdentifier team: String) -> SecRequirement? {
        makeRequirement("anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"")
    }

    public static func makeRequirement(_ text: String) -> SecRequirement? {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else {
            return nil
        }
        return requirement
    }
}
