// lhdcv5_a2dp: A2DP wrapper (configuration bytes + encode + packetize) around the LHDC V5 encoder in this directory (a C
// port of the Rust encoder in AOSP, see VERSION), following Android's LHDC V5 source.
// Source abbreviations (AOSP packages/modules/Bluetooth android17-release c77db469, 2026-05-15):
//   constants.h = system/stack/include/a2dp_vendor_lhdcv5_constants.h
//   lhdcv5.cc   = system/stack/a2dp/a2dp_vendor_lhdcv5.cc
//   encoder.cc  = system/stack/a2dp/a2dp_vendor_lhdcv5_encoder.cc
//   bta_av_co.cc = system/btif/co/bta_av_co.cc
// include/ and src/ hold upstream code; line numbers refer to the commit in VERSION.
// Several instances may be open (the encoder has no globals); a single instance is not thread-safe and may only be used
// from one thread.
#ifndef LHDCV5_A2DP_H
#define LHDCV5_A2DP_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Codec information element: the 11 bytes of the AVDTP Media Codec capability after LOSC(13), media type (0x00<<4) and
// codec type (0xFF) (constants.h L59-80, lhdcv5.cc L293-385 A2DP_BuildInfoLhdcV5, L388-484 A2DP_ParseInfoLhdcV5):
// vendor ID (4, little-endian) | codec ID (2, little-endian) | P6 sample rate bits | P7 bit depth bits, max and min bitrate |
// P8 version bits, frame length | P9 features | P10 features
// A capability may set several sample rate and bit depth bits; a configuration sets exactly 1 bit each.
enum {
    kLhdcV5VendorID = 0x0000053A,     // constants.h L85 (Savitech)
    kLhdcV5CodecID = 0x4C35,          // constants.h L87
    kLhdcV5InfoSize = 11,             // constants.h L82 A2DP_LHDCV5_CODEC_LEN=13, minus the media type and codec type bytes
    kLhdcV5InfoFreqIndex = 6,         // index into the 11 bytes above (P6)
    kLhdcV5InfoFormatIndex = 7,       // P7
    kLhdcV5InfoVersionIndex = 8,      // P8
    kLhdcV5InfoFeatureIndex = 9,      // P9
    kLhdcV5InfoFeature2Index = 10,    // P10
    // P6 sample rate bits (constants.h L89-94)
    kLhdcV5FreqMask = 0x35,
    kLhdcV5Freq44100 = 0x20,
    kLhdcV5Freq48000 = 0x10,
    kLhdcV5Freq96000 = 0x04,
    kLhdcV5Freq192000 = 0x01,
    // P7[2:0] bit depth (constants.h L97-101). Android as source offers 16 and 24 (lhdcv5.cc L60-79) and prefers 24
    // (lhdcv5.cc L1193-1222)
    kLhdcV5BitsMask = 0x07,
    kLhdcV5Bits16 = 0x04,
    kLhdcV5Bits24 = 0x02,
    kLhdcV5Bits32 = 0x01,
    // P7[5:4] the highest bitrate the headphones take (constants.h L104-108); 0 means 1000 kbps, i.e. no limit
    kLhdcV5MaxRateMask = 0x30,
    kLhdcV5MaxRate900 = 0x30,
    kLhdcV5MaxRate500 = 0x20,
    kLhdcV5MaxRate400 = 0x10,
    kLhdcV5MaxRate1000 = 0x00,
    // P7[7:6] the lowest bitrate the headphones take (constants.h L111-115); 0 means 64 kbps, i.e. no limit
    kLhdcV5MinRateMask = 0xC0,
    kLhdcV5MinRate400 = 0xC0,
    kLhdcV5MinRate256 = 0x80,
    kLhdcV5MinRate160 = 0x40,
    kLhdcV5MinRate64 = 0x00,
    // P8[3:0] codec version bits, P8[4] 5 ms frames (constants.h L118-124). The encoder only implements version 1, and
    // Android rejects headphones without it (lhdcv5.cc L276-289); LHDC V5 frames are always 5 ms
    kLhdcV5VersionMask = 0x0F,
    kLhdcV5Version1 = 0x01,
    kLhdcV5FrameLenMask = 0x10,
    kLhdcV5FrameLen5ms = 0x10,
    // P9[6] low latency mode (constants.h L136). Android turns it on only when the user asks (lhdcv5.cc L1694-1712); we
    // never do, so P9 and P10 of a configuration are 0
    kLhdcV5FeatureLowLatency = 0x40,
};

