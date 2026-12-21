// AVRCP frame test: an AvrcpController on one end of a socketpair (SOCK_STREAM, the way bluetoothd hands the channel over)
// with the test playing the headphones on the other end, byte for byte. No Bluetooth and no headphones involved.
// As target: UNIT INFO and SUBUNIT INFO; button presses (PASS THROUGH: every operation the engine names, press and
// release, an operation it has no name for, a frame carrying operation data); the headphones' vendor-dependent commands
// (GetCapabilities, RegisterNotification, GetPlayStatus, GetElementAttributes, SetAddressedPlayer, an unknown PDU, an unknown
// event, missing parameters) with the PDU echoed in the reply; every event the capability answer advertises being accepted when the
// headphones subscribe to it; the playback status notification (INTERIM, then one CHANGED per subscription).
// As controller: the capability query and its retry, the volume subscription and its renewal, absolute volume clamping,
// transaction labels not being reused while a reply is still pending.
// Stream framing: messages glued together or split across reads, an unknown opcode, an IPID header, a stray response.
// bazel test //tools/codectest:avrcp_frames (or bazel run); exit code is 0 when everything passes.
// AVRCP_TEST_VERBOSE=1 also prints the controller's log.
//
// The constants below are written out from the specifications (AVCTP 1.4, AV/C Digital Interface Command Set, AVRCP 1.6.2)
// instead of being shared with AvrcpController.m, so a wrong offset or value there cannot hide behind the same mistake here.

#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#import "AvrcpController.h"
#import "ClassicXPC.h"

enum {
    kCtControl = 0x0,
    kCtStatus = 0x1,
    kCtNotify = 0x3,
    kCtNotImplemented = 0x8,
    kCtAccepted = 0x9,
    kCtRejected = 0xA,
    kCtStable = 0xC,
    kCtChanged = 0xD,
    kCtInterim = 0xF,
};
enum { kOpcodeVendor = 0x00, kOpcodeUnitInfo = 0x30, kOpcodeSubunitInfo = 0x31, kOpcodePassThrough = 0x7C };
enum {
    kGetCapabilities = 0x10,
    kGetElementAttributes = 0x20,
    kGetPlayStatus = 0x30,
    kRegisterNotification = 0x31,
    kSetAbsoluteVolume = 0x50,
    kSetAddressedPlayer = 0x60,
    kUnassignedPdu = 0x7F,
};
enum { kEventPlaybackStatus = 0x01, kEventTrack = 0x02, kEventVolume = 0x0D, kUnassignedEvent = 0x7F };
enum { kErrorInvalidCommand = 0x00, kErrorInvalidParameter = 0x01, kStatusNoError = 0x04 };
enum { kStatusPlaying = 0x01, kStatusPaused = 0x02 };
static const uint8_t kPanel = 0x48;  // subunit type panel (0x09), subunit ID 0

static BOOL gVerbose;

#define EXPECT(condition, ...) do { BOOL ok_ = (condition); failures += !ok_; \
    printf("  [%s] %s\n", ok_ ? "PASS" : "FAIL", [NSString stringWithFormat:__VA_ARGS__].UTF8String); } while (0)

#define BYTES(...) ({ const uint8_t bytes_[] = { __VA_ARGS__ }; [NSData dataWithBytes:bytes_ length:sizeof(bytes_)]; })

