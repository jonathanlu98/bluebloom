// ClassicXPC: bypasses IOBluetooth and talks directly to bluetoothd's classic Bluetooth XPC service to get raw sockets for L2CAP channels.
// The protocol comes from tools/xpctrace.c recordings of what IOBluetooth actually sends and receives (macOS 27.0 / 26A428, 2026-10-12); it is a private interface and may change with system updates.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^ChannelOpenHandler)(int result, uint16_t cid, uint16_t outMTU, int fd);
// service16: the peer service's 16-bit UUID (kCBMsgArgServiceUUID in the event), 0 when it is not 16-bit
typedef void (^RFCOMMOpenHandler)(int result, uint16_t mtu, uint16_t service16, int fd);

// bluetoothd's record of a device as one lookup by address gave it (ClassicSession lookupRecordForAddress:completion:): read
// from it without asking bluetoothd again
@interface ClassicDeviceRecord : NSObject
@property (nonatomic, readonly, nullable) NSUUID *device;
// As ClassicSession linkStateForAddress:
@property (nonatomic, readonly) int64_t linkState;
// As the ClassicSession methods of the same names, from this record
- (uint8_t)rfcommChannelForService:(uint16_t)service16;
- (uint8_t)rfcommChannelForServiceUUID:(NSString *)uuidText;
@property (nonatomic, readonly) NSString *rfcommServicesDescription;
@end

// One XPC connection = one session in bluetoothd; bluetoothd allows only one channel at a time per session and device (observed "Already connected to device")
@interface ClassicSession : NSObject

@property (nonatomic, readonly) NSString *label;
@property (nonatomic, readonly) BOOL openInFlight;
@property (nonatomic, readonly) BOOL rfcommInFlight;
@property (nonatomic, readonly) BOOL ready;
@property (nonatomic, copy, nullable) void (^channelClosedHandler)(uint16_t psm, int result);
// A connection established by any device (message 51) is sent to the session, with kCBMsgArgDeviceUUID in the arguments identifying the device (observed 2026-10-13: this event, received while paging the XM4
// was failing, was actually Bathys connecting); callers must check it themselves
@property (nonatomic, copy, nullable) void (^peerConnectedHandler)(NSUUID *_Nullable device);
@property (nonatomic, copy, nullable) void (^rfcommClosedHandler)(uint8_t channel, int result);
// Called on the main queue when bluetoothd drops the XPC connection unexpectedly (e.g. daemon restart)
@property (nonatomic, copy, nullable) void (^connectionLostHandler)(NSString *reason);

- (instancetype)initWithLabel:(NSString *)label;
// Runs (on the main queue) once check-in is done and the "Bluetooth powered on" state has arrived
- (void)whenReady:(dispatch_block_t)block;
- (nullable NSUUID *)lookupAddress:(NSString *)address;
// bluetoothd's state for the device (kCBMsgArgInternalState in the same lookup, nothing sent over the air): observed 0 while there
// is no link and 2 while one is up, following the link within about 0.1 s (2026-10-19; IOBluetooth's isConnected lagged 0.5 s and
// said "not connected" while the link was up); -1 when the lookup fails
- (int64_t)linkStateForAddress:(NSString *)address;
// RFCOMM channel of the peer service with this 16-bit UUID, from the service list (kCBMsgArgServices) in the same lookup; bluetoothd
// refreshes it from SDP on every connection, while IOBluetooth's SDP cache can be empty right after launch or out of date (Bathys
// moved HFP between channels 10 and 12). 0 when not listed
- (uint8_t)rfcommChannelForService:(uint16_t)service16 address:(NSString *)address;
// The services with an RFCOMM channel in the same list, for logs: "0x111E on channel 29, 0x1101 on channel 1", 128-bit UUIDs
// in full; "(none listed)" when there is none
- (NSString *)rfcommServicesDescriptionForAddress:(NSString *)address;
// The RFCOMM channel of the service with this UUID, "1101" or a 128-bit UUID as text; 0 when the headphones list none
- (uint8_t)rfcommChannelForServiceUUID:(NSString *)uuidText address:(NSString *)address;
// The same lookup as the methods above without waiting for it: completion runs on the main queue with the record, or nil when
// the lookup failed or bluetoothd did not answer within 2 s. Never blocks the caller (for the main queue while streaming)
- (void)lookupRecordForAddress:(NSString *)address completion:(void (^)(ClassicDeviceRecord *_Nullable record))completion;
- (void)connectDevice:(NSUUID *)device;
- (void)cancelConnection:(NSUUID *)device;
- (void)openChannel:(NSUUID *)device psm:(uint16_t)psm handler:(ChannelOpenHandler)handler;
- (void)closeChannel:(NSUUID *)device psm:(uint16_t)psm;
- (void)openRFCOMM:(NSUUID *)device channel:(uint8_t)channel handler:(RFCOMMOpenHandler)handler;
- (void)closeRFCOMM:(NSUUID *)device channel:(uint8_t)channel;
- (void)invalidate;

@end

// Channel socket bluetoothd hands to the client (shared by L2CAP and RFCOMM): SOCK_STREAM, so L2CAP message boundaries must be split by the caller
@interface L2CAPSocket : NSObject

@property (nonatomic, readonly) int fd;
@property (nonatomic, readonly) uint16_t outMTU;
@property (nonatomic, copy, nullable) void (^packetHandler)(NSData *packet);
@property (nonatomic, copy, nullable) void (^closedHandler)(void);

- (instancetype)initWithFD:(int)fd outMTU:(uint16_t)outMTU;
- (NSString *)describeType;
// Non-blocking send: returns NO with errno EAGAIN when the buffer is full
- (BOOL)send:(NSData *)data;
// Non-blocking send that reports what the kernel took: the byte count (may be short of length), or -1 with errno set
// (EAGAIN when the buffer is full, EBADF once closed)
- (ssize_t)sendBytes:(const void *)bytes length:(size_t)length;
- (void)close;

@end

NS_ASSUME_NONNULL_END
