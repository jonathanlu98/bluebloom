// StreamController: the resident controller for one pair of headphones. Connecting is up to the user (connectNow); otherwise it only waits for the headphones to connect to this Mac by
// themselves (powered on, or bluetoothd reconnecting after the link dropped) and grabs them then, once each time. It never retries on its own: after an attempt fails it reports why
// (LinkStatusFailed, LinkStatusBusy, LinkStatusWaitingHeadset) and waits again. When a session hands the headphones back to macOS as decided by capabilitiesHandler, it stays in
// LinkStatusSystem. Shared by the command-line serve and the menu bar app.
// A change of inheritACLPriority while running drops the link and connects again, so the change is tried on a new link.

#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import "A2DPSource.h"
#import "HeadsetControls.h"

NS_ASSUME_NONNULL_BEGIN

@interface StreamController : NSObject

@property (nonatomic, readonly) IOBluetoothDevice *device;
@property (nonatomic, readonly, getter=isRunning) BOOL running;
@property (nonatomic, readonly) LinkStatus status;
// Called when the status changes (main queue)
@property (nonatomic, copy, nullable) void (^statusHandler)(LinkStatus status, double sampleRate, int batteryPercent);

// Headphones volume 0–127 (AVRCP absolute volume); -1 means there is currently no AVRCP channel
@property (nonatomic, copy, nullable) void (^remoteVolumeHandler)(int volume);
// Headphones button press (an AvrcpOperation value) and whether sound was streaming within the last second
@property (nonatomic, copy, nullable) void (^remoteOperationHandler)(uint8_t operation, BOOL soundPlaying);
// Set the headphones volume via AVRCP; returns NO when there is no AVRCP channel
- (BOOL)setRemoteVolume:(int)volume;
// Gracefully closes any open RFCOMM headset command channel on the active session without ending audio (e.g. before sleep)
- (void)closeCommandLink;

// Called before each session starts to provide the codec options for these headphones; default options are used if unset
@property (nonatomic, copy, nullable) CodecOptions *_Nonnull (^optionsProvider)(void);
// Called before each session starts to provide the commands for these headphones (see A2DPSource.commandPlan); nil or an
// empty plan runs nothing. A session that starts by itself within half a minute of commands sent while connecting does not
// send those again, so commands that make the headphones drop and reconnect cannot loop. The commands for the moment before
// Blue Bloom gives the headphones up are run by stopWithCompletion:
@property (nonatomic, copy, nullable) HeadsetCommandPlan *_Nullable (^commandPlanProvider)(void);
// Called when the headphones' capabilities are known (see A2DPSource.capabilitiesHandler); returning NO hands the headphones back to macOS
@property (nonatomic, copy, nullable) BOOL (^capabilitiesHandler)(NSArray<RemoteCodec *> *codecs);
// The AVRCP channel is held by macOS, so volume cannot be handed to the headphones' amplifier (see A2DPSource.remoteControlBlockedHandler)
@property (nonatomic, copy, nullable) void (^remoteControlBlockedHandler)(BOOL blocked);
// Found while running that the headphones cannot take a high bitrate for some codec (see A2DPSource.codecLimitHandler)
@property (nonatomic, copy, nullable) void (^codecLimitHandler)(CodecID codec, double maxKbps);
// Change codec options while streaming (without disconnecting the headphones; closes and reconfigures the stream if needed)
- (void)updateOptions:(CodecOptions *)options NS_SWIFT_NAME(updateOptions(_:));
// Runs commands now (a button in the app, a moment only the app knows): through the session when it has the headphones,
// otherwise on a connection of its own, which also reaches headphones left to macOS; systemState is then what the commands'
// conditions are checked against. completion (main queue): outcomes by command identifier
- (void)sendCommands:(NSArray<HeadsetCommand *> *)commands systemState:(nullable HeadsetState *)state
          completion:(nullable void (^)(NSDictionary<NSString *, NSNumber *> *outcomes))completion;
// The same with a report per command
- (void)sendCommands:(NSArray<HeadsetCommand *> *)commands systemState:(nullable HeadsetState *)state
    reportCompletion:(nullable void (^)(NSDictionary<NSString *, HeadsetCommandReport *> *reports))completion
    NS_SWIFT_NAME(send(_:systemState:reportCompletion:));
