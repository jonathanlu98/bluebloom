// Live capture streaming test: MediaStreamer fed by a SystemAudioSource that receives Core Audio sized bursts (2400/4096/4800
// frames, i.e. 50-85 ms IO buffers, and 512 frames), writing into one end of a socketpair whose other end is read by a
// simulated Bluetooth link with a configurable throughput. Real encoders (LDAC with libldac ABR, SBC and SSC with BitrateAdapter).
// Checks: send pacing (gaps between packets at the link, blocked writes), queue depth staying 0 on a healthy link, adaptive
// bitrate climbing to the top tier without false drops, stepping down on real congestion and back up afterwards, a backlog
// going out at about 1.15x real time (never in a burst) once a stalled link comes back, LDAC settling at a tier that fits a
// link throttled to about 600 kbps (AirDrop) without congesting it again, the chunk size estimate of SystemAudioSource
// (also for chunks upsampled by its converter), its overflow trim, and file playback being unchanged. Adaptive bitrate on
// the wall clock: LDAC, SBC, AAC and LHDC V5 step down while the link is stopped dead and nothing is encoded, and encoding no longer
// advances it once ticked; the LDAC ABR deadband (depth 1-2 does not hold back a climb to 990, 3 still steps down at
// once). The dedicated media thread: its name and time-constraint policy (and no other thread's), and a lifecycle stress
// run (start/pause/replaceEncoderWith:/braceFor: from several threads, streams failing or finishing and released without
// a pause) with no deadlock, hang or leftover thread. PutS24 bit-exact for every 16-bit and 24-bit code value (with clipping
// and NaN), and media packets the socket takes only part of going out exactly once, byte for byte. The event-driven path
// of the virtual device (SystemAudioSource signalsData / dataHandler): the same healthy-link checks with the media thread
// sleeping between arrivals, far fewer wakeups than the 2 ms grid, the handler installed at start and removed at pause, and
// streaming going on at the idle limit when the fetch never announces anything.
// Bluetooth LE mouse and keyboard coexistence (GitHub issue #18): a link with periodic holes where a 7.5 ms mouse and a 15 ms
// keyboard take the radio (a packet only goes out when its whole airtime fits between two holes, so 2-DH5 packets wait for the
// long gaps while 2-DH3 packets fit the short ones), head-of-line retransmission stalls of 2-5 ms, and an intermittent load
// (4 s calm, 1 s burst) under LDAC slow recovery; in simulated time, LDAC slow recovery against the bounce of the normal rules
// (a burst every 14 s), its 12 s step-up failure window and repeated-drop block; the 2-DH3 packet cap per codec (SBC and aptX
// capped with whole frames, SBC XQ at 44.1 kHz, aptX HD, LDAC and AAC left alone) with every packet at most 363 bytes, and SBC
// at 44.1 kHz streaming 251-byte packets under the same holes; SBC switching between 1021 and 363 bytes while streaming (in
// place, then by a replacement encoder) with the RTP sequence and timestamp continuous and the adaptive bitrate lockout kept;
// a slow-recovery backoff cut to the normal maximum; and the write block buckets of MediaStreamer blockStats. The experiment
// switches: the 2-DH3 cap built in (A2DPEffectiveMTU, a leftover short-packets switch ignored), slow-abr stored, announced and
// reset with the retired keys; A2DPSource and StreamController inheritACLPriority on by default, a change relinking only while
// running, and its silent warmup on a fake Core Audio: never on the headphones' call device, the silence still playing when the
// takeover goes on, every failure reported once, and the IO proc removed exactly once. Slow recovery is off for everything but the coexistence scenarios whatever the host's Wi-Fi band or experiment defaults (SetSlowRecovery).
// The queue depth warm-up after a start (GitHub issue #19), in simulated time with adaptive SBC: held while the start backlog
// drains, ended by the first depth of 0 after 1 s or at the 3 s limit, armed again on every start.
// bazel run //tools/codectest:streamer_pacing (or bazel test); exit code is 0 when everything passes.
// STREAMER_TEST_VERBOSE=1 also prints the engine log; STREAMER_TEST_ONLY=<substring> runs only matching scenarios.
//
// The SystemAudioSource is used on its virtual device path without the device: it is created without opening anything,
// its format and ring buffer are set up through the runtime, and a producer thread stands in for the fetch thread, handing
// chunks to receiveChunk:frames:rate: the way poll does. Everything after that (rate conversion, chunk size estimate, ring
// buffer, availableFrames trimming, read) is the production code. For the event-driven scenarios a subclass says it
// signals new data (signalsData is the device's poll mode, never set without a device) and the producer calls dataHandler
// after each chunk, as poll does after each fetch that brought frames.

#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <objc/runtime.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <unistd.h>

#import "A2DPCodec.h"
#import "A2DPSource.h"
#import "BBExperiments.h"
#import "BBLog.h"
#import "Coexistence.h"
#import "HeadsetAudioGuard.h"
#import "ClassicXPC.h"
#import "MediaStreamer.h"
#import "NativeWarmup.h"
#import "RateConverter.h"
#import "StreamController.h"
#import "SystemAudio.h"
#import "TestSources.h"
#include "ldac_a2dp.h"

// Private SystemAudioSource methods driven here in place of the virtual device fetch thread
@interface SystemAudioSource (StreamerPacingTest)
- (void)receiveChunk:(const float *)samples frames:(UInt32)frames rate:(double)chunkRate;
- (void)chunkRateChanged:(double)rate;
@end

static const uint16_t kOutMTU = 1021;
// A link that comfortably carries LDAC 990 kbps (with RTP overhead about 1010 kbps)
static const double kHealthyKbps = 1500;

static double Seconds(uint64_t ticks) { return BBTicksToSeconds(ticks); }

static double SecondsSince(uint64_t origin) {
    uint64_t now = mach_absolute_time();
    return now > origin ? Seconds(now - origin) : 0;
}

#pragma mark - Engine log

static NSMutableArray<NSString *> *gLogLines;
static NSLock *gLogLock;
static BOOL gVerbose;

static void InstallLogSink(void) {
    gLogLines = [NSMutableArray array];
    gLogLock = [NSLock new];
    gVerbose = getenv("STREAMER_TEST_VERBOSE") != NULL;
    BBLogSetSink(^(NSString *line) {
        [gLogLock lock];
        [gLogLines addObject:line];
        [gLogLock unlock];
        if (gVerbose) fprintf(stderr, "    | %s\n", line.UTF8String);
    });
}

// MediaStreamer logTotals line for a label: packets, seconds of audio, blocked writes
static BOOL ParseTotals(NSString *label, unsigned long long *packets, double *audioSeconds, unsigned long long *blocked) {
    NSString *marker = [label stringByAppendingString:@" streaming totals: "];
    [gLogLock lock];
    NSArray<NSString *> *lines = [gLogLines copy];
    [gLogLock unlock];
    for (NSString *line in lines.reverseObjectEnumerator) {
        NSRange range = [line rangeOfString:marker];
        if (range.location == NSNotFound) continue;
        const char *text = [line substringFromIndex:NSMaxRange(range)].UTF8String;
        double kb = 0, encodeMs = 0;
        unsigned long long dropped = 0, failures = 0;
        int n = sscanf(text, "%llu packets, %lf KB, %lf s of audio, encode avg %lf ms, buffer full %llu times, dropped %llu samples, write failures %llu",
                       packets, &kb, audioSeconds, &encodeMs, blocked, &dropped, &failures);
        return n == 7;
    }
    return NO;
}

#pragma mark - SystemAudioSource without a device

static void *IvarAddress(id object, const char *name, const char *encodingPrefix) {
    Ivar ivar = class_getInstanceVariable([object class], name);
    const char *encoding = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    if (!encoding || strncmp(encoding, encodingPrefix, strlen(encodingPrefix)) != 0) {
        fprintf(stderr, "FATAL: SystemAudioSource ivar %s is missing or changed type (%s); update this test\n", name, encoding ?: "none");
        exit(2);
    }
    return (uint8_t *)(__bridge void *)object + ivar_getOffset(ivar);
}

static SystemAudioSource *MakeCaptureSourceOfClass(Class sourceClass, double rate) {
    SystemAudioSource *source = [sourceClass new];
    AudioStreamBasicDescription *format = IvarAddress(source, "_format", "{AudioStreamBasicDescription=");
    *format = (AudioStreamBasicDescription){
        .mSampleRate = rate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 8, .mFramesPerPacket = 1, .mBytesPerFrame = 8, .mChannelsPerFrame = 2, .mBitsPerChannel = 32,
    };
    size_t capacity = (size_t)(rate * 2.0);  // kRingSeconds
    *(size_t *)IvarAddress(source, "_capacity", "Q") = capacity;
    *(float **)IvarAddress(source, "_ring", "^f") = calloc(capacity * 2, sizeof(float));  // freed by SystemAudioSource dealloc
    return source;
}

static SystemAudioSource *MakeCaptureSource(double rate) {
    return MakeCaptureSourceOfClass(SystemAudioSource.class, rate);
}

// The virtual device path: new sound is announced through dataHandler, so MediaStreamer sleeps between arrivals (with
// signals NO it stays on the 2 ms grid, for comparison). Also counts the media thread's wakeups, its availableFrames calls
// more than 0.5 ms apart (one pump asks several times in a row), and the empty ones: no frame read before the next
@interface SignalingCaptureSource : SystemAudioSource
@property (nonatomic) BOOL signals;
@property (nonatomic, readonly) uint64_t wakeups;
@property (nonatomic, readonly) uint64_t emptyWakeups;
@end

@implementation SignalingCaptureSource {
    // Media thread only
    uint64_t _lastAskTicks;
    BOOL _readSinceWakeup;
    _Atomic uint64_t _wakeups;
    _Atomic uint64_t _emptyWakeups;
}

- (instancetype)init {
    if ((self = [super init])) _signals = YES;
    return self;
}

- (BOOL)signalsData { return _signals; }

- (uint64_t)wakeups { return atomic_load(&_wakeups); }
- (uint64_t)emptyWakeups { return atomic_load(&_emptyWakeups); }

static BOOL OnMediaThread(void) {
    char name[64] = "";
    pthread_getname_np(pthread_self(), name, sizeof name);
    return strcmp(name, "bluebloom.media") == 0;
}

- (size_t)availableFrames {
    if (OnMediaThread()) {
        uint64_t now = mach_absolute_time();
        if (now - _lastAskTicks > BBSecondsToTicks(0.0005)) {
            if (_lastAskTicks && !_readSinceWakeup) atomic_fetch_add(&_emptyWakeups, 1);
            atomic_fetch_add(&_wakeups, 1);
            _readSinceWakeup = NO;
        }
        _lastAskTicks = now;
    }
    return [super availableFrames];
}

- (size_t)read:(uint8_t *)output frames:(size_t)frames {
    size_t read = [super read:output frames:frames];
    if (read > 0 && OnMediaThread()) _readSinceWakeup = YES;
    return read;
}

@end

#pragma mark - Producer: Core Audio IO buffers arriving on schedule

@interface BurstProducer : NSObject
- (instancetype)initWithSource:(SystemAudioSource *)source rate:(double)rate chunk:(size_t)chunk;
// Call the source's dataHandler after each chunk, as the virtual device fetch does (poll)
@property (nonatomic) BOOL signalsData;
- (void)start;
- (void)stop;
@end

@implementation BurstProducer {
    SystemAudioSource *_source;
    double _rate;
    size_t _chunk;
    NSThread *_thread;
    _Atomic bool _stop;
    _Atomic double _maxLateMs;
    dispatch_semaphore_t _done;
}

// How late a chunk was handed over at worst (the producer thread itself was not scheduled in time)
- (double)maxLateMs { return atomic_load(&_maxLateMs); }

- (instancetype)initWithSource:(SystemAudioSource *)source rate:(double)rate chunk:(size_t)chunk {
    if ((self = [super init])) {
        _source = source;
        _rate = rate;
        _chunk = chunk;
        _done = dispatch_semaphore_create(0);
    }
    return self;
}

- (void)start {
    SystemAudioSource *source = _source;
    size_t chunk = _chunk;
    double rate = _rate;
    _Atomic bool *stop = &_stop;
    _Atomic double *maxLateMs = &_maxLateMs;
    dispatch_semaphore_t done = _done;
    BOOL signalsData = _signalsData;
    _thread = [[NSThread alloc] initWithBlock:^{
        float *samples = calloc(chunk * 2, sizeof(float));
        double phase = 0, step = 2 * M_PI * 997 / rate;
        uint64_t period = BBSecondsToTicks((double)chunk / rate);
        uint64_t deadline = mach_absolute_time();
        while (!atomic_load(stop)) {
            mach_wait_until(deadline);
            uint64_t now = mach_absolute_time();
            double late = now > deadline ? Seconds(now - deadline) * 1000 : 0;
            if (late > atomic_load(maxLateMs)) atomic_store(maxLateMs, late);
            for (size_t i = 0; i < chunk; i++, phase += step) {
                samples[2 * i] = samples[2 * i + 1] = 0.25f * (float)sin(phase);
            }
            phase = fmod(phase, 2 * M_PI);
            [source receiveChunk:samples frames:(UInt32)chunk rate:rate];
            void (^handler)(void) = signalsData ? source.dataHandler : nil;
            if (handler) handler();
            deadline += period;
        }
        free(samples);
        dispatch_semaphore_signal(done);
    }];
    _thread.qualityOfService = NSQualityOfServiceUserInteractive;
    [_thread start];
}

- (void)stop {
    if (!_thread) return;
    atomic_store(&_stop, true);
    dispatch_semaphore_wait(_done, DISPATCH_TIME_FOREVER);
    _thread = nil;
}

@end

#pragma mark - Stall watch: is the test machine scheduling timers on time?

// A 2 ms timer on its own user-interactive queue, set up like MediaStreamer's: the longest it ran late tells whether a
// scenario was disturbed by the machine (another process, paging) rather than by the code under test. A stall like that is
// a real backlog to the streamer, and adaptive bitrate rightly steps down on it
@interface StallWatch : NSObject
- (void)start;
- (void)stop;
@property (nonatomic, readonly) double maxStallMs;
@end

@implementation StallWatch {
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    uint64_t _last;
    double _maxStallMs;  // on _queue until stop
}

- (void)start {
    _queue = dispatch_queue_create("streamer-test.stall-watch", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, _queue);
    dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, 2 * NSEC_PER_MSEC, NSEC_PER_MSEC / 2);
    __unsafe_unretained StallWatch *weakSelf = self;  // the timer is cancelled in stop, before self can go away
    dispatch_source_set_event_handler(_timer, ^{
        StallWatch *watch = weakSelf;
        uint64_t now = mach_absolute_time();
        if (watch->_last) watch->_maxStallMs = MAX(watch->_maxStallMs, Seconds(now - watch->_last) * 1000 - 2);
        watch->_last = now;
    });
    dispatch_resume(_timer);
}

- (void)stop {
    dispatch_source_cancel(_timer);
    dispatch_sync(_queue, ^{});
}

- (double)maxStallMs { return _maxStallMs; }

@end

#pragma mark - Link: reads one packet at a time and holds the link busy for its airtime

@interface LinkReader : NSObject
- (instancetype)initWithFD:(int)fd kbps:(double)kbps;
- (void)setKbps:(double)kbps;
// Bluetooth LE HID connection events taking the radio, each [period ms, offset ms, length ms] from the reader's start: a
// packet goes out only once its whole airtime fits before the next hole (set before start)
@property (nonatomic, copy) NSArray<NSArray<NSNumber *> *> *holes;
// Head-of-line retransmissions: this fraction of packets (deterministic) is held another 2-5 ms (set before start)
@property (nonatomic) double stallFraction;
@property (nonatomic, readonly) size_t maxPacketBytes;
// Gaps between packets are measured from this moment on
- (void)measureFrom:(uint64_t)ticks;
- (void)start;
- (void)stop;
@property (nonatomic, readonly) double maxGapMs;
@property (nonatomic, readonly) double p99GapMs;
@property (nonatomic, readonly) uint64_t packets;
@end

@implementation LinkReader {
    int _fd;
    _Atomic double _kbps;
    _Atomic uint64_t _measureFrom;
    _Atomic bool _stop;
    NSThread *_thread;
    dispatch_semaphore_t _done;
    NSMutableData *_gaps;  // reader thread only until stop
    uint64_t _packets;
    size_t _maxPacketBytes;
}

- (instancetype)initWithFD:(int)fd kbps:(double)kbps {
    if ((self = [super init])) {
        _fd = fd;
        _kbps = kbps;
        _measureFrom = UINT64_MAX;
        _done = dispatch_semaphore_create(0);
        _gaps = [NSMutableData data];
    }
    return self;
}

- (void)setKbps:(double)kbps { atomic_store(&_kbps, kbps); }
- (void)measureFrom:(uint64_t)ticks { atomic_store(&_measureFrom, ticks); }

- (void)start {
    __unsafe_unretained LinkReader *weakSelf = self;  // the thread ends in stop, before self can go away
    _thread = [[NSThread alloc] initWithBlock:^{ [weakSelf run]; }];
    _thread.qualityOfService = NSQualityOfServiceUserInteractive;
    [_thread start];
}

// Earliest start at or after t (seconds since epoch) at which airtime seconds fit between the holes
- (double)freeStartFrom:(double)t airtime:(double)airtime {
    for (int round = 0; round < 1000; round++) {
        BOOL moved = NO;
        for (NSArray<NSNumber *> *hole in _holes) {
            double period = hole[0].doubleValue / 1000, offset = hole[1].doubleValue / 1000, length = hole[2].doubleValue / 1000;
            double k = floor((t - offset) / period);
            for (int i = 0; i <= 1; i++) {
                double start = offset + (k + i) * period;
                if (start < t + airtime && t < start + length) {
                    t = start + length;
                    moved = YES;
                }
            }
        }
        if (!moved) return t;
    }
    return t;
}

- (void)run {
    uint8_t buffer[8192];
    uint64_t last = 0;
    uint64_t epoch = mach_absolute_time();
    uint32_t random = 0x2545F491;
    while (!atomic_load(&_stop)) {
        // 0 kbps: the link carries nothing (the packet already written waits in the socket)
        if (atomic_load(&_kbps) <= 0) {
            mach_wait_until(mach_absolute_time() + BBSecondsToTicks(0.001));
            continue;
        }
        struct pollfd p = { .fd = _fd, .events = POLLIN };
        if (poll(&p, 1, 20) <= 0) continue;
        ssize_t count = recv(_fd, buffer, sizeof buffer, 0);
        if (count <= 0) break;
        uint64_t now = mach_absolute_time();
        if (last && last >= atomic_load(&_measureFrom)) {
            double gap = Seconds(now - last) * 1000;
            [_gaps appendBytes:&gap length:sizeof gap];
        }
        last = now;
        _packets++;
        _maxPacketBytes = MAX(_maxPacketBytes, (size_t)count);
        // Airtime at the current link throughput; the next packet waits in the socket meanwhile
        double airtime = (double)count * 8 / (atomic_load(&_kbps) * 1000);
        double start = Seconds(now - epoch);
        if (_stallFraction > 0) {
            random = random * 1664525 + 1013904223;
            if ((random >> 8) / (double)(1 << 24) < _stallFraction) start += 0.002 + 0.003 * ((random & 0xFF) / 255.0);
        }
        if (_holes.count) start = [self freeStartFrom:start airtime:airtime];
        mach_wait_until(epoch + BBSecondsToTicks(start + airtime));
    }
    dispatch_semaphore_signal(_done);
}

- (void)stop {
    if (!_thread) return;
    atomic_store(&_stop, true);
    dispatch_semaphore_wait(_done, DISPATCH_TIME_FOREVER);
    _thread = nil;
}

- (NSArray<NSNumber *> *)sortedGaps {
    NSMutableArray<NSNumber *> *gaps = [NSMutableArray array];
    const double *values = _gaps.bytes;
    for (size_t i = 0; i < _gaps.length / sizeof(double); i++) [gaps addObject:@(values[i])];
    return [gaps sortedArrayUsingSelector:@selector(compare:)];
}

- (double)maxGapMs { return self.sortedGaps.lastObject.doubleValue; }

- (double)p99GapMs {
    NSArray<NSNumber *> *gaps = self.sortedGaps;
    return gaps.count ? gaps[MIN(gaps.count - 1, gaps.count * 99 / 100)].doubleValue : 0;
}

- (uint64_t)packets { return _packets; }
- (size_t)maxPacketBytes { return _maxPacketBytes; }

@end

#pragma mark - Encoder wrapper: records reported queue depths, bitrate changes and the encode timeline

// One encode call: when it ran, PCM frames taken from the source so far, and live capture still queued in the source then
typedef struct {
    double seconds;
    uint64_t encodedFrames;
    int64_t queuedFrames;
} EncodeSample;

@interface RecordingEncoder : NSObject <A2DPEncoder>
- (instancetype)initWithEncoder:(id<A2DPEncoder>)inner;
@end

@implementation RecordingEncoder {
  @public
    id<A2DPEncoder> _inner;
    uint64_t _origin;  // set before the streamer starts
    double _kbps;
    // Live capture source and its counters when the stream started (set before the streamer starts; nil for file playback)
    SystemAudioSource *_capture;
    uint64_t _capturedAtStart, _droppedAtStart;
    // The fields below are written on the media thread and read once the streamer is paused (its thread joined)
    NSMutableArray<NSArray<NSNumber *> *> *_transitions;  // [seconds, from kbps, to kbps]
    NSMutableArray<NSArray<NSNumber *> *> *_depths;       // [seconds, depth] for every non-zero depth
    uint64_t _depthReports;
    uint64_t _abrTicks;  // wall-clock adaptive bitrate ticks (tickAdaptiveBitrate:queueDepth:)
    NSUInteger _maxDepth;
    uint64_t _encodedFrames;  // PCM frames taken from the source
    NSMutableData *_timeline;  // EncodeSample per encode call
}

- (instancetype)initWithEncoder:(id<A2DPEncoder>)inner {
    if ((self = [super init])) {
        _inner = inner;
        _kbps = inner.bitrateKbps;
        _transitions = [NSMutableArray array];
        _depths = [NSMutableArray array];
        _timeline = [NSMutableData data];
    }
    return self;
}

- (size_t)framesPerCall { return _inner.framesPerCall; }
- (double)bitrateKbps { return _inner.bitrateKbps; }

- (NSArray<NSData *> *)encode:(const uint8_t *)pcm error:(NSString **)error {
    NSArray<NSData *> *packets = [_inner encode:pcm error:error];
    _encodedFrames += _inner.framesPerCall;
    // Runs on the streaming queue, the capture source's consumer, so its dropped count (kept by availableFrames) is safe to
    // read here. What is still queued = captured - dropped - taken since the start (the queue was empty at the start)
    int64_t queued = 0;
    if (_capture) {
        queued = (int64_t)(_capture.capturedFrames - _capturedAtStart) - (int64_t)(_capture.droppedFrames - _droppedAtStart)
               - (int64_t)_encodedFrames;
    }
    EncodeSample sample = { SecondsSince(_origin), _encodedFrames, queued };
    [_timeline appendBytes:&sample length:sizeof sample];
    [self recordBitrate];
    return packets;
}

- (void)recordBitrate {
    double kbps = _inner.bitrateKbps;
    if (kbps != _kbps) {
        [_transitions addObject:@[@(SecondsSince(_origin)), @(_kbps), @(kbps)]];
        _kbps = kbps;
    }
}

- (void)recordDepth:(NSUInteger)depth {
    _depthReports++;
    if (depth > 0) [_depths addObject:@[@(SecondsSince(_origin)), @(depth)]];
    _maxDepth = MAX(_maxDepth, depth);
}

- (void)reportQueueDepth:(NSUInteger)depth {
    [self recordDepth:depth];
    [_inner reportQueueDepth:depth];
}

// A tier can change here, between encode calls (and while none run because the link is blocked): record it when it happens
- (void)tickAdaptiveBitrate:(double)dt queueDepth:(NSUInteger)depth {
    _abrTicks++;
    [self recordDepth:depth];
    [_inner tickAdaptiveBitrate:dt queueDepth:depth];
    [self recordBitrate];
}

// The streamer picks the adaptive bitrate path by what the encoder implements: answer for the wrapped encoder
- (BOOL)respondsToSelector:(SEL)selector {
    if (selector == @selector(reportQueueDepth:) || selector == @selector(tickAdaptiveBitrate:queueDepth:)) {
        return [_inner respondsToSelector:selector];
    }
    return [super respondsToSelector:selector] || [_inner respondsToSelector:selector];
}

- (id)forwardingTargetForSelector:(SEL)selector {
    return [_inner respondsToSelector:selector] ? _inner : nil;
}

@end

// The engine's 2-DH3 cap for a codec at the test MTU (A2DPSource encoderMTUForConfiguration: with a Bluetooth LE pointer)
static uint16_t ShortPacketMTU(CodecID codecID, double rate, CodecOptions *options) {
    A2DPCodec *codec = [A2DPCodec codecWithID:codecID];
    CodecConfiguration *configuration = [codec configurationForCapability:codec.fullCapabilityElement sampleRate:rate options:options];
    return configuration ? [codec shortPacketMTUForOutMTU:kOutMTU configuration:configuration] : kOutMTU;
}

static id<A2DPEncoder> MakeEncoderAtMTU(CodecID codecID, double rate, NSString *deviceKey, uint16_t mtu, NSString **error) {
    A2DPCodec *codec = [A2DPCodec codecWithID:codecID];
    if (!codec) {
        *error = [NSString stringWithFormat:@"codec %@ is not registered", codecID];
        return nil;
    }
    CodecOptions *options = [CodecOptions new];
    options.deviceAddress = deviceKey;  // keeps each scenario's adaptive bitrate backoff state apart
    CodecConfiguration *configuration = [codec configurationForCapability:codec.fullCapabilityElement sampleRate:rate options:options];
    if (!configuration) {
        *error = [NSString stringWithFormat:@"no %@ configuration at %.0f Hz", codecID, rate];
        return nil;
    }
    return [codec encoderForConfiguration:configuration outMTU:mtu options:options error:error];
}

static id<A2DPEncoder> MakeEncoder(CodecID codecID, double rate, NSString *deviceKey, NSString **error) {
    return MakeEncoderAtMTU(codecID, rate, deviceKey, kOutMTU, error);
}

#pragma mark - Scenarios

// A scenario run disturbed by a scheduling stall of the test machine longer than its stallLimitMs is run again (up to
// kMaxAttempts times)
static const int kMaxAttempts = 3;

@interface Scenario : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) CodecID codec;
@property (nonatomic) double rate;
@property (nonatomic) size_t chunk;  // 0: file playback (ToneSource) instead of live capture
@property (nonatomic) double seconds;
@property (nonatomic, copy) NSArray<NSArray<NSNumber *> *> *link;  // [at seconds, kbps], first at 0
@property (nonatomic) double stallLimitMs;  // default 12 ms: enough to move the gap and depth checks of a healthy link
// Live capture on the virtual device path (SignalingCaptureSource): MediaStreamer's event-driven media thread. silentFetch:
// the fetch never calls dataHandler, so only the pacing budget and the idle limit wake the thread. countWakeups alone: the
// same counting on the 2 ms grid, for comparison
@property (nonatomic) BOOL eventDriven;
@property (nonatomic) BOOL silentFetch;
@property (nonatomic) BOOL countWakeups;
// Bluetooth LE coexistence: LinkReader holes and stallFraction, and the encoder at the engine's 2-DH3 cap (shortPackets)
@property (nonatomic, copy) NSArray<NSArray<NSNumber *> *> *holes;
@property (nonatomic) double stallFraction;
@property (nonatomic) BOOL shortPackets;
@property (nonatomic) int attempt;
@property (nonatomic, copy) NSArray<NSString *> *history;  // why earlier attempts were discarded
@property (nonatomic, copy) void (^verify)(Scenario *scenario);  // the checks to run on the results
// Results
@property (nonatomic) double stallMs;  // longest scheduling stall seen while it ran (StallWatch, producer lateness)
@property (nonatomic, readonly) BOOL disturbed;
@property (nonatomic, copy) NSString *setupError;
@property (nonatomic) double startKbps;
@property (nonatomic) double finalKbps;
@property (nonatomic, copy) NSArray<NSArray<NSNumber *> *> *transitions;
@property (nonatomic, copy) NSArray<NSArray<NSNumber *> *> *depths;
@property (nonatomic) uint64_t depthReports;
@property (nonatomic) NSUInteger maxDepth;
@property (nonatomic) double maxGapMs;
@property (nonatomic) double p99GapMs;
@property (nonatomic) unsigned long long packets;
@property (nonatomic) unsigned long long blocked;
@property (nonatomic) double audioSeconds;  // encoded (taken from the source)
@property (nonatomic) double behindSeconds;  // live capture: captured but not yet encoded when the stream was paused
@property (nonatomic) double elapsed;
@property (nonatomic) uint64_t captureDropped;
@property (nonatomic) size_t chunkEstimate;
@property (nonatomic) double finishedAt;  // file playback: when finishedHandler ran (-1 never)
@property (nonatomic) double wakeupsPerSecond;  // media thread wakeups (SignalingCaptureSource) per second
@property (nonatomic) double emptyWakeupsPerSecond;  // of which nothing was read from the source
@property (nonatomic) BOOL handlerInstalled;  // event driven: dataHandler set once the streamer started
@property (nonatomic) BOOL handlerRemoved;  // event driven: dataHandler cleared once the streamer paused
@property (nonatomic, copy) NSData *timeline;  // EncodeSample per encode call
@property (nonatomic, copy) NSString *encoderFailure;
@property (nonatomic) uint16_t encoderMTU;
@property (nonatomic) size_t maxPacketBytes;  // largest packet the link carried
@property (nonatomic) MediaStreamerBlockStats blockStats;
// Checks
@property (nonatomic, readonly) NSMutableArray<NSString *> *lines;
@property (nonatomic) int failures;
@end

