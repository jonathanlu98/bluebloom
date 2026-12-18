// LHDC V5 test (no decoder is available under a usable license, so there is no round trip):
// 1. Reference: the encoder library run through a fixed set of configurations (4 sample rates, 16/24-bit, bitrate indexes
//    0-9 and AUTO, two MTUs, mid-stream bitrate, max and min changes) must produce exactly the bytes of the Rust encoder
//    in AOSP it was ported from. The digests below were made from that Rust code (see third_party/liblhdcv5/VERSION) by
//    linking this file against it. The test signals use integer arithmetic only; the encoder itself uses libm (cos, sin,
//    floor) while building its tables, so a mismatch right after a macOS update may come from libm rather than the code.
// 2. lhdcv5_a2dp: packet structure (payload header, sequence number, whole frames of the expected size, packets within the
//    MTU), timestamps, exact on-air bitrate, bitrate switches only between packets, headphone limits, the 16-bit path, and
//    rejected configurations; plus encode time.
// 3. Bitrates between the indexes (lhdcv5_enc_set_bitrate_kbps / lhdcv5_a2dp_set_bitrate_kbps, Blue Bloom additions): exact
//    frame sizes, switches mixed with index switches, limits, and packets at the exact MTU boundary.
// bazel run //tools/codectest:lhdcv5_conformance; exit code is 0 when everything passes.
// --print-reference prints the digests of part 1 instead of checking them.
#include <CommonCrypto/CommonDigest.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "lhdcv5_a2dp.h"
#include "lhdcv5_enc.h"

static int g_failures;
static int g_runs, g_calls;  // part 1 totals

static void fail(const char *format, const char *label) {
    printf("FAILED %s: %s\n", label, format);
    g_failures++;
}

// ---------------- deterministic integer test signals ----------------

typedef struct {
    uint32_t lcg;
    uint32_t phase[3];
    uint32_t sweep;
} Signal;

static uint32_t lcg(Signal *s) {
    s->lcg = s->lcg * 1664525u + 1013904223u;
    return s->lcg;
}

// Parabolic sine of a 32-bit phase, output in ±2^23
static int32_t parabola(uint32_t phase) {
    int32_t x = (int32_t)(phase >> 16) - 32768;          // −32768..32767 over one cycle
    int32_t ax = x < 0 ? -x : x;
    int64_t y = (int64_t)x * (32768 - ax) * 4;           // ±2^32 at the peaks
    return (int32_t)(y >> 9);                             // ±2^23
}

static int32_t clamp24(int64_t v) {
    if (v > 8388607) return 8388607;
    if (v < -8388608) return -8388608;
    return (int32_t)v;
}

// One sample of channel ch; the kind changes every 40 frames so one run covers several signals
static int32_t next_sample(Signal *s, int kind, uint64_t n, int ch) {
    switch (kind % 7) {
        case 0: return (int32_t)lcg(s) >> 8;                                            // full-scale white noise
        case 1: s->sweep += 2000 + (uint32_t)(n & 0xFFFF) * 4; s->phase[0] += s->sweep;  // rising sweep, −6 dB
                return parabola(s->phase[0] + (ch ? 0x40000000u : 0)) / 2;
        case 2: return 0;                                                               // digital silence
        case 3: return ((n / 24) & 1) ? 8388607 : -8388608;                             // full-scale square
        case 4: s->phase[0] += 10716549u; s->phase[1] += 171464786u; s->phase[2] += 685859143u;  // 110/1760/7040 Hz at 44.1k + noise
                return clamp24((int64_t)parabola(s->phase[0]) / 4 + parabola(s->phase[1] + (ch ? 0x2000000u : 0)) / 5 +
                               parabola(s->phase[2]) / 10 + ((int32_t)lcg(s) >> 15));
        case 5: return (n % 997) == 0 ? 7500000 : 0;                                    // sparse impulses
        default: return (int32_t)(lcg(s) % 5) - 2;                                      // ±2 LSB
    }
}

static void fill_pcm(Signal *s, uint8_t *p, uint32_t frames, uint32_t bits, int kind, uint64_t start) {
    for (uint32_t i = 0; i < frames; i++) {
        for (int ch = 0; ch < 2; ch++) {
            int32_t v = next_sample(s, kind, start + i, ch);
            if (bits == 16) {
                int32_t x = v >> 8;
                *p++ = (uint8_t)x;
                *p++ = (uint8_t)(x >> 8);
            } else {
                *p++ = (uint8_t)v;
                *p++ = (uint8_t)(v >> 8);
                *p++ = (uint8_t)(v >> 16);
            }
        }
    }
}

// ---------------- part 1: reference digests ----------------

typedef struct { int at; int op; uint32_t value; } Event;  // op 0 set bitrate (update quality), 1 set bitrate, 2 max, 3 min

static void hash32(CC_SHA256_CTX *ctx, uint32_t v) {
    uint8_t b[4] = { (uint8_t)v, (uint8_t)(v >> 8), (uint8_t)(v >> 16), (uint8_t)(v >> 24) };
    CC_SHA256_Update(ctx, b, 4);
}

