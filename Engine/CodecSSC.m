// SSC (Samsung Scalable Codec, marketed as Samsung Seamless Codec), the vendor codec of Samsung's Galaxy Buds; encoder in third_party/ssc.
// Media packet: 12-byte RTP header + whole SSC frames of 864 samples back to back, no payload header (a frame gives its own size
// through the rate code in its header). The RTP timestamp advances by 1 per packet, not by samples: what Galaxy phones send, and what
// crossc (https://github.com/mrquantumoff/crossc) streams to Galaxy Buds4 Pro and Buds3 Pro with.
// Modes, by sample rate: UHQ 96 kHz/24-bit, HiFi 48 kHz/24-bit, plain SSC 48 or 44.1 kHz/16-bit. 44.1 and 48 kHz share one encoder mode.
// The encoder can write more bitrates than the ones below, but the Buds do not decode them: crossc measured silence at UHQ 442 and
// 886 kbps on Buds4 Pro and Buds3 Pro, and 229 kbps as the most they take at 48 kHz. So UHQ is where the quality is (584 against
// 229 kbps), and this codec asks for it whatever the source's sample rate (preferredSampleRateAmong:capability:).
// Adaptive bitrate: the rate code is in every frame, so the bitrate changes between two packets without a new configuration or a
// new encoder (BitrateAdapter).
// Experimental: checked against sscdec (tools/codectest/ssc_codec) and played on Galaxy Buds4 Pro (UHQ at 584, 291 and 152 kbps, HiFi at 229);
// other models have not been tried with Blue Bloom.

#import "A2DPCodec.h"
#import "A2DPProtocol.h"
#import "BBLog.h"
#import "BitrateAdapter.h"
#import "PCMSource.h"
#include <stdatomic.h>
#include "ssc_encoder.h"

static const uint32_t kSSCVendorID = 0x00000075;
static const uint16_t kSSCCodecID = 0x0103;
static const uint32_t kSSCSSRC = 1;
// Capability and configuration byte after the codec ID, counted from the media type byte. Bits: crossc crates/avdtp/src/codec.rs.
// Galaxy Buds4 Pro declare 0x3E. 0x80 (an older 96 kHz mode) and 0x40 (32 kHz) are left alone: no headphones known to need them
static const size_t kSSCModeByte = 8;
enum {
    kSSCFreq44100 = 0x20,
    kSSCFreq48000 = 0x10,
    kSSCUnlimited = 0x08,    // "no bitrate limit": added to every mode when the headphones declare it, as Galaxy phones do
    kSSCHiFi48000 = 0x04,
    kSSCUHQ96000 = 0x02,
    kSSCUHQDisabled = 0x01,  // the headphones declare UHQ but do not take it now; never part of a configuration
};

typedef struct {
    int kbps;
    int framesPerPacket;
} SSCRate;

// Bitrates the Buds are known to decode, high to low. The lower UHQ rates go two frames to a packet, as Galaxy phones send them: half
// the packets, 672 bytes at both 584 and 291 kbps, which still fits a single 2-DH5 baseband packet (kA2DP2DH5L2CAPMTU)
static const SSCRate kUHQRates[] = { { 584, 1 }, { 291, 2 }, { 152, 2 } };
static const SSCRate kBaseRates[] = { { 229, 1 }, { 192, 1 }, { 128, 1 }, { 88, 1 } };
enum { kSSCMaxTiers = 4, kSSCMaxFramesPerPacket = 2 };

// A bitrate tier's identifier; the fixed ones are the index into the rates above plus 1
enum { kSSCPresetAdaptive = 0, kSSCPresetHigh = 1, kSSCPresetStandard = 2, kSSCPresetMobile = 3 };

static BOOL IsUHQ(double sampleRate) { return sampleRate == 96000; }

static size_t PacketBytes(SSCRate rate, int sampleRate) {
    return kRTPHeaderBytes + (size_t)rate.framesPerPacket * (size_t)ssc_encoder_frame_bytes(sampleRate, rate.kbps * 1000);
}

