// RFCOMM result 913 recovery test, without headphones. Three parts:
// 1. SDP (Engine/SDPLookup): the ServiceSearchAttributeRequest bytes, the attribute parser on well-formed, truncated, damaged and
//    random bytes, and the client against a fake SDP server on the other end of a socketpair: one part, two and three parts
//    with continuation state echoed back (Focal Bathys answers in two), 128-bit UUIDs, no record, error answers, endless
//    continuation, too much data, no answer, the server closing; the socket closed every time.
// 2. HeadsetCommandRunner on result 913 for a channel found by service: one SDP query over the air, the new channel tried once
//    (2 → 1, the rest of the batch on it, the controls' queue not given up), and no loop when SDP fails or names the same
//    channel; not for channels named by number. Against fake headphones made of socketpairs.
// 3. HeadsetCommandSender keeping one channel for several batches and closing it when idle, closeConnectionsToAddress: (0 ms
//    when nothing is open, after bluetoothd's confirmation when something is, after an unanswered open request settles,
//    batches refused meanwhile), StreamController waiting for it before a session starts and before a stop completes, and the
//    controls made ready without their onConnect reads during a call.
// bazel test //tools/codectest:sdp_refresh or bazel run //tools/codectest:sdp_refresh; exit code is 0 when everything passes.

#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <objc/runtime.h>
#import <fcntl.h>
#import <sys/socket.h>
#import <unistd.h>
#import "A2DPSource.h"
#import "ClassicXPC.h"
#import "HeadsetCommands.h"
#import "HeadsetControls.h"
#import "SDPLookup.h"
#import "StreamController.h"

static int gFailures;

static void Check(BOOL ok, NSString *what) {
    printf("  %s %s\n", ok ? "ok  " : "FAIL", what.UTF8String);
    if (!ok) gFailures++;
}

static void Spin(double seconds) {
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static BOOL SpinUntil(double limit, BOOL (^done)(void)) {
    NSDate *start = [NSDate date];
    while (!done() && -start.timeIntervalSinceNow < limit) Spin(0.002);
    return done();
}

static NSData *Hex(NSString *text) {
    return [HeadsetCommand dataFromHex:text] ?: [NSData data];
}

static NSString *HexOf(NSData *data) {
    return data ? [HeadsetCommand hexFromData:data] : @"(nil)";
}

@interface HeadsetCommandSender (Testing)
+ (void)setTransportFactoryForTesting:(nullable id<HeadsetCommandTransport> _Nullable (^)(NSString *address))factory;
+ (void)setBatchBudgetForTesting:(double)seconds;
@end

#pragma mark SDP data

// A data element sequence around bytes (one-byte length)
static NSData *Sequence(NSData *contents) {
    NSMutableData *data = [NSMutableData data];
    uint8_t header[2] = {0x35, (uint8_t)contents.length};
    [data appendBytes:header length:2];
    [data appendData:contents];
    return data;
}

static NSData *Join(NSArray<NSData *> *parts) {
    NSMutableData *data = [NSMutableData data];
    for (NSData *part in parts) [data appendData:part];
    return data;
}

// The ProtocolDescriptorList of an RFCOMM service on channel: {{L2CAP}, {RFCOMM, channel}}
static NSData *ProtocolList(uint8_t channel) {
    uint8_t rfcomm[5] = {0x19, 0x00, 0x03, 0x08, channel};
    return Sequence(Join(@[Sequence(Hex(@"19 01 00")), Sequence([NSData dataWithBytes:rfcomm length:5])]));
}

// One service record as a ServiceSearchAttributeRequest for attribute 0x0004 returns it
static NSData *Record(uint8_t channel) {
    return Sequence(Join(@[Hex(@"09 00 04"), ProtocolList(channel)]));
}

static NSData *Lists(NSArray<NSData *> *records) {
    return Sequence(Join(records));
}

// A ServiceSearchAttributeResponse carrying part of the attribute lists and a continuation state (its length byte and bytes)
static NSData *Response(uint16_t transaction, NSData *part, NSData *continuation) {
    NSData *state = continuation.length ? continuation : Hex(@"00");
    NSMutableData *pdu = [NSMutableData data];
    size_t parameters = 2 + part.length + state.length;
    uint8_t header[7] = {0x07, (uint8_t)(transaction >> 8), (uint8_t)transaction, (uint8_t)(parameters >> 8), (uint8_t)parameters,
                         (uint8_t)(part.length >> 8), (uint8_t)part.length};
    [pdu appendBytes:header length:7];
    [pdu appendData:part];
    [pdu appendData:state];
    return pdu;
}

static uint16_t TransactionOf(NSData *request) {
    const uint8_t *bytes = request.bytes;
    return request.length >= 3 ? (uint16_t)(bytes[1] << 8 | bytes[2]) : 0;
}

// The continuation state at the end of a request (length byte and bytes)
static NSData *ContinuationOf(NSData *request) {
    if (request.length < 6) return nil;
    const uint8_t *bytes = request.bytes;
    // Fixed part for a 16-bit UUID: header 5 + pattern 5 + max 2 + attributes 5; for 128 bits the pattern is 19
    size_t fixed = 5 + (bytes[7] == 0x19 ? 5 : 19) + 2 + 5;
    return request.length > fixed ? [request subdataWithRange:NSMakeRange(fixed, request.length - fixed)] : nil;
}

#pragma mark Fake SDP server

// The other end of a socketpair: reads requests (split by their parameter length), answers as respond says (nil: nothing)
@interface SDPServer : NSObject
- (instancetype)initWithFD:(int)fd;
@property (nonatomic, copy) NSData * (^respond)(NSData *request, NSUInteger index);
@property (nonatomic, strong) NSMutableArray<NSData *> *requests;
@property (nonatomic) BOOL sawEOF;
- (void)closeNow;
@end

@implementation SDPServer {
    int _fd;
    dispatch_source_t _source;
    NSMutableData *_received;
}

- (instancetype)initWithFD:(int)fd {
    if ((self = [super init])) {
        _fd = fd;
        _requests = [NSMutableArray array];
        _received = [NSMutableData data];
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
        _source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, dispatch_get_main_queue());
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(_source, ^{ [weakSelf readAvailable]; });
        dispatch_source_set_cancel_handler(_source, ^{ close(fd); });
        dispatch_resume(_source);
    }
    return self;
}

- (void)readAvailable {
    uint8_t buffer[4096];
    for (;;) {
        ssize_t count = recv(_fd, buffer, sizeof(buffer), 0);
        if (count > 0) {
            [_received appendBytes:buffer length:(NSUInteger)count];
            continue;
        }
        if (count == 0) {
            _sawEOF = YES;
            [self closeNow];
            return;
        }
        break;
    }
    while (_received.length >= 5) {
        const uint8_t *bytes = _received.bytes;
        size_t length = 5 + ((size_t)bytes[3] << 8 | bytes[4]);
        if (_received.length < length) break;
        NSData *request = [_received subdataWithRange:NSMakeRange(0, length)];
        [_received replaceBytesInRange:NSMakeRange(0, length) withBytes:NULL length:0];
        [_requests addObject:request];
        NSData *answer = _respond ? _respond(request, _requests.count - 1) : nil;
        if (answer.length && _fd >= 0) send(_fd, answer.bytes, answer.length, 0);
    }
}

- (void)closeNow {
    if (_source) dispatch_source_cancel(_source);
    _source = nil;
    _fd = -1;
}

- (void)dealloc {
    [self closeNow];
}

@end

// One query against a fake server; the result and the server
@interface SDPOutcome : NSObject
@property (nonatomic) BOOL done;
@property (nonatomic, strong) NSArray<NSNumber *> *channels;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic) double seconds;
@property (nonatomic, strong) SDPServer *server;
@property (nonatomic) NSUInteger rounds;
@end

@implementation SDPOutcome
@end

static SDPOutcome *Query(NSData *uuid, double timeout, NSData * (^respond)(NSData *request, NSUInteger index), void (^during)(SDPServer *server)) {
    SDPOutcome *outcome = [SDPOutcome new];
    int fds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) return outcome;
    outcome.server = [[SDPServer alloc] initWithFD:fds[1]];
    outcome.server.respond = respond;
    L2CAPSocket *socket = [[L2CAPSocket alloc] initWithFD:fds[0] outMTU:672];
    SDPChannelQuery *query = [[SDPChannelQuery alloc] initWithSocket:socket serviceUUID:uuid timeout:timeout];
    NSDate *start = [NSDate date];
    [query startWithCompletion:^(NSArray<NSNumber *> *channels, NSString *detail) {
        outcome.done = YES;
        outcome.channels = channels;
        outcome.detail = detail;
        outcome.seconds = -start.timeIntervalSinceNow;
    }];
    if (during) during(outcome.server);
    SpinUntil(timeout + 1, ^BOOL { return outcome.done; });
    outcome.rounds = query.rounds;
    // The query closed its end: the server sees EOF
    SpinUntil(0.5, ^BOOL { return outcome.server.sawEOF; });
    return outcome;
}

// Answers the attribute lists in parts, each continuation state as given, checking each request echoes the last one
static NSData * (^PartsResponder(NSData *lists, NSArray<NSNumber *> *cuts, NSArray<NSData *> *states, BOOL *echoed))(NSData *, NSUInteger) {
    return ^NSData *(NSData *request, NSUInteger index) {
        if (index > cuts.count) return nil;
        NSUInteger from = index == 0 ? 0 : cuts[index - 1].unsignedIntegerValue;
        NSUInteger to = index < cuts.count ? cuts[index].unsignedIntegerValue : lists.length;
        NSData *expected = index == 0 ? Hex(@"00") : states[index - 1];
        if (![ContinuationOf(request) isEqualToData:expected]) *echoed = NO;
        NSData *state = index < cuts.count ? states[index] : nil;
        return Response(TransactionOf(request), [lists subdataWithRange:NSMakeRange(from, to - from)], state);
    };
}

