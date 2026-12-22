// Headset commands: bytes sent to the headphones, as they are, on an RFCOMM channel. Some headphones only offer part of their
// codecs after their companion app has sent them a setting over a vendor protocol (HUAWEI FreeBuds list LDAC only in their
// "prioritise sound quality" mode, GitHub issue #14), and a computer has no such app; the same protocols switch noise cancelling
// and the like. Blue Bloom knows nothing about what the bytes mean.
//
// A command is a short list of steps (send bytes, wait, expect an answer) tied to a moment (its trigger) and optionally to a
// condition on what Blue Bloom knows about the connection. Commands are data, never code: no branches, loops or variables, so
// a plugin file passed on between users cannot make this Mac do anything but send its bytes. Commands come from the user's own
// list or from plugins (HeadsetPlugin, docs/plugins.md).

//
// Format 3 adds, still as data only: frame templates whose length, checksum and sequence bytes Blue Bloom fills in (from a
// fixed list of encodings and checksums, no expressions), controls with a state (toggle, choice, slider, stepper; action for
// one-off buttons) that commands can set, a "requires" list of the capabilities a file needs, and for commands an importance,
// a retry backoff, an order and a delay. HeadsetControls.h keeps the controls' state per pair of headphones.

#import <Foundation/Foundation.h>
#import "ClassicXPC.h"

NS_ASSUME_NONNULL_BEGIN

@class HeadsetControl;

// 16-bit UUID of the Serial Port service, where vendor protocols usually live
extern const uint16_t HeadsetCommandSerialPortService;
// The wait after the bytes of a command the user wrote by hand, during which the answer is logged
extern const double HeadsetCommandDefaultWaitSeconds;
// Limits, also of plugin files
extern const NSUInteger HeadsetCommandMaxPayloadBytes;   // 1024, per send step
extern const NSUInteger HeadsetCommandMaxSteps;          // 32, per command
extern const NSUInteger HeadsetCommandMaxPerPlugin;      // 64
extern const double HeadsetCommandMaxWaitSeconds;        // 10, per wait or expect step
extern const double HeadsetCommandMaxRunSeconds;         // 20, waits and timeouts of one run of a command together
extern const NSUInteger HeadsetCommandMaxRetries;        // 3
extern const double HeadsetCommandMinRetryInterval;      // 0.5
// The newest format number this version reads, and the oldest
extern const NSInteger HeadsetPluginFormat;              // 3
extern const NSInteger HeadsetPluginMinFormat;           // 2
// Limits of format 3
extern const NSUInteger HeadsetPluginMaxControls;        // 32
extern const NSUInteger HeadsetControlMaxOptions;        // 16, of a choice
extern const NSUInteger HeadsetControlMaxPositions;      // 200 steps from min to max of a slider or stepper
extern const NSUInteger HeadsetControlMaxRefreshTargets; // 16, of a control's refreshControls
extern const NSUInteger HeadsetPluginMaxFrames;          // 8 frame templates
extern const NSUInteger HeadsetFrameMaxPlaceholders;     // 8 per template
extern const NSUInteger HeadsetPluginMaxCriticalHooks;   // 4 commands with "importance": "critical"
extern const double HeadsetCommandMaxDelaySeconds;       // 5, "delay" of a command
extern const double HeadsetCommandMaxRetryDelaySeconds;  // 10, longest wait between retries with a backoff
extern const NSInteger HeadsetFieldMaxOffset;            // 1024, either way, of a field read from an answer
// Frames per second and burst a pair of headphones is sent at most (HeadsetRateLimiter, per link and per control channel)
extern const double HeadsetFramesPerSecond;              // 10
extern const NSUInteger HeadsetFrameBurst;               // 20

// When a command runs. A command needs a link to the headphones, so nothing can run after a disconnection: what should happen
// "on leaving" runs before it
typedef NS_ENUM(NSInteger, HeadsetCommandTrigger) {
    // Only when the user asks: its button in the menu, `bluebloom send`
    HeadsetCommandTriggerButton,
    // Each time Blue Bloom connects the headphones, once their codecs have been read and before one is chosen. Afterwards the
    // codecs are read again (or the link is dropped and made again, see HeadsetCommandAfterwards) and that answer is acted on
    HeadsetCommandTriggerBeforeCodecSelection,
    // Once the headphones have accepted the codec Blue Bloom chose
    HeadsetCommandTriggerCodecSelected,
    // Each time the stream starts, and when it stops for silence or a pause
    HeadsetCommandTriggerStreamStart,
    HeadsetCommandTriggerStreamPause,
    // Before Blue Bloom gives the headphones up of its own accord (switched off, quit, other headphones chosen); not when the
    // headphones leave or the link is lost. Kept short: HeadsetCommandLeaveBudgetSeconds
    HeadsetCommandTriggerBeforeDisconnect,
    // When the headphones turn out to be connected through macOS and Blue Bloom leaves them there (also right after it
    // hands them back)
    HeadsetCommandTriggerSystemConnected,
    // Blue Bloom as a whole: switched on, about to be switched off, about to quit, the Mac woke up. Run for every pair of
    // headphones that has such a command and is connected at that moment
    HeadsetCommandTriggerAppEnabled,
    HeadsetCommandTriggerAppDisabling,
    HeadsetCommandTriggerAppQuitting,
    HeadsetCommandTriggerWake,
    // Format 3. Once the headphones can be talked to, whoever has their audio: right after codecSelected when Blue Bloom
    // connects them, right after systemConnected when macOS has them. Where controls are read (HeadsetControlChannel)
    HeadsetCommandTriggerLinkReady,
    // With linkReady, when the same headphones come back after their link was lost earlier while the app ran
    HeadsetCommandTriggerReconnected,
};

// How much a failed automatic command matters: a critical one (one that decides the codec, say) is shown until it works,
// an optional one only in the details (HeadsetHealthMonitor). At most HeadsetPluginMaxCriticalHooks per plugin
typedef NS_ENUM(NSInteger, HeadsetCommandImportance) {
    HeadsetCommandImportanceOptional,
    HeadsetCommandImportanceCritical,
};

