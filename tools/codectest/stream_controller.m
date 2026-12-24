// StreamController state machine test, without headphones: what connectNow, stopWithCompletion: and handToSystemWithReason: do
// while a session is still closing (review of PR #17, 2026-12-21). Handing the headphones to macOS takes up to 12 s, stopping a
// few seconds, and in that time the user can choose Connect or quit.
// Checks: Connect during a handover starts a new session when the old one ends, instead of staying in LinkStatusSystem; a
// handover that is refused keeps the pending Connect; Connect and start while stopping never replace the session whose end the
// stop completions wait for (the app could not quit), and every completion is called once; offersHandsfree.
//
// The sessions are real A2DPSource objects whose start does nothing. Marked as torn down, a session told to stop only notes that
// it is stopping, as during the seconds the real teardown takes, until the test calls its terminationHandler.
// bazel test //tools/codectest:stream_controller; exit code is 0 when everything passes.

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#import "A2DPSource.h"
#import "BBLog.h"
#import "ClassicXPC.h"
#import "StreamController.h"

static int gFailures;

#define EXPECT(condition, ...) do { BOOL ok_ = (condition); gFailures += !ok_; \
    printf("  [%s] %s\n", ok_ ? "PASS" : "FAIL", [NSString stringWithFormat:__VA_ARGS__].UTF8String); } while (0)

static Ivar RequiredIvar(id object, const char *name) {
    Ivar ivar = class_getInstanceVariable([object class], name);
    if (!ivar) {
        fprintf(stderr, "FATAL: %s ivar %s is missing; update this test\n", class_getName([object class]), name);
        exit(2);
    }
    return ivar;
}

static void *IvarAddress(id object, const char *name) {
    return (uint8_t *)(__bridge void *)object + ivar_getOffset(RequiredIvar(object, name));
}

@interface FakeDevice : NSObject
@property (nonatomic) BOOL isConnected;
@property (nonatomic, copy) NSString *addressString;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy, nullable) NSArray *services;  // The SDP cache
@end

@implementation FakeDevice
- (instancetype)init {
    if ((self = [super init])) {
        _addressString = @"aa-bb-cc-dd-ee-01";
        _name = @"Test Headphones";
    }
    return self;
}
@end

// bluetoothd's service list
@interface FakeSession : NSObject
@property (nonatomic) BOOL ready;
@property (nonatomic) uint8_t channel;
@property (nonatomic) NSUInteger lookups;
@end

@implementation FakeSession
- (uint8_t)rfcommChannelForService:(uint16_t)service16 address:(NSString *)address {
    _lookups++;
    return service16 == kBluetoothSDPUUID16ServiceClassHandsFree && [address isEqualToString:@"aa:bb:cc:dd:ee:01"] ? _channel : 0;
}
@end

static NSUInteger gStarts;
static void FakeStart(id self, SEL _cmd) { gStarts++; }

static A2DPSource *Session(StreamController *controller) {
    return object_getIvar(controller, RequiredIvar(controller, "_session"));
}

static void SetStatusStreaming(A2DPSource *session) {
    ((SourceTakeover *)IvarAddress(session, "_takeover"))->method = SourceTakeoverPaged;
    *(BOOL *)IvarAddress(session, "_tornDown") = YES;  // See the header
    session.statusHandler(LinkStatusStreaming, 48000, 80);
}

// A controller whose session streams, started by the user; statuses gets every reported status from then on
static StreamController *StreamingController(NSMutableArray<NSNumber *> *statuses) {
    StreamController *controller = [[StreamController alloc] initWithDevice:(IOBluetoothDevice *)[FakeDevice new] virtualDevice:YES];
    [controller connectNow];
    SetStatusStreaming(Session(controller));
    controller.statusHandler = ^(LinkStatus status, double rate, int battery) { [statuses addObject:@(status)]; };
    gStarts = 0;
    return controller;
}

// Whether the controller has a new session that connects at the user's request
static BOOL Reconnecting(StreamController *controller, A2DPSource *old) {
    A2DPSource *session = Session(controller);
    return session && session != old && !session.waitForLink && gStarts == 1;
}

