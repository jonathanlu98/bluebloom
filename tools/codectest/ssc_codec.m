// SSC codec test (Engine/CodecSSC.m), without Bluetooth and headphones.
// Capabilities: the byte Galaxy Buds declare → sample rates, configuration bytes, bit depth; other vendors' elements not recognized.
// Sample rate: A2DPSource's own choice for Galaxy Buds4 Pro (0x3E) and Buds2 Pro (0x3C) with a 44.1, 48 and 96 kHz source, with the
// rate fixed or limited by the user, and LDAC still following the source.
// Packets: for every mode and tier the size, the RTP header (sequence +1, timestamp +1 per packet), whole frames of the tier's bitrate
// only, frame counter without gaps; decoded with sscdec: SNR against the input, and a 30 kHz tone arriving in UHQ.
// Adaptive bitrate in simulated time: steps down on a backlog counted in time rather than packets, climbs back, never mixes bitrates in
// a packet. Tier and MTU changes while streaming are applied in place.
// bazel test //tools/codectest:ssc_codec (or bazel run); exit code is 0 when everything passes. SSC_TEST_VERBOSE=1 also prints the engine log.
//
// Vendor and codec ID, mode bits and packet sizes are written out here instead of being shared with CodecSSC.m, so a wrong value
// there cannot hide behind the same mistake here.

#import <Foundation/Foundation.h>
#include <math.h>
#include <time.h>

#import "A2DPCodec.h"
#import "A2DPSource.h"
#import "BBLog.h"
#import "PCMSource.h"
#include "ssc_decoder.h"

static int failures;

#define EXPECT(condition, ...) do { BOOL ok_ = (condition); failures += !ok_; \
    printf("  [%s] %s\n", ok_ ? "PASS" : "FAIL", [NSString stringWithFormat:__VA_ARGS__].UTF8String); } while (0)

enum { kFrameSamples = 864, kDecoderDelay = 108, kHeaderBytes = 12 };
enum { kAdaptive = 0, kHigh = 1, kStandard = 2, kMobile = 3 };
static const uint8_t kBuds4Pro = 0x3E, kBuds2Pro = 0x3C;

static NSData *Element(uint8_t capability) {
    const uint8_t bytes[] = { 0x00, 0xFF, 0x75, 0x00, 0x00, 0x00, 0x03, 0x01, capability };
    return [NSData dataWithBytes:bytes length:sizeof bytes];
}

static A2DPCodec *SSC(void) { return [A2DPCodec codecWithID:CodecIDSSC]; }

static CodecOptions *Options(NSInteger preset, NSString *key) {
    CodecOptions *options = [CodecOptions new];
    options.presets = @{ CodecIDSSC: @(preset) };
    options.deviceAddress = key;  // adaptive bitrate backoff is kept per device: a key of its own for every case
    return options;
}

static id<A2DPEncoder> Encoder(double rate, uint16_t mtu, CodecOptions *options, NSString **error) {
    CodecConfiguration *configuration = [SSC() configurationForCapability:Element(kBuds4Pro) sampleRate:rate options:options];
    return [SSC() encoderForConfiguration:configuration outMTU:mtu options:options error:error];
}

#pragma mark - Capabilities

