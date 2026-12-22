#import "HeadsetControls.h"
#import "BBLog.h"
#include <mach/mach_time.h>

const NSUInteger HeadsetDiagnosticsCapacity = 200;
const NSUInteger HeadsetDiagnosticsMaxBytes = 96;
const double HeadsetHealthCooldownSeconds = 30 * 60;
const double HeadsetControlCoalesceSeconds = 0.15;
const double HeadsetControlMaxQueueSeconds = 10;

// "AA-BB-…" and "aa:bb:…" are one pair of headphones
static NSString *AddressKey(NSString *address) {
    return [address stringByReplacingOccurrencesOfString:@"-" withString:@":"].lowercaseString;
}

static BOOL SameValue(id a, id b) {
    if (!a || !b) return a == b;
    return [a isEqual:b];
}

// Failures that mean the RFCOMM/Bluetooth channel itself cannot be used right now: further queued automatic queries on the
// same wave would hit the same wall, so they are circuit-broken
static BOOL IsChannelLevelFailure(HeadsetFailureKind kind) {
    switch (kind) {
        case HeadsetFailureChannelClosed:
        case HeadsetFailureChannelRefused:
        case HeadsetFailureServiceMissing:
        case HeadsetFailureOpenTimeout:
        case HeadsetFailureNotConnected:
        case HeadsetFailurePermission:
            return YES;
        default:
            return NO;
    }
}

#pragma mark Time

@implementation HeadsetMainQueueClock

+ (instancetype)sharedClock {
    static HeadsetMainQueueClock *clock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ clock = [HeadsetMainQueueClock new]; });
    return clock;
}

- (double)now {
    return BBTicksToSeconds(mach_absolute_time());
}

- (void)after:(double)seconds perform:(dispatch_block_t)block {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0, seconds) * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}

@end

#pragma mark State

@implementation HeadsetControlError

+ (instancetype)errorWithKind:(HeadsetFailureKind)kind at:(double)at detail:(NSString *)detail {
    HeadsetControlError *error = [HeadsetControlError new];
    error->_kind = kind;
    error->_at = at;
    error->_detail = [detail copy] ?: @"";
    return error;
}

@end

@implementation HeadsetControlState

+ (instancetype)unknownState {
    return [HeadsetControlState new];
}

- (id)copyWithZone:(NSZone *)zone {
    return self;   // Immutable
}

- (HeadsetControlState *)clone {
    HeadsetControlState *copy = [HeadsetControlState new];
    copy->_known = _known;
    copy->_value = _value;
    copy->_basis = _basis;
    copy->_knownAt = _knownAt;
    copy->_pending = _pending;
    copy->_pendingTarget = _pendingTarget;
    copy->_pendingSince = _pendingSince;
    copy->_error = _error;
    return copy;
}

- (instancetype)stateWithKnown:(HeadsetControlKnown)known value:(id)value basis:(HeadsetControlBasis)basis at:(double)at {
    HeadsetControlState *copy = [self clone];
    copy->_known = known;
    copy->_value = known == HeadsetControlKnownUnknown ? nil : value;
    copy->_basis = known == HeadsetControlKnownUnknown ? HeadsetControlBasisNone : basis;
    copy->_knownAt = at;
    return copy;
}

- (instancetype)stateWithPending:(HeadsetControlPending)pending target:(id)target since:(double)since {
    HeadsetControlState *copy = [self clone];
    copy->_pending = pending;
    copy->_pendingTarget = pending == HeadsetControlPendingWriting ? target : nil;
    copy->_pendingSince = pending == HeadsetControlPendingNone ? 0 : since;
    return copy;
}

- (instancetype)stateWithError:(HeadsetControlError *)error {
    HeadsetControlState *copy = [self clone];
    copy->_error = error;
    return copy;
}

- (BOOL)isEqual:(id)object {
    if (![object isKindOfClass:HeadsetControlState.class]) return NO;
    HeadsetControlState *other = object;
    return _known == other->_known && SameValue(_value, other->_value) && _basis == other->_basis && _knownAt == other->_knownAt &&
           _pending == other->_pending && SameValue(_pendingTarget, other->_pendingTarget) && _pendingSince == other->_pendingSince &&
           _error == other->_error;
}

- (NSUInteger)hash {
    return (NSUInteger)_known ^ ((NSUInteger)_pending << 4) ^ [_value hash];
}

- (NSString *)summary {
    static NSArray<NSString *> *bases;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ bases = @[@"", @"query", @"ack", @"sentNoAck", @"restored"]; });
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    switch (_known) {
        case HeadsetControlKnownUnknown: [parts addObject:@"unknown"]; break;
        case HeadsetControlKnownConfirmed: [parts addObject:[NSString stringWithFormat:@"confirmed %@ (%@)", _value, bases[(NSUInteger)_basis]]]; break;
        case HeadsetControlKnownAssumed: [parts addObject:[NSString stringWithFormat:@"assumed %@ (%@)", _value, bases[(NSUInteger)_basis]]]; break;
    }
    if (_pending == HeadsetControlPendingWriting) [parts addObject:[NSString stringWithFormat:@"writing %@", _pendingTarget]];
    if (_pending == HeadsetControlPendingQuerying) [parts addObject:@"querying"];
    if (_error) [parts addObject:[NSString stringWithFormat:@"error %@", HeadsetFailureKindName(_error.kind)]];
    return [parts componentsJoinedByString:@", "];
}

- (NSString *)description {
    return self.summary;
}

@end

#pragma mark Diagnostics

@implementation HeadsetTrafficEntry

