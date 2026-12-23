// AVDTP signaling test, without headphones: Engine/AVDTPSignaling (cutting signals out of the stream, telling responses from the
// peer's commands, the AVDTP version from SDP), then capability discovery of a real A2DPSource against a scripted peer on a
// socketpair, replaying the Ruark MR1 (AVDTP 1.2), which refuses GET_ALL_CAPABILITIES with signal ID 0 (GitHub issue #19).
// Then the reason a round ends with when no signaling channel was grabbed in time: from the link coming up, or from giving up
// a fake signaling channel (issue #19, the MR1 again), on a source whose round state is set directly.
// The source is never started, so nothing reaches bluetoothd.
// bazel test //tools/codectest:avdtp_signaling; exit code is 0 when everything passes.

#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <objc/runtime.h>
#include <sys/socket.h>

#import "A2DPCodec.h"
#import "A2DPProtocol.h"
#import "A2DPSource.h"
#import "AVDTPSignaling.h"
#import "BBLog.h"
#import "ClassicXPC.h"
#import "HandsfreeGateway.h"

static int gFailures;

#define EXPECT(condition, ...) do { BOOL ok_ = (condition); gFailures += !ok_; \
    printf("  [%s] %s\n", ok_ ? "PASS" : "FAIL", [NSString stringWithFormat:__VA_ARGS__].UTF8String); } while (0)

static NSData *Bytes(NSString *hex) {
    NSMutableData *data = [NSMutableData data];
    for (NSString *part in [hex componentsSeparatedByString:@" "]) {
        uint8_t byte = (uint8_t)strtoul(part.UTF8String, NULL, 16);
        [data appendBytes:&byte length:1];
    }
    return data;
}

static NSString *Hex(NSData *data) {
    return BBHex(data.bytes, data.length);
}

#pragma mark Cutting signals out of the stream

// The signals in one read, as A2DPSource cuts them
static NSArray<NSString *> *Split(NSString *hex) {
    NSData *data = Bytes(hex);
    NSMutableArray<NSString *> *signals = [NSMutableArray array];
    for (size_t offset = 0; offset < data.length;) {
        const uint8_t *bytes = (const uint8_t *)data.bytes + offset;
        size_t length = AVDTPMessageLength(bytes, data.length - offset);
        if (length == 0) break;
        [signals addObject:BBHex(bytes, length)];
        offset += length;
    }
    return signals;
}

static void ExpectSplit(NSString *hex, NSArray<NSString *> *expected) {
    NSArray<NSString *> *signals = Split(hex);
    EXPECT([signals isEqualToArray:expected], @"%@ → %@", hex, [signals componentsJoinedByString:@" | "]);
}

static void TestMessageLength(void) {
    printf("message length\n");
    ExpectSplit(@"10 00 13 00 01", @[@"10 00", @"13 00 01"]);
    ExpectSplit(@"10 00 10 01", @[@"10 00", @"10 01"]);
    ExpectSplit(@"10 01 20 02 04", @[@"10 01", @"20 02 04"]);
    ExpectSplit(@"10 0C 14 20 0D 04 00 64 30 06 04", @[@"10 0C 14", @"20 0D 04 00 64", @"30 06 04"]);
    ExpectSplit(@"11 00 13 0C 19 23 03 07 31 33 07 04 31", @[@"11 00", @"13 0C 19", @"23 03 07 31", @"33 07 04 31"]);
    ExpectSplit(@"12 03 22 06 32 07", @[@"12 03", @"22 06", @"32 07"]);
    // Of variable length: to the end
    ExpectSplit(@"40 03 04 04 01 00 07 06 00 00 21 15 02 35", @[@"40 03 04 04 01 00 07 06 00 00 21 15 02 35"]);
    ExpectSplit(@"02 01 14 08 04 08", @[@"02 01 14 08 04 08"]);
    // Cut short, and fragments
    ExpectSplit(@"10", @[@"10"]);
    ExpectSplit(@"13 0C", @[@"13 0C"]);
    ExpectSplit(@"16 02 0C 01 00", @[@"16 02 0C 01 00"]);
}

#pragma mark Telling responses from commands

