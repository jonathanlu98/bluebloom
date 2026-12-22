#import "SDPLookup.h"
#import "BBLog.h"
#include <mach/mach_time.h>
#include <unistd.h>

const uint16_t SDPLookupPSM = 0x0001;
const NSUInteger SDPLookupMaxAttributeBytes = 16384;
const NSUInteger SDPLookupMaxRounds = 16;
const double SDPLookupDefaultTimeout = 2.0;
const NSUInteger SDPLookupMaxContinuationBytes = 16;

// PDU IDs (Core Vol 3 Part B 4.2)
enum {
    kPDUErrorResponse = 0x01,
    kPDUServiceSearchAttributeRequest = 0x06,
    kPDUServiceSearchAttributeResponse = 0x07,
};
// Data element types (Core Vol 3 Part B 3.2)
enum {
    kTypeNil = 0,
    kTypeUInt = 1,
    kTypeInt = 2,
    kTypeUUID = 3,
    kTypeText = 4,
    kTypeBool = 5,
    kTypeSequence = 6,
    kTypeAlternative = 7,
    kTypeURL = 8,
};
static const uint16_t kAttributeProtocolDescriptorList = 0x0004;
static const uint16_t kProtocolRFCOMM = 0x0003;
static const uint16_t kSerialPortService = 0x1101;
static const uint16_t kDefaultMaxBytes = 0x0200;
// Sequences nested deeper than this are refused (a record is at most four deep: lists, record, protocol list, descriptor)
static const int kMaxDepth = 8;
// How long a closed PSM 1 channel waits for bluetoothd to confirm before the answer is given anyway
static const double kCloseConfirmSeconds = 0.3;

typedef struct {
    const uint8_t *bytes;
    size_t length;
} Span;

// One data element at the start of span: its type, its value and the bytes it takes in all. NO when its header or value does
// not fit, or its size descriptor is not allowed for its type
static BOOL ReadElement(Span span, uint8_t *type, Span *value, size_t *total) {
    if (span.length < 1) return NO;
    uint8_t header = span.bytes[0];
    uint8_t t = header >> 3, size = header & 7;
    if (t > kTypeURL) return NO;
    size_t headerLength = 1, length = 0;
    if (t == kTypeNil) {
        if (size != 0) return NO;
    } else if (size <= 4) {
        // Sequences, alternatives, text and URLs always carry their length
        if (t == kTypeSequence || t == kTypeAlternative || t == kTypeText || t == kTypeURL) return NO;
        if (t == kTypeBool && size != 0) return NO;
        if (t == kTypeUUID && size != 1 && size != 2 && size != 4) return NO;
        length = (size_t)1 << size;
    } else if (size == 5) {
        if (span.length < 2) return NO;
        length = span.bytes[1];
        headerLength = 2;
    } else if (size == 6) {
        if (span.length < 3) return NO;
        length = (size_t)span.bytes[1] << 8 | span.bytes[2];
        headerLength = 3;
    } else {
        if (span.length < 5) return NO;
        length = (size_t)span.bytes[1] << 24 | (size_t)span.bytes[2] << 16 | (size_t)span.bytes[3] << 8 | span.bytes[4];
        headerLength = 5;
    }
    if (length > span.length - headerLength) return NO;
    *type = t;
    value->bytes = span.bytes + headerLength;
    value->length = length;
    *total = headerLength + length;
    return YES;
}

static Span Advance(Span span, size_t by) {
    return (Span){span.bytes + by, span.length - by};
}

// 16-bit form of a UUID value (2, 4, or 16 bytes on the Bluetooth base UUID); 0 for any other
static uint16_t UUID16(Span value) {
    static const uint8_t base[12] = {0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB};
    if (value.length == 2) return (uint16_t)(value.bytes[0] << 8 | value.bytes[1]);
    if (value.length == 4 && value.bytes[0] == 0 && value.bytes[1] == 0) return (uint16_t)(value.bytes[2] << 8 | value.bytes[3]);
    if (value.length == 16 && value.bytes[0] == 0 && value.bytes[1] == 0 && memcmp(value.bytes + 4, base, sizeof(base)) == 0) {
        return (uint16_t)(value.bytes[2] << 8 | value.bytes[3]);
    }
    return 0;
}

