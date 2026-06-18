// VorbisWrapper.c
// FeedbackClient
//
// Single compilation unit for stb_vorbis. stb_vorbis.c is NOT added to
// Compile Sources — this file includes it so there is exactly one translation
// unit for the library, avoiding duplicate-symbol errors.

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wconversion"
#pragma clang diagnostic ignored "-Wshadow"
#pragma clang diagnostic ignored "-Wunused-function"
#pragma clang diagnostic ignored "-Wcomma"
#pragma clang diagnostic ignored "-Wtautological-compare"
#include "stb_vorbis.c"
#pragma clang diagnostic pop

#include "VorbisWrapper.h"

int feedbc_ogg_decode(
    const unsigned char *data,
    int length,
    int *out_channels,
    int *out_sample_rate,
    short **out_samples
) {
    return stb_vorbis_decode_memory(data, length, out_channels, out_sample_rate, out_samples);
}
