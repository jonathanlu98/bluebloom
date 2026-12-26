#import "ClassicXPC.h"
#import "BBLog.h"
#include <xpc/xpc.h>
#include <sys/socket.h>
#include <fcntl.h>
#include <unistd.h>

// The key names, message numbers and values below were all recorded by observation (tools/xpctrace.c, IOBluetooth → com.apple.server.bluetooth.classic.xpc)
static const char *const kServiceName = "com.apple.server.bluetooth.classic.xpc";
static const char *const kMsgId = "kCBMsgId";
static const char *const kMsgArgs = "kCBMsgArgs";
// macOS 27 (26A428) message IDs; macOS 15 (Sequoia) uses IDs 6 lower for all messages above 12
// (Apple added 6 new Classic Bluetooth XPC messages between macOS 15 and 27)
enum {
    kMsgCheckIn = 1,
    kMsgStateChanged = 6,
    kMsgAfterCheckIn = 10,
    kMsgRetrievePairedDevices = 12,
    kMsgChannelConnected = 27,
    kMsgChannelDisconnected = 28,
    kMsgOpenChannel = 29,
    kMsgCloseChannel = 30,
    kMsgRetrievePeerWithAddress = 44,
    kMsgConnectPeer = 45,
    kMsgCancelPeerConnection = 46,
    kMsgPeerConnected = 51,
    kMsgOpenRFCOMM = 59,
    kMsgCloseRFCOMM = 60,
    kMsgRFCOMMOpened = 62,
    kMsgRFCOMMClosed = 63,
};
// Offset applied to message IDs > 12: -6 on macOS 15, 0 on macOS 27+
static int64_t kMsgIdOffset = 0;
static int64_t MsgId(int64_t canonical) { return canonical > 12 ? canonical + kMsgIdOffset : canonical; }
static int64_t CanonicalMsgId(int64_t actual) { return actual > 12 ? actual - kMsgIdOffset : actual; }

__attribute__((constructor)) static void DetectMessageIdOffset(void) {
    NSInteger major = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
    if (major < 26) kMsgIdOffset = -6;
}
// Check-in arguments copied from IOBluetooth: version 20161219, type 3, option kCBMsgArgIsPrivilegedDaemon=1
static const int64_t kCheckInVersion = 20161219;
static const int64_t kCheckInType = 3;
// Connect options copied from IOBluetooth's kCBOptionServicesKey = [4096]
static const int64_t kConnectServices = 4096;
static const int64_t kStatePoweredOn = 5;
static const int64_t kSyncQueryTimeoutSeconds = 2;
static const int kResultConnectionLost = -1;

// 16-bit form of a service UUID as bluetoothd gives it: 2 bytes, or 16 bytes built on the Bluetooth base UUID
// (0000xxxx-0000-1000-8000-00805F9B34FB); 0 for any other UUID
static uint16_t ServiceUUID16(const uint8_t *uuid, size_t length) {
    static const uint8_t base[12] = {0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB};
    if (!uuid) return 0;
    if (length == 2) return (uint16_t)(uuid[0] << 8 | uuid[1]);
    if (length == 16 && uuid[0] == 0 && uuid[1] == 0 && memcmp(uuid + 4, base, sizeof(base)) == 0) return (uint16_t)(uuid[2] << 8 | uuid[3]);
    return 0;
}

// A service UUID as 16 bytes: a 2-byte one put into the Bluetooth base UUID; NO for any other length
static BOOL ServiceUUID128(const uint8_t *uuid, size_t length, uint8_t out[16]) {
    static const uint8_t base[16] = {0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB};
    if (!uuid) return NO;
    if (length == 16) {
        memcpy(out, uuid, 16);
        return YES;
    }
    if (length != 2 && length != 4) return NO;
    memcpy(out, base, 16);
    memcpy(out + 4 - length, uuid, length);
    return YES;
}

// "1101" or a 128-bit UUID as text, as 16 bytes; NO when it is neither
static BOOL WantedServiceUUID(NSString *uuidText, uint8_t wanted[16]) {
    if (uuidText.length == 4) {
        unsigned value = 0;
        if (![[NSScanner scannerWithString:uuidText] scanHexInt:&value] || value > 0xFFFF) return NO;
        uint8_t short16[2] = {(uint8_t)(value >> 8), (uint8_t)value};
        return ServiceUUID128(short16, 2, wanted);
    }
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidText];
    if (!uuid) return NO;
    [uuid getUUIDBytes:wanted];
    return YES;
}

