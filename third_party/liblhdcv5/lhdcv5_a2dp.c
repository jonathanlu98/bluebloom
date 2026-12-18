// lhdcv5_a2dp: see lhdcv5_a2dp.h. Blue Bloom's own code (MIT), not part of upstream.
#include "lhdcv5_a2dp.h"

#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>

#include "lhdcv5_enc.h"

// Encode interval handed to the library (encoder.cc L54, A2DP_LHDC_ENCODER_INTERVAL_MS; 10 ms only in low latency mode)
static const uint32_t kIntervalMs = LHDC_ENC_INTERVAL_20MS;

// Nominal kbps per index (src/lhdcv5_api.c L16-27, the 0-8 part)
static const int kKbps44[kLhdcV5IndexCount] = { 64, 160, 192, 240, 320, 400, 480, 900, 1000 };
static const int kKbps48[kLhdcV5IndexCount] = { 64, 160, 192, 256, 320, 400, 500, 900, 1000 };

struct lhdcv5_a2dp {
    lhdcv5_enc_t *enc;
    int sample_rate;
    int bits;
    int index;             // -1 while kbps is between the indexes
    int kbps;              // current target bitrate
    int max_index;
    int min_index;
    size_t max_payload;
    uint32_t mtu;          // what the library packs frames into: max_payload − payload header
    uint32_t block;        // per-channel samples per LHDC frame (5 ms)
    uint8_t sequence;      // payload header byte 1
    uint8_t *pcm16;        // 16-bit conversion buffer, only when bits == 16
};

static void set_error(char *error, size_t error_size, const char *format, ...) {
    if (!error || !error_size) return;
    va_list args;
    va_start(args, format);
    vsnprintf(error, error_size, format, args);
    va_end(args);
}

int lhdcv5_a2dp_kbps(int sample_rate, int index) {
    if (index < 0 || index >= kLhdcV5IndexCount) return 0;
    return sample_rate == 44100 ? kKbps44[index] : kKbps48[index];
}

size_t lhdcv5_a2dp_frame_bytes(int sample_rate, int index) {
    return lhdcv5_a2dp_frame_bytes_for_kbps(sample_rate, lhdcv5_a2dp_kbps(sample_rate, index));
}

// src/lhdcv5_process.c lv5e_enc_lossy_channel_bytes with channel = 2 and ms = 50 (5.0 ms in tenths); the library passes
// kbps × 1000 (src/lhdcv5_api.c lhdcv5_enc_frame_bytes)
size_t lhdcv5_a2dp_frame_bytes_for_kbps(int sample_rate, int kbps) {
    uint32_t bytes = 0;
    if (kbps <= 0 || lhdcv5_enc_frame_bytes((uint32_t)sample_rate, (uint32_t)kbps, &bytes) != LHDC_FRET_SUCCESS) return 0;
    return bytes;
}

// The index whose own bitrate is kbps at this sample rate, or -1
static int index_for_kbps(int sample_rate, int kbps) {
    for (int index = 0; index < kLhdcV5IndexCount; index++) {
        if (lhdcv5_a2dp_kbps(sample_rate, index) == kbps) return index;
    }
    return -1;
}

int lhdcv5_a2dp_max_index(uint8_t p7) {
    switch (p7 & kLhdcV5MaxRateMask) {
        case kLhdcV5MaxRate900: return kLhdcV5IndexHigh;
        case kLhdcV5MaxRate500: return kLhdcV5IndexMid;
        case kLhdcV5MaxRate400: return kLhdcV5IndexLow;
        default: return kLhdcV5IndexHigh1;
    }
}

int lhdcv5_a2dp_min_index(uint8_t p7) {
    switch (p7 & kLhdcV5MinRateMask) {
        case kLhdcV5MinRate400: return kLhdcV5IndexLow;
        case kLhdcV5MinRate256: return kLhdcV5IndexLow3;
        case kLhdcV5MinRate160: return kLhdcV5IndexLow1;
        default: return kLhdcV5IndexLow0;
    }
}

static int clamp_index(const lhdcv5_a2dp *codec, int index) {
    if (index > codec->max_index) index = codec->max_index;
    if (index < codec->min_index) index = codec->min_index;
    return index;
}