- (instancetype)initWithDirection:(HeadsetTrafficDirection)direction frame:(NSData *)frame note:(NSString *)note {
    if ((self = [super init])) {
        _date = [NSDate date];
        _direction = direction;
        _length = frame.length;
        NSUInteger kept = MIN(frame.length, HeadsetDiagnosticsMaxBytes);
        _hex = kept ? BBHex(frame.bytes, kept) : @"";
        _note = [note copy] ?: @"";
    }
    return self;
}

- (NSString *)line {
    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.dateFormat = @"HH:mm:ss.SSS";
    });
    NSString *time = [formatter stringFromDate:_date];
    if (_direction == HeadsetTrafficNote) return [NSString stringWithFormat:@"%@ -- %@", time, _note];
    NSString *more = _length > HeadsetDiagnosticsMaxBytes ? [NSString stringWithFormat:@" … (%lu bytes)", (unsigned long)_length]
                                                          : [NSString stringWithFormat:@" (%lu bytes)", (unsigned long)_length];
    return [NSString stringWithFormat:@"%@ %@ %@%@%@", time, _direction == HeadsetTrafficSent ? @"TX" : @"RX", _hex, more,
            _note.length ? [@" " stringByAppendingString:_note] : @""];
}

@end

@implementation HeadsetDiagnosticsLog {
    NSMutableDictionary<NSString *, NSMutableArray<HeadsetTrafficEntry *> *> *_entries;
}

+ (HeadsetDiagnosticsLog *)sharedLog {
    static HeadsetDiagnosticsLog *log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = [HeadsetDiagnosticsLog new]; });
    return log;
}

- (instancetype)init {
    if ((self = [super init])) _entries = [NSMutableDictionary dictionary];
    return self;
}

- (void)add:(HeadsetTrafficEntry *)entry address:(NSString *)address {
    if (!address.length) return;
    NSString *key = AddressKey(address);
    NSMutableArray<HeadsetTrafficEntry *> *list = _entries[key];
    if (!list) _entries[key] = list = [NSMutableArray array];
    [list addObject:entry];
    if (list.count > HeadsetDiagnosticsCapacity) [list removeObjectsInRange:NSMakeRange(0, list.count - HeadsetDiagnosticsCapacity)];
}

- (void)recordFrame:(NSData *)frame direction:(HeadsetTrafficDirection)direction address:(NSString *)address note:(NSString *)note {
    [self add:[[HeadsetTrafficEntry alloc] initWithDirection:direction frame:frame note:note] address:address];
}

- (void)recordNote:(NSString *)note address:(NSString *)address {
    [self add:[[HeadsetTrafficEntry alloc] initWithDirection:HeadsetTrafficNote frame:NSData.data note:note] address:address];
}

- (NSArray<HeadsetTrafficEntry *> *)entriesForAddress:(NSString *)address {
    return [_entries[AddressKey(address)] copy] ?: @[];
}

- (NSArray<NSString *> *)addresses {
    return [_entries.allKeys sortedArrayUsingSelector:@selector(compare:)];
}

- (NSString *)reportForAddress:(NSString *)address {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (HeadsetTrafficEntry *entry in [self entriesForAddress:address]) [lines addObject:entry.line];
    return [lines componentsJoinedByString:@"\n"];
}

- (void)clearAddress:(NSString *)address {
    [_entries removeObjectForKey:AddressKey(address)];
}

@end

#pragma mark Health

@interface HeadsetHealthEvent ()
@property (nonatomic, copy) NSString *address;
@property (nonatomic, copy) NSString *pluginIdentifier;
@property (nonatomic, copy) NSString *target;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) HeadsetCommandImportance importance;
@property (nonatomic) HeadsetFailureKind kind;
@property (nonatomic) NSUInteger count;
@property (nonatomic) double firstAt;
@property (nonatomic) double lastAt;
@property (nonatomic, copy) NSString *lastDetail;
@property (nonatomic) BOOL dismissed;
@end

@implementation HeadsetHealthEvent

- (NSString *)key {
    return [NSString stringWithFormat:@"%@|%@|%@", _address, _pluginIdentifier, _target];
}

@end

// The plugin a command or control operation comes from: "<plugin>#<n>", "<plugin>/<control>#set"; empty for the user's own
static NSString *PluginOf(NSString *identifier) {
    NSRange slash = [identifier rangeOfString:@"/"];
    NSRange hash = [identifier rangeOfString:@"#"];
    NSUInteger end = MIN(slash.location, hash.location);
    return end == NSNotFound ? @"" : [identifier substringToIndex:end];
}

// What a failure is counted under: a control's operations under the control (its writes and reads share one event), a
// command under its identifier
static NSString *TargetOf(NSString *identifier) {
    NSRange slash = [identifier rangeOfString:@"/"];
    NSRange hash = [identifier rangeOfString:@"#" options:NSBackwardsSearch];
    if (slash.location != NSNotFound && hash.location != NSNotFound && hash.location > slash.location) return [identifier substringToIndex:hash.location];
    return identifier;
}

@implementation HeadsetHealthMonitor {
    id<HeadsetControlClock> _clock;
    NSMutableDictionary<NSString *, HeadsetHealthEvent *> *_events;     // By key, this connection
    NSMutableDictionary<NSString *, NSNumber *> *_shownAt;              // By key, kept over connections
    NSMutableSet<NSString *> *_exhausted;                               // Keys of critical commands not to run automatically again
}

