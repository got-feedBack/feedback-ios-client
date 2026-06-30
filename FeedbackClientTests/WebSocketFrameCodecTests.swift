// WebSocketFrameCodecTests.swift
// FeedbackClientTests

import XCTest
@testable import FeedbackClient

final class WebSocketFrameCodecTests: XCTestCase {

    // MARK: - parseFrame: returns nil when buffer is too short

    func testParseFrameReturnsNilForSingleByte() {
        XCTAssertNil(WebSocketFrameCodec.parseFrame(from: Data([0x81])))
    }

    func testParseFrameReturnsNilWhenPayloadIncomplete() {
        // Header says 5-byte payload, but only 3 bytes follow.
        // byte0 = 0x81 (FIN, text), byte1 = 0x05 (unmasked, len=5)
        let buf = Data([0x81, 0x05, 0xAA, 0xBB, 0xCC])  // only 3 payload bytes
        XCTAssertNil(WebSocketFrameCodec.parseFrame(from: buf))
    }

    func testParseFrameReturnsNilWhen16BitLengthHeaderIncomplete() {
        // len7 == 126 requires at least 4 header bytes; supply only 3.
        let buf = Data([0x82, 0x7E, 0x00])
        XCTAssertNil(WebSocketFrameCodec.parseFrame(from: buf))
    }

    // MARK: - parseFrame: unmasked frames (server→server test vectors)

    func testParseFrameUnmaskedTextShortPayload() throws {
        // FIN=1, opcode=text(0x1), MASK=0, len=5, payload="Hello"
        var buf = Data([0x81, 0x05])
        buf.append(contentsOf: "Hello".utf8)
        let result = try XCTUnwrap(WebSocketFrameCodec.parseFrame(from: buf))
        XCTAssertTrue(result.0.fin)
        XCTAssertEqual(result.0.opcode, .text)
        XCTAssertEqual(result.0.payload, Data("Hello".utf8))
        XCTAssertEqual(result.1, 7)  // 2-byte header + 5-byte payload
    }

    func testParseFrameUnmaskedBinaryFrame() throws {
        // FIN=1, opcode=binary(0x2), MASK=0, len=3, payload=[0x01,0x02,0x03]
        let buf = Data([0x82, 0x03, 0x01, 0x02, 0x03])
        let result = try XCTUnwrap(WebSocketFrameCodec.parseFrame(from: buf))
        XCTAssertEqual(result.0.opcode, .binary)
        XCTAssertEqual(result.0.payload, Data([0x01, 0x02, 0x03]))
        XCTAssertEqual(result.1, 5)
    }

    // MARK: - parseFrame: masked frames (client→server, WKWebView always masks)

    func testParseFrameMaskedTextFrame() throws {
        // FIN=1, opcode=text, MASK=1, len=5, masking-key=[0x37,0xFA,0x21,0x3D]
        // plaintext "Hello" XOR'd with the mask:
        //   'H'^0x37=0x7F, 'e'^0xFA=0x9F, 'l'^0x21=0x4D, 'l'^0x3D=0x51, 'o'^0x37=0x58
        let maskedPayload: [UInt8] = [0x7F, 0x9F, 0x4D, 0x51, 0x58]
        var buf = Data([0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D])
        buf.append(contentsOf: maskedPayload)

        let result = try XCTUnwrap(WebSocketFrameCodec.parseFrame(from: buf))
        XCTAssertTrue(result.0.fin)
        XCTAssertEqual(result.0.opcode, .text)
        XCTAssertEqual(result.0.payload, Data("Hello".utf8),
                       "Payload must be unmasked to 'Hello'")
        XCTAssertEqual(result.1, 11)  // 2-byte header + 4-byte mask + 5-byte payload
    }

    // MARK: - parseFrame: 16-bit extended payload length

    func testParseFrame16BitExtendedLength() throws {
        // len7 == 126 signals a 16-bit extended length.
        let payloadSize = 200
        let payload = Data(repeating: 0xAB, count: payloadSize)
        var buf = Data([
            0x82,           // FIN=1, opcode=binary
            0x7E,           // MASK=0, len7=126 (signals 16-bit extended)
            0x00, 0xC8,     // extended length = 200 (big-endian)
        ])
        buf.append(contentsOf: payload)

        let result = try XCTUnwrap(WebSocketFrameCodec.parseFrame(from: buf))
        XCTAssertEqual(result.0.opcode, .binary)
        XCTAssertEqual(result.0.payload.count, payloadSize)
        XCTAssertEqual(result.1, 4 + payloadSize)   // 4-byte header + payload
    }

    // MARK: - parseFrame: 64-bit extended payload length

    func testParseFrame64BitExtendedLength() throws {
        // len7 == 127 signals a 64-bit extended length.
        let payloadSize = 70_000
        let payload = Data(repeating: 0xCD, count: payloadSize)
        var buf = Data([
            0x82,                                       // FIN=1, opcode=binary
            0x7F,                                       // MASK=0, len7=127 (signals 64-bit)
            0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x11, 0x70,  // 70000 big-endian
        ])
        buf.append(contentsOf: payload)

        let result = try XCTUnwrap(WebSocketFrameCodec.parseFrame(from: buf))
        XCTAssertEqual(result.0.opcode, .binary)
        XCTAssertEqual(result.0.payload.count, payloadSize)
        XCTAssertEqual(result.1, 10 + payloadSize)  // 10-byte header + payload
    }

