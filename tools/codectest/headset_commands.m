// Headset command and plugin parsing test (Engine/HeadsetCommands): the hexadecimal text the user types, the command-line form
// "<channel>:<hex>", answer patterns, conditions and plugin files. What is sent to headphones must be exactly what was written,
// so anything doubtful has to be refused, and a plugin is taken whole or not at all.
// Also how commands run (HeadsetCommandRunner), against a local socket standing in for the headphones' RFCOMM channel: what is
// written, answers, timeouts, retries, conditions, channels that do not open; and which commands of several plugins run for
// the same headphones (HeadsetCommandSelection). Format 3: checksums against their published check values and the HUAWEI
// frame, whole numbers as bytes, frame templates, controls and their values, what format 3 refuses, 2000 damaged plugin files,
// and frames, refusals, backoff, MTU and failure kinds when running. Not covered: the Bluetooth side itself (bluetoothd, real
// channels, the session's own queue), which needs headphones.
// bazel run //tools/codectest:headset_commands (or bazel test); exit code is 0 when everything passes.

#import <Foundation/Foundation.h>
#import <fcntl.h>
#import <sys/socket.h>
#import <unistd.h>
#import "HeadsetCommands.h"

static int gFailures;

static void Check(BOOL ok, NSString *what) {
    printf("  %s %s\n", ok ? "ok  " : "FAIL", what.UTF8String);
    if (!ok) gFailures++;
}

static NSData *Bytes(const uint8_t *bytes, NSUInteger length) {
    return [NSData dataWithBytes:bytes length:length];
}

// A plugin file with the given commands (JSON text of the list's contents) and extra top-level members
static NSString *Plugin(NSString *extra, NSString *commands) {
    return [NSString stringWithFormat:@"{\"format\": 2, \"id\": \"test.plugin\", \"version\": \"1.0.0\", \"name\": \"Test\"%@%@, \"commands\": [%@]}",
            extra.length ? @", " : @"", extra, commands];
}

static HeadsetPlugin *Read(NSString *json, NSString **error) {
    return [HeadsetPlugin pluginFromData:[json dataUsingEncoding:NSUTF8StringEncoding] languages:@[@"zh-Hans-CN", @"en"] appVersion:@"1.3.0-alpha.2" error:error];
}

// A plugin of its own identifier, read
static HeadsetPlugin *PluginNamed(NSString *identifier, NSString *name, NSString *commands) {
    NSString *json = [NSString stringWithFormat:@"{\"format\": 2, \"id\": \"%@\", \"version\": \"1.0.0\", \"name\": \"%@\", \"commands\": [%@]}", identifier, name, commands];
    NSString *error = nil;
    HeadsetPlugin *plugin = [HeadsetPlugin pluginFromData:[json dataUsingEncoding:NSUTF8StringEncoding] languages:@[@"en"] appVersion:nil error:&error];
    if (!plugin) printf("  (plugin %s not read: %s)\n", identifier.UTF8String, error.UTF8String);
    return plugin;
}

static NSArray<NSString *> *Identifiers(NSArray<HeadsetCommand *> *commands) {
    NSMutableArray<NSString *> *list = [NSMutableArray array];
    for (HeadsetCommand *command in commands) [list addObject:command.identifier ?: @"?"];
    return list;
}

// Headphones made of local sockets: each RFCOMM channel the runner opens is one end of a socketpair, and this is the other
@interface FakeHeadphones : NSObject <HeadsetCommandTransport>
@property (nonatomic, copy, nullable) void (^rfcommClosedHandler)(uint8_t channel, int result);
// Whether closeRFCOMM automatically emits rfcommClosedHandler (default YES)
@property (nonatomic) BOOL autoEmitCloseEvent;
// Delay before emitting rfcommClosedHandler after closeRFCOMM (default 0)
@property (nonatomic) double closeAckDelaySeconds;
// Result code passed to rfcommClosedHandler on closeRFCOMM (default 0)
@property (nonatomic) int closeAckResult;
// Ordered event timeline for sequencing assertions
@property (nonatomic, strong) NSMutableArray<NSString *> *timeline;
// Optional hook called after each openRFCOMM resolves (with channel and result)
@property (nonatomic, copy, nullable) void (^onOpen)(uint8_t channel, int result);
// Optional: call shutdown(peerFd, SHUT_RD) on open so the client's send() fails with EPIPE before EOF
@property (nonatomic) BOOL breakNextSocketWrite;
// Channel of the Serial Port service and of a service given by UUID; 0 when the headphones list none
@property (nonatomic) uint8_t serialPortChannel;
@property (nonatomic) uint8_t uuidChannel;
// The service bluetoothd says is on a channel that opens (default the Serial Port service)
@property (nonatomic) uint16_t openedService;
// How many times the runner looked a channel up (each a bluetoothd query on real headphones)
@property (nonatomic) NSUInteger lookups;
// Result codes for channels that do not open, by channel
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *refused;
// Every open request and every close, by channel, in order
@property (nonatomic, strong) NSMutableArray<NSNumber *> *openRequests;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *closed;
// Everything the runner wrote, in order, and how many times bytes arrived
@property (nonatomic, strong) NSMutableData *written;
@property (nonatomic) NSUInteger arrivals;
// What to answer when bytes arrive (arrival counts from 1); nil for nothing
@property (nonatomic, copy) NSData * (^answer)(NSData *bytes, NSUInteger arrival);
- (void)say:(NSData *)bytes;
- (void)simulateRemoteClose:(uint8_t)channel result:(int)result;
@end

@implementation FakeHeadphones {
    int _fd;
    dispatch_source_t _source;
}

- (instancetype)init {
    if ((self = [super init])) {
        _fd = -1;
        _autoEmitCloseEvent = YES;
        _serialPortChannel = 7;
        _openedService = HeadsetCommandSerialPortService;
        _refused = [NSMutableDictionary dictionary];
        _openRequests = [NSMutableArray array];
        _closed = [NSMutableArray array];
        _written = [NSMutableData data];
        _timeline = [NSMutableArray array];
    }
    return self;
}

- (void)whenReady:(dispatch_block_t)block {
    dispatch_async(dispatch_get_main_queue(), block);
}

// Answered later on the main queue, as bluetoothd's reply is
- (void)resolveRFCOMMChannelForServiceUUID:(NSString *)uuidText address:(NSString *)address completion:(void (^)(uint8_t, NSString *))completion {
    _lookups++;
    uint8_t channel = !uuidText.length || [uuidText isEqualToString:@"1101"] ? _serialPortChannel : _uuidChannel;
    dispatch_async(dispatch_get_main_queue(), ^{ completion(channel, channel ? nil : @"(fake)"); });
}

- (void)openRFCOMM:(NSUUID *)device channel:(uint8_t)channel handler:(RFCOMMOpenHandler)handler {
    [_openRequests addObject:@(channel)];
    NSNumber *refusal = _refused[@(channel)];
    int fds[2] = {-1, -1};
    if (refusal || socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        int result = refusal ? refusal.intValue : 1;
        void (^onOpen)(uint8_t, int) = _onOpen;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (onOpen) onOpen(channel, result);
            handler(result, 0, 0, -1);
        });
        return;
    }
    [self drop];
    _fd = fds[1];
    fcntl(_fd, F_SETFL, fcntl(_fd, F_GETFL) | O_NONBLOCK);
    int ours = fds[0];
    if (_breakNextSocketWrite) {
        _breakNextSocketWrite = NO;
        shutdown(ours, SHUT_WR);
    }
    int fd = _fd;
    _source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, dispatch_get_main_queue());
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_source, ^{
        uint8_t buffer[2048];
        ssize_t count = recv(fd, buffer, sizeof(buffer), 0);
        typeof(self) strongSelf = weakSelf;
        if (count <= 0 || !strongSelf) return;
        NSData *bytes = [NSData dataWithBytes:buffer length:(NSUInteger)count];
        [strongSelf.written appendData:bytes];
        strongSelf.arrivals++;
        NSData *reply = strongSelf.answer ? strongSelf.answer(bytes, strongSelf.arrivals) : nil;
        if (reply.length) [strongSelf say:reply];
    });
    dispatch_source_set_cancel_handler(_source, ^{ close(fd); });
    dispatch_resume(_source);
    uint16_t service = _openedService;
    void (^onOpen)(uint8_t, int) = _onOpen;
    dispatch_async(dispatch_get_main_queue(), ^{
        handler(0, 100, service, ours);
        if (onOpen) onOpen(channel, 0);
    });
}

- (void)say:(NSData *)bytes {
    if (_fd >= 0) send(_fd, bytes.bytes, bytes.length, 0);
}

- (void)simulateRemoteClose:(uint8_t)channel result:(int)result {
    [self drop];
    [_timeline addObject:[NSString stringWithFormat:@"remoteClose:%u:%d", channel, result]];
    if (_rfcommClosedHandler) _rfcommClosedHandler(channel, result);
}

- (void)drop {
    // What was written just before the channel was closed has not been read yet
    uint8_t buffer[2048];
    ssize_t count;
    while (_fd >= 0 && (count = recv(_fd, buffer, sizeof(buffer), 0)) > 0) [_written appendBytes:buffer length:(NSUInteger)count];
    if (_source) dispatch_source_cancel(_source);
    _source = nil;
    _fd = -1;
}

- (void)closeRFCOMM:(NSUUID *)device channel:(uint8_t)channel {
    [_closed addObject:@(channel)];
    [_timeline addObject:[NSString stringWithFormat:@"closeRFCOMM:%u", channel]];
    [self drop];
    if (!_autoEmitCloseEvent) return;
    int result = _closeAckResult;
    double delay = _closeAckDelaySeconds;
    __weak typeof(self) weakSelf = self;
    dispatch_block_t emit = ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf.timeline addObject:[NSString stringWithFormat:@"rfcommClosed:%u", channel]];
        if (strongSelf.rfcommClosedHandler) strongSelf.rfcommClosedHandler(channel, result);
    };
    if (delay > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), emit);
    } else {
        dispatch_async(dispatch_get_main_queue(), emit);
    }
}

- (void)dealloc {
    [self drop];
}

@end

// What running commands came to
@interface Run : NSObject
@property (nonatomic) BOOL completed;
@property (nonatomic) NSUInteger sent;
@property (nonatomic) double seconds;
@property (nonatomic, strong) NSDictionary<NSString *, NSNumber *> *outcomes;
@property (nonatomic, strong) NSDictionary<NSString *, HeadsetCommandReport *> *reports;
@property (nonatomic, strong) FakeHeadphones *headphones;
- (HeadsetCommandOutcome)outcome:(NSUInteger)index;
- (HeadsetCommandReport *)report:(NSUInteger)index;
@end

@implementation Run
- (HeadsetCommandOutcome)outcome:(NSUInteger)index {
    NSNumber *outcome = _outcomes[[NSString stringWithFormat:@"test.plugin#%lu", (unsigned long)index]];
    return outcome ? (HeadsetCommandOutcome)outcome.integerValue : (HeadsetCommandOutcome)-1;
}
- (HeadsetCommandReport *)report:(NSUInteger)index {
    return _reports[[NSString stringWithFormat:@"test.plugin#%lu", (unsigned long)index]];
}
@end

