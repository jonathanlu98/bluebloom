// Live capture streaming test: MediaStreamer fed by a SystemAudioSource that receives Core Audio sized bursts (2400/4096/4800
// frames, i.e. 50-85 ms IO buffers, and 512 frames), writing into one end of a socketpair whose other end is read by a
// simulated Bluetooth link with a configurable throughput. Real encoders (LDAC with libldac ABR, SBC with BitrateAdapter).
// Checks: send pacing (gaps between packets at the link, blocked writes), queue depth staying 0 on a healthy link, adaptive
// bitrate climbing to the top tier without false drops, stepping down on real congestion and back up afterwards, a backlog
// going out at about 1.15x real time (never in a burst) once a stalled link comes back, LDAC settling at a tier that fits a
// link throttled to about 600 kbps (AirDrop) without congesting it again, the chunk size estimate of SystemAudioSource
// (also for chunks upsampled by its converter), its overflow trim, and file playback being unchanged. Adaptive bitrate on
// the wall clock: LDAC, SBC and AAC step down while the link is stopped dead and nothing is encoded, and encoding no longer
// advances it once ticked; the LDAC ABR deadband (depth 1-2 does not hold back a climb to 990, 3 still steps down at
// once). The dedicated media thread: its name and time-constraint policy (and no other thread's), and a lifecycle stress
// run (start/pause/replaceEncoderWith:/braceFor: from several threads, streams failing or finishing and released without
// a pause) with no deadlock, hang or leftover thread. PutS24 bit-exact for every 16-bit and 24-bit code value (with clipping
// and NaN), and media packets the socket takes only part of going out exactly once, byte for byte. The event-driven path
// of the virtual device (SystemAudioSource signalsData / dataHandler): the same healthy-link checks with the media thread
// sleeping between arrivals, far fewer wakeups than the 2 ms grid, the handler installed at start and removed at pause, and
// streaming going on at the idle limit when the fetch never announces anything.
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
#import "BBLog.h"
#import "ClassicXPC.h"
#import "MediaStreamer.h"
#import "RateConverter.h"
#import "SystemAudio.h"
#import "TestSources.h"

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

- (void)run {
    uint8_t buffer[8192];
    uint64_t last = 0;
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
        // Airtime at the current link throughput; the next packet waits in the socket meanwhile
        mach_wait_until(now + BBSecondsToTicks((double)count * 8 / (atomic_load(&_kbps) * 1000)));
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

static id<A2DPEncoder> MakeEncoder(CodecID codecID, double rate, NSString *deviceKey, NSString **error) {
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
    return [codec encoderForConfiguration:configuration outMTU:kOutMTU options:options error:error];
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
    id<A2DPEncoder> inner = MakeEncoder(_codec, _rate, key, &error);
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
        { CodecIDLDAC, 3, 0.1 }, { CodecIDSBC, 6, 0.6 }, { CodecIDAAC, 6, 0.6 },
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

int main(void) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        InstallLogSink();
        uint64_t began = mach_absolute_time();
        int failures = 0;
        if (!getenv("STREAMER_TEST_ONLY")) {
            failures += TestChunkEstimator() + TestOverflowTrim() + TestUpsampledChunks() + TestWallClockAbr() + TestLdacDeadband() +
                        TestMediaThreadLifecycle() + TestPutS24BitExact() + TestPartialWrite();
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
        NSArray<Scenario *> *group2 = @[ldac, sbc, file, catchUp, throttled];

        for (NSArray<Scenario *> *group in @[group1, group2]) {
            printf("Running %s scenarios (%.1f s)...\n", group == group1 ? "healthy-link and blocked-link" : "congestion, catch-up and file playback",
                   [[group valueForKeyPath:@"@max.seconds"] doubleValue]);
            for (Scenario *s in RunScenarios(group)) {
                if (!s.setupError) s.verify(s);
                failures += Report(s);
            }
        }

        printf("%s: %d failure%s, %.1f s\n", failures ? "FAILED" : "ALL PASSED", failures, failures == 1 ? "" : "s",
               Seconds(mach_absolute_time() - began));
        BBLogSetSink(nil);
        return failures ? 1 : 0;
    }
}