@implementation ClassicDeviceRecord {
    xpc_object_t _record;
}

- (instancetype)initWithRecord:(xpc_object_t)record {
    if ((self = [super init])) {
        _record = record;
        const uint8_t *bytes = xpc_dictionary_get_uuid(record, "kCBMsgArgDeviceUUID");
        _device = bytes ? [[NSUUID alloc] initWithUUIDBytes:bytes] : nil;
        _linkState = xpc_dictionary_get_int64(record, "kCBMsgArgInternalState");
    }
    return self;
}

// Calls body for each listed service with an RFCOMM channel (1–30) until it returns NO
- (void)eachRFCOMMService:(BOOL (^)(const uint8_t *uuid, size_t length, uint8_t channel))body {
    xpc_object_t services = xpc_dictionary_get_value(_record, "kCBMsgArgServices");
    if (!services || xpc_get_type(services) != XPC_TYPE_ARRAY) return;
    xpc_array_apply(services, ^bool(size_t index, xpc_object_t service) {
        if (xpc_get_type(service) != XPC_TYPE_DICTIONARY) return true;
        int64_t rfcomm = xpc_dictionary_get_int64(service, "kCBMsgArgRFCOMMChannelID");
        if (rfcomm <= 0 || rfcomm >= 31) return true;
        size_t length = 0;
        const uint8_t *uuid = xpc_dictionary_get_data(service, "kCBMsgArgServiceUUID", &length);
        return body(uuid, length, (uint8_t)rfcomm);
    });
}

- (uint8_t)rfcommChannelForService:(uint16_t)service16 {
    __block uint8_t found = 0;
    [self eachRFCOMMService:^BOOL(const uint8_t *uuid, size_t length, uint8_t channel) {
        if (ServiceUUID16(uuid, length) != service16) return YES;
        found = channel;
        return NO;
    }];
    return found;
}

- (uint8_t)rfcommChannelForServiceUUID:(NSString *)uuidText {
    uint8_t wanted[16];
    if (!WantedServiceUUID(uuidText, wanted)) return 0;
    const uint8_t *wantedBytes = wanted;
    __block uint8_t found = 0;
    [self eachRFCOMMService:^BOOL(const uint8_t *uuid, size_t length, uint8_t channel) {
        uint8_t full[16];
        if (!ServiceUUID128(uuid, length, full) || memcmp(full, wantedBytes, 16) != 0) return YES;
        found = channel;
        return NO;
    }];
    return found;
}

- (NSString *)rfcommServicesDescription {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    [self eachRFCOMMService:^BOOL(const uint8_t *uuid, size_t length, uint8_t channel) {
        uint16_t service16 = ServiceUUID16(uuid, length);
        NSString *name = service16 ? [NSString stringWithFormat:@"0x%04X", service16]
                       : uuid && length == 16 ? [[NSUUID alloc] initWithUUIDBytes:uuid].UUIDString
                       : uuid && length ? [BBHex(uuid, length) stringByReplacingOccurrencesOfString:@" " withString:@""]
                       : @"unnamed";
        [parts addObject:[NSString stringWithFormat:@"%@ on channel %u", name, channel]];
        return YES;
    }];
    return parts.count ? [parts componentsJoinedByString:@", "] : @"(none listed)";
}

@end

@implementation ClassicSession {
    xpc_connection_t _connection;
    dispatch_queue_t _replyQueue;
    NSMutableDictionary<NSNumber *, ChannelOpenHandler> *_openHandlers;
    NSMutableDictionary<NSNumber *, RFCOMMOpenHandler> *_rfcommHandlers;
    BOOL _ready;
    NSMutableArray<dispatch_block_t> *_readyBlocks;
}