- (instancetype)initWithClock:(id<HeadsetControlClock>)clock {
    if ((self = [super init])) {
        _clock = clock;
        _events = [NSMutableDictionary dictionary];
        _shownAt = [NSMutableDictionary dictionary];
        _exhausted = [NSMutableSet set];
    }
    return self;
}

- (NSString *)keyOf:(HeadsetCommand *)command address:(NSString *)address {
    return [NSString stringWithFormat:@"%@|%@|%@", AddressKey(address), PluginOf(command.identifier), TargetOf(command.identifier)];
}

- (void)changed:(NSString *)address {
    if (_changeHandler) _changeHandler(AddressKey(address));
}

- (HeadsetHealthEvent *)recordReport:(HeadsetCommandReport *)report ofCommand:(HeadsetCommand *)command address:(NSString *)address {
    NSString *key = [self keyOf:command address:address];
    BOOL automatic = command.trigger != HeadsetCommandTriggerButton;
    if (report.outcome == HeadsetCommandOutcomeOK || report.outcome == HeadsetCommandOutcomeSent) {
        BOOL had = _events[key] != nil || [_exhausted containsObject:key];
        [_events removeObjectForKey:key];
        [_exhausted removeObject:key];
        if (had) [self changed:address];
        return nil;
    }
    // Not run because its condition did not hold is no failure; not run because the headphones are away is not worth showing
    if (report.outcome == HeadsetCommandOutcomeNotRun || !automatic) return nil;
    double now = _clock.now;
    HeadsetHealthEvent *event = _events[key];
    BOOL first = event == nil;
    if (first) {
        event = [HeadsetHealthEvent new];
        event.address = AddressKey(address);
        event.pluginIdentifier = PluginOf(command.identifier);
        event.target = TargetOf(command.identifier);
        event.name = command.name.length ? command.name : command.identifier;
        event.firstAt = now;
        _events[key] = event;
    }
    event.importance = MAX(event.importance, command.importance);
    event.kind = report.failure;
    event.count++;
    event.lastAt = now;
    event.lastDetail = report.detail;
    if (command.importance == HeadsetCommandImportanceCritical) [_exhausted addObject:key];
    BBLog(@"Headset health: %@ failed (%@), %lu time(s) on this connection%@", event.name, HeadsetFailureKindName(report.failure),
        (unsigned long)event.count, command.importance == HeadsetCommandImportanceCritical ? @"; not run automatically again on it" : @"");
    if (first && !event.dismissed) {
        NSNumber *shown = _shownAt[key];
        if (!shown || now - shown.doubleValue >= HeadsetHealthCooldownSeconds) {
            _shownAt[key] = @(now);
            if (_surfaceHandler) _surfaceHandler(event);
        }
    }
    [self changed:address];
    return event;
}

- (BOOL)shouldRunAutomatically:(HeadsetCommand *)command address:(NSString *)address {
    return command.trigger == HeadsetCommandTriggerButton || ![_exhausted containsObject:[self keyOf:command address:address]];
}

- (NSArray<HeadsetCommand *> *)commandsToRunAutomatically:(NSArray<HeadsetCommand *> *)commands address:(NSString *)address {
    NSMutableArray<HeadsetCommand *> *kept = [NSMutableArray array];
    for (HeadsetCommand *command in commands) {
        if ([self shouldRunAutomatically:command address:address]) {
            [kept addObject:command];
        } else {
            BBLog(@"Headset command \"%@\" not run automatically: it failed on this connection after its retries", command.name);
        }
    }
    return kept;
}

- (void)startConnectionForAddress:(NSString *)address {
    NSString *prefix = [AddressKey(address) stringByAppendingString:@"|"];
    BOOL had = NO;
    for (NSString *key in _events.allKeys) {
        if ([key hasPrefix:prefix]) {
            [_events removeObjectForKey:key];
            had = YES;
        }
    }
    for (NSString *key in _exhausted.allObjects) {
        if ([key hasPrefix:prefix]) {
            [_exhausted removeObject:key];
            had = YES;
        }
    }
    if (had) [self changed:address];
}

- (void)dismissEvent:(NSString *)key {
    HeadsetHealthEvent *event = _events[key];
    if (!event || event.dismissed) return;
    event.dismissed = YES;
    [self changed:event.address];
}

- (void)allowAgain:(NSString *)key {
    if (![_exhausted containsObject:key]) return;
    [_exhausted removeObject:key];
    NSString *address = [key componentsSeparatedByString:@"|"].firstObject ?: @"";
    [self changed:address];
}

