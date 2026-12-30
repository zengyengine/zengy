/* Streaming access to the native audio decoders used by `decode.zig`.
 *
 * WAV, AIFF, FLAC and MP3 use the miniaudio implementation that the pinned
 * zig-gamedev/zaudio dependency builds. That build has no Vorbis decoder, so
 * Ogg Vorbis goes through the vendored stb_vorbis.
 *
 * Every decoder works inside a fixed memory budget. The caller owns the output
 * buffer and enforces its own size limit.
 */

#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "miniaudio.h"

/* Included directly so that `open_vorbis_in` can check the scratch budget. */
#define STB_VORBIS_NO_STDIO
#define STB_VORBIS_NO_PUSHDATA_API
#define STB_VORBIS_NO_INTEGER_CONVERSION
#define STB_VORBIS_NO_COMMENTS
#define STB_VORBIS_MAX_CHANNELS 8
#include "stb_vorbis.c"

enum {
    ZENGY_DECODE_OK = 0,
    ZENGY_DECODE_INVALID = 1,
    ZENGY_DECODE_OOM = 2,
};

enum {
    ZENGY_KIND_WAV = 0,
    ZENGY_KIND_VORBIS = 1,
    ZENGY_KIND_FLAC = 2,
    ZENGY_KIND_MP3 = 3,
};

#define ZENGY_MAX_CHANNELS 8
#define ZENGY_MAX_SAMPLE_RATE 768000
/* Working memory of one decoder. A valid Vorbis stream needs well under 1 MiB
 * and the largest valid FLAC frame needs 2 MiB. */
#define ZENGY_WORK_BUDGET (16u * 1024u * 1024u)
#define ZENGY_VORBIS_FIRST_ARENA (1024u * 1024u)
#define ZENGY_HEADER_BYTES 16u

typedef struct ZengyBudget {
    size_t used;
    int exceeded;
} ZengyBudget;

typedef struct ZengyDecoder {
    stb_vorbis *vorbis;
    char *arena;
    int has_decoder;
    ma_decoder decoder;
    ZengyBudget budget;
    uint32_t channels;
    uint32_t sample_rate;
} ZengyDecoder;

static void *budget_malloc(size_t size, void *user) {
    ZengyBudget *budget = (ZengyBudget *)user;
    unsigned char *block;
    if (size > ZENGY_WORK_BUDGET - budget->used) {
        budget->exceeded = 1;
        return NULL;
    }
    block = (unsigned char *)malloc(size + ZENGY_HEADER_BYTES);
    if (block == NULL) return NULL;
    memcpy(block, &size, sizeof(size));
    budget->used += size;
    return block + ZENGY_HEADER_BYTES;
}

static void budget_free(void *ptr, void *user) {
    ZengyBudget *budget = (ZengyBudget *)user;
    unsigned char *block;
    size_t size;
    if (ptr == NULL) return;
    block = (unsigned char *)ptr - ZENGY_HEADER_BYTES;
    memcpy(&size, block, sizeof(size));
    budget->used -= size;
    free(block);
}

static void *budget_realloc(void *ptr, size_t size, void *user) {
    ZengyBudget *budget = (ZengyBudget *)user;
    unsigned char *block;
    unsigned char *grown;
    size_t old_size;
    if (ptr == NULL) return budget_malloc(size, user);
    block = (unsigned char *)ptr - ZENGY_HEADER_BYTES;
    memcpy(&old_size, block, sizeof(old_size));
    if (size > ZENGY_WORK_BUDGET - (budget->used - old_size)) {
        budget->exceeded = 1;
        return NULL;
    }
    grown = (unsigned char *)realloc(block, size + ZENGY_HEADER_BYTES);
    if (grown == NULL) return NULL;
    memcpy(grown, &size, sizeof(size));
    budget->used = budget->used - old_size + size;
    return grown + ZENGY_HEADER_BYTES;
}

/* Same as stb_vorbis_open_memory, but checks that the per-frame scratch memory
 * fits before the first frame is decoded. stb_vorbis does not check those
 * scratch allocations for failure. */
static int open_vorbis_in(ZengyDecoder *d, const unsigned char *data, int len, unsigned int arena_size) {
    stb_vorbis probe;
    stb_vorbis *vorbis;
    stb_vorbis_alloc alloc;
    int status;

    d->arena = (char *)malloc(arena_size);
    if (d->arena == NULL) return ZENGY_DECODE_OOM;
    alloc.alloc_buffer = d->arena;
    alloc.alloc_buffer_length_in_bytes = (int)arena_size;

    vorbis_init(&probe, &alloc);
    probe.stream = (uint8 *)data;
    probe.stream_start = (uint8 *)data;
    probe.stream_end = (uint8 *)data + len;
    probe.stream_len = (uint32)len;
    probe.push_mode = 0;

    status = ZENGY_DECODE_INVALID;
    if (start_decoder(&probe)) {
        unsigned int free_bytes = (unsigned int)(probe.temp_offset - probe.setup_offset);
        unsigned int needed = (unsigned int)sizeof(probe) + probe.temp_memory_required + 256u;
        if (free_bytes < needed) {
            status = ZENGY_DECODE_OOM;
        } else {
            vorbis = vorbis_alloc(&probe);
            if (vorbis != NULL) {
                *vorbis = probe;
                vorbis_pump_first_frame(vorbis);
                d->vorbis = vorbis;
                return ZENGY_DECODE_OK;
            }
            status = ZENGY_DECODE_OOM;
        }
    } else if (probe.error == VORBIS_outofmem || probe.error == VORBIS__no_error) {
        status = ZENGY_DECODE_OOM;
    }
    free(d->arena);
    d->arena = NULL;
    return status;
}

