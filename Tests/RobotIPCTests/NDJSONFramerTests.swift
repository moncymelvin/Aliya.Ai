import Foundation
import Testing
@testable import RobotIPC

@Suite("NDJSON framing")
struct NDJSONFramerTests {

    private func bytes(_ text: String) -> Data { Data(text.utf8) }
    private func text(_ frames: [Data]) -> [String] { frames.map { String(decoding: $0, as: UTF8.self) } }

    @Test("A single complete line yields one frame")
    func singleFrame() throws {
        var framer = NDJSONFramer()
        #expect(try text(framer.append(bytes("{\"a\":1}\n"))) == ["{\"a\":1}"])
        #expect(framer.bufferedByteCount == 0)
    }

    @Test("Several messages arriving in one read all come out")
    func multipleFramesInOneChunk() throws {
        var framer = NDJSONFramer()
        let frames = try framer.append(bytes("{\"a\":1}\n{\"b\":2}\n{\"c\":3}\n"))
        #expect(text(frames) == ["{\"a\":1}", "{\"b\":2}", "{\"c\":3}"])
    }

    @Test("A message split across reads is reassembled")
    func framesSplitAcrossReads() throws {
        // The case that actually happens on a socket: TCP-style stream semantics mean a read
        // boundary has nothing to do with a message boundary.
        var framer = NDJSONFramer()
        #expect(try framer.append(bytes("{\"a\":")).isEmpty)
        #expect(framer.bufferedByteCount == 5)
        #expect(try framer.append(bytes("1}")).isEmpty)
        #expect(try text(framer.append(bytes("\n"))) == ["{\"a\":1}"])
    }

    @Test("A partial trailing message is held, not emitted")
    func partialTrailingFrameIsHeld() throws {
        var framer = NDJSONFramer()
        let frames = try framer.append(bytes("{\"a\":1}\n{\"b\":"))
        #expect(text(frames) == ["{\"a\":1}"])
        #expect(framer.bufferedByteCount == 5)
    }

    @Test("Blank lines are keep-alives, not errors")
    func blankLinesAreSkipped() throws {
        var framer = NDJSONFramer()
        #expect(try text(framer.append(bytes("\n\n{\"a\":1}\n\n"))) == ["{\"a\":1}"])
    }

    @Test("CRLF line endings are tolerated")
    func handlesCarriageReturns() throws {
        // A client written against a line-oriented library may well send them.
        var framer = NDJSONFramer()
        #expect(try text(framer.append(bytes("{\"a\":1}\r\n{\"b\":2}\r\n"))) == ["{\"a\":1}", "{\"b\":2}"])
    }

    @Test("An oversized message is refused and the buffer released")
    func oversizedFrameIsRejected() throws {
        // The guard is against a peer that streams without ever sending a newline. Checking only
        // finished frames would mean discovering the problem after the allocation.
        var framer = NDJSONFramer(maximumFrameBytes: 64)
        #expect(throws: RPCTransportError.self) {
            _ = try framer.append(Data(repeating: 0x41, count: 128))
        }
        // The buffer must not keep the bytes it just refused.
        #expect(framer.bufferedByteCount == 0)
    }

    @Test("A message exactly at the limit is accepted")
    func exactLimitIsAccepted() throws {
        var framer = NDJSONFramer(maximumFrameBytes: 16)
        let frames = try framer.append(Data(repeating: 0x41, count: 16) + Data([0x0A]))
        #expect(frames.first?.count == 16)
    }

    @Test("Framing appends exactly one newline")
    func frameAppendsTerminator() throws {
        let framed = try NDJSONFramer.frame(bytes("{\"a\":1}"))
        #expect(framed.last == 0x0A)
        #expect(framed.count == 8)
    }

    @Test("Framing refuses a payload containing a raw newline")
    func frameRejectsEmbeddedNewline() {
        // It cannot happen with a conforming JSON encoder — which is exactly why catching it
        // here beats debugging a message that silently split in two on the far side.
        #expect(throws: RPCTransportError.self) {
            _ = try NDJSONFramer.frame(bytes("{\"a\":\n1}"))
        }
    }

    @Test("Framing refuses an oversized payload")
    func frameRejectsOversizedPayload() {
        #expect(throws: RPCTransportError.self) {
            _ = try NDJSONFramer.frame(Data(repeating: 0x41, count: 100), maximumFrameBytes: 64)
        }
    }

    @Test("An unterminated stream is refused in linear time, not quadratic")
    func unterminatedStreamIsBounded() throws {
        // A timing assertion, which normally I would avoid — justified here because the defect
        // it guards is a denial of service, and correctness alone cannot express it. Rescanning
        // the whole buffer on every chunk is O(n²): feeding 32 MB in 64 KB reads took minutes
        // and pinned a core, while a peer did nothing more hostile than decline to send a
        // newline. The threshold is deliberately loose; quadratic behaviour misses it by orders
        // of magnitude.
        var framer = NDJSONFramer(maximumFrameBytes: 16 * 1024 * 1024)
        let chunk = Data(repeating: 0x41, count: 64 * 1024)

        let started = Date()
        var threw = false
        for _ in 0..<512 {
            do {
                _ = try framer.append(chunk)
            } catch {
                threw = true
                break
            }
        }
        let elapsed = Date().timeIntervalSince(started)

        #expect(threw, "the cap should have tripped")
        #expect(framer.bufferedByteCount == 0, "refused bytes must be released, not retained")
        #expect(elapsed < 2.0, "framing took \(elapsed)s — the scan is not linear")
    }

    @Test("Many complete messages in one oversized read are all delivered")
    func manyFramesInOneLargeChunk() throws {
        // The limit applies to the unterminated residual, not to the chunk: a single read may
        // legitimately carry far more than one frame's worth of complete messages.
        var framer = NDJSONFramer(maximumFrameBytes: 1024)
        var payload = Data()
        for index in 0..<500 {
            payload.append(Data("{\"n\":\(index)}\n".utf8))
        }
        let frames = try framer.append(payload)
        #expect(frames.count == 500)
        #expect(framer.bufferedByteCount == 0)
    }

    @Test("A terminator arriving in a later chunk still ends the frame")
    func scanResumesAcrossChunks() throws {
        // The scan offset must not cause a newline at a chunk boundary to be skipped.
        var framer = NDJSONFramer()
        #expect(try framer.append(bytes("{\"a\":1}")).isEmpty)
        let frames = try framer.append(bytes("\n{\"b\":2}\n"))
        #expect(text(frames) == ["{\"a\":1}", "{\"b\":2}"])
        #expect(framer.bufferedByteCount == 0)
    }

    @Test("An encoded envelope survives framing and reassembly one byte at a time")
    func endToEndThroughFramer() throws {
        let envelope = try RPCEnvelope.request(
            id: .string("c1"),
            method: .stateFind,
            params: StateFindParams(query: ElementQueryFixture.continueButton)
        )
        let wire = try NDJSONFramer.frame(RPCCodec.encode(envelope))

        var framer = NDJSONFramer()
        var frames: [Data] = []
        for byte in wire {
            frames.append(contentsOf: try framer.append(Data([byte])))
        }

        #expect(frames.count == 1)
        #expect(try RPCCodec.decode(frames[0]) == envelope)
    }
}
