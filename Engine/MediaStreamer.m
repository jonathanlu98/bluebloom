#import "MediaStreamer.h"
#import "BBLog.h"
#import "SystemAudio.h"
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/qos.h>
#include <sys/socket.h>

// The media socket is SOCK_STREAM and bluetoothd reads at most outgoing-MTU bytes at a time as one SDU: only one packet may sit in the buffer at a time for each read to be exactly one whole packet
// (observed 2026-10-13: with room for 3 packets, SDU boundaries drift after a backlog). Limiting the buffer size alone is not enough: several small packets (AAC silent stretches are a few dozen bytes) get squeezed together and read as one SDU.
// So the send low-water mark is set to the buffer size: when poll reports writable the buffer is empty (verified with socketpair 2026-10-13), and only then is the next packet written.
// Queuing is left to the upstream PCM queue (SystemAudioSource 250ms); nothing more needs to be held here
static const int kMediaSendBufferPackets = 1;

static BOOL SendBufferEmpty(int fd) {
    struct pollfd p = { .fd = fd, .events = POLLOUT };
    return poll(&p, 1, 0) > 0 && (p.revents & POLLOUT);
}

// Sets the send buffer and low-water mark to one packet and reads both back (-1 when a read fails). When the kernel refuses or
// adjusts either, writable no longer means empty and packets can share an SDU: say so in the log, streaming goes on regardless
static void ConfigureSendBuffer(int fd, int bufferSize, NSString *label, int *sndbufReadBack, int *lowatReadBack) {
    int sndbufError = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufferSize, sizeof(bufferSize)) == 0 ? 0 : errno;
    int lowatError = setsockopt(fd, SOL_SOCKET, SO_SNDLOWAT, &bufferSize, sizeof(bufferSize)) == 0 ? 0 : errno;
    int sndbuf = -1, lowat = -1;
    socklen_t length = sizeof(sndbuf);
    int sndbufReadError = getsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, &length) == 0 ? 0 : errno;
    length = sizeof(lowat);
    int lowatReadError = getsockopt(fd, SOL_SOCKET, SO_SNDLOWAT, &lowat, &length) == 0 ? 0 : errno;
    if (sndbufError || sndbufReadError || sndbuf < bufferSize) {
        BBLog(@"%@ media socket warning: SO_SNDBUF requested %d bytes, set errno %d, read back %d (errno %d)", label, bufferSize,
            sndbufError, sndbuf, sndbufReadError);
    }
    if (lowatError || lowatReadError || lowat != bufferSize) {
        BBLog(@"%@ media socket warning: SO_SNDLOWAT requested %d bytes, set errno %d, read back %d (errno %d); writable may "
              @"no longer mean the send buffer is empty", label, bufferSize, lowatError, lowat, lowatReadError);
    }
    *sndbufReadBack = sndbufReadError ? -1 : sndbuf;
    *lowatReadBack = lowatReadError ? -1 : lowat;
}
// Write block buckets (MediaStreamerBlockStats)
static const double kBlockBucketSeconds[] = { 0.05, 0.1, 0.2 };
// Partial writes logged at most this often
static const double kPartialWriteLogSeconds = 2;
// Test tone, file: send about 2 encode calls' worth ahead to fill the headphones' buffer; when more than 300ms behind, drop PCM before encoding to catch up with the clock
static const double kPrefillCalls = 2;
static const double kMaxLagSeconds = 0.3;
// If nothing can be written into the media channel for this long, it counts as stuck: the headphones stopped accepting (observed 2026-10-13 23:57: some headphones' audio path locks up after a frame longer than their limit,
// the send buffer stays full, not one packet goes out over the next 70 seconds, and switching back to small frames does not recover it); the stream will not heal on its own
static const double kStallSeconds = 3;
// For this long after the stream opens or resumes from pause, report no queue depth: what queues up then is not a slow link. The
// capture backlog from the pause is dropped at START (SystemAudioSource dropBacklog; before that, 9 packets were seen backlogged
// at the moment of resume), but headphones only start consuming a while after START (Bathys: writes block until about 0.53 s).
// Reporting it to adaptive bitrate would make it wrongly drop a tier and also lock out the tier it just tried (2026-10-14 00:41:05).
// Write blocks, the file playback timeline and the blocked-write log also start counting after this
static const double kDepthWarmupSeconds = 1;
// Live capture: what piled up while writes blocked after START drains at catch-up pace only (kPaceCatchUpRate, 0.15 s per
// second), so it can still be there when kDepthWarmupSeconds ends (GitHub issue #19, Ruark MR1 with adaptive SBC: depth 7 at
// 1 s, 507 -> 364 -> 298 kbps right after every start and every resume from idle). Adaptive bitrate also gets no depth until
// the queue has drained once after kDepthWarmupSeconds, but at most this long after the start: a queue still backed up then is
// congestion and is reported as it is (MediaStreamerDepthWarmup)
static const double kDepthWarmupMaxSeconds = 3;
// Live capture: queued capture up to one arrival chunk (PCMSource chunkFrames, at most kPCMSourceMaxChunkSeconds) plus this
// much jitter is the normal arrival cadence, not a backlog. Used for system audio capture and as the clock margin for file
// playback lag; the virtual device uses kVirtualDeviceJitterSeconds
static const double kCaptureJitterSeconds = 0.012;
// The same with the virtual device: one fetch interval (20 ms, SystemAudio kPollIntervalNs) plus the fetch timer's 2 ms leeway
static const double kVirtualDeviceJitterSeconds = 0.022;
// Live capture send pacing (token bucket, in frames). Core Audio may hand over 50-85 ms of sound at once (IO buffers of
// 2400/4096/4800 frames); encoding and writing it as fast as the socket takes it pours it into the headphones within a few
// ms, eats their 40-75 ms jitter buffer and shows up as "buffer full". Instead encode at most a little faster than real
// time while the queue holds no more than one chunk (kPaceRate, also absorbs clock drift), a little faster again while it
// holds more (kPaceCatchUpRate), and let at most kPaceBurstPackets packets' worth out back to back.
// Catch-up is capped at 1.15x on purpose. Headphone DACs play at 1.0x from a jitter buffer of about 170 ms (Sony
// WH-1000XM4): a backlog sent at 2x after congestion (AirDrop ending, adaptive bitrate stepping down) overflows that buffer
// and the headphone DSP audibly time-compresses it. It also congests a throttled link again: with AirDrop the link carries
// about 610 kbps, and LDAC stepped down to 492 kbps sent at 2x needs 984 kbps (330 kbps needs 660). At 1.15x the stepped-down
// tier still fits (492 * 1.15 = 566 kbps), and a backlog drains at 0.15 s per second
static const double kPaceRate = 1.05;
static const double kPaceCatchUpRate = 1.15;
static const double kPaceBurstPackets = 1.25;
// Longest stretch between two pumps credited to the budget (a late timer must not turn into a burst)
static const double kPaceMaxStepSeconds = 0.05;
// Adaptive bitrate runs on the wall clock (A2DPEncoder tickAdaptiveBitrate:queueDepth:), ticked on every pump, also while the
// media channel is blocked and nothing is encoded. A longer gap between two pumps is credited only up to this much
static const double kAbrMaxStepSeconds = 0.25;