// Why a command or a control operation failed
typedef NS_ENUM(NSInteger, HeadsetFailureKind) {
    HeadsetFailureNone,
    HeadsetFailureNotConnected,     // The headphones are not connected
    HeadsetFailureServiceMissing,   // They list no RFCOMM channel for the service
    HeadsetFailureChannelRefused,   // The channel was refused (result 913: macOS or the phone app holds it)
    HeadsetFailureChannelClosed,    // The headphones closed the channel during the exchange
    HeadsetFailureOpenTimeout,      // bluetoothd did not answer the open request
    HeadsetFailureWriteFailed,      // Writing failed, or the frame is larger than the channel carries
    HeadsetFailureNoReply,          // An expected answer (ack, query reply) did not come in time
    HeadsetFailureNack,             // The headphones refused (the answer matched the "nack" pattern)
    HeadsetFailureParseMismatch,    // An answer came, but its value could not be read
    HeadsetFailureSuccessNotMet,    // The success condition does not hold, or a read-back differs from what was written
    HeadsetFailureBudgetExceeded,   // Its time ran out before it was done
    HeadsetFailurePluginInvalid,    // The plugin cannot be read
    HeadsetFailurePermission,       // Bluetooth permission is missing
    HeadsetFailureBusy,             // Waited longer than allowed behind other operations
};
// "notConnected", "serviceMissing", …: for logs, diagnostics and the UI's choice of text
extern NSString *HeadsetFailureKindName(HeadsetFailureKind kind);
// Whether trying again may help: not for nack, parseMismatch, pluginInvalid, permission
extern BOOL HeadsetFailureKindIsRetryable(HeadsetFailureKind kind);


// Time the commands run on leaving get as a whole: switching off and quitting must not hang on headphones
extern const double HeadsetCommandLeaveBudgetSeconds;    // 1.5

// What follows the commands run before a codec is chosen
typedef NS_ENUM(NSInteger, HeadsetCommandAfterwards) {
    HeadsetCommandAfterwardsRereadCodecs,   // Ask for the codecs again on the same link (the default)
    HeadsetCommandAfterwardsReconnect,      // Drop the link and connect again first, for headphones that apply the change only then
    HeadsetCommandAfterwardsNothing,        // The command does not change the codecs
};

// How a command went
typedef NS_ENUM(NSInteger, HeadsetCommandOutcome) {
    HeadsetCommandOutcomeNotRun,   // Its condition did not hold, or the headphones were not connected
    HeadsetCommandOutcomeSent,     // The bytes were handed to the headphones; the command says nothing about what should come of it
    HeadsetCommandOutcomeOK,       // An expected answer came, or its success condition holds
    HeadsetCommandOutcomeFailed,   // The channel did not open, an expected answer did not come, or its success condition does not hold
};
extern NSString *HeadsetCommandOutcomeName(HeadsetCommandOutcome outcome);   // "not run", "sent", "ok", "failed"

// How one command went, in detail: its outcome, why it failed, the bytes last written and what the headphones answered
@interface HeadsetCommandReport : NSObject
@property (nonatomic, readonly) HeadsetCommandOutcome outcome;
@property (nonatomic, readonly) HeadsetFailureKind failure;   // HeadsetFailureNone unless failed (or not run for a reason)
@property (nonatomic, readonly, copy) NSString *detail;        // English, for the log and diagnostics; may be empty
@property (nonatomic, readonly, copy, nullable) NSData *sent;  // The last frame written
// The bytes received since the last send when its last expect step matched: what a query reads its value from
@property (nonatomic, readonly, copy, nullable) NSData *reply;
@property (nonatomic, readonly) NSUInteger attempts;           // Runs, 1 + retries taken; 0 when not run
+ (instancetype)reportWithOutcome:(HeadsetCommandOutcome)outcome failure:(HeadsetFailureKind)failure detail:(nullable NSString *)detail
                             sent:(nullable NSData *)sent reply:(nullable NSData *)reply attempts:(NSUInteger)attempts;
// The outcomes of reports, by the same keys
+ (NSDictionary<NSString *, NSNumber *> *)outcomesOf:(NSDictionary<NSString *, HeadsetCommandReport *> *)reports;
@end

// Whole numbers as bytes, the types plugins name ("u8", "i16le", …)
typedef NS_ENUM(NSInteger, HeadsetIntegerType) {
    HeadsetIntegerU8,
    HeadsetIntegerI8,
    HeadsetIntegerU16LE,
    HeadsetIntegerU16BE,
    HeadsetIntegerI16LE,
    HeadsetIntegerI16BE,
    HeadsetIntegerU32LE,
    HeadsetIntegerU32BE,
};

// The checksums a frame template may ask for. All are computed here from their published definitions
typedef NS_ENUM(NSInteger, HeadsetChecksum) {
    HeadsetChecksumSum8,              // Sum of the bytes, modulo 256
    HeadsetChecksumXor8,              // Exclusive or of the bytes
    HeadsetChecksumCRC8,              // Polynomial 0x07, initial 0, no reflection (CRC-8/SMBUS)
    HeadsetChecksumCRC16XModem,       // Polynomial 0x1021, initial 0
    HeadsetChecksumCRC16CCITTFalse,   // Polynomial 0x1021, initial 0xFFFF
    HeadsetChecksumCRC16Modbus,       // Polynomial 0x8005 reflected, initial 0xFFFF
    HeadsetChecksumCRC32,             // Polynomial 0x04C11DB7 reflected, initial and final 0xFFFFFFFF (zlib)
};

// Pure functions on bytes, shared by frame templates, controls and the tests
@interface HeadsetBytes : NSObject
+ (BOOL)getIntegerType:(HeadsetIntegerType *)type named:(NSString *)name;
+ (NSString *)nameOfIntegerType:(HeadsetIntegerType)type;
+ (NSUInteger)widthOfIntegerType:(HeadsetIntegerType)type;
+ (BOOL)integerType:(HeadsetIntegerType)type holds:(int64_t)value;
// nil when the type cannot hold the value
+ (nullable NSData *)bytesOfInteger:(int64_t)value type:(HeadsetIntegerType)type;
// The number at offset, signed or not as the type says; NO when the data is too short
+ (BOOL)getInteger:(int64_t *)value type:(HeadsetIntegerType)type from:(NSData *)data at:(NSUInteger)offset;
+ (BOOL)getChecksum:(HeadsetChecksum *)algorithm named:(NSString *)name;
+ (NSString *)nameOfChecksum:(HeadsetChecksum)algorithm;
+ (NSArray<NSString *> *)checksumNames;
// Bytes it takes in a frame: 1, 2 or 4
+ (NSUInteger)widthOfChecksum:(HeadsetChecksum)algorithm;
+ (uint32_t)checksum:(HeadsetChecksum)algorithm of:(NSData *)data;
// Big-endian unless the algorithm is usually written least significant byte first (crc16-modbus, crc32)
+ (BOOL)checksumIsLittleEndian:(HeadsetChecksum)algorithm;
@end