static void Spin(double seconds) {
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

// Runs commands against fake headphones, to the end or for limit seconds. setup may change the headphones and the runner
// before the start
static Run *RunList(NSArray<HeadsetCommand *> *commands, void (^setup)(FakeHeadphones *headphones, HeadsetCommandRunner *runner), double limit) {
    Run *run = [Run new];
    run.headphones = [FakeHeadphones new];
    HeadsetCommandRunner *runner = [[HeadsetCommandRunner alloc] initWithSession:run.headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"
                                                                        commands:commands];
    if (setup) setup(run.headphones, runner);
    NSDate *start = [NSDate date];
    [runner runWithCompletion:^(NSUInteger sent) {
        run.completed = YES;
        run.sent = sent;
    }];
    while (!run.completed && -start.timeIntervalSinceNow < limit) Spin(0.01);
    run.seconds = -start.timeIntervalSinceNow;
    run.outcomes = runner.outcomes;
    run.reports = runner.reports;
    if (!run.completed) [runner cancel];
    // Let the sockets close
    Spin(0.02);
    return run;
}

// The same for the commands of a plugin file (all of it, as JSON text)
static Run *RunPlugin(NSString *json, void (^setup)(FakeHeadphones *headphones, HeadsetCommandRunner *runner), double limit) {
    NSString *error = nil;
    HeadsetPlugin *plugin = Read(json, &error);
    if (!plugin) {
        printf("  (commands not read: %s)\n", error.UTF8String);
        Run *run = [Run new];
        run.headphones = [FakeHeadphones new];
        return run;
    }
    return RunList(plugin.commands, setup, limit);
}

// The same for the commands of a format 2 plugin file (JSON text of its command list)
static Run *RunCommands(NSString *commands, void (^setup)(FakeHeadphones *headphones, HeadsetCommandRunner *runner), double limit) {
    return RunPlugin(Plugin(@"", commands), setup, limit);
}

static HeadsetState *State(NSArray<NSString *> *offered, BOOL throughBlueBloom) {
    HeadsetState *state = [HeadsetState new];
    state.offeredCodecs = offered;
    state.throughBlueBloom = throughBlueBloom;
    return state;
}

static void TestRunner(void) {
    printf("Running commands against fake headphones\n");
    const uint8_t a[] = {0x5A, 0x01}, b[] = {0x5A, 0x02}, ok[] = {0x5A, 0x00, 0x03, 0x00, 0x2B, 0xA2, 0x7F};
    NSData *first = Bytes(a, 2), *second = Bytes(b, 2), *reply = Bytes(ok, sizeof(ok));
    NSMutableData *both = [first mutableCopy];
    [both appendData:second];
    NSMutableData *twice = [first mutableCopy];
    [twice appendData:first];
    NSString *expect = @"{\"expect\": \"5A ?? ?? 00 2B A2 *\", \"timeout\": 0.3}";

    Run *run = RunCommands([NSString stringWithFormat:@"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}, %@]}", expect],
        ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) { headphones.answer = ^NSData *(NSData *bytes, NSUInteger arrival) { return reply; }; }, 3);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeOK && run.sent == 1 && [run.headphones.written isEqualToData:first],
        @"the bytes arrive as written, and the expected answer makes the command ok");
    Check([run.headphones.openRequests isEqualToArray:@[@7]] && [run.headphones.closed isEqualToArray:@[@7]],
        @"on the channel of the Serial Port service, opened once and closed at the end");

    run = RunCommands(@"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}]}", nil, 3);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeSent && run.sent == 1, @"a command that expects nothing is \"sent\"");

    run = RunCommands([NSString stringWithFormat:@"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}, %@]}", expect],
        ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) {
            __weak FakeHeadphones *weak = headphones;
            headphones.answer = ^NSData *(NSData *bytes, NSUInteger arrival) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [weak say:[reply subdataWithRange:NSMakeRange(3, 4)]]; });
                return [reply subdataWithRange:NSMakeRange(0, 3)];
            };
        }, 3);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeOK, @"an answer that comes in two pieces is matched");

    run = RunCommands([NSString stringWithFormat:@"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}, {\"wait\": 0.15}, %@]}", expect],
        ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) { headphones.answer = ^NSData *(NSData *bytes, NSUInteger arrival) { return reply; }; }, 3);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeOK && run.seconds >= 0.15, @"an answer that came during a wait counts for the expect after it");

    run = RunCommands([NSString stringWithFormat:@"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}, %@, {\"send\": \"5A 02\"}]}", expect], nil, 3);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeFailed && [run.headphones.written isEqualToData:first] && run.seconds >= 0.3,
        @"no answer in time: the command fails and its later steps are not sent");

    run = RunCommands(@"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}, {\"expect\": \"5A ?? ?? 00 2B A2 *\", \"timeout\": 0.2, \"onFail\": \"continue\"}, {\"send\": \"5A 02\"}]}", nil, 3);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeSent && [run.headphones.written isEqualToData:both],
        @"with onFail \"continue\" the later steps are sent, and the command is \"sent\", not \"ok\"");

    run = RunCommands(@"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}, {\"wait\": 0.15}, {\"send\": \"5A 02\"}, {\"expect\": \"5A 00 03 *\", \"timeout\": 0.2}]}",
        ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) {
            headphones.answer = ^NSData *(NSData *bytes, NSUInteger arrival) { return arrival == 1 ? reply : nil; };
        }, 3);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeFailed && [run.headphones.written isEqualToData:both],
        @"an answer to an earlier send does not count for an expect after a later send");

    run = RunCommands([NSString stringWithFormat:@"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}, %@], \"retry\": {\"times\": 2, \"interval\": 0.5}}", expect],
        ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) {
            headphones.answer = ^NSData *(NSData *bytes, NSUInteger arrival) { return arrival == 2 ? reply : nil; };
        }, 5);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeOK && [run.headphones.written isEqualToData:twice] && run.seconds >= 0.8 && run.sent == 1,
        [NSString stringWithFormat:@"a failed run is repeated after its interval, and stops repeating once it works (%.2f s)", run.seconds]);

    run = RunCommands([NSString stringWithFormat:@"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}, %@], \"retry\": {\"times\": 1, \"interval\": 0.5}}", expect], nil, 5);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeFailed && [run.headphones.written isEqualToData:twice],
        @"and fails for good after the last retry");

    NSString *conditional = @"{\"trigger\": \"wake\", \"when\": {\"codecNotOffered\": \"LDAC\"}, \"steps\": [{\"send\": \"5A 01\"}]}";
    run = RunCommands(conditional, ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) {
        runner.stateProvider = ^HeadsetState *{ return State(@[@"LDAC", @"SBC"], YES); };
    }, 3);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeNotRun && run.headphones.openRequests.count == 0 && run.sent == 0,
        @"a command whose condition does not hold is not run, and no channel is opened for it");
    run = RunCommands(conditional, ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) {
        runner.stateProvider = ^HeadsetState *{ return State(@[@"SBC"], YES); };
    }, 3);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeSent && [run.headphones.written isEqualToData:first], @"and is run when it holds");
    run = RunCommands(conditional, nil, 3);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeNotRun, @"nor is it run when nothing is known about the connection");

    NSString *checked = @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}], \"success\": {\"codecOffered\": \"LDAC\"}}";
    run = RunCommands(checked, ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) {
        runner.stateProvider = ^HeadsetState *{ return State(@[@"ldac"], YES); };
    }, 3);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeOK, @"a success condition that holds makes the command ok");
    run = RunCommands(checked, ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) {
        runner.stateProvider = ^HeadsetState *{ return State(@[@"SBC"], YES); };
    }, 3);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeFailed && run.sent == 1, @"one that does not makes it fail, though its bytes went out");
    run = RunCommands(checked, ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) {
        runner.leavesSuccessToOwner = YES;
        runner.stateProvider = ^HeadsetState *{ return State(@[@"SBC"], YES); };
    }, 3);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeSent, @"unless the owner checks it later (before codec selection, after reading the codecs again)");

    run = RunCommands(@"{\"trigger\": \"wake\", \"transport\": {\"service\": \"spp\", \"channel\": 5}, \"steps\": [{\"send\": \"5A 01\"}]},"
                      @"{\"trigger\": \"wake\", \"transport\": {\"service\": \"spp\", \"channel\": 5}, \"steps\": [{\"send\": \"5A 01\"}]},"
                      @"{\"trigger\": \"wake\", \"transport\": {\"service\": \"spp\", \"channel\": 6}, \"steps\": [{\"send\": \"5A 02\"}]}",
        ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) { headphones.refused[@5] = @913; }, 5);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeFailed && [run outcome:1] == HeadsetCommandOutcomeFailed &&
          [run outcome:2] == HeadsetCommandOutcomeSent && [run.headphones.openRequests isEqualToArray:(@[@5, @6])] && [run.headphones.written isEqualToData:second],
        @"a channel macOS holds is asked for once; commands for it fail, those for another channel still run");

    run = RunCommands(@"{\"trigger\": \"wake\", \"transport\": {\"service\": \"spp\", \"channel\": 5}, \"steps\": [{\"send\": \"5A 01\"}]}",
        ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) { headphones.refused[@5] = @1; }, 5);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeFailed && run.headphones.openRequests.count == 3 && run.sent == 0,
        [NSString stringWithFormat:@"a channel that does not open for another reason is tried three times (%lu)", (unsigned long)run.headphones.openRequests.count]);

    run = RunCommands(@"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}]}",
        ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) { headphones.serialPortChannel = 0; }, 3);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeFailed && run.headphones.openRequests.count == 0,
        @"headphones without the service: the command fails without guessing a channel");

    run = RunCommands(@"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}]},"
                      @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 02\"}]},"
                      @"{\"trigger\": \"wake\", \"transport\": {\"service\": \"0000FE2C-0000-1000-8000-00805F9B34FB\"}, \"steps\": [{\"send\": \"5A 01\"}]}",
        ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) { headphones.uuidChannel = 12; }, 3);
    NSMutableData *three = [both mutableCopy];
    [three appendData:first];
    Check(run.completed && run.sent == 3 && [run.headphones.openRequests isEqualToArray:(@[@7, @12])] && [run.headphones.closed isEqualToArray:(@[@7, @12])] &&
          [run.headphones.written isEqualToData:three],
        @"commands for the same channel share it; one for a service by UUID gets that service's channel");

    // A streaming session runs a batch at each of its moments, all on one link: bluetoothd does not give a channel back to a
    // session that closed it, so the channel must be opened once and stay open between the batches
    FakeHeadphones *shared = [FakeHeadphones new];
    shared.answer = ^NSData *(NSData *bytes, NSUInteger arrival) { return reply; };
    HeadsetCommandLink *link = [[HeadsetCommandLink alloc] initWithSession:shared device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
    HeadsetPlugin *batches = Read(Plugin(@"", [NSString stringWithFormat:@"{\"trigger\": \"streamStart\", \"steps\": [{\"send\": \"5A 01\"}, %@]},"
                                                 @"{\"trigger\": \"streamPause\", \"steps\": [{\"send\": \"5A 02\"}, %@]}", expect, expect]), NULL);
    __block NSUInteger finished = 0;
    NSMutableArray<NSNumber *> *results = [NSMutableArray array];
    for (HeadsetCommand *command in batches.commands) {
        HeadsetCommandRunner *each = [[HeadsetCommandRunner alloc] initWithLink:link commands:@[command]];
        NSUInteger before = finished;
        [each runWithCompletion:^(NSUInteger sent) { finished++; }];
        while (finished == before) Spin(0.01);
        [results addObject:each.outcomes[command.identifier] ?: @(-1)];
        Check(link.channel == 7 && shared.closed.count == 0, @"a batch on a shared link leaves the channel open when it is through");
    }
    Check([results isEqualToArray:(@[@(HeadsetCommandOutcomeOK), @(HeadsetCommandOutcomeOK)])] && [shared.openRequests isEqualToArray:@[@7]] &&
          [shared.written isEqualToData:both], @"the next batch uses it without opening it again, and gets its own answer");
    [link close];
    Check(link.channel == 0 && [shared.closed isEqualToArray:@[@7]], @"until the link is closed");

    // The channel of a service is looked up once per link: commands on a channel that is open ask bluetoothd nothing (a
    // slider's writes), and the lookup never blocks (FakeHeadphones answers later, as bluetoothd does)
    FakeHeadphones *cached = [FakeHeadphones new];
    HeadsetCommandLink *cachedLink = [[HeadsetCommandLink alloc] initWithSession:cached device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
    HeadsetPlugin *writes = Read(Plugin(@"", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}]},"
                                          @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 02\"}]}"), NULL);
    for (NSUInteger round = 0; round < 3; round++) {
        for (HeadsetCommand *command in writes.commands) {
            HeadsetCommandRunner *each = [[HeadsetCommandRunner alloc] initWithLink:cachedLink commands:@[command]];
            __block BOOL through = NO;
            [each runWithCompletion:^(NSUInteger sent) { through = YES; }];
            while (!through) Spin(0.01);
        }
    }
    Check(cached.lookups == 1 && [cached.openRequests isEqualToArray:@[@7]] && cached.written.length == 12 && [cachedLink channelForService:@"spp"] == 7,
        [NSString stringWithFormat:@"six writes on one link: one channel lookup, one open (%lu lookups)", (unsigned long)cached.lookups]);
    // Closing the link forgets the channels found: after a reconnect the headphones may list the service elsewhere
    [cachedLink close];
    cached.serialPortChannel = 9;
    HeadsetCommandRunner *afterClose = [[HeadsetCommandRunner alloc] initWithLink:cachedLink commands:@[writes.commands[0]]];
    __block BOOL afterCloseThrough = NO;
    [afterClose runWithCompletion:^(NSUInteger sent) { afterCloseThrough = YES; }];
    while (!afterCloseThrough) Spin(0.01);
    Check(cached.lookups == 2 && [cached.openRequests isEqualToArray:(@[@7, @9])] && [cachedLink channelForService:@"spp"] == 9,
        [NSString stringWithFormat:@"after -close the same service is looked up again, not taken from before (%lu lookups)", (unsigned long)cached.lookups]);
    [cachedLink close];
    cached.serialPortChannel = 7;
    cached.refused[@7] = @913;
    HeadsetCommandRunner *refusedRunner = [[HeadsetCommandRunner alloc] initWithLink:cachedLink commands:@[writes.commands[0]]];
    __block BOOL refusedThrough = NO;
    [refusedRunner runWithCompletion:^(NSUInteger sent) { refusedThrough = YES; }];
    while (!refusedThrough) Spin(0.01);
    Check([cachedLink channelForService:@"spp"] == 0, @"a channel that does not open is looked up again next time");
    [cachedLink close];

    // A plugin's command on a channel that turns out to carry a service plugins may not write to: closed at once, refused
    run = RunCommands(@"{\"trigger\": \"wake\", \"transport\": {\"service\": \"spp\", \"channel\": 5}, \"steps\": [{\"send\": \"5A 01\"}]},"
                      @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 02\"}]}",
        ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) { headphones.openedService = 0x111E; headphones.serialPortChannel = 5; }, 3);
    Check(run.completed && [run report:0].outcome == HeadsetCommandOutcomeFailed && [run report:0].failure == HeadsetFailurePluginInvalid &&
          [run report:1].failure == HeadsetFailurePluginInvalid && run.headphones.written.length == 0 && [run.headphones.openRequests isEqualToArray:@[@5]] &&
          [run.headphones.closed containsObject:@5] && run.sent == 0,
        @"a plugin's command on a channel that carries the hands-free service is refused (pluginInvalid), nothing written, the channel closed");
    HeadsetCommand *own = [HeadsetCommand commandFromSpec:@"5:5A01"];
    own.identifier = @"own-1";
    run = RunList(@[own], ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) { headphones.openedService = 0x111E; }, 3);
    Check(run.completed && run.sent == 1 && [run.headphones.written isEqualToData:first], @"the user's own command typed for that channel still goes");

    FakeHeadphones *headphones = [FakeHeadphones new];
    HeadsetPlugin *plugin = Read(Plugin(@"", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}, {\"wait\": 0.4}, {\"send\": \"5A 02\"}]}"), NULL);
    HeadsetCommandRunner *runner = [[HeadsetCommandRunner alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01" commands:plugin.commands];
    __block BOOL called = NO;
    [runner runWithCompletion:^(NSUInteger sent) { called = YES; }];
    Spin(0.15);
    [runner cancel];
    Spin(0.5);
    Check(!called && [headphones.written isEqualToData:first] && [headphones.closed isEqualToArray:@[@7]],
        @"cancelling stops it where it is: nothing more is sent, the channel is closed, the completion is not called");
}

static void TestSelection(void) {
    printf("Several plugins for the same headphones\n");
    NSString *quality = @"{\"name\": \"Quality\", \"provides\": \"vendor.sound-mode\", \"trigger\": \"beforeCodecSelection\", \"steps\": [{\"send\": \"5A 01\"}]}";
    NSString *connection = @"{\"name\": \"Connection\", \"provides\": \"vendor.sound-mode\", \"trigger\": \"button\", \"steps\": [{\"send\": \"5A 00\"}]}";
    HeadsetPlugin *one = PluginNamed(@"a.one", @"Zeta", [NSString stringWithFormat:@"%@, %@", quality, connection]);
    HeadsetPlugin *two = PluginNamed(@"b.two", @"Alpha", [NSString stringWithFormat:@"%@, %@, %@",
        @"{\"provides\": \"vendor.sound-mode\", \"trigger\": \"beforeCodecSelection\", \"steps\": [{\"send\": \"5A 09\"}]}",
        @"{\"name\": \"Other\", \"provides\": \"vendor.sound-mode\", \"trigger\": \"button\", \"steps\": [{\"send\": \"5A 08\"}]}",
        @"{\"provides\": \"vendor.anc\", \"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 07\"}]}"]);
    HeadsetCommandSelection *selection = [HeadsetCommandSelection selectionOfOwnCommands:@[] plugins:@[one, two]];
    Check([Identifiers(selection.commands) isEqualToArray:(@[@"a.one#0", @"a.one#1", @"b.two#2"])],
        @"commands of one plugin may share a key; the later plugin's commands with that key are left out, buttons too");
    Check([Identifiers(selection.dropped) isEqualToArray:(@[@"b.two#0", @"b.two#1"])] &&
          [selection.reasons[@"b.two#0"] isEqualToString:@"a.one comes first for \"vendor.sound-mode\""], @"and the reason names the plugin that comes first and the key");
    selection = [HeadsetCommandSelection selectionOfOwnCommands:@[] plugins:@[two, one]];
    Check([Identifiers(selection.commands) isEqualToArray:(@[@"b.two#0", @"b.two#1", @"b.two#2"])] && selection.dropped.count == 2,
        @"the other way round in the list, the other plugin wins");
    Check([HeadsetCommandSelection pluginIn:@[one, two] winningOver:two] == one && ![HeadsetCommandSelection pluginIn:@[one, two] winningOver:one] &&
          [HeadsetCommandSelection pluginIn:@[two, one] winningOver:one] == two && [HeadsetCommandSelection pluginIn:@[one] winningOver:two] == one,
        @"the plugin that wins over another is the one earlier in the list");
    HeadsetPlugin *plain = PluginNamed(@"c.plain", @"Plain", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}]}");
    Check(![HeadsetCommandSelection pluginIn:@[one, two] winningOver:plain] && ![HeadsetCommandSelection pluginIn:@[plain, one] winningOver:one],
        @"plugins that name no key, or other keys, do not get in each other's way");

    HeadsetCommand *own = [HeadsetCommand commandFromSpec:@"spp:5A01"];
    own.identifier = @"own-1";
    own.trigger = HeadsetCommandTriggerWake;
    HeadsetPlugin *same = PluginNamed(@"d.same", @"Same", [@[
        @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}, {\"wait\": 0.5}]}",
        @"{\"trigger\": \"streamStart\", \"steps\": [{\"send\": \"5A 01\"}, {\"wait\": 0.5}]}",
        @"{\"name\": \"Again\", \"trigger\": \"button\", \"steps\": [{\"send\": \"5A 01\"}, {\"wait\": 0.5}]}",
        @"{\"trigger\": \"streamStart\", \"steps\": [{\"send\": \"5A 01\"}, {\"wait\": 0.5}]}",
    ] componentsJoinedByString:@","]);
    Check(own.steps.count == 2 && [own sameActionAs:same.commands[0]], @"(a command typed by hand and a plugin's with the same bytes are the same action)");
    selection = [HeadsetCommandSelection selectionOfOwnCommands:@[own] plugins:@[same]];
    Check([Identifiers(selection.commands) isEqualToArray:(@[@"own-1", @"d.same#1", @"d.same#2"])] &&
          [selection.reasons[@"d.same#0"] isEqualToString:@"does the same as an own command"] && [selection.reasons[@"d.same#3"] isEqualToString:@"does the same as d.same#1"],
        @"a plugin's command that repeats an earlier one at the same moment is left out; at another moment, or as a button, it stays");
    selection = [HeadsetCommandSelection selectionOfOwnCommands:@[own, own] plugins:@[]];
    Check(selection.commands.count == 2 && selection.dropped.count == 0, @"the user's own commands are never left out");

    NSArray<HeadsetCommand *> *round = [HeadsetCommandSelection withoutRepeats:@[same.commands[0], one.commands[0], same.commands[1], same.commands[2]]];
    Check([Identifiers(round) isEqualToArray:(@[@"d.same#0", @"a.one#0"])], @"one round for moments that fall together sends what several commands share once");

    NSArray<HeadsetPlugin *> *listed = [HeadsetCommandSelection plugins:@[one, two, plain, same] inOrder:@[@"d.same", @"a.one"]];
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (HeadsetPlugin *plugin in listed) [order addObject:plugin.identifier];
    Check([order isEqualToArray:(@[@"d.same", @"a.one", @"b.two", @"c.plain"])], @"plugins are listed in the order given, those without a place last by name");
}

#pragma mark Format 3

static NSData *Hex(NSString *text) {
    return [HeadsetCommand dataFromHex:text] ?: [NSData data];
}

static NSString *HexOf(NSData *data) {
    return data.length ? [HeadsetCommand hexFromData:data] : @"(none)";
}

static NSString *JSONText(id object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingSortedKeys error:NULL];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
}

// A format 3 plugin file with the given extra top-level members and commands (JSON text of the list's contents)
static NSString *Plugin3(NSString *extra, NSString *commands) {
    return [NSString stringWithFormat:@"{\"format\": 3, \"id\": \"test.plugin\", \"version\": \"1.0.0\", \"name\": \"Test\"%@%@, \"commands\": [%@]}",
            extra.length ? @", " : @"", extra, commands];
}

