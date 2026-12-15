// Headset control test (Engine/HeadsetControls): what Blue Bloom knows of a control's value (known, pending, error) after
// every way a write or a read can end, writes of one control gathered 150 ms apart, the order operations of one pair of
// headphones go in, operations that wait too long, the frame rate, what a lost link drops, what a ready link reads or sends
// again; how failures of automatic commands are counted and shown (30 minutes apart) and when a critical one stops running by
// itself; and the frames kept for diagnostics. Everything runs on a clock the test moves (no waiting) against mock headphones
// that answer each command as the test says. Not covered: the Bluetooth side and HeadsetCommandRunner (headset_commands).
// bazel run //tools/codectest:headset_controls (or bazel test); exit code is 0 when everything passes.

#import <Foundation/Foundation.h>
#import "HeadsetCommands.h"
#import "HeadsetControls.h"

static int gFailures;

static void Check(BOOL ok, NSString *what) {
    printf("  %s %s\n", ok ? "ok  " : "FAIL", what.UTF8String);
    if (!ok) gFailures++;
}

static NSData *Hex(NSString *text) {
    return [HeadsetCommand dataFromHex:text] ?: [NSData data];
}

static NSString *const kAddress = @"aa:bb:cc:dd:ee:01";

#pragma mark Clock

// Time that moves only when the test says, running what falls due in order (earliest first, then in the order asked)
@interface ManualClock : NSObject <HeadsetControlClock>
@property (nonatomic) double now;
- (void)advance:(double)seconds;
@end

@implementation ManualClock {
    NSMutableArray<NSArray *> *_pending;   // @[due, serial, block]
    NSUInteger _serial;
}

- (instancetype)init {
    if ((self = [super init])) {
        _pending = [NSMutableArray array];
        _now = 1000;
    }
    return self;
}

- (void)after:(double)seconds perform:(dispatch_block_t)block {
    [_pending addObject:@[@(_now + MAX(0, seconds)), @(++_serial), [block copy]]];
}

- (void)advance:(double)seconds {
    double end = _now + seconds;
    NSUInteger ran = 0;
    while (ran < 100000) {
        NSArray *next = nil;
        for (NSArray *item in _pending) {
            double due = [item[0] doubleValue];
            if (due > end + 1e-12) continue;
            if (!next || due < [next[0] doubleValue] || (due == [next[0] doubleValue] && [item[1] unsignedIntegerValue] < [next[1] unsignedIntegerValue])) next = item;
        }
        if (!next) break;
        [_pending removeObjectIdenticalTo:next];
        _now = MAX(_now, [next[0] doubleValue]);
        ((dispatch_block_t)next[2])();
        ran++;
    }
    if (ran >= 100000) Check(NO, @"(the clock ran 100000 blocks without getting through: a loop)");
    _now = end;
}

@end

#pragma mark Mock headphones

static HeadsetCommandReport *Report(HeadsetCommandOutcome outcome, HeadsetFailureKind failure, NSData *reply) {
    return [HeadsetCommandReport reportWithOutcome:outcome failure:failure detail:failure ? HeadsetFailureKindName(failure) : @"" sent:nil reply:reply
                                          attempts:outcome == HeadsetCommandOutcomeNotRun ? 0 : 1];
}

// The control key of a control operation's command ("test.plugin/mode#set" → "test.plugin/mode"); the identifier otherwise
static NSString *KeyOf(HeadsetCommand *command) {
    NSRange hash = [command.identifier rangeOfString:@"#" options:NSBackwardsSearch];
    return hash.location == NSNotFound ? command.identifier : [command.identifier substringToIndex:hash.location];
}

// Runs what the channel hands it, one report each after latency seconds. respond decides how a command ends; without it a
// command that awaits an answer is OK and one that does not is sent, and a query is answered with replies[control key]
@interface MockHeadphones : NSObject
- (instancetype)initWithClock:(ManualClock *)clock;
@property (nonatomic) double latency;
@property (nonatomic, copy) HeadsetCommandReport * (^respond)(HeadsetCommand *command);
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSData *> *replies;
// Every command handed over, when, and the most at once
@property (nonatomic, strong) NSMutableArray<HeadsetCommand *> *received;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *times;
@property (nonatomic) NSUInteger running;
@property (nonatomic) NSUInteger mostAtOnce;
@property (nonatomic, readonly) HeadsetCommandExecutor executor;
- (NSArray<NSString *> *)identifiers;
@end

@implementation MockHeadphones {
    ManualClock *_clock;
}

- (instancetype)initWithClock:(ManualClock *)clock {
    if ((self = [super init])) {
        _clock = clock;
        _replies = [NSMutableDictionary dictionary];
        _received = [NSMutableArray array];
        _times = [NSMutableArray array];
    }
    return self;
}

- (HeadsetCommandReport *)answer:(HeadsetCommand *)command {
    if (_respond) return _respond(command);
    if ([command.identifier hasSuffix:@"#query"]) {
        NSData *reply = _replies[KeyOf(command)];
        return reply ? Report(HeadsetCommandOutcomeOK, HeadsetFailureNone, reply) : Report(HeadsetCommandOutcomeFailed, HeadsetFailureNoReply, nil);
    }
    BOOL awaits = NO;
    for (HeadsetCommandStep *step in command.steps) awaits = awaits || step.kind == HeadsetStepExpect;
    return Report(awaits ? HeadsetCommandOutcomeOK : HeadsetCommandOutcomeSent, HeadsetFailureNone, nil);
}

- (HeadsetCommandExecutor)executor {
    __weak typeof(self) weakSelf = self;
    return ^(NSArray<HeadsetCommand *> *commands, HeadsetCommandExecutorCompletion completion) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSMutableDictionary<NSString *, HeadsetCommandReport *> *reports = [NSMutableDictionary dictionary];
        for (HeadsetCommand *command in commands) {
            [strongSelf.received addObject:command];
            [strongSelf.times addObject:@(strongSelf->_clock.now)];
            reports[command.identifier] = [strongSelf answer:command];
        }
        strongSelf.running++;
        strongSelf.mostAtOnce = MAX(strongSelf.mostAtOnce, strongSelf.running);
        [strongSelf->_clock after:strongSelf.latency perform:^{
            strongSelf.running--;
            completion(reports);
        }];
    };
}

- (NSArray<NSString *> *)identifiers {
    NSMutableArray<NSString *> *list = [NSMutableArray array];
    for (HeadsetCommand *command in _received) [list addObject:command.identifier];
    return list;
}

@end

#pragma mark Plugin

