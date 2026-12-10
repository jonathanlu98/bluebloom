// LHDC V5 (the lhdcv5_a2dp wrapper in third_party/liblhdcv5; bit definitions and sources in lhdcv5_a2dp.h).
// Media packet: 12-byte RTP header + 2-byte payload header (frame count << 2, packet sequence number) + LHDC frames;
// timestamp advances by sample count (Android a2dp_vendor_lhdcv5_encoder.cc).
// Configuration follows Android as source (a2dp_vendor_lhdcv5.cc setCodecConfig): one sample rate, 24-bit when the
// headphones take it (otherwise 16), version 1, and the headphones' frame length and bitrate range copied back; no low
// latency mode or other features.
// Sample rates: 44.1/48/96 kHz. LHDC V5 also has 192 kHz, but the Blue Bloom audio device stops at 96 kHz.
// Bitrate: Android's adaptive bitrate is not in the Rust library it uses (encoder.cc L972), so here it is fixed tiers or
// adaptive with BitrateAdapter over 900/500/400/320/256 kbps (480 and 240 at 44.1 kHz), starting at 500. Every tier stays
// within the range the headphones declare and must fit one frame in a packet. The library switches at the next frame
// boundary with an empty packet queue, so no packet mixes frame sizes.
// Not yet tested with real headphones.

#import "A2DPCodec.h"
#import "A2DPProtocol.h"
#import "BBLog.h"
#import "BitrateAdapter.h"
#include "lhdcv5_a2dp.h"

static const size_t kLhdcFreqByte = 2 + kLhdcV5InfoFreqIndex;  // Index counted from the media type byte
static const size_t kLhdcFormatByte = 2 + kLhdcV5InfoFormatIndex;
static const size_t kLhdcVersionByte = 2 + kLhdcV5InfoVersionIndex;
static const size_t kLhdcFeatureByte = 2 + kLhdcV5InfoFeatureIndex;
static const size_t kLhdcFeature2Byte = 2 + kLhdcV5InfoFeature2Index;
static const size_t kLhdcElementSize = 2 + kLhdcV5InfoSize;
static const uint32_t kLhdcSSRC = 1;

// A bitrate tier's identifier is the A2DP quality index Android uses (a2dp_vendor_lhdcv5_constants.h L40-49): 9 adaptive,
// otherwise the library's bitrate index
enum { kLhdcQualityAdaptive = 9, kLhdcQualityHigh = kLhdcV5IndexHigh, kLhdcQualityMid = kLhdcV5IndexMid, kLhdcQualityLow = kLhdcV5IndexLow4 };

// Adaptive tiers, high to low (bitrate indexes); adaptive starts at kStartIndex
static const int kAdaptiveIndexes[] = { kLhdcV5IndexHigh, kLhdcV5IndexMid, kLhdcV5IndexLow, kLhdcV5IndexLow4, kLhdcV5IndexLow3 };
static const int kAdaptiveCount = sizeof(kAdaptiveIndexes) / sizeof(kAdaptiveIndexes[0]);
static const int kStartIndex = kLhdcV5IndexMid;

static const struct { double rate; uint8_t bit; } kLhdcRates[] = {
    { 44100, kLhdcV5Freq44100 }, { 48000, kLhdcV5Freq48000 }, { 96000, kLhdcV5Freq96000 },
};

// Bitrate indexes the headphones take: their declared range, and at 96 kHz and above at least 256 kbps (Android's rule for
// fixed bitrates, a2dp_vendor_lhdcv5.cc L1803-1814)
static int MaxIndex(uint8_t format) { return MIN(lhdcv5_a2dp_max_index(format), kLhdcV5IndexHigh); }
static int MinIndex(uint8_t format, double rate) {
    int index = lhdcv5_a2dp_min_index(format);
    return rate >= 96000 ? MAX(index, kLhdcV5IndexLow3) : index;
}

static int IndexForQuality(NSInteger quality, int maxIndex, int minIndex) {
    return MAX(MIN((int)quality, maxIndex), minIndex);
}

@interface LHDCV5Encoder : NSObject <A2DPEncoder>
@end

@implementation LHDCV5Encoder {
    lhdcv5_a2dp *_lhdc;
    NSMutableData *_payload;
    int _rate;
    int _bits;
    int _peerMaxIndex;           // highest index the headphones take
    int _maxIndex;               // highest index the headphones take that also fits in a packet
    int _minIndex;
    NSArray<NSNumber *> *_tiers;  // adaptive tiers (bitrate indexes), high to low
    NSInteger _quality;
    uint16_t _sequence;
    uint32_t _timestamp;
    NSUInteger _depth;
    NSString *_guardKey;
    BitrateAdapter *_adapter;     // Only present when adaptive
    BOOL _externalAbrClock;       // The streamer ticks _adapter on the wall clock (tickAdaptiveBitrate:queueDepth:); encode leaves it alone
    NSString *_error;             // A failed bitrate switch, reported by the next encode
    BOOL _loggedFirst;
}

