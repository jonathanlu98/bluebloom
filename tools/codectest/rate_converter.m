// Sample rate converter test: feeds Engine/RateConverter two sines in chunks of uneven size, the way the capture source gets
// them from the virtual device (about 10 ms each, now and then a backlog), and checks the output: frame count, level, and
// everything that is not the sine (distortion, aliasing, clicks at chunk boundaries). Exit code is 0 when everything passes

#import <Foundation/Foundation.h>
#import <mach/mach_time.h>
#import "RateConverter.h"

static const double kSeconds = 20;
static const double kAmplitude = 0.5;
// Limits: frames the converter keeps for its filter, level change, and residual relative to the sine
static const double kMaxShortMilliseconds = 5;
static const double kMaxLevelErrorDecibels = 0.01;
static const double kMaxResidualDecibels = -100;

static BOOL Run(double inputRate, double outputRate) {
    RateConverter *converter = [[RateConverter alloc] initWithInputRate:inputRate outputRate:outputRate];
    if (!converter) {
        printf("%g -> %g kHz: FAIL, no converter\n", inputRate / 1000, outputRate / 1000);
        return NO;
    }
    const double frequencies[2] = { 1000, 10000 };
    size_t total = (size_t)(inputRate * kSeconds);
    NSMutableData *converted = [NSMutableData data];
    float *chunk = malloc(16384 * 2 * sizeof(float));
    size_t fed = 0;
    uint64_t ticks = 0;
    unsigned seed = 7;
    while (fed < total) {
        size_t frames = (size_t)(inputRate * 0.01) + (size_t)(rand_r(&seed) % 97) - 48;
        if (rand_r(&seed) % 200 == 0) frames = 16384;
        frames = MIN(frames, total - fed);
        for (size_t i = 0; i < frames; i++) {
            double t = (double)(fed + i) / inputRate;
            for (int channel = 0; channel < 2; channel++) chunk[i * 2 + channel] = (float)(kAmplitude * sin(2 * M_PI * frequencies[channel] * t));
        }
        uint64_t start = mach_absolute_time();
        [converter convert:chunk frames:frames output:^(const float *samples, size_t count) {
            [converted appendBytes:samples length:count * 2 * sizeof(float)];
        }];
        ticks += mach_absolute_time() - start;
        fed += frames;
    }
    free(chunk);
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    double encodeSeconds = (double)ticks * timebase.numer / timebase.denom / 1e9;

    size_t frames = converted.length / (2 * sizeof(float));
    double expected = (double)fed * outputRate / inputRate;
    double shortMilliseconds = (expected - (double)frames) / outputRate * 1000;
    BOOL ok = shortMilliseconds >= 0 && shortMilliseconds <= kMaxShortMilliseconds;
    printf("%g -> %g kHz: %zu frames in, %zu out (%.1f ms kept in the filter), %.2f%% of one core\n", inputRate / 1000, outputRate / 1000,
           fed, frames, shortMilliseconds, encodeSeconds / kSeconds * 100);
    const float *samples = converted.bytes;
    // Skip the first second and the last half (filter start-up, and the unknown delay does not matter to the fit)
    size_t from = (size_t)outputRate, to = frames > (size_t)(outputRate * 1.5) ? frames - (size_t)(outputRate * 0.5) : 0;
    for (int channel = 0; channel < 2 && to > from; channel++) {
        // Least-squares fit of a sine at the known frequency; what is left is everything the converter added
        double ss = 0, sc = 0, cc = 0, ys = 0, yc = 0;
        for (size_t i = from; i < to; i++) {
            double w = 2 * M_PI * frequencies[channel] * (double)i / outputRate, s = sin(w), c = cos(w), y = samples[i * 2 + channel];
            ss += s * s; sc += s * c; cc += c * c; ys += y * s; yc += y * c;
        }
        double det = ss * cc - sc * sc, a = (ys * cc - yc * sc) / det, b = (yc * ss - ys * sc) / det;
        double residual = 0;
        for (size_t i = from; i < to; i++) {
            double w = 2 * M_PI * frequencies[channel] * (double)i / outputRate, error = samples[i * 2 + channel] - (a * sin(w) + b * cos(w));
            residual += error * error;
        }
        double amplitude = sqrt(a * a + b * b);
        double level = 20 * log10(amplitude / kAmplitude);
        double residualDecibels = 10 * log10(fmax(residual / (double)(to - from), 1e-30) / (amplitude * amplitude / 2));
        BOOL channelOK = fabs(level) <= kMaxLevelErrorDecibels && residualDecibels <= kMaxResidualDecibels;
        printf("  %5.0f Hz: level %+.4f dB, residual %.1f dB%s\n", frequencies[channel], level, residualDecibels, channelOK ? "" : "  FAIL");
        ok = ok && channelOK;
    }
    if (to <= from) ok = NO;
    if (!ok) printf("  FAIL\n");
    return ok;
}

int main(void) {
    @autoreleasepool {
        // The virtual device's rates against the rates codecs take
        const double pairs[][2] = { { 96000, 48000 }, { 88200, 44100 }, { 96000, 44100 }, { 88200, 48000 }, { 44100, 48000 }, { 48000, 44100 },
                                    { 48000, 96000 }, { 44100, 96000 } };
        BOOL ok = YES;
        for (size_t i = 0; i < sizeof(pairs) / sizeof(pairs[0]); i++) ok = Run(pairs[i][0], pairs[i][1]) && ok;
        printf(ok ? "PASS\n" : "FAIL\n");
        return ok ? 0 : 1;
    }
}
