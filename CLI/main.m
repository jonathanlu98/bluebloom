// bluebloom: command-line tool for debugging. Shares Engine with the menu bar app.
// Subcommands: selftest / list / disconnect / probe / play / serve, see PrintUsage.

#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <CoreAudio/CoreAudio.h>
#import <AudioToolbox/AudioServices.h>
#include <math.h>
#include <signal.h>
#include "freeaptx.h"
#import "A2DPSource.h"
#import "StreamController.h"
#import "BBExperiments.h"
#import "BBLog.h"
#import "A2DPProtocol.h"
#import "PCMSource.h"
#import "TestSources.h"
#import "Coexistence.h"
#include "lhdcv5_a2dp.h"
#include <mach/mach_time.h>

#pragma mark - Self-test: encode -> decode round trip, verifying the PCM packing format and the encoder

static inline int32_t GetS24(const uint8_t *p) {
    int32_t sample = p[0] | p[1] << 8 | p[2] << 16;
    return sample & 0x800000 ? sample - 0x1000000 : sample;
}

static double GoertzelPower(const float *samples, size_t count, double frequency, double rate) {
    double coefficient = 2 * cos(2 * M_PI * frequency / rate);
    double previous = 0, previous2 = 0;
    for (size_t i = 0; i < count; i++) {
        double current = samples[i] + coefficient * previous - previous2;
        previous2 = previous;
        previous = current;
    }
    return previous2 * previous2 + previous * previous - coefficient * previous * previous2;
}

static int RunSelfTest(NSString *outputPath) {
    const double rate = 48000;
    const size_t samples = 96000;  // 2 seconds, a multiple of 4
    NSMutableData *pcm = [NSMutableData dataWithLength:samples * kPCMBytesPerSample];
    [[[ToneSource alloc] initWithRate:rate seconds:2] read:pcm.mutableBytes frames:samples];

    struct aptx_context *encoder = aptx_init(0);
    NSMutableData *encoded = [NSMutableData dataWithLength:samples + 1024];
    size_t written = 0, tail = 0;
    size_t consumed = aptx_encode(encoder, pcm.bytes, pcm.length, encoded.mutableBytes, encoded.length, &written);
    aptx_encode_finish(encoder, (uint8_t *)encoded.mutableBytes + written, encoded.length - written, &tail);
    aptx_finish(encoder);
    encoded.length = written + tail;
    BBLog(@"Encode: input %zu/%lu bytes PCM -> %lu bytes aptX (compression ratio %.2f:1, expected 6:1)", consumed, (unsigned long)pcm.length,
        (unsigned long)encoded.length, (double)pcm.length / written);
    if (consumed != pcm.length || written != samples) {
        BBLog(@"Failed: encoder input/output lengths do not match the aptX spec");
        return 1;
    }
    if (outputPath) {
        [encoded writeToFile:outputPath atomically:YES];
        BBLog(@"Wrote raw aptX stream: %@", outputPath);
    }

    struct aptx_context *decoder = aptx_init(0);
    NSMutableData *decoded = [NSMutableData dataWithLength:(encoded.length / kAptxFrameBytes + 1) * 24];
    size_t decodedBytes = 0;
    size_t decodedInput = aptx_decode(decoder, encoded.bytes, encoded.length, decoded.mutableBytes, decoded.length, &decodedBytes);
    aptx_finish(decoder);
    BBLog(@"Decode: %zu/%lu bytes passed the parity sync check, got %zu samples", decodedInput, (unsigned long)encoded.length, decodedBytes / kPCMBytesPerSample);
    if (decodedInput != encoded.length) {
        BBLog(@"Failed: sync check failed partway through decoding");
        return 1;
    }

    size_t count = MIN(decodedBytes / kPCMBytesPerSample, samples);
    const uint8_t *original = pcm.bytes;
    const uint8_t *output = decoded.bytes;
    // Find the alignment offset with the smallest error, then compute the SNR of both channels
    int bestLag = 0;
    double bestError = INFINITY;
    for (int lag = -200; lag <= 200; lag++) {
        double error = 0;
        for (size_t i = 4096; i < count - 4096; i += 7) {
            double difference = GetS24(output + i * 6) - GetS24(original + (i + lag) * 6);
            error += difference * difference;
        }
        if (error < bestError) {
            bestError = error;
            bestLag = lag;
        }
    }
    int result = 0;
    for (int channel = 0; channel < 2; channel++) {
        double signalPower = 0, noisePower = 0;
        NSMutableData *floats = [NSMutableData dataWithLength:(count - 8192) * sizeof(float)];
        float *values = floats.mutableBytes;
        for (size_t i = 4096; i < count - 4096; i++) {
            double reference = GetS24(original + (i + bestLag) * 6 + channel * 3);
            double actual = GetS24(output + i * 6 + channel * 3);
            signalPower += reference * reference;
            noisePower += (actual - reference) * (actual - reference);
            values[i - 4096] = (float)actual;
        }
        double snr = 10 * log10(signalPower / fmax(noisePower, 1));
        double expected = channel == 0 ? 440 : 660;
        double other = channel == 0 ? 660 : 440;
        double separation = 10 * log10(GoertzelPower(values, count - 8192, expected, rate) / fmax(GoertzelPower(values, count - 8192, other, rate), 1e-9));
        BBLog(@"%@ channel: alignment offset %d samples, SNR %.1f dB, %.0fHz exceeds %.0fHz by %.1f dB", channel == 0 ? @"Left" : @"Right", bestLag, snr, expected, other, separation);
        if (snr < 40 || separation < 40) result = 1;
    }
    BBLog(result == 0 ? @"Self-test passed" : @"Self-test failed");
    return result;
}

#pragma mark - Entry point

static void PrintUsage(void) {
    printf("Usage:\n"
           "  bluebloom selftest [--out file.aptx]          Encode->decode round-trip self-test; can write out the raw aptX stream\n"
           "  bluebloom list                                List paired devices\n"
           "  bluebloom disconnect <address|name>           Disconnect macOS from the device\n"
           "  bluebloom probe <address|name>                Connect to the headphones and list their declared codec capabilities\n"
           "  bluebloom play <address|name> [--rate sample-rate] [--file audio-file] [--seconds seconds] [codec options]\n"
           "                                                Stream a test tone or an audio file\n"
           "  bluebloom play <address|name> --system        Stream system-wide audio (Mac speakers muted meanwhile); Ctrl-C to stop\n"
           "  bluebloom play <address|name> --device        Stream the audio the virtual device receives (virtual device driver must be installed first); Ctrl-C to stop\n"
           "  bluebloom serve <address|name> [--system]     Resident: connect once, then take the headphones whenever they connect to this Mac by themselves; idle suspend; takes audio from the virtual device by default\n"
           "  bluebloom send <address|name> channel:hex ... Send bytes to headphones connected to this Mac now, as they are, on an RFCOMM channel\n"
           "                                                (1-30, or spp for the Serial Port service), e.g. spp:5A0006; logs what they answer\n"
           "  bluebloom plugin <file.bbplugin> ...           Check plugin files (docs/plugins.md) and list their commands and controls\n"
           "  bluebloom codectest [--mtu bytes]             Without headphones: encode a 5 s test tone with each codec at each sample rate; report packet size, bitrate, encode time\n"
           "Codec options:\n"
           "  --codec codec-ID                                Prefer this codec (falls back by default priority if the headphones do not support it or it is unavailable)\n"
           "  --preset codec=abr|kbps                         Bitrate tier for a codec: abr for adaptive, or pick by 48k bitrate (kbps;\n"
           "                                                  ssc: by 96k bitrate),\n"
           "                                                  e.g. ldac=660; repeatable (default: each codec's default tier)\n"
           "  --aac-bitrate bits-per-second  --aac-cbr        AAC bitrate (default capped at 320k); use constant bitrate\n"
           "  --sbc-xq                                        SBC with dual-channel high bitpool\n"
           "  --fixed-rate                                    SBC and AAC do not lower the bitrate automatically with the link\n"
           "  --max-rate sample-rate                          Maximum sample rate\n"
           "Connect commands (probe, play, serve): bytes sent to the headphones as they are once their codecs have been read,\n"
           "after which the codecs are read again:\n"
           "  --connect-command channel:hex                   Send these bytes on an RFCOMM channel (1-30, or spp for the Serial Port\n"
           "                                                  service), e.g. spp:5A0006002BA2010101B5EF; repeatable, sent in order\n"
           "  --reconnect-after-commands                      Drop the link and connect again after the commands, before reading the codecs\n"
           "Experiments, off by default and none shown to prevent dropouts. A flag stays on for later runs of this tool:\n"
           "  --slow-abr                                      Always use slow adaptive bitrate recovery (automatic on 2.4 GHz Wi-Fi)\n"
           "  --test-suspend-after n                          Test harness: suspend n s after START, once (0 = off)\n"
           "  --test-resume-after n                           Test harness: resume n s after that suspend (default 20)\n"
           "  --experiments-reset                             Put every experiment back to its default\n");
    printf("Compiled-in codecs (ID: bitrate tiers):\n");
    for (A2DPCodec *codec in [A2DPCodec allCodecs]) {
        NSMutableArray<NSString *> *presets = [NSMutableArray array];
        for (CodecPreset *preset in codec.presets) [presets addObject:preset.adaptive ? @"abr" : [NSString stringWithFormat:@"%.0f", preset.kbps]];
        printf("  %-14s %s\n", codec.identifier.UTF8String, presets.count ? [presets componentsJoinedByString:@"|"].UTF8String : "—");
    }
}