static void TestCapabilities(void) {
    printf("Capabilities\n");
    A2DPCodec *ssc = SSC();
    EXPECT(ssc != nil && [A2DPCodec codecForElement:Element(kBuds4Pro)] == ssc, @"Samsung vendor 0x75, codec 0x0103 is recognized as SSC");
    const uint8_t otherCodec[] = { 0x00, 0xFF, 0x75, 0x00, 0x00, 0x00, 0x02, 0x01, 0x3E };
    const uint8_t otherVendor[] = { 0x00, 0xFF, 0x2D, 0x01, 0x00, 0x00, 0x03, 0x01, 0x3E };
    EXPECT(![ssc matchesElement:[NSData dataWithBytes:otherCodec length:9]] && ![ssc matchesElement:[NSData dataWithBytes:otherVendor length:9]] &&
           ![ssc matchesElement:[Element(kBuds4Pro) subdataWithRange:NSMakeRange(0, 8)]],
           @"another Samsung codec, another vendor and an element without the mode byte are not");

    struct { uint8_t capability; NSArray<NSNumber *> *rates; } declared[] = {
        { 0x3E, @[@44100, @48000, @96000] },  // Buds4 Pro, Buds3 Pro
        { 0x3F, @[@44100, @48000] },          // UHQ turned off by the headphones
        { 0x3C, @[@44100, @48000] },          // Buds2 Pro, Buds3 FE
        { 0x38, @[@44100, @48000] },          // Buds+
        { 0x04, @[@48000] },
        { 0xC0, @[] },                        // only modes we do not stream
    };
    for (size_t i = 0; i < sizeof declared / sizeof declared[0]; i++) {
        NSArray *rates = [ssc sampleRatesInCapability:Element(declared[i].capability)];
        EXPECT([rates isEqualToArray:declared[i].rates], @"0x%02X: sample rates %@", declared[i].capability, [rates componentsJoinedByString:@", "]);
    }

    struct { uint8_t capability; double rate; int configuration; int bits; } modes[] = {
        { 0x3E, 96000, 0x0A, 24 }, { 0x3E, 48000, 0x0C, 24 }, { 0x3E, 44100, 0x28, 16 },
        { 0x38, 48000, 0x18, 16 }, { 0x30, 48000, 0x10, 16 },  // never a bit the headphones do not declare
        { 0x3C, 96000, -1, 0 }, { 0x3F, 96000, -1, 0 }, { 0x3E, 88200, -1, 0 },
    };
    for (size_t i = 0; i < sizeof modes / sizeof modes[0]; i++) {
        CodecConfiguration *configuration = [ssc configurationForCapability:Element(modes[i].capability) sampleRate:modes[i].rate options:[CodecOptions new]];
        if (modes[i].configuration < 0) {
            EXPECT(configuration == nil, @"0x%02X at %g kHz: no configuration", modes[i].capability, modes[i].rate / 1000);
            continue;
        }
        EXPECT([configuration.element isEqualToData:Element((uint8_t)modes[i].configuration)] && configuration.bitsPerSample == modes[i].bits,
               @"0x%02X at %g kHz: %@", modes[i].capability, modes[i].rate / 1000, configuration.summary);
    }
    // Bytes after the mode byte are not known to exist; they must not get into the one-byte configuration
    NSMutableData *longer = [Element(kBuds4Pro) mutableCopy];
    [longer appendBytes:"\x55\xAA" length:2];
    EXPECT([[ssc configurationForCapability:longer sampleRate:96000 options:[CodecOptions new]].element isEqualToData:Element(0x0A)],
           @"extra capability bytes are left out of the configuration");
}

#pragma mark - Sample rate choice

@interface A2DPSource (SSCTest)
- (id)chooseCodec;
@end

// What A2DPSource configures on headphones declaring these elements, with a source at this rate (0: none known)
static CodecConfiguration *Choice(NSArray<NSData *> *elements, double sourceRate, CodecOptions *options) {
    A2DPSource *source = [[A2DPSource alloc] initWithDevice:(id _Nonnull)nil mode:SourceModePlay rate:0 file:nil seconds:0 systemAudio:NO];
    NSMutableArray *endpoints = [NSMutableArray array];
    for (NSData *element in elements) {
        id endpoint = [NSClassFromString(@"SinkEndpoint") new];
        [endpoint setValue:@(endpoints.count + 1) forKey:@"seid"];
        [endpoint setValue:element forKey:@"codecElement"];
        [endpoints addObject:endpoint];
    }
    [source setValue:endpoints forKey:@"_endpoints"];
    source.options = options;
    source.desiredSampleRate = sourceRate;
    return [[source chooseCodec] valueForKey:@"configuration"];
}

