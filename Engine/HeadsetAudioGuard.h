// HeadsetAudioGuard: keeps macOS from using the headphones through the call channel (HFP).
// After A2DP is grabbed, bluetoothd still connects HFP, and coreaudiod may publish it as "<address>:output" / "<address>:input"
// and make them the temporary default input/output. As soon as any program uses it, the SCO link opens and permanently takes airtime, leaving aptX only 200–280kbps (observed 2026-10-12).
// The guard switches the default device back to the original one whenever it gets switched over. The real fix is taking over the hands-free channel (HandsfreeGateway); the guard is only a fallback when that fails.
// Hog mode is not used: observed on macOS 27 that after hogging, other processes still read HogMode as -1 and can start IO on the device anyway.

#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Whether a Core Audio device with these properties is macOS's music (A2DP) output for the headphones at address: their own UID
// ("<address>:output" or "<address>-tacl"), never the call transport ("<address>-tsco"), Bluetooth Classic, stereo, and at
// 32 kHz or more (the call device shares the ":output" UID but runs at 8 to 24 kHz and is mono)
BOOL HeadsetIsMusicOutput(NSString *_Nullable uid, NSString *address, UInt32 transportType, UInt32 outputChannels, double sampleRate);

@interface HeadsetAudioGuard : NSObject

@property (nonatomic, copy, nullable) void (^logHandler)(NSString *message);

// address: Bluetooth address, separated by either "-" or ":"
- (instancetype)initWithAddress:(NSString *)address;
- (void)start;
- (void)stop;
// Whether coreaudiod has a device for these headphones: macOS holds their A2DP ("<address>-tacl") or HFP audio
- (BOOL)systemHasHeadphonesDevice;
// Whether macOS has the headphones' music output (A2DP): their "<address>:output" device at 32 kHz or more. The same UID is
// the call device while only HFP is up, which runs at 16 kHz (mSBC) or 8 kHz (CVSD)
- (BOOL)systemHasHeadphonesMusicOutput;
// macOS's music (A2DP) output device for the headphones, by HeadsetIsMusicOutput; kAudioObjectUnknown when there is none or only
// their call device. Starting IO on the call device would open SCO, so never fall back to another device. Read only
- (AudioObjectID)musicOutputDevice;

@end

NS_ASSUME_NONNULL_END
