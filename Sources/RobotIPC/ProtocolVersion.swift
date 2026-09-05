import Foundation

/// Version of the control protocol.
///
/// A single integer rather than semver: the only question that matters on connect is "can these
/// two speak to each other", and the answer for a protocol this young is "only if they match".
///
/// A client and daemon from different builds of a fast-moving project must not half-work. A
/// mismatched pair that appears to connect and then fails on the third method call is far harder
/// to diagnose than one that refuses at the handshake and names both versions.
public enum ProtocolVersion {
    /// Bump on any change to method names, payload shapes or semantics.
    public static let current = 1

    /// Versions this build can talk to. Widen this — rather than bumping `current` — when a
    /// change is genuinely additive and old peers keep working.
    public static let supported: Set<Int> = [1]

    public static func isCompatible(_ version: Int) -> Bool {
        supported.contains(version)
    }

    public static func mismatchError(peerVersion: Int) -> RPCError {
        RPCError(
            code: .protocolVersionMismatch,
            message: "incompatible protocol version",
            data: [
                "peerVersion": .int(peerVersion),
                "thisVersion": .int(current),
                "supported": .array(supported.sorted().map { .int($0) }),
            ]
        )
    }
}
