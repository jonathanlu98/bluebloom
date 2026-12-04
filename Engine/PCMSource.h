#import <Foundation/Foundation.h>
#include <math.h>

NS_ASSUME_NONNULL_BEGIN

// libfreeaptx input: 24-bit little-endian interleaved stereo (freeaptx.h aptx_encode comment)
static const size_t kPCMBytesPerSample = 6;

// Live capture: the most a single arrival chunk counts as (PCMSource chunkFrames is clamped to this), so a burst after a
// hiccup does not read as the normal arrival cadence
static const double kPCMSourceMaxChunkSeconds = 0.10;

// Float to signed 24-bit with the 2^23 scale Core Audio uses for integer to float conversion (x / 32768 for 16-bit, x / 8388608
// for 24-bit sources), so every 16-bit and 24-bit code value round-trips bit-exact. +1.0 and above (and +Inf) clip to
// 8388607, -1.0 and below (and -Inf) to -8388608, NaN becomes silence
static inline void PutS24(uint8_t *p, float value) {
    if (!(value == value)) value = 0.f;
    double scaled = (double)value * 8388608.0;
    int32_t sample;
    if (scaled >= 8388607.0) sample = 8388607;
    else if (scaled <= -8388608.0) sample = -8388608;
    else sample = (int32_t)llrint(scaled);
    p[0] = sample & 0xFF;
    p[1] = (sample >> 8) & 0xFF;
    p[2] = (sample >> 16) & 0xFF;
}

@protocol PCMSource <NSObject>
// Read frames stereo samples, written as 24-bit little-endian interleaved (LLLRRR); returns the actual count, fewer than requested means the end was reached
- (size_t)read:(uint8_t *)output frames:(size_t)frames;
@optional
// Live capture sources implement this: streaming paces sends by the source's data arrival rather than the local clock
- (size_t)availableFrames;
// Live capture sources: typical size (frames) of the chunks the data arrives in, 0 while unknown. Core Audio may hand sound
// over in 50-85 ms IO buffers, so that much sitting in the queue right after a chunk arrives is normal and not a backlog.
// Readable from any thread
- (size_t)chunkFrames;
@end

NS_ASSUME_NONNULL_END
