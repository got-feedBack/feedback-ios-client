#pragma once
#include <stdint.h>

/// Decode OGG Vorbis from memory using stb_vorbis.
///
/// Returns the number of samples decoded per channel, or -1 on error.
/// On success, *out_samples is heap-allocated (interleaved 16-bit PCM);
/// the caller must free() it.
int feedbc_ogg_decode(
    const unsigned char *data,
    int length,
    int *out_channels,
    int *out_sample_rate,
    short **out_samples
);