// Media packet = 12-byte RTP header (always present, marker bit 0: lhdcv5.cc L568-572, L1095) + 2-byte LHDC payload header
// + whole LHDC frames (frames never span packets).
// Payload header (lhdcv5.cc L819-837 writes BT_HDR layer_specific little-endian; encoder.cc L801-803 sets it, and
// bta_av_co.cc L650 passes it in): byte 0 = frame count in this packet << 2 (the low 2 bits are fragmentation flags,
// always 0), byte 1 = packet sequence number (low 8 bits, starting at 0, one per packet).
// No SCMS-T byte is added (encoder.cc L187 use_SCMS_T = false).
enum {
    kLhdcV5PayloadHeaderSize = 2,     // constants.h L27 A2DP_LHDC_MPL_HDR_LEN
    kLhdcV5HeaderFrameShift = 2,      // constants.h L28 A2DP_LHDC_HDR_NUM_SHIFT
    // LHDC frame: 2-byte little-endian header whose low 10 bits are the per-channel payload length n, then 2n bytes, so a
    // frame is 2 + 2n bytes (src/lhdcv5_header.c L99, L110-130)
    kLhdcV5FrameHeaderSize = 2,
    kLhdcV5FrameLengthMask = 0x3FF,
};

// Bitrate index: A2DP's quality index and the library's LHDC_QUALITY_* agree for 0-8 (constants.h L40-49,
// encoder.cc L237-275). Nominal kbps (src/lhdcv5_api.c L16-27): 64, 160, 192, 240/256, 320, 400, 480/500, 900, 1000; the
// second value of a pair is for 48/96/192 kHz, the first for 44.1 kHz.
// The library also has 1100-1400 kbps (9-12), but its core rejects targets above 1 Mbps (src/lhdcv5_process.c L1101, L1120).
enum {
    kLhdcV5IndexLow0 = 0,    // 64 kbps
    kLhdcV5IndexLow1 = 1,    // 160
    kLhdcV5IndexLow2 = 2,    // 192
    kLhdcV5IndexLow3 = 3,    // 240 / 256
    kLhdcV5IndexLow4 = 4,    // 320
    kLhdcV5IndexLow = 5,     // 400
    kLhdcV5IndexMid = 6,     // 480 / 500
    kLhdcV5IndexHigh = 7,    // 900
    kLhdcV5IndexHigh1 = 8,   // 1000
    kLhdcV5IndexCount = 9,
};

// Nominal bitrate of an index at a sample rate (kbps); 0 for an invalid index.
int lhdcv5_a2dp_kbps(int sample_rate, int index);
// Bytes of one LHDC frame at an index and sample rate: 2 + 2 × (bitrate × 5 ms / 16), with 44.1 kHz frames scaled to their
// 5.44 ms (src/lhdcv5_process.c L1086-1093, src/lhdcv5_header.c L124-130). A packet holds at least one whole frame, so an
// index is only usable when this fits in max_payload − 2.
size_t lhdcv5_a2dp_frame_bytes(int sample_rate, int index);
// Bytes of one LHDC frame at any bitrate from 64 to 1000 kbps (the same formula; lhdcv5_enc_frame_bytes in the library),
// for the bitrates between the indexes; 0 for an unsupported sample rate or bitrate. Equal to lhdcv5_a2dp_frame_bytes for
// an index's own bitrate.
size_t lhdcv5_a2dp_frame_bytes_for_kbps(int sample_rate, int kbps);
// Highest and lowest index the headphones take, from P7 of their capability or our configuration
// (lhdcv5.cc L1262-1306: the max maps to 8, 7, 6 or 5, the min to 0, 1, 3 or 5).
int lhdcv5_a2dp_max_index(uint8_t p7);
int lhdcv5_a2dp_min_index(uint8_t p7);