lhdcv5_a2dp *lhdcv5_a2dp_open(int sample_rate, int bits_per_sample, int index, int max_index, int min_index,
                              size_t max_payload, char *error, size_t error_size) {
    if (sample_rate != 44100 && sample_rate != 48000 && sample_rate != 96000 && sample_rate != 192000) {
        set_error(error, error_size, "unsupported sample rate %d", sample_rate);
        return NULL;
    }
    if (bits_per_sample != 16 && bits_per_sample != 24) {
        set_error(error, error_size, "unsupported bit depth %d", bits_per_sample);
        return NULL;
    }
    // The library takes a max index of LOW..MAX and a min index of at most LOW (src/lhdcv5_api.c L633-664)
    if (max_index < kLhdcV5IndexLow || max_index >= kLhdcV5IndexCount || min_index < 0 || min_index > kLhdcV5IndexLow ||
        index < 0 || index >= kLhdcV5IndexCount) {
        set_error(error, error_size, "invalid bitrate index %d (min %d, max %d)", index, min_index, max_index);
        return NULL;
    }
    if (max_payload < kLhdcV5PayloadHeaderSize + LHDC_MTU_MIN) {
        set_error(error, error_size, "%zu bytes per packet is below the %u LHDC needs", max_payload,
                  (unsigned)(kLhdcV5PayloadHeaderSize + LHDC_MTU_MIN));
        return NULL;
    }
    lhdcv5_a2dp *codec = calloc(1, sizeof *codec);
    if (!codec) {
        set_error(error, error_size, "out of memory");
        return NULL;
    }
    codec->sample_rate = sample_rate;
    codec->bits = bits_per_sample;
    codec->max_index = max_index;
    codec->min_index = min_index;
    codec->max_payload = max_payload;
    size_t mtu = max_payload - kLhdcV5PayloadHeaderSize;
    codec->mtu = (uint32_t)(mtu > LHDC_MTU_MAX ? LHDC_MTU_MAX : mtu);
    codec->index = clamp_index(codec, index);
    codec->kbps = lhdcv5_a2dp_kbps(sample_rate, codec->index);
    if (lhdcv5_a2dp_frame_bytes(sample_rate, codec->index) > codec->mtu) {
        set_error(error, error_size, "a %d kbps frame (%zu bytes) does not fit in %u bytes per packet",
                  lhdcv5_a2dp_kbps(sample_rate, codec->index), lhdcv5_a2dp_frame_bytes(sample_rate, codec->index), codec->mtu);
        lhdcv5_a2dp_close(codec);
        return NULL;
    }
    codec->enc = lhdcv5_enc_new(LHDC_VERSION_1);
    if (!codec->enc) {
        set_error(error, error_size, "lhdcv5_enc_new failed");
        lhdcv5_a2dp_close(codec);
        return NULL;
    }
    // The same calls in the same order as Android with a fixed quality (encoder.cc L458-484; lhdcv5BT_set_bitrate passes a
    // fixed index on with update_quality_status = true, src/lhdcv5BT_enc.c in AOSP)
    int32_t ret = lhdcv5_enc_init_encoder(codec->enc, (uint32_t)sample_rate, (uint32_t)bits_per_sample, (uint32_t)codec->index,
                                          codec->mtu, kIntervalMs);
    if (ret == LHDC_FRET_SUCCESS) ret = lhdcv5_enc_set_max_bitrate_index(codec->enc, (uint32_t)max_index);
    if (ret == LHDC_FRET_SUCCESS) ret = lhdcv5_enc_set_min_bitrate_index(codec->enc, (uint32_t)min_index);
    if (ret == LHDC_FRET_SUCCESS) ret = lhdcv5_enc_set_bitrate_index(codec->enc, (uint32_t)codec->index, true);
    if (ret == LHDC_FRET_SUCCESS) ret = lhdcv5_enc_get_block_size(codec->enc, &codec->block);
    if (ret != LHDC_FRET_SUCCESS || !codec->block) {
        set_error(error, error_size, "encoder setup failed (%d) at %d Hz, %d-bit, index %d, MTU %u", (int)ret, sample_rate,
                  bits_per_sample, codec->index, codec->mtu);
        lhdcv5_a2dp_close(codec);
        return NULL;
    }
    if (bits_per_sample == 16) {
        codec->pcm16 = malloc((size_t)codec->block * 4);
        if (!codec->pcm16) {
            set_error(error, error_size, "out of memory");
            lhdcv5_a2dp_close(codec);
            return NULL;
        }
    }
    return codec;
}

size_t lhdcv5_a2dp_frames_per_call(const lhdcv5_a2dp *codec) {
    return codec ? codec->block : 0;
}

// 24-bit little-endian signed → sign-extended int32
static inline int32_t read24(const uint8_t *p) {
    return (int32_t)((uint32_t)p[0] << 8 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 24) >> 8;
}

// Round to 16 bits and saturate. No dither, as in sbc_a2dp.c: the codec's own quantization noise is far above 16-bit
// quantization noise, and dither would turn digital silence into noise
static inline int16_t round_to_16(int32_t x) {
    int32_t y = (x + 128) >> 8;
    if (y > INT16_MAX) y = INT16_MAX;
    if (y < INT16_MIN) y = INT16_MIN;
    return (int16_t)y;
}