// Media thread: a pthread of its own, never a GCD worker, so the time-constraint policy below cannot leak into the shared
// pool. It pumps on an absolute 2 ms deadline grid (no drift), waiting on a condition variable so pause wakes it at once.
// It asks for the real-time band: 2 ms period, 0.5 ms of computation within 1.5 ms, preemptible. When the kernel refuses,
// it keeps the user-interactive QoS it was created with
static const double kPumpIntervalSeconds = 0.002;
static const double kRealtimeComputationSeconds = 0.0005;
static const double kRealtimeConstraintSeconds = 0.0015;
// When a pump ran late, the next one waits at least this long, so a control call blocked on the lock always gets it
static const double kMinimumWaitSeconds = 0.0002;
static const char kMediaThreadName[] = "bluebloom.media";
// Event-driven live capture (the virtual device, SystemAudioSource dataHandler): the media thread does not keep the 2 ms grid
// while nothing can be sent. It sleeps until new sound arrives, until the pacing budget lets the next encode out, or at most
// kIdleWaitSeconds (adaptive bitrate, stats and stall checks keep going); the 2 ms grid only while a packet waits for the send
// buffer. A fixed 2 ms grid wakes the CPU 500 times a second for the whole session, often with nothing to send
// (streamer_pacing, LDAC 48 kHz, 20 ms arrivals: 189 of the 500 read nothing from the source)
static const double kIdleWaitSeconds = 0.05;

// The streamer whose media thread this is (NULL on every other thread)
static _Thread_local const void *tMediaThreadOwner;

static struct timespec RelativeTimespec(uint64_t ticks) {
    double seconds = BBTicksToSeconds(ticks);
    struct timespec value = { .tv_sec = (time_t)seconds };
    value.tv_nsec = (long)((seconds - (double)value.tv_sec) * 1e9);
    return value;
}

