#pragma once
#include <stdint.h>

/// Decode OGG Vorbis from memory using stb_vorbis (buffered, whole-file).
///
/// Returns the number of samples decoded per channel, or -1 on error.
/// On success, *out_samples is heap-allocated (interleaved 16-bit PCM);
/// the caller must free() it.
///
/// Retained as the fallback path for streams whose total length cannot be
/// determined up front (see feedbc_ogg_open). Prefer the streaming API below
/// for normal playback so the full PCM buffer is never allocated.
int feedbc_ogg_decode(
    const unsigned char *data,
    int length,
    int *out_channels,
    int *out_sample_rate,
    short **out_samples
);

/// Open an OGG Vorbis stream from an in-memory buffer for incremental decode.
///
/// Copies `data` internally, so the caller's buffer need not outlive the call.
/// On success returns an opaque handle and fills the out-parameters with the
/// stream's channel count, sample rate, and total samples per channel (read
/// from the final Ogg page's granule position without decoding the body).
///
/// Returns NULL on error, or if the total length cannot be determined
/// (out_total_samples_per_channel would be 0) — the caller should then fall
/// back to feedbc_ogg_decode, which does not require an up-front length.
void *feedbc_ogg_open(
    const unsigned char *data,
    int length,
    int *out_channels,
    int *out_sample_rate,
    int *out_total_samples_per_channel
);

/// Decode the next block of interleaved 16-bit PCM into `buffer`.
///
/// `num_shorts` is the capacity of `buffer` in shorts; it must be a multiple
/// of the channel count. Returns the number of samples *per channel* written
/// (so `returned * channels` shorts were produced), or 0 at end of stream.
int feedbc_ogg_read(void *handle, short *buffer, int num_shorts);

/// Reposition the decoder so the next feedbc_ogg_read starts at
/// `sample_offset_per_channel` (samples per channel from the stream start).
///
/// Enables serving an HTTP byte range without decoding the whole file from 0.
/// Negative offsets are clamped to 0. Returns 1 on success, 0 on failure or a
/// NULL handle.
int feedbc_ogg_seek(void *handle, int sample_offset_per_channel);

/// Close a handle returned by feedbc_ogg_open and free all associated memory.
/// Safe to call with NULL.
void feedbc_ogg_close(void *handle);