@implementation Scenario {
    // Set by the streamer's handlers on the main queue, read by the scenario thread
    _Atomic double _failedAtTime;
    _Atomic double _finishedAtTime;
    NSString *_failureReason;  // guarded by @synchronized (self)
}

- (instancetype)init {
    if ((self = [super init])) {
        _lines = [NSMutableArray array];
        _finishedAt = -1;
        _attempt = 1;
        _history = @[];
        _stallLimitMs = 12;
    }
    return self;
}

- (BOOL)disturbed {
    return _stallMs > _stallLimitMs;
}

// The same scenario, to be run again after this attempt was disturbed
- (Scenario *)retry {
    Scenario *scenario = [Scenario capture:_name codec:_codec rate:_rate chunk:_chunk seconds:_seconds link:_link];
    scenario.attempt = _attempt + 1;
    scenario.verify = _verify;
    scenario.stallLimitMs = _stallLimitMs;
    scenario.eventDriven = _eventDriven;
    scenario.silentFetch = _silentFetch;
    scenario.countWakeups = _countWakeups;
    scenario.holes = _holes;
    scenario.stallFraction = _stallFraction;
    scenario.shortPackets = _shortPackets;
    scenario.history = [_history arrayByAddingObject:[NSString stringWithFormat:@"attempt %d discarded: the test machine stalled timers for %.0f ms",
                                                      _attempt, _stallMs]];
    return scenario;
}

+ (instancetype)capture:(NSString *)name codec:(CodecID)codec rate:(double)rate chunk:(size_t)chunk seconds:(double)seconds
                   link:(NSArray<NSArray<NSNumber *> *> *)link {
    Scenario *scenario = [Scenario new];
    scenario.name = name;
    scenario.codec = codec;
    scenario.rate = rate;
    scenario.chunk = chunk;
    scenario.seconds = seconds;
    scenario.link = link;
    return scenario;
}

- (void)check:(BOOL)condition format:(NSString *)format, ... NS_FORMAT_FUNCTION(2, 3) {
    va_list args;
    va_start(args, format);
    NSString *text = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [_lines addObject:[NSString stringWithFormat:@"  [%@] %@", condition ? @"PASS" : @"FAIL", text]];
    if (!condition) _failures++;
}

- (void)note:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2) {
    va_list args;
    va_start(args, format);
    [_lines addObject:[@"         " stringByAppendingString:[[NSString alloc] initWithFormat:format arguments:args]]];
    va_end(args);
}

// Bitrate changes in [from, to) seconds
- (NSArray<NSArray<NSNumber *> *> *)transitionsFrom:(double)from to:(double)to {
    NSMutableArray *result = [NSMutableArray array];
    for (NSArray<NSNumber *> *t in _transitions) {
        if (t[0].doubleValue >= from && t[0].doubleValue < to) [result addObject:t];
    }
    return result;
}

- (NSUInteger)dropsFrom:(double)from to:(double)to {
    NSUInteger drops = 0;
    for (NSArray<NSNumber *> *t in [self transitionsFrom:from to:to]) drops += t[2].doubleValue < t[1].doubleValue;
    return drops;
}

// The bitrate over time as segments [start, end) at a constant kbps; the last one runs to the end of the scenario
- (void)eachSegment:(void (^)(double start, double end, double kbps, BOOL *stop))block {
    double start = 0, kbps = _startKbps;
    BOOL stop = NO;
    for (NSArray<NSNumber *> *t in _transitions) {
        block(start, t[0].doubleValue, kbps, &stop);
        if (stop) return;
        start = t[0].doubleValue;
        kbps = t[2].doubleValue;
    }
    block(start, INFINITY, kbps, &stop);
}

// First time at or after from that the bitrate is within [low, high]; -1 if never
- (double)firstTimeFrom:(double)from kbpsAtLeast:(double)low atMost:(double)high {
    __block double found = -1;
    [self eachSegment:^(double start, double end, double kbps, BOOL *stop) {
        if (end > from && kbps >= low && kbps <= high) {
            found = MAX(start, from);
            *stop = YES;
        }
    }];
    return found;
}

// Lowest bitrate in [from, to)
- (double)minKbpsFrom:(double)from to:(double)to {
    __block double lowest = INFINITY;
    [self eachSegment:^(double start, double end, double kbps, BOOL *stop) {
        if (end > from && start < to) lowest = MIN(lowest, kbps);
    }];
    return lowest;
}

- (NSUInteger)depthsFrom:(double)from to:(double)to atLeast:(NSUInteger)minimum firstAt:(double *)first {
    NSUInteger count = 0;
    if (first) *first = -1;
    for (NSArray<NSNumber *> *d in _depths) {
        double at = d[0].doubleValue;
        if (at < from || at >= to || d[1].unsignedIntegerValue < minimum) continue;
        if (first && *first < 0) *first = at;
        count++;
    }
    return count;
}

- (const EncodeSample *)samples:(size_t *)count {
    *count = _timeline.length / sizeof(EncodeSample);
    return _timeline.bytes;
}

// Highest rate (multiple of real time) at which PCM was taken from the source over any window of the given length that
// starts in [from, to)
- (double)maxEncodeRateFrom:(double)from to:(double)to window:(double)window {
    size_t count;
    const EncodeSample *samples = [self samples:&count];
    double highest = 0;
    size_t end = 0;
    for (size_t start = 0; start < count; start++) {
        if (samples[start].seconds < from) continue;
        if (samples[start].seconds >= to) break;
        if (end < start) end = start;
        while (end + 1 < count && samples[end + 1].seconds <= samples[start].seconds + window) end++;
        // A window must be covered by samples to the end, or the rate would be over a shorter stretch
        if (end + 1 >= count) break;
        double frames = (double)(samples[end].encodedFrames - samples[start].encodedFrames);
        highest = MAX(highest, frames / (window * _rate));
    }
    return highest;
}

// Average rate (multiple of real time) at which PCM was taken from the source between the first and the last encode call
// in [from, to]; 0 if there are fewer than two
- (double)encodeRateFrom:(double)from to:(double)to {
    size_t count;
    const EncodeSample *samples = [self samples:&count];
    const EncodeSample *first = NULL, *last = NULL;
    for (size_t i = 0; i < count && samples[i].seconds <= to; i++) {
        if (samples[i].seconds < from) continue;
        if (!first) first = &samples[i];
        last = &samples[i];
    }
    if (!first || last->seconds <= first->seconds) return 0;
    return (double)(last->encodedFrames - first->encodedFrames) / ((last->seconds - first->seconds) * _rate);
}

// Live capture queued in the source at the first encode call at or after the given time (-1 if none). Nothing is encoded
// while the link holds the stream back, so this is the backlog the link finds when it takes packets again
- (double)queuedSecondsFrom:(double)from {
    size_t count;
    const EncodeSample *samples = [self samples:&count];
    for (size_t i = 0; i < count; i++) {
        if (samples[i].seconds >= from) return (double)samples[i].queuedFrames / _rate;
    }
    return -1;
}

// Most live capture queued at any encode call in [from, to)
- (double)maxQueuedSecondsFrom:(double)from to:(double)to {
    size_t count;
    const EncodeSample *samples = [self samples:&count];
    int64_t most = 0;
    for (size_t i = 0; i < count && samples[i].seconds < to; i++) {
        if (samples[i].seconds >= from) most = MAX(most, samples[i].queuedFrames);
    }
    return (double)most / _rate;
}

// When the backlog is gone: the first encode call in [from, to) from which on, for the next 0.5 s, the queue never holds
// more than this. The queue is a sawtooth (a chunk arrives, is encoded away, the next one arrives), so a single sample
// under the limit just before a chunk arrives does not show the backlog is gone. -1 if never
- (double)drainedFrom:(double)from to:(double)to queuedAtMost:(double)seconds {
    static const double kSettleSeconds = 0.5;
    size_t count;
    const EncodeSample *samples = [self samples:&count];
    int64_t limit = (int64_t)(seconds * _rate);
    for (size_t i = 0; i < count && samples[i].seconds < to; i++) {
        if (samples[i].seconds < from) continue;
        size_t j = i;
        while (j < count && samples[j].seconds < samples[i].seconds + kSettleSeconds && samples[j].queuedFrames <= limit) j++;
        if (j < count && samples[j].seconds >= samples[i].seconds + kSettleSeconds) return samples[i].seconds;
        i = j;  // samples[j] is over the limit: no start up to it can settle
    }
    return -1;
}

- (NSString *)transitionSummary {
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithObject:[NSString stringWithFormat:@"%.0f", _startKbps]];
    for (NSArray<NSNumber *> *t in _transitions) [parts addObject:[NSString stringWithFormat:@"%.0f@%.2fs", t[2].doubleValue, t[0].doubleValue]];
    return [parts componentsJoinedByString:@" → "];
}

- (void)run {
    int fds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        self.setupError = [NSString stringWithFormat:@"socketpair failed: errno %d", errno];
        return;
    }
    NSString *error = nil;
    // A fresh adaptive bitrate backoff state for every attempt (it is kept per key across encoders)
    NSString *key = [NSString stringWithFormat:@"test/%@/%d", _name, _attempt];
    _encoderMTU = _shortPackets ? ShortPacketMTU(_codec, _rate, [CodecOptions new]) : kOutMTU;
    id<A2DPEncoder> inner = MakeEncoderAtMTU(_codec, _rate, key, _encoderMTU, &error);
    if (!inner) {
        self.setupError = error ?: @"no encoder";
        close(fds[0]);
        close(fds[1]);
        return;
    }
    RecordingEncoder *encoder = [[RecordingEncoder alloc] initWithEncoder:inner];
    _startKbps = encoder->_kbps;
    L2CAPSocket *socket = [[L2CAPSocket alloc] initWithFD:fds[0] outMTU:kOutMTU];
    LinkReader *reader = [[LinkReader alloc] initWithFD:fds[1] kbps:_link.firstObject[1].doubleValue];
    reader.holes = _holes;
    reader.stallFraction = _stallFraction;
    [reader start];

    SystemAudioSource *capture = nil;
    BurstProducer *producer = nil;
    uint64_t capturedAtStart = 0;
    id<PCMSource> source;
    if (_chunk > 0) {
        capture = MakeCaptureSourceOfClass(_eventDriven || _countWakeups ? SignalingCaptureSource.class : SystemAudioSource.class, _rate);
        if (!_eventDriven && _countWakeups) ((SignalingCaptureSource *)capture).signals = NO;
        producer = [[BurstProducer alloc] initWithSource:capture rate:_rate chunk:_chunk];
        producer.signalsData = _eventDriven && !_silentFetch;
        [producer start];
        // Capture runs before the stream starts; at START the backlog is dropped (A2DPSource), the chunk estimate kept
        mach_wait_until(mach_absolute_time() + BBSecondsToTicks(0.2));
        [capture dropBacklog];
        source = capture;
        capturedAtStart = capture.capturedFrames;
    } else {
        source = [[ToneSource alloc] initWithRate:_rate seconds:_seconds];
    }
    MediaStreamer *streamer = [[MediaStreamer alloc] initWithSocket:socket rate:_rate source:source encoder:encoder label:_name];
    atomic_store(&_failedAtTime, -1);
    atomic_store(&_finishedAtTime, -1);
    uint64_t origin = mach_absolute_time();
    __weak Scenario *weakSelf = self;
    streamer.failureHandler = ^(NSString *reason) {
        Scenario *strongSelf = weakSelf;
        if (!strongSelf) return;
        @synchronized (strongSelf) { strongSelf->_failureReason = reason; }
        atomic_store(&strongSelf->_failedAtTime, SecondsSince(origin));
    };
    streamer.finishedHandler = ^{
        Scenario *strongSelf = weakSelf;
        if (strongSelf) atomic_store(&strongSelf->_finishedAtTime, SecondsSince(origin));
    };
    encoder->_origin = origin;
    encoder->_capture = capture;
    encoder->_capturedAtStart = capturedAtStart;
    encoder->_droppedAtStart = capture.droppedFrames;
    [reader measureFrom:origin + BBSecondsToTicks(1.5)];
    StallWatch *watch = [StallWatch new];
    [watch start];
    [streamer start];
    _handlerInstalled = capture.dataHandler != nil;
    SignalingCaptureSource *counting = [capture isKindOfClass:SignalingCaptureSource.class] ? (SignalingCaptureSource *)capture : nil;
    uint64_t wakeupsAtStart = counting.wakeups, emptyAtStart = counting.emptyWakeups;

    for (NSArray<NSNumber *> *step in _link) {
        mach_wait_until(origin + BBSecondsToTicks(step[0].doubleValue));
        [reader setKbps:step[1].doubleValue];
    }
    uint64_t end = origin + BBSecondsToTicks(_chunk > 0 ? _seconds : _seconds + 1.5);
    while (mach_absolute_time() < end && atomic_load(&_failedAtTime) < 0 && (_chunk > 0 || atomic_load(&_finishedAtTime) < 0)) {
        mach_wait_until(mach_absolute_time() + BBSecondsToTicks(0.01));
    }
    _elapsed = SecondsSince(origin);
    [watch stop];
    // Read before pausing: frames captured after this and still encoded before the pause only make it look less behind,
    // by at most one chunk
    uint64_t capturedBeforePause = capture.capturedFrames;
    _blockStats = streamer.blockStats;
    if (counting) {
        _wakeupsPerSecond = (double)(counting.wakeups - wakeupsAtStart) / _elapsed;
        _emptyWakeupsPerSecond = (double)(counting.emptyWakeups - emptyAtStart) / _elapsed;
    }
    [streamer pause];
    _handlerRemoved = capture.dataHandler == nil;
    [streamer logTotals];
    [producer stop];
    [reader stop];
    [socket close];
    close(fds[1]);

    _finalKbps = encoder->_kbps;
    _transitions = [encoder->_transitions copy];
    _depths = [encoder->_depths copy];
    _depthReports = encoder->_depthReports;
    _maxDepth = encoder->_maxDepth;
    _timeline = [encoder->_timeline copy];
    _stallMs = MAX(watch.maxStallMs, producer.maxLateMs);
    _maxGapMs = reader.maxGapMs;
    _maxPacketBytes = reader.maxPacketBytes;
    _p99GapMs = reader.p99GapMs;
    _captureDropped = capture.droppedFrames;
    _chunkEstimate = [capture respondsToSelector:@selector(chunkFrames)] ? capture.chunkFrames : 0;
    _finishedAt = atomic_load(&_finishedAtTime);
    if (atomic_load(&_failedAtTime) >= 0) {
        @synchronized (self) { _encoderFailure = _failureReason ?: @"(no reason)"; }
    }
    double loggedSeconds = 0;
    if (!ParseTotals(_name, &_packets, &loggedSeconds, &_blocked)) self.setupError = @"streaming totals line not found in the log";
    _audioSeconds = (double)encoder->_encodedFrames / _rate;
    _behindSeconds = capture ? ((double)(capturedBeforePause - capturedAtStart) - (double)encoder->_encodedFrames) / _rate : 0;
}

@end

#pragma mark - Checks

static void CheckCommon(Scenario *s) {
    [s check:s.encoderFailure == nil format:@"no encoder failure%@", s.encoderFailure ? [@": " stringByAppendingString:s.encoderFailure] : @""];
    [s note:@"bitrate: %@", s.transitionSummary];
    [s note:@"%llu packets, %.2f s of audio in %.2f s, buffer full %llu, max depth %lu, link gaps max %.1f ms / p99 %.1f ms, longest timer stall %.1f ms",
        s.packets, s.audioSeconds, s.elapsed, s.blocked, (unsigned long)s.maxDepth, s.maxGapMs, s.p99GapMs, s.stallMs];
    MediaStreamerBlockStats b = s.blockStats;
    [s note:@"blocked writes %llu (partial %llu), blocks >= 50/100/200 ms: %llu/%llu/%llu, longest %.0f ms, SO_SNDBUF %d, SO_SNDLOWAT %d",
        b.blockedWrites, b.partialWrites, b.blocksOver50ms, b.blocksOver100ms, b.blocksOver200ms, b.maxBlockMs, b.sendBufferBytes,
        b.sendLowWaterBytes];
}

// A healthy link: no false congestion, smooth sending, adaptive bitrate climbs to the top tier and stays there
static void CheckHealthy(Scenario *s, double topKbps) {
    CheckCommon(s);
    double chunkSeconds = (double)s.chunk / s.rate;
    [s check:s.chunkEstimate == s.chunk format:@"chunk estimate %zu frames == %zu", s.chunkEstimate, s.chunk];
    double reached = [s firstTimeFrom:0 kbpsAtLeast:topKbps atMost:topKbps];
    [s check:reached >= 0 && reached <= 5.0 format:@"reached %.0f kbps within 5 s (at %.2f s)", topKbps, reached];
    [s check:s.finalKbps == topKbps format:@"final bitrate %.0f == %.0f kbps", s.finalKbps, topKbps];
    [s check:[s dropsFrom:0 to:INFINITY] == 0 format:@"no bitrate drop (drops: %lu)", (unsigned long)[s dropsFrom:0 to:INFINITY]];
    // Adaptive bitrate samples the queue on every 2 ms pump (wall clock), not just before an encode when nothing is pending,
    // so a packet waiting a moment for the one-packet send buffer can read as depth 1-2 on a healthy link. LDAC hands 1-2
    // to its ABR as 0 (ldac_a2dp.h deadband) and BitrateAdapter steps down only at 3. What must not appear is a depth that
    // steps down, and the 1-2 readings must stay rare (pacing keeps the pipeline nearly empty)
    NSUInteger highDepths = [s depthsFrom:0 to:INFINITY atLeast:3 firstAt:NULL];
    [s check:highDepths == 0 && s.depthReports > 0 && s.depths.count <= s.depthReports / 100
      format:@"no queue depth >= 3, depth 1-2 in <= 1%% of reports (%lu >= 3, %lu non-zero of %llu reports, max %lu)",
      (unsigned long)highDepths, (unsigned long)s.depths.count, s.depthReports, (unsigned long)s.maxDepth];
    // Paced, the longest gap is about 5% of a chunk (sent 1.05x real time) plus 2.25 packets (one-packet burst cap and a
    // partly filled packet waiting for the next chunk) plus a 2 ms timer tick: about 21 ms for 2400 frames, 23 ms for 4096
    // at 660 kbps. Unpaced it is the chunk minus the time to drain it: 41 ms for 2400 frames, 72 ms for 4096 (p99 39 / 71 ms)
    [s check:s.p99GapMs > 0 && s.p99GapMs < 22 && s.maxGapMs < 35
      format:@"gaps between packets at the link: p99 %.1f ms < 22 ms, max %.1f ms < 35 ms (chunk %.1f ms)", s.p99GapMs, s.maxGapMs, chunkSeconds * 1000];
    unsigned long long allowedBlocked = MAX(5ULL, s.packets / 50);
    [s check:s.blocked <= allowedBlocked format:@"buffer full %llu <= %llu (2%% of packets)", s.blocked, allowedBlocked];
    [s check:s.captureDropped == 0 format:@"no capture frames dropped (%llu)", s.captureDropped];
    // Pacing keeps up with capture: what is not encoded yet at the end is at most about one chunk
    [s check:s.behindSeconds <= chunkSeconds + 0.03 format:@"encoding keeps up with capture (behind %.0f ms <= %.0f ms)",
        s.behindSeconds * 1000, (chunkSeconds + 0.03) * 1000];
}

// The event-driven media thread (virtual device): it took that path, and it wakes only when there is something to do. Paced,
// that is about once per encode call the budget lets out (LDAC at 48 kHz: 128 frames, about 375 a second) or when new sound
// arrives; the empty wakeups the 2 ms grid has (see ldac-48k-960-grid) are what goes away
static void CheckEventDriven(Scenario *s, double maxEmptyPerSecond) {
    [s check:s.handlerInstalled && s.handlerRemoved format:@"dataHandler installed at start (%s) and removed at pause (%s)",
        s.handlerInstalled ? "yes" : "no", s.handlerRemoved ? "yes" : "no"];
    [s check:s.wakeupsPerSecond > 0 && s.emptyWakeupsPerSecond < maxEmptyPerSecond
      format:@"empty media thread wakeups %.0f/s < %.0f/s (%.0f wakeups/s in all)", s.emptyWakeupsPerSecond, maxEmptyPerSecond,
      s.wakeupsPerSecond];
}

// The fetch never announces new sound: the media thread wakes on the pacing budget and the 50 ms idle limit only, so sound
// goes out up to 50 ms late but nothing is lost and nothing stalls
static void CheckSilentFetch(Scenario *s) {
    CheckCommon(s);
    double chunkSeconds = (double)s.chunk / s.rate;
    [s check:s.handlerInstalled format:@"dataHandler installed at start"];
    [s check:s.captureDropped == 0 format:@"no capture frames dropped (%llu)", s.captureDropped];
    [s check:s.maxGapMs < 70 format:@"gaps between packets at the link: max %.1f ms < 70 ms (idle limit 50 ms)", s.maxGapMs];
    [s check:s.behindSeconds <= chunkSeconds + 0.08 format:@"encoding keeps up with capture (behind %.0f ms <= %.0f ms)",
        s.behindSeconds * 1000, (chunkSeconds + 0.08) * 1000];
    [s check:s.audioSeconds >= s.elapsed - 0.3 format:@"%.2f s of audio sent in %.2f s", s.audioSeconds, s.elapsed];
}

static void CheckCongestion(Scenario *s, double congestAt, double releaseAt, double lowKbps, double recoverKbps) {
    CheckCommon(s);
    [s check:[s dropsFrom:0 to:congestAt] == 0 format:@"no bitrate drop before congestion"];
    NSUInteger healthyDepths = [s depthsFrom:0 to:congestAt atLeast:3 firstAt:NULL];
    [s check:healthyDepths == 0 format:@"no queue depth >= 3 before congestion (%lu)", (unsigned long)healthyDepths];
    double firstDepth3 = -1, firstDepth6 = -1;
    [s depthsFrom:congestAt to:releaseAt atLeast:3 firstAt:&firstDepth3];
    [s depthsFrom:congestAt to:releaseAt atLeast:6 firstAt:&firstDepth6];
    [s check:firstDepth3 >= 0 && firstDepth3 - congestAt <= 1.0
      format:@"congestion shows as depth >= 3 within 1 s (after %.2f s; depth >= 6 after %.2f s)", firstDepth3 - congestAt, firstDepth6 - congestAt];
    double low = [s minKbpsFrom:congestAt to:releaseAt];
    double lowAt = [s firstTimeFrom:congestAt kbpsAtLeast:0 atMost:lowKbps];
    [s check:low <= lowKbps && lowAt >= 0 && lowAt - congestAt <= 2.0
      format:@"stepped down to %.0f <= %.0f kbps within 2 s of congestion (after %.2f s)", low, lowKbps, lowAt - congestAt];
    double recovered = [s firstTimeFrom:releaseAt kbpsAtLeast:recoverKbps atMost:INFINITY];
    [s check:recovered >= 0 && s.finalKbps >= recoverKbps
      format:@"climbed back to >= %.0f kbps after the link recovered (after %.2f s, final %.0f)", recoverKbps, recovered - releaseAt, s.finalKbps];
}

// The link carries nothing for a moment and then comes back with plenty of room: the backlog built up meanwhile (below the
// overflow limit, so nothing is dropped) must go out only a little faster than real time, never in a burst that would
// overflow the headphones' jitter buffer (about 170 ms on a WH-1000XM4), and still drain completely
static void CheckCatchUp(Scenario *s, double holdAt, double releaseAt) {
    CheckCommon(s);
    double chunkSeconds = (double)s.chunk / s.rate;
    [s check:[s dropsFrom:0 to:holdAt] == 0 format:@"no bitrate drop before the link stalled"];
    double backlog = [s queuedSecondsFrom:releaseAt];
    [s check:backlog >= 0.25 && backlog <= 0.37 format:@"%.0f ms queued when the link came back (250-370 ms)", backlog * 1000];
    [s check:s.captureDropped == 0 format:@"the backlog stayed under the overflow limit, nothing dropped (%llu)", s.captureDropped];
    double drainLimit = chunkSeconds + 0.03;
    double drained = [s drainedFrom:releaseAt to:INFINITY queuedAtMost:drainLimit];
    // At 1.15x a backlog shrinks by 0.15 s per second: 250-370 ms down to one chunk takes 1.3-2.1 s (at 2x it took 0.3 s)
    [s check:drained >= 0 && drained - releaseAt >= 1.0 && drained - releaseAt <= 3.0
      format:@"backlog drained to <= %.0f ms in 1-3 s (after %.2f s)", drainLimit * 1000, drained - releaseAt];
    double recoveryEnd = drained >= 0 ? drained : releaseAt + 3.0;
    double peak = [s maxEncodeRateFrom:releaseAt to:recoveryEnd window:0.2];
    double average = [s encodeRateFrom:releaseAt to:recoveryEnd];
    // Paced at 1.15x with a burst of at most 1.25 packets (at most 960 frames at 48 kHz, 0.1x over 200 ms): at most about
    // 1.25x. The link takes 3 Mbps here, so without the cap the backlog would go out at whatever pacing allows
    [s check:peak < 1.5 format:@"no 200 ms of the recovery is sent at >= 1.5x real time (peak %.2fx)", peak];
    [s check:average > 1.08 && average < 1.22 format:@"recovery is sent at about 1.15x real time (average %.2fx)", average];
    [s check:s.behindSeconds <= chunkSeconds + 0.03 format:@"encoding caught up with capture by the end (behind %.0f ms <= %.0f ms)",
        s.behindSeconds * 1000, (chunkSeconds + 0.03) * 1000];
    // MediaStreamer's block buckets (diagnostics): the 0.3 s stall is one write blocked for 200 ms or more, and the send buffer
    // sizes read back
    MediaStreamerBlockStats b = s.blockStats;
    [s check:b.blocksOver200ms >= 1 && b.maxBlockMs >= 200 && b.maxBlockMs <= (releaseAt - holdAt) * 1000 + 50
      format:@"the stall counted as a blocked write >= 200 ms (%llu, longest %.0f ms)", b.blocksOver200ms, b.maxBlockMs];
    [s check:b.sendBufferBytes > 0 && b.sendLowWaterBytes > 0 format:@"send buffer read back: SO_SNDBUF %d, SO_SNDLOWAT %d",
        b.sendBufferBytes, b.sendLowWaterBytes];
}