// Best effort, for the calling thread only. Returns the kernel's answer
static kern_return_t RequestRealtimeScheduling(void) {
    thread_time_constraint_policy_data_t policy = {
        .period = (uint32_t)BBSecondsToTicks(kPumpIntervalSeconds),
        .computation = (uint32_t)BBSecondsToTicks(kRealtimeComputationSeconds),
        .constraint = (uint32_t)BBSecondsToTicks(kRealtimeConstraintSeconds),
        .preemptible = 1,
    };
    thread_port_t thread = mach_thread_self();
    kern_return_t result = thread_policy_set(thread, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&policy,
                                             THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    mach_port_deallocate(mach_task_self(), thread);
    return result;
}

MediaStreamerDepthWarmup MediaStreamerDepthWarmupBegin(double startElapsed, BOOL waitForDrain) {
    return (MediaStreamerDepthWarmup){
        .startedAt = startElapsed,
        .holdUntil = startElapsed + kDepthWarmupSeconds,
        .limit = startElapsed + kDepthWarmupMaxSeconds,
        .waitsForDrain = waitForDrain,
        .endedAt = -1,
        .depthAtEnd = 0,
    };
}

NSUInteger MediaStreamerDepthWarmupFilter(MediaStreamerDepthWarmup *warmup, double elapsed, NSUInteger depth, BOOL drainMeasurable) {
    if (warmup->endedAt >= 0) return depth;
    if (elapsed < warmup->holdUntil) return 0;
    if (warmup->waitsForDrain && elapsed < warmup->limit && !(drainMeasurable && depth == 0)) return 0;
    warmup->waitsForDrain = NO;
    warmup->endedAt = elapsed;
    warmup->depthAtEnd = depth;
    return depth;
}

@interface MediaStreamer ()
- (void)runMediaThread;
@end

static void *MediaThreadMain(void *context) {
    // Unretained on purpose: dealloc stops and joins this thread, so the streamer outlives it, and a strong reference here
    // would keep a streamer nobody owns any more streaming forever
    __unsafe_unretained MediaStreamer *streamer = (__bridge MediaStreamer *)context;
    @autoreleasepool {
        [streamer runMediaThread];
    }
    return NULL;
}

@implementation MediaStreamer {
    L2CAPSocket *_socket;
    double _rate;
    id<PCMSource> _source;
    NSString *_label;
    // Threading. _lock guards everything below, the encoder and the handlers. The media thread holds it while it pumps and
    // lets go only while it waits for the next deadline, so taking it holds the media thread off between two pumps (what
    // dispatch_sync on a serial queue did before). It is recursive, so an encoder factory or callback running under it may
    // call back into the streamer. _lifecycleLock serializes start, pause and dealloc, the calls that create and join the
    // thread. Lock order: _lifecycleLock, then _lock; the media thread never takes _lifecycleLock
    pthread_mutex_t _lock;
    pthread_cond_t _cond;           // signalled when _running goes NO, so the media thread stops at once
    pthread_mutex_t _lifecycleLock;
    pthread_t _thread;              // _lifecycleLock
    BOOL _threadStarted;            // _lifecycleLock: _thread was created and has not been joined yet
    BOOL _running;                  // the media thread keeps pumping; it clears this itself on finish and fail
    // Handler calls queued on the media thread during a pump, dispatched to the main queue once it has let go of _lock
    NSMutableArray<dispatch_block_t> *_notifications;
    void (^_finishedHandler)(void);
    void (^_failureHandler)(NSString *);
    void (^_stallHandler)(double);
    id<A2DPEncoder> _encoder;
    BOOL _encoderTicksAbr;          // the encoder implements tickAdaptiveBitrate:queueDepth:
    uint64_t _lastAbrTicks;
    NSMutableData *_pcm;
    NSMutableArray<NSData *> *_pending;
    BOOL _capture;
    BOOL _sourceEnded;
    BOOL _failed;
    uint64_t _startTicks;
    uint64_t _framesConsumed;
    size_t _framesSincePacket;
    double _framesPerPacket;
    uint64_t _packets;
    uint64_t _bytes;
    uint64_t _droppedFrames;
    // Written on the media thread, read by blockStats from any thread: atomics, no lock
    _Atomic uint64_t _blockedWrites;
    uint64_t _failedWrites;
    _Atomic uint64_t _partialWrites;  // sends the kernel took only part of; the rest stays queued as _pending[0]
    _Atomic uint64_t _blockBuckets[3];  // blocks of at least kBlockBucketSeconds[i]
    _Atomic double _longestBlockMs;
    _Atomic uint64_t _openBlockTicks;  // mach time a block still going on began (0 none; only blocks counted in the buckets)
    _Atomic uint32_t _blockSeq;        // odd while endBlock: moves a block from _openBlockTicks into the buckets (blockStats)
    int _sendBufferReadBack, _sendLowWaterReadBack;  // set in init, before the media thread exists
    double _lastPartialLogTime;
    uint64_t _emptyCalls;
    double _encodeSeconds;
    double _encodeMax;
    uint64_t _encodeCount;
    double _lastStatsTime;
    uint64_t _lastStatsBytes;
    uint64_t _lastStatsBlocked;
    uint64_t _lastCapturedFrames;
    double _blockStartTime;
    double _maxBlockSeconds;
    double _lastBlockLogTime;
    double _rateSeconds;
    uint64_t _rateFrames;
    double _kbpsTime;
    uint64_t _kbpsBytes;
    _Atomic double _recentKbps;
    double _lastSendTime;
    BOOL _stallReported;
    double _depthWarmupUntil;       // kDepthWarmupSeconds after the start: write blocks and the file timeline count from here
    MediaStreamerDepthWarmup _depthWarmup;  // what adaptive bitrate is told about the queue after the start
    BOOL _depthWarmupLogged;        // the end of _depthWarmup is in the log (once per start)
    // File playback: how late the audio was when the warm-up after START ended (frames), taken as the start of the timeline
    double _lateFrames;
    BOOL _lateSettled;
    // Live capture: the source reports its arrival chunk size (PCMSource chunkFrames)
    BOOL _sourceReportsChunks;
    BOOL _eventDriven;              // the virtual device announces new sound (dataHandler): sleep between arrivals
    BOOL _dataArrived;              // _lock: set by the data handler, cleared by the media thread before each pump
    double _captureJitterSeconds;
    // Live capture send pacing: frames that may still be encoded now, and when it was last refilled
    double _paceBudgetFrames;
    uint64_t _lastPaceTicks;
}

- (instancetype)initWithSocket:(L2CAPSocket *)socket rate:(double)rate source:(id<PCMSource>)source
                       encoder:(id<A2DPEncoder>)encoder label:(NSString *)label {
    if ((self = [super init])) {
        _socket = socket;
        _rate = rate;
        _source = source;
        _encoder = encoder;
        _label = [label copy];
        _capture = [source respondsToSelector:@selector(availableFrames)];
        _sourceReportsChunks = _capture && [source respondsToSelector:@selector(chunkFrames)];
        _eventDriven = _capture && [source isKindOfClass:SystemAudioSource.class] && ((SystemAudioSource *)source).signalsData;
        _captureJitterSeconds = _eventDriven ? kVirtualDeviceJitterSeconds : kCaptureJitterSeconds;
        _pcm = [NSMutableData dataWithLength:encoder.framesPerCall * kPCMBytesPerSample];
        _pending = [NSMutableArray array];
        _notifications = [NSMutableArray array];
        _encoderTicksAbr = [encoder respondsToSelector:@selector(tickAdaptiveBitrate:queueDepth:)];
        _lastPartialLogTime = -kPartialWriteLogSeconds;
        pthread_mutexattr_t attributes;
        pthread_mutexattr_init(&attributes);
        pthread_mutexattr_settype(&attributes, PTHREAD_MUTEX_RECURSIVE);
        pthread_mutex_init(&_lock, &attributes);
        pthread_mutexattr_destroy(&attributes);
        pthread_mutex_init(&_lifecycleLock, NULL);
        pthread_cond_init(&_cond, NULL);
        int bufferSize = (int)socket.outMTU * kMediaSendBufferPackets;
        ConfigureSendBuffer(socket.fd, bufferSize, _label, &_sendBufferReadBack, &_sendLowWaterReadBack);
        BBLog(@"%@ streaming: %.0f Hz, %zu samples per encode (%.2f ms), media channel MTU %u, send buffer %d bytes", _label, rate, encoder.framesPerCall,
            encoder.framesPerCall * 1000.0 / rate, socket.outMTU, bufferSize);
    }
    return self;
}

- (void)dealloc {
    // The media thread holds no strong reference to the streamer, so the last one is never released on it and this runs
    // on another thread. Stop and join the thread here, also one that already stopped by itself (finish, fail) and was never
    // paused, before the locks it uses go away
    pthread_mutex_lock(&_lifecycleLock);
    [self stopThread];
    pthread_mutex_unlock(&_lifecycleLock);
    pthread_cond_destroy(&_cond);
    pthread_mutex_destroy(&_lock);
    pthread_mutex_destroy(&_lifecycleLock);
}

- (double)recentKbps {
    return _recentKbps;
}

// The buckets, the longest block and the block going on are read as one snapshot (a sequence lock on _blockSeq; the media
// thread never waits, a reader only retries when it lands inside endBlock:). Otherwise a block ending between the reads
// could be counted twice (still open and already in its bucket) or not at all, and blocksOver100ms would go up and back down
- (MediaStreamerBlockStats)blockStats {
    MediaStreamerBlockStats stats = {
        .blockedWrites = atomic_load_explicit(&_blockedWrites, memory_order_relaxed),
        .partialWrites = atomic_load_explicit(&_partialWrites, memory_order_relaxed),
        .sendBufferBytes = _sendBufferReadBack,
        .sendLowWaterBytes = _sendLowWaterReadBack,
    };
    uint64_t openSince = 0, now = 0;
    uint32_t seq;
    do {
        seq = atomic_load_explicit(&_blockSeq, memory_order_acquire);
        if (seq & 1) continue;
        openSince = atomic_load_explicit(&_openBlockTicks, memory_order_relaxed);
        stats.blocksOver50ms = atomic_load_explicit(&_blockBuckets[0], memory_order_relaxed);
        stats.blocksOver100ms = atomic_load_explicit(&_blockBuckets[1], memory_order_relaxed);
        stats.blocksOver200ms = atomic_load_explicit(&_blockBuckets[2], memory_order_relaxed);
        stats.maxBlockMs = atomic_load_explicit(&_longestBlockMs, memory_order_relaxed);
        now = mach_absolute_time();
        atomic_thread_fence(memory_order_acquire);
    } while ((seq & 1) || atomic_load_explicit(&_blockSeq, memory_order_relaxed) != seq);
    // A block still going on counts as if it ended now, as in the periodic stats line
    if (openSince && now > openSince) {
        double gap = BBTicksToSeconds(now - openSince);
        uint64_t *buckets[] = { &stats.blocksOver50ms, &stats.blocksOver100ms, &stats.blocksOver200ms };
        for (size_t i = 0; i < sizeof kBlockBucketSeconds / sizeof kBlockBucketSeconds[0]; i++) {
            if (gap >= kBlockBucketSeconds[i]) (*buckets[i])++;
        }
        stats.maxBlockMs = MAX(stats.maxBlockMs, gap * 1000);
    }
    return stats;
}

// Media thread (or with the thread stopped): a write was refused because the send buffer is still full
- (void)noteBlocked:(double)elapsed {
    _blockedWrites++;
    if (_blockStartTime < 0) {
        _blockStartTime = elapsed;
        if (elapsed >= _depthWarmupUntil) {
            atomic_store_explicit(&_openBlockTicks, _startTicks + BBSecondsToTicks(elapsed), memory_order_relaxed);
        }
    } else {
        _maxBlockSeconds = MAX(_maxBlockSeconds, elapsed - _blockStartTime);
    }
}

// The block going on ended (a write went through, or the stream paused) at elapsed. A counted block (open in _openBlockTicks)
// moves into the buckets inside the _blockSeq write section, measured on the clock read there rather than at the pump's
// start: never shorter than what blockStats saw while it was open, so the counts it returns only go up
- (void)endBlock:(double)elapsed {
    if (_blockStartTime < 0) return;
    double gap = elapsed - _blockStartTime;
    _maxBlockSeconds = MAX(_maxBlockSeconds, gap);
    uint64_t openSince = atomic_load_explicit(&_openBlockTicks, memory_order_relaxed);
    if (openSince) {
        atomic_fetch_add_explicit(&_blockSeq, 1, memory_order_relaxed);  // odd: readers retry
        atomic_thread_fence(memory_order_release);
        uint64_t now = mach_absolute_time();
        [self recordBlock:MAX(gap, now > openSince ? BBTicksToSeconds(now - openSince) : 0)];
        atomic_store_explicit(&_openBlockTicks, 0, memory_order_relaxed);
        atomic_fetch_add_explicit(&_blockSeq, 1, memory_order_release);  // even: a consistent snapshot again
    }
    _blockStartTime = -1;
}

// Media thread: a block that began after the warm-up ended, gap seconds long
- (void)recordBlock:(double)gap {
    for (size_t i = 0; i < sizeof kBlockBucketSeconds / sizeof kBlockBucketSeconds[0]; i++) {
        if (gap >= kBlockBucketSeconds[i]) atomic_fetch_add_explicit(&_blockBuckets[i], 1, memory_order_relaxed);
    }
    double ms = gap * 1000;
    if (ms > atomic_load_explicit(&_longestBlockMs, memory_order_relaxed)) atomic_store_explicit(&_longestBlockMs, ms, memory_order_relaxed);
}

- (id<A2DPEncoder>)encoder {
    pthread_mutex_lock(&_lock);
    id<A2DPEncoder> encoder = _encoder;
    pthread_mutex_unlock(&_lock);
    return encoder;
}

- (void (^)(void))finishedHandler {
    pthread_mutex_lock(&_lock);
    void (^handler)(void) = _finishedHandler;
    pthread_mutex_unlock(&_lock);
    return handler;
}

- (void)setFinishedHandler:(void (^)(void))handler {
    handler = [handler copy];
    pthread_mutex_lock(&_lock);
    _finishedHandler = handler;
    pthread_mutex_unlock(&_lock);
}

- (void (^)(NSString *))failureHandler {
    pthread_mutex_lock(&_lock);
    void (^handler)(NSString *) = _failureHandler;
    pthread_mutex_unlock(&_lock);
    return handler;
}

- (void)setFailureHandler:(void (^)(NSString *))handler {
    handler = [handler copy];
    pthread_mutex_lock(&_lock);
    _failureHandler = handler;
    pthread_mutex_unlock(&_lock);
}

- (void (^)(double))stallHandler {
    pthread_mutex_lock(&_lock);
    void (^handler)(double) = _stallHandler;
    pthread_mutex_unlock(&_lock);
    return handler;
}

- (void)setStallHandler:(void (^)(double))handler {
    handler = [handler copy];
    pthread_mutex_lock(&_lock);
    _stallHandler = handler;
    pthread_mutex_unlock(&_lock);
}

- (BOOL)onMediaThread {
    return tMediaThreadOwner == (__bridge const void *)self;
}

- (void)start {
    // Only a callback running inside a pump could get here, and the thread cannot restart itself
    if ([self onMediaThread]) return;
    pthread_mutex_lock(&_lifecycleLock);
    pthread_mutex_lock(&_lock);
    BOOL skip = _running || _failed;
    pthread_mutex_unlock(&_lock);
    if (skip) {
        pthread_mutex_unlock(&_lifecycleLock);
        return;
    }
    // A thread that stopped by itself (source finished) is still waiting to be joined
    [self stopThread];
    pthread_mutex_lock(&_lock);
    _startTicks = mach_absolute_time() - BBSecondsToTicks((double)_framesConsumed / _rate);
    _lastStatsTime = BBTicksToSeconds(mach_absolute_time() - _startTicks);
    _lastStatsBytes = _bytes;
    _lastStatsBlocked = _blockedWrites;
    _blockStartTime = -1;
    atomic_store_explicit(&_openBlockTicks, 0, memory_order_relaxed);
    _maxBlockSeconds = 0;
    _lastBlockLogTime = -10;
    _kbpsTime = _lastStatsTime;
    _kbpsBytes = _bytes;
    _lastSendTime = _lastStatsTime;
    _depthWarmupUntil = _lastStatsTime + kDepthWarmupSeconds;
    // Every start, also a resume from idle, waits for its own start backlog. File playback is not paced to catch up and settles
    // its lateness at _depthWarmupUntil instead (_lateFrames), so it keeps the fixed warm-up
    _depthWarmup = MediaStreamerDepthWarmupBegin(_lastStatsTime, _capture);
    _depthWarmupLogged = NO;
    _lateFrames = 0;
    _lateSettled = NO;
    _stallReported = NO;
    _lastAbrTicks = mach_absolute_time();
    [self resetPacing];
    _running = YES;
    _dataArrived = NO;
    pthread_mutex_unlock(&_lock);
    if (_eventDriven) {
        // Weak: a fetch running while the streamer goes away finds nil (stopThread clears the handler first anyway)
        __weak typeof(self) weakSelf = self;
        ((SystemAudioSource *)_source).dataHandler = ^{
            typeof(self) strongSelf = weakSelf;
            if (strongSelf) [strongSelf dataArrived];
        };
    }

    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_set_qos_class_np(&attributes, QOS_CLASS_USER_INTERACTIVE, 0);
    int error = pthread_create(&_thread, &attributes, MediaThreadMain, (__bridge void *)self);
    pthread_attr_destroy(&attributes);
    _threadStarted = error == 0;
    pthread_mutex_unlock(&_lifecycleLock);
    if (error == 0) return;

    NSString *reason = [NSString stringWithFormat:@"could not start the media thread (error %d)", error];
    pthread_mutex_lock(&_lock);
    _running = NO;
    _failed = YES;
    void (^handler)(NSString *) = _failureHandler;
    pthread_mutex_unlock(&_lock);
    BBLog(@"%@ streaming error: %@", _label, reason);
    if (handler) dispatch_async(dispatch_get_main_queue(), ^{ handler(reason); });
}

- (void)pause {
    if ([self onMediaThread]) {
        // From a callback inside a pump: the thread cannot join itself and must not take _lifecycleLock. Stop the loop after
        // this pump; the next start, pause or dealloc on another thread joins it
        pthread_mutex_lock(&_lock);
        _running = NO;
        pthread_mutex_unlock(&_lock);
        return;
    }
    pthread_mutex_lock(&_lifecycleLock);
    [self stopThread];
    pthread_mutex_unlock(&_lifecycleLock);
}

// With _lifecycleLock held, not on the media thread: stop the media thread, wake it if it is waiting, and join it. On return
// it no longer runs, so nothing more is sent
- (void)stopThread {
    if (_eventDriven) ((SystemAudioSource *)_source).dataHandler = nil;
    pthread_mutex_lock(&_lock);
    _running = NO;
    pthread_cond_signal(&_cond);
    pthread_mutex_unlock(&_lock);
    if (!_threadStarted) return;
    pthread_join(_thread, NULL);
    _threadStarted = NO;
    // A block going on when the stream paused ends here, so the buckets and the totals count it
    pthread_mutex_lock(&_lock);
    if (_blockStartTime >= 0) [self endBlock:BBTicksToSeconds(mach_absolute_time() - _startTicks)];
    [self logDepthWarmup];
    pthread_mutex_unlock(&_lock);
}

- (void)runMediaThread {
    tMediaThreadOwner = (__bridge const void *)self;
    pthread_setname_np(kMediaThreadName);
    kern_return_t realtime = RequestRealtimeScheduling();
    if (realtime != KERN_SUCCESS) {
        BBLog(@"%@ media thread: real-time scheduling refused (kern_return %d), staying at user-interactive QoS", _label, realtime);
    }
    uint64_t period = BBSecondsToTicks(kPumpIntervalSeconds);
    uint64_t minimumWait = BBSecondsToTicks(kMinimumWaitSeconds);
    uint64_t deadline = mach_absolute_time();
    pthread_mutex_lock(&_lock);
    while (_running) {
        @autoreleasepool {
            [self pump];
        }
        [self postNotifications];
        if (!_running) break;
        uint64_t now = mach_absolute_time();
        double idle = _eventDriven ? [self eventWaitSeconds] : 0;
        if (idle > 0) {
            // Event driven: off the grid until the data handler, the pacing budget or the idle limit wakes it
            deadline = now + MAX(BBSecondsToTicks(idle), minimumWait);
            while (_running && !_dataArrived && now < deadline) {
                struct timespec wait = RelativeTimespec(deadline - now);
                pthread_cond_timedwait_relative_np(&_cond, &_lock, &wait);
                now = mach_absolute_time();
            }
            _dataArrived = NO;
            deadline = now;
            continue;
        }
        deadline += period;
        // Late (held off, or a long pump): continue the grid from now rather than catching up with back-to-back pumps
        if (deadline < now + minimumWait) deadline = now + minimumWait;
        while (_running && now < deadline) {
            struct timespec wait = RelativeTimespec(deadline - now);
            pthread_cond_timedwait_relative_np(&_cond, &_lock, &wait);
            now = mach_absolute_time();
        }
        _dataArrived = NO;
    }
    pthread_mutex_unlock(&_lock);
    tMediaThreadOwner = NULL;
}

// The fetch thread: new sound is readable. Wakes the media thread if it sleeps (event driven)
- (void)dataArrived {
    pthread_mutex_lock(&_lock);
    _dataArrived = YES;
    pthread_cond_signal(&_cond);
    pthread_mutex_unlock(&_lock);
}

// On the media thread with _lock held, after a pump (event driven): how long to sleep. 0 keeps the 2 ms grid (a packet waits
// for the send buffer, or the encoder has not put out its first packet yet); else until the pacing budget allows the next
// encode while enough sound waits, or the idle limit while it doesn't (new sound wakes it earlier)
- (double)eventWaitSeconds {
    if (_failed || _pending.count > 0 || _framesPerPacket <= 0) return 0;
    size_t perCall = _encoder.framesPerCall;
    if ((size_t)[_source availableFrames] < perCall) return kIdleWaitSeconds;
    double missing = (double)perCall - _paceBudgetFrames;
    if (missing <= 0) return 0;
    // Refilled at no less than kPaceRate: at the wake-up the budget is there
    return MIN(missing / (_rate * kPaceRate), kIdleWaitSeconds);
}

// On the media thread with _lock held: hand the handler calls queued during the pump to the main queue, never calling out
// with _lock held
- (void)postNotifications {
    if (_notifications.count == 0) return;
    NSArray<dispatch_block_t> *blocks = [_notifications copy];
    [_notifications removeAllObjects];
    pthread_mutex_unlock(&_lock);
    for (dispatch_block_t block in blocks) dispatch_async(dispatch_get_main_queue(), block);
    pthread_mutex_lock(&_lock);
}

- (void)braceFor:(double)seconds {
    pthread_mutex_lock(&_lock);
    if ([_encoder respondsToSelector:@selector(braceFor:)]) [_encoder braceFor:seconds];
    pthread_mutex_unlock(&_lock);
}

- (void)restartAdaptiveBitrate {
    pthread_mutex_lock(&_lock);
    if ([_encoder respondsToSelector:@selector(restartAdaptiveBitrate)]) [_encoder restartAdaptiveBitrate];
    pthread_mutex_unlock(&_lock);
}

- (BOOL)replaceEncoderWith:(id<A2DPEncoder> _Nullable (^)(void))factory {
    pthread_mutex_lock(&_lock);
    id<A2DPEncoder> previous = _encoder;
    id<A2DPEncoder> encoder = factory();
    if (encoder) {
        if ([previous respondsToSelector:@selector(rtpSequence)] && [encoder respondsToSelector:@selector(setRtpSequence:)]) {
            encoder.rtpSequence = previous.rtpSequence;
            encoder.rtpTimestamp = previous.rtpTimestamp;
        }
        _encoder = encoder;
        _encoderTicksAbr = [encoder respondsToSelector:@selector(tickAdaptiveBitrate:queueDepth:)];
        _lastAbrTicks = mach_absolute_time();
        _framesSincePacket = 0;
        _framesPerPacket = 0;
        if (encoder.framesPerCall != previous.framesPerCall) {
            _pcm = [NSMutableData dataWithLength:encoder.framesPerCall * kPCMBytesPerSample];
        }
        [self resetPacing];
    }
    pthread_mutex_unlock(&_lock);
    return encoder != nil;
}

- (BOOL)applyConfiguration:(CodecConfiguration *)configuration {
    pthread_mutex_lock(&_lock);
    BOOL applied = [_encoder respondsToSelector:@selector(applyConfiguration:)] && [_encoder applyConfiguration:configuration];
    pthread_mutex_unlock(&_lock);
    return applied;
}

- (BOOL)applyOutMTU:(uint16_t)outMTU {
    pthread_mutex_lock(&_lock);
    size_t before = _encoder.framesPerCall;
    BOOL applied = [_encoder respondsToSelector:@selector(applyOutMTU:)] && [_encoder applyOutMTU:outMTU];
    // Packets of a different length (SBC reopens with fewer frames per packet): size the PCM buffer and the pacing for them, as
    // replaceEncoderWith: does
    if (applied && _encoder.framesPerCall != before) {
        _pcm = [NSMutableData dataWithLength:_encoder.framesPerCall * kPCMBytesPerSample];
        _framesSincePacket = 0;
        _framesPerPacket = 0;
        [self resetPacing];
    }
    pthread_mutex_unlock(&_lock);
    return applied;
}

// fail:, finish and checkStall: run on the media thread inside a pump (_lock held): they only queue the handler call, which
// postNotifications dispatches to the main queue once _lock is released
- (void)fail:(NSString *)reason {
    if (_failed) return;
    _failed = YES;
    _running = NO;
    BBLog(@"%@ encoder error: %@", _label, reason);
    void (^handler)(NSString *) = _failureHandler;
    if (handler) [_notifications addObject:[^{ handler(reason); } copy]];
}

- (void)finish {
    _running = NO;
    void (^handler)(void) = _finishedHandler;
    if (handler) [_notifications addObject:[handler copy]];
}

// File playback: how many frames should have been read from the file by now, a little ahead of the clock
- (double)dueFrames:(double)elapsed {
    return elapsed * _rate + kPrefillCalls * _encoder.framesPerCall - _lateFrames;
}

// Live capture: frames that may sit in the capture queue as part of the normal arrival cadence (one chunk plus fetch jitter)
- (double)captureBaselineFrames {
    double baseline = _rate * _captureJitterSeconds;
    if (_sourceReportsChunks) baseline += MIN((double)[_source chunkFrames], _rate * kPCMSourceMaxChunkSeconds);
    return baseline;
}

// Largest pacing budget (frames): a little over one packet, and never less than one encode call. Before the encoder's first
// packet its packet size is unknown, so one encode call stands in for it
- (double)paceMaxBurst:(size_t)perCall {
    double packet = _framesPerPacket > 0 ? _framesPerPacket : (double)perCall;
    return MAX(packet * kPaceBurstPackets, (double)perCall);
}

// Stream (re)start or new encoder: the first packet may go out at once, pacing starts from it
- (void)resetPacing {
    _lastPaceTicks = mach_absolute_time();
    _paceBudgetFrames = [self paceMaxBurst:_encoder.framesPerCall];
}

- (void)refillPaceBudget:(size_t)perCall {
    uint64_t now = mach_absolute_time();
    double dt = now > _lastPaceTicks ? MIN(BBTicksToSeconds(now - _lastPaceTicks), kPaceMaxStepSeconds) : 0;
    _lastPaceTicks = now;
    double available = (double)[_source availableFrames];
    double factor = available <= [self captureBaselineFrames] ? kPaceRate : kPaceCatchUpRate;
    // Capped also while the source is short of data or the socket is blocked: idle time never adds up to a burst
    _paceBudgetFrames = MIN(_paceBudgetFrames + dt * _rate * factor, [self paceMaxBurst:perCall]);
}

// Until the encoder has put out its first packet its packet size is unknown: let it run to that packet unpaced (at most one
// packet's worth of frames)
- (BOOL)paceAllows:(size_t)perCall {
    return _framesPerPacket <= 0 || _paceBudgetFrames >= (double)perCall;
}

- (void)pump {
    double elapsed = BBTicksToSeconds(mach_absolute_time() - _startTicks);
    size_t perCall = _encoder.framesPerCall;
    if (_capture) {
        [self refillPaceBudget:perCall];
    } else {
        if (!_lateSettled && elapsed >= _depthWarmupUntil) {
            // Headphones fill their buffer before they start playing, which holds the first writes back, and a file is not
            // sent faster than it plays, so what was late then stays late (Focal Bathys with SBC at 504 kbps: a steady
            // 0.1 s). Take that as where the timeline starts, once, so that only falling further behind counts as the
            // link not keeping up
            _lateSettled = YES;
            _lateFrames = MAX(0, [self dueFrames:elapsed] - (double)_framesConsumed - (double)perCall);
        }
        // Too far behind (link congested): drop PCM before encoding to catch up with the clock, keeping the bitstream itself continuous
        double target = [self dueFrames:elapsed];
        while (!_sourceEnded && _pending.count == 0 && target - (double)_framesConsumed > _rate * kMaxLagSeconds) {
            if ([_source read:_pcm.mutableBytes frames:perCall] < perCall) _sourceEnded = YES;
            _framesConsumed += perCall;
            _droppedFrames += perCall;
        }
    }
    // Adaptive bitrate on the wall clock, before anything is encoded or sent: while the media channel is blocked nothing is
    // encoded, and an encoder that only advanced its adaptive bitrate per encode froze its step-downs, backoff and braces
    uint64_t now = mach_absolute_time();
    double abrDt = now > _lastAbrTicks ? MIN(BBTicksToSeconds(now - _lastAbrTicks), kAbrMaxStepSeconds) : 0;
    _lastAbrTicks = now;
    if (_encoderTicksAbr && abrDt > 0) {
        [_encoder tickAdaptiveBitrate:abrDt queueDepth:[self depthForAdaptiveBitrate:elapsed]];
    }
    while (!_failed) {
        if (_pending.count == 0) {
            BOOL due = _capture ? [_source availableFrames] >= perCall && [self paceAllows:perCall]
                                : (double)(_framesConsumed + perCall) <= [self dueFrames:elapsed];
            if (!due) break;
            if (_sourceEnded) {
                [self finish];
                return;
            }
            if (![self encodeNext:elapsed]) break;
            if (_capture) _paceBudgetFrames = MAX(0, _paceBudgetFrames - (double)perCall);
            if (_pending.count == 0) continue;  // encoder is still accumulating frames
        }
        NSData *packet = _pending.firstObject;
        if (!SendBufferEmpty(_socket.fd)) {
            [self noteBlocked:elapsed];
            [self checkStall:elapsed];
            break;
        }
        ssize_t sent = [_socket sendBytes:packet.bytes length:packet.length];
        int sendError = errno;
        if (sent > 0 && sent < (ssize_t)packet.length) {
            // The kernel took only the front of the packet: those bytes are on their way and must never be sent again. Keep
            // the rest as the head of the queue and write it once the socket is writable again
            NSUInteger written = (NSUInteger)sent;
            _pending[0] = [packet subdataWithRange:NSMakeRange(written, packet.length - written)];
            _bytes += (uint64_t)sent;
            _partialWrites++;
            _lastSendTime = elapsed;
            if (elapsed - _lastPartialLogTime >= kPartialWriteLogSeconds) {
                _lastPartialLogTime = elapsed;
                BBLog(@"%@ media packet partially written: %zd of %lu bytes, rest queued (partial writes %llu)", _label, sent,
                    (unsigned long)packet.length, (uint64_t)_partialWrites);
            }
            break;
        }
        if (sent != (ssize_t)packet.length) {
            // Send buffer full: keep this packet for the next write; the encoder state has already advanced, so it must not be dropped
            if (sent < 0 && (sendError == EAGAIN || sendError == EWOULDBLOCK || sendError == EINTR)) {
                [self noteBlocked:elapsed];
            } else if (++_failedWrites <= 3) {
                BBLog(@"Media packet write failed: returned %zd, errno %d", sent, sent < 0 ? sendError : 0);
            }
            [self checkStall:elapsed];
            break;
        }
        if (_blockStartTime >= 0) {
            double gap = elapsed - _blockStartTime;
            [self endBlock:elapsed];
            // A write gap >= 100 ms after warmup can starve a ~200 ms headphone jitter buffer even when capture does not drop
            // frames; query Wi-Fi state off the real-time media thread
            if (gap >= 0.1 && elapsed >= _depthWarmupUntil && elapsed - _lastBlockLogTime >= 2.0) {
                _lastBlockLogTime = elapsed;
                NSString *label = _label;
                double gapMs = gap * 1000;
                double targetKbps = _encoder.bitrateKbps;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    BBLog(@"%@ media channel blocked for %.0f ms (encoder target %.0f kbps, Wi-Fi: %@)", label, gapMs, targetKbps, A2DPWiFiSummary());
                });
            }
        }
        _lastSendTime = elapsed;
        _stallReported = NO;
        if (_packets == 0) BBLog(@"First %@ packet written: %lu bytes %@ …", _label, (unsigned long)packet.length, BBHex(packet.bytes, MIN(16, packet.length)));
        _packets++;
        _bytes += packet.length;
        [_pending removeObjectAtIndex:0];
    }
    if (elapsed - _kbpsTime >= 1) {
        _recentKbps = (_bytes - _kbpsBytes) * 8 / (elapsed - _kbpsTime) / 1000;
        _kbpsTime = elapsed;
        _kbpsBytes = _bytes;
    }
    if (elapsed - _lastStatsTime >= (_capture ? 10 : 2)) [self logStats:elapsed];
}