- (NSArray<HeadsetHealthEvent *> *)eventsForAddress:(NSString *)address {
    NSString *prefix = [AddressKey(address) stringByAppendingString:@"|"];
    NSMutableArray<HeadsetHealthEvent *> *events = [NSMutableArray array];
    for (NSString *key in [_events.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        if ([key hasPrefix:prefix]) [events addObject:_events[key]];
    }
    return events;
}

- (NSArray<HeadsetHealthEvent *> *)openCriticalEventsForAddress:(NSString *)address {
    NSMutableArray<HeadsetHealthEvent *> *events = [NSMutableArray array];
    for (HeadsetHealthEvent *event in [self eventsForAddress:address]) {
        if (event.importance == HeadsetCommandImportanceCritical && !event.dismissed) [events addObject:event];
    }
    return events;
}

@end

#pragma mark Channel

typedef NS_ENUM(NSInteger, OperationKind) {
    OperationWrite,    // The control's gathered value, made into a command when it starts
    OperationQuery,
    OperationAction,
    OperationHook,
};

@interface HeadsetControlOperation : NSObject
@property (nonatomic) OperationKind kind;
@property (nonatomic) HeadsetControlPriority priority;
@property (nonatomic) NSUInteger serial;
@property (nonatomic) double queuedAt;
@property (nonatomic, copy, nullable) NSString *controlKey;
@property (nonatomic, strong, nullable) HeadsetCommand *command;
@property (nonatomic, copy, nullable) void (^completion)(HeadsetCommandReport *report);
// Background automatic operation: onConnect: restore/query, connected setControls: query, refreshControls, post-write readback
@property (nonatomic) BOOL automatic;
@end

@implementation HeadsetControlOperation
@end

@implementation HeadsetControlChannel {
    id<HeadsetControlClock> _clock;
    HeadsetCommandExecutor _executor;
    NSMutableDictionary<NSString *, HeadsetControl *> *_byKey;
    NSMutableDictionary<NSString *, HeadsetControlState *> *_states;
    NSMutableArray<HeadsetControlOperation *> *_queue;
    HeadsetControlOperation *_running;
    NSUInteger _serial;
    NSUInteger _generation;            // Callbacks and timers of before a lost link do nothing
    HeadsetRateLimiter *_limiter;
    BOOL _pumpScheduled;
    // Writes being gathered, per control: the latest value, whether a timer or a queued operation will take it, and when
    // the last write of the control started
    NSMutableDictionary<NSString *, id> *_slots;
    NSMutableSet<NSString *> *_gathering;
    NSMutableDictionary<NSString *, NSNumber *> *_lastWriteAt;
    // The last value of each control that was written or read, for onConnect: restore and remember: device
    NSMutableDictionary<NSString *, id> *_lastValues;
    HeadsetControlError *_readFailure;
}

- (instancetype)initWithAddress:(NSString *)address controls:(NSArray<HeadsetControl *> *)controls clock:(id<HeadsetControlClock>)clock
                       executor:(HeadsetCommandExecutor)executor {
    if ((self = [super init])) {
        _address = [address copy];
        _clock = clock;
        _executor = [executor copy];
        _byKey = [NSMutableDictionary dictionary];
        _states = [NSMutableDictionary dictionary];
        _queue = [NSMutableArray array];
        _limiter = [[HeadsetRateLimiter alloc] initWithRate:HeadsetFramesPerSecond burst:HeadsetFrameBurst];
        _slots = [NSMutableDictionary dictionary];
        _gathering = [NSMutableSet set];
        _lastWriteAt = [NSMutableDictionary dictionary];
        _lastValues = [NSMutableDictionary dictionary];
        self.controls = controls;
    }
    return self;
}

- (NSArray<HeadsetControl *> *)controls {
    NSMutableArray<HeadsetControl *> *list = [NSMutableArray array];
    for (NSString *key in [_byKey.allKeys sortedArrayUsingSelector:@selector(compare:)]) [list addObject:_byKey[key]];
    return list;
}

- (void)setControls:(NSArray<HeadsetControl *> *)controls {
    NSSet<NSString *> *previousKeys = [NSSet setWithArray:_byKey.allKeys];
    NSMutableDictionary<NSString *, HeadsetControl *> *byKey = [NSMutableDictionary dictionary];
    for (HeadsetControl *control in controls) {
        if (control.hasState || control.kind == HeadsetControlKindAction) byKey[control.key] = control;
    }
    _byKey = byKey;
    for (NSString *key in _states.allKeys) {
        if (!byKey[key]) {
            [_states removeObjectForKey:key];
            [_slots removeObjectForKey:key];
            [_gathering removeObject:key];
            [_lastValues removeObjectForKey:key];
        }
    }
    for (NSString *key in byKey) {
        if (!_states[key] && byKey[key].hasState) _states[key] = [HeadsetControlState unknownState];
    }
    BOOL anyQueryable = NO;
    for (HeadsetControl *control in byKey.allValues) {
        if (control.hasState && control.canQuery) {
            anyQueryable = YES;
            break;
        }
    }
    if (!anyQueryable) [self clearReadFailure];
    if (_linkUp) {
        for (NSString *key in [byKey.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            if ([previousKeys containsObject:key]) continue;
            HeadsetControl *control = byKey[key];
            if (!control.hasState || control.onConnect != HeadsetControlOnConnectQuery || !control.canQuery) continue;
            if ([self stateForControl:key].known == HeadsetControlKnownUnknown) [self enqueueQuery:control automatic:YES];
        }
    }
}

- (HeadsetControl *)controlForKey:(NSString *)key {
    return _byKey[key];
}

- (HeadsetControlState *)stateForControl:(NSString *)key {
    return _states[key] ?: [HeadsetControlState unknownState];
}

- (NSDictionary<NSString *, HeadsetControlState *> *)states {
    return [_states copy];
}

- (NSUInteger)queuedOperations {
    return _queue.count;
}

- (BOOL)busy {
    return _running != nil || _queue.count || _gathering.count;
}

- (void)setState:(HeadsetControlState *)state forKey:(NSString *)key {
    if (!_byKey[key].hasState || [_states[key] isEqual:state]) return;
    _states[key] = state;
    if (_stateHandler) _stateHandler(key, state);
}

- (void)clearErrorForControl:(NSString *)key {
    HeadsetControlState *state = _states[key];
    if (state.error) [self setState:[state stateWithError:nil] forKey:key];
}

- (void)updateReadFailure:(nullable HeadsetControlError *)failure {
    if (!_readFailure && !failure) return;
    _readFailure = failure;
    if (_readFailureHandler) _readFailureHandler(_readFailure);
}

- (void)clearReadFailure {
    [self updateReadFailure:nil];
}

- (NSUInteger)cancelQueuedAutomaticQueries {
    NSUInteger removed = 0;
    for (NSInteger i = (NSInteger)_queue.count - 1; i >= 0; i--) {
        HeadsetControlOperation *op = _queue[(NSUInteger)i];
        if (op.kind == OperationQuery && op.automatic) {
            [_queue removeObjectAtIndex:(NSUInteger)i];
            removed++;
        }
    }
    return removed;
}

#pragma mark Queue

- (void)enqueue:(HeadsetControlOperation *)operation {
    operation.serial = ++_serial;
    operation.queuedAt = _clock.now;
    [_queue addObject:operation];
    [_queue sortUsingComparator:^NSComparisonResult(HeadsetControlOperation *a, HeadsetControlOperation *b) {
        if (a.priority != b.priority) return a.priority < b.priority ? NSOrderedAscending : NSOrderedDescending;
        return a.serial < b.serial ? NSOrderedAscending : NSOrderedDescending;
    }];
    // An operation that still waits after HeadsetControlMaxQueueSeconds is given up, whatever holds the channel
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = _generation;
    [_clock after:HeadsetControlMaxQueueSeconds perform:^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_generation != generation || ![strongSelf->_queue containsObject:operation]) return;
        [strongSelf expire:operation];
    }];
    [self schedulePump];
}