- (instancetype)initWithLabel:(NSString *)label {
    if ((self = [super init])) {
        _label = [label copy];
        _replyQueue = dispatch_queue_create("bluebloom.xpc.reply", DISPATCH_QUEUE_SERIAL);
        _openHandlers = [NSMutableDictionary dictionary];
        _rfcommHandlers = [NSMutableDictionary dictionary];
        _connection = xpc_connection_create_mach_service(kServiceName, dispatch_get_main_queue(), 0);
        __weak typeof(self) weakSelf = self;
        xpc_connection_set_event_handler(_connection, ^(xpc_object_t event) { [weakSelf handleEvent:event]; });
        xpc_connection_resume(_connection);

        xpc_object_t options = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_int64(options, "kCBMsgArgIsPrivilegedDaemon", 1);
        xpc_object_t args = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_int64(args, "kCBMsgArgVersion", kCheckInVersion);
        xpc_dictionary_set_value(args, "kCBMsgArgOptions", options);
        xpc_dictionary_set_int64(args, "kCBMsgArgType", kCheckInType);
        xpc_dictionary_set_string(args, "kCBMsgArgName", (NSBundle.mainBundle.bundleIdentifier ?: @"bluebloom").UTF8String);
        [self send:kMsgCheckIn args:args];
        // Copy the two steps IOBluetooth takes after check-in: message 10 (empty arguments) and a synchronous message 12; only then does bluetoothd push state 6,
        // and looking up a device by address before that returns kCBMsgArgResult=12 (observed)
        [self send:kMsgAfterCheckIn args:xpc_dictionary_create(NULL, NULL, 0)];
        xpc_object_t query = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_int64(query, kMsgId, kMsgRetrievePairedDevices);
        xpc_connection_send_message_with_reply(_connection, query, dispatch_get_main_queue(), ^(xpc_object_t reply) {});
    }
    return self;
}

- (void)whenReady:(dispatch_block_t)block {
    if (_ready) {
        block();
        return;
    }
    if (!_readyBlocks) _readyBlocks = [NSMutableArray array];
    [_readyBlocks addObject:[block copy]];
}

- (void)send:(int64_t)messageId args:(nullable xpc_object_t)args {
    // After invalidate the connection is nil, and sending a message on a nil connection makes XPC terminate the process (observed 2026-10-13 20:15:46: a delayed task that fired after teardown tried to close a channel)
    if (!_connection) return;
    xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_int64(message, kMsgId, MsgId(messageId));
    if (args) xpc_dictionary_set_value(message, kMsgArgs, args);
    xpc_connection_send_message(_connection, message);
}

static xpc_object_t DeviceArgs(NSUUID *device) {
    uuid_t bytes;
    [device getUUIDBytes:bytes];
    xpc_object_t args = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uuid(args, "kCBMsgArgDeviceUUID", bytes);
    return args;
}

// The devices dictionary of a reply to a lookup by address; nil (with the reason on stderr) when there is none
static xpc_object_t DevicesFromReply(xpc_object_t reply) {
    if (!reply || xpc_get_type(reply) != XPC_TYPE_DICTIONARY) {
        if (reply && xpc_get_type(reply) == XPC_TYPE_ERROR) {
            const char *desc = xpc_dictionary_get_string(reply, XPC_ERROR_KEY_DESCRIPTION);
            fprintf(stderr, "Looking up device by address failed: %s\n", desc ?: "XPC error");
        }
        return nil;
    }
    xpc_object_t devices = xpc_dictionary_get_value(reply, "kCBMsgArgDevices");
    if (!devices || xpc_get_type(devices) != XPC_TYPE_DICTIONARY) {
        char *description = xpc_copy_description(reply);
        fprintf(stderr, "Looking up device by address failed, reply: %s\n", description);
        free(description);
        return nil;
    }
    return devices;
}

static xpc_object_t LookupMessage(NSString *address) {
    xpc_object_t args = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(args, "kCBMsgArgAddressString", address.lowercaseString.UTF8String);
    xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_int64(message, kMsgId, MsgId(kMsgRetrievePeerWithAddress));
    xpc_dictionary_set_value(message, kMsgArgs, args);
    return message;
}

// bluetoothd's record of a device, looked up by address (answered from its records: nothing is sent over the air).
// Bounded wait on a dedicated reply queue so a wedged bluetoothd cannot hang the main queue indefinitely
- (nullable xpc_object_t)deviceRecordForAddress:(NSString *)address {
    xpc_object_t connection = _connection;
    if (!connection) return nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block xpc_object_t reply = nil;
    xpc_connection_send_message_with_reply(connection, LookupMessage(address), _replyQueue, ^(xpc_object_t response) {
        reply = response;
        dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, kSyncQueryTimeoutSeconds * NSEC_PER_SEC)) != 0) {
        fprintf(stderr, "Looking up device by address timed out after %lld s\n", kSyncQueryTimeoutSeconds);
        return nil;
    }
    return DevicesFromReply(reply);
}