- (void)checkStall:(double)elapsed {
    if (_stallReported || elapsed - _lastSendTime < kStallSeconds) return;
    _stallReported = YES;
    BBLog(@"%@ media channel: nothing written for %.1f s, headphones no longer accepting (packets sent %llu)",
        _label, elapsed - _lastSendTime, _packets);
    double maxKbps = [_encoder respondsToSelector:@selector(mediaStalled)] ? [_encoder mediaStalled] : 0;
    void (^handler)(double) = _stallHandler;
    if (handler) [_notifications addObject:[^{ handler(maxKbps); } copy]];
}

// Send queue depth (packets): packets not yet written into the media channel, plus the PCM backlogged in live capture and not yet encoded, converted to packets.
// When streaming cannot keep up we stop encoding first, so the backlog sits in the capture buffer and counting only pending packets would always give 0–1.
// Subtract what the capture queue holds as part of its normal cadence (captureBaselineFrames): one arrival chunk plus 12 ms of
// fetch jitter. Subtracting only the 12 ms made 50-85 ms Core Audio IO buffers read as a 3-9 packet backlog the moment the
// warm-up ended, and LDAC ABR dropped a tier on a healthy link and locked the starting tier out
- (NSUInteger)queueDepth {
    NSUInteger depth = _pending.count;
    // Use the latest packet's sample count rather than the stream-wide average: for codecs whose packet duration varies with
    // bitrate (LDAC ranges from 256 to 768 samples/packet at 48 kHz), a cumulative average lags behind tier changes by minutes
    double framesPerPacket = _framesPerPacket > 0 ? _framesPerPacket : (double)_encoder.framesPerCall;
    if (!_capture && _packets > 0) {
        // File playback has no capture backlog, so a link that cannot keep up only shows as the sent audio falling behind the
        // clock: count that lag in packets too, or adaptive bitrate never sees it and never steps down
        double elapsed = BBTicksToSeconds(mach_absolute_time() - _startTicks);
        double lag = [self dueFrames:elapsed] - (double)_framesConsumed - _rate * kCaptureJitterSeconds;
        if (lag > 0 && framesPerPacket > 0) depth += (NSUInteger)(lag / framesPerPacket);
        return depth;
    }
    if (!_capture || _packets == 0) return depth;
    // Separate statements: C leaves the operand order of a subtraction unspecified, and availableFrames' acquire load of the
    // ring head must come before captureBaselineFrames' relaxed load of chunkFrames (published before the frames it covers)
    double available = (double)[_source availableFrames];
    double backlog = available - [self captureBaselineFrames];
    if (backlog > 0 && framesPerPacket > 0) depth += (NSUInteger)(backlog / framesPerPacket);
    return depth;
}

