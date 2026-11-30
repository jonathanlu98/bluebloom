// RateConverter: sample rate conversion of interleaved stereo float32 as it arrives in chunks (AudioToolbox's converter, the
// one macOS itself resamples with, at its highest quality setting).
// Used when the virtual device runs at a rate the headphones' codec does not take and cannot be switched: a player holding the
// device exclusively (hog mode) picks the track's rate, and nobody else may change it meanwhile.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface RateConverter : NSObject

@property (nonatomic, readonly) double inputRate;
@property (nonatomic, readonly) double outputRate;

- (nullable instancetype)initWithInputRate:(double)inputRate outputRate:(double)outputRate;
// Takes frames at the input rate and hands out what they produce at the output rate: output may be called several times or not
// at all (the converter keeps a short stretch for its filter), and its buffer is valid only during the call. Not thread-safe
- (void)convert:(const float *)samples frames:(size_t)frames output:(void (NS_NOESCAPE ^)(const float *samples, size_t frames))output;

@end

NS_ASSUME_NONNULL_END