// The RFCOMM channel a list of protocol descriptors (a ProtocolDescriptorList, or one alternative of it) names: 1–30, 0 when
// it names none, -1 when it is malformed
static int ChannelInProtocolList(Span list, int depth) {
    if (depth > kMaxDepth) return -1;
    int found = 0;
    while (list.length > 0) {
        uint8_t type;
        Span descriptor;
        size_t total;
        if (!ReadElement(list, &type, &descriptor, &total)) return -1;
        list = Advance(list, total);
        if (type != kTypeSequence) return -1;
        uint8_t uuidType;
        Span uuid;
        size_t uuidTotal;
        if (!ReadElement(descriptor, &uuidType, &uuid, &uuidTotal) || uuidType != kTypeUUID) return -1;
        Span parameters = Advance(descriptor, uuidTotal);
        // Every parameter has to be a well-formed element, whatever the protocol
        Span walk = parameters;
        while (walk.length > 0) {
            uint8_t parameterType;
            Span parameter;
            size_t parameterTotal;
            if (!ReadElement(walk, &parameterType, &parameter, &parameterTotal)) return -1;
            walk = Advance(walk, parameterTotal);
        }
        if (found || UUID16(uuid) != kProtocolRFCOMM) continue;
        uint8_t channelType;
        Span channel;
        size_t channelTotal;
        // RFCOMM's one parameter is its server channel, a uint8
        if (!ReadElement(parameters, &channelType, &channel, &channelTotal)) continue;
        if (channelType != kTypeUInt || channel.length != 1) continue;
        uint8_t number = channel.bytes[0];
        if (number >= 1 && number <= 30) found = number;
    }
    return found;
}

// The channel attribute 0x0004 of one record names (see ChannelInProtocolList); a ProtocolDescriptorList may be an alternative
// of several lists, then the first that names one counts
static int ChannelInProtocolDescriptorList(uint8_t type, Span value, int depth) {
    if (type == kTypeSequence) return ChannelInProtocolList(value, depth + 1);
    if (type != kTypeAlternative) return -1;
    int found = 0;
    while (value.length > 0) {
        uint8_t alternativeType;
        Span alternative;
        size_t total;
        if (!ReadElement(value, &alternativeType, &alternative, &total) || alternativeType != kTypeSequence) return -1;
        value = Advance(value, total);
        int channel = ChannelInProtocolList(alternative, depth + 2);
        if (channel < 0) return -1;
        if (!found) found = channel;
    }
    return found;
}

@implementation SDPLookupBytes

+ (NSData *)serviceUUIDFromText:(NSString *)uuidText {
    if (!uuidText.length) {
        uint8_t spp[2] = {kSerialPortService >> 8, kSerialPortService & 0xFF};
        return [NSData dataWithBytes:spp length:2];
    }
    if (uuidText.length == 4) {
        // Exactly four hexadecimal digits: no sign, blank or 0x (NSScanner would take those)
        unsigned value = 0;
        for (NSUInteger i = 0; i < 4; i++) {
            unichar c = [uuidText characterAtIndex:i];
            unsigned digit;
            if (c >= '0' && c <= '9') digit = c - '0';
            else if (c >= 'a' && c <= 'f') digit = c - 'a' + 10;
            else if (c >= 'A' && c <= 'F') digit = c - 'A' + 10;
            else return nil;
            value = value << 4 | digit;
        }
        uint8_t short16[2] = {(uint8_t)(value >> 8), (uint8_t)value};
        return [NSData dataWithBytes:short16 length:2];
    }
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidText];
    if (!uuid) return nil;
    uuid_t bytes;
    [uuid getUUIDBytes:bytes];
    return [NSData dataWithBytes:bytes length:16];
}