static void TestSDPBytes(void) {
    printf("SDP request and attribute bytes\n");
    Check([[SDPLookupBytes serviceUUIDFromText:nil] isEqualToData:Hex(@"11 01")] &&
          [[SDPLookupBytes serviceUUIDFromText:@"1101"] isEqualToData:Hex(@"11 01")] &&
          [[SDPLookupBytes serviceUUIDFromText:@"0000FE2C-0000-1000-8000-00805F9B34FB"] isEqualToData:Hex(@"00 00 FE 2C 00 00 10 00 80 00 00 80 5F 9B 34 FB")] &&
          ![SDPLookupBytes serviceUUIDFromText:@"11G1"] && ![SDPLookupBytes serviceUUIDFromText:@"110"] && ![SDPLookupBytes serviceUUIDFromText:@"not-a-uuid"] &&
          ![SDPLookupBytes serviceUUIDFromText:@" 110"] && ![SDPLookupBytes serviceUUIDFromText:@"0x11"] && ![SDPLookupBytes serviceUUIDFromText:@"+110"] &&
          [[SDPLookupBytes serviceUUIDFromText:@"fe2c"] isEqualToData:Hex(@"FE 2C")],
        @"service UUIDs: the Serial Port service by default, 16 bits as 2 bytes, 128 bits as 16, anything else refused");
    NSData *request = [SDPLookupBytes serviceSearchAttributeRequestWithTransaction:0x0102 serviceUUID:Hex(@"11 01") maxBytes:0x0200 continuation:nil];
    Check([request isEqualToData:Hex(@"06 01 02 00 0D 35 03 19 11 01 02 00 35 03 09 00 04 00")],
        [NSString stringWithFormat:@"ServiceSearchAttributeRequest for 0x1101, attribute 0x0004: %@", HexOf(request)]);
    NSData *later = [SDPLookupBytes serviceSearchAttributeRequestWithTransaction:0x0103 serviceUUID:Hex(@"11 01") maxBytes:0x0200 continuation:Hex(@"02 AB CD")];
    Check([later isEqualToData:Hex(@"06 01 03 00 0F 35 03 19 11 01 02 00 35 03 09 00 04 02 AB CD")], @"the continuation state goes back as the server gave it");
    NSData *wide = [SDPLookupBytes serviceSearchAttributeRequestWithTransaction:1 serviceUUID:Hex(@"00 00 FE 2C 00 00 10 00 80 00 00 80 5F 9B 34 FB")
                                                                      maxBytes:0x0200 continuation:nil];
    Check([wide isEqualToData:Hex(@"06 00 01 00 1B 35 11 1C 00 00 FE 2C 00 00 10 00 80 00 00 80 5F 9B 34 FB 02 00 35 03 09 00 04 00")],
        @"a 128-bit UUID goes as a UUID128 element");
    NSMutableData *seventeen = [Hex(@"11") mutableCopy];
    [seventeen appendData:[NSMutableData dataWithLength:17]];
    Check(![SDPLookupBytes serviceSearchAttributeRequestWithTransaction:1 serviceUUID:Hex(@"11 01") maxBytes:1 continuation:seventeen] &&
          ![SDPLookupBytes serviceSearchAttributeRequestWithTransaction:1 serviceUUID:Hex(@"11 01") maxBytes:1 continuation:Hex(@"03 01")] &&
          ![SDPLookupBytes serviceSearchAttributeRequestWithTransaction:1 serviceUUID:Hex(@"11 01 02") maxBytes:1 continuation:nil],
        @"a continuation state over 16 bytes, one shorter than it says, or a 3-byte UUID is refused");

    NSData *bathys = Lists(@[Record(2)]);
    Check([bathys isEqualToData:Hex(@"35 13 35 11 09 00 04 35 0C 35 03 19 01 00 35 05 19 00 03 08 02")] &&
          [SDPLookupBytes firstRFCOMMChannelInAttributeLists:bathys] == 2, @"one Serial Port record: RFCOMM channel 2");
    Check([[SDPLookupBytes rfcommChannelsInAttributeLists:Lists(@[Record(22), Record(1)])] isEqualToArray:(@[@22, @1])],
        @"two records: both channels, in order");
    Check([SDPLookupBytes rfcommChannelsInAttributeLists:Hex(@"35 00")].count == 0, @"no record: no channel");
    NSData *noRFCOMM = Lists(@[Sequence(Join(@[Hex(@"09 00 04"), Sequence(Sequence(Hex(@"19 01 00 09 00 19")))]))]);
    Check([SDPLookupBytes rfcommChannelsInAttributeLists:noRFCOMM].count == 0, @"a record on L2CAP alone (no RFCOMM): no channel");
    NSData *alternative = Lists(@[Sequence(Join(@[Hex(@"09 00 04"), [Join(@[Hex(@"3D 0E"), ProtocolList(9)]) copy]]))]);
    Check([SDPLookupBytes firstRFCOMMChannelInAttributeLists:alternative] == 9, @"a ProtocolDescriptorList given as an alternative of lists");
    NSData *other = Lists(@[Sequence(Join(@[Hex(@"09 00 01 35 03 19 11 01"), Hex(@"09 00 04"), ProtocolList(4), Hex(@"09 01 00 25 03 53 50 50")]))]);
    Check([SDPLookupBytes firstRFCOMMChannelInAttributeLists:other] == 4, @"other attributes around it are skipped");
    for (NSNumber *bad in @[@0, @31, @255]) {
        Check([SDPLookupBytes firstRFCOMMChannelInAttributeLists:Lists(@[Record(bad.unsignedCharValue)])] == 0,
            [NSString stringWithFormat:@"channel %@ is not an RFCOMM server channel", bad]);
    }
    NSData *wideChannel = Lists(@[Sequence(Join(@[Hex(@"09 00 04"), Sequence(Join(@[Sequence(Hex(@"19 01 00")), Sequence(Hex(@"19 00 03 09 00 02"))]))]))]);
    Check([SDPLookupBytes firstRFCOMMChannelInAttributeLists:wideChannel] == 0, @"a channel that is not a uint8 is not taken");
    NSData *long128 = Lists(@[Sequence(Join(@[Hex(@"09 00 04"), Sequence(Join(@[Sequence(Hex(@"19 01 00")),
        Sequence(Hex(@"1C 00 00 00 03 00 00 10 00 80 00 00 80 5F 9B 34 FB 08 05"))]))]))]);
    Check([SDPLookupBytes firstRFCOMMChannelInAttributeLists:long128] == 5, @"RFCOMM named by its 128-bit UUID");

    // Every truncation of a valid answer gives nothing (and reads nothing past the bytes)
    NSData *two = Lists(@[Record(22), Record(1)]);
    BOOL truncations = YES;
    for (NSUInteger length = 0; length < two.length; length++) {
        if ([SDPLookupBytes rfcommChannelsInAttributeLists:[two subdataWithRange:NSMakeRange(0, length)]].count) truncations = NO;
    }
    Check(truncations, [NSString stringWithFormat:@"all %lu truncations of a two-record answer give no channel", (unsigned long)two.length]);
    NSMutableData *overlong = [two mutableCopy];
    ((uint8_t *)overlong.mutableBytes)[1] = 0xFF;
    NSMutableData *overlongRecord = [two mutableCopy];
    ((uint8_t *)overlongRecord.mutableBytes)[3] = 0x40;
    NSMutableData *trailing = [two mutableCopy];
    [trailing appendData:Hex(@"00")];
    Check(![SDPLookupBytes rfcommChannelsInAttributeLists:overlong].count && ![SDPLookupBytes rfcommChannelsInAttributeLists:overlongRecord].count &&
          ![SDPLookupBytes rfcommChannelsInAttributeLists:trailing].count && ![SDPLookupBytes rfcommChannelsInAttributeLists:Hex(@"35")].count &&
          ![SDPLookupBytes rfcommChannelsInAttributeLists:Hex(@"37 FF FF FF FF")].count && ![SDPLookupBytes rfcommChannelsInAttributeLists:Hex(@"36 FF")].count &&
          ![SDPLookupBytes rfcommChannelsInAttributeLists:[NSData data]].count,
        @"lengths past the end (outer, record, 32-bit, 16-bit), bytes after the lists, nothing at all: no channel");
    // Deep nesting is refused, not recursed into
    NSData *nested = Hex(@"19 00 03 08 03");
    for (int i = 0; i < 20; i++) nested = Sequence(nested);
    Check([SDPLookupBytes rfcommChannelsInAttributeLists:Lists(@[Sequence(Join(@[Hex(@"09 00 04"), nested]))])].count == 0,
        @"protocol lists nested 20 deep give no channel");
    // Damaged and random bytes: never more than a valid channel, never a crash
    srandom(913);
    BOOL sane = YES;
    for (int i = 0; i < 20000; i++) {
        NSMutableData *data;
        if (i % 2) {
            data = [two mutableCopy];
            int flips = 1 + (int)(random() % 3);
            for (int f = 0; f < flips; f++) ((uint8_t *)data.mutableBytes)[random() % data.length] ^= (uint8_t)(1 << (random() % 8));
            if (random() % 4 == 0) data.length = (NSUInteger)(random() % (long)data.length);
        } else {
            data = [NSMutableData dataWithLength:(NSUInteger)(random() % 64)];
            for (NSUInteger b = 0; b < data.length; b++) ((uint8_t *)data.mutableBytes)[b] = (uint8_t)random();
            if (data.length) ((uint8_t *)data.mutableBytes)[0] = 0x35;
        }
        for (NSNumber *channel in [SDPLookupBytes rfcommChannelsInAttributeLists:data]) {
            if (channel.intValue < 1 || channel.intValue > 30) sane = NO;
        }
    }
    Check(sane, @"20000 damaged or random answers: only channels 1–30 ever come out");
}