static NSString *KindName(AVDTPSignalKind kind) {
    switch (kind) {
        case AVDTPSignalKindCommand: return @"command";
        case AVDTPSignalKindAccept: return @"accept";
        case AVDTPSignalKindReject: return @"reject";
        case AVDTPSignalKindGeneralReject: return @"general reject";
        case AVDTPSignalKindMalformedGetAllCapabilitiesReject: return @"malformed GET_ALL_CAPABILITIES reject";
        case AVDTPSignalKindUnmatchedResponse: return @"unmatched response";
    }
    return @"?";
}

// pendingSignal 0: nothing pending (the label then is one left over from the last command)
static void ExpectKind(NSString *hex, uint8_t pendingSignal, uint8_t pendingLabel, AVDTPSignalKind expected, NSString *what) {
    NSData *data = Bytes(hex);
    const uint8_t *bytes = data.bytes;
    AVDTPSignalKind kind = AVDTPClassifySignal(bytes[0] & 0x03, bytes[0] >> 4, bytes[1] & 0x3F, pendingSignal != 0, pendingLabel,
                                               pendingSignal ?: kSigGetAllCapabilities);
    EXPECT(kind == expected, @"%@: %@ → %@", what, hex, KindName(kind));
}

static void TestClassification(void) {
    printf("classification\n");
    const AVDTPSignalKind malformed = AVDTPSignalKindMalformedGetAllCapabilitiesReject;
    ExpectKind(@"10 00", kSigGetAllCapabilities, 1, malformed, @"MR1, GET_ALL_CAPABILITIES pending");
    ExpectKind(@"13 00 01", kSigGetCapabilities, 2, AVDTPSignalKindUnmatchedResponse, @"MR1, late after falling back");
    ExpectKind(@"13 00 01", kSigGetAllCapabilities, 1, malformed, @"GET_ALL_CAPABILITIES pending");
    ExpectKind(@"11 00", kSigGetAllCapabilities, 1, malformed, @"GET_ALL_CAPABILITIES pending");
    ExpectKind(@"11 0C", kSigGetAllCapabilities, 1, AVDTPSignalKindGeneralReject, @"GET_ALL_CAPABILITIES pending");
    ExpectKind(@"13 0C 19", kSigGetAllCapabilities, 1, AVDTPSignalKindReject, @"GET_ALL_CAPABILITIES pending");
    ExpectKind(@"12 0C 01 00", kSigGetAllCapabilities, 1, AVDTPSignalKindAccept, @"GET_ALL_CAPABILITIES pending");
    ExpectKind(@"12 00", kSigGetAllCapabilities, 1, AVDTPSignalKindUnmatchedResponse, @"an accept is never a reject");
    ExpectKind(@"23 00 01", kSigGetAllCapabilities, 1, AVDTPSignalKindUnmatchedResponse, @"another label");
    ExpectKind(@"20 00", kSigGetAllCapabilities, 1, AVDTPSignalKindCommand, @"another label");

    // WH-1000XM4: stray rejects before the real one while OPEN is pending
    ExpectKind(@"53 00 01", kSigOpen, 5, AVDTPSignalKindUnmatchedResponse, @"XM4, OPEN pending");
    ExpectKind(@"53 01 31", kSigOpen, 5, AVDTPSignalKindUnmatchedResponse, @"XM4, OPEN pending");
    ExpectKind(@"53 0C 31", kSigOpen, 5, AVDTPSignalKindUnmatchedResponse, @"XM4, OPEN pending");
    ExpectKind(@"53 06 31", kSigOpen, 5, AVDTPSignalKindReject, @"XM4, OPEN pending");
    ExpectKind(@"52 06", kSigOpen, 5, AVDTPSignalKindAccept, @"XM4, OPEN pending");
    ExpectKind(@"51 00", kSigOpen, 5, AVDTPSignalKindGeneralReject, @"a general reject only needs the label");
    ExpectKind(@"50 00", kSigOpen, 5, AVDTPSignalKindCommand, @"signal ID 0 with OPEN pending");

    // The peer's commands, numbered independently of ours
    ExpectKind(@"10 01", kSigGetAllCapabilities, 1, AVDTPSignalKindCommand, @"DISCOVER with our label");
    ExpectKind(@"10 0C 04", kSigGetAllCapabilities, 1, AVDTPSignalKindCommand, @"GET_ALL_CAPABILITIES with our label");
    ExpectKind(@"10 00", 0, 1, AVDTPSignalKindCommand, @"nothing pending");
    ExpectKind(@"13 00 01", 0, 1, AVDTPSignalKindUnmatchedResponse, @"nothing pending");
}