// Which part of a frame its length field counts
typedef NS_ENUM(NSInteger, HeadsetLengthCovers) {
    HeadsetLengthCoversRest,   // From after the length field up to the checksum (or the end): the default
    HeadsetLengthCoversBody,   // The body only
    HeadsetLengthCoversAll,    // The whole frame but the checksum
};

// Bytes with placeholders, as plugins write them: a frame layout ("5A {len:u16be} 00 {body} {crc:crc16-xmodem}"), or a body
// ("2B A2 01 01 {bytes}"). Allowed placeholders: in a layout {body} (exactly once), {len:<type>} and {crc:<checksum>} (at most
// once each), {seq:u8}; in a body {value} (a slider's encoded number), {bytes} (a choice's option bytes), {seq:u8}. At most
// HeadsetFrameMaxPlaceholders
@interface HeadsetFrameTemplate : NSObject <NSCopying>
@property (nonatomic, readonly, copy) NSString *name;   // The frame's name in "frames"; empty for a body
@property (nonatomic, readonly) BOOL isLayout;
@property (nonatomic, readonly, copy) NSString *text;   // As normalized words, for logs
@property (nonatomic, readonly) BOOL usesSequence;
@property (nonatomic, readonly) BOOL usesValue;         // {value}
@property (nonatomic, readonly) BOOL usesOptionBytes;   // {bytes}
@property (nonatomic, readonly) NSUInteger placeholderCount;
// frames.<name>: { "layout": "…" or ["…", …], "len": { "covers": "rest"|"body"|"all", "adjust": n }, "crc": { "from": n } }
+ (nullable instancetype)layoutNamed:(NSString *)name fromJSON:(id)value error:(NSString *_Nullable *_Nullable)error;
+ (nullable instancetype)bodyFromText:(NSString *)text error:(NSString *_Nullable *_Nullable)error;
// The bytes, with the placeholders filled in. For a layout body is what {body} stands for; for a body, value and optionBytes
// are what {value} and {bytes} stand for. nil (with *error) when one that is used is missing or the result is larger than
// HeadsetCommandMaxPayloadBytes
- (nullable NSData *)bytesWithBody:(nullable NSData *)body value:(nullable NSData *)value optionBytes:(nullable NSData *)optionBytes
                          sequence:(uint8_t)sequence error:(NSString *_Nullable *_Nullable)error;
@end

// A frame to send: a body, its inputs, and the layout it goes in (none: the body is the whole frame). Built when a plugin is
// read or a control is written; the bytes are made when it is sent, since {seq:u8} counts per link
@interface HeadsetFrameRecipe : NSObject <NSCopying>
@property (nonatomic, readonly, nullable) HeadsetFrameTemplate *layout;
@property (nonatomic, readonly) HeadsetFrameTemplate *body;
@property (nonatomic, readonly, copy, nullable) NSData *value;
@property (nonatomic, readonly, copy, nullable) NSData *optionBytes;
@property (nonatomic, readonly) BOOL usesSequence;
- (instancetype)initWithLayout:(nullable HeadsetFrameTemplate *)layout body:(HeadsetFrameTemplate *)body value:(nullable NSData *)value
                   optionBytes:(nullable NSData *)optionBytes;
- (nullable NSData *)bytesWithSequence:(uint8_t)sequence error:(NSString *_Nullable *_Nullable)error;
@end

// A token bucket: rate a second, burst at once. Time is passed in (seconds on any monotonic clock) so tests can drive it
@interface HeadsetRateLimiter : NSObject
- (instancetype)initWithRate:(double)rate burst:(NSUInteger)burst;
// YES and one token taken when one is there at now
- (BOOL)takeAt:(double)now;
// Seconds from now until a token is there (0 when one is)
- (double)waitAt:(double)now;
@end

// What Blue Bloom knows about a connection, for conditions
@interface HeadsetState : NSObject
// Names of the codecs the headphones declared ("LDAC", "aptX HD", …); empty while unknown
@property (nonatomic, copy) NSArray<NSString *> *offeredCodecs;
// The codec of the stream, nil while none is set up
@property (nonatomic, copy, nullable) NSString *codecInUse;
// YES when Blue Bloom has the headphones' audio, NO when macOS does
@property (nonatomic) BOOL throughBlueBloom;
@end

// A condition on a HeadsetState: every part that is given must hold. Codec names are compared without regard to case, spaces
// and dashes ("aptx-hd" is "aptX HD")
@interface HeadsetCondition : NSObject <NSCopying>
@property (nonatomic, copy, nullable) NSString *codecOffered;
@property (nonatomic, copy, nullable) NSString *codecNotOffered;
@property (nonatomic, copy, nullable) NSString *codecInUse;
@property (nonatomic, copy, nullable) NSString *codecNotInUse;
// "blueBloom" or "macOS"
@property (nonatomic, copy, nullable) NSString *connection;
- (BOOL)holdsIn:(HeadsetState *)state;
// As in a plugin file, for logs: {"codecOffered": "LDAC"}
@property (nonatomic, readonly) NSString *summary;
@end

typedef NS_ENUM(NSInteger, HeadsetStepKind) {
    HeadsetStepSend,     // Write payload to the channel
    HeadsetStepWait,     // Let `seconds` pass
    HeadsetStepExpect,   // Wait up to `seconds` for bytes matching `pattern` among those received since the last send
};

@interface HeadsetCommandStep : NSObject <NSCopying>
@property (nonatomic) HeadsetStepKind kind;
@property (nonatomic, copy, nullable) NSData *payload;
@property (nonatomic) double seconds;
// Hexadecimal bytes with "??" for any one byte and "*" for any run of bytes ("5A ?? ?? 00 2B A2 * 01"). It matches when the
// bytes received contain it anywhere: headphones send notifications of their own between answers
@property (nonatomic, copy, nullable) NSString *pattern;
// For an expect step: go on with the next step when the answer does not come, instead of failing the command
@property (nonatomic) BOOL continueOnFail;
// For an expect step (format 3): bytes that mean the headphones refused; the step then fails at once as a nack
@property (nonatomic, copy, nullable) NSString *nackPattern;
// For a send step built from a frame template: how its bytes are made when sent; payload then holds them made with sequence 0
@property (nonatomic, copy, nullable) HeadsetFrameRecipe *recipe;