// The link is throttled to about what it carries while AirDrop scans (about 600 kbps): LDAC ABR steps down to a tier that
// fits (<= 492 kbps), and the backlog left from the congestion drains at catch-up pace (492 kbps * 1.15 = 566 kbps) without
// congesting the link again: no further step down, no new backlog, nothing dropped
static void CheckThrottled(Scenario *s, double throttleAt, double releaseAt) {
    CheckCommon(s);
    double chunkSeconds = (double)s.chunk / s.rate;
    [s check:[s dropsFrom:0 to:throttleAt] == 0 format:@"no bitrate drop before the throttle"];
    double lowAt = [s firstTimeFrom:throttleAt kbpsAtLeast:0 atMost:492];
    [s check:lowAt >= 0 && lowAt - throttleAt <= 2.0 format:@"stepped down to <= 492 kbps within 2 s of the throttle (after %.2f s)",
        lowAt - throttleAt];
    if (lowAt < 0) return;
    double drainLimit = chunkSeconds + 0.03;
    double drained = [s drainedFrom:lowAt to:releaseAt queuedAtMost:drainLimit];
    [s check:drained >= 0 && drained - lowAt <= 3.0
      format:@"backlog drained to <= %.0f ms within 3 s of stepping down (after %.2f s; %.0f ms queued at the step-down)",
      drainLimit * 1000, drained - lowAt, [s queuedSecondsFrom:lowAt] * 1000];
    [s check:s.captureDropped == 0 format:@"no capture frames dropped (%llu)", s.captureDropped];
    if (drained < 0) return;
    // From the drain until the throttle lifts
    double highest = 0;
    for (NSArray<NSNumber *> *t in [s transitionsFrom:drained to:releaseAt]) highest = MAX(highest, t[2].doubleValue);
    [s check:[s dropsFrom:drained to:releaseAt] == 0 && highest <= 492
      format:@"no further bitrate change down, and none above 492 kbps, while throttled (%lu drops, highest %.0f)",
      (unsigned long)[s dropsFrom:drained to:releaseAt], highest];
    double requeued = [s maxQueuedSecondsFrom:drained to:releaseAt];
    [s check:requeued <= chunkSeconds + 0.08 format:@"no backlog builds up again (max %.0f ms queued <= %.0f ms)",
        requeued * 1000, (chunkSeconds + 0.08) * 1000];
    NSUInteger depths = [s depthsFrom:drained to:releaseAt atLeast:6 firstAt:NULL];
    [s check:depths == 0 format:@"no queue depth >= 6 after the drain while throttled (%lu)", (unsigned long)depths];
}

// The link stops carrying anything (0 kbps) and stays stopped: the socket fills, a packet waits for the send buffer and
// nothing more is encoded (writes are refused with EAGAIN). Adaptive bitrate must keep stepping down on the wall clock with
// no encode call running; when it only advanced per encode (as before), it froze exactly while the link was congested
static void CheckBlocked(Scenario *s, double blockAt, NSUInteger minSilentDrops, double lowKbps) {
    CheckCommon(s);
    [s check:[s dropsFrom:0 to:blockAt] == 0 format:@"no bitrate drop before the link stopped"];
    size_t count;
    const EncodeSample *samples = [s samples:&count];
    double lastEncode = count ? samples[count - 1].seconds : -1;
    [s check:count > 0 && lastEncode - blockAt <= 0.2 format:@"encoding stopped within 0.2 s of the link stopping (last encode call at %+.3f s)",
        lastEncode - blockAt];
    [s check:s.blocked > 0 format:@"writes were refused while the link was stopped (buffer full %llu)", s.blocked];
    NSUInteger silentDrops = 0;
    for (NSArray<NSNumber *> *t in [s transitionsFrom:blockAt to:INFINITY]) {
        silentDrops += t[0].doubleValue > lastEncode && t[2].doubleValue < t[1].doubleValue;
    }
    [s check:silentDrops >= minSilentDrops format:@"stepped down %lu times after the last encode call, with nothing encoded (>= %lu)",
        (unsigned long)silentDrops, (unsigned long)minSilentDrops];
    double lowAt = [s firstTimeFrom:blockAt kbpsAtLeast:0 atMost:lowKbps];
    [s check:lowAt >= 0 && lowAt - blockAt <= 1.0 format:@"stepped down to <= %.0f kbps within 1 s of the link stopping (after %.2f s)",
        lowKbps, lowAt - blockAt];
}

// Bluetooth LE HID on the radio (GitHub issue #18), with slow recovery on as the engine turns it on with a Bluetooth LE pointer
// connected: periodic connection events the link cannot use (LinkReader holes) and, for AAC, head-of-line retransmissions.
// The stream must keep going: no capture dropped, encoding keeping up, packets within the encoder's MTU (the 2-DH3 cap for
// SBC), and no bitrate drop when the remaining airtime still carries the tier
static void CheckCoexistence(Scenario *s, uint16_t expectedMTU, BOOL expectNoDrop) {
    CheckCommon(s);
    double chunkSeconds = (double)s.chunk / s.rate;
    [s check:s.encoderMTU == expectedMTU && s.maxPacketBytes > 0 && s.maxPacketBytes <= s.encoderMTU
      format:@"encoder MTU %u == %u, largest packet on the link %zu B <= %u B", s.encoderMTU, expectedMTU, s.maxPacketBytes, s.encoderMTU];
    [s check:s.captureDropped == 0 format:@"no capture frames dropped (%llu)", s.captureDropped];
    [s check:s.behindSeconds <= chunkSeconds + 0.03 format:@"encoding keeps up with capture (behind %.0f ms <= %.0f ms)",
        s.behindSeconds * 1000, (chunkSeconds + 0.03) * 1000];
    if (expectNoDrop) {
        NSUInteger drops = [s dropsFrom:0 to:INFINITY];
        NSUInteger highDepths = [s depthsFrom:0 to:INFINITY atLeast:3 firstAt:NULL];
        [s check:drops == 0 && highDepths == 0 format:@"no bitrate drop, no queue depth >= 3 (%lu drops, %lu >= 3)", (unsigned long)drops,
            (unsigned long)highDepths];
    }
    [s check:s.blockStats.blocksOver100ms == 0 format:@"no write blocked for 100 ms or more (%llu, longest %.0f ms)",
        s.blockStats.blocksOver100ms, s.blockStats.maxBlockMs];
}

// Intermittent load (GitHub issue #18): the link carries 1500 kbps for 4 s, then only 400 kbps for 1 s, repeatedly. With slow recovery LDAC ABR steps down at the first burst and then stays put: a step-up needs 15 s of
// empty queue, so it does not climb in every pause and drop again in every burst
static void CheckIntermittent(Scenario *s, double firstBurstAt, NSUInteger maxUps) {
    CheckCommon(s);
    [s check:[s dropsFrom:0 to:firstBurstAt] == 0 format:@"no bitrate drop before the first burst"];
    double lowAt = [s firstTimeFrom:firstBurstAt kbpsAtLeast:0 atMost:s.startKbps - 1];
    [s check:lowAt >= 0 && lowAt - firstBurstAt <= 2.0 format:@"stepped down within 2 s of the first burst (after %.2f s)", lowAt - firstBurstAt];
    NSUInteger ups = 0, drops = 0;
    for (NSArray<NSNumber *> *t in [s transitionsFrom:firstBurstAt to:INFINITY]) {
        ups += t[2].doubleValue > t[1].doubleValue;
        drops += t[2].doubleValue < t[1].doubleValue;
    }
    [s check:ups <= maxUps format:@"no bouncing: %lu step-ups (<= %lu) and %lu drops from the first burst on", (unsigned long)ups,
        (unsigned long)maxUps, (unsigned long)drops];
    [s check:s.captureDropped == 0 format:@"no capture frames dropped (%llu)", s.captureDropped];
}

// Checks of the unit tests below; each counts its failures in a local `failures`
#define EXPECT(condition, ...) do { BOOL ok_ = (condition); failures += !ok_; \
    printf("  [%s] %s\n", ok_ ? "PASS" : "FAIL", [NSString stringWithFormat:__VA_ARGS__].UTF8String); } while (0)

// SystemAudioSource chunkFrames: convergence, clamping, falling back, window reset on rate change, kept across dropBacklog
static int TestChunkEstimator(void) {
    int failures = 0;
    printf("chunk-estimator\n");
    float *samples = calloc(16384 * 2, sizeof(float));
    SystemAudioSource *source = MakeCaptureSource(48000);
    void (^feed)(UInt32, int) = ^(UInt32 frames, int count) {
        for (int i = 0; i < count; i++) [source receiveChunk:samples frames:frames rate:48000];
        [source dropBacklog];  // keep the ring from overflowing; does not touch the estimate
    };
    EXPECT(source.chunkFrames == 0, @"unknown before any chunk (%zu)", source.chunkFrames);
    feed(0, 3);
    EXPECT(source.chunkFrames == 0, @"empty chunks are not counted (%zu)", source.chunkFrames);
    feed(2400, 1);
    EXPECT(source.chunkFrames == 2400, @"first chunk sets the estimate (%zu)", source.chunkFrames);
    feed(2400, 20);
    EXPECT(source.chunkFrames == 2400, @"converges on 2400 (%zu)", source.chunkFrames);
    feed(16384, 1);
    EXPECT(source.chunkFrames == 2400, @"one 16384-frame outlier does not move it (%zu)", source.chunkFrames);
    feed(16384, 5);
    EXPECT(source.chunkFrames == 4800, @"a run of 16384-frame chunks is clamped to 100 ms = 4800 (%zu)", source.chunkFrames);
    size_t before = source.chunkFrames;
    [source dropBacklog];
    EXPECT(source.chunkFrames == before, @"dropBacklog keeps the estimate (%zu)", source.chunkFrames);
    feed(4096, 16);
    EXPECT(source.chunkFrames == 4096, @"converges on 4096 (%zu)", source.chunkFrames);
    feed(512, 3);
    EXPECT(source.chunkFrames == 4096, @"three 512-frame chunks among 4096 keep 4096 (75th percentile) (%zu)", source.chunkFrames);
    int fed = 3;
    while (source.chunkFrames != 512 && fed < 32) {
        feed(512, 1);
        fed++;
    }
    EXPECT(source.chunkFrames == 512 && fed <= 16, @"switching 4096 → 512 falls back to 512 within 16 chunks (after %d)", fed);
    feed(4096, 16);
    [source chunkRateChanged:48000];
    EXPECT(source.chunkFrames == 4096, @"rate change keeps the published estimate until the next chunk (%zu)", source.chunkFrames);
    feed(512, 1);
    EXPECT(source.chunkFrames == 512, @"rate change restarts the window: the next chunk alone sets it (%zu)", source.chunkFrames);
    SystemAudioSource *source96 = MakeCaptureSource(96000);
    for (int i = 0; i < 16; i++) [source96 receiveChunk:samples frames:16384 rate:96000];
    EXPECT(source96.chunkFrames == 9600, @"at 96 kHz the clamp is 9600 frames (%zu)", source96.chunkFrames);
    free(samples);
    return failures;
}

// SystemAudioSource availableFrames: once the queue goes over kMaxQueueSeconds (400 ms) it keeps kOverflowKeepSeconds
// (100 ms), not half the limit (200 ms), and a queue at the limit is left alone
static int TestOverflowTrim(void) {
    int failures = 0;
    printf("overflow-trim\n");
    float *samples = calloc(4800 * 2, sizeof(float));
    for (int i = 0; i < 2; i++) {
        double rate = i == 0 ? 48000 : 96000;
        UInt32 chunk = (UInt32)(rate * 0.05);
        size_t limit = (size_t)(rate * 0.40), keep = (size_t)(rate * 0.10);
        SystemAudioSource *source = MakeCaptureSource(rate);
        for (int n = 0; n < 8; n++) [source receiveChunk:samples frames:chunk rate:rate];
        size_t atLimit = source.availableFrames;
        EXPECT(atLimit == limit && source.droppedFrames == 0, @"%.0f kHz: a queue of exactly 400 ms is kept (%zu frames, %llu dropped)",
               rate / 1000, atLimit, source.droppedFrames);
        for (int n = 0; n < 2; n++) [source receiveChunk:samples frames:chunk rate:rate];
        size_t trimmed = source.availableFrames;
        EXPECT(trimmed == keep && source.droppedFrames == limit + 2 * chunk - keep,
               @"%.0f kHz: 500 ms queued is trimmed to 100 ms = %zu frames (%zu kept, %llu dropped)", rate / 1000, keep, trimmed,
               source.droppedFrames);
        EXPECT(source.availableFrames == keep, @"%.0f kHz: what was kept is not trimmed again (%zu)", rate / 1000, source.availableFrames);
    }
    free(samples);
    return failures;
}

// SystemAudioSource converting the virtual device's rate: a 44.1 kHz chunk upsampled to 96 kHz comes out of RateConverter
// in pieces of at most 4096 frames, and still counts as one chunk of its full converted size
static int TestUpsampledChunks(void) {
    int failures = 0;
    printf("upsampled-chunks\n");
    const UInt32 chunk = 2048;  // 46 ms at 44.1 kHz
    const size_t converted = (size_t)llround(chunk * 96000.0 / 44100);  // 4458 frames, under the 9600-frame clamp
    float *samples = calloc(chunk * 2, sizeof(float));
    for (UInt32 i = 0; i < chunk; i++) samples[2 * i] = samples[2 * i + 1] = 0.25f * (float)sin(2 * M_PI * 997 * i / 44100);
    // The premise: the converter really splits such a chunk (its first call may hand out less, it fills its filter)
    RateConverter *converter = [[RateConverter alloc] initWithInputRate:44100 outputRate:96000];
    __block size_t pieces = 0, total = 0, largest = 0;
    for (int n = 0; n < 2; n++) {
        pieces = total = largest = 0;
        [converter convert:samples frames:chunk output:^(const float *output, size_t frames) {
            pieces++;
            total += frames;
            largest = MAX(largest, frames);
        }];
    }
    EXPECT(converter && pieces >= 2 && largest <= 4096 && total > 4096,
           @"RateConverter hands a %u-frame 44.1 kHz chunk out in %zu pieces (largest %zu, %zu frames in all)", chunk, pieces, largest, total);
    SystemAudioSource *source = MakeCaptureSource(96000);
    for (int n = 0; n < 16; n++) {
        [source receiveChunk:samples frames:chunk rate:44100];
        [source dropBacklog];  // keep the ring from overflowing; does not touch the estimate
    }
    EXPECT(source.chunkFrames == converted, @"the estimate is the full converted chunk, %zu frames (%zu)", converted, source.chunkFrames);
    uint64_t captured = source.capturedFrames;
    EXPECT(captured + 4096 >= 16 * converted && captured <= 16 * converted + 16,
           @"the converted frames reach the ring buffer (%llu of %zu)", captured, 16 * converted);
    [source receiveChunk:samples frames:0 rate:44100];
    EXPECT(source.chunkFrames == converted, @"an empty chunk is not counted (%zu)", source.chunkFrames);
    free(samples);
    return failures;
}

// Wall-clock adaptive bitrate (A2DPEncoder tickAdaptiveBitrate:queueDepth:, which the streamer calls on every pump, also
// while the link is blocked): ticks alone step down with no encode call, and once ticked, encoding no longer advances
// adaptive bitrate (no double counting). The depth and tick time leave each encoder mid-ladder: LDAC at 3 steps SQ down
// once and nothing more within 0.1 s at Q0; BitrateAdapter takes no step in its first 0.5 s, then drops two tiers at 6
// and waits 0.5 s. Encoding 2 s at that depth on the old per-encode clock would step down again. Simulated time
static int TestWallClockAbr(void) {
    int failures = 0;
    printf("wall-clock-abr\n");
    const struct { CodecID codec; NSUInteger depth; double seconds; } cases[] = {
        { CodecIDLDAC, 3, 0.1 }, { CodecIDSBC, 6, 0.6 }, { CodecIDAAC, 6, 0.6 }, { CodecIDLHDCV5, 6, 0.6 },
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        NSString *error = nil;
        id<A2DPEncoder> encoder = MakeEncoder(cases[i].codec, 48000, [@"unit/wall-clock/" stringByAppendingString:cases[i].codec], &error);
        if (![encoder respondsToSelector:@selector(tickAdaptiveBitrate:queueDepth:)]) {
            EXPECT(NO, @"%@: encoder implements tickAdaptiveBitrate:queueDepth: (%@)", cases[i].codec, error ?: @"it does not");
            continue;
        }
        double start = encoder.bitrateKbps;
        for (int n = 0; n < (int)lround(cases[i].seconds / 0.002); n++) [encoder tickAdaptiveBitrate:0.002 queueDepth:cases[i].depth];
        double low = encoder.bitrateKbps;
        EXPECT(low < start, @"%@: %.1f s of ticks at depth %lu with no encode call step down (%.0f → %.0f kbps)", cases[i].codec,
               cases[i].seconds, (unsigned long)cases[i].depth, start, low);
        NSMutableData *pcm = [NSMutableData dataWithLength:encoder.framesPerCall * kPCMBytesPerSample];
        size_t calls = (size_t)ceil(2.0 * 48000 / (double)encoder.framesPerCall);
        BOOL encoded = YES;
        for (size_t n = 0; n < calls && encoded; n++) encoded = [encoder encode:pcm.bytes error:&error] != nil;
        EXPECT(encoded && encoder.bitrateKbps == low, @"%@: then 2 s of encoding without ticks leaves it at %.0f kbps (%.0f%@)", cases[i].codec, low,
               encoder.bitrateKbps, encoded ? @"" : [@", encode failed: " stringByAppendingString:error ?: @"?"]);
    }
    return failures;
}

// LDAC ABR deadband (ldac_a2dp.h, BlueCaster #575), driven the way the streamer drives it (2 ms wall-clock ticks), in
// simulated time: a steady depth of 1 or 2 (pacing residue) neither keeps ABR from climbing 660 → 990, nor steps 990
// down (without the deadband a steady 2 fires libldac's 0.5 s average rule), nor keeps it from climbing back after a
// drop; a depth of 3 still steps 990 down at the next 20 ms ABR tick
static int TestLdacDeadband(void) {
    int failures = 0;
    printf("ldac-abr-deadband\n");
    const double dt = 0.002;
    for (NSUInteger residue = 1; residue <= 2; residue++) {
        NSString *error = nil;
        id<A2DPEncoder> encoder = MakeEncoder(CodecIDLDAC, 48000, [NSString stringWithFormat:@"unit/deadband/%lu", (unsigned long)residue], &error);
        if (![encoder respondsToSelector:@selector(tickAdaptiveBitrate:queueDepth:)]) {
            EXPECT(NO, @"LDAC encoder implements tickAdaptiveBitrate:queueDepth: (%@)", error ?: @"it does not");
            continue;
        }
        // Ticks at depth until the bitrate is target or limit seconds pass; returns the seconds taken (-1: never), and
        // lowers *lowest to the lowest bitrate seen
        double (^tickUntil)(NSUInteger, double, double, double *) = ^double(NSUInteger depth, double target, double limit, double *lowest) {
            for (double t = dt; t <= limit + dt / 2; t += dt) {
                [encoder tickAdaptiveBitrate:dt queueDepth:depth];
                *lowest = MIN(*lowest, encoder.bitrateKbps);
                if (encoder.bitrateKbps == target) return t;
            }
            return -1;
        };
        double start = encoder.bitrateKbps, lowest = start;
        double up = tickUntil(residue, 990, 10, &lowest);
        EXPECT(start == 660 && up >= 0 && lowest == 660, @"steady depth %lu: climbs 660 → 990 kbps (after %.1f s, lowest %.0f)",
               (unsigned long)residue, up, lowest);
        lowest = 990;
        tickUntil(residue, -1, 5, &lowest);
        EXPECT(lowest == 990, @"steady depth %lu: holds 990 kbps for 5 s (lowest %.0f)", (unsigned long)residue, lowest);
        lowest = 990;
        double down = tickUntil(3, 660, 1, &lowest);
        EXPECT(down >= 0 && down <= 0.022 + 1e-9, @"depth 3: steps 990 down to 660 kbps at the next ABR tick (after %.0f ms)", down * 1000);
        lowest = 660;
        double back = tickUntil(residue, 990, 40, &lowest);
        EXPECT(back >= 0 && lowest == 660, @"steady depth %lu: climbs back 660 → 990 kbps after the drop (after %.1f s, lowest %.0f)",
               (unsigned long)residue, back, lowest);
    }
    return failures;
}

// LDAC ABR slow recovery (ldac_a2dp_set_slow_recovery, GitHub issue #18), through the ldac_a2dp API in simulated time with
// 2 ms ticks as the streamer drives it. A Bluetooth LE mouse that rests for 13 s and then moves for 1 s (depth 6) bounces the
// normal rules 990 ↔ 660 on every movement; slow recovery steps up at most twice in 300 s. After a single 1 s burst it waits
// 15 s of empty queue before stepping up and is back at 990 within 120 s. A drop 8 s after a step-up (past the normal 3 s,
// inside the slow 12 s) blocks that tier for 120 s, and so does dropping out of the same tier twice within 60 s
static int TestLdacSlowRecovery(void) {
    int failures = 0;
    printf("ldac-abr-slow-recovery\n");
    const double dt = 0.002;
    // A simulated LDAC ABR stream at 48 kHz stereo: ticks, counts tier changes and blocks
    __block ldac_a2dp *codec = NULL;
    __block double now = 0;
    __block int ups = 0, downs = 0, blocks = 0, blockedKbps = 0;
    __block double blockedSeconds = 0, firstUpAfter = -1;
    BOOL (^open)(BOOL) = ^BOOL(BOOL slow) {
        if (codec) ldac_a2dp_close(codec);
        char error[256] = "";
        codec = ldac_a2dp_open(48000, kLdacChannelStereo, kLdacQualityABR, kOutMTU - kRTPHeaderBytes, error, sizeof error);
        now = 0;
        ups = downs = blocks = blockedKbps = 0;
        blockedSeconds = 0;
        if (!codec) {
            printf("  [FAIL] ldac_a2dp_open: %s\n", error);
            return NO;
        }
        ldac_a2dp_set_slow_recovery(codec, slow);
        return YES;
    };
    int (^tick)(int) = ^int(int depth) {
        int before = ldac_a2dp_bitrate_kbps(codec);
        char error[256] = "";
        if (ldac_a2dp_tick_abr(codec, depth, dt, error, sizeof error) < 0) printf("  [FAIL] ldac_a2dp_tick_abr: %s\n", error);
        now += dt;
        int after = ldac_a2dp_bitrate_kbps(codec);
        if (after > before) {
            ups++;
            if (firstUpAfter < 0) firstUpAfter = now;
        }
        if (after < before) downs++;
        int kbps;
        double seconds;
        if (ldac_a2dp_take_abr_block(codec, &kbps, &seconds)) {
            blocks++;
            blockedKbps = kbps;
            blockedSeconds = seconds;
        }
        return after;
    };
    void (^runFor)(int, double) = ^(int depth, double seconds) {
        double end = now + seconds - dt / 2;
        while (now < end) tick(depth);  // tick advances now
    };
    // Ticks at depth until the bitrate is target or limit seconds pass; returns the time (-1: never)
    double (^until)(int, int, double) = ^double(int depth, int target, double limit) {
        double end = now + limit;
        while (now < end) {
            if (tick(depth) == target) return now;
        }
        return -1;
    };
    // Ticks at depth until the bitrate steps down once, then stops
    void (^dropOnce)(int) = ^(int depth) {
        int start = ldac_a2dp_bitrate_kbps(codec);
        for (int i = 0; i < 1000 && tick(depth) >= start; i++) {}
    };

    // Mouse rests 13 s, moves 1 s (depth 6), for 300 s
    int bounceUps[2], bounceDowns[2];
    for (int slow = 0; slow <= 1; slow++) {
        if (!open(slow)) return failures + 1;
        for (int cycle = 0; cycle < 21; cycle++) {
            runFor(0, 13);
            runFor(6, 1);
        }
        bounceUps[slow] = ups;
        bounceDowns[slow] = downs;
    }
    EXPECT(bounceUps[0] >= 10, @"normal rules: rest 13 s / move 1 s bounces (%d step-ups, %d drops in 294 s)", bounceUps[0], bounceDowns[0]);
    EXPECT(bounceUps[1] <= 2 && bounceDowns[1] <= 3, @"slow recovery: the same pattern steps up at most twice (%d step-ups, %d drops in 294 s)",
           bounceUps[1], bounceDowns[1]);

    // One 1 s burst at 20 s, after reaching 990
    double back[2], firstUp[2];
    for (int slow = 0; slow <= 1; slow++) {
        if (!open(slow)) return failures + 1;
        runFor(0, 20);
        runFor(6, 1);
        firstUpAfter = -1;
        back[slow] = until(0, 990, 200);
        firstUp[slow] = firstUpAfter;
    }
    EXPECT(firstUp[1] >= 21 + 15 && back[1] > 0 && back[1] <= 21 + 120,
           @"slow recovery: first step-up 15 s or more after a 1 s burst ends (at %.1f s, burst ended at 21 s), back at 990 kbps "
           @"within 120 s (at %.1f s; normal rules: %.1f s)", firstUp[1], back[1], back[0]);

    // A drop 8 s after stepping up to 990
    int probeBlocks[2], probeKbps[2];
    double probeSeconds[2];
    for (int slow = 0; slow <= 1; slow++) {
        if (!open(slow)) return failures + 1;
        until(0, 990, 60);
        runFor(0, 8);
        dropOnce(3);
        probeBlocks[slow] = blocks;
        probeKbps[slow] = blockedKbps;
        probeSeconds[slow] = blockedSeconds;
    }
    EXPECT(probeBlocks[0] == 0, @"normal rules: a drop 8 s after a step-up does not block the tier (%d blocks)", probeBlocks[0]);
    EXPECT(probeBlocks[1] == 1 && probeKbps[1] == 990 && probeSeconds[1] == 120,
           @"slow recovery: a drop 8 s after a step-up blocks that tier (%d blocks, %d kbps for %.0f s)", probeBlocks[1], probeKbps[1],
           probeSeconds[1]);

    // Dropping out of 990 twice, 13 s after each step-up (past the 12 s window)
    if (open(YES)) {
        until(0, 990, 60);
        runFor(0, 20);
        double firstDrop = now;
        dropOnce(3);
        int firstBlocks = blocks;
        double again = until(0, 990, 80);
        runFor(0, 13);
        double gap = now - firstDrop;
        dropOnce(3);
        EXPECT(firstBlocks == 0 && again > 0 && gap < 60 && blocks == 1 && blockedKbps == 990 && blockedSeconds == 120,
               @"slow recovery: dropping out of 990 kbps twice within 60 s blocks it (first drop %d blocks, back after %.1f s, second "
               @"drop %.1f s after the first: %d blocks, %d kbps for %.0f s)", firstBlocks, again - firstDrop, gap, blocks, blockedKbps,
               blockedSeconds);
        EXPECT(ldac_a2dp_slow_recovery(codec) == 1, @"ldac_a2dp_slow_recovery reports it on");
        ldac_a2dp_set_slow_recovery(codec, 0);
        EXPECT(ldac_a2dp_slow_recovery(codec) == 0, @"and off again");
        // A slow-recovery backoff and block (up to 600 s) do not reach into the normal rules (300 s at most): cut when slow
        // recovery turns off, and when a stored guard is restored
        ldac_abr_guard stored = { 1, 500, 600, 0 }, guard;  // SQ and up blocked
        ldac_a2dp_set_slow_recovery(codec, 1);
        ldac_a2dp_set_abr_guard(codec, &stored);
        ldac_a2dp_get_abr_guard(codec, &guard);
        double slowBackoff = guard.backoff, slowRemaining = guard.remaining;
        ldac_a2dp_set_slow_recovery(codec, 0);
        ldac_a2dp_get_abr_guard(codec, &guard);
        double offBackoff = guard.backoff, offRemaining = guard.remaining;
        ldac_a2dp_set_abr_guard(codec, &stored);
        ldac_a2dp_get_abr_guard(codec, &guard);
        // remaining is (clock + seconds) - clock on the ABR clock: equal to within rounding
        const double eps = 1e-6;
        EXPECT(slowBackoff == 600 && fabs(slowRemaining - 500) < eps && offBackoff == 300 && fabs(offRemaining - 300) < eps &&
               guard.backoff == 300 && fabs(guard.remaining - 300) < eps,
               @"slow recovery backoff / block %.0f / %.0f s (stored 600 / 500) cut to %.0f / %.0f s when it turns off, and a restored "
               @"one to %.0f / %.0f s", slowBackoff, slowRemaining, offBackoff, offRemaining, guard.backoff, guard.remaining);
    } else {
        failures++;
    }
    if (codec) ldac_a2dp_close(codec);
    return failures;
}