static void TestSDPClient(void) {
    printf("SDP client against a fake server\n");
    NSData *spp = Hex(@"11 01");
    NSData *lists = Lists(@[Record(1)]);
    SDPOutcome *outcome = Query(spp, 1, ^NSData *(NSData *request, NSUInteger index) {
        return Response(TransactionOf(request), lists, nil);
    }, nil);
    Check(outcome.done && [outcome.channels isEqualToArray:@[@1]] && outcome.server.requests.count == 1 && outcome.server.sawEOF &&
          [[outcome.server.requests[0] subdataWithRange:NSMakeRange(3, outcome.server.requests[0].length - 3)] isEqualToData:Hex(@"00 0D 35 03 19 11 01 02 00 35 03 09 00 04 00")],
        [NSString stringWithFormat:@"one part: channel 1, one request, socket closed (%@)", outcome.detail]);

    // Bathys: the answer comes in two parts
    NSData *bathys = Lists(@[Record(2)]);
    __block BOOL echoed = YES;
    outcome = Query(spp, 1, PartsResponder(bathys, @[@9], @[Hex(@"02 00 09")], &echoed), nil);
    Check(outcome.done && [outcome.channels isEqualToArray:@[@2]] && outcome.server.requests.count == 2 && echoed && outcome.rounds == 2 &&
          TransactionOf(outcome.server.requests[0]) != TransactionOf(outcome.server.requests[1]),
        [NSString stringWithFormat:@"two parts with continuation state 00 09: channel 2, the state echoed (%@)", outcome.detail]);
    echoed = YES;
    NSData *sixteen = Hex(@"10 01 02 03 04 05 06 07 08 09 0A 0B 0C 0D 0E 0F 10");
    outcome = Query(spp, 1, PartsResponder(Lists(@[Record(22), Record(1)]), @[@5, @17], @[Hex(@"01 7F"), sixteen], &echoed), nil);
    Check(outcome.done && [outcome.channels isEqualToArray:(@[@22, @1])] && outcome.server.requests.count == 3 && echoed,
        @"three parts, a 16-byte continuation state among them: both records");

    NSData *uuid128 = Hex(@"00 00 FE 2C 00 00 10 00 80 00 00 80 5F 9B 34 FB");
    outcome = Query(uuid128, 1, ^NSData *(NSData *request, NSUInteger index) {
        const uint8_t *bytes = request.bytes;
        BOOL wide = request.length > 24 && bytes[5] == 0x35 && bytes[6] == 0x11 && bytes[7] == 0x1C &&
                    [[request subdataWithRange:NSMakeRange(8, 16)] isEqualToData:uuid128];
        return Response(TransactionOf(request), wide ? Lists(@[Record(12)]) : Hex(@"35 00"), nil);
    }, nil);
    Check(outcome.done && [outcome.channels isEqualToArray:@[@12]], @"a 128-bit UUID is asked for as such and its channel read");

    outcome = Query(spp, 1, ^NSData *(NSData *request, NSUInteger index) { return Response(TransactionOf(request), Hex(@"35 00"), nil); }, nil);
    Check(outcome.done && outcome.channels && outcome.channels.count == 0, @"no record for the service: an empty list, not a failure");

    outcome = Query(spp, 1, ^NSData *(NSData *request, NSUInteger index) {
        uint16_t t = TransactionOf(request);
        uint8_t error[7] = {0x01, (uint8_t)(t >> 8), (uint8_t)t, 0x00, 0x02, 0x00, 0x03};
        return [NSData dataWithBytes:error length:7];
    }, nil);
    Check(outcome.done && !outcome.channels && [outcome.detail containsString:@"0x0003"], [NSString stringWithFormat:@"an error response fails (%@)", outcome.detail]);

    outcome = Query(spp, 1, ^NSData *(NSData *request, NSUInteger index) { return Response(TransactionOf(request) + 1, lists, nil); }, nil);
    Check(outcome.done && !outcome.channels, @"an answer for another transaction fails");

    NSMutableData *badCount = [Response(0, lists, nil) mutableCopy];
    outcome = Query(spp, 1, ^NSData *(NSData *request, NSUInteger index) {
        uint16_t t = TransactionOf(request);
        uint8_t *bytes = badCount.mutableBytes;
        bytes[1] = (uint8_t)(t >> 8);
        bytes[2] = (uint8_t)t;
        bytes[6] = 0xFF;   // AttributeListsByteCount past the PDU
        return badCount;
    }, nil);
    Check(outcome.done && !outcome.channels, @"an AttributeListsByteCount past the answer fails");

    outcome = Query(spp, 1, ^NSData *(NSData *request, NSUInteger index) {
        return Response(TransactionOf(request), Hex(@"35"), Hex(@"11 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00"));
    }, nil);
    Check(outcome.done && !outcome.channels, @"a continuation state over 16 bytes fails");

    // ParameterLength one longer than its contents (a stray byte after the continuation state, inside the PDU)
    outcome = Query(spp, 1, ^NSData *(NSData *request, NSUInteger index) {
        NSMutableData *pdu = [Response(TransactionOf(request), Lists(@[Record(1)]), nil) mutableCopy];
        uint8_t *bytes = pdu.mutableBytes;
        size_t length = ((size_t)bytes[3] << 8 | bytes[4]) + 1;
        bytes[3] = (uint8_t)(length >> 8);
        bytes[4] = (uint8_t)length;
        [pdu appendBytes:"\0" length:1];
        return pdu;
    }, nil);
    Check(outcome.done && !outcome.channels, [NSString stringWithFormat:@"bytes past the continuation state fail (%@)", outcome.detail]);

    outcome = Query(spp, 2, ^NSData *(NSData *request, NSUInteger index) {
        return Response(TransactionOf(request), Hex(@"35"), Hex(@"01 01"));
    }, nil);
    Check(outcome.done && !outcome.channels && outcome.server.requests.count == SDPLookupMaxRounds && outcome.server.sawEOF,
        [NSString stringWithFormat:@"a server that never ends the answer is asked %lu times, then given up (%@)",
            (unsigned long)outcome.server.requests.count, outcome.detail]);

    NSMutableData *big = [NSMutableData dataWithLength:2000];
    outcome = Query(spp, 2, ^NSData *(NSData *request, NSUInteger index) { return Response(TransactionOf(request), big, Hex(@"01 01")); }, nil);
    Check(outcome.done && !outcome.channels && outcome.server.requests.count == 9 && [outcome.detail containsString:@"larger"],
        [NSString stringWithFormat:@"more than %lu bytes of attributes fail (%@)", (unsigned long)SDPLookupMaxAttributeBytes, outcome.detail]);

    outcome = Query(spp, 0.2, nil, nil);
    Check(outcome.done && !outcome.channels && outcome.seconds >= 0.19 && outcome.seconds < 0.5 && outcome.server.sawEOF,
        [NSString stringWithFormat:@"no answer: given up after the time limit (%.3f s), socket closed", outcome.seconds]);

    outcome = Query(spp, 1, nil, ^(SDPServer *server) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [server closeNow]; });
    });
    Check(outcome.done && !outcome.channels && outcome.seconds < 0.5, [NSString stringWithFormat:@"the server closing midway fails at once (%.3f s)", outcome.seconds]);

    // A query given up by its owner: no completion, the socket closed
    int fds[2];
    socketpair(AF_UNIX, SOCK_STREAM, 0, fds);
    SDPServer *server = [[SDPServer alloc] initWithFD:fds[1]];
    __block BOOL called = NO;
    SDPChannelQuery *query = [[SDPChannelQuery alloc] initWithSocket:[[L2CAPSocket alloc] initWithFD:fds[0] outMTU:672] serviceUUID:spp timeout:0.3];
    [query startWithCompletion:^(NSArray<NSNumber *> *channels, NSString *detail) { called = YES; }];
    Spin(0.02);
    [query cancel];
    SpinUntil(0.5, ^BOOL { return server.sawEOF; });
    Spin(0.4);
    // The other end seeing EOF is what proves the socket closed (its fd number may already be reused)
    Check(!called && server.sawEOF, @"cancel: no completion after it, even past the time limit, and the socket is closed");
}

#pragma mark Fake headphones

// Headphones made of socketpairs, with bluetoothd's service list (old: listed) and what an SDP query over the air finds (now)
@class Headphones;

// The fake headphones' SDP over the air: answers after a delay; cancelled, it closes its "PSM 1" (psm1-close in the timeline)
// and confirms after psm1AckDelay (psm1-closed), then its completion comes with nil
@interface FakeAirQuery : NSObject <HeadsetAirQuery>
@property (nonatomic, weak) Headphones *headphones;
@property (nonatomic) BOOL cancelled;
@property (nonatomic) BOOL done;
@property (nonatomic) NSUInteger completions;
@property (nonatomic, copy) void (^completion)(NSArray<NSNumber *> *, NSString *);
@property (nonatomic, strong) NSMutableArray<dispatch_block_t> *closeWaiters;
- (void)answer:(NSArray<NSNumber *> *)channels;
@end

