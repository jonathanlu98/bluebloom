// Experiment switches for investigating dropouts. None has been shown to prevent dropouts, and every switch is off by default
// except shortPackets, which is shipped behavior that can be turned off here for a comparison. The values live in
// NSUserDefaults under the keys below. The app and the
// command-line tool each keep their own: the app's (domain app.bluebloom) are set in its hidden Settings › Advanced ›
// Experiments section, the tool's (app.bluebloom.cli) with its flags, and `defaults write <domain> <key>` reaches either.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Whether the app shows the Experiments section (Option-click the version in Settings › About). Not an experiment itself:
// resetAll leaves it alone
extern NSString *const BBExperimentsVisibleKey;

extern NSString *const BBExperimentSlowABRKey;
extern NSString *const BBExperimentInheritACLPriorityKey;
extern NSString *const BBExperimentShortPacketsKey;

// Posted after a switch changed, by whatever way within this process (the app's toggles, a setter, resetAll), on the thread
// that changed it. userInfo[BBExperimentChangedKey] is the switch's defaults key
extern NSNotificationName const BBExperimentsDidChangeNotification;
extern NSString *const BBExperimentChangedKey;

@interface BBExperiments : NSObject

@property (class, readonly) BBExperiments *shared;

// While streaming
// Always use slow adaptive bitrate recovery (BitrateAdapter) even off 2.4 GHz Wi-Fi (automatic on 2.4 GHz)
@property (nonatomic) BOOL slowABR;
// Cap SBC and aptX packets to 2-DH3 (363 B) while a Bluetooth LE pointer shares the radio (Coexistence.h A2DPEffectiveMTU).
// On by default; a change applies to the current stream in place
@property (nonatomic) BOOL shortPackets;

// While connecting
// Before taking the link over from macOS, play silence through macOS's own A2DP output and force the disconnect while it is
// still playing: bluetoothd raises the link's priority in the controller when its stream starts and only lowers it after a
// regular suspend, so the link would be handed over still raised (NativeWarmup, GitHub issue #18). Off by default; a change
// reconnects the headphones, since the priority lives as long as the link
@property (nonatomic) BOOL inheritACLPriority;

// Test harness, set from the command line or with `defaults write` only
// Suspend this many seconds after START (0 = off) and resume testResumeAfterSeconds later, once per session, so a run does
// not depend on the audio source going silent
@property (nonatomic) double testSuspendAfterSeconds;    // default 0
@property (nonatomic) double testResumeAfterSeconds;     // default 20, at least 1
// App only: connect on launch without waiting for the headphones to connect by themselves (BBExpAutoConnect)
@property (nonatomic, readonly) BOOL autoConnect;

// The switches that differ from their defaults, for the log and the diagnostics summary: "none", or for example
// "slow-abr, short-packets off"
@property (nonatomic, readonly) NSString *summary;
// Number of switches that differ from their defaults (the test harness values count too)
@property (nonatomic, readonly) NSInteger activeCount;

// Puts every switch and value back to its default
+ (void)resetAll;

@end

NS_ASSUME_NONNULL_END
