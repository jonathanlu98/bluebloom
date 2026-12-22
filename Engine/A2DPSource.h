// A2DPSource: one A2DP session with a pair of headphones. Grab the AVDTP signaling, HFP and AVRCP channels → query the codec
// capabilities of every headphone endpoint → pick the best usable codec and sample rate by user preference and priority →
// configure, open the media channel → stream; answer the headphones' signaling as ACP; SUSPEND on silence, START on sound;
// close the stream and reconfigure when the sample rate or codec options change; fall back by priority when a codec is unusable.

#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import "A2DPCodec.h"
#import "HeadsetCommands.h"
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
    ACLWarmupState warmup;  // The ACL priority warmup (inheritACLPriority, NativeWarmup); only in place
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
    SourceExitRelink = 15,          // A setting that only counts on a new link changed: the link was dropped, connect again
};

// UID of the virtual device, matches kDeviceUID in Driver/BlueBloomDevice.c
extern NSString *const VirtualDeviceUID;

// What the headphones say about themselves, for logs and diagnostics: Class of Device and the SDP Device ID record
// (vendor ID and its source, product ID, version), e.g. "class 0x240404, vendor 0x000A (Bluetooth SIG), product 0xFFFF, version 0xFFFF".
// Read from macOS's SDP cache, so it also works while the headphones are not connected (if they were connected before).
NSString *A2DPDeviceIdentity(IOBluetoothDevice *device);
// The vendor and product ID of that Device ID record; NO when the headphones have none (or macOS has not read it yet)
BOOL A2DPDeviceIDs(IOBluetoothDevice *device, uint16_t *_Nullable vendorID, uint16_t *_Nullable productID);

@interface A2DPSource : NSObject
- (instancetype)initWithDevice:(IOBluetoothDevice *)device mode:(SourceMode)mode rate:(double)rate file:(nullable NSString *)file
                       seconds:(double)seconds systemAudio:(BOOL)systemAudio;
@property (nonatomic) BOOL useVirtualDevice;
// Codec options; while streaming use updateOptions: instead
@property (nonatomic, copy) CodecOptions *options;
// YES: don't ask bluetoothd to connect, wait until the link comes up by itself (the headphones power on and connect to this Mac,
// or bluetoothd reconnects after the link dropped) and grab the channels then; a link that is already up is left alone until
// it goes down. With inheritACLPriority on (and skipPassiveWarmup NO), waits for macOS to connect native A2DP first
// and takes that link over in place; if that in-place takeover fails after forcing macOS off the link (ACL dropped or grabbing
// on the link failed), sets passiveWarmupDroppedLink so the next passive round falls back once to direct grabbing
// (skipPassiveWarmup) instead of repeating a forced-disconnect loop. Otherwise grabs the channels directly for that one round:
// if the grab fails the session ends without forcing a disconnect or paging, and the headphones stay connected to macOS.
// (Bathys keeps the link through a power cycle and reconnects A2DP on it to macOS; the user takes it over with connectNow)
@property (nonatomic) BOOL waitForLink;
// With waitForLink: skip waiting for macOS native A2DP and grab the channels directly for this session (set for one round
// after a passive in-place takeover failed, to avoid a reconnect-disconnect loop)
@property (nonatomic) BOOL skipPassiveWarmup;
// Before taking the link over from macOS, play silence through macOS's own A2DP output and force the disconnect while it is
// still playing: bluetoothd raises the link's priority in the controller when its stream starts and only lowers it after a
// regular suspend, so the link is handed over still raised (NativeWarmup, GitHub issue #18). Also decides whether a passive
// session waits for macOS to connect native A2DP first (waitForLink). YES by default (Settings › Advanced in the app). Main
// queue: read when the session decides how to take the link, so a change counts from the next takeover; the priority lives as
// long as the link, so StreamController drops the link when it changes (relinkWithReason:)
@property (nonatomic) BOOL inheritACLPriority;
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
// Runs commands now, on this session's link, after those already under way (one RFCOMM request at a time).
// completion (main queue, optional): outcomes by command identifier; all "not run" when the session has no link
- (void)sendCommands:(NSArray<HeadsetCommand *> *)commands completion:(nullable void (^)(NSDictionary<NSString *, NSNumber *> *outcomes))completion;
// The same with a report per command (HeadsetCommandReport: why it failed, what was written and answered). How they went is
// the caller's to report: commandOutcomeHandler and commandReportHandler hear only of what the session runs of its own accord
- (void)sendCommands:(NSArray<HeadsetCommand *> *)commands
    reportCompletion:(nullable void (^)(NSDictionary<NSString *, HeadsetCommandReport *> *reports))completion;
// Commands of the plan that run of the session's own accord though another starts them (StreamController, before giving the
// headphones up): as sendCommands:completion:, and reported through commandOutcomeHandler and commandReportHandler too
- (void)sendAutomaticCommands:(NSArray<HeadsetCommand *> *)commands completion:(nullable void (^)(NSDictionary<NSString *, NSNumber *> *outcomes))completion;
// NO while the session has no link to the headphones (not started, between rounds, stopping)
@property (nonatomic, readonly) BOOL canSendCommands;
// YES once stopWithReason:exitCode: has been called and the session is tearing down
@property (nonatomic, readonly, getter=isStopping) BOOL stopping;
// YES when a command with the same action was run before a codec was chosen on this connection
- (BOOL)ranWhileConnecting:(HeadsetCommand *)command;
// The commands for these headphones (see HeadsetCommands.h). The session runs those whose moment is its own: before a codec is
// chosen (once per session; the codecs are then read again, on the same link or after a reconnect, and that answer is acted
// on), once a codec is set, and when the stream starts and pauses. The others are run by whoever knows their moment
// (StreamController, the app). nil or empty: nothing is run
@property (nonatomic, copy, nullable) HeadsetCommandPlan *commandPlan;
// How a command of the plan that the session ran of its own accord went (main queue), by its identifier; not for commands
// handed to sendCommands:reportCompletion:, whose caller reports them
@property (nonatomic, copy, nullable) void (^commandOutcomeHandler)(NSString *identifier, HeadsetCommandOutcome outcome);
// The same, as reports (main queue)
@property (nonatomic, copy, nullable) void (^commandReportHandler)(NSString *identifier, HeadsetCommandReport *report);
// Which of the plan's commands for a moment still run automatically (HeadsetHealthMonitor drops a critical command whose
// retries ran out on this connection); nil: all of them
@property (nonatomic, copy, nullable) NSArray<HeadsetCommand *> *_Nonnull (^automaticCommandFilter)(NSArray<HeadsetCommand *> *commands);
// Set before start: the same headphones had a link earlier while the app ran, which they lost. The plan's commands for
// "reconnected" then run with those for "linkReady"
@property (nonatomic) BOOL reconnection;
// Once the headphones accepted the codec (codecSelected, when the plan's linkReady commands run): the link is ready for
// controls (main queue)
@property (nonatomic, copy, nullable) dispatch_block_t linkReadyHandler;
// When this session handed connect commands to the headphones (mach_absolute_time); 0 while it has sent none
@property (nonatomic, readonly) uint64_t connectCommandsSentTicks;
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
// How this session got the link, and whether the ACL priority warmup (inheritACLPriority) ran
@property (nonatomic, readonly) SourceTakeover takeover;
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
// Gracefully closes any open RFCOMM headset command channel without ending the audio session (e.g. before macOS sleeps)
- (void)closeCommandLink;
- (void)start;
- (void)stopWithReason:(NSString *)reason exitCode:(int)exitCode;
@end

NS_ASSUME_NONNULL_END
