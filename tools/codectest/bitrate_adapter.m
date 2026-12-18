// BitrateAdapter policy test, on simulated time (no waiting): an adapter fed one queue depth per encode call by a model link that
// builds a backlog at bitrates above its capacity. Checks: a big step (LHDC V5 480 → 900 kbps) the link never holds keeps backing off
// past the 5 minute cap after 3 failures in a row, up to 30 minutes; small steps stay at the cap; a raise that fails late in its trial
// is locked out too; holding a tier through its trial clears it and the tiers below, not the ones above; restartProbing forgets
// failures; results are reused by key, not when forgotten, and an adapter alive when they are forgotten does not save its own;
// raiseInterval (LHDC V5's finer ladder) replaces the raise wait and doubles under slow recovery, and 0 keeps the default.
// Runs once with the timings of the Wi-Fi band this Mac is on, and once more with the slow recovery timings of 2.4 GHz Wi-Fi when
// it is not on 2.4 GHz (forced in memory, never written to the app's settings).
// bazel run //tools/codectest:bitrate_adapter (or bazel test); exit code is 0 when everything passes.
// BITRATE_TEST_VERBOSE=1 also prints the adapter's log.

#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <stdatomic.h>
#import "A2DPCodec.h"
#import "BBExperiments.h"
#import "BBLog.h"
#import "BitrateAdapter.h"

static NSMutableArray<NSString *> *gLog;
static int gFailures;
static BOOL gSlow;

static void Check(BOOL ok, NSString *what) {
    printf("  %s %s\n", ok ? "ok  " : "FAIL", what.UTF8String);
    if (!ok) gFailures++;
}

// Timings BitrateAdapter uses on this Wi-Fi band
static double RaiseSeconds(void) { return gSlow ? 15 : 8; }
static double HoldSeconds(void) { return gSlow ? 60 : 30; }
static double BackoffInitial(void) { return gSlow ? 120 : 30; }
static double BackoffMax(void) { return gSlow ? 600 : 300; }

static const double kStep = 240.0 / 44100;  // one LHDC V5 encode call at 44.1 kHz

// Capacity of the model link at a time, and how long a tier above it lasts before the backlog shows
typedef double (^CapacityAt)(double now);

@interface Sim : NSObject
@property (nonatomic, strong) BitrateAdapter *adapter;
@property (nonatomic) double now;
@property (nonatomic) double atTierSince;
@property (nonatomic) double failAfter;
@property (nonatomic, copy) CapacityAt capacity;
@property (nonatomic, strong) NSMutableArray<NSArray<NSNumber *> *> *raises;  // [time, kbps]
@end

@implementation Sim
- (instancetype)initWithAdapter:(BitrateAdapter *)adapter capacity:(CapacityAt)capacity failAfter:(double)failAfter {
    if ((self = [super init])) {
        _adapter = adapter;
        _capacity = [capacity copy];
        _failAfter = failAfter;
        _raises = [NSMutableArray array];
    }
    return self;
}

- (void)runFor:(double)seconds {
    double end = _now + seconds;
    while (_now < end) {
        double kbps = _adapter.kbps;
        NSUInteger depth = kbps > _capacity(_now) + 0.5 && _now - _atTierSince >= _failAfter ? 4 : 0;
        _now += kStep;
        if ([_adapter updateWithDepth:depth seconds:kStep]) {
            if (_adapter.kbps > kbps) [_raises addObject:@[ @(_now), @(_adapter.kbps) ]];
            _atTierSince = _now;
        }
    }
}

- (NSUInteger)raisesTo:(double)kbps from:(double)start to:(double)end {
    NSUInteger count = 0;
    for (NSArray<NSNumber *> *raise in _raises) {
        if (fabs(raise[1].doubleValue - kbps) < 0.5 && raise[0].doubleValue >= start && raise[0].doubleValue < end) count++;
    }
    return count;
}
@end