static void run_case(CC_SHA256_CTX *ctx, uint32_t rate, uint32_t bits, uint32_t index, uint32_t mtu, int frames,
                     const Event *events, int count, uint32_t seed) {
    lhdcv5_enc_t *h = lhdcv5_enc_new(LHDC_VERSION_1);
    int32_t r = lhdcv5_enc_init_encoder(h, rate, bits, index, mtu, LHDC_ENC_INTERVAL_20MS);
    g_runs++;
    hash32(ctx, rate); hash32(ctx, bits); hash32(ctx, index); hash32(ctx, mtu); hash32(ctx, (uint32_t)r);
    if (r == LHDC_FRET_SUCCESS) {
        uint32_t block = 0;
        lhdcv5_enc_get_block_size(h, &block);
        hash32(ctx, block);
        uint8_t *pcm = malloc((size_t)block * 6);
        static uint8_t out[16384];
        Signal s = { seed, { 0, 0, 0 }, 0 };
        for (int i = 0; i < frames; i++) {
            for (int e = 0; e < count; e++) {
                if (events[e].at != i) continue;
                int32_t er = events[e].op == 0 ? lhdcv5_enc_set_bitrate_index(h, events[e].value, true)
                           : events[e].op == 1 ? lhdcv5_enc_set_bitrate_index(h, events[e].value, false)
                           : events[e].op == 2 ? lhdcv5_enc_set_max_bitrate_index(h, events[e].value)
                                               : lhdcv5_enc_set_min_bitrate_index(h, events[e].value);
                hash32(ctx, 0xEEEEEEEE); hash32(ctx, (uint32_t)er);
            }
            fill_pcm(&s, pcm, block, bits, i / 40, (uint64_t)i * block);
            uint32_t written = 0, written_frames = 0, kbps = 0;
            int32_t er = lhdcv5_enc_encode(h, pcm, (size_t)block * 2 * bits / 8, out, sizeof out, &written, &written_frames);
            g_calls++;
            lhdcv5_enc_get_last_bitrate(h, &kbps);
            hash32(ctx, (uint32_t)er); hash32(ctx, written); hash32(ctx, written_frames); hash32(ctx, kbps);
            if (er != LHDC_FRET_SUCCESS) break;
            CC_SHA256_Update(ctx, out, written);
        }
        free(pcm);
    }
    lhdcv5_enc_free(h);
}

static const uint32_t kRates[] = { 44100, 48000, 96000, 192000 };
static const uint32_t kBits[] = { 16, 24 };

// Digests from the AOSP Rust encoder: per sample rate and bit depth, the grid and then the bitrate-change runs
static const char *const kReference[16] = {
    "cf4bbaca3b2855219e13bb62b334f20ae529cbf7497567fafaba842f460716cb",
    "03fccf7211a4338ede9c05c4dcea1a0737ee9b5a7dc7fb20a210fd5d683b9f9c",
    "0bd831b0260a1730f0a2260d3df6f7445257a9025da6a129ae547f789148c3c5",
    "39db9359df6c7c052b75220fb8915591d50bb7d01e218e4299cb53031d93418b",
    "631124149bdc84ec0494d3698b0393e617827ae7640ded461d8abeb26acaa66c",
    "b73c2983749b8f50fc7cad3aade43ba8fca896c697c8fd5c0bd38b8a85af18ae",
    "79b20fafb105d91f7d7700b87fa05114a7ad9fc6e0139527ce1bcecdd324b9de",
    "25cfdd18c28c47ad5cf35e570777dd083b0d14722fe627254c70fcf78813f7b7",
    "716c2d60b2319474f2f6b65742324a73f3bbf7022c8ddada5920da3dd4418f5f",
    "dbdfa1f3b9602d9ab51e2e1769b6ae491c329dc7cd77c5ea43022bd56132be7a",
    "45d3bfa9a712426a9fdff648dacd73ad7bef5fe111de9628dc013539ff1a0eef",
    "6a9cfdc6db7c298dc6778ab221c5de84ac69bfb0f039242c137c8cb9f4509ce9",
    "52b786fd90b063514818df2676c75f363ed23b6d1bcdcc148d2ababbf63eeb2e",
    "7b2d1284195fa1f30def055c71d191739a56cce1a40f09edd0bbea881d419cf3",
    "ae3cba502431c23084e694bf1b67736f13762e6d781c4d5387a5a42151fc7452",
    "8fc4a2d52a340e64b8bf96b5e6c8103d1a581fdc3e5edcbceb92acd300199996",
};