static void TestHandover(void) {
    printf("handover\n");
    NSMutableArray<NSNumber *> *statuses = [NSMutableArray array];
    StreamController *controller = StreamingController(statuses);
    A2DPSource *old = Session(controller);
    EXPECT([controller handToSystemWithReason:@"test call"], @"a streaming session can be handed over");
    old.terminationHandler(SourceExitHandedToSystem);
    EXPECT(controller.status == LinkStatusSystem && !Session(controller) && gStarts == 0 && controller.isRunning,
           @"without Connect it stays handed to macOS (status %ld)", (long)controller.status);
    [controller connectNow];
    EXPECT(Reconnecting(controller, old), @"Connect afterwards starts a session at the user's request");
}

static void TestConnectDuringHandover(void) {
    printf("connect-during-handover\n");
    NSMutableArray<NSNumber *> *statuses = [NSMutableArray array];
    StreamController *controller = StreamingController(statuses);
    A2DPSource *old = Session(controller);
    [controller handToSystemWithReason:@"test call"];
    [controller connectNow];
    EXPECT(Session(controller) == old && gStarts == 0, @"Connect waits for the closing session");
    old.terminationHandler(SourceExitHandedToSystem);
    EXPECT(Reconnecting(controller, old), @"and starts a new one at the user's request when it ended");
    EXPECT(![statuses containsObject:@(LinkStatusSystem)] && controller.status != LinkStatusSystem,
           @"never reported as handed to macOS (%@)", [statuses componentsJoinedByString:@", "]);
    // The request is used up: handed over again, it stays
    A2DPSource *second = Session(controller);
    SetStatusStreaming(second);
    [controller handToSystemWithReason:@"test call"];
    second.terminationHandler(SourceExitHandedToSystem);
    EXPECT(controller.status == LinkStatusSystem && !Session(controller) && gStarts == 1, @"the next handover is not undone by the old Connect");
}

static void TestRefusedHandoverKeepsConnect(void) {
    printf("refused-handover-keeps-connect\n");
    StreamController *controller = StreamingController([NSMutableArray array]);
    A2DPSource *old = Session(controller);
    [controller connectNow];  // Ends the session to start another
    EXPECT(![controller handToSystemWithReason:@"test call"], @"a closing session cannot be handed over");
    old.terminationHandler(SourceExitRetryNow);
    EXPECT(Reconnecting(controller, old), @"and the pending Connect still starts a session at the user's request, not a waiting one");
}

// stop → Connect and start while the session closes → it ends with exitCode
static void TestConnectWhileStopping(BOOL handedOver) {
    printf("connect-while-stopping%s\n", handedOver ? "-after-handover" : "");
    StreamController *controller = StreamingController([NSMutableArray array]);
    A2DPSource *old = Session(controller);
    if (handedOver) [controller handToSystemWithReason:@"test call"];
    __block int first = 0, second = 0, late = 0;
    [controller stopWithCompletion:^{ first++; }];
    [controller connectNow];
    [controller start];
    [controller stopWithCompletion:^{ second++; }];
    [controller connectNow];
    EXPECT(Session(controller) == old && gStarts == 0 && !controller.isRunning, @"Connect and start do not replace the closing session");
    EXPECT(first == 0 && second == 0, @"no completion before the session ended");
    old.terminationHandler(handedOver ? SourceExitHandedToSystem : 0);
    EXPECT(first == 1 && second == 1, @"every completion called once (%d, %d)", first, second);
    EXPECT(!Session(controller) && !controller.isRunning && controller.status == LinkStatusStopped && gStarts == 0,
           @"stopped, and not started again on its own (status %ld)", (long)controller.status);
    [controller stopWithCompletion:^{ late++; }];
    EXPECT(late == 1, @"a stop when already stopped completes at once");
    [controller connectNow];
    EXPECT(Reconnecting(controller, old) && controller.isRunning, @"Connect after the stop starts again");
}

