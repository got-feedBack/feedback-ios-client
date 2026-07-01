// OGGDecoder.swift
// FeedbackClient

import Foundation

/// Decodes an OGG Vorbis buffer to a WAV (RIFF/PCM) buffer.
///
/// Exists to bridge iOS WKWebView's lack of OGG Vorbis support. The proxy
/// transcodes intercepted upstream OGG audio responses to WAV and serves them
/// with `Content-Type: audio/wav`.
///
/// Two paths are provided:
/// - `StreamDecoder` (preferred): incremental pull-decode. The total length is
///   queried up front so an exact `Content-Length` and WAV header can be emitted
///   before any PCM is produced; PCM is then decoded one block at a time. Peak
///   memory is the compressed OGG plus a single block buffer, not the whole
///   decoded file (see PLAN.md question O).
/// - `decodeToWAV` (fallback): whole-file decode into one buffer, retained for
///   streams whose total length cannot be read from the final Ogg page.
///
/// Uses `stb_vorbis` (vendored single-file C library, public domain). Output
/// format: RIFF/WAV, 16-bit signed PCM, interleaved channels, little-endian —
/// the same byte order as arm64, so no byte-swap is needed.
enum OGGDecoder {

    /// Input-size cap for the **fallback** `decodeToWAV` path only.
    ///
    /// That path allocates the entire decoded PCM at once and cannot query the
    /// decoded size without first decoding, so the compressed input length is the
    /// only thing it can cheaply bound. 20 MB of compressed Vorbis is already a
    /// degraded edge case (this path is only reached when the stream length is
    /// unreadable); the conservative cap trades a few unplayable outliers for a
    /// hard ceiling on the one-shot allocation. The streaming path does **not**
    /// use this — it is guarded by `maxDecodedBytes` instead.
    static let maxInputBytes = 20 * 1024 * 1024  // 20 MB

    /// Decoded-output cap for the streaming path. Streaming makes a large file
    /// cheap (peak memory is one block, not the whole PCM), so the guard is on
    /// *decoded* size — the metric that actually matters — not compressed input.
    /// Also keeps `36 + dataSize` within the 32-bit RIFF/WAV size fields (which
    /// would otherwise overflow). ~6h of 44.1 kHz/16-bit stereo is under this.
    static let maxDecodedBytes = 3 * 1024 * 1024 * 1024  // 3 GiB

    // MARK: - Streaming decode

    /// Incremental OGG→WAV decoder over an in-memory compressed buffer.
    ///
    /// Lifecycle: `init?` opens the stream and reads its metadata and total
    /// length; `wavHeader` returns the 44-byte RIFF header sized from that
    /// length; `nextChunk()` yields interleaved 16-bit PCM in blocks until the
    /// full `dataSize` has been produced, then returns `nil`. The C handle is
    /// released in `deinit`.
    ///
    /// If the decoder stops producing samples before reaching the promised total
    /// (a corrupt frame mid-stream), the remaining promised bytes are zero-filled
    /// so the emitted byte count always equals the committed `Content-Length`.
    final class StreamDecoder {
        let channels: Int
        let sampleRate: Int
        let totalSamplesPerChannel: Int

        /// Size of the decoded PCM body, in bytes.
        var dataSize: Int { totalSamplesPerChannel * channels * 2 }
        /// Total WAV size = 44-byte header + PCM body. Use as `Content-Length`.
        var contentLength: Int { 44 + dataSize }

        /// The 44-byte RIFF/WAV header, sized from the up-front total length.
        /// Computed once at init since all inputs are fixed.
        let wavHeader: Data

        private let handle: UnsafeMutableRawPointer
        private let chunkFramesPerChannel: Int
        private var emittedPerChannel = 0
        private var exhausted = false

        /// `true` once the decoder stopped producing samples before the promised
        /// total — i.e. a corrupt/truncated frame mid-stream whose tail was
        /// silence-padded. Distinct from a clean EOF (which lands exactly at the
        /// total and leaves this `false`). Read it *after* the `nextChunk()` loop
        /// completes so the caller can surface a non-fatal "audio had a dropout"
        /// notice without disturbing the committed `Content-Length`.
        private(set) var didTruncate = false

        /// Reused decode scratch, sized to one full chunk and allocated once in
        /// `init`. Holding it across calls avoids re-allocating and re-zeroing a
        /// fresh buffer on every block; only the silence-pad regions (a short final
        /// read, or post-exhaustion blocks) are zeroed, and the hot full-read path
        /// is fully overwritten by the decoder so it needs no zeroing at all.
        private var scratch: [Int16]