#pragma mark AVDTP version from SDP

static NSDictionary *Unsigned(NSUInteger value, NSUInteger size) {
    return @{@"DataElementType": @1, @"DataElementSize": @(size), @"DataElementValue": @(value)};
}

static NSArray *ProtocolList(id avdtpParameter) {
    return @[@[Bytes(@"01 00"), Unsigned(kAVDTPPSM, 2)], @[Bytes(@"00 19"), avdtpParameter]];
}

static uint16_t VersionIn(id list) {
    return AVDTPVersionFromProtocolDescriptorList([IOBluetoothSDPDataElement withElementValue:list]);
}

// A record as macOS caches it: attribute ID → data element
static IOBluetoothSDPServiceRecord *Record(NSString *serviceClass, id _Nullable protocolList) {
    NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
    attributes[@(kBluetoothSDPAttributeIdentifierServiceClassIDList)] = [IOBluetoothSDPDataElement withElementValue:@[Bytes(serviceClass)]];
    if (protocolList) attributes[@(kBluetoothSDPAttributeIdentifierProtocolDescriptorList)] = [IOBluetoothSDPDataElement withElementValue:protocolList];
    return [IOBluetoothSDPServiceRecord withServiceDictionary:attributes device:nil];
}

@interface FakeDevice : NSObject
@property (nonatomic, copy, nullable) id services;  // The SDP cache
@property (nonatomic, copy) NSString *addressString;  // A2DPSource closes the RFCOMM command links to it on teardown
@end

@implementation FakeDevice
@end

static IOBluetoothDevice *Device(id _Nullable services) {
    FakeDevice *device = [FakeDevice new];
    device.services = services;
    device.addressString = @"aa-bb-cc-dd-ee-01";
    return (IOBluetoothDevice *)device;
}

static void TestVersion(void) {
    printf("AVDTP version\n");
    for (NSNumber *version in @[@0x0100, @0x0102]) {
        EXPECT(AVDTPVersionPrefersGetCapabilities(version.unsignedShortValue), @"0x%04X: GET_CAPABILITIES", version.unsignedShortValue);
    }
    for (NSNumber *version in @[@0x0103, @0x0104, @0x0000]) {
        EXPECT(!AVDTPVersionPrefersGetCapabilities(version.unsignedShortValue), @"0x%04X: GET_ALL_CAPABILITIES", version.unsignedShortValue);
    }

    EXPECT(VersionIn(ProtocolList(Unsigned(0x0102, 2))) == 0x0102, @"1.2 in a protocol descriptor list");
    EXPECT(VersionIn(ProtocolList(Unsigned(0x0103, 2))) == 0x0103, @"1.3 in a protocol descriptor list");
    NSArray *longUUID = @[@[Bytes(@"00 00 00 19 00 00 10 00 80 00 00 80 5F 9B 34 FB"), Unsigned(0x0102, 2)]];
    EXPECT(VersionIn(longUUID) == 0x0102, @"AVDTP as a 128-bit UUID");
    EXPECT(AVDTPVersionFromProtocolDescriptorList(nil) == 0, @"no list");
    EXPECT(AVDTPVersionFromProtocolDescriptorList((IOBluetoothSDPDataElement *)@"text") == 0, @"not a data element");
    EXPECT(VersionIn(@"text") == 0, @"a string instead of the list");
    EXPECT(VersionIn(@[]) == 0, @"an empty list");
    EXPECT(VersionIn(@[@"text", Unsigned(0x0102, 2)]) == 0, @"protocols that are not sequences");
    EXPECT(VersionIn(@[@[], @[Bytes(@"00 19")]]) == 0, @"an empty protocol, AVDTP without a version");
    EXPECT(VersionIn(@[@[Unsigned(0x0019, 2), Unsigned(0x0102, 2)]]) == 0, @"a number instead of the UUID");
    EXPECT(VersionIn(@[@[Bytes(@"01 00"), Unsigned(0x0019, 2)]]) == 0, @"only L2CAP");
    EXPECT(VersionIn(ProtocolList(@"1.2")) == 0, @"a string instead of the version");
    EXPECT(VersionIn(ProtocolList(Bytes(@"01 02"))) == 0, @"a UUID instead of the version");
    EXPECT(VersionIn(ProtocolList(Unsigned(0x10102, 4))) == 0, @"a version beyond 16 bits");

    IOBluetoothSDPServiceRecord *source = Record(@"11 0A", ProtocolList(Unsigned(0x0103, 2)));
    IOBluetoothSDPServiceRecord *sink = Record(@"11 0B", ProtocolList(Unsigned(0x0102, 2)));
    EXPECT(source && sink, @"service records can be built offline");
    EXPECT(AVDTPCachedSinkVersion(Device(@[source, sink])) == 0x0102, @"the Audio Sink record counts, not the Audio Source one");
    EXPECT(AVDTPCachedSinkVersion(Device(@[source])) == 0, @"no Audio Sink record");
    EXPECT(AVDTPCachedSinkVersion(Device(@[Record(@"11 0B", nil)])) == 0, @"an Audio Sink record without protocols");
    EXPECT(AVDTPCachedSinkVersion(Device(@[@"text", sink])) == 0x0102, @"something else among the records");
    EXPECT(AVDTPCachedSinkVersion(Device(@{})) == 0, @"the records are not an array");
    EXPECT(AVDTPCachedSinkVersion(Device(@[])) == 0, @"no records");
    EXPECT(AVDTPCachedSinkVersion(Device(nil)) == 0, @"nothing cached");
    EXPECT(AVDTPCachedSinkVersion(nil) == 0, @"no device");
}