// Lockout durations logged for a bitrate, in order, from the log lines since `from`
static NSArray<NSNumber *> *Lockouts(double kbps, NSUInteger from) {
    NSMutableArray<NSNumber *> *result = [NSMutableArray array];
    NSString *prefix = [NSString stringWithFormat:@"link cannot sustain %.0f kbps", kbps];
    for (NSUInteger i = from; i < gLog.count; i++) {
        NSString *line = gLog[i];
        if (![line containsString:prefix]) continue;
        NSRange range = [line rangeOfString:@"again for "];
        if (range.location != NSNotFound) [result addObject:@([[line substringFromIndex:NSMaxRange(range)] doubleValue])];
    }
    return result;
}

static NSArray<NSNumber *> *Ladder44(void) { return @[ @900, @480, @400, @320, @240 ]; }

static void BigStepBacksOffPastTheCap(void) {
    printf("A big step the link never holds (LHDC V5 480 → 900 kbps, link carries 700)\n");
    NSUInteger mark = gLog.count;
    BitrateAdapter *adapter = [[BitrateAdapter alloc] initWithName:@"Test" tierKbps:Ladder44() startTier:1 key:@"test/big-step"];
    Sim *sim = [[Sim alloc] initWithAdapter:adapter capacity:^double(double now) { return 700; } failAfter:0.3];
    [sim runFor:7200];
    NSArray<NSNumber *> *lockouts = Lockouts(900, mark);
    NSMutableArray<NSNumber *> *expected = [NSMutableArray array];
    for (double backoff = BackoffInitial(); expected.count < lockouts.count; backoff = MIN(backoff * 2, expected.count >= 3 ? 1800 : BackoffMax())) {
        [expected addObject:@(backoff)];
    }
    Check([lockouts isEqualToArray:expected], [NSString stringWithFormat:@"lockouts %@ s (expected %@)", [lockouts componentsJoinedByString:@", "],
                                               [expected componentsJoinedByString:@", "]]);
    Check(lockouts.count >= 4 && lockouts.lastObject.doubleValue == 1800, @"backs off up to 30 minutes");
    NSUInteger first = [sim raisesTo:900 from:0 to:3600], second = [sim raisesTo:900 from:3600 to:7200];
    Check(first <= 7 && second <= 2, [NSString stringWithFormat:@"tried 900 kbps %lu times in the first hour, %lu in the second (the 5 minute cap "
                                                                 "alone would be about 14 and 12)", (unsigned long)first, (unsigned long)second]);
    Check(fabs(adapter.kbps - 480) < 0.5, @"plays at 480 kbps in between");
}

static void SmallStepsStayAtTheCap(void) {
    printf("Small steps the link never holds (400 kbps over 320, link carries 350)\n");
    NSUInteger mark = gLog.count;
    BitrateAdapter *adapter = [[BitrateAdapter alloc] initWithName:@"Test" tierKbps:@[ @400, @320, @240 ] startTier:1 key:@"test/small-steps"];
    Sim *sim = [[Sim alloc] initWithAdapter:adapter capacity:^double(double now) { return 350; } failAfter:0.3];
    [sim runFor:7200];
    NSArray<NSNumber *> *lockouts = Lockouts(400, mark);
    double longest = [[lockouts valueForKeyPath:@"@max.doubleValue"] doubleValue];
    Check(lockouts.count > 6 && longest == BackoffMax(), [NSString stringWithFormat:@"%lu lockouts, longest %.0f s (cap %.0f s)", (unsigned long)lockouts.count,
                                                                                     longest, BackoffMax()]);
}