        /// Open `data` (a complete OGG bitstream). Returns `nil` if the stream
        /// cannot be opened or its total length cannot be determined — the
        /// caller should fall back to `decodeToWAV`.
        ///
        /// - Parameter chunkBytes: target size of each PCM block from
        ///   `nextChunk()`, rounded down to a whole number of sample frames.
        init?(_ data: Data, chunkBytes: Int = 65536) {
            // Decoded PCM is always larger than the compressed bitstream, so an
            // input over maxDecodedBytes can never produce an acceptable output —
            // reject it before feedbc_ogg_open copies the bytes. Also bound by the
            // C API's `int length` so the Int32(data.count) cast below cannot trap.
            let inputCap = min(OGGDecoder.maxDecodedBytes, Int(Int32.max))
            guard data.count <= inputCap else { return nil }

            var ch: Int32 = 0
            var sr: Int32 = 0
            var total: Int32 = 0
            let opened: UnsafeMutableRawPointer? = data.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return nil }
                return feedbc_ogg_open(
                    base.assumingMemoryBound(to: UInt8.self),
                    Int32(data.count),
                    &ch, &sr, &total
                )
            }

            guard let opened else { return nil }
            guard ch > 0, sr > 0, total > 0 else {
                feedbc_ogg_close(opened)
                return nil
            }

            let dataSize = Int(total) * Int(ch) * 2
            guard dataSize <= OGGDecoder.maxDecodedBytes else {
                feedbc_ogg_close(opened)
                return nil
            }

