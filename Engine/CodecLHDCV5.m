// LHDC V5 (the lhdcv5_a2dp wrapper in third_party/liblhdcv5; bit definitions and sources in lhdcv5_a2dp.h).
// Media packet: 12-byte RTP header + 2-byte payload header (frame count << 2, packet sequence number) + LHDC frames;
// timestamp advances by sample count (Android a2dp_vendor_lhdcv5_encoder.cc).
// Configuration follows Android as source (a2dp_vendor_lhdcv5.cc setCodecConfig): one sample rate, 24-bit when the
// headphones take it (otherwise 16), version 1, and the headphones' frame length and bitrate range copied back; no low
// latency mode or other features.
// Sample rates: 44.1/48/96 kHz. LHDC V5 also has 192 kHz, but the Blue Bloom audio device stops at 96 kHz.
// Bitrate: Android's adaptive bitrate is not in the Rust library it uses (encoder.cc L972), so here it is fixed tiers or
// adaptive with BitrateAdapter. Besides the library's indexes (900/500/400/320/256 kbps, 480 and 240 at 44.1 kHz, and
// 1000 when the headphones declare no limit) the encoder takes the bitrates in between (525-850 kbps,
// lhdcv5_a2dp_set_bitrate_kbps), so adaptive climbs from 500 to 900 in small steps instead of the one 480/500 → 900 jump
// that kept failing (GitHub issue #12). Adaptive stops at 900 kbps below 96 kHz (Savitech's ceiling for adaptive) and at
// the headphones' maximum (up to 1000) from 96 kHz, never goes below 256 kbps (240 at 44.1 kHz) or the headphones'
// minimum, and starts at 500 (480). Every tier stays within the range the headphones declare and must fit one frame in a
// packet. The library switches at the next frame boundary with an empty packet queue, so no packet mixes frame sizes.
// Experimental: byte-identical to the AOSP reference encoder (lhdcv5_conformance), its streams confirmed by an independent
// decoder, and playing on the real headphones tried so far; how firmware of other brands and models takes it, the
// intermediate tiers especially, is still being collected (GitHub issue #12).

#import "A2DPCodec.h"
#import "A2DPProtocol.h"
#import "BBLog.h"
#import "BitrateAdapter.h"
#include <math.h>
#include <stdatomic.h>
#include "lhdcv5_a2dp.h"

static const size_t kLhdcFreqByte = 2 + kLhdcV5InfoFreqIndex;  // Index counted from the media type byte
static const size_t kLhdcFormatByte = 2 + kLhdcV5InfoFormatIndex;
static const size_t kLhdcVersionByte = 2 + kLhdcV5InfoVersionIndex;
static const size_t kLhdcFeatureByte = 2 + kLhdcV5InfoFeatureIndex;
static const size_t kLhdcFeature2Byte = 2 + kLhdcV5InfoFeature2Index;
static const size_t kLhdcElementSize = 2 + kLhdcV5InfoSize;
static const uint32_t kLhdcSSRC = 1;

// A bitrate tier's identifier is the A2DP quality index Android uses (a2dp_vendor_lhdcv5_constants.h L40-49): 9 adaptive,
// otherwise the library's bitrate index. The tiers between the indexes have no A2DP equivalent and use their bitrate in
// kbps, which cannot collide with 0-9
enum {
    kLhdcQualityAdaptive = 9,
    kLhdcQuality1000 = kLhdcV5IndexHigh1,
    kLhdcQualityHigh = kLhdcV5IndexHigh,
    kLhdcQualityMid = kLhdcV5IndexMid,
    kLhdcQualityLow = kLhdcV5IndexLow4,
};

