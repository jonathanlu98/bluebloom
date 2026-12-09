// SystemAudio: captures the sound to stream to the headphones, from one of two sources:
//   - process tap (macOS 14.2+) captures the whole machine's output; the built-in speakers are muted while capturing;
//   - virtual device (Driver/BlueBloomDevice.c): the user picks this device in Sound settings, the driver buffers what apps play, and this class periodically fetches it through a custom property.
//     The sound is handed out at a fixed sample rate chosen at creation; while the device runs at another one (a player holding
//     it exclusively picks the track's rate, and nobody else may change it) it is converted here (RateConverter).

#import <Foundation/Foundation.h>
#import "PCMSource.h"

NS_ASSUME_NONNULL_BEGIN

@interface SystemAudioSource : NSObject <PCMSource>

// The rate of the samples read from this source; in virtual device mode the device's own rate may differ (deviceSampleRate)
@property (nonatomic, readonly) double sampleRate;
@property (nonatomic, readonly) NSString *formatDescription;
@property (nonatomic, readonly) uint64_t capturedFrames;
@property (nonatomic, readonly) uint64_t droppedFrames;
@property (nonatomic, readonly) uint64_t silentReads;
// Seconds since the last non-zero sample was captured; seconds since start if there has never been sound
@property (nonatomic, readonly) double secondsSinceSound;
// Called (on the main queue) when the device's nominal sample rate changes in virtual device mode
@property (nonatomic, copy, nullable) void (^sampleRateChangedHandler)(double rate);

- (nullable instancetype)initWithError:(NSString *_Nullable *_Nullable)error;
// Fetch sound from the virtual device (does not open an input, needs no microphone permission). rate is the sample rate to
// hand the sound out at; 0 means the device's current one
- (nullable instancetype)initWithDeviceUID:(NSString *)uid sampleRate:(double)rate error:(NSString *_Nullable *_Nullable)error;
// The virtual device's current nominal sample rate (read live; returns sampleRate in process tap mode)
@property (nonatomic, readonly) double deviceSampleRate;
// Ask the virtual device to change its nominal sample rate (the driver goes through a configuration change, which takes effect later and fires sampleRateChangedHandler); returns NO in process tap mode
- (BOOL)setDeviceSampleRate:(double)rate;
// The process that holds the virtual device exclusively (hog mode), 0 when there is none or it is this process. While another
// process holds it, macOS refuses every property write to the device from anyone else, the sample rate included
@property (nonatomic, readonly) pid_t deviceExclusiveOwner;
- (BOOL)start:(NSString *_Nullable *_Nullable)error;
- (void)stop;
// Called periodically while streaming is paused: drops old data and keeps only a short recent stretch (not counted as dropped), so the buffer stays small until the stream resumes
- (void)keepRecentOnly;
// Discards everything captured so far (not counted as dropped); called when a stream starts or resumes, see the implementation
- (void)dropBacklog;
// Virtual device mode: new sound is announced through dataHandler, so the streamer can wait for it instead of checking the buffer every 2 ms
@property (nonatomic, readonly) BOOL signalsData;
// Virtual device mode: called on the fetch thread after every fetch that brought new frames (after they are readable); nil to stop.
// Keep it short: it runs between two fetches
@property (atomic, copy, nullable) void (^dataHandler)(void);
// While the stream is suspended (silence), fetch from the virtual device every 100 ms instead of every 20 ms: only the onset of
// sound has to be noticed then, and the idle check that resumes the stream runs every 200 ms anyway
@property (nonatomic) BOOL lowPower;

@end

NS_ASSUME_NONNULL_END