static IOBluetoothDevice *FindDevice(NSString *query) {
    NSString *address = [[query stringByReplacingOccurrencesOfString:@":" withString:@"-"] lowercaseString];
    NSRegularExpression *pattern = [NSRegularExpression regularExpressionWithPattern:@"^([0-9a-f]{2}-){5}[0-9a-f]{2}$" options:0 error:nil];
    if ([pattern numberOfMatchesInString:address options:0 range:NSMakeRange(0, address.length)]) {
        return [IOBluetoothDevice deviceWithAddressString:address];
    }
    for (IOBluetoothDevice *device in [IOBluetoothDevice pairedDevices]) {
        if ([device.name rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound) return device;
    }
    return nil;
}

static NSString *OptionValue(NSArray<NSString *> *arguments, NSString *name) {
    NSUInteger index = [arguments indexOfObject:name];
    return index != NSNotFound && index + 1 < arguments.count ? arguments[index + 1] : nil;
}

static CodecOptions *OptionsFromArguments(NSArray<NSString *> *arguments) {
    CodecOptions *options = [CodecOptions new];
    options.preferredCodec = OptionValue(arguments, @"--codec");
    // --preset codec=abr|kbps: bitrate tiers are declared by each codec (A2DPCodec presets)
    NSMutableDictionary<CodecID, NSNumber *> *presets = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i + 1 < arguments.count; i++) {
        if (![arguments[i] isEqualToString:@"--preset"]) continue;
        NSArray<NSString *> *parts = [arguments[i + 1] componentsSeparatedByString:@"="];
        A2DPCodec *codec = parts.count == 2 ? [A2DPCodec codecWithID:parts[0].lowercaseString] : nil;
        BOOL adaptive = [parts.lastObject.lowercaseString isEqualToString:@"abr"];
        CodecPreset *match = nil;
        for (CodecPreset *preset in codec.presets) {
            if (adaptive ? preset.adaptive : (!preset.adaptive && preset.kbps == parts.lastObject.doubleValue)) match = preset;
        }
        if (match) presets[codec.identifier] = @(match.identifier);
        else fprintf(stderr, "Ignoring --preset %s: no such codec or tier\n", arguments[i + 1].UTF8String);
    }
    options.presets = presets;
    options.aacBitrate = [OptionValue(arguments, @"--aac-bitrate") integerValue];
    options.aacVBR = ![arguments containsObject:@"--aac-cbr"];
    options.sbcXQ = [arguments containsObject:@"--sbc-xq"];
    options.sbcAdaptive = options.aacAdaptive = ![arguments containsObject:@"--fixed-rate"];
    options.maxSampleRate = [OptionValue(arguments, @"--max-rate") doubleValue];
    options.fixedSampleRate = [OptionValue(arguments, @"--rate") doubleValue] > 0;
    return options;
}

// --connect-command channel:hex (repeatable) and --reconnect-after-commands; nil without commands. A malformed command ends the
// run: sending something other than what was meant to headphones is worse than not starting
static HeadsetCommandPlan *CommandPlanFromArguments(NSArray<NSString *> *arguments) {
    NSMutableArray<HeadsetCommand *> *commands = [NSMutableArray array];
    for (NSUInteger i = 0; i + 1 < arguments.count; i++) {
        if (![arguments[i] isEqualToString:@"--connect-command"]) continue;
        HeadsetCommand *command = [HeadsetCommand commandFromSpec:arguments[i + 1]];
        if (!command) {
            fprintf(stderr, "--connect-command %s: expected channel:hex, the channel being 1-30 or spp, e.g. spp:5A0006\n", arguments[i + 1].UTF8String);
            exit(64);
        }
        [commands addObject:command];
    }
    if (!commands.count) return nil;
    HeadsetCommandPlan *plan = [HeadsetCommandPlan new];
    plan.commands = commands;
    BOOL reconnect = [arguments containsObject:@"--reconnect-after-commands"];
    for (HeadsetCommand *command in commands) {
        command.trigger = HeadsetCommandTriggerBeforeCodecSelection;
        command.afterwards = reconnect ? HeadsetCommandAfterwardsReconnect : HeadsetCommandAfterwardsRereadCodecs;
    }
    return plan;
}

// Experiment switches are stored in this tool's own NSUserDefaults (BBExperiments), apart from the app's: a flag turns
// one on and it stays on for later runs until --experiments-reset
static void ApplyExperimentArguments(NSArray<NSString *> *arguments) {
    if ([arguments containsObject:@"--experiments-reset"]) [BBExperiments resetAll];
    BBExperiments *experiments = [BBExperiments shared];
    if ([arguments containsObject:@"--slow-abr"]) experiments.slowABR = YES;
    NSString *value;
    if ((value = OptionValue(arguments, @"--test-suspend-after"))) experiments.testSuspendAfterSeconds = value.doubleValue;
    if ((value = OptionValue(arguments, @"--test-resume-after"))) experiments.testResumeAfterSeconds = value.doubleValue;
    if (experiments.activeCount > 0) BBLog(@"Experiments on: %@", experiments.summary);
}

#pragma mark - Mac volume and the headphones (--system)

// A mute or listener address on the default output device (the muted speakers while streaming)
static AudioObjectPropertyAddress VolumeAddress(AudioObjectPropertySelector selector, UInt32 element) {
    return (AudioObjectPropertyAddress){ selector, kAudioDevicePropertyScopeOutput, element };
}

static AudioObjectID DefaultOutput(void) {
    AudioObjectPropertyAddress address = { kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, &device);
    return device;
}

// The volume the menu bar shows: AudioToolbox's virtual main volume, which is the main element or the channels with
// their balance kept
static AudioObjectPropertyAddress MainVolumeAddress(void) {
    return (AudioObjectPropertyAddress){ kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput,
                                         kAudioObjectPropertyElementMain };
}

static BOOL ReadRawVolume(AudioObjectID device, Float32 *volume) {
    AudioObjectPropertyAddress address = MainVolumeAddress();
    UInt32 size = sizeof(*volume);
    return AudioObjectHasProperty(device, &address) &&
           AudioObjectGetPropertyData(device, &address, 0, NULL, &size, volume) == noErr;
}