// Bitrates between the indexes: fixed tiers, and adaptive tiers between 500 and 900 kbps
static const int kIntermediateKbps[] = { 850, 825, 800, 750, 700, 600, 550, 525 };
static const int kIntermediateCount = sizeof(kIntermediateKbps) / sizeof(kIntermediateKbps[0]);
// Adaptive bitrate: the ceiling below 96 kHz (Savitech's ceiling for adaptive; from 96 kHz the headphones' maximum), the
// start (the tier at or below this index's bitrate) and the floor
static const int kAdaptiveCeilingKbps = 900;
static const int kAdaptiveStartIndex = kLhdcV5IndexMid;
static const int kAdaptiveFloorIndex = kLhdcV5IndexLow3;
// Small steps on the ladder: raise sooner than BitrateAdapter's default 8 s, each raise risks much less than 500 → 900
static const double kAdaptiveRaiseInterval = 4;
// The queue depth is normalized to 10 ms of audio per unit, and a backlog must last before BitrateAdapter sees it, so a
// single Core Audio burst does not drop a tier: kDeepBacklogConfirm from kDeepBacklogUnits, kBacklogConfirm from kBacklogUnits
static const double kBacklogUnitSeconds = 0.010;
static const NSUInteger kBacklogUnits = 3;
static const NSUInteger kDeepBacklogUnits = 6;
static const double kBacklogConfirm = 0.125;
static const double kDeepBacklogConfirm = 0.060;

static const struct { double rate; uint8_t bit; } kLhdcRates[] = {
    { 44100, kLhdcV5Freq44100 }, { 48000, kLhdcV5Freq48000 }, { 96000, kLhdcV5Freq96000 },
};

// Bitrate indexes the headphones take: their declared range (up to 1000 kbps when they declare no limit), and at 96 kHz and
// above at least 256 kbps (Android's rule for fixed bitrates, a2dp_vendor_lhdcv5.cc L1803-1814)
static int MaxIndex(uint8_t format) { return MIN(lhdcv5_a2dp_max_index(format), kLhdcV5IndexHigh1); }
static int MinIndex(uint8_t format, double rate) {
    int index = lhdcv5_a2dp_min_index(format);
    return rate >= 96000 ? MAX(index, kLhdcV5IndexLow3) : index;
}

static int IndexForQuality(NSInteger quality, int maxIndex, int minIndex) {
    return MAX(MIN((int)quality, maxIndex), minIndex);
}

// Bitrate of a fixed tier at a sample rate within the headphones' range: an index is clamped to the range as Android does,
// a tier between the indexes to the range's bitrates
static int KbpsForQuality(NSInteger quality, int rate, int maxIndex, int minIndex) {
    if (quality >= 0 && quality < kLhdcV5IndexCount) return lhdcv5_a2dp_kbps(rate, IndexForQuality(quality, maxIndex, minIndex));
    return MAX(MIN((int)quality, lhdcv5_a2dp_kbps(rate, maxIndex)), lhdcv5_a2dp_kbps(rate, minIndex));
}

// Every bitrate the encoder can use at a sample rate, high to low: all the indexes (1000 down to 64 kbps) and the ones in
// between. Fixed tiers and limits pick from all of it; adaptive tiers are the part within the adaptive range
static NSArray<NSNumber *> *Ladder(int rate) {
    NSMutableArray<NSNumber *> *ladder = [NSMutableArray array];
    [ladder addObject:@(lhdcv5_a2dp_kbps(rate, kLhdcV5IndexHigh1))];
    [ladder addObject:@(lhdcv5_a2dp_kbps(rate, kLhdcV5IndexHigh))];
    for (int i = 0; i < kIntermediateCount; i++) [ladder addObject:@(kIntermediateKbps[i])];
    for (int index = kLhdcV5IndexMid; index >= kLhdcV5IndexLow0; index--) [ladder addObject:@(lhdcv5_a2dp_kbps(rate, index))];
    return ladder;
}

// The highest ladder bitrate at or below kbps within [low, high]; low when none is (low is always an index's bitrate)
static int LadderKbpsAtMost(int rate, int kbps, int low, int high) {
    for (NSNumber *value in Ladder(rate)) {
        if (value.intValue <= kbps && value.intValue <= high && value.intValue >= low) return value.intValue;
    }
    return low;
}

// Adaptive range within the headphones' range: the ceiling (900 kbps below 96 kHz, the headphones' maximum from 96 kHz) and
// the floor (256 kbps, 240 at 44.1 kHz, or the headphones' minimum when higher)
static int AdaptiveCeilingKbps(int rate, int maxIndex) {
    int top = lhdcv5_a2dp_kbps(rate, maxIndex);
    return rate < 96000 ? MIN(top, kAdaptiveCeilingKbps) : top;
}

static int AdaptiveFloorKbps(int rate, int minIndex) {
    return MAX(lhdcv5_a2dp_kbps(rate, minIndex), lhdcv5_a2dp_kbps(rate, kAdaptiveFloorIndex));
}

