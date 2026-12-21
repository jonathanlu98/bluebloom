// A2DPSource: one A2DP session with a pair of headphones. Grab the AVDTP signaling, HFP and AVRCP channels → query the codec
// capabilities of every headphone endpoint → pick the best usable codec and sample rate by user preference and priority →
// configure, open the media channel → stream; answer the headphones' signaling as ACP; SUSPEND on silence, START on sound;
// close the stream and reconfigure when the sample rate or codec options change; fall back by priority when a codec is unusable.

#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import "A2DPCodec.h"
#import "MediaStreamer.h"
#import "NativeWarmup.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SourceMode) {
    SourceModeProbe,  // Only query capabilities, then finish
    SourceModePlay,
};

typedef NS_ENUM(NSInteger, LinkStatus) {
    LinkStatusConnecting,      // Connecting, grabbing channels
    LinkStatusWaitingHeadset,  // Headphones do not answer paging (during an attempt the user asked for)
    LinkStatusStreaming,       // Streaming
    LinkStatusIdle,            // Connected, in idle suspend
    LinkStatusFailed,          // The last attempt failed; the user retries it (StreamController)
    LinkStatusStopped,         // Disabled (StreamController)
    LinkStatusSystem,          // Headphones left for macOS to connect (in auto mode our codec is no better than the system's) (StreamController)
    LinkStatusBusy,            // Headphones refuse to open a stream: multipoint headphones are giving audio to another device; the user retries (StreamController)
    LinkStatusStandby,         // Nothing requested: waiting for the headphones to connect to this Mac by themselves (see waitForLink)
};

// Why the most preferred codec was not used
typedef NS_ENUM(NSInteger, CodecFallbackReason) {
    CodecFallbackNone,
    CodecFallbackUnsupportedRate,     // The codec does not support the source sample rate (e.g. a 48k-only codec with a 44.1k source)
    CodecFallbackEncoderUnavailable,  // The encoder cannot be opened
    CodecFallbackRejected,            // The headphones rejected the configuration
    CodecFallbackEncoderFailed,       // The encoder failed while streaming
    CodecFallbackEndpointBusy,        // The headphone endpoint is already in use
};

// How a session got the headphones' link
typedef NS_ENUM(NSInteger, SourceTakeoverMethod) {
    SourceTakeoverNone,     // No link yet
    SourceTakeoverInPlace,  // Forced macOS off the link it had and used that link (takeOverInPlace)
    SourceTakeoverPassive,  // Grabbed the channels as the headphones connected by themselves, without a forced disconnect
    SourceTakeoverPaged,    // Grabbed the channels while a connection we asked for was set up
};

typedef struct {
    SourceTakeoverMethod method;
    ACLWarmupState warmup;  // The inherit-acl-priority experiment (NativeWarmup); only in place
    double warmupMs;        // What the warmup added before the forced disconnect; 0 when there was none
} SourceTakeover;

// For logs and diagnostics, e.g. "in-place, ACL warmup succeeded (162 ms)"
NSString *SourceTakeoverDescription(SourceTakeover takeover);

// Session exit codes
enum {
    SourceExitHandedToSystem = 10,  // Headphones handed back to macOS as decided by takeoverDecider
    // Headphones refused to open a stream or took it back (endpoint stays busy, OPEN/START refused, headphones sent CLOSE/ABORT while streaming):
    // multipoint headphones are giving audio to another device (observed 2026-10-13, WH-1000XM4 also connected to an iPhone). The controller reports it (LinkStatusBusy)
    // unless the session had been streaming (then the headphones were powered off or switched away)
    SourceExitHeadsetBusy = 11,
    SourceExitRetryNow = 12,        // User clicked "Retry Now": end the current session and start a new one immediately
    SourceExitStallRecovery = 14,   // Media channel stalled and headphones did not answer ABORT: force baseband disconnect and reconnect actively
    SourceExitRelink = 15,          // An experiment that only counts on a new link changed: the link was dropped, connect again
};

// UID of the virtual device, matches kDeviceUID in Driver/BlueBloomDevice.c
extern NSString *const VirtualDeviceUID;

// What the headphones say about themselves, for logs and diagnostics: Class of Device and the SDP Device ID record
// (vendor ID and its source, product ID, version), e.g. "class 0x240404, vendor 0x000A (Bluetooth SIG), product 0xFFFF, version 0xFFFF".
// Read from macOS's SDP cache, so it also works while the headphones are not connected (if they were connected before).
NSString *A2DPDeviceIdentity(IOBluetoothDevice *device);