int lhdcv5_a2dp_encode(lhdcv5_a2dp *codec, const uint8_t *pcm24, uint8_t *out, size_t capacity, size_t *packet_pcm_frames,
                       char *error, size_t error_size) {
    if (!codec || !codec->enc || !pcm24 || !out || !packet_pcm_frames) {
        set_error(error, error_size, "invalid argument");
        return -1;
    }
    *packet_pcm_frames = 0;
    if (capacity < kLhdcV5PayloadHeaderSize + codec->mtu) {
        set_error(error, error_size, "output buffer %zu is smaller than a packet (%u)", capacity,
                  (unsigned)(kLhdcV5PayloadHeaderSize + codec->mtu));
        return -1;
    }
    const uint8_t *input = pcm24;
    size_t input_bytes = (size_t)codec->block * 6;
    if (codec->bits == 16) {
        uint8_t *dst = codec->pcm16;
        for (uint32_t i = 0; i < codec->block * 2; i++) {
            int16_t s = round_to_16(read24(pcm24 + 3 * i));
            dst[2 * i] = (uint8_t)s;
            dst[2 * i + 1] = (uint8_t)((uint16_t)s >> 8);
        }
        input = dst;
        input_bytes = (size_t)codec->block * 4;
    }
    uint32_t written = 0, frames = 0;
    int32_t ret = lhdcv5_enc_encode(codec->enc, input, input_bytes, out + kLhdcV5PayloadHeaderSize,
                                    capacity - kLhdcV5PayloadHeaderSize, &written, &frames);
    if (ret != LHDC_FRET_SUCCESS) {
        set_error(error, error_size, "lhdcv5_enc_encode failed (%d)", (int)ret);
        return -1;
    }
    if (!written) return 0;
    // The header has 6 bits for the frame count; at most 4 frames fit in a 20 ms interval (src/lhdcv5_api.c L272, L447-450)
    if (!frames || frames > 0x3F || kLhdcV5PayloadHeaderSize + written > codec->max_payload) {
        set_error(error, error_size, "encoder produced an invalid packet: %u frames in %u bytes (limit %zu)", frames, written,
                  codec->max_payload - kLhdcV5PayloadHeaderSize);
        return -1;
    }
    out[0] = (uint8_t)(frames << kLhdcV5HeaderFrameShift);
    out[1] = codec->sequence++;
    *packet_pcm_frames = (size_t)frames * codec->block;
    return (int)(kLhdcV5PayloadHeaderSize + written);
}

int lhdcv5_a2dp_set_index(lhdcv5_a2dp *codec, int index, char *error, size_t error_size) {
    if (!codec || !codec->enc || index < 0 || index >= kLhdcV5IndexCount) {
        set_error(error, error_size, "invalid bitrate index %d", index);
        return -1;
    }
    index = clamp_index(codec, index);
    if (index == codec->index) return 0;
    if (lhdcv5_a2dp_frame_bytes(codec->sample_rate, index) > codec->mtu) {
        set_error(error, error_size, "a %d kbps frame does not fit in %u bytes per packet", lhdcv5_a2dp_kbps(codec->sample_rate, index),
                  codec->mtu);
        return -1;
    }
    int32_t ret = lhdcv5_enc_set_bitrate_index(codec->enc, (uint32_t)index, true);
    if (ret != LHDC_FRET_SUCCESS) {
        set_error(error, error_size, "lhdcv5_enc_set_bitrate_index(%d) failed (%d)", index, (int)ret);
        return -1;
    }
    codec->index = index;
    codec->kbps = lhdcv5_a2dp_kbps(codec->sample_rate, index);
    return 0;
}

int lhdcv5_a2dp_set_bitrate_kbps(lhdcv5_a2dp *codec, int kbps, char *error, size_t error_size) {
    if (!codec || !codec->enc) {
        set_error(error, error_size, "invalid argument");
        return -1;
    }
    int low = lhdcv5_a2dp_kbps(codec->sample_rate, codec->min_index);
    int high = lhdcv5_a2dp_kbps(codec->sample_rate, codec->max_index);
    if (kbps < low || kbps > high) {
        set_error(error, error_size, "%d kbps is outside the headphones' range %d-%d kbps", kbps, low, high);
        return -1;
    }
    int index = index_for_kbps(codec->sample_rate, kbps);
    if (index >= 0) return lhdcv5_a2dp_set_index(codec, index, error, error_size);
    if (kbps == codec->kbps) return 0;
    size_t bytes = lhdcv5_a2dp_frame_bytes_for_kbps(codec->sample_rate, kbps);
    if (!bytes || bytes > codec->mtu) {
        set_error(error, error_size, "a %d kbps frame (%zu bytes) does not fit in %u bytes per packet", kbps, bytes, codec->mtu);
        return -1;
    }
    int32_t ret = lhdcv5_enc_set_bitrate_kbps(codec->enc, (uint32_t)kbps);
    if (ret != LHDC_FRET_SUCCESS) {
        set_error(error, error_size, "lhdcv5_enc_set_bitrate_kbps(%d) failed (%d)", kbps, (int)ret);
        return -1;
    }
    codec->index = -1;
    codec->kbps = kbps;
    return 0;
}

int lhdcv5_a2dp_bitrate_kbps(const lhdcv5_a2dp *codec) {
    return codec ? codec->kbps : 0;
}

int lhdcv5_a2dp_index(const lhdcv5_a2dp *codec) {
    return codec ? codec->index : -1;
}

void lhdcv5_a2dp_close(lhdcv5_a2dp *codec) {
    if (!codec) return;
    if (codec->enc) lhdcv5_enc_free(codec->enc);
    free(codec->pcm16);
    free(codec);
}