@interface LHDCV5Encoder : NSObject <A2DPEncoder>
@end

@implementation LHDCV5Encoder {
    lhdcv5_a2dp *_lhdc;
    NSMutableData *_payload;
    int _rate;
    int _bits;
    int _peerMaxIndex;              // highest index the headphones take
    int _minIndex;
    size_t _maxPayload;             // bytes after the RTP header
    NSArray<NSNumber *> *_fitting;  // ladder bitrates in the headphones' range whose frame fits in a packet, high to low
    NSArray<NSNumber *> *_tiers;    // adaptive tiers (kbps), high to low: _fitting within the adaptive range
    NSInteger _quality;
    int _capKbps;                   // the configuration's top bitrate (fixed: the tier; adaptive: the ceiling)
    _Atomic(int) _kbps;             // current target bitrate; read from other threads through bitrateKbps
    uint16_t _sequence;
    uint32_t _timestamp;
    NSUInteger _depth;
    double _lastPacketSeconds;      // audio in the last packet sent (normalizes the queue depth to 10 ms units)
    double _backlogSeconds;         // how long the normalized backlog has been at kBacklogUnits or more
    NSString *_guardKey;
    BitrateAdapter *_adapter;       // Only present when adaptive
    BOOL _externalAbrClock;         // The streamer ticks _adapter on the wall clock (tickAdaptiveBitrate:queueDepth:); encode leaves it alone
    NSString *_error;               // A failed bitrate switch, reported by the next encode
    BOOL _loggedFirst;
}

- (instancetype)initWithConfiguration:(CodecConfiguration *)configuration outMTU:(uint16_t)outMTU guardKey:(NSString *)guardKey
                                error:(NSString **)error {
    if ((self = [super init])) {
        NSDictionary *p = configuration.parameters;
        _rate = (int)configuration.sampleRate;
        _bits = [p[@"bits"] intValue];
        _peerMaxIndex = [p[@"maxIndex"] intValue];
        _minIndex = [p[@"minIndex"] intValue];
        _quality = [p[@"quality"] integerValue];
        _capKbps = [p[@"capKbps"] intValue];
        _maxPayload = outMTU - kRTPHeaderBytes;
        _guardKey = [guardKey copy];
        _lastPacketSeconds = kBacklogUnitSeconds;
        // One whole frame has to fit in a packet: keep the ladder bitrates in the headphones' range whose frames fit this MTU
        int high = lhdcv5_a2dp_kbps(_rate, _peerMaxIndex), low = lhdcv5_a2dp_kbps(_rate, _minIndex);
        NSMutableArray<NSNumber *> *fitting = [NSMutableArray array];
        for (NSNumber *kbps in Ladder(_rate)) {
            if (kbps.intValue <= high && kbps.intValue >= low && [self fits:kbps.intValue]) [fitting addObject:kbps];
        }
        if (fitting.count == 0 || _capKbps <= 0) {
            if (error) *error = _capKbps <= 0 ? @"LHDC V5 configuration has no bitrate"
                                             : [NSString stringWithFormat:@"Media channel MTU %u cannot fit an LHDC V5 frame at %d kbps or above", outMTU, low];
            return nil;
        }
        if (fitting.firstObject.intValue < high) {
            BBLog(@"LHDC V5: media channel MTU %u fits frames up to %d kbps", outMTU, fitting.firstObject.intValue);
        }
        _fitting = fitting;
        int floorKbps = AdaptiveFloorKbps(_rate, _minIndex), ceilingKbps = AdaptiveCeilingKbps(_rate, _peerMaxIndex);
        NSMutableArray<NSNumber *> *tiers = [NSMutableArray array];
        for (NSNumber *kbps in fitting) {
            if (kbps.intValue <= ceilingKbps && kbps.intValue >= floorKbps) [tiers addObject:kbps];
        }
        // A range narrower than the tiers (for example headphones that only take 400 kbps): one tier at the top of what fits
        if (tiers.count == 0) [tiers addObject:fitting.firstObject];
        _tiers = tiers;
        int start = _quality == kLhdcQualityAdaptive ? [self adaptiveStartKbps] : [self fixedKbps];
        // Open at the index at or below the start (the calls Android makes for an index), then move to a bitrate in between
        // before the first frame
        int openIndex = _minIndex;
        for (int index = _peerMaxIndex; index >= _minIndex; index--) {
            if (lhdcv5_a2dp_kbps(_rate, index) <= start) {
                openIndex = index;
                break;
            }
        }
        char message[200] = {0};
        _lhdc = lhdcv5_a2dp_open(_rate, _bits, openIndex, _peerMaxIndex, _minIndex, _maxPayload, message, sizeof message);
        if (!_lhdc) {
            if (error) *error = [NSString stringWithFormat:@"Failed to open LHDC V5 encoder: %s", message];
            return nil;
        }
        atomic_init(&_kbps, lhdcv5_a2dp_bitrate_kbps(_lhdc));
        _payload = [NSMutableData dataWithLength:outMTU];
        [self applyQuality:_quality];
        if (_error) {
            if (error) *error = _error;
            return nil;
        }
    }
    return self;
}

