import Foundation

/// A bidirectional channel that carries whole protocol messages.
///
/// The abstraction deals in complete payloads, never bytes. That single choice is what keeps the
/// protocol transport-agnostic: a Unix socket implementation owns an `NDJSONFramer` and hands up
/// finished messages; a WebSocket implementation gets message boundaries from the wire and needs
/// no framer at all; the loopback used by tests has no encoding step whatsoever. None of them
/// changes a method name or a payload.
public protocol MessageTransport: Sendable {
    /// Send one complete message. Must be safe to call concurrently.
    func send(_ message: Data) async throws

    /// Await the next message. Returns `nil` once the peer has closed and nothing is buffered.
    func receive() async throws -> Data?

    /// Close this end. Idempotent. Any pending `receive()` resolves to `nil`.
    func close() async
}

extension MessageTransport {
    /// Encode and send an envelope.
    public func send(_ envelope: RPCEnvelope) async throws {
        try await send(RPCCodec.encode(envelope))
    }

    /// Receive and decode the next envelope, or `nil` at end of stream.
    public func receiveEnvelope() async throws -> RPCEnvelope? {
        guard let data = try await receive() else { return nil }
        return try RPCCodec.decode(data)
    }
}