static int open_vorbis(ZengyDecoder *d, const unsigned char *data, int len) {
    int status = open_vorbis_in(d, data, len, ZENGY_VORBIS_FIRST_ARENA);
    if (status == ZENGY_DECODE_OOM) status = open_vorbis_in(d, data, len, ZENGY_WORK_BUDGET);
    /* A stream whose setup does not fit the budget is treated as invalid. */
    if (status == ZENGY_DECODE_OOM) return ZENGY_DECODE_INVALID;
    if (status != ZENGY_DECODE_OK) return status;
    if (d->vorbis->channels <= 0) return ZENGY_DECODE_INVALID;
    d->channels = (uint32_t)d->vorbis->channels;
    d->sample_rate = d->vorbis->sample_rate;
    return ZENGY_DECODE_OK;
}

static int open_miniaudio(ZengyDecoder *d, const void *data, size_t len, int kind) {
    ma_decoder_config config = ma_decoder_config_init(ma_format_f32, 0, 0);
    ma_format format = ma_format_unknown;
    ma_uint32 channels = 0;
    ma_uint32 sample_rate = 0;

    /* Pin the codec so that miniaudio never retries other codecs by trial and error. */
    switch (kind) {
        case ZENGY_KIND_WAV: config.encodingFormat = ma_encoding_format_wav; break;
        case ZENGY_KIND_FLAC: config.encodingFormat = ma_encoding_format_flac; break;
        case ZENGY_KIND_MP3: config.encodingFormat = ma_encoding_format_mp3; break;
        default: return ZENGY_DECODE_INVALID;
    }
    config.allocationCallbacks.pUserData = &d->budget;
    config.allocationCallbacks.onMalloc = budget_malloc;
    config.allocationCallbacks.onRealloc = budget_realloc;
    config.allocationCallbacks.onFree = budget_free;

    if (ma_decoder_init_memory(data, len, &config, &d->decoder) != MA_SUCCESS) return ZENGY_DECODE_INVALID;
    d->has_decoder = 1;
    if (ma_decoder_get_data_format(&d->decoder, &format, &channels, &sample_rate, NULL, 0) != MA_SUCCESS) {
        return ZENGY_DECODE_INVALID;
    }
    if (format != ma_format_f32) return ZENGY_DECODE_INVALID;
    d->channels = channels;
    d->sample_rate = sample_rate;
    return ZENGY_DECODE_OK;
}

void zengy_decoder_close(ZengyDecoder *d) {
    if (d == NULL) return;
    if (d->vorbis != NULL) stb_vorbis_close(d->vorbis);
    free(d->arena);
    if (d->has_decoder) ma_decoder_uninit(&d->decoder);
    free(d);
}

int zengy_decoder_open(const void *data, size_t len, int kind, ZengyDecoder **out, uint32_t *channels, uint32_t *sample_rate) {
    ZengyDecoder *d;
    int status;
    *out = NULL;
    if (data == NULL || len == 0 || len > (size_t)INT_MAX) return ZENGY_DECODE_INVALID;
    d = (ZengyDecoder *)calloc(1, sizeof(*d));
    if (d == NULL) return ZENGY_DECODE_OOM;

    status = kind == ZENGY_KIND_VORBIS ? open_vorbis(d, (const unsigned char *)data, (int)len)
                                       : open_miniaudio(d, data, len, kind);
    if (status == ZENGY_DECODE_OK &&
        (d->channels == 0 || d->channels > ZENGY_MAX_CHANNELS || d->sample_rate == 0 || d->sample_rate > ZENGY_MAX_SAMPLE_RATE)) {
        status = ZENGY_DECODE_INVALID;
    }
    if (status != ZENGY_DECODE_OK) {
        zengy_decoder_close(d);
        return status;
    }
    *out = d;
    *channels = d->channels;
    *sample_rate = d->sample_rate;
    return ZENGY_DECODE_OK;
}

/* Maps each output channel in WAV/SDL order to its Vorbis source channel. */
static const unsigned char vorbis_order[9][8] = {
    {0},
    {0},
    {0, 1},
    {0, 2, 1},
    {0, 1, 2, 3},
    {0, 2, 1, 3, 4},
    {0, 2, 1, 5, 3, 4},
    {0, 2, 1, 6, 5, 3, 4},
    {0, 2, 1, 7, 5, 6, 3, 4},
};

int zengy_decoder_read(ZengyDecoder *d, float *out, uint32_t frames, uint32_t *frames_read) {
    *frames_read = 0;
    if (frames == 0) return ZENGY_DECODE_OK;
    if (d->vorbis != NULL) {
        int channels = (int)d->channels;
        int got = stb_vorbis_get_samples_float_interleaved(d->vorbis, channels, out, (int)frames * channels);
        if (got < 0) return ZENGY_DECODE_INVALID;
        if (channels > 2) {
            int i, c;
            for (i = 0; i < got; ++i) {
                float frame[ZENGY_MAX_CHANNELS];
                float *dst = out + (size_t)i * (size_t)channels;
                memcpy(frame, dst, (size_t)channels * sizeof(float));
                for (c = 0; c < channels; ++c) dst[c] = frame[vorbis_order[channels][c]];
            }
        }
        *frames_read = (uint32_t)got;
        return ZENGY_DECODE_OK;
    } else {
        ma_uint64 got = 0;
        ma_result result = ma_decoder_read_pcm_frames(&d->decoder, out, frames, &got);
        if (d->budget.exceeded) return ZENGY_DECODE_INVALID;
        if (result != MA_SUCCESS && result != MA_AT_END) return ZENGY_DECODE_INVALID;
        if (got > frames) return ZENGY_DECODE_INVALID;
        *frames_read = (uint32_t)got;
        return ZENGY_DECODE_OK;
    }
}