#pragma mark Capability discovery against a scripted peer

@interface A2DPSource (Testing)
- (void)discover;
- (void)signalReceived:(NSData *)data;
@end

static Ivar RequiredIvar(id object, const char *name) {
    Ivar ivar = class_getInstanceVariable([object class], name);
    if (!ivar) {
        fprintf(stderr, "FATAL: %s ivar %s is missing; update this test\n", class_getName([object class]), name);
        exit(2);
    }
    return ivar;
}

// Runs the main run loop until condition, at most seconds
static BOOL WaitFor(double seconds, BOOL (^condition)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!condition() && deadline.timeIntervalSinceNow > 0) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    return condition();
}

// Probes the capabilities of a peer that answers each signal from us with the next step of the script: @[expected signal, what
// it sends back in one write (@"" for nothing)]. Returns the log
static NSString *RunProbe(NSString *name, id _Nullable services, NSArray<NSArray<NSString *> *> *script, NSArray<NSString *> *codecs) {
    printf("%s\n", name.UTF8String);
    int fds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        EXPECT(NO, @"socketpair: errno %d", errno);
        return @"";
    }
    NSMutableString *log = [NSMutableString string];
    BBLogSetSink(^(NSString *line) { [log appendFormat:@"%@\n", line]; });

    A2DPSource *source = [[A2DPSource alloc] initWithDevice:Device(services) mode:SourceModeProbe rate:0 file:nil seconds:0 systemAudio:NO];
    __block int exitCode = -1;
    source.terminationHandler = ^(int code) { exitCode = code; };
    L2CAPSocket *ours = [[L2CAPSocket alloc] initWithFD:fds[0] outMTU:672];
    __weak A2DPSource *weakSource = source;
    ours.packetHandler = ^(NSData *packet) { [weakSource signalReceived:packet]; };
    object_setIvar(source, RequiredIvar(source, "_signal"), ours);

    L2CAPSocket *peer = [[L2CAPSocket alloc] initWithFD:fds[1] outMTU:672];
    NSMutableArray<NSString *> *received = [NSMutableArray array];
    __weak L2CAPSocket *weakPeer = peer;
    peer.packetHandler = ^(NSData *packet) {
        NSUInteger step = received.count;
        [received addObject:Hex(packet)];
        if (step < script.count && script[step][1].length) [weakPeer send:Bytes(script[step][1])];
    };
    [source discover];
    BOOL ended = WaitFor(3, ^BOOL { return exitCode != -1; });
    [peer close];
    BBLogSetSink(nil);

    NSMutableArray<NSString *> *expected = [NSMutableArray array];
    for (NSArray<NSString *> *step in script) [expected addObject:step[0]];
    EXPECT([received isEqualToArray:expected], @"sent: %@", [received componentsJoinedByString:@" | "]);
    NSArray<NSString *> *found = [source.remoteCodecs valueForKey:@"name"] ?: @[];
    EXPECT(ended && exitCode == 0 && [found isEqualToArray:codecs], @"ended with %d, codecs: %@", exitCode, [found componentsJoinedByString:@", "]);
    return log;
}