// How a command the session ran by itself went (main queue), by its identifier; set before start
@property (nonatomic, copy, nullable) void (^commandOutcomeHandler)(NSString *identifier, HeadsetCommandOutcome outcome);
// The same in detail (failure, bytes written and received), for the app's log of what commands did (main queue); set before
// start. Only reports: what runs and how is up to the session. Only for what the session ran of its own accord: commands given
// to sendCommands are reported to their completion alone
@property (nonatomic, copy, nullable) void (^commandReportHandler)(NSString *identifier, HeadsetCommandReport *report);
// The controls of these headphones (HeadsetControls.h): their writes and reads go through sendCommands, one at a time, and
// their state follows the link (ready when a session has chosen a codec, or systemLinkReady; lost when the session ends or
// systemLinkLost). Set its controls when the plugins switched on change
@property (nonatomic, readonly) HeadsetControlChannel *controlChannel;
// Failures of automatic commands and control operations of these headphones; a critical command whose retries ran out
// does not run automatically again on the same connection
@property (nonatomic, readonly) HeadsetHealthMonitor *healthMonitor;
// Headphones that macOS has are ready for controls (the app's systemConnected moment), or gone from it (disconnected, no
// longer the current headphones, no longer left to macOS). Ready counts once per connection: calling it again does nothing
// until systemLinkLost
- (void)systemLinkReady;
// The same, choosing whether the controls' onConnect reads and restores run now (NO while macOS has the headphones only for a
// call: the controls work by hand, and are read once Blue Bloom has the headphones again)
- (void)systemLinkReadyRunningOnConnect:(BOOL)onConnect NS_SWIFT_NAME(systemLinkReady(runningOnConnect:));
- (void)systemLinkLost;
// The commands for these headphones changed (one switched off, a plugin switched on, off or moved): the running session
// takes the plan anew from commandPlanProvider for its later moments and its reports
- (void)refreshCommandPlan;
// Desired sample rate (the source track's sample rate or a value fixed by the user); 0 means unspecified
@property (nonatomic) double desiredSampleRate;
// See A2DPSource.inheritACLPriority; YES by default. Main queue. Given to every session, the current one included (a session
// waiting for the headphones takes it on their next connection). A change while running drops the link of a session that has
// the headphones and connects again (relinkWithReason:); setting the value it already has does nothing, so set it before
// start without any reconnection
@property (nonatomic) BOOL inheritACLPriority;

// Information about the current session (see the A2DPSource properties of the same names)
@property (nonatomic, readonly, nullable) CodecConfiguration *configuration;
@property (nonatomic, readonly, nullable) NSArray<RemoteCodec *> *remoteCodecs;
@property (nonatomic, readonly, nullable) CodecID fallbackCodec;
@property (nonatomic, readonly) CodecFallbackReason fallbackReason;
@property (nonatomic, readonly) double recentKbps;
@property (nonatomic, readonly) double droppedSeconds;
@property (nonatomic, readonly) MediaStreamerBlockStats writeBlockStats;
@property (nonatomic, readonly) BOOL shortPacketsActive;
@property (nonatomic, readonly) uint16_t effectiveMTU;
@property (nonatomic, readonly) uint16_t channelMTU;
// Of the current session, or of the last one that got the link while a new one still waits for it
@property (nonatomic, readonly) SourceTakeover takeover;
- (void)braceFor:(double)seconds;
@property (nonatomic, readonly) double headsetDelayMs;
@property (nonatomic, readonly, nullable) NSUUID *deviceIdentifier;
// NO without a session
@property (nonatomic, readonly) BOOL offersHandsfree;

// virtualDevice: YES fetches sound from the virtual device, NO captures the whole machine's sound with a process tap
- (instancetype)initWithDevice:(IOBluetoothDevice *)device virtualDevice:(BOOL)virtualDevice;
// Start waiting for the headphones to connect by themselves (LinkStatusStandby). Ignored, as connectNow, while a stop is still
// under way (until the completion of stopWithCompletion:)
- (void)start;
// Connect now, at the user's request: page the headphones and take them over (from macOS too, which forces a disconnect); starts the controller if needed.
// Replaces a session that is waiting or connecting; while one is handing the headphones to macOS, connects as soon as it ended
- (void)connectNow;
// End the current session (close the stream, hand the headphones back to macOS), then call completion
- (void)stopWithCompletion:(nullable dispatch_block_t)completion;
// The same, running these commands first when the session has the headphones (the app's commands for being switched off or
// quitting), in one round with the plan's commands for giving the headphones up: one time limit for all
// (HeadsetCommandLeaveBudgetSeconds), and what several of them would do alike is done once
// handBack: ask macOS to connect the headphones again (handToSystemWithReason:), which takes a few seconds longer. Without it
// they are left disconnected: only for a stop that takes them over again right away
- (void)stopAfterCommands:(NSArray<HeadsetCommand *> *)commands handBack:(BOOL)handBack completion:(nullable dispatch_block_t)completion;
// Hand the headphones to macOS for now (the app uses it while a call needs their microphone): the session drops the link and
// asks bluetoothd to connect them as usual (A2DPSource handToSystemWithReason:), then the controller keeps running in
// LinkStatusSystem and does not take them over again until connectNow. NO, doing nothing, when no session holds them
- (BOOL)handToSystemWithReason:(NSString *)reason;

@end

NS_ASSUME_NONNULL_END