// The 2-DH3 cap (A2DPCodec shortPacketMTUForOutMTU:configuration:, GitHub issue #18): SBC joint stereo high quality and aptX
// cap to 363 B from the 1021 B link MTU and from the 675 B 2-DH5 cap, never raise a smaller MTU; SBC XQ only where 363 B
// still carries 256 samples (48 kHz, not 44.1 kHz), aptX HD, LDAC and AAC stay uncapped. Encoders opened at 363 B write
// packets no larger, with whole frames (SBC: the frame count in the payload header times the frame length; aptX: 90 frames)
static int TestShortPacketMTU(void) {
    int failures = 0;
    printf("short-packet-mtu\n");
    CodecOptions *hq = [CodecOptions new];
    CodecOptions *xq = [CodecOptions new];
    xq.sbcXQ = YES;
    uint16_t (^capped)(CodecID, double, CodecOptions *, uint16_t) = ^uint16_t(CodecID codecID, double rate, CodecOptions *options, uint16_t mtu) {
        A2DPCodec *codec = [A2DPCodec codecWithID:codecID];
        CodecConfiguration *configuration = [codec configurationForCapability:codec.fullCapabilityElement sampleRate:rate options:options];
        return configuration ? [codec shortPacketMTUForOutMTU:mtu configuration:configuration] : 0;
    };
    for (NSNumber *rate in @[@44100, @48000]) {
        double r = rate.doubleValue;
        uint16_t a = capped(CodecIDSBC, r, hq, kOutMTU), b = capped(CodecIDSBC, r, hq, kA2DP2DH5L2CAPMTU), c = capped(CodecIDSBC, r, hq, 300);
        EXPECT(a == 363 && b == 363 && c == 300, @"SBC high quality %.1f kHz: 1021 → %u, 675 → %u, 300 → %u", r / 1000, a, b, c);
        uint16_t x = capped(CodecIDSBC, r, xq, kOutMTU);
        uint16_t expected = r == 48000 ? 363 : kOutMTU;
        EXPECT(x == expected, @"SBC XQ %.1f kHz: 1021 → %u (expected %u)", r / 1000, x, expected);
        uint16_t aptx = capped(CodecIDAptX, r, hq, kOutMTU), hd = capped(CodecIDAptXHD, r, hq, kOutMTU);
        EXPECT(aptx == 363 && hd == kOutMTU, @"aptX %.1f kHz: 1021 → %u; aptX HD: 1021 → %u", r / 1000, aptx, hd);
        uint16_t ldac = capped(CodecIDLDAC, r, hq, kOutMTU), aac = capped(CodecIDAAC, r, hq, kOutMTU), ssc = capped(CodecIDSSC, r, hq, kOutMTU);
        EXPECT(ldac == kOutMTU && aac == kOutMTU && ssc == kOutMTU, @"LDAC, AAC and SSC %.1f kHz stay uncapped: 1021 → %u, %u, %u", r / 1000, ldac, aac, ssc);
    }

    // Packets from encoders opened at 363 B (silence: the frame size does not depend on the signal)
    struct { CodecID codec; double rate; CodecOptions *options; } cases[] = {
        { CodecIDSBC, 44100, hq }, { CodecIDSBC, 48000, hq }, { CodecIDSBC, 48000, xq }, { CodecIDAptX, 48000, hq },
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        @autoreleasepool {
            A2DPCodec *codec = [A2DPCodec codecWithID:cases[i].codec];
            CodecConfiguration *configuration = [codec configurationForCapability:codec.fullCapabilityElement sampleRate:cases[i].rate
                                                                          options:cases[i].options];
            NSString *error = nil;
            id<A2DPEncoder> encoder = configuration ? [codec encoderForConfiguration:configuration outMTU:kA2DP2DH3L2CAPMTU
                                                                             options:cases[i].options error:&error] : nil;
            NSString *label = [NSString stringWithFormat:@"%@%@ %.1f kHz at 363 B", cases[i].codec,
                               cases[i].options == xq ? @" XQ" : @"", cases[i].rate / 1000];
            if (!encoder) {
                EXPECT(NO, @"%@: encoder opens (%@)", label, error ?: @"no configuration");
                continue;
            }
            size_t frames = encoder.framesPerCall;
            NSMutableData *pcm = [NSMutableData dataWithLength:frames * 2 * 4];
            size_t largest = 0, smallest = SIZE_MAX, packets = 0;
            BOOL whole = YES;
            for (int call = 0; call < 50; call++) {
                for (NSData *packet in [encoder encode:pcm.bytes error:&error]) {
                    packets++;
                    largest = MAX(largest, packet.length);
                    smallest = MIN(smallest, packet.length);
                    if ([cases[i].codec isEqualToString:CodecIDSBC]) {
                        // RTP header, payload header (frame count in the low 4 bits), then that many equal frames
                        const uint8_t *bytes = packet.bytes;
                        size_t count = packet.length > kRTPHeaderBytes ? bytes[kRTPHeaderBytes] & 0x0F : 0;
                        size_t body = packet.length - kRTPHeaderBytes - 1;
                        whole = whole && count > 0 && body % count == 0;
                    } else {
                        whole = whole && packet.length % 4 == 0;
                    }
                }
            }
            EXPECT(packets > 0 && largest <= kA2DP2DH3L2CAPMTU && whole && frames >= kA2DPShortPacketMinSamples,
                   @"%@: %zu packets of %zu-%zu B, whole frames %@, %zu samples per packet (%.2f ms)%@", label, packets,
                   smallest == SIZE_MAX ? 0 : smallest, largest, whole ? @"yes" : @"NO", frames, frames * 1000.0 / cases[i].rate,
                   error ? [@", error: " stringByAppendingString:error] : @"");
        }
    }
    return failures;
}

#pragma mark - Media thread lifecycle

// Wraps a real encoder; encode call number failAfter (from 1) fails, 0 never
@interface FaultyEncoder : NSObject <A2DPEncoder>
- (instancetype)initWithEncoder:(id<A2DPEncoder>)inner failAfter:(NSUInteger)failAfter;
@end

@implementation FaultyEncoder {
    id<A2DPEncoder> _inner;
    NSUInteger _failAfter, _calls;
}

- (instancetype)initWithEncoder:(id<A2DPEncoder>)inner failAfter:(NSUInteger)failAfter {
    if ((self = [super init])) {
        _inner = inner;
        _failAfter = failAfter;
    }
    return self;
}

- (size_t)framesPerCall { return _inner.framesPerCall; }
- (double)bitrateKbps { return _inner.bitrateKbps; }

- (NSArray<NSData *> *)encode:(const uint8_t *)pcm error:(NSString **)error {
    if (_failAfter && ++_calls >= _failAfter) {
        if (error) *error = @"injected encoder failure";
        return nil;
    }
    return [_inner encode:pcm error:error];
}

@end

typedef struct {
    int media;          // threads named bluebloom.media
    int mediaRealtime;  // of those, with the time-constraint policy at a 2 ms period
    int otherRealtime;  // any other thread with the time-constraint policy (a GCD worker it leaked to would show here)
} ThreadCensus;

static ThreadCensus TakeThreadCensus(void) {
    ThreadCensus census = { 0, 0, 0 };
    thread_act_array_t threads = NULL;
    mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &threads, &count) != KERN_SUCCESS) return (ThreadCensus){ -1, -1, -1 };
    for (mach_msg_type_number_t i = 0; i < count; i++) {
        thread_extended_info_data_t info;
        mach_msg_type_number_t infoCount = THREAD_EXTENDED_INFO_COUNT;
        BOOL media = thread_info(threads[i], THREAD_EXTENDED_INFO, (thread_info_t)&info, &infoCount) == KERN_SUCCESS &&
                     strcmp(info.pth_name, "bluebloom.media") == 0;
        thread_time_constraint_policy_data_t policy;
        mach_msg_type_number_t policyCount = THREAD_TIME_CONSTRAINT_POLICY_COUNT;
        boolean_t isDefault = FALSE;
        BOOL realtime = thread_policy_get(threads[i], THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&policy, &policyCount, &isDefault) == KERN_SUCCESS &&
                        !isDefault;
        if (media) {
            census.media++;
            if (realtime && fabs(Seconds(policy.period) - 0.002) < 1e-5) census.mediaRealtime++;
        } else if (realtime) {
            census.otherRealtime++;
        }
        mach_port_deallocate(mach_task_self(), threads[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads, count * sizeof(thread_act_t));
    return census;
}

// Spins the main run loop (the streamer's handlers arrive on the main queue) until condition holds or seconds pass
static BOOL SpinUntil(double seconds, BOOL (^condition)(void)) {
    uint64_t end = mach_absolute_time() + BBSecondsToTicks(seconds);
    while (!condition()) {
        if (mach_absolute_time() >= end) return NO;
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.002, true);
    }
    return YES;
}

static _Atomic int gFailureCalls, gFinishCalls;
static _Atomic bool gHandlerOffMain;

// Media thread lifecycle under stress: start, pause, replaceEncoderWith: and braceFor: in quick succession and from several
// threads at once, streams that end by themselves (encoder failure, source finished) and are released without a pause,
// streamers released while running. Nothing may deadlock, crash or hang (a watchdog ends the test after 60 s), handlers
// arrive once on the main queue, no media thread outlives its streamer or a pause, and the time-constraint policy stays on
// the media thread
static int TestMediaThreadLifecycle(void) {
    int failures = 0;
    printf("media-thread-lifecycle\n");
    dispatch_source_t watchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    dispatch_source_set_timer(watchdog, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), DISPATCH_TIME_FOREVER, NSEC_PER_SEC);
    dispatch_source_set_event_handler(watchdog, ^{
        printf("  [FAIL] still running after 60 s: deadlock or hang\n");
        fflush(stdout);
        _exit(3);
    });
    dispatch_resume(watchdog);

    int fds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        EXPECT(NO, @"socketpair (errno %d)", errno);
        dispatch_source_cancel(watchdog);
        return failures;
    }
    // One link for every streamer below: each is stopped (paused or released) before the next one starts
    L2CAPSocket *socket = [[L2CAPSocket alloc] initWithFD:fds[0] outMTU:kOutMTU];
    LinkReader *reader = [[LinkReader alloc] initWithFD:fds[1] kbps:kHealthyKbps];
    [reader start];
    id<A2DPEncoder> (^ldac)(void) = ^id<A2DPEncoder> {
        NSString *error = nil;
        return MakeEncoder(CodecIDLDAC, 48000, @"unit/lifecycle", &error);
    };
    MediaStreamer *(^makeStreamer)(id<A2DPEncoder>, double) = ^MediaStreamer *(id<A2DPEncoder> encoder, double seconds) {
        ToneSource *source = [[ToneSource alloc] initWithRate:48000 seconds:seconds];
        MediaStreamer *streamer = [[MediaStreamer alloc] initWithSocket:socket rate:48000 source:source encoder:encoder label:@"lifecycle"];
        streamer.failureHandler = ^(NSString *reason) {
            if (![NSThread isMainThread]) atomic_store(&gHandlerOffMain, true);
            atomic_fetch_add(&gFailureCalls, 1);
        };
        streamer.finishedHandler = ^{
            if (![NSThread isMainThread]) atomic_store(&gHandlerOffMain, true);
            atomic_fetch_add(&gFinishCalls, 1);
        };
        return streamer;
    };

    @autoreleasepool {
        MediaStreamer *streamer = makeStreamer(ldac(), 60);
        [streamer start];
        BOOL up = SpinUntil(1.0, ^BOOL {
            ThreadCensus census = TakeThreadCensus();
            return census.media == 1 && census.mediaRealtime == 1;
        });
        ThreadCensus census = TakeThreadCensus();
        EXPECT(up && census.media == 1, @"start runs one thread named bluebloom.media (%d)", census.media);
        EXPECT(census.mediaRealtime == 1, @"it runs with the time-constraint policy at a 2 ms period (%d of %d)", census.mediaRealtime, census.media);
        EXPECT(census.otherRealtime == 0, @"no other thread has the time-constraint policy, GCD workers included (%d)", census.otherRealtime);
        [streamer start];
        int again = TakeThreadCensus().media;
        EXPECT(again == 1, @"start while running starts no second thread (%d)", again);
        [streamer pause];
        int left = TakeThreadCensus().media;
        EXPECT(left == 0, @"pause returns with the thread joined (%d left)", left);
    }

    // One thread, a fixed pseudo-random sequence of calls; the streamer is released wherever the sequence leaves it
    int replaced = 0;
    @autoreleasepool {
        MediaStreamer *streamer = makeStreamer(ldac(), 60);
        uint32_t seed = 575;
        for (int i = 0; i < 400; i++) {
            seed = seed * 1664525u + 1013904223u;
            switch ((seed >> 16) % 6) {
                case 0: [streamer start]; break;
                case 1: [streamer pause]; break;
                case 2: replaced += [streamer replaceEncoderWith:ldac]; break;
                case 3: [streamer braceFor:0.5]; break;
                case 4: [streamer applyOutMTU:kOutMTU]; break;
                default: usleep((seed >> 8) % 1500); break;
            }
        }
    }
    int left = TakeThreadCensus().media;
    EXPECT(replaced > 0 && left == 0, @"400 quick start/pause/replaceEncoderWith:/braceFor: calls, released without pause: no thread left (%d; %d encoders swapped)",
           left, replaced);

    // Four threads at once. The blocks hold the streamer unretained: it lives until the group is done
    @autoreleasepool {
        MediaStreamer *streamer = makeStreamer(ldac(), 60);
        __unsafe_unretained MediaStreamer *target = streamer;
        dispatch_group_t group = dispatch_group_create();
        dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
        dispatch_group_async(group, queue, ^{
            for (int i = 0; i < 150; i++) {
                [target start];
                usleep((useconds_t)(i % 7) * 150);
                [target pause];
            }
        });
        dispatch_group_async(group, queue, ^{
            for (int i = 0; i < 150; i++) {
                [target start];
                usleep((useconds_t)(i % 5) * 200);
            }
        });
        dispatch_group_async(group, queue, ^{
            for (int i = 0; i < 100; i++) {
                [target replaceEncoderWith:ldac];
                [target braceFor:0.2];
                usleep(300);
            }
        });
        dispatch_group_async(group, queue, ^{
            for (int i = 0; i < 2000; i++) {
                (void)target.encoder.bitrateKbps;
                (void)target.recentKbps;
                [target applyOutMTU:kOutMTU];
                if (i % 200 == 0) [target logTotals];
            }
        });
        BOOL finished = SpinUntil(30, ^BOOL { return dispatch_group_wait(group, DISPATCH_TIME_NOW) == 0; });
        EXPECT(finished, @"four threads calling start, pause, replaceEncoderWith:, braceFor:, encoder, applyOutMTU: at once all finish");
        if (!finished) {
            fflush(stdout);
            _exit(3);  // the blocks still use the streamer: it cannot be released
        }
    }
    left = TakeThreadCensus().media;
    EXPECT(left == 0, @"released after that without pause: no thread left (%d)", left);

    atomic_store(&gFailureCalls, 0);
    atomic_store(&gFinishCalls, 0);
    atomic_store(&gHandlerOffMain, false);
    @autoreleasepool {
        MediaStreamer *streamer = makeStreamer([[FaultyEncoder alloc] initWithEncoder:ldac() failAfter:40], 60);
        [streamer start];
        BOOL failed = SpinUntil(2.0, ^BOOL { return atomic_load(&gFailureCalls) > 0; });
        BOOL stopped = SpinUntil(1.0, ^BOOL { return TakeThreadCensus().media == 0; });
        EXPECT(failed && stopped, @"an encoder failure mid-stream ends the stream and its thread by itself (handler %s, thread %s)",
               failed ? "called" : "not called", stopped ? "gone" : "still running");
        [streamer start];
        SpinUntil(0.05, ^BOOL { return NO; });
        int calls = atomic_load(&gFailureCalls);
        int threads = TakeThreadCensus().media;
        EXPECT(calls == 1 && threads == 0, @"failureHandler ran once, and start after the failure does nothing (%d calls, %d threads)", calls, threads);
        // Released without pause: dealloc joins the thread that stopped itself
    }
    @autoreleasepool {
        MediaStreamer *streamer = makeStreamer(ldac(), 0.1);
        [streamer start];
        BOOL finished = SpinUntil(2.0, ^BOOL { return atomic_load(&gFinishCalls) > 0; });
        SpinUntil(0.05, ^BOOL { return NO; });
        int calls = atomic_load(&gFinishCalls);
        EXPECT(finished && calls == 1, @"a source that runs out ends the stream and calls finishedHandler once (%d calls)", calls);
    }
    EXPECT(!atomic_load(&gHandlerOffMain), @"handlers ran on the main queue");
    left = TakeThreadCensus().media;
    EXPECT(left == 0, @"streams that ended by themselves and were released without pause leave no thread (%d)", left);

    // Many streamers started and dropped at once: running, failed by then, or paused first
    for (int i = 0; i < 40; i++) {
        @autoreleasepool {
            id<A2DPEncoder> encoder = i % 4 == 3 ? [[FaultyEncoder alloc] initWithEncoder:ldac() failAfter:3] : ldac();
            MediaStreamer *streamer = makeStreamer(encoder, 60);
            [streamer start];
            if (i % 2) usleep(3000);
            if (i % 5 == 0) [streamer pause];
        }
    }
    SpinUntil(0.05, ^BOOL { return NO; });  // let the queued failure handlers run
    left = TakeThreadCensus().media;
    EXPECT(left == 0, @"40 streamers released right after start (running, failed or paused): no thread left (%d)", left);

    [reader stop];
    [socket close];
    close(fds[1]);
    dispatch_source_cancel(watchdog);
    return failures;
}

#pragma mark - PutS24

static int32_t GetS24(const uint8_t *p) {
    int32_t value = (int32_t)((uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16);
    return value & 0x800000 ? value - 0x1000000 : value;
}

// PutS24 against the integer to float conversion Core Audio does (x / 2^15 for 16-bit, x / 2^23 for 24-bit sources): every
// 16-bit and 24-bit code value comes back bit-exact; full scale, out of range values and infinities clip; NaN is silence
static int TestPutS24BitExact(void) {
    int failures = 0;
    printf("put-s24-bitexact\n");
    uint8_t bytes[3];
    uint64_t mismatches16 = 0;
    int32_t first16 = 0;
    for (int32_t x = -32768; x <= 32767; x++) {
        PutS24(bytes, (float)x / 32768.0f);
        if (GetS24(bytes) != x * 256 && mismatches16++ == 0) first16 = x;
    }
    EXPECT(mismatches16 == 0, @"all 65536 16-bit values x / 32768 come back as x << 8 (%llu mismatches, first %d)", mismatches16, first16);
    uint64_t mismatches24 = 0;
    int32_t first24 = 0;
    for (int32_t x = -8388608; x <= 8388607; x++) {
        PutS24(bytes, (float)x / 8388608.0f);
        if (GetS24(bytes) != x && mismatches24++ == 0) first24 = x;
    }
    EXPECT(mismatches24 == 0, @"all 16777216 24-bit values x / 8388608 come back as x (%llu mismatches, first %d)", mismatches24, first24);
    struct { float value; int32_t expected; const char *name; } cases[] = {
        { 1.0f, 8388607, "+1.0" },
        { -1.0f, -8388608, "-1.0" },
        { 2.0f, 8388607, "+2.0" },
        { -2.0f, -8388608, "-2.0" },
        { INFINITY, 8388607, "+Inf" },
        { -INFINITY, -8388608, "-Inf" },
        { NAN, 0, "NaN" },
        { -NAN, 0, "-NaN" },
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        PutS24(bytes, cases[i].value);
        int32_t got = GetS24(bytes);
        EXPECT(got == cases[i].expected, @"%s gives %d (%d)", cases[i].name, cases[i].expected, got);
    }
    return failures;
}

#pragma mark - Partial media writes

// Socket whose sends the kernel takes only part of: by a fixed pattern a send takes all of it, 1 byte, half, all but one byte,
// or nothing (EAGAIN). Records every byte it took, in order. Nothing reaches the fd, so it always polls writable
@interface PartialWriteSocket : L2CAPSocket
@property (nonatomic, readonly) NSData *taken;
@property (nonatomic, readonly) NSUInteger partialSends;
@property (nonatomic, readonly) NSUInteger refusedSends;
@end

@implementation PartialWriteSocket {
    NSMutableData *_taken;
    NSUInteger _calls;
}

- (instancetype)initWithFD:(int)fd outMTU:(uint16_t)outMTU {
    if ((self = [super initWithFD:fd outMTU:outMTU])) _taken = [NSMutableData data];
    return self;
}

- (NSData *)taken {
    @synchronized (self) { return [_taken copy]; }
}

- (ssize_t)sendBytes:(const void *)bytes length:(size_t)length {
    @synchronized (self) {
        size_t count = length;
        switch (_calls++ % 5) {
            case 1: count = 1; break;
            case 2: count = length / 2; break;
            case 3: count = length - 1; break;
            case 4:
                _refusedSends++;
                errno = EAGAIN;
                return -1;
            default: break;
        }
        if (count == 0) count = length;
        if (count < length) _partialSends++;
        [_taken appendBytes:bytes length:count];
        return (ssize_t)count;
    }
}

@end

// Encoder that puts out one packet per call, of varying length (2..900 bytes) with a byte pattern unique to its position, and
// records everything it put out
@interface PatternEncoder : NSObject <A2DPEncoder>
@property (nonatomic, readonly) NSData *produced;
@end

@implementation PatternEncoder {
    NSMutableData *_produced;
    NSUInteger _calls;
}

- (instancetype)init {
    if ((self = [super init])) _produced = [NSMutableData data];
    return self;
}

- (size_t)framesPerCall { return 128; }
- (double)bitrateKbps { return 600; }

- (NSData *)produced {
    @synchronized (self) { return [_produced copy]; }
}

- (NSArray<NSData *> *)encode:(const uint8_t *)pcm error:(NSString **)error {
    @synchronized (self) {
        NSUInteger index = _calls++;
        NSUInteger length = 2 + (index * 397) % 899;
        NSMutableData *packet = [NSMutableData dataWithLength:length];
        uint8_t *bytes = packet.mutableBytes;
        for (NSUInteger i = 0; i < length; i++) bytes[i] = (uint8_t)(index * 31 + i * 7 + (i >> 8));
        [_produced appendData:packet];
        return @[packet];
    }
}

@end

// MediaStreamer on a socket that takes packets in pieces: it never sends a byte twice or skips one, so the bytes the socket
// took, end to end, are exactly the packets the encoder put out
static int TestPartialWrite(void) {
    int failures = 0;
    printf("partial-write\n");
    int fds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        EXPECT(NO, @"socketpair (errno %d)", errno);
        return failures;
    }
    PartialWriteSocket *socket = [[PartialWriteSocket alloc] initWithFD:fds[0] outMTU:kOutMTU];
    PatternEncoder *encoder = [PatternEncoder new];
    __block _Atomic int finished = 0;
    @autoreleasepool {
        ToneSource *source = [[ToneSource alloc] initWithRate:48000 seconds:0.3];
        MediaStreamer *streamer = [[MediaStreamer alloc] initWithSocket:socket rate:48000 source:source encoder:encoder label:@"partial"];
        streamer.finishedHandler = ^{ atomic_store(&finished, 1); };
        [streamer start];
        BOOL done = SpinUntil(3.0, ^BOOL { return atomic_load(&finished) != 0; });
        [streamer pause];
        EXPECT(done, @"the 0.3 s file finished streaming");
    }
    NSData *produced = encoder.produced, *taken = socket.taken;
    EXPECT(socket.partialSends >= 10 && socket.refusedSends >= 5, @"sends were cut short and refused along the way (%lu partial, %lu EAGAIN)",
           (unsigned long)socket.partialSends, (unsigned long)socket.refusedSends);
    EXPECT(produced.length > 0 && [taken isEqualToData:produced],
           @"the bytes taken, end to end, equal the packets put out byte for byte (%lu of %lu bytes)", (unsigned long)taken.length,
           (unsigned long)produced.length);
    [socket close];
    close(fds[1]);
    return failures;
}

#pragma mark - SBC outgoing MTU change while streaming

// Wraps a real encoder and logs every packet it puts out (RTP sequence number and timestamp, length, samples per packet at
// the time) into an array shared with the wrapper of a replacement encoder. Written on the media thread, read after pause
@interface PacketLogEncoder : NSObject <A2DPEncoder>
- (instancetype)initWithEncoder:(id<A2DPEncoder>)inner log:(NSMutableArray<NSArray<NSNumber *> *> *)log;
@end

@implementation PacketLogEncoder {
    id<A2DPEncoder> _inner;
    NSMutableArray<NSArray<NSNumber *> *> *_log;
}

- (instancetype)initWithEncoder:(id<A2DPEncoder>)inner log:(NSMutableArray<NSArray<NSNumber *> *> *)log {
    if ((self = [super init])) {
        _inner = inner;
        _log = log;
    }
    return self;
}

- (size_t)framesPerCall { return _inner.framesPerCall; }
- (double)bitrateKbps { return _inner.bitrateKbps; }

- (NSArray<NSData *> *)encode:(const uint8_t *)pcm error:(NSString **)error {
    size_t samples = _inner.framesPerCall;
    NSArray<NSData *> *packets = [_inner encode:pcm error:error];
    for (NSData *packet in packets) {
        const uint8_t *p = packet.bytes;
        if (packet.length < kRTPHeaderBytes) continue;
        uint16_t sequence = (uint16_t)(p[2] << 8 | p[3]);
        uint32_t timestamp = (uint32_t)p[4] << 24 | (uint32_t)p[5] << 16 | (uint32_t)p[6] << 8 | p[7];
        [_log addObject:@[@(sequence), @(timestamp), @(packet.length), @(samples)]];
    }
    return packets;
}

- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [_inner respondsToSelector:selector];
}

- (id)forwardingTargetForSelector:(SEL)selector {
    return [_inner respondsToSelector:selector] ? _inner : nil;
}

@end

