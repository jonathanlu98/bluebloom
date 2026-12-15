#import "NativeWarmup.h"
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <string.h>
#import "BBLog.h"

const double kNativeWarmupDurationSeconds = 0.15;
// Give up on an output that has not started by then: the takeover goes on without the warmup
static const double kStartTimeoutSeconds = 1;

OSStatus NativeWarmupSilenceIOProc(AudioObjectID device, const AudioTimeStamp *now, const AudioBufferList *input,
                                   const AudioTimeStamp *inputTime, AudioBufferList *output, const AudioTimeStamp *outputTime,
                                   void *clientData) {
    if (!output) return noErr;
    for (UInt32 i = 0; i < output->mNumberBuffers; i++) {
        AudioBuffer *buffer = &output->mBuffers[i];
        if (buffer->mData) memset(buffer->mData, 0, buffer->mDataByteSize);
    }
    return noErr;
}

static BOOL DeviceIsRunning(AudioObjectID device) {
    AudioObjectPropertyAddress address = { kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 running = 0, size = sizeof(running);
    return AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &running) == noErr && running != 0;
}

static const NativeWarmupHAL kCoreAudio = {
    .createIOProc = AudioDeviceCreateIOProcID,
    .start = AudioDeviceStart,
    .stop = AudioDeviceStop,
    .destroyIOProc = AudioDeviceDestroyIOProcID,
    .isRunning = DeviceIsRunning,
};

// The IO proc and its state, apart from NativeWarmup so the blocks on the queue keep it alive: whatever was created is removed
// even when the warmup object is gone
@interface SilentOutput : NSObject
@end

@implementation SilentOutput {
    @public
    AudioObjectID _device;
    NativeWarmupHAL _hal;
    _Atomic BOOL _cancelled;       // Set by stop: a start still waiting on the queue does nothing
    AudioDeviceIOProcID _procID;   // Queue only; NULL when there is nothing to remove
}

// Queue only
- (OSStatus)start {
    if (atomic_load(&_cancelled)) return kAudioHardwareNotRunningError;
    OSStatus status = _hal.createIOProc(_device, NativeWarmupSilenceIOProc, NULL, &_procID);
    if (status != noErr || !_procID) {
        _procID = NULL;
        return status != noErr ? status : kAudioHardwareUnspecifiedError;
    }
    if (atomic_load(&_cancelled)) {
        AudioDeviceIOProcID procID = _procID;
        _procID = NULL;
        _hal.destroyIOProc(_device, procID);
        return kAudioHardwareNotRunningError;
    }
    status = _hal.start(_device, _procID);
    if (status != noErr) [self remove];
    return status;
}

// Queue only. The device may be gone by now, which removes the IO proc with it: the calls then just return an error
- (void)remove {
    if (!_procID) return;
    AudioDeviceIOProcID procID = _procID;
    _procID = NULL;
    _hal.stop(_device, procID);
    _hal.destroyIOProc(_device, procID);
}

@end

@implementation NativeWarmup {
    SilentOutput *_output;
    dispatch_queue_t _queue;
    void (^_ready)(ACLWarmupState, NSString *);  // nil once called or stopped
    BOOL _used;
    BOOL _stopped;
    uint64_t _beganTicks;
    uint64_t _playingTicks;  // When the output had started; 0 before
}

- (instancetype)initWithDevice:(AudioObjectID)device {
    return [self initWithDevice:device hal:NULL];
}

- (instancetype)initWithDevice:(AudioObjectID)device hal:(const NativeWarmupHAL *)hal {
    if ((self = [super init])) {
        _output = [SilentOutput new];
        _output->_device = device;
        _output->_hal = hal ? *hal : kCoreAudio;
        _queue = dispatch_queue_create("app.bluebloom.native-warmup",
                                       dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    }
    return self;
}

- (double)elapsedMs {
    return _beganTicks ? BBTicksToSeconds(mach_absolute_time() - _beganTicks) * 1000 : 0;
}

- (double)silenceMs {
    return _playingTicks ? BBTicksToSeconds(mach_absolute_time() - _playingTicks) * 1000 : 0;
}

- (void)startThen:(void (^)(ACLWarmupState, NSString *))ready {
    if (_used || _stopped) return;
    _used = YES;
    _ready = [ready copy];
    _beganTicks = mach_absolute_time();
    SilentOutput *output = _output;
    __weak typeof(self) weakSelf = self;
    dispatch_async(_queue, ^{
        OSStatus status = [output start];
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf startedWithStatus:status]; });
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kStartTimeoutSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (strongSelf && !strongSelf->_playingTicks) {
            [strongSelf report:ACLWarmupFailed reason:[NSString stringWithFormat:@"the output did not start within %.0f s", kStartTimeoutSeconds]];
        }
    });
}

- (void)startedWithStatus:(OSStatus)status {
    if (!_ready) return;  // Stopped, or given up on
    if (status != noErr) {
        [self report:ACLWarmupFailed reason:[NSString stringWithFormat:@"starting the output failed (status %d)", (int)status]];
        return;
    }
    _playingTicks = mach_absolute_time();
    SilentOutput *output = _output;
    dispatch_queue_t queue = _queue;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kNativeWarmupDurationSeconds * NSEC_PER_SEC)), queue, ^{
        if (atomic_load(&output->_cancelled)) return;
        BOOL running = output->_hal.isRunning(output->_device);
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf->_ready) return;
            if (running) [strongSelf report:ACLWarmupSucceeded reason:nil];
            else [strongSelf report:ACLWarmupFailed reason:@"the output stopped by itself"];
        });
    });
}

- (void)report:(ACLWarmupState)state reason:(NSString *)reason {
    void (^ready)(ACLWarmupState, NSString *) = _ready;
    _ready = nil;
    if (ready) ready(state, reason);
}

- (void)stop {
    if (_stopped) return;
    _stopped = YES;
    _ready = nil;
    SilentOutput *output = _output;
    atomic_store(&output->_cancelled, YES);
    dispatch_async(_queue, ^{ [output remove]; });
}

- (void)dealloc {
    [self stop];
}

@end
