#import "BitrateAdapter.h"
#include <stdatomic.h>
#import "A2DPCodec.h"
#import "Coexistence.h"
#import "BBLog.h"
#include <os/lock.h>

static const NSUInteger kDropDepth = 3;
static const NSUInteger kDropTwoDepth = 6;
static const double kDropInterval = 0.5;     // after dropping a tier, wait this long before looking again (even at a lower bitrate the backlog takes a while to drain)
static const double kRaiseSeconds = 8;
static const double kProbeHoldSeconds = 30;
static const double kBackoffInitial = 30;
static const double kBackoffMax = 300;
// A raise to a tier this many times the bitrate of the one below is a big step: it fails more often and costs more when it does than
// the small steps of other ladders (LDAC at most 1.5x). It applies to any ladder with such a step; LHDC V5 had one (480/500 → 900 kbps)
// until it got the tiers in between (CodecLHDCV5.m), which is where the observation below comes from. Once a big step has failed
// kBigStepFailures times in a row its lockout keeps doubling up to kBigStepBackoffMax instead of stopping at BackoffMax(); a change of
// radio conditions (restartProbing) still has it tried again at once. Observed 2026-12-10 (MacBook Pro M1 Pro, LHDC V5 earbuds): the link
// never held 900 kbps, and with the 300 s cap every raise to it failed within 0.2-0.7 s, 11 times in 53 minutes, each with a short stall
static const double kBigStepRatio = 1.5;
static const int kBigStepFailures = 3;
static const double kBigStepBackoffMax = 1800;
// Saved results older than this (wall clock) are not reused: the radio conditions have likely changed since
static const double kSavedResultsMaxAge = 600;

// Automatic on 2.4 GHz Wi-Fi, with a Bluetooth LE pointer connected, or always when BBExperiments.slowABR is on
// (A2DPSlowRecoveryCached): wait longer before trying a higher tier and much longer after a failed attempt, so the bitrate
// does not bounce between two tiers under radio coexistence
static BOOL UseSlowRecovery(void) { return A2DPSlowRecoveryCached(); }
// requested: the adapter's raiseInterval; 0 keeps the defaults above, otherwise it applies as is and doubles under slow recovery
static double RaiseSeconds(double requested) {
    BOOL slow = UseSlowRecovery();
    if (requested > 0) return slow ? requested * 2 : requested;
    return slow ? 15 : kRaiseSeconds;
}
static double ProbeHoldSeconds(void) { return UseSlowRecovery() ? 60 : kProbeHoldSeconds; }
static double BackoffInitial(void) { return UseSlowRecovery() ? 120 : kBackoffInitial; }
static double BackoffMax(void) { return UseSlowRecovery() ? 600 : kBackoffMax; }

typedef struct {
    double lockedUntil;  // adapter clock (seconds) until which raising to this tier is not allowed (0 = not locked)
    double backoff;      // lockout after the next failed raise (0 = no failure since the tier last held or was reset)
    int failures;        // failed raises to this tier in a row
    bool onTrial;        // raised to and not yet held for ProbeHoldSeconds(); a raise further up does not end it
    double trialStart;   // adapter clock of that raise
} TierState;

// Saved per tier by bitrate (kbps), not tier index, so a different bitrate ladder under the same key (e.g. SBC XQ → SBC, AAC 320k → 192k,
// LHDC V5 at 44.1 kHz → 48 kHz) never applies one ladder's results to an unrelated bitrate
typedef struct {
    double kbps;
    double lockedUntil;  // wall clock (CFAbsoluteTime) until which the tier stays locked out (0 = not locked)
    double backoff;
    int failures;
} SavedTier;

@interface BBSavedAdapterResults : NSObject
@property (nonatomic) CFAbsoluteTime savedAt;
@property (nonatomic, copy) NSArray<NSValue *> *tiers;  // SavedTier
@end

@implementation BBSavedAdapterResults
@end

static NSMutableDictionary<NSString *, BBSavedAdapterResults *> *gSaved;
static uint64_t gGeneration;  // forgetSavedResults count: an adapter saves its results only if it has seen the latest one
static os_unfair_lock gSavedLock = OS_UNFAIR_LOCK_INIT;

@implementation BitrateAdapter {
    NSString *_name;
    NSString *_key;
    NSArray<NSNumber *> *_tierKbps;
    int _tierCount;
    TierState *_states;
    NSArray<NSValue *> *_otherTiers;  // saved results for bitrates not on this ladder, saved again unchanged
    uint64_t _generation;
    double _clock;      // duration of audio encoded so far (seconds)
    double _calmSince, _lastDrop;
    _Atomic(double) _bracePending;  // braceFor: seconds requested, taken at the next update
    _Atomic(bool) _restartPending;  // restartProbing requested, taken at the next update
    double _braceUntil;
    int _braceTier;     // highest tier allowed until _braceUntil
}