static void LateFailureLocksOut(void) {
    printf("A raise that fails late in its trial (400 kbps backs up after 10 s)\n");
    NSUInteger mark = gLog.count;
    // 400 is the top tier, so no raise further up takes over while it is on trial
    BitrateAdapter *adapter = [[BitrateAdapter alloc] initWithName:@"Test" tierKbps:@[ @400, @320, @240 ] startTier:1 key:@"test/late"];
    Sim *sim = [[Sim alloc] initWithAdapter:adapter capacity:^double(double now) { return 350; } failAfter:10];
    [sim runFor:RaiseSeconds() + 11];
    NSArray<NSNumber *> *lockouts = Lockouts(400, mark);
    Check(lockouts.count == 1 && lockouts[0].doubleValue == BackoffInitial(), [NSString stringWithFormat:@"locked out for %@ s after failing at %.0f s",
                                                                                lockouts.firstObject ?: @"no", sim.failAfter]);
    double failedAt = sim.now;
    [sim runFor:BackoffInitial() - 1];
    Check([sim raisesTo:400 from:failedAt to:sim.now] == 0, @"not tried again during the lockout");
    [sim runFor:RaiseSeconds() + 2];
    Check([sim raisesTo:400 from:failedAt to:sim.now] == 1, @"tried again once the lockout is over");
}

static void HoldingClearsTheTierAndBelow(void) {
    printf("Holding a tier through its trial\n");
    NSUInteger mark = gLog.count;
    __block double capacity = 350;
    BitrateAdapter *adapter = [[BitrateAdapter alloc] initWithName:@"Test" tierKbps:@[ @480, @400, @320 ] startTier:2 key:@"test/hold"];
    Sim *sim = [[Sim alloc] initWithAdapter:adapter capacity:^double(double now) { return capacity; } failAfter:0.3];
    // 400 fails twice (lockouts initial, 2x)
    [sim runFor:RaiseSeconds() + BackoffInitial() + RaiseSeconds() + 5];
    Check(Lockouts(400, mark).count == 2, [NSString stringWithFormat:@"400 kbps failed twice (%lu)", (unsigned long)Lockouts(400, mark).count]);
    // The link improves to 450: 400 holds through its trial, also while 480 is tried (and fails) on top of it
    capacity = 450;
    [sim runFor:BackoffInitial() * 2 + RaiseSeconds() + HoldSeconds() + RaiseSeconds() + 5];
    NSUInteger higherFailures = Lockouts(480, mark).count;
    Check(higherFailures >= 1, [NSString stringWithFormat:@"480 kbps failed %lu times while 400 was on trial", (unsigned long)higherFailures]);
    // The link drops back: 400 now fails again, with its backoff cleared by holding
    NSUInteger before = gLog.count;
    capacity = 350;
    [sim runFor:2];
    [sim runFor:RaiseSeconds() + 5];
    NSArray<NSNumber *> *again = Lockouts(400, before);
    Check(again.count == 1 && again[0].doubleValue == BackoffInitial(), [NSString stringWithFormat:@"400 kbps starts from %.0f s again after holding (%@)",
                                                                           BackoffInitial(), again.firstObject ?: @"no lockout"]);
    // 480 keeps its results: holding 400 does not show 480 can hold, so its next lockout continues doubling
    higherFailures = Lockouts(480, mark).count;
    capacity = 450;
    before = gLog.count;
    [sim runFor:BackoffMax() + RaiseSeconds() * 3 + HoldSeconds() + 10];
    NSArray<NSNumber *> *higher = Lockouts(480, before);
    double expected = MIN(BackoffInitial() * pow(2, (double)higherFailures), BackoffMax());
    Check(higher.count >= 1 && higher[0].doubleValue == expected, [NSString stringWithFormat:@"480 kbps keeps doubling after %lu failures (%@ s, expected %.0f)",
                                                                     (unsigned long)higherFailures, higher.firstObject ?: @"no lockout", expected]);
}

