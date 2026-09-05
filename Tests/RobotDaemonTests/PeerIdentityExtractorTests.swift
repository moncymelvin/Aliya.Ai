import Darwin
import Foundation
import RobotIPC
import Testing
@testable import RobotDaemon

/// Exercised against real sockets and this process's real code signature.
///
/// A mock here would prove nothing: the whole risk in this component is that the kernel and the
/// Security framework behave differently from what the code assumes, and only real calls can
/// contradict that.
@Suite("Peer identity extraction", .serialized)
struct PeerIdentityExtractorTests {

    /// A connected pair, both ends this process.
    private func connectedPair() throws -> (Int32, Int32) {
        var descriptors: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw TestClientError.failed("socketpair: \(errno)")
        }
        return (descriptors[0], descriptors[1])
    }

    @Test("The kernel reports our own uid for a local peer")
    func extractsUserIdentifier() throws {
        let (a, b) = try connectedPair()
        defer { close(a); close(b) }
        #expect(PeerIdentityExtractor.peerUserIdentifier(a) == UInt32(getuid()))
    }

    @Test("The peer pid is available, for the log")
    func extractsProcessIdentifier() throws {
        let (a, b) = try connectedPair()
        defer { close(a); close(b) }
        #expect(PeerIdentityExtractor.peerProcessIdentifier(a) == getpid())
    }

    @Test("An audit token is available and is a full token")
    func extractsAuditToken() throws {
        // The audit token is what makes the identity check TOCTOU-safe: it names a process
        // *instance*, so a recycled pid cannot be substituted between accept and the check.
        let (a, b) = try connectedPair()
        defer { close(a); close(b) }
        let token = try #require(PeerIdentityExtractor.peerAuditToken(a))
        // A zeroed token would mean the option succeeded but told us nothing.
        let bytes = withUnsafeBytes(of: token) { Array($0) }
        #expect(bytes.count == 32)
        #expect(bytes.contains { $0 != 0 })
    }

    @Test("A full identity is established for a live local peer")
    func extractsFullIdentity() throws {
        let (a, b) = try connectedPair()
        defer { close(a); close(b) }

        let identity = PeerIdentityExtractor.identity(forConnectedSocket: a)
        #expect(identity.userIdentifier == UInt32(getuid()))
        #expect(identity.processIdentifier == getpid())
        // The test binary is ad-hoc signed by the linker on arm64, so the signature verifies
        // even though it carries no team.
        #expect(identity.signatureState == .valid)
        #expect(identity.signingIdentifier != nil)
        #expect(identity.executablePath != nil)
    }

    @Test("An unconnected descriptor yields an indeterminate identity, never a pass")
    func failsClosedOnBadDescriptor() {
        // Fail-closed is the whole discipline: nothing may treat missing evidence as permission.
        let identity = PeerIdentityExtractor.identity(forConnectedSocket: -1)
        #expect(identity.signatureState == .indeterminate)

        let policy = PeerIdentityPolicy.pinned(userIdentifier: UInt32(getuid()), teamIdentifier: "ANY")
        #expect(!policy.evaluate(identity).isAllowed)
        // Even the permissive development policy refuses it, because the uid is unknown too.
        #expect(!PeerIdentityPolicy.development(userIdentifier: UInt32(getuid())).evaluate(identity).isAllowed)
    }

    @Test("A closed descriptor does not produce a valid identity")
    func failsClosedOnClosedDescriptor() throws {
        let (a, b) = try connectedPair()
        close(a)
        close(b)
        #expect(PeerIdentityExtractor.identity(forConnectedSocket: a).signatureState != .valid)
    }

    @Test("This process satisfies a requirement it meets, and fails one it does not")
    func evaluatesDesignatedRequirement() throws {
        let (a, b) = try connectedPair()
        defer { close(a); close(b) }

        // An ad-hoc signed binary has no Apple anchor, so a team-pinned requirement must fail.
        let teamRequirement = try #require(PeerIdentityExtractor.requirement(forTeamIdentifier: "ABCDE12345"))
        let pinned = PeerIdentityExtractor.identity(forConnectedSocket: a, requirement: teamRequirement)
        #expect(pinned.satisfiesDesignatedRequirement == false)

        // A requirement this binary does satisfy, to prove the check is not simply always false.
        let identifier = try #require(pinned.signingIdentifier)
        let selfRequirement = try #require(
            PeerIdentityExtractor.makeRequirement("identifier \"\(identifier)\"")
        )
        let matched = PeerIdentityExtractor.identity(forConnectedSocket: a, requirement: selfRequirement)
        #expect(matched.satisfiesDesignatedRequirement == true)
    }

    @Test("Without a requirement the field stays nil, and the policy treats that as a failure")
    func unevaluatedRequirementIsAFailure() throws {
        let (a, b) = try connectedPair()
        defer { close(a); close(b) }

        let identity = PeerIdentityExtractor.identity(forConnectedSocket: a)
        #expect(identity.satisfiesDesignatedRequirement == nil)

        let strict = PeerIdentityPolicy(
            expectedUserIdentifier: UInt32(getuid()),
            requiresDesignatedRequirement: true
        )
        #expect(strict.evaluate(identity).denialReason == .designatedRequirementNotSatisfied)
    }

    @Test("Signature status mapping distinguishes unsigned from invalid")
    func mapsSignatureStatuses() {
        // Unsigned may be waived in development; invalid never is, because it is positive
        // evidence of tampering rather than an absence of evidence.
        #expect(PeerIdentityExtractor.signatureState(for: errSecSuccess) == .valid)
        #expect(PeerIdentityExtractor.signatureState(for: OSStatus(errSecCSUnsigned)) == .unsigned)
        #expect(PeerIdentityExtractor.signatureState(for: OSStatus(errSecCSSignatureFailed)) == .invalid)
        #expect(PeerIdentityExtractor.signatureState(for: OSStatus(errSecCSStaticCodeChanged)) == .invalid)
        // Anything unrecognised is "we do not know", never "probably fine".
        #expect(PeerIdentityExtractor.signatureState(for: -12345) == .indeterminate)
    }

    @Test("The real identity of this process is refused by a team-pinned policy")
    func realProcessRefusedByPinnedPolicy() throws {
        // End to end against the real signature: an ad-hoc binary is not a team-signed one, and
        // the production policy must say so.
        let (a, b) = try connectedPair()
        defer { close(a); close(b) }

        let requirement = PeerIdentityExtractor.requirement(forTeamIdentifier: "ABCDE12345")
        let identity = PeerIdentityExtractor.identity(forConnectedSocket: a, requirement: requirement)
        let policy = PeerIdentityPolicy.pinned(userIdentifier: UInt32(getuid()), teamIdentifier: "ABCDE12345")

        let decision = policy.evaluate(identity)
        #expect(!decision.isAllowed)
        #expect(decision.denialReason == .designatedRequirementNotSatisfied
            || decision.denialReason == .teamNotAllowed)
    }

    @Test("The same real identity is accepted by the development policy")
    func realProcessAcceptedByDevelopmentPolicy() throws {
        let (a, b) = try connectedPair()
        defer { close(a); close(b) }
        let identity = PeerIdentityExtractor.identity(forConnectedSocket: a)
        #expect(PeerIdentityPolicy.development(userIdentifier: UInt32(getuid())).evaluate(identity).isAllowed)
    }

    @Test("A different uid is refused whatever the signature says")
    func otherUserAlwaysRefused() throws {
        let (a, b) = try connectedPair()
        defer { close(a); close(b) }
        var identity = PeerIdentityExtractor.identity(forConnectedSocket: a)
        identity.userIdentifier = identity.userIdentifier &+ 1

        #expect(PeerIdentityPolicy.development(userIdentifier: UInt32(getuid()))
            .evaluate(identity).denialReason == .userMismatch)
    }
}
