#import "RateConverter.h"
#import <AudioToolbox/AudioToolbox.h>

static const UInt32 kChannels = 2;
static const UInt32 kBytesPerFrame = kChannels * sizeof(float);
static const UInt32 kOutputChunkFrames = 4096;
// Returned by the input callback when the chunk is used up: the converter hands back what it has produced and keeps its state
// for the next chunk (returning no data without an error would mean the end of the stream)
static const OSStatus kNoMoreInputNow = 'bbnm';

@implementation RateConverter {
    AudioConverterRef _converter;
    // The converter may keep reading the buffer it was last given until it asks for the next one, so chunks are copied here
    float *_input;
    size_t _inputCapacity;   // frames
    size_t _inputOffset;     // frames already handed to the converter
    size_t _inputFrames;
    float *_output;
}

static AudioStreamBasicDescription Format(double rate) {
    return (AudioStreamBasicDescription){
        .mSampleRate = rate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = kBytesPerFrame, .mFramesPerPacket = 1, .mBytesPerFrame = kBytesPerFrame,
        .mChannelsPerFrame = kChannels, .mBitsPerChannel = 32,
    };
}

- (instancetype)initWithInputRate:(double)inputRate outputRate:(double)outputRate {
    if (!(self = [super init])) return nil;
    if (inputRate <= 0 || outputRate <= 0) return nil;
    AudioStreamBasicDescription input = Format(inputRate), output = Format(outputRate);
    if (AudioConverterNew(&input, &output, &_converter) != noErr || !_converter) return nil;
    UInt32 quality = kAudioConverterQuality_Max;
    AudioConverterSetProperty(_converter, kAudioConverterSampleRateConverterQuality, sizeof(quality), &quality);
    _inputRate = inputRate;
    _outputRate = outputRate;
    _output = malloc(kOutputChunkFrames * kBytesPerFrame);
    return self;
}

- (void)dealloc {
    if (_converter) AudioConverterDispose(_converter);
    free(_input);
    free(_output);
}

static OSStatus ProvideInput(AudioConverterRef converter, UInt32 *ioPackets, AudioBufferList *ioData, AudioStreamPacketDescription **outDescriptions, void *context) {
    RateConverter *self = (__bridge RateConverter *)context;
    size_t remaining = self->_inputFrames - self->_inputOffset;
    if (remaining == 0) {
        *ioPackets = 0;
        ioData->mBuffers[0].mData = NULL;
        ioData->mBuffers[0].mDataByteSize = 0;
        return kNoMoreInputNow;
    }
    UInt32 frames = (UInt32)MIN((size_t)*ioPackets, remaining);
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = kChannels;
    ioData->mBuffers[0].mData = self->_input + self->_inputOffset * kChannels;
    ioData->mBuffers[0].mDataByteSize = frames * kBytesPerFrame;
    *ioPackets = frames;
    self->_inputOffset += frames;
    return noErr;
}

- (void)convert:(const float *)samples frames:(size_t)frames output:(void (NS_NOESCAPE ^)(const float *, size_t))output {
    if (frames == 0) return;
    if (frames > _inputCapacity) {
        free(_input);
        _input = malloc(frames * kBytesPerFrame);
        _inputCapacity = frames;
    }
    memcpy(_input, samples, frames * kBytesPerFrame);
    _inputOffset = 0;
    _inputFrames = frames;
    for (;;) {
        UInt32 produced = kOutputChunkFrames;
        AudioBufferList list = { .mNumberBuffers = 1, .mBuffers[0] = { kChannels, kOutputChunkFrames * kBytesPerFrame, _output } };
        OSStatus status = AudioConverterFillComplexBuffer(_converter, ProvideInput, (__bridge void *)self, &produced, &list, NULL);
        if (produced > 0) output(_output, produced);
        if (status != noErr || produced == 0) break;
    }
}

@end
