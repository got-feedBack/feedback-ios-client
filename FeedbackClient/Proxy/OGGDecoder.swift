// OGGDecoder.swift
// FeedbackClient

import Foundation

/// Decodes an OGG Vorbis buffer to a WAV (RIFF/PCM) buffer.
///
/// Exists to bridge iOS WKWebView's lack of OGG Vorbis support. The proxy
/// calls `decodeToWAV` when it intercepts an upstream OGG audio response,
/// then serves the WAV to WKWebView with `Content-Type: audio/wav`.
///
/// Uses `stb_vorbis` (vendored single-file C library, public domain) for
/// decoding. Output format: RIFF/WAV, 16-bit signed PCM, interleaved channels,
/// little-endian — the same byte order as arm64, so no byte-swap is needed.
enum OGGDecoder {

    /// OGG inputs larger than this are passed through undecoded rather than
    /// risking an out-of-memory condition on a device under pressure.
    static let maxInputBytes = 20 * 1024 * 1024  // 20 MB

    /// Decode `data` (OGG Vorbis) and return a WAV-wrapped PCM buffer,
    /// or `nil` if decoding fails or `data.count > maxInputBytes`.
    static func decodeToWAV(_ data: Data) -> Data? {
        guard data.count <= maxInputBytes else { return nil }

        var channels: Int32 = 0
        var sampleRate: Int32 = 0
        var rawSamples: UnsafeMutablePointer<Int16>? = nil

        let samplesPerChannel: Int32 = data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return -1 }
            return feedbc_ogg_decode(
                base.assumingMemoryBound(to: UInt8.self),
                Int32(data.count),
                &channels,
                &sampleRate,
                &rawSamples
            )
        }

        guard samplesPerChannel > 0, let pcm = rawSamples else { return nil }
        defer { free(pcm) }

        let totalSamples = Int(samplesPerChannel) * Int(channels)  // interleaved
        return buildWAV(
            pcm: pcm,
            totalSamples: totalSamples,
            channels: Int(channels),
            sampleRate: Int(sampleRate)
        )
    }

    // MARK: - WAV construction

    private static func buildWAV(
        pcm: UnsafeMutablePointer<Int16>,
        totalSamples: Int,
        channels: Int,
        sampleRate: Int
    ) -> Data {
        let bitsPerSample = 16
        let dataSize    = totalSamples * 2           // 2 bytes per Int16 sample
        let byteRate    = sampleRate * channels * bitsPerSample / 8
        let blockAlign  = channels * bitsPerSample / 8

        var wav = Data(capacity: 44 + dataSize)

        func appendU32(_ v: Int) {
            var x = UInt32(v).littleEndian
            withUnsafeBytes(of: &x) { wav.append(contentsOf: $0) }
        }
        func appendU16(_ v: Int) {
            var x = UInt16(v).littleEndian
            withUnsafeBytes(of: &x) { wav.append(contentsOf: $0) }
        }

        // RIFF chunk descriptor
        wav.append(contentsOf: "RIFF".utf8)
        appendU32(36 + dataSize)                // file size minus 8 bytes
        wav.append(contentsOf: "WAVE".utf8)

        // fmt sub-chunk
        wav.append(contentsOf: "fmt ".utf8)
        appendU32(16)                           // sub-chunk size (PCM)
        appendU16(1)                            // audio format: PCM
        appendU16(channels)
        appendU32(sampleRate)
        appendU32(byteRate)
        appendU16(blockAlign)
        appendU16(bitsPerSample)

        // data sub-chunk
        wav.append(contentsOf: "data".utf8)
        appendU32(dataSize)

        // PCM samples — arm64 is little-endian, matches WAV byte order exactly
        UnsafeBufferPointer(start: pcm, count: totalSamples)
            .withMemoryRebound(to: UInt8.self) { wav.append(contentsOf: $0) }

        return wav
    }
}
