import Foundation
import Testing
@testable import RobotIPC

@Suite("Peer identity policy")
struct PeerIdentityPolicyTests {

    private let ourUID: UInt32 = 501
    private let ourTeam = "ABCDE12345"

    private func peer(
        uid: UInt32 = 501,
        signature: PeerIdentity.SignatureState = .valid,
        team: String? = "ABCDE12345",
        signingIdentifier: String? = "com.airobot.app",
        designatedRequirement: Bool? = true
    ) -> PeerIdentity {
        PeerIdentity(
            userIdentifier: uid,
            processIdentifier: 4242,
            signatureState: signature,
            teamIdentifier: team,
            signingIdentifier: signingIdentifier,
            satisfiesDesignatedRequirement: designatedRequirement,
            executablePath: "/Applications/AIRobot.app/Contents/Helpers/airobot"
        )
    }

    private var pinned: PeerIdentityPolicy {
        .pinned(userIdentifier: ourUID, teamIdentifier: ourTeam)
    }

    // MARK: The happy path

    @Test("A same-user, correctly signed peer is allowed")
    func allowsMatchingPeer() {
        #expect(pinned.evaluate(peer()).isAllowed)
    }

    // MARK: Fail-closed matrix

    @Test("A different user is refused")
    func refusesOtherUsers() {
        // Socket permissions already enforce this; checking again costs nothing and does not
        // depend on a directory mode having been set correctly at install time.
        #expect(pinned.evaluate(peer(uid: 502)).denialReason == .userMismatch)
        #expect(pinned.evaluate(peer(uid: 0)).denialReason == .userMismatch)
    }

    @Test("An invalid signature is refused even in development")
    func refusesInvalidSignatureAlways() {
        // An invalid signature is positive evidence of something wrong, not merely an absence
        // of evidence, so it is never waived.
        #expect(pinned.evaluate(peer(signature: .invalid)).denialReason == .signatureInvalid)

        let development = PeerIdentityPolicy.development(userIdentifier: ourUID)
        #expect(development.evaluate(peer(signature: .invalid)).denialReason == .signatureInvalid)
    }