static void ExpectLogged(NSString *log, NSString *text) {
    EXPECT([log containsString:text], @"logged: %@", text);
}

static void TestDiscovery(void) {
    // From the issue: SEID 5 vendor codec (aptX here), SEID 1 SBC
    NSString *endpoints = @"02 01 14 08 04 08";
    NSString *sbc = @"01 00 07 06 00 00 FF FF 02 35", *aptX = @"01 00 07 09 00 FF 4F 00 00 00 01 00 32";
    NSArray<NSString *> *codecs = @[@"aptX", @"SBC"];
    NSString *(^accept)(NSString *, NSString *) = ^(NSString *header, NSString *capabilities) {
        return [NSString stringWithFormat:@"%@ %@", header, capabilities];
    };

    NSString *log = RunProbe(@"MR1, nothing cached: 10 00, and 13 00 01 late, before the answer to GET_CAPABILITIES", nil, @[
        @[@"00 01", endpoints],
        @[@"10 0C 14", @"10 00"],
        @[@"20 02 14", accept(@"13 00 01 22 02", aptX)],
        @[@"30 02 04", accept(@"32 02", sbc)],
    ], codecs);
    ExpectLogged(log, @"not cached, defaulting to GET_ALL_CAPABILITIES (0x0C)");
    ExpectLogged(log, @"Malformed reject of GET_ALL_CAPABILITIES (0x0C): 10 00 (label 1, message type 0 command, signal ID 0x00), falling back to GET_CAPABILITIES (0x02)");
    ExpectLogged(log, @"Ignoring unmatched response (label 1)");
    ExpectLogged(log, @"SEID 5 raw capabilities (13 B): 01 00 07 09 00 FF 4F 00 00 00 01 00 32");

    RunProbe(@"MR1, nothing cached: 10 00 13 00 01 in one read", nil, @[
        @[@"00 01", endpoints],
        @[@"10 0C 14", @"10 00 13 00 01"],
        @[@"20 02 14", accept(@"22 02", aptX)],
        @[@"30 02 04", accept(@"32 02", sbc)],
    ], codecs);

    log = RunProbe(@"MR1, AVDTP 1.2 cached", @[Record(@"11 0B", ProtocolList(Unsigned(0x0102, 2)))], @[
        @[@"00 01", endpoints],
        @[@"10 02 14", accept(@"12 02", aptX)],
        @[@"20 02 04", accept(@"22 02", sbc)],
    ], codecs);
    ExpectLogged(log, @"0x0102, using GET_CAPABILITIES (0x02)");

    // The peer's own setup while ours waits, with our labels: answered as before, SET_CONFIGURATION with BAD_STATE
    log = RunProbe(@"AVDTP 1.3 cached, the peer sets up a stream meanwhile", @[Record(@"11 0B", ProtocolList(Unsigned(0x0103, 2)))], @[
        @[@"00 01", endpoints],
        @[@"10 0C 14", @"10 01"],
        @[@"12 01 04 00", @"10 03 04 04 01 00 07 06 00 00 21 15 02 35"],
        @[@"13 03 07 31", @"20 00"],
        @[@"21 00", accept(@"12 0C", aptX)],
        @[@"20 0C 04", accept(@"22 0C", sbc)],
    ], codecs);
    ExpectLogged(log, @"0x0103, using GET_ALL_CAPABILITIES (0x0C)");
    ExpectLogged(log, @"Refusing the headphones' SET_CONFIGURATION with BAD_STATE (0x31); our stage: querying capabilities, awaiting the response to GET_ALL_CAPABILITIES (label 1)");
}

#pragma mark The round timeout after a fake signaling channel

@interface A2DPSource (RoundTesting)
- (void)signalTick;
- (void)abandonSignal:(NSString *)reason;
- (void)linkReady:(NSString *)reason;
@end

// Stands in for the session the source asks about the link: the link is up, and closing or cancelling does nothing
@interface FakeRaceSession : NSObject
@end

@implementation FakeRaceSession
- (int64_t)linkStateForAddress:(NSString *)address { return 2; }
- (void)closeChannel:(NSUUID *)device psm:(uint16_t)psm {}
- (void)cancelConnection:(NSUUID *)device {}
- (void)invalidate {}
@end

