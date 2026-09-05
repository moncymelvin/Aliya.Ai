import Foundation

/// Encoding and decoding for everything that crosses the wire.
///
/// One encoder and one decoder for the whole protocol, deliberately. Date handling in particular
/// has to be identical on both sides — `ActionResult`, `StateEvent` and `LogEvent` all carry
/// `Date`, and a client using a different strategy than the daemon would fail to decode a
/// timestamp with an error that points at the wrong place entirely.
///
/// Timestamps use ISO-8601 **with fractional seconds**. Foundation's built-in `.iso8601` strategy
/// truncates to whole seconds, which would make two state changes in the same second
/// indistinguishable to a client rendering an event feed — and event ordering is exactly what
/// that feed is for. Decoding accepts both forms, so a hand-written client that omits the
/// fraction still interoperates.
public enum RPCCodec {

    /// Hard ceiling on a single encoded message.
    ///
    /// A full element tree for a large application is a few megabytes of JSON, so the limit has
    /// to be generous — but it must exist. Without one, a peer can make the reader allocate
    /// without bound simply by never sending a newline.
    public static let maximumMessageBytes = 16 * 1024 * 1024

    /// Millisecond-precision ISO-8601, for encoding.
    private static let preciseTimestamps = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    /// Whole-second ISO-8601, accepted on decode for interoperability.
    private static let wholeSecondTimestamps = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    public static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(preciseTimestamps.format(date))
        }
        // Deterministic output: it makes frames diffable in a capture and lets the round-trip
        // tests compare bytes rather than re-parsed structures.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    public static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = try? preciseTimestamps.parse(text) { return date }
            if let date = try? wholeSecondTimestamps.parse(text) { return date }
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "\"\(text)\" is not an ISO-8601 timestamp"
                )
            )
        }
        return decoder
    }()

    /// Encode an envelope to its wire bytes.
    public static func encode(_ envelope: RPCEnvelope) throws -> Data {
        let data = try encoder.encode(envelope)
        guard data.count <= maximumMessageBytes else {
            throw RPCTransportError.messageTooLarge(bytes: data.count, limit: maximumMessageBytes)
        }
        return data
    }

    /// Decode wire bytes into an envelope.
    ///
    /// A failure here is a *parse* error in JSON-RPC terms, which is a distinct condition from a
    /// well-formed envelope that fails validation — the two carry different error codes and the
    /// caller reports them differently.
    public static func decode(_ data: Data) throws -> RPCEnvelope {
        guard data.count <= maximumMessageBytes else {
            throw RPCTransportError.messageTooLarge(bytes: data.count, limit: maximumMessageBytes)
        }
        do {
            return try decoder.decode(RPCEnvelope.self, from: data)
        } catch {
            throw RPCTransportError.malformedMessage(detail: "\(error)")
        }
    }
}

/// Failures at the transport and framing layer, below the protocol itself.
public enum RPCTransportError: Error, Sendable, Hashable, CustomStringConvertible {
    case malformedMessage(detail: String)
    case messageTooLarge(bytes: Int, limit: Int)
    case invalidUTF8
    /// Could not reach a listener. Distinct from a malformed *message*, which implies something
    /// was received — the difference is what a user reads when no daemon is running.
    case connectFailed(path: String, detail: String)
    case closed
    case timedOut(seconds: Double)

    public var description: String {
        switch self {
        case .malformedMessage(let detail):
            return "malformed message: \(detail)"
        case .messageTooLarge(let bytes, let limit):
            return "message of \(bytes) bytes exceeds the \(limit) byte limit"
        case .connectFailed(let path, let detail):
            return "\(detail) (\(path))"
        case .invalidUTF8:
            return "frame was not valid UTF-8"
        case .closed:
            return "transport is closed"
        case .timedOut(let seconds):
            return "timed out after \(seconds)s"
        }
    }

    /// The JSON-RPC error this maps to when it has to be reported to a peer.
    public var rpcError: RPCError {
        switch self {
        case .malformedMessage(let detail):
            return RPCError(code: .parseError, message: "could not parse message", data: ["detail": .string(detail)])
        case .messageTooLarge(let bytes, let limit):
            return RPCError(code: .frameTooLarge, message: "message too large",
                            data: ["bytes": .int(bytes), "limit": .int(limit)])
        case .connectFailed(let path, let detail):
            return RPCError(code: .internalError, message: "could not connect",
                            data: ["path": .string(path), "detail": .string(detail)])
        case .invalidUTF8:
            return RPCError(code: .parseError, message: "frame was not valid UTF-8")
        case .closed:
            return RPCError(code: .internalError, message: "transport closed")
        case .timedOut(let seconds):
            return RPCError(code: .internalError, message: "timed out after \(seconds)s")
        }
    }
}