+ (NSData *)serviceSearchAttributeRequestWithTransaction:(uint16_t)transaction serviceUUID:(NSData *)uuid maxBytes:(uint16_t)maxBytes
                                            continuation:(NSData *)continuation {
    if (uuid.length != 2 && uuid.length != 16) return nil;
    NSData *state = continuation.length ? continuation : [NSData dataWithBytes:"\0" length:1];
    const uint8_t *stateBytes = state.bytes;
    if (stateBytes[0] > SDPLookupMaxContinuationBytes || state.length != 1 + (NSUInteger)stateBytes[0]) return nil;
    NSMutableData *parameters = [NSMutableData data];
    // ServiceSearchPattern: a sequence of one UUID (0x19: 16 bits, 0x1C: 128 bits)
    uint8_t pattern[3] = {0x35, (uint8_t)(1 + uuid.length), uuid.length == 2 ? 0x19 : 0x1C};
    [parameters appendBytes:pattern length:sizeof(pattern)];
    [parameters appendData:uuid];
    uint8_t max[2] = {(uint8_t)(maxBytes >> 8), (uint8_t)maxBytes};
    [parameters appendBytes:max length:2];
    // AttributeIDList: a sequence of one uint16, ProtocolDescriptorList
    uint8_t attributes[5] = {0x35, 0x03, 0x09, kAttributeProtocolDescriptorList >> 8, kAttributeProtocolDescriptorList & 0xFF};
    [parameters appendBytes:attributes length:sizeof(attributes)];
    [parameters appendData:state];
    NSMutableData *pdu = [NSMutableData dataWithCapacity:5 + parameters.length];
    uint8_t header[5] = {kPDUServiceSearchAttributeRequest, (uint8_t)(transaction >> 8), (uint8_t)transaction,
                         (uint8_t)(parameters.length >> 8), (uint8_t)parameters.length};
    [pdu appendBytes:header length:5];
    [pdu appendData:parameters];
    return pdu;
}

+ (NSArray<NSNumber *> *)rfcommChannelsInAttributeLists:(NSData *)attributeLists {
    Span all = {attributeLists.bytes, attributeLists.length};
    uint8_t type;
    Span records;
    size_t total;
    // Exactly one sequence, of records
    if (!ReadElement(all, &type, &records, &total) || type != kTypeSequence || total != all.length) return @[];
    NSMutableArray<NSNumber *> *channels = [NSMutableArray array];
    while (records.length > 0) {
        uint8_t recordType;
        Span record;
        size_t recordTotal;
        if (!ReadElement(records, &recordType, &record, &recordTotal) || recordType != kTypeSequence) return @[];
        records = Advance(records, recordTotal);
        int channel = 0;
        // Attribute ID (uint16), value; pairs to the end of the record
        while (record.length > 0) {
            uint8_t idType, valueType;
            Span idValue, value;
            size_t idTotal, valueTotal;
            if (!ReadElement(record, &idType, &idValue, &idTotal) || idType != kTypeUInt || idValue.length != 2) return @[];
            record = Advance(record, idTotal);
            if (!ReadElement(record, &valueType, &value, &valueTotal)) return @[];
            record = Advance(record, valueTotal);
            uint16_t attribute = (uint16_t)(idValue.bytes[0] << 8 | idValue.bytes[1]);
            if (attribute != kAttributeProtocolDescriptorList) continue;
            int found = ChannelInProtocolDescriptorList(valueType, value, 1);
            if (found < 0) return @[];
            if (!channel) channel = found;
        }
        if (channel) [channels addObject:@(channel)];
    }
    return channels;
}

+ (uint8_t)firstRFCOMMChannelInAttributeLists:(NSData *)attributeLists {
    return (uint8_t)[self rfcommChannelsInAttributeLists:attributeLists].firstObject.unsignedIntValue;
}

@end

static double MonotonicMs(void) {
    return BBTicksToSeconds(mach_absolute_time()) * 1000.0;
}

@implementation SDPChannelQuery {
    L2CAPSocket *_socket;
    NSData *_uuid;
    double _timeout;
    void (^_completion)(NSArray<NSNumber *> *, NSString *);
    NSMutableData *_received;
    NSMutableData *_lists;
    uint16_t _transaction;
    BOOL _ended;
}

- (instancetype)initWithSocket:(L2CAPSocket *)socket serviceUUID:(NSData *)uuid timeout:(double)timeoutSeconds {
    if ((self = [super init])) {
        _socket = socket;
        _uuid = [uuid copy];
        _timeout = timeoutSeconds > 0 ? timeoutSeconds : SDPLookupDefaultTimeout;
        _maxBytesPerResponse = kDefaultMaxBytes;
        _received = [NSMutableData data];
        _lists = [NSMutableData data];
        static uint16_t lastTransaction;
        _transaction = ++lastTransaction;
    }
    return self;
}