static void *IvarPointer(id object, const char *name) {
    return (uint8_t *)(__bridge void *)object + ivar_getOffset(RequiredIvar(object, name));
}

// Values of A2DPSource's private SourceState and kRaceRounds
static const NSInteger kStateConnecting = 2, kStateRacing = 3, kStateSignalReady = 4;
static const NSUInteger kLastRound = 4;

// A source in the last round with the link up (nothing paged, nothing passive). Its round then times out on the next
// signalTick: the reason ends the session, and the log is returned
static A2DPSource *RoundSource(NSMutableString *log) {
    BBLogSetSink(^(NSString *line) { [log appendFormat:@"%@\n", line]; });
    A2DPSource *source = [[A2DPSource alloc] initWithDevice:Device(nil) mode:SourceModeProbe rate:0 file:nil seconds:0 systemAudio:NO];
    source.terminationHandler = ^(int code) {};
    object_setIvar(source, RequiredIvar(source, "_raceSessions"), [NSMutableArray arrayWithObject:[FakeRaceSession new]]);
    *(NSUInteger *)IvarPointer(source, "_round") = kLastRound;
    return source;
}

static void TimeOut(A2DPSource *source) {
    *(uint64_t *)IvarPointer(source, "_roundDeadline") = 1;
    [source signalTick];
    BBLogSetSink(nil);
}

static void TestRoundTimeout(void) {
    printf("Round timeout: from the link coming up, or from giving up a fake signaling channel\n");
    NSString *fromLink = @"not grabbed within 6 s after the link came up";
    NSString *fromFake = @"not grabbed within 6 s after giving up a fake signaling channel";

    NSMutableString *log = [NSMutableString string];
    A2DPSource *source = RoundSource(log);
    *(NSInteger *)IvarPointer(source, "_state") = kStateConnecting;
    [source linkReady:@"test"];
    TimeOut(source);
    EXPECT([log containsString:fromLink] && ![log containsString:fromFake], @"the link came up and nothing was grabbed: %@", fromLink);

    log = [NSMutableString string];
    source = RoundSource(log);
    *(NSInteger *)IvarPointer(source, "_state") = kStateSignalReady;
    [source abandonSignal:@"no response to DISCOVER within 1.5 s"];
    BOOL retrying = *(BOOL *)IvarPointer(source, "_retryingAfterFakeSignal");
    BOOL racing = *(NSInteger *)IvarPointer(source, "_state") == kStateRacing;
    TimeOut(source);
    EXPECT(retrying && racing && [log containsString:@"Gave up a fake signaling channel (no response to DISCOVER within 1.5 s), requesting another on the same link (1/1)"] &&
           [log containsString:fromFake] && ![log containsString:fromLink],
           @"a fake signaling channel was given up and the retry on the same link timed out: %@", fromFake);
    EXPECT(!*(BOOL *)IvarPointer(source, "_retryingAfterFakeSignal"), @"cleared when the session stops");

    log = [NSMutableString string];
    source = RoundSource(log);
    *(NSInteger *)IvarPointer(source, "_state") = kStateSignalReady;
    [source abandonSignal:@"channel closed before DISCOVER"];
    *(NSInteger *)IvarPointer(source, "_state") = kStateConnecting;
    [source linkReady:@"test"];
    BOOL cleared = !*(BOOL *)IvarPointer(source, "_retryingAfterFakeSignal");
    TimeOut(source);
    EXPECT(cleared && [log containsString:fromLink] && ![log containsString:fromFake],
           @"a link coming up afterwards starts the time again from the link: %@", fromLink);
}

#pragma mark Security regression tests