static double Now(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

static NSString *Hex(NSData *data) {
    if (!data) return @"(nothing)";
    NSMutableString *text = [NSMutableString string];
    const uint8_t *bytes = data.bytes;
    for (NSUInteger i = 0; i < data.length; i++) [text appendFormat:@"%s%02X", i ? " " : "", bytes[i]];
    return text.length ? text : @"(empty)";
}

#pragma mark - Building and parsing messages

// AVCTP single packet: transaction label, command or response, profile ID 0x110E (A/V Remote Control), then the AV/C frame
static NSData *Avctp(uint8_t label, BOOL response, NSData *frame) {
    NSMutableData *packet = [NSMutableData dataWithData:BYTES((uint8_t)(label << 4 | (response ? 0x02 : 0x00)), 0x11, 0x0E)];
    [packet appendData:frame];
    return packet;
}

static NSData *PassThrough(uint8_t label, uint8_t operation, BOOL released) {
    return Avctp(label, NO, BYTES(kCtControl, kPanel, kOpcodePassThrough, (uint8_t)(operation | (released ? 0x80 : 0x00)), 0x00));
}

// Vendor-dependent frame with the Bluetooth SIG company ID: PDU ID, packet type (single), parameter length, parameters
static NSData *Vendor(uint8_t label, BOOL response, uint8_t ctype, uint8_t pdu, NSData *params) {
    NSMutableData *frame = [NSMutableData dataWithData:BYTES(ctype, kPanel, kOpcodeVendor, 0x00, 0x19, 0x58, pdu, 0x00,
                                                             (uint8_t)(params.length >> 8), (uint8_t)params.length)];
    [frame appendData:params];
    return Avctp(label, response, frame);
}

@interface Message : NSObject
@property (nonatomic) NSData *raw;
@property (nonatomic, readonly) uint8_t label;
@property (nonatomic, readonly) BOOL response;
@property (nonatomic, readonly) uint8_t ctype;
@property (nonatomic, readonly) uint8_t opcode;
// Vendor-dependent frames only
@property (nonatomic, readonly) uint8_t pdu;
@property (nonatomic, readonly) NSData *params;
@end

@implementation Message
- (const uint8_t *)bytes { return _raw.bytes; }
- (uint8_t)label { return self.bytes[0] >> 4; }
- (BOOL)response { return (self.bytes[0] & 0x02) != 0; }
- (uint8_t)ctype { return self.bytes[3] & 0x0F; }
- (uint8_t)opcode { return self.bytes[5]; }
- (uint8_t)pdu { return _raw.length >= 13 ? self.bytes[9] : 0xFF; }
- (NSData *)params { return _raw.length >= 13 ? [_raw subdataWithRange:NSMakeRange(13, _raw.length - 13)] : [NSData data]; }
@end

#pragma mark - The headphones' end of the channel

@interface Headphones : NSObject
@property (nonatomic, readonly) AvrcpController *controller;
@property (nonatomic, readonly) NSMutableArray<NSNumber *> *operations;
@property (nonatomic, readonly) NSMutableArray<NSNumber *> *volumes;
@property (nonatomic, readonly) BOOL closed;
- (void)write:(NSData *)bytes;
// The controller's next message, nil when none arrives in time (1 s for read)
- (nullable Message *)read;
- (nullable Message *)readWithin:(double)seconds;
- (void)spin:(double)seconds;
- (void)hangUp;
@end

@implementation Headphones {
    int _fd;
    NSMutableData *_inbox;
}

- (instancetype)init {
    if ((self = [super init])) {
        int fds[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
            perror("socketpair");
            exit(2);
        }
        _fd = fds[0];
        fcntl(_fd, F_SETFL, fcntl(_fd, F_GETFL) | O_NONBLOCK);
        _inbox = [NSMutableData data];
        _operations = [NSMutableArray array];
        _volumes = [NSMutableArray array];
        _controller = [[AvrcpController alloc] initWithSocket:[[L2CAPSocket alloc] initWithFD:fds[1] outMTU:672]];
        __weak typeof(self) weakSelf = self;
        _controller.logHandler = ^(NSString *message) {
            if (gVerbose) printf("      %s\n", message.UTF8String);
        };
        _controller.operationHandler = ^(AvrcpOperation operation) { [weakSelf.operations addObject:@(operation)]; };
        _controller.volumeHandler = ^(int volume) { [weakSelf.volumes addObject:@(volume)]; };
        _controller.closedHandler = ^{
            typeof(self) strongSelf = weakSelf;
            if (strongSelf) strongSelf->_closed = YES;
        };
    }
    return self;
}

- (void)dealloc {
    [_controller close];
    [self hangUp];
}

- (void)hangUp {
    if (_fd >= 0) close(_fd);
    _fd = -1;
}

- (void)write:(NSData *)bytes {
    if (send(_fd, bytes.bytes, bytes.length, 0) != (ssize_t)bytes.length) {
        perror("send");
        exit(2);
    }
}

// The controller reads and answers on the main queue, so waiting means running the main run loop
- (void)spin:(double)seconds {
    double end = Now() + seconds;
    while (Now() < end) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.002, true);
}