    @Test("An unsigned peer is refused under the pinned policy")
    func refusesUnsignedUnderPinnedPolicy() {
        #expect(pinned.evaluate(peer(signature: .unsigned, team: nil, signingIdentifier: nil, designatedRequirement: false))
            .denialReason == .signatureUnsigned)
    }

    @Test("A signature that could not be evaluated is refused, not assumed good")
    func failsClosedOnIndeterminateSignature() {
        // The whole discipline: never infer permission from missing evidence. The failure mode
        // here is a local process gaining control of a robot that can read every window.
        #expect(pinned.evaluate(peer(signature: .indeterminate)).denialReason == .signatureIndeterminate)
    }

    @Test("An unevaluated designated requirement is a failure, not a pass")
    func failsClosedOnMissingDesignatedRequirement() {
        #expect(pinned.evaluate(peer(designatedRequirement: nil)).denialReason == .designatedRequirementNotSatisfied)
        #expect(pinned.evaluate(peer(designatedRequirement: false)).denialReason == .designatedRequirementNotSatisfied)
    }

    @Test("A peer from another team is refused")
    func refusesOtherTeams() {
        #expect(pinned.evaluate(peer(team: "ZZZZZ99999")).denialReason == .teamNotAllowed)
        #expect(pinned.evaluate(peer(team: nil)).denialReason == .teamNotAllowed)
    }

    @Test("A signing identifier outside the allowed set is refused")
    func refusesUnexpectedSigningIdentifier() {
        let policy = PeerIdentityPolicy.pinned(
            userIdentifier: ourUID, teamIdentifier: ourTeam, signingIdentifiers: ["com.airobot.app"]
        )
        #expect(policy.evaluate(peer(signingIdentifier: "com.airobot.app")).isAllowed)
        #expect(policy.evaluate(peer(signingIdentifier: "com.example.other")).denialReason == .signingIdentifierNotAllowed)
        #expect(policy.evaluate(peer(signingIdentifier: nil)).denialReason == .signingIdentifierNotAllowed)
    }

    @Test("An empty allow-list means that check is not performed")
    func emptyAllowListSkipsTheCheck() {
        let policy = PeerIdentityPolicy(
            expectedUserIdentifier: ourUID,
            allowedTeamIdentifiers: [],
            allowedSigningIdentifiers: [],
            requiresDesignatedRequirement: true
        )
        #expect(policy.evaluate(peer(team: nil, signingIdentifier: nil)).isAllowed)
    }

    // MARK: Development policy

    @Test("The development policy accepts unsigned binaries from the same user")
    func developmentPolicyAllowsUnsigned() {
        // `swift run` produces unsigned binaries, so without this there is no way to talk to a
        // locally built daemon at all.
        let development = PeerIdentityPolicy.development(userIdentifier: ourUID)
        #expect(development.evaluate(peer(signature: .unsigned, team: nil, signingIdentifier: nil, designatedRequirement: nil)).isAllowed)
        #expect(development.evaluate(peer(signature: .indeterminate, designatedRequirement: nil)).isAllowed)
    }

    @Test("The development policy still refuses another user")
    func developmentPolicyStillChecksUser() {
        let development = PeerIdentityPolicy.development(userIdentifier: ourUID)
        #expect(development.evaluate(peer(uid: 999, signature: .unsigned)).denialReason == .userMismatch)
    }

    @Test("Production defaults are strict")
    func pinnedPolicyDefaultsAreStrict() {
        // The defaults are the thing most likely to be relied on without being read, so they
        // have to be the safe ones.
        #expect(pinned.requiresDesignatedRequirement)
        #expect(!pinned.allowUnsignedPeers)
        #expect(pinned.allowedTeamIdentifiers == [ourTeam])
    }

    // MARK: What is refused, and what the peer is told

    @Test("A refused peer learns nothing about which check it failed")
    func denialLeaksNothing() {
        // The daemon's own log records the detail; telling an unauthorized caller precisely
        // which check it failed is free reconnaissance for anything probing the socket.
        let decision = pinned.evaluate(peer(uid: 999))
        let error = try? #require(decision.rpcError)
        #expect(error?.errorCode == .unauthorized)
        #expect(error?.data == nil)
        #expect(error?.message.contains("999") == false)
        #expect(error?.message.contains("uid") == false)
    }

    @Test("An allowed peer produces no error")
    func allowProducesNoError() {
        #expect(pinned.evaluate(peer()).rpcError == nil)
    }

    @Test("The executable path is recorded but never decides the outcome")
    func pathIsNeverAuthoritative() {
        // A path is trivially forged by anything that can write a file.
        let honest = peer()
        var suspicious = peer()
        suspicious.executablePath = "/tmp/definitely-not-airobot"
        #expect(pinned.evaluate(honest).isAllowed)
        #expect(pinned.evaluate(suspicious).isAllowed)

        // It does appear in the audit line, which is where it belongs.
        #expect(suspicious.describedText.contains("/tmp/definitely-not-airobot"))
        #expect(suspicious.describedText.contains("uid=501"))
        #expect(suspicious.describedText.contains("sig=valid"))
    }

    @Test("Checks are ordered so the cheapest and most decisive runs first")
    func userCheckPrecedesSignatureCheck() {
        // A peer failing several checks reports the user mismatch, which is the one an operator
        // can act on without a code-signing tool.
        #expect(pinned.evaluate(peer(uid: 999, signature: .invalid, team: nil, designatedRequirement: nil))
            .denialReason == .userMismatch)
    }

    @Test("Identities round trip, so a decision can be recorded in the audit log")
    func identityIsCodable() throws {
        let original = peer()
        let data = try RPCCodec.encoder.encode(original)
        #expect(try RPCCodec.decoder.decode(PeerIdentity.self, from: data) == original)
    }
}