// SBC (GitHub issue #18, the 2-DH3 cap switching on and off while streaming): with the adaptive bitrate locked out of a tier
// (a step-up that failed within 3 s), the stream's outgoing MTU goes 1021 → 363 → 1021 B in place (MediaStreamer
// applyOutMTU:), then the encoder is replaced by a new one at 363 B (replaceEncoderWith:, the path when applying in place
// fails). Every packet continues the RTP sequence by 1 and the timestamp by the previous packet's samples; packets at 363 B
// are at most 363 bytes; the tier and its lockout survive both (the replacement starts at the locked tier, stays there while
// the lockout runs and climbs once it ends). A replacement that fails to open gives the old encoder its handle back
static int TestSbcMTUSwitch(void) {
    int failures = 0;
    printf("sbc-mtu-switch\n");
    A2DPCodec *codec = [A2DPCodec codecWithID:CodecIDSBC];
    CodecOptions *options = [CodecOptions new];
    options.deviceAddress = @"unit/sbc-mtu-switch";
    CodecConfiguration *configuration = [codec configurationForCapability:codec.fullCapabilityElement sampleRate:48000 options:options];
    NSString *error = nil;
    id<A2DPEncoder> first = configuration ? [codec encoderForConfiguration:configuration outMTU:kOutMTU options:options error:&error] : nil;
    if (!first || ![first respondsToSelector:@selector(tickAdaptiveBitrate:queueDepth:)] || ![first respondsToSelector:@selector(applyOutMTU:)]) {
        EXPECT(NO, @"adaptive SBC encoder with tickAdaptiveBitrate: and applyOutMTU: (%@)", error ?: @"missing");
        return failures;
    }
    EXPECT([first respondsToSelector:@selector(setRtpSequence:)] && [first respondsToSelector:@selector(rtpTimestamp)],
           @"SBC encoder carries its RTP sequence number and timestamp over to a replacement (rtpSequence / rtpTimestamp)");
    const double dt = 0.002;
    void (^tick)(id<A2DPEncoder>, NSUInteger, double) = ^(id<A2DPEncoder> encoder, NSUInteger depth, double seconds) {
        for (double t = 0; t < seconds - dt / 2; t += dt) [encoder tickAdaptiveBitrate:dt queueDepth:depth];
    };
    // Tier 0 → two tiers down → one back up after 8 s calm → down again within 3 s: that tier is locked out for 30 s
    double top = first.bitrateKbps;
    tick(first, 0, 0.6);
    tick(first, 6, dt);
    double low = first.bitrateKbps;
    tick(first, 0, 8.2);
    double probe = first.bitrateKbps;
    tick(first, 3, dt);
    double locked = first.bitrateKbps;
    EXPECT(low < probe && probe < top && locked == low, @"lockout set up: %.0f → %.0f → %.0f (step-up) → %.0f kbps (failed)", top, low,
           probe, locked);

    NSMutableArray<NSArray<NSNumber *> *> *log = [NSMutableArray array];
    NSMutableArray<NSArray<NSNumber *> *> *switches = [NSMutableArray array];  // [packet index, MTU, applied in place or replaced]
    __block id<A2DPEncoder> second = nil;
    __block double secondStartKbps = 0;
    int fds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        EXPECT(NO, @"socketpair (errno %d)", errno);
        return failures;
    }
    L2CAPSocket *socket = [[L2CAPSocket alloc] initWithFD:fds[0] outMTU:kOutMTU];
    LinkReader *reader = [[LinkReader alloc] initWithFD:fds[1] kbps:kHealthyKbps];
    [reader start];
    __block _Atomic int finished = 0;
    BOOL inPlace363 = NO, inPlace1021 = NO, replaced = NO;
    @autoreleasepool {
        ToneSource *source = [[ToneSource alloc] initWithRate:48000 seconds:3.2];
        MediaStreamer *streamer = [[MediaStreamer alloc] initWithSocket:socket rate:48000 source:source
                                                                encoder:[[PacketLogEncoder alloc] initWithEncoder:first log:log]
                                                                  label:@"sbc-mtu-switch"];
        streamer.finishedHandler = ^{ atomic_store(&finished, 1); };
        [streamer start];
        uint64_t origin = mach_absolute_time();
        SpinUntil(0.8, ^BOOL { return NO; });
        inPlace363 = [streamer applyOutMTU:kA2DP2DH3L2CAPMTU];
        [switches addObject:@[@(log.count), @(kA2DP2DH3L2CAPMTU)]];
        SpinUntil(1.6 - SecondsSince(origin), ^BOOL { return NO; });
        inPlace1021 = [streamer applyOutMTU:kOutMTU];
        [switches addObject:@[@(log.count), @(kOutMTU)]];
        SpinUntil(2.4 - SecondsSince(origin), ^BOOL { return NO; });
        replaced = [streamer replaceEncoderWith:^id<A2DPEncoder> {
            NSString *message = nil;
            second = [codec encoderForConfiguration:configuration outMTU:kA2DP2DH3L2CAPMTU options:options error:&message];
            secondStartKbps = second.bitrateKbps;
            return second ? [[PacketLogEncoder alloc] initWithEncoder:second log:log] : nil;
        }];
        [switches addObject:@[@(log.count), @(kA2DP2DH3L2CAPMTU)]];
        BOOL done = SpinUntil(3.0, ^BOOL { return atomic_load(&finished) != 0; });
        [streamer pause];
        EXPECT(done, @"the 3.2 s file finished streaming");
    }
    [reader stop];
    [socket close];
    close(fds[1]);
    EXPECT(inPlace363 && inPlace1021 && replaced, @"MTU 1021 → 363 → 1021 applied in place (%s, %s), then replaced by a new encoder at 363 (%s)",
           inPlace363 ? "yes" : "no", inPlace1021 ? "yes" : "no", replaced ? "yes" : "no");

    // The log is read here, after pause joined the media thread; the switch indexes were taken while it ran, so a packet or two
    // either side of each may be from the other phase: the checks use the packets well inside each phase
    NSUInteger breaks = 0, phaseOver[4] = {0}, phaseCount[4] = {0};
    size_t phaseSamples[4] = {0};
    for (NSUInteger i = 0; i < log.count; i++) {
        if (i > 0) {
            uint16_t expectedSequence = (uint16_t)(log[i - 1][0].unsignedIntValue + 1);
            uint32_t expectedTimestamp = log[i - 1][1].unsignedIntValue + (uint32_t)log[i - 1][3].unsignedLongValue;
            if (log[i][0].unsignedIntValue != expectedSequence || log[i][1].unsignedIntValue != expectedTimestamp) breaks++;
        }
        int phase = 0;
        for (NSUInteger k = 0; k < switches.count; k++) {
            if (i >= switches[k][0].unsignedIntegerValue + 2) phase = (int)k + 1;
        }
        BOOL nearSwitch = NO;
        for (NSArray<NSNumber *> *sw in switches) {
            NSUInteger at = sw[0].unsignedIntegerValue;
            if (i + 2 >= at && i <= at + 2) nearSwitch = YES;
        }
        if (nearSwitch) continue;
        uint16_t mtu = phase == 0 || phase == 2 ? kOutMTU : kA2DP2DH3L2CAPMTU;
        phaseCount[phase]++;
        phaseSamples[phase] = log[i][3].unsignedLongValue;
        if (log[i][2].unsignedIntegerValue > mtu) phaseOver[phase]++;
    }
    EXPECT(log.count > 100 && breaks == 0, @"%lu packets, RTP sequence +1 and timestamp + samples of the previous packet throughout "
           @"(%lu breaks)", (unsigned long)log.count, (unsigned long)breaks);
    EXPECT(phaseCount[0] && phaseCount[1] && phaseCount[2] && phaseCount[3] && phaseSamples[1] < phaseSamples[0] &&
           phaseSamples[3] == phaseSamples[1] && phaseSamples[2] == phaseSamples[0] && !phaseOver[0] && !phaseOver[1] && !phaseOver[2] &&
           !phaseOver[3],
           @"samples per packet %zu at 1021 B, %zu at 363 B, %zu back at 1021 B, %zu after the replacement at 363 B; packets over the "
           @"MTU: %lu/%lu/%lu/%lu", phaseSamples[0], phaseSamples[1], phaseSamples[2], phaseSamples[3], (unsigned long)phaseOver[0],
           (unsigned long)phaseOver[1], (unsigned long)phaseOver[2], (unsigned long)phaseOver[3]);
    EXPECT(second && secondStartKbps == locked, @"the replacement starts at the locked tier (%.0f kbps, top %.0f)", secondStartKbps, top);
    if (second) {
        // About 3 s of the 30 s lockout went by while streaming
        tick(second, 0, 15);
        double held = second.bitrateKbps;
        tick(second, 0, 25);
        double climbed = second.bitrateKbps;
        EXPECT(held == locked && climbed > locked, @"the lockout carried over: %.0f kbps after 15 s without backlog, %.0f kbps once it ended",
               held, climbed);
        // A replacement that cannot open (no room after the RTP header) gives the current encoder its handle back
        NSString *message = nil;
        id<A2DPEncoder> broken = [codec encoderForConfiguration:configuration outMTU:kRTPHeaderBytes options:options error:&message];
        NSMutableData *pcm = [NSMutableData dataWithLength:second.framesPerCall * 8];
        NSString *encodeError = nil;
        NSArray<NSData *> *packets = [second encode:pcm.bytes error:&encodeError];
        EXPECT(!broken && message.length > 0 && packets.count == 1,
               @"a replacement that fails to open (%@) leaves the current encoder working (%lu packet%@)", message ?: @"no error",
               (unsigned long)packets.count, encodeError ? [@", " stringByAppendingString:encodeError] : @"");
    }
    return failures;
}

#pragma mark - Experiment switches and the ACL priority warmup (GitHub issue #18)

// Defaults keys of the retired experiments, which BBExperiments resetAll still clears
static NSString *const kRetiredInheritACLPriorityKey = @"BBExpInheritACLPriority";
static NSString *const kRetiredShortPacketsKey = @"BBExpShortPackets";

// A configuration from a codec's own full capabilities, as used for the stream
static CodecConfiguration *FullConfiguration(CodecID identifier, double rate) {
    A2DPCodec *codec = [A2DPCodec codecWithID:identifier];
    return [codec configurationForCapability:codec.fullCapabilityElement sampleRate:rate options:[CodecOptions new]];
}

static int TestExperimentSwitches(void) {
    int failures = 0;
    printf("experiment-switches\n");
    BBExperiments *experiments = [BBExperiments shared];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [BBExperiments resetAll];
    EXPECT(experiments.activeCount == 0, @"defaults: nothing listed as changed (%@)", experiments.summary);

    // Short packets are built in: SBC and aptX always take the 2-DH3 cap with a Bluetooth LE pointer, whatever the host's defaults
    struct { CodecID codec; double rate; BOOL capped; } cases[] = {
        { CodecIDSBC, 48000, YES }, { CodecIDSBC, 44100, YES }, { CodecIDAptX, 48000, YES }, { CodecIDAptX, 44100, YES },
        { CodecIDLDAC, 48000, NO }, { CodecIDAAC, 48000, NO },
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        A2DPCodec *codec = [A2DPCodec codecWithID:cases[i].codec];
        CodecConfiguration *configuration = FullConfiguration(cases[i].codec, cases[i].rate);
        for (int wifi24 = 0; wifi24 < 2; wifi24++) {
            uint16_t usual = [codec effectiveMTUForOutMTU:kOutMTU prefer2DH5:wifi24];
            uint16_t mouse = A2DPEffectiveMTU(codec, configuration, kOutMTU, wifi24, YES);
            uint16_t alone = A2DPEffectiveMTU(codec, configuration, kOutMTU, wifi24, NO);
            uint16_t wanted = cases[i].capped ? 363 : usual;
            EXPECT(configuration && mouse == wanted && alone == usual, @"%@ %g kHz, %s Wi-Fi: MTU %u with a mouse (want %u), %u without (want %u)",
                   cases[i].codec, cases[i].rate / 1000, wifi24 ? "2.4 GHz" : "5 GHz", mouse, wanted, alone, usual);
        }
    }
    // A stored "off" left over from the short-packets experiment changes nothing now
    [defaults setBool:NO forKey:kRetiredShortPacketsKey];
    {
        A2DPCodec *sbc = [A2DPCodec codecWithID:CodecIDSBC];
        uint16_t mouse = A2DPEffectiveMTU(sbc, FullConfiguration(CodecIDSBC, 48000), kOutMTU, NO, YES);
        EXPECT(mouse == 363, @"a leftover BBExpShortPackets=NO does not turn the 2-DH3 cap off (MTU %u)", mouse);
    }

    // Retired switches (inherit-acl-priority became a setting, short-packets built-in behavior): leftovers from earlier builds
    // are neither listed nor announced, and resetAll clears them
    NSMutableArray<NSString *> *changes = [NSMutableArray array];
    id observer = [NSNotificationCenter.defaultCenter addObserverForName:BBExperimentsDidChangeNotification object:nil queue:nil
                                                              usingBlock:^(NSNotification *note) { [changes addObject:note.userInfo[BBExperimentChangedKey]]; }];
    [defaults setBool:YES forKey:kRetiredInheritACLPriorityKey];
    [defaults setBool:NO forKey:kRetiredShortPacketsKey];
    [defaults synchronize];
    EXPECT(experiments.activeCount == 0 && [experiments.summary isEqualToString:@"none"],
           @"retired switches are not listed as changed (%@)", experiments.summary);
    experiments.slowABR = YES;
    EXPECT(experiments.slowABR && [defaults boolForKey:BBExperimentSlowABRKey] && [experiments.summary isEqualToString:@"slow-abr"],
           @"slow-abr turned on, stored and listed alone (%@)", experiments.summary);
    [changes removeAllObjects];
    [BBExperiments resetAll];
    EXPECT(!experiments.slowABR && ![defaults objectForKey:BBExperimentSlowABRKey] && ![defaults objectForKey:kRetiredInheritACLPriorityKey] &&
           ![defaults objectForKey:kRetiredShortPacketsKey], @"resetAll clears slow-abr and the retired BBExpInheritACLPriority and BBExpShortPackets");
    EXPECT([changes isEqualToArray:@[BBExperimentSlowABRKey]], @"resetAll announces only slow-abr (%@)", [changes componentsJoinedByString:@", "]);
    [NSNotificationCenter.defaultCenter removeObserver:observer];
    return failures;
}

static int TestMusicOutputChoice(void) {
    int failures = 0;
    printf("music-output-choice\n");
    NSString *address = @"aa-bb-cc-dd-ee-01";
    const UInt32 classic = kAudioDeviceTransportTypeBluetooth;
    struct { NSString *uid; UInt32 transport; UInt32 channels; double rate; BOOL music; const char *what; } cases[] = {
        { @"AA-BB-CC-DD-EE-01:output", classic, 2, 48000, YES, "the music output" },
        { @"AA-BB-CC-DD-EE-01:output", classic, 2, 44100, YES, "the music output at 44.1 kHz" },
        { @"AA-BB-CC-DD-EE-01-tacl", classic, 2, 48000, YES, "the A2DP transport" },
        { @"aa:bb:cc:dd:ee:01-tacl", classic, 2, 48000, YES, "the A2DP transport, address with colons" },
        { @"AA-BB-CC-DD-EE-01-tsco", classic, 1, 16000, NO, "the call transport" },
        { @"AA-BB-CC-DD-EE-01-tsco", classic, 2, 48000, NO, "the call transport, whatever format it claims" },
        { @"aa:bb:cc:dd:ee:01-TSCO:output", classic, 2, 48000, NO, "the call transport in another spelling" },
        { @"AA-BB-CC-DD-EE-01:output", classic, 1, 16000, NO, "the call device under the music output's UID" },
        { @"AA-BB-CC-DD-EE-01:output", classic, 1, 48000, NO, "a mono output" },
        { @"AA-BB-CC-DD-EE-01:output", classic, 2, 24000, NO, "a 24 kHz output" },
        { @"AA-BB-CC-DD-EE-01:input", classic, 0, 48000, NO, "the microphone" },
        { @"AA-BB-CC-DD-EE-02:output", classic, 2, 48000, NO, "other headphones" },
        { @"AA-BB-CC-DD-EE-01:output", kAudioDeviceTransportTypeBluetoothLE, 2, 48000, NO, "an LE Audio output" },
        { @"BuiltInSpeakerDevice", kAudioDeviceTransportTypeBuiltIn, 2, 48000, NO, "the speakers" },
        { nil, classic, 2, 48000, NO, "a device without a UID" },
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        BOOL music = HeadsetIsMusicOutput(cases[i].uid, address, cases[i].transport, cases[i].channels, cases[i].rate);
        EXPECT(music == cases[i].music, @"%s is %s", cases[i].what, cases[i].music ? "chosen" : "never chosen");
    }
    EXPECT(!HeadsetIsMusicOutput(@"AA-BB-CC-DD-EE-01:output", @"", classic, 2, 48000), @"nothing is chosen without an address");
    // No such headphones on this Mac: the lookup finds nothing rather than another device
    HeadsetAudioGuard *guard = [[HeadsetAudioGuard alloc] initWithAddress:@"00-00-00-00-00-00"];
    EXPECT(guard.musicOutputDevice == kAudioObjectUnknown, @"no device for headphones that are not there");
    return failures;
}

// A fake Core Audio: counts the calls and fails or blocks as told
static _Atomic int gHALCreates, gHALStartEntered, gHALStarts, gHALStops, gHALDestroys;
static _Atomic BOOL gHALRunning;
static OSStatus gHALCreateStatus, gHALStartStatus;
static double gHALCreateSeconds, gHALStartSeconds;

static OSStatus FakeCreate(AudioObjectID device, AudioDeviceIOProc proc, void *client, AudioDeviceIOProcID *procID) {
    if (gHALCreateStatus != noErr) return gHALCreateStatus;
    atomic_fetch_add(&gHALCreates, 1);
    if (gHALCreateSeconds > 0) usleep((useconds_t)(gHALCreateSeconds * 1e6));
    *procID = proc;
    return noErr;
}

static OSStatus FakeStart(AudioObjectID device, AudioDeviceIOProcID procID) {
    atomic_fetch_add(&gHALStartEntered, 1);
    if (gHALStartSeconds > 0) usleep((useconds_t)(gHALStartSeconds * 1e6));
    atomic_fetch_add(&gHALStarts, 1);
    if (gHALStartStatus == noErr) atomic_store(&gHALRunning, YES);
    return gHALStartStatus;
}

static OSStatus FakeStop(AudioObjectID device, AudioDeviceIOProcID procID) {
    atomic_fetch_add(&gHALStops, 1);
    atomic_store(&gHALRunning, NO);
    return noErr;
}

static OSStatus FakeDestroy(AudioObjectID device, AudioDeviceIOProcID procID) {
    atomic_fetch_add(&gHALDestroys, 1);
    return noErr;
}

static BOOL FakeRunning(AudioObjectID device) { return atomic_load(&gHALRunning); }

static const NativeWarmupHAL kFakeHAL = { FakeCreate, FakeStart, FakeStop, FakeDestroy, FakeRunning };

static void ResetFakeHAL(OSStatus create, OSStatus start, double startSeconds) {
    atomic_store(&gHALCreates, 0);
    atomic_store(&gHALStartEntered, 0);
    atomic_store(&gHALStarts, 0);
    atomic_store(&gHALStops, 0);
    atomic_store(&gHALDestroys, 0);
    atomic_store(&gHALRunning, NO);
    gHALCreateStatus = create;
    gHALStartStatus = start;
    gHALCreateSeconds = 0;
    gHALStartSeconds = startSeconds;
}

static void SpinFor(double seconds) { SpinUntil(seconds, ^BOOL { return NO; }); }

static int TestNativeWarmup(void) {
    int failures = 0;
    printf("native-warmup\n");
    // The IO proc: every buffer zeroed, none, or no data, without trouble
    {
        float left[64], right[64];
        memset(left, 0x55, sizeof left);
        memset(right, 0x55, sizeof right);
        struct { AudioBufferList list; AudioBuffer more[2]; } buffers = { .list = { .mNumberBuffers = 3 } };
        buffers.list.mBuffers[0] = (AudioBuffer){ 1, sizeof left, left };
        buffers.more[0] = (AudioBuffer){ 1, 128, NULL };
        buffers.more[1] = (AudioBuffer){ 1, sizeof right, right };
        OSStatus status = NativeWarmupSilenceIOProc(1, NULL, NULL, NULL, &buffers.list, NULL, NULL);
        BOOL silent = YES;
        for (int i = 0; i < 64; i++) silent = silent && left[i] == 0 && right[i] == 0;
        EXPECT(status == noErr && silent, @"the IO proc zeroes every buffer and skips one without data");
        EXPECT(NativeWarmupSilenceIOProc(1, NULL, NULL, NULL, NULL, NULL, NULL) == noErr, @"the IO proc takes no output at all");
    }

    __block int calls = 0;
    __block ACLWarmupState state = ACLWarmupNone;
    __block BOOL playing = NO;
    __block double silence = 0;
    __block NativeWarmup *warmup = nil;
    void (^run)(void) = ^{
        calls = 0;
        state = ACLWarmupNone;
        playing = NO;
        silence = 0;
        warmup = [[NativeWarmup alloc] initWithDevice:42 hal:&kFakeHAL];
        [warmup startThen:^(ACLWarmupState result, NSString *reason) {
            calls++;
            state = result;
            playing = atomic_load(&gHALRunning);
            silence = warmup.silenceMs;
        }];
    };
    BOOL (^called)(void) = ^BOOL { return calls > 0; };
    BOOL (^removed)(void) = ^BOOL { return atomic_load(&gHALDestroys) > 0; };

    ResetFakeHAL(noErr, noErr, 0.02);
    run();
    SpinUntil(2, called);
    EXPECT(calls == 1 && state == ACLWarmupSucceeded && playing && atomic_load(&gHALStops) == 0,
           @"succeeds with the silence still playing (the forced disconnect goes out here)");
    EXPECT(silence >= 145 && silence < 400, @"after %.0f ms of silence (150 wanted)", silence);
    SpinFor(0.1);
    EXPECT(atomic_load(&gHALStops) == 0, @"and it goes on until told to stop");
    [warmup stop];
    [warmup stop];
    SpinUntil(1, removed);
    warmup = nil;
    SpinFor(0.1);
    EXPECT(calls == 1 && atomic_load(&gHALStops) == 1 && atomic_load(&gHALDestroys) == 1, @"stopped and removed exactly once (stop twice, then released)");

    ResetFakeHAL(kAudioHardwareBadDeviceError, noErr, 0);
    run();
    SpinUntil(1, called);
    [warmup stop];
    SpinFor(0.05);
    EXPECT(calls == 1 && state == ACLWarmupFailed && atomic_load(&gHALStarts) == 0 && atomic_load(&gHALDestroys) == 0, @"no IO proc: failed once, nothing to remove");

    ResetFakeHAL(noErr, kAudioHardwareNotRunningError, 0);
    run();
    SpinUntil(1, called);
    [warmup stop];
    SpinFor(0.05);
    EXPECT(calls == 1 && state == ACLWarmupFailed && atomic_load(&gHALCreates) == 1 && atomic_load(&gHALDestroys) == 1, @"the output does not start: failed once, IO proc removed once");

    ResetFakeHAL(noErr, noErr, 0);
    run();
    SpinUntil(1, ^BOOL { return atomic_load(&gHALRunning); });
    atomic_store(&gHALRunning, NO);  // The headphones left
    SpinUntil(1, called);
    [warmup stop];
    SpinUntil(1, removed);
    EXPECT(calls == 1 && state == ACLWarmupFailed && atomic_load(&gHALDestroys) == 1, @"the device goes away during the silence: failed once, IO proc removed once");

    // Stopped while the silence plays (Disconnect, Retry, quit): the takeover must not go on
    ResetFakeHAL(noErr, noErr, 0);
    run();
    SpinUntil(1, ^BOOL { return atomic_load(&gHALRunning); });
    [warmup stop];
    SpinFor(0.3);
    EXPECT(calls == 0 && atomic_load(&gHALStops) == 1 && atomic_load(&gHALDestroys) == 1, @"stopped halfway: never reported, IO proc removed once");

    // Stopped while Core Audio is still creating the IO proc: never starts or stops, destroys once
    ResetFakeHAL(noErr, noErr, 0);
    gHALCreateSeconds = 0.1;
    run();
    EXPECT(SpinUntil(1, ^BOOL { return atomic_load(&gHALCreates) > 0; }), @"createIOProc entered");
    [warmup stop];
    EXPECT(SpinUntil(1, removed), @"IO proc destroyed after cancel during createIOProc");
    SpinFor(0.1);
    EXPECT(calls == 0 && atomic_load(&gHALCreates) == 1 && atomic_load(&gHALStarts) == 0 && atomic_load(&gHALStops) == 0 &&
           atomic_load(&gHALDestroys) == 1 && !atomic_load(&gHALRunning),
           @"stopped during createIOProc: never reported or started (%d created, %d started, %d removed)",
           atomic_load(&gHALCreates), atomic_load(&gHALStarts), atomic_load(&gHALDestroys));

    // Stopped while Core Audio is still starting the output
    ResetFakeHAL(noErr, noErr, 0.1);
    run();
    EXPECT(SpinUntil(1, ^BOOL { return atomic_load(&gHALStartEntered) > 0; }), @"start entered");
    [warmup stop];
    EXPECT(SpinUntil(1, removed), @"IO proc destroyed after cancel during start");
    SpinFor(0.1);
    EXPECT(calls == 0 && atomic_load(&gHALCreates) >= 1 && atomic_load(&gHALCreates) == atomic_load(&gHALDestroys) && !atomic_load(&gHALRunning),
           @"stopped while starting: never reported, nothing left running (%d created, %d removed)", atomic_load(&gHALCreates), atomic_load(&gHALDestroys));

    // The owner goes away without stopping it
    ResetFakeHAL(noErr, noErr, 0);
    @autoreleasepool { run(); }
    SpinUntil(1, ^BOOL { return atomic_load(&gHALRunning); });
    @autoreleasepool { warmup = nil; }
    SpinFor(0.3);
    EXPECT(calls == 0 && atomic_load(&gHALStops) == 1 && atomic_load(&gHALDestroys) == 1, @"released without stop: never reported, IO proc removed once");

    // Core Audio hangs while starting: give up after a second, and clean up whenever it returns
    ResetFakeHAL(noErr, noErr, 1.4);
    uint64_t began = mach_absolute_time();
    run();
    SpinUntil(1.3, called);
    double gaveUp = SecondsSince(began);
    EXPECT(calls == 1 && state == ACLWarmupFailed && gaveUp >= 0.95 && gaveUp < 1.3, @"the output hangs while starting: given up after %.2f s", gaveUp);
    [warmup stop];
    SpinUntil(2, removed);
    SpinFor(0.2);
    EXPECT(calls == 1 && atomic_load(&gHALDestroys) == 1 && !atomic_load(&gHALRunning), @"and the late start is undone, without a second report");
    warmup = nil;

    SourceTakeover takeover = { .method = SourceTakeoverInPlace, .warmup = ACLWarmupSucceeded, .warmupMs = 162.4 };
    EXPECT([SourceTakeoverDescription(takeover) isEqualToString:@"in-place, ACL warmup succeeded (162 ms)"], @"described as \"%@\"", SourceTakeoverDescription(takeover));
    SourceTakeover none = { 0 };
    EXPECT([SourceTakeoverDescription(none) isEqualToString:@"none yet, ACL warmup none"], @"described as \"%@\"", SourceTakeoverDescription(none));
    return failures;
}

#pragma mark - Passive system-first warmup state machine (GitHub issue #18)

// Private methods driven by offline tests without live XPC/CoreAudio/IOBluetooth calls
@interface A2DPSource (PassiveWarmupTest)
- (void)startRoundPagingAfter:(double)pageDelay;
- (void)signalTick;
- (void)handlePeerConnected:(nullable NSUUID *)device;
- (void)waitForSystemConnection:(NSUInteger)generation;
- (void)takeOverWhenSystemGone:(NSUInteger)generation;
- (void)restartRound:(NSString *)reason;
- (void)session:(ClassicSession *)session opened:(int)result cid:(uint16_t)cid mtu:(uint16_t)mtu fd:(int)fd;
@end

@interface StreamController (PassiveWarmupTest)
- (void)session:(NSUInteger)generation endedWithCode:(int)exitCode;
@end

@interface FakeClassicSession : NSObject
@property (nonatomic, copy) NSString *label;
@property (nonatomic) BOOL ready;
@property (nonatomic) BOOL openInFlight;
@property (nonatomic) int64_t linkState;
@property (nonatomic) NSUInteger linkStateCalls;
@property (nonatomic, copy, nullable) void (^peerConnectedHandler)(NSUUID *_Nullable device);
@property (nonatomic) NSUInteger openChannelCalls;
@property (nonatomic) uint16_t lastOpenPSM;
@property (nonatomic, copy, nullable) ChannelOpenHandler lastOpenHandler;
@property (nonatomic) NSUInteger closeChannelCalls;
@property (nonatomic) NSUInteger connectDeviceCalls;
@property (nonatomic) NSUInteger cancelConnectionCalls;
@property (nonatomic) NSUInteger invalidateCalls;
- (int64_t)linkStateForAddress:(NSString *)address;
- (void)connectDevice:(NSUUID *)device;
- (void)cancelConnection:(NSUUID *)device;
- (void)openChannel:(NSUUID *)device psm:(uint16_t)psm handler:(ChannelOpenHandler)handler;
- (void)closeChannel:(NSUUID *)device psm:(uint16_t)psm;
- (void)closeRFCOMM:(NSUUID *)device channel:(uint8_t)channel;
- (void)invalidate;
@end

@implementation FakeClassicSession
- (instancetype)init {
    if ((self = [super init])) {
        _label = @"fake session 0";
        _ready = YES;
    }
    return self;
}
- (int64_t)linkStateForAddress:(NSString *)address {
    _linkStateCalls++;
    return _linkState;
}
- (void)connectDevice:(NSUUID *)device { _connectDeviceCalls++; }
- (void)cancelConnection:(NSUUID *)device { _cancelConnectionCalls++; }
- (void)openChannel:(NSUUID *)device psm:(uint16_t)psm handler:(ChannelOpenHandler)handler {
    _openChannelCalls++;
    _lastOpenPSM = psm;
    _lastOpenHandler = [handler copy];
}
- (void)closeChannel:(NSUUID *)device psm:(uint16_t)psm { _closeChannelCalls++; }
- (void)closeRFCOMM:(NSUUID *)device channel:(uint8_t)channel {}
- (void)invalidate { _invalidateCalls++; }
@end