// Controls of each kind and way of knowing their value
static HeadsetPlugin *ControlPlugin(void) {
    NSArray *options = @[@{@"value": @"a", @"bytes": @"01"}, @{@"value": @"b", @"bytes": @"02"}, @{@"value": @"c", @"bytes": @"03"}];
    NSDictionary *root = @{
        @"format": @3, @"id": @"test.plugin", @"version": @"1.0.0", @"name": @"Test",
        @"frames": @{@"f": @{@"layout": @"AA {len:u8} {body} {crc:xor8}"}},
        @"controls": @[
            // Acknowledged and read
            @{@"id": @"mode", @"type": @"choice", @"name": @"Mode", @"options": options,
              @"set": @{@"frame": @"f", @"body": @"10 {bytes}", @"ack": @{@"match": @"AA ?? 90", @"nack": @"AA ?? 9F"}},
              @"query": @{@"frame": @"f", @"body": @"11", @"reply": @{@"match": @"AA ?? 91", @"field": @{@"offset": @3, @"type": @"u8"}}}},
            // The same, read again after each write
            @{@"id": @"checked", @"type": @"choice", @"name": @"Checked", @"options": options, @"readback": @"afterSet",
              @"set": @{@"frame": @"f", @"body": @"12 {bytes}", @"ack": @{@"match": @"AA ?? 92"}},
              @"query": @{@"frame": @"f", @"body": @"13", @"reply": @{@"match": @"AA ?? 93", @"field": @{@"offset": @3, @"type": @"u8"}}}},
            // Written only, nothing answers
            @{@"id": @"level", @"type": @"slider", @"name": @"Level", @"min": @0, @"max": @100, @"step": @1,
              @"encode": @{@"type": @"u8"}, @"set": @{@"body": @"20 {value}"}, @"sync": @"writeOnly"},
            // Kept by the headphones over a disconnection
            @{@"id": @"eq", @"type": @"stepper", @"name": @"Bass", @"min": @-6, @"max": @6, @"step": @1, @"encode": @{@"type": @"i8"},
              @"set": @{@"body": @"30 {value}"}, @"query": @{@"body": @"31", @"reply": @{@"match": @"B1", @"field": @{@"offset": @1, @"type": @"i8"}}},
              @"remember": @"device", @"onConnect": @"nothing"},
            // Forgotten by them: sent again when the link is ready
            @{@"id": @"anc", @"type": @"toggle", @"name": @"Noise control", @"on": @"01", @"off": @"00", @"set": @{@"body": @"40 {bytes}"},
              @"onConnect": @"restore"},
            @{@"id": @"reset", @"type": @"action", @"name": @"Reset", @"steps": @[@{@"send": @"50"}]},
        ],
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
    NSString *error = nil;
    HeadsetPlugin *plugin = data ? [HeadsetPlugin pluginFromData:data languages:@[@"en"] appVersion:nil error:&error] : nil;
    if (!plugin) printf("  (the control plugin is not read: %s)\n", error.UTF8String);
    return plugin;
}

// A clock, headphones and a channel for the control plugin
@interface Rig : NSObject
@property (nonatomic, strong) ManualClock *clock;
@property (nonatomic, strong) MockHeadphones *headphones;
@property (nonatomic, strong) HeadsetControlChannel *channel;
@property (nonatomic, strong) NSMutableArray<NSString *> *summaries;          // Every state change, "key: summary"
@property (nonatomic, strong) NSMutableArray<HeadsetCommandReport *> *reports; // From the channel's report handler
@end

@implementation Rig
@end

static Rig *MakeRig(void) {
    Rig *rig = [Rig new];
    rig.clock = [ManualClock new];
    rig.headphones = [[MockHeadphones alloc] initWithClock:rig.clock];
    rig.headphones.latency = 0.05;
    rig.summaries = [NSMutableArray array];
    rig.reports = [NSMutableArray array];
    HeadsetPlugin *plugin = ControlPlugin();
    rig.channel = [[HeadsetControlChannel alloc] initWithAddress:kAddress controls:plugin.controls ?: @[] clock:rig.clock executor:rig.headphones.executor];
    __weak Rig *weakRig = rig;
    rig.channel.stateHandler = ^(NSString *key, HeadsetControlState *state) {
        [weakRig.summaries addObject:[NSString stringWithFormat:@"%@: %@", [key substringFromIndex:@"test.plugin/".length], state.summary]];
    };
    rig.channel.reportHandler = ^(HeadsetCommand *command, HeadsetCommandReport *report) { [weakRig.reports addObject:report]; };
    return rig;
}

static HeadsetControlState *StateOf(Rig *rig, NSString *identifier) {
    return [rig.channel stateForControl:[@"test.plugin/" stringByAppendingString:identifier]];
}

static NSString *Key(NSString *identifier) {
    return [@"test.plugin/" stringByAppendingString:identifier];
}

#pragma mark State machine

static void TestStates(void) {
    printf("What is known of a control\n");
    HeadsetControlState *state = [HeadsetControlState unknownState];
    Check(state.known == HeadsetControlKnownUnknown && !state.value && state.pending == HeadsetControlPendingNone && !state.error &&
          [state.summary isEqualToString:@"unknown"], @"at first nothing");
    state = [[[state stateWithKnown:HeadsetControlKnownConfirmed value:@"quality" basis:HeadsetControlBasisAck at:1]
                stateWithPending:HeadsetControlPendingWriting target:@"x" since:2]
                stateWithError:[HeadsetControlError errorWithKind:HeadsetFailureNoReply at:3 detail:@""]];
    Check([state.summary isEqualToString:@"confirmed quality (ack), writing x, error noReply"] && [[state copy] isEqual:state],
        @"the value, what is going on and the last error are kept apart");
    Check([[state stateWithError:nil] stateWithPending:HeadsetControlPendingNone target:nil since:0].known == HeadsetControlKnownConfirmed,
        @"and change one at a time");

    // Control, value written (nil: a read), how the write ends, the answer to the read after it (nil: none), what is then known,
    // on what, the value, the error, and the operations that went to the headphones. Before each, mode and checked are read as "a"
    NSNumber *ok = @(HeadsetCommandOutcomeOK), *sent = @(HeadsetCommandOutcomeSent), *failed = @(HeadsetCommandOutcomeFailed), *notRun = @(HeadsetCommandOutcomeNotRun);
    NSNumber *confirmed = @(HeadsetControlKnownConfirmed), *assumed = @(HeadsetControlKnownAssumed), *unknown = @(HeadsetControlKnownUnknown);
    NSNumber *byQuery = @(HeadsetControlBasisQuery), *byAck = @(HeadsetControlBasisAck), *bySending = @(HeadsetControlBasisSentNoAck), *none = @(HeadsetControlBasisNone);
    NSNull *nothing = [NSNull null];
    NSArray<NSArray *> *table = @[
        @[@"acknowledged", @"mode", @"b", ok, @(HeadsetFailureNone), nothing, confirmed, byAck, @"b", @(HeadsetFailureNone), @[@"set"]],
        @[@"sent with nothing to answer", @"level", @40, sent, @(HeadsetFailureNone), nothing, assumed, bySending, @40, @(HeadsetFailureNone), @[@"set"]],
        @[@"refused", @"mode", @"b", failed, @(HeadsetFailureNack), nothing, confirmed, byQuery, @"a", @(HeadsetFailureNack), @[@"set"]],
        @[@"not written", @"mode", @"b", failed, @(HeadsetFailureWriteFailed), nothing, confirmed, byQuery, @"a", @(HeadsetFailureWriteFailed), @[@"set"]],
        @[@"refused a channel", @"mode", @"b", failed, @(HeadsetFailureChannelRefused), nothing, confirmed, byQuery, @"a", @(HeadsetFailureChannelRefused), @[@"set"]],
        @[@"not run, the headphones away", @"mode", @"b", notRun, @(HeadsetFailureNotConnected), nothing, confirmed, byQuery, @"a", @(HeadsetFailureNotConnected), @[@"set"]],
        @[@"not answered, then read", @"mode", @"b", failed, @(HeadsetFailureNoReply), @"AA 02 91 02 00", confirmed, byQuery, @"b", @(HeadsetFailureNone), @[@"set", @"query"]],
        @[@"not answered, nor read", @"mode", @"b", failed, @(HeadsetFailureNoReply), nothing, unknown, none, nothing, @(HeadsetFailureNoReply), @[@"set", @"query"]],
        @[@"closed midway, then read", @"mode", @"c", failed, @(HeadsetFailureChannelClosed), @"AA 02 91 01 00", confirmed, byQuery, @"a", @(HeadsetFailureNone), @[@"set", @"query"]],
        @[@"out of time, then read", @"mode", @"c", failed, @(HeadsetFailureBudgetExceeded), @"AA 02 91 03 00", confirmed, byQuery, @"c", @(HeadsetFailureNone), @[@"set", @"query"]],
        @[@"not answered, and it cannot be read", @"level", @40, failed, @(HeadsetFailureNoReply), nothing, unknown, none, nothing, @(HeadsetFailureNoReply), @[@"set"]],
        @[@"read back as written", @"checked", @"b", ok, @(HeadsetFailureNone), @"AA 02 93 02 00", confirmed, byQuery, @"b", @(HeadsetFailureNone), @[@"set", @"query"]],
        @[@"read back otherwise", @"checked", @"b", ok, @(HeadsetFailureNone), @"AA 02 93 03 00", confirmed, byQuery, @"c", @(HeadsetFailureSuccessNotMet), @[@"set", @"query"]],
        @[@"read", @"mode", nothing, nothing, nothing, @"AA 02 91 03 00", confirmed, byQuery, @"c", @(HeadsetFailureNone), @[@"query"]],
        @[@"read, the answer unreadable", @"mode", nothing, nothing, nothing, @"AA 02 91 07 00", confirmed, byQuery, @"a", @(HeadsetFailureParseMismatch), @[@"query"]],
        @[@"read, no answer", @"mode", nothing, nothing, nothing, nothing, confirmed, byQuery, @"a", @(HeadsetFailureNoReply), @[@"query"]],
    ];
    for (NSArray *row in table) {
        Rig *rig = MakeRig();
        NSString *identifier = row[1];
        rig.headphones.replies[Key(@"mode")] = Hex(@"AA 02 91 01 00");
        rig.headphones.replies[Key(@"checked")] = Hex(@"AA 02 93 01 00");
        [rig.channel queryControl:Key(@"mode")];
        [rig.channel queryControl:Key(@"checked")];
        [rig.clock advance:1];
        NSUInteger before = rig.headphones.received.count;
        BOOL setUp = before == 2 && [StateOf(rig, @"mode").value isEqual:@"a"] && [StateOf(rig, @"checked").value isEqual:@"a"];
        id reply = row[5];
        rig.headphones.respond = ^HeadsetCommandReport *(HeadsetCommand *command) {
            if ([command.identifier hasSuffix:@"#query"]) {
                return reply != (id)[NSNull null] ? Report(HeadsetCommandOutcomeOK, HeadsetFailureNone, Hex(reply)) : Report(HeadsetCommandOutcomeFailed, HeadsetFailureNoReply, nil);
            }
            return Report((HeadsetCommandOutcome)[row[3] integerValue], (HeadsetFailureKind)[row[4] integerValue], nil);
        };
        BOOL asked = row[2] == (id)[NSNull null] ? [rig.channel queryControl:Key(identifier)] : [rig.channel setValue:row[2] forControl:Key(identifier)];
        [rig.clock advance:5];
        HeadsetControlState *end = StateOf(rig, identifier);
        NSMutableArray<NSString *> *operations = [NSMutableArray array];
        for (NSUInteger i = before; i < rig.headphones.received.count; i++) {
            NSString *name = rig.headphones.received[i].identifier;
            [operations addObject:[name substringFromIndex:[name rangeOfString:@"#" options:NSBackwardsSearch].location + 1]];
        }
        id value = row[8] == (id)[NSNull null] ? nil : row[8];
        HeadsetFailureKind error = (HeadsetFailureKind)[row[9] integerValue];
        BOOL right = setUp && asked && end.known == [row[6] integerValue] && end.basis == [row[7] integerValue] && (value ? [end.value isEqual:value] : !end.value) &&
                     (error == HeadsetFailureNone ? !end.error : end.error.kind == error) && end.pending == HeadsetControlPendingNone && [operations isEqualToArray:row[10]];
        Check(right, [NSString stringWithFormat:@"%@: %@ (%@)", row[0], end.summary, [operations componentsJoinedByString:@", "]]);
    }

    Rig *rig = MakeRig();
    rig.headphones.latency = 0.5;
    [rig.channel setValue:@"b" forControl:Key(@"mode")];
    Check(StateOf(rig, @"mode").pending == HeadsetControlPendingWriting && [StateOf(rig, @"mode").pendingTarget isEqual:@"b"] &&
          StateOf(rig, @"mode").known == HeadsetControlKnownUnknown, @"a value being written is shown apart from what is known");
    [rig.clock advance:0.3];
    [rig.channel setValue:@"c" forControl:Key(@"mode")];
    // The first write is answered at 0.65 s, the second waits its turn
    [rig.clock advance:0.4];
    Check(StateOf(rig, @"mode").pending == HeadsetControlPendingWriting && [StateOf(rig, @"mode").pendingTarget isEqual:@"c"] &&
          [StateOf(rig, @"mode").value isEqual:@"b"], @"one written while another waits stays shown");
    [rig.clock advance:2];
    Check(StateOf(rig, @"mode").pending == HeadsetControlPendingNone && [StateOf(rig, @"mode").value isEqual:@"c"] && rig.headphones.received.count == 2, @"until it is written too");
    Check(![rig.channel setValue:@"z" forControl:Key(@"mode")] && ![rig.channel setValue:@1 forControl:Key(@"nope")] && ![rig.channel queryControl:Key(@"level")] &&
          ![rig.channel setValue:@1 forControl:Key(@"reset")], @"values a control does not have, controls that are not there, reads of what cannot be read are refused");
    [rig.channel setValue:@250 forControl:Key(@"level")];
    [rig.clock advance:1];
    Check([StateOf(rig, @"level").value isEqual:@100] && [rig.headphones.received.lastObject.firstPayload isEqualToData:Hex(@"20 64")], @"a slider's value is clamped before it is sent");
    rig.headphones.respond = ^HeadsetCommandReport *(HeadsetCommand *command) { return Report(HeadsetCommandOutcomeFailed, HeadsetFailureNack, nil); };
    [rig.channel setValue:@"a" forControl:Key(@"mode")];
    [rig.clock advance:1];
    [rig.channel clearErrorForControl:Key(@"mode")];
    Check(!StateOf(rig, @"mode").error && [StateOf(rig, @"mode").value isEqual:@"c"], @"an error can be put away; the value stays");
    __block HeadsetCommandReport *actionReport = nil;
    rig.headphones.respond = nil;
    Check([rig.channel runAction:Key(@"reset") completion:^(HeadsetCommandReport *report) { actionReport = report; }] && ![rig.channel runAction:Key(@"mode") completion:nil],
        @"an action runs; a control with a value is no action");
    [rig.clock advance:1];
    Check(actionReport.outcome == HeadsetCommandOutcomeSent && [rig.headphones.received.lastObject.identifier isEqualToString:@"test.plugin/reset#action"] &&
          ![rig.channel.states objectForKey:Key(@"reset")], @"and has no state");
}

#pragma mark Gathering, order, limits

static void TestGathering(void) {
    printf("Writes of one control, gathered\n");
    Rig *rig = MakeRig();
    double start = rig.clock.now;
    [rig.channel setValue:@10 forControl:Key(@"level")];
    [rig.clock advance:0.149];
    Check(rig.headphones.received.count == 0, @"a value is not sent at once");
    [rig.clock advance:0.002];
    Check(rig.headphones.received.count == 1 && fabs(rig.headphones.times[0].doubleValue - start - HeadsetControlCoalesceSeconds) < 1e-9,
        @"but 150 ms later");

    // A drag: 50 values over 2 s, the headphones answering in 20 ms, then in 300 ms (slower than the gathering)
    for (NSNumber *latency in @[@0.02, @0.3]) {
        rig = MakeRig();
        rig.headphones.latency = latency.doubleValue;
        start = rig.clock.now;
        double seconds = 2;
        for (int i = 1; i <= 50; i++) {
            [rig.channel setValue:@(i * 2) forControl:Key(@"level")];
            [rig.clock advance:seconds / 50];
        }
        [rig.clock advance:2];
        NSUInteger writes = rig.headphones.received.count;
        double closest = INFINITY;
        for (NSUInteger i = 1; i < writes; i++) closest = MIN(closest, rig.headphones.times[i].doubleValue - rig.headphones.times[i - 1].doubleValue);
        NSUInteger most = (NSUInteger)ceil(seconds / HeadsetControlCoalesceSeconds) + 1;
        Check(writes >= 2 && writes <= most && [rig.headphones.received.lastObject.controlValue isEqual:@100] && [StateOf(rig, @"level").value isEqual:@100] &&
              closest >= HeadsetControlCoalesceSeconds - 1e-9 && rig.headphones.mostAtOnce == 1 && StateOf(rig, @"level").pending == HeadsetControlPendingNone,
            [NSString stringWithFormat:@"50 values in 2 s, answered in %.0f ms: %lu writes (at most %lu), 150 ms apart at least (%.3f s), the last the final value",
                latency.doubleValue * 1000, (unsigned long)writes, (unsigned long)most, closest]);
    }

    rig = MakeRig();
    [rig.channel setValue:@1 forControl:Key(@"level")];
    [rig.channel setValue:@"b" forControl:Key(@"mode")];
    [rig.channel setValue:@2 forControl:Key(@"level")];
    [rig.clock advance:1];
    NSArray<NSString *> *sentOut = rig.headphones.identifiers;
    Check(sentOut.count == 2 && [sentOut containsObject:@"test.plugin/level#set"] && [sentOut containsObject:@"test.plugin/mode#set"] &&
          [StateOf(rig, @"level").value isEqual:@2], @"controls are gathered each on its own");
}

static HeadsetCommand *Hook(NSString *name, HeadsetCommandImportance importance) {
    HeadsetCommand *command = [HeadsetCommand commandWithPayload:Hex(@"01") channel:0 wait:0];
    command.identifier = [@"hooks#" stringByAppendingString:name];
    command.name = name;
    command.trigger = HeadsetCommandTriggerWake;
    command.importance = importance;
    return command;
}

static void TestOrder(void) {
    printf("Operations of one pair of headphones, in turn\n");
    Rig *rig = MakeRig();
    rig.headphones.latency = 1;
    [rig.channel runAction:Key(@"reset") completion:nil];
    [rig.clock advance:0.01];
    // While the action holds the headphones: a read, an optional and a critical command, a write
    rig.headphones.replies[Key(@"mode")] = Hex(@"AA 02 91 01 00");
    [rig.channel queryControl:Key(@"mode")];
    [rig.channel runHook:Hook(@"optional", HeadsetCommandImportanceOptional) completion:nil];
    [rig.channel setValue:@5 forControl:Key(@"level")];
    [rig.channel runHook:Hook(@"critical", HeadsetCommandImportanceCritical) completion:nil];
    [rig.clock advance:0.2];
    Check(rig.headphones.received.count == 1 && rig.channel.queuedOperations == 4 && rig.channel.busy, @"what comes while the headphones are busy waits");
    [rig.clock advance:10];
    Check([rig.headphones.identifiers isEqualToArray:(@[@"test.plugin/reset#action", @"hooks#critical", @"test.plugin/level#set", @"hooks#optional", @"test.plugin/mode#query"])] &&
          rig.headphones.mostAtOnce == 1 && !rig.channel.busy,
        [NSString stringWithFormat:@"then critical commands go first, what the user chose, optional commands, reads (%@)", [rig.headphones.identifiers componentsJoinedByString:@", "]]);

    printf("Operations that wait too long\n");
    rig = MakeRig();
    rig.headphones.latency = 12;
    [rig.channel runAction:Key(@"reset") completion:nil];
    [rig.clock advance:0.01];
    __block HeadsetCommandReport *hookReport = nil;
    [rig.channel runHook:Hook(@"late", HeadsetCommandImportanceOptional) completion:^(HeadsetCommandReport *report) { hookReport = report; }];
    [rig.channel setValue:@"b" forControl:Key(@"mode")];
    rig.headphones.replies[Key(@"checked")] = Hex(@"AA 02 93 01 00");
    [rig.channel queryControl:Key(@"checked")];
    [rig.clock advance:9.5];
    Check(!hookReport && StateOf(rig, @"mode").pending == HeadsetControlPendingWriting, @"9.5 s waiting is still waiting");
    [rig.clock advance:1];
    Check(hookReport.failure == HeadsetFailureBusy && StateOf(rig, @"mode").error.kind == HeadsetFailureBusy && StateOf(rig, @"mode").pending == HeadsetControlPendingNone &&
          StateOf(rig, @"checked").error.kind == HeadsetFailureBusy && rig.channel.queuedOperations == 0,
        @"more than 10 s is busy: dropped, and said so");
    [rig.clock advance:5];
    Check(rig.headphones.received.count == 1, @"none of them is sent afterwards");

    printf("Frames a second\n");
    rig = MakeRig();
    rig.headphones.latency = 0;
    double start = rig.clock.now;
    for (int i = 0; i < 30; i++) [rig.channel runHook:Hook([NSString stringWithFormat:@"h%d", i], HeadsetCommandImportanceOptional) completion:nil];
    [rig.clock advance:5];
    NSArray<NSNumber *> *times = rig.headphones.times;
    BOOL burst = times.count == 30;
    for (NSUInteger i = 0; burst && i < HeadsetFrameBurst; i++) burst = times[i].doubleValue - start < 1e-9;
    BOOL paced = times.count == 30;
    for (NSUInteger i = HeadsetFrameBurst; paced && i < 30; i++) paced = fabs(times[i].doubleValue - start - (i - HeadsetFrameBurst + 1) / HeadsetFramesPerSecond) < 1e-6;
    Check(burst && paced, [NSString stringWithFormat:@"30 at once: 20 go, then one each 100 ms (the last after %.2f s)", times.lastObject.doubleValue - start]);
}

#pragma mark Links

static void TestLinks(void) {
    printf("A lost link, a ready one\n");
    Rig *rig = MakeRig();
    rig.headphones.replies[Key(@"eq")] = Hex(@"B1 FE");
    [rig.channel queryControl:Key(@"eq")];
    [rig.channel setValue:@"on" forControl:Key(@"anc")];
    [rig.clock advance:1];
    Check([StateOf(rig, @"eq").value isEqual:@-2] && StateOf(rig, @"anc").known == HeadsetControlKnownAssumed, @"(values read and written before)");
    rig.headphones.latency = 0.5;
    __block HeadsetCommandReport *hookReport = nil, *actionReport = nil;
    [rig.channel runHook:Hook(@"running", HeadsetCommandImportanceOptional) completion:^(HeadsetCommandReport *report) { hookReport = report; }];
    [rig.clock advance:0.01];
    [rig.channel runAction:Key(@"reset") completion:^(HeadsetCommandReport *report) { actionReport = report; }];
    [rig.channel setValue:@50 forControl:Key(@"level")];
    NSUInteger handed = rig.headphones.received.count;
    [rig.channel linkLost];
    Check(hookReport.outcome == HeadsetCommandOutcomeNotRun && hookReport.failure == HeadsetFailureNotConnected && actionReport.failure == HeadsetFailureNotConnected &&
          rig.channel.queuedOperations == 0 && !rig.channel.busy && !rig.channel.linkUp, @"what runs and waits is dropped, as not run");
    Check(StateOf(rig, @"eq").known == HeadsetControlKnownAssumed && StateOf(rig, @"eq").basis == HeadsetControlBasisRestored && [StateOf(rig, @"eq").value isEqual:@-2] &&
          StateOf(rig, @"anc").known == HeadsetControlKnownUnknown && StateOf(rig, @"level").known == HeadsetControlKnownUnknown &&
          StateOf(rig, @"level").pending == HeadsetControlPendingNone && !StateOf(rig, @"eq").error && !StateOf(rig, @"anc").error,
        @"values become unknown without an error, but for what the headphones keep (assumed)");
    [rig.clock advance:5];
    Check(rig.headphones.received.count == handed && StateOf(rig, @"level").known == HeadsetControlKnownUnknown, @"and nothing of before is sent, nor answers taken");

    rig.headphones.latency = 0.05;
    rig.headphones.replies[Key(@"mode")] = Hex(@"AA 02 91 02 00");
    rig.headphones.replies[Key(@"checked")] = Hex(@"AA 02 93 03 00");
    [rig.channel linkReady];
    [rig.clock advance:2];
    NSArray<NSString *> *after = [rig.headphones.identifiers subarrayWithRange:NSMakeRange(handed, rig.headphones.received.count - handed)];
    HeadsetCommand *restore = nil;
    for (NSUInteger i = handed; i < rig.headphones.received.count; i++) {
        if ([rig.headphones.received[i].identifier isEqualToString:@"test.plugin/anc#set"]) restore = rig.headphones.received[i];
    }
    Check(rig.channel.linkUp && [[NSSet setWithArray:after] isEqualToSet:[NSSet setWithArray:@[@"test.plugin/mode#query", @"test.plugin/checked#query", @"test.plugin/anc#set"]]] &&
          after.count == 3, [NSString stringWithFormat:@"once ready, controls are read, and what the headphones forget is sent again (%@)", [after componentsJoinedByString:@", "]]);
    Check([restore.controlValue isEqual:@"on"] && restore.trigger == HeadsetCommandTriggerLinkReady && [StateOf(rig, @"mode").value isEqual:@"b"] &&
          [StateOf(rig, @"checked").value isEqual:@"c"] && [StateOf(rig, @"anc").value isEqual:@"on"] && StateOf(rig, @"eq").basis == HeadsetControlBasisRestored,
        @"(sent again as an automatic command; what is kept is not read)");
    [rig.channel restoreValue:@3 forControl:Key(@"eq")];
    Check([StateOf(rig, @"eq").value isEqual:@3] && StateOf(rig, @"eq").known == HeadsetControlKnownAssumed, @"a value kept from before can be given back");

    // Removing a control from the channel takes its state with it
    rig.channel.controls = [rig.channel.controls filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(HeadsetControl *control, NSDictionary *bindings) {
        return ![control.identifier isEqualToString:@"mode"];
    }]];
    Check(![rig.channel controlForKey:Key(@"mode")] && !rig.channel.states[Key(@"mode")] && rig.channel.states[Key(@"eq")], @"controls can change; those left keep their state");
}