// Bitrates to stream a tier with, high to low: every rate from the tier down when adaptive, otherwise only the highest that fits. A
// packet that does not fit the MTU goes with one frame instead of two, else the rate is left out. Returns how many there are
static int RatesForPreset(NSInteger preset, int sampleRate, uint16_t outMTU, SSCRate rates[kSSCMaxTiers]) {
    const SSCRate *all = IsUHQ(sampleRate) ? kUHQRates : kBaseRates;
    int total = IsUHQ(sampleRate) ? (int)(sizeof kUHQRates / sizeof kUHQRates[0]) : (int)(sizeof kBaseRates / sizeof kBaseRates[0]);
    BOOL adaptive = preset == kSSCPresetAdaptive;
    int count = 0;
    for (int i = adaptive ? 0 : (int)preset - 1; i < total; i++) {
        SSCRate rate = all[i];
        if (PacketBytes(rate, sampleRate) > outMTU) rate.framesPerPacket = 1;
        if (PacketBytes(rate, sampleRate) > outMTU) continue;
        rates[count++] = rate;
        if (!adaptive) break;
    }
    return count;
}

#pragma mark - Encoder

@interface SSCEncoder : NSObject <A2DPEncoder>
@end

@implementation SSCEncoder {
    ssc_encoder *_ssc;
    int _sampleRate;
    NSInteger _preset;
    uint16_t _outMTU;
    SSCRate _rates[kSSCMaxTiers];
    int _rateCount;
    BitrateAdapter *_adapter;  // Only present when adaptive; its tiers are _rates
    _Atomic(int) _kbps;        // currentRate; read from other threads through bitrateKbps
    NSString *_guardKey;
    // The packet being filled: its bitrate is fixed when its first frame is encoded, so one packet never mixes bitrates
    NSMutableData *_packet;
    size_t _packetLength;
    int _framesInPacket;
    SSCRate _packetRate;
    int32_t _samples[2 * SSC_ENC_FRAME_SAMPLES];
    uint16_t _sequence;
    uint32_t _timestamp;
}

- (instancetype)initWithRate:(double)rate preset:(NSInteger)preset outMTU:(uint16_t)outMTU guardKey:(NSString *)guardKey error:(NSString **)error {
    if ((self = [super init])) {
        _sampleRate = (int)rate;
        _guardKey = [guardKey copy];
        if (![self usePreset:preset outMTU:outMTU]) {
            if (error) *error = [NSString stringWithFormat:@"Media channel MTU %u is too small for SSC", outMTU];
            return nil;
        }
        _ssc = ssc_encoder_create(_sampleRate);
        if (!_ssc) {
            if (error) *error = [NSString stringWithFormat:@"Failed to open SSC encoder at %d Hz", _sampleRate];
            return nil;
        }
        _packet = [NSMutableData dataWithLength:kRTPHeaderBytes + kSSCMaxFramesPerPacket * SSC_ENC_MAX_FRAME_BYTES];
        _packetRate = [self currentRate];
    }
    return self;
}

- (void)dealloc {
    if (_ssc) ssc_encoder_destroy(_ssc);
}

// Sets the bitrates for a tier and MTU; NO (nothing changed) when not even the lowest fits. The adapter is only replaced when they
// differ, with its backoff handed over
- (BOOL)usePreset:(NSInteger)preset outMTU:(uint16_t)outMTU {
    SSCRate rates[kSSCMaxTiers] = { { 0, 0 } };
    int count = RatesForPreset(preset, _sampleRate, outMTU, rates);
    if (count == 0) return NO;
    BOOL same = _rateCount == count && preset == _preset && memcmp(rates, _rates, (size_t)count * sizeof rates[0]) == 0;
    _preset = preset;
    _outMTU = outMTU;
    if (same) return YES;
    int previousKbps = _rateCount ? [self currentRate].kbps : 0;
    memcpy(_rates, rates, sizeof _rates);
    _rateCount = count;
    [_adapter saveGuard];
    _adapter = nil;
    if (preset != kSSCPresetAdaptive) {
        [self publishRate];
        return YES;
    }
    // Going on from the bitrate streamed so far; a new stream starts at the top
    int start = 0;
    while (previousKbps && start < count - 1 && _rates[start].kbps > previousKbps) start++;
    NSMutableArray<NSNumber *> *kbps = [NSMutableArray array];
    for (int i = 0; i < count; i++) [kbps addObject:@(_rates[i].kbps)];
    _adapter = [[BitrateAdapter alloc] initWithName:@"SSC" tierKbps:kbps startTier:start key:_guardKey];
    [self publishRate];
    return YES;
}

- (void)publishRate {
    atomic_store_explicit(&_kbps, [self currentRate].kbps, memory_order_relaxed);
}

- (SSCRate)currentRate {
    return _rates[_adapter ? _adapter.tier : 0];
}

- (size_t)framesPerCall {
    return SSC_ENC_FRAME_SAMPLES;
}

- (double)bitrateKbps {
    return atomic_load_explicit(&_kbps, memory_order_relaxed);
}

