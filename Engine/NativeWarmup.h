// NativeWarmup: plays a moment of silence through macOS's own A2DP output for the headphones, right before their link is taken
// over in place (the inherit-acl-priority experiment, GitHub issue #18).
// bluetoothd raises the link's priority in the Bluetooth controller about 4 ms after Core Audio starts the headphones' output,
// without waiting for the headphones to accept START, and lowers it again only when a regular AVDTP suspend succeeds, about 30 ms
// after the output stops (read from bluetoothd of macOS 27.0 26A428 and its log on an Apple N1, 2026-12). A forced disconnect
// closes the stream without a suspend, so one sent while the output is still running leaves the link raised for whoever uses
// it next. Whether the controller keeps favoring it for our own channel is what the experiment is there to find out.
// Hence the one rule: the forced disconnect goes out while the silence is still playing; stop only once macOS has let go.
// The default output device is never changed, and the silence goes to the given device only.

#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, ACLWarmupState) {
    ACLWarmupNone,       // Not attempted: the experiment is off, or the link was not taken over in place
    ACLWarmupSucceeded,  // Silence was playing when the forced disconnect was sent
    ACLWarmupSkipped,    // macOS had no music output for the headphones (or only their call device)
    ACLWarmupFailed,     // The output did not start or stopped by itself, or the link was lost afterwards
};

// How long silence plays before the forced disconnect: plenty over the 4 ms bluetoothd needs, short enough not to notice
extern const double kNativeWarmupDurationSeconds;

// The Core Audio calls, replaceable for tests
typedef struct {
    OSStatus (*createIOProc)(AudioObjectID device, AudioDeviceIOProc proc, void *_Nullable clientData, AudioDeviceIOProcID _Nullable *_Nonnull procID);
    OSStatus (*start)(AudioObjectID device, AudioDeviceIOProcID _Nullable procID);
    OSStatus (*stop)(AudioObjectID device, AudioDeviceIOProcID _Nullable procID);
    OSStatus (*destroyIOProc)(AudioObjectID device, AudioDeviceIOProcID procID);
    BOOL (*isRunning)(AudioObjectID device);
} NativeWarmupHAL;

// Zeroes every output buffer. Runs on Core Audio's real-time thread: no lock, allocation, Objective-C or IO
OSStatus NativeWarmupSilenceIOProc(AudioObjectID device, const AudioTimeStamp *_Nullable now, const AudioBufferList *_Nullable input,
                                   const AudioTimeStamp *_Nullable inputTime, AudioBufferList *_Nullable output,
                                   const AudioTimeStamp *_Nullable outputTime, void *_Nullable clientData);

// One warmup, used once. Main thread only; Core Audio is called on a queue of its own, since starting or stopping a Bluetooth
// output can block
@interface NativeWarmup : NSObject

- (instancetype)initWithDevice:(AudioObjectID)device;
// hal: NULL for Core Audio
- (instancetype)initWithDevice:(AudioObjectID)device hal:(const NativeWarmupHAL *_Nullable)hal NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
// Starts the silence, then calls ready once on the main queue: with ACLWarmupSucceeded after kNativeWarmupDurationSeconds of it,
// the silence still playing, or with ACLWarmupFailed as soon as it cannot start (or has not within a second). Either way the
// caller sends its forced disconnect inside ready and calls stop later. reason: why it failed, nil otherwise.
// Never called after stop
- (void)startThen:(void (^)(ACLWarmupState state, NSString *_Nullable reason))ready;
// Stops the silence and removes the IO proc, exactly once however often it is called (also by dealloc). Returns at once
- (void)stop;
// Since startThen: was called; and the part of it the silence has been playing, 0 when it is not
@property (nonatomic, readonly) double elapsedMs;
@property (nonatomic, readonly) double silenceMs;

@end

NS_ASSUME_NONNULL_END
