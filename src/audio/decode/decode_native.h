#ifndef ZENGY_DECODE_NATIVE_H
#define ZENGY_DECODE_NATIVE_H

#include <stddef.h>
#include <stdint.h>

enum {
    ZENGY_DECODE_OK = 0,
    ZENGY_DECODE_INVALID = 1,
    ZENGY_DECODE_OOM = 2,
};

typedef struct ZengyDecodedAudio {
    float *samples;
    uint32_t channels;
    uint32_t sample_rate;
    uint64_t frames;
} ZengyDecodedAudio;

int zengy_decode_vorbis(const void *data, size_t len, ZengyDecodedAudio *out);
int zengy_decode_miniaudio(const void *data, size_t len, ZengyDecodedAudio *out);
void zengy_decoded_free(ZengyDecodedAudio *decoded);

#endif