// 0 while muted (the mute of the main element, else of channel 1)
static BOOL ReadMacVolume(AudioObjectID device, Float32 *volume) {
    if (!ReadRawVolume(device, volume)) return NO;
    for (UInt32 element = 0; element <= 1; element++) {
        AudioObjectPropertyAddress address = VolumeAddress(kAudioDevicePropertyMute, element);
        UInt32 muted = 0;
        UInt32 size = sizeof(muted);
        if (AudioObjectHasProperty(device, &address) && AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &muted) == noErr) {
            if (muted) *volume = 0;
            break;
        }
    }
    return YES;
}

static void WriteMacVolume(AudioObjectID device, Float32 volume) {
    AudioObjectPropertyAddress address = MainVolumeAddress();
    if (AudioObjectHasProperty(device, &address)) AudioObjectSetPropertyData(device, &address, 0, NULL, sizeof(volume), &volume);
}

// --system: the tap takes the sound before the Mac's volume, so the volume keys would only turn the muted speakers. Their volume goes
// to the headphones' amplifier instead (AVRCP absolute volume, 0–127), and the headphones' own volume (swipe, buttons)
// moves the Mac's, so the keys, the menu bar and the headphones stay in step. Starts from the headphones' volume: no jump.
static AudioObjectID watched = kAudioObjectUnknown;  // the Mac output whose volume follows the headphones
static Float32 before = -1;                          // its volume before we first set it

// Returns what the Mac reports after the write: 0 while it is muted, and rounded to the device's own steps. The change
// listener sees that value as the echo of this write, not the value written
static Float32 SetMacVolume(Float32 volume) {
    if (before < 0 && !ReadRawVolume(watched, &before)) before = -1;
    WriteMacVolume(watched, volume);
    Float32 reported = volume;
    ReadMacVolume(watched, &reported);
    return reported;
}

// When the session ends (the headphones report no volume any more), the tool exits or the output changes, the Mac
// output gets its own volume back: the speakers play at the level they had, not at the headphones'
static void RestoreMacVolume(void) {
    if (before >= 0) WriteMacVolume(watched, before);
    before = -1;
}

static void SyncVolume(id controller) {
    static int remote = -1;          // what the headphones have now; -1 without an AVRCP channel
    static Float32 written = -1;     // the Mac volume we just set from the headphones: its echo is not sent back
    __weak id weak = controller;
    static AudioObjectPropertyListenerBlock changed;
    changed = ^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
        Float32 volume;
        if (remote < 0 || !ReadMacVolume(watched, &volume) || fabsf(volume - written) < 0.5f / 127) return;
        written = -1;
        int target = (int)lroundf(volume * 127);
        if (target != remote && [weak setRemoteVolume:target]) {
            BBLog(@"Volume: Mac %.0f%% → headphones %d/127", volume * 100, target);
            remote = target;
        }
    };
    static void (^watch)(void);
    watch = ^{
        RestoreMacVolume();
        AudioObjectPropertySelector selectors[] = { kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute };
        for (int pass = 0; pass < 2; pass++) {
            AudioObjectID device = pass == 0 ? watched : DefaultOutput();
            for (int s = 0; s < 2; s++) {
                for (UInt32 element = 0; element <= 2; element++) {
                    AudioObjectPropertyAddress address = VolumeAddress(selectors[s], element);
                    if (device == kAudioObjectUnknown || !AudioObjectHasProperty(device, &address)) continue;
                    if (pass == 0) AudioObjectRemovePropertyListenerBlock(device, &address, dispatch_get_main_queue(), changed);
                    else AudioObjectAddPropertyListenerBlock(device, &address, dispatch_get_main_queue(), changed);
                }
            }
            if (pass == 1) watched = device;
        }
        // The new device takes the headphones' volume, as at the start
        if (remote >= 0) written = SetMacVolume(remote / 127.0f);
    };
    watch();
    // The default output moves from the headphones to the speakers at the takeover
    AudioObjectPropertyAddress defaultAddress = { kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &defaultAddress, dispatch_get_main_queue(),
                                        ^(UInt32 count, const AudioObjectPropertyAddress *addresses) { watch(); });
    [controller setRemoteVolumeHandler:^(int volume) {
        // An echo of what we just sent changes nothing: after a mute, the headphones' 0 would otherwise reach the Mac
        // and the unmute would find nothing to send
        if (volume == remote) return;
        remote = volume;
        if (volume < 0) {
            // The session ended (headphones off or gone) while the tool waits for them: the speakers play again
            RestoreMacVolume();
            return;
        }
        // With the Mac output muted (speakers often are), this reads back 0 and the headphones keep their own level
        // until the Mac's volume or mute changes
        written = SetMacVolume(volume / 127.0f);
    }];
    atexit(RestoreMacVolume);
}

#pragma mark - Codec-layer smoke test: without headphones, run configure -> create encoder -> encode with a capability element where "the headphones support everything"

// Unit tests for the sample rate selection rules (A2DPBestSampleRate)
static int CheckRateRules(void) {
    struct { NSArray<NSNumber *> *rates; double desired; BOOL strict; double expected; } cases[] = {
        { @[@44100, @48000, @88200, @96000], 96000, YES, 96000 },   // LDAC: 96k source used as is
        { @[@44100, @48000, @88200, @96000], 192000, YES, 96000 },  // 192k track: highest in the same family, 96k
        { @[@44100, @48000, @88200, @96000], 176400, YES, 88200 },  // 176.4k: highest in the 44.1 family, 88.2k
        { @[@44100, @48000], 96000, YES, 48000 },                   // aptX + 96k track: 48k
        { @[@44100, @48000], 88200, YES, 44100 },                   // aptX + 88.2k track: 44.1k
        { @[@48000], 44100, YES, 0 },                               // strict: no crossing families
        { @[@48000], 44100, NO, 48000 },                            // 48k-only codec + 44.1k track: used when choosing a codec, crosses families to 48k
        { @[@44100], 48000, NO, 44100 },
        { @[@88200, @96000], 44100, YES, 88200 },                   // Same family has only higher rates: take the lowest of them
        { @[], 48000, NO, 0 },
    };
    int failures = 0;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        double got = A2DPBestSampleRate(cases[i].rates, cases[i].desired, cases[i].strict);
        if (got != cases[i].expected) {
            printf("Sample rate rule #%zu failed: expected %.0f, got %.0f\n", i, cases[i].expected, got);
            failures++;
        }
    }
    if (failures) printf("Sample rate rules: %d failed\n", failures);
    else printf("Sample rate rules: all %zu passed\n", sizeof(cases) / sizeof(cases[0]));
    return failures;
}

// Cached headphone codecs are re-identified against the current registry when read back (RemoteCodec initWithCoder): simulate records saved by an old build (codec is nil);
// compiled-in codecs must be recognized again, and unimplemented vendor codecs show as "vendor ID/codec ID"
static int CheckRemoteCodecCache(void) {
    int failures = 0;
    NSMutableArray<NSData *> *elements = [NSMutableArray array];
    for (A2DPCodec *codec in [A2DPCodec allCodecs]) [elements addObject:codec.fullCapabilityElement];
    static const uint8_t unknown[] = { 0x00, 0xFF, 0x75, 0x00, 0x00, 0x00, 0x02, 0x01, 0x00, 0x00 };  // vendor 0x0075, codec 0x0102 (Samsung HD, not supported)
    [elements addObject:[NSData dataWithBytes:unknown length:sizeof(unknown)]];
    for (NSData *element in elements) {
        RemoteCodec *stale = [[RemoteCodec alloc] initWithCodec:nil name:@"Stale record" sampleRates:@[] element:element];
        NSData *archive = [NSKeyedArchiver archivedDataWithRootObject:@[stale] requiringSecureCoding:YES error:nil];
        RemoteCodec *loaded = [NSKeyedUnarchiver unarchivedArrayOfObjectsOfClass:RemoteCodec.class fromData:archive error:nil].firstObject;
        A2DPCodec *expected = [A2DPCodec codecForElement:element];
        NSString *expectedName = expected ? expected.displayName : @"75/102";
        BOOL ok = loaded && (loaded.codec == expected.identifier || [loaded.codec isEqualToString:expected.identifier]) &&
                  [loaded.name isEqualToString:expectedName] && (expected == nil) == (loaded.sampleRates.count == 0);
        if (!ok) {
            printf("Cache re-identification failed: expected %s, got %s (%s)\n", expectedName.UTF8String, loaded.name.UTF8String, (loaded.codec ?: @"nil").UTF8String);
            failures++;
        }
    }
    if (!failures) printf("Cache re-identification: all %lu passed\n", (unsigned long)elements.count);
    return failures;
}

