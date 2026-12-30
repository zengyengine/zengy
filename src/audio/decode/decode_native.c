/* Decode encoded audio bytes to interleaved float32 PCM.
 *
 * WAV, FLAC, and MP3 use the miniaudio implementation already linked through
 * zig-gamedev/zaudio. Ogg Vorbis uses vendored stb_vorbis because that
 * miniaudio build does not compile stb_vorbis.
 */

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "miniaudio.h"

typedef struct stb_vorbis stb_vorbis;
typedef struct {
    unsigned int sample_rate;
    int channels;
    unsigned int setup_memory_required;
    unsigned int setup_temp_memory_required;
    unsigned int temp_memory_required;
    int max_frame_size;
} stb_vorbis_info;

stb_vorbis *stb_vorbis_open_memory(const unsigned char *data, int len, int *error, const void *alloc_buffer);
stb_vorbis_info stb_vorbis_get_info(stb_vorbis *f);
int stb_vorbis_get_samples_float_interleaved(stb_vorbis *f, int channels, float *buffer, int num_floats);
void stb_vorbis_close(stb_vorbis *f);

enum {
    ZENGY_DECODE_OK = 0,
    ZENGY_DECODE_INVALID = 1,
    ZENGY_DECODE_OOM = 2,
};

enum {
    ZENGY_MAX_CHANNELS = 8,
    ZENGY_MAX_FRAMES = 64 * 1024 * 1024,
};

typedef struct ZengyDecodedAudio {
    float *samples;
    uint32_t channels;
    uint32_t sample_rate;
    uint64_t frames;
} ZengyDecodedAudio;

void zengy_decoded_free(ZengyDecodedAudio *decoded) {
    if (decoded == NULL) return;
    free(decoded->samples);
    decoded->samples = NULL;
    decoded->channels = 0;
    decoded->sample_rate = 0;
    decoded->frames = 0;
}

static int finish_decode(ZengyDecodedAudio *out, float *samples, uint32_t channels, uint32_t sample_rate, uint64_t frames) {
    if (samples == NULL || channels == 0 || channels > ZENGY_MAX_CHANNELS || sample_rate == 0 || frames == 0) {
        free(samples);
        return ZENGY_DECODE_INVALID;
    }
    out->samples = samples;
    out->channels = channels;
    out->sample_rate = sample_rate;
    out->frames = frames;
    return ZENGY_DECODE_OK;
}

int zengy_decode_vorbis(const void *data, size_t len, ZengyDecodedAudio *out) {
    int error = 0;
    stb_vorbis *vorbis;
    stb_vorbis_info info;
    float *samples = NULL;
    uint64_t frames = 0;
    uint64_t capacity = 0;

    if (data == NULL || out == NULL || len == 0 || len > (size_t)INT32_MAX) return ZENGY_DECODE_INVALID;
    memset(out, 0, sizeof(*out));

    vorbis = stb_vorbis_open_memory((const unsigned char *)data, (int)len, &error, NULL);
    if (vorbis == NULL) return ZENGY_DECODE_INVALID;

    info = stb_vorbis_get_info(vorbis);
    if (info.channels <= 0 || info.channels > ZENGY_MAX_CHANNELS || info.sample_rate == 0) {
        stb_vorbis_close(vorbis);
        return ZENGY_DECODE_INVALID;
    }

    for (;;) {
        float chunk[1024 * ZENGY_MAX_CHANNELS];
        int got = stb_vorbis_get_samples_float_interleaved(
            vorbis,
            info.channels,
            chunk,
            1024 * info.channels
        );
        float *grown;
        uint64_t next_frames;
        if (got < 0) {
            free(samples);
            stb_vorbis_close(vorbis);
            return ZENGY_DECODE_INVALID;
        }
        if (got == 0) break;
        next_frames = frames + (uint64_t)got;
        if (next_frames > ZENGY_MAX_FRAMES) {
            free(samples);
            stb_vorbis_close(vorbis);
            return ZENGY_DECODE_INVALID;
        }
        if (next_frames > capacity) {
            uint64_t next_capacity = capacity == 0 ? 1024 : capacity * 2;
            while (next_capacity < next_frames) next_capacity *= 2;
            grown = (float *)realloc(samples, (size_t)next_capacity * (size_t)info.channels * sizeof(float));
            if (grown == NULL) {
                free(samples);
                stb_vorbis_close(vorbis);
                return ZENGY_DECODE_OOM;
            }
            samples = grown;
            capacity = next_capacity;
        }
        memcpy(
            samples + frames * (uint64_t)info.channels,
            chunk,
            (size_t)got * (size_t)info.channels * sizeof(float)
        );
        frames = next_frames;
    }

    stb_vorbis_close(vorbis);
    return finish_decode(out, samples, (uint32_t)info.channels, info.sample_rate, frames);
}

int zengy_decode_miniaudio(const void *data, size_t len, ZengyDecodedAudio *out) {
    ma_decoder_config config;
    ma_decoder decoder;
    ma_format format = ma_format_unknown;
    ma_uint32 channels = 0;
    ma_uint32 sample_rate = 0;
    float *samples = NULL;
    uint64_t frames = 0;
    uint64_t capacity = 0;
    ma_result result;

    if (data == NULL || out == NULL || len == 0) return ZENGY_DECODE_INVALID;
    memset(out, 0, sizeof(*out));

    config = ma_decoder_config_init(ma_format_f32, 0, 0);
    result = ma_decoder_init_memory(data, len, &config, &decoder);
    if (result != MA_SUCCESS) return ZENGY_DECODE_INVALID;

    result = ma_decoder_get_data_format(&decoder, &format, &channels, &sample_rate, NULL, 0);
    if (result != MA_SUCCESS || format != ma_format_f32 || channels == 0 || channels > ZENGY_MAX_CHANNELS || sample_rate == 0) {
        ma_decoder_uninit(&decoder);
        return ZENGY_DECODE_INVALID;
    }

    for (;;) {
        float chunk[1024 * ZENGY_MAX_CHANNELS];
        ma_uint64 frames_read = 0;
        float *grown;
        uint64_t next_frames;
        result = ma_decoder_read_pcm_frames(&decoder, chunk, 1024, &frames_read);
        if (result != MA_SUCCESS && result != MA_AT_END) {
            free(samples);
            ma_decoder_uninit(&decoder);
            return ZENGY_DECODE_INVALID;
        }
        if (frames_read == 0) break;
        next_frames = frames + frames_read;
        if (next_frames > ZENGY_MAX_FRAMES) {
            free(samples);
            ma_decoder_uninit(&decoder);
            return ZENGY_DECODE_INVALID;
        }
        if (next_frames > capacity) {
            uint64_t next_capacity = capacity == 0 ? 1024 : capacity * 2;
            while (next_capacity < next_frames) next_capacity *= 2;
            grown = (float *)realloc(samples, (size_t)next_capacity * (size_t)channels * sizeof(float));
            if (grown == NULL) {
                free(samples);
                ma_decoder_uninit(&decoder);
                return ZENGY_DECODE_OOM;
            }
            samples = grown;
            capacity = next_capacity;
        }
        memcpy(
            samples + frames * (uint64_t)channels,
            chunk,
            (size_t)frames_read * (size_t)channels * sizeof(float)
        );
        frames = next_frames;
        if (result == MA_AT_END) break;
    }

    ma_decoder_uninit(&decoder);
    return finish_decode(out, samples, channels, sample_rate, frames);
}
