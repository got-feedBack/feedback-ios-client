// OGGDecoderTests.swift
// FeedbackClientTests

import XCTest
@testable import FeedbackClient

final class OGGDecoderTests: XCTestCase {

    // MARK: - Helpers

    private var tinyOGGURL: URL {
        Bundle(for: type(of: self))
            .url(forResource: "tiny", withExtension: "ogg")!
    }

    // MARK: - Tests

    /// Decode a real OGG file and verify the WAV container is well-formed.
    ///
    /// tiny.ogg: 1 second, 440 Hz sine, mono, 22050 Hz sample rate.
    /// Expected decoded: 22050 samples × 1 ch × 2 bytes = 44100 bytes PCM.
    /// Expected WAV total: 44144 bytes (44-byte header + 44100-byte data chunk).
    func testDecodeRealOGGProducesWellFormedWAV() throws {
        let ogg = try Data(contentsOf: tinyOGGURL)
        let wav = try XCTUnwrap(OGGDecoder.decodeToWAV(ogg), "Expected non-nil WAV output")

        // RIFF/WAVE magic bytes
        XCTAssertEqual(wav.prefix(4), Data("RIFF".utf8), "First 4 bytes must be RIFF")
        XCTAssertEqual(wav[8..<12], Data("WAVE".utf8),   "Bytes 8–11 must be WAVE")
        XCTAssertEqual(wav[12..<16], Data("fmt ".utf8),  "Bytes 12–15 must be fmt ")
        XCTAssertEqual(wav[36..<40], Data("data".utf8),  "Bytes 36–39 must be data")

        // PCM format field (bytes 20–21) must be 1
        let audioFormat = wav[20..<22].withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
        XCTAssertEqual(audioFormat, 1, "Audio format must be 1 (PCM)")

        // Channels: mono
        let channels = wav[22..<24].withUnsafeBytes { $0.load(as: UInt16.self).littleEndian }
        XCTAssertEqual(channels, 1, "Expected mono output")

        // Sample rate: 22050
        let sampleRate = wav[24..<28].withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        XCTAssertEqual(sampleRate, 22050, "Expected 22050 Hz sample rate")

        // data chunk size (bytes 40–43): 22050 samples × 1 ch × 2 bytes = 44100
        let dataChunkSize = wav[40..<44].withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        XCTAssertEqual(dataChunkSize, 44100, "data chunk size mismatch")

        // Total size: 44-byte header + 44100 bytes PCM = 44144
        XCTAssertEqual(wav.count, 44144, "Total WAV size mismatch")
    }

    /// Passing garbage bytes must return nil without crashing.
    func testInvalidDataReturnsNil() {
        let garbage = Data("this is not an ogg file".utf8)
        XCTAssertNil(OGGDecoder.decodeToWAV(garbage))
    }

    /// Inputs exceeding maxInputBytes must return nil without attempting decode.
    func testOversizedInputReturnsNil() {
        // Allocate count bytes but don't fill them — we only need the size check to trigger.
        let oversized = Data(count: OGGDecoder.maxInputBytes + 1)
        XCTAssertNil(OGGDecoder.decodeToWAV(oversized))
    }

    /// `maxDecodedBytes` must stay below the 32-bit RIFF/WAV size ceiling so that
    /// `UInt32(36 + dataSize)` in the WAV header can never trap. Both the streaming
    /// and fallback decoded-size caps rely on this bound; a future bump of the
    /// constant above the ceiling would silently reintroduce the overflow crash.
    func testMaxDecodedBytesStaysWithinRIFFCeiling() {
        XCTAssertLessThanOrEqual(
            OGGDecoder.maxDecodedBytes + 36, Int(UInt32.max),
            "maxDecodedBytes must leave room for the 36-byte RIFF prefix within UInt32"
        )
    }

    // MARK: - Streaming decode

    /// The streaming decoder must produce the exact same bytes as the buffered
    /// path: header first, then PCM in blocks, concatenating to one WAV.
    func testStreamingDecodeMatchesBufferedOutput() throws {
        let ogg = try Data(contentsOf: tinyOGGURL)
        let expected = try XCTUnwrap(OGGDecoder.decodeToWAV(ogg))

        let decoder = try XCTUnwrap(OGGDecoder.StreamDecoder(ogg), "Expected stream open to succeed")

        var streamed = decoder.wavHeader
        while let chunk = decoder.nextChunk() {
            streamed.append(chunk)
        }

        XCTAssertEqual(streamed, expected, "Streamed WAV must be byte-identical to buffered WAV")
    }