@interface FakeAudioGuard : NSObject
@property (nonatomic) BOOL hasDevice;
@property (nonatomic) BOOL hasMusic;
@property (nonatomic) AudioObjectID musicDevice;
- (BOOL)systemHasHeadphonesDevice;
- (BOOL)systemHasHeadphonesMusicOutput;
- (AudioObjectID)musicOutputDevice;
- (void)stop;
@end

@implementation FakeAudioGuard
- (instancetype)init {
    if ((self = [super init])) _musicDevice = kAudioObjectUnknown;
    return self;
}
- (BOOL)systemHasHeadphonesDevice { return _hasDevice; }
- (BOOL)systemHasHeadphonesMusicOutput { return _hasMusic; }
- (AudioObjectID)musicOutputDevice { return _musicDevice; }
- (void)stop {}
@end

@interface FakeBTDevice : NSObject
@property (nonatomic) BOOL isConnected;
@property (nonatomic, copy) NSString *addressString;
@property (nonatomic, copy) NSString *name;
@end

@implementation FakeBTDevice
- (instancetype)init {
    if ((self = [super init])) {
        _addressString = @"aa-bb-cc-dd-ee-01";
        _name = @"Test Headphones";
    }
    return self;
}
@end

static void SetObjectIvar(id object, const char *name, id value) {
    Ivar ivar = class_getInstanceVariable([object class], name);
    if (!ivar) {
        fprintf(stderr, "FATAL: %s ivar %s is missing\n", class_getName([object class]), name);
        exit(2);
    }
    object_setIvar(object, ivar, value);
}

static id GetObjectIvar(id object, const char *name) {
    Ivar ivar = class_getInstanceVariable([object class], name);
    if (!ivar) {
        fprintf(stderr, "FATAL: %s ivar %s is missing\n", class_getName([object class]), name);
        exit(2);
    }
    return object_getIvar(object, ivar);
}

// Matches A2DPSource.m SourceState enum values
enum {
    TestSourceStateIdle = 0,
    TestSourceStateReconnecting = 1,
    TestSourceStateConnecting = 2,
    TestSourceStateRacing = 3,
};

// inheritACLPriority of the next fake source (A2DPSource's own default is YES)
static BOOL gFakeInheritACLPriority = YES;

static A2DPSource *MakeFakeA2DPSource(FakeClassicSession **outSession, FakeAudioGuard **outGuard, NSUUID **outUUID,
                                      NSMutableArray<NSNumber *> *statuses) {
    FakeBTDevice *device = [FakeBTDevice new];
    FakeClassicSession *session = [FakeClassicSession new];
    FakeAudioGuard *guard = [FakeAudioGuard new];
    NSUUID *uuid = [NSUUID UUID];
    A2DPSource *source = [[A2DPSource alloc] initWithDevice:(IOBluetoothDevice *)device mode:SourceModePlay rate:48000 file:nil seconds:0 systemAudio:NO];
    source.inheritACLPriority = gFakeInheritACLPriority;
    NSMutableArray *raceSessions = GetObjectIvar(source, "_raceSessions");
    [raceSessions addObject:session];
    SetObjectIvar(source, "_audioGuard", guard);
    SetObjectIvar(source, "_address", @"aa:bb:cc:dd:ee:01");
    SetObjectIvar(source, "_uuid", uuid);
    source.terminationHandler = ^(int exitCode) {};
    source.statusHandler = ^(LinkStatus status, double rate, int battery) {
        [statuses addObject:@(status)];
    };
    if (outSession) *outSession = session;
    if (outGuard) *outGuard = guard;
    if (outUUID) *outUUID = uuid;
    return source;
}

static void QuietStopSource(A2DPSource *source) {
    *(BOOL *)IvarAddress(source, "_tornDown", "B") = YES;
    [source stopWithReason:@"test cleanup" exitCode:0];
}

static void NoOpA2DPSourceStart(id self, SEL _cmd) {}

// Stands in for -[A2DPSource relinkWithReason:] to count the relinks StreamController asks for
static NSUInteger gRelinkCalls;
static NSString *gLastRelinkReason;
static BOOL CountingRelink(id self, SEL _cmd, NSString *reason) {
    gRelinkCalls++;
    gLastRelinkReason = reason;
    return YES;
}

static int TestPassiveWarmupStateMachine(void) {
    int failures = 0;
    printf("passive-warmup-state-machine\n");
    @try {

    // 1. Passive + inheritACLPriority ON + skipPassiveWarmup NO: 0 -> 2 sends no 40ms openChannel, enters system-first wait, resets timers
    {
        gFakeInheritACLPriority = YES;
        FakeClassicSession *session = nil;
        FakeAudioGuard *guard = nil;
        NSUUID *uuid = nil;
        NSMutableArray<NSNumber *> *statuses = [NSMutableArray array];
        A2DPSource *source = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        source.waitForLink = YES;
        source.skipPassiveWarmup = NO;
        session.linkState = 0;
        [source startRoundPagingAfter:-1];
        // Simulate standing by for 1 hour so a missing timer reset would immediately trip kLinkWaitTimeout (20 s)
        uint64_t oneHourAgo = mach_absolute_time() - BBSecondsToTicks(3600);
        *(uint64_t *)IvarAddress(source, "_roundStartTicks", "Q") = oneHourAgo;
        [source signalTick];  // observes linkState == 0 -> clears _awaitingLinkDown without sending openChannel
        [source signalTick];
        BOOL awaitingDown = *(BOOL *)IvarAddress(source, "_awaitingLinkDown", "B");
        EXPECT(!awaitingDown && session.openChannelCalls == 0 && session.connectDeviceCalls == 0 &&
               statuses.lastObject.integerValue == LinkStatusStandby,
               @"passive system-first standby: no openChannel after link down (awaitingDown=%d, opens=%lu)",
               awaitingDown, (unsigned long)session.openChannelCalls);

        // Wrong UUID and nil UUID must be ignored in passive system-first mode
        session.linkState = 2;
        [source handlePeerConnected:[NSUUID UUID]];
        [source handlePeerConnected:nil];
        NSInteger stateAfterNoise = *(NSInteger *)IvarAddress(source, "_state", "q");
        EXPECT(stateAfterNoise == TestSourceStateConnecting && session.openChannelCalls == 0,
               @"passive system-first ignores unrelated/nil peerConnected events (state=%ld)", (long)stateAfterNoise);

        // Matching target UUID enters waitForSystemConnection and resets round/system timers
        [source handlePeerConnected:uuid];
        NSInteger stateAfterMatch = *(NSInteger *)IvarAddress(source, "_state", "q");
        uint64_t roundStart = *(uint64_t *)IvarAddress(source, "_roundStartTicks", "Q");
        uint64_t sysLink = *(uint64_t *)IvarAddress(source, "_systemLinkTicks", "Q");
        uint64_t audioReady = *(uint64_t *)IvarAddress(source, "_systemAudioReadyTicks", "Q");
        EXPECT(stateAfterMatch == TestSourceStateReconnecting && statuses.lastObject.integerValue == LinkStatusConnecting &&
               session.openChannelCalls == 0 && session.connectDeviceCalls == 0 &&
               SecondsSince(roundStart) < 1.0 && sysLink != 0 && SecondsSince(sysLink) < 1.0 && audioReady == 0,
               @"passive peerConnected match enters system-first wait and resets timers (state=%ld, opens=%lu, roundAge=%.2fs)",
               (long)stateAfterMatch, (unsigned long)session.openChannelCalls, SecondsSince(roundStart));
        QuietStopSource(source);

        // Polling fallback (0.5 s) + 0.3 s settle window before takeOverInPlace
        NSMutableArray<NSNumber *> *pollStatuses = [NSMutableArray array];
        A2DPSource *polled = MakeFakeA2DPSource(&session, &guard, &uuid, pollStatuses);
        polled.waitForLink = YES;
        session.linkState = 0;
        [polled startRoundPagingAfter:-1];
        [polled signalTick];  // linkState 0 -> awaitingLinkDown = NO
        *(uint64_t *)IvarAddress(polled, "_linkPollTicks", "Q") = mach_absolute_time() - BBSecondsToTicks(1.0);
        session.linkState = 2;
        [polled signalTick];
        NSInteger polledState = *(NSInteger *)IvarAddress(polled, "_state", "q");
        NSUInteger waitGen = *(NSUInteger *)IvarAddress(polled, "_systemWaitGeneration", "Q");
        guard.hasDevice = YES;
        guard.hasMusic = YES;
        [polled waitForSystemConnection:waitGen];
        uint64_t readyTicks = *(uint64_t *)IvarAddress(polled, "_systemAudioReadyTicks", "Q");
        NSUInteger cancelsBeforeSettle = session.cancelConnectionCalls;
        *(uint64_t *)IvarAddress(polled, "_systemAudioReadyTicks", "Q") = mach_absolute_time() - BBSecondsToTicks(0.35);
        [polled waitForSystemConnection:waitGen];
        EXPECT(polledState == TestSourceStateReconnecting && readyTicks != 0 && cancelsBeforeSettle == 0 &&
               session.cancelConnectionCalls == 1 && polled.takeover.method == SourceTakeoverInPlace && session.openChannelCalls == 0,
               @"passive 0.5 s poll enters system-first wait, settles 0.3 s, then takes over in place (cancels %lu -> %lu)",
               (unsigned long)cancelsBeforeSettle, (unsigned long)session.cancelConnectionCalls);
        QuietStopSource(polled);
    }

    // 2. Passive + inheritACLPriority OFF or skipPassiveWarmup YES: keeps original 40ms passive grabbing
    {
        FakeClassicSession *session = nil;
        FakeAudioGuard *guard = nil;
        NSUUID *uuid = nil;
        NSMutableArray<NSNumber *> *statuses = [NSMutableArray array];

        gFakeInheritACLPriority = NO;
        A2DPSource *offSource = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        offSource.waitForLink = YES;
        session.linkState = 0;
        [offSource startRoundPagingAfter:-1];
        [offSource signalTick];
        NSInteger offState = *(NSInteger *)IvarAddress(offSource, "_state", "q");
        EXPECT(offState == TestSourceStateConnecting && session.openChannelCalls == 1 && session.lastOpenPSM == 25,
               @"passive with inheritACLPriority OFF sends direct PSM 25 grab (state=%ld, opens=%lu, psm=%u)",
               (long)offState, (unsigned long)session.openChannelCalls, session.lastOpenPSM);
        QuietStopSource(offSource);

        gFakeInheritACLPriority = YES;
        A2DPSource *skipSource = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        skipSource.waitForLink = YES;
        skipSource.skipPassiveWarmup = YES;
        session.linkState = 0;
        [skipSource startRoundPagingAfter:-1];
        [skipSource signalTick];
        NSInteger skipState = *(NSInteger *)IvarAddress(skipSource, "_state", "q");
        EXPECT(skipState == TestSourceStateConnecting && session.openChannelCalls == 1 && session.lastOpenPSM == 25,
               @"passive with skipPassiveWarmup YES sends direct PSM 25 grab (state=%ld, opens=%lu, psm=%u)",
               (long)skipState, (unsigned long)session.openChannelCalls, session.lastOpenPSM);
        QuietStopSource(skipSource);
    }

    // 3. Passive system-first 8 s timeout: no audio device -> no Force=1, fallback to direct race (ACLWarmupSkipped);
    //    HFP-only device -> takeOverInPlace (ACLWarmupSkipped)
    {
        gFakeInheritACLPriority = YES;
        FakeClassicSession *session = nil;
        FakeAudioGuard *guard = nil;
        NSUUID *uuid = nil;
        NSMutableArray<NSNumber *> *statuses = [NSMutableArray array];
        A2DPSource *source = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        source.waitForLink = YES;
        session.linkState = 0;
        [source startRoundPagingAfter:-1];
        [source signalTick];
        session.linkState = 2;
        [source handlePeerConnected:uuid];
        NSUInteger waitGen = *(NSUInteger *)IvarAddress(source, "_systemWaitGeneration", "Q");
        *(uint64_t *)IvarAddress(source, "_systemLinkTicks", "Q") = mach_absolute_time() - BBSecondsToTicks(9.0);
        guard.hasDevice = NO;
        guard.hasMusic = NO;
        [source waitForSystemConnection:waitGen];
        NSInteger stateAfterTimeout = *(NSInteger *)IvarAddress(source, "_state", "q");
        BOOL fellBack = *(BOOL *)IvarAddress(source, "_passiveFallbackToRace", "B");
        [source signalTick];
        EXPECT(session.cancelConnectionCalls == 0 && fellBack && stateAfterTimeout == TestSourceStateRacing &&
               source.takeover.method == SourceTakeoverPassive && source.takeover.warmup == ACLWarmupSkipped &&
               session.openChannelCalls == 1 && session.lastOpenPSM == 25,
               @"passive 8 s timeout without audio device skips Force=1 and falls back to passive grab (cancels=%lu, warmup=%ld, opens=%lu)",
               (unsigned long)session.cancelConnectionCalls, (long)source.takeover.warmup, (unsigned long)session.openChannelCalls);
        QuietStopSource(source);

        // HFP-only device present at 8 s timeout -> takeOverInPlace with ACLWarmupSkipped
        A2DPSource *hfpSource = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        hfpSource.waitForLink = YES;
        session.linkState = 0;
        [hfpSource startRoundPagingAfter:-1];
        [hfpSource signalTick];
        session.linkState = 2;
        [hfpSource handlePeerConnected:uuid];
        NSUInteger hfpGen = *(NSUInteger *)IvarAddress(hfpSource, "_systemWaitGeneration", "Q");
        *(uint64_t *)IvarAddress(hfpSource, "_systemLinkTicks", "Q") = mach_absolute_time() - BBSecondsToTicks(9.0);
        guard.hasDevice = YES;
        guard.hasMusic = NO;
        guard.musicDevice = kAudioObjectUnknown;
        [hfpSource waitForSystemConnection:hfpGen];
        EXPECT(session.cancelConnectionCalls == 1 && hfpSource.takeover.method == SourceTakeoverInPlace &&
               hfpSource.takeover.warmup == ACLWarmupSkipped,
               @"passive 8 s timeout with HFP-only device runs takeOverInPlace with ACLWarmupSkipped (cancels=%lu, warmup=%ld)",
               (unsigned long)session.cancelConnectionCalls, (long)hfpSource.takeover.warmup);
        QuietStopSource(hfpSource);
    }

    // 4. Passive system-first link drops back to 0 while waiting: cleanly returns to Standby without paging or stopping
    {
        gFakeInheritACLPriority = YES;
        FakeClassicSession *session = nil;
        FakeAudioGuard *guard = nil;
        NSUUID *uuid = nil;
        NSMutableArray<NSNumber *> *statuses = [NSMutableArray array];
        A2DPSource *source = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        source.waitForLink = YES;
        session.linkState = 0;
        [source startRoundPagingAfter:-1];
        [source signalTick];
        session.linkState = 2;
        [source handlePeerConnected:uuid];
        NSUInteger waitGen = *(NSUInteger *)IvarAddress(source, "_systemWaitGeneration", "Q");
        *(uint64_t *)IvarAddress(source, "_systemAudioReadyTicks", "Q") = mach_absolute_time();
        session.linkState = 0;
        [source waitForSystemConnection:waitGen];
        BOOL stopping = *(BOOL *)IvarAddress(source, "_stopping", "B");
        NSInteger state = *(NSInteger *)IvarAddress(source, "_state", "q");
        BOOL awaitingDown = *(BOOL *)IvarAddress(source, "_awaitingLinkDown", "B");
        uint64_t sysLink = *(uint64_t *)IvarAddress(source, "_systemLinkTicks", "Q");
        uint64_t audioReady = *(uint64_t *)IvarAddress(source, "_systemAudioReadyTicks", "Q");
        EXPECT(!stopping && state == TestSourceStateConnecting && !awaitingDown && sysLink == 0 && audioReady == 0 &&
               statuses.lastObject.integerValue == LinkStatusStandby && session.connectDeviceCalls == 0 &&
               session.cancelConnectionCalls == 0 && session.openChannelCalls == 0,
               @"passive wait link drop returns cleanly to Standby without paging (stopping=%d, state=%ld, status=%ld)",
               stopping, (long)state, (long)statuses.lastObject.integerValue);
        QuietStopSource(source);
    }

    // 5. Passive in-place Force=1 drops ACL: no paging, marks passiveWarmupDroppedLink=YES + ACLWarmupFailed,
    //    and StreamController consumes skipPassiveWarmup once then clears it (also cleared on connectNow/relink/stop)
    {
        gFakeInheritACLPriority = YES;
        FakeClassicSession *session = nil;
        FakeAudioGuard *guard = nil;
        NSUUID *uuid = nil;
        NSMutableArray<NSNumber *> *statuses = [NSMutableArray array];
        A2DPSource *source = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        source.waitForLink = YES;
        *(BOOL *)IvarAddress(source, "_wasConnected", "B") = YES;  // set by [A2DPSource start] when waitForLink == YES
        __block BOOL terminated = NO;
        __block int terminatedCode = -1;
        source.terminationHandler = ^(int code) {
            terminated = YES;
            terminatedCode = code;
        };
        session.linkState = 0;
        [source startRoundPagingAfter:-1];
        [source signalTick];
        *(NSInteger *)IvarAddress(source, "_state", "q") = TestSourceStateReconnecting;
        *(NSUInteger *)IvarAddress(source, "_takeoverGeneration", "Q") = 1;
        *(uint64_t *)IvarAddress(source, "_takeoverTicks", "Q") = mach_absolute_time();
        *(SourceTakeover *)IvarAddress(source, "_takeover", "{?=") = (SourceTakeover){
            .method = SourceTakeoverInPlace, .warmup = ACLWarmupSucceeded, .warmupMs = 155
        };
        session.linkState = 0;  // ACL dropped during Force=1
        [source takeOverWhenSystemGone:1];
        BOOL finished = SpinUntil(1.0, ^BOOL { return terminated; });
        EXPECT(finished && terminatedCode == 2 && source.passiveWarmupDroppedLink &&
               source.takeover.warmup == ACLWarmupFailed && session.connectDeviceCalls == 0 && session.cancelConnectionCalls == 0,
               @"passive in-place link drop ends without paging and sets passiveWarmupDroppedLink=YES (code=%d, dropped=%d, warmup=%ld, pages=%lu)",
               terminatedCode, source.passiveWarmupDroppedLink, (long)source.takeover.warmup, (unsigned long)session.connectDeviceCalls);

        // StreamController one-shot consumption and resets (swizzle -[A2DPSource start] to avoid live bluetoothd/CoreAudio)
        Method startMethod = class_getInstanceMethod(A2DPSource.class, @selector(start));
        IMP originalStart = method_setImplementation(startMethod, (IMP)NoOpA2DPSourceStart);
        @try {
            FakeBTDevice *device = [FakeBTDevice new];
            StreamController *controller = [[StreamController alloc] initWithDevice:(IOBluetoothDevice *)device virtualDevice:YES];
            [controller start];
            A2DPSource *first = GetObjectIvar(controller, "_session");
            NSUInteger gen1 = *(NSUInteger *)IvarAddress(controller, "_generation", "Q");
            *(BOOL *)IvarAddress(first, "_passiveWarmupDroppedLink", "B") = YES;
            *(uint64_t *)IvarAddress(controller, "_launchTicks", "Q") = mach_absolute_time() - BBSecondsToTicks(5.0);
            [controller session:gen1 endedWithCode:2];
            A2DPSource *second = GetObjectIvar(controller, "_session");
            BOOL skipFlagAfterSecond = *(BOOL *)IvarAddress(controller, "_skipPassiveWarmupNext", "B");
            EXPECT(second && second.waitForLink && second.skipPassiveWarmup && !skipFlagAfterSecond,
                   @"StreamController passes skipPassiveWarmup=YES once after passiveWarmupDroppedLink (wait=%d, skip=%d, nextFlag=%d)",
                   second.waitForLink, second.skipPassiveWarmup, skipFlagAfterSecond);

            NSUInteger gen2 = *(NSUInteger *)IvarAddress(controller, "_generation", "Q");
            *(uint64_t *)IvarAddress(controller, "_launchTicks", "Q") = mach_absolute_time() - BBSecondsToTicks(5.0);
            [controller session:gen2 endedWithCode:5];
            A2DPSource *third = GetObjectIvar(controller, "_session");
            EXPECT(third && third.waitForLink && !third.skipPassiveWarmup,
                   @"StreamController resets skipPassiveWarmup=NO on the following passive session (skip=%d)", third.skipPassiveWarmup);

            // connectNow, relink, and stop all clear _skipPassiveWarmupNext
            *(BOOL *)IvarAddress(third, "_tornDown", "B") = YES;
            *(BOOL *)IvarAddress(controller, "_skipPassiveWarmupNext", "B") = YES;
            [controller connectNow];
            BOOL clearedOnConnect = !*(BOOL *)IvarAddress(controller, "_skipPassiveWarmupNext", "B");
            *(BOOL *)IvarAddress(controller, "_skipPassiveWarmupNext", "B") = YES;
            NSUInteger gen3 = *(NSUInteger *)IvarAddress(controller, "_generation", "Q");
            [controller session:gen3 endedWithCode:SourceExitRelink];
            A2DPSource *relinked = GetObjectIvar(controller, "_session");
            BOOL clearedOnRelink = !*(BOOL *)IvarAddress(controller, "_skipPassiveWarmupNext", "B") && relinked.relinking && !relinked.skipPassiveWarmup;
            *(BOOL *)IvarAddress(relinked, "_tornDown", "B") = YES;
            *(BOOL *)IvarAddress(controller, "_skipPassiveWarmupNext", "B") = YES;
            [controller stopWithCompletion:nil];
            BOOL clearedOnStop = !*(BOOL *)IvarAddress(controller, "_skipPassiveWarmupNext", "B");
            EXPECT(clearedOnConnect && clearedOnRelink && clearedOnStop,
                   @"StreamController clears _skipPassiveWarmupNext on connectNow (%d), relink (%d), and stop (%d)",
                   clearedOnConnect, clearedOnRelink, clearedOnStop);
        } @finally {
            method_setImplementation(startMethod, originalStart);
        }
    }

    // 6. Active connectNow secondary gaps (#2a HFP-only, #2b linkState 1/2 without audio device) + zero regression when OFF
    {
        FakeClassicSession *session = nil;
        FakeAudioGuard *guard = nil;
        NSUUID *uuid = nil;
        NSMutableArray<NSNumber *> *statuses = [NSMutableArray array];

        gFakeInheritACLPriority = YES;
        // #2a: linkState == 2, HFP-only (hasDevice YES, hasMusic NO) -> waits for system music output instead of skipping warmup
        A2DPSource *gap2a = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        session.linkState = 2;
        guard.hasDevice = YES;
        guard.hasMusic = NO;
        [gap2a startRoundPagingAfter:0];
        NSInteger state2a = *(NSInteger *)IvarAddress(gap2a, "_state", "q");
        uint64_t sysLink2a = *(uint64_t *)IvarAddress(gap2a, "_systemLinkTicks", "Q");
        EXPECT(state2a == TestSourceStateReconnecting && session.cancelConnectionCalls == 0 && session.connectDeviceCalls == 0 &&
               sysLink2a != 0 && session.openChannelCalls == 0,
               @"active connectNow #2a (HFP-only) waits for native music output (state=%ld, cancels=%lu, pages=%lu)",
               (long)state2a, (unsigned long)session.cancelConnectionCalls, (unsigned long)session.connectDeviceCalls);
        QuietStopSource(gap2a);

        // #2b (linkState == 2, no audio device): initially waits without paging, then pages once and resets round timer if link drops to 0
        A2DPSource *gap2bLink2 = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        session.linkState = 2;
        guard.hasDevice = NO;
        guard.hasMusic = NO;
        [gap2bLink2 startRoundPagingAfter:0];
        NSInteger state2b2 = *(NSInteger *)IvarAddress(gap2bLink2, "_state", "q");
        uint64_t sysLink2b2 = *(uint64_t *)IvarAddress(gap2bLink2, "_systemLinkTicks", "Q");
        BOOL paged2b2Initial = *(BOOL *)IvarAddress(gap2bLink2, "_systemWaitPaged", "B");
        EXPECT(state2b2 == TestSourceStateReconnecting && session.cancelConnectionCalls == 0 && session.connectDeviceCalls == 0 &&
               !paged2b2Initial && sysLink2b2 != 0 && session.openChannelCalls == 0,
               @"active connectNow #2b (linkState=2, no audio) enters system-first wait without paging (state=%ld, pages=%lu)",
               (long)state2b2, (unsigned long)session.connectDeviceCalls);
        NSUInteger gen2b2 = *(NSUInteger *)IvarAddress(gap2bLink2, "_systemWaitGeneration", "Q");
        *(uint64_t *)IvarAddress(gap2bLink2, "_roundStartTicks", "Q") = mach_absolute_time() - BBSecondsToTicks(5.0);
        session.linkState = 0;
        [gap2bLink2 waitForSystemConnection:gen2b2];
        uint64_t resetRoundStart = *(uint64_t *)IvarAddress(gap2bLink2, "_roundStartTicks", "Q");
        BOOL pagedAfterDrop = *(BOOL *)IvarAddress(gap2bLink2, "_systemWaitPaged", "B");
        uint64_t sysLinkAfterDrop = *(uint64_t *)IvarAddress(gap2bLink2, "_systemLinkTicks", "Q");
        [gap2bLink2 waitForSystemConnection:gen2b2];  // second tick at linkState 0 must not page again
        EXPECT(session.connectDeviceCalls == 1 && pagedAfterDrop && sysLinkAfterDrop == 0 && SecondsSince(resetRoundStart) < 1.0,
               @"active connectNow #2b pages once and resets _roundStartTicks when link drops to 0 (pages=%lu, paged=%d, roundAge=%.2fs)",
               (unsigned long)session.connectDeviceCalls, pagedAfterDrop, SecondsSince(resetRoundStart));
        QuietStopSource(gap2bLink2);

        // #2b (linkState == 1, connecting): pages immediately so connectNow does not wait 20 s on a stalled link setup
        A2DPSource *gap2bLink1 = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        session.linkState = 1;
        guard.hasDevice = NO;
        guard.hasMusic = NO;
        [gap2bLink1 startRoundPagingAfter:0];
        NSInteger state2b1 = *(NSInteger *)IvarAddress(gap2bLink1, "_state", "q");
        uint64_t sysLink2b1 = *(uint64_t *)IvarAddress(gap2bLink1, "_systemLinkTicks", "Q");
        BOOL paged2b1 = *(BOOL *)IvarAddress(gap2bLink1, "_systemWaitPaged", "B");
        EXPECT(state2b1 == TestSourceStateReconnecting && session.cancelConnectionCalls == 0 && session.connectDeviceCalls == 1 &&
               paged2b1 && sysLink2b1 == 0 && session.openChannelCalls == 0,
               @"active connectNow #2b (linkState=1) pages immediately while waiting for system link up (state=%ld, pages=%lu, paged=%d)",
               (long)state2b1, (unsigned long)session.connectDeviceCalls, paged2b1);
        QuietStopSource(gap2bLink1);

        // Relinking always pages regardless of linkState (1/2/3)
        for (NSNumber *ls in @[@1, @2, @3]) {
            A2DPSource *relinkSource = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
            relinkSource.relinking = YES;
            session.linkState = ls.longLongValue;
            guard.hasDevice = NO;
            guard.hasMusic = NO;
            [relinkSource startRoundPagingAfter:0];
            NSInteger relinkState = *(NSInteger *)IvarAddress(relinkSource, "_state", "q");
            BOOL relinkPaged = *(BOOL *)IvarAddress(relinkSource, "_systemWaitPaged", "B");
            EXPECT(relinkState == TestSourceStateReconnecting && session.connectDeviceCalls == 1 && relinkPaged,
                   @"relinking always pages at linkState=%lld (state=%ld, pages=%lu, paged=%d)",
                   ls.longLongValue, (long)relinkState, (unsigned long)session.connectDeviceCalls, relinkPaged);
            QuietStopSource(relinkSource);
        }

        // Zero regression when inheritACLPriority is OFF
        gFakeInheritACLPriority = NO;
        A2DPSource *offHfp = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        session.linkState = 2;
        guard.hasDevice = YES;
        guard.hasMusic = NO;
        [offHfp startRoundPagingAfter:0];
        EXPECT(offHfp.takeover.method == SourceTakeoverInPlace && session.cancelConnectionCalls == 1,
               @"inheritACLPriority OFF keeps immediate takeOverInPlace for HFP-only link (method=%ld, cancels=%lu)",
               (long)offHfp.takeover.method, (unsigned long)session.cancelConnectionCalls);
        QuietStopSource(offHfp);

        A2DPSource *offLink2 = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        session.linkState = 2;
        guard.hasDevice = NO;
        [offLink2 startRoundPagingAfter:0];
        NSInteger offLink2State = *(NSInteger *)IvarAddress(offLink2, "_state", "q");
        EXPECT(offLink2State == TestSourceStateConnecting && session.connectDeviceCalls == 1,
               @"inheritACLPriority OFF keeps original race path for linkState=2 without audio (state=%ld, pages=%lu)",
               (long)offLink2State, (unsigned long)session.connectDeviceCalls);
        QuietStopSource(offLink2);
    }

    // 7. M2: Passive in-place takeover failure via restartRound sets passiveWarmupDroppedLink=YES and degrades next round once;
    //    non-in-place passive restartRound and normal user Stop do not set it
    {
        gFakeInheritACLPriority = YES;
        FakeClassicSession *session = nil;
        FakeAudioGuard *guard = nil;
        NSUUID *uuid = nil;
        NSMutableArray<NSNumber *> *statuses = [NSMutableArray array];
        A2DPSource *inPlaceFail = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        inPlaceFail.waitForLink = YES;
        *(BOOL *)IvarAddress(inPlaceFail, "_wasConnected", "B") = YES;
        __block BOOL terminated = NO;
        __block int terminatedCode = -1;
        inPlaceFail.terminationHandler = ^(int code) {
            terminated = YES;
            terminatedCode = code;
        };
        session.linkState = 0;
        [inPlaceFail startRoundPagingAfter:-1];
        *(BOOL *)IvarAddress(inPlaceFail, "_inPlace", "B") = YES;
        *(SourceTakeover *)IvarAddress(inPlaceFail, "_takeover", "{?=") = (SourceTakeover){
            .method = SourceTakeoverInPlace, .warmup = ACLWarmupSucceeded, .warmupMs = 150
        };
        [inPlaceFail restartRound:@"grabbed a fake signaling channel, no response to DISCOVER within 1.5 s"];
        BOOL finished = SpinUntil(1.0, ^BOOL { return terminated; });
        EXPECT(finished && terminatedCode == 2 && inPlaceFail.passiveWarmupDroppedLink &&
               inPlaceFail.takeover.warmup == ACLWarmupFailed && session.connectDeviceCalls == 0 && session.cancelConnectionCalls == 0,
               @"passive in-place restartRound sets passiveWarmupDroppedLink=YES and ACLWarmupFailed (code=%d, dropped=%d, warmup=%ld)",
               terminatedCode, inPlaceFail.passiveWarmupDroppedLink, (long)inPlaceFail.takeover.warmup);

        // StreamController consumes passiveWarmupDroppedLink from the failed in-place session as one-shot skipPassiveWarmup
        Method startMethod = class_getInstanceMethod(A2DPSource.class, @selector(start));
        IMP originalStart = method_setImplementation(startMethod, (IMP)NoOpA2DPSourceStart);
        @try {
            FakeBTDevice *device = [FakeBTDevice new];
            StreamController *controller = [[StreamController alloc] initWithDevice:(IOBluetoothDevice *)device virtualDevice:YES];
            [controller start];
            NSUInteger gen = *(NSUInteger *)IvarAddress(controller, "_generation", "Q");
            SetObjectIvar(controller, "_session", inPlaceFail);
            *(uint64_t *)IvarAddress(controller, "_launchTicks", "Q") = mach_absolute_time() - BBSecondsToTicks(5.0);
            [controller session:gen endedWithCode:2];
            A2DPSource *next = GetObjectIvar(controller, "_session");
            BOOL nextFlag = *(BOOL *)IvarAddress(controller, "_skipPassiveWarmupNext", "B");
            EXPECT(next && next.waitForLink && next.skipPassiveWarmup && !nextFlag,
                   @"StreamController consumes one-shot skipPassiveWarmup after passive in-place restartRound (skip=%d, nextFlag=%d)",
                   next.skipPassiveWarmup, nextFlag);
            *(BOOL *)IvarAddress(next, "_tornDown", "B") = YES;
            [controller stopWithCompletion:nil];
        } @finally {
            method_setImplementation(startMethod, originalStart);
        }

        // Non-in-place passive restartRound leaves passiveWarmupDroppedLink=NO
        A2DPSource *nonInPlace = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        nonInPlace.waitForLink = YES;
        *(BOOL *)IvarAddress(nonInPlace, "_tornDown", "B") = YES;
        [nonInPlace startRoundPagingAfter:-1];
        [nonInPlace restartRound:@"not grabbed within 6 s after the link came up"];
        EXPECT(!nonInPlace.passiveWarmupDroppedLink,
               @"passive non-in-place restartRound leaves passiveWarmupDroppedLink=NO (dropped=%d)",
               nonInPlace.passiveWarmupDroppedLink);

        // Normal user Stop after _inPlace=YES leaves passiveWarmupDroppedLink=NO
        A2DPSource *userStop = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        userStop.waitForLink = YES;
        *(BOOL *)IvarAddress(userStop, "_tornDown", "B") = YES;
        [userStop startRoundPagingAfter:-1];
        *(BOOL *)IvarAddress(userStop, "_inPlace", "B") = YES;
        [userStop stopWithReason:@"disabled" exitCode:0];
        EXPECT(!userStop.passiveWarmupDroppedLink,
               @"normal Stop on passive in-place session leaves passiveWarmupDroppedLink=NO (dropped=%d)",
               userStop.passiveWarmupDroppedLink);
    }

    // 8. m1: passiveSystemFirstTick throttles to 0.5 s even when initial linkState query fails (< 0)
    {
        gFakeInheritACLPriority = YES;
        FakeClassicSession *session = nil;
        FakeAudioGuard *guard = nil;
        NSUUID *uuid = nil;
        NSMutableArray<NSNumber *> *statuses = [NSMutableArray array];
        A2DPSource *source = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        source.waitForLink = YES;
        session.linkState = -1;
        [source startRoundPagingAfter:-1];
        [source signalTick];
        NSUInteger callsAfterFirst = session.linkStateCalls;
        [source signalTick];
        NSUInteger callsWithinWindow = session.linkStateCalls;
        *(uint64_t *)IvarAddress(source, "_linkPollTicks", "Q") = mach_absolute_time() - BBSecondsToTicks(0.6);
        [source signalTick];
        NSUInteger callsAfterWindow = session.linkStateCalls;
        EXPECT(callsAfterFirst == 1 && callsWithinWindow == 1 && callsAfterWindow == 2,
               @"passiveSystemFirstTick throttles linkState=-1 polls to 0.5 s (%lu -> %lu -> %lu)",
               (unsigned long)callsAfterFirst, (unsigned long)callsWithinWindow, (unsigned long)callsAfterWindow);
        QuietStopSource(source);
    }

    // 9. m2 & m3: XPC error (-1) and non-2 transient states in takeOverWhenSystemGone and waitForSystemConnection
    {
        gFakeInheritACLPriority = YES;
        FakeClassicSession *session = nil;
        FakeAudioGuard *guard = nil;
        NSUUID *uuid = nil;
        NSMutableArray<NSNumber *> *statuses = [NSMutableArray array];

        // m2: takeOverWhenSystemGone with linkState == -1 within 0.8 s keeps polling and does not set passiveWarmupDroppedLink
        A2DPSource *xpcErr = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        xpcErr.waitForLink = YES;
        [xpcErr startRoundPagingAfter:-1];
        *(NSInteger *)IvarAddress(xpcErr, "_state", "q") = TestSourceStateReconnecting;
        *(NSUInteger *)IvarAddress(xpcErr, "_takeoverGeneration", "Q") = 1;
        *(uint64_t *)IvarAddress(xpcErr, "_takeoverTicks", "Q") = mach_absolute_time();
        session.linkState = -1;
        guard.hasDevice = YES;
        [xpcErr takeOverWhenSystemGone:1];
        BOOL stoppingMid = *(BOOL *)IvarAddress(xpcErr, "_stopping", "B");
        NSInteger stateMid = *(NSInteger *)IvarAddress(xpcErr, "_state", "q");
        EXPECT(!stoppingMid && stateMid == TestSourceStateReconnecting && !xpcErr.passiveWarmupDroppedLink,
               @"takeOverWhenSystemGone keeps polling on linkState=-1 within window (stopping=%d, state=%ld, dropped=%d)",
               stoppingMid, (long)stateMid, xpcErr.passiveWarmupDroppedLink);
        // Past 0.8 s timeout with linkState == -1: proceeds with takeover attempt without falsely setting passiveWarmupDroppedLink
        *(BOOL *)IvarAddress(xpcErr, "_awaitingLinkDown", "B") = NO;
        *(uint64_t *)IvarAddress(xpcErr, "_takeoverTicks", "Q") = mach_absolute_time() - BBSecondsToTicks(1.0);
        [xpcErr takeOverWhenSystemGone:1];
        BOOL inPlaceAfterTimeout = *(BOOL *)IvarAddress(xpcErr, "_inPlace", "B");
        NSInteger stateAfterTimeout = *(NSInteger *)IvarAddress(xpcErr, "_state", "q");
        EXPECT(inPlaceAfterTimeout && stateAfterTimeout == TestSourceStateRacing && !xpcErr.passiveWarmupDroppedLink,
               @"takeOverWhenSystemGone timeout on linkState=-1 continues takeover without setting passiveWarmupDroppedLink (inPlace=%d, state=%ld, dropped=%d)",
               inPlaceAfterTimeout, (long)stateAfterTimeout, xpcErr.passiveWarmupDroppedLink);
        QuietStopSource(xpcErr);

        // m2: passive transient state 3 waits within window, ends with passiveWarmupDroppedLink=YES after window
        A2DPSource *transient = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        transient.waitForLink = YES;
        *(BOOL *)IvarAddress(transient, "_tornDown", "B") = YES;
        [transient startRoundPagingAfter:-1];
        *(NSInteger *)IvarAddress(transient, "_state", "q") = TestSourceStateReconnecting;
        *(NSUInteger *)IvarAddress(transient, "_takeoverGeneration", "Q") = 1;
        *(uint64_t *)IvarAddress(transient, "_takeoverTicks", "Q") = mach_absolute_time();
        session.linkState = 3;
        [transient takeOverWhenSystemGone:1];
        BOOL stoppingTransient = *(BOOL *)IvarAddress(transient, "_stopping", "B");
        *(uint64_t *)IvarAddress(transient, "_takeoverTicks", "Q") = mach_absolute_time() - BBSecondsToTicks(1.0);
        [transient takeOverWhenSystemGone:1];
        BOOL stoppingExpired = *(BOOL *)IvarAddress(transient, "_stopping", "B");
        EXPECT(!stoppingTransient && stoppingExpired && transient.passiveWarmupDroppedLink,
               @"passive takeOverWhenSystemGone waits on transient state 3 then ends after window (midStop=%d, endStop=%d, dropped=%d)",
               stoppingTransient, stoppingExpired, transient.passiveWarmupDroppedLink);

        // m3: passive waitForSystemConnection skips judgement on linkState=-1 and blocks takeOverInPlace on non-2 state
        A2DPSource *waitGuard = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        waitGuard.waitForLink = YES;
        session.linkState = 0;
        [waitGuard startRoundPagingAfter:-1];
        [waitGuard signalTick];
        session.linkState = 2;
        [waitGuard handlePeerConnected:uuid];
        NSUInteger waitGen = *(NSUInteger *)IvarAddress(waitGuard, "_systemWaitGeneration", "Q");
        uint64_t oldReady = mach_absolute_time() - BBSecondsToTicks(0.5);
        *(uint64_t *)IvarAddress(waitGuard, "_systemAudioReadyTicks", "Q") = oldReady;
        guard.hasDevice = YES;
        guard.hasMusic = YES;
        session.linkState = -1;
        [waitGuard waitForSystemConnection:waitGen];
        uint64_t readyAfterErr = *(uint64_t *)IvarAddress(waitGuard, "_systemAudioReadyTicks", "Q");
        NSInteger stateAfterErr = *(NSInteger *)IvarAddress(waitGuard, "_state", "q");
        session.linkState = 1;
        [waitGuard waitForSystemConnection:waitGen];
        uint64_t readyAfterTransient = *(uint64_t *)IvarAddress(waitGuard, "_systemAudioReadyTicks", "Q");
        EXPECT(readyAfterErr == oldReady && stateAfterErr == TestSourceStateReconnecting &&
               session.cancelConnectionCalls == 0 && readyAfterTransient == 0,
               @"passive waitForSystemConnection preserves state on linkState=-1 and skips takeOverInPlace on non-2 (cancels=%lu, ready=%llu)",
               (unsigned long)session.cancelConnectionCalls, readyAfterTransient);
        QuietStopSource(waitGuard);
    }

    // 10. m4: peerConnectedHandler 0.3 s grace period when bluetoothd linkState is still 0, and immediate Standby once confirmed
    {
        gFakeInheritACLPriority = YES;
        FakeClassicSession *session = nil;
        FakeAudioGuard *guard = nil;
        NSUUID *uuid = nil;
        NSMutableArray<NSNumber *> *statuses = [NSMutableArray array];

        // Case A: linkState stays 0 -> stays Reconnecting within < 0.3 s, drops to Standby at >= 0.3 s
        A2DPSource *grace = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        grace.waitForLink = YES;
        session.linkState = 0;
        [grace startRoundPagingAfter:-1];
        [grace signalTick];
        [grace handlePeerConnected:uuid];  // linkState is still 0
        NSInteger stateInGrace = *(NSInteger *)IvarAddress(grace, "_state", "q");
        BOOL confirmedInGrace = *(BOOL *)IvarAddress(grace, "_passiveLinkConfirmed", "B");
        NSUInteger waitGen = *(NSUInteger *)IvarAddress(grace, "_systemWaitGeneration", "Q");
        *(uint64_t *)IvarAddress(grace, "_systemLinkTicks", "Q") = mach_absolute_time() - BBSecondsToTicks(0.35);
        [grace waitForSystemConnection:waitGen];
        NSInteger stateAfterGrace = *(NSInteger *)IvarAddress(grace, "_state", "q");
        EXPECT(stateInGrace == TestSourceStateReconnecting && !confirmedInGrace &&
               stateAfterGrace == TestSourceStateConnecting && statuses.lastObject.integerValue == LinkStatusStandby,
               @"peerConnected grace holds Reconnecting <0.3 s on linkState=0 and returns to Standby >=0.3 s (in=%ld, after=%ld)",
               (long)stateInGrace, (long)stateAfterGrace);
        QuietStopSource(grace);

        // Case B: linkState transitions 0 -> 2 (confirmed) -> 0 immediately returns to Standby even within < 0.3 s
        A2DPSource *confirmed = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        confirmed.waitForLink = YES;
        session.linkState = 0;
        [confirmed startRoundPagingAfter:-1];
        [confirmed signalTick];
        [confirmed handlePeerConnected:uuid];  // still 0, within grace
        NSUInteger confGen = *(NSUInteger *)IvarAddress(confirmed, "_systemWaitGeneration", "Q");
        session.linkState = 2;
        [confirmed waitForSystemConnection:confGen];
        BOOL sawLink2 = *(BOOL *)IvarAddress(confirmed, "_passiveLinkConfirmed", "B");
        session.linkState = 0;
        [confirmed waitForSystemConnection:confGen];
        NSInteger stateAfterConfirmedDrop = *(NSInteger *)IvarAddress(confirmed, "_state", "q");
        EXPECT(sawLink2 && stateAfterConfirmedDrop == TestSourceStateConnecting &&
               statuses.lastObject.integerValue == LinkStatusStandby,
               @"after confirming linkState=2, dropping to 0 returns immediately to Standby (confirmed=%d, state=%ld)",
               sawLink2, (long)stateAfterConfirmedDrop);
        QuietStopSource(confirmed);
    }

    // 11. m5: Standby OFF->ON toggle blocks stale in-flight openChannel responses; initial linkState=2 standby stays awaitingLinkDown
    {
        FakeClassicSession *session = nil;
        FakeAudioGuard *guard = nil;
        NSUUID *uuid = nil;
        NSMutableArray<NSNumber *> *statuses = [NSMutableArray array];

        gFakeInheritACLPriority = NO;
        A2DPSource *toggled = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        toggled.waitForLink = YES;
        session.linkState = 0;
        [toggled startRoundPagingAfter:-1];
        [toggled signalTick];  // sends openChannel in legacy OFF mode
        ChannelOpenHandler staleHandler = session.lastOpenHandler;
        EXPECT(session.openChannelCalls == 1 && staleHandler != nil,
               @"legacy passive standby queued an openChannel request before OFF->ON toggle (opens=%lu)",
               (unsigned long)session.openChannelCalls);

        // Dynamically toggle inheritACLPriority OFF -> ON on the same standby instance (as StreamController hands it on)
        gFakeInheritACLPriority = YES;
        toggled.inheritACLPriority = YES;
        // 1) Stale refusal (454) must NOT trigger linkReady / Racing
        if (staleHandler) staleHandler(454, 0, 0, -1);
        NSInteger stateAfterStaleRefusal = *(NSInteger *)IvarAddress(toggled, "_state", "q");
        // 2) Stale success (0) must close fd and channel without entering Racing / SignalReady
        int pipeFDs[2] = {-1, -1};
        BOOL pipeOK = pipe(pipeFDs) == 0;
        if (staleHandler && pipeOK) staleHandler(0, 0x0042, 672, pipeFDs[0]);
        NSInteger stateAfterStaleSuccess = *(NSInteger *)IvarAddress(toggled, "_state", "q");
        BOOL fdClosed = pipeOK && fcntl(pipeFDs[0], F_GETFD) == -1 && errno == EBADF;
        if (pipeOK) close(pipeFDs[1]);
        EXPECT(stateAfterStaleRefusal == TestSourceStateConnecting && stateAfterStaleSuccess == TestSourceStateConnecting &&
               session.closeChannelCalls == 1 && fdClosed,
               @"standby OFF->ON toggle ignores stale openChannel refusal/success and closes stale channel (refState=%ld, okState=%ld, closes=%lu, fdClosed=%d)",
               (long)stateAfterStaleRefusal, (long)stateAfterStaleSuccess, (unsigned long)session.closeChannelCalls, fdClosed);
        QuietStopSource(toggled);

        // Initial linkState == 2 in passive standby must stay awaitingLinkDown=YES and never take over
        A2DPSource *alreadyUp = MakeFakeA2DPSource(&session, &guard, &uuid, statuses);
        alreadyUp.waitForLink = YES;
        session.linkState = 2;
        guard.hasDevice = YES;
        guard.hasMusic = YES;
        [alreadyUp startRoundPagingAfter:-1];
        [alreadyUp signalTick];
        BOOL awaitingDown = *(BOOL *)IvarAddress(alreadyUp, "_awaitingLinkDown", "B");
        NSInteger upState = *(NSInteger *)IvarAddress(alreadyUp, "_state", "q");
        EXPECT(awaitingDown && upState == TestSourceStateConnecting && statuses.lastObject.integerValue == LinkStatusStandby &&
               session.cancelConnectionCalls == 0 && session.openChannelCalls == 0,
               @"initial linkState=2 passive standby stays awaitingLinkDown without taking over (awaitingDown=%d, state=%ld, cancels=%lu)",
               awaitingDown, (long)upState, (unsigned long)session.cancelConnectionCalls);
        QuietStopSource(alreadyUp);
    }

    // 12. StreamController.inheritACLPriority: YES by default and handed to every session; set before start (as AppModel injects
    //     the setting) or to the value it already has, it relinks nothing; a change while running hands it to the current
    //     session, clears _skipPassiveWarmupNext and relinks once; after stop it relinks nothing
    {
        Method startMethod = class_getInstanceMethod(A2DPSource.class, @selector(start));
        IMP originalStart = method_setImplementation(startMethod, (IMP)NoOpA2DPSourceStart);
        Method relinkMethod = class_getInstanceMethod(A2DPSource.class, @selector(relinkWithReason:));
        IMP originalRelink = method_setImplementation(relinkMethod, (IMP)CountingRelink);
        gRelinkCalls = 0;
        gLastRelinkReason = nil;
        @try {
            A2DPSource *plain = [[A2DPSource alloc] initWithDevice:(IOBluetoothDevice *)[FakeBTDevice new] mode:SourceModePlay rate:48000
                                                              file:nil seconds:0 systemAudio:NO];
            FakeBTDevice *device = [FakeBTDevice new];
            StreamController *controller = [[StreamController alloc] initWithDevice:(IOBluetoothDevice *)device virtualDevice:YES];
            BOOL defaultsOn = plain.inheritACLPriority && controller.inheritACLPriority;
            controller.inheritACLPriority = YES;
            controller.inheritACLPriority = NO;
            controller.inheritACLPriority = YES;
            NSUInteger relinksBeforeStart = gRelinkCalls;
            [controller start];
            A2DPSource *first = GetObjectIvar(controller, "_session");
            controller.inheritACLPriority = YES;
            EXPECT(defaultsOn && relinksBeforeStart == 0 && first && first.inheritACLPriority && gRelinkCalls == 0,
                   @"inheritACLPriority YES by default, handed to the session, no relink before start or for the same value (default=%d, relinks=%lu)",
                   defaultsOn, (unsigned long)gRelinkCalls);

            *(BOOL *)IvarAddress(controller, "_skipPassiveWarmupNext", "B") = YES;
            controller.inheritACLPriority = NO;
            BOOL clearedOnChange = !*(BOOL *)IvarAddress(controller, "_skipPassiveWarmupNext", "B");
            EXPECT(gRelinkCalls == 1 && clearedOnChange && !first.inheritACLPriority && [gLastRelinkReason containsString:@"turned off"],
                   @"turning inheritACLPriority off while running relinks once, clears _skipPassiveWarmupNext and reaches the session (relinks=%lu, cleared=%d, session=%d)",
                   (unsigned long)gRelinkCalls, clearedOnChange, first.inheritACLPriority);

            NSUInteger generation = *(NSUInteger *)IvarAddress(controller, "_generation", "Q");
            [controller session:generation endedWithCode:SourceExitRelink];
            A2DPSource *relinked = GetObjectIvar(controller, "_session");
            EXPECT(relinked && relinked != first && relinked.relinking && !relinked.inheritACLPriority,
                   @"the session after the relink starts with inheritACLPriority off (relinking=%d, inherit=%d)",
                   relinked.relinking, relinked.inheritACLPriority);

            *(BOOL *)IvarAddress(relinked, "_tornDown", "B") = YES;
            [controller stopWithCompletion:nil];
            controller.inheritACLPriority = YES;
            EXPECT(gRelinkCalls == 1 && controller.inheritACLPriority, @"a change after stop relinks nothing (relinks=%lu)", (unsigned long)gRelinkCalls);
        } @finally {
            method_setImplementation(relinkMethod, originalRelink);
            method_setImplementation(startMethod, originalStart);
            gLastRelinkReason = nil;
        }
    }

    } @finally {
        gFakeInheritACLPriority = YES;
    }
    return failures;
}

