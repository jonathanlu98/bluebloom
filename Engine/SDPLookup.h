// SDPLookup: asks the headphones themselves, over the air, on which RFCOMM channel a service is. A standard SDP client
// (Bluetooth Core, Vol 3, Part B): one ServiceSearchAttributeRequest for the service's UUID and attribute 0x0004
// (ProtocolDescriptorList), continuation state echoed back as the server gives it, the RFCOMM channel read from the answer.
//
// Why: bluetoothd lists a device's services (kCBMsgArgServices) as it found them when the link came up and does not look again
// while the link lasts, and IOBluetooth's performSDPQuery sends nothing over the air on macOS 27. Qualcomm ADK headphones such
// as the Focal Bathys move their Serial Port record between channels each time its RFCOMM channel is closed (1 ↔ 2), so the
// listed channel is refused (result 913) until a fresh SDP answer says where the service went. Observed on Bathys (ADK 6.4,
// 2026-12): an SDP request on L2CAP PSM 1 over the same link answers in 58–67 ms, in two parts (continuation state), with the
// new channel.
//
// Everything here runs on the main queue and never blocks: the socket is non-blocking and read by a dispatch source
// (L2CAPSocket), and every query ends within its time limit.

#import <Foundation/Foundation.h>
#import "ClassicXPC.h"

NS_ASSUME_NONNULL_BEGIN

// L2CAP PSM of SDP
extern const uint16_t SDPLookupPSM;                  // 0x0001
// Limits of one query: the attribute bytes gathered over all parts, the number of parts, and the time for all of it
extern const NSUInteger SDPLookupMaxAttributeBytes;  // 16384
extern const NSUInteger SDPLookupMaxRounds;          // 16
extern const double SDPLookupDefaultTimeout;         // 2.0 s
// The longest continuation state the specification allows
extern const NSUInteger SDPLookupMaxContinuationBytes;   // 16

// Pure functions on SDP bytes, shared by the query and the tests
@interface SDPLookupBytes : NSObject
// A service UUID as SDP sends it: "1101" (16 bits) as 2 bytes, a 128-bit UUID as text as 16 bytes; nil text is the Serial
// Port service (0x1101). nil when the text is neither
+ (nullable NSData *)serviceUUIDFromText:(nullable NSString *)uuidText;
// A ServiceSearchAttributeRequest PDU (0x06): pattern { uuid } (2 or 16 bytes), MaximumAttributeByteCount maxBytes,
// AttributeIDList { 0x0004 }, then the continuation state as the server gave it (its length byte and up to 16 bytes; empty
// data for the first request). nil when uuid or continuation is malformed
+ (nullable NSData *)serviceSearchAttributeRequestWithTransaction:(uint16_t)transaction serviceUUID:(NSData *)uuid
                                                         maxBytes:(uint16_t)maxBytes continuation:(nullable NSData *)continuation;
// The RFCOMM channels (1–30) of the service records in AttributeLists (a sequence of per-record attribute sequences), in
// record order, read from each record's ProtocolDescriptorList (attribute 0x0004: the uint8 after protocol UUID 0x0003).
// Anything truncated, overrunning or otherwise malformed anywhere gives an empty list: nothing is ever read past the bytes
+ (NSArray<NSNumber *> *)rfcommChannelsInAttributeLists:(NSData *)attributeLists;
// The first of them, 0 when there is none
+ (uint8_t)firstRFCOMMChannelInAttributeLists:(NSData *)attributeLists;
@end

// One query on an L2CAP channel to the headphones' SDP server (PSM 1). It takes the socket (L2CAPSocket, ClassicXPC.h: real
// channel or, in tests, one end of a socketpair) and closes it when it ends, however it ends. completion (main queue) runs once
// with the channels found (possibly empty: no record for the service, or one without RFCOMM), or nil and why it failed
@interface SDPChannelQuery : NSObject
- (instancetype)initWithSocket:(L2CAPSocket *)socket serviceUUID:(NSData *)uuid timeout:(double)timeoutSeconds;
// MaximumAttributeByteCount of each request (default 0x0200, as the probe that observed Bathys used)
@property (nonatomic) uint16_t maxBytesPerResponse;
// Requests sent so far (1 + the continuations followed)
@property (nonatomic, readonly) NSUInteger rounds;
- (void)startWithCompletion:(void (^)(NSArray<NSNumber *> *_Nullable channels, NSString *detail))completion;
// Ends the query now and closes the socket; completion is not called
- (void)cancel;
@end

// What a query over the air needs of a Bluetooth session: L2CAP PSM 1 opened and closed, and bluetoothd's word that it closed
// (kMsgChannelDisconnected). ClassicSession; the test (tools/codectest/sdp_refresh.m) puts a socketpair in its place
@protocol SDPLookupChannelHost <NSObject>
@property (nonatomic, copy, nullable) void (^channelClosedHandler)(uint16_t psm, int result);
- (void)openChannel:(NSUUID *)device psm:(uint16_t)psm handler:(ChannelOpenHandler)handler;
- (void)closeChannel:(NSUUID *)device psm:(uint16_t)psm;
@end

// One query over the air: PSM 1 opened on the host, one SDPChannelQuery run on it, PSM 1 closed and bluetoothd's confirmation
// waited for (at most 0.3 s; none when it already said the channel closed) before completion (main queue, once). Within
// timeoutSeconds in all, whatever the headphones do; the channel is closed on every path that opened it, or may have. Uses the
// host's channelClosedHandler meanwhile and puts the previous one back. Main queue only
@interface SDPOverAirQuery : NSObject
- (instancetype)initWithHost:(id<SDPLookupChannelHost>)host device:(NSUUID *)device serviceUUID:(NSData *)uuid timeout:(double)timeoutSeconds;
- (void)startWithCompletion:(void (^)(NSArray<NSNumber *> *_Nullable channels, NSString *detail))completion;
// From start until PSM 1 is closed (confirmed, or waited for up to its limit) and completion given
@property (nonatomic, readonly) BOOL active;
// Ends the query now: its socket closed at once, PSM 1 closed with bluetoothd when it is (or an unanswered request may make
// it) open. completion runs once bluetoothd confirms that close, or after timeoutSeconds (at most 0.3 s); synchronously when
// nothing is open, the query is over, or timeoutSeconds <= 0. The query's own completion follows (main queue, never from
// inside this call) with nil channels and "cancelled"
- (void)cancelWithTimeout:(double)timeoutSeconds completion:(nullable dispatch_block_t)completion;
@end

@interface ClassicSession (SDPLookup) <SDPLookupChannelHost>
// An SDPOverAirQuery on this session, started; the query to cancel it with
- (SDPOverAirQuery *)queryRFCOMMChannelsOverAirForServiceUUID:(NSData *)uuid device:(NSUUID *)device timeout:(double)timeoutSeconds
                                                   completion:(void (^)(NSArray<NSNumber *> *_Nullable channels, NSString *detail))completion;
@end

NS_ASSUME_NONNULL_END