    /// The committed Content-Length must equal 44 + the actual PCM bytes emitted.
    func testStreamingContentLengthMatchesEmittedBytes() throws {
        let ogg = try Data(contentsOf: tinyOGGURL)
        let decoder = try XCTUnwrap(OGGDecoder.StreamDecoder(ogg))

        XCTAssertEqual(decoder.contentLength, 44 + decoder.dataSize)

        var emitted = decoder.wavHeader.count
        while let chunk = decoder.nextChunk() {
            emitted += chunk.count
        }

        XCTAssertEqual(emitted, decoder.contentLength,
                       "Total bytes emitted (header + PCM) must equal the committed Content-Length")
    }

    /// tiny.ogg is mono 22050 Hz, 1 second → 44100 PCM bytes, 44144 total.
    func testStreamingMetadataMatchesFixture() throws {
        let ogg = try Data(contentsOf: tinyOGGURL)
        let decoder = try XCTUnwrap(OGGDecoder.StreamDecoder(ogg))

        XCTAssertEqual(decoder.channels, 1)
        XCTAssertEqual(decoder.sampleRate, 22050)
        XCTAssertEqual(decoder.totalSamplesPerChannel, 22050)
        XCTAssertEqual(decoder.dataSize, 44100)
        XCTAssertEqual(decoder.contentLength, 44144)
    }

    /// A small chunk size must not change the concatenated output, only how many
    /// blocks it arrives in.
    func testStreamingSmallChunkSizeProducesSameOutput() throws {
        let ogg = try Data(contentsOf: tinyOGGURL)
        let expected = try XCTUnwrap(OGGDecoder.decodeToWAV(ogg))

        // 1024-byte chunks → many nextChunk() calls across frame boundaries.
        let decoder = try XCTUnwrap(OGGDecoder.StreamDecoder(ogg, chunkBytes: 1024))
        var streamed = decoder.wavHeader
        var chunks = 0
        while let chunk = decoder.nextChunk() {
            streamed.append(chunk)
            chunks += 1
        }

        XCTAssertGreaterThan(chunks, 1, "Small chunk size should yield multiple blocks")
        XCTAssertEqual(streamed, expected)
    }

    /// Garbage input must fail to open rather than crash.
    func testStreamingInvalidDataReturnsNil() {
        let garbage = Data("this is not an ogg file".utf8)
        XCTAssertNil(OGGDecoder.StreamDecoder(garbage))
    }

    /// A clean decode that reaches the promised total must leave `didTruncate`
    /// false — the flag only flips on a mid-stream short read, so a healthy file
    /// must never trigger the dropout banner.
    func testStreamingCleanDecodeDoesNotFlagTruncation() throws {
        let ogg = try Data(contentsOf: tinyOGGURL)
        let decoder = try XCTUnwrap(OGGDecoder.StreamDecoder(ogg))

        while decoder.nextChunk() != nil { }

        XCTAssertFalse(decoder.didTruncate,
                       "A clean decode to the promised total must not flag truncation")
    }

    /// seekToFrame must reposition the decoder so the PCM it then emits is
    /// byte-identical to the tail of a full decode from that sample — this is
    /// what makes HTTP Range / 206 seeks sample-accurate.
    func testStreamDecoderSeekMatchesFullDecodeTail() throws {
        let ogg = try Data(contentsOf: tinyOGGURL)
        let fullWav = try XCTUnwrap(OGGDecoder.decodeToWAV(ogg))
        let decoder = try XCTUnwrap(OGGDecoder.StreamDecoder(ogg))

        decoder.seekToFrame(1000)                     // mono → 2 bytes/sample
        var out = Data()
        while let chunk = decoder.nextChunk() { out.append(chunk) }

        let pcmStartByte = 44 + 1000 * 2
        XCTAssertEqual(out, Data(fullWav[pcmStartByte...]),
                       "seek(1000) + read must equal the full-decode PCM tail")
    }

    /// seekToFrame(0) then read must reproduce the entire PCM body (a seek to the
    /// start is a no-op reposition, not a corruption).
    func testStreamDecoderSeekToZeroReproducesWholePCM() throws {
        let ogg = try Data(contentsOf: tinyOGGURL)
        let fullWav = try XCTUnwrap(OGGDecoder.decodeToWAV(ogg))
        let decoder = try XCTUnwrap(OGGDecoder.StreamDecoder(ogg))

        decoder.seekToFrame(0)
        var out = Data()
        while let chunk = decoder.nextChunk() { out.append(chunk) }

        XCTAssertEqual(out, Data(fullWav[44...]), "seek(0) + read equals the whole PCM body")
    }
}