    // MARK: - parseFrame: 64-bit extended length safety

    func testParseFrame64BitNegativeLengthReturnsNil() {
        // MSB of the 8-byte field set → would produce a negative Int on 64-bit.
        // RFC 6455 §5.2 requires this bit to be 0; parser must reject without allocating.
        let buf = Data([
            0x82,                                               // FIN=1, opcode=binary
            0x7F,                                               // MASK=0, len7=127
            0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,   // MSB set → negative Int
        ])
        XCTAssertNil(WebSocketFrameCodec.parseFrame(from: buf))
    }

    func testParseFrame64BitOversizedLengthReturnsNil() {
        // Payload length one byte above maxPayloadBytes must be rejected before allocation.
        let oversized = WebSocketFrameCodec.maxPayloadBytes + 1
        var buf = Data([0x82, 0x7F])
        for shift in stride(from: 56, through: 0, by: -8) {
            buf.append(UInt8((oversized >> shift) & 0xFF))
        }
        XCTAssertNil(WebSocketFrameCodec.parseFrame(from: buf))
    }

    // MARK: - parseFrame: close frame

    func testParseFrameCloseFrameWithStatusCode() throws {
        // FIN=1, opcode=close(0x8), MASK=0, len=2, payload=[0x03,0xE8] (1000 big-endian)
        let buf = Data([0x88, 0x02, 0x03, 0xE8])
        let result = try XCTUnwrap(WebSocketFrameCodec.parseFrame(from: buf))
        XCTAssertEqual(result.0.opcode, .close)
        XCTAssertEqual(result.0.payload, Data([0x03, 0xE8]))
        XCTAssertEqual(result.1, 4)
    }

    // MARK: - parseFrame: consumes only one frame from a multi-frame buffer

    func testParseFrameConsumesExactlyOneFrame() throws {
        // Two back-to-back frames in one buffer: parse should return only the first.
        var buf = Data([0x81, 0x01, 0x41])  // frame 1: text "A"
        buf.append(contentsOf: [0x81, 0x01, 0x42])  // frame 2: text "B"

        let result = try XCTUnwrap(WebSocketFrameCodec.parseFrame(from: buf))
        XCTAssertEqual(result.0.payload, Data([0x41]))
        XCTAssertEqual(result.1, 3,
                       "bytesConsumed must equal exactly the first frame's byte count")
    }

    // MARK: - encodeFrame: text

    func testEncodeFrameTextShortPayload() {
        let payload = Data("Hi".utf8)
        let frame = WebSocketFrameCodec.encodeFrame(opcode: .text, payload: payload)
        XCTAssertEqual(frame[0], 0x81, "byte0: FIN=1, opcode=text")
        XCTAssertEqual(frame[1], 0x02, "byte1: MASK=0, len=2")
        XCTAssertEqual(frame[2...], Data("Hi".utf8))
    }

    func testEncodeFrameBinaryOpcode() {
        let frame = WebSocketFrameCodec.encodeFrame(opcode: .binary, payload: Data([0xFF]))
        XCTAssertEqual(frame[0] & 0x0F, 0x02, "opcode must be 0x2 (binary)")
    }

    func testEncodeFrameMaskBitIsNeverSet() {
        let frame = WebSocketFrameCodec.encodeFrame(opcode: .text, payload: Data("test".utf8))
        XCTAssertEqual(frame[1] & 0x80, 0, "server→client frames must never be masked")
    }

    func testEncodeFrameFinBitSet() {
        let frame = WebSocketFrameCodec.encodeFrame(opcode: .text, payload: Data())
        XCTAssertEqual(frame[0] & 0x80, 0x80, "FIN bit must be set by default")
    }

    func testEncodeFrameFinBitClearable() {
        let frame = WebSocketFrameCodec.encodeFrame(opcode: .continuation, payload: Data(), fin: false)
        XCTAssertEqual(frame[0] & 0x80, 0, "FIN bit must be 0 when fin: false")
    }

    // MARK: - encodeFrame: 16-bit extended length

    func testEncodeFrame16BitExtendedLength() {
        let payload = Data(repeating: 0x00, count: 126)
        let frame = WebSocketFrameCodec.encodeFrame(opcode: .binary, payload: payload)
        XCTAssertEqual(frame[1], 126, "len7 must be 126 to signal 16-bit extended length")
        let encodedLen = (Int(frame[2]) << 8) | Int(frame[3])
        XCTAssertEqual(encodedLen, 126)
        XCTAssertEqual(frame.count, 4 + 126)
    }

    // MARK: - closeFrame

    func testCloseFrameDefaultCode1000() {
        let frame = WebSocketFrameCodec.closeFrame()
        XCTAssertEqual(frame[0], 0x88, "opcode must be 0x8 (close), FIN=1")
        XCTAssertEqual(frame[1], 0x02, "payload length = 2")
        XCTAssertEqual(frame[2], 0x03, "status code high byte: 1000 >> 8 = 3")
        XCTAssertEqual(frame[3], 0xE8, "status code low byte: 1000 & 0xFF = 0xE8")
    }

    func testCloseFrameCustomCode() {
        let frame = WebSocketFrameCodec.closeFrame(code: 1001)
        let decoded = (UInt16(frame[2]) << 8) | UInt16(frame[3])
        XCTAssertEqual(decoded, 1001)
    }
}