- (instancetype)initWithName:(NSString *)name tierKbps:(NSArray<NSNumber *> *)tierKbps startTier:(int)start key:(NSString *)key {
    if ((self = [super init])) {
        _name = [name copy];
        _key = [key copy];
        _tierKbps = [tierKbps copy];
        _tierCount = (int)tierKbps.count;
        _states = calloc((size_t)MAX(_tierCount, 1), sizeof(TierState));
        _tier = MAX(0, MIN(start, _tierCount - 1));
        os_unfair_lock_lock(&gSavedLock);
        _generation = gGeneration;
        BBSavedAdapterResults *saved = gSaved[key];
        os_unfair_lock_unlock(&gSavedLock);
        if (saved && _tierCount > 0) [self loadSaved:saved];
    }
    return self;
}

- (void)loadSaved:(BBSavedAdapterResults *)saved {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    double age = now - saved.savedAt;
    if (age > kSavedResultsMaxAge) {
        BBLog(@"%@ adaptive bitrate: the previous stream's results are %.0f minutes old, starting afresh", _name, age / 60);
        return;
    }
    NSMutableArray<NSValue *> *others = [NSMutableArray array];
    for (NSValue *value in saved.tiers) {
        SavedTier tier;
        [value getValue:&tier size:sizeof tier];
        int index = [self tierForKbps:tier.kbps];
        if (index < 0) {
            [others addObject:value];
            continue;
        }
        _states[index].failures = tier.failures;
        double cap = [self backoffMaxForTier:index];
        _states[index].backoff = MIN(tier.backoff, cap);
        // The adapter clock starts at 0, so the time left is the lockout's end
        if (tier.lockedUntil > now) _states[index].lockedUntil = MIN(tier.lockedUntil - now, cap);
    }
    _otherTiers = others;
    int start = _tier, locked = -1;
    for (int i = _tier; i < _tierCount; i++) {
        if (_states[i].lockedUntil > 0) locked = i;
    }
    if (locked >= 0) {
        _tier = MIN(locked + 1, _tierCount - 1);
        if (_tier != start) {
            BBLog(@"%@ adaptive bitrate: reusing the previous stream's result, starting at %.0f kbps, trying %.0f kbps again in %.0f s", _name, self.kbps,
                  _tierKbps[locked].doubleValue, _states[locked].lockedUntil);
        }
    }
}

- (void)dealloc {
    [self saveGuard];
    free(_states);
    _states = NULL;
}

- (void)saveGuard {
    if (!_states) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSMutableArray<NSValue *> *tiers = [NSMutableArray arrayWithArray:_otherTiers ?: @[]];
    for (int i = 0; i < _tierCount; i++) {
        TierState state = _states[i];
        if (state.backoff <= 0 && state.failures == 0 && state.lockedUntil <= _clock) continue;
        SavedTier tier = {
            _tierKbps[i].doubleValue,
            state.lockedUntil > _clock ? now + (state.lockedUntil - _clock) : 0,
            state.backoff,
            state.failures,
        };
        [tiers addObject:[NSValue valueWithBytes:&tier objCType:@encode(SavedTier)]];
    }
    BBSavedAdapterResults *results = [BBSavedAdapterResults new];
    results.savedAt = now;
    results.tiers = tiers;
    os_unfair_lock_lock(&gSavedLock);
    if (_generation == gGeneration) {
        if (!gSaved) gSaved = [NSMutableDictionary dictionary];
        gSaved[_key] = results;
    }
    os_unfair_lock_unlock(&gSavedLock);
}

+ (void)forgetSavedResults {
    os_unfair_lock_lock(&gSavedLock);
    gGeneration++;
    [gSaved removeAllObjects];
    os_unfair_lock_unlock(&gSavedLock);
}

- (int)tierForKbps:(double)kbps {
    for (int i = 0; i < _tierCount; i++) {
        if (fabs(_tierKbps[i].doubleValue - kbps) < 0.5) return i;
    }
    return -1;
}

- (double)kbps {
    return _tierKbps[_tier].doubleValue;
}

- (void)setTopTier:(int)topTier {
    _topTier = MAX(0, MIN(topTier, _tierCount - 1));
    if (_tier < _topTier) _tier = _topTier;
}

- (void)jumpToTier:(int)tier {
    _tier = MAX(_topTier, MIN(tier, _tierCount - 1));
    _calmSince = _clock;
    [self endTrials];
}

// Trials that can no longer be judged (a brace or a jump moved the tier for another reason): neither held nor failed
- (void)endTrials {
    for (int i = 0; i < _tierCount; i++) _states[i].onTrial = false;
}

- (void)moveTo:(int)tier reason:(NSString *)reason {
    BBLog(@"%@ adaptive bitrate: %.0f → %.0f kbps (%@)", _name, self.kbps, _tierKbps[tier].doubleValue, reason);
    _tier = tier;
}