@interface A2DPSource : NSObject
- (instancetype)initWithDevice:(IOBluetoothDevice *)device mode:(SourceMode)mode rate:(double)rate file:(nullable NSString *)file
                       seconds:(double)seconds systemAudio:(BOOL)systemAudio;
@property (nonatomic) BOOL useVirtualDevice;
// Codec options; while streaming use updateOptions: instead
@property (nonatomic, copy) CodecOptions *options;
// YES: don't ask bluetoothd to connect, wait until the link comes up by itself (the headphones power on and connect to this Mac,
// or bluetoothd reconnects after the link dropped) and grab the channels then; a link that is already up is left alone until
// it goes down. With inherit-acl-priority enabled (and skipPassiveWarmup NO), waits for macOS to connect native A2DP first
// and takes that link over in place; if that in-place takeover fails after forcing macOS off the link (ACL dropped or grabbing
// on the link failed), sets passiveWarmupDroppedLink so the next passive round falls back once to direct grabbing
// (skipPassiveWarmup) instead of repeating a forced-disconnect loop. Otherwise grabs the channels directly for that one round:
// if the grab fails the session ends without forcing a disconnect or paging, and the headphones stay connected to macOS.
// (Bathys keeps the link through a power cycle and reconnects A2DP on it to macOS; the user takes it over with connectNow)
@property (nonatomic) BOOL waitForLink;
// With waitForLink: skip waiting for macOS native A2DP and grab the channels directly for this session (set for one round
// after a passive in-place takeover failed, to avoid a reconnect-disconnect loop)
@property (nonatomic) BOOL skipPassiveWarmup;
// With waitForLink: if the link is up when the session starts, release it once (unless macOS has the headphones' audio); set
// after a session whose headphones left (headphonesLeft), since bluetoothd keeps that link up
@property (nonatomic) BOOL releaseLingeringLink;
// The session before this one dropped the link to rebuild it (relinkWithReason:): let macOS connect the headphones' audio
// first and take that link over in place, also when the link is already coming back by itself
@property (nonatomic) BOOL relinking;
// After the session ended: the headphones closed the stream and every other channel of ours while it was established, as when
// they power off
@property (nonatomic, readonly) BOOL headphonesLeft;
// After the session ended: a passive in-place takeover failed after forcing macOS off the link (ACL dropped or grabbing on the
// link failed), so the next passive round should fall back to direct grabbing once (skipPassiveWarmup)
@property (nonatomic, readonly) BOOL passiveWarmupDroppedLink;
// Change options while streaming (e.g. the user switched codec): if the chosen codec or its parameters change, close the stream and reconfigure without disconnecting the headphones
- (void)updateOptions:(CodecOptions *)options;
// Desired sample rate (the source track's sample rate or a value fixed by the user); 0 means use the capture source's current sample rate.
// In virtual device mode the session sets the virtual device's nominal sample rate to the closest value supported by the chosen codec
@property (nonatomic) double desiredSampleRate;