- (void)lookupRecordForAddress:(NSString *)address completion:(void (^)(ClassicDeviceRecord *_Nullable))completion {
    xpc_object_t connection = _connection;
    if (!connection) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return;
    }
    // The reply and the time limit both come on the main queue: whichever is first answers, the other does nothing
    __block BOOL answered = NO;
    void (^answer)(ClassicDeviceRecord *) = ^(ClassicDeviceRecord *record) {
        if (answered) return;
        answered = YES;
        completion(record);
    };
    xpc_connection_send_message_with_reply(connection, LookupMessage(address), dispatch_get_main_queue(), ^(xpc_object_t response) {
        xpc_object_t devices = DevicesFromReply(response);
        answer(devices ? [[ClassicDeviceRecord alloc] initWithRecord:devices] : nil);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kSyncQueryTimeoutSeconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (answered) return;
        fprintf(stderr, "Looking up device by address timed out after %lld s\n", kSyncQueryTimeoutSeconds);
        answer(nil);
    });
}

- (nullable ClassicDeviceRecord *)recordForAddress:(NSString *)address {
    xpc_object_t record = [self deviceRecordForAddress:address];
    return record ? [[ClassicDeviceRecord alloc] initWithRecord:record] : nil;
}

- (NSUUID *)lookupAddress:(NSString *)address {
    return [self recordForAddress:address].device;
}

- (int64_t)linkStateForAddress:(NSString *)address {
    ClassicDeviceRecord *record = [self recordForAddress:address];
    return record ? record.linkState : -1;
}

- (uint8_t)rfcommChannelForService:(uint16_t)service16 address:(NSString *)address {
    return [[self recordForAddress:address] rfcommChannelForService:service16];
}

- (uint8_t)rfcommChannelForServiceUUID:(NSString *)uuidText address:(NSString *)address {
    uint8_t wanted[16];
    // Text that is no UUID is not worth a lookup
    if (!WantedServiceUUID(uuidText, wanted)) return 0;
    return [[self recordForAddress:address] rfcommChannelForServiceUUID:uuidText];
}

- (NSString *)rfcommServicesDescriptionForAddress:(NSString *)address {
    return [self recordForAddress:address].rfcommServicesDescription ?: @"(none listed)";
}

- (void)connectDevice:(NSUUID *)device {
    xpc_object_t services = xpc_array_create(NULL, 0);
    xpc_array_set_int64(services, XPC_ARRAY_APPEND, kConnectServices);
    xpc_object_t options = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_value(options, "kCBOptionServicesKey", services);
    xpc_object_t args = DeviceArgs(device);
    xpc_dictionary_set_value(args, "kCBMsgArgOptions", options);
    [self send:kMsgConnectPeer args:args];
}

- (void)cancelConnection:(NSUUID *)device {
    // IOBluetooth's closeConnection passes kCBCancelConnectOptionForce=1, which forcibly disconnects all services of the device (observed)
    xpc_object_t options = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_int64(options, "kCBCancelConnectOptionForce", 1);
    xpc_object_t args = DeviceArgs(device);
    xpc_dictionary_set_value(args, "kCBMsgArgOptions", options);
    [self send:kMsgCancelPeerConnection args:args];
}

- (BOOL)openInFlight {
    return _openHandlers.count > 0;
}

- (void)openChannel:(NSUUID *)device psm:(uint16_t)psm handler:(ChannelOpenHandler)handler {
    _openHandlers[@(psm)] = [handler copy];
    xpc_object_t args = DeviceArgs(device);
    xpc_dictionary_set_int64(args, "kCBMsgArgPSM", psm);
    // bluetoothd's Classic handleOpenL2CAPChannel only reads kCBL2CAPChannelInMTU from options (kCBL2CAPChannelPriority is LE-only)
    xpc_dictionary_set_value(args, "kCBMsgArgOptions", xpc_dictionary_create(NULL, NULL, 0));
    [self send:kMsgOpenChannel args:args];
}

- (void)closeChannel:(NSUUID *)device psm:(uint16_t)psm {
    xpc_object_t args = DeviceArgs(device);
    xpc_dictionary_set_int64(args, "kCBMsgArgPSM", psm);
    [self send:kMsgCloseChannel args:args];
}

- (BOOL)rfcommInFlight {
    return _rfcommHandlers.count > 0;
}