// A format 3 plugin with a frame template, a control of each type, and commands using what format 3 adds
static NSDictionary *ControlPluginObject(void) {
    return @{
        @"format": @3, @"id": @"test.plugin", @"version": @"2.0.0", @"name": @"Test",
        @"requires": @[@"controls", @"frames", @"toggle", @"choice", @"slider", @"stepper", @"action", @"query", @"nack", @"importance",
                       @"backoff", @"linkReady", @"sequence", @"checksum.xor8"],
        @"frames": @{@"f": @{@"layout": @"AA {len:u8} {body} {crc:xor8}"}},
        @"controls": @[
            @{@"id": @"mode", @"type": @"choice", @"name": @"Mode", @"provides": @"test.mode",
              @"options": @[@{@"value": @"a", @"bytes": @"01"}, @{@"value": @"b", @"bytes": @"02", @"label": @{@"en": @"Bee"}}, @{@"value": @"c", @"bytes": @"03"}],
              @"set": @{@"frame": @"f", @"body": @"10 {bytes}", @"ack": @{@"match": @"AA ?? 90", @"nack": @"AA ?? 9F", @"timeout": @0.3}},
              @"query": @{@"frame": @"f", @"body": @"11", @"reply": @{@"match": @"AA ?? 91", @"timeout": @0.3, @"field": @{@"offset": @3, @"type": @"u8"}}},
              @"readback": @"afterSet"},
            @{@"id": @"level", @"type": @"slider", @"name": @"Level", @"min": @0, @"max": @10, @"step": @0.5, @"unit": @"dB",
              @"encode": @{@"type": @"u8", @"scale": @2, @"offset": @1}, @"set": @{@"body": @"20 {value}"}, @"sync": @"writeOnly"},
            @{@"id": @"eq", @"type": @"stepper", @"name": @"Bass", @"min": @-6, @"max": @6, @"step": @1,
              @"encode": @{@"type": @"i8", @"map": @{@"-6": @"80"}}, @"set": @{@"frame": @"f", @"body": @"30 {value}"},
              @"query": @{@"frame": @"f", @"body": @"31",
                          @"reply": @{@"match": @"AA ?? B1", @"field": @{@"offset": @-2, @"type": @"u8", @"mask": @240, @"shift": @4, @"map": @{@"1": @-6, @"2": @0, @"3": @6}}}},
              @"remember": @"device", @"onConnect": @"nothing"},
            @{@"id": @"anc", @"type": @"toggle", @"name": @"Noise control", @"on": @"01", @"off": @"00", @"set": @{@"frame": @"f", @"body": @"40 {bytes}"},
              @"onConnect": @"restore"},
            @{@"id": @"reset", @"type": @"action", @"name": @"Reset", @"confirm": @"Sure?", @"steps": @[@{@"send": @{@"frame": @"f", @"body": @"50"}}]},
        ],
        @"commands": @[
            @{@"trigger": @"linkReady", @"importance": @"critical", @"order": @-5, @"delay": @0.5, @"set": @{@"control": @"mode", @"value": @"b"},
              @"retry": @{@"times": @2, @"interval": @0.5, @"backoff": @2}},
            @{@"trigger": @"wake", @"order": @-10,
              @"steps": @[@{@"send": @{@"frame": @"f", @"body": @"60 {seq:u8}"}}, @{@"expect": @"AA ?? E0", @"nack": @"AA ?? EF", @"timeout": @0.5}]},
            @{@"name": @"Button", @"trigger": @"button", @"steps": @[@{@"send": @"01"}]},
        ],
    };
}

// The control plugin as JSON text, changed by change (on a deep mutable copy)
static NSString *Variant(void (^change)(NSMutableDictionary *root)) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:ControlPluginObject() options:0 error:NULL];
    NSMutableDictionary *root = data ? [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:NULL] : nil;
    if (!root) return @"";
    change(root);
    return JSONText(root);
}

// A plugin of controls only, earlier in the list, wins its key over a later plugin's commands, as it does in the app's
// controls and its overlap warning
static void TestSelectionWithControls(void) {
    printf("Several plugins: controls own their keys too\n");
    NSString *error = nil;
    HeadsetPlugin *controls = Read(Variant(^(NSMutableDictionary *root) {
        root[@"id"] = @"a.controls";
        [root removeObjectForKey:@"commands"];
    }), &error);
    HeadsetPlugin *commands = PluginNamed(@"z.commands", @"Commands",
        @"{\"provides\": \"test.mode\", \"trigger\": \"beforeCodecSelection\", \"steps\": [{\"send\": \"5A 01\"}]},"
        @"{\"provides\": \"other.key\", \"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 02\"}]}");
    if (!controls || !commands) {
        Check(NO, [NSString stringWithFormat:@"(the plugins are read: %@)", error]);
        return;
    }
    HeadsetCommandSelection *selection = [HeadsetCommandSelection selectionOfOwnCommands:@[] plugins:@[controls, commands]];
    Check([Identifiers(selection.commands) isEqualToArray:@[@"z.commands#1"]] && [Identifiers(selection.dropped) isEqualToArray:@[@"z.commands#0"]] &&
          [selection.reasons[@"z.commands#0"] isEqualToString:@"a.controls comes first for \"test.mode\""],
        @"a later plugin's command for the key of an earlier plugin's control is left out");
    Check([HeadsetCommandSelection pluginIn:@[controls, commands] winningOver:commands] == controls &&
          ![HeadsetCommandSelection pluginIn:@[controls, commands] winningOver:controls] &&
          [HeadsetCommandSelection pluginIn:@[commands, controls] winningOver:controls] == commands,
        @"and the plugin that wins is named, whichever of commands and controls holds the key");
    selection = [HeadsetCommandSelection selectionOfOwnCommands:@[] plugins:@[commands, controls]];
    Check(selection.commands.count == 2 && selection.dropped.count == 0, @"the other way round, the commands stay");
}