+ (instancetype)sendStep:(NSData *)payload;
// nil when the recipe cannot make its bytes
+ (nullable instancetype)sendStepWithRecipe:(HeadsetFrameRecipe *)recipe error:(NSString *_Nullable *_Nullable)error;
+ (instancetype)waitStep:(double)seconds;
// nil when the pattern is malformed
+ (nullable instancetype)expectStep:(NSString *)pattern timeout:(double)seconds continueOnFail:(BOOL)continueOnFail;
// NO also when the pattern is malformed
+ (BOOL)pattern:(NSString *)pattern matches:(NSData *)data;
// Where the pattern first matches in data: location of its first byte and the length up to its last fixed byte or "??"
// (a trailing "*" takes nothing); location NSNotFound when it does not match or is malformed
+ (NSRange)rangeOfPattern:(NSString *)pattern in:(NSData *)data;
@end

@interface HeadsetCommand : NSObject <NSCopying>

// Set by whoever owns the command, to tell outcomes apart (HeadsetCommandRunner outcomes); not in plugin files
@property (nonatomic, copy) NSString *identifier;
// For logs and the UI
@property (nonatomic, copy) NSString *name;
// For button commands: an SF Symbol name, and a group whose buttons are shown together as alternatives; both may be empty
@property (nonatomic, copy) NSString *icon;
@property (nonatomic, copy) NSString *group;
@property (nonatomic) HeadsetCommandTrigger trigger;
// Where it is sent: RFCOMM channel 1–30 when given; otherwise the channel of the service with this UUID, looked up when the
// command runs ("1101", or a 128-bit UUID as text); otherwise (0 and nil) the Serial Port service. Channel numbers differ
// between models of one maker, so plugins should name the service
@property (nonatomic) uint8_t channel;
@property (nonatomic, copy, nullable) NSString *serviceUUID;
@property (nonatomic, copy) NSArray<HeadsetCommandStep *> *steps;
// Only for HeadsetCommandTriggerBeforeCodecSelection
@property (nonatomic) HeadsetCommandAfterwards afterwards;
// The command is skipped unless this holds when its moment comes
@property (nonatomic, copy, nullable) HeadsetCondition *condition;
// What must hold once the command has run (and, before codec selection, once the codecs have been read again) for it to count
// as OK
@property (nonatomic, copy, nullable) HeadsetCondition *success;
// A failed run is repeated this many times, retryInterval seconds apart
@property (nonatomic) NSUInteger retries;
@property (nonatomic) double retryInterval;
// What the command sets on the headphones, as a key its author chose ("huawei.sound-mode"); empty when it does not say.
// Commands of one plugin may share a key (the alternatives of one setting). Between plugins switched on for the same
// headphones a key belongs to the one that comes first, and the others' commands with that key are not run: two plugins
// setting the same thing would otherwise undo each other without anyone noticing
@property (nonatomic, copy) NSString *provides;
// Format 3. How much a failure matters (HeadsetCommandImportance), and retries that wait longer each time: interval ×
// backoff^(retry − 1), ±20 %, at most HeadsetCommandMaxRetryDelaySeconds; 0 is no backoff, the interval as it is (format 2)
@property (nonatomic) HeadsetCommandImportance importance;
@property (nonatomic) double retryBackoff;
// Place among the commands of its plugin for the same moment (lower first, then as written), and seconds to wait first
@property (nonatomic) NSInteger order;
@property (nonatomic) double delay;
// A command that sets a control ("set": {"control": …, "value": …}): its id in the plugin and the value; its steps are the
// control's write. Once it went, the control's state follows (HeadsetControlChannel)
@property (nonatomic, copy, nullable) NSString *controlIdentifier;
@property (nonatomic, copy, nullable) id controlValue;
// The wait before retry number attempt (1 for the first); jitter from −1 to 1 picks within ±20 % when there is a backoff
- (double)retryDelayBefore:(NSUInteger)attempt jitter:(double)jitter;
// YES when it is a format 3 command (a key or trigger format 2 does not have)
@property (nonatomic, readonly) BOOL needsFormat3;
// YES when both send the same bytes to the same place and expect the same: running both would only repeat it
- (BOOL)sameActionAs:(HeadsetCommand *)other;

// A command as the user writes one by hand: the bytes, then a wait during which the answer is logged
+ (instancetype)commandWithPayload:(NSData *)payload channel:(uint8_t)channel wait:(double)seconds;
// The bytes of the first send step
@property (nonatomic, readonly, nullable) NSData *firstPayload;
// Waits and timeouts of one run together, and of every run it may take
@property (nonatomic, readonly) double runSeconds;
@property (nonatomic, readonly) double longestSeconds;

// Bytes written as hexadecimal: digits in pairs, with optional spaces, commas, colons, dashes and "0x" prefixes between
// bytes ("5A 00 06", "5a0006", "0x5A, 0x00"). nil when the text is not that, holds no byte, or holds more than
// HeadsetCommandMaxPayloadBytes
+ (nullable NSData *)dataFromHex:(NSString *)hex;
+ (NSString *)hexFromData:(NSData *)data;
// Command-line form "<channel>:<hex>", the channel being a number 1–30 or "spp" for the Serial Port service; nil when malformed
+ (nullable instancetype)commandFromSpec:(NSString *)spec;
// "RFCOMM channel 16", "service 1101", "the Serial Port service"
@property (nonatomic, readonly) NSString *target;
// The words for the triggers in plugin files, logs and diagnostics: "button", "beforeCodecSelection", …
+ (NSString *)nameOfTrigger:(HeadsetCommandTrigger)trigger;
// NO when the word is none of them
+ (BOOL)getTrigger:(HeadsetCommandTrigger *)trigger named:(NSString *)name;

@end

// The commands of one pair of headphones, from the user's own list and the plugins switched on for them, in the order they run
@interface HeadsetCommandPlan : NSObject <NSCopying>
@property (nonatomic, copy) NSArray<HeadsetCommand *> *commands;
- (NSArray<HeadsetCommand *> *)commandsForTrigger:(HeadsetCommandTrigger)trigger;
@end