- (uint16_t)rtpSequence { return _sequence; }
- (void)setRtpSequence:(uint16_t)sequence { _sequence = sequence; }
- (uint32_t)rtpTimestamp { return _timestamp; }
- (void)setRtpTimestamp:(uint32_t)timestamp { _timestamp = timestamp; }

// BitrateAdapter's thresholds are in packets of about 18 ms (SBC, AAC). A UHQ packet at 584 kbps is 9 ms, and counted as it is, a
// backlog of 54 ms would already cost two tiers, 584 → 152 kbps
- (void)tickAdaptiveBitrate:(double)dt queueDepth:(NSUInteger)depth {
    NSUInteger framesPerUnit = IsUHQ(_sampleRate) ? 2 : 1;
    if ([_adapter updateWithDepth:depth * (NSUInteger)_packetRate.framesPerPacket / framesPerUnit seconds:dt]) [self publishRate];
}

- (void)braceFor:(double)seconds {
    [_adapter braceFor:seconds];
}

- (void)restartAdaptiveBitrate {
    [_adapter restartProbing];
}

// Another tier in the same mode: applied to the next packet, the encoder's history stays
- (BOOL)applyConfiguration:(CodecConfiguration *)configuration {
    if (![configuration.codec isEqualToString:CodecIDSSC] || (int)configuration.sampleRate != _sampleRate) return NO;
    return [self usePreset:[configuration.parameters[@"preset"] integerValue] outMTU:_outMTU];
}

- (BOOL)applyOutMTU:(uint16_t)outMTU {
    return [self usePreset:_preset outMTU:outMTU];
}

- (NSArray<NSData *> *)encode:(const uint8_t *)pcm error:(NSString **)error {
    if (_framesInPacket == 0) {
        _packetRate = [self currentRate];
        _packetLength = kRTPHeaderBytes;
    }
    for (size_t i = 0; i < 2 * SSC_ENC_FRAME_SAMPLES; i++, pcm += kPCMBytesPerSample / 2) {
        _samples[i] = (int32_t)((uint32_t)pcm[0] << 8 | (uint32_t)pcm[1] << 16 | (uint32_t)pcm[2] << 24) >> 8;
    }
    uint8_t *packet = _packet.mutableBytes;
    int length = ssc_encode_s32(_ssc, _samples, 24, _packetRate.kbps * 1000, 0, packet + _packetLength, (int)(_packet.length - _packetLength));
    if (length <= 0) {
        if (error) *error = [NSString stringWithFormat:@"SSC encoding error %d at %d kbps", length, _packetRate.kbps];
        return nil;
    }
    _packetLength += (size_t)length;
    if (++_framesInPacket < _packetRate.framesPerPacket) return @[];
    _framesInPacket = 0;
    A2DPWriteRTPHeader(packet, _sequence++, _timestamp++, kSSCSSRC, NO);
    return @[[NSData dataWithBytes:packet length:_packetLength]];
}

@end

#pragma mark - Codec

@interface SSCCodec : A2DPCodec
@end

@implementation SSCCodec

+ (void)load { [A2DPCodec registerCodecClass:self]; }

- (CodecID)identifier { return CodecIDSSC; }
- (NSString *)displayName { return @"SSC"; }
- (NSInteger)rank { return 20; }
- (BOOL)isPremium { return YES; }
- (BOOL)isExperimental { return YES; }
- (NSArray<NSNumber *> *)badgeColors { return @[@0x3B5BFD, @0x7A4DF3]; }
- (NSString *)credit { return @"samsung-ssc-encoder — William Ho, Xiph.Org Foundation · BSD 3-Clause"; }
- (NSString *)trademark { return @"Samsung and Galaxy Buds are trademarks of Samsung Electronics Co., Ltd."; }
- (NSURL *)creditURL { return [NSURL URLWithString:@"https://github.com/WillyBilly06/samsung-ssc-encoder"]; }

- (NSArray<CodecPreset *> *)presets {
    return @[
        [CodecPreset adaptivePresetWithID:kSSCPresetAdaptive kbpsBySampleRate:@{ @44100: @229, @48000: @229, @96000: @584 } minimumKbps:88],
        [CodecPreset presetWithID:kSSCPresetHigh kbpsBySampleRate:@{ @44100: @229, @48000: @229, @96000: @584 }],
        [CodecPreset presetWithID:kSSCPresetStandard kbpsBySampleRate:@{ @44100: @192, @48000: @192, @96000: @291 }],
        [CodecPreset presetWithID:kSSCPresetMobile kbpsBySampleRate:@{ @44100: @128, @48000: @128, @96000: @152 }],
    ];
}