#pragma mark - Queue depth warm-up after a start (GitHub issue #19)

// Capture queue above its normal cadence after START, in packets, the way the headphones in issue #19 make it build up: writes
// block for the first blockSeconds while the headphones fill their buffer, the queue peaks at peakSeconds then (Bathys: 117-181
// ms with the pre-START backlog dropped, SystemAudioSource dropBacklog) and drains at catch-up pace, 0.15 s per second
// (kPaceCatchUpRate 1.15). congestedFrom >= 0: from then on the link takes nothing and the queue stays at peakSeconds.
// Packets of adaptive SBC at 44.1 kHz: 5 frames of 128 samples (14.5 ms) in a 1021-byte packet
static const double kWarmupPacketSeconds = 640.0 / 44100;

static NSUInteger StartBacklogDepth(double t, double blockSeconds, double peakSeconds, double congestedFrom) {
    double queued;
    if (congestedFrom >= 0 && t >= congestedFrom) {
        queued = peakSeconds;
    } else if (t < blockSeconds) {
        queued = peakSeconds * t / blockSeconds;
    } else {
        queued = MAX(0, peakSeconds - 0.15 * (t - blockSeconds));
    }
    return (NSUInteger)(queued / kWarmupPacketSeconds);
}

typedef struct {
    double endedAt, depthAtEnd;
    NSUInteger heldDepth;      // highest measured depth reported as 0 before the warm-up ended
    NSUInteger reportedBefore; // highest depth reported before the warm-up ended (must be 0)
    BOOL passedThrough;        // every report after the end is the measured depth
    double lowestKbps, firstDropAt;
} WarmupRun;

// One stream from startAt to endAt on 2 ms adaptive bitrate ticks, as MediaStreamer pump drives it, with the measured depth
// from depthAt and the first packet out at the first tick. Simulated time
static WarmupRun RunWarmup(id<A2DPEncoder> encoder, double startAt, double endAt, BOOL waitForDrain, NSUInteger (^depthAt)(double t)) {
    const double dt = 0.002;
    WarmupRun run = { .lowestKbps = encoder.bitrateKbps, .firstDropAt = -1, .passedThrough = YES };
    double startKbps = encoder.bitrateKbps;
    MediaStreamerDepthWarmup warmup = MediaStreamerDepthWarmupBegin(startAt, waitForDrain);
    long ticks = lround((endAt - startAt) / dt);
    for (long n = 1; n <= ticks; n++) {
        double elapsed = startAt + n * dt;
        NSUInteger measured = depthAt(n * dt);
        BOOL wasWarm = warmup.endedAt < 0;
        NSUInteger reported = MediaStreamerDepthWarmupFilter(&warmup, elapsed, measured, YES);
        if (wasWarm && warmup.endedAt < 0) {
            run.heldDepth = MAX(run.heldDepth, measured);
            run.reportedBefore = MAX(run.reportedBefore, reported);
        } else if (reported != measured) {
            run.passedThrough = NO;
        }
        [encoder tickAdaptiveBitrate:dt queueDepth:reported];
        if (encoder.bitrateKbps < startKbps && run.firstDropAt < 0) run.firstDropAt = elapsed;
        run.lowestKbps = MIN(run.lowestKbps, encoder.bitrateKbps);
    }
    run.endedAt = warmup.endedAt;
    run.depthAtEnd = warmup.depthAtEnd;
    return run;
}

// The first tick at or after from where depthAt reads 0 (-1 never before until)
static double FirstDrained(double from, double until, NSUInteger (^depthAt)(double t)) {
    const double dt = 0.002;
    for (long n = lround(from / dt); n * dt < until; n++) {
        if (depthAt(n * dt) == 0) return n * dt;
    }
    return -1;
}

// Adaptive SBC XQ at 44.1 kHz, as on the Ruark MR1 in issue #19 (top tier 507 kbps)
static id<A2DPEncoder> MakeWarmupSbcEncoder(NSString *key) {
    A2DPCodec *codec = [A2DPCodec codecWithID:CodecIDSBC];
    CodecOptions *options = [CodecOptions new];
    options.deviceAddress = key;
    options.sbcXQ = YES;
    options.sbcAdaptive = YES;
    CodecConfiguration *configuration = [codec configurationForCapability:codec.fullCapabilityElement sampleRate:44100 options:options];
    NSString *error = nil;
    id<A2DPEncoder> encoder = configuration ? [codec encoderForConfiguration:configuration outMTU:kOutMTU options:options error:&error] : nil;
    return [encoder respondsToSelector:@selector(tickAdaptiveBitrate:queueDepth:)] ? encoder : nil;
}