#pragma mark Commands run elsewhere, values kept

// A plugin command that sets a control, as a plugin's "set" hook is made (its own identifier, the control's bytes)
static HeadsetCommand *SetHook(Rig *rig, NSString *identifier, id value) {
    HeadsetCommand *command = [[rig.channel controlForKey:Key(identifier)] writeCommandForValue:value error:NULL];
    command.identifier = @"test.plugin#0";
    command.trigger = HeadsetCommandTriggerBeforeCodecSelection;
    return command;
}

static void TestElsewhere(void) {
    printf("Commands run elsewhere, values kept\n");
    Rig *rig = MakeRig();
    HeadsetCommand *quality = SetHook(rig, @"mode", @"b");
    [rig.channel applyReport:Report(HeadsetCommandOutcomeOK, HeadsetFailureNone, nil) ofCommand:quality];
    Check(StateOf(rig, @"mode").known == HeadsetControlKnownConfirmed && StateOf(rig, @"mode").basis == HeadsetControlBasisAck &&
          [StateOf(rig, @"mode").value isEqual:@"b"] && [rig.summaries.lastObject hasPrefix:@"mode: confirmed b"] && rig.headphones.received.count == 0,
        @"a \"set\" hook the session ran moves its control (and its state handler hears), with nothing sent again");
    [rig.channel applyReport:Report(HeadsetCommandOutcomeSent, HeadsetFailureNone, nil) ofCommand:SetHook(rig, @"level", @30)];
    Check(StateOf(rig, @"level").known == HeadsetControlKnownAssumed && StateOf(rig, @"level").basis == HeadsetControlBasisSentNoAck &&
          [StateOf(rig, @"level").value isEqual:@30], @"one without an answer is assumed");
    NSUInteger changes = rig.summaries.count;
    [rig.channel applyReport:Report(HeadsetCommandOutcomeNotRun, HeadsetFailureNotConnected, nil) ofCommand:SetHook(rig, @"mode", @"c")];
    Check(rig.summaries.count == changes && [StateOf(rig, @"mode").value isEqual:@"b"], @"one that did not run changes nothing");
    [rig.channel applyReport:Report(HeadsetCommandOutcomeFailed, HeadsetFailureNack, nil) ofCommand:SetHook(rig, @"mode", @"c")];
    Check([StateOf(rig, @"mode").value isEqual:@"b"] && StateOf(rig, @"mode").error.kind == HeadsetFailureNack, @"one refused keeps the value it had, with the error");
    HeadsetCommand *plain = Hook(@"plain", HeadsetCommandImportanceOptional);
    changes = rig.summaries.count;
    [rig.channel applyReport:Report(HeadsetCommandOutcomeOK, HeadsetFailureNone, nil) ofCommand:plain];
    HeadsetCommand *foreign = SetHook(rig, @"mode", @"a");
    foreign.identifier = @"other.plugin#0";
    [rig.channel applyReport:Report(HeadsetCommandOutcomeOK, HeadsetFailureNone, nil) ofCommand:foreign];
    Check(rig.summaries.count == changes && [StateOf(rig, @"mode").value isEqual:@"b"], @"commands that set no control of these plugins change nothing");

    // A hook's report that comes while the user's write of the same control is running: the value moves, the write stays
    // shown as under way until its own answer settles it
    rig = MakeRig();
    rig.headphones.latency = 0.5;
    [rig.channel setValue:@"c" forControl:Key(@"mode")];
    [rig.clock advance:0.3];
    Check(rig.headphones.received.count == 1 && StateOf(rig, @"mode").pending == HeadsetControlPendingWriting, @"(the user's write is running)");
    [rig.channel applyReport:Report(HeadsetCommandOutcomeOK, HeadsetFailureNone, nil) ofCommand:SetHook(rig, @"mode", @"b")];
    Check([StateOf(rig, @"mode").value isEqual:@"b"] && StateOf(rig, @"mode").pending == HeadsetControlPendingWriting &&
          [StateOf(rig, @"mode").pendingTarget isEqual:@"c"], @"a hook's report during the user's write keeps that write pending");
    [rig.clock advance:2];
    Check(StateOf(rig, @"mode").pending == HeadsetControlPendingNone && [StateOf(rig, @"mode").value isEqual:@"c"], @"until the write is answered");

    // Sent again on connecting (onConnect: restore) but not kept by the headphones: nothing is shown before it is sent
    rig = MakeRig();
    [rig.channel restoreValue:@"on" forControl:Key(@"anc")];
    [rig.channel restoreValue:@2 forControl:Key(@"eq")];
    Check(StateOf(rig, @"anc").known == HeadsetControlKnownUnknown && StateOf(rig, @"eq").known == HeadsetControlKnownAssumed &&
          StateOf(rig, @"eq").basis == HeadsetControlBasisRestored, @"a value to send again stays unknown until it is sent; one the headphones keep is assumed");
    [rig.clock advance:1];
    Check(rig.headphones.received.count == 0, @"(nothing is sent without a link)");
    [rig.channel linkReady];
    [rig.clock advance:1];
    Check([rig.headphones.identifiers containsObject:@"test.plugin/anc#set"] && StateOf(rig, @"anc").known == HeadsetControlKnownAssumed &&
          StateOf(rig, @"anc").basis == HeadsetControlBasisSentNoAck && [StateOf(rig, @"anc").value isEqual:@"on"],
        @"once the link is ready it is sent, and shown as sent");
}