static void TestFragmentLimits(void) {
    printf("AVDTP fragment limits\n");
    NSMutableString *log = [NSMutableString string];
    BBLogSetSink(^(NSString *line) { [log appendFormat:@"%@\n", line]; });
    A2DPSource *source = [[A2DPSource alloc] initWithDevice:Device(nil) mode:SourceModeProbe rate:0 file:nil seconds:0 systemAudio:NO];

    // NOSP < 2 must be discarded
    uint8_t badStart[] = { (uint8_t)(1 << 4 | kPktStart << 2 | kMsgAccept), 1, kSigDiscover, 0x04, 0x08 };
    [source signalReceived:[NSData dataWithBytes:badStart length:sizeof(badStart)]];
    EXPECT(object_getIvar(source, RequiredIvar(source, "_fragment")) == nil, @"NOSP=1 fragment start discarded");

    // Mismatched label on continue must discard fragment
    uint8_t startOk[] = { (uint8_t)(2 << 4 | kPktStart << 2 | kMsgAccept), 3, kSigDiscover, 0x04, 0x08 };
    [source signalReceived:[NSData dataWithBytes:startOk length:sizeof(startOk)]];
    EXPECT(object_getIvar(source, RequiredIvar(source, "_fragment")) != nil, @"valid fragment start accepted");
    uint8_t wrongLabel[] = { (uint8_t)(3 << 4 | kPktContinue << 2 | kMsgAccept), 0x08, 0x08 };
    [source signalReceived:[NSData dataWithBytes:wrongLabel length:sizeof(wrongLabel)]];
    EXPECT(object_getIvar(source, RequiredIvar(source, "_fragment")) == nil, @"mismatched fragment label discarded");

    // Oversized fragment (> 8192 bytes) must be discarded cleanly
    uint8_t bigStart[2003];
    bigStart[0] = (uint8_t)(4 << 4 | kPktStart << 2 | kMsgAccept);
    bigStart[1] = 10;
    bigStart[2] = kSigDiscover;
    memset(bigStart + 3, 0xAA, 2000);
    [source signalReceived:[NSData dataWithBytes:bigStart length:sizeof(bigStart)]];
    uint8_t bigCont[2001];
    bigCont[0] = (uint8_t)(4 << 4 | kPktContinue << 2 | kMsgAccept);
    memset(bigCont + 1, 0xBB, 2000);
    for (int i = 0; i < 4; i++) [source signalReceived:[NSData dataWithBytes:bigCont length:sizeof(bigCont)]];
    EXPECT(object_getIvar(source, RequiredIvar(source, "_fragment")) == nil, @"oversized AVDTP fragment (>8192 B) discarded");
    BBLogSetSink(nil);
}

static void TestDiscoverEndpointCapAndIteration(void) {
    printf("DISCOVER endpoint cap and iterative capability query\n");
    int fds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        EXPECT(NO, @"socketpair: errno %d", errno);
        return;
    }
    NSMutableString *log = [NSMutableString string];
    BBLogSetSink(^(NSString *line) { [log appendFormat:@"%@\n", line]; });

    A2DPSource *source = [[A2DPSource alloc] initWithDevice:Device(nil) mode:SourceModeProbe rate:0 file:nil seconds:0 systemAudio:NO];
    __block int exitCode = -1;
    source.terminationHandler = ^(int code) { exitCode = code; };
    L2CAPSocket *ours = [[L2CAPSocket alloc] initWithFD:fds[0] outMTU:672];
    __weak A2DPSource *weakSource = source;
    ours.packetHandler = ^(NSData *packet) { [weakSource signalReceived:packet]; };
    object_setIvar(source, RequiredIvar(source, "_signal"), ours);

    // Build a DISCOVER response with 200 non-sink entries (including invalid SEIDs 0/63 and duplicates)
    NSMutableData *discoverReply = [NSMutableData data];
    uint8_t hdr[] = { (uint8_t)(0 << 4 | kPktSingle << 2 | kMsgAccept), kSigDiscover };
    [discoverReply appendBytes:hdr length:sizeof(hdr)];
    for (int i = 0; i < 200; i++) {
        uint8_t seid = (uint8_t)(i % 64);
        uint8_t entry[2] = { (uint8_t)(seid << 2), (uint8_t)(kMediaAudio << 4 | kSepSource << 3) };
        [discoverReply appendBytes:entry length:2];
    }

    L2CAPSocket *peer = [[L2CAPSocket alloc] initWithFD:fds[1] outMTU:672];
    __weak L2CAPSocket *weakPeer = peer;
    peer.packetHandler = ^(NSData *packet) {
        [weakPeer send:discoverReply];
    };
    [source discover];
    BOOL ended = WaitFor(3, ^BOOL { return exitCode != -1; });
    [peer close];
    BBLogSetSink(nil);

    NSArray *endpoints = object_getIvar(source, RequiredIvar(source, "_endpoints"));
    EXPECT(ended && endpoints.count <= 62, @"DISCOVER capped at %lu endpoints (<= 62) and finished without stack overflow", (unsigned long)endpoints.count);
}