static void RestartForgets(void) {
    printf("restartProbing (Wi-Fi left 2.4 GHz, bitrate settings changed)\n");
    BitrateAdapter *adapter = [[BitrateAdapter alloc] initWithName:@"Test" tierKbps:Ladder44() startTier:1 key:@"test/restart"];
    Sim *sim = [[Sim alloc] initWithAdapter:adapter capacity:^double(double now) { return 700; } failAfter:0.3];
    NSUInteger mark = gLog.count;
    [sim runFor:2000];
    NSArray<NSNumber *> *before = Lockouts(900, mark);
    Check(before.count >= 5 && before.lastObject.doubleValue > BackoffMax(), [NSString stringWithFormat:@"locked out for %@ s before", before.lastObject]);
    [adapter restartProbing];
    double restartAt = sim.now;
    mark = gLog.count;
    [sim runFor:RaiseSeconds() + 1];
    Check([sim raisesTo:900 from:restartAt to:sim.now] == 1, @"tries 900 kbps again right after the calm period");
    NSArray<NSNumber *> *after = Lockouts(900, mark);
    Check(after.count == 1 && after[0].doubleValue == BackoffInitial(), [NSString stringWithFormat:@"its lockout starts from %.0f s again (%@)",
                                                                           BackoffInitial(), after.firstObject ?: @"none"]);
}

static void SavedResults(void) {
    printf("Results saved across adapters\n");
    @autoreleasepool {
        BitrateAdapter *adapter = [[BitrateAdapter alloc] initWithName:@"Test" tierKbps:Ladder44() startTier:1 key:@"test/saved"];
        Sim *sim = [[Sim alloc] initWithAdapter:adapter capacity:^double(double now) { return 700; } failAfter:0.3];
        [sim runFor:RaiseSeconds() + 1];  // 900 failed once, locked out
    }
    NSUInteger mark = gLog.count;
    BitrateAdapter *next = [[BitrateAdapter alloc] initWithName:@"Test" tierKbps:Ladder44() startTier:0 key:@"test/saved"];
    Check(fabs(next.kbps - 480) < 0.5, [NSString stringWithFormat:@"the next stream starts below the locked-out tier (%.0f kbps)", next.kbps]);
    Sim *sim = [[Sim alloc] initWithAdapter:next capacity:^double(double now) { return 700; } failAfter:0.3];
    [sim runFor:BackoffInitial() + RaiseSeconds() + 2];
    NSArray<NSNumber *> *lockouts = Lockouts(900, mark);
    Check(lockouts.count == 1 && lockouts[0].doubleValue == BackoffInitial() * 2, [NSString stringWithFormat:@"and keeps doubling (%@ s)",
                                                                                     lockouts.firstObject ?: @"no lockout"]);
    next = nil;
    sim = nil;

    [BitrateAdapter forgetSavedResults];
    BitrateAdapter *fresh = [[BitrateAdapter alloc] initWithName:@"Test" tierKbps:Ladder44() startTier:0 key:@"test/saved"];
    Check(fabs(fresh.kbps - 900) < 0.5, @"after forgetSavedResults the next stream starts afresh");
    fresh = nil;

    // An adapter alive while results are forgotten (e.g. swapped out when Wi-Fi changed) must not save its older results
    @autoreleasepool {
        BitrateAdapter *old = [[BitrateAdapter alloc] initWithName:@"Test" tierKbps:Ladder44() startTier:1 key:@"test/stale"];
        Sim *oldSim = [[Sim alloc] initWithAdapter:old capacity:^double(double now) { return 700; } failAfter:0.3];
        [oldSim runFor:RaiseSeconds() + 1];
        [BitrateAdapter forgetSavedResults];
    }
    BitrateAdapter *after = [[BitrateAdapter alloc] initWithName:@"Test" tierKbps:Ladder44() startTier:0 key:@"test/stale"];
    Check(fabs(after.kbps - 900) < 0.5, @"an adapter alive when results were forgotten does not save its own");
    // One that restarted after the forgetting does save
    @autoreleasepool {
        Sim *restartedSim = [[Sim alloc] initWithAdapter:after capacity:^double(double now) { return 700; } failAfter:0.3];
        [BitrateAdapter forgetSavedResults];
        [after restartProbing];
        [restartedSim runFor:RaiseSeconds() + 1];
        after = nil;
    }
    BitrateAdapter *reused = [[BitrateAdapter alloc] initWithName:@"Test" tierKbps:Ladder44() startTier:0 key:@"test/stale"];
    Check(fabs(reused.kbps - 480) < 0.5, @"one that restarted since saves its results again");
}