static void check_reference(bool print) {
    static const uint32_t indexes[] = { 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 13 };
    static const uint32_t mtus[] = { 661, 881 };
    static const Event up_down[] = { {50, 0, 7}, {90, 0, 3}, {130, 1, 8}, {170, 0, 0}, {210, 0, 6}, {250, 1, 5}, {290, 0, 13}, {330, 0, 4} };
    static const Event limits[] = { {30, 2, 6}, {60, 0, 8}, {100, 3, 3}, {140, 0, 1}, {180, 2, 12}, {220, 0, 7}, {260, 3, 0}, {300, 0, 2} };
    static const Event rapid[] = { {1, 0, 7}, {2, 0, 5}, {3, 0, 7}, {4, 0, 5}, {45, 0, 8}, {46, 0, 0}, {47, 0, 8}, {120, 0, 6} };
    int matched = 0;
    for (int r = 0; r < 4; r++) {
        for (int b = 0; b < 2; b++) {
            for (int kind = 0; kind < 2; kind++) {
                CC_SHA256_CTX ctx;
                CC_SHA256_Init(&ctx);
                uint32_t seed = 0x1000u * (uint32_t)(r * 4 + b * 2 + kind + 1);
                if (kind == 0) {
                    for (int i = 0; i < 11; i++) {
                        for (int m = 0; m < 2; m++) run_case(&ctx, kRates[r], kBits[b], indexes[i], mtus[m], 200, NULL, 0, seed++);
                    }
                } else {
                    run_case(&ctx, kRates[r], kBits[b], 5, 881, 400, up_down, 8, seed++);
                    run_case(&ctx, kRates[r], kBits[b], 5, 661, 400, limits, 8, seed++);
                    run_case(&ctx, kRates[r], kBits[b], 6, 881, 200, rapid, 8, seed++);
                }
                uint8_t digest[CC_SHA256_DIGEST_LENGTH];
                CC_SHA256_Final(digest, &ctx);
                char hex[2 * CC_SHA256_DIGEST_LENGTH + 1];
                for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) snprintf(hex + 2 * i, 3, "%02x", digest[i]);
                int slot = r * 4 + b * 2 + kind;
                if (print) {
                    printf("    \"%s\",\n", hex);
                } else if (strcmp(hex, kReference[slot]) == 0) {
                    matched++;
                } else {
                    char label[96];
                    snprintf(label, sizeof label, "reference %u Hz %u-bit %s", kRates[r], kBits[b], kind ? "bitrate changes" : "grid");
                    fail("output differs from the AOSP Rust encoder", label);
                }
            }
        }
    }
    if (!print) printf("Reference: %d of 16 groups identical to the AOSP Rust encoder (%d runs, %d encode calls)\n", matched, g_runs, g_calls);
}

// ---------------- part 2: lhdcv5_a2dp ----------------

typedef struct {
    int packets;
    uint64_t frame_bytes;   // LHDC frame bytes (payload headers excluded)
    uint64_t pcm_frames;    // samples per channel covered by packets
} StreamStats;

// Frame size of the bitrate the wrapper is set to now (index or kbps)
static size_t current_frame_bytes(const lhdcv5_a2dp *codec, int rate) {
    return lhdcv5_a2dp_frame_bytes_for_kbps(rate, lhdcv5_a2dp_bitrate_kbps(codec));
}

// Encodes `calls` blocks and checks every packet; switches (if any) change the bitrate at the given call: values below
// kLhdcV5IndexCount are indexes (lhdcv5_a2dp_set_index), others kbps (lhdcv5_a2dp_set_bitrate_kbps)
static bool check_stream(lhdcv5_a2dp *codec, int rate, size_t max_payload, int calls, const int *switches, int switch_count,
                         StreamStats *stats, const char *label) {
    size_t block = lhdcv5_a2dp_frames_per_call(codec);
    uint8_t *pcm = malloc(block * 6);
    uint8_t *out = malloc(max_payload);
    Signal s = { 0xBEEF, { 0, 0, 0 }, 0 };
    size_t previous_size = current_frame_bytes(codec, rate);
    uint8_t sequence = 0;
    uint64_t fed = 0;
    bool ok = true;
    memset(stats, 0, sizeof *stats);
    char message[200];
    for (int i = 0; i < calls && ok; i++) {
        for (int k = 0; k < switch_count; k++) {
            if (switches[2 * k] != i) continue;
            previous_size = current_frame_bytes(codec, rate);
            int value = switches[2 * k + 1];
            int result = value < kLhdcV5IndexCount ? lhdcv5_a2dp_set_index(codec, value, message, sizeof message)
                                                   : lhdcv5_a2dp_set_bitrate_kbps(codec, value, message, sizeof message);
            if (result < 0) {
                fail(message, label);
                ok = false;
            }
        }
        fill_pcm(&s, pcm, (uint32_t)block, 24, i / 40, fed);
        fed += block;
        size_t pcm_frames = 0;
        int length = lhdcv5_a2dp_encode(codec, pcm, out, max_payload, &pcm_frames, message, sizeof message);
        if (length < 0) {
            fail(message, label);
            ok = false;
            break;
        }
        if (length == 0) continue;
        int frames = out[0] >> kLhdcV5HeaderFrameShift;
        size_t current_size = current_frame_bytes(codec, rate);
        if ((size_t)length > max_payload) { fail("packet longer than the MTU allows", label); ok = false; }
        if ((out[0] & 3) != 0) { fail("fragmentation bits set in the payload header", label); ok = false; }
        if (out[1] != sequence++) { fail("payload header sequence number out of order", label); ok = false; }
        if (frames < 1 || frames > 4 || pcm_frames != (size_t)frames * block) { fail("frame count or timestamp step wrong", label); ok = false; }
        // Walk the frames: all whole, all the same size, either the new or (until the switch lands) the old size
        size_t offset = kLhdcV5PayloadHeaderSize, size = 0;
        int walked = 0;
        while (offset + kLhdcV5FrameHeaderSize <= (size_t)length) {
            size_t n = (size_t)((out[offset] | out[offset + 1] << 8) & kLhdcV5FrameLengthMask);
            size_t frame = kLhdcV5FrameHeaderSize + 2 * n;
            if (size && frame != size) { fail("frames of different sizes in one packet", label); ok = false; }
            size = frame;
            offset += frame;
            walked++;
        }
        if (offset != (size_t)length || walked != frames) { fail("frames do not add up to the packet", label); ok = false; }
        if (size != current_size && size != previous_size) { fail("frame size is neither the old nor the new bitrate", label); ok = false; }
        if (size == current_size) previous_size = current_size;
        stats->packets++;
        stats->frame_bytes += (uint64_t)(length - kLhdcV5PayloadHeaderSize);
        stats->pcm_frames += pcm_frames;
    }
    // Frames still queued in the library: at most one packet's worth
    if (ok && (stats->pcm_frames > fed || fed - stats->pcm_frames > 4 * block)) { fail("samples lost or duplicated", label); ok = false; }
    free(pcm);
    free(out);
    return ok;
}