// Message format observed from IOBluetooth's openRFCOMMChannelAsync (tools/rfcommprobe.m + xpctrace, 2026-10-12):
// 59 {DeviceUUID, RFCOMMChannelID, Options={}} → event 62 {Result, RFCOMMChannelID, MTU, Socket, IsIncoming, ServiceUUID};
// Result=913 when macOS already holds the channel
- (void)openRFCOMM:(NSUUID *)device channel:(uint8_t)channel handler:(RFCOMMOpenHandler)handler {
    _rfcommHandlers[@(channel)] = [handler copy];
    xpc_object_t args = DeviceArgs(device);
    xpc_dictionary_set_int64(args, "kCBMsgArgRFCOMMChannelID", channel);
    xpc_dictionary_set_value(args, "kCBMsgArgOptions", xpc_dictionary_create(NULL, NULL, 0));
    [self send:kMsgOpenRFCOMM args:args];
}

- (void)closeRFCOMM:(NSUUID *)device channel:(uint8_t)channel {
    xpc_object_t args = DeviceArgs(device);
    xpc_dictionary_set_int64(args, "kCBMsgArgRFCOMMChannelID", channel);
    [self send:kMsgCloseRFCOMM args:args];
}

- (void)handleEvent:(xpc_object_t)event {
    if (xpc_get_type(event) == XPC_TYPE_ERROR) {
        const char *description = xpc_dictionary_get_string(event, XPC_ERROR_KEY_DESCRIPTION);
        [self handleConnectionError:description ? @(description) : @"XPC connection error"];
        return;
    }
    if (xpc_get_type(event) != XPC_TYPE_DICTIONARY) return;
    int64_t messageId = CanonicalMsgId(xpc_dictionary_get_int64(event, kMsgId));
    xpc_object_t args = xpc_dictionary_get_value(event, kMsgArgs);
    switch (messageId) {
        case kMsgChannelConnected: {
            uint16_t psm = (uint16_t)xpc_dictionary_get_int64(args, "kCBMsgArgPSM");
            ChannelOpenHandler handler = _openHandlers[@(psm)];
            [_openHandlers removeObjectForKey:@(psm)];
            int result = (int)xpc_dictionary_get_int64(args, "kCBMsgArgResult");
            int fd = result == 0 ? xpc_dictionary_dup_fd(args, "kCBMsgArgSocket") : -1;
            if (handler) {
                handler(result, (uint16_t)xpc_dictionary_get_int64(args, "kCBMsgArgCID"),
                        (uint16_t)xpc_dictionary_get_int64(args, "kCBMsgArgOutMTU"), fd);
            } else if (fd >= 0) {
                close(fd);
            }
            break;
        }
        case kMsgRFCOMMOpened: {
            uint8_t channel = (uint8_t)xpc_dictionary_get_int64(args, "kCBMsgArgRFCOMMChannelID");
            RFCOMMOpenHandler handler = _rfcommHandlers[@(channel)];
            [_rfcommHandlers removeObjectForKey:@(channel)];
            int result = (int)xpc_dictionary_get_int64(args, "kCBMsgArgResult");
            int fd = result == 0 ? xpc_dictionary_dup_fd(args, "kCBMsgArgSocket") : -1;
            size_t serviceLength = 0;
            const uint8_t *service = xpc_dictionary_get_data(args, "kCBMsgArgServiceUUID", &serviceLength);
            // 16 bits, or 128 on the Bluetooth Base UUID: both name the service plugins may be kept off (kForbiddenServices)
            uint16_t service16 = ServiceUUID16(service, serviceLength);
            if (handler) {
                handler(result, (uint16_t)xpc_dictionary_get_int64(args, "kCBMsgArgMTU"), service16, fd);
            } else if (fd >= 0) {
                close(fd);
            }
            break;
        }
        case kMsgRFCOMMClosed:
            if (_rfcommClosedHandler) {
                _rfcommClosedHandler((uint8_t)xpc_dictionary_get_int64(args, "kCBMsgArgRFCOMMChannelID"),
                                     (int)xpc_dictionary_get_int64(args, "kCBMsgArgResult"));
            }
            break;
        case kMsgChannelDisconnected:
            if (_channelClosedHandler) {
                _channelClosedHandler((uint16_t)xpc_dictionary_get_int64(args, "kCBMsgArgPSM"),
                                      (int)xpc_dictionary_get_int64(args, "kCBMsgArgResult"));
            }
            break;
        case kMsgPeerConnected:
            if (_peerConnectedHandler) {
                const uint8_t *bytes = args ? xpc_dictionary_get_uuid(args, "kCBMsgArgDeviceUUID") : NULL;
                _peerConnectedHandler(bytes ? [[NSUUID alloc] initWithUUIDBytes:bytes] : nil);
            }
            break;
        case kMsgStateChanged:
            // Observed: kCBMsgArgState=5 when Bluetooth is powered on
            if (!_ready && xpc_dictionary_get_int64(args, "kCBMsgArgState") == kStatePoweredOn) {
                _ready = YES;
                NSArray<dispatch_block_t> *blocks = _readyBlocks;
                _readyBlocks = nil;
                for (dispatch_block_t block in blocks) block();
            }
            break;
        default:
            break;
    }
}

