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
}
