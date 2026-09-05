import Foundation

/// A coding key for any string, used when reading a single-key tagged object.
public struct AnyCodingKey: CodingKey {
    public var stringValue: String
    public var intValue: Int? { nil }

    public init(stringValue: String) { self.stringValue = stringValue }
    public init?(intValue: Int) { nil }
}

/// Helpers for enums that carry associated values across the wire.
///
/// Swift's synthesized `Codable` for such an enum produces `{"case":{"_0":value}}`, where `_0` is
/// a compiler-generated label for an unnamed associated value. That is fine between two Swift
/// programs and wrong for a protocol other languages implement by hand — a bridge author should
/// not have to know how the Swift compiler names things.
///
/// These types therefore encode as either a plain string (for cases with no payload) or a
/// single-key object (`{"application": …}`), which is the conventional tagged-union shape. Each
/// one also decodes the old synthesized form, so data persisted before the change keeps loading.
enum WireCoding {

    /// Decode a legacy synthesized enum: returns the case name and a container for its payload.
    static func legacyCase(
        _ decoder: any Decoder
    ) throws -> (name: String, container: KeyedDecodingContainer<AnyCodingKey>, key: AnyCodingKey) {
        let container = try decoder.container(keyedBy: AnyCodingKey.self)
        guard let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "expected a tagged value"
            ))
        }
        return (key.stringValue, container, key)
    }

    /// Read the single unnamed associated value out of a legacy payload.
    static func legacyPayload<T: Decodable>(
        _ type: T.Type,
        from container: KeyedDecodingContainer<AnyCodingKey>,
        key: AnyCodingKey
    ) throws -> T {
        let nested = try container.nestedContainer(keyedBy: AnyCodingKey.self, forKey: key)
        return try nested.decode(T.self, forKey: AnyCodingKey(stringValue: "_0"))
    }
}

// MARK: - Tagged-object helpers

/// Enums with associated values are written as a flat object with a discriminator:
/// `{"intent": "press", "query": {…}}` rather than `{"press": {"_0": {…}}}`.
///
/// A discriminated object is what a reader in any language expects, it reads well in a log, and
/// it leaves room to add a field without changing the shape. Each type also decodes the old
/// synthesized form, because skills and action-log entries were persisted with it.
extension KeyedDecodingContainer where Key == AnyCodingKey {
    func required<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try decode(T.self, forKey: AnyCodingKey(stringValue: name))
    }

    func optional<T: Decodable>(_ type: T.Type, _ name: String) throws -> T? {
        try decodeIfPresent(T.self, forKey: AnyCodingKey(stringValue: name))
    }

    func tag(_ name: String) -> String? {
        try? decode(String.self, forKey: AnyCodingKey(stringValue: name))
    }
}

extension KeyedEncodingContainer where Key == AnyCodingKey {
    mutating func put<T: Encodable>(_ value: T, _ name: String) throws {
        try encode(value, forKey: AnyCodingKey(stringValue: name))
    }

    mutating func putIfPresent<T: Encodable>(_ value: T?, _ name: String) throws {
        try encodeIfPresent(value, forKey: AnyCodingKey(stringValue: name))
    }
}

extension WireCoding {
    /// Open the payload of a legacy synthesized enum, given its single case key.
    static func legacyBody(
        _ decoder: any Decoder
    ) throws -> (name: String, body: KeyedDecodingContainer<AnyCodingKey>) {
        let (name, container, key) = try legacyCase(decoder)
        // A case with no associated values encodes as `{"case":{}}`; asking for its body is
        // still valid and simply yields an empty container.
        let body = (try? container.nestedContainer(keyedBy: AnyCodingKey.self, forKey: key))
            ?? container
        return (name, body)
    }

    /// Read a legacy associated value by its synthesized label — `_0` when it had no name.
    static func legacyField<T: Decodable>(
        _ type: T.Type,
        _ body: KeyedDecodingContainer<AnyCodingKey>,
        _ names: String...
    ) throws -> T {
        for name in names {
            if let value = try? body.decode(T.self, forKey: AnyCodingKey(stringValue: name)) {
                return value
            }
        }
        throw DecodingError.dataCorrupted(DecodingError.Context(
            codingPath: body.codingPath,
            debugDescription: "none of \(names) was present"
        ))
    }

    static func legacyOptionalField<T: Decodable>(
        _ type: T.Type,
        _ body: KeyedDecodingContainer<AnyCodingKey>,
        _ names: String...
    ) -> T? {
        for name in names {
            if let value = try? body.decodeIfPresent(T.self, forKey: AnyCodingKey(stringValue: name)) {
                return value
            }
        }
        return nil
    }
}