// One element, several codecs (a SEID shared by codecs that use the same codec information element): remoteCodecsForElement:
// lists every implemented codec whose matchesElement: takes the element, in rank order, and remoteCodecForElement: is its
// first; an element none takes gives one unimplemented entry. A cached record comes back as the codec it was saved as while
// that codec still takes the element, otherwise as the first match
static int CheckRemoteCodecMatching(void) {
    int failures = 0, checked = 0;
    NSMutableArray<NSData *> *elements = [NSMutableArray array];
    for (A2DPCodec *codec in [A2DPCodec allCodecs]) [elements addObject:codec.fullCapabilityElement];
    static const uint8_t unknown[] = { 0x00, 0xFF, 0x75, 0x00, 0x00, 0x00, 0x02, 0x01, 0x00, 0x00 };
    [elements addObject:[NSData dataWithBytes:unknown length:sizeof(unknown)]];
    [elements addObject:[NSData dataWithBytes:unknown length:1]];
    for (NSData *element in elements) {
        NSMutableArray<CodecID> *expected = [NSMutableArray array];
        if (element.length >= 2) {
            for (A2DPCodec *codec in [A2DPCodec allCodecs]) {
                if ([codec matchesElement:element]) [expected addObject:codec.identifier];
            }
        }
        NSArray<RemoteCodec *> *matches = [A2DPCodec remoteCodecsForElement:element];
        NSMutableArray<CodecID> *got = [NSMutableArray array];
        for (RemoteCodec *match in matches) {
            if (match.codec) [got addObject:match.codec];
        }
        RemoteCodec *single = [A2DPCodec remoteCodecForElement:element];
        BOOL ok = expected.count ? [got isEqualToArray:expected] && matches.count == expected.count
                                 : matches.count == 1 && matches[0].codec == nil && matches[0].sampleRates.count == 0;
        ok = ok && single && (single.codec == matches[0].codec || [single.codec isEqualToString:matches[0].codec]) && [single.name isEqualToString:matches[0].name];
        for (RemoteCodec *match in matches) {
            A2DPCodec *codec = match.codec ? [A2DPCodec codecWithID:match.codec] : nil;
            if (codec && (![match.name isEqualToString:codec.displayName] || ![match.sampleRates isEqualToArray:[codec sampleRatesInCapability:element]])) ok = NO;
            // Saved as this codec (or as one that no longer takes the element): comes back as it, or as the first match
            for (NSString *saved in @[match.codec ?: @"", @"no-such-codec"]) {
                RemoteCodec *record = [[RemoteCodec alloc] initWithCodec:saved.length ? saved : nil name:@"Stale record" sampleRates:@[] element:element];
                NSData *archive = [NSKeyedArchiver archivedDataWithRootObject:@[record] requiringSecureCoding:YES error:nil];
                RemoteCodec *loaded = [NSKeyedUnarchiver unarchivedArrayOfObjectsOfClass:RemoteCodec.class fromData:archive error:nil].firstObject;
                CodecID want = [saved isEqualToString:@"no-such-codec"] || element.length < 2 ? matches[0].codec : match.codec;
                if (element.length < 2) {
                    // Too short to re-identify: kept as saved
                    if (!loaded || ![loaded.name isEqualToString:@"Stale record"]) ok = NO;
                } else if (!loaded || !(loaded.codec == want || [loaded.codec isEqualToString:want])) {
                    ok = NO;
                }
            }
        }
        if (!ok) {
            printf("SEID matching failed for element %s: expected [%s], got [%s]\n", BBHex(element.bytes, element.length).UTF8String,
                   [expected componentsJoinedByString:@","].UTF8String, [got componentsJoinedByString:@","].UTF8String);
            failures++;
        }
        checked++;
    }
    // A codec that recognizes the element but takes none of its sample rates is still listed, with no rates (LHDC V5 without
    // version 1: Android rejects such headphones, so we cannot stream to them)
    A2DPCodec *lhdc = [A2DPCodec codecWithID:CodecIDLHDCV5];
    if (lhdc) {
        NSMutableData *noVersion = [lhdc.fullCapabilityElement mutableCopy];
        ((uint8_t *)noVersion.mutableBytes)[2 + kLhdcV5InfoVersionIndex] &= (uint8_t)~kLhdcV5Version1;
        NSArray<RemoteCodec *> *matches = [A2DPCodec remoteCodecsForElement:noVersion];
        if (matches.count != 1 || ![matches[0].codec isEqualToString:CodecIDLHDCV5] || matches[0].sampleRates.count != 0) {
            printf("SEID matching failed: LHDC V5 without version 1 should be listed with no sample rates\n");
            failures++;
        }
        checked++;
    }
    // A whole device record round trip: every entry of every element, in order, comes back as the same codec, name and rates
    NSMutableArray<RemoteCodec *> *all = [NSMutableArray array];
    for (NSData *element in elements) [all addObjectsFromArray:[A2DPCodec remoteCodecsForElement:element]];
    NSData *archive = [NSKeyedArchiver archivedDataWithRootObject:all requiringSecureCoding:YES error:nil];
    NSArray<RemoteCodec *> *restored = [NSKeyedUnarchiver unarchivedArrayOfObjectsOfClass:RemoteCodec.class fromData:archive error:nil];
    BOOL same = restored.count == all.count;
    for (NSUInteger i = 0; same && i < all.count; i++) {
        same = (restored[i].codec == all[i].codec || [restored[i].codec isEqualToString:all[i].codec]) && [restored[i].name isEqualToString:all[i].name] &&
               [restored[i].sampleRates isEqualToArray:all[i].sampleRates] && [restored[i].element isEqualToData:all[i].element];
    }
    if (!same) {
        printf("SEID matching failed: a record of %lu codecs did not come back the same (%lu restored)\n", (unsigned long)all.count, (unsigned long)restored.count);
        failures++;
    }
    checked++;
    // A record without an element (older format) keeps what was saved
    RemoteCodec *bare = [[RemoteCodec alloc] initWithCodec:CodecIDSBC name:@"SBC" sampleRates:@[@44100, @48000] element:[NSData data]];
    archive = [NSKeyedArchiver archivedDataWithRootObject:@[bare] requiringSecureCoding:YES error:nil];
    RemoteCodec *bareBack = [NSKeyedUnarchiver unarchivedArrayOfObjectsOfClass:RemoteCodec.class fromData:archive error:nil].firstObject;
    if (![bareBack.codec isEqualToString:CodecIDSBC] || ![bareBack.name isEqualToString:@"SBC"] || ![bareBack.sampleRates isEqualToArray:(@[@44100, @48000])]) {
        printf("SEID matching failed: a record without an element did not keep its codec, name and rates\n");
        failures++;
    }
    checked++;
    if (!failures) printf("SEID codec matching: all %d checks passed\n", checked);
    return failures;
}