typedef struct lhdcv5_a2dp lhdcv5_a2dp;

// sample_rate: 44100/48000/96000/192000. bits_per_sample: 16 or 24 from the configuration (the library input format;
// encode converts our 24-bit PCM to 16 bits when needed).
// index: starting bitrate index; max_index/min_index: the headphones' limits (lhdcv5_a2dp_max_index/min_index), applied
// after init the same way as Android (encoder.cc L458-484); index is clamped to them.
// max_payload: bytes available after the RTP header (outgoing L2CAP MTU − 12). The library gets max_payload − 2 as its MTU
// (encoder.cc L375) and must have at least 300 (include/lhdcv5_enc.h L97); the frame at index must fit as well.
// The encode interval is 20 ms (encoder.cc L54; no low latency mode), which only affects how many frames go into a packet.
// Returns NULL on failure and writes the reason to error.
lhdcv5_a2dp *lhdcv5_a2dp_open(int sample_rate, int bits_per_sample, int index, int max_index, int min_index,
                              size_t max_payload, char *error, size_t error_size);
// PCM frames to feed per lhdcv5_a2dp_encode call: one 5 ms LHDC frame, 240 at 44.1k/48k, 480 at 96k, 960 at 192k.
size_t lhdcv5_a2dp_frames_per_call(const lhdcv5_a2dp *codec);
// pcm24: frames_per_call frames of 24-bit little-endian packed interleaved stereo (6 bytes per frame).
// The library collects frames until a packet's worth is ready (src/lhdcv5_api.c L471); then this writes everything after
// the RTP header (2-byte payload header + LHDC frames) to out and returns the length; *packet_pcm_frames receives the
// per-channel sample count the packet represents (frames × frames_per_call).
// The RTP timestamp is clocked at the sample rate, starts at 0 and advances by packet_pcm_frames for every packet
// (encoder.cc L801-808).
// At most one packet per call; returns 0 if a packet is not complete yet; <0 on error (reason written to error; reopen afterwards).
int lhdcv5_a2dp_encode(lhdcv5_a2dp *codec, const uint8_t *pcm24, uint8_t *out, size_t capacity, size_t *packet_pcm_frames,
                       char *error, size_t error_size);
// Change the bitrate index while streaming (clamped to the headphones' limits). The library switches at the next frame
// boundary where its packet queue is empty (src/lhdcv5_api.c L426-446), so a packet never mixes frame sizes.
// Returns 0, or <0 if the index does not fit in max_payload or the library refuses it (reason written to error).
int lhdcv5_a2dp_set_index(lhdcv5_a2dp *codec, int index, char *error, size_t error_size);
// Change the bitrate to any kbps while streaming (lhdcv5_enc_set_bitrate_kbps), for bitrates between the indexes. It must
// lie within the headphones' limits (the bitrates of min_index and max_index; not clamped) and its frame must fit in
// max_payload − 2. A bitrate that is an index's own goes through lhdcv5_a2dp_set_index, so the library sees exactly the
// calls it sees for that index. Same switching rule as lhdcv5_a2dp_set_index. Returns 0, or <0 with the reason in error.
int lhdcv5_a2dp_set_bitrate_kbps(lhdcv5_a2dp *codec, int kbps, char *error, size_t error_size);
// Target bitrate (kbps) last set, by index or kbps; changes at once, the frames by the next packet at the latest.
int lhdcv5_a2dp_bitrate_kbps(const lhdcv5_a2dp *codec);
// Index of the current bitrate, or -1 when it is a bitrate between the indexes (set by lhdcv5_a2dp_set_bitrate_kbps).
int lhdcv5_a2dp_index(const lhdcv5_a2dp *codec);
void lhdcv5_a2dp_close(lhdcv5_a2dp *codec);

#ifdef __cplusplus
}
#endif

#endif
