// AVDTP signaling decisions without state, used by A2DPSource and tested offline by //tools/codectest:avdtp_signaling:
// where one signal ends, what a received signal is to the command awaiting its response, and which capability command the
// headphones' AVDTP version calls for.

#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>

NS_ASSUME_NONNULL_BEGIN

// The channel socket bluetoothd hands over is SOCK_STREAM (observed), so back-to-back signals may arrive in a single read:
// the length of the first one in available bytes, at most available
size_t AVDTPMessageLength(const uint8_t *bytes, size_t available);

// What a received signal is, given the command awaiting its response
typedef NS_ENUM(NSInteger, AVDTPSignalKind) {
    AVDTPSignalKindCommand,             // The peer's own command, to be answered as ACP
    AVDTPSignalKindAccept,              // Responses to the pending command
    AVDTPSignalKindReject,
    AVDTPSignalKindGeneralReject,
    // The pending GET_ALL_CAPABILITIES refused with signal ID 0 instead of its own, even as a command (see the implementation)
    AVDTPSignalKindMalformedGetAllCapabilitiesReject,
    AVDTPSignalKindUnmatchedResponse,   // A response to something else: to be ignored
};

// pendingLabel and pendingSignal are only looked at when hasPending is YES
AVDTPSignalKind AVDTPClassifySignal(uint8_t messageType, uint8_t label, uint8_t signal,
                                    BOOL hasPending, uint8_t pendingLabel, uint8_t pendingSignal);

// Whether to ask with GET_CAPABILITIES right away: GET_ALL_CAPABILITIES exists only from AVDTP 1.3 on. NO for 0 (unknown)
BOOL AVDTPVersionPrefersGetCapabilities(uint16_t version);

// The AVDTP version (0x0102 for 1.2) in an SDP ProtocolDescriptorList: a sequence of protocols, each a sequence of the
// protocol's UUID and its parameters. 0 when it is missing or anything has another type than expected
uint16_t AVDTPVersionFromProtocolDescriptorList(IOBluetoothSDPDataElement *_Nullable list);

// The AVDTP version of the device's Audio Sink service in the SDP records macOS has cached; never queries the device.
// 0 when there is no such record, or no version in it
uint16_t AVDTPCachedSinkVersion(IOBluetoothDevice *_Nullable device);

NS_ASSUME_NONNULL_END