- (void)dealloc {
    lhdcv5_a2dp_close(_lhdc);
}

- (BOOL)fits:(int)kbps {
    size_t bytes = lhdcv5_a2dp_frame_bytes_for_kbps(_rate, kbps);
    return bytes > 0 && bytes + kLhdcV5PayloadHeaderSize <= _maxPayload;
}

// The highest fitting bitrate at or below kbps; the lowest fitting one when none is
- (int)fittingKbpsAtMost:(int)kbps {
    for (NSNumber *value in _fitting) {
        if (value.intValue <= kbps) return value.intValue;
    }
    return _fitting.lastObject.intValue;
}

- (int)fixedKbps {
    return [self fittingKbpsAtMost:_capKbps];
}

// Index into _tiers of the highest tier at or below kbps; the lowest tier when none is
- (int)tierAtMost:(int)kbps {
    for (NSUInteger i = 0; i < _tiers.count; i++) {
        if (_tiers[i].intValue <= kbps) return (int)i;
    }
    return (int)_tiers.count - 1;
}

// Adaptive starts at 500 kbps (480 at 44.1 kHz) or the nearest tier below, never above the ceiling
- (int)adaptiveStartKbps {
    int start = MIN(lhdcv5_a2dp_kbps(_rate, kAdaptiveStartIndex), _capKbps);
    return _tiers[[self tierAtMost:start]].intValue;
}

- (void)setKbps:(int)kbps {
    if (kbps == lhdcv5_a2dp_bitrate_kbps(_lhdc)) return;
    char message[200] = {0};
    if (lhdcv5_a2dp_set_bitrate_kbps(_lhdc, kbps, message, sizeof message) < 0) {
        if (!_error) _error = [NSString stringWithFormat:@"LHDC V5 bitrate switch failed: %s", message];
        return;
    }
    atomic_store_explicit(&_kbps, kbps, memory_order_relaxed);
}

// Fixed: the tier (within what fits). Adaptive: a new adapter continues from the current bitrate; an existing one keeps its
// state and only takes the new ceiling (stepping down to it at once when the current tier is above it)
- (void)applyQuality:(NSInteger)quality {
    _quality = quality;
    if (quality != kLhdcQualityAdaptive) {
        _adapter = nil;
        _backlogSeconds = 0;
        [self setKbps:[self fixedKbps]];
        return;
    }
    int top = [self tierAtMost:_capKbps];
    if (!_adapter) {
        int start = MAX([self tierAtMost:lhdcv5_a2dp_bitrate_kbps(_lhdc)], top);
        _adapter = [[BitrateAdapter alloc] initWithName:@"LHDC V5" tierKbps:_tiers startTier:start key:_guardKey];
        _adapter.raiseInterval = kAdaptiveRaiseInterval;
        _backlogSeconds = 0;
    }
    _adapter.topTier = top;
    [self setKbps:_tiers[_adapter.tier].intValue];
}

- (size_t)framesPerCall {
    return lhdcv5_a2dp_frames_per_call(_lhdc);
}

- (double)bitrateKbps {
    return atomic_load_explicit(&_kbps, memory_order_relaxed);
}

- (uint16_t)rtpSequence { return _sequence; }
- (void)setRtpSequence:(uint16_t)sequence { _sequence = sequence; }
- (uint32_t)rtpTimestamp { return _timestamp; }
- (void)setRtpTimestamp:(uint32_t)timestamp { _timestamp = timestamp; }

- (void)reportQueueDepth:(NSUInteger)depth {
    _depth = depth;
}