static void TestCodecMTUGuards(void) {
    printf("Codec minimum MTU guards\n");
    CodecOptions *options = [CodecOptions new];
    options.aacVBR = NO;

    A2DPCodec *aptxHD = [A2DPCodec codecWithID:CodecIDAptXHD];
    CodecConfiguration *aptxCfg = [aptxHD configurationForCapability:aptxHD.fullCapabilityElement sampleRate:48000 options:options];
    EXPECT(aptxHD != nil && aptxCfg != nil, @"aptX HD configuration built");
    for (NSNumber *mtu in @[@0, @8, @12]) {
        NSString *err = nil;
        id<A2DPEncoder> enc = [aptxHD encoderForConfiguration:aptxCfg outMTU:mtu.unsignedShortValue options:options error:&err];
        EXPECT(enc == nil && err != nil, @"aptX HD rejects outMTU=%u (%@)", mtu.unsignedShortValue, err);
    }

    A2DPCodec *aac = [A2DPCodec codecWithID:CodecIDAAC];
    CodecConfiguration *aacCfg = [aac configurationForCapability:aac.fullCapabilityElement sampleRate:48000 options:options];
    EXPECT(aac != nil && aacCfg != nil, @"AAC CBR configuration built");
    for (NSNumber *mtu in @[@0, @8, @12]) {
        NSString *err = nil;
        id<A2DPEncoder> enc = [aac encoderForConfiguration:aacCfg outMTU:mtu.unsignedShortValue options:options error:&err];
        EXPECT(enc == nil && err != nil, @"AAC CBR rejects outMTU=%u (%@)", mtu.unsignedShortValue, err);
    }
}

static void TestHandsfreeLimits(void) {
    printf("HandsfreeGateway AT line bounds and overflow safety\n");
    // 1. Signed overflow safety on AT+IPHONEACCEV=1,1,2147483647
    int fds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        EXPECT(NO, @"socketpair: errno %d", errno);
        return;
    }
    HandsfreeGateway *gw = [[HandsfreeGateway alloc] initWithSocket:[[L2CAPSocket alloc] initWithFD:fds[0] outMTU:128]];
    __block int reportedBattery = -1;
    gw.batteryHandler = ^(int percent) { reportedBattery = percent; };
    L2CAPSocket *peer = [[L2CAPSocket alloc] initWithFD:fds[1] outMTU:128];
    [peer send:[@"AT+IPHONEACCEV=1,1,2147483647\r" dataUsingEncoding:NSASCIIStringEncoding]];
    BOOL gotBattery = WaitFor(2, ^BOOL { return reportedBattery >= 0; });
    EXPECT(gotBattery && reportedBattery == 100, @"AT+IPHONEACCEV overflow clamped safely to %d%%", reportedBattery);
    [peer close];
    [gw close];

    // 2. Oversized AT line (> 4096 bytes without \r) closes the channel
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        EXPECT(NO, @"socketpair: errno %d", errno);
        return;
    }
    gw = [[HandsfreeGateway alloc] initWithSocket:[[L2CAPSocket alloc] initWithFD:fds[0] outMTU:128]];
    __block BOOL closed = NO;
    gw.closedHandler = ^{ closed = YES; };
    peer = [[L2CAPSocket alloc] initWithFD:fds[1] outMTU:128];
    NSMutableData *junk = [NSMutableData dataWithLength:5000];
    memset(junk.mutableBytes, 'A', junk.length);
    [peer send:junk];
    BOOL didClose = WaitFor(2, ^BOOL { return closed; });
    EXPECT(didClose, @"oversized HFP AT line (>4096 B without CR) closes channel");
    [peer close];
    [gw close];
}

int main(void) {
    @autoreleasepool {
        TestMessageLength();
        TestClassification();
        TestVersion();
        TestDiscovery();
        TestRoundTimeout();
        TestFragmentLimits();
        TestDiscoverEndpointCapAndIteration();
        TestCodecMTUGuards();
        TestHandsfreeLimits();
        printf("%s (%d failed)\n", gFailures ? "FAIL" : "PASS", gFailures);
        return gFailures ? 1 : 0;
    }
}