static void TestChecksums(void) {
    printf("Checksums\n");
    NSData *check = [@"123456789" dataUsingEncoding:NSASCIIStringEncoding];
    // The published check values of each algorithm, over the ASCII digits 1 to 9
    NSDictionary<NSString *, NSNumber *> *vectors = @{@"sum8": @0xDD, @"xor8": @0x31, @"crc8": @0xF4, @"crc16-xmodem": @0x31C3,
                                                      @"crc16-ccitt-false": @0x29B1, @"crc16-modbus": @0x4B37, @"crc32": @0xCBF43926u};
    Check([[NSSet setWithArray:[HeadsetBytes checksumNames]] isEqualToSet:[NSSet setWithArray:vectors.allKeys]], @"the checksums plugins may name");
    for (NSString *name in [vectors.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        HeadsetChecksum algorithm = HeadsetChecksumSum8;
        BOOL known = [HeadsetBytes getChecksum:&algorithm named:name];
        uint32_t value = known ? [HeadsetBytes checksum:algorithm of:check] : 0;
        Check(known && value == vectors[name].unsignedIntValue && [[HeadsetBytes nameOfChecksum:algorithm] isEqualToString:name],
            [NSString stringWithFormat:@"%@ of \"123456789\" is 0x%X (0x%X)", name, vectors[name].unsignedIntValue, value]);
    }
    HeadsetChecksum algorithm = HeadsetChecksumSum8;
    Check(![HeadsetBytes getChecksum:&algorithm named:@"crc16"] && ![HeadsetBytes getChecksum:&algorithm named:@"CRC32"], @"other names are refused");
    Check([HeadsetBytes widthOfChecksum:HeadsetChecksumCRC8] == 1 && [HeadsetBytes widthOfChecksum:HeadsetChecksumCRC16Modbus] == 2 &&
          [HeadsetBytes widthOfChecksum:HeadsetChecksumCRC32] == 4 && [HeadsetBytes checksumIsLittleEndian:HeadsetChecksumCRC16Modbus] &&
          [HeadsetBytes checksumIsLittleEndian:HeadsetChecksumCRC32] && ![HeadsetBytes checksumIsLittleEndian:HeadsetChecksumCRC16XModem] &&
          ![HeadsetBytes checksumIsLittleEndian:HeadsetChecksumCRC16CCITTFalse], @"their widths, and which are written least significant byte first");
    // The frames the HUAWEI phone app sends: the checksum is CRC-16/XMODEM of everything before it, and the length (bytes 1 and 2,
    // most significant first) counts what follows it up to the checksum
    for (NSString *text in @[@"5A 00 06 00 2B A2 01 01 01 B5 EF", @"5A 00 06 00 2B A2 01 01 00 A5 CE"]) {
        NSData *frame = Hex(text);
        int64_t length = 0, crc = 0;
        BOOL read = [HeadsetBytes getInteger:&length type:HeadsetIntegerU16BE from:frame at:1] &&
                    [HeadsetBytes getInteger:&crc type:HeadsetIntegerU16BE from:frame at:frame.length - 2];
        uint32_t computed = [HeadsetBytes checksum:HeadsetChecksumCRC16XModem of:[frame subdataWithRange:NSMakeRange(0, frame.length - 2)]];
        Check(read && length == (int64_t)frame.length - 3 - 2 && crc == computed,
            [NSString stringWithFormat:@"the HUAWEI frame %@ checks out: length %lld, CRC-16/XMODEM 0x%04X", text, length, computed]);
    }
}

static void TestIntegers(void) {
    printf("Whole numbers as bytes\n");
    NSArray<NSArray *> *cases = @[@[@"u8", @200, @"C8"], @[@"i8", @-6, @"FA"], @[@"u16le", @0x1234, @"34 12"], @[@"u16be", @0x1234, @"12 34"],
                                  @[@"i16le", @-2, @"FE FF"], @[@"i16be", @-300, @"FE D4"], @[@"u32le", @0x01020304, @"04 03 02 01"],
                                  @[@"u32be", @4000000000LL, @"EE 6B 28 00"]];
    for (NSArray *item in cases) {
        HeadsetIntegerType type = HeadsetIntegerU8;
        BOOL known = [HeadsetBytes getIntegerType:&type named:item[0]];
        int64_t value = [item[1] longLongValue], back = 0;
        NSData *bytes = known ? [HeadsetBytes bytesOfInteger:value type:type] : nil;
        BOOL read = bytes && [HeadsetBytes getInteger:&back type:type from:bytes at:0];
        Check(known && [bytes isEqualToData:Hex(item[2])] && read && back == value && [[HeadsetBytes nameOfIntegerType:type] isEqualToString:item[0]],
            [NSString stringWithFormat:@"%@ %lld is %@ and reads back", item[0], value, item[2]]);
    }
    Check(![HeadsetBytes bytesOfInteger:256 type:HeadsetIntegerU8] && ![HeadsetBytes bytesOfInteger:128 type:HeadsetIntegerI8] &&
          ![HeadsetBytes bytesOfInteger:-129 type:HeadsetIntegerI8] && ![HeadsetBytes bytesOfInteger:-1 type:HeadsetIntegerU16LE] &&
          ![HeadsetBytes bytesOfInteger:4294967296LL type:HeadsetIntegerU32BE] && [HeadsetBytes bytesOfInteger:-32768 type:HeadsetIntegerI16BE],
        @"a number that does not fit its type has no bytes");
    int64_t value = 0;
    Check(![HeadsetBytes getInteger:&value type:HeadsetIntegerU16LE from:Hex(@"01 02") at:1] && ![HeadsetBytes getInteger:&value type:HeadsetIntegerU8 from:[NSData data] at:0],
        @"nor is one read past the end");
    HeadsetIntegerType type = HeadsetIntegerU8;
    Check(![HeadsetBytes getIntegerType:&type named:@"u24"] && ![HeadsetBytes getIntegerType:&type named:@"U8"], @"other types are refused");
}

static void TestFrames(void) {
    printf("Frame templates\n");
    NSString *problem = nil;
    NSDictionary *huaweiJSON = @{@"layout": @"5A {len:u16be} 00 {body} {crc:crc16-xmodem}", @"len": @{@"covers": @"rest"}, @"crc": @{@"from": @0}};
    HeadsetFrameTemplate *huawei = [HeadsetFrameTemplate layoutNamed:@"huawei" fromJSON:huaweiJSON error:&problem];
    HeadsetFrameTemplate *body = [HeadsetFrameTemplate bodyFromText:@"2B A2 01 01 {bytes}" error:&problem];
    Check(huawei.isLayout && [huawei.text isEqualToString:@"5A {len:u16be} 00 {body} {crc:crc16-xmodem}"] && body.usesOptionBytes && !body.usesValue,
        @"the HUAWEI frame and body are read");
    NSData *quality = [[[HeadsetFrameRecipe alloc] initWithLayout:huawei body:body value:nil optionBytes:Hex(@"01")] bytesWithSequence:0 error:&problem];
    NSData *connection = [[[HeadsetFrameRecipe alloc] initWithLayout:huawei body:body value:nil optionBytes:Hex(@"00")] bytesWithSequence:0 error:&problem];
    Check([quality isEqualToData:Hex(@"5A 00 06 00 2B A2 01 01 01 B5 EF")], [NSString stringWithFormat:@"make the frame the phone app sends for sound quality (%@)", HexOf(quality)]);
    Check([connection isEqualToData:Hex(@"5A 00 06 00 2B A2 01 01 00 A5 CE")], [NSString stringWithFormat:@"and for connection (%@)", HexOf(connection)]);
    HeadsetFrameTemplate *plain = [HeadsetFrameTemplate layoutNamed:@"plain" fromJSON:@{@"layout": @[@"5A {len:u16be} 00", @"{body}", @"{crc:crc16-xmodem}"]} error:&problem];
    Check([[plain bytesWithBody:Hex(@"2B A2 01 01 01") value:nil optionBytes:nil sequence:0 error:&problem] isEqualToData:Hex(@"5A 00 06 00 2B A2 01 01 01 B5 EF")],
        @"a layout can be a list; by default the length counts the rest and the checksum starts at byte 0");
    // Layout, body, sequence number, frame
    NSArray<NSArray *> *frames = @[
        @[@{@"layout": @"AA {len:u8} {body} {crc:sum8}", @"len": @{@"covers": @"body"}}, @"01 02 03", @0, @"AA 03 01 02 03 B3"],
        @[@{@"layout": @"AA {len:u8} {body} {crc:xor8}", @"len": @{@"covers": @"all", @"adjust": @-1}}, @"01", @0, @"AA 02 01 A9"],
        @[@{@"layout": @"{len:u16le} {seq:u8} {body} {crc:crc16-modbus}", @"crc": @{@"from": @2}}, @"01", @5, @"02 00 05 01 MODBUS"],
        @[@{@"layout": @"F0 {body} {crc:crc32}"}, @"00", @0, @"F0 00 CRC32"],
        @[@{@"layout": @"{body} {len:u32be}", @"len": @{@"covers": @"all"}}, @"01 02", @0, @"01 02 00 00 00 06"],
        @[@{@"layout": @"55 {body} {crc:crc8}", @"crc": @{@"from": @1}}, @"31 32 33 34 35 36 37 38 39", @0, @"55 31 32 33 34 35 36 37 38 39 F4"],
        @[@{@"layout": @"55 {body} {crc:crc16-ccitt-false}", @"crc": @{@"from": @1}}, @"31 32 33 34 35 36 37 38 39", @0, @"55 31 32 33 34 35 36 37 38 39 29 B1"],
    ];
    for (NSArray *item in frames) {
        HeadsetFrameTemplate *layout = [HeadsetFrameTemplate layoutNamed:@"t" fromJSON:item[0] error:&problem];
        NSString *expected = item[3];
        // Checksums worked out here from their check values: CRC-16/MODBUS of 05 01 and CRC-32 of F0 00
        if ([expected hasSuffix:@"MODBUS"]) {
            uint32_t sum = [HeadsetBytes checksum:HeadsetChecksumCRC16Modbus of:Hex(@"05 01")];
            expected = [expected stringByReplacingOccurrencesOfString:@"MODBUS" withString:[NSString stringWithFormat:@"%02X %02X", sum & 0xFF, (sum >> 8) & 0xFF]];
        } else if ([expected hasSuffix:@"CRC32"]) {
            uint32_t sum = [HeadsetBytes checksum:HeadsetChecksumCRC32 of:Hex(@"F0 00")];
            expected = [expected stringByReplacingOccurrencesOfString:@"CRC32" withString:[NSString stringWithFormat:@"%02X %02X %02X %02X", sum & 0xFF,
                (sum >> 8) & 0xFF, (sum >> 16) & 0xFF, sum >> 24]];
        }
        NSData *made = [layout bytesWithBody:Hex(item[1]) value:nil optionBytes:nil sequence:(uint8_t)[item[2] intValue] error:&problem];
        Check([made isEqualToData:Hex(expected)], [NSString stringWithFormat:@"%@ with %@ is %@ (%@)", layout.text ?: problem, item[1], expected, HexOf(made)]);
    }
    HeadsetFrameTemplate *valued = [HeadsetFrameTemplate bodyFromText:@"10 {seq:u8} {value}" error:&problem];
    Check(valued.usesValue && valued.usesSequence && [[valued bytesWithBody:nil value:Hex(@"FF 01") optionBytes:nil sequence:7 error:&problem] isEqualToData:Hex(@"10 07 FF 01")],
        @"a body takes {seq:u8} and {value}");
    problem = nil;
    Check(![valued bytesWithBody:nil value:nil optionBytes:nil sequence:0 error:&problem] && problem.length, @"and is not made without its value");
    NSMutableString *long1 = [NSMutableString string];
    for (NSUInteger i = 0; i < HeadsetCommandMaxPayloadBytes; i++) [long1 appendString:@"AB"];
    problem = nil;
    Check(![huawei bytesWithBody:Hex(long1) value:nil optionBytes:nil sequence:0 error:&problem] && problem.length, @"a frame is at most HeadsetCommandMaxPayloadBytes");
    HeadsetFrameTemplate *late = [HeadsetFrameTemplate layoutNamed:@"late" fromJSON:@{@"layout": @"{body} {crc:sum8}", @"crc": @{@"from": @5}} error:&problem];
    Check(late && ![late bytesWithBody:Hex(@"01") value:nil optionBytes:nil sequence:0 error:&problem], @"nor made when its checksum would start after its own place");
    NSDictionary<NSString *, id> *badLayouts = @{
        @"no {body}": @{@"layout": @"5A {crc:sum8}"},
        @"two {body}": @{@"layout": @"{body} {body}"},
        @"two lengths": @{@"layout": @"{len:u8} {body} {len:u8}"},
        @"an unknown placeholder": @{@"layout": @"{body} {foo}"},
        @"a length of an unknown type": @{@"layout": @"{len:u24} {body}"},
        @"a signed length": @{@"layout": @"{len:i8} {body}"},
        @"an unknown checksum": @{@"layout": @"{body} {crc:crc64}"},
        @"{value} in a layout": @{@"layout": @"{body} {value}"},
        @"half a byte": @{@"layout": @"5 {body}"},
        @"nine placeholders": @{@"layout": @"{body} {seq:u8} {seq:u8} {seq:u8} {seq:u8} {seq:u8} {seq:u8} {seq:u8} {seq:u8}"},
        @"len without {len}": @{@"layout": @"{body}", @"len": @{@"covers": @"rest"}},
        @"len covering what is not known": @{@"layout": @"{len:u8} {body}", @"len": @{@"covers": @"middle"}},
        @"an adjust of 300": @{@"layout": @"{len:u8} {body}", @"len": @{@"adjust": @300}},
        @"crc without {crc}": @{@"layout": @"{body}", @"crc": @{@"from": @0}},
        @"a crc from -1": @{@"layout": @"{body} {crc:sum8}", @"crc": @{@"from": @-1}},
        @"no layout": @{@"len": @{@"covers": @"rest"}},
        @"a layout list with a number": @{@"layout": @[@"5A", @1, @"{body}"]},
        @"not an object": @"5A {body}",
    };
    for (NSString *what in [badLayouts.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        problem = nil;
        Check(![HeadsetFrameTemplate layoutNamed:@"t" fromJSON:badLayouts[what] error:&problem] && problem.length,
            [NSString stringWithFormat:@"refuses a layout with %@ (%@)", what, problem]);
    }
    for (NSString *text in @[@"", @"{body}", @"2B {len:u8}", @"2B {crc:sum8}", @"ZZ", @"2B {bytes"]) {
        problem = nil;
        Check(![HeadsetFrameTemplate bodyFromText:text error:&problem] && problem.length, [NSString stringWithFormat:@"refuses the body \"%@\" (%@)", text, problem]);
    }
    NSRange range = [HeadsetCommandStep rangeOfPattern:@"5A ?? 91" in:Hex(@"00 11 5A 02 91 03")];
    NSRange star = [HeadsetCommandStep rangeOfPattern:@"5A * 03" in:Hex(@"00 5A 02 91 03 04")];
    Check(range.location == 2 && range.length == 3 && star.location == 1 && star.length == 4 &&
          [HeadsetCommandStep rangeOfPattern:@"5A 03" in:Hex(@"5A 02")].location == NSNotFound, @"where a pattern matches in an answer");

    printf("Rates and retries\n");
    HeadsetRateLimiter *limiter = [[HeadsetRateLimiter alloc] initWithRate:HeadsetFramesPerSecond burst:HeadsetFrameBurst];
    NSUInteger taken = 0;
    while (taken < 100 && [limiter takeAt:100]) taken++;
    double wait = [limiter waitAt:100];
    Check(taken == HeadsetFrameBurst && fabs(wait - 0.1) < 1e-9 && ![limiter takeAt:100.05] && [limiter takeAt:100.1] && ![limiter takeAt:100.1] && [limiter takeAt:105] &&
          [limiter takeAt:105], @"frames go out at most 10 a second, 20 at once");
    HeadsetCommand *retried = [HeadsetCommand new];
    retried.retryInterval = 0.5;
    Check([retried retryDelayBefore:1 jitter:1] == 0.5 && [retried retryDelayBefore:3 jitter:-1] == 0.5, @"without a backoff retries are evenly spaced, without jitter");
    retried.retryBackoff = 2;
    Check(fabs([retried retryDelayBefore:1 jitter:0] - 0.5) < 1e-9 && fabs([retried retryDelayBefore:2 jitter:0] - 1) < 1e-9 &&
          fabs([retried retryDelayBefore:3 jitter:0] - 2) < 1e-9 && fabs([retried retryDelayBefore:2 jitter:1] - 1.2) < 1e-9 &&
          fabs([retried retryDelayBefore:2 jitter:-1] - 0.8) < 1e-9 && fabs([retried retryDelayBefore:2 jitter:7] - 1.2) < 1e-9,
        @"with one each wait is longer by the backoff, ±20 %");
    retried.retryInterval = 4;
    retried.retryBackoff = 4;
    Check([retried retryDelayBefore:3 jitter:1] == HeadsetCommandMaxRetryDelaySeconds, @"up to HeadsetCommandMaxRetryDelaySeconds");
    NSArray<NSString *> *names = @[@"none", @"notConnected", @"serviceMissing", @"channelRefused", @"channelClosed", @"openTimeout", @"writeFailed", @"noReply",
                                   @"nack", @"parseMismatch", @"successNotMet", @"budgetExceeded", @"pluginInvalid", @"permission", @"busy"];
    BOOL named = YES;
    for (NSUInteger i = 0; i < names.count; i++) named = named && [HeadsetFailureKindName((HeadsetFailureKind)i) isEqualToString:names[i]];
    Check(named && HeadsetFailureKindIsRetryable(HeadsetFailureNoReply) && HeadsetFailureKindIsRetryable(HeadsetFailureChannelRefused) &&
          !HeadsetFailureKindIsRetryable(HeadsetFailureNack) && !HeadsetFailureKindIsRetryable(HeadsetFailureParseMismatch) &&
          !HeadsetFailureKindIsRetryable(HeadsetFailurePluginInvalid), @"failure kinds have names, and trying again only helps some");
}

static void TestFormat3(void) {
    printf("Format 3 plugin files\n");
    NSString *error = nil;
    HeadsetPlugin *plugin = Read(JSONText(ControlPluginObject()), &error);
    Check(plugin && plugin.format == 3 && plugin.frames.count == 1 && plugin.controls.count == 5 && plugin.commands.count == 3,
        [NSString stringWithFormat:@"a plugin with frames, controls and the new command keys is read%@", error ? [@": " stringByAppendingString:error] : @""]);
    if (!plugin) return;
    Check([Identifiers(plugin.commands) isEqualToArray:(@[@"test.plugin#1", @"test.plugin#0", @"test.plugin#2"])], @"its commands run by their order");
    NSSet<NSString *> *used = [NSSet setWithArray:plugin.usedCapabilities];
    Check([used isSubsetOfSet:[NSSet setWithArray:plugin.requires]] &&
          [[NSSet setWithArray:@[@"controls", @"frames", @"checksum.xor8", @"sequence", @"nack", @"importance", @"backoff", @"linkReady", @"stepper"]] isSubsetOfSet:used] &&
          [[NSSet setWithArray:plugin.requires] isSubsetOfSet:[NSSet setWithArray:[HeadsetPlugin knownCapabilities]]],
        [NSString stringWithFormat:@"what it uses is what it requires (%@)", [plugin.usedCapabilities componentsJoinedByString:@", "]]);

    HeadsetControl *mode = [plugin controlWithIdentifier:@"mode"], *level = [plugin controlWithIdentifier:@"level"], *eq = [plugin controlWithIdentifier:@"eq"];
    HeadsetControl *anc = [plugin controlWithIdentifier:@"anc"], *reset = [plugin controlWithIdentifier:@"reset"];
    HeadsetCommand *write = [mode writeCommandForValue:@"b" error:&error];
    Check(mode.kind == HeadsetControlKindChoice && [mode.key isEqualToString:@"test.plugin/mode"] && mode.options.count == 3 && mode.canQuery &&
          mode.readbackAfterSet && mode.sync == HeadsetControlSyncQuery && mode.onConnect == HeadsetControlOnConnectQuery && [mode.provides isEqualToString:@"test.mode"] &&
          [[mode optionWithValue:@"b"].label isEqualToString:@"Bee"] && [[mode optionWithValue:@"a"].label isEqualToString:@"a"], @"a choice");
    Check([write.identifier isEqualToString:@"test.plugin/mode#set"] && [write.firstPayload isEqualToData:Hex(@"AA 02 10 02 BA")] && write.steps.count == 2 &&
          [write.steps[1].pattern isEqualToString:@"AA ?? 90"] && [write.steps[1].nackPattern isEqualToString:@"AA ?? 9F"] && write.steps[1].seconds == 0.3 &&
          [write.controlIdentifier isEqualToString:@"mode"] && [write.controlValue isEqual:@"b"] && write.trigger == HeadsetCommandTriggerButton,
        [NSString stringWithFormat:@"is written in its frame, then its ack is awaited (%@)", HexOf(write.firstPayload)]);
    Check([mode.queryCommand.firstPayload isEqualToData:Hex(@"AA 01 11 BA")] && [mode.queryCommand.identifier isEqualToString:@"test.plugin/mode#query"] &&
          ![mode writeCommandForValue:@"z" error:NULL] && ![mode normalizedValue:@3], @"and read; values it does not have are refused");
    error = nil;
    Check([[mode valueFromReply:Hex(@"00 AA 02 91 03 38") error:&error] isEqual:@"c"] && ![mode valueFromReply:Hex(@"AA 02 91 07 3E") error:&error] &&
          [error containsString:@"none of the options"] && ![mode valueFromReply:Hex(@"AA 02 92 01") error:&error], @"its value is read from where the reply matches");

    Check(level.isNumeric && !level.canQuery && level.sync == HeadsetControlSyncWriteOnly && [[level normalizedValue:@3.3] isEqual:@3.5] &&
          [[level normalizedValue:@-1] isEqual:@0] && [[level normalizedValue:@11] isEqual:@10] && [[level normalizedValue:@"2.5"] isEqual:@2.5] &&
          ![level normalizedValue:@"x"] && ![level normalizedValue:@YES] && ![level normalizedValue:@(INFINITY)] && [[level describeValue:@2.5] isEqualToString:@"2.5 dB"],
        @"a slider's values are clamped and put on a step");
    Check([[level writeCommandForValue:@2.5 error:NULL].firstPayload isEqualToData:Hex(@"20 06")] && [[level writeCommandForValue:@10 error:NULL].firstPayload isEqualToData:Hex(@"20 15")] &&
          [[level writeCommandForValue:@-3 error:NULL].firstPayload isEqualToData:Hex(@"20 01")] && [level writeCommandForValue:@1 error:NULL].steps.count == 1,
        @"and written as round(value × scale + offset), without a frame or an ack when it has none");
    Check([[eq writeCommandForValue:@-6 error:NULL].firstPayload isEqualToData:Hex(@"AA 02 30 80 18")] && [[eq writeCommandForValue:@3 error:NULL].firstPayload isEqualToData:Hex(@"AA 02 30 03 9B")] &&
          [[eq writeCommandForValue:@-2 error:NULL].firstPayload isEqualToData:Hex(@"AA 02 30 FE 66")], @"a stepper's map comes before its encoding; negative numbers as i8");
    error = nil;
    Check([[eq valueFromReply:Hex(@"AA 03 B1 20 92") error:NULL] isEqual:@0] && [[eq valueFromReply:Hex(@"AA 03 B1 30 92") error:NULL] isEqual:@6] &&
          [[eq valueFromReply:Hex(@"AA 03 B1 1F 92") error:NULL] isEqual:@-6] && ![eq valueFromReply:Hex(@"AA 03 B1 40 92") error:&error] && [error containsString:@"map"] &&
          ![eq valueFromReply:Hex(@"AA") error:NULL], @"its value is read from the end of the answer, masked, shifted and mapped");
    Check(eq.remember == HeadsetControlRememberDevice && eq.onConnect == HeadsetControlOnConnectNothing && anc.onConnect == HeadsetControlOnConnectRestore &&
          [anc.options[0].value isEqualToString:@"off"] && [[anc normalizedValue:@YES] isEqual:@"on"] && [[anc normalizedValue:@NO] isEqual:@"off"] &&
          [[anc writeCommandForValue:@"on" error:NULL].firstPayload isEqualToData:Hex(@"AA 02 40 01 E9")], @"a toggle is off and on");
    Check(reset.kind == HeadsetControlKindAction && !reset.hasState && [reset.confirm isEqualToString:@"Sure?"] &&
          [reset.actionCommand.identifier isEqualToString:@"test.plugin/reset#action"] && [reset.actionCommand.firstPayload isEqualToData:Hex(@"AA 01 50 FB")],
        @"an action runs its steps");

    HeadsetCommand *wake = plugin.commands[0], *linkReady = plugin.commands[1], *button = plugin.commands[2];
    Check(linkReady.trigger == HeadsetCommandTriggerLinkReady && linkReady.importance == HeadsetCommandImportanceCritical && linkReady.order == -5 &&
          linkReady.delay == 0.5 && linkReady.retryBackoff == 2 && [linkReady.firstPayload isEqualToData:Hex(@"AA 02 10 02 BA")] &&
          [linkReady.controlIdentifier isEqualToString:@"mode"] && [linkReady.controlValue isEqual:@"b"] && [linkReady.name isEqualToString:@"Mode: Bee"] &&
          [linkReady.provides isEqualToString:@"test.mode"] && linkReady.needsFormat3, @"a command can set a control the way the menu does");
    Check(wake.steps[0].recipe.usesSequence && [wake.firstPayload isEqualToData:Hex(@"AA 02 60 00 C8")] && [wake.steps[1].nackPattern isEqualToString:@"AA ?? EF"] &&
          wake.needsFormat3 && !button.needsFormat3 && button.importance == HeadsetCommandImportanceOptional, @"or send a frame, and know a refusal");
    HeadsetPlugin *again = [HeadsetPlugin pluginFromData:plugin.jsonData languages:@[@"en"] appVersion:nil error:&error];
    HeadsetCommand *linkAgain = again.commands.count == 3 ? again.commands[1] : nil;
    Check(again.format == 3 && linkAgain.importance == HeadsetCommandImportanceCritical && linkAgain.order == -5 && linkAgain.delay == 0.5 &&
          linkAgain.retryBackoff == 2 && [linkAgain.firstPayload isEqualToData:linkReady.firstPayload] && [again.commands[0].steps[1].nackPattern isEqualToString:@"AA ?? EF"],
        [NSString stringWithFormat:@"its commands written out read back the same%@", again ? @"" : [@": " stringByAppendingString:error ?: @"?"]]);
    Check(Read(Variant(^(NSMutableDictionary *root) { [root removeObjectForKey:@"commands"]; }), &error).controls.count == 5,
        @"a plugin may have controls and no commands");

    NSDictionary *wakeCommand = @{@"trigger": @"wake", @"steps": @[@{@"send": @"01"}]};
    NSDictionary<NSString *, NSString *> *refused = @{
        @"format 4": Variant(^(NSMutableDictionary *root) { root[@"format"] = @4; }),
        @"controls in format 2": Variant(^(NSMutableDictionary *root) { root[@"format"] = @2; }),
        @"frames in format 2": Variant(^(NSMutableDictionary *root) {
            root[@"format"] = @2;
            [root removeObjectsForKeys:@[@"controls", @"requires"]];
            root[@"commands"] = @[wakeCommand];
        }),
        @"requires in format 2": Variant(^(NSMutableDictionary *root) {
            root[@"format"] = @2;
            [root removeObjectsForKeys:@[@"controls", @"frames"]];
            root[@"commands"] = @[wakeCommand];
        }),
        @"linkReady in format 2": Plugin(@"", @"{\"trigger\": \"linkReady\", \"steps\": [{\"send\": \"00\"}]}"),
        @"reconnected in format 2": Plugin(@"", @"{\"trigger\": \"reconnected\", \"steps\": [{\"send\": \"00\"}]}"),
        @"a backoff in format 2": Plugin(@"", @"{\"trigger\": \"wake\", \"retry\": {\"times\": 1, \"backoff\": 2}, \"steps\": [{\"send\": \"00\"}]}"),
        @"importance in format 2": Plugin(@"", @"{\"trigger\": \"wake\", \"importance\": \"critical\", \"steps\": [{\"send\": \"00\"}]}"),
        @"an order in format 2": Plugin(@"", @"{\"trigger\": \"wake\", \"order\": 1, \"steps\": [{\"send\": \"00\"}]}"),
        @"a nack in format 2": Plugin(@"", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}, {\"expect\": \"01\", \"nack\": \"02\"}]}"),
        @"a capability it does not know": Variant(^(NSMutableDictionary *root) { [root[@"requires"] addObject:@"telepathy"]; }),
        @"requires that is not a list": Variant(^(NSMutableDictionary *root) { root[@"requires"] = @"controls"; }),
        @"a frame that is not there": Variant(^(NSMutableDictionary *root) { root[@"commands"][1][@"steps"][0][@"send"][@"frame"] = @"g"; }),
        @"{value} in a command": Variant(^(NSMutableDictionary *root) { root[@"commands"][1][@"steps"][0][@"send"][@"body"] = @"60 {value}"; }),
        @"a critical button": Variant(^(NSMutableDictionary *root) { root[@"commands"][2][@"importance"] = @"critical"; }),
        @"an importance it does not know": Variant(^(NSMutableDictionary *root) { root[@"commands"][0][@"importance"] = @"vital"; }),
        @"five critical commands": Variant(^(NSMutableDictionary *root) {
            for (int i = 0; i < 4; i++) [root[@"commands"] addObject:@{@"trigger": @"wake", @"importance": @"critical", @"steps": @[@{@"send": @"01"}]}];
        }),
        @"an order of 2000": Variant(^(NSMutableDictionary *root) { root[@"commands"][1][@"order"] = @2000; }),
        @"an order of 1.5": Variant(^(NSMutableDictionary *root) { root[@"commands"][1][@"order"] = @1.5; }),
        @"a delay of 6 s": Variant(^(NSMutableDictionary *root) { root[@"commands"][1][@"delay"] = @6; }),
        @"a backoff of 5": Variant(^(NSMutableDictionary *root) { root[@"commands"][0][@"retry"][@"backoff"] = @5; }),
        @"set and steps": Variant(^(NSMutableDictionary *root) { root[@"commands"][0][@"steps"] = @[@{@"send": @"01"}]; }),
        @"a set of a control that is not there": Variant(^(NSMutableDictionary *root) { root[@"commands"][0][@"set"][@"control"] = @"nope"; }),
        @"a set of an action": Variant(^(NSMutableDictionary *root) { root[@"commands"][0][@"set"][@"control"] = @"reset"; }),
        @"a set of a value the control does not have": Variant(^(NSMutableDictionary *root) { root[@"commands"][0][@"set"][@"value"] = @"z"; }),
        @"a set with a wait of 11 s": Variant(^(NSMutableDictionary *root) { root[@"commands"][0][@"set"][@"wait"] = @11; }),
        @"a set with a transport": Variant(^(NSMutableDictionary *root) { root[@"commands"][0][@"transport"] = @{@"channel": @3}; }),
        @"the hands-free service": Variant(^(NSMutableDictionary *root) { root[@"transport"] = @{@"service": @"0x111E"}; }),
        @"the A2DP sink service by 128-bit UUID": Variant(^(NSMutableDictionary *root) { root[@"transport"] = @{@"service": @"0000110B-0000-1000-8000-00805F9B34FB"}; }),
        @"a control on the AVRCP service": Variant(^(NSMutableDictionary *root) { root[@"controls"][3][@"transport"] = @{@"service": @"0x110E"}; }),
        @"a control on a bare channel": Variant(^(NSMutableDictionary *root) { root[@"controls"][3][@"transport"] = @{@"channel": @3}; }),
        @"a command on the headset service": Variant(^(NSMutableDictionary *root) { root[@"commands"][1][@"transport"] = @{@"service": @"0x1108"}; }),
        @"a toggle valued yes and no": Variant(^(NSMutableDictionary *root) {
            [root[@"controls"][3] removeObjectsForKeys:@[@"on", @"off"]];
            root[@"controls"][3][@"options"] = @[@{@"value": @"yes", @"bytes": @"01"}, @{@"value": @"no", @"bytes": @"00"}];
        }),
        @"a choice of one option": Variant(^(NSMutableDictionary *root) { [root[@"controls"][0][@"options"] removeObjectsInRange:NSMakeRange(1, 2)]; }),
        @"a choice of 17 options": Variant(^(NSMutableDictionary *root) {
            NSMutableArray *options = [NSMutableArray array];
            for (int i = 0; i < 17; i++) [options addObject:@{@"value": [NSString stringWithFormat:@"v%d", i], @"bytes": @"01"}];
            root[@"controls"][0][@"options"] = options;
        }),
        @"a value twice": Variant(^(NSMutableDictionary *root) { root[@"controls"][0][@"options"][1][@"value"] = @"a"; }),
        @"option bytes that are not hexadecimal": Variant(^(NSMutableDictionary *root) { root[@"controls"][0][@"options"][0][@"bytes"] = @"0"; }),
        @"a slider of 201 steps": Variant(^(NSMutableDictionary *root) { root[@"controls"][1][@"max"] = @100.5; }),
        @"a slider value that does not fit its encoding": Variant(^(NSMutableDictionary *root) { root[@"controls"][1][@"encode"][@"scale"] = @30; }),
        @"steps that do not divide the range": Variant(^(NSMutableDictionary *root) { root[@"controls"][1][@"step"] = @0.3; }),
        @"a slider without encode": Variant(^(NSMutableDictionary *root) { [root[@"controls"][1] removeObjectForKey:@"encode"]; }),
        @"min above max": Variant(^(NSMutableDictionary *root) { root[@"controls"][1][@"min"] = @20; }),
        @"an encode map to text that is not bytes": Variant(^(NSMutableDictionary *root) { root[@"controls"][2][@"encode"][@"map"] = @{@"-6": @"x"}; }),
        @"a choice that writes {value}": Variant(^(NSMutableDictionary *root) { root[@"controls"][0][@"set"][@"body"] = @"10 {value}"; }),
        @"a slider that writes {bytes}": Variant(^(NSMutableDictionary *root) { root[@"controls"][1][@"set"][@"body"] = @"20 {bytes}"; }),
        @"a query that sends {bytes}": Variant(^(NSMutableDictionary *root) { root[@"controls"][0][@"query"][@"body"] = @"11 {bytes}"; }),
        @"a query without a reply": Variant(^(NSMutableDictionary *root) { [root[@"controls"][0][@"query"] removeObjectForKey:@"reply"]; }),
        @"a reply without a field": Variant(^(NSMutableDictionary *root) { [root[@"controls"][0][@"query"][@"reply"] removeObjectForKey:@"field"]; }),
        @"a field offset of 2000": Variant(^(NSMutableDictionary *root) { root[@"controls"][0][@"query"][@"reply"][@"field"][@"offset"] = @2000; }),
        @"a field of a type it does not know": Variant(^(NSMutableDictionary *root) { root[@"controls"][0][@"query"][@"reply"][@"field"][@"type"] = @"u24"; }),
        @"a field shift of 40": Variant(^(NSMutableDictionary *root) { root[@"controls"][2][@"query"][@"reply"][@"field"][@"shift"] = @40; }),
        @"a field map to an option that is not there": Variant(^(NSMutableDictionary *root) { root[@"controls"][0][@"query"][@"reply"][@"field"][@"map"] = @{@"1": @"zzz"}; }),
        @"a field map to text for a number": Variant(^(NSMutableDictionary *root) { root[@"controls"][2][@"query"][@"reply"][@"field"][@"map"] = @{@"1": @"six"}; }),
        @"a malformed ack pattern": Variant(^(NSMutableDictionary *root) { root[@"controls"][0][@"set"][@"ack"][@"match"] = @"AA ?"; }),
        @"an ack without a match": Variant(^(NSMutableDictionary *root) { [root[@"controls"][0][@"set"][@"ack"] removeObjectForKey:@"match"]; }),
        @"readback without a query": Variant(^(NSMutableDictionary *root) { root[@"controls"][3][@"readback"] = @"afterSet"; }),
        @"restore without set": Variant(^(NSMutableDictionary *root) {
            [root[@"controls"][2] removeObjectForKey:@"set"];
            root[@"controls"][2][@"onConnect"] = @"restore";
        }),
        @"sync by event": Variant(^(NSMutableDictionary *root) { root[@"controls"][0][@"sync"] = @"event"; }),
        @"sync by query without a query": Variant(^(NSMutableDictionary *root) { root[@"controls"][3][@"sync"] = @"query"; }),
        @"two controls with the same id": Variant(^(NSMutableDictionary *root) { root[@"controls"][1][@"id"] = @"mode"; }),
        @"a control id with a slash": Variant(^(NSMutableDictionary *root) { root[@"controls"][1][@"id"] = @"a/b"; }),
        @"a control type it does not know": Variant(^(NSMutableDictionary *root) { root[@"controls"][0][@"type"] = @"knob"; }),
        @"a control without a name": Variant(^(NSMutableDictionary *root) { [root[@"controls"][0] removeObjectForKey:@"name"]; }),
        @"an action with set": Variant(^(NSMutableDictionary *root) { root[@"controls"][4][@"set"] = @{@"body": @"01"}; }),
        @"steps on a choice": Variant(^(NSMutableDictionary *root) { root[@"controls"][0][@"steps"] = @[@{@"send": @"01"}]; }),
        @"a control with neither set nor query": Variant(^(NSMutableDictionary *root) { [root[@"controls"][1] removeObjectForKey:@"set"]; }),
        @"33 controls": Variant(^(NSMutableDictionary *root) {
            NSMutableArray *controls = [NSMutableArray array];
            for (int i = 0; i < 33; i++) [controls addObject:@{@"id": [NSString stringWithFormat:@"c%d", i], @"type": @"action", @"name": @"A", @"steps": @[@{@"send": @"01"}]}];
            root[@"controls"] = controls;
        }),
        @"nine frames": Variant(^(NSMutableDictionary *root) {
            for (int i = 0; i < 8; i++) root[@"frames"][[NSString stringWithFormat:@"g%d", i]] = @{@"layout": @"{body}"};
        }),
        @"a frame with two bodies": Variant(^(NSMutableDictionary *root) { root[@"frames"][@"f"][@"layout"] = @"{body} {body}"; }),
        @"neither commands nor controls": Variant(^(NSMutableDictionary *root) {
            [root removeObjectForKey:@"controls"];
            root[@"commands"] = [NSMutableArray array];
        }),
        @"refreshControls that is not a list": Variant(^(NSMutableDictionary *root) {
            root[@"controls"][0][@"refreshControls"] = @"eq";
        }),
        @"refreshControls with a non-string entry": Variant(^(NSMutableDictionary *root) {
            root[@"controls"][0][@"refreshControls"] = @[@123];
        }),
        @"refreshControls with self-reference": Variant(^(NSMutableDictionary *root) {
            root[@"controls"][0][@"refreshControls"] = @[@"mode"];
        }),
        @"refreshControls naming an unknown control": Variant(^(NSMutableDictionary *root) {
            root[@"controls"][0][@"refreshControls"] = @[@"does-not-exist"];
        }),
        @"action refreshControls naming an unknown control": Variant(^(NSMutableDictionary *root) {
            root[@"controls"][4][@"refreshControls"] = @[@"ghost"];
        }),
        @"refreshControls with 17 entries": Variant(^(NSMutableDictionary *root) {
            NSMutableArray *many = [NSMutableArray array];
            for (int i = 0; i < 17; i++) [many addObject:@"eq"];
            root[@"controls"][0][@"refreshControls"] = many;
        }),
    };
    for (NSString *what in [refused.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        error = nil;
        Check(!Read(refused[what], &error) && error.length, [NSString stringWithFormat:@"refuses %@ (%@)", what, error]);
    }
    error = nil;
    HeadsetPlugin *withRefresh = Read(Variant(^(NSMutableDictionary *root) {
        root[@"controls"][0][@"refreshControls"] = @[@"eq", @"anc", @"eq"];
        root[@"controls"][4][@"refreshControls"] = @[@"mode", @"eq", @"mode"];
    }), &error);
    HeadsetControl *refMode = [withRefresh controlWithIdentifier:@"mode"];
    HeadsetControl *refReset = [withRefresh controlWithIdentifier:@"reset"];
    HeadsetControl *refEq = [withRefresh controlWithIdentifier:@"eq"];
    Check(withRefresh && [refMode.refreshControls isEqualToArray:(@[@"eq", @"anc"])] &&
          [refReset.refreshControls isEqualToArray:(@[@"mode", @"eq"])] &&
          refEq.refreshControls.count == 0 &&
          [[NSSet setWithArray:withRefresh.usedCapabilities] isSubsetOfSet:[NSSet setWithArray:withRefresh.requires]],
        [NSString stringWithFormat:@"refreshControls parses on state controls and actions, deduplicating in order (%@)", error ?: @"ok"]);
    error = nil;
    Read(Variant(^(NSMutableDictionary *root) { [root[@"requires"] addObject:@"telepathy"]; }), &error);
    Check([error containsString:@"telepathy"], @"a capability it does not know is named as the reason");

    // The example plugin shipped in docs/plugins, as it is there
    HeadsetPlugin *huawei = Read(@"{\"format\": 3, \"requires\": [\"controls\", \"frames\", \"choice\", \"importance\", \"backoff\", \"checksum.crc16-xmodem\"],"
        " \"minAppVersion\": \"1.2.0\", \"id\": \"app.bluebloom.huawei-freebuds-sound-quality\", \"version\": \"2.0.0\", \"name\": \"HUAWEI\","
        " \"match\": [{\"name\": \"*FreeBuds*\"}], \"transport\": {\"type\": \"rfcomm\", \"service\": \"spp\"},"
        " \"frames\": {\"huawei\": {\"layout\": \"5A {len:u16be} 00 {body} {crc:crc16-xmodem}\", \"len\": {\"covers\": \"rest\"}, \"crc\": {\"from\": 0}}},"
        " \"controls\": [{\"id\": \"sound-mode\", \"type\": \"choice\", \"provides\": \"huawei.sound-mode\", \"name\": \"Audio priority\","
        " \"options\": [{\"value\": \"quality\", \"bytes\": \"01\"}, {\"value\": \"connection\", \"bytes\": \"00\"}],"
        " \"set\": {\"frame\": \"huawei\", \"body\": \"2B A2 01 01 {bytes}\"}, \"sync\": \"writeOnly\", \"remember\": \"none\"}],"
        " \"commands\": [{\"name\": \"Prioritise sound quality\", \"trigger\": \"beforeCodecSelection\", \"when\": {\"codecNotOffered\": \"LDAC\"},"
        " \"set\": {\"control\": \"sound-mode\", \"value\": \"quality\", \"wait\": 0.5}, \"then\": \"rereadCodecs\", \"success\": {\"codecOffered\": \"LDAC\"},"
        " \"importance\": \"critical\", \"retry\": {\"times\": 1, \"interval\": 1, \"backoff\": 2}}]}", &error);
    HeadsetCommand *prioritise = huawei.commands.firstObject;
    HeadsetControl *soundMode = huawei.controls.firstObject;
    Check([prioritise.firstPayload isEqualToData:Hex(@"5A 00 06 00 2B A2 01 01 01 B5 EF")] && prioritise.steps.count == 2 && prioritise.steps[1].seconds == 0.5 &&
          prioritise.importance == HeadsetCommandImportanceCritical && !prioritise.serviceUUID && prioritise.channel == 0 &&
          [[soundMode writeCommandForValue:@"connection" error:NULL].firstPayload isEqualToData:Hex(@"5A 00 06 00 2B A2 01 01 00 A5 CE")] &&
          [[NSSet setWithArray:huawei.usedCapabilities] isSubsetOfSet:[NSSet setWithArray:huawei.requires]],
        [NSString stringWithFormat:@"the HUAWEI example sends the frame the phone app sends%@", huawei ? @"" : [@": " stringByAppendingString:error ?: @"?"]]);
}

// A small generator with a fixed seed (xorshift64), so a failing round can be run again
static uint64_t gSeed = 0x9E3779B97F4A7C15ULL;

static uint32_t Random(uint32_t below) {
    gSeed ^= gSeed << 13;
    gSeed ^= gSeed >> 7;
    gSeed ^= gSeed << 17;
    return below ? (uint32_t)(gSeed % below) : 0;
}

static id RandomValue(void) {
    NSArray *values = @[@-1, @0, @1, @2, @255, @256, @-129, @1e9, @0.5, @1e300, @"", @"x", @"01", @"FF FF", @"{value}", @"{bytes}", @"{body}", @"{seq:u8}",
                        @"{len:u8}", @"{crc:sum8}", @"AA ?? *", @"*", @"on", @"off", @"query", @"restore", @"critical", @"linkReady", @"button", @[], @{},
                        [NSNull null], @YES, @NO, @[@"01"], @{@"body": @"01"}, @{@"match": @"AA"}];
    return values[Random((uint32_t)values.count)];
}

// Changes one random place of a JSON tree: replaces a value, removes a key or an item, or adds a key
static void Mutate(id node, NSUInteger depth) {
    if ([node isKindOfClass:NSMutableDictionary.class]) {
        NSMutableDictionary *object = node;
        NSArray *keys = [object.allKeys sortedArrayUsingSelector:@selector(compare:)];
        if (!keys.count || Random(8) == 0) {
            NSArray *names = @[@"set", @"query", @"steps", @"frame", @"body", @"field", @"map", @"requires", @"controls", @"frames", @"importance", @"order"];
            object[names[Random((uint32_t)names.count)]] = RandomValue();
            return;
        }
        NSString *key = keys[Random((uint32_t)keys.count)];
        id child = object[key];
        BOOL container = [child isKindOfClass:NSMutableDictionary.class] || [child isKindOfClass:NSMutableArray.class];
        if (container && depth < 8 && Random(4) != 0) {
            Mutate(child, depth + 1);
        } else if (Random(5) == 0) {
            [object removeObjectForKey:key];
        } else {
            object[key] = RandomValue();
        }
    } else if ([node isKindOfClass:NSMutableArray.class]) {
        NSMutableArray *list = node;
        if (!list.count || Random(8) == 0) {
            [list addObject:list.count && Random(2) ? list[Random((uint32_t)list.count)] : RandomValue()];
            return;
        }
        NSUInteger index = Random((uint32_t)list.count);
        id child = list[index];
        BOOL container = [child isKindOfClass:NSMutableDictionary.class] || [child isKindOfClass:NSMutableArray.class];
        if (container && depth < 8 && Random(4) != 0) {
            Mutate(child, depth + 1);
        } else if (Random(5) == 0) {
            [list removeObjectAtIndex:index];
        } else {
            list[index] = RandomValue();
        }
    }
}

// Whatever a plugin file says, reading it never crashes, and what is read keeps the limits
static void TestFuzz(void) {
    printf("Damaged plugin files\n");
    NSData *seed = [JSONText(ControlPluginObject()) dataUsingEncoding:NSUTF8StringEncoding];
    const char *tokens[] = {"{", "}", "[", "]", "\"", ":", ",", "-", ".", "0", "9", "e", " ", "\\", "null", "true", "1e309", "\"{value}\"", "\"{len:u8}\""};
    NSUInteger rounds = 2000, read = 0, problems = 0, built = 0;
    for (NSUInteger round = 0; round < rounds; round++) {
        @autoreleasepool {
            NSMutableData *data;
            if (round % 2) {
                // Bytes: replaced, removed, repeated or inserted
                data = [seed mutableCopy];
                for (uint32_t edits = 1 + Random(4); edits > 0 && data.length > 2; edits--) {
                    NSUInteger at = Random((uint32_t)data.length), span = MIN(1 + Random(16), data.length - at);
                    switch (Random(4)) {
                        case 0: ((uint8_t *)data.mutableBytes)[at] = (uint8_t)Random(256); break;
                        case 1: [data replaceBytesInRange:NSMakeRange(at, span) withBytes:NULL length:0]; break;
                        case 2: {
                            NSData *piece = [data subdataWithRange:NSMakeRange(at, span)];
                            [data replaceBytesInRange:NSMakeRange(at, 0) withBytes:piece.bytes length:piece.length];
                            break;
                        }
                        default: {
                            const char *token = tokens[Random(sizeof(tokens) / sizeof(tokens[0]))];
                            [data replaceBytesInRange:NSMakeRange(at, 0) withBytes:token length:strlen(token)];
                        }
                    }
                }
            } else {
                // Structure: values of other types and ranges, keys removed and added
                NSMutableDictionary *root = [NSJSONSerialization JSONObjectWithData:seed options:NSJSONReadingMutableContainers error:NULL];
                for (uint32_t edits = 1 + Random(3); edits > 0; edits--) Mutate(root, 0);
                data = [[NSJSONSerialization dataWithJSONObject:root options:0 error:NULL] mutableCopy] ?: [NSMutableData data];
            }
            @try {
                NSString *error = nil;
                HeadsetPlugin *plugin = [HeadsetPlugin pluginFromData:data languages:@[@"en"] appVersion:@"9.0" error:&error];
                if (!plugin) {
                    if (!error.length) problems++;
                    continue;
                }
                read++;
                if (plugin.commands.count > HeadsetCommandMaxPerPlugin || plugin.controls.count > HeadsetPluginMaxControls || plugin.frames.count > HeadsetPluginMaxFrames) problems++;
                for (HeadsetCommand *command in plugin.commands) {
                    if (command.firstPayload.length > HeadsetCommandMaxPayloadBytes || !isfinite(command.longestSeconds) || command.runSeconds > HeadsetCommandMaxRunSeconds + 1e-9) problems++;
                }
                for (HeadsetControl *control in plugin.controls) {
                    NSMutableArray *values = [NSMutableArray array];
                    if (control.isNumeric) {
                        for (int i = 0; i < 4; i++) [values addObject:@(control.minimum + (control.maximum - control.minimum) * Random(1000) / 999.0)];
                        [values addObjectsFromArray:@[@(control.minimum), @(control.maximum), @(control.minimum - 1e6), @(control.maximum + 1e6)]];
                    } else {
                        for (HeadsetControlOption *option in control.options) [values addObject:option.value];
                    }
                    for (id value in values) {
                        if (!control.write) break;
                        HeadsetCommand *write = [control writeCommandForValue:value error:NULL];
                        // Every value the control can take has bytes: this was checked when the file was read
                        if (!write || write.firstPayload.length > HeadsetCommandMaxPayloadBytes) problems++; else built++;
                        id normalized = [control normalizedValue:value];
                        if (control.isNumeric && ([normalized doubleValue] < control.minimum - 1e-9 || [normalized doubleValue] > control.maximum + 1e-9)) problems++;
                    }
                    NSMutableData *reply = [NSMutableData data];
                    for (uint32_t i = Random(12); i > 0; i--) [reply appendBytes:&(uint8_t){(uint8_t)Random(256)} length:1];
                    [control valueFromReply:reply error:NULL];
                    [control queryCommand];
                    [control actionCommand];
                }
                [HeadsetPlugin pluginFromData:plugin.jsonData languages:@[@"en"] appVersion:nil error:NULL];
                (void)plugin.usedCapabilities;
            } @catch (NSException *exception) {
                printf("  (round %lu: %s)\n", (unsigned long)round, exception.reason.UTF8String);
                problems++;
            }
        }
    }
    printf("  (%lu of %lu damaged files could still be read; %lu control writes made)\n", (unsigned long)read, (unsigned long)rounds, (unsigned long)built);
    Check(problems == 0 && read > 0 && read < rounds, [NSString stringWithFormat:@"%lu damaged files are refused with a reason or read within the limits", (unsigned long)rounds]);
}

static void TestRunner3(void) {
    printf("Running format 3 commands\n");
    NSString *frames = @"\"frames\": {\"s\": {\"layout\": \"AA {seq:u8} {body} {crc:sum8}\"}}";
    Run *run = RunPlugin(Plugin3(frames, @"{\"trigger\": \"wake\", \"steps\": [{\"send\": {\"frame\": \"s\", \"body\": \"01\"}}, {\"send\": {\"frame\": \"s\", \"body\": \"02\"}}]}"), nil, 2);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeSent && [run.headphones.written isEqualToData:Hex(@"AA 00 01 AB AA 01 02 AD")],
        [NSString stringWithFormat:@"frames are made when sent, {seq:u8} counting up on the link (%@)", HexOf(run.headphones.written)]);

    run = RunPlugin(Plugin3(@"", @"{\"trigger\": \"wake\", \"retry\": {\"times\": 2, \"interval\": 0.5}, \"steps\": [{\"send\": \"01\"}, {\"expect\": \"5A 01\", \"nack\": \"5A 7F\", \"timeout\": 1}]}"),
        ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) {
            headphones.answer = ^NSData *(NSData *bytes, NSUInteger arrival) { return Hex(@"5A 7F"); };
        }, 3);
    HeadsetCommandReport *report = [run report:0];
    Check(run.completed && report.outcome == HeadsetCommandOutcomeFailed && report.failure == HeadsetFailureNack && report.attempts == 1 && run.seconds < 0.5 &&
          [run.headphones.written isEqualToData:Hex(@"01")], @"a refusal fails at once and is not tried again");

    run = RunPlugin(Plugin3(@"", @"{\"trigger\": \"wake\", \"retry\": {\"times\": 2, \"interval\": 0.5, \"backoff\": 2}, \"steps\": [{\"send\": \"01\"}, {\"expect\": \"5A 01\", \"timeout\": 0.1}]}"),
        ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) { runner.jitter = ^double { return 1; }; }, 6);
    report = [run report:0];
    // Three times 0.1 s for the answer, and 0.5 × 1.2 then 1 × 1.2 between the runs
    Check(run.completed && report.failure == HeadsetFailureNoReply && report.attempts == 3 && [run.headphones.written isEqualToData:Hex(@"01 01 01")] &&
          run.seconds >= 0.3 + 1.8 - 0.05 && run.seconds < 0.3 + 1.8 + 1.5,
        [NSString stringWithFormat:@"no answer: tried again with growing waits (%.2f s)", run.seconds]);

    NSMutableString *big = [NSMutableString string];
    for (int i = 0; i < 101; i++) [big appendString:@"AB"];
    run = RunPlugin(Plugin3(@"", [NSString stringWithFormat:@"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"%@\"}]}", big]), nil, 2);
    report = [run report:0];
    Check(run.completed && report.outcome == HeadsetCommandOutcomeFailed && report.failure == HeadsetFailureWriteFailed && run.headphones.written.length == 0,
        @"a frame larger than the channel's MTU (100 here) is not sent");

    run = RunPlugin(Plugin3(@"", @"{\"trigger\": \"wake\", \"delay\": 0.3, \"steps\": [{\"send\": \"01\"}]}"), nil, 2);
    Check(run.completed && [run outcome:0] == HeadsetCommandOutcomeSent && run.seconds >= 0.3 && [[run report:0].sent isEqualToData:Hex(@"01")],
        @"a command waits its delay first");

    NSString *one = Plugin3(@"", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"01\"}]}");
    run = RunPlugin(one, ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) { headphones.serialPortChannel = 0; }, 2);
    Check([run report:0].failure == HeadsetFailureServiceMissing && [run report:0].attempts <= 1, @"no channel for the service: serviceMissing");
    run = RunPlugin(one, ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) { headphones.refused[@7] = @913; }, 2);
    Check([run report:0].failure == HeadsetFailureChannelRefused && run.headphones.openRequests.count == 1, @"a channel macOS holds: channelRefused, asked once");

    // A control's operations, through the runner
    HeadsetPlugin *plugin = Read(JSONText(ControlPluginObject()), NULL);
    HeadsetControl *mode = [plugin controlWithIdentifier:@"mode"];
    HeadsetCommand *write = [mode writeCommandForValue:@"b" error:NULL], *query = mode.queryCommand;
    if (!write || !query) {
        Check(NO, @"(the control plugin is read)");
        return;
    }
    run = RunList(@[write], ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) {
        headphones.answer = ^NSData *(NSData *bytes, NSUInteger arrival) { return Hex(@"AA 01 90 3B"); };
    }, 2);
    report = run.reports[write.identifier];
    Check(report.outcome == HeadsetCommandOutcomeOK && [report.sent isEqualToData:Hex(@"AA 02 10 02 BA")] && [run.headphones.written isEqualToData:report.sent],
        @"writing a control: acknowledged");
    run = RunList(@[write], ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) {
        headphones.answer = ^NSData *(NSData *bytes, NSUInteger arrival) { return Hex(@"AA 01 9F 34"); };
    }, 2);
    Check(run.reports[write.identifier].failure == HeadsetFailureNack, @"refused");
    run = RunList(@[write], nil, 2);
    Check(run.reports[write.identifier].failure == HeadsetFailureNoReply, @"not answered");
    run = RunList(@[query], ^(FakeHeadphones *headphones, HeadsetCommandRunner *runner) {
        headphones.answer = ^NSData *(NSData *bytes, NSUInteger arrival) { return Hex(@"00 AA 02 91 03 38"); };
    }, 2);
    report = run.reports[query.identifier];
    NSString *problem = nil;
    id value = report.reply ? [mode valueFromReply:report.reply error:&problem] : nil;
    Check(report.outcome == HeadsetCommandOutcomeOK && [value isEqual:@"c"], [NSString stringWithFormat:@"reading it: the answer is kept and its value read (%@)", HexOf(report.reply)]);
}