- (instancetype)initWithRate:(int)rate bits:(int)bits quality:(NSInteger)quality maxIndex:(int)maxIndex minIndex:(int)minIndex
                      outMTU:(uint16_t)outMTU guardKey:(NSString *)guardKey error:(NSString **)error {
    if ((self = [super init])) {
        size_t maxPayload = outMTU - kRTPHeaderBytes;
        // One whole frame has to fit in a packet: drop the indexes whose frames are too long for this MTU
        int fitting = maxIndex;
        while (fitting >= minIndex && lhdcv5_a2dp_frame_bytes(rate, fitting) + kLhdcV5PayloadHeaderSize > maxPayload) fitting--;
        if (fitting < minIndex) {
            if (error) *error = [NSString stringWithFormat:@"Media channel MTU %u cannot fit an LHDC V5 frame at %d kbps or above", outMTU,
                                                           lhdcv5_a2dp_kbps(rate, minIndex)];
            return nil;
        }
        if (fitting < maxIndex) {
            BBLog(@"LHDC V5: media channel MTU %u fits frames up to %d kbps", outMTU, lhdcv5_a2dp_kbps(rate, fitting));
        }
        _rate = rate;
        _bits = bits;
        _peerMaxIndex = maxIndex;
        _maxIndex = fitting;
        _minIndex = minIndex;
        NSMutableArray<NSNumber *> *tiers = [NSMutableArray array];
        for (int i = 0; i < kAdaptiveCount; i++) {
            if (kAdaptiveIndexes[i] <= _maxIndex && kAdaptiveIndexes[i] >= _minIndex) [tiers addObject:@(kAdaptiveIndexes[i])];
        }
        // A range narrower than the tiers (for example headphones that only take 400 kbps): one tier at the top of the range
        if (tiers.count == 0) [tiers addObject:@(_maxIndex)];
        _tiers = tiers;
        _guardKey = [guardKey copy];
        _quality = quality;
        int start = quality == kLhdcQualityAdaptive ? [self startTierIndex] : IndexForQuality(quality, _maxIndex, _minIndex);
        char message[200] = {0};
        _lhdc = lhdcv5_a2dp_open(rate, bits, start, maxIndex, minIndex, maxPayload, message, sizeof message);
        if (!_lhdc) {
            if (error) *error = [NSString stringWithFormat:@"Failed to open LHDC V5 encoder: %s", message];
            return nil;
        }
        _payload = [NSMutableData dataWithLength:outMTU];
        [self applyQuality:quality];
    }
    return self;
}

- (void)dealloc {
    lhdcv5_a2dp_close(_lhdc);
}

// The tier adaptive starts at: kStartIndex, or the nearest tier below it
- (int)startTierIndex {
    for (NSNumber *index in _tiers) {
        if (index.intValue <= kStartIndex) return index.intValue;
    }
    return _tiers.lastObject.intValue;
}

- (void)setIndex:(int)index {
    char message[200] = {0};
    if (lhdcv5_a2dp_set_index(_lhdc, index, message, sizeof message) < 0 && !_error) {
        _error = [NSString stringWithFormat:@"LHDC V5 bitrate switch failed: %s", message];
    }
}

// When switching to adaptive, keep adjusting from the current bitrate
- (void)applyQuality:(NSInteger)quality {
    _quality = quality;
    if (quality != kLhdcQualityAdaptive) {
        _adapter = nil;
        [self setIndex:IndexForQuality(quality, _maxIndex, _minIndex)];
        return;
    }
    if (_adapter) return;
    int current = lhdcv5_a2dp_index(_lhdc);
    NSUInteger start = 0;
    while (start + 1 < _tiers.count && _tiers[start].intValue > current) start++;
    NSMutableArray<NSNumber *> *kbps = [NSMutableArray array];
    for (NSNumber *index in _tiers) [kbps addObject:@(lhdcv5_a2dp_kbps(_rate, index.intValue))];
    _adapter = [[BitrateAdapter alloc] initWithName:@"LHDC V5" tierKbps:kbps startTier:(int)start key:_guardKey];
    [self setIndex:_tiers[_adapter.tier].intValue];
}

- (size_t)framesPerCall {
    return lhdcv5_a2dp_frames_per_call(_lhdc);
}

- (double)bitrateKbps {
    return lhdcv5_a2dp_bitrate_kbps(_lhdc);
}

- (uint16_t)rtpSequence { return _sequence; }
- (void)setRtpSequence:(uint16_t)sequence { _sequence = sequence; }
- (uint32_t)rtpTimestamp { return _timestamp; }
- (void)setRtpTimestamp:(uint32_t)timestamp { _timestamp = timestamp; }

- (void)reportQueueDepth:(NSUInteger)depth {
    _depth = depth;
}