static void check_wrapper(void) {
    char label[128], message[200];
    int streams = 0, packets = 0;
    // Every rate, both bit depths, every index, three packet budgets (2-DH5 cap, 895 and 1005-byte MTUs)
    static const size_t payloads[] = { 663, 883, 993 };
    for (int r = 0; r < 4; r++) {
        for (int b = 0; b < 2; b++) {
            for (int index = 0; index < kLhdcV5IndexCount; index++) {
                for (int p = 0; p < 3; p++) {
                    int rate = (int)kRates[r];
                    snprintf(label, sizeof label, "%d Hz %u-bit index %d payload %zu", rate, kBits[b], index, payloads[p]);
                    bool fits = lhdcv5_a2dp_frame_bytes(rate, index) + kLhdcV5PayloadHeaderSize <= payloads[p];
                    lhdcv5_a2dp *codec = lhdcv5_a2dp_open(rate, (int)kBits[b], index, kLhdcV5IndexHigh1, kLhdcV5IndexLow0, payloads[p], message, sizeof message);
                    if (!fits) {
                        if (codec) fail("opened although a frame does not fit in a packet", label);
                        lhdcv5_a2dp_close(codec);
                        continue;
                    }
                    if (!codec) { fail(message, label); continue; }
                    StreamStats stats;
                    if (check_stream(codec, rate, payloads[p], 400, NULL, 0, &stats, label)) {
                        // On-air bitrate from the frame size: exact, and within 6% of the nominal rate (2-byte frame headers)
                        double expected = lhdcv5_a2dp_frame_bytes(rate, index) * 8.0 * rate / lhdcv5_a2dp_frames_per_call(codec) / 1000;
                        double measured = stats.frame_bytes * 8.0 * rate / stats.pcm_frames / 1000;
                        int nominal = lhdcv5_a2dp_kbps(rate, index);
                        if (measured != expected || measured < nominal * 0.995 || measured > nominal * 1.06) {
                            snprintf(message, sizeof message, "bitrate %.2f kbps, expected %.2f (nominal %d)", measured, expected, nominal);
                            fail(message, label);
                        }
                        streams++;
                        packets += stats.packets;
                    }
                    lhdcv5_a2dp_close(codec);
                }
            }
        }
    }
    printf("Packets: %d streams, %d packets checked\n", streams, packets);

    // Bitrate switches in both directions land between packets
    for (int r = 0; r < 4; r++) {
        int rate = (int)kRates[r];
        snprintf(label, sizeof label, "%d Hz bitrate switches", rate);
        lhdcv5_a2dp *codec = lhdcv5_a2dp_open(rate, 24, kLhdcV5IndexMid, kLhdcV5IndexHigh1, kLhdcV5IndexLow0, 883, message, sizeof message);
        if (!codec) { fail(message, label); continue; }
        static const int switches[] = { 37, 7, 81, 3, 82, 6, 150, 0, 151, 7, 220, 4, 300, 5 };
        StreamStats stats;
        check_stream(codec, rate, 883, 400, switches, 7, &stats, label);
        if (lhdcv5_a2dp_index(codec) != kLhdcV5IndexLow) fail("index after the last switch", label);
        lhdcv5_a2dp_close(codec);
    }

    // The headphones' declared range: P7 fields map to indexes, opening and switching stay inside it
    if (lhdcv5_a2dp_max_index(0x30) != 7 || lhdcv5_a2dp_max_index(0x20) != 6 || lhdcv5_a2dp_max_index(0x10) != 5 ||
        lhdcv5_a2dp_max_index(0x00) != 8 || lhdcv5_a2dp_min_index(0xC0) != 5 || lhdcv5_a2dp_min_index(0x80) != 3 ||
        lhdcv5_a2dp_min_index(0x40) != 1 || lhdcv5_a2dp_min_index(0x00) != 0) {
        fail("P7 bitrate fields map to the wrong indexes", "limits");
    }
    lhdcv5_a2dp *limited = lhdcv5_a2dp_open(48000, 24, kLhdcV5IndexHigh, kLhdcV5IndexLow, kLhdcV5IndexLow3, 883, message, sizeof message);
    if (!limited || lhdcv5_a2dp_index(limited) != kLhdcV5IndexLow) {
        fail("opening above the headphones' maximum is not clamped", "limits");
    } else {
        StreamStats stats;
        static const int switches[] = { 50, 8, 120, 0 };
        check_stream(limited, 48000, 883, 300, switches, 2, &stats, "limits");
        if (lhdcv5_a2dp_index(limited) != kLhdcV5IndexLow3) fail("switching below the headphones' minimum is not clamped", "limits");
    }
    lhdcv5_a2dp_close(limited);

    // Rejected configurations
    if (lhdcv5_a2dp_open(48000, 24, 5, 8, 0, 301, message, sizeof message)) fail("opened with less than 300 bytes for frames", "reject");
    if (lhdcv5_a2dp_open(44100, 24, kLhdcV5IndexHigh1, 8, 0, 663, message, sizeof message)) fail("opened with a 682-byte frame in 661 bytes", "reject");
    if (lhdcv5_a2dp_open(88200, 24, 5, 8, 0, 883, message, sizeof message)) fail("opened at 88.2 kHz", "reject");
    if (lhdcv5_a2dp_open(48000, 32, 5, 8, 0, 883, message, sizeof message)) fail("opened at 32-bit", "reject");
    if (lhdcv5_a2dp_open(48000, 24, 5, 4, 0, 883, message, sizeof message)) fail("opened with a maximum below 400 kbps", "reject");
    lhdcv5_a2dp *small = lhdcv5_a2dp_open(44100, 24, kLhdcV5IndexHigh, 8, 0, 663, message, sizeof message);
    if (!small || lhdcv5_a2dp_set_index(small, kLhdcV5IndexHigh1, message, sizeof message) == 0 || lhdcv5_a2dp_index(small) != kLhdcV5IndexHigh) {
        fail("switching to a frame that does not fit is not refused", "reject");
    }
    lhdcv5_a2dp_close(small);
    printf("Limits and rejected configurations: checked\n");

    // 16-bit path: our 24-bit input rounded to 16 bits must give what the library makes from the same 16-bit samples
    for (int r = 0; r < 4; r++) {
        int rate = (int)kRates[r];
        snprintf(label, sizeof label, "%d Hz 16-bit path", rate);
        lhdcv5_a2dp *codec = lhdcv5_a2dp_open(rate, 16, kLhdcV5IndexMid, 8, 0, 883, message, sizeof message);
        lhdcv5_enc_t *direct = lhdcv5_enc_new(LHDC_VERSION_1);
        if (!codec || !direct || lhdcv5_enc_init_encoder(direct, (uint32_t)rate, 16, kLhdcV5IndexMid, 881, LHDC_ENC_INTERVAL_20MS) != 0 ||
            lhdcv5_enc_set_max_bitrate_index(direct, 8) != 0 || lhdcv5_enc_set_min_bitrate_index(direct, 0) != 0 ||
            lhdcv5_enc_set_bitrate_index(direct, kLhdcV5IndexMid, true) != 0) {
            fail("setup", label);
        } else {
            size_t block = lhdcv5_a2dp_frames_per_call(codec);
            uint8_t pcm24[960 * 6], pcm16[960 * 4], a[1024], d[1024];
            Signal s = { 7, { 0, 0, 0 }, 0 };
            bool same = true;
            for (int i = 0; i < 300 && same; i++) {
                for (size_t k = 0; k < block * 2; k++) {
                    int32_t v = next_sample(&s, i / 40, (uint64_t)i * block + k / 2, (int)(k & 1));
                    int32_t x = (v + 128) >> 8;
                    if (x > 32767) x = 32767;
                    pcm24[3 * k] = (uint8_t)v; pcm24[3 * k + 1] = (uint8_t)(v >> 8); pcm24[3 * k + 2] = (uint8_t)(v >> 16);
                    pcm16[2 * k] = (uint8_t)x; pcm16[2 * k + 1] = (uint8_t)(x >> 8);
                }
                size_t pcm_frames = 0;
                uint32_t written = 0, frames = 0;
                int length = lhdcv5_a2dp_encode(codec, pcm24, a, sizeof a, &pcm_frames, message, sizeof message);
                lhdcv5_enc_encode(direct, pcm16, block * 4, d, sizeof d, &written, &frames);
                same = length == (written ? (int)written + kLhdcV5PayloadHeaderSize : 0) &&
                       (!written || memcmp(a + kLhdcV5PayloadHeaderSize, d, written) == 0);
            }
            if (!same) fail("output differs from the library fed with the same 16-bit samples", label);
        }
        lhdcv5_a2dp_close(codec);
        if (direct) lhdcv5_enc_free(direct);
    }
    printf("16-bit path: checked\n");

    // Encode time at the heaviest settings
    for (int r = 0; r < 4; r++) {
        int rate = (int)kRates[r];
        lhdcv5_a2dp *codec = lhdcv5_a2dp_open(rate, 24, kLhdcV5IndexHigh, 8, 0, 883, message, sizeof message);
        if (!codec) continue;
        size_t block = lhdcv5_a2dp_frames_per_call(codec);
        uint8_t pcm[960 * 6], out[1024];
        Signal s = { 3, { 0, 0, 0 }, 0 };
        int calls = (int)(5.0 * rate / block);
        clock_t begin = clock();
        for (int i = 0; i < calls; i++) {
            fill_pcm(&s, pcm, (uint32_t)block, 24, 4, (uint64_t)i * block);
            size_t pcm_frames;
            lhdcv5_a2dp_encode(codec, pcm, out, sizeof out, &pcm_frames, message, sizeof message);
        }
        double seconds = (double)(clock() - begin) / CLOCKS_PER_SEC;
        printf("Encode time at %g kHz, %d kbps: %.2f%% of real time\n", rate / 1000.0, lhdcv5_a2dp_bitrate_kbps(codec), seconds / 5 * 100);
        lhdcv5_a2dp_close(codec);
    }
}