// Format 3 controls: settings of the headphones shown in the menu, with a state (HeadsetControls.h keeps it per pair of
// headphones). Defined here because they are part of a plugin file and are read with it
typedef NS_ENUM(NSInteger, HeadsetControlKind) {
    HeadsetControlKindToggle,    // Two options, "off" and "on"
    HeadsetControlKindChoice,    // 2 to HeadsetControlMaxOptions options
    HeadsetControlKindSlider,    // A number from min to max in steps
    HeadsetControlKindStepper,   // The same, shown as a stepper
    HeadsetControlKindAction,    // A button: steps, no state
};

// How the control's state is known
typedef NS_ENUM(NSInteger, HeadsetControlSync) {
    HeadsetControlSyncQuery,       // It can be read ("query"); the default when there is a query
    HeadsetControlSyncWriteOnly,   // It can only be written: what was sent is assumed, never confirmed
};

// What the headphones keep over a disconnection
typedef NS_ENUM(NSInteger, HeadsetControlRemember) {
    HeadsetControlRememberNone,     // Nothing (the default): unknown after reconnecting
    HeadsetControlRememberDevice,   // The headphones keep the setting: the last value is assumed (restored), not sent again
};

// What happens to the control once the link is ready (linkReady)
typedef NS_ENUM(NSInteger, HeadsetControlOnConnect) {
    HeadsetControlOnConnectQuery,     // Read it (the default for a control with a query)
    HeadsetControlOnConnectRestore,   // Send the last value again (headphones that forget it); the state stays assumed
    HeadsetControlOnConnectNothing,   // Leave it (the default otherwise)
};

@interface HeadsetControlOption : NSObject
@property (nonatomic, copy) NSString *value;    // As commands and the state name it ("quality", "on")
@property (nonatomic, copy) NSString *label;    // In the preferred language; the value when the file gives none
@property (nonatomic, copy) NSData *bytes;      // What {bytes} stands for when it is written
@end

// A number to bytes: clamped to min…max and to a step, then a map entry if there is one for it, otherwise
// round(value × scale + offset) in the integer type
@interface HeadsetValueEncoding : NSObject
@property (nonatomic) HeadsetIntegerType type;
@property (nonatomic) double scale;
@property (nonatomic) double offset;
// By value as text ("-6"), bytes
@property (nonatomic, copy) NSDictionary<NSString *, NSData *> *map;
// nil when the number does not fit the type
- (nullable NSData *)bytesForValue:(double)value;
// The text a value has in map: integers without a point ("-6"), others as %g
+ (NSString *)keyForValue:(double)value;
@end

// Reading a value from an answer: the integer of the type at offset (from where the reply pattern starts; negative: from the
// end of what was received, −1 the last byte), masked, shifted right, then mapped (by the integer as decimal text), or for a
// number scaled: integer × scale + valueOffset. A choice without a map takes the option whose bytes equal the field's bytes
@interface HeadsetValueField : NSObject
@property (nonatomic) NSInteger offset;
@property (nonatomic) HeadsetIntegerType type;
@property (nonatomic) uint32_t mask;            // 0: none
@property (nonatomic) NSUInteger shift;
@property (nonatomic) double scale;
@property (nonatomic) double valueOffset;
@property (nonatomic, copy) NSDictionary<NSString *, id> *map;   // Values are option values (text) or numbers
// The integer after mask and shift; NO (with *error) when the bytes are not there
- (BOOL)getRaw:(int64_t *)raw from:(NSData *)data matchStart:(NSUInteger)start error:(NSString *_Nullable *_Nullable)error;
// The byte range the field occupies in data for a pattern match starting at start; {NSNotFound, 0} when out of range
- (NSRange)byteRangeInData:(NSData *)data matchStart:(NSUInteger)start;
@end

// A write or a read of a control: the frame to send, and the answer to wait for
@interface HeadsetControlRequest : NSObject <NSCopying>
@property (nonatomic, strong, nullable) HeadsetFrameTemplate *layout;
@property (nonatomic, strong) HeadsetFrameTemplate *body;
// For a write: the answer that confirms it ("ack"), and the one that refuses it ("nack"); both optional
@property (nonatomic, copy, nullable) NSString *ackPattern;
@property (nonatomic, copy, nullable) NSString *nackPattern;
// For a query: the answer that carries the value, and where in it
@property (nonatomic, copy, nullable) NSString *replyPattern;
@property (nonatomic, strong, nullable) HeadsetValueField *field;
@property (nonatomic) double timeout;           // Of the ack or reply, seconds
@end

@interface HeadsetControl : NSObject
@property (nonatomic, copy) NSString *pluginIdentifier;
@property (nonatomic, copy) NSString *identifier;          // "id" in the file, unique in its plugin
// "<plugin id>/<control id>": the control's key in HeadsetControlChannel, diagnostics and the UI
@property (nonatomic, readonly) NSString *key;
@property (nonatomic) HeadsetControlKind kind;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *icon;               // SF Symbol name, may be empty
@property (nonatomic, copy) NSString *provides;           // As HeadsetCommand.provides: the first plugin naming a key has it
@property (nonatomic, copy) NSString *confirm;            // For an action: asked before it runs (empty: not asked)
@property (nonatomic, copy) NSArray<HeadsetControlOption *> *options;   // Toggle (off, on) and choice
@property (nonatomic) double minimum;
@property (nonatomic) double maximum;
@property (nonatomic) double step;
@property (nonatomic, copy) NSString *unit;
@property (nonatomic, strong, nullable) HeadsetValueEncoding *encoding;   // Slider and stepper
@property (nonatomic, strong, nullable) HeadsetControlRequest *write;     // "set"
@property (nonatomic, strong, nullable) HeadsetControlRequest *query;
@property (nonatomic) HeadsetControlSync sync;
@property (nonatomic) BOOL readbackAfterSet;              // "readback": "afterSet": read the value again after writing it
@property (nonatomic) HeadsetControlRemember remember;
@property (nonatomic) HeadsetControlOnConnect onConnect;
// Where it is sent, as HeadsetCommand
@property (nonatomic) uint8_t channel;
@property (nonatomic, copy, nullable) NSString *serviceUUID;
// An action's steps
@property (nonatomic, copy) NSArray<HeadsetCommandStep *> *actionSteps;
// Identifiers of other controls in the same plugin to re-query after a successful write or action
@property (nonatomic, readonly, copy) NSArray<NSString *> *refreshControls;

