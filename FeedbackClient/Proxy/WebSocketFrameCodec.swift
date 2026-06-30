// WebSocketFrameCodec.swift
// FeedbackClient

import Foundation

// MARK: - Opcode

/// RFC 6455 §5.2 opcode values.
enum WSOpcode: UInt8 {
    case continuation = 0x0
    case text         = 0x1
    case binary       = 0x2
    case close        = 0x8
    case ping         = 0x9
    case pong         = 0xA
}

// MARK: - Frame

/// A parsed WebSocket frame. Payload is already unmasked.
struct WSFrame: Sendable {
    let fin:     Bool
    let opcode:  WSOpcode
    let payload: Data
}

// MARK: - Codec

/// Pure functions for parsing and encoding RFC 6455 WebSocket frames.
///
/// No network I/O — operates only on `Data` buffers. Used by
/// `WebSocketProxyHandler` on the `NWConnection` (client) side.
enum WebSocketFrameCodec {

    /// Maximum payload length accepted by `parseFrame` (16 MiB).
    ///
    /// RFC 6455 permits frames up to 2^63-1 bytes. We cap here to prevent OOM
    /// from a single malformed or malicious frame before any allocation occurs.
    static let maxPayloadBytes = 16 * 1024 * 1024

    // MARK: - Parsing (client → proxy, frames may be masked)

    /// Parse one WebSocket frame from the front of `buffer`.
    ///
    /// Returns `(frame, bytesConsumed)` on success, or `nil` if `buffer`
    /// contains fewer bytes than the frame requires (caller should accumulate
    /// more data and retry — this is not an error).
    ///
    /// Unrecognised opcodes return `nil` rather than throwing; the caller
    /// is responsible for discarding or logging them.
    static func parseFrame(from buffer: Data) -> (WSFrame, Int)? {
        guard buffer.count >= 2 else { return nil }

        let byte0 = buffer[buffer.startIndex]
        let byte1 = buffer[buffer.startIndex + 1]

        let fin    = (byte0 & 0x80) != 0
        let opcode = byte0 & 0x0F
        let masked = (byte1 & 0x80) != 0
        let len7   = Int(byte1 & 0x7F)

        // Resolve payload length and header size.
        let headerSize: Int
        let payloadLength: Int

        switch len7 {
        case 126:
            guard buffer.count >= 4 else { return nil }
            let hi = Int(buffer[buffer.startIndex + 2])
            let lo = Int(buffer[buffer.startIndex + 3])
            payloadLength = (hi << 8) | lo
            headerSize = 4
        case 127:
            guard buffer.count >= 10 else { return nil }
            var length = 0
            for i in 0..<8 {
                length = (length << 8) | Int(buffer[buffer.startIndex + 2 + i])
            }
            // RFC 6455 §5.2: the MSB of the 8-byte field MUST be 0.
            // A set MSB yields a negative Int on 64-bit; a huge positive value
            // would allocate gigabytes before we could check. Reject both.
            guard length >= 0, length <= maxPayloadBytes else { return nil }
            payloadLength = length
            headerSize = 10
        default:
            payloadLength = len7
            headerSize = 2
        }

        let maskSize   = masked ? 4 : 0
        let totalBytes = headerSize + maskSize + payloadLength
        guard buffer.count >= totalBytes else { return nil }

        // Extract and unmask payload.
        var payload = Data(buffer[buffer.startIndex + headerSize + maskSize ..<
                                  buffer.startIndex + totalBytes])
        if masked {
            let maskStart = buffer.startIndex + headerSize
            let mask = (
                buffer[maskStart],
                buffer[maskStart + 1],
                buffer[maskStart + 2],
                buffer[maskStart + 3]
            )
            for i in payload.indices {
                switch i % 4 {
                case 0: payload[i] ^= mask.0
                case 1: payload[i] ^= mask.1
                case 2: payload[i] ^= mask.2
                default: payload[i] ^= mask.3
                }
            }
        }

        guard let parsedOpcode = WSOpcode(rawValue: opcode) else { return nil }
        let frame = WSFrame(fin: fin, opcode: parsedOpcode, payload: payload)
        return (frame, totalBytes)
    }

    // MARK: - Encoding (proxy → client, frames are never masked)

    /// Encode a server-to-client WebSocket frame (MASK = 0).
    ///
    /// Length encoding follows RFC 6455 §5.2:
    /// - 0–125 bytes → 1-byte length
    /// - 126–65535 bytes → 2-byte extended length (preceded by 126)
    /// - ≥ 65536 bytes → 8-byte extended length (preceded by 127)
    static func encodeFrame(opcode: WSOpcode, payload: Data, fin: Bool = true) -> Data {
        var frame = Data()

        let byte0: UInt8 = (fin ? 0x80 : 0x00) | opcode.rawValue
        frame.append(byte0)

        switch payload.count {
        case 0..<126:
            frame.append(UInt8(payload.count))
        case 126...65535:
            frame.append(126)
            frame.append(UInt8((payload.count >> 8) & 0xFF))
            frame.append(UInt8(payload.count & 0xFF))
        default:
            frame.append(127)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((payload.count >> shift) & 0xFF))
            }
        }

        frame.append(contentsOf: payload)
        return frame
    }

    /// Build a connection-close frame (opcode 0x8) with the given RFC 6455 status code.
    ///
    /// The status code is encoded as a big-endian UInt16 in the payload, per RFC 6455 §5.5.1.
    static func closeFrame(code: UInt16 = 1000) -> Data {
        let payload = Data([UInt8(code >> 8), UInt8(code & 0xFF)])
        return encodeFrame(opcode: .close, payload: payload)
    }
}