- (void)schedulePump {
    if (_pumpScheduled) return;
    _pumpScheduled = YES;
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = _generation;
    [_clock after:0 perform:^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_pumpScheduled = NO;
        if (strongSelf->_generation == generation) [strongSelf pump];
    }];
}

- (void)expire:(HeadsetControlOperation *)operation {
    [_queue removeObject:operation];
    NSString *detail = [NSString stringWithFormat:@"waited more than %.0f s behind other operations", HeadsetControlMaxQueueSeconds];
    BBLog(@"Headset control operation dropped: %@", detail);
    HeadsetCommandReport *report = [HeadsetCommandReport reportWithOutcome:HeadsetCommandOutcomeFailed failure:HeadsetFailureBusy detail:detail sent:nil reply:nil attempts:0];
    if (operation.kind == OperationWrite && operation.controlKey) {
        NSString *key = operation.controlKey;
        [_gathering removeObject:key];
        id target = _slots[key];
        [_slots removeObjectForKey:key];
        HeadsetControlState *state = [self stateForControl:key];
        [self setState:[[state stateWithPending:HeadsetControlPendingNone target:nil since:0]
                           stateWithError:[HeadsetControlError errorWithKind:HeadsetFailureBusy at:_clock.now detail:detail]] forKey:key];
        HeadsetControl *control = _byKey[key];
        HeadsetCommand *command = target && control ? [control writeCommandForValue:target error:NULL] : nil;
        if (command && _reportHandler) _reportHandler(command, report);
        return;
    }
    if (operation.kind == OperationQuery && operation.controlKey) {
        HeadsetControlState *state = [self stateForControl:operation.controlKey];
        if (state.pending == HeadsetControlPendingQuerying) state = [state stateWithPending:HeadsetControlPendingNone target:nil since:0];
        if (!operation.automatic) {
            state = [state stateWithError:[HeadsetControlError errorWithKind:HeadsetFailureBusy at:_clock.now detail:detail]];
        }
        [self setState:state forKey:operation.controlKey];
    }
    if (operation.command && _reportHandler) _reportHandler(operation.command, report);
    if (operation.completion) operation.completion(report);
}

- (void)pump {
    if (_running || !_queue.count) return;
    double now = _clock.now;
    double wait = [_limiter waitAt:now];
    if (wait > 0) {
        __weak typeof(self) weakSelf = self;
        NSUInteger generation = _generation;
        [_clock after:wait perform:^{
            typeof(self) strongSelf = weakSelf;
            if (strongSelf && strongSelf->_generation == generation) [strongSelf pump];
        }];
        return;
    }
    HeadsetControlOperation *operation = _queue[0];
    [_queue removeObjectAtIndex:0];
    if (now - operation.queuedAt > HeadsetControlMaxQueueSeconds) {
        [self expire:operation];
        [self schedulePump];
        return;
    }
    HeadsetCommand *command = [self commandFor:operation];
    if (!command) {
        [self schedulePump];
        return;
    }
    [_limiter takeAt:now];
    operation.command = command;
    _running = operation;
    // What the control was before the write: a failure goes back to it
    HeadsetControlState *before = operation.controlKey ? [self stateForControl:operation.controlKey] : nil;
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = _generation;
    __block BOOL answered = NO;
    _executor(@[command], ^(NSDictionary<NSString *, HeadsetCommandReport *> *reports) {
        typeof(self) strongSelf = weakSelf;
        if (answered || !strongSelf || strongSelf->_generation != generation) return;
        answered = YES;
        HeadsetCommandReport *report = reports[command.identifier]
            ?: [HeadsetCommandReport reportWithOutcome:HeadsetCommandOutcomeNotRun failure:HeadsetFailureNotConnected detail:@"no report" sent:nil reply:nil attempts:0];
        [strongSelf finish:operation report:report before:before];
    });
}