// LHDC V5 bitrates between the indexes, the adaptive range, the exact MTU boundary, wall-clock adaptive bitrate on queue
// depth normalized to 10 ms of audio (with a short confirmation), the 4 s raise interval, and switching in place
static int CheckLHDCV5(void) {
    A2DPCodec *codec = [A2DPCodec codecWithID:CodecIDLHDCV5];
    if (!codec) {
        printf("LHDC V5 checks: skipped (not compiled in)\n");
        return 0;
    }
    __block int failures = 0;
    void (^expect)(BOOL, NSString *) = ^(BOOL ok, NSString *what) {
        if (!ok) {
            printf("LHDC V5 check failed: %s\n", what.UTF8String);
            failures++;
        }
    };
    static int device = 0;
    CodecOptions *(^optionsFor)(NSInteger, double) = ^CodecOptions *(NSInteger preset, double maxKbps) {
        CodecOptions *options = [CodecOptions new];
        options.presets = @{ CodecIDLHDCV5: @(preset) };
        if (maxKbps > 0) options.maxKbps = @{ CodecIDLHDCV5: @(maxKbps) };
        // A fresh BitrateAdapter key per encoder, so no saved results from another check apply
        options.deviceAddress = [NSString stringWithFormat:@"00-00-00-00-00-%02X", ++device & 0xFF];
        return options;
    };
    NSData *full = codec.fullCapabilityElement;
    // The same element with the headphones' maximum at 900 kbps (P7[5:4] = 11)
    NSMutableData *max900 = [full mutableCopy];
    ((uint8_t *)max900.mutableBytes)[2 + kLhdcV5InfoFormatIndex] |= kLhdcV5MaxRate900;

    // Tiers: the standard indexes keep their identifiers; the ones in between use their kbps
    NSMutableArray<NSNumber *> *ids = [NSMutableArray array];
    for (CodecPreset *preset in codec.presets) [ids addObject:@(preset.identifier)];
    expect([ids isEqualToArray:@[@9, @8, @7, @850, @825, @800, @750, @700, @600, @550, @525, @6, @4]],
           [NSString stringWithFormat:@"tier identifiers %@", [ids componentsJoinedByString:@","]]);

    // Every fixed tier at every rate: the configuration's bitrate, the encoder's, the frames on air, packets within the MTU
    const uint16_t mtu = 895;
    int streams = 0;
    for (CodecPreset *preset in codec.presets) {
        if (preset.adaptive) continue;
        for (NSNumber *rateValue in @[@44100, @48000, @96000]) @autoreleasepool {
            double rate = rateValue.doubleValue;
            CodecOptions *options = optionsFor(preset.identifier, 0);
            CodecConfiguration *configuration = [codec configurationForCapability:full sampleRate:rate options:options];
            NSString *error = nil;
            id<A2DPEncoder> encoder = configuration ? [codec encoderForConfiguration:configuration outMTU:mtu options:options error:&error] : nil;
            double nominal = [preset kbpsAtSampleRate:rate];
            NSString *label = [NSString stringWithFormat:@"%.0f kbps tier at %g kHz", nominal, rate / 1000];
            if (!encoder) {
                expect(NO, [NSString stringWithFormat:@"%@: %@", label, error ?: @"no configuration"]);
                continue;
            }
            expect(configuration.nominalKbps == nominal && encoder.bitrateKbps == nominal,
                   [NSString stringWithFormat:@"%@: configuration %.0f, encoder %.0f kbps", label, configuration.nominalKbps, encoder.bitrateKbps]);
            NSMutableData *pcm = [NSMutableData dataWithLength:encoder.framesPerCall * kPCMBytesPerSample];
            ToneSource *tone = [[ToneSource alloc] initWithRate:rate seconds:1];
            size_t frames = 0, bytes = 0, maxPacket = 0, packets = 0;
            BOOL ok = YES;
            while (frames < rate && ok) {
                [tone read:pcm.mutableBytes frames:encoder.framesPerCall];
                frames += encoder.framesPerCall;
                NSArray<NSData *> *output = [encoder encode:pcm.bytes error:&error];
                ok = output != nil;
                for (NSData *packet in output) {
                    packets++;
                    bytes += packet.length - kRTPHeaderBytes - kLhdcV5PayloadHeaderSize;
                    maxPacket = MAX(maxPacket, packet.length);
                }
            }
            double onAir = bytes * 8.0 / (frames / rate) / 1000;
            expect(ok && packets > 0 && maxPacket <= mtu && onAir >= nominal * 0.97 && onAir <= nominal * 1.06,
                   [NSString stringWithFormat:@"%@: %zu packets, max %zu B, frames on air %.1f kbps%@", label, packets, maxPacket, onAir,
                                              ok ? @"" : [@", " stringByAppendingString:error ?: @"?"]]);
            streams++;
        }
    }

    // Adaptive range: 900 kbps below 96 kHz, the headphones' maximum (1000) from 96 kHz, 900 when they declare 900; the
    // runtime limit lowers it; the floor is 256 (240 at 44.1 kHz)
    struct { NSData *element; double rate; double limit; int cap; int floor; } ranges[] = {
        { full, 44100, 0, 900, 240 }, { full, 48000, 0, 900, 256 }, { full, 96000, 0, 1000, 256 },
        { max900, 96000, 0, 900, 256 }, { full, 48000, 600, 600, 256 }, { full, 48000, 100, 256, 256 },
        { full, 48000, 650, 600, 256 }, { full, 44100, 500, 480, 240 },
    };
    for (size_t i = 0; i < sizeof ranges / sizeof ranges[0]; i++) {
        CodecConfiguration *configuration = [codec configurationForCapability:ranges[i].element sampleRate:ranges[i].rate
                                                                      options:optionsFor(9, ranges[i].limit)];
        NSString *range = [NSString stringWithFormat:@"adaptive bitrate %d–%d kbps", ranges[i].floor, ranges[i].cap];
        expect(configuration && configuration.nominalKbps == ranges[i].cap && [configuration.summary containsString:range],
               [NSString stringWithFormat:@"adaptive range at %g kHz (limit %.0f): %@", ranges[i].rate / 1000, ranges[i].limit,
                                          configuration.summary ?: @"no configuration"]);
    }
    // A fixed tier under a low runtime limit takes the ladder bitrate at or below it, also below the adaptive floor, and the
    // encoder uses exactly what the configuration says (650 → 600 kbps, 200 → 192 kbps)
    struct { NSInteger preset; double limit; int kbps; } limited[] = { { 7, 650, 600 }, { 7, 200, 192 }, { 850, 300, 256 }, { 4, 100, 64 } };
    for (size_t i = 0; i < sizeof limited / sizeof limited[0]; i++) {
        CodecOptions *options = optionsFor(limited[i].preset, limited[i].limit);
        CodecConfiguration *configuration = [codec configurationForCapability:full sampleRate:48000 options:options];
        NSString *error = nil;
        id<A2DPEncoder> encoder = configuration ? [codec encoderForConfiguration:configuration outMTU:895 options:options error:&error] : nil;
        expect(configuration.nominalKbps == limited[i].kbps && encoder.bitrateKbps == limited[i].kbps,
               [NSString stringWithFormat:@"fixed tier %ld under a %.0f kbps limit: configuration %.0f, encoder %.0f kbps (want %d)%@", (long)limited[i].preset,
                                          limited[i].limit, configuration.nominalKbps, encoder.bitrateKbps, limited[i].kbps, error ? [@", " stringByAppendingString:error] : @""]);
    }
    // The 1000 kbps tier is clamped to headphones that declare 900
    CodecConfiguration *clamped = [codec configurationForCapability:max900 sampleRate:48000 options:optionsFor(8, 0)];
    expect(clamped.nominalKbps == 900, [NSString stringWithFormat:@"1000 kbps tier on 900 kbps headphones: %.0f", clamped.nominalKbps]);

    // Exact MTU boundary: 900 kbps at 48 kHz is a 564-byte frame, so it needs 12 + 2 + 564 = 578 bytes; one byte less gives
    // the next tier down that fits (850 kbps, 532 bytes)
    size_t frame900 = lhdcv5_a2dp_frame_bytes_for_kbps(48000, 900);
    uint16_t exact = (uint16_t)(kRTPHeaderBytes + kLhdcV5PayloadHeaderSize + frame900);
    for (int below = 0; below <= 1; below++) {
        CodecOptions *options = optionsFor(7, 0);
        CodecConfiguration *configuration = [codec configurationForCapability:full sampleRate:48000 options:options];
        NSString *error = nil;
        id<A2DPEncoder> encoder = [codec encoderForConfiguration:configuration outMTU:(uint16_t)(exact - below) options:options error:&error];
        double want = below ? 850 : 900;
        size_t maxPacket = 0;
        NSMutableData *pcm = [NSMutableData dataWithLength:encoder.framesPerCall * kPCMBytesPerSample];
        for (int n = 0; n < 200 && encoder; n++) {
            for (NSData *packet in [encoder encode:pcm.bytes error:&error]) maxPacket = MAX(maxPacket, packet.length);
        }
        expect(encoder && encoder.bitrateKbps == want && maxPacket > 0 && maxPacket <= (size_t)(exact - below),
               [NSString stringWithFormat:@"900 kbps at MTU %d: %.0f kbps (want %.0f), largest packet %zu B%@", exact - below, encoder.bitrateKbps,
                                          want, maxPacket, error ? [@", " stringByAppendingString:error] : @""]);
    }

    // Adaptive bitrate on the wall clock, 2 ms ticks as the streamer drives it. depth counts packets; a backlog counts in
    // 10 ms units of audio and must last 125 ms (60 ms from 6 units) before the adapter sees it
    const double dt = 0.002;
    BOOL slow = A2DPSlowRecoveryCached();
    double raise = slow ? 8 : 4;
    id<A2DPEncoder> (^adaptive)(uint16_t) = ^id<A2DPEncoder>(uint16_t outMTU) {
        CodecOptions *options = optionsFor(9, 0);
        CodecConfiguration *configuration = [codec configurationForCapability:full sampleRate:48000 options:options];
        NSString *error = nil;
        id<A2DPEncoder> encoder = [codec encoderForConfiguration:configuration outMTU:outMTU options:options error:&error];
        if (!encoder) expect(NO, [NSString stringWithFormat:@"adaptive encoder at MTU %u: %@", outMTU, error]);
        return encoder;
    };
    // Ticks for seconds at depth; returns the seconds until the bitrate first changed (-1: never)
    double (^tick)(id<A2DPEncoder>, NSUInteger, double) = ^double(id<A2DPEncoder> encoder, NSUInteger depth, double seconds) {
        double start = encoder.bitrateKbps;
        for (double t = dt; t <= seconds + dt / 2; t += dt) {
            [encoder tickAdaptiveBitrate:dt queueDepth:depth];
            if (encoder.bitrateKbps != start) return t;
        }
        return -1;
    };
    // 10 ms packets (two 5 ms frames at 500 kbps in an 895-byte MTU)
    id<A2DPEncoder> encoder = adaptive(mtu);
    if (encoder) {
        expect(encoder.bitrateKbps == 500, [NSString stringWithFormat:@"adaptive starts at 500 kbps (%.0f)", encoder.bitrateKbps]);
        tick(encoder, 0, 0.6);  // past the adapter's first 0.5 s, in which it takes no step down
        double burst = tick(encoder, 4, 0.1);
        expect(burst < 0 && encoder.bitrateKbps == 500, [NSString stringWithFormat:@"a 100 ms burst of 4 packets does not step down (%.0f kbps)", encoder.bitrateKbps]);
        tick(encoder, 0, 0.1);
        double sustained = tick(encoder, 4, 0.3);
        expect(sustained >= 0.124 && sustained <= 0.13 && encoder.bitrateKbps == 400,
               [NSString stringWithFormat:@"4 packets for 125 ms step down one tier, 500 → 400 kbps (after %.0f ms, %.0f kbps)", sustained * 1000, encoder.bitrateKbps]);
        double up = tick(encoder, 0, raise + 1);
        expect(up >= raise - dt && up <= raise + 0.01 && encoder.bitrateKbps == 500,
               [NSString stringWithFormat:@"no backlog for %.0f s raises one tier, 400 → 500 kbps (after %.2f s, %.0f kbps)", raise, up, encoder.bitrateKbps]);
        up = tick(encoder, 0, raise + 1);
        expect(up >= raise - dt && up <= raise + 0.01 && encoder.bitrateKbps == 525,
               [NSString stringWithFormat:@"and the next raise is the 525 kbps tier, not 900 (after %.2f s, %.0f kbps)", up, encoder.bitrateKbps]);
        double deep = tick(encoder, 6, 0.3);
        expect(deep >= 0.059 && deep <= 0.065 && encoder.bitrateKbps == 400,
               [NSString stringWithFormat:@"6 packets for 60 ms step down two tiers, 525 → 400 kbps (after %.0f ms, %.0f kbps)", deep * 1000, encoder.bitrateKbps]);
    }
    // In place, on a fresh encoder (the failed raises above are saved under that encoder's key and would rightly hold a new
    // adapter below them): fixed 700, then adaptive capped by a runtime limit, then adaptive without it (continuing from
    // where it is), then fixed 1000
    encoder = adaptive(mtu);
    if (encoder) {
        NSString *error = nil;
        CodecConfiguration *fixed700 = [codec configurationForCapability:full sampleRate:48000 options:optionsFor(700, 0)];
        expect([encoder applyConfiguration:fixed700] && encoder.bitrateKbps == 700,
               [NSString stringWithFormat:@"adaptive → fixed 700 kbps in place (%.0f kbps)", encoder.bitrateKbps]);
        CodecConfiguration *capped = [codec configurationForCapability:full sampleRate:48000 options:optionsFor(9, 600)];
        expect([encoder applyConfiguration:capped] && encoder.bitrateKbps == 600,
               [NSString stringWithFormat:@"fixed → adaptive with a 600 kbps limit in place, continuing at the limit (%.0f kbps)", encoder.bitrateKbps]);
        CodecConfiguration *uncapped = [codec configurationForCapability:full sampleRate:48000 options:optionsFor(9, 0)];
        expect([encoder applyConfiguration:uncapped] && encoder.bitrateKbps == 600,
               [NSString stringWithFormat:@"limit lifted in place, staying at 600 kbps until the link allows more (%.0f kbps)", encoder.bitrateKbps]);
        double climb = tick(encoder, 0, raise + 1);
        expect(climb > 0 && encoder.bitrateKbps == 700, [NSString stringWithFormat:@"then climbs to 700 kbps (%.0f kbps)", encoder.bitrateKbps]);
        CodecConfiguration *fixed1000 = [codec configurationForCapability:full sampleRate:48000 options:optionsFor(8, 0)];
        expect([encoder applyConfiguration:fixed1000] && encoder.bitrateKbps == 1000,
               [NSString stringWithFormat:@"→ fixed 1000 kbps in place (%.0f kbps)", encoder.bitrateKbps]);
        NSMutableData *pcm = [NSMutableData dataWithLength:encoder.framesPerCall * kPCMBytesPerSample];
        size_t maxPacket = 0;
        BOOL ok = YES;
        for (int n = 0; n < 40 && ok; n++) {
            NSArray<NSData *> *output = [encoder encode:pcm.bytes error:&error];
            ok = output != nil;
            for (NSData *packet in output) maxPacket = MAX(maxPacket, packet.length);
        }
        expect(ok && maxPacket <= mtu, [NSString stringWithFormat:@"and keeps encoding within the MTU (largest %zu B%@)", maxPacket,
                                                                   ok ? @"" : [@", " stringByAppendingString:error ?: @"?"]]);
        CodecConfiguration *other = [codec configurationForCapability:full sampleRate:96000 options:optionsFor(9, 0)];
        expect(![encoder applyConfiguration:other], @"another sample rate is not applied in place");
    }
    // No raise while anything is queued: a shallow backlog that lasts past the raise interval (10 ms packets at depth 2),
    // and a burst shorter than its confirmation just before the calm period ends, both restart the calm period
    encoder = adaptive(mtu);
    if (encoder) {
        double shallow = tick(encoder, 2, raise + 1);
        expect(shallow < 0 && encoder.bitrateKbps == 500,
               [NSString stringWithFormat:@"depth 2 (10 ms packets) for %.0f s neither raises nor steps down (%.0f kbps)", raise + 1, encoder.bitrateKbps]);
        double calm = tick(encoder, 0, raise - 0.2);
        double burst = tick(encoder, 4, 0.1);
        double after = tick(encoder, 0, 0.5);
        expect(calm < 0 && burst < 0 && after < 0 && encoder.bitrateKbps == 500,
               [NSString stringWithFormat:@"a 100 ms burst %.1f s into the calm period does not let the raise through (%.0f kbps)", raise - 0.2, encoder.bitrateKbps]);
        double up = tick(encoder, 0, raise);
        expect(up >= raise - 0.5 - 0.01 && up <= raise - 0.5 + 0.01 && encoder.bitrateKbps == 525,
               [NSString stringWithFormat:@"the raise comes %.0f s after the burst instead (%.2f s after the last check, %.0f kbps)", raise, up + 0.5, encoder.bitrateKbps]);
    }
    // 5 ms packets (one 314-byte frame at 500 kbps when the packet holds 600 bytes): 5 packets are 25 ms, 2 units, no step
    // down however long, and no raise either (nor at depth 1, which rounds down to 0 units); 6 packets are 3 units
    encoder = adaptive(kRTPHeaderBytes + kLhdcV5PayloadHeaderSize + 600);
    if (encoder) {
        NSString *error = nil;
        NSMutableData *pcm = [NSMutableData dataWithLength:encoder.framesPerCall * kPCMBytesPerSample];
        size_t packetFrames = 0;
        for (int n = 0; n < 8; n++) {
            for (NSData *packet in [encoder encode:pcm.bytes error:&error]) {
                const uint8_t *bytes = packet.bytes;
                packetFrames = (bytes[kRTPHeaderBytes] >> kLhdcV5HeaderFrameShift) * encoder.framesPerCall;
            }
        }
        expect(packetFrames == 240, [NSString stringWithFormat:@"one frame per packet at a 614-byte MTU (%zu samples)", packetFrames]);
        tick(encoder, 0, 0.6);
        double one = tick(encoder, 1, raise + 1);
        expect(one < 0 && encoder.bitrateKbps == 500,
               [NSString stringWithFormat:@"1 packet of 5 ms for %.0f s neither raises nor steps down (%.0f kbps)", raise + 1, encoder.bitrateKbps]);
        double five = tick(encoder, 5, raise + 1);
        expect(five < 0 && encoder.bitrateKbps == 500,
               [NSString stringWithFormat:@"5 packets of 5 ms for %.0f s neither raise nor step down (%.0f kbps)", raise + 1, encoder.bitrateKbps]);
        double six = tick(encoder, 6, 0.3);
        expect(six >= 0.124 && six <= 0.13 && encoder.bitrateKbps == 400,
               [NSString stringWithFormat:@"6 packets of 5 ms for 125 ms step down one tier (after %.0f ms, %.0f kbps)", six * 1000, encoder.bitrateKbps]);
    }
    if (!failures) printf("LHDC V5 checks: all passed (%d fixed-tier streams; raise interval %.0f s%s)\n", streams, raise, slow ? ", slow recovery" : "");
    return failures;
}