// Length of the first message in the inbox by the AV/C frame format, 0 while it is incomplete
- (NSUInteger)firstMessageLength {
    const uint8_t *bytes = _inbox.bytes;
    NSUInteger available = _inbox.length;
    if (available < 6) return 0;
    NSUInteger length;
    switch (bytes[5]) {
        case kOpcodeVendor:
            if (available < 13) return 0;
            length = 13 + (NSUInteger)(bytes[11] << 8 | bytes[12]);
            break;
        case kOpcodePassThrough:
            if (available < 8) return 0;
            length = 8 + bytes[7];
            break;
        case kOpcodeUnitInfo:
        case kOpcodeSubunitInfo:
            length = 11;
            break;
        default:
            length = available;
            break;
    }
    return length <= available ? length : 0;
}

- (Message *)readWithin:(double)seconds {
    double end = Now() + seconds;
    for (;;) {
        NSUInteger length = [self firstMessageLength];
        if (length) {
            Message *message = [Message new];
            message.raw = [_inbox subdataWithRange:NSMakeRange(0, length)];
            [_inbox replaceBytesInRange:NSMakeRange(0, length) withBytes:NULL length:0];
            return message;
        }
        uint8_t chunk[1024];
        ssize_t count = recv(_fd, chunk, sizeof(chunk), 0);
        if (count > 0) {
            [_inbox appendBytes:chunk length:(NSUInteger)count];
            continue;
        }
        if (Now() >= end) return nil;
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.002, true);
    }
}

- (Message *)read {
    return [self readWithin:1.0];
}

@end

// A stretch long enough for the controller to have answered if it was going to
static const double kQuietSeconds = 0.05;

// A vendor-dependent reply: a response on the same label, Bluetooth SIG company ID, the command's PDU echoed, single packet,
// parameter length matching what follows, and (when given) exactly these parameters
static BOOL IsVendorReply(Message *m, uint8_t label, uint8_t ctype, uint8_t pdu, NSData *params) {
    if (!m || m.raw.length < 13) return NO;
    const uint8_t *bytes = m.raw.bytes;
    if (!m.response || m.label != label || m.ctype != ctype || m.opcode != kOpcodeVendor) return NO;
    if (bytes[1] != 0x11 || bytes[2] != 0x0E || bytes[4] != kPanel) return NO;
    if (bytes[6] != 0x00 || bytes[7] != 0x19 || bytes[8] != 0x58) return NO;
    if (m.pdu != pdu || bytes[10] != 0x00) return NO;
    if ((NSUInteger)(bytes[11] << 8 | bytes[12]) != m.raw.length - 13) return NO;
    return !params || [m.params isEqualToData:params];
}

#pragma mark - As target

static int TestUnitInfo(void) {
    printf("UNIT INFO and SUBUNIT INFO\n");
    int failures = 0;
    Headphones *h = [Headphones new];
    [h write:Avctp(5, NO, BYTES(kCtStatus, 0xFF, kOpcodeUnitInfo, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF))];
    Message *m = [h read];
    // STABLE, unit type panel, company ID Bluetooth SIG, on the command's label with the response bit set
    NSData *expected = BYTES(0x52, 0x11, 0x0E, kCtStable, 0xFF, kOpcodeUnitInfo, 0x07, kPanel, 0x00, 0x19, 0x58);
    EXPECT([m.raw isEqualToData:expected], @"UNIT INFO answered as a panel unit (%@)", Hex(m.raw));
    [h write:Avctp(6, NO, BYTES(kCtStatus, 0xFF, kOpcodeSubunitInfo, 0x07, 0xFF, 0xFF, 0xFF, 0xFF))];
    m = [h read];
    expected = BYTES(0x62, 0x11, 0x0E, kCtStable, 0xFF, kOpcodeSubunitInfo, 0x07, kPanel, 0xFF, 0xFF, 0xFF);
    EXPECT([m.raw isEqualToData:expected], @"SUBUNIT INFO answered with one panel subunit (%@)", Hex(m.raw));
    return failures;
}