static void TestSampleRateChoice(void) {
    printf("Sample rate choice\n");
    NSData *aac = [A2DPCodec codecWithID:CodecIDAAC].fullCapabilityElement, *sbc = [A2DPCodec codecWithID:CodecIDSBC].fullCapabilityElement;
    CodecOptions *fixed = [CodecOptions new], *limited = [CodecOptions new];
    fixed.fixedSampleRate = YES;
    limited.maxSampleRate = 48000;
    struct { uint8_t capability; double source; CodecOptions *options; NSString *how; double expected; } cases[] = {
        { kBuds4Pro, 0, nil, @"no known source rate", 96000 },
        { kBuds4Pro, 44100, nil, @"44.1 kHz source", 96000 },
        { kBuds4Pro, 48000, nil, @"48 kHz source", 96000 },
        { kBuds4Pro, 96000, nil, @"96 kHz source", 96000 },
        { kBuds4Pro, 44100, fixed, @"fixed at 44.1 kHz", 44100 },
        { kBuds4Pro, 48000, fixed, @"fixed at 48 kHz", 48000 },
        { kBuds4Pro, 88200, fixed, @"fixed at 88.2 kHz", 44100 },
        { kBuds4Pro, 44100, limited, @"44.1 kHz source, maximum 48 kHz", 48000 },
        { kBuds2Pro, 44100, nil, @"44.1 kHz source", 48000 },
        { 0x38, 44100, nil, @"44.1 kHz source, no 24-bit mode", 44100 },
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        CodecConfiguration *configuration = Choice(@[sbc, aac, Element(cases[i].capability)], cases[i].source, cases[i].options ?: [CodecOptions new]);
        EXPECT([configuration.codec isEqualToString:CodecIDSSC] && configuration.sampleRate == cases[i].expected, @"0x%02X, %@: %@", cases[i].capability,
               cases[i].how, configuration.summary);
    }
    NSData *ldac = [A2DPCodec codecWithID:CodecIDLDAC].fullCapabilityElement;
    for (NSNumber *rate in @[@44100, @48000, @88200, @96000]) {
        CodecConfiguration *configuration = Choice(@[sbc, aac, ldac], rate.doubleValue, [CodecOptions new]);
        EXPECT([configuration.codec isEqualToString:CodecIDLDAC] && configuration.sampleRate == rate.doubleValue, @"LDAC follows a %g kHz source",
               rate.doubleValue / 1000);
    }
}

#pragma mark - Packets and quality

// Every packet checked as it comes out: header, whole frames, one bitrate, frame counter
typedef struct {
    int sampleRate;
    int packets;
    int frames;
    int lastFrameCounter;
    int lastKbps;
    int errors;
} PacketCheck;

static void CheckPacket(PacketCheck *check, NSData *packet, ssc_decoder *decoder, NSMutableData *decoded) {
    const uint8_t *bytes = packet.bytes;
    int sequence = bytes[2] << 8 | bytes[3];
    uint32_t timestamp = (uint32_t)bytes[4] << 24 | (uint32_t)bytes[5] << 16 | (uint32_t)bytes[6] << 8 | bytes[7];
    if (bytes[0] != 0x80 || bytes[1] != 96 || sequence != (check->packets & 0xFFFF) || timestamp != (uint32_t)check->packets) check->errors++;
    check->packets++;
    int offset = kHeaderBytes, kbps = 0;
    while (offset < (int)packet.length) {
        ssc_frame_info info;
        int available = (int)packet.length - offset;
        int length = ssc_frame_bytes(bytes + offset, available, check->sampleRate);
        if (length <= 0 || length > available || ssc_parse_frame_info(bytes + offset, length, &info) != 0) {
            check->errors++;
            return;
        }
        if (kbps && info.bitrate / 1000 != kbps) check->errors++;
        kbps = info.bitrate / 1000;
        // The counter in the frame header has 4 or 8 bits, depending on the bitrate
        int mask = info.bitrate == 291000 || info.bitrate == 584000 || info.bitrate == 152000 ? 0xFF : 0xF;
        if ((info.seq & 0xF) != ((check->lastFrameCounter + 1) & 0xF) || info.seq > mask) check->errors++;
        check->lastFrameCounter = info.seq;
        float pcm[2 * kFrameSamples];
        if (ssc_decode_float(decoder, bytes + offset, length, pcm) != kFrameSamples) check->errors++;
        [decoded appendBytes:pcm length:sizeof pcm];
        check->frames++;
        offset += length;
    }
    check->lastKbps = kbps;
}

static const double kLeftTones[] = { 1000, 6300, 12500 }, kRightTones[] = { 440, 3150, 10000 };

static float Sample(int channel, size_t n, double rate, double extraTone) {
    const double *tones = channel ? kRightTones : kLeftTones;
    double value = 0;
    for (int i = 0; i < 3; i++) value += 0.2 * sin(2 * M_PI * tones[i] * (double)n / rate + i);
    if (extraTone) value += 0.05 * sin(2 * M_PI * extraTone * (double)n / rate);
    return (float)value;
}