- (void)startWithCompletion:(void (^)(NSArray<NSNumber *> *, NSString *))completion {
    if (_completion || _ended) return;
    _completion = [completion copy];
    __weak typeof(self) weakSelf = self;
    _socket.packetHandler = ^(NSData *packet) { [weakSelf received:packet]; };
    _socket.closedHandler = ^{ [weakSelf failWith:@"the headphones closed the SDP channel"]; };
    // Held until the time limit at most, so the completion comes even if the owner lets go of the query
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(_timeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self failWith:[NSString stringWithFormat:@"no complete SDP answer within %.1f s", self->_timeout]];
    });
    [self sendRequestWithContinuation:nil];
}

- (void)cancel {
    _completion = nil;
    [self end];
}

- (void)end {
    if (_ended) return;
    _ended = YES;
    _socket.packetHandler = nil;
    _socket.closedHandler = nil;
    [_socket close];
    _socket = nil;
}

- (void)finishWithChannels:(NSArray<NSNumber *> *)channels detail:(NSString *)detail {
    if (_ended) return;
    void (^completion)(NSArray<NSNumber *> *, NSString *) = _completion;
    _completion = nil;
    [self end];
    if (completion) completion(channels, detail);
}

- (void)failWith:(NSString *)detail {
    [self finishWithChannels:nil detail:detail];
}

- (void)sendRequestWithContinuation:(NSData *)continuation {
    if (_ended) return;
    if (_rounds >= SDPLookupMaxRounds) {
        [self failWith:[NSString stringWithFormat:@"the SDP answer did not end within %lu parts", (unsigned long)SDPLookupMaxRounds]];
        return;
    }
    _transaction++;
    NSData *request = [SDPLookupBytes serviceSearchAttributeRequestWithTransaction:_transaction serviceUUID:_uuid
                                                                         maxBytes:_maxBytesPerResponse continuation:continuation];
    if (!request) {
        [self failWith:@"the service UUID or continuation state cannot be sent"];
        return;
    }
    _rounds++;
    _received.length = 0;
    if (![_socket send:request]) {
        [self failWith:[NSString stringWithFormat:@"writing the SDP request failed (errno %d)", errno]];
    }
}

- (void)received:(NSData *)packet {
    if (_ended) return;
    [_received appendData:packet];
    // A response is never longer than its 16-bit parameter length allows
    if (_received.length > 5 + 0xFFFF) {
        [self failWith:@"the SDP answer is longer than a PDU can be"];
        return;
    }
    if (_received.length < 5) return;
    const uint8_t *bytes = _received.bytes;
    size_t parameterLength = (size_t)bytes[3] << 8 | bytes[4];
    if (_received.length < 5 + parameterLength) return;
    if (_received.length > 5 + parameterLength) {
        [self failWith:@"bytes after the SDP answer"];
        return;
    }
    uint16_t transaction = (uint16_t)(bytes[1] << 8 | bytes[2]);
    if (transaction != _transaction) {
        [self failWith:[NSString stringWithFormat:@"SDP answer for transaction 0x%04X, asked 0x%04X", transaction, _transaction]];
        return;
    }
    if (bytes[0] == kPDUErrorResponse) {
        uint16_t code = parameterLength >= 2 ? (uint16_t)(bytes[5] << 8 | bytes[6]) : 0;
        [self failWith:[NSString stringWithFormat:@"SDP error response 0x%04X", code]];
        return;
    }
    if (bytes[0] != kPDUServiceSearchAttributeResponse || parameterLength < 3) {
        [self failWith:[NSString stringWithFormat:@"unexpected SDP PDU 0x%02X", bytes[0]]];
        return;
    }
    size_t count = (size_t)bytes[5] << 8 | bytes[6];
    // AttributeListsByteCount, the lists, the continuation state's length byte
    if (2 + count + 1 > parameterLength) {
        [self failWith:@"AttributeListsByteCount overruns the SDP answer"];
        return;
    }
    size_t stateLength = bytes[7 + count];
    if (stateLength > SDPLookupMaxContinuationBytes || 2 + count + 1 + stateLength != parameterLength) {
        [self failWith:@"malformed continuation state in the SDP answer"];
        return;
    }
    if (_lists.length + count > SDPLookupMaxAttributeBytes) {
        [self failWith:[NSString stringWithFormat:@"the SDP answer is larger than %lu bytes", (unsigned long)SDPLookupMaxAttributeBytes]];
        return;
    }
    [_lists appendBytes:bytes + 7 length:count];
    if (stateLength) {
        // Sent back as the server gave it: its length byte and its bytes
        NSData *continuation = [NSData dataWithBytes:bytes + 7 + count length:1 + stateLength];
        [self sendRequestWithContinuation:continuation];
        return;
    }
    NSArray<NSNumber *> *channels = [SDPLookupBytes rfcommChannelsInAttributeLists:_lists];
    NSString *detail = [NSString stringWithFormat:@"%lu byte(s) of attributes in %lu part(s), RFCOMM channel(s) %@",
                        (unsigned long)_lists.length, (unsigned long)_rounds,
                        channels.count ? [channels componentsJoinedByString:@", "] : @"none"];
    [self finishWithChannels:channels detail:detail];
}