static int TestButtons(void) {
    printf("Button presses (PASS THROUGH)\n");
    int failures = 0;
    Headphones *h = [Headphones new];
    const uint8_t operations[] = { AvrcpOperationVolumeUp, AvrcpOperationVolumeDown, AvrcpOperationPlay, AvrcpOperationStop,
                                   AvrcpOperationPause, AvrcpOperationForward, AvrcpOperationBackward };
    for (size_t i = 0; i < sizeof(operations); i++) {
        uint8_t operation = operations[i], label = (uint8_t)i;
        [h.operations removeAllObjects];
        [h write:PassThrough(label, operation, NO)];
        Message *pressed = [h read];
        NSData *accepted = Avctp(label, YES, BYTES(kCtAccepted, kPanel, kOpcodePassThrough, operation, 0x00));
        [h write:PassThrough(label, operation, YES)];
        Message *released = [h read];
        NSData *acceptedRelease = Avctp(label, YES, BYTES(kCtAccepted, kPanel, kOpcodePassThrough, (uint8_t)(operation | 0x80), 0x00));
        EXPECT([pressed.raw isEqualToData:accepted] && [released.raw isEqualToData:acceptedRelease] && [h.operations isEqual:@[@(operation)]],
               @"0x%02X: press and release both ACCEPTED, reported once on press (press %@, release %@, reported %lu)", operation,
               Hex(pressed.raw), Hex(released.raw), (unsigned long)h.operations.count);
    }

    // An operation the engine has no name for (fast forward) is still acknowledged and passed up; the app logs and ignores it
    [h.operations removeAllObjects];
    [h write:PassThrough(1, 0x49, NO)];
    Message *m = [h read];
    EXPECT(m.response && m.ctype == kCtAccepted && [h.operations isEqual:@[@0x49]], @"unnamed operation 0x49 ACCEPTED and passed up (%@)", Hex(m.raw));

    // Operation data after the operation (vendor unique, 0x7E, with 5 bytes) belongs to the same frame: the reply carries it
    // back, and the press glued behind it is still read as a frame of its own
    [h.operations removeAllObjects];
    NSMutableData *glued = [NSMutableData dataWithData:Avctp(2, NO, BYTES(kCtControl, kPanel, kOpcodePassThrough, 0x7E, 0x05, 0x00, 0x19, 0x58, 0x00, 0x01))];
    [glued appendData:PassThrough(3, AvrcpOperationPlay, NO)];
    [h write:glued];
    Message *vendorUnique = [h read], *play = [h read];
    NSData *expected = Avctp(2, YES, BYTES(kCtAccepted, kPanel, kOpcodePassThrough, 0x7E, 0x05, 0x00, 0x19, 0x58, 0x00, 0x01));
    EXPECT([vendorUnique.raw isEqualToData:expected], @"operation data is echoed in the reply (%@)", Hex(vendorUnique.raw));
    EXPECT(play.label == 3 && play.ctype == kCtAccepted && [h.operations isEqual:(@[@0x7E, @(AvrcpOperationPlay)])],
           @"the press behind it is answered and reported separately (%@)", Hex(play.raw));
    return failures;
}