@interface Headphones : NSObject <HeadsetCommandTransport>
@property (nonatomic, copy, nullable) void (^rfcommClosedHandler)(uint8_t channel, int result);
// How long SDP over the air takes to answer (default 20 ms), and to confirm closing PSM 1 when cancelled (default 30 ms)
@property (nonatomic) double airDelay;
@property (nonatomic) double psm1AckDelay;
@property (nonatomic, strong, nullable) FakeAirQuery *lastAirQuery;
// Per channel: how long bluetoothd takes to confirm closing it (closeAckDelay otherwise)
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *closeAckDelays;
@property (nonatomic) uint8_t listed;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *refused;
// What SDP over the air answers: channels (nil: the query fails); NO: the transport cannot ask over the air
@property (nonatomic, strong, nullable) NSArray<NSNumber *> *air;
@property (nonatomic) BOOL canAskOverAir;
@property (nonatomic) NSUInteger airQueries;
@property (nonatomic) NSUInteger lookups;
@property (nonatomic) BOOL connected;
@property (nonatomic) double openAnswerDelay;
@property (nonatomic) double closeAckDelay;
@property (nonatomic) BOOL acksClose;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *openRequests;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *closed;
@property (nonatomic, strong) NSMutableArray<NSString *> *timeline;
@property (nonatomic, strong) NSMutableData *written;
@property (nonatomic, copy, nullable) NSData * (^answer)(NSData *bytes);
@property (nonatomic, readonly) uint8_t openChannel;
@end

@implementation Headphones {
    int _fd;
    dispatch_source_t _source;
}

- (instancetype)init {
    if ((self = [super init])) {
        _fd = -1;
        _listed = 2;
        _refused = [NSMutableDictionary dictionary];
        _canAskOverAir = YES;
        _connected = YES;
        _acksClose = YES;
        _airDelay = 0.02;
        _psm1AckDelay = 0.03;
        _closeAckDelays = [NSMutableDictionary dictionary];
        _openRequests = [NSMutableArray array];
        _closed = [NSMutableArray array];
        _timeline = [NSMutableArray array];
        _written = [NSMutableData data];
    }
    return self;
}

- (BOOL)respondsToSelector:(SEL)selector {
    if (selector == @selector(queryRFCOMMChannelsOverAirForServiceUUID:device:address:completion:)) return _canAskOverAir;
    return [super respondsToSelector:selector];
}

- (void)whenReady:(dispatch_block_t)block {
    dispatch_async(dispatch_get_main_queue(), block);
}

- (void)resolveRFCOMMChannelForServiceUUID:(NSString *)uuidText address:(NSString *)address completion:(void (^)(uint8_t, NSString *))completion {
    _lookups++;
    uint8_t channel = _listed;
    dispatch_async(dispatch_get_main_queue(), ^{ completion(channel, channel ? nil : @"(none)"); });
}

- (id<HeadsetAirQuery>)queryRFCOMMChannelsOverAirForServiceUUID:(NSString *)uuidText device:(NSUUID *)device address:(NSString *)address
                                                      completion:(void (^)(NSArray<NSNumber *> *, NSString *))completion {
    _airQueries++;
    [_timeline addObject:@"sdp"];
    NSArray<NSNumber *> *air = _air;
    FakeAirQuery *query = [FakeAirQuery new];
    query.headphones = self;
    query.completion = completion;
    _lastAirQuery = query;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(_airDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [query answer:air];
    });
    return query;
}

- (void)checkLinkForAddress:(NSString *)address completion:(void (^)(NSUUID *, BOOL, NSString *))completion {
    BOOL connected = _connected;
    dispatch_async(dispatch_get_main_queue(), ^{ completion([NSUUID UUID], connected, @"(fake)"); });
}

- (void)openRFCOMM:(NSUUID *)device channel:(uint8_t)channel handler:(RFCOMMOpenHandler)handler {
    [_openRequests addObject:@(channel)];
    [_timeline addObject:[NSString stringWithFormat:@"open:%u", channel]];
    NSNumber *refusal = _refused[@(channel)];
    double delay = _openAnswerDelay;
    int fds[2] = {-1, -1};
    if (refusal || socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        int result = refusal ? refusal.intValue : 1;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ handler(result, 0, 0, -1); });
        return;
    }
    [self drop];
    _fd = fds[1];
    _openChannel = channel;
    fcntl(_fd, F_SETFL, fcntl(_fd, F_GETFL) | O_NONBLOCK);
    int fd = _fd, ours = fds[0];
    _source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, dispatch_get_main_queue());
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_source, ^{
        uint8_t buffer[2048];
        ssize_t count = recv(fd, buffer, sizeof(buffer), 0);
        typeof(self) strongSelf = weakSelf;
        if (count <= 0 || !strongSelf) return;
        NSData *bytes = [NSData dataWithBytes:buffer length:(NSUInteger)count];
        [strongSelf.written appendData:bytes];
        NSData *reply = strongSelf.answer ? strongSelf.answer(bytes) : nil;
        if (reply.length) send(fd, reply.bytes, reply.length, 0);
    });
    dispatch_source_set_cancel_handler(_source, ^{ close(fd); });
    dispatch_resume(_source);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        handler(0, 100, HeadsetCommandSerialPortService, ours);
    });
}

- (void)drop {
    if (_source) dispatch_source_cancel(_source);
    _source = nil;
    _fd = -1;
    _openChannel = 0;
}

- (void)closeRFCOMM:(NSUUID *)device channel:(uint8_t)channel {
    [_closed addObject:@(channel)];
    [_timeline addObject:[NSString stringWithFormat:@"close:%u", channel]];
    [self drop];
    if (!_acksClose) return;
    __weak typeof(self) weakSelf = self;
    double delay = _closeAckDelays[@(channel)] ? _closeAckDelays[@(channel)].doubleValue : _closeAckDelay;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf.timeline addObject:[NSString stringWithFormat:@"closed:%u", channel]];
        if (strongSelf.rfcommClosedHandler) strongSelf.rfcommClosedHandler(channel, 0);
    });
}

- (void)dealloc {
    [self drop];
}

@end

@implementation FakeAirQuery

- (instancetype)init {
    if ((self = [super init])) _closeWaiters = [NSMutableArray array];
    return self;
}

- (void)deliver:(NSArray<NSNumber *> *)channels detail:(NSString *)detail {
    if (_done) return;
    _done = YES;
    _completions++;
    void (^completion)(NSArray<NSNumber *> *, NSString *) = _completion;
    _completion = nil;
    if (completion) completion(channels, detail);
}

- (void)answer:(NSArray<NSNumber *> *)channels {
    if (_cancelled || _done) return;
    [self deliver:channels detail:channels ? @"fake SDP" : @"fake SDP failed"];
}

- (void)cancelWithTimeout:(double)timeoutSeconds completion:(dispatch_block_t)completion {
    if (_done || _cancelled) {
        if (_done || timeoutSeconds <= 0) {
            if (completion) completion();
        } else if (completion) {
            [_closeWaiters addObject:[completion copy]];
        }
        return;
    }
    _cancelled = YES;
    [_headphones.timeline addObject:@"psm1-close"];
    if (completion && timeoutSeconds > 0) [_closeWaiters addObject:[completion copy]];
    else if (completion) completion();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(_headphones.psm1AckDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self.headphones.timeline addObject:@"psm1-closed"];
        NSArray<dispatch_block_t> *waiters = [self.closeWaiters copy];
        [self.closeWaiters removeAllObjects];
        for (dispatch_block_t waiter in waiters) waiter();
        [self deliver:nil detail:@"cancelled"];
    });
}

@end

static HeadsetCommand *SPPCommand(NSString *identifier, NSString *hex, NSString *expect) {
    HeadsetCommand *command = [HeadsetCommand commandWithPayload:Hex(hex) channel:0 wait:0];
    NSMutableArray<HeadsetCommandStep *> *steps = [NSMutableArray arrayWithObject:[HeadsetCommandStep sendStep:Hex(hex)]];
    if (expect) [steps addObject:[HeadsetCommandStep expectStep:expect timeout:0.5 continueOnFail:NO]];
    command.steps = steps;
    command.identifier = identifier;
    command.name = identifier;
    command.trigger = HeadsetCommandTriggerButton;
    return command;
}