@interface HeadsetCommandSender (Testing)
- (void)runOnSession:(id<HeadsetCommandTransport>)session device:(NSUUID *)device address:(NSString *)address
            commands:(NSArray<HeadsetCommand *> *)commands state:(nullable HeadsetState *)state
          invalidate:(nullable dispatch_block_t)invalidate
          completion:(nullable void (^)(NSDictionary<NSString *, HeadsetCommandReport *> *))completion;
- (void)runOnSession:(id<HeadsetCommandTransport>)session device:(NSUUID *)device address:(NSString *)address
            commands:(NSArray<HeadsetCommand *> *)commands state:(nullable HeadsetState *)state
              budget:(double)budgetOverride
          invalidate:(nullable dispatch_block_t)invalidate
          completion:(nullable void (^)(NSDictionary<NSString *, HeadsetCommandReport *> *))completion;
@end

static void OpenLinkOnChannel(HeadsetCommandLink *link, FakeHeadphones *headphones, uint8_t channel) {
    headphones.serialPortChannel = channel;
    HeadsetPlugin *plugin = Read(Plugin(@"", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}]}"), NULL);
    HeadsetCommandRunner *runner = [[HeadsetCommandRunner alloc] initWithLink:link commands:plugin.commands];
    __block BOOL opened = NO;
    [runner runWithCompletion:^(NSUInteger sent) { opened = YES; }];
    NSDate *start = [NSDate date];
    while (!opened && -start.timeIntervalSinceNow < 2.0) Spin(0.005);
}