static int TestTargetCommands(void) {
    printf("Vendor-dependent commands from the headphones\n");
    int failures = 0;
    Headphones *h = [Headphones new];

    [h write:Vendor(1, NO, kCtStatus, kGetCapabilities, BYTES(0x02))];
    Message *m = [h read];
    EXPECT(IsVendorReply(m, 1, kCtStable, kGetCapabilities, BYTES(0x02, 0x01, 0x00, 0x19, 0x58)), @"GetCapabilities(company ID): Bluetooth SIG (%@)", Hex(m.raw));

    [h write:Vendor(2, NO, kCtStatus, kGetCapabilities, BYTES(0x03))];
    m = [h read];
    NSData *events = [NSData data];
    BOOL listed = IsVendorReply(m, 2, kCtStable, kGetCapabilities, nil) && m.params.length >= 2 && ((const uint8_t *)m.params.bytes)[0] == 0x03 &&
                  ((const uint8_t *)m.params.bytes)[1] == m.params.length - 2;
    if (listed) events = [m.params subdataWithRange:NSMakeRange(2, m.params.length - 2)];
    BOOL hasStatus = NO, hasTrack = NO;
    for (NSUInteger i = 0; i < events.length; i++) {
        hasStatus |= ((const uint8_t *)events.bytes)[i] == kEventPlaybackStatus;
        hasTrack |= ((const uint8_t *)events.bytes)[i] == kEventTrack;
    }
    EXPECT(listed && hasStatus && hasTrack, @"GetCapabilities(events): a well-formed list with playback status and track changed (%@)", Hex(m.raw));

    // Whatever the list advertises, the headphones may subscribe to (on a channel of its own: a playback status
    // subscription left open here would put a CHANGED in front of the replies checked further down)
    Headphones *subscriber = [Headphones new];
    for (NSUInteger i = 0; i < events.length; i++) {
        uint8_t event = ((const uint8_t *)events.bytes)[i], label = (uint8_t)(3 + i);
        [subscriber write:Vendor(label, NO, kCtNotify, kRegisterNotification, BYTES(event, 0x00, 0x00, 0x00, 0x00))];
        m = [subscriber read];
        EXPECT(IsVendorReply(m, label, kCtInterim, kRegisterNotification, nil) && m.params.length >= 1 && ((const uint8_t *)m.params.bytes)[0] == event,
               @"advertised event 0x%02X: subscription answered INTERIM (%@)", event, Hex(m.raw));
    }

    [h write:Vendor(1, NO, kCtNotify, kRegisterNotification, BYTES(kEventTrack, 0x00, 0x00, 0x00, 0x00))];
    m = [h read];
    // Browsing is not supported: an all-zero identifier means "a track is selected"
    EXPECT(IsVendorReply(m, 1, kCtInterim, kRegisterNotification, BYTES(kEventTrack, 0, 0, 0, 0, 0, 0, 0, 0)), @"track changed: INTERIM with an all-zero identifier (%@)", Hex(m.raw));

    [h write:Vendor(2, NO, kCtNotify, kRegisterNotification, BYTES(kUnassignedEvent, 0x00, 0x00, 0x00, 0x00))];
    m = [h read];
    EXPECT(IsVendorReply(m, 2, kCtRejected, kRegisterNotification, BYTES(kErrorInvalidParameter)), @"unknown event: REJECTED, invalid parameter (%@)", Hex(m.raw));

    [h write:Vendor(3, NO, kCtStatus, kGetCapabilities, BYTES(0x7F))];
    m = [h read];
    EXPECT(IsVendorReply(m, 3, kCtRejected, kGetCapabilities, BYTES(kErrorInvalidParameter)), @"unknown capability: REJECTED, invalid parameter (%@)", Hex(m.raw));

    [h write:Vendor(4, NO, kCtStatus, kGetCapabilities, [NSData data])];
    m = [h read];
    EXPECT(IsVendorReply(m, 4, kCtRejected, kGetCapabilities, BYTES(kErrorInvalidParameter)), @"GetCapabilities without parameters: REJECTED, invalid parameter (%@)", Hex(m.raw));

    [h write:Vendor(5, NO, kCtStatus, kGetPlayStatus, [NSData data])];
    m = [h read];
    // Track length and position unknown
    EXPECT(IsVendorReply(m, 5, kCtStable, kGetPlayStatus, BYTES(0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, kStatusPaused)), @"GetPlayStatus: paused before any sound (%@)", Hex(m.raw));
    h.controller.playing = YES;
    [h write:Vendor(6, NO, kCtStatus, kGetPlayStatus, [NSData data])];
    m = [h read];
    EXPECT(IsVendorReply(m, 6, kCtStable, kGetPlayStatus, BYTES(0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, kStatusPlaying)), @"GetPlayStatus: playing once the engine says so (%@)", Hex(m.raw));

    // Identifier 0 (the current track), no attribute IDs (all of them)
    [h write:Vendor(7, NO, kCtStatus, kGetElementAttributes, BYTES(0, 0, 0, 0, 0, 0, 0, 0, 0))];
    m = [h read];
    EXPECT(IsVendorReply(m, 7, kCtStable, kGetElementAttributes, BYTES(0x00)), @"GetElementAttributes: no attributes (%@)", Hex(m.raw));

    [h write:Vendor(8, NO, kCtControl, kUnassignedPdu, BYTES(0x00))];
    m = [h read];
    EXPECT(IsVendorReply(m, 8, kCtRejected, kUnassignedPdu, BYTES(kErrorInvalidCommand)), @"unknown PDU 0x%02X: REJECTED with that PDU, invalid command (%@)", kUnassignedPdu, Hex(m.raw));

    // Choosing the player the "addressed player changed" notification names (ID 1): ACCEPTED, status 0x04 (completed without error)
    [h write:Vendor(9, NO, kCtControl, kSetAddressedPlayer, BYTES(0x00, 0x01))];
    m = [h read];
    EXPECT(IsVendorReply(m, 9, kCtAccepted, kSetAddressedPlayer, BYTES(kStatusNoError)), @"SetAddressedPlayer(1): ACCEPTED without error (%@)", Hex(m.raw));
    return failures;
}