- (NSInteger)defaultPresetID { return kSSCPresetAdaptive; }

- (NSData *)fullCapabilityElement {
    static const uint8_t element[] = { 0x00, 0xFF, 0x75, 0x00, 0x00, 0x00, 0x03, 0x01,
                                       kSSCFreq44100 | kSSCFreq48000 | kSSCUnlimited | kSSCHiFi48000 | kSSCUHQ96000 };
    return [NSData dataWithBytes:element length:sizeof(element)];
}

- (BOOL)matchesElement:(NSData *)element {
    return A2DPIsVendorElement(element, kSSCVendorID, kSSCCodecID, kSSCModeByte + 1);
}

// Configuration bits for a sample rate, without kSSCUnlimited; 0 when the headphones do not declare the mode
static uint8_t ModeForRate(uint8_t capability, double rate) {
    if (rate == 96000) return (capability & kSSCUHQDisabled) ? 0 : capability & kSSCUHQ96000;
    if (rate == 48000) return (capability & kSSCHiFi48000) ? kSSCHiFi48000 : capability & kSSCFreq48000;
    if (rate == 44100) return capability & kSSCFreq44100;
    return 0;
}

- (NSArray<NSNumber *> *)sampleRatesInCapability:(NSData *)element {
    uint8_t capability = ((const uint8_t *)element.bytes)[kSSCModeByte];
    NSMutableArray *rates = [NSMutableArray array];
    for (NSNumber *rate in @[@44100, @48000, @96000]) {
        if (ModeForRate(capability, rate.doubleValue)) [rates addObject:rate];
    }
    return rates;
}

// The mode decides the quality, not the match with the source: a 44.1 kHz track resampled to 96 kHz gets 584 kbps at 24 bits, sent as
// it is 229 kbps at 16 bits. Without UHQ, HiFi's 24 bits come before a native 44.1 kHz
- (double)preferredSampleRateAmong:(NSArray<NSNumber *> *)rates capability:(NSData *)element {
    if ([rates containsObject:@96000]) return 96000;
    uint8_t capability = ((const uint8_t *)element.bytes)[kSSCModeByte];
    return [rates containsObject:@48000] && (capability & kSSCHiFi48000) ? 48000 : 0;
}

- (CodecConfiguration *)configurationForCapability:(NSData *)element sampleRate:(double)rate options:(CodecOptions *)options {
    uint8_t capability = ((const uint8_t *)element.bytes)[kSSCModeByte];
    uint8_t mode = ModeForRate(capability, rate);
    if (!mode) return nil;
    // One configuration byte, whatever follows it in the capability; only bits the headphones declare
    NSMutableData *config = [NSMutableData dataWithBytes:element.bytes length:kSSCModeByte + 1];
    uint8_t *bytes = config.mutableBytes;
    bytes[0] = kMediaAudio << 4;
    bytes[kSSCModeByte] = (uint8_t)(mode | (capability & kSSCUnlimited));
    CodecPreset *preset = [self presetForOptions:options];
    double kbps = [preset kbpsAtSampleRate:rate];
    int bits = mode & (kSSCUHQ96000 | kSSCHiFi48000) ? 24 : 16;
    NSString *name = mode == kSSCUHQ96000 ? @"SSC UHQ" : mode == kSSCHiFi48000 ? @"SSC HiFi" : @"SSC";
    NSString *quality = preset.adaptive ? @"adaptive bitrate" : [NSString stringWithFormat:@"%.0f kbps", kbps];
    NSString *summary = [NSString stringWithFormat:@"%@ %g kHz/%d-bit stereo, %@, configuration byte 0x%02X", name, rate / 1000, bits, quality, bytes[kSSCModeByte]];
    return [[CodecConfiguration alloc] initWithCodec:self.identifier element:config sampleRate:rate bitsPerSample:bits
                                         nominalKbps:kbps summary:summary parameters:@{ @"preset": @(preset.identifier) }];
}

- (id<A2DPEncoder>)encoderForConfiguration:(CodecConfiguration *)configuration outMTU:(uint16_t)outMTU options:(CodecOptions *)options error:(NSString **)error {
    return [[SSCEncoder alloc] initWithRate:configuration.sampleRate preset:[configuration.parameters[@"preset"] integerValue] outMTU:outMTU
                                   guardKey:A2DPGuardKey(self.identifier, options) error:error];
}

@end