static void TestGracefulCloseAndDiagnostics(void) {
    printf("RFCOMM graceful close, reason 927 diagnostics, and cache recovery\n");

    // 1. Graceful close waits for kMsgRFCOMMClosed before completion (cancelConnection) and wakes early (< 0.10 s)
    {
        FakeHeadphones *headphones = [FakeHeadphones new];
        headphones.closeAckDelaySeconds = 0.03;
        HeadsetCommandLink *link = [[HeadsetCommandLink alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
        OpenLinkOnChannel(link, headphones, 7);
        Check(link.channel == 7 && link.hasOpenChannel, @"opened channel 7 reports hasOpenChannel == YES");
        [headphones.timeline removeAllObjects];
        __block BOOL done = NO;
        NSDate *start = [NSDate date];
        [link closeWithTimeout:0.15 completion:^{
            [headphones.timeline addObject:@"cancelConnection"];
            done = YES;
        }];
        while (!done && -start.timeIntervalSinceNow < 1.0) Spin(0.005);
        double elapsed = -start.timeIntervalSinceNow;
        Check(done && [headphones.timeline isEqualToArray:(@[@"closeRFCOMM:7", @"rfcommClosed:7", @"cancelConnection"])] &&
              elapsed < 0.10 && link.channel == 0 && !link.hasOpenChannel && [link channelForService:@"spp"] == 0,
            [NSString stringWithFormat:@"graceful close confirms rfcommClosed before cancelConnection and wakes early (%.3f s)", elapsed]);
    }

    // 2. Missing kMsgRFCOMMClosed falls back to timeout window and never hangs
    {
        FakeHeadphones *headphones = [FakeHeadphones new];
        headphones.autoEmitCloseEvent = NO;
        HeadsetCommandLink *link = [[HeadsetCommandLink alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
        OpenLinkOnChannel(link, headphones, 7);
        [headphones.timeline removeAllObjects];
        __block BOOL done = NO;
        NSDate *start = [NSDate date];
        [link closeWithTimeout:0.12 completion:^{
            [headphones.timeline addObject:@"cancelConnection"];
            done = YES;
        }];
        while (!done && -start.timeIntervalSinceNow < 1.0) Spin(0.005);
        double elapsed = -start.timeIntervalSinceNow;
        Check(done && [headphones.timeline isEqualToArray:(@[@"closeRFCOMM:7", @"cancelConnection"])] &&
              elapsed >= 0.11 && elapsed <= 0.25 && !link.hasOpenChannel,
            [NSString stringWithFormat:@"missing kMsgRFCOMMClosed completes cleanly at timeout (%.3f s)", elapsed]);
    }

    // 3. No open channel takes 0 ms synchronous fast path
    {
        FakeHeadphones *headphones = [FakeHeadphones new];
        HeadsetCommandLink *link = [[HeadsetCommandLink alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
        __block BOOL calledSync = NO;
        NSDate *start = [NSDate date];
        [link closeWithTimeout:0.15 completion:^{ calledSync = YES; }];
        double elapsed = -start.timeIntervalSinceNow;
        Check(calledSync && elapsed < 0.01 && headphones.closed.count == 0 && !link.hasOpenChannel,
            [NSString stringWithFormat:@"no open channel takes 0 ms synchronous fast path (%.4f s)", elapsed]);
    }

    // 4. Concurrent / re-entrant closeWithTimeout:completion: sends closeRFCOMM once and invokes all merged completions
    {
        FakeHeadphones *headphones = [FakeHeadphones new];
        headphones.closeAckDelaySeconds = 0.03;
        HeadsetCommandLink *link = [[HeadsetCommandLink alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
        OpenLinkOnChannel(link, headphones, 7);
        [headphones.timeline removeAllObjects];
        __block NSUInteger fired = 0;
        [link closeWithTimeout:0.15 completion:^{
            [headphones.timeline addObject:@"cb1"];
            fired++;
        }];
        [link closeWithTimeout:0.15 completion:^{
            [headphones.timeline addObject:@"cb2"];
            fired++;
        }];
        NSDate *start = [NSDate date];
        while (fired < 2 && -start.timeIntervalSinceNow < 1.0) Spin(0.005);
        Check(fired == 2 && [headphones.closed isEqualToArray:@[@7]] &&
              [headphones.timeline isEqualToArray:(@[@"closeRFCOMM:7", @"rfcommClosed:7", @"cb1", @"cb2"])],
            @"concurrent closeWithTimeout sends closeRFCOMM once and runs all merged completions after confirmation");
    }

    // 5. Rapid remote close (reason 927 within < 500 ms) clears _channels, records 927 + troubleshooting hint, and re-resolves SDP (ch 1 -> ch 22)
    {
        FakeHeadphones *headphones = [FakeHeadphones new];
        headphones.serialPortChannel = 1;
        HeadsetCommandLink *link = [[HeadsetCommandLink alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
        HeadsetPlugin *plugin = Read(Plugin(@"", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}, {\"expect\": \"5A 00\", \"timeout\": 0.5}]}"), NULL);
        __weak FakeHeadphones *weakHP = headphones;
        headphones.answer = ^NSData *(NSData *bytes, NSUInteger arrival) {
            if (arrival == 1) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    weakHP.serialPortChannel = 22;
                    [weakHP simulateRemoteClose:1 result:927];
                });
                return nil;
            }
            return Hex(@"5A 00");
        };
        HeadsetCommandRunner *firstRunner = [[HeadsetCommandRunner alloc] initWithLink:link commands:plugin.commands];
        __block BOOL firstDone = NO;
        [firstRunner runWithCompletion:^(NSUInteger sent) { firstDone = YES; }];
        NSDate *start = [NSDate date];
        while (!firstDone && -start.timeIntervalSinceNow < 2.0) Spin(0.005);
        HeadsetCommandReport *firstReport = firstRunner.reports[@"test.plugin#0"];
        Check(firstDone && firstReport.outcome == HeadsetCommandOutcomeFailed && firstReport.failure == HeadsetFailureChannelClosed &&
              [firstReport.detail containsString:@"927"] && [firstReport.detail containsString:@"restarting the headphones"] &&
              [firstReport.detail containsString:@"phone app"] && [link channelForService:@"spp"] == 0,
            [NSString stringWithFormat:@"rapid reason 927 remote close clears cache and includes diagnostic hint (%@)", firstReport.detail]);

        HeadsetCommandRunner *secondRunner = [[HeadsetCommandRunner alloc] initWithLink:link commands:plugin.commands];
        __block BOOL secondDone = NO;
        [secondRunner runWithCompletion:^(NSUInteger sent) { secondDone = YES; }];
        start = [NSDate date];
        while (!secondDone && -start.timeIntervalSinceNow < 2.0) Spin(0.005);
        HeadsetCommandReport *secondReport = secondRunner.reports[@"test.plugin#0"];
        Check(secondDone && secondReport.outcome == HeadsetCommandOutcomeOK && headphones.lookups == 2 &&
              [headphones.openRequests isEqualToArray:(@[@1, @22])] && [link channelForService:@"spp"] == 22,
            @"after reason 927 remote close, next command re-queries SDP and opens shifted ch 22");
        [link close];
    }

    // 6. Open failure retry forgets cached channel and re-queries SDP to succeed on shifted channel
    {
        FakeHeadphones *headphones = [FakeHeadphones new];
        headphones.serialPortChannel = 1;
        headphones.refused[@1] = @4;
        __weak FakeHeadphones *weakHP = headphones;
        headphones.onOpen = ^(uint8_t ch, int res) {
            if (ch == 1 && res == 4) weakHP.serialPortChannel = 22;
        };
        HeadsetCommandLink *link = [[HeadsetCommandLink alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
        HeadsetPlugin *plugin = Read(Plugin(@"", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}]}"), NULL);
        HeadsetCommandRunner *runner = [[HeadsetCommandRunner alloc] initWithLink:link commands:plugin.commands];
        __block BOOL done = NO;
        [runner runWithCompletion:^(NSUInteger sent) { done = YES; }];
        NSDate *start = [NSDate date];
        while (!done && -start.timeIntervalSinceNow < 3.0) Spin(0.01);
        HeadsetCommandReport *report = runner.reports[@"test.plugin#0"];
        Check(done && report.outcome == HeadsetCommandOutcomeSent && headphones.lookups == 2 &&
              [headphones.openRequests isEqualToArray:(@[@1, @22])] && [link channelForService:@"spp"] == 22,
            @"open failure forgets cached channel before retry and re-queries SDP to open ch 22");
        [link close];
    }

    // 7. Write failure on dead socket closes socket + forgets channel so retry re-opens and succeeds
    {
        FakeHeadphones *headphones = [FakeHeadphones new];
        headphones.serialPortChannel = 7;
        headphones.breakNextSocketWrite = YES;
        HeadsetCommandLink *link = [[HeadsetCommandLink alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
        HeadsetPlugin *plugin = Read(Plugin(@"", @"{\"trigger\": \"wake\", \"retry\": {\"times\": 1, \"interval\": 0.5}, \"steps\": [{\"send\": \"5A 01\"}]}"), NULL);
        HeadsetCommandRunner *runner = [[HeadsetCommandRunner alloc] initWithLink:link commands:plugin.commands];
        __block BOOL done = NO;
        [runner runWithCompletion:^(NSUInteger sent) { done = YES; }];
        NSDate *start = [NSDate date];
        while (!done && -start.timeIntervalSinceNow < 3.0) Spin(0.01);
        HeadsetCommandReport *report = runner.reports[@"test.plugin#0"];
        Check(done && report.outcome == HeadsetCommandOutcomeSent && report.attempts == 2 &&
              headphones.lookups == 2 && [headphones.openRequests isEqualToArray:(@[@7, @7])] &&
              [headphones.closed containsObject:@7] && [headphones.written isEqualToData:Hex(@"5A 01")],
            @"write failure cleans up dead socket and cache so retry re-opens and delivers bytes");
        [link close];
    }

    // 8. HeadsetCommandSender waits for graceful RFCOMM close confirmation before invoking completion and invalidating
    {
        FakeHeadphones *headphones = [FakeHeadphones new];
        headphones.serialPortChannel = 7;
        headphones.closeAckDelaySeconds = 0.04;
        HeadsetPlugin *plugin = Read(Plugin(@"", @"{\"trigger\": \"appQuitting\", \"steps\": [{\"send\": \"5A 01\"}]}"), NULL);
        HeadsetCommandSender *sender = [HeadsetCommandSender new];
        __block BOOL completed = NO;
        __block NSDictionary<NSString *, HeadsetCommandReport *> *gotReports = nil;
        NSDate *start = [NSDate date];
        [sender runOnSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01" commands:plugin.commands state:nil invalidate:^{
            [headphones.timeline addObject:@"sessionInvalidate"];
        } completion:^(NSDictionary<NSString *, HeadsetCommandReport *> *reports) {
            gotReports = reports;
            [headphones.timeline addObject:@"senderCompletion"];
            completed = YES;
        }];
        while (!completed && -start.timeIntervalSinceNow < 2.0) Spin(0.005);
        double elapsed = -start.timeIntervalSinceNow;
        Check(completed && gotReports[@"test.plugin#0"].outcome == HeadsetCommandOutcomeSent &&
              [headphones.timeline isEqualToArray:(@[@"closeRFCOMM:7", @"rfcommClosed:7", @"senderCompletion", @"sessionInvalidate"])] &&
              elapsed >= 0.03 && elapsed < 0.14,
            [NSString stringWithFormat:@"HeadsetCommandSender waits for graceful RFCOMM close before completion and invalidate (%.3f s)", elapsed]);
    }

    // 9. HeadsetCommandSender budget timeout keeps runner/link alive through graceful close, fires completion + invalidate, and unblocks next batch
    {
        FakeHeadphones *headphones1 = [FakeHeadphones new];
        headphones1.serialPortChannel = 7;
        headphones1.closeAckDelaySeconds = 0.03;
        FakeHeadphones *headphones2 = [FakeHeadphones new];
        headphones2.serialPortChannel = 7;
        headphones2.closeAckDelaySeconds = 0.01;
        HeadsetPlugin *slowPlugin = Read(Plugin(@"", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}, {\"expect\": \"5A 00\", \"timeout\": 1.0}]}"), NULL);
        HeadsetPlugin *nextPlugin = Read(Plugin(@"", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 02\"}]}"), NULL);
        HeadsetCommandSender *sender1 = [HeadsetCommandSender new];
        HeadsetCommandSender *sender2 = [HeadsetCommandSender new];
        __block BOOL firstCompleted = NO, firstInvalidated = NO, secondCompleted = NO;
        __block NSDictionary<NSString *, HeadsetCommandReport *> *firstReports = nil;
        __block NSDictionary<NSString *, HeadsetCommandReport *> *secondReports = nil;
        NSDate *start = [NSDate date];
        [sender1 runOnSession:headphones1 device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01" commands:slowPlugin.commands state:nil budget:0.08 invalidate:^{
            firstInvalidated = YES;
            [headphones1.timeline addObject:@"sessionInvalidate"];
            // Simulate WaitingBatches releasing the next queued batch for the same address
            [sender2 runOnSession:headphones2 device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01" commands:nextPlugin.commands state:nil invalidate:nil
                       completion:^(NSDictionary<NSString *, HeadsetCommandReport *> *reports) {
                secondReports = reports;
                secondCompleted = YES;
            }];
        } completion:^(NSDictionary<NSString *, HeadsetCommandReport *> *reports) {
            firstReports = reports;
            [headphones1.timeline addObject:@"senderCompletion"];
            firstCompleted = YES;
        }];
        while (!secondCompleted && -start.timeIntervalSinceNow < 2.0) Spin(0.005);
        Check(firstCompleted && firstInvalidated && firstReports[@"test.plugin#0"].failure == HeadsetFailureBudgetExceeded &&
              [headphones1.timeline isEqualToArray:(@[@"closeRFCOMM:7", @"rfcommClosed:7", @"senderCompletion", @"sessionInvalidate"])] &&
              secondCompleted && secondReports[@"test.plugin#0"].outcome == HeadsetCommandOutcomeSent,
            @"HeadsetCommandSender budget timeout completes graceful close, fires completion/invalidate, and unblocks next batch");
    }

    // 10. Switching ch 7 -> ch 8 while ch 7 close ack is still pending: closeWithTimeout: still closes active ch 8
    {
        FakeHeadphones *headphones = [FakeHeadphones new];
        headphones.closeAckDelaySeconds = 0.08;
        HeadsetCommandLink *link = [[HeadsetCommandLink alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
        OpenLinkOnChannel(link, headphones, 7);
        // Switch directly to ch 8 while ch 7's closeRFCOMM ack is delayed by 80 ms
        HeadsetPlugin *ch8Plugin = Read(Plugin(@"", @"{\"trigger\": \"wake\", \"transport\": {\"service\": \"spp\", \"channel\": 8}, \"steps\": [{\"send\": \"5A 02\"}]}"), NULL);
        HeadsetCommandRunner *runner = [[HeadsetCommandRunner alloc] initWithLink:link commands:ch8Plugin.commands];
        __block BOOL opened8 = NO;
        [runner runWithCompletion:^(NSUInteger sent) { opened8 = YES; }];
        NSDate *start = [NSDate date];
        while (!opened8 && -start.timeIntervalSinceNow < 1.0) Spin(0.005);
        Check(opened8 && link.channel == 8, @"switched from ch 7 to active ch 8 while ch 7 close ack is still in flight");

        __block BOOL closedDone = NO;
        __block uint8_t channelAtCompletion = 255;
        [link closeWithTimeout:0.15 completion:^{
            channelAtCompletion = link.channel;
            [headphones.timeline addObject:@"closeDone"];
            closedDone = YES;
        }];
        start = [NSDate date];
        while (!closedDone && -start.timeIntervalSinceNow < 1.0) Spin(0.005);
        NSUInteger idxClose8 = [headphones.timeline indexOfObject:@"closeRFCOMM:8"];
        NSUInteger idxAck8 = [headphones.timeline indexOfObject:@"rfcommClosed:8"];
        NSUInteger idxDone = [headphones.timeline indexOfObject:@"closeDone"];
        Check(closedDone && channelAtCompletion == 0 && !link.hasOpenChannel &&
              [headphones.closed isEqualToArray:(@[@7, @8])] &&
              idxClose8 != NSNotFound && idxAck8 != NSNotFound && idxDone != NSNotFound &&
              idxClose8 < idxAck8 && idxAck8 < idxDone,
            @"closeWithTimeout closes active ch 8 even while previous ch 7 close confirmation is still pending");
    }

    // 11. Late kMsgRFCOMMClosed from an earlier timed-out close on ch 7 does not kill newly reopened ch 7
    {
        FakeHeadphones *headphones = [FakeHeadphones new];
        headphones.autoEmitCloseEvent = NO;
        HeadsetCommandLink *link = [[HeadsetCommandLink alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
        OpenLinkOnChannel(link, headphones, 7);
        __block BOOL timedOut = NO;
        [link closeWithTimeout:0.08 completion:^{ timedOut = YES; }];
        NSDate *start = [NSDate date];
        while (!timedOut && -start.timeIntervalSinceNow < 1.0) Spin(0.005);
        Check(timedOut && !link.hasOpenChannel, @"initial ch 7 close timed out as expected");

        // Reopen ch 7, then deliver the stale kMsgRFCOMMClosed(7, 0) from the previous timed-out close
        OpenLinkOnChannel(link, headphones, 7);
        Check(link.channel == 7 && link.hasOpenChannel, @"reopened ch 7 after previous close timed out");
        if (headphones.rfcommClosedHandler) headphones.rfcommClosedHandler(7, 0);
        Check(link.channel == 7 && link.hasOpenChannel, @"late kMsgRFCOMMClosed from timed-out close is ignored and leaves reopened ch 7 open");

        // Verify reopened ch 7 still carries traffic without re-opening
        NSUInteger opensBefore = headphones.openRequests.count;
        headphones.answer = ^NSData *(NSData *bytes, NSUInteger arrival) { return Hex(@"5A 00"); };
        HeadsetPlugin *probe = Read(Plugin(@"", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 03\"}, {\"expect\": \"5A 00\", \"timeout\": 0.3}]}"), NULL);
        HeadsetCommandRunner *probeRunner = [[HeadsetCommandRunner alloc] initWithLink:link commands:probe.commands];
        __block BOOL probeDone = NO;
        [probeRunner runWithCompletion:^(NSUInteger sent) { probeDone = YES; }];
        start = [NSDate date];
        while (!probeDone && -start.timeIntervalSinceNow < 1.0) Spin(0.005);
        Check(probeDone && probeRunner.reports[@"test.plugin#0"].outcome == HeadsetCommandOutcomeOK &&
              headphones.openRequests.count == opensBefore,
            @"reopened ch 7 still sends and receives on the same socket after absorbing stale close event");

        // A real remote close afterwards is still detected normally
        [headphones simulateRemoteClose:7 result:927];
        Check(link.channel == 0 && !link.hasOpenChannel, @"subsequent genuine remote close on ch 7 is still detected normally");
    }
}

int main(void) {
    @autoreleasepool {
        const uint8_t quality[] = {0x5A, 0x00, 0x06, 0x00, 0x2B, 0xA2, 0x01, 0x01, 0x01, 0xB5, 0xEF};
        NSData *expected = Bytes(quality, sizeof(quality));
        printf("Hexadecimal text\n");
        for (NSString *text in @[@"5A 00 06 00 2B A2 01 01 01 B5 EF", @"5a0006002ba2010101b5ef",
                                 @"0x5A, 0x00, 0x06, 0x00, 0x2B, 0xA2, 0x01, 0x01, 0x01, 0xB5, 0xEF", @"  5A-00-06-00\n2B A2 01 01 01 B5 EF  "]) {
            Check([[HeadsetCommand dataFromHex:text] isEqualToData:expected], [NSString stringWithFormat:@"accepts \"%@\"",
                [text stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"]]);
        }
        Check([[HeadsetCommand dataFromHex:@"5A:00:06:00"] isEqualToData:Bytes(quality, 4)], @"accepts colon-separated hex");
        for (NSString *text in @[@"", @"   ", @"5", @"5A 0", @"5A 0 06", @"5G", @"0x", @"0x5", @"5A 00 x", @"hello", @"5A;00"]) {
            Check([HeadsetCommand dataFromHex:text] == nil, [NSString stringWithFormat:@"refuses \"%@\"", text]);
        }
        Check([[HeadsetCommand hexFromData:expected] isEqualToString:@"5A 00 06 00 2B A2 01 01 01 B5 EF"], @"writes bytes back as typed");
        NSMutableString *long1 = [NSMutableString string], *long2 = [NSMutableString string];
        for (NSUInteger i = 0; i < HeadsetCommandMaxPayloadBytes; i++) [long1 appendString:@"AB"];
        [long2 appendFormat:@"%@AB", long1];
        Check([HeadsetCommand dataFromHex:long1].length == HeadsetCommandMaxPayloadBytes && ![HeadsetCommand dataFromHex:long2],
            @"a payload holds at most HeadsetCommandMaxPayloadBytes");

        printf("Command-line form\n");
        HeadsetCommand *spp = [HeadsetCommand commandFromSpec:@"spp:5A0006002BA2010101B5EF"];
        Check(spp && spp.channel == 0 && [spp.firstPayload isEqualToData:expected], @"spp:<hex> is for the Serial Port service");
        Check(spp.steps.count == 2 && spp.steps[1].kind == HeadsetStepWait && spp.steps[1].seconds == HeadsetCommandDefaultWaitSeconds,
            @"a command written by hand sends, then waits for the answer");
        HeadsetCommand *numbered = [HeadsetCommand commandFromSpec:@"16:5A 00 06"];
        Check(numbered && numbered.channel == 16 && numbered.firstPayload.length == 3, @"16:<hex> is for RFCOMM channel 16");
        for (NSString *spec in @[@"5A0006", @"0:5A", @"31:5A", @"-1:5A", @"1x:5A", @"01:5A", @":5A", @"spp:", @"spp:5", @"serial:5A", @"16"]) {
            Check([HeadsetCommand commandFromSpec:spec] == nil, [NSString stringWithFormat:@"refuses \"%@\"", spec]);
        }
        Check([spp.target isEqualToString:@"the Serial Port service"] && [numbered.target isEqualToString:@"RFCOMM channel 16"], @"target names");
        HeadsetCommandPlan *plan = [HeadsetCommandPlan new];
        numbered.trigger = HeadsetCommandTriggerStreamStart;
        plan.commands = @[spp, numbered];
        HeadsetCommandPlan *copy = [plan copy];
        spp.channel = 5;
        Check(copy.commands.count == 2 && copy.commands[0].channel == 0 && [copy commandsForTrigger:HeadsetCommandTriggerStreamStart].count == 1 &&
              [copy commandsForTrigger:HeadsetCommandTriggerButton].count == 1, @"a copied plan keeps its own commands, by trigger");

        printf("Answer patterns\n");
        const uint8_t answer[] = {0x11, 0x5A, 0x00, 0x05, 0x00, 0x2B, 0xA2, 0x7F, 0x00, 0x01, 0x99};
        NSData *received = Bytes(answer, sizeof(answer));
        for (NSString *pattern in @[@"5A 00 05", @"5A ?? ?? 00 2B A2", @"5A * 01 99", @"11 * 2B * 99", @"* 99", @"11 *", @"?? 5A", @"2B A2 ?? 00 01", @"5a 00 05"]) {
            Check([HeadsetCommandStep pattern:pattern matches:received], [NSString stringWithFormat:@"\"%@\" is found in the answer", pattern]);
        }
        for (NSString *pattern in @[@"5A 01", @"99 ??", @"5A * 98", @"2B A2 00", @"00 05 00 2B A2 7F 00 01 99 00"]) {
            Check(![HeadsetCommandStep pattern:pattern matches:received], [NSString stringWithFormat:@"\"%@\" is not", pattern]);
        }
        for (NSString *pattern in @[@"", @"*", @"5", @"5A ?", @"5A0005", @"xx", @"* *"]) {
            Check(![HeadsetCommandStep expectStep:pattern timeout:1 continueOnFail:NO], [NSString stringWithFormat:@"refuses the pattern \"%@\"", pattern]);
        }
        Check(![HeadsetCommandStep pattern:@"5A" matches:[NSData data]], @"nothing received matches nothing");

        printf("Conditions\n");
        HeadsetState *state = [HeadsetState new];
        state.offeredCodecs = @[@"LDAC", @"aptX HD", @"AAC", @"SBC"];
        state.codecInUse = @"AAC";
        state.throughBlueBloom = YES;
        HeadsetCondition *condition = [HeadsetCondition new];
        Check([condition holdsIn:state], @"a condition that asks nothing holds");
        condition.codecOffered = @"aptx-hd";
        condition.codecNotInUse = @"ldac";
        condition.connection = @"blueBloom";
        Check([condition holdsIn:state], @"codec names compare without case, spaces and dashes");
        condition.codecNotOffered = @"LDAC";
        Check(![condition holdsIn:state], @"every part must hold");
        condition = [HeadsetCondition new];
        condition.codecInUse = @"LDAC";
        Check(![condition holdsIn:state], @"codecInUse is the codec of the stream");
        condition = [HeadsetCondition new];
        condition.connection = @"macOS";
        Check(![condition holdsIn:state] && [condition.summary isEqualToString:@"{ \"connection\": \"macOS\" }"], @"connection tells Blue Bloom from macOS");
        condition = [HeadsetCondition new];
        condition.codecNotOffered = @"LHDC";
        Check([condition holdsIn:[HeadsetState new]], @"with no codecs known, none is offered");

        printf("Versions\n");
        Check([HeadsetPlugin compareVersion:@"1.2.0" to:@"1.10"] == NSOrderedAscending && [HeadsetPlugin compareVersion:@"1.3.0-alpha.2" to:@"1.3"] == NSOrderedSame &&
              [HeadsetPlugin compareVersion:@"2" to:@"1.9.9"] == NSOrderedDescending, @"versions compare by their numbers");

        printf("Plugin files\n");
        NSString *error = nil;
        HeadsetPlugin *plugin = Read(@"{\"format\": 2, \"minAppVersion\": \"1.3.0\", \"id\": \"com.example.freebuds\", \"version\": \"1.2.0\","
            " \"name\": {\"en\": \"Sound quality\", \"zh-Hans\": \"音质优先\"}, \"description\": \"d\", \"author\": \"a\", \"homepage\": \"https://example.com\","
            " \"future\": [1, 2], \"match\": [{\"vendorId\": \"0x027D\", \"productId\": 4660}, {\"name\": \"FreeBuds*\"}],"
            " \"transport\": {\"type\": \"rfcomm\", \"service\": \"0x1101\"}, \"commands\": ["
            "{\"name\": \"Quality\", \"trigger\": \"beforeCodecSelection\", \"when\": {\"codecNotOffered\": \"LDAC\"},"
            " \"steps\": [{\"send\": \"5A 00 06 00 2B A2 01 01 01 B5 EF\"}, {\"expect\": \"5A ?? ?? 00 2B A2 *\", \"timeout\": 2, \"onFail\": \"continue\"}, {\"wait\": 0.5}],"
            " \"then\": \"reconnect\", \"success\": {\"codecOffered\": \"LDAC\"}, \"retry\": {\"times\": 2, \"interval\": 1.5}, \"extra\": true},"
            "{\"name\": {\"en\": \"Off\"}, \"icon\": \"ear\", \"group\": \"anc\", \"trigger\": \"button\","
            " \"transport\": {\"service\": \"spp\", \"channel\": 16}, \"steps\": [{\"send\": \"0102\"}]}]}", &error);
        Check(plugin && !error, [NSString stringWithFormat:@"a plugin with every field is read (unknown keys ignored)%@", error ? [@": " stringByAppendingString:error] : @""]);
        Check([plugin.identifier isEqualToString:@"com.example.freebuds"] && [plugin.version isEqualToString:@"1.2.0"] && [plugin.name isEqualToString:@"音质优先"] &&
              [plugin.summary isEqualToString:@"d"] && [plugin.author isEqualToString:@"a"] && [plugin.homepage isEqualToString:@"https://example.com"] &&
              [plugin.minAppVersion isEqualToString:@"1.3.0"], @"its header, the name in the preferred language");
        HeadsetCommand *first = plugin.commands.count == 2 ? plugin.commands[0] : nil, *second = plugin.commands.count == 2 ? plugin.commands[1] : nil;
        Check(first && first.trigger == HeadsetCommandTriggerBeforeCodecSelection && first.channel == 0 && [first.serviceUUID isEqualToString:@"1101"] &&
              first.steps.count == 3 && [first.firstPayload isEqualToData:expected] && first.steps[1].kind == HeadsetStepExpect && first.steps[1].seconds == 2 &&
              first.steps[1].continueOnFail && first.steps[2].seconds == 0.5, @"the first command's steps and transport");
        Check(first.afterwards == HeadsetCommandAfterwardsReconnect && [first.condition.codecNotOffered isEqualToString:@"LDAC"] &&
              [first.success.codecOffered isEqualToString:@"LDAC"] && first.retries == 2 && first.retryInterval == 1.5 &&
              [first.identifier isEqualToString:@"com.example.freebuds#0"] && first.runSeconds == 2.5 && first.longestSeconds == 2.5 * 3 + 1.5 * 2,
            @"what follows it, its conditions and retries");
        Check(second && second.trigger == HeadsetCommandTriggerButton && second.channel == 16 && [second.name isEqualToString:@"Off"] &&
              [second.icon isEqualToString:@"ear"] && [second.group isEqualToString:@"anc"] && second.retries == 0 && !second.condition && !second.success,
            @"the second command is a button on its own channel");
        Check([plugin matchesVendorID:@0x027D productID:@0x1234 name:@"x"] && ![plugin matchesVendorID:@0x027D productID:@1 name:@"x"] &&
              [plugin matchesVendorID:nil productID:nil name:@"HUAWEI freebuds Pro 5"] == NO && [plugin matchesVendorID:nil productID:nil name:@"freebuds Pro 5"] &&
              ![plugin matchesVendorID:nil productID:nil name:@"WH-1000XM5"], @"its rules fit headphones by Device ID or by name");
        HeadsetPlugin *again = [HeadsetPlugin pluginFromData:plugin.jsonData languages:@[@"en"] appVersion:nil error:&error];
        HeadsetCommand *firstAgain = again.commands.count == 2 ? again.commands[0] : nil;
        Check(again && [again.identifier isEqualToString:plugin.identifier] && [again.name isEqualToString:plugin.name] && again.matches.count == 2 &&
              firstAgain.steps.count == 3 && [firstAgain.firstPayload isEqualToData:expected] && [firstAgain.steps[1].pattern isEqualToString:@"5A ?? ?? 00 2B A2 *"] &&
              firstAgain.steps[1].continueOnFail && firstAgain.afterwards == HeadsetCommandAfterwardsReconnect && firstAgain.retries == 2 &&
              [firstAgain.success.codecOffered isEqualToString:@"LDAC"] && [firstAgain.serviceUUID isEqualToString:@"1101"] && again.commands[1].channel == 16 &&
              [again.commands[1].group isEqualToString:@"anc"],
            [NSString stringWithFormat:@"a plugin written out reads back the same%@", again ? @"" : [@": " stringByAppendingString:error ?: @"?"]]);
        HeadsetPlugin *quoted = [HeadsetPlugin new];
        quoted.identifier = @"local.test";
        quoted.version = @"1";
        quoted.name = @"He said \"hi\" \\ \n";
        HeadsetCommand *one = [HeadsetCommand commandFromSpec:@"spp:00"];
        one.name = @"a\"b";
        quoted.commands = @[one];
        again = [HeadsetPlugin pluginFromData:quoted.jsonData languages:nil appVersion:nil error:&error];
        Check([again.name isEqualToString:quoted.name] && [again.commands.firstObject.name isEqualToString:@"a\"b"], @"names with quotes and backslashes survive");
        Check(Read(Plugin(@"\"transport\": {\"service\": \"0000FE2C-0000-1000-8000-00805F9B34FB\"}", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}"), &error)
                  .commands.firstObject.serviceUUID.length == 36, @"a service can be a 128-bit UUID");
        NSString *button = @"\"name\": \"x\", \"trigger\": \"button\"";
        NSDictionary<NSString *, NSString *> *refused = @{
            @"not JSON": @"{",
            @"a list": @"[]",
            @"format 1": @"{\"format\": 1, \"id\": \"a\", \"version\": \"1\", \"name\": \"n\", \"commands\": [{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}]}",
            @"no id": @"{\"format\": 2, \"version\": \"1\", \"name\": \"n\", \"commands\": [{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}]}",
            @"an id with a slash": @"{\"format\": 2, \"id\": \"a/b\", \"version\": \"1\", \"name\": \"n\", \"commands\": [{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}]}",
            @"no version": @"{\"format\": 2, \"id\": \"a\", \"name\": \"n\", \"commands\": [{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}]}",
            @"no name": @"{\"format\": 2, \"id\": \"a\", \"version\": \"1\", \"commands\": [{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}]}",
            @"a later app version": Plugin(@"\"minAppVersion\": \"1.4\"", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}"),
            @"no commands": Plugin(@"", @""),
            @"a match rule that asks nothing": Plugin(@"\"match\": [{}]", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}"),
            @"a vendor ID that is no number": Plugin(@"\"match\": [{\"vendorId\": \"huawei\"}]", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}"),
            @"an unknown transport type": Plugin(@"\"transport\": {\"type\": \"gatt\"}", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}"),
            @"channel 31": Plugin(@"\"transport\": {\"service\": \"spp\", \"channel\": 31}", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}"),
            @"a bare channel": Plugin(@"\"transport\": {\"channel\": 12}", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}"),
            @"a bare channel on a command": Plugin(@"", @"{\"trigger\": \"wake\", \"transport\": {\"type\": \"rfcomm\", \"channel\": 1}, \"steps\": [{\"send\": \"00\"}]}"),
            @"a channel on the hands-free service": Plugin(@"\"transport\": {\"service\": \"0x111E\", \"channel\": 12}", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}"),
            @"a service that is no UUID": Plugin(@"\"transport\": {\"service\": \"hfp\"}", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}"),
            @"no trigger": Plugin(@"", @"{\"steps\": [{\"send\": \"00\"}]}"),
            @"an unknown trigger": Plugin(@"", @"{\"trigger\": \"always\", \"steps\": [{\"send\": \"00\"}]}"),
            @"a button without a name": Plugin(@"", @"{\"trigger\": \"button\", \"steps\": [{\"send\": \"00\"}]}"),
            @"no steps": Plugin(@"", [NSString stringWithFormat:@"{%@}", button]),
            @"steps that send nothing": Plugin(@"", [NSString stringWithFormat:@"{%@, \"steps\": [{\"wait\": 1}]}", button]),
            @"a step with two kinds": Plugin(@"", [NSString stringWithFormat:@"{%@, \"steps\": [{\"send\": \"00\", \"wait\": 1}]}", button]),
            @"a step of an unknown kind": Plugin(@"", [NSString stringWithFormat:@"{%@, \"steps\": [{\"send\": \"00\"}, {\"run\": \"x\"}]}", button]),
            @"half a byte": Plugin(@"", [NSString stringWithFormat:@"{%@, \"steps\": [{\"send\": \"5A 0\"}]}", button]),
            @"a wait of 11 s": Plugin(@"", [NSString stringWithFormat:@"{%@, \"steps\": [{\"send\": \"00\"}, {\"wait\": 11}]}", button]),
            @"waits of 21 s together": Plugin(@"", [NSString stringWithFormat:@"{%@, \"steps\": [{\"send\": \"00\"}, {\"wait\": 10}, {\"wait\": 10}, {\"wait\": 1}]}", button]),
            @"a malformed pattern": Plugin(@"", [NSString stringWithFormat:@"{%@, \"steps\": [{\"send\": \"00\"}, {\"expect\": \"5A ?\"}]}", button]),
            @"an unknown onFail": Plugin(@"", [NSString stringWithFormat:@"{%@, \"steps\": [{\"send\": \"00\"}, {\"expect\": \"5A\", \"onFail\": \"retry\"}]}", button]),
            @"then on a button": Plugin(@"", [NSString stringWithFormat:@"{%@, \"then\": \"reconnect\", \"steps\": [{\"send\": \"00\"}]}", button]),
            @"an unknown then": Plugin(@"", @"{\"trigger\": \"beforeCodecSelection\", \"then\": \"restart\", \"steps\": [{\"send\": \"00\"}]}"),
            @"an unknown condition": Plugin(@"", [NSString stringWithFormat:@"{%@, \"when\": {\"battery\": \"low\"}, \"steps\": [{\"send\": \"00\"}]}", button]),
            @"an unknown connection": Plugin(@"", [NSString stringWithFormat:@"{%@, \"success\": {\"connection\": \"windows\"}, \"steps\": [{\"send\": \"00\"}]}", button]),
            @"four retries": Plugin(@"", [NSString stringWithFormat:@"{%@, \"retry\": {\"times\": 4}, \"steps\": [{\"send\": \"00\"}]}", button]),
            @"a retry interval of 0.1 s": Plugin(@"", [NSString stringWithFormat:@"{%@, \"retry\": {\"times\": 1, \"interval\": 0.1}, \"steps\": [{\"send\": \"00\"}]}", button]),
        };
        for (NSString *what in [refused.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            error = nil;
            Check(!Read(refused[what], &error) && error.length, [NSString stringWithFormat:@"refuses %@ (%@)", what, error]);
        }
        NSMutableArray<NSString *> *many = [NSMutableArray array];
        for (NSUInteger i = 0; i <= HeadsetCommandMaxPerPlugin; i++) [many addObject:@"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}"];
        Check(!Read(Plugin(@"", [many componentsJoinedByString:@","]), &error), @"refuses more commands than a plugin may hold");
        Check(Read(Plugin(@"", @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"00\"}]}"), &error) != nil, @"and the smallest plugin is read");

        // What keeps plugins out of each other's way: the key a command says it sets, and telling that two do the same
        HeadsetPlugin *keyed = Read(Plugin(@"", @"{\"trigger\": \"wake\", \"provides\": \"vendor.sound-mode\", \"steps\": [{\"send\": \"5A 01\"}, {\"wait\": 1}]},"
                                             @"{\"trigger\": \"appEnabled\", \"steps\": [{\"send\": \"5a01\"}, {\"wait\": 1}]},"
                                             @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 02\"}, {\"wait\": 1}]},"
                                             @"{\"trigger\": \"wake\", \"transport\": {\"service\": \"spp\", \"channel\": 3}, \"steps\": [{\"send\": \"5A 01\"}, {\"wait\": 1}]},"
                                             @"{\"trigger\": \"wake\", \"steps\": [{\"send\": \"5A 01\"}, {\"expect\": \"5A *\"}]}"), &error);
        NSArray<HeadsetCommand *> *list = keyed.commands;
        Check(list.count == 5 && [list[0].provides isEqualToString:@"vendor.sound-mode"] && list[1].provides.length == 0, @"a command can say what it sets");
        HeadsetPlugin *keyedAgain = keyed ? [HeadsetPlugin pluginFromData:keyed.jsonData languages:nil appVersion:nil error:&error] : nil;
        Check([keyedAgain.commands.firstObject.provides isEqualToString:@"vendor.sound-mode"] && ((HeadsetCommand *)[list[0] copy]).provides.length, @"which survives writing out and copying");
        Check(list.count == 5 && [list[0] sameActionAs:list[1]] && [list[1] sameActionAs:list[0]], @"the same bytes to the same place are the same action, whatever the moment");
        Check(list.count == 5 && ![list[0] sameActionAs:list[2]] && ![list[0] sameActionAs:list[3]] && ![list[0] sameActionAs:list[4]],
            @"other bytes, another channel or other steps are not");
        Check(!Read(Plugin(@"", @"{\"trigger\": \"wake\", \"provides\": 3, \"steps\": [{\"send\": \"00\"}]}"), &error), @"refuses a key that is not text");

        TestChecksums();
        TestIntegers();
        TestFrames();
        TestFormat3();
        TestFuzz();
        TestSelection();
        TestSelectionWithControls();
        TestRunner();
        TestRunner3();
        TestGracefulCloseAndDiagnostics();

        printf("\n%s\n", gFailures ? "FAILED" : "All checks passed");
        return gFailures ? 1 : 0;
    }
}