- (void)dealloc {
    [self end];
}

@end

@implementation SDPOverAirQuery {
    __weak id<SDPLookupChannelHost> _host;
    NSUUID *_device;
    NSData *_uuid;
    double _limit;
    double _startedMs;
    void (^_completion)(NSArray<NSNumber *> *, NSString *);
    void (^_previousHandler)(uint16_t, int);
    void (^_ourHandler)(uint16_t, int);
    SDPChannelQuery *_query;
    BOOL _started;
    BOOL _opening;          // Asked bluetoothd to open PSM 1, not answered yet
    BOOL _mayBeOpen;        // PSM 1 was opened, or may have been (asked and not answered): closed on the way out
    BOOL _closeConfirmed;   // bluetoothd said PSM 1 closed (kMsgChannelDisconnected)
    BOOL _finished;         // The query's result is decided; PSM 1 being closed
    BOOL _cancelled;
    BOOL _done;             // PSM 1 closed (or waited for up to kCloseConfirmSeconds), completion given
    NSArray<NSNumber *> *_channels;
    NSString *_detail;
    NSMutableArray<dispatch_block_t> *_closeWaiters;
}

- (instancetype)initWithHost:(id<SDPLookupChannelHost>)host device:(NSUUID *)device serviceUUID:(NSData *)uuid timeout:(double)timeoutSeconds {
    if ((self = [super init])) {
        _host = host;
        _device = device;
        _uuid = [uuid copy];
        _limit = timeoutSeconds > 0 ? timeoutSeconds : SDPLookupDefaultTimeout;
        _closeWaiters = [NSMutableArray array];
    }
    return self;
}

- (BOOL)active {
    return _started && !_done;
}

- (void)startWithCompletion:(void (^)(NSArray<NSNumber *> *, NSString *))completion {
    id<SDPLookupChannelHost> host = _host;
    if (_started || !host) return;
    _started = YES;
    _completion = [completion copy];
    _startedMs = MonotonicMs();
    __weak typeof(self) weakSelf = self;
    _previousHandler = host.channelClosedHandler;
    void (^previous)(uint16_t, int) = _previousHandler;
    _ourHandler = ^(uint16_t psm, int result) {
        if (psm == SDPLookupPSM) [weakSelf channelClosed];
        if (previous) previous(psm, result);
    };
    host.channelClosedHandler = _ourHandler;
    _opening = YES;
    NSUUID *device = _device;
    __weak id<SDPLookupChannelHost> weakHost = host;
    [host openChannel:device psm:SDPLookupPSM handler:^(int result, uint16_t cid, uint16_t outMTU, int fd) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_finished) {
            // Answered after the query ended: nobody reads it, and the channel it opened is closed
            if (fd >= 0) close(fd);
            if (result == 0) [weakHost closeChannel:device psm:SDPLookupPSM];
            if (strongSelf) strongSelf->_opening = NO;
            return;
        }
        [strongSelf opened:result outMTU:outMTU fd:fd];
    }];
    // Held until the time limit at most, so the completion comes even if the owner lets go of the query
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(_limit * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_finished) return;
        // The request may have opened the channel without bluetoothd saying so yet: closed all the same
        self->_mayBeOpen = YES;
        [self finishWithChannels:nil detail:[NSString stringWithFormat:@"no SDP answer within %.1f s", self->_limit]];
    });
}