// Runs commands on a link of the headphones until done or limit; reports by identifier
static NSDictionary<NSString *, HeadsetCommandReport *> *RunOn(Headphones *headphones, NSArray<HeadsetCommand *> *commands, double limit) {
    HeadsetCommandLink *link = [[HeadsetCommandLink alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
    HeadsetCommandRunner *runner = [[HeadsetCommandRunner alloc] initWithLink:link commands:commands];
    __block BOOL done = NO;
    [runner runWithCompletion:^(NSUInteger sent) { done = YES; }];
    SpinUntil(limit, ^BOOL { return done; });
    NSDictionary *reports = runner.reports;
    [link closeWithTimeout:0.2 completion:nil];
    Spin(0.05);
    return done ? reports : @{};
}

static void TestRefresh(void) {
    printf("Result 913 on a channel found by service: SDP over the air, one retry\n");
    Headphones *headphones = [Headphones new];
    headphones.refused[@2] = @913;
    headphones.air = @[@1];
    NSDictionary<NSString *, HeadsetCommandReport *> *reports = RunOn(headphones, @[SPPCommand(@"a#0", @"5A 01", nil), SPPCommand(@"a#1", @"5A 02", nil),
                                                                                  SPPCommand(@"a#2", @"5A 03", nil)], 3);
    Check(reports[@"a#0"].outcome == HeadsetCommandOutcomeSent && reports[@"a#1"].outcome == HeadsetCommandOutcomeSent &&
          reports[@"a#2"].outcome == HeadsetCommandOutcomeSent && headphones.airQueries == 1 &&
          [headphones.openRequests isEqualToArray:(@[@2, @1])] && [headphones.written isEqualToData:Hex(@"5A 01 5A 02 5A 03")],
        [NSString stringWithFormat:@"listed 2, refused, SDP says 1: the batch goes on channel 1, SDP asked once (%@)",
            [headphones.timeline componentsJoinedByString:@" "]]);

    headphones = [Headphones new];
    headphones.refused[@2] = @913;
    headphones.air = @[@2];
    reports = RunOn(headphones, @[SPPCommand(@"a#0", @"5A 01", nil), SPPCommand(@"a#1", @"5A 02", nil)], 3);
    Check(reports[@"a#0"].failure == HeadsetFailureChannelRefused && reports[@"a#1"].failure == HeadsetFailureChannelRefused &&
          headphones.airQueries == 1 && [headphones.openRequests isEqualToArray:@[@2]] && [reports[@"a#0"].detail containsString:@"still names"],
        [NSString stringWithFormat:@"SDP names the same channel: refused once, no second try, no second query (%@)", reports[@"a#0"].detail]);

    headphones = [Headphones new];
    headphones.refused[@2] = @913;
    headphones.air = nil;
    reports = RunOn(headphones, @[SPPCommand(@"a#0", @"5A 01", nil)], 3);
    Check(reports[@"a#0"].failure == HeadsetFailureChannelRefused && headphones.airQueries == 1 && [headphones.openRequests isEqualToArray:@[@2]],
        @"SDP over the air fails: channelRefused as before");

    headphones = [Headphones new];
    headphones.refused[@2] = @913;
    headphones.refused[@1] = @913;
    headphones.air = @[@1];
    reports = RunOn(headphones, @[SPPCommand(@"a#0", @"5A 01", nil), SPPCommand(@"a#1", @"5A 02", nil)], 3);
    Check(reports[@"a#0"].failure == HeadsetFailureChannelRefused && reports[@"a#1"].outcome == HeadsetCommandOutcomeFailed &&
          headphones.airQueries == 1 && headphones.openRequests.count <= 3,
        [NSString stringWithFormat:@"the new channel refused too: no loop (opens %@, %lu SDP query)",
            [headphones.openRequests componentsJoinedByString:@","], (unsigned long)headphones.airQueries]);

    headphones = [Headphones new];
    headphones.refused[@2] = @913;
    headphones.air = @[@1];
    headphones.canAskOverAir = NO;
    reports = RunOn(headphones, @[SPPCommand(@"a#0", @"5A 01", nil)], 3);
    Check(reports[@"a#0"].failure == HeadsetFailureChannelRefused && headphones.airQueries == 0, @"a transport that cannot ask over the air: as before");

    headphones = [Headphones new];
    headphones.refused[@5] = @913;
    headphones.air = @[@1];
    HeadsetCommand *numbered = SPPCommand(@"a#0", @"5A 01", nil);
    numbered.channel = 5;
    reports = RunOn(headphones, @[numbered], 3);
    Check(reports[@"a#0"].failure == HeadsetFailureChannelRefused && headphones.airQueries == 0 && [headphones.openRequests isEqualToArray:@[@5]],
        @"a channel named by number (the plugin said where): no SDP query");

    headphones = [Headphones new];
    headphones.refused[@2] = @913;
    headphones.air = @[@1];
    HeadsetCommand *forbidden = SPPCommand(@"a#0", @"5A 01", nil);
    forbidden.serviceUUID = @"111E";
    reports = RunOn(headphones, @[forbidden], 3);
    Check(reports[@"a#0"].outcome == HeadsetCommandOutcomeFailed && headphones.airQueries == 0, @"a service plugins may not write to: no SDP query");

    headphones = [Headphones new];
    headphones.refused[@2] = @1;
    headphones.air = @[@1];
    reports = RunOn(headphones, @[SPPCommand(@"a#0", @"5A 01", nil)], 4);
    Check(reports[@"a#0"].outcome == HeadsetCommandOutcomeFailed && headphones.airQueries == 0, @"another refusal than 913: no SDP query");

    // The controls' reads when the headphones connect: the first refused on the listed channel, all read on the new one, none
    // given up, no failure shown
    headphones = [Headphones new];
    headphones.refused[@2] = @913;
    headphones.air = @[@1];
    headphones.answer = ^NSData *(NSData *bytes) {
        const uint8_t *b = bytes.bytes;
        return bytes.length && b[0] == 0x11 ? Hex(@"91 02") : bytes.length && b[0] == 0x13 ? Hex(@"93 01") : nil;
    };
    NSArray *options = @[@{@"value": @"a", @"bytes": @"01"}, @{@"value": @"b", @"bytes": @"02"}];
    NSDictionary *root = @{@"format": @3, @"id": @"test.plugin", @"version": @"1.0.0", @"name": @"Test", @"controls": @[
        @{@"id": @"one", @"type": @"choice", @"name": @"One", @"options": options, @"set": @{@"body": @"10 {bytes}"},
          @"query": @{@"body": @"11", @"reply": @{@"match": @"91", @"field": @{@"offset": @1, @"type": @"u8"}}}},
        @{@"id": @"two", @"type": @"choice", @"name": @"Two", @"options": options, @"set": @{@"body": @"12 {bytes}"},
          @"query": @{@"body": @"13", @"reply": @{@"match": @"93", @"field": @{@"offset": @1, @"type": @"u8"}}}},
    ]};
    NSString *error = nil;
    HeadsetPlugin *plugin = [HeadsetPlugin pluginFromData:[NSJSONSerialization dataWithJSONObject:root options:0 error:NULL] languages:@[@"en"] appVersion:nil error:&error];
    if (!plugin) printf("  (control plugin not read: %s)\n", error.UTF8String);
    HeadsetCommandLink *link = [[HeadsetCommandLink alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
    NSMutableArray<HeadsetCommandRunner *> *runners = [NSMutableArray array];
    HeadsetControlChannel *channel = [[HeadsetControlChannel alloc] initWithAddress:@"aa:bb:cc:dd:ee:01" controls:plugin.controls ?: @[]
                                                                              clock:HeadsetMainQueueClock.sharedClock
                                                                           executor:^(NSArray<HeadsetCommand *> *commands, HeadsetCommandExecutorCompletion completion) {
        HeadsetCommandRunner *runner = [[HeadsetCommandRunner alloc] initWithLink:link commands:commands];
        [runners addObject:runner];
        __weak HeadsetCommandRunner *weakRunner = runner;
        [runner runWithCompletion:^(NSUInteger sent) { completion(weakRunner.reports ?: @{}); }];
    }];
    [channel linkReady];
    BOOL read = SpinUntil(4, ^BOOL {
        return [channel stateForControl:@"test.plugin/one"].known == HeadsetControlKnownConfirmed &&
               [channel stateForControl:@"test.plugin/two"].known == HeadsetControlKnownConfirmed;
    });
    Check(read && [[channel stateForControl:@"test.plugin/one"].value isEqual:@"b"] && [[channel stateForControl:@"test.plugin/two"].value isEqual:@"a"] &&
          !channel.readFailure && headphones.airQueries == 1 && [headphones.openRequests isEqualToArray:(@[@2, @1])],
        [NSString stringWithFormat:@"controls read on connecting: refused, refreshed, both read on channel 1, no queued read given up (%@)",
            [headphones.timeline componentsJoinedByString:@" "]]);
    [link closeWithTimeout:0.2 completion:nil];
    Spin(0.05);
}

#pragma mark Sender

static Headphones *gSenderHeadphones;

static void UseHeadphones(Headphones *headphones, double idle) {
    gSenderHeadphones = headphones;
    HeadsetCommandSender.linkIdleSeconds = idle;
    [HeadsetCommandSender setTransportFactoryForTesting:^id<HeadsetCommandTransport>(NSString *address) { return gSenderHeadphones; }];
}

static void Send(NSArray<HeadsetCommand *> *commands, NSMutableDictionary<NSString *, HeadsetCommandReport *> *into, NSString *address) {
    [HeadsetCommandSender sendCommands:commands toAddress:address ?: @"aa-bb-cc-dd-ee-01" state:nil reportCompletion:^(NSDictionary<NSString *, HeadsetCommandReport *> *reports) {
        [into addEntriesFromDictionary:reports];
    }];
}

static void TestSender(void) {
    printf("HeadsetCommandSender: one channel for several batches, closed when idle or before the link changes\n");
    NSString *address = @"aa:bb:cc:dd:ee:01";

    __block BOOL called = NO;
    [HeadsetCommandSender closeConnectionsToAddress:address completion:^{ called = YES; }];
    Check(called, @"nothing open: closeConnectionsToAddress: answers synchronously (0 ms)");

    Headphones *headphones = [Headphones new];
    headphones.listed = 7;
    headphones.closeAckDelay = 0.03;
    UseHeadphones(headphones, 0.3);
    NSMutableDictionary<NSString *, HeadsetCommandReport *> *reports = [NSMutableDictionary dictionary];
    Send(@[SPPCommand(@"q#1", @"5A 01", nil), SPPCommand(@"q#2", @"5A 02", nil)], reports, nil);
    Send(@[SPPCommand(@"q#3", @"5A 03", nil)], reports, nil);
    SpinUntil(2, ^BOOL { return reports.count == 3; });
    Send(@[SPPCommand(@"q#4", @"5A 04", nil)], reports, nil);
    SpinUntil(2, ^BOOL { return reports.count == 4; });
    BOOL openWhileIdle = [HeadsetCommandSender hasOpenChannelToAddress:address];
    Check(reports.count == 4 && reports[@"q#4"].outcome == HeadsetCommandOutcomeSent && [headphones.openRequests isEqualToArray:@[@7]] &&
          headphones.closed.count == 0 && openWhileIdle && [headphones.written isEqualToData:Hex(@"5A 01 5A 02 5A 03 5A 04")],
        @"three batches, one after another: one RFCOMM open, the channel kept open between them");
    SpinUntil(1.5, ^BOOL { return ![HeadsetCommandSender hasOpenChannelToAddress:address]; });
    Check([headphones.closed isEqualToArray:@[@7]] && [headphones.timeline.lastObject isEqualToString:@"closed:7"] &&
          ![HeadsetCommandSender hasOpenChannelToAddress:address],
        [NSString stringWithFormat:@"idle for linkIdleSeconds: closed gracefully, once (%@)", [headphones.timeline componentsJoinedByString:@" "]]);

    // Closing before a takeover while the channel is open: completion only after bluetoothd confirms
    headphones = [Headphones new];
    headphones.listed = 7;
    headphones.closeAckDelay = 0.05;
    UseHeadphones(headphones, 30);
    reports = [NSMutableDictionary dictionary];
    Send(@[SPPCommand(@"q#1", @"5A 01", nil)], reports, nil);
    SpinUntil(2, ^BOOL { return reports.count == 1; });
    called = NO;
    NSDate *start = [NSDate date];
    [HeadsetCommandSender closeConnectionsToAddress:@"AA-BB-CC-DD-EE-01" completion:^{
        [headphones.timeline addObject:@"released"];
        called = YES;
    }];
    BOOL synchronous = called;
    SpinUntil(1, ^BOOL { return called; });
    double elapsed = -start.timeIntervalSinceNow;
    NSUInteger closeIndex = [headphones.timeline indexOfObject:@"close:7"], ackIndex = [headphones.timeline indexOfObject:@"closed:7"],
               releasedIndex = [headphones.timeline indexOfObject:@"released"];
    Check(!synchronous && called && closeIndex < ackIndex && ackIndex < releasedIndex && releasedIndex != NSNotFound && elapsed >= 0.045 && elapsed < 0.3,
        [NSString stringWithFormat:@"channel open: closeConnectionsToAddress: answers after DISC and bluetoothd's confirmation (%.3f s)", elapsed]);

    // A batch under way is given up, and the close still waits for the confirmation
    headphones = [Headphones new];
    headphones.listed = 7;
    headphones.closeAckDelay = 0.04;
    UseHeadphones(headphones, 30);
    reports = [NSMutableDictionary dictionary];
    Send(@[SPPCommand(@"q#1", @"5A 01", @"7F"), SPPCommand(@"q#2", @"5A 02", nil)], reports, nil);
    SpinUntil(1, ^BOOL { return headphones.written.length == 2; });
    called = NO;
    [HeadsetCommandSender closeConnectionsToAddress:address completion:^{ called = YES; }];
    NSMutableDictionary<NSString *, HeadsetCommandReport *> *refused = [NSMutableDictionary dictionary];
    Send(@[SPPCommand(@"q#3", @"5A 03", nil)], refused, nil);
    SpinUntil(1, ^BOOL { return called && reports.count == 2 && refused.count == 1; });
    Check(called && reports[@"q#1"].outcome == HeadsetCommandOutcomeNotRun && reports[@"q#1"].failure == HeadsetFailureNotConnected &&
          reports[@"q#2"].outcome == HeadsetCommandOutcomeNotRun && refused[@"q#3"].failure == HeadsetFailureNotConnected &&
          [headphones.openRequests isEqualToArray:@[@7]] && [headphones.closed isEqualToArray:@[@7]] && [headphones.timeline containsObject:@"closed:7"],
        @"a batch under way is given up (not run, notConnected), one asked for meanwhile is refused, nothing reopens");

    // An open request bluetoothd has not answered yet: the close waits for it, then closes what it opened
    headphones = [Headphones new];
    headphones.listed = 7;
    headphones.openAnswerDelay = 0.1;
    headphones.closeAckDelay = 0.02;
    UseHeadphones(headphones, 30);
    reports = [NSMutableDictionary dictionary];
    Send(@[SPPCommand(@"q#1", @"5A 01", nil)], reports, nil);
    SpinUntil(1, ^BOOL { return headphones.openRequests.count == 1; });
    BOOL inFlight = [HeadsetCommandSender hasOpenChannelToAddress:address];
    called = NO;
    start = [NSDate date];
    [HeadsetCommandSender closeConnectionsToAddress:address completion:^{
        [headphones.timeline addObject:@"released"];
        called = YES;
    }];
    synchronous = called;
    SpinUntil(2, ^BOOL { return called; });
    elapsed = -start.timeIntervalSinceNow;
    Check(inFlight && !synchronous && called && [headphones.timeline isEqualToArray:(@[@"open:7", @"close:7", @"closed:7", @"released"])] &&
          headphones.written.length == 0 && elapsed >= 0.09,
        [NSString stringWithFormat:@"open request in flight: the close waits for its answer, closes the channel, then answers (%@; %.3f s)",
            [headphones.timeline componentsJoinedByString:@" "], elapsed]);
    Spin(0.05);

    // bluetoothd never confirms: the close gives up after HeadsetCommandSenderCloseTimeout
    headphones = [Headphones new];
    headphones.listed = 7;
    headphones.acksClose = NO;
    UseHeadphones(headphones, 30);
    reports = [NSMutableDictionary dictionary];
    Send(@[SPPCommand(@"q#1", @"5A 01", nil)], reports, nil);
    SpinUntil(2, ^BOOL { return reports.count == 1; });
    called = NO;
    start = [NSDate date];
    [HeadsetCommandSender closeConnectionsToAddress:address completion:^{ called = YES; }];
    SpinUntil(2, ^BOOL { return called; });
    elapsed = -start.timeIntervalSinceNow;
    Check(called && elapsed >= HeadsetCommandSenderCloseTimeout - 0.01 && elapsed < HeadsetCommandSenderCloseTimeout + 0.15,
        [NSString stringWithFormat:@"no confirmation: given up after %.0f ms (%.3f s)", HeadsetCommandSenderCloseTimeout * 1000, elapsed]);

    // Headphones not connected: not run, nothing opened
    headphones = [Headphones new];
    headphones.connected = NO;
    UseHeadphones(headphones, 30);
    reports = [NSMutableDictionary dictionary];
    Send(@[SPPCommand(@"q#1", @"5A 01", nil)], reports, nil);
    SpinUntil(2, ^BOOL { return reports.count == 1; });
    Check(reports[@"q#1"].failure == HeadsetFailureNotConnected && headphones.openRequests.count == 0 && ![HeadsetCommandSender hasOpenChannelToAddress:address],
        @"headphones not connected: not run (notConnected), no channel asked for");

    // A batch that comes while an idle close is under way runs afterwards, on a new channel
    headphones = [Headphones new];
    headphones.listed = 7;
    headphones.closeAckDelay = 0.1;
    UseHeadphones(headphones, 0.05);
    reports = [NSMutableDictionary dictionary];
    Send(@[SPPCommand(@"q#1", @"5A 01", nil)], reports, nil);
    SpinUntil(2, ^BOOL { return [headphones.closed containsObject:@7]; });
    Send(@[SPPCommand(@"q#2", @"5A 02", nil)], reports, nil);
    SpinUntil(2, ^BOOL { return reports.count == 2; });
    Check(reports[@"q#2"].outcome == HeadsetCommandOutcomeSent && [headphones.openRequests isEqualToArray:(@[@7, @7])] &&
          [headphones.timeline indexOfObject:@"closed:7"] < [headphones.timeline indexOfObject:@"open:7" inRange:NSMakeRange(1, headphones.timeline.count - 1)],
        [NSString stringWithFormat:@"a batch during an idle close waits for it, then reopens (%@)", [headphones.timeline componentsJoinedByString:@" "]]);
    [HeadsetCommandSender closeAllConnectionsWithCompletion:nil];
    SpinUntil(1, ^BOOL { return ![HeadsetCommandSender hasOpenChannelToAddress:address]; });

    // The 913 refresh on the sender's link: a refused listed channel, then the next batch on the new channel without asking again
    headphones = [Headphones new];
    headphones.refused[@2] = @913;
    headphones.air = @[@1];
    UseHeadphones(headphones, 30);
    reports = [NSMutableDictionary dictionary];
    Send(@[SPPCommand(@"q#1", @"5A 01", nil)], reports, nil);
    SpinUntil(2, ^BOOL { return reports.count == 1; });
    Send(@[SPPCommand(@"q#2", @"5A 02", nil)], reports, nil);
    SpinUntil(2, ^BOOL { return reports.count == 2; });
    Check(reports[@"q#1"].outcome == HeadsetCommandOutcomeSent && reports[@"q#2"].outcome == HeadsetCommandOutcomeSent &&
          [headphones.openRequests isEqualToArray:(@[@2, @1])] && headphones.airQueries == 1,
        @"on the sender: refused 2, SDP says 1, and the next batch reuses channel 1 without a new open or query");
    called = NO;
    [HeadsetCommandSender closeAllConnectionsWithCompletion:^{ called = YES; }];
    SpinUntil(1, ^BOOL { return called; });
    Check(called && [headphones.closed isEqualToArray:@[@1]], @"closeAllConnections closes it gracefully");
    [HeadsetCommandSender setTransportFactoryForTesting:nil];
    HeadsetCommandSender.linkIdleSeconds = 0;
}

#pragma mark Over the air, cut short

// A session's L2CAP side for SDPOverAirQuery: PSM 1 is a socketpair with an SDPServer on the other end; bluetoothd's close
// confirmation comes ackDelay after closeChannel:psm:
@interface FakeHost : NSObject <SDPLookupChannelHost>
@property (nonatomic, copy, nullable) void (^channelClosedHandler)(uint16_t psm, int result);
@property (nonatomic) double openDelay;
@property (nonatomic) double ackDelay;
@property (nonatomic, copy, nullable) NSData * (^respond)(NSData *request, NSUInteger index);
@property (nonatomic, strong, nullable) SDPServer *server;
@property (nonatomic, strong) NSMutableArray<NSString *> *timeline;
@property (nonatomic) NSUInteger closes;
- (void)peerCloses;
@end

@implementation FakeHost

- (instancetype)init {
    if ((self = [super init])) {
        _ackDelay = 0.04;
        _timeline = [NSMutableArray array];
    }
    return self;
}

- (void)openChannel:(NSUUID *)device psm:(uint16_t)psm handler:(ChannelOpenHandler)handler {
    [_timeline addObject:@"open"];
    int fds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        handler(1, 0, 0, -1);
        return;
    }
    _server = [[SDPServer alloc] initWithFD:fds[1]];
    _server.respond = _respond;
    int fd = fds[0];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(_openDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self.timeline addObject:@"opened"];
        handler(0, 0x40, 672, fd);
    });
}

- (void)closeChannel:(NSUUID *)device psm:(uint16_t)psm {
    _closes++;
    [_timeline addObject:@"close"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(_ackDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self.timeline addObject:@"closed"];
        if (self.channelClosedHandler) self.channelClosedHandler(psm, 0);
    });
}

