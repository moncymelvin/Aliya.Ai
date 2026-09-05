import Foundation

/// Decode a field, falling back to a default when the peer omitted it.
///
/// Swift's synthesized `Codable` conformance **ignores default values written in an
/// initializer**: a property declared `var dryRun: Bool = false` in `init(...)` is still
/// *required* by the generated `init(from:)`, and a payload that omits it fails to decode.
///
/// For an internal type that is a footgun. For a wire protocol it is a defect: a client author
/// reading `dryRun` documented as optional, or a browser bridge sending only the fields it cares
/// about, gets `invalid params` for a message that should have been accepted. Every params type
/// with a documented default therefore spells out its `init(from:)` using this helper.
///
/// It lives in `RobotKit` rather than in the protocol module because the same trap catches any
/// domain type that is persisted or configured — an access profile read from a file is the same
/// problem as a params object read from a socket.
public extension KeyedDecodingContainer {
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key, default defaultValue: T) throws -> T {
        // `decodeIfPresent` returns nil both for an absent key and for an explicit JSON null.
        // Treating both as "use the default" is the forgiving behaviour a caller expects.
        try decodeIfPresent(type, forKey: key) ?? defaultValue
    }
}