#pragma mark Health

static HeadsetCommand *Automatic(NSString *identifier, HeadsetCommandImportance importance) {
    HeadsetCommand *command = Hook(identifier, importance);
    command.identifier = identifier;
    command.trigger = HeadsetCommandTriggerBeforeCodecSelection;
    return command;
}

static void TestHealth(void) {
    printf("Failures of automatic commands\n");
    ManualClock *clock = [ManualClock new];
    HeadsetHealthMonitor *monitor = [[HeadsetHealthMonitor alloc] initWithClock:clock];
    NSMutableArray<HeadsetHealthEvent *> *shown = [NSMutableArray array];
    __block NSUInteger changes = 0;
    monitor.surfaceHandler = ^(HeadsetHealthEvent *event) { [shown addObject:event]; };
    monitor.changeHandler = ^(NSString *address) { changes++; };
    HeadsetCommand *quality = Automatic(@"vendor.plugin#0", HeadsetCommandImportanceCritical);
    HeadsetCommand *optional = Automatic(@"vendor.plugin#1", HeadsetCommandImportanceOptional);
    HeadsetCommandReport *noReply = Report(HeadsetCommandOutcomeFailed, HeadsetFailureNoReply, nil);
    [monitor startConnectionForAddress:kAddress];

    HeadsetHealthEvent *event = [monitor recordReport:noReply ofCommand:optional address:kAddress];
    [monitor recordReport:Report(HeadsetCommandOutcomeFailed, HeadsetFailureNack, nil) ofCommand:optional address:@"aa-bb-cc-dd-ee-01"];
    Check(shown.count == 1 && event.count == 2 && event.kind == HeadsetFailureNack && [event.key isEqualToString:@"aa:bb:cc:dd:ee:01|vendor.plugin|vendor.plugin#1"] &&
          [monitor eventsForAddress:kAddress].count == 1 && changes >= 2, @"failures are counted per headphones, plugin and command; the first is shown");
    Check([monitor shouldRunAutomatically:optional address:kAddress] && [monitor openCriticalEventsForAddress:kAddress].count == 0,
        @"an optional command still runs and is not shown as critical");
    HeadsetCommand *button = Automatic(@"vendor.plugin#2", HeadsetCommandImportanceOptional);
    button.trigger = HeadsetCommandTriggerButton;
    Check(![monitor recordReport:noReply ofCommand:button address:kAddress] &&
          ![monitor recordReport:Report(HeadsetCommandOutcomeNotRun, HeadsetFailureNotConnected, nil) ofCommand:optional address:kAddress] && shown.count == 1,
        @"a button's failure is the user's to see; not run is no failure");
    [monitor recordReport:Report(HeadsetCommandOutcomeOK, HeadsetFailureNone, nil) ofCommand:optional address:kAddress];
    Check([monitor eventsForAddress:kAddress].count == 0, @"a command that works again is cleared");

    [monitor recordReport:noReply ofCommand:quality address:kAddress];
    Check(shown.count == 2 && ![monitor shouldRunAutomatically:quality address:kAddress] && [monitor openCriticalEventsForAddress:kAddress].count == 1 &&
          [[monitor commandsToRunAutomatically:@[quality, optional] address:kAddress] isEqualToArray:@[optional]],
        @"a critical command that failed after its retries does not run by itself again on this connection");
    HeadsetCommand *qualityButton = [quality copy];
    qualityButton.trigger = HeadsetCommandTriggerButton;
    Check([monitor shouldRunAutomatically:qualityButton address:kAddress] && [monitor shouldRunAutomatically:quality address:@"aa:bb:cc:dd:ee:02"],
        @"but runs by hand, and for other headphones");
    NSString *key = [monitor openCriticalEventsForAddress:kAddress].firstObject.key;
    [monitor dismissEvent:key];
    Check([monitor openCriticalEventsForAddress:kAddress].count == 0 && [monitor eventsForAddress:kAddress].firstObject.dismissed, @"an event can be put away");
    [monitor allowAgain:key];
    Check([monitor shouldRunAutomatically:quality address:kAddress], @"and the command allowed again");
    [monitor recordReport:noReply ofCommand:quality address:kAddress];
    [monitor startConnectionForAddress:@"aa-bb-cc-dd-ee-01"];
    Check([monitor shouldRunAutomatically:quality address:kAddress] && [monitor eventsForAddress:kAddress].count == 0, @"a new connection starts over");

    [clock advance:60];
    [monitor recordReport:noReply ofCommand:quality address:kAddress];
    Check(shown.count == 2 && [monitor eventsForAddress:kAddress].count == 1, @"the same failure on the next connection is counted, not shown again");
    [clock advance:HeadsetHealthCooldownSeconds];
    [monitor startConnectionForAddress:kAddress];
    [monitor recordReport:noReply ofCommand:quality address:kAddress];
    Check(shown.count == 3, @"30 minutes on it is shown again");

    // A control's operations are counted under the control: its restore and its read are one event
    HeadsetCommand *restore = Automatic(@"vendor.plugin/anc#set", HeadsetCommandImportanceOptional);
    HeadsetCommand *read = Automatic(@"vendor.plugin/anc#query", HeadsetCommandImportanceOptional);
    [monitor recordReport:noReply ofCommand:restore address:kAddress];
    HeadsetHealthEvent *control = [monitor recordReport:noReply ofCommand:read address:kAddress];
    Check(control.count == 2 && [control.target isEqualToString:@"vendor.plugin/anc"] && [control.pluginIdentifier isEqualToString:@"vendor.plugin"],
        @"a control's operations count as one");

    // Through a channel: an automatic write that fails reaches the monitor as the channel reports it
    Rig *rig = MakeRig();
    HeadsetHealthMonitor *channelMonitor = [[HeadsetHealthMonitor alloc] initWithClock:rig.clock];
    __block NSUInteger channelShown = 0;
    channelMonitor.surfaceHandler = ^(HeadsetHealthEvent *shownEvent) { channelShown++; };
    rig.channel.reportHandler = ^(HeadsetCommand *command, HeadsetCommandReport *report) { [channelMonitor recordReport:report ofCommand:command address:kAddress]; };
    rig.headphones.respond = ^HeadsetCommandReport *(HeadsetCommand *command) { return Report(HeadsetCommandOutcomeFailed, HeadsetFailureWriteFailed, nil); };
    [rig.channel setValue:@"on" forControl:Key(@"anc")];
    [rig.clock advance:1];
    Check(channelShown == 0, @"what the user chose and failed is not counted (the menu shows it)");
    rig.headphones.respond = nil;
    [rig.clock advance:1];
    [rig.channel linkLost];
    rig.headphones.respond = ^HeadsetCommandReport *(HeadsetCommand *command) { return Report(HeadsetCommandOutcomeFailed, HeadsetFailureWriteFailed, nil); };
    [rig.channel restoreValue:@"on" forControl:Key(@"anc")];
    [rig.channel linkReady];
    [rig.clock advance:1];
    Check(channelShown == 1 && [channelMonitor eventsForAddress:kAddress].firstObject.kind == HeadsetFailureWriteFailed,
        @"a value sent again by itself that fails is");
}