static int RunCodecTest(NSArray<NSString *> *arguments) {
    uint16_t mtu = (uint16_t)([OptionValue(arguments, @"--mtu") intValue] ?: 895);
    CodecOptions *options = OptionsFromArguments(arguments);
    int failures = CheckRateRules() + CheckRemoteCodecCache() + CheckRemoteCodecMatching() + CheckLHDCV5();
    printf("Media channel MTU %u; compiled-in codecs: ", mtu);
    for (A2DPCodec *codec in [A2DPCodec allCodecs]) printf("%s ", codec.displayName.UTF8String);
    printf("\n");
    // Run each codec through its own declared full-capability element (A2DPCodec fullCapabilityElement)
    for (A2DPCodec *codec in [A2DPCodec allCodecs]) {
        NSData *element = codec.fullCapabilityElement;
        if ([A2DPCodec codecForElement:element] != codec) {
            printf("%-14s failed: full-capability element is not recognized as this codec\n", codec.displayName.UTF8String);
            failures++;
            continue;
        }
        for (NSNumber *rateValue in [codec sampleRatesInCapability:element]) @autoreleasepool {
            double rate = rateValue.doubleValue;
            CodecConfiguration *configuration = [codec configurationForCapability:element sampleRate:rate options:options];
            NSString *error = nil;
            id<A2DPEncoder> encoder = configuration ? [codec encoderForConfiguration:configuration outMTU:mtu options:options error:&error] : nil;
            if (!encoder) {
                printf("%-14s %5.1f kHz  failed: %s\n", codec.displayName.UTF8String, rate / 1000, (error ?: @"no configuration").UTF8String);
                failures++;
                continue;
            }
            ToneSource *tone = [[ToneSource alloc] initWithRate:rate seconds:5];
            NSMutableData *pcm = [NSMutableData dataWithLength:encoder.framesPerCall * kPCMBytesPerSample];
            size_t frames = 0, packets = 0, bytes = 0, maxPacket = 0;
            uint64_t begin = mach_absolute_time();
            while (frames < rate * 5) {
                [tone read:pcm.mutableBytes frames:encoder.framesPerCall];
                frames += encoder.framesPerCall;
                NSArray<NSData *> *output = [encoder encode:pcm.bytes error:&error];
                if (!output) break;
                for (NSData *packet in output) {
                    packets++;
                    bytes += packet.length;
                    maxPacket = MAX(maxPacket, packet.length);
                }
            }
            double seconds = BBTicksToSeconds(mach_absolute_time() - begin);
            double audio = frames / rate;
            BOOL ok = error == nil && packets > 0 && maxPacket <= mtu;
            if (!ok) failures++;
            printf("%-14s %5.1f kHz  %s  %4zu packets, max %3zu bytes, on air %6.1f kbps (nominal %6.1f), encode time %.2f%%  %s\n",
                codec.displayName.UTF8String, rate / 1000, ok ? "passed" : "failed", packets, maxPacket, bytes * 8 / audio / 1000,
                configuration.nominalKbps, seconds / audio * 100, (error ?: configuration.summary).UTF8String);
        }
    }
    printf(failures ? "%d failed\n" : "All passed\n", failures);
    return failures ? 1 : 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
        if (arguments.count < 2) {
            PrintUsage();
            return 64;
        }
        NSString *command = arguments[1];
        if ([command isEqualToString:@"selftest"]) {
            return RunSelfTest(OptionValue(arguments, @"--out"));
        }
        if ([command isEqualToString:@"codectest"]) {
            return RunCodecTest(arguments);
        }
        if ([command isEqualToString:@"list"]) {
            for (IOBluetoothDevice *device in [IOBluetoothDevice pairedDevices]) {
                printf("%s  %-28s connected=%d\n", device.addressString.UTF8String, device.name.UTF8String, device.isConnected);
            }
            return 0;
        }
        if ([command isEqualToString:@"disconnect"] && arguments.count >= 3) {
            IOBluetoothDevice *device = FindDevice(arguments[2]);
            if (!device) {
                BBLog(@"Device not found: %@", arguments[2]);
                return 2;
            }
            IOReturn result = [device closeConnection];
            BBLog(@"Disconnect %@: IOReturn 0x%08X", device.name, result);
            return result == kIOReturnSuccess ? 0 : 2;
        }
        if ([command isEqualToString:@"send"] && arguments.count >= 4) {
            IOBluetoothDevice *device = FindDevice(arguments[2]);
            if (!device) {
                BBLog(@"Device not found: %@", arguments[2]);
                return 2;
            }
            NSMutableArray<HeadsetCommand *> *commands = [NSMutableArray array];
            for (NSUInteger i = 3; i < arguments.count; i++) {
                HeadsetCommand *item = [HeadsetCommand commandFromSpec:arguments[i]];
                if (!item) {
                    fprintf(stderr, "%s: expected channel:hex, the channel being 1-30 or spp, e.g. spp:5A0006\n", arguments[i].UTF8String);
                    return 64;
                }
                item.trigger = HeadsetCommandTriggerButton;
                [commands addObject:item];
            }
            [HeadsetCommandSender sendCommands:commands toAddress:device.addressString state:nil completion:^(NSDictionary<NSString *, NSNumber *> *outcomes) {
                NSUInteger sent = 0;
                for (HeadsetCommand *item in commands) {
                    HeadsetCommandOutcome outcome = (HeadsetCommandOutcome)outcomes[item.identifier].integerValue;
                    if (outcome == HeadsetCommandOutcomeSent || outcome == HeadsetCommandOutcomeOK) sent++;
                }
                BBLog(@"%lu of %lu command(s) sent", (unsigned long)sent, (unsigned long)commands.count);
                // Leave time for the channel to close
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 700 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ exit(sent == commands.count ? 0 : 2); });
            }];
            CFRunLoopRun();
            return 0;
        }
        if ([command isEqualToString:@"plugin"] && arguments.count >= 3) {
            // Checks plugin files the way the app does when it installs them
            int bad = 0;
            for (NSUInteger i = 2; i < arguments.count; i++) {
                NSString *error = nil;
                NSData *data = [NSData dataWithContentsOfFile:arguments[i]];
                HeadsetPlugin *plugin = data ? [HeadsetPlugin pluginFromData:data languages:@[@"en"] appVersion:nil error:&error] : nil;
                if (!plugin) {
                    printf("%s: refused: %s\n", arguments[i].UTF8String, (data ? error : @"cannot read the file").UTF8String);
                    bad++;
                    continue;
                }
                printf("%s: ok: \"%s\" %s (%s), format %ld, %lu command(s), %lu control(s)%s\n", arguments[i].UTF8String, plugin.name.UTF8String,
                       plugin.version.UTF8String, plugin.identifier.UTF8String, (long)plugin.format, (unsigned long)plugin.commands.count,
                       (unsigned long)plugin.controls.count,
                       plugin.minAppVersion.length ? [NSString stringWithFormat:@", needs Blue Bloom %@", plugin.minAppVersion].UTF8String : "");
                // What the file uses but does not declare: an older version would not know to refuse it
                NSMutableArray<NSString *> *undeclared = [NSMutableArray array];
                for (NSString *capability in plugin.usedCapabilities) {
                    if (![plugin.requires containsObject:capability]) [undeclared addObject:capability];
                }
                if (plugin.format >= 3 && undeclared.count) {
                    printf("  warning: uses %s without listing it in \"requires\"\n", [undeclared componentsJoinedByString:@", "].UTF8String);
                }
                for (NSString *name in [plugin.frames.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
                    printf("  frame %-16s %s\n", name.UTF8String, plugin.frames[name].text.UTF8String);
                }
                for (HeadsetCommand *item in plugin.commands) {
                    printf("  %-22s %s, %lu step(s), to %s%s%s\n", [HeadsetCommand nameOfTrigger:item.trigger].UTF8String,
                           item.name.length ? item.name.UTF8String : "(unnamed)", (unsigned long)item.steps.count, item.target.UTF8String,
                           item.provides.length ? [NSString stringWithFormat:@", sets \"%@\"", item.provides].UTF8String : "",
                           item.importance == HeadsetCommandImportanceCritical ? ", critical" : "");
                    if (item.firstPayload) printf("    sends %s\n", [HeadsetCommand hexFromData:item.firstPayload].UTF8String);
                }
                // Each control with the bytes its values are written as, so an author can compare them with captured frames
                for (HeadsetControl *control in plugin.controls) {
                    printf("  control %-14s %s \"%s\", %s%s\n", control.identifier.UTF8String, [HeadsetControl nameOfKind:control.kind].UTF8String,
                           control.name.UTF8String, control.sync == HeadsetControlSyncQuery ? "read by query" : "write only",
                           control.provides.length ? [NSString stringWithFormat:@", sets \"%@\"", control.provides].UTF8String : "");
                    NSMutableArray *values = [NSMutableArray array];
                    if (control.isNumeric) {
                        [values addObjectsFromArray:@[@(control.minimum), @(control.maximum)]];
                    } else {
                        for (HeadsetControlOption *option in control.options) [values addObject:option.value];
                    }
                    for (id value in control.write ? values : @[]) {
                        NSString *problem = nil;
                        HeadsetCommand *write = [control writeCommandForValue:value error:&problem];
                        printf("    %-16s %s\n", [control describeValue:value].UTF8String,
                               write ? [HeadsetCommand hexFromData:write.firstPayload].UTF8String : problem.UTF8String);
                    }
                    HeadsetCommand *query = control.queryCommand;
                    if (query) printf("    query            %s\n", [HeadsetCommand hexFromData:query.firstPayload].UTF8String);
                    HeadsetCommand *action = control.actionCommand;
                    if (action.firstPayload) printf("    action           %s\n", [HeadsetCommand hexFromData:action.firstPayload].UTF8String);
                }
            }
            return bad ? 1 : 0;
        }
        BOOL probe = [command isEqualToString:@"probe"];
        BOOL serve = [command isEqualToString:@"serve"];
        if ((!probe && !serve && ![command isEqualToString:@"play"]) || arguments.count < 3) {
            PrintUsage();
            return 64;
        }
        if ([IOBluetoothHostController defaultController].powerState != kBluetoothHCIPowerStateON) {
            BBLog(@"Bluetooth is off");
            return 2;
        }
        IOBluetoothDevice *device = FindDevice(arguments[2]);
        if (!device) {
            BBLog(@"Device not found: %@", arguments[2]);
            return 2;
        }
        CodecOptions *options = OptionsFromArguments(arguments);
        HeadsetCommandPlan *commandPlan = CommandPlanFromArguments(arguments);
        ApplyExperimentArguments(arguments);
        if (serve) {
            // Resident: connect once, then take the headphones whenever they connect by themselves (StreamController never retries on its own); takes audio from the virtual device by default, --system captures system-wide audio instead
            StreamController *controller = [[StreamController alloc] initWithDevice:device virtualDevice:![arguments containsObject:@"--system"]];
            controller.optionsProvider = ^CodecOptions *{ return options; };
            controller.commandPlanProvider = ^HeadsetCommandPlan *{ return commandPlan; };
            if ([arguments containsObject:@"--system"]) SyncVolume(controller);
            signal(SIGINT, SIG_IGN);
            dispatch_source_t interrupt = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
            dispatch_source_set_event_handler(interrupt, ^{ [controller stopWithCompletion:^{ exit(0); }]; });
            dispatch_resume(interrupt);
            [controller connectNow];
            CFRunLoopRun();
            return 0;
        }
        double rate = [OptionValue(arguments, @"--rate") doubleValue];
        NSString *seconds = OptionValue(arguments, @"--seconds");
        A2DPSource *source = [[A2DPSource alloc] initWithDevice:device
                                                          mode:probe ? SourceModeProbe : SourceModePlay
                                                          rate:rate
                                                          file:OptionValue(arguments, @"--file")
                                                       seconds:seconds ? seconds.doubleValue : 15
                                                   systemAudio:[arguments containsObject:@"--system"]];
        source.useVirtualDevice = [arguments containsObject:@"--device"];
        source.options = options;
        source.commandPlan = commandPlan;
        if ([arguments containsObject:@"--system"]) SyncVolume(source);
        signal(SIGINT, SIG_IGN);
        dispatch_source_t interrupt = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(interrupt, ^{ [source stopWithReason:@"Interrupted by user" exitCode:130]; });
        dispatch_resume(interrupt);
        [source start];
        CFRunLoopRun();
    }
    return 0;
}