            self.handle = opened
            self.channels = Int(ch)
            self.sampleRate = Int(sr)
            self.totalSamplesPerChannel = Int(total)
            // At least one frame per chunk so progress is always made.
            let frames = max(1, chunkBytes / (Int(ch) * 2))
            self.chunkFramesPerChannel = frames
            // One full chunk's worth of interleaved shorts, reused by nextChunk().
            self.scratch = [Int16](repeating: 0, count: frames * Int(ch))
            self.wavHeader = OGGDecoder.wavHeader(
                dataSize: dataSize, channels: Int(ch), sampleRate: Int(sr)
            )
        }

        deinit {
            feedbc_ogg_close(handle)
        }

        /// Reposition the decoder so the next `nextChunk()` starts at
        /// `framePerChannel` (samples per channel from the start). Used to serve
        /// an HTTP byte range without decoding the file from 0. Clamps to the
        /// stream length and resets the emitted counter + exhaustion so the
        /// stream continues forward from the target.
        func seekToFrame(_ framePerChannel: Int) {
            let f = max(0, min(framePerChannel, totalSamplesPerChannel))
            let ok = feedbc_ogg_seek(handle, Int32(f)) != 0
            emittedPerChannel = f
            // On a failed seek the decoder position is unknown, so emitting its
            // output would be wrong audio. Mark exhausted so nextChunk() silence-
            // pads the remainder instead — the committed Content-Length is still
            // honoured exactly, just as silence, rather than desyncing counters.
            exhausted = !ok
            if !ok {
                print("[OGGDecoder] seek to frame \(f) failed; range will be silence-padded")
            }
        }

        /// Next block of interleaved 16-bit PCM, or `nil` once the full body has
        /// been emitted. The concatenation of every chunk is exactly `dataSize`
        /// bytes regardless of decode errors.
        func nextChunk() -> Data? {
            let remaining = totalSamplesPerChannel - emittedPerChannel
            guard remaining > 0 else { return nil }

            let wantPerChannel = min(chunkFramesPerChannel, remaining)
            let shortsWanted = wantPerChannel * channels
            let producedBefore = emittedPerChannel

            // Decode (or silence-fill) into the reused scratch's leading region.
            // The returned Data is an independent copy, so reusing scratch across
            // calls is safe even though the previous chunk's send may still be
            // in flight.
            let chunk = scratch.withUnsafeMutableBufferPointer { buf -> Data in
                let region = UnsafeMutableBufferPointer(rebasing: buf[0..<shortsWanted])
                if exhausted {
                    // Past the corrupt frame: the whole block is silence.
                    region.update(repeating: 0)
                } else {
                    let got = Int(feedbc_ogg_read(handle, region.baseAddress, Int32(shortsWanted)))
                    let filled = max(0, got) * channels
                    if filled < shortsWanted {
                        // Zero only the tail the decoder didn't write — scratch may
                        // hold stale samples from a previous, larger block.
                        UnsafeMutableBufferPointer(rebasing: region[filled..<shortsWanted])
                            .update(repeating: 0)
                    }
                    if got < wantPerChannel {
                        exhausted = true
                        // A short read before the promised total means stb_vorbis hit a
                        // corrupt/truncated frame — distinct from a clean EOF, which lands
                        // exactly at the total. The tail is silence-padded either way (to
                        // honour the committed Content-Length); log so a mid-song dropout is
                        // diagnosable rather than silent, and flag it so the caller can
                        // surface a non-fatal notice after the stream completes.
                        let producedPerChannel = producedBefore + max(0, got)
                        if producedPerChannel < totalSamplesPerChannel {
                            didTruncate = true
                            print("[OGGDecoder] decode stopped early at \(producedPerChannel)/\(totalSamplesPerChannel) samples/ch; padding remainder with silence")
                        }
                    }
                }
                return Data(buffer: region)
            }

            emittedPerChannel += wantPerChannel
            return chunk
        }
    }

    // MARK: - Buffered decode (fallback)

    /// Decode `data` (OGG Vorbis) and return a WAV-wrapped PCM buffer, or `nil`
    /// if decoding fails, `data.count > maxInputBytes`, or the decoded PCM would
    /// exceed `maxDecodedBytes`.
    ///
    /// Allocates the entire decoded PCM at once. Prefer `StreamDecoder`; this
    /// path remains for streams whose length cannot be read up front.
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

        // Cap the *decoded* size, mirroring the streaming path's maxDecodedBytes
        // guard. The input cap above bounds only the compressed bytes; a small,
        // highly-compressed stream can still decode to gigabytes. decodeToWAV only
        // learns the decoded size after feedbc_ogg_decode returns, so the check
        // lands here — before buildWAV's one-shot allocation. This bounds that
        // single allocation and keeps 36 + dataSize within the 32-bit RIFF size
        // fields, so the UInt32(36 + dataSize) conversion in wavHeader cannot trap.
        // On overflow the caller (HTTPProxyHandler) serves the raw OGG unchanged.
        guard totalSamples * 2 <= maxDecodedBytes else { return nil }

        return buildWAV(
            pcm: pcm,
            totalSamples: totalSamples,
            channels: Int(channels),
            sampleRate: Int(sampleRate)
        )
    }

    // MARK: - WAV construction

    /// Build the 44-byte RIFF/WAV header for a PCM body of `dataSize` bytes.
    private static func wavHeader(dataSize: Int, channels: Int, sampleRate: Int) -> Data {
        let bitsPerSample = 16
        let byteRate    = sampleRate * channels * bitsPerSample / 8
        let blockAlign  = channels * bitsPerSample / 8

        var header = Data(capacity: 44)

        func appendU32(_ v: Int) {
            var x = UInt32(v).littleEndian
            withUnsafeBytes(of: &x) { header.append(contentsOf: $0) }
        }
        func appendU16(_ v: Int) {
            var x = UInt16(v).littleEndian
            withUnsafeBytes(of: &x) { header.append(contentsOf: $0) }
        }

        // RIFF chunk descriptor
        header.append(contentsOf: "RIFF".utf8)
        appendU32(36 + dataSize)                // file size minus 8 bytes
        header.append(contentsOf: "WAVE".utf8)

        // fmt sub-chunk
        header.append(contentsOf: "fmt ".utf8)
        appendU32(16)                           // sub-chunk size (PCM)
        appendU16(1)                            // audio format: PCM
        appendU16(channels)
        appendU32(sampleRate)
        appendU32(byteRate)
        appendU16(blockAlign)
        appendU16(bitsPerSample)

        // data sub-chunk
        header.append(contentsOf: "data".utf8)
        appendU32(dataSize)

        return header
    }

    private static func buildWAV(
        pcm: UnsafeMutablePointer<Int16>,
        totalSamples: Int,
        channels: Int,
        sampleRate: Int
    ) -> Data {
        let dataSize = totalSamples * 2              // 2 bytes per Int16 sample
        var wav = wavHeader(dataSize: dataSize, channels: channels, sampleRate: sampleRate)
        wav.reserveCapacity(44 + dataSize)

        // PCM samples — arm64 is little-endian, matches WAV byte order exactly
        UnsafeBufferPointer(start: pcm, count: totalSamples)
            .withMemoryRebound(to: UInt8.self) { wav.append(contentsOf: $0) }

        return wav
    }
}