// Media thread: the queue depth adaptive bitrate gets at elapsed, 0 during the warm-up after the start. Live capture only counts
// as drained once a packet went out: before that queueDepth leaves the capture backlog out
- (NSUInteger)depthForAdaptiveBitrate:(double)elapsed {
    if (_depthWarmup.endedAt < 0 && elapsed < _depthWarmup.holdUntil) return 0;
    return MediaStreamerDepthWarmupFilter(&_depthWarmup, elapsed, [self queueDepth], _packets > 0);
}

// With _lock held, from the periodic stats line or the pause, never per pump: how the warm-up of a live capture start ended,
// once per start
- (void)logDepthWarmup {
    if (!_capture || _depthWarmupLogged || _depthWarmup.endedAt < 0) return;
    _depthWarmupLogged = YES;
    double after = _depthWarmup.endedAt - _depthWarmup.startedAt;
    if (_depthWarmup.depthAtEnd == 0) {
        BBLog(@"%@ queue depth warm-up ended %.2f s after the start: the start backlog drained", _label, after);
    } else {
        BBLog(@"%@ queue depth warm-up ended at its %.0f s limit with %lu packets still queued, reported to adaptive bitrate", _label,
            after, (unsigned long)_depthWarmup.depthAtEnd);
    }
}

- (BOOL)encodeNext:(double)elapsed {
    size_t perCall = _encoder.framesPerCall;
    // Encoders on the wall-clock tick (pump) get their depth there, never twice
    if (!_encoderTicksAbr && [_encoder respondsToSelector:@selector(reportQueueDepth:)]) {
        [_encoder reportQueueDepth:[self depthForAdaptiveBitrate:elapsed]];
    }
    uint8_t *pcm = _pcm.mutableBytes;
    size_t got = [_source read:pcm frames:perCall];
    if (got < perCall) {
        memset(pcm + got * kPCMBytesPerSample, 0, (perCall - got) * kPCMBytesPerSample);
        if (!_capture) _sourceEnded = YES;
    }
    _framesConsumed += perCall;
    _framesSincePacket += perCall;
    uint64_t begin = mach_absolute_time();
    NSString *error = nil;
    NSArray<NSData *> *packets = [_encoder encode:pcm error:&error];
    double seconds = BBTicksToSeconds(mach_absolute_time() - begin);
    if (!packets) {
        [self fail:error ?: @"encoder gave no reason"];
        return NO;
    }
    _encodeSeconds += seconds;
    _encodeMax = MAX(_encodeMax, seconds);
    _encodeCount++;
    if (packets.count == 0) {
        _emptyCalls++;
    } else {
        _framesPerPacket = (double)_framesSincePacket / (double)packets.count;
        _framesSincePacket = 0;
    }
    [_pending addObjectsFromArray:packets];
    return YES;
}

