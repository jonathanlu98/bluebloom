// MediaStreamer: hands PCM to the encoder and writes media packets into the media channel, paced by the sample clock (test tone, file) or by the capture cadence (system audio, virtual device).
// Runs on a dedicated media thread (a pthread of its own, time-constraint real-time policy when the kernel grants it, user-interactive QoS otherwise) that pumps every 2 ms,
// unaffected by main-thread (UI, signaling) stalls; callbacks return to the main queue. The methods below may be called from any thread other than the media thread;
// those touching the encoder hold the media thread off between two pumps while they run.

#import <Foundation/Foundation.h>
#import "A2DPCodec.h"
#import "ClassicXPC.h"
#import "PCMSource.h"

NS_ASSUME_NONNULL_BEGIN

// How long the media channel refused data, over the streamer's life (every start and pause), for logs and diagnostics. A block
// runs from the first write the channel refuses until the next one it takes; blocks that begin during the warm-up after a
// start (headphones filling their buffer) are not counted. A gap of 100 ms or more can empty a ~200 ms headphone buffer even
// when no captured audio is thrown away. A block still going on is counted as if it ended when blockStats is read, and one
// going on when the stream pauses ends there. Kept by the media thread without locks; read with MediaStreamer blockStats
typedef struct {
    uint64_t blocksOver50ms;      // blocks that lasted at least 50 ms
    uint64_t blocksOver100ms;     // ... at least 100 ms (also counted above)
    uint64_t blocksOver200ms;     // ... at least 200 ms (also counted above)
    double maxBlockMs;            // longest block
    uint64_t blockedWrites;       // writes refused (send buffer not empty, or EAGAIN)
    uint64_t partialWrites;       // writes the kernel took only part of
    int sendBufferBytes;          // SO_SNDBUF read back after setting it to one packet (-1 when it could not be read)
    int sendLowWaterBytes;        // SO_SNDLOWAT read back likewise
} MediaStreamerBlockStats;

// The queue depth adaptive bitrate is told about after a start (and every resume from pause). What queues up then is not a
// slow link: writes block until the headphones start consuming (Bathys: about 0.53 s after START), and live capture piles up
// meanwhile and then drains at only 0.15 s per second (catch-up pacing). So the depth is reported as 0 for 1 s after the start
// and, when waitForDrain (live capture), until a depth of 0 has been measured once after a packet went out, but no longer than
// 3 s after the start: a queue still backed up then is congestion and goes through as it is. Plain C, no lock or allocation:
// the media thread runs it on every adaptive bitrate tick. Exposed for tools/codectest/streamer_pacing
typedef struct MediaStreamerDepthWarmup {
    double startedAt;       // elapsed seconds of the start
    double holdUntil;       // depth 0 before this, whatever the queue holds
    double limit;           // the warm-up ends here at the latest
    BOOL waitsForDrain;     // still waiting for the start backlog to drain once
    double endedAt;         // elapsed seconds when depths started going through; -1 while the warm-up lasts
    NSUInteger depthAtEnd;  // the depth that ended it: 0 when the backlog drained, else what went through at the limit
} MediaStreamerDepthWarmup;

FOUNDATION_EXPORT MediaStreamerDepthWarmup MediaStreamerDepthWarmupBegin(double startElapsed, BOOL waitForDrain);
// The depth to report at elapsed for the measured depth. drainMeasurable: a 0 shows the backlog drained (live capture: a packet
// went out, before that the capture backlog is not counted)
FOUNDATION_EXPORT NSUInteger MediaStreamerDepthWarmupFilter(MediaStreamerDepthWarmup *warmup, double elapsed, NSUInteger depth,
                                                            BOOL drainMeasurable);

@interface MediaStreamer : NSObject
// Called when the source runs out (test tone, file)
@property (nonatomic, copy, nullable) void (^finishedHandler)(void);
// Called when the encoder fails; streaming stops afterwards
@property (nonatomic, copy, nullable) void (^failureHandler)(NSString *reason);
// Called once (main queue) when nothing can be written into the media channel for several seconds in a row (the headphones stopped accepting data); the stream is kept and the upper layer decides whether to rebuild it; may fire again after writes resume.
// maxKbps is the highest bitrate the encoder believes the headphones can take (A2DPEncoder mediaStalled); 0 means bitrate is not the problem
@property (nonatomic, copy, nullable) void (^stallHandler)(double maxKbps);
// Bitrate actually written into the media channel over the last second (kbps, including RTP headers); readable from any thread
@property (nonatomic, readonly) double recentKbps;
@property (nonatomic, readonly) id<A2DPEncoder> encoder;
// Snapshot of the write blocking statistics; readable from any thread without holding the media thread off
@property (nonatomic, readonly) MediaStreamerBlockStats blockStats;

- (instancetype)initWithSocket:(L2CAPSocket *)socket rate:(double)rate source:(id<PCMSource>)source
                       encoder:(id<A2DPEncoder>)encoder label:(NSString *)label;
- (void)start;
// Swap encoders while streaming (same stream, only the encoding parameters change, e.g. LDAC tier, AAC bitrate): factory runs on the calling thread with the media thread held off, so the old encoder is not encoding while it runs
// (only one SBC encoder instance can exist globally; creating a new one invalidates the old one). Packets already encoded and waiting are still sent; RTP sequence numbers and timestamps continue on. If factory returns nil nothing is swapped and this returns NO
- (BOOL)replaceEncoderWith:(id<A2DPEncoder> _Nullable (^)(void))factory;
// Have the current encoder switch to new parameters in place (A2DPEncoder applyConfiguration:, media thread held off); returns NO if the encoder does not support it
- (BOOL)applyConfiguration:(CodecConfiguration *)configuration;
// Have the current encoder adjust to a new effective outgoing MTU in place (A2DPEncoder applyOutMTU:, media thread held off); returns NO if the encoder does not support it
- (BOOL)applyOutMTU:(uint16_t)outMTU;
// Stops and joins the media thread: on return nothing more will be sent (the socket can then be closed safely). Releasing the streamer does the same
- (void)pause;
// Has an adaptive encoder hold one tier lower for this long (A2DPEncoder braceFor:, media thread held off)
- (void)braceFor:(double)seconds;
// Has an adaptive encoder try higher tiers again (A2DPEncoder restartAdaptiveBitrate, media thread held off)
- (void)restartAdaptiveBitrate;
- (void)logTotals;
@end

NS_ASSUME_NONNULL_END