// The command an operation runs; nil when there is nothing to run any more (its control is gone)
- (HeadsetCommand *)commandFor:(HeadsetControlOperation *)operation {
    if (operation.kind == OperationHook || operation.kind == OperationAction) return operation.command;
    HeadsetControl *control = operation.controlKey ? _byKey[operation.controlKey] : nil;
    if (!control) return nil;
    double now = _clock.now;
    if (operation.kind == OperationQuery) {
        HeadsetControlState *state = [self stateForControl:control.key];
        if (state.pending != HeadsetControlPendingWriting) [self setState:[state stateWithPending:HeadsetControlPendingQuerying target:nil since:now] forKey:control.key];
        return control.queryCommand;
    }
    NSString *key = control.key;
    id target = _slots[key];
    [_slots removeObjectForKey:key];
    [_gathering removeObject:key];
    if (!target) return nil;
    NSString *problem = nil;
    HeadsetCommand *command = [control writeCommandForValue:target error:&problem];
    if (!command) {
        HeadsetControlState *state = [self stateForControl:key];
        [self setState:[[state stateWithPending:HeadsetControlPendingNone target:nil since:0]
                           stateWithError:[HeadsetControlError errorWithKind:HeadsetFailurePluginInvalid at:now detail:problem ?: @""]] forKey:key];
        return nil;
    }
    if (operation.automatic) command.trigger = HeadsetCommandTriggerLinkReady;
    _lastWriteAt[key] = @(now);
    return command;
}

- (void)finish:(HeadsetControlOperation *)operation report:(HeadsetCommandReport *)report before:(HeadsetControlState *)before {
    _running = nil;
    HeadsetCommand *command = operation.command;
    switch (operation.kind) {
        case OperationWrite:
            [self wrote:command.controlValue control:operation.controlKey report:report before:before];
            break;
        case OperationQuery:
            [self queried:operation.controlKey report:report automatic:operation.automatic];
            break;
        case OperationHook:
            if (command.controlIdentifier.length) {
                HeadsetControl *control = [self controlOfCommand:command];
                if (control) [self wrote:command.controlValue control:control.key report:report before:before];
            }
            break;
        case OperationAction:
            if (report.outcome == HeadsetCommandOutcomeOK || report.outcome == HeadsetCommandOutcomeSent) {
                [self clearReadFailure];
                HeadsetControl *control = operation.controlKey ? _byKey[operation.controlKey] : nil;
                if (control) [self enqueueRefreshControlsFor:control];
            }
            break;
    }
    if (_reportHandler && command) _reportHandler(command, report);
    if (operation.completion) operation.completion(report);
    [self schedulePump];
}

- (HeadsetControl *)controlOfCommand:(HeadsetCommand *)command {
    if (!command.controlIdentifier.length) return nil;
    for (HeadsetControl *control in _byKey.allValues) {
        if ([control.identifier isEqualToString:command.controlIdentifier] && [command.identifier hasPrefix:control.pluginIdentifier] &&
            (command.identifier.length == control.pluginIdentifier.length ||
             [@[@"#", @"/"] containsObject:[command.identifier substringWithRange:NSMakeRange(control.pluginIdentifier.length, 1)]])) {
            return control;
        }
    }
    return nil;
}

#pragma mark State machine

// The pending part once an operation of the control is over: still writing when a newer value waits, or while the user's
// write of it is running (a report from elsewhere, applyReport:ofCommand:, came meanwhile: that write settles it)
- (HeadsetControlState *)settlePending:(HeadsetControlState *)state key:(NSString *)key {
    if (_slots[key]) return [state stateWithPending:HeadsetControlPendingWriting target:_slots[key] since:state.pendingSince ?: _clock.now];
    if (state.pending == HeadsetControlPendingWriting && _running.kind == OperationWrite && [_running.controlKey isEqualToString:key]) return state;
    return [state stateWithPending:HeadsetControlPendingNone target:nil since:0];
}

- (void)wrote:(id)target control:(NSString *)key report:(HeadsetCommandReport *)report before:(HeadsetControlState *)before {
    HeadsetControl *control = key ? _byKey[key] : nil;
    if (!control) return;
    double now = _clock.now;
    HeadsetControlState *state = [self stateForControl:key];
    BOOL acked = control.write.ackPattern.length > 0;
    switch (report.outcome) {
        case HeadsetCommandOutcomeOK:
        case HeadsetCommandOutcomeSent: {
            // Only bytes from the headphones confirm: a write without an ack is assumed
            BOOL confirmed = report.outcome == HeadsetCommandOutcomeOK && acked;
            state = [state stateWithKnown:confirmed ? HeadsetControlKnownConfirmed : HeadsetControlKnownAssumed value:target
                                    basis:confirmed ? HeadsetControlBasisAck : HeadsetControlBasisSentNoAck at:now];
            state = [state stateWithError:nil];
            _lastValues[key] = target;
            [self setState:[self settlePending:state key:key] forKey:key];
            [self clearReadFailure];
            if (control.readbackAfterSet && control.canQuery && !_slots[key]) [self enqueueQuery:control automatic:YES];
            if (!_slots[key]) [self enqueueRefreshControlsFor:control];
            return;
        }
        case HeadsetCommandOutcomeNotRun:
        case HeadsetCommandOutcomeFailed:
            break;
    }
    HeadsetFailureKind kind = report.failure != HeadsetFailureNone ? report.failure : HeadsetFailureWriteFailed;
    HeadsetControlError *error = [HeadsetControlError errorWithKind:kind at:now detail:report.detail];
    BOOL ambiguous = kind == HeadsetFailureNoReply || kind == HeadsetFailureChannelClosed || kind == HeadsetFailureBudgetExceeded;
    if (ambiguous) {
        // The headphones may have done it without saying so: the value is not known any more; read it when possible
        state = [state stateWithKnown:HeadsetControlKnownUnknown value:nil basis:HeadsetControlBasisNone at:now];
    } else {
        // Refused, or never sent: back to what it was
        state = [state stateWithKnown:before.known value:before.value basis:before.basis at:before.knownAt];
    }
    [self setState:[[self settlePending:state key:key] stateWithError:error] forKey:key];
    BBLog(@"Headset control %@: writing %@ failed (%@)%@", key, target, HeadsetFailureKindName(kind), ambiguous && control.canQuery ? @", reading it" : @"");
    if (ambiguous && control.canQuery && !_slots[key]) [self enqueueQuery:control automatic:YES];
}

