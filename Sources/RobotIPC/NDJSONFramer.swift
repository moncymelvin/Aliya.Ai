import Foundation

/// Splits a byte stream into newline-delimited JSON messages.
///
/// Framing belongs to *stream* transports only. A Unix socket delivers bytes with no message
/// boundaries, so one is imposed here; a WebSocket already delivers whole messages and never uses
/// this type. Keeping the framer separate from `MessageTransport` is what lets the same protocol
/// run over both without either knowing about the other.
///
/// Newline delimiting is safe because JSON escapes every newline inside a string, so no encoded
/// message can contain a raw `\n`. It also keeps the stream readable with `nc` or `socat`, which
/// is worth a great deal when debugging a process that has no terminal.
public struct NDJSONFramer: Sendable {

    /// Internally `[UInt8]` rather than `Data`. A `Data` produced by slicing does not re-base its
    /// indices, so `firstIndex(of:)` returns an index into the *original* buffer — a subtle and
    /// well-known source of off-by-everything bugs in exactly this kind of code.
    private var buffer: [UInt8] = []

    public let maximumFrameBytes: Int

    private static let newline: UInt8 = 0x0A
    private static let carriageReturn: UInt8 = 0x0D

    public init(maximumFrameBytes: Int = RPCCodec.maximumMessageBytes) {
        self.maximumFrameBytes = maximumFrameBytes
    }

    /// Bytes already examined and known to contain no terminator.
    ///
    /// Without this the scan restarts from the beginning of the buffer on every chunk, which is
    /// O(n²) in the length of an unterminated stream — a peer that simply never sends a newline
    /// can pin a CPU core. Tracking how far we have looked means every byte is examined once.
    private var scanned = 0

    /// Bytes held pending a terminator. Exposed for diagnostics and tests.
    public var bufferedByteCount: Int { buffer.count }

    /// Feed a chunk and take whatever complete messages it produced.
    ///
    /// The size limit is applied to the *unterminated residual* rather than to the chunk or to
    /// the total, because a single read may legitimately carry many complete messages. What must
    /// be bounded is how much a peer can make us hold while it declines to finish one.
    public mutating func append(_ chunk: Data) throws -> [Data] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(contentsOf: chunk)

        var frames: [Data] = []
        var consumed = 0

        while true {
            guard let newlineIndex = nextNewline(from: max(scanned, consumed)) else { break }

            var end = newlineIndex
            // Tolerate CRLF: a client written against a line-oriented library may send it.
            if end > consumed, buffer[end - 1] == Self.carriageReturn {
                end -= 1
            }
            // Blank lines are legitimate keep-alives, not errors.
            if end > consumed {
                frames.append(Data(buffer[consumed..<end]))
            }
            consumed = newlineIndex + 1
        }

        if consumed > 0 {
            buffer.removeFirst(consumed)
        }
        // Everything still held has now been examined and contains no terminator.
        scanned = buffer.count

        guard buffer.count <= maximumFrameBytes else {
            let overflow = buffer.count
            // Drop it: continuing to accumulate after refusing is how a peer keeps the memory
            // anyway.
            reset()
            throw RPCTransportError.messageTooLarge(bytes: overflow, limit: maximumFrameBytes)
        }

        return frames
    }

    /// Locate the next terminator at or after `offset`.
    ///
    /// `memchr` rather than `firstIndex(of:)`: the latter goes through `Collection` witnesses on
    /// an `ArraySlice`, which is an order of magnitude slower on the multi-megabyte buffers a
    /// hostile peer can produce.
    private func nextNewline(from offset: Int) -> Int? {
        guard offset < buffer.count else { return nil }
        return buffer.withUnsafeBufferPointer { pointer -> Int? in
            guard let base = pointer.baseAddress else { return nil }
            guard let hit = memchr(base + offset, Int32(Self.newline), pointer.count - offset) else { return nil }
            return UnsafeRawPointer(hit) - UnsafeRawPointer(base)
        }
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        scanned = 0
    }

    /// Wrap an encoded message for the wire.
    public static func frame(_ payload: Data, maximumFrameBytes: Int = RPCCodec.maximumMessageBytes) throws -> Data {
        guard payload.count <= maximumFrameBytes else {
            throw RPCTransportError.messageTooLarge(bytes: payload.count, limit: maximumFrameBytes)
        }
        // A raw newline in an encoded JSON message would silently split it in two on the far
        // side. It cannot happen with a conforming encoder, which is exactly why it is worth
        // catching here rather than debugging there.
        guard !payload.contains(Self.newline) else {
            throw RPCTransportError.malformedMessage(detail: "encoded message contains a raw newline")
        }
        var framed = payload
        framed.append(Self.newline)
        return framed
    }
}
