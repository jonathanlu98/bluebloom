#import "BBExperiments.h"
#include <stdatomic.h>

NSString *const BBExperimentsVisibleKey = @"BBShowExperiments";

NSString *const BBExperimentSlowABRKey = @"BBExpSlowABR";

NSNotificationName const BBExperimentsDidChangeNotification = @"BBExperimentsDidChangeNotification";
NSString *const BBExperimentChangedKey = @"key";

static NSString *const kTestSuspendAfterSecondsKey = @"BBExpTestSuspendAfterSeconds";
static NSString *const kTestResumeAfterSecondsKey = @"BBExpTestResumeAfterSeconds";
static NSString *const kAutoConnectKey = @"BBExpAutoConnect";
// Retired keys kept only so resetAll clears leftovers from earlier builds
static NSString *const kRetiredLogLinkStateKey = @"BBExpLogLinkState";
static NSString *const kRetiredKeepWarmKey = @"BBExpKeepWarm";
static NSString *const kRetiredAvrcpKeepaliveKey = @"BBExpAVRCPKeepalive";
static NSString *const kRetiredAvrcpKeepaliveSecondsKey = @"BBExpAVRCPKeepaliveSeconds";
static NSString *const kRetiredLightWakeKey = @"BBExpLightWake";
static NSString *const kRetiredForceNewLinkKey = @"BBExpForceNewLink";
static NSString *const kRetiredForceNewLinkAfterSecondsKey = @"BBExpForceNewLinkAfterSeconds";
static NSString *const kRetiredHighPriorityKey = @"BBExpHighPriority";
static NSString *const kRetiredForceScanSecondsKey = @"BBExpForceScanSeconds";
// Became a regular setting, on by default (Settings › Advanced, the app's InheritACLPriority; A2DPSource.inheritACLPriority)
static NSString *const kRetiredInheritACLPriorityKey = @"BBExpInheritACLPriority";
// Became built-in behavior: SBC and aptX always use 2-DH3 packets while a Bluetooth LE pointer shares the radio (A2DPEffectiveMTU)
static NSString *const kRetiredShortPacketsKey = @"BBExpShortPackets";

static const double kTestResumeDefaultSeconds = 20;

static NSUserDefaults *Defaults(void) {
    return NSUserDefaults.standardUserDefaults;
}

// A stored interval, or the default when it is missing or below the minimum
static double Seconds(NSString *key, double minimum, double fallback) {
    double seconds = [Defaults() doubleForKey:key];
    return seconds >= minimum ? seconds : fallback;
}

static BOOL Switch(NSString *key, BOOL fallback) {
    return [Defaults() objectForKey:key] ? [Defaults() boolForKey:key] : fallback;
}

static BOOL StoredSlowABR(void) { return Switch(BBExperimentSlowABRKey, NO); }

// Updates a cached switch and announces it when it changed
static void Update(_Atomic BOOL *cache, BOOL value, NSString *key) {
    if (atomic_exchange_explicit(cache, value, memory_order_relaxed) == value) return;
    [NSNotificationCenter.defaultCenter postNotificationName:BBExperimentsDidChangeNotification object:nil
                                                    userInfo:@{ BBExperimentChangedKey: key }];
}

@implementation BBExperiments {
    // Cached so any thread reads them without a lock (BitrateAdapter calls slowABR on every 2 ms ABR tick)
    _Atomic BOOL _slowABR;
}

+ (BBExperiments *)shared {
    static BBExperiments *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [BBExperiments new]; });
    return shared;
}

- (instancetype)init {
    if ((self = [super init])) {
        atomic_store_explicit(&_slowABR, StoredSlowABR(), memory_order_relaxed);
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(defaultsDidChange)
                                                   name:NSUserDefaultsDidChangeNotification object:nil];
    }
    return self;
}

- (void)defaultsDidChange {
    Update(&_slowABR, StoredSlowABR(), BBExperimentSlowABRKey);
}

- (void)store:(BOOL)value key:(NSString *)key {
    [Defaults() setBool:value forKey:key];
    [self defaultsDidChange];
}

+ (NSArray<NSString *> *)allKeys {
    return @[BBExperimentSlowABRKey,
             kTestSuspendAfterSecondsKey, kTestResumeAfterSecondsKey, kAutoConnectKey,
             kRetiredLogLinkStateKey,
             kRetiredKeepWarmKey, kRetiredAvrcpKeepaliveKey, kRetiredAvrcpKeepaliveSecondsKey,
             kRetiredLightWakeKey, kRetiredForceNewLinkKey, kRetiredForceNewLinkAfterSecondsKey,
             kRetiredHighPriorityKey, kRetiredForceScanSecondsKey,
             kRetiredInheritACLPriorityKey, kRetiredShortPacketsKey];
}

+ (void)resetAll {
    for (NSString *key in [self allKeys]) [Defaults() removeObjectForKey:key];
    [[self shared] defaultsDidChange];
}

- (BOOL)slowABR { return atomic_load_explicit(&_slowABR, memory_order_relaxed); }
- (void)setSlowABR:(BOOL)value { [self store:value key:BBExperimentSlowABRKey]; }

- (double)testSuspendAfterSeconds { return [Defaults() doubleForKey:kTestSuspendAfterSecondsKey]; }
- (void)setTestSuspendAfterSeconds:(double)value { [Defaults() setDouble:value forKey:kTestSuspendAfterSecondsKey]; }

- (double)testResumeAfterSeconds { return Seconds(kTestResumeAfterSecondsKey, 1, kTestResumeDefaultSeconds); }
- (void)setTestResumeAfterSeconds:(double)value { [Defaults() setDouble:value forKey:kTestResumeAfterSecondsKey]; }

- (BOOL)autoConnect { return [Defaults() boolForKey:kAutoConnectKey]; }

- (NSArray<NSString *> *)activeNames {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    if (self.slowABR) [names addObject:@"slow-abr"];
    if (self.testSuspendAfterSeconds > 0) {
        [names addObject:[NSString stringWithFormat:@"test-suspend (after %.0f s, resume after %.0f s)", self.testSuspendAfterSeconds, self.testResumeAfterSeconds]];
    }
    if (self.autoConnect) [names addObject:@"auto-connect"];
    return names;
}

- (NSString *)summary {
    NSArray<NSString *> *names = [self activeNames];
    return names.count ? [names componentsJoinedByString:@", "] : @"none";
}

- (NSInteger)activeCount {
    return (NSInteger)[self activeNames].count;
}

@end