#pragma mark Diagnostics

static void TestDiagnostics(void) {
    printf("Frames kept for diagnostics\n");
    HeadsetDiagnosticsLog *log = [HeadsetDiagnosticsLog new];
    NSMutableData *big = [NSMutableData dataWithLength:200];
    for (NSUInteger i = 0; i < big.length; i++) ((uint8_t *)big.mutableBytes)[i] = (uint8_t)i;
    for (NSUInteger i = 0; i < 250; i++) {
        uint8_t byte = (uint8_t)i;
        [log recordFrame:[NSData dataWithBytes:&byte length:1] direction:i % 2 ? HeadsetTrafficReceived : HeadsetTrafficSent address:@"AA-BB-CC-DD-EE-02" note:nil];
    }
    NSArray<HeadsetTrafficEntry *> *entries = [log entriesForAddress:@"aa:bb:cc:dd:ee:02"];
    Check(entries.count == HeadsetDiagnosticsCapacity && [entries.firstObject.hex isEqualToString:@"32"] && [entries.lastObject.hex isEqualToString:@"F9"] &&
          [log.addresses isEqualToArray:@[@"aa:bb:cc:dd:ee:02"]], @"the last 200 per pair of headphones, however the address is written");
    [log recordFrame:big direction:HeadsetTrafficSent address:kAddress note:@"RFCOMM 7"];
    [log recordNote:@"Mode: ok" address:kAddress];
    HeadsetTrafficEntry *frame = [log entriesForAddress:kAddress].firstObject, *note = [log entriesForAddress:kAddress].lastObject;
    NSArray<NSString *> *words = [frame.hex componentsSeparatedByString:@" "];
    Check(frame.length == 200 && words.count == HeadsetDiagnosticsMaxBytes && [words.lastObject isEqualToString:@"5F"] && [frame.line containsString:@" TX "] &&
          [frame.line containsString:@"(200 bytes)"] && [frame.line hasSuffix:@"RFCOMM 7"], @"96 bytes of each frame, and its length");
    Check(note.direction == HeadsetTrafficNote && [note.line hasSuffix:@"-- Mode: ok"] && [[log reportForAddress:kAddress] componentsSeparatedByString:@"\n"].count == 2,
        @"notes of how commands went, between the frames");
    [log clearAddress:kAddress];
    Check([log entriesForAddress:kAddress].count == 0 && [log entriesForAddress:@"aa:bb:cc:dd:ee:02"].count == HeadsetDiagnosticsCapacity, @"cleared per pair of headphones");
}