static int TestPlaybackStatus(void) {
    printf("Playback status notification\n");
    int failures = 0;
    Headphones *h = [Headphones new];
    NSData *subscribe = BYTES(kEventPlaybackStatus, 0x00, 0x00, 0x00, 0x00);

    [h write:Vendor(7, NO, kCtNotify, kRegisterNotification, subscribe)];
    Message *m = [h read];
    EXPECT(IsVendorReply(m, 7, kCtInterim, kRegisterNotification, BYTES(kEventPlaybackStatus, kStatusPaused)), @"subscription answered INTERIM with the current status (%@)", Hex(m.raw));
    EXPECT([h readWithin:kQuietSeconds] == nil, @"nothing more while the status does not change");

    h.controller.playing = YES;
    m = [h read];
    EXPECT(IsVendorReply(m, 7, kCtChanged, kRegisterNotification, BYTES(kEventPlaybackStatus, kStatusPlaying)), @"a change is sent as CHANGED on the subscription's label (%@)", Hex(m.raw));

    // One CHANGED per subscription: the headphones have to subscribe again to hear about the next change
    h.controller.playing = NO;
    m = [h readWithin:kQuietSeconds];
    EXPECT(m == nil, @"a second change without a new subscription sends nothing (%@)", Hex(m.raw));

    [h write:Vendor(9, NO, kCtNotify, kRegisterNotification, subscribe)];
    m = [h read];
    EXPECT(IsVendorReply(m, 9, kCtInterim, kRegisterNotification, BYTES(kEventPlaybackStatus, kStatusPaused)), @"subscribing again: INTERIM with the status as it is now (%@)", Hex(m.raw));
    h.controller.playing = NO;
    m = [h readWithin:kQuietSeconds];
    EXPECT(m == nil, @"setting the same status again sends nothing (%@)", Hex(m.raw));
    h.controller.playing = YES;
    m = [h read];
    EXPECT(IsVendorReply(m, 9, kCtChanged, kRegisterNotification, BYTES(kEventPlaybackStatus, kStatusPlaying)), @"the next change goes out on the new label (%@)", Hex(m.raw));
    return failures;
}

#pragma mark - As controller