// Switching off, quitting: macOS is asked to connect the headphones again, unless they are taken over again right away
static void TestStopHandsBack(BOOL handBack) {
    printf("stop-%s\n", handBack ? "hands-back" : "without-handing-back");
    StreamController *controller = StreamingController([NSMutableArray array]);
    A2DPSource *session = Session(controller);
    __block int stopped = 0;
    [controller stopAfterCommands:@[] handBack:handBack completion:^{ stopped++; }];
    BOOL handed = *(BOOL *)IvarAddress(session, "_handToSystem");
    int exitCode = *(int *)IvarAddress(session, "_exitCode");
    EXPECT(handed == handBack && exitCode == (handBack ? SourceExitHandedToSystem : 0), @"handed to macOS: %d (exit code %d)", handed, exitCode);
    session.terminationHandler(exitCode);
    EXPECT(stopped == 1 && controller.status == LinkStatusStopped && !Session(controller) && gStarts == 0, @"then stopped (status %ld)", (long)controller.status);
}

// Headphones Blue Bloom never took over are left alone
static void TestStopBeforeTakeover(void) {
    printf("stop-before-takeover\n");
    StreamController *controller = StreamingController([NSMutableArray array]);
    A2DPSource *session = Session(controller);
    ((SourceTakeover *)IvarAddress(session, "_takeover"))->method = SourceTakeoverNone;
    [controller stopAfterCommands:@[] handBack:YES completion:nil];
    EXPECT(!*(BOOL *)IvarAddress(session, "_handToSystem"), @"not handed over");
    session.terminationHandler(0);
    EXPECT(controller.status == LinkStatusStopped && !Session(controller), @"stopped");
}

static void TestConnectFromStopCompletion(void) {
    printf("connect-from-stop-completion\n");
    StreamController *controller = StreamingController([NSMutableArray array]);
    A2DPSource *old = Session(controller);
    [controller stopWithCompletion:^{ [controller connectNow]; }];
    old.terminationHandler(0);
    EXPECT(Reconnecting(controller, old) && controller.isRunning, @"Connect from the completion starts a new session");
}

static void TestOffersHandsfree(void) {
    printf("offers-handsfree\n");
    StreamController *controller = [[StreamController alloc] initWithDevice:(IOBluetoothDevice *)[FakeDevice new] virtualDevice:YES];
    EXPECT(!controller.offersHandsfree, @"NO without a session");
    [controller connectNow];
    A2DPSource *session = Session(controller);
    EXPECT(!controller.offersHandsfree, @"NO with an empty SDP cache and nothing known yet");
    FakeSession *bluetoothd = [FakeSession new];
    [(NSMutableArray *)object_getIvar(session, RequiredIvar(session, "_raceSessions")) addObject:bluetoothd];
    object_setIvar(session, RequiredIvar(session, "_address"), @"aa:bb:cc:dd:ee:01");
    bluetoothd.channel = 12;
    EXPECT(!controller.offersHandsfree && bluetoothd.lookups == 0, @"bluetoothd is not asked before its session is ready");
    bluetoothd.ready = YES;
    EXPECT(controller.offersHandsfree, @"YES when bluetoothd lists the service, with an empty SDP cache");
    bluetoothd.channel = 0;
    EXPECT(!controller.offersHandsfree, @"NO when bluetoothd does not list it");
    *(uint8_t *)IvarAddress(session, "_handsfreeChannel") = 10;
    NSUInteger lookups = bluetoothd.lookups;
    EXPECT(controller.offersHandsfree && bluetoothd.lookups == lookups, @"YES from the session's own channel, without asking");
}

int main(void) {
    @autoreleasepool {
        BOOL verbose = getenv("CONTROLLER_TEST_VERBOSE") != NULL;
        BBLogSetSink(^(NSString *line) { if (verbose) printf("    %s\n", line.UTF8String); });
        method_setImplementation(class_getInstanceMethod(A2DPSource.class, @selector(start)), (IMP)FakeStart);
        TestHandover();
        TestConnectDuringHandover();
        TestRefusedHandoverKeepsConnect();
        TestConnectWhileStopping(NO);
        TestConnectWhileStopping(YES);
        TestStopHandsBack(YES);
        TestStopHandsBack(NO);
        TestStopBeforeTakeover();
        TestConnectFromStopCompletion();
        TestOffersHandsfree();
        printf("%s: %d failure%s\n", gFailures ? "FAILED" : "ALL PASSED", gFailures, gFailures == 1 ? "" : "s");
        return gFailures ? 1 : 0;
    }
}