- (void)handleConnectionError:(NSString *)reason {
    // Ignore errors delivered after our own invalidate
    if (!_connection) return;
    xpc_connection_t connection = _connection;
    _connection = nil;
    _ready = NO;
    _readyBlocks = nil;
    NSDictionary<NSNumber *, ChannelOpenHandler> *openHandlers = [_openHandlers copy];
    [_openHandlers removeAllObjects];
    NSDictionary<NSNumber *, RFCOMMOpenHandler> *rfcommHandlers = [_rfcommHandlers copy];
    [_rfcommHandlers removeAllObjects];
    void (^lostHandler)(NSString *) = _connectionLostHandler;
    xpc_connection_cancel(connection);
    for (ChannelOpenHandler handler in openHandlers.allValues) handler(kResultConnectionLost, 0, 0, -1);
    for (RFCOMMOpenHandler handler in rfcommHandlers.allValues) handler(kResultConnectionLost, 0, 0, -1);
    if (lostHandler) lostHandler(reason);
}

- (void)invalidate {
    if (_connection) {
        xpc_connection_t connection = _connection;
        _connection = nil;
        _ready = NO;
        _readyBlocks = nil;
        [_openHandlers removeAllObjects];
        [_rfcommHandlers removeAllObjects];
        xpc_connection_cancel(connection);
    }
}

// Also disconnect from bluetoothd when the session object is released without a normal teardown (e.g. the controller was replaced)
- (void)dealloc {
    [self invalidate];
}

@end

@implementation L2CAPSocket {
    dispatch_source_t _readSource;
}

- (instancetype)initWithFD:(int)fd outMTU:(uint16_t)outMTU {
    if ((self = [super init])) {
        _fd = fd;
        _outMTU = outMTU;
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
        int noSigPipe = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));
        _readSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, dispatch_get_main_queue());
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(_readSource, ^{ [weakSelf readAvailable]; });
        dispatch_resume(_readSource);
    }
    return self;
}

- (NSString *)describeType {
    int type = 0;
    socklen_t length = sizeof(type);
    getsockopt(_fd, SOL_SOCKET, SO_TYPE, &type, &length);
    switch (type) {
        case SOCK_STREAM: return @"SOCK_STREAM";
        case SOCK_DGRAM: return @"SOCK_DGRAM";
        case SOCK_SEQPACKET: return @"SOCK_SEQPACKET";
        default: return [NSString stringWithFormat:@"type %d", type];
    }
}

- (void)readAvailable {
    uint8_t buffer[4096];
    for (;;) {
        ssize_t count = recv(_fd, buffer, sizeof(buffer), 0);
        if (count > 0) {
            if (_packetHandler) _packetHandler([NSData dataWithBytes:buffer length:(NSUInteger)count]);
            continue;
        }
        if (count == 0 || (errno != EAGAIN && errno != EINTR)) {
            // Call back before closing the fd: the callback first synchronously stops streaming on the other thread, so it cannot write to the wrong place after the fd number is reused
            L2CAPSocket *strongSelf = self;
            if (strongSelf->_closedHandler) strongSelf->_closedHandler();
            [strongSelf close];
        }
        return;
    }
}

- (void)dealloc {
    [self close];
}

- (BOOL)send:(NSData *)data {
    if (_fd < 0) return NO;
    ssize_t count = send(_fd, data.bytes, data.length, 0);
    return count == (ssize_t)data.length;
}

- (ssize_t)sendBytes:(const void *)bytes length:(size_t)length {
    if (_fd < 0) {
        errno = EBADF;
        return -1;
    }
    return send(_fd, bytes, length, 0);
}

- (void)close {
    if (_readSource) {
        dispatch_source_cancel(_readSource);
        _readSource = nil;
    }
    if (_fd >= 0) {
        close(_fd);
        _fd = -1;
    }
}

@end
