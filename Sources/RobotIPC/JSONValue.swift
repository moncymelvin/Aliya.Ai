import Foundation

/// A JSON document as a Swift value.
///
/// The protocol needs to move payloads around without knowing every method's schema: an envelope
/// has to be read, routed and logged before anyone decides what its `params` mean. `JSONValue` is
/// that intermediate representation.
///
/// It also lets the protocol carry documents whose schema is owned by an endpoint rather than by
/// the wire — a stored skill, for instance, belongs to `RobotSkills`, and `RobotIPC` has no
/// business knowing its shape. Treating it as an opaque document is what keeps this module's
/// dependency list down to `RobotKit`.
public enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

// MARK: - Codable

extension JSONValue: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            self = .null
            return
        }
        // Order matters. `Bool` is tried before the numeric cases because JSON `true` would
        // otherwise be a decode failure rather than a bool, and `Int` before `Double` so that
        // integers survive the round trip exactly — a generation counter re-encoded as `4.0`
        // would break the event cursor.
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "value is not valid JSON"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

// MARK: - Bridging to and from Codable payloads

extension JSONValue {

    /// Convert any `Encodable` payload into a `JSONValue`.
    public init<T: Encodable>(encoding value: T) throws {
        let data = try RPCCodec.encoder.encode(EncodeBox(v: value))
        self = try RPCCodec.decoder.decode(DecodeBox<JSONValue>.self, from: data).v
    }

    /// Decode this value as a concrete payload type.
    public func decoded<T: Decodable>(as type: T.Type) throws -> T {
        let data = try RPCCodec.encoder.encode(EncodeBox(v: self))
        return try RPCCodec.decoder.decode(DecodeBox<T>.self, from: data).v
    }
}

// MARK: - Ergonomics

extension JSONValue {
    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let value): return value
        // A JSON producer that writes `3.0` for an integer is common enough to accommodate,
        // but only when the value is genuinely integral.
        case .double(let value) where value == value.rounded(): return Int(value)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }
}

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .int(value) }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

/// Wrappers that keep every conversion at object depth.
///
/// `JSONEncoder`'s support for top-level fragments has varied across Foundation versions, and a
/// payload that happens to be a bare string or number should not be the thing that breaks.
/// Encoding `{"v": …}` and unwrapping is unconditionally safe.
private struct EncodeBox<T: Encodable>: Encodable {
    var v: T
}

private struct DecodeBox<T: Decodable>: Decodable {
    var v: T
}