- (void)queried:(NSString *)key report:(HeadsetCommandReport *)report automatic:(BOOL)automatic {
    HeadsetControl *control = key ? _byKey[key] : nil;
    if (!control) return;
    double now = _clock.now;
    HeadsetControlState *state = [self stateForControl:key];
    if (state.pending == HeadsetControlPendingQuerying) state = [state stateWithPending:HeadsetControlPendingNone target:nil since:0];
    if (report.outcome != HeadsetCommandOutcomeOK) {
        HeadsetFailureKind kind = report.failure != HeadsetFailureNone ? report.failure : HeadsetFailureNoReply;
        HeadsetControlError *error = [HeadsetControlError errorWithKind:kind at:now detail:report.detail];
        if (!automatic) {
            [self setState:[state stateWithError:error] forKey:key];
            return;
        }
        [self setState:state forKey:key];
        if (IsChannelLevelFailure(kind)) {
            NSUInteger cancelled = [self cancelQueuedAutomaticQueries];
            BBLog(@"Headset control %@: automatic query failed (%@), cancelled %lu queued automatic quer%@",
                  key, HeadsetFailureKindName(kind), (unsigned long)cancelled, cancelled == 1 ? @"y" : @"ies");
            [self updateReadFailure:error];
        } else {
            BBLog(@"Headset control %@: automatic query failed (%@)", key, HeadsetFailureKindName(kind));
            if (!state.error && (!_readFailure || !IsChannelLevelFailure(_readFailure.kind))) [self updateReadFailure:error];
        }
        return;
    }
    NSString *problem = nil;
    id value = [control valueFromReply:report.reply ?: NSData.data error:&problem];
    if (!value) {
        BBLog(@"Headset control %@: %@", key, problem);
        HeadsetControlError *error = [HeadsetControlError errorWithKind:HeadsetFailureParseMismatch at:now detail:problem ?: @""];
        if (!automatic) {
            [self setState:[state stateWithError:error] forKey:key];
            return;
        }
        [self setState:state forKey:key];
        if (!state.error && (!_readFailure || !IsChannelLevelFailure(_readFailure.kind))) [self updateReadFailure:error];
        return;
    }
    HeadsetControlError *error = nil;
    // A read right after a write that differs from what was written: the headphones did something else
    if (state.known != HeadsetControlKnownUnknown && state.basis != HeadsetControlBasisQuery && state.knownAt >= now - HeadsetControlMaxQueueSeconds &&
        control.readbackAfterSet && !SameValue(state.value, value) && (state.basis == HeadsetControlBasisAck || state.basis == HeadsetControlBasisSentNoAck)) {
        error = [HeadsetControlError errorWithKind:HeadsetFailureSuccessNotMet at:now
                                            detail:[NSString stringWithFormat:@"wrote %@, the headphones say %@", state.value, value]];
    }
    _lastValues[key] = value;
    state = [state stateWithKnown:HeadsetControlKnownConfirmed value:value basis:HeadsetControlBasisQuery at:now];
    [self setState:[state stateWithError:error] forKey:key];
    [self clearReadFailure];
}

#pragma mark Requests

- (BOOL)setValue:(id)value forControl:(NSString *)key {
    HeadsetControl *control = _byKey[key];
    id normalized = control.write ? [control normalizedValue:value] : nil;
    if (!normalized) return NO;
    [self gather:normalized control:control automatic:NO];
    return YES;
}

- (void)gather:(id)value control:(HeadsetControl *)control automatic:(BOOL)automatic {
    NSString *key = control.key;
    double now = _clock.now;
    _slots[key] = value;
    HeadsetControlState *state = [self stateForControl:key];
    [self setState:[state stateWithPending:HeadsetControlPendingWriting target:value
                                     since:state.pending == HeadsetControlPendingWriting ? state.pendingSince : now] forKey:key];
    if ([_gathering containsObject:key]) return;
    [_gathering addObject:key];
    NSNumber *last = _lastWriteAt[key];
    double due = MAX(now + HeadsetControlCoalesceSeconds, last ? last.doubleValue + HeadsetControlCoalesceSeconds : 0);
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = _generation;
    [_clock after:due - now perform:^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_generation != generation || !strongSelf->_slots[key]) return;
        HeadsetControlOperation *operation = [HeadsetControlOperation new];
        operation.kind = OperationWrite;
        operation.automatic = automatic;
        operation.priority = automatic ? HeadsetControlPriorityOptionalHook : HeadsetControlPriorityUserWrite;
        operation.controlKey = key;
        [strongSelf enqueue:operation];
    }];
}

- (void)enqueueRefreshControlsFor:(HeadsetControl *)control {
    if (!_linkUp || !control.refreshControls.count) return;
    for (NSString *targetIdentifier in control.refreshControls) {
        NSString *targetKey = [NSString stringWithFormat:@"%@/%@", control.pluginIdentifier, targetIdentifier];
        HeadsetControl *target = _byKey[targetKey];
        if (!target || !target.canQuery || _slots[targetKey]) continue;
        if (_running.kind == OperationWrite && [_running.controlKey isEqualToString:targetKey]) continue;
        [self enqueueQuery:target automatic:YES];
    }
}