static void RaiseInterval(void) {
    printf("raiseInterval: 0 keeps the default wait, 4 s waits 4 s (8 s under slow recovery)\n");
    for (NSNumber *interval in @[ @0, @4 ]) {
        BitrateAdapter *adapter = [[BitrateAdapter alloc] initWithName:@"Test" tierKbps:@[ @900, @850, @825, @800 ] startTier:3
                                                                  key:[NSString stringWithFormat:@"test/raise-interval-%@", interval]];
        adapter.raiseInterval = interval.doubleValue;
        Sim *sim = [[Sim alloc] initWithAdapter:adapter capacity:^double(double now) { return 2000; } failAfter:0];
        [sim runFor:3 * RaiseSeconds() + 1];
        double wait = interval.doubleValue > 0 ? (gSlow ? interval.doubleValue * 2 : interval.doubleValue) : RaiseSeconds();
        NSMutableArray<NSString *> *times = [NSMutableArray array];
        BOOL ok = sim.raises.count == 3;
        for (NSUInteger i = 0; i < sim.raises.count; i++) {
            double at = sim.raises[i][0].doubleValue;
            [times addObject:[NSString stringWithFormat:@"%.2f", at]];
            ok = ok && fabs(at - wait * (i + 1)) <= kStep * (i + 2);
        }
        Check(ok, [NSString stringWithFormat:@"raiseInterval %@: raises at %@ s (every %.0f s expected)", interval,
                                             [times componentsJoinedByString:@", "], wait]);
    }
}

// BitrateAdapter's slow recovery (2.4 GHz timings) without touching the app's settings: BBExperiments setSlowABR: writes them, so
// set the cached value it reads on the media thread directly
static void ForceSlowRecovery(BOOL on) {
    Ivar ivar = class_getInstanceVariable(BBExperiments.class, "_slowABR");
    if (!ivar) {
        Check(NO, @"BBExperiments has no _slowABR to force slow recovery with");
        return;
    }
    _Atomic BOOL *slot = (_Atomic BOOL *)((uint8_t *)(__bridge void *)[BBExperiments shared] + ivar_getOffset(ivar));
    atomic_store(slot, on);
}

static void RunAll(void) {
    [BitrateAdapter forgetSavedResults];
    BigStepBacksOffPastTheCap();
    SmallStepsStayAtTheCap();
    LateFailureLocksOut();
    HoldingClearsTheTierAndBelow();
    RestartForgets();
    SavedResults();
    RaiseInterval();
}

int main(void) {
    @autoreleasepool {
        gLog = [NSMutableArray array];
        BOOL verbose = getenv("BITRATE_TEST_VERBOSE") != NULL;
        BBLogSetSink(^(NSString *line) {
            @synchronized(gLog) { [gLog addObject:line]; }
            if (verbose) fprintf(stderr, "    | %s\n", line.UTF8String);
        });
        BOOL wasSlow = [BBExperiments shared].slowABR;
        gSlow = wasSlow || A2DPWiFiOn24GHz();
        printf("== Timings of %s\n", gSlow ? "2.4 GHz Wi-Fi (slow recovery)" : "5 GHz Wi-Fi or none");
        RunAll();
        if (!gSlow) {
            ForceSlowRecovery(YES);
            gSlow = YES;
            printf("== Timings of 2.4 GHz Wi-Fi (slow recovery, forced)\n");
            RunAll();
            ForceSlowRecovery(wasSlow);
        }
        BBLogSetSink(nil);
        printf("%s\n", gFailures ? "FAILED" : "All passed");
        return gFailures ? 1 : 0;
    }
}