// Wall-clock adaptive bitrate (MediaStreamer pump): the adapter keeps its clock running while the media channel is blocked
- (void)tickAdaptiveBitrate:(double)dt queueDepth:(NSUInteger)depth {
    _externalAbrClock = YES;
    _depth = depth;
    if ([_adapter updateWithDepth:depth seconds:dt]) [self setIndex:_tiers[_adapter.tier].intValue];
}

- (void)braceFor:(double)seconds {
    [_adapter braceFor:seconds];
}

- (void)restartAdaptiveBitrate {
    [_adapter restartProbing];
}

// Applies in place when only the bitrate tier changed (everything else the encoder was opened with is the same)
- (BOOL)applyConfiguration:(CodecConfiguration *)configuration {
    NSDictionary *p = configuration.parameters;
    if (![configuration.codec isEqualToString:CodecIDLHDCV5] || (int)configuration.sampleRate != _rate || [p[@"bits"] intValue] != _bits ||
        [p[@"maxIndex"] intValue] != _peerMaxIndex || [p[@"minIndex"] intValue] != _minIndex) {
        return NO;
    }
    [self applyQuality:[configuration.parameters[@"quality"] integerValue]];
    return YES;
}

- (NSArray<NSData *> *)encode:(const uint8_t *)pcm error:(NSString **)error {
    if (!_externalAbrClock && [_adapter updateWithDepth:_depth seconds:(double)self.framesPerCall / _rate]) {
        [self setIndex:_tiers[_adapter.tier].intValue];
    }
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
- (NSString *)credit { return @"LHDC V5 encoder — Android Open Source Project, C port by William Ho · Apache License 2.0"; }
- (NSString *)trademark { return @"LHDC is a trademark of Savitech Corporation."; }
- (NSURL *)creditURL { return [NSURL URLWithString:@"https://github.com/WillyBilly06/LHDC-V5-Encoder"]; }

- (NSArray<CodecPreset *> *)presets {
    return @[
        [CodecPreset adaptivePresetWithID:kLhdcQualityAdaptive kbps:900 kbps44:900 minimumKbps:256],
        [CodecPreset presetWithID:kLhdcQualityHigh kbps:lhdcv5_a2dp_kbps(48000, kLhdcQualityHigh) kbps44:lhdcv5_a2dp_kbps(44100, kLhdcQualityHigh)],
        [CodecPreset presetWithID:kLhdcQualityMid kbps:lhdcv5_a2dp_kbps(48000, kLhdcQualityMid) kbps44:lhdcv5_a2dp_kbps(44100, kLhdcQualityMid)],
        [CodecPreset presetWithID:kLhdcQualityLow kbps:lhdcv5_a2dp_kbps(48000, kLhdcQualityLow) kbps44:lhdcv5_a2dp_kbps(44100, kLhdcQualityLow)],
    ];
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
    int index = adaptive ? maxIndex : IndexForQuality(preset.identifier, maxIndex, minIndex);
    int kbps = lhdcv5_a2dp_kbps((int)rate, index);
    NSString *quality = adaptive ? [NSString stringWithFormat:@"adaptive bitrate %d–%d kbps", lhdcv5_a2dp_kbps((int)rate, MAX(minIndex, kLhdcV5IndexLow3)), kbps]
                                 : [NSString stringWithFormat:@"%d kbps", kbps];
    NSString *summary = [NSString stringWithFormat:@"LHDC V5 %g kHz/%d-bit stereo, %@, element %@", rate / 1000, bits, quality, BBHex(bytes + 2, kLhdcV5InfoSize)];
    return [[CodecConfiguration alloc] initWithCodec:self.identifier element:config sampleRate:rate bitsPerSample:bits nominalKbps:kbps summary:summary
                                          parameters:@{ @"quality": @(preset.identifier), @"bits": @(bits), @"maxIndex": @(maxIndex), @"minIndex": @(minIndex) }];
}

- (id<A2DPEncoder>)encoderForConfiguration:(CodecConfiguration *)configuration outMTU:(uint16_t)outMTU options:(CodecOptions *)options error:(NSString **)error {
    if (outMTU < kRTPHeaderBytes + kLhdcV5PayloadHeaderSize + 300) {
        if (error) *error = [NSString stringWithFormat:@"Media channel MTU %u is below the %zu LHDC V5 needs", outMTU, kRTPHeaderBytes + kLhdcV5PayloadHeaderSize + 300];
        return nil;
    }
    NSDictionary *p = configuration.parameters;
    return [[LHDCV5Encoder alloc] initWithRate:(int)configuration.sampleRate bits:[p[@"bits"] intValue] quality:[p[@"quality"] integerValue]
                                      maxIndex:[p[@"maxIndex"] intValue] minIndex:[p[@"minIndex"] intValue] outMTU:outMTU
                                      guardKey:A2DPGuardKey(self.identifier, options) error:error];
}

@end
