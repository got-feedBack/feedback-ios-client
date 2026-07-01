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

#include <stdlib.h>
#include <string.h>

int feedbc_ogg_decode(
    const unsigned char *data,
    int length,
    int *out_channels,
    int *out_sample_rate,
    short **out_samples
) {
    return stb_vorbis_decode_memory(data, length, out_channels, out_sample_rate, out_samples);
}

// Streaming decode handle. Owns a private copy of the compressed bitstream
// because stb_vorbis_open_memory keeps a pointer into it for the decoder's
// whole lifetime — the caller's Data must not be relied upon to stay put.
typedef struct {
    stb_vorbis *v;
    unsigned char *data;
    int channels;
} feedbc_ogg_stream;

void *feedbc_ogg_open(
    const unsigned char *data,
    int length,
    int *out_channels,
    int *out_sample_rate,
    int *out_total_samples_per_channel
) {
    if (length <= 0) return NULL;

    unsigned char *copy = malloc((size_t)length);
    if (!copy) return NULL;
    memcpy(copy, data, (size_t)length);

    int err = 0;
    stb_vorbis *v = stb_vorbis_open_memory(copy, length, &err, NULL);
    if (!v) {
        free(copy);
        return NULL;
    }

    stb_vorbis_info info = stb_vorbis_get_info(v);
    // Reads the last Ogg page's granule position; 0 means the length could not
    // be determined, in which case the caller falls back to whole-file decode.
    unsigned int total = stb_vorbis_stream_length_in_samples(v);
    if (total == 0) {
        stb_vorbis_close(v);
        free(copy);
        return NULL;
    }

    feedbc_ogg_stream *s = malloc(sizeof(feedbc_ogg_stream));
    if (!s) {
        stb_vorbis_close(v);
        free(copy);
        return NULL;
    }
    s->v = v;
    s->data = copy;
    s->channels = info.channels;

    *out_channels = info.channels;
    *out_sample_rate = (int)info.sample_rate;
    *out_total_samples_per_channel = (int)total;
    return s;
}

int feedbc_ogg_read(void *handle, short *buffer, int num_shorts) {
    // Mirror feedbc_ogg_close's NULL guard. Returning 0 ("no samples produced")
    // is the same sentinel the Swift caller treats as a short read, so a NULL
    // handle degrades to silence-padding rather than a crash.
    if (!handle) return 0;
    feedbc_ogg_stream *s = (feedbc_ogg_stream *)handle;
    return stb_vorbis_get_samples_short_interleaved(s->v, s->channels, buffer, num_shorts);
}

int feedbc_ogg_seek(void *handle, int sample_offset_per_channel) {
    if (!handle) return 0;
    if (sample_offset_per_channel < 0) sample_offset_per_channel = 0;
    feedbc_ogg_stream *s = (feedbc_ogg_stream *)handle;
    // stb_vorbis_seek positions so the next get_samples call returns starting at
    // `sample_number` (per channel). Returns 1 on success, 0 on failure.
    return stb_vorbis_seek(s->v, (unsigned int)sample_offset_per_channel);
}

void feedbc_ogg_close(void *handle) {
    if (!handle) return;
    feedbc_ogg_stream *s = (feedbc_ogg_stream *)handle;
    stb_vorbis_close(s->v);
    free(s->data);
    free(s);
}