- (void)opened:(int)result outMTU:(uint16_t)outMTU fd:(int)fd {
    _opening = NO;
    if (result != 0 || fd < 0) {
        if (fd >= 0) close(fd);
        [self finishWithChannels:nil detail:[NSString stringWithFormat:@"L2CAP PSM 1 did not open (result %d)", result]];
        return;
    }
    _mayBeOpen = YES;
    _closeConfirmed = NO;
    L2CAPSocket *socket = [[L2CAPSocket alloc] initWithFD:fd outMTU:outMTU];
    double remaining = MAX(0.05, _limit - (MonotonicMs() - _startedMs) / 1000.0);
    _query = [[SDPChannelQuery alloc] initWithSocket:socket serviceUUID:_uuid timeout:remaining];
    __weak typeof(self) weakSelf = self;
    [_query startWithCompletion:^(NSArray<NSNumber *> *channels, NSString *detail) {
        [weakSelf finishWithChannels:channels detail:detail];
    }];
}

- (void)channelClosed {
    if (_finished && !_done) {
        [self closed];
        return;
    }
    // Before the query ended (the headphones closed it): finishing then has nothing left to close
    if (_mayBeOpen) _closeConfirmed = YES;
}

- (void)finishWithChannels:(NSArray<NSNumber *> *)channels detail:(NSString *)detail {
    if (_finished) return;
    _finished = YES;
    [_query cancel];
    _query = nil;
    _channels = channels;
    _detail = [NSString stringWithFormat:@"%@ (%.0f ms)", detail, MonotonicMs() - _startedMs];
    // Not opened, or bluetoothd already said it closed: nothing to close or wait for
    if (!_mayBeOpen || _closeConfirmed) {
        [self closed];
        return;
    }
    [_host closeChannel:_device psm:SDPLookupPSM];
    // Bounded: holds the query so the completion always comes
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kCloseConfirmSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_done) return;
        BBLog(@"SDP: bluetoothd did not confirm closing L2CAP PSM 1 within %.0f ms, going on", kCloseConfirmSeconds * 1000);
        [self closed];
    });
}

- (void)closed {
    if (_done) return;
    _done = YES;
    id<SDPLookupChannelHost> host = _host;
    if (host && host.channelClosedHandler == _ourHandler) host.channelClosedHandler = _previousHandler;
    _ourHandler = nil;
    _previousHandler = nil;
    NSArray<dispatch_block_t> *waiters = [_closeWaiters copy];
    [_closeWaiters removeAllObjects];
    for (dispatch_block_t waiter in waiters) waiter();
    void (^completion)(NSArray<NSNumber *> *, NSString *) = _completion;
    _completion = nil;
    if (!completion) return;
    NSArray<NSNumber *> *channels = _channels;
    NSString *detail = _detail;
    if (_cancelled) {
        // Never from inside the cancel call: whoever cancelled is in the middle of something
        dispatch_async(dispatch_get_main_queue(), ^{ completion(channels, detail); });
    } else {
        completion(channels, detail);
    }
}

- (void)cancelWithTimeout:(double)timeoutSeconds completion:(dispatch_block_t)completion {
    if (!_started || _done) {
        if (completion) completion();
        return;
    }
    if (!_finished) {
        _cancelled = YES;
        // An open request not answered yet may open PSM 1 any moment: closed with bluetoothd now all the same
        if (_opening) _mayBeOpen = YES;
        [self finishWithChannels:nil detail:@"cancelled"];
    }
    if (_done || timeoutSeconds <= 0) {
        if (completion) completion();
        return;
    }
    if (!completion) return;
    __block BOOL ran = NO;
    dispatch_block_t once = ^{
        if (ran) return;
        ran = YES;
        completion();
    };
    [_closeWaiters addObject:once];
    double wait = MIN(timeoutSeconds, kCloseConfirmSeconds);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_main_queue(), once);
}

@end

@implementation ClassicSession (SDPLookup)

- (SDPOverAirQuery *)queryRFCOMMChannelsOverAirForServiceUUID:(NSData *)uuid device:(NSUUID *)device timeout:(double)timeoutSeconds
                                                   completion:(void (^)(NSArray<NSNumber *> *, NSString *))completion {
    SDPOverAirQuery *query = [[SDPOverAirQuery alloc] initWithHost:self device:device serviceUUID:uuid timeout:timeoutSeconds];
    [query startWithCompletion:completion];
    return query;
}

@end