@property (nonatomic, readonly) BOOL hasState;     // Not an action
@property (nonatomic, readonly) BOOL isNumeric;    // Slider or stepper
@property (nonatomic, readonly) BOOL canQuery;
// A value as the control takes it: an option's value (NSString) for a toggle or choice, a number clamped to min…max and
// put on a step for a slider or stepper; nil when it is none of those
- (nullable id)normalizedValue:(id)value;
- (nullable HeadsetControlOption *)optionWithValue:(NSString *)value;
// "Quality", "6 dB": for logs and the UI
- (NSString *)describeValue:(id)value;
// The command that writes the value (send, then the ack when there is one), the one that reads it, the one an action runs.
// Identifiers "<key>#set", "<key>#query", "<key>#action"; nil when the control has none, or the value cannot be written
- (nullable HeadsetCommand *)writeCommandForValue:(id)value error:(NSString *_Nullable *_Nullable)error;
- (nullable HeadsetCommand *)queryCommand;
- (nullable HeadsetCommand *)actionCommand;
// The value an answer to the query carries; nil (with *error, a parseMismatch) when it carries none the control knows
- (nullable id)valueFromReply:(NSData *)reply error:(NSString *_Nullable *_Nullable)error;
// The words of the file, for logs
+ (NSString *)nameOfKind:(HeadsetControlKind)kind;
@end

// One rule saying which headphones a plugin is for: every part that is given must fit
@interface HeadsetPluginMatch : NSObject
// From the headphones' SDP Device ID record; nil when the rule does not ask
@property (nonatomic, strong, nullable) NSNumber *vendorID;
@property (nonatomic, strong, nullable) NSNumber *productID;
// Against the headphones' name, without regard to case; "*" for any run of characters, "?" for any one
@property (nonatomic, copy, nullable) NSString *namePattern;
// Whether this single rule fits headphones with the given Device ID and name
- (BOOL)matchesVendorID:(nullable NSNumber *)vendorID productID:(nullable NSNumber *)productID name:(NSString *)name;
@end

@class HeadsetPlugin;

// Which commands run for one pair of headphones, when plugins are on for them next to the user's own commands. Two things
// keep plugins out of each other's way. A key a command says it sets (HeadsetCommand.provides) belongs to the first plugin
// that names it: later plugins' commands with that key are left out, since two plugins setting the same thing would undo
// each other. And a plugin's command that would do exactly what an earlier command does at the same moment is left out,
// since it would only repeat it (buttons are kept: each is something the user sees). The user's own commands are all kept
@interface HeadsetCommandSelection : NSObject
// In the order they run: the user's own, then the plugins' in the order the plugins were given
@property (nonatomic, readonly) NSArray<HeadsetCommand *> *commands;
// Those left out, and why (English, for the log and diagnostics), by command identifier
@property (nonatomic, readonly) NSArray<HeadsetCommand *> *dropped;
@property (nonatomic, readonly) NSDictionary<NSString *, NSString *> *reasons;
// Structured drop causes by command identifier: winning plugin identifier for "provides" overrides, or earlier command
// identifier ("own" for an own command without a plugin prefix) for duplicate bytes
@property (nonatomic, readonly) NSDictionary<NSString *, NSString *> *droppedByProvidesOwners;
@property (nonatomic, readonly) NSDictionary<NSString *, NSString *> *droppedDuplicateTargets;
// plugins: those switched on for the headphones, in the order of the plugin list
+ (instancetype)selectionOfOwnCommands:(NSArray<HeadsetCommand *> *)own plugins:(NSArray<HeadsetPlugin *> *)plugins
    NS_SWIFT_NAME(init(ownCommands:plugins:));
// The plugin earlier in the list that sets something plugin sets too, by a command or a control (that one wins), nil when
// none; the selection drops the commands of the later one alike. plugins: those switched
// on, in the order of the plugin list, with or without plugin itself
+ (nullable HeadsetPlugin *)pluginIn:(NSArray<HeadsetPlugin *> *)plugins winningOver:(HeadsetPlugin *)plugin NS_SWIFT_NAME(plugin(in:winningOver:));
// The commands without those that do what an earlier one of them does (one round for several moments that fall together)
+ (NSArray<HeadsetCommand *> *)withoutRepeats:(NSArray<HeadsetCommand *> *)commands NS_SWIFT_NAME(withoutRepeats(_:));
// Plugins in the order of their identifiers in order; those not in it come last, by name
+ (NSArray<HeadsetPlugin *> *)plugins:(NSArray<HeadsetPlugin *> *)plugins inOrder:(NSArray<NSString *> *)order NS_SWIFT_NAME(plugins(_:inOrder:));
@end

// A plugin: commands for some headphones, as a JSON file people pass on (format and example: docs/plugins.md). Keys Blue Bloom
// does not know are ignored, so later versions can add to the format; anything that changes what would be sent and cannot be
// read (a step, a trigger, a condition) makes the whole file refused, since half of a plugin must never run.
@interface HeadsetPlugin : NSObject

@property (nonatomic, copy) NSString *identifier;   // "id": reverse-DNS, tells a new version of a plugin from another plugin
@property (nonatomic, copy) NSString *version;      // of the plugin, "1.0.0"
@property (nonatomic, copy) NSString *minAppVersion;   // empty when it does not say
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *summary;      // "description" in the file
@property (nonatomic, copy) NSString *author;
@property (nonatomic, copy) NSString *homepage;
// Empty: the plugin does not say which headphones it is for
@property (nonatomic, copy) NSArray<HeadsetPluginMatch *> *matches;
// Each with the identifier "<plugin id>#<index>", in the order they run (by "order", then as written)
@property (nonatomic, copy) NSArray<HeadsetCommand *> *commands;
// Format 3: the format the file has, the capabilities it says it needs, its frame templates by name and its controls
@property (nonatomic) NSInteger format;
@property (nonatomic, copy) NSArray<NSString *> *requires;
@property (nonatomic, copy) NSDictionary<NSString *, HeadsetFrameTemplate *> *frames;
@property (nonatomic, copy) NSArray<HeadsetControl *> *controls;
- (nullable HeadsetControl *)controlWithIdentifier:(NSString *)identifier;
// The capabilities its contents use ("controls", "checksum.crc16-xmodem", …), for authors to compare with requires
@property (nonatomic, readonly) NSArray<NSString *> *usedCapabilities;
// Every capability name this version knows
+ (NSArray<NSString *> *)knownCapabilities;