static int TestVolume(void) {
    printf("Absolute volume (as controller)\n");
    int failures = 0;
    Headphones *h = [Headphones new];
    [h.controller start];
    Message *query = [h read];
    EXPECT(query && !query.response && query.ctype == kCtStatus && query.pdu == kGetCapabilities && [query.params isEqualToData:BYTES(0x03)],
           @"start asks the headphones for their supported events (%@)", Hex(query.raw));
    EXPECT(!h.controller.absoluteVolumeSupported, @"no absolute volume before the headphones answer");

    [h write:Vendor(query.label, YES, kCtStable, kGetCapabilities, BYTES(0x03, 0x02, kEventPlaybackStatus, kEventVolume))];
    Message *subscription = [h read];
    EXPECT(subscription && !subscription.response && subscription.ctype == kCtNotify && subscription.pdu == kRegisterNotification &&
               [subscription.params isEqualToData:BYTES(kEventVolume, 0x00, 0x00, 0x00, 0x00)] && h.controller.absoluteVolumeSupported,
           @"headphones listing the volume event: subscribes to it (%@)", Hex(subscription.raw));

    [h write:Vendor(subscription.label, YES, kCtInterim, kRegisterNotification, BYTES(kEventVolume, 0x40))];
    Message *m = [h readWithin:kQuietSeconds];
    EXPECT(m == nil && [h.volumes isEqual:@[@0x40]], @"INTERIM reports the initial volume and keeps the subscription (%@, %lu reported)", Hex(m.raw), (unsigned long)h.volumes.count);

    // The top bit of the volume byte is reserved
    [h write:Vendor(subscription.label, YES, kCtChanged, kRegisterNotification, BYTES(kEventVolume, 0x85))];
    Message *renewal = [h read];
    EXPECT([h.volumes isEqual:(@[@0x40, @0x05])] && renewal && !renewal.response && renewal.ctype == kCtNotify && renewal.pdu == kRegisterNotification,
           @"CHANGED reports the new volume (7 bits) and subscribes again (%@)", Hex(renewal.raw));
    [h write:Vendor(renewal.label, YES, kCtInterim, kRegisterNotification, BYTES(kEventVolume, 0x05))];
    [h spin:kQuietSeconds];

    const int requested[] = { 64, 200, -3 };
    const uint8_t sent[] = { 0x40, 0x7F, 0x00 };
    for (size_t i = 0; i < sizeof(sent); i++) {
        [h.controller setAbsoluteVolume:requested[i]];
        m = [h read];
        EXPECT(m && !m.response && m.ctype == kCtControl && m.pdu == kSetAbsoluteVolume && [m.params isEqualToData:BYTES(sent[i])],
               @"setAbsoluteVolume:%d sends 0x%02X (%@)", requested[i], sent[i], Hex(m.raw));
        if (m) [h write:Vendor(m.label, YES, kCtAccepted, kSetAbsoluteVolume, BYTES(sent[i]))];
    }
    [h spin:kQuietSeconds];

    // Labels are 4 bits and the volume subscription keeps one waiting: 20 more commands, each answered before the next is
    // sent (the controller reads the answer on the main queue, hence the spin), must go around it
    BOOL reused = NO, complete = YES;
    for (int i = 0; i < 20; i++) {
        [h.controller setAbsoluteVolume:i];
        m = [h read];
        if (!m) {
            complete = NO;
            break;
        }
        reused |= m.label == renewal.label;
        [h write:Vendor(m.label, YES, kCtAccepted, kSetAbsoluteVolume, BYTES((uint8_t)i))];
        [h spin:0.01];
    }
    EXPECT(complete && !reused, @"the label of the pending volume subscription (%u) is not reused by later commands", renewal.label);
    [h write:Vendor(renewal.label, YES, kCtChanged, kRegisterNotification, BYTES(kEventVolume, 0x22))];
    m = [h read];
    EXPECT([h.volumes.lastObject isEqual:@0x22] && m.pdu == kRegisterNotification, @"and the subscription still delivers afterwards (%@)", Hex(m.raw));

    Headphones *plain = [Headphones new];
    [plain.controller start];
    query = [plain read];
    if (query) [plain write:Vendor(query.label, YES, kCtStable, kGetCapabilities, BYTES(0x03, 0x01, kEventPlaybackStatus))];
    m = [plain readWithin:kQuietSeconds];
    [plain.controller setAbsoluteVolume:50];
    Message *volume = [plain readWithin:kQuietSeconds];
    EXPECT(query && m == nil && volume == nil && !plain.controller.absoluteVolumeSupported,
           @"headphones without the volume event: no subscription, setAbsoluteVolume sends nothing (%@, %@)", Hex(m.raw), Hex(volume.raw));
    return failures;
}

static int TestCapabilityRetry(void) {
    printf("Capability query retry\n");
    int failures = 0;
    Headphones *h = [Headphones new];
    [h.controller start];
    Message *first = [h read];
    double asked = Now();
    // Headphones that are busy when the channel opens never answer the first query
    Message *second = [h readWithin:2.5];
    double waited = Now() - asked;
    EXPECT(first && second && !second.response && second.pdu == kGetCapabilities && [second.params isEqualToData:BYTES(0x03)] && waited >= 1.0 && waited <= 2.2,
           @"an unanswered query is sent again (after %.2f s: %@)", waited, Hex(second.raw));
    if (second) [h write:Vendor(second.label, YES, kCtStable, kGetCapabilities, BYTES(0x03, 0x01, kEventVolume))];
    Message *subscription = [h read];
    EXPECT(subscription.pdu == kRegisterNotification && h.controller.absoluteVolumeSupported, @"the answer to the second query starts volume sync (%@)", Hex(subscription.raw));
    return failures;
}

#pragma mark - Stream framing