// Queue depth in packets → 10 ms units of audio, so the frames per packet (1 at 900 kbps within a 2-DH5 MTU, 2 at 500) do
// not change how much congestion the same backlog means; then only a backlog that lasts steps down
- (void)advanceAdaptiveBitrate:(double)seconds depth:(NSUInteger)depth {
    if (!_adapter) return;
    NSUInteger backlog = (NSUInteger)floor(depth * _lastPacketSeconds / kBacklogUnitSeconds + 0.0001);
    _backlogSeconds = backlog >= kBacklogUnits ? _backlogSeconds + seconds : 0;
    double confirm = backlog >= kDeepBacklogUnits ? kDeepBacklogConfirm : kBacklogConfirm;
    NSUInteger sustained = _backlogSeconds >= confirm ? backlog : 0;
    // Anything queued that is not (yet) a confirmed backlog still counts as not calm: depth 1 keeps the adapter from raising
    // (it restarts its calm period) but never steps down (that takes 3), so a shallow backlog that lasts, or a burst still
    // inside its confirmation window, never meets a raise
    NSUInteger report = sustained ?: (depth > 0 ? 1 : 0);
    if ([_adapter updateWithDepth:report seconds:seconds]) [self setKbps:_tiers[_adapter.tier].intValue];
}

// Wall-clock adaptive bitrate (MediaStreamer pump): the adapter keeps its clock running while the media channel is blocked
- (void)tickAdaptiveBitrate:(double)dt queueDepth:(NSUInteger)depth {
    _externalAbrClock = YES;
    _depth = depth;
    [self advanceAdaptiveBitrate:dt depth:depth];
}

- (void)braceFor:(double)seconds {
    [_adapter braceFor:seconds];
}

- (void)restartAdaptiveBitrate {
    [_adapter restartProbing];
}

// Applies in place when only the bitrate tier or its ceiling changed (Adaptive ↔ fixed, another fixed tier, a new limit in
// options.maxKbps); everything else the encoder was opened with must be the same
- (BOOL)applyConfiguration:(CodecConfiguration *)configuration {
    NSDictionary *p = configuration.parameters;
    if (![configuration.codec isEqualToString:CodecIDLHDCV5] || (int)configuration.sampleRate != _rate || [p[@"bits"] intValue] != _bits ||
        [p[@"maxIndex"] intValue] != _peerMaxIndex || [p[@"minIndex"] intValue] != _minIndex || [p[@"capKbps"] intValue] <= 0) {
        return NO;
    }
    _capKbps = [p[@"capKbps"] intValue];
    [self applyQuality:[p[@"quality"] integerValue]];
    return YES;
}

- (NSArray<NSData *> *)encode:(const uint8_t *)pcm error:(NSString **)error {
    if (!_externalAbrClock) [self advanceAdaptiveBitrate:(double)self.framesPerCall / _rate depth:_depth];
    if (_error) {
        if (error) *error = _error;
        return nil;
    }
    char message[200] = {0};
    size_t packetFrames = 0;
    uint8_t *payload = _payload.mutableBytes;
    int length = lhdcv5_a2dp_encode(_lhdc, pcm, payload + kRTPHeaderBytes, _payload.length - kRTPHeaderBytes, &packetFrames, message, sizeof message);
    if (length < 0) {
        if (error) *error = [NSString stringWithFormat:@"LHDC V5 encoding error: %s", message];
        return nil;
    }
    if (length == 0) return @[];
    A2DPWriteRTPHeader(payload, _sequence++, _timestamp, kLhdcSSRC, NO);
    _timestamp += (uint32_t)packetFrames;
    _lastPacketSeconds = (double)packetFrames / _rate;
    if (!_loggedFirst) {
        _loggedFirst = YES;
        BBLog(@"First LHDC V5 packet: %d bytes, %zu samples, payload header %@, first frame header %@, %d kbps", length, packetFrames,
            BBHex(payload + kRTPHeaderBytes, kLhdcV5PayloadHeaderSize), BBHex(payload + kRTPHeaderBytes + kLhdcV5PayloadHeaderSize, kLhdcV5FrameHeaderSize),
            lhdcv5_a2dp_bitrate_kbps(_lhdc));
    }
    return @[[NSData dataWithBytes:payload length:kRTPHeaderBytes + (size_t)length]];
}