// The headphones end PSM 1 themselves: bluetoothd says so first, then the socket ends
- (void)peerCloses {
    [_timeline addObject:@"peer-closed"];
    if (_channelClosedHandler) _channelClosedHandler(SDPLookupPSM, 0);
    [_server closeNow];
}

@end

static void TestOverAirCancel(void) {
    printf("SDP over the air cut short: PSM 1 closed at once, every close waited for\n");
    NSData *spp = Hex(@"11 01");
    __block NSUInteger previousCalls = 0;
    void (^previous)(uint16_t, int) = ^(uint16_t psm, int result) { previousCalls++; };

    // Answered: closed and confirmed before completion, the session's handler put back
    FakeHost *host = [FakeHost new];
    host.channelClosedHandler = previous;
    NSData *lists = Lists(@[Record(1)]);
    host.respond = ^NSData *(NSData *request, NSUInteger index) { return Response(TransactionOf(request), lists, nil); };
    SDPOverAirQuery *query = [[SDPOverAirQuery alloc] initWithHost:host device:[NSUUID UUID] serviceUUID:spp timeout:1];
    __block NSUInteger completions = 0;
    __block NSArray<NSNumber *> *found = nil;
    __block NSString *detail = nil;
    [query startWithCompletion:^(NSArray<NSNumber *> *channels, NSString *text) {
        completions++;
        found = channels;
        detail = text;
        [host.timeline addObject:@"done"];
    }];
    SpinUntil(1.5, ^BOOL { return completions > 0; });
    Check(completions == 1 && [found isEqualToArray:@[@1]] && [[host.timeline componentsJoinedByString:@" "] isEqualToString:@"open opened close closed done"] &&
          !query.active && host.channelClosedHandler == previous && previousCalls == 1,
        [NSString stringWithFormat:@"answered: channel 1, PSM 1 closed and confirmed first, handler restored (%@)", [host.timeline componentsJoinedByString:@" "]]);

    // Cancelled while the headphones say nothing: the socket closed and PSM 1 closed in the call, the close waited for
    host = [FakeHost new];
    host.channelClosedHandler = previous;
    previousCalls = 0;
    query = [[SDPOverAirQuery alloc] initWithHost:host device:[NSUUID UUID] serviceUUID:spp timeout:2];
    completions = 0;
    found = @[];
    [query startWithCompletion:^(NSArray<NSNumber *> *channels, NSString *text) {
        completions++;
        found = channels;
        detail = text;
    }];
    SpinUntil(1, ^BOOL { return host.server.requests.count == 1; });
    BOOL wasActive = query.active;
    __block BOOL cancelDone = NO;
    NSDate *start = [NSDate date];
    [query cancelWithTimeout:0.5 completion:^{ cancelDone = YES; [host.timeline addObject:@"cancel-done"]; }];
    BOOL closedInCall = host.closes == 1, completedInCall = completions > 0, doneInCall = cancelDone;
    BOOL eof = SpinUntil(0.05, ^BOOL { return host.server.sawEOF; });
    SpinUntil(1, ^BOOL { return cancelDone && completions > 0; });
    double took = -start.timeIntervalSinceNow;
    NSString *order = [host.timeline componentsJoinedByString:@" "];
    Check(wasActive && closedInCall && !completedInCall && !doneInCall && eof && cancelDone && completions == 1 && !found &&
          [detail containsString:@"cancelled"] && took < 0.2 && [order hasSuffix:@"close closed cancel-done"] && !query.active &&
          host.channelClosedHandler == previous,
        [NSString stringWithFormat:@"cancelled mid-query: fd and PSM 1 closed at once, done after the confirmation in %.0f ms, completion once with nil (%@)",
            took * 1000, order]);
    Spin(0.1);
    Check(completions == 1 && host.closes == 1, @"nothing more after the cancel");

    // Cancelled before bluetoothd answered the open: PSM 1 closed all the same, what opens later closed at once
    host = [FakeHost new];
    host.openDelay = 0.15;
    query = [[SDPOverAirQuery alloc] initWithHost:host device:[NSUUID UUID] serviceUUID:spp timeout:2];
    completions = 0;
    [query startWithCompletion:^(NSArray<NSNumber *> *channels, NSString *text) { completions++; }];
    Spin(0.02);
    cancelDone = NO;
    [query cancelWithTimeout:0.5 completion:^{ cancelDone = YES; }];
    closedInCall = host.closes == 1;
    SpinUntil(1, ^BOOL { return host.server.sawEOF; });
    Check(closedInCall && cancelDone && completions == 1 && host.server.sawEOF && host.closes == 2,
        [NSString stringWithFormat:@"cancelled with the open unanswered: closed at once and again when it opened, its fd closed (%@)",
            [host.timeline componentsJoinedByString:@" "]]);

    // The headphones closed PSM 1 first (bluetoothd already said so): no close sent, no 300 ms wait
    host = [FakeHost new];
    query = [[SDPOverAirQuery alloc] initWithHost:host device:[NSUUID UUID] serviceUUID:spp timeout:2];
    completions = 0;
    [query startWithCompletion:^(NSArray<NSNumber *> *channels, NSString *text) {
        completions++;
        found = channels;
        detail = text;
    }];
    SpinUntil(1, ^BOOL { return host.server.requests.count == 1; });
    start = [NSDate date];
    [host peerCloses];
    SpinUntil(1, ^BOOL { return completions > 0; });
    took = -start.timeIntervalSinceNow;
    Check(completions == 1 && !found && host.closes == 0 && took < 0.1,
        [NSString stringWithFormat:@"closed by the headphones first: no closeChannel, done in %.0f ms (%@)", took * 1000, detail]);

    // On a link: a runner cancelled during the query ends it at once, the query's late answer is ignored
    Headphones *headphones = [Headphones new];
    headphones.refused[@2] = @913;
    headphones.air = @[@1];
    headphones.airDelay = 1.0;
    HeadsetCommandLink *link = [[HeadsetCommandLink alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
    HeadsetCommandRunner *runner = [[HeadsetCommandRunner alloc] initWithLink:link commands:@[SPPCommand(@"a#0", @"5A 01", nil)]];
    __block BOOL ran = NO;
    [runner runWithCompletion:^(NSUInteger sent) { ran = YES; }];
    SpinUntil(2, ^BOOL { return [headphones.timeline containsObject:@"sdp"]; });
    BOOL openDuring = link.hasOpenChannel;
    [runner cancel];
    BOOL closingAtOnce = [headphones.timeline containsObject:@"psm1-close"];
    SpinUntil(1, ^BOOL { return !link.hasOpenChannel; });
    Spin(1.1);
    Check(openDuring && closingAtOnce && [headphones.timeline containsObject:@"psm1-closed"] && !link.hasOpenChannel && !ran &&
          headphones.lastAirQuery.completions == 1 && [headphones.openRequests isEqualToArray:@[@2]],
        [NSString stringWithFormat:@"runner cancelled during SDP: PSM 1 closed at once, link idle after the confirmation, no retry (%@)",
            [headphones.timeline componentsJoinedByString:@" "]]);

    // closeWithTimeout: on the link during the query waits for PSM 1 to close
    headphones = [Headphones new];
    headphones.refused[@2] = @913;
    headphones.air = @[@1];
    headphones.airDelay = 1.0;
    headphones.psm1AckDelay = 0.06;
    link = [[HeadsetCommandLink alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
    runner = [[HeadsetCommandRunner alloc] initWithLink:link commands:@[SPPCommand(@"a#0", @"5A 01", nil)]];
    [runner runWithCompletion:^(NSUInteger sent) {}];
    SpinUntil(2, ^BOOL { return [headphones.timeline containsObject:@"sdp"]; });
    __block BOOL linkClosed = NO;
    start = [NSDate date];
    [link closeWithTimeout:0.5 completion:^{
        linkClosed = YES;
        [headphones.timeline addObject:@"link-closed"];
    }];
    BOOL earlyDone = linkClosed;
    SpinUntil(1, ^BOOL { return linkClosed; });
    took = -start.timeIntervalSinceNow;
    NSString *timeline = [headphones.timeline componentsJoinedByString:@" "];
    Check(!earlyDone && linkClosed && [timeline hasSuffix:@"psm1-close psm1-closed link-closed"] && took < 0.3 && !link.hasOpenChannel,
        [NSString stringWithFormat:@"link closed during SDP: done after PSM 1's confirmation, %.0f ms (%@)", took * 1000, timeline]);
    [runner cancel];

    // HeadsetCommandSender closing during the query: the close answers once PSM 1 is closed
    headphones = [Headphones new];
    headphones.refused[@2] = @913;
    headphones.air = @[@1];
    headphones.airDelay = 1.0;
    UseHeadphones(headphones, 2.5);
    NSMutableDictionary<NSString *, HeadsetCommandReport *> *reports = [NSMutableDictionary dictionary];
    Send(@[SPPCommand(@"s#0", @"5A 01", nil)], reports, nil);
    SpinUntil(2, ^BOOL { return [headphones.timeline containsObject:@"sdp"]; });
    BOOL senderOpen = [HeadsetCommandSender hasOpenChannelToAddress:@"aa:bb:cc:dd:ee:01"];
    __block BOOL senderClosed = NO;
    [HeadsetCommandSender closeConnectionsToAddress:@"aa:bb:cc:dd:ee:01" completion:^{
        senderClosed = YES;
        [headphones.timeline addObject:@"sender-closed"];
    }];
    SpinUntil(1, ^BOOL { return senderClosed && reports.count > 0; });
    timeline = [headphones.timeline componentsJoinedByString:@" "];
    NSUInteger closedAt = [headphones.timeline indexOfObject:@"psm1-closed"], senderAt = [headphones.timeline indexOfObject:@"sender-closed"];
    Check(senderOpen && senderClosed && closedAt != NSNotFound && senderAt != NSNotFound && closedAt < senderAt &&
          reports[@"s#0"].outcome != HeadsetCommandOutcomeSent && ![HeadsetCommandSender hasOpenChannelToAddress:@"aa:bb:cc:dd:ee:01"],
        [NSString stringWithFormat:@"sender closed during SDP: answered after PSM 1 closed, the batch not sent (%@)", timeline]);
    Spin(1.1);
    [HeadsetCommandSender setTransportFactoryForTesting:nil];
}

static void TestCloseWhileSwitching(void) {
    printf("A close while the link switches channels waits for both channels' confirmations\n");
    // Channel 2 open, then a command for channel 3: 2 closes (confirmed after 100 ms) while 3 is asked for (answered after
    // 50 ms, then closed aside, confirmed after 200 ms). A close arriving meanwhile waits for 2 and 3
    Headphones *headphones = [Headphones new];
    headphones.openAnswerDelay = 0.05;
    headphones.closeAckDelays[@2] = @0.1;
    headphones.closeAckDelays[@3] = @0.2;
    HeadsetCommand *first = SPPCommand(@"w#0", @"5A 01", nil);
    first.channel = 2;
    HeadsetCommand *second = SPPCommand(@"w#1", @"5A 02", nil);
    second.channel = 3;
    HeadsetCommandLink *link = [[HeadsetCommandLink alloc] initWithSession:headphones device:[NSUUID UUID] address:@"aa:bb:cc:dd:ee:01"];
    HeadsetCommandRunner *runner = [[HeadsetCommandRunner alloc] initWithLink:link commands:@[first, second]];
    [runner runWithCompletion:^(NSUInteger sent) {}];
    SpinUntil(2, ^BOOL { return [headphones.timeline containsObject:@"open:3"]; });
    BOOL switching = [headphones.timeline containsObject:@"close:2"] && ![headphones.timeline containsObject:@"closed:2"];
    __block BOOL closed = NO;
    __block BOOL openAtDone = YES;
    [link closeWithTimeout:0.6 completion:^{
        closed = YES;
        openAtDone = link.hasOpenChannel;
        [headphones.timeline addObject:@"done"];
    }];
    SpinUntil(1.5, ^BOOL { return closed; });
    NSArray<NSString *> *timeline = headphones.timeline;
    NSUInteger closed2 = [timeline indexOfObject:@"closed:2"], closed3 = [timeline indexOfObject:@"closed:3"], done = [timeline indexOfObject:@"done"];
    Check(switching && closed && closed2 != NSNotFound && closed3 != NSNotFound && done != NSNotFound && closed2 < done && closed3 < done &&
          !openAtDone && [timeline containsObject:@"close:3"],
        [NSString stringWithFormat:@"2 closing, 3 answered first and closed aside: done only after closed:2 and closed:3 (%@)",
            [timeline componentsJoinedByString:@" "]]);
    [runner cancel];
    Spin(0.6);
}

#pragma mark StreamController

@interface FakeDevice : NSObject
@property (nonatomic) BOOL isConnected;
@property (nonatomic, copy) NSString *addressString;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy, nullable) NSArray *services;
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

static NSUInteger gStarts;
static void FakeStart(id self, SEL _cmd) { gStarts++; }

static Ivar RequiredIvar(id object, const char *name) {
    Ivar ivar = class_getInstanceVariable([object class], name);
    if (!ivar) {
        fprintf(stderr, "FATAL: %s ivar %s is missing; update this test\n", class_getName([object class]), name);
        exit(2);
    }
    return ivar;
}

static A2DPSource *Session(StreamController *controller) {
    return object_getIvar(controller, RequiredIvar(controller, "_session"));
}

static void TestStreamController(void) {
    printf("StreamController: the sender's channel closed before a session starts, and before a stop completes\n");
    method_setImplementation(class_getInstanceMethod(A2DPSource.class, @selector(start)), (IMP)FakeStart);

    gStarts = 0;
    StreamController *plain = [[StreamController alloc] initWithDevice:(IOBluetoothDevice *)[FakeDevice new] virtualDevice:YES];
    [plain connectNow];
    Check(gStarts == 1 && Session(plain), @"no sender channel: Connect starts the session at once (0 ms)");

    Headphones *headphones = [Headphones new];
    headphones.listed = 7;
    headphones.closeAckDelay = 0.05;
    UseHeadphones(headphones, 30);
    NSMutableDictionary<NSString *, HeadsetCommandReport *> *reports = [NSMutableDictionary dictionary];
    Send(@[SPPCommand(@"q#1", @"5A 01", nil)], reports, nil);
    SpinUntil(2, ^BOOL { return reports.count == 1; });
    gStarts = 0;
    StreamController *controller = [[StreamController alloc] initWithDevice:(IOBluetoothDevice *)[FakeDevice new] virtualDevice:YES];
    [controller connectNow];
    [controller connectNow];
    BOOL waited = gStarts == 0 && !Session(controller) && [headphones.timeline containsObject:@"close:7"];
    __block NSDictionary<NSString *, HeadsetCommandReport *> *held = nil;
    [controller sendCommands:@[SPPCommand(@"q#2", @"5A 02", nil)] systemState:nil reportCompletion:^(NSDictionary<NSString *, HeadsetCommandReport *> *r) { held = r; }];
    SpinUntil(1, ^BOOL { return gStarts > 0; });
    Check(waited && gStarts == 1 && Session(controller) && [headphones.timeline indexOfObject:@"closed:7"] != NSNotFound &&
          [headphones.openRequests isEqualToArray:@[@7]],
        [NSString stringWithFormat:@"sender channel open: Connect closes it, starts one session once bluetoothd confirmed, no reopen meanwhile (%@)",
            [headphones.timeline componentsJoinedByString:@" "]]);
    Check(!held, @"a batch asked for meanwhile waits for the session instead of reopening the channel");

    // Stopping: the completion only once the sender's channel is closed
    headphones = [Headphones new];
    headphones.listed = 7;
    headphones.closeAckDelay = 0.05;
    UseHeadphones(headphones, 30);
    StreamController *stopping = [[StreamController alloc] initWithDevice:(IOBluetoothDevice *)[FakeDevice new] virtualDevice:YES];
    reports = [NSMutableDictionary dictionary];
    Send(@[SPPCommand(@"q#1", @"5A 01", nil)], reports, nil);
    SpinUntil(2, ^BOOL { return reports.count == 1; });
    __block BOOL stopped = NO;
    [stopping stopWithCompletion:^{
        [headphones.timeline addObject:@"stopped"];
        stopped = YES;
    }];
    SpinUntil(1, ^BOOL { return stopped; });
    Check(stopped && [headphones.timeline indexOfObject:@"closed:7"] < [headphones.timeline indexOfObject:@"stopped"],
        [NSString stringWithFormat:@"stopWithCompletion: completes after the sender's channel is closed (%@)", [headphones.timeline componentsJoinedByString:@" "]]);

    // A call: the controls are ready on the macOS connection without their onConnect reads; by hand they still work
    NSArray *options = @[@{@"value": @"a", @"bytes": @"01"}, @{@"value": @"b", @"bytes": @"02"}];
    NSDictionary *root = @{@"format": @3, @"id": @"test.plugin", @"version": @"1.0.0", @"name": @"Test", @"controls": @[
        @{@"id": @"one", @"type": @"choice", @"name": @"One", @"options": options, @"set": @{@"body": @"10 {bytes}"},
          @"query": @{@"body": @"11", @"reply": @{@"match": @"91", @"field": @{@"offset": @1, @"type": @"u8"}}}},
    ]};
    HeadsetPlugin *plugin = [HeadsetPlugin pluginFromData:[NSJSONSerialization dataWithJSONObject:root options:0 error:NULL] languages:@[@"en"] appVersion:nil error:NULL];
    StreamController *quiet = [[StreamController alloc] initWithDevice:(IOBluetoothDevice *)[FakeDevice new] virtualDevice:YES];
    quiet.controlChannel.controls = plugin.controls ?: @[];
    [quiet systemLinkReadyRunningOnConnect:NO];
    BOOL quietReady = quiet.controlChannel.linkUp && quiet.controlChannel.queuedOperations == 0 && !quiet.controlChannel.busy;
    BOOL byHand = [quiet.controlChannel queryControl:@"test.plugin/one"];
    StreamController *loud = [[StreamController alloc] initWithDevice:(IOBluetoothDevice *)[FakeDevice new] virtualDevice:YES];
    loud.controlChannel.controls = plugin.controls ?: @[];
    [loud systemLinkReady];
    Check(quietReady && byHand && loud.controlChannel.queuedOperations == 1,
        @"during a call: controls ready without onConnect reads (0 queued, 1 otherwise), a read by hand still accepted");
    [quiet systemLinkLost];
    [loud systemLinkLost];
    [HeadsetCommandSender closeAllConnectionsWithCompletion:nil];
    Spin(0.3);
    [HeadsetCommandSender setTransportFactoryForTesting:nil];
}

int main(void) {
    @autoreleasepool {
        TestSDPBytes();
        TestSDPClient();
        TestRefresh();
        TestSender();
        TestOverAirCancel();
        TestCloseWhileSwitching();
        TestStreamController();
        if (gFailures) {
            printf("%d check(s) failed\n", gFailures);
            return 1;
        }
        printf("All checks passed\n");
        return 0;
    }
}