static int TestFraming(void) {
    printf("Stream framing\n");
    int failures = 0;
    Headphones *h = [Headphones new];

    NSMutableData *glued = [NSMutableData dataWithData:PassThrough(1, AvrcpOperationPause, NO)];
    [glued appendData:Avctp(2, NO, BYTES(kCtStatus, 0xFF, kOpcodeUnitInfo, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF))];
    [glued appendData:Vendor(3, NO, kCtStatus, kGetPlayStatus, [NSData data])];
    [h write:glued];
    Message *a = [h read], *b = [h read], *c = [h read];
    EXPECT(a.label == 1 && a.opcode == kOpcodePassThrough && b.label == 2 && b.opcode == kOpcodeUnitInfo && c.label == 3 && c.opcode == kOpcodeVendor &&
               [h readWithin:kQuietSeconds] == nil,
           @"three messages in one read: three replies, in order (%@ | %@ | %@)", Hex(a.raw), Hex(b.raw), Hex(c.raw));

    [h.operations removeAllObjects];
    NSData *press = PassThrough(4, AvrcpOperationForward, NO);
    [h write:[press subdataWithRange:NSMakeRange(0, 5)]];
    Message *early = [h readWithin:kQuietSeconds];
    [h write:[press subdataWithRange:NSMakeRange(5, press.length - 5)]];
    Message *m = [h read];
    EXPECT(early == nil && m.label == 4 && m.ctype == kCtAccepted && [h.operations isEqual:@[@(AvrcpOperationForward)]] && [h readWithin:kQuietSeconds] == nil,
           @"a press split across two reads: one reply, one report, once complete (%@)", Hex(m.raw));

    NSData *command = Vendor(5, NO, kCtNotify, kRegisterNotification, BYTES(kEventTrack, 0x00, 0x00, 0x00, 0x00));
    const NSUInteger cuts[] = { 4, 10, 14, command.length };
    NSUInteger from = 0;
    BOOL answeredEarly = NO;
    for (size_t i = 0; i < sizeof(cuts) / sizeof(cuts[0]); i++) {
        if (i) answeredEarly |= [h readWithin:kQuietSeconds] != nil;
        [h write:[command subdataWithRange:NSMakeRange(from, cuts[i] - from)]];
        from = cuts[i];
    }
    m = [h read];
    EXPECT(!answeredEarly && m.label == 5 && m.opcode == kOpcodeVendor && [h readWithin:kQuietSeconds] == nil,
           @"a vendor-dependent command split in four (header, PDU head, parameters): one reply once complete (%@)", Hex(m.raw));

    // An opcode the controller does not implement (POWER, 0xB2) is mirrored back as NOT IMPLEMENTED
    [h write:Avctp(6, NO, BYTES(kCtControl, kPanel, 0xB2, 0x70))];
    m = [h read];
    EXPECT([m.raw isEqualToData:Avctp(6, YES, BYTES(kCtNotImplemented, kPanel, 0xB2, 0x70))], @"unknown opcode: NOT IMPLEMENTED (%@)", Hex(m.raw));

    // IPID set: the peer rejects the profile ID; the packet is its 3-byte header only and gets no answer
    [h write:BYTES(0x73, 0x11, 0x0E)];
    Message *afterIpid = [h readWithin:kQuietSeconds];
    // A response nobody is waiting for is dropped
    [h write:Vendor(9, YES, kCtAccepted, kSetAbsoluteVolume, BYTES(0x10))];
    Message *afterStray = [h readWithin:kQuietSeconds];
    [h.operations removeAllObjects];
    [h write:PassThrough(8, AvrcpOperationBackward, NO)];
    m = [h read];
    EXPECT(afterIpid == nil && afterStray == nil && m.label == 8 && m.ctype == kCtAccepted && [h.operations isEqual:@[@(AvrcpOperationBackward)]],
           @"an IPID header and a stray response are ignored, and the next press is still handled (%@)", Hex(m.raw));

    [h hangUp];
    double end = Now() + 1.0;
    while (!h.closed && Now() < end) [h spin:0.002];
    EXPECT(h.closed, @"the headphones closing the channel is reported");
    return failures;
}

int main(void) {
    @autoreleasepool {
        gVerbose = getenv("AVRCP_TEST_VERBOSE") != NULL;
        double began = Now();
        int failures = 0;
        failures += TestUnitInfo();
        failures += TestButtons();
        failures += TestTargetCommands();
        failures += TestPlaybackStatus();
        failures += TestVolume();
        failures += TestCapabilityRetry();
        failures += TestFraming();
        printf("%s: %d failure%s, %.1f s\n", failures ? "FAILED" : "ALL PASSED", failures, failures == 1 ? "" : "s", Now() - began);
        return failures ? 1 : 0;
    }
}
