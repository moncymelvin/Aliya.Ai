import Foundation

/// A JSON-RPC 2.0 request identifier.
///
/// The spec permits a string or a number. Both are supported because clients written later — a
/// browser extension, an editor plugin — will pick whichever their runtime makes natural, and
/// rejecting one of them would be a gratuitous interoperability failure.
public enum RPCID: Sendable, Hashable, Codable, CustomStringConvertible {
    case string(String)
    case number(Int)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "id must be a string or a number"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        }
    }

    public var description: String {
        switch self {
        case .string(let value): return value
        case .number(let value): return String(value)
        }
    }
}

/// The wire form of every message, in both directions.
///
/// Deliberately permissive in shape and strict in validation: decoding accepts anything
/// structurally JSON-RPC-ish, and `MessageValidator` decides whether it is a legal request,
/// notification or response. Splitting those two steps means a peer that sends nonsense gets a
/// precise, quotable error rather than a decode failure with no context.
public struct RPCEnvelope: Sendable, Hashable {
    public static let version = "2.0"

    public var jsonrpc: String
    public var id: RPCID?
    public var method: String?
    public var params: JSONValue?
    /// Present — possibly as JSON `null` — on a successful response, and absent otherwise.
    /// The distinction between "absent" and "present and null" is load-bearing, which is why this
    /// type has a hand-written `Codable` conformance (see below).
    public var result: JSONValue?
    public var error: RPCError?

    public init(
        jsonrpc: String = RPCEnvelope.version,
        id: RPCID? = nil,
        method: String? = nil,
        params: JSONValue? = nil,
        result: JSONValue? = nil,
        error: RPCError? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.params = params
        self.result = result
        self.error = error
    }

    // MARK: Constructors

    public static func request(id: RPCID, method: RobotMethod, params: JSONValue? = nil) -> RPCEnvelope {
        RPCEnvelope(id: id, method: method.rawValue, params: params)
    }

    public static func request<P: Encodable>(id: RPCID, method: RobotMethod, params: P) throws -> RPCEnvelope {
        RPCEnvelope(id: id, method: method.rawValue, params: try JSONValue(encoding: params))
    }

    public static func notification(method: RobotMethod, params: JSONValue? = nil) -> RPCEnvelope {
        RPCEnvelope(method: method.rawValue, params: params)
    }

    public static func notification<P: Encodable>(method: RobotMethod, params: P) throws -> RPCEnvelope {
        RPCEnvelope(method: method.rawValue, params: try JSONValue(encoding: params))
    }

    public static func response(id: RPCID, result: JSONValue) -> RPCEnvelope {
        RPCEnvelope(id: id, result: result)
    }

    public static func response<R: Encodable>(id: RPCID, result: R) throws -> RPCEnvelope {
        RPCEnvelope(id: id, result: try JSONValue(encoding: result))
    }

    public static func failure(id: RPCID?, error: RPCError) -> RPCEnvelope {
        RPCEnvelope(id: id, error: error)
    }
}

// MARK: - Codable

extension RPCEnvelope: Codable {
    private enum CodingKeys: String, CodingKey {
        case jsonrpc, id, method, params, result, error
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        jsonrpc = try container.decodeIfPresent(String.self, forKey: .jsonrpc) ?? ""
        id = try container.decodeIfPresent(RPCID.self, forKey: .id)
        method = try container.decodeIfPresent(String.self, forKey: .method)
        params = try container.decodeIfPresent(JSONValue.self, forKey: .params)
        error = try container.decodeIfPresent(RPCError.self, forKey: .error)

        // `decodeIfPresent` cannot distinguish an absent key from an explicit JSON `null`, and
        // here that difference decides whether the message is a successful response at all.
        // `contains` is the only way to tell them apart.
        if container.contains(.result) {
            result = try container.decode(JSONValue.self, forKey: .result)
        } else {
            result = nil
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        try container.encodeIfPresent(id, forKey: .id)
        try container.encodeIfPresent(method, forKey: .method)
        try container.encodeIfPresent(params, forKey: .params)
        // Encoded unconditionally when set, so that `result: null` survives the round trip.
        if let result { try container.encode(result, forKey: .result) }
        try container.encodeIfPresent(error, forKey: .error)
    }
}