- (void)logStats:(double)elapsed {
    [self logDepthWarmup];
    double interval = elapsed - _lastStatsTime;
    double kbps = (_bytes - _lastStatsBytes) * 8 / interval / 1000;
    NSString *captureInfo = @"";
    SystemAudioSource *capture = [_source isKindOfClass:SystemAudioSource.class] ? (SystemAudioSource *)_source : nil;
    if (capture) {
        // The measured capture rate should match the sample rate configured on the headphones; the cumulative average only counts windows where data kept coming (the virtual device produces no data when no app is playing)
        double captureRate = (capture.capturedFrames - _lastCapturedFrames) / interval;
        if (fabs(captureRate - _rate) < _rate * 0.05) {
            _rateSeconds += interval;
            _rateFrames += capture.capturedFrames - _lastCapturedFrames;
        }
        double averageRate = _rateSeconds >= 60 ? _rateFrames / _rateSeconds : 0;
        captureInfo = [NSString stringWithFormat:@", measured capture %.0f Hz%@, capture dropped %llu frames, silent packets %llu", captureRate,
                       averageRate ? [NSString stringWithFormat:@" (cumulative average %.1f Hz)", averageRate] : @"", capture.droppedFrames, capture.silentReads];
        _lastCapturedFrames = capture.capturedFrames;
    }
    uint64_t blockedWrites = _blockedWrites;
    uint64_t deltaBlocked = blockedWrites - _lastStatsBlocked;
    double maxBlockMs = (_blockStartTime >= 0 ? MAX(_maxBlockSeconds, elapsed - _blockStartTime) : _maxBlockSeconds) * 1000;
    NSString *blockInfo = deltaBlocked > 0
        ? [NSString stringWithFormat:@"%llu (+%llu, max %.0f ms)", blockedWrites, deltaBlocked, maxBlockMs]
        : [NSString stringWithFormat:@"%llu (+0)", blockedWrites];
    BBLog(@"%@ streamed %.0f s: %.1f s of audio, %llu packets, recent bitrate %.1f kbps (encoder target %.0f), encode avg %.2f ms, max %.2f ms, no packet out %llu times, buffer full %@, dropped %llu samples, write failures %llu, partial writes %llu%@, %@",
        _label, elapsed, _framesConsumed / _rate, _packets, kbps, _encoder.bitrateKbps, _encodeCount ? _encodeSeconds / _encodeCount * 1000 : 0,
        _encodeMax * 1000, _emptyCalls, blockInfo, _droppedFrames, _failedWrites, (uint64_t)_partialWrites, captureInfo, [self blockSummary]);
    _lastStatsTime = elapsed;
    _lastStatsBytes = _bytes;
    _lastStatsBlocked = blockedWrites;
    _encodeMax = 0;
    _maxBlockSeconds = 0;
}

// Write blocks so far (a block still going on included), for the periodic stats and the totals; both lines give the partial
// writes themselves
- (NSString *)blockSummary {
    MediaStreamerBlockStats stats = self.blockStats;
    return [NSString stringWithFormat:@"write blocks >=50/100/200 ms: %llu/%llu/%llu (longest %.0f ms), SO_SNDBUF %d, SO_SNDLOWAT %d",
            stats.blocksOver50ms, stats.blocksOver100ms, stats.blocksOver200ms, stats.maxBlockMs, stats.sendBufferBytes,
            stats.sendLowWaterBytes];
}

- (void)logTotals {
    pthread_mutex_lock(&_lock);
    if (_packets) {
        BBLog(@"%@ streaming totals: %llu packets, %.1f KB, %.1f s of audio, encode avg %.2f ms, buffer full %llu times, dropped %llu samples, write failures %llu, partial writes %llu; %@", _label,
            _packets, _bytes / 1024.0, _framesConsumed / _rate,
            _encodeCount ? _encodeSeconds / _encodeCount * 1000 : 0, (uint64_t)_blockedWrites, _droppedFrames, _failedWrites, (uint64_t)_partialWrites,
            [self blockSummary]);
    }
    pthread_mutex_unlock(&_lock);
}

@end