- (void)enqueueQuery:(HeadsetControl *)control automatic:(BOOL)automatic {
    for (HeadsetControlOperation *queued in _queue) {
        if (queued.kind == OperationQuery && [queued.controlKey isEqualToString:control.key]) {
            if (!automatic) queued.automatic = NO;
            return;
        }
    }
    HeadsetControlOperation *operation = [HeadsetControlOperation new];
    operation.kind = OperationQuery;
    operation.priority = HeadsetControlPriorityQuery;
    operation.controlKey = control.key;
    operation.automatic = automatic;
    [self enqueue:operation];
}

- (BOOL)queryControl:(NSString *)key {
    HeadsetControl *control = _byKey[key];
    if (!control.canQuery) return NO;
    [self enqueueQuery:control automatic:NO];
    return YES;
}

- (void)refreshAllQueryableControls {
    [self clearReadFailure];
    if (!_linkUp) return;
    for (NSString *key in [_byKey.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        HeadsetControl *control = _byKey[key];
        if (!control.hasState || !control.canQuery) continue;
        [self enqueueQuery:control automatic:YES];
    }
}

- (BOOL)runAction:(NSString *)key completion:(void (^)(HeadsetCommandReport *))completion {
    HeadsetCommand *command = _byKey[key].actionCommand;
    if (!command) return NO;
    HeadsetControlOperation *operation = [HeadsetControlOperation new];
    operation.kind = OperationAction;
    operation.priority = HeadsetControlPriorityUserWrite;
    operation.controlKey = key;
    operation.command = command;
    operation.completion = completion;
    [self enqueue:operation];
    return YES;
}

- (void)runHook:(HeadsetCommand *)command completion:(void (^)(HeadsetCommandReport *))completion {
    HeadsetControlOperation *operation = [HeadsetControlOperation new];
    operation.kind = OperationHook;
    operation.priority = command.importance == HeadsetCommandImportanceCritical ? HeadsetControlPriorityCriticalHook : HeadsetControlPriorityOptionalHook;
    operation.command = [command copy];
    operation.completion = completion;
    HeadsetControl *control = [self controlOfCommand:command];
    if (control) operation.controlKey = control.key;
    [self enqueue:operation];
}

- (void)applyReport:(HeadsetCommandReport *)report ofCommand:(HeadsetCommand *)command {
    if (report.outcome == HeadsetCommandOutcomeNotRun || !command.controlIdentifier.length) return;
    HeadsetControl *control = [self controlOfCommand:command];
    if (!control.hasState) return;
    [self wrote:[control normalizedValue:command.controlValue] ?: command.controlValue control:control.key report:report before:[self stateForControl:control.key]];
}

- (void)restoreValue:(id)value forControl:(NSString *)key {
    HeadsetControl *control = _byKey[key];
    id normalized = [control normalizedValue:value];
    if (!normalized) return;
    _lastValues[key] = normalized;
    // Sent again at linkReady (onConnect: restore) and shown then; the headphones do not keep it themselves
    if (control.remember != HeadsetControlRememberDevice) return;
    HeadsetControlState *state = [self stateForControl:key];
    if (state.known == HeadsetControlKnownConfirmed) return;
    [self setState:[state stateWithKnown:HeadsetControlKnownAssumed value:normalized basis:HeadsetControlBasisRestored at:_clock.now] forKey:key];
}

- (void)linkReady {
    [self linkReadyRunningOnConnect:YES];
}

- (void)linkReadyRunningOnConnect:(BOOL)onConnect {
    _linkUp = YES;
    [self clearReadFailure];
    if (!onConnect) return;
    for (NSString *key in [_byKey.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        HeadsetControl *control = _byKey[key];
        if (!control.hasState) continue;
        switch (control.onConnect) {
            case HeadsetControlOnConnectQuery:
                if (control.canQuery) [self enqueueQuery:control automatic:YES];
                break;
            case HeadsetControlOnConnectRestore: {
                id last = _lastValues[key];
                if (last && control.write) [self gather:last control:control automatic:YES];
                break;
            }
            case HeadsetControlOnConnectNothing:
                break;
        }
    }
}

- (void)linkLost {
    _linkUp = NO;
    _generation++;
    _pumpScheduled = NO;
    HeadsetControlOperation *running = _running;
    NSArray<HeadsetControlOperation *> *queued = [_queue copy];
    _running = nil;
    [_queue removeAllObjects];
    [_slots removeAllObjects];
    [_gathering removeAllObjects];
    [self clearReadFailure];
    double now = _clock.now;
    for (NSString *key in [_byKey.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        HeadsetControl *control = _byKey[key];
        if (!control.hasState) continue;
        id kept = _lastValues[key];
        HeadsetControlState *state = [HeadsetControlState unknownState];
        // Headphones that keep the setting have it still, as far as anyone knows
        if (control.remember == HeadsetControlRememberDevice && kept) {
            state = [state stateWithKnown:HeadsetControlKnownAssumed value:kept basis:HeadsetControlBasisRestored at:now];
        }
        [self setState:state forKey:key];
    }
    HeadsetCommandReport *report = [HeadsetCommandReport reportWithOutcome:HeadsetCommandOutcomeNotRun failure:HeadsetFailureNotConnected
                                                                    detail:@"the link to the headphones was lost" sent:nil reply:nil attempts:0];
    if (running.completion) running.completion(report);
    for (HeadsetControlOperation *operation in queued) {
        if (operation.completion) operation.completion(report);
    }
}

@end