// languages: preferred languages for texts given per language, best first (nil: the main bundle's). appVersion: this app's
// version ("1.3.0", a suffix like "-alpha.2" is ignored), nil to accept any minAppVersion. On failure nil, and *error says in
// English what is wrong and where ("command 2, step 1: \"send\" is not hexadecimal bytes")
+ (nullable instancetype)pluginFromData:(NSData *)data languages:(nullable NSArray<NSString *> *)languages
                             appVersion:(nullable NSString *)appVersion error:(NSString *_Nullable *_Nullable)error
    NS_SWIFT_NAME(read(_:languages:appVersion:error:));
// Whether one of the rules fits headphones with this Device ID (nil when they have none) and name; NO for a plugin without rules
- (BOOL)matchesVendorID:(nullable NSNumber *)vendorID productID:(nullable NSNumber *)productID name:(NSString *)name;
// -1, 0, 1 as the dotted numbers of a compare ("1.2" < "1.10"; anything after the numbers is ignored)
+ (NSComparisonResult)compareVersion:(NSString *)a to:(NSString *)b;
// The plugin as JSON text (pretty-printed, texts in the one language they were read in). Its commands only: format 2 unless
// one of them needs format 3; controls and frame templates are not written (the installed file is kept as it was)
- (NSData *)jsonData;

@end

// A query over the air under way (HeadsetCommandTransport): ended early, its channel closed. ClassicSession's is an
// SDPOverAirQuery (SDPLookup.h)
@protocol HeadsetAirQuery <NSObject>
// Ends it now: what it opened is closed at once. completion once the close is confirmed or after timeoutSeconds, synchronously
// when nothing is open or timeoutSeconds <= 0. The query's completion still comes (later, never from inside this call)
- (void)cancelWithTimeout:(double)timeoutSeconds completion:(nullable dispatch_block_t)completion;
@end

// What the runner needs of a Bluetooth session: finding and opening an RFCOMM channel of the headphones. ClassicSession is
// the one that talks to headphones; the test (tools/codectest/headset_commands.m) puts a local socket in its place
@protocol HeadsetCommandTransport <NSObject>
@property (nonatomic, copy, nullable) void (^rfcommClosedHandler)(uint8_t channel, int result);
- (void)whenReady:(dispatch_block_t)block;
// The RFCOMM channel of a service (HeadsetCommand.serviceUUID: "1101" or a 128-bit UUID as text; nil for the Serial Port
// service), without blocking: completion (main queue, once) with 0 when the headphones list none, and then what they do
// list, for the log. Runs on the main queue next to streaming: never a synchronous query of bluetoothd
- (void)resolveRFCOMMChannelForServiceUUID:(nullable NSString *)uuidText address:(NSString *)address
                                completion:(void (^)(uint8_t channel, NSString *_Nullable listed))completion;
- (void)openRFCOMM:(NSUUID *)device channel:(uint8_t)channel handler:(RFCOMMOpenHandler)handler;
- (void)closeRFCOMM:(NSUUID *)device channel:(uint8_t)channel;
@optional
// Asks the headphones themselves where the service is now (SDP over L2CAP PSM 1, SDPLookup.h), past bluetoothd's list that
// is as old as the link: completion (main queue, once) with the RFCOMM channels of the service's records (nil when the query
// failed) and what happened, for the log. Within SDPLookupDefaultTimeout, the PSM 1 channel closed before completion. Returns
// the query, to end it early (HeadsetCommandLink does when the link closes or its runner is cancelled). Without it a refused
// channel is not looked up over the air
- (nullable id<HeadsetAirQuery>)queryRFCOMMChannelsOverAirForServiceUUID:(nullable NSString *)uuidText device:(NSUUID *)device
                                                                 address:(NSString *)address
                                                              completion:(void (^)(NSArray<NSNumber *> *_Nullable channels, NSString *detail))completion;
// Whether the headphones have a link to this Mac now, and their device as the session knows it, without blocking: completion
// (main queue, once); services is what they list, for the log. Without it HeadsetCommandSender takes them as connected
- (void)checkLinkForAddress:(NSString *)address
                 completion:(void (^)(NSUUID *_Nullable device, BOOL connected, NSString *services))completion;
@end

@interface ClassicSession (HeadsetCommands) <HeadsetCommandTransport>
@end

// The RFCOMM channel that commands for one pair of headphones go over on one Bluetooth session. It stays open from the first
// command that needs it until -close / -closeWithTimeout:completion:. On Qualcomm QCC/ADK headsets such as the Focal Bathys,
// connecting moves the service's SDP record to another channel (so a closed channel is refused with result 913 on the same
// connection until SDP is refreshed), and force-disconnecting the ACL while RFCOMM is still open leaks the headset's single
// firmware GAIA/SPP slot (subsequent opens are closed immediately with result 927 until the headphones are power-cycled).
// Therefore every batch of a streaming session shares one link, and the RFCOMM channel must be closed gracefully before
// dropping the baseband link. The channel number each service was found on is kept for the life of the link, so commands on
// an open channel (a slider being dragged) ask bluetoothd nothing
@interface HeadsetCommandLink : NSObject
- (instancetype)initWithSession:(id<HeadsetCommandTransport>)session device:(NSUUID *)device address:(NSString *)address;
// 0 while no channel is open
@property (nonatomic, readonly) uint8_t channel;
// YES while a channel is open, asked for and not answered yet, or waiting for bluetoothd's RFCOMM close confirmation, and while
// a query over the air (SDP on L2CAP PSM 1) runs or its channel closes
@property (nonatomic, readonly) BOOL hasOpenChannel;
@property (nonatomic, readonly, copy) NSString *address;
// What fills {seq:u8} next: counts up per frame that has one, on this link
@property (nonatomic) uint8_t nextSequence;
// Frames sent on this link at most HeadsetFramesPerSecond, HeadsetFrameBurst at once
@property (nonatomic, readonly) HeadsetRateLimiter *rateLimiter;
// Closes the channel that is open, if any (non-blocking; forgets cached service channels)
- (void)close;
// Gracefully closes any open RFCOMM channel and invokes completion once bluetoothd confirms the close (rfcommClosedHandler)
// or timeoutSeconds elapses, whichever comes first. When no channel is open or closing, clears cached channels and invokes
// completion synchronously (0 ms fast path). Concurrent calls while closing share the in-flight close without sending a
// duplicate closeRFCOMM request. While an open request is unanswered it first waits for the answer (HeadsetCommandLink
// waits at most 1 s for it), so a channel that opens just then is closed too and never left open under a forced disconnect.
// Every channel the link asked bluetoothd to close is waited for, not only the last, and a query over the air is ended and
// its PSM 1 channel closed too
- (void)closeWithTimeout:(double)timeoutSeconds completion:(nullable dispatch_block_t)completion;
// The channel a service ("spp", or as HeadsetCommand.serviceUUID) was found on, while this link lasts; 0 when not looked up yet
- (uint8_t)channelForService:(NSString *)service;
@end