// MediaStreamerDepthWarmup with adaptive SBC (BitrateAdapter) at 44.1 kHz, in simulated time:
// 1. Writes block 0.5 s after START and the queue drains at 1.15x: still 7 packets at 1 s, which with the former fixed 1 s
//    warm-up dropped 507 -> 364 kbps at once and 298 half a second later (issue #19). Now nothing is reported until the queue
//    has drained, the warm-up ends at the first depth of 0 after 1 s, and every depth after that goes through as measured.
//    A 0 before any packet went out does not end it
// 2. The queue never drains (congestion from the start): the warm-up ends at the 3 s limit and adaptive bitrate steps down
//    at once; a queue that drained once ends it there, and congestion right after is reported, not held until 3 s
// 3. A resume from idle (pause, then start) waits for its own start backlog again: the same start twice on one encoder keeps
//    the top tier. MediaStreamer start arms the warm-up for live capture on every start, also after one that ended, and keeps
//    the fixed 1 s for file playback
static int TestDepthWarmup(void) {
    int failures = 0;
    printf("depth-warmup\n");
    NSUInteger (^startBacklog)(double) = ^NSUInteger(double t) { return StartBacklogDepth(t, 0.5, 0.18, -1); };
    double drainedAt = FirstDrained(1.0, 3.0, startBacklog);
    EXPECT(startBacklog(1.0) >= 6 && drainedAt > 1.0 && drainedAt < 3.0,
           @"model: %lu packets queued 1 s after START (issue #19: 7), drained at %.3f s", (unsigned long)startBacklog(1.0), drainedAt);

    @autoreleasepool {
        id<A2DPEncoder> fixed = MakeWarmupSbcEncoder(@"unit/depth-warmup/fixed");
        if (!fixed) {
            EXPECT(NO, @"adaptive SBC encoder at 44.1 kHz");
            return failures;
        }
        double top = fixed.bitrateKbps;
        EXPECT(top > 500 && top < 510, @"adaptive SBC XQ at 44.1 kHz starts at %.1f kbps (issue #19: 507)", top);
        WarmupRun old = RunWarmup(fixed, 0, 12, NO, startBacklog);
        EXPECT(old.firstDropAt >= 1.0 && old.firstDropAt < 1.01 && old.lowestKbps < top,
               @"the former fixed 1 s warm-up: %.0f -> %.0f kbps from %.3f s (the bug this guards against)", top, old.lowestKbps,
               old.firstDropAt);
    }
    @autoreleasepool {
        id<A2DPEncoder> sbc = MakeWarmupSbcEncoder(@"unit/depth-warmup/drain");
        double top = sbc.bitrateKbps;
        WarmupRun run = RunWarmup(sbc, 0, 12, YES, startBacklog);
        EXPECT(run.reportedBefore == 0 && run.heldDepth >= 6, @"depth 0 reported while the start backlog drains (up to %lu packets held back)",
               (unsigned long)run.heldDepth);
        EXPECT(fabs(run.endedAt - drainedAt) < 1e-9 && run.depthAtEnd == 0,
               @"warm-up ended at the first depth of 0 after 1 s (%.3f s, drained at %.3f s)", run.endedAt, drainedAt);
        EXPECT(run.passedThrough, @"every depth after the warm-up is reported as measured");
        EXPECT(run.firstDropAt < 0 && run.lowestKbps == top, @"adaptive SBC stays at %.0f kbps (lowest %.0f)", top, run.lowestKbps);
    }
    MediaStreamerDepthWarmup early = MediaStreamerDepthWarmupBegin(0, YES);
    NSUInteger before = MediaStreamerDepthWarmupFilter(&early, 1.0, 0, NO);
    BOOL heldWithoutPacket = early.endedAt < 0;
    NSUInteger after = MediaStreamerDepthWarmupFilter(&early, 1.002, 0, YES);
    EXPECT(before == 0 && heldWithoutPacket && after == 0 && fabs(early.endedAt - 1.002) < 1e-9,
           @"a 0 before the first packet went out does not end the warm-up, the next one does (ended at %.3f s)", early.endedAt);

    @autoreleasepool {
        id<A2DPEncoder> sbc = MakeWarmupSbcEncoder(@"unit/depth-warmup/congested");
        double top = sbc.bitrateKbps;
        WarmupRun run = RunWarmup(sbc, 0, 4, YES, ^NSUInteger(double t) { return StartBacklogDepth(t, 0.5, 0.18, 0.3); });
        EXPECT(run.endedAt >= 3.0 && run.endedAt < 3.0 + 0.002 + 1e-9 && run.depthAtEnd >= 6,
               @"a queue that never drains ends the warm-up at the 3 s limit (%.3f s, depth %.0f reported)", run.endedAt, run.depthAtEnd);
        EXPECT(run.reportedBefore == 0 && run.passedThrough, @"depth 0 until the limit, as measured from it");
        EXPECT(run.firstDropAt >= 3.0 && run.firstDropAt < 3.01 && run.lowestKbps < top,
               @"adaptive SBC steps down at the limit (%.0f -> %.0f kbps at %.3f s)", top, run.lowestKbps, run.firstDropAt);
    }
    @autoreleasepool {
        id<A2DPEncoder> sbc = MakeWarmupSbcEncoder(@"unit/depth-warmup/drained-then-congested");
        double top = sbc.bitrateKbps;
        WarmupRun run = RunWarmup(sbc, 0, 4, YES, ^NSUInteger(double t) { return t < 1.2 ? (NSUInteger)0 : (NSUInteger)7; });
        EXPECT(fabs(run.endedAt - 1.0) < 0.003 && run.passedThrough, @"a drained queue ends the warm-up at 1 s (%.3f s)", run.endedAt);
        EXPECT(run.firstDropAt >= 1.2 && run.firstDropAt < 1.21 && run.lowestKbps < top,
               @"congestion right after is reported at once (%.0f -> %.0f kbps at %.3f s), not held until 3 s", top, run.lowestKbps,
               run.firstDropAt);
    }
    @autoreleasepool {
        id<A2DPEncoder> sbc = MakeWarmupSbcEncoder(@"unit/depth-warmup/resume");
        double top = sbc.bitrateKbps;
        WarmupRun first = RunWarmup(sbc, 0, 12, YES, startBacklog);
        // Paused at 12 s (idle suspend), started again: MediaStreamer start keeps the elapsed time of the audio sent so far
        WarmupRun resumed = RunWarmup(sbc, 12, 24, YES, startBacklog);
        EXPECT(first.firstDropAt < 0 && resumed.firstDropAt < 0 && resumed.lowestKbps == top,
               @"resumed from idle: the warm-up waits for the new start backlog again, %.0f kbps kept (lowest %.0f)", top, resumed.lowestKbps);
        EXPECT(resumed.reportedBefore == 0 && fabs(resumed.endedAt - (12 + drainedAt)) < 1e-6,
               @"resumed warm-up ended %.3f s after the resume (first start: %.3f s)", resumed.endedAt - 12, first.endedAt);
    }

    // MediaStreamer start arms it: on every start for live capture, fixed for file playback. Nothing is captured, so no packet
    // goes out and the warm-up cannot end while the streamer runs; read with the media thread joined (pause)
    int fds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        EXPECT(NO, @"socketpair (errno %d)", errno);
        return failures;
    }
    @autoreleasepool {
        L2CAPSocket *socket = [[L2CAPSocket alloc] initWithFD:fds[0] outMTU:kOutMTU];
        NSString *error = nil;
        id<A2DPEncoder> encoder = MakeEncoder(CodecIDLDAC, 48000, @"unit/depth-warmup/streamer", &error);
        SystemAudioSource *capture = MakeCaptureSource(48000);
        MediaStreamer *streamer = [[MediaStreamer alloc] initWithSocket:socket rate:48000 source:capture encoder:encoder label:@"depth-warmup"];
        MediaStreamerDepthWarmup *state = IvarAddress(streamer, "_depthWarmup", "{MediaStreamerDepthWarmup=");
        [streamer start];
        [streamer pause];
        MediaStreamerDepthWarmup armed = *state;
        EXPECT(armed.waitsForDrain && armed.endedAt < 0 && fabs(armed.holdUntil - armed.startedAt - 1) < 1e-9 &&
               fabs(armed.limit - armed.startedAt - 3) < 1e-9,
               @"live capture start: waits for the drain, 1 s hold, 3 s limit (%.3f / %.3f s after the start)",
               armed.holdUntil - armed.startedAt, armed.limit - armed.startedAt);
        // As if the warm-up had ended before the pause (idle suspend after a while of streaming)
        state->waitsForDrain = NO;
        state->endedAt = armed.startedAt + 1.7;
        [streamer start];
        [streamer pause];
        EXPECT(state->waitsForDrain && state->endedAt < 0 && fabs(state->holdUntil - state->startedAt - 1) < 1e-9 &&
               fabs(state->limit - state->startedAt - 3) < 1e-9,
               @"started again after a pause: armed again (waits %d, ended at %.3f, hold %.3f s, limit %.3f s)", state->waitsForDrain,
               state->endedAt, state->holdUntil - state->startedAt, state->limit - state->startedAt);

        ToneSource *tone = [[ToneSource alloc] initWithRate:48000 seconds:1];
        MediaStreamer *file = [[MediaStreamer alloc] initWithSocket:socket rate:48000 source:tone encoder:encoder label:@"depth-warmup-file"];
        MediaStreamerDepthWarmup *fileState = IvarAddress(file, "_depthWarmup", "{MediaStreamerDepthWarmup=");
        [file start];
        [file pause];
        EXPECT(!fileState->waitsForDrain && fabs(fileState->holdUntil - fileState->startedAt - 1) < 1e-9,
               @"file playback keeps the fixed 1 s warm-up");
        [socket close];
    }
    close(fds[1]);
    return failures;
}

#undef EXPECT

// STREAMER_TEST_ONLY=<substring> runs only the scenarios whose name contains it
static BOOL Selected(Scenario *scenario) {
    const char *only = getenv("STREAMER_TEST_ONLY");
    return !only || [scenario.name containsString:@(only)];
}

static void RunInParallel(NSArray<Scenario *> *scenarios) {
    dispatch_group_t group = dispatch_group_create();
    for (Scenario *scenario in scenarios) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [scenario run]; });
    }
    // Spin the main run loop meanwhile: the streamer's handlers and the socket's read source run on the main queue
    while (dispatch_group_wait(group, DISPATCH_TIME_NOW) != 0) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
}

// Runs the selected scenarios side by side and runs again, side by side, those whose run the test machine disturbed. Returns
// the last attempt of each, in the same order
static NSArray<Scenario *> *RunScenarios(NSArray<Scenario *> *scenarios) {
    NSMutableArray<Scenario *> *latest = [NSMutableArray array];
    for (Scenario *scenario in scenarios) {
        if (Selected(scenario)) [latest addObject:scenario];
    }
    NSArray<Scenario *> *pending = [latest copy];
    while (pending.count) {
        RunInParallel(pending);
        NSMutableArray<Scenario *> *again = [NSMutableArray array];
        for (Scenario *scenario in pending) {
            if (!scenario.disturbed || scenario.attempt >= kMaxAttempts) continue;
            Scenario *retry = [scenario retry];
            printf("  (%s: %s, running it again)\n", scenario.name.UTF8String, retry.history.lastObject.UTF8String);
            latest[[latest indexOfObjectIdenticalTo:scenario]] = retry;
            [again addObject:retry];
        }
        pending = again;
    }
    return latest;
}

static int Report(Scenario *s) {
    printf("%s\n", s.name.UTF8String);
    for (NSString *line in s.history) printf("         %s\n", line.UTF8String);
    if (s.setupError) {
        printf("  [FAIL] setup: %s\n", s.setupError.UTF8String);
        return 1;
    }
    for (NSString *line in s.lines) printf("%s\n", line.UTF8String);
    return s.failures;
}

// Adaptive bitrate recovery as a test needs it, whatever the host: A2DPSlowRecoveryCached() is on with the slow-abr experiment
// (which the host's defaults may have on), Wi-Fi on 2.4 GHz or a Bluetooth LE pointer. This test never queries Wi-Fi or runs
// a HID census, so those two caches must read NO (A2DPWiFiOn24GHzCached never queries CoreWLAN itself); the experiment is
// set as wanted. Everything but the coexistence group runs with slow recovery off (the climb to 990 kbps within 5 s and the
// congestion recovery times assume the normal rules); the coexistence group runs with it on, as with a Bluetooth LE pointer
// connected. Returns the failures (an unclean environment counts as one)
static int SetSlowRecovery(BOOL on) {
    [BBExperiments shared].slowABR = on;
    BOOL wifi = A2DPWiFiOn24GHzCached(), pointer = A2DPBLEHIDCoexActiveCached(), slow = A2DPSlowRecoveryCached();
    BOOL ok = !wifi && !pointer && slow == on;
    printf("  [%s] test environment: slow recovery %s (2.4 GHz Wi-Fi cache %s, Bluetooth LE pointer cache %s, slow recovery %s)\n",
           ok ? "PASS" : "FAIL", on ? "on" : "off", wifi ? "YES" : "NO", pointer ? "YES" : "NO", slow ? "on" : "off");
    return ok ? 0 : 1;
}

int main(void) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        InstallLogSink();
        uint64_t began = mach_absolute_time();
        int failures = 0;
        // The experiments' stored values, put back at the end
        NSArray<NSString *> *experimentKeys = @[BBExperimentSlowABRKey, kRetiredInheritACLPriorityKey, kRetiredShortPacketsKey];
        NSDictionary<NSString *, id> *storedExperiments = [[NSUserDefaults standardUserDefaults] dictionaryWithValuesForKeys:experimentKeys];
        printf("environment\n");
        failures += SetSlowRecovery(NO);
        if (!getenv("STREAMER_TEST_ONLY")) {
            failures += TestChunkEstimator() + TestOverflowTrim() + TestUpsampledChunks() + TestWallClockAbr() + TestLdacDeadband() +
                        TestLdacSlowRecovery() + TestShortPacketMTU() + TestMediaThreadLifecycle() + TestPutS24BitExact() + TestPartialWrite() +
                        TestSbcMTUSwitch() + TestExperimentSwitches() + TestMusicOutputChoice() + TestNativeWarmup() +
                        TestPassiveWarmupStateMachine() + TestDepthWarmup();
        }

        NSArray *healthy = @[@[@0, @(kHealthyKbps)]];
        void (^healthyChecks)(Scenario *) = ^(Scenario *s) { CheckHealthy(s, 990); };
        // 1-3, 5: live capture in Core Audio sized bursts on a healthy link
        NSMutableArray<Scenario *> *group1 = [@[
            [Scenario capture:@"ldac-48k-2400" codec:CodecIDLDAC rate:48000 chunk:2400 seconds:6.5 link:healthy],
            [Scenario capture:@"ldac-96k-4800" codec:CodecIDLDAC rate:96000 chunk:4800 seconds:6.5 link:healthy],
            [Scenario capture:@"ldac-48k-4096" codec:CodecIDLDAC rate:48000 chunk:4096 seconds:6.5 link:healthy],
            [Scenario capture:@"ldac-48k-512" codec:CodecIDLDAC rate:48000 chunk:512 seconds:6.5 link:healthy],
        ] mutableCopy];
        for (Scenario *s in group1) s.verify = healthyChecks;
        // The virtual device: fetched every 20 ms (960 frames at 48 kHz), or a player writing 4096-frame IO buffers that a
        // fetch finds all at once; the media thread sleeps between arrivals (dataHandler) and the pacing budget
        for (NSNumber *chunk in @[@960, @4096]) {
            NSString *name = [NSString stringWithFormat:@"ldac-48k-%@-event", chunk];
            Scenario *s = [Scenario capture:name codec:CodecIDLDAC rate:48000 chunk:chunk.unsignedLongValue seconds:6.5 link:healthy];
            s.eventDriven = YES;
            s.verify = ^(Scenario *scenario) {
                CheckHealthy(scenario, 990);
                CheckEventDriven(scenario, 50);
            };
            [group1 addObject:s];
        }
        // The same arrivals on the 2 ms grid, counted the same way: the numbers the event-driven scenarios are compared with
        Scenario *grid = [Scenario capture:@"ldac-48k-960-grid" codec:CodecIDLDAC rate:48000 chunk:960 seconds:6.5 link:healthy];
        grid.countWakeups = YES;
        grid.verify = ^(Scenario *s) {
            CheckHealthy(s, 990);
            [s note:@"media thread wakeups %.0f/s, of which empty %.0f/s", s.wakeupsPerSecond, s.emptyWakeupsPerSecond];
        };
        [group1 addObject:grid];
        // SSC in its 96 kHz mode: one 9 ms frame in every packet, fetched every 20 ms
        Scenario *ssc = [Scenario capture:@"ssc-96k-1920-event" codec:CodecIDSSC rate:96000 chunk:1920 seconds:6.5 link:healthy];
        ssc.eventDriven = YES;
        ssc.verify = ^(Scenario *s) {
            CheckHealthy(s, 584);
            CheckEventDriven(s, 50);
        };
        [group1 addObject:ssc];
        Scenario *silentFetch = [Scenario capture:@"ldac-48k-960-silent-fetch" codec:CodecIDLDAC rate:48000 chunk:960 seconds:6.5 link:healthy];
        silentFetch.eventDriven = YES;
        silentFetch.silentFetch = YES;
        silentFetch.verify = ^(Scenario *s) { CheckSilentFetch(s); };
        silentFetch.stallLimitMs = 25;
        [group1 addObject:silentFetch];
        // The link stops dead for 2 s (shorter than the 3 s stall report) and stays stopped: adaptive bitrate keeps stepping
        // down on the wall clock with nothing encoded. Here rather than with the congestion scenarios: only one SBC encoder
        // can exist at a time, so the two SBC scenarios must not run side by side
        const double blockAt = 3.5;
        NSArray *blocked = @[@[@0, @(kHealthyKbps)], @[@(blockAt), @0]];
        struct { CodecID codec; NSUInteger silentDrops; double lowKbps; } blockedCases[] = {
            { CodecIDLDAC, 2, 396 },  // from 990 (or 660): 3 packets is the HQ/SQ safety step, 6 the critical one, every 20 ms
            { CodecIDSBC, 2, 255 },   // BitrateAdapter: two tiers at 6 packets, then one more after 0.5 s
            { CodecIDAAC, 2, 192 },
            { CodecIDSSC, 2, 128 },
            { CodecIDLHDCV5, 2, 320 },  // BitrateAdapter over 900/850…525/500/400/320/256 from 500: two tiers at 6 packets, then one more
        };
        for (size_t i = 0; i < sizeof blockedCases / sizeof blockedCases[0]; i++) {
            NSString *name = [NSString stringWithFormat:@"%@-48k-2400-blocked", blockedCases[i].codec];
            Scenario *s = [Scenario capture:name codec:blockedCases[i].codec rate:48000 chunk:2400 seconds:blockAt + 2 link:blocked];
            NSUInteger silentDrops = blockedCases[i].silentDrops;
            double lowKbps = blockedCases[i].lowKbps;
            s.verify = ^(Scenario *scenario) { CheckBlocked(scenario, blockAt, silentDrops, lowKbps); };
            s.stallLimitMs = 25;
            [group1 addObject:s];
        }

        // 4: real congestion (link throttled to 400 kbps for 3 s) and recovery, LDAC ABR; the same through BitrateAdapter
        // (SBC, 200 kbps); 7: file playback. Climbing back takes a while by design: libldac multiplies its wait by up to 4
        // after consecutive drops (330 → 660 takes about 22 s), BitrateAdapter raises one tier per 8 s without backlog
        const double congestAt = 4, releaseAt = 7;
        NSArray *congested = @[@[@0, @(kHealthyKbps)], @[@(congestAt), @400], @[@(releaseAt), @(kHealthyKbps)]];
        Scenario *ldac = [Scenario capture:@"ldac-48k-2400-congested" codec:CodecIDLDAC rate:48000 chunk:2400 seconds:34 link:congested];
        ldac.verify = ^(Scenario *s) { CheckCongestion(s, congestAt, releaseAt, 396, 660); };
        // Only a stall long enough to look like congestion (several packets' worth) matters here
        ldac.stallLimitMs = 25;
        NSArray *sbcCongested = @[@[@0, @(kHealthyKbps)], @[@(congestAt), @200], @[@(releaseAt), @(kHealthyKbps)]];
        Scenario *sbc = [Scenario capture:@"sbc-48k-2400-congested" codec:CodecIDSBC rate:48000 chunk:2400 seconds:34 link:sbcCongested];
        sbc.verify = ^(Scenario *s) { CheckCongestion(s, congestAt, releaseAt, s.startKbps - 1, s.startKbps); };
        sbc.stallLimitMs = 25;
        // SSC goes from one frame a packet at 584 kbps to two at 291 and back
        Scenario *sscCongested = [Scenario capture:@"ssc-96k-4800-congested" codec:CodecIDSSC rate:96000 chunk:4800 seconds:34 link:congested];
        sscCongested.verify = ^(Scenario *s) { CheckCongestion(s, congestAt, releaseAt, 291, 584); };
        sscCongested.stallLimitMs = 25;
        Scenario *file = [Scenario capture:@"ldac-48k-file" codec:CodecIDLDAC rate:48000 chunk:0 seconds:3 link:healthy];
        file.verify = ^(Scenario *s) {
            CheckCommon(s);
            [s check:s.finishedAt >= 2.9 && s.finishedAt <= 3.5 format:@"3 s file finished on the clock, not ahead of it (after %.2f s)", s.finishedAt];
            [s check:s.audioSeconds >= 3.0 format:@"all of it was sent (%.2f s of audio)", s.audioSeconds];
            // Depth 1-2 is tolerated as in CheckHealthy (the LDAC deadband passes it on as 0)
            NSUInteger highDepths = [s depthsFrom:0 to:INFINITY atLeast:3 firstAt:NULL];
            [s check:[s dropsFrom:0 to:INFINITY] == 0 && highDepths == 0
              format:@"no queue depth >= 3 or bitrate drop on a healthy link (%lu >= 3, %lu non-zero)", (unsigned long)highDepths,
              (unsigned long)s.depths.count];
        };
        file.stallLimitMs = 25;  // file playback is paced by the clock; a stall only delays a few packets
        // The link stalls for 0.3 s and comes back with plenty of room (3 Mbps), so only pacing limits the catch-up
        const double holdAt = 4, holdUntil = 4.3;
        NSArray *stalled = @[@[@0, @(kHealthyKbps)], @[@(holdAt), @0], @[@(holdUntil), @3000]];
        Scenario *catchUp = [Scenario capture:@"ldac-48k-2400-catch-up" codec:CodecIDLDAC rate:48000 chunk:2400 seconds:8 link:stalled];
        catchUp.verify = ^(Scenario *s) { CheckCatchUp(s, holdAt, holdUntil); };
        catchUp.stallLimitMs = 25;
        // About what the link carries while AirDrop scans (75% BLE scan duty): 660 kbps does not fit, 492 kbps does
        const double throttleAt = 4, throttleUntil = 12;
        NSArray *airdrop = @[@[@0, @(kHealthyKbps)], @[@(throttleAt), @600], @[@(throttleUntil), @(kHealthyKbps)]];
        Scenario *throttled = [Scenario capture:@"ldac-48k-2400-airdrop" codec:CodecIDLDAC rate:48000 chunk:2400 seconds:13 link:airdrop];
        throttled.verify = ^(Scenario *s) { CheckThrottled(s, throttleAt, throttleUntil); };
        throttled.stallLimitMs = 25;
        NSArray<Scenario *> *group2 = @[ldac, sbc, sscCongested, file, catchUp, throttled];

        // Bluetooth LE HID coexistence (GitHub issue #18), with slow recovery on as with a Bluetooth LE pointer connected. A
        // mouse polled every 7.5 ms, each connection event taking 1.25 ms of the radio, leaves 6.25 ms gaps: one LDAC packet
        // at the link MTU (about 670 B, 3.6 ms here) per gap, enough for 660 kbps. A keyboard polled every 15 ms in between
        // leaves 2.5 ms gaps every other period, too short for such a packet (the link then carries about 360 kbps of LDAC);
        // SBC at the 2-DH3 cap (358 B, 1.9 ms) still fits them (one SBC encoder at a time, so only one SBC scenario here)
        NSArray *mouseHole = @[@7.5, @0, @1.25], *keyboardHole = @[@15, @3.75, @1.25];
        const double coexSeconds = 12;
        Scenario *ldacMouse = [Scenario capture:@"ldac-48k-2400-ble-mouse" codec:CodecIDLDAC rate:48000 chunk:2400 seconds:coexSeconds link:healthy];
        ldacMouse.holes = @[mouseHole];
        ldacMouse.verify = ^(Scenario *s) { CheckCoexistence(s, kOutMTU, YES); };
        ldacMouse.stallLimitMs = 25;
        Scenario *sbcShort = [Scenario capture:@"sbc-48k-2400-ble-hid-2dh3" codec:CodecIDSBC rate:48000 chunk:2400 seconds:coexSeconds link:healthy];
        sbcShort.holes = @[mouseHole, keyboardHole];
        sbcShort.shortPackets = YES;
        sbcShort.verify = ^(Scenario *s) { CheckCoexistence(s, kA2DP2DH3L2CAPMTU, YES); };
        sbcShort.stallLimitMs = 25;
        // Head-of-line: a quarter of the packets held another 2-5 ms (retransmissions), on top of the mouse
        Scenario *aacHol = [Scenario capture:@"aac-48k-2400-ble-hid-hol" codec:CodecIDAAC rate:48000 chunk:2400 seconds:coexSeconds link:healthy];
        aacHol.holes = @[mouseHole];
        aacHol.stallFraction = 0.25;
        aacHol.verify = ^(Scenario *s) { CheckCoexistence(s, kOutMTU, YES); };
        aacHol.stallLimitMs = 25;
        // Intermittent: 4 s at 1500 kbps, then 1 s at 400 kbps (below 660, above the lowest tier), from 8 s on
        const double burstEvery = 5, firstBurst = 8;
        NSMutableArray *intermittentLink = [@[@[@0, @(kHealthyKbps)]] mutableCopy];
        for (double t = firstBurst; t < 38; t += burstEvery) {
            [intermittentLink addObject:@[@(t), @400]];
            [intermittentLink addObject:@[@(t + 1), @(kHealthyKbps)]];
        }
        Scenario *intermittent = [Scenario capture:@"ldac-48k-2400-intermittent" codec:CodecIDLDAC rate:48000 chunk:2400 seconds:38
                                              link:intermittentLink];
        intermittent.verify = ^(Scenario *s) { CheckIntermittent(s, firstBurst, 1); };
        intermittent.stallLimitMs = 25;
        NSArray<Scenario *> *group3 = @[ldacMouse, sbcShort, aacHol, intermittent];
        // SBC at 44.1 kHz (joint stereo, bitpool 53): 2 frames of 119 B, 256 samples, a 251 B packet at the 2-DH3 cap, the
        // smallest packets the cap allows (kA2DPShortPacketMinSamples); the same mouse and keyboard. A group of its own: only
        // one SBC encoder at a time
        Scenario *sbc44Short = [Scenario capture:@"sbc-44k-2400-ble-hid-2dh3" codec:CodecIDSBC rate:44100 chunk:2400 seconds:coexSeconds
                                            link:healthy];
        sbc44Short.holes = @[mouseHole, keyboardHole];
        sbc44Short.shortPackets = YES;
        sbc44Short.verify = ^(Scenario *s) {
            CheckCoexistence(s, kA2DP2DH3L2CAPMTU, YES);
            [s check:s.maxPacketBytes == 251 format:@"packets of 2 frames, 251 B (largest %zu B)", s.maxPacketBytes];
        };
        sbc44Short.stallLimitMs = 25;
        NSArray<Scenario *> *group4 = @[sbc44Short];

        for (NSArray<Scenario *> *group in @[group1, group2, group3, group4]) {
            BOOL coexistence = group == group3 || group == group4;
            printf("Running %s scenarios (%.1f s)...\n",
                   group == group1 ? "healthy-link and blocked-link" : group == group2 ? "congestion, catch-up and file playback"
                                                                                       : "Bluetooth LE HID coexistence (slow recovery)",
                   [[group valueForKeyPath:@"@max.seconds"] doubleValue]);
            // Slow recovery off for the first two groups, on for the coexistence groups (SetSlowRecovery), for BitrateAdapter
            // and LDAC alike
            failures += SetSlowRecovery(coexistence);
            NSArray<Scenario *> *results = RunScenarios(group);
            for (Scenario *s in results) {
                if (!s.setupError) s.verify(s);
                failures += Report(s);
            }
        }

        for (NSString *key in experimentKeys) {
            id stored = storedExperiments[key];
            if ([stored isKindOfClass:NSNull.class]) [[NSUserDefaults standardUserDefaults] removeObjectForKey:key];
            else [[NSUserDefaults standardUserDefaults] setObject:stored forKey:key];
        }
        printf("%s: %d failure%s, %.1f s\n", failures ? "FAILED" : "ALL PASSED", failures, failures == 1 ? "" : "s",
               Seconds(mach_absolute_time() - began));
        BBLogSetSink(nil);
        return failures ? 1 : 0;
    }
}