static double ToneAmplitude(const float *interleaved, size_t from, size_t count, double frequency, double rate) {
    double re = 0, im = 0;
    for (size_t i = 0; i < count; i++) {
        double window = 0.5 - 0.5 * cos(2 * M_PI * (double)i / (double)count);
        double phase = 2 * M_PI * frequency * (double)i / rate;
        re += window * interleaved[2 * (from + i)] * cos(phase);
        im -= window * interleaved[2 * (from + i)] * sin(phase);
    }
    return 4 * hypot(re, im) / (double)count;
}

static double Now(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

static void TestTier(double rate, NSInteger preset, int kbps, int packetBytes, int framesPerPacket, double minimumSNR) {
    @autoreleasepool {
        const int calls = 200;
        double extraTone = rate == 96000 && preset == kHigh ? 30000 : 0;
        NSString *error = nil;
        id<A2DPEncoder> encoder = Encoder(rate, 1005, Options(preset, @"tier"), &error);
        ssc_decoder *decoder = ssc_decoder_create((int)rate);
        NSMutableData *decoded = [NSMutableData data];
        PacketCheck check = { .sampleRate = (int)rate, .lastFrameCounter = -1 };
        uint8_t pcm[kFrameSamples * 6];
        size_t position = 0, largest = 0, smallest = SIZE_MAX;
        double total = 0, longest = 0;
        for (int call = 0; encoder && call < calls; call++) {
            for (int i = 0; i < kFrameSamples; i++, position++) {
                PutS24(pcm + 6 * i, Sample(0, position, rate, extraTone));
                PutS24(pcm + 6 * i + 3, Sample(1, position, rate, extraTone));
            }
            double begin = Now();
            NSArray<NSData *> *packets = [encoder encode:pcm error:&error];
            double seconds = Now() - begin;
            total += seconds;
            longest = MAX(longest, seconds);
            for (NSData *packet in packets) {
                largest = MAX(largest, packet.length);
                smallest = MIN(smallest, packet.length);
                CheckPacket(&check, packet, decoder, decoded);
            }
        }
        ssc_decoder_destroy(decoder);
        double signal = 0, noise = 0;
        const float *output = decoded.bytes;
        size_t count = decoded.length / sizeof(float) / 2;
        for (size_t i = 10 * kFrameSamples; i < count; i++) {
            for (int channel = 0; channel < 2; channel++) {
                double expected = Sample(channel, i - kDecoderDelay, rate, extraTone), difference = output[2 * i + channel] - expected;
                signal += expected * expected;
                noise += difference * difference;
            }
        }
        double snr = noise > 0 ? 10 * log10(signal / noise) : 0;
        EXPECT(encoder && !error && check.errors == 0 && check.frames == calls && check.packets == calls / framesPerPacket && check.lastKbps == kbps &&
               encoder.bitrateKbps == kbps && (int)largest == packetBytes && smallest == largest && snr >= minimumSNR,
               @"%g kHz %d kbps: %d packets of %zu bytes, %d frame(s) each, SNR %.1f dB (at least %.0f), encode avg %.3f ms, max %.3f ms%@", rate / 1000, kbps,
               check.packets, largest, framesPerPacket, snr, minimumSNR, total / calls * 1000, longest * 1000,
               error ? [@", " stringByAppendingString:error] : check.errors ? [NSString stringWithFormat:@", %d packet errors", check.errors] : @"");
        if (extraTone && count > 100 * kFrameSamples) {
            double level = 20 * log10(ToneAmplitude(output, 20 * kFrameSamples, 80 * kFrameSamples, extraTone, rate) / 0.05);
            EXPECT(fabs(level) < 1.5, @"a 30 kHz tone comes through UHQ at %+.2f dB", level);
        }
    }
}

static void TestPackets(void) {
    printf("Packets and quality\n");
    TestTier(96000, kHigh, 584, 672, 1, 30);
    TestTier(96000, kStandard, 291, 672, 2, 20);
    TestTier(96000, kMobile, 152, 360, 2, 10);
    for (NSNumber *rate in @[@48000, @44100]) {
        TestTier(rate.doubleValue, kHigh, 229, 588, 1, 20);
        TestTier(rate.doubleValue, kStandard, 192, 496, 1, 20);
        TestTier(rate.doubleValue, kMobile, 128, 336, 1, 15);
    }
}

#pragma mark - Adaptive bitrate, tier and MTU changes while streaming

// An encoder streaming in simulated time: every packet duration one encode, with adaptive bitrate ticks every 2 ms in between
@interface SimulatedStream : NSObject
@property (nonatomic, readonly) id<A2DPEncoder> encoder;
@property (nonatomic, readonly) PacketCheck check;
- (instancetype)initWithRate:(double)rate mtu:(uint16_t)mtu key:(NSString *)key;
- (void)run:(double)seconds depth:(NSUInteger)depth;
// Runs without a backlog until the encoder gets to this bitrate; returns the seconds it took, -1 if it did not within limit
- (double)runUntilKbps:(double)kbps limit:(double)limit;
@end

@implementation SimulatedStream {
    double _rate;
    ssc_decoder *_decoder;
    double _untilEncode;
}

- (instancetype)initWithRate:(double)rate mtu:(uint16_t)mtu key:(NSString *)key {
    if ((self = [super init])) {
        _rate = rate;
        _encoder = Encoder(rate, mtu, Options(kAdaptive, key), NULL);
        _decoder = ssc_decoder_create((int)rate);
        _check = (PacketCheck){ .sampleRate = (int)rate, .lastFrameCounter = -1 };
    }
    return self;
}

- (void)dealloc {
    ssc_decoder_destroy(_decoder);
}

- (void)run:(double)seconds depth:(NSUInteger)depth {
    static const uint8_t silence[kFrameSamples * 6];
    @autoreleasepool {
        for (double t = 0; t < seconds; t += 0.002) {
            [_encoder tickAdaptiveBitrate:0.002 queueDepth:depth];
            _untilEncode -= 0.002;
            if (_untilEncode > 0) continue;
            _untilEncode += (double)kFrameSamples / _rate;
            NSArray<NSData *> *packets = [_encoder encode:silence error:NULL];
            if (!packets) _check.errors++;
            for (NSData *packet in packets) CheckPacket(&_check, packet, _decoder, [NSMutableData data]);
        }
    }
}

- (double)runUntilKbps:(double)kbps limit:(double)limit {
    for (double t = 0; t < limit; t += 0.1) {
        if (_encoder.bitrateKbps == kbps) return t;
        [self run:0.1 depth:0];
    }
    return -1;
}

@end

static void TestAdaptive(void) {
    printf("Adaptive bitrate\n");
    SimulatedStream *uhq = [[SimulatedStream alloc] initWithRate:96000 mtu:1005 key:@"uhq"];
    [uhq run:2 depth:0];
    EXPECT(uhq.encoder.bitrateKbps == 584 && uhq.check.lastKbps == 584, @"UHQ starts at %.0f kbps", uhq.encoder.bitrateKbps);
    [uhq run:1 depth:5];
    EXPECT(uhq.encoder.bitrateKbps == 584, @"a backlog of 5 packets (45 ms) keeps %.0f kbps", uhq.encoder.bitrateKbps);
    [uhq run:0.1 depth:6];
    EXPECT(uhq.encoder.bitrateKbps == 291 && uhq.check.lastKbps == 291, @"6 packets (54 ms) step down one tier, to %.0f kbps", uhq.encoder.bitrateKbps);
    [uhq run:1 depth:2];
    EXPECT(uhq.encoder.bitrateKbps == 291, @"2 packets of 18 ms keep %.0f kbps", uhq.encoder.bitrateKbps);
    [uhq run:0.1 depth:3];
    EXPECT(uhq.encoder.bitrateKbps == 152, @"3 packets of 18 ms (54 ms) step down to %.0f kbps", uhq.encoder.bitrateKbps);
    double climb = [uhq runUntilKbps:584 limit:90];
    [uhq run:1 depth:0];
    EXPECT(climb > 0 && uhq.check.lastKbps == 584, @"back at 584 kbps after %.0f s without a backlog", climb);
    EXPECT(uhq.check.errors == 0, @"%d packets across the changes: one bitrate each, no gap in sequence, timestamp or frame counter (%d errors)", uhq.check.packets,
           uhq.check.errors);

    SimulatedStream *deep = [[SimulatedStream alloc] initWithRate:96000 mtu:1005 key:@"deep"];
    [deep run:1 depth:0];
    [deep run:0.1 depth:12];
    EXPECT(deep.encoder.bitrateKbps == 152, @"12 packets at once (108 ms) step down two tiers, to %.0f kbps", deep.encoder.bitrateKbps);

    SimulatedStream *hifi = [[SimulatedStream alloc] initWithRate:48000 mtu:1005 key:@"hifi"];
    NSMutableArray<NSString *> *steps = [NSMutableArray array];
    [hifi run:1 depth:0];
    for (int i = 0; i < 4; i++) {
        [steps addObject:[NSString stringWithFormat:@"%.0f", hifi.encoder.bitrateKbps]];
        [hifi run:0.6 depth:0];
        [hifi run:0.01 depth:3];
    }
    NSString *ladder = [steps componentsJoinedByString:@" → "];
    EXPECT([ladder isEqualToString:@"229 → 192 → 128 → 88"] && hifi.check.errors == 0, @"HiFi steps %@ kbps", ladder);
}

static void TestInPlaceChanges(void) {
    printf("Changes while streaming\n");
    SimulatedStream *stream = [[SimulatedStream alloc] initWithRate:96000 mtu:1005 key:@"in-place"];
    id<A2DPEncoder> encoder = stream.encoder;
    [stream run:0.5 depth:0];
    BOOL ok = YES;
    NSMutableArray<NSString *> *sent = [NSMutableArray array];
    for (NSNumber *preset in @[@(kMobile), @(kHigh), @(kStandard), @(kAdaptive)]) {
        ok = ok && [encoder applyConfiguration:[SSC() configurationForCapability:Element(kBuds4Pro) sampleRate:96000 options:Options(preset.integerValue, @"in-place")]];
        [stream run:0.2 depth:0];
        [sent addObject:[NSString stringWithFormat:@"%d", stream.check.lastKbps]];
    }
    // Adaptive carries on from the bitrate before it
    NSString *tiers = [sent componentsJoinedByString:@", "];
    EXPECT(ok && [tiers isEqualToString:@"152, 584, 291, 291"], @"tiers Connection, Quality, Balanced, Adaptive: %@ kbps", tiers);
    EXPECT(![encoder applyConfiguration:[SSC() configurationForCapability:Element(kBuds4Pro) sampleRate:48000 options:[CodecOptions new]]],
           @"another sample rate needs a new encoder");
    EXPECT(stream.check.errors == 0, @"%d packets, no gap in sequence, timestamp or frame counter (%d errors)", stream.check.packets, stream.check.errors);

    // 675: the 2-DH5 cap on 2.4 GHz Wi-Fi must not cost UHQ its highest bitrate
    struct { uint16_t mtu; double kbps; int packetBytes; } limits[] = { { 675, 584, 672 }, { 672, 584, 672 }, { 671, 291, 342 }, { 200, 152, 186 } };
    for (size_t i = 0; i < sizeof limits / sizeof limits[0]; i++) {
        id<A2DPEncoder> small = Encoder(96000, limits[i].mtu, Options(kHigh, @"mtu"), NULL);
        static const uint8_t silence[kFrameSamples * 6];
        NSData *packet = [small encode:silence error:NULL].firstObject;
        EXPECT(small.bitrateKbps == limits[i].kbps && (int)packet.length == limits[i].packetBytes, @"MTU %u: %.0f kbps in packets of %lu bytes", limits[i].mtu,
               small.bitrateKbps, (unsigned long)packet.length);
    }
    NSString *error = nil;
    EXPECT(Encoder(96000, 150, Options(kAdaptive, @"mtu"), &error) == nil && error.length, @"MTU 150: %@", error);
    EXPECT([encoder applyOutMTU:675] && encoder.bitrateKbps == 291 && ![encoder applyOutMTU:150] && encoder.bitrateKbps == 291,
           @"MTU 675 applied in place at the same bitrate, 150 refused");
}

int main(void) {
    @autoreleasepool {
        BOOL verbose = getenv("SSC_TEST_VERBOSE") != NULL;
        BBLogSetSink(^(NSString *line) { if (verbose) fprintf(stderr, "    | %s\n", line.UTF8String); });
        TestCapabilities();
        TestSampleRateChoice();
        TestPackets();
        TestAdaptive();
        TestInPlaceChanges();
        printf(failures ? "%d failed\n" : "All passed\n", failures);
    }
    return failures ? 1 : 0;
}