// Runs commands one after another on a session of its own (bluetoothd allows one channel per session and device). Commands
// for the same channel share one RFCOMM connection. Everything is logged with BBLog.
@interface HeadsetCommandRunner : NSObject

// On a link of its own, closed when the commands are through (one batch on a session that then ends)
- (instancetype)initWithSession:(id<HeadsetCommandTransport>)session device:(NSUUID *)device address:(NSString *)address
                       commands:(NSArray<HeadsetCommand *> *)commands;
// On a link that outlives it: whatever channel the commands opened stays open for the next runner
- (instancetype)initWithLink:(HeadsetCommandLink *)link commands:(NSArray<HeadsetCommand *> *)commands;
// For conditions; without it commands that have a condition are not run and success conditions count as not holding
@property (nonatomic, copy, nullable) HeadsetState *(^stateProvider)(void);
// YES: success conditions are left to the owner, who checks them after doing what follows the commands (A2DPSource, before
// codec selection)
@property (nonatomic) BOOL leavesSuccessToOwner;
// completion (main queue) gets the number of commands whose bytes were handed to the channel; not called after cancel
- (void)runWithCompletion:(void (^)(NSUInteger sent))completion;
- (void)cancel;
// Commands whose bytes were handed to the channel so far
@property (nonatomic, readonly) NSUInteger sent;
// By command identifier, for those concluded so far
@property (nonatomic, readonly) NSDictionary<NSString *, NSNumber *> *outcomes;
@property (nonatomic, readonly) NSDictionary<NSString *, HeadsetCommandReport *> *reports;
// For the ±20 % of retries with a backoff: a number from −1 to 1 (default random); tests give a fixed one
@property (nonatomic, copy, nullable) double (^jitter)(void);

@end

// How long the app keeps a sender's channel after its last batch (HeadsetCommandSender linkIdleSeconds), and how long closing
// it waits for bluetoothd to confirm
extern const double HeadsetCommandSenderIdleSeconds;    // 2.5
extern const double HeadsetCommandSenderCloseTimeout;   // 0.2

// Runs commands outside a streaming session: on headphones connected to this Mac right now, whoever has their audio (Blue
// Bloom or macOS). For the buttons in the app, the triggers that fire without a session, and `bluebloom send`.
//
// One sender per pair of headphones, on a Bluetooth session of its own, runs their batches one after another on one
// HeadsetCommandLink: the controls' reads when the headphones connect and controls moved in quick succession share one RFCOMM
// channel instead of opening and closing it for each batch (every close moves the Bathys' Serial Port record, see
// HeadsetCommandLink). linkIdleSeconds after the last batch the channel is closed gracefully and the session ends.
// Before anything forces the headphones' link down (Blue Bloom taking them over from macOS, stopping, sleep, quitting) the
// owner calls closeConnectionsToAddress:completion: and waits for it: a channel still open when the ACL is cut leaks the
// Bathys' single SPP slot (every later open closed with result 927 until the headphones are restarted). Main queue only
@interface HeadsetCommandSender : NSObject

// Seconds a sender keeps its channel and session after its last batch, for the next batch to reuse. 0 (the default) closes
// them as soon as a batch is through, before its completion: for one-shot tools such as `bluebloom send`, which exit right
// after. The app sets HeadsetCommandSenderIdleSeconds
@property (class, nonatomic) double linkIdleSeconds;
// Whether a sender for these headphones has an RFCOMM channel open, asked for, or closing
+ (BOOL)hasOpenChannelToAddress:(NSString *)address NS_SWIFT_NAME(hasOpenChannel(toAddress:));
// Ends the sender of these headphones: the batch under way and those waiting are given up (reported not run,
// notConnected), batches asked for until it is closed too, the RFCOMM channel is closed gracefully (DISC, then bluetoothd's
// confirmation, at most HeadsetCommandSenderCloseTimeout after an unanswered open request has settled) and its session ends.
// completion (main queue) once that is done: synchronously, at once, when there is no sender or it has no channel open,
// asked for or closing (nothing to wait for, no delay added to connecting)
+ (void)closeConnectionsToAddress:(NSString *)address completion:(nullable dispatch_block_t)completion
    NS_SWIFT_NAME(closeConnections(toAddress:completion:));
// The same for every pair of headphones (before the Mac sleeps, before quitting)
+ (void)closeAllConnectionsWithCompletion:(nullable dispatch_block_t)completion NS_SWIFT_NAME(closeAllConnections(completion:));

// address as IOBluetooth writes it ("aa-bb-cc-dd-ee-01") or with colons. state: for conditions (nil: commands with conditions
// are not run). completion (main queue): outcomes by command identifier; every command is "not run" when the headphones are
// not connected
+ (void)sendCommands:(NSArray<HeadsetCommand *> *)commands toAddress:(NSString *)address state:(nullable HeadsetState *)state
          completion:(nullable void (^)(NSDictionary<NSString *, NSNumber *> *outcomes))completion;
// The same with reports; commands not run because the headphones are not connected are reported as notConnected
+ (void)sendCommands:(NSArray<HeadsetCommand *> *)commands toAddress:(NSString *)address state:(nullable HeadsetState *)state
    reportCompletion:(nullable void (^)(NSDictionary<NSString *, HeadsetCommandReport *> *reports))completion
    NS_SWIFT_NAME(send(_:toAddress:state:reportCompletion:));

@end

NS_ASSUME_NONNULL_END