@end

@interface LHDCV5Codec : A2DPCodec
@end

@implementation LHDCV5Codec

+ (void)load { [A2DPCodec registerCodecClass:self]; }

- (CodecID)identifier { return CodecIDLHDCV5; }
- (NSString *)displayName { return @"LHDC V5"; }
- (NSInteger)rank { return 15; }
- (BOOL)isPremium { return YES; }
- (BOOL)isExperimental { return YES; }
- (NSArray<NSNumber *> *)badgeColors { return @[@0x2BC48A, @0x1C9FB5]; }
- (NSString *)credit { return @"LHDC V5 encoder — Android Open Source Project, C port by William Ho · Apache License 2.0 / BSD 3-Clause"; }
- (NSString *)trademark { return @"LHDC is a trademark of Savitech Corporation."; }
- (NSURL *)creditURL { return [NSURL URLWithString:@"https://github.com/WillyBilly06/LHDC-V5-Encoder"]; }

// Adaptive first, then the fixed tiers from high to low. The adaptive tier's nominal bitrate is its ceiling below 96 kHz
// (from 96 kHz it goes up to the headphones' maximum, 1000 kbps at most). 1000 kbps needs headphones that declare no
// limit; with a lower limit the tier is clamped to it
- (NSArray<CodecPreset *> *)presets {
    static NSArray<CodecPreset *> *presets;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<CodecPreset *> *list = [NSMutableArray array];
        [list addObject:[CodecPreset adaptivePresetWithID:kLhdcQualityAdaptive kbps:kAdaptiveCeilingKbps kbps44:kAdaptiveCeilingKbps
                                              minimumKbps:lhdcv5_a2dp_kbps(48000, kAdaptiveFloorIndex)]];
        for (NSNumber *quality in @[@(kLhdcQuality1000), @(kLhdcQualityHigh)]) {
            [list addObject:[CodecPreset presetWithID:quality.integerValue kbps:lhdcv5_a2dp_kbps(48000, quality.intValue)
                                               kbps44:lhdcv5_a2dp_kbps(44100, quality.intValue)]];
        }
        for (int i = 0; i < kIntermediateCount; i++) {
            [list addObject:[CodecPreset presetWithID:kIntermediateKbps[i] kbps:kIntermediateKbps[i] kbps44:kIntermediateKbps[i]]];
        }
        for (NSNumber *quality in @[@(kLhdcQualityMid), @(kLhdcQualityLow)]) {
            [list addObject:[CodecPreset presetWithID:quality.integerValue kbps:lhdcv5_a2dp_kbps(48000, quality.intValue)
                                               kbps44:lhdcv5_a2dp_kbps(44100, quality.intValue)]];
        }
        presets = list;
    });
    return presets;
}

- (NSInteger)defaultPresetID { return kLhdcQualityAdaptive; }

// Everything we can configure: 44.1/48/96/192 kHz, 16/24-bit, no bitrate limits, version 1, 5 ms frames (the sample rates we
// stream are filtered from this in sampleRatesInCapability)
- (NSData *)fullCapabilityElement {
    static const uint8_t element[] = { 0x00, 0xFF, 0x3A, 0x05, 0x00, 0x00, 0x35, 0x4C, 0x35, 0x06, 0x11, 0x00, 0x00 };
    return [NSData dataWithBytes:element length:sizeof(element)];
}

- (BOOL)matchesElement:(NSData *)element {
    return A2DPIsVendorElement(element, kLhdcV5VendorID, kLhdcV5CodecID, kLhdcElementSize);
}

// Headphones without version 1 or 5 ms frames are rejected the same way Android does (a2dp_vendor_lhdcv5.cc L276-289, L465-470)
- (NSArray<NSNumber *> *)sampleRatesInCapability:(NSData *)element {
    const uint8_t *bytes = element.bytes;
    if (!(bytes[kLhdcVersionByte] & kLhdcV5Version1) || !(bytes[kLhdcVersionByte] & kLhdcV5FrameLen5ms) ||
        !(bytes[kLhdcFormatByte] & (kLhdcV5Bits16 | kLhdcV5Bits24))) {
        return @[];
    }
    NSMutableArray *rates = [NSMutableArray array];
    for (size_t i = 0; i < sizeof(kLhdcRates) / sizeof(kLhdcRates[0]); i++) {
        if (bytes[kLhdcFreqByte] & kLhdcRates[i].bit) [rates addObject:@(kLhdcRates[i].rate)];
    }
    return rates;
}