// ---------------- part 3: bitrates between the indexes ----------------

static const int kCustomKbps[] = { 525, 550, 600, 700, 750, 800, 825, 850 };
static const int kCustomCount = sizeof kCustomKbps / sizeof kCustomKbps[0];

static void check_custom_bitrates(void) {
    char label[128], message[200];
    int streams = 0, packets = 0;
    // The size query: the index bitrates agree with the index formula; every frame the library makes at a custom bitrate
    // has exactly the queried size
    for (int r = 0; r < 4; r++) {
        int rate = (int)kRates[r];
        for (int index = 0; index < kLhdcV5IndexCount; index++) {
            uint32_t bytes = 0;
            if (lhdcv5_enc_frame_bytes((uint32_t)rate, (uint32_t)lhdcv5_a2dp_kbps(rate, index), &bytes) != LHDC_FRET_SUCCESS ||
                bytes != lhdcv5_a2dp_frame_bytes(rate, index)) {
                snprintf(label, sizeof label, "%d Hz index %d", rate, index);
                fail("lhdcv5_enc_frame_bytes differs from the index frame size", label);
            }
        }
        uint32_t bytes = 0;
        if (lhdcv5_enc_frame_bytes((uint32_t)rate, 63, &bytes) == LHDC_FRET_SUCCESS ||
            lhdcv5_enc_frame_bytes((uint32_t)rate, 1001, &bytes) == LHDC_FRET_SUCCESS) {
            fail("lhdcv5_enc_frame_bytes accepted a bitrate outside 64-1000 kbps", "frame size query");
        }
    }
    if (lhdcv5_a2dp_frame_bytes_for_kbps(88200, 500) != 0) fail("frame size at 88.2 kHz", "frame size query");

    // Streams at each custom bitrate: whole frames of the queried size, packets within the MTU, exact on-air bitrate
    static const size_t payloads[] = { 663, 883 };
    for (int r = 0; r < 4; r++) {
        for (int c = 0; c < kCustomCount; c++) {
            for (int p = 0; p < 2; p++) {
                int rate = (int)kRates[r], kbps = kCustomKbps[c];
                snprintf(label, sizeof label, "%d Hz %d kbps payload %zu", rate, kbps, payloads[p]);
                lhdcv5_a2dp *codec = lhdcv5_a2dp_open(rate, 24, kLhdcV5IndexMid, kLhdcV5IndexHigh1, kLhdcV5IndexLow0, payloads[p], message, sizeof message);
                if (!codec) { fail(message, label); continue; }
                bool fits = lhdcv5_a2dp_frame_bytes_for_kbps(rate, kbps) + kLhdcV5PayloadHeaderSize <= payloads[p];
                int result = lhdcv5_a2dp_set_bitrate_kbps(codec, kbps, message, sizeof message);
                if (!fits) {
                    if (result == 0) fail("switched to a bitrate whose frame does not fit", label);
                    lhdcv5_a2dp_close(codec);
                    continue;
                }
                if (result < 0 || lhdcv5_a2dp_bitrate_kbps(codec) != kbps || lhdcv5_a2dp_index(codec) != -1) {
                    fail(result < 0 ? message : "bitrate or index after switching", label);
                    lhdcv5_a2dp_close(codec);
                    continue;
                }
                StreamStats stats;
                // Switched before the first encode (empty queue), so every frame is at the custom bitrate
                if (check_stream(codec, rate, payloads[p], 400, NULL, 0, &stats, label)) {
                    double expected = lhdcv5_a2dp_frame_bytes_for_kbps(rate, kbps) * 8.0 * rate / lhdcv5_a2dp_frames_per_call(codec) / 1000;
                    double measured = stats.frame_bytes * 8.0 * rate / stats.pcm_frames / 1000;
                    if (measured != expected || measured < kbps * 0.995 || measured > kbps * 1.06) {
                        snprintf(message, sizeof message, "bitrate %.2f kbps, expected %.2f (nominal %d)", measured, expected, kbps);
                        fail(message, label);
                    }
                    streams++;
                    packets += stats.packets;
                }
                lhdcv5_a2dp_close(codec);
            }
        }
    }
    printf("Custom bitrates: %d streams, %d packets checked\n", streams, packets);

    // Switches between custom bitrates and indexes in both directions land between packets. An index switch right after a
    // custom bitrate it would round up to (550 → 900 kbps) must take effect
    for (int r = 0; r < 4; r++) {
        int rate = (int)kRates[r];
        snprintf(label, sizeof label, "%d Hz custom bitrate switches", rate);
        lhdcv5_a2dp *codec = lhdcv5_a2dp_open(rate, 24, kLhdcV5IndexMid, kLhdcV5IndexHigh1, kLhdcV5IndexLow0, 883, message, sizeof message);
        if (!codec) { fail(message, label); continue; }
        static const int switches[] = { 20, 550, 60, kLhdcV5IndexHigh, 100, 825, 101, 600, 150, kLhdcV5IndexLow, 200, 750, 260, 700, 330, 900 };
        StreamStats stats;
        check_stream(codec, rate, 883, 400, switches, 8, &stats, label);
        uint32_t quality = 0;
        if (lhdcv5_a2dp_index(codec) != kLhdcV5IndexHigh || lhdcv5_a2dp_bitrate_kbps(codec) != 900) fail("index after the last switch", label);
        lhdcv5_a2dp_close(codec);
        lhdcv5_enc_t *direct = lhdcv5_enc_new(LHDC_VERSION_1);
        if (!direct || lhdcv5_enc_init_encoder(direct, (uint32_t)rate, 24, kLhdcV5IndexMid, 881, LHDC_ENC_INTERVAL_20MS) != 0 ||
            lhdcv5_enc_set_bitrate_kbps(direct, 550) != 0 || lhdcv5_enc_get_quality_mode(direct, &quality) != 0 || quality != LHDC_QUALITY_CUSTOM) {
            fail("quality mode after a custom bitrate", label);
        } else {
            uint32_t kbps = 0;
            if (lhdcv5_enc_set_bitrate_index(direct, kLhdcV5IndexHigh, true) != 0 || lhdcv5_enc_get_last_bitrate(direct, &kbps) != 0 || kbps != 900) {
                fail("index switch after a custom bitrate it rounds up to was skipped", label);
            }
        }
        if (direct) lhdcv5_enc_free(direct);
        // A custom bitrate the max or min index then clamps becomes that index (quality mode included); one they leave alone
        // stays custom
        snprintf(label, sizeof label, "%d Hz custom bitrate clamped by max/min", rate);
        direct = lhdcv5_enc_new(LHDC_VERSION_1);
        uint32_t kbps = 0;
        bool ok = direct && lhdcv5_enc_init_encoder(direct, (uint32_t)rate, 24, kLhdcV5IndexMid, 881, LHDC_ENC_INTERVAL_20MS) == 0 &&
                  lhdcv5_enc_set_bitrate_kbps(direct, 850) == 0 && lhdcv5_enc_set_max_bitrate_index(direct, kLhdcV5IndexHigh) == 0 &&
                  lhdcv5_enc_get_quality_mode(direct, &quality) == 0 && quality == LHDC_QUALITY_CUSTOM &&
                  lhdcv5_enc_get_last_bitrate(direct, &kbps) == 0 && kbps == 850 &&
                  lhdcv5_enc_set_max_bitrate_index(direct, kLhdcV5IndexMid) == 0 && lhdcv5_enc_get_quality_mode(direct, &quality) == 0 &&
                  quality == kLhdcV5IndexMid && lhdcv5_enc_get_last_bitrate(direct, &kbps) == 0 && kbps == (uint32_t)lhdcv5_a2dp_kbps(rate, kLhdcV5IndexMid) &&
                  lhdcv5_enc_set_bitrate_kbps(direct, 350) == 0 && lhdcv5_enc_set_min_bitrate_index(direct, kLhdcV5IndexLow) == 0 &&
                  lhdcv5_enc_get_quality_mode(direct, &quality) == 0 && quality == kLhdcV5IndexLow &&
                  lhdcv5_enc_get_last_bitrate(direct, &kbps) == 0 && kbps == 400;
        if (!ok) fail("quality mode or bitrate after clamping a custom bitrate", label);
        if (direct) lhdcv5_enc_free(direct);
    }

    // Limits: outside the headphones' range, or a frame that does not fit, is refused and the bitrate stays
    lhdcv5_a2dp *limited = lhdcv5_a2dp_open(48000, 24, kLhdcV5IndexLow, kLhdcV5IndexMid, kLhdcV5IndexLow3, 883, message, sizeof message);
    if (!limited || lhdcv5_a2dp_set_bitrate_kbps(limited, 550, message, sizeof message) == 0 ||
        lhdcv5_a2dp_set_bitrate_kbps(limited, 200, message, sizeof message) == 0 || lhdcv5_a2dp_bitrate_kbps(limited) != 400) {
        fail("a custom bitrate outside the headphones' range was not refused", "custom limits");
    }
    lhdcv5_a2dp_close(limited);

    // Exact MTU boundary: a payload of exactly 2 + frame bytes takes the bitrate, one byte less refuses it; and in the
    // library the packets at every MTU from 300 to 1007 stay within it for every custom bitrate that fits
    for (int r = 0; r < 4; r++) {
        int rate = (int)kRates[r];
        for (int c = 0; c < kCustomCount; c++) {
            int kbps = kCustomKbps[c];
            size_t exact = kLhdcV5PayloadHeaderSize + lhdcv5_a2dp_frame_bytes_for_kbps(rate, kbps);
            snprintf(label, sizeof label, "%d Hz %d kbps exact MTU %zu", rate, kbps, exact);
            lhdcv5_a2dp *at = lhdcv5_a2dp_open(rate, 24, kLhdcV5IndexLow, kLhdcV5IndexHigh1, kLhdcV5IndexLow0, exact, message, sizeof message);
            lhdcv5_a2dp *below = lhdcv5_a2dp_open(rate, 24, kLhdcV5IndexLow, kLhdcV5IndexHigh1, kLhdcV5IndexLow0, exact - 1, message, sizeof message);
            if (!at || lhdcv5_a2dp_set_bitrate_kbps(at, kbps, message, sizeof message) != 0) {
                fail("refused at exactly one frame per packet", label);
            } else {
                StreamStats stats;
                check_stream(at, rate, exact, 120, NULL, 0, &stats, label);
            }
            if (below && lhdcv5_a2dp_set_bitrate_kbps(below, kbps, message, sizeof message) == 0) fail("took a frame one byte over the MTU", label);
            lhdcv5_a2dp_close(at);
            lhdcv5_a2dp_close(below);
        }
    }
    int boundary_runs = 0;
    for (int r = 0; r < 4; r++) {
        uint32_t rate = kRates[r];
        for (uint32_t mtu = LHDC_MTU_MIN; mtu <= 1007; mtu += 7) {
            for (int c = 0; c < kCustomCount; c++) {
                uint32_t kbps = (uint32_t)kCustomKbps[c], bytes = 0;
                lhdcv5_enc_frame_bytes(rate, kbps, &bytes);
                lhdcv5_enc_t *h = lhdcv5_enc_new(LHDC_VERSION_1);
                if (!h || lhdcv5_enc_init_encoder(h, rate, 24, LHDC_QUALITY_LOW, mtu, LHDC_ENC_INTERVAL_20MS) != 0) {
                    fail("setup", "MTU sweep");
                    if (h) lhdcv5_enc_free(h);
                    continue;
                }
                int32_t set = lhdcv5_enc_set_bitrate_kbps(h, kbps);
                if (bytes > mtu) {
                    if (set != LHDC_FRET_BUF_NOT_ENOUGH) fail("took a frame longer than the MTU", "MTU sweep");
                    lhdcv5_enc_free(h);
                    continue;
                }
                if (set != LHDC_FRET_SUCCESS) {
                    snprintf(label, sizeof label, "%u Hz %u kbps MTU %u", rate, kbps, mtu);
                    fail("refused a frame that fits", label);
                    lhdcv5_enc_free(h);
                    continue;
                }
                uint32_t block = 0;
                lhdcv5_enc_get_block_size(h, &block);
                uint8_t pcm[960 * 6], out[2048];
                Signal s = { 11, { 0, 0, 0 }, 0 };
                for (int i = 0; i < 40; i++) {
                    fill_pcm(&s, pcm, block, 24, 4, (uint64_t)i * block);
                    uint32_t written = 0, frames = 0;
                    if (lhdcv5_enc_encode(h, pcm, (size_t)block * 6, out, sizeof out, &written, &frames) != LHDC_FRET_SUCCESS || written > mtu) {
                        snprintf(label, sizeof label, "%u Hz %u kbps MTU %u", rate, kbps, mtu);
                        fail("packet over the MTU or encode error", label);
                        break;
                    }
                }
                boundary_runs++;
                lhdcv5_enc_free(h);
            }
        }
    }
    printf("Custom bitrate limits and MTU boundary: checked (%d MTU sweep runs)\n", boundary_runs);
}

int main(int argc, char **argv) {
    bool print = argc > 1 && strcmp(argv[1], "--print-reference") == 0;
    check_reference(print);
    if (print) return 0;
    check_wrapper();
    check_custom_bitrates();
    printf(g_failures ? "%d failed\n" : "All passed\n", g_failures);
    return g_failures ? 1 : 0;
}
