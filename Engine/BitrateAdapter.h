// BitrateAdapter: moves up and down between a few bitrate tiers (tier 0 is the highest) by send queue depth, for codecs without built-in adaptive bitrate (SBC, AAC and codec plugins;
// LDAC uses libldac's own ABR). Before each encode the encoder feeds in the queue depth once (packets, MediaStreamer queueDepth, normally 0;
// the streamer reports 0 for at least the first second after the stream opens or resumes from pause, with live capture until the start backlog drained, at most 3 s:
// MediaStreamerDepthWarmup) and the audio duration of that encode, and changes encoding parameters when the tier changes.
// A backlog of ≥3 packets (about 50 ms) drops one tier, ≥6 packets drops two, then waits 0.5 seconds before looking again; 8 seconds in a row without backlog (raiseInterval when set) raises one tier
// (15 seconds under slow recovery — A2DPSlowRecoveryCached: 2.4 GHz Wi-Fi, a Bluetooth LE pointer, or the slow-abr experiment).
// Each raise is on trial until it has held for 30 seconds (60 under slow recovery), also while a raise further up is tried. Dropping below the tier during the trial locks that tier out, starting at 30 seconds
// (120 under slow recovery), doubling on each failure in a row, up to 300 seconds (600). A raise of 1.5x or more over the tier below (a big-step ladder, e.g. LHDC V5's former 480 → 900 kbps; it now has tiers in between) keeps
// doubling up to 30 minutes once it has failed 3 times in a row. Each tier keeps its own lockout and backoff; holding a tier for the trial clears them for that tier and the ones below.
// Backoff state is kept across instances by key (reused when the stream reopens after idle suspend or after reconfiguring, not when it was saved more than 10 minutes ago),
// and the lockout time has the wall-clock gap deducted. restartProbing (and forgetSavedResults for saved state) clears it all when the radio conditions improve or the user
// changes the bitrate settings.
// Used only on the streaming queue, except braceFor:, restartProbing and forgetSavedResults.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface BitrateAdapter : NSObject
// name is for logging; tierKbps is each tier's bitrate (high to low); start is the starting tier; key distinguishes backoff state (usually codec ID + device address)
- (instancetype)initWithName:(NSString *)name tierKbps:(NSArray<NSNumber *> *)tierKbps startTier:(int)start key:(NSString *)key;
@property (nonatomic, readonly) int tier;
@property (nonatomic, readonly) double kbps;
// Highest allowed tier (media channel MTU, the limit recorded for these headphones); if the current tier is higher, drop to it immediately
@property (nonatomic) int topTier;
// Seconds without backlog before trying one tier higher. 0 (the default) keeps 8 s, 15 s under slow recovery; otherwise this
// value, doubled under slow recovery. For ladders with small steps between tiers (LHDC V5 sets 4), where each raise risks less
@property (nonatomic) double raiseInterval;
// Store the backoff state under the key now (also done on dealloc): for a replacement created while this instance is still alive
- (void)saveGuard;
// Feed one queue depth; returns YES if the tier changed
- (BOOL)updateWithDepth:(NSUInteger)depth seconds:(double)seconds;
// Jump to a tier (when switching from a fixed tier to adaptive, continue from the current tier); not counted as a trial raise
- (void)jumpToTier:(int)tier;
// Ahead of radio activity known to be coming (macOS scans for nearby devices for about 15 s when the user comes back to the Mac):
// at the next update, drop one tier and stay at or below it for this long. Not counted as congestion, so no tier is locked out.
// Any queue
- (void)braceFor:(double)seconds;
// The radio conditions improved (Wi-Fi left 2.4 GHz or went off) or the user changed the bitrate settings: at the next update, forget
// every failed raise and its lockout, so higher tiers are tried again after the usual calm period. Any queue
- (void)restartProbing;
// Forget the results saved by every key. An adapter alive now no longer saves its own when released, unless restartProbing has
// taken effect on it since. Any queue
+ (void)forgetSavedResults;
@end

NS_ASSUME_NONNULL_END