- (CodecConfiguration *)configurationForCapability:(NSData *)element sampleRate:(double)rate options:(CodecOptions *)options {
    uint8_t bit = 0;
    for (size_t i = 0; i < sizeof(kLhdcRates) / sizeof(kLhdcRates[0]); i++) {
        if (kLhdcRates[i].rate == rate) bit = kLhdcRates[i].bit;
    }
    if (!bit || ![[self sampleRatesInCapability:element] containsObject:@(rate)]) return nil;
    const uint8_t *capability = element.bytes;
    uint8_t format = capability[kLhdcFormatByte];
    int bits = (format & kLhdcV5Bits24) ? 24 : 16;
    NSMutableData *config = [NSMutableData dataWithBytes:capability length:kLhdcElementSize];
    uint8_t *bytes = config.mutableBytes;
    bytes[0] = kMediaAudio << 4;
    bytes[kLhdcFreqByte] = bit;
    bytes[kLhdcFormatByte] = (bits == 24 ? kLhdcV5Bits24 : kLhdcV5Bits16) | (format & (kLhdcV5MaxRateMask | kLhdcV5MinRateMask));
    bytes[kLhdcVersionByte] = kLhdcV5Version1 | (capability[kLhdcVersionByte] & kLhdcV5FrameLenMask);
    bytes[kLhdcFeatureByte] = 0;
    bytes[kLhdcFeature2Byte] = 0;
    int maxIndex = MaxIndex(format), minIndex = MinIndex(format, rate);
    if (minIndex > maxIndex) return nil;
    CodecPreset *preset = [self presetForOptions:options];
    BOOL adaptive = preset.adaptive;
    int floorKbps = adaptive ? AdaptiveFloorKbps((int)rate, minIndex) : lhdcv5_a2dp_kbps((int)rate, minIndex);
    int cap = adaptive ? AdaptiveCeilingKbps((int)rate, maxIndex) : KbpsForQuality(preset.identifier, (int)rate, maxIndex, minIndex);
    // The highest bitrate these headphones were found to take (A2DPSource, from mediaStalled) caps the tier; the cap is then
    // the ladder bitrate the encoder will actually use (a limit of 650 kbps gives 600), never below the floor
    double limit = [options.maxKbps[self.identifier] doubleValue];
    if (limit > 0 && limit < cap) cap = MAX((int)limit, floorKbps);
    int ceilingKbps = adaptive ? AdaptiveCeilingKbps((int)rate, maxIndex) : lhdcv5_a2dp_kbps((int)rate, maxIndex);
    cap = LadderKbpsAtMost((int)rate, cap, floorKbps, ceilingKbps);
    NSString *quality = adaptive ? [NSString stringWithFormat:@"adaptive bitrate %d–%d kbps", floorKbps, cap] : [NSString stringWithFormat:@"%d kbps", cap];
    NSString *summary = [NSString stringWithFormat:@"LHDC V5 %g kHz/%d-bit stereo, %@, element %@", rate / 1000, bits, quality, BBHex(bytes + 2, kLhdcV5InfoSize)];
    return [[CodecConfiguration alloc] initWithCodec:self.identifier element:config sampleRate:rate bitsPerSample:bits nominalKbps:cap summary:summary
                                          parameters:@{ @"quality": @(preset.identifier), @"bits": @(bits), @"maxIndex": @(maxIndex), @"minIndex": @(minIndex),
                                                        @"capKbps": @(cap) }];
}

- (id<A2DPEncoder>)encoderForConfiguration:(CodecConfiguration *)configuration outMTU:(uint16_t)outMTU options:(CodecOptions *)options error:(NSString **)error {
    if (outMTU < kRTPHeaderBytes + kLhdcV5PayloadHeaderSize + 300) {
        if (error) *error = [NSString stringWithFormat:@"Media channel MTU %u is below the %zu LHDC V5 needs", outMTU, kRTPHeaderBytes + kLhdcV5PayloadHeaderSize + 300];
        return nil;
    }
    return [[LHDCV5Encoder alloc] initWithConfiguration:configuration outMTU:outMTU guardKey:A2DPGuardKey(self.identifier, options) error:error];
}

@end