// Codecs declared by all headphone endpoints (available only after capabilities are queried)
@property (nonatomic, readonly, nullable) NSArray<RemoteCodec *> *remoteCodecs;
// Current configuration (while streaming or suspended)
@property (nonatomic, readonly, nullable) CodecConfiguration *configuration;
// A codec with higher priority than the current one that was not used, and why (for the UI to explain); nil / CodecFallbackNone when all were used
@property (nonatomic, readonly, nullable) CodecID fallbackCodec;
@property (nonatomic, readonly) CodecFallbackReason fallbackReason;
// Over-the-air bitrate over the last 1 second (kbps); 0 when not streaming
@property (nonatomic, readonly) double recentKbps;
// Captured audio thrown away because the link could not carry it in time, in seconds, counted since the capture started (it
// starts again with a new session); what is heard as dropouts. 0 without live capture
@property (nonatomic, readonly) double droppedSeconds;
// Write blocking statistics of the current stream (MediaStreamer blockStats; they start again when the stream is rebuilt).
// All zero, with send buffer sizes -1, when there is no stream
@property (nonatomic, readonly) MediaStreamerBlockStats writeBlockStats;
// The current session caps media packets to 2-DH3 for a Bluetooth LE pointer on the radio (Coexistence.h)
@property (nonatomic, readonly) BOOL shortPacketsActive;
// Effective outgoing MTU handed to the encoder (0 when there is no stream)
@property (nonatomic, readonly) uint16_t effectiveMTU;
// Outgoing MTU of the media channel itself (0 when there is no stream)
@property (nonatomic, readonly) uint16_t channelMTU;
// How this session got the link, and whether the inherit-acl-priority warmup ran
@property (nonatomic, readonly) SourceTakeover takeover;
// The short-packets experiment changed: apply the effective MTU to the running encoder in place. Nothing without a stream
- (void)shortPacketsChanged;
// Close the stream, drop the link, wait until it is really down (so nothing set on it survives) and end with
// SourceExitRelink. Returns NO, doing nothing, while no link has been taken over yet or the session is already ending
- (BOOL)relinkWithReason:(NSString *)reason;
// Close the stream and hand the headphones to macOS, as when none of their codecs beats the system's: drop the link, then ask
// bluetoothd for one ordinary connection, so it connects A2DP, HFP and AVRCP as usual; ends with SourceExitHandedToSystem.
// Returns NO, doing nothing, while no link has been taken over yet or the session is already ending
- (BOOL)handToSystemWithReason:(NSString *)reason;
// Ahead of radio activity known to be coming: an adaptive bitrate holds one tier lower for this long (codecs with BitrateAdapter,
// and LDAC's own adaptive bitrate). Nothing when not streaming or at a fixed bitrate
- (void)braceFor:(double)seconds;
// Playback delay reported by the headphones (ms), 0 if not reported
@property (nonatomic, readonly) double headsetDelayMs;
// UUID bluetoothd assigns to these headphones (macOS uses it as the accessory identifier when publishing the headphones' power source); nil until found
@property (nonatomic, readonly, nullable) NSUUID *deviceIdentifier;
// Whether the headphones offer the hands-free profile (HFP), which a call needs for their microphone: what this session knows
// (it holds or looked up their HFP channel), else bluetoothd's service list, else macOS's SDP cache, which can still be empty
// right after launch. May ask bluetoothd (synchronous); main queue
@property (nonatomic, readonly) BOOL offersHandsfree;

// Called after capabilities are queried (main queue), for caching and UI display; return NO to not stream and hand the headphones back to macOS (the session ends with SourceExitHandedToSystem)
@property (nonatomic, copy, nullable) BOOL (^capabilitiesHandler)(NSArray<RemoteCodec *> *codecs);
// YES when the AVRCP channel is held by the system and volume cannot be handed to the headphones' amplifier; NO once grabbed back or when the session ends (main queue).
// Does not apply when the headphones do not support absolute volume (software volume is normal then)
@property (nonatomic, copy, nullable) void (^remoteControlBlockedHandler)(BOOL blocked);
// Called when we find at runtime that the headphones cannot take a high bitrate of some codec (main queue), giving the highest bitrate (kbps) to use from now on, to be stored per device (and passed back later via options.maxKbps)
@property (nonatomic, copy, nullable) void (^codecLimitHandler)(CodecID codec, double maxKbps);
// Called when the session ends (instead of the default exit); serve mode and the app use it to start a new session in the same process
@property (nonatomic, copy, nullable) void (^terminationHandler)(int exitCode);
// Called on status changes (main queue), for display in the app
@property (nonatomic, copy, nullable) void (^statusHandler)(LinkStatus status, double sampleRate, int batteryPercent);
// When the headphones' AVRCP channel is grabbed and they support absolute volume, reports headphone volume 0–127; reports -1 when the AVRCP channel is lost
@property (nonatomic, copy, nullable) void (^remoteVolumeHandler)(int volume);
// Headphone button presses (AvrcpOperation values); soundPlaying says whether sound was streaming within the last second,
// for a handler that turns play and pause into a toggle
@property (nonatomic, copy, nullable) void (^remoteOperationHandler)(uint8_t operation, BOOL soundPlaying);
// Set headphone volume 0–127 via AVRCP; returns NO when there is no AVRCP channel
- (BOOL)setRemoteVolume:(int)volume;
- (void)start;
- (void)stopWithReason:(NSString *)reason exitCode:(int)exitCode;
@end

NS_ASSUME_NONNULL_END