- (void)braceFor:(double)seconds {
    atomic_store(&_bracePending, seconds);
}

- (void)restartProbing {
    atomic_store(&_restartPending, true);
}

- (double)backoffMaxForTier:(int)tier {
    BOOL bigStep = tier + 1 < _tierCount && _tierKbps[tier].doubleValue >= _tierKbps[tier + 1].doubleValue * kBigStepRatio;
    return bigStep && _states[tier].failures >= kBigStepFailures ? MAX(BackoffMax(), kBigStepBackoffMax) : BackoffMax();
}

// A raise to tier did not hold through its trial: lock it out for its backoff, then double the backoff for next time
- (void)lockOut:(int)tier heldFor:(double)held {
    TierState *state = &_states[tier];
    state->onTrial = false;
    if (state->backoff <= 0) state->backoff = BackoffInitial();
    state->failures++;
    state->lockedUntil = _clock + state->backoff;
    BBLog(@"%@ adaptive bitrate: link cannot sustain %.0f kbps (dropped after %.1f s), not trying this tier again for %.0f s", _name,
          _tierKbps[tier].doubleValue, held, state->backoff);
    double cap = [self backoffMaxForTier:tier];
    state->backoff = MIN(state->backoff * 2, cap);
}

- (BOOL)updateWithDepth:(NSUInteger)depth seconds:(double)seconds {
    _clock += seconds;
    if (atomic_exchange(&_restartPending, false)) {
        memset(_states, 0, sizeof(TierState) * (size_t)_tierCount);
        _otherTiers = nil;
        _calmSince = _clock;
        os_unfair_lock_lock(&gSavedLock);
        _generation = gGeneration;
        os_unfair_lock_unlock(&gSavedLock);
        BBLog(@"%@ adaptive bitrate: forgot earlier failed raises, trying higher tiers again", _name);
    }
    double brace = atomic_exchange(&_bracePending, 0.0);
    if (brace > 0) {
        _braceUntil = _clock + brace;
        _braceTier = MIN(_tier + 1, _tierCount - 1);
        _calmSince = _clock;
        if (_braceTier != _tier) {
            [self endTrials];
            [self moveTo:_braceTier reason:[NSString stringWithFormat:@"bracing for Bluetooth scanning for %.0f s", brace]];
            return YES;
        }
    }
    // Slow recovery may have just turned off (the Bluetooth LE pointer went away): a backoff or lockout from it (up to 600 s)
    // is cut to the current mode's maximum (big steps keep their 30 minute cap once they have failed enough times)
    for (int i = 0; i < _tierCount; i++) {
        double cap = [self backoffMaxForTier:i];
        if (_states[i].backoff > cap) _states[i].backoff = cap;
        if (_states[i].lockedUntil > _clock + cap) _states[i].lockedUntil = _clock + cap;
    }
    if (depth > 0) _calmSince = _clock;
    int drop = _clock - _lastDrop < kDropInterval ? 0 : depth >= kDropTwoDepth ? 2 : depth >= kDropDepth ? 1 : 0;
    if (drop && _tier < _tierCount - 1) {
        int tier = MIN(_tier + drop, _tierCount - 1);
        // Dropping below a tier still on trial means the link cannot hold it, however long it lasted (a raise that only
        // failed after 3 s used to count as holding, and was tried again 15 s later). Trials at or below the new tier go on
        for (int i = 0; i < tier; i++) {
            if (_states[i].onTrial) [self lockOut:i heldFor:_clock - _states[i].trialStart];
        }
        _lastDrop = _clock;
        [self moveTo:tier reason:[NSString stringWithFormat:@"backlog %lu packets", (unsigned long)depth]];
        return YES;
    }
    for (int i = 0; i < _tierCount; i++) {
        if (!_states[i].onTrial || _clock - _states[i].trialStart < ProbeHoldSeconds()) continue;
        // The tier held through its trial: it and every tier below it can be tried freely again. Higher tiers keep their
        // results: failing at tier A, dropping lower, then holding a tier below A does not show that A can hold
        for (int j = i; j < _tierCount; j++) _states[j] = (TierState){ 0 };
        break;
    }
    double raiseSeconds = RaiseSeconds(_raiseInterval);
    if (depth == 0 && _clock - _calmSince >= raiseSeconds && _tier > _topTier) {
        int tier = _tier - 1;
        if (_states[tier].lockedUntil > _clock) return NO;
        if (_clock < _braceUntil && tier < _braceTier) return NO;
        _states[tier].onTrial = true;
        _states[tier].trialStart = _clock;
        _calmSince = _clock;
        [self moveTo:tier reason:[NSString stringWithFormat:@"no backlog for %.0f s", raiseSeconds]];
        return YES;
    }
    return NO;
}

@end