#pragma mark Refresh controls & connected auto-query

static HeadsetPlugin *CoupledPlugin(NSString *pluginID) {
    NSArray *modeOptions = @[@{@"value": @"anc", @"bytes": @"01"}, @{@"value": @"transparency", @"bytes": @"00"}];
    NSArray *levelOptions = @[@{@"value": @"silent", @"bytes": @"01"}, @{@"value": @"soft", @"bytes": @"02"}];
    NSDictionary *root = @{
        @"format": @3, @"id": pluginID, @"version": @"1.0.0", @"name": @"Coupled",
        @"controls": @[
            // Mutual refreshControls (anc-mode <-> anc-level) to prove queries never re-trigger refresh loops
            @{@"id": @"anc-mode", @"type": @"choice", @"name": @"ANC Mode", @"options": modeOptions,
              @"set": @{@"body": @"10 {bytes}", @"ack": @{@"match": @"90"}},
              @"query": @{@"body": @"11", @"reply": @{@"match": @"91 ??", @"field": @{@"offset": @1, @"type": @"u8"}}},
              @"onConnect": @"query",
              @"refreshControls": @[@"anc-level"]},
            @{@"id": @"anc-level", @"type": @"choice", @"name": @"ANC Level", @"options": levelOptions,
              @"set": @{@"body": @"12 {bytes}", @"ack": @{@"match": @"92"}},
              @"query": @{@"body": @"13", @"reply": @{@"match": @"93 ??", @"field": @{@"offset": @1, @"type": @"u8"}}},
              @"onConnect": @"query",
              @"refreshControls": @[@"anc-mode"]},
            @{@"id": @"eq-band-1", @"type": @"slider", @"name": @"Band 1", @"min": @-6, @"max": @6, @"step": @1,
              @"encode": @{@"type": @"i8"},
              @"set": @{@"body": @"20 {value}", @"ack": @{@"match": @"A0"}},
              @"query": @{@"body": @"21", @"reply": @{@"match": @"A1 ??", @"field": @{@"offset": @1, @"type": @"i8"}}},
              @"onConnect": @"query"},
            @{@"id": @"eq-band-2", @"type": @"slider", @"name": @"Band 2", @"min": @-6, @"max": @6, @"step": @1,
              @"encode": @{@"type": @"i8"},
              @"set": @{@"body": @"22 {value}", @"ack": @{@"match": @"A2"}},
              @"query": @{@"body": @"23", @"reply": @{@"match": @"A3 ??", @"field": @{@"offset": @1, @"type": @"i8"}}},
              @"onConnect": @"nothing"},
            @{@"id": @"eq-reset-flat", @"type": @"action", @"name": @"Reset EQ",
              @"steps": @[@{@"send": @"30"}],
              @"refreshControls": @[@"eq-band-1", @"eq-band-2"]},
        ],
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
    NSString *error = nil;
    HeadsetPlugin *plugin = data ? [HeadsetPlugin pluginFromData:data languages:@[@"en"] appVersion:nil error:&error] : nil;
    if (!plugin) printf("  (CoupledPlugin failed: %s)\n", error.UTF8String);
    return plugin;
}

static void TestRefreshControlsAndAutoQuery(void) {
    printf("Refresh controls & connected auto-query\n");
    ManualClock *clock = [ManualClock new];
    MockHeadphones *headphones = [[MockHeadphones alloc] initWithClock:clock];
    headphones.latency = 0.05;
    HeadsetPlugin *coupled = CoupledPlugin(@"test.coupled");
    Check(coupled != nil && coupled.controls.count == 5, @"coupled plugin parsed");
    if (!coupled) return;

    NSString *modeKey = @"test.coupled/anc-mode";
    NSString *levelKey = @"test.coupled/anc-level";
    NSString *band1Key = @"test.coupled/eq-band-1";
    NSString *band2Key = @"test.coupled/eq-band-2";
    NSString *resetKey = @"test.coupled/eq-reset-flat";

    // (a) Writing anc-level while linkUp == YES refreshes anc-mode to confirmed with no loop
    HeadsetControlChannel *channel = [[HeadsetControlChannel alloc] initWithAddress:kAddress controls:coupled.controls clock:clock executor:headphones.executor];
    headphones.replies[modeKey] = Hex(@"91 00");    // transparency
    headphones.replies[levelKey] = Hex(@"93 02");   // soft
    headphones.replies[band1Key] = Hex(@"A1 04");   // +4
    headphones.replies[band2Key] = Hex(@"A3 FC");   // -4
    [channel linkReady];
    [clock advance:2];
    Check([[channel stateForControl:modeKey].value isEqual:@"transparency"] &&
          [[channel stateForControl:levelKey].value isEqual:@"soft"],
        @"initial linkReady reads anc-mode=transparency and anc-level=soft");

    // Now headset switches anc-mode to anc (01) as a side effect of setting anc-level to silent (01)
    NSUInteger beforeWrite = headphones.received.count;
    headphones.replies[modeKey] = Hex(@"91 01");
    [channel setValue:@"silent" forControl:levelKey];
    [clock advance:2];
    NSArray<NSString *> *afterWrite = [headphones.identifiers subarrayWithRange:NSMakeRange(beforeWrite, headphones.received.count - beforeWrite)];
    Check([afterWrite isEqualToArray:(@[@"test.coupled/anc-level#set", @"test.coupled/anc-mode#query"])] &&
          [channel stateForControl:modeKey].known == HeadsetControlKnownConfirmed &&
          [[channel stateForControl:modeKey].value isEqual:@"anc"] &&
          [channel stateForControl:modeKey].basis == HeadsetControlBasisQuery,
        [NSString stringWithFormat:@"writing anc-level refreshes anc-mode to confirmed without looping (%@)", [afterWrite componentsJoinedByString:@", "]]);

    // (b) Running action eq-reset-flat succeeds -> refreshes eq-band-1 and eq-band-2
    NSUInteger beforeAction = headphones.received.count;
    headphones.replies[band1Key] = Hex(@"A1 00");
    headphones.replies[band2Key] = Hex(@"A3 00");
    __block HeadsetCommandReport *actionReport = nil;
    Check([channel runAction:resetKey completion:^(HeadsetCommandReport *report) { actionReport = report; }], @"eq-reset-flat action queued");
    [clock advance:2];
    NSArray<NSString *> *afterAction = [headphones.identifiers subarrayWithRange:NSMakeRange(beforeAction, headphones.received.count - beforeAction)];
    Check(actionReport.outcome == HeadsetCommandOutcomeSent &&
          [afterAction isEqualToArray:(@[@"test.coupled/eq-reset-flat#action", @"test.coupled/eq-band-1#query", @"test.coupled/eq-band-2#query"])] &&
          [channel stateForControl:band1Key].known == HeadsetControlKnownConfirmed && [[channel stateForControl:band1Key].value isEqual:@0] &&
          [channel stateForControl:band2Key].known == HeadsetControlKnownConfirmed && [[channel stateForControl:band2Key].value isEqual:@0],
        [NSString stringWithFormat:@"action refreshes listed queryable controls (%@)", [afterAction componentsJoinedByString:@", "]]);

    // Failed action must NOT trigger refreshControls
    NSUInteger beforeFailedAction = headphones.received.count;
    headphones.respond = ^HeadsetCommandReport *(HeadsetCommand *command) {
        return Report(HeadsetCommandOutcomeFailed, HeadsetFailureWriteFailed, nil);
    };
    [channel runAction:resetKey completion:nil];
    [clock advance:1];
    NSArray<NSString *> *afterFailedAction = [headphones.identifiers subarrayWithRange:NSMakeRange(beforeFailedAction, headphones.received.count - beforeFailedAction)];
    Check([afterFailedAction isEqualToArray:(@[@"test.coupled/eq-reset-flat#action"])], @"failed action does not trigger refreshControls");
    headphones.respond = nil;

    // (c) Connected-state setControls: auto-queries newly added onConnect:query controls without re-querying old ones
    HeadsetPlugin *extra = CoupledPlugin(@"test.newly-enabled");
    Check(extra != nil, @"second plugin parsed");
    if (!extra) return;
    headphones.replies[@"test.newly-enabled/anc-mode"] = Hex(@"91 01");
    headphones.replies[@"test.newly-enabled/anc-level"] = Hex(@"93 01");
    headphones.replies[@"test.newly-enabled/eq-band-1"] = Hex(@"A1 02");
    headphones.replies[@"test.newly-enabled/eq-band-2"] = Hex(@"A3 FE");

    NSUInteger beforeEnable = headphones.received.count;
    channel.controls = [coupled.controls arrayByAddingObjectsFromArray:extra.controls];
    [clock advance:2];
    NSArray<NSString *> *afterEnable = [headphones.identifiers subarrayWithRange:NSMakeRange(beforeEnable, headphones.received.count - beforeEnable)];
    NSSet<NSString *> *expectedNewQueries = [NSSet setWithArray:@[
        @"test.newly-enabled/anc-mode#query",
        @"test.newly-enabled/anc-level#query",
        @"test.newly-enabled/eq-band-1#query",
    ]];
    Check(afterEnable.count == 3 && [[NSSet setWithArray:afterEnable] isEqualToSet:expectedNewQueries] &&
          [channel stateForControl:@"test.newly-enabled/anc-mode"].known == HeadsetControlKnownConfirmed &&
          [[channel stateForControl:@"test.newly-enabled/anc-mode"].value isEqual:@"anc"] &&
          [channel stateForControl:@"test.newly-enabled/eq-band-2"].known == HeadsetControlKnownUnknown,
        [NSString stringWithFormat:@"setControls while linkUp auto-queries only new onConnect:query controls, not old ones or onConnect:nothing (%@)",
            [afterEnable componentsJoinedByString:@", "]]);

    // Calling setControls: again with the same controls must NOT re-query anything
    NSUInteger beforeNoop = headphones.received.count;
    channel.controls = [coupled.controls arrayByAddingObjectsFromArray:extra.controls];
    [clock advance:1];
    Check(headphones.received.count == beforeNoop, @"re-setting existing controls while linkUp does not re-query");
}

#pragma mark Automatic query degradation & circuit breaker

static void TestAutomaticQueryDegradationAndCircuitBreaker(void) {
    printf("Automatic query silent degradation, circuit breaker & manual query errors\n");
    ManualClock *clock = [ManualClock new];
    MockHeadphones *headphones = [[MockHeadphones alloc] initWithClock:clock];
    headphones.latency = 0.05;
    HeadsetPlugin *coupled = CoupledPlugin(@"test.cb");
    Check(coupled != nil && coupled.controls.count == 5, @"circuit-breaker plugin parsed");
    if (!coupled) return;

    NSString *modeKey = @"test.cb/anc-mode";
    NSString *levelKey = @"test.cb/anc-level";
    NSString *band1Key = @"test.cb/eq-band-1";
    NSString *band2Key = @"test.cb/eq-band-2";

    HeadsetControlChannel *channel = [[HeadsetControlChannel alloc] initWithAddress:kAddress controls:coupled.controls clock:clock executor:headphones.executor];
    NSMutableArray<id> *failureCallbacks = [NSMutableArray array];
    channel.readFailureHandler = ^(HeadsetControlError * _Nullable failure) {
        [failureCallbacks addObject:failure ?: [NSNull null]];
    };

    // Case 1: 3 onConnect:query controls hit channelClosed on the very first query -> circuit-break cancels remaining 2,
    // no control gets state.error, and channel.readFailure records channelClosed
    headphones.respond = ^HeadsetCommandReport *(HeadsetCommand *command) {
        return Report(HeadsetCommandOutcomeFailed, HeadsetFailureChannelClosed, nil);
    };
    [channel linkReady];
    [clock advance:5];
    Check(headphones.received.count == 1 && channel.queuedOperations == 0 && !channel.busy,
        [NSString stringWithFormat:@"linkReady with 3 onConnect:query controls sends only 1 request before circuit-breaking (%lu sent)",
            (unsigned long)headphones.received.count]);
    Check(!channel.states[modeKey].error && !channel.states[levelKey].error && !channel.states[band1Key].error &&
          channel.states[modeKey].known == HeadsetControlKnownUnknown && channel.states[modeKey].pending == HeadsetControlPendingNone &&
          channel.states[levelKey].known == HeadsetControlKnownUnknown && channel.states[band1Key].known == HeadsetControlKnownUnknown,
        @"circuit-broken automatic queries do not stamp state.error on any control");
    Check(channel.readFailure != nil && channel.readFailure.kind == HeadsetFailureChannelClosed &&
          failureCallbacks.count == 1 && [(HeadsetControlError *)failureCallbacks.lastObject kind] == HeadsetFailureChannelClosed,
        @"channel.readFailure exposes HeadsetFailureChannelClosed and notifies readFailureHandler");

    // Case 2a: A subsequent control write succeeding automatically clears channel.readFailure to nil
    headphones.respond = ^HeadsetCommandReport *(HeadsetCommand *command) {
        if ([command.identifier hasSuffix:@"#set"]) return Report(HeadsetCommandOutcomeOK, HeadsetFailureNone, nil);
        return Report(HeadsetCommandOutcomeOK, HeadsetFailureNone, Hex(@"91 01"));
    };
    [channel setValue:@"silent" forControl:levelKey];
    [clock advance:2];
    Check(channel.readFailure == nil && failureCallbacks.lastObject == [NSNull null] &&
          [[channel stateForControl:levelKey].value isEqual:@"silent"],
        @"a subsequent successful write automatically clears channel.readFailure");

    // Case 2b: Re-trigger channelClosed via refreshAllQueryableControls, then verify a successful query clears readFailure
    headphones.respond = ^HeadsetCommandReport *(HeadsetCommand *command) {
        return Report(HeadsetCommandOutcomeFailed, HeadsetFailureChannelClosed, nil);
    };
    NSUInteger beforeRetryFail = headphones.received.count;
    [channel refreshAllQueryableControls];
    [clock advance:2];
    Check(headphones.received.count - beforeRetryFail == 1 && channel.readFailure.kind == HeadsetFailureChannelClosed &&
          !channel.states[modeKey].error && !channel.states[band1Key].error && !channel.states[band2Key].error,
        @"refreshAllQueryableControls also circuit-breaks on channelClosed without stamping per-control errors");

    headphones.respond = nil;
    headphones.replies[band1Key] = Hex(@"A1 03");
    [channel queryControl:band1Key];
    [clock advance:1];
    Check(channel.readFailure == nil && [[channel stateForControl:band1Key].value isEqual:@3],
        @"a subsequent successful query automatically clears channel.readFailure");

    // Verify refreshAllQueryableControls re-queries all 4 queryable controls (including onConnect:nothing eq-band-2) when healthy
    headphones.replies[modeKey] = Hex(@"91 00");
    headphones.replies[levelKey] = Hex(@"93 02");
    headphones.replies[band1Key] = Hex(@"A1 01");
    headphones.replies[band2Key] = Hex(@"A3 FF");
    NSUInteger beforeRefreshAll = headphones.received.count;
    [channel refreshAllQueryableControls];
    [clock advance:3];
    NSArray<NSString *> *refreshed = [headphones.identifiers subarrayWithRange:NSMakeRange(beforeRefreshAll, headphones.received.count - beforeRefreshAll)];
    Check([refreshed isEqualToArray:(@[@"test.cb/anc-level#query", @"test.cb/anc-mode#query", @"test.cb/eq-band-1#query", @"test.cb/eq-band-2#query"])] &&
          [[channel stateForControl:band2Key].value isEqual:@-1] && channel.readFailure == nil,
        [NSString stringWithFormat:@"refreshAllQueryableControls reads all queryable controls in sorted order (%@)",
            [refreshed componentsJoinedByString:@", "]]);

    // Verify single-control noReply during automatic query does NOT circuit-break remaining controls and does not set state.error
    [channel linkLost];
    headphones.respond = ^HeadsetCommandReport *(HeadsetCommand *command) {
        if ([command.identifier isEqualToString:@"test.cb/anc-level#query"]) return Report(HeadsetCommandOutcomeFailed, HeadsetFailureNoReply, nil);
        if ([command.identifier isEqualToString:@"test.cb/anc-mode#query"]) return Report(HeadsetCommandOutcomeOK, HeadsetFailureNone, Hex(@"91 01"));
        if ([command.identifier isEqualToString:@"test.cb/eq-band-1#query"]) return Report(HeadsetCommandOutcomeOK, HeadsetFailureNone, Hex(@"A1 02"));
        return Report(HeadsetCommandOutcomeFailed, HeadsetFailureNoReply, nil);
    };
    NSUInteger beforePartial = headphones.received.count;
    [channel linkReady];
    [clock advance:3];
    Check(headphones.received.count - beforePartial == 3 && !channel.states[levelKey].error &&
          [[channel stateForControl:modeKey].value isEqual:@"anc"] && [[channel stateForControl:band1Key].value isEqual:@2] &&
          channel.readFailure == nil,
        @"non-channel-level noReply on one automatic query does not circuit-break others or set per-control error");

    // Verify linkLost clears readFailure
    headphones.respond = ^HeadsetCommandReport *(HeadsetCommand *command) {
        return Report(HeadsetCommandOutcomeFailed, HeadsetFailureChannelRefused, nil);
    };
    [channel refreshAllQueryableControls];
    [clock advance:1];
    Check(channel.readFailure.kind == HeadsetFailureChannelRefused, @"channelRefused sets readFailure");
    [channel linkLost];
    Check(channel.readFailure == nil, @"linkLost clears channel.readFailure");

    // Case 3: Manual queryControl: (automatic == NO) encountering channelClosed / noReply still writes state.error on that control
    headphones.respond = ^HeadsetCommandReport *(HeadsetCommand *command) {
        return Report(HeadsetCommandOutcomeFailed, HeadsetFailureChannelClosed, nil);
    };
    Check([channel queryControl:modeKey], @"manual queryControl accepted for channelClosed test");
    [clock advance:1];
    Check([channel stateForControl:modeKey].error != nil && [channel stateForControl:modeKey].error.kind == HeadsetFailureChannelClosed &&
          channel.readFailure == nil,
        @"manual queryControl encountering channelClosed still writes state.error on that control");

    [channel clearErrorForControl:modeKey];
    headphones.respond = ^HeadsetCommandReport *(HeadsetCommand *command) {
        return Report(HeadsetCommandOutcomeFailed, HeadsetFailureNoReply, nil);
    };
    Check([channel queryControl:band1Key], @"manual queryControl accepted for noReply test");
    [clock advance:1];
    Check([channel stateForControl:band1Key].error != nil && [channel stateForControl:band1Key].error.kind == HeadsetFailureNoReply &&
          channel.readFailure == nil,
        @"manual queryControl encountering noReply still writes state.error on that control");
}

static void TestTeardownLinkLostGuard(void) {
    printf("Teardown linkLost ordering and stopping-guard reentrancy\n");
    HeadsetPlugin *plugin = ControlPlugin();
    ManualClock *clock = [ManualClock new];
    __block HeadsetCommandExecutorCompletion inFlightCompletion = nil;
    __block NSUInteger execCalls = 0;
    HeadsetControlChannel *channel = [[HeadsetControlChannel alloc] initWithAddress:kAddress controls:plugin.controls clock:clock
                                                                           executor:^(NSArray<HeadsetCommand *> *commands, HeadsetCommandExecutorCompletion completion) {
        execCalls++;
        inFlightCompletion = [completion copy];
    }];
    // Session brings link up and starts querying controls; one query is in flight while others are queued
    [channel linkReady];
    [clock advance:0.01];
    NSUInteger callsBeforeTeardown = execCalls;
    Check(channel.linkUp && callsBeforeTeardown == 1 && inFlightCompletion != nil,
        @"control channel starts querying when link becomes ready");

    // Early linkLost (as StreamController calls before [session stopWithReason:]) immediately drops pending queue
    [channel linkLost];
    Check(!channel.linkUp, @"early linkLost clears linkUp immediately before session teardown finishes");
    Check(![channel setValue:@"b" forControl:@"test.controls/mode"] && ![channel queryControl:@"test.controls/mode"],
        @"control writes and queries are rejected once linkLost ran before teardown");
    [channel refreshAllQueryableControls];
    [clock advance:1.0];
    Check(execCalls == callsBeforeTeardown, @"no further executor calls are dispatched after early linkLost");

    // Stale in-flight executor completion (e.g. HeadsetFailureNotConnected from StreamController stopping guard) is ignored
    HeadsetCommandExecutorCompletion stale = inFlightCompletion;
    inFlightCompletion = nil;
    stale(@{@"test.controls/mode#query": Report(HeadsetCommandOutcomeFailed, HeadsetFailureNotConnected, nil)});
    [clock advance:1.0];
    Check(channel.readFailure == nil && !channel.states[@"test.controls/mode"].error && execCalls == callsBeforeTeardown,
        @"stale NotConnected completion arriving during teardown does not stamp errors or trigger further commands");

    // Repeated linkLost when session:endedWithCode: arrives later is idempotent
    [channel linkLost];
    Check(!channel.linkUp && channel.readFailure == nil, @"second linkLost on session end is idempotent");
}

int main(void) {
    @autoreleasepool {
        if (!ControlPlugin()) {
            printf("\nFAILED\n");
            return 1;
        }
        TestStates();
        TestGathering();
        TestOrder();
        TestLinks();
        TestHealth();
        TestElsewhere();
        TestDiagnostics();
        TestRefreshControlsAndAutoQuery();
        TestAutomaticQueryDegradationAndCircuitBreaker();
        TestTeardownLinkLostGuard();
        printf("\n%s\n", gFailures ? "FAILED" : "All checks passed");
        return gFailures ? 1 : 0;
    }
}
