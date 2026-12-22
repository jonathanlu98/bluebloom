#import "HeadsetCommands.h"
#import "HeadsetControls.h"
#import "SDPLookup.h"
#import "BBLog.h"
#include <math.h>
#include <mach/mach_time.h>

const uint16_t HeadsetCommandSerialPortService = 0x1101;
const double HeadsetCommandDefaultWaitSeconds = 0.5;
const NSUInteger HeadsetCommandMaxPayloadBytes = 1024;
const NSUInteger HeadsetCommandMaxSteps = 32;
const NSUInteger HeadsetCommandMaxPerPlugin = 64;
const double HeadsetCommandMaxWaitSeconds = 10;
const double HeadsetCommandMaxRunSeconds = 20;
const NSUInteger HeadsetCommandMaxRetries = 3;
const double HeadsetCommandMinRetryInterval = 0.5;
const double HeadsetCommandLeaveBudgetSeconds = 1.5;
const NSInteger HeadsetPluginFormat = 3;
const NSInteger HeadsetPluginMinFormat = 2;
const NSUInteger HeadsetPluginMaxControls = 32;
const NSUInteger HeadsetControlMaxOptions = 16;
const NSUInteger HeadsetControlMaxPositions = 200;
const NSUInteger HeadsetControlMaxRefreshTargets = 16;
const NSUInteger HeadsetPluginMaxFrames = 8;
const NSUInteger HeadsetFrameMaxPlaceholders = 8;
const NSUInteger HeadsetPluginMaxCriticalHooks = 4;
const double HeadsetCommandMaxDelaySeconds = 5;
const double HeadsetCommandMaxRetryDelaySeconds = 10;
const NSInteger HeadsetFieldMaxOffset = 1024;
const double HeadsetFramesPerSecond = 10;
const NSUInteger HeadsetFrameBurst = 20;

// A request to open an RFCOMM channel that bluetoothd has not answered after this long is given up
static const double kOpenTimeout = 4;
// Tries to open one channel (the headphones may still be setting up other channels right after the link came up)
static const NSUInteger kOpenAttempts = 3;
static const double kOpenRetryInterval = 0.4;
// The other side refused the channel ("remote reject" in the Bluetooth stack's status table): macOS already holds it (see
// A2DPSource kRFCOMMChannelBusy), or the headphones have nothing listening on it any more
static const int kChannelBusy = 913;
// Bytes of an answer shown per log line
static const NSUInteger kLoggedAnswerBytes = 96;
// Bytes kept of what the headphones sent since the last send step, for expect steps
static const NSUInteger kReceivedLimit = 4096;
// Timeout of an expect step that gives none, and interval of retries that give none
static const double kDefaultExpectSeconds = 1;
static const double kDefaultRetryInterval = 1;
// Largest backoff factor a command may ask for
static const double kMaxRetryBackoff = 4;
// Upper bound for waiting on bluetoothd's RFCOMM close confirmation (kMsgRFCOMMClosed) before proceeding
static const double kRFCOMMGracefulCloseTimeout = 0.15;
// Safety cleanup timeout when closing without a caller-specified grace window (prevents _closingChannel from lingering)
static const double kRFCOMMCloseSafetyTimeout = 0.5;
// A close that finds an open request unanswered waits this long for the answer (to close what it opens) before going on
static const double kOpenSettleOnCloseSeconds = 1.0;
// Remote close within this window after opening signals a firmware rejection (e.g. Bathys ADK 6.4 reason 927)
static const double kRapidRemoteCloseMs = 500.0;
// Bluetooth services that are not a plugin's to write to: hands-free and headset (both roles), AVRCP (both roles) and the
// A2DP endpoints. macOS and Blue Bloom (HandsfreeGateway, AvrcpController) hold these; bytes from a plugin would break calls
// or the media stream
static const uint16_t kForbiddenServices[] = {0x111E, 0x111F, 0x1108, 0x1112, 0x110E, 0x110D, 0x110C, 0x110A, 0x110B};

static BOOL IsForbiddenService16(uint16_t service16) {
    for (size_t i = 0; i < sizeof(kForbiddenServices) / sizeof(kForbiddenServices[0]); i++) {
        if (kForbiddenServices[i] == service16) return YES;
    }
    return NO;
}

// A plugin's command ("<plugin>#<n>", "<plugin>/<control>#set"); the user's own commands have no "#"
static BOOL IsPluginCommand(HeadsetCommand *command) {
    return [command.identifier containsString:@"#"];
}

static double MonotonicSeconds(void) {
    return BBTicksToSeconds(mach_absolute_time());
}

NSString *HeadsetFailureKindName(HeadsetFailureKind kind) {
    switch (kind) {
        case HeadsetFailureNone: return @"none";
        case HeadsetFailureNotConnected: return @"notConnected";
        case HeadsetFailureServiceMissing: return @"serviceMissing";
        case HeadsetFailureChannelRefused: return @"channelRefused";
        case HeadsetFailureChannelClosed: return @"channelClosed";
        case HeadsetFailureOpenTimeout: return @"openTimeout";
        case HeadsetFailureWriteFailed: return @"writeFailed";
        case HeadsetFailureNoReply: return @"noReply";
        case HeadsetFailureNack: return @"nack";
        case HeadsetFailureParseMismatch: return @"parseMismatch";
        case HeadsetFailureSuccessNotMet: return @"successNotMet";
        case HeadsetFailureBudgetExceeded: return @"budgetExceeded";
        case HeadsetFailurePluginInvalid: return @"pluginInvalid";
        case HeadsetFailurePermission: return @"permission";
        case HeadsetFailureBusy: return @"busy";
    }
    return @"?";
}

BOOL HeadsetFailureKindIsRetryable(HeadsetFailureKind kind) {
    switch (kind) {
        case HeadsetFailureNack:
        case HeadsetFailureParseMismatch:
        case HeadsetFailurePluginInvalid:
        case HeadsetFailurePermission:
        case HeadsetFailureNone:
            return NO;
        default:
            return YES;
    }
}

@implementation HeadsetCommandReport

+ (instancetype)reportWithOutcome:(HeadsetCommandOutcome)outcome failure:(HeadsetFailureKind)failure detail:(NSString *)detail
                             sent:(NSData *)sent reply:(NSData *)reply attempts:(NSUInteger)attempts {
    HeadsetCommandReport *report = [HeadsetCommandReport new];
    report->_outcome = outcome;
    report->_failure = failure;
    report->_detail = [detail copy] ?: @"";
    report->_sent = [sent copy];
    report->_reply = [reply copy];
    report->_attempts = attempts;
    return report;
}

+ (NSDictionary<NSString *, NSNumber *> *)outcomesOf:(NSDictionary<NSString *, HeadsetCommandReport *> *)reports {
    NSMutableDictionary<NSString *, NSNumber *> *outcomes = [NSMutableDictionary dictionary];
    for (NSString *key in reports) outcomes[key] = @(reports[key].outcome);
    return outcomes;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"%@%@%@", HeadsetCommandOutcomeName(_outcome),
            _failure != HeadsetFailureNone ? [NSString stringWithFormat:@" (%@)", HeadsetFailureKindName(_failure)] : @"",
            _detail.length ? [NSString stringWithFormat:@": %@", _detail] : @""];
}

@end

#pragma mark Bytes

static NSArray<NSString *> *IntegerTypeNames(void) {
    return @[@"u8", @"i8", @"u16le", @"u16be", @"i16le", @"i16be", @"u32le", @"u32be"];
}

static NSArray<NSString *> *ChecksumNames(void) {
    return @[@"sum8", @"xor8", @"crc8", @"crc16-xmodem", @"crc16-ccitt-false", @"crc16-modbus", @"crc32"];
}

// Bit-by-bit forms of the published definitions: short enough to check against the standard check values ("123456789")
static uint16_t CRC16MSBFirst(const uint8_t *bytes, NSUInteger length, uint16_t polynomial, uint16_t initial) {
    uint16_t crc = initial;
    for (NSUInteger i = 0; i < length; i++) {
        crc ^= (uint16_t)(bytes[i] << 8);
        for (int bit = 0; bit < 8; bit++) crc = (crc & 0x8000) ? (uint16_t)((crc << 1) ^ polynomial) : (uint16_t)(crc << 1);
    }
    return crc;
}

static uint32_t CRCReflected(const uint8_t *bytes, NSUInteger length, uint32_t reflectedPolynomial, uint32_t initial) {
    uint32_t crc = initial;
    for (NSUInteger i = 0; i < length; i++) {
        crc ^= bytes[i];
        for (int bit = 0; bit < 8; bit++) crc = (crc & 1) ? (crc >> 1) ^ reflectedPolynomial : crc >> 1;
    }
    return crc;
}

@implementation HeadsetBytes

+ (BOOL)getIntegerType:(HeadsetIntegerType *)type named:(NSString *)name {
    NSUInteger index = [name isKindOfClass:NSString.class] ? [IntegerTypeNames() indexOfObject:name] : NSNotFound;
    if (index == NSNotFound) return NO;
    if (type) *type = (HeadsetIntegerType)index;
    return YES;
}

+ (NSString *)nameOfIntegerType:(HeadsetIntegerType)type {
    NSArray<NSString *> *names = IntegerTypeNames();
    return type >= 0 && (NSUInteger)type < names.count ? names[(NSUInteger)type] : @"u8";
}

+ (NSUInteger)widthOfIntegerType:(HeadsetIntegerType)type {
    switch (type) {
        case HeadsetIntegerU8: case HeadsetIntegerI8: return 1;
        case HeadsetIntegerU16LE: case HeadsetIntegerU16BE: case HeadsetIntegerI16LE: case HeadsetIntegerI16BE: return 2;
        case HeadsetIntegerU32LE: case HeadsetIntegerU32BE: return 4;
    }
    return 1;
}

static BOOL IsSigned(HeadsetIntegerType type) {
    return type == HeadsetIntegerI8 || type == HeadsetIntegerI16LE || type == HeadsetIntegerI16BE;
}

static BOOL IsLittleEndian(HeadsetIntegerType type) {
    return type == HeadsetIntegerU16LE || type == HeadsetIntegerI16LE || type == HeadsetIntegerU32LE;
}

+ (BOOL)integerType:(HeadsetIntegerType)type holds:(int64_t)value {
    NSUInteger bits = [self widthOfIntegerType:type] * 8;
    if (IsSigned(type)) return value >= -((int64_t)1 << (bits - 1)) && value < ((int64_t)1 << (bits - 1));
    return value >= 0 && value < ((int64_t)1 << bits);
}

+ (NSData *)bytesOfInteger:(int64_t)value type:(HeadsetIntegerType)type {
    if (![self integerType:type holds:value]) return nil;
    NSUInteger width = [self widthOfIntegerType:type];
    uint64_t bits = (uint64_t)value;
    uint8_t bytes[4];
    for (NSUInteger i = 0; i < width; i++) {
        uint8_t byte = (uint8_t)(bits >> (8 * i));
        bytes[IsLittleEndian(type) ? i : width - 1 - i] = byte;
    }
    return [NSData dataWithBytes:bytes length:width];
}

+ (BOOL)getInteger:(int64_t *)value type:(HeadsetIntegerType)type from:(NSData *)data at:(NSUInteger)offset {
    NSUInteger width = [self widthOfIntegerType:type];
    if (offset > data.length || data.length - offset < width) return NO;
    const uint8_t *bytes = (const uint8_t *)data.bytes + offset;
    uint64_t bits = 0;
    for (NSUInteger i = 0; i < width; i++) {
        uint8_t byte = bytes[IsLittleEndian(type) ? i : width - 1 - i];
        bits |= (uint64_t)byte << (8 * i);
    }
    int64_t result = (int64_t)bits;
    if (IsSigned(type) && (bits >> (width * 8 - 1)) & 1) result = (int64_t)bits - ((int64_t)1 << (width * 8));
    if (value) *value = result;
    return YES;
}

+ (BOOL)getChecksum:(HeadsetChecksum *)algorithm named:(NSString *)name {
    NSUInteger index = [name isKindOfClass:NSString.class] ? [ChecksumNames() indexOfObject:name] : NSNotFound;
    if (index == NSNotFound) return NO;
    if (algorithm) *algorithm = (HeadsetChecksum)index;
    return YES;
}

+ (NSString *)nameOfChecksum:(HeadsetChecksum)algorithm {
    NSArray<NSString *> *names = ChecksumNames();
    return algorithm >= 0 && (NSUInteger)algorithm < names.count ? names[(NSUInteger)algorithm] : @"sum8";
}

+ (NSArray<NSString *> *)checksumNames {
    return ChecksumNames();
}

+ (NSUInteger)widthOfChecksum:(HeadsetChecksum)algorithm {
    switch (algorithm) {
        case HeadsetChecksumSum8: case HeadsetChecksumXor8: case HeadsetChecksumCRC8: return 1;
        case HeadsetChecksumCRC16XModem: case HeadsetChecksumCRC16CCITTFalse: case HeadsetChecksumCRC16Modbus: return 2;
        case HeadsetChecksumCRC32: return 4;
    }
    return 1;
}

+ (BOOL)checksumIsLittleEndian:(HeadsetChecksum)algorithm {
    return algorithm == HeadsetChecksumCRC16Modbus || algorithm == HeadsetChecksumCRC32;
}

+ (uint32_t)checksum:(HeadsetChecksum)algorithm of:(NSData *)data {
    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length;
    switch (algorithm) {
        case HeadsetChecksumSum8: {
            uint8_t sum = 0;
            for (NSUInteger i = 0; i < length; i++) sum = (uint8_t)(sum + bytes[i]);
            return sum;
        }
        case HeadsetChecksumXor8: {
            uint8_t x = 0;
            for (NSUInteger i = 0; i < length; i++) x ^= bytes[i];
            return x;
        }
        case HeadsetChecksumCRC8: {
            uint8_t crc = 0;
            for (NSUInteger i = 0; i < length; i++) {
                crc ^= bytes[i];
                for (int bit = 0; bit < 8; bit++) crc = (crc & 0x80) ? (uint8_t)((crc << 1) ^ 0x07) : (uint8_t)(crc << 1);
            }
            return crc;
        }
        case HeadsetChecksumCRC16XModem: return CRC16MSBFirst(bytes, length, 0x1021, 0x0000);
        case HeadsetChecksumCRC16CCITTFalse: return CRC16MSBFirst(bytes, length, 0x1021, 0xFFFF);
        case HeadsetChecksumCRC16Modbus: return CRCReflected(bytes, length, 0xA001, 0xFFFF) & 0xFFFF;
        case HeadsetChecksumCRC32: return CRCReflected(bytes, length, 0xEDB88320u, 0xFFFFFFFFu) ^ 0xFFFFFFFFu;
    }
    return 0;
}

@end

#pragma mark Frame templates

typedef NS_ENUM(NSInteger, FrameTokenKind) {
    FrameTokenByte,
    FrameTokenBody,
    FrameTokenValue,
    FrameTokenOptionBytes,
    FrameTokenLength,
    FrameTokenChecksum,
    FrameTokenSequence,
};

typedef struct {
    FrameTokenKind kind;
    uint8_t byte;
    HeadsetIntegerType lengthType;
    HeadsetChecksum checksum;
} FrameToken;

@implementation HeadsetFrameTemplate {
    NSData *_tokens;   // FrameToken values
    HeadsetLengthCovers _covers;
    NSInteger _adjust;
    NSUInteger _checksumFrom;
}

- (id)copyWithZone:(NSZone *)zone {
    return self;   // Immutable
}

static int HexDigit(unichar c);

// The words of a template into tokens; nil (with *error) when a word is not two hexadecimal digits per byte or an allowed
// placeholder
static NSData *FrameTokens(NSString *text, BOOL layout, NSString **error) {
    NSMutableData *tokens = [NSMutableData data];
    NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@" \t\n\r,"];
    for (NSString *word in [text componentsSeparatedByCharactersInSet:separators]) {
        if (!word.length) continue;
        FrameToken token = {0};
        if ([word hasPrefix:@"{"]) {
            if (![word hasSuffix:@"}"] || word.length < 3) {
                if (error) *error = [NSString stringWithFormat:@"\"%@\" is not a placeholder like {value}", word];
                return nil;
            }
            NSString *inner = [word substringWithRange:NSMakeRange(1, word.length - 2)];
            if (layout && [inner isEqualToString:@"body"]) token.kind = FrameTokenBody;
            else if (!layout && [inner isEqualToString:@"value"]) token.kind = FrameTokenValue;
            else if (!layout && [inner isEqualToString:@"bytes"]) token.kind = FrameTokenOptionBytes;
            else if ([inner isEqualToString:@"seq:u8"]) token.kind = FrameTokenSequence;
            else if (layout && [inner hasPrefix:@"len:"]) {
                HeadsetIntegerType type;
                if (![HeadsetBytes getIntegerType:&type named:[inner substringFromIndex:4]] || IsSigned(type)) {
                    if (error) *error = [NSString stringWithFormat:@"\"%@\": a length is u8, u16le, u16be, u32le or u32be", word];
                    return nil;
                }
                token.kind = FrameTokenLength;
                token.lengthType = type;
            } else if (layout && [inner hasPrefix:@"crc:"]) {
                HeadsetChecksum algorithm;
                if (![HeadsetBytes getChecksum:&algorithm named:[inner substringFromIndex:4]]) {
                    if (error) *error = [NSString stringWithFormat:@"\"%@\": the checksum is not one of %@", word, [ChecksumNames() componentsJoinedByString:@", "]];
                    return nil;
                }
                token.kind = FrameTokenChecksum;
                token.checksum = algorithm;
            } else {
                if (error) *error = [NSString stringWithFormat:@"\"%@\" is not a placeholder a %@ may have", word, layout ? @"frame layout" : @"body"];
                return nil;
            }
            [tokens appendBytes:&token length:sizeof(token)];
            continue;
        }
        NSString *digits = [word hasPrefix:@"0x"] || [word hasPrefix:@"0X"] ? [word substringFromIndex:2] : word;
        if (!digits.length || digits.length % 2) {
            if (error) *error = [NSString stringWithFormat:@"\"%@\" is not hexadecimal bytes", word];
            return nil;
        }
        for (NSUInteger i = 0; i < digits.length; i += 2) {
            int high = HexDigit([digits characterAtIndex:i]), low = HexDigit([digits characterAtIndex:i + 1]);
            if (high < 0 || low < 0) {
                if (error) *error = [NSString stringWithFormat:@"\"%@\" is not hexadecimal bytes", word];
                return nil;
            }
            token.kind = FrameTokenByte;
            token.byte = (uint8_t)(high << 4 | low);
            [tokens appendBytes:&token length:sizeof(token)];
        }
    }
    return tokens;
}

- (instancetype)initWithName:(NSString *)name layout:(BOOL)layout tokens:(NSData *)tokens text:(NSString *)text {
    if ((self = [super init])) {
        _name = [name copy];
        _isLayout = layout;
        _tokens = tokens;
        _text = [text copy];
        const FrameToken *list = tokens.bytes;
        for (NSUInteger i = 0; i < tokens.length / sizeof(FrameToken); i++) {
            if (list[i].kind != FrameTokenByte) _placeholderCount++;
            if (list[i].kind == FrameTokenSequence) _usesSequence = YES;
            if (list[i].kind == FrameTokenValue) _usesValue = YES;
            if (list[i].kind == FrameTokenOptionBytes) _usesOptionBytes = YES;
        }
    }
    return self;
}

static NSString *NormalizedText(NSData *tokens) {
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    const FrameToken *list = tokens.bytes;
    for (NSUInteger i = 0; i < tokens.length / sizeof(FrameToken); i++) {
        switch (list[i].kind) {
            case FrameTokenByte: [words addObject:[NSString stringWithFormat:@"%02X", list[i].byte]]; break;
            case FrameTokenBody: [words addObject:@"{body}"]; break;
            case FrameTokenValue: [words addObject:@"{value}"]; break;
            case FrameTokenOptionBytes: [words addObject:@"{bytes}"]; break;
            case FrameTokenSequence: [words addObject:@"{seq:u8}"]; break;
            case FrameTokenLength: [words addObject:[NSString stringWithFormat:@"{len:%@}", [HeadsetBytes nameOfIntegerType:list[i].lengthType]]]; break;
            case FrameTokenChecksum: [words addObject:[NSString stringWithFormat:@"{crc:%@}", [HeadsetBytes nameOfChecksum:list[i].checksum]]]; break;
        }
    }
    return [words componentsJoinedByString:@" "];
}

static BOOL IsJSONNumber(id value) {
    return [value isKindOfClass:NSNumber.class] && value != (id)kCFBooleanTrue && value != (id)kCFBooleanFalse;
}

+ (instancetype)layoutNamed:(NSString *)name fromJSON:(id)value error:(NSString **)error {
    NSString *where = [NSString stringWithFormat:@"frame \"%@\"", name];
    if (![value isKindOfClass:NSDictionary.class]) {
        if (error) *error = [NSString stringWithFormat:@"%@ is not an object", where];
        return nil;
    }
    id layout = value[@"layout"];
    NSString *text = nil;
    if ([layout isKindOfClass:NSString.class]) {
        text = layout;
    } else if ([layout isKindOfClass:NSArray.class]) {
        for (id word in layout) {
            if (![word isKindOfClass:NSString.class]) {
                if (error) *error = [NSString stringWithFormat:@"%@: \"layout\" has an entry that is not text", where];
                return nil;
            }
        }
        text = [layout componentsJoinedByString:@" "];
    }
    if (!text.length) {
        if (error) *error = [NSString stringWithFormat:@"%@: no \"layout\"", where];
        return nil;
    }
    NSString *problem = nil;
    NSData *tokens = FrameTokens(text, YES, &problem);
    if (!tokens) {
        if (error) *error = [NSString stringWithFormat:@"%@: %@", where, problem];
        return nil;
    }
    NSUInteger bodies = 0, lengths = 0, checksums = 0, placeholders = 0;
    const FrameToken *list = tokens.bytes;
    for (NSUInteger i = 0; i < tokens.length / sizeof(FrameToken); i++) {
        if (list[i].kind != FrameTokenByte) placeholders++;
        if (list[i].kind == FrameTokenBody) bodies++;
        if (list[i].kind == FrameTokenLength) lengths++;
        if (list[i].kind == FrameTokenChecksum) checksums++;
    }
    if (bodies != 1 || lengths > 1 || checksums > 1 || placeholders > HeadsetFrameMaxPlaceholders) {
        if (error) *error = [NSString stringWithFormat:@"%@: a layout has {body} once, {len:…} and {crc:…} at most once each, and at most %lu placeholders",
                             where, (unsigned long)HeadsetFrameMaxPlaceholders];
        return nil;
    }
    HeadsetFrameTemplate *template = [[HeadsetFrameTemplate alloc] initWithName:name layout:YES tokens:tokens text:NormalizedText(tokens)];
    id len = value[@"len"], crc = value[@"crc"];
    if (len) {
        id covers = [len isKindOfClass:NSDictionary.class] ? len[@"covers"] : nil;
        id adjust = [len isKindOfClass:NSDictionary.class] ? len[@"adjust"] : nil;
        NSUInteger index = covers ? ([covers isKindOfClass:NSString.class] ? [@[@"rest", @"body", @"all"] indexOfObject:covers] : NSNotFound) : 0;
        if (![len isKindOfClass:NSDictionary.class] || !lengths || index == NSNotFound ||
            (adjust && !(IsJSONNumber(adjust) && [adjust doubleValue] == floor([adjust doubleValue]) && fabs([adjust doubleValue]) <= 255))) {
            if (error) *error = [NSString stringWithFormat:@"%@: \"len\" goes with a {len:…} and has \"covers\" (\"rest\", \"body\" or \"all\") and a whole \"adjust\" from -255 to 255", where];
            return nil;
        }
        template->_covers = (HeadsetLengthCovers)index;
        template->_adjust = [adjust integerValue];
    }
    if (crc) {
        id from = [crc isKindOfClass:NSDictionary.class] ? crc[@"from"] : nil;
        if (![crc isKindOfClass:NSDictionary.class] || !checksums ||
            (from && !(IsJSONNumber(from) && [from doubleValue] == floor([from doubleValue]) && [from doubleValue] >= 0 && [from doubleValue] <= HeadsetCommandMaxPayloadBytes))) {
            if (error) *error = [NSString stringWithFormat:@"%@: \"crc\" goes with a {crc:…} and has a \"from\" byte position of 0 or more", where];
            return nil;
        }
        template->_checksumFrom = (NSUInteger)[from integerValue];
    }
    return template;
}

+ (instancetype)bodyFromText:(NSString *)text error:(NSString **)error {
    NSString *problem = nil;
    NSData *tokens = [text isKindOfClass:NSString.class] ? FrameTokens(text, NO, &problem) : nil;
    if (!tokens || !tokens.length) {
        if (error) *error = problem ?: @"is not hexadecimal bytes with placeholders";
        return nil;
    }
    HeadsetFrameTemplate *template = [[HeadsetFrameTemplate alloc] initWithName:@"" layout:NO tokens:tokens text:NormalizedText(tokens)];
    if (template.placeholderCount > HeadsetFrameMaxPlaceholders) {
        if (error) *error = [NSString stringWithFormat:@"has more than %lu placeholders", (unsigned long)HeadsetFrameMaxPlaceholders];
        return nil;
    }
    return template;
}

- (NSData *)bytesWithBody:(NSData *)body value:(NSData *)value optionBytes:(NSData *)optionBytes sequence:(uint8_t)sequence error:(NSString **)error {
    NSMutableData *frame = [NSMutableData data];
    const FrameToken *list = _tokens.bytes;
    NSUInteger count = _tokens.length / sizeof(FrameToken);
    NSUInteger lengthAt = NSNotFound, checksumAt = NSNotFound;
    FrameToken lengthToken = {0}, checksumToken = {0};
    for (NSUInteger i = 0; i < count; i++) {
        FrameToken token = list[i];
        switch (token.kind) {
            case FrameTokenByte: [frame appendBytes:&token.byte length:1]; break;
            case FrameTokenSequence: [frame appendBytes:&sequence length:1]; break;
            case FrameTokenBody:
            case FrameTokenValue:
            case FrameTokenOptionBytes: {
                NSData *part = token.kind == FrameTokenBody ? body : token.kind == FrameTokenValue ? value : optionBytes;
                if (!part.length) {
                    if (error) *error = [NSString stringWithFormat:@"nothing to put in %@", token.kind == FrameTokenBody ? @"{body}" : token.kind == FrameTokenValue ? @"{value}" : @"{bytes}"];
                    return nil;
                }
                [frame appendData:part];
                break;
            }
            case FrameTokenLength: {
                lengthAt = frame.length;
                lengthToken = token;
                frame.length += [HeadsetBytes widthOfIntegerType:token.lengthType];
                break;
            }
            case FrameTokenChecksum: {
                checksumAt = frame.length;
                checksumToken = token;
                frame.length += [HeadsetBytes widthOfChecksum:token.checksum];
                break;
            }
        }
    }
    if (frame.length > HeadsetCommandMaxPayloadBytes) {
        if (error) *error = [NSString stringWithFormat:@"the frame would be %lu bytes, more than %lu", (unsigned long)frame.length, (unsigned long)HeadsetCommandMaxPayloadBytes];
        return nil;
    }
    if (lengthAt != NSNotFound) {
        NSUInteger lengthWidth = [HeadsetBytes widthOfIntegerType:lengthToken.lengthType];
        NSUInteger checksumWidth = checksumAt != NSNotFound ? [HeadsetBytes widthOfChecksum:checksumToken.checksum] : 0;
        NSInteger covered = 0;
        switch (_covers) {
            case HeadsetLengthCoversRest: {
                NSUInteger end = checksumAt != NSNotFound && checksumAt > lengthAt ? checksumAt : frame.length;
                covered = (NSInteger)end - (NSInteger)(lengthAt + lengthWidth);
                break;
            }
            case HeadsetLengthCoversBody: covered = (NSInteger)body.length; break;
            case HeadsetLengthCoversAll: covered = (NSInteger)(frame.length - checksumWidth); break;
        }
        NSData *lengthBytes = [HeadsetBytes bytesOfInteger:covered + _adjust type:lengthToken.lengthType];
        if (!lengthBytes) {
            if (error) *error = [NSString stringWithFormat:@"the length %ld does not fit %@", (long)(covered + _adjust), [HeadsetBytes nameOfIntegerType:lengthToken.lengthType]];
            return nil;
        }
        [frame replaceBytesInRange:NSMakeRange(lengthAt, lengthWidth) withBytes:lengthBytes.bytes];
    }
    if (checksumAt != NSNotFound) {
        if (_checksumFrom > checksumAt) {
            if (error) *error = [NSString stringWithFormat:@"the checksum starts at byte %lu, after its own place (%lu)", (unsigned long)_checksumFrom, (unsigned long)checksumAt];
            return nil;
        }
        uint32_t sum = [HeadsetBytes checksum:checksumToken.checksum of:[frame subdataWithRange:NSMakeRange(_checksumFrom, checksumAt - _checksumFrom)]];
        NSUInteger width = [HeadsetBytes widthOfChecksum:checksumToken.checksum];
        BOOL little = [HeadsetBytes checksumIsLittleEndian:checksumToken.checksum];
        uint8_t bytes[4];
        for (NSUInteger i = 0; i < width; i++) bytes[little ? i : width - 1 - i] = (uint8_t)(sum >> (8 * i));
        [frame replaceBytesInRange:NSMakeRange(checksumAt, width) withBytes:bytes];
    }
    if (!frame.length) {
        if (error) *error = @"the frame is empty";
        return nil;
    }
    return frame;
}

@end

@implementation HeadsetFrameRecipe

- (instancetype)initWithLayout:(HeadsetFrameTemplate *)layout body:(HeadsetFrameTemplate *)body value:(NSData *)value optionBytes:(NSData *)optionBytes {
    if ((self = [super init])) {
        _layout = layout;
        _body = body;
        _value = [value copy];
        _optionBytes = [optionBytes copy];
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    return self;   // Immutable
}

- (BOOL)usesSequence {
    return _layout.usesSequence || _body.usesSequence;
}

- (NSData *)bytesWithSequence:(uint8_t)sequence error:(NSString **)error {
    NSData *body = [_body bytesWithBody:nil value:_value optionBytes:_optionBytes sequence:sequence error:error];
    if (!body || !_layout) return body;
    return [_layout bytesWithBody:body value:nil optionBytes:nil sequence:sequence error:error];
}

@end

@implementation HeadsetRateLimiter {
    double _rate;
    double _burst;
    double _tokens;
    double _at;
    BOOL _started;
}

- (instancetype)initWithRate:(double)rate burst:(NSUInteger)burst {
    if ((self = [super init])) {
        _rate = MAX(rate, 0.001);
        _burst = MAX(burst, 1);
        _tokens = _burst;
    }
    return self;
}

- (void)refillAt:(double)now {
    if (!_started) {
        _started = YES;
        _at = now;
        return;
    }
    if (now > _at) {
        _tokens = MIN(_burst, _tokens + (now - _at) * _rate);
        _at = now;
    }
}

// A token that is there but for rounding (0.1 s × 10 a second) counts as there
static const double kTokenSlack = 1e-9;

- (BOOL)takeAt:(double)now {
    [self refillAt:now];
    if (_tokens < 1 - kTokenSlack) return NO;
    _tokens = MAX(0, _tokens - 1);
    return YES;
}

- (double)waitAt:(double)now {
    [self refillAt:now];
    return _tokens >= 1 - kTokenSlack ? 0 : (1 - _tokens) / _rate;
}

@end

NSString *HeadsetCommandOutcomeName(HeadsetCommandOutcome outcome) {
    switch (outcome) {
        case HeadsetCommandOutcomeNotRun: return @"not run";
        case HeadsetCommandOutcomeSent: return @"sent";
        case HeadsetCommandOutcomeOK: return @"ok";
        case HeadsetCommandOutcomeFailed: return @"failed";
    }
    return @"?";
}

@implementation HeadsetState

- (instancetype)init {
    if ((self = [super init])) _offeredCodecs = @[];
    return self;
}

@end

// A string with JSON escaping and its quotes
static NSString *Quoted(NSString *text) {
    // A one-element array gives the string with JSON escaping; strip the brackets
    NSData *data = [NSJSONSerialization dataWithJSONObject:@[text ?: @""] options:NSJSONWritingWithoutEscapingSlashes error:NULL];
    NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return [json substringWithRange:NSMakeRange(1, json.length - 2)];
}

// "aptX HD", "aptx-hd" and "APTXHD" are one codec
static NSString *CodecKey(NSString *name) {
    NSMutableString *key = [NSMutableString string];
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        if (c == ' ' || c == '-' || c == '_') continue;
        [key appendFormat:@"%C", c];
    }
    return key.lowercaseString;
}

@implementation HeadsetCondition

- (id)copyWithZone:(NSZone *)zone {
    HeadsetCondition *copy = [HeadsetCondition new];
    copy.codecOffered = _codecOffered;
    copy.codecNotOffered = _codecNotOffered;
    copy.codecInUse = _codecInUse;
    copy.codecNotInUse = _codecNotInUse;
    copy.connection = _connection;
    return copy;
}

- (BOOL)holdsIn:(HeadsetState *)state {
    BOOL (^offered)(NSString *) = ^BOOL(NSString *codec) {
        for (NSString *name in state.offeredCodecs) {
            if ([CodecKey(name) isEqualToString:CodecKey(codec)]) return YES;
        }
        return NO;
    };
    BOOL (^inUse)(NSString *) = ^BOOL(NSString *codec) {
        return state.codecInUse && [CodecKey(state.codecInUse) isEqualToString:CodecKey(codec)];
    };
    if (_codecOffered && !offered(_codecOffered)) return NO;
    if (_codecNotOffered && offered(_codecNotOffered)) return NO;
    if (_codecInUse && !inUse(_codecInUse)) return NO;
    if (_codecNotInUse && inUse(_codecNotInUse)) return NO;
    if (_connection && [_connection isEqualToString:@"blueBloom"] != state.throughBlueBloom) return NO;
    return YES;
}

- (NSArray<NSArray<NSString *> *> *)parts {
    NSMutableArray *parts = [NSMutableArray array];
    if (_codecOffered) [parts addObject:@[@"codecOffered", _codecOffered]];
    if (_codecNotOffered) [parts addObject:@[@"codecNotOffered", _codecNotOffered]];
    if (_codecInUse) [parts addObject:@[@"codecInUse", _codecInUse]];
    if (_codecNotInUse) [parts addObject:@[@"codecNotInUse", _codecNotInUse]];
    if (_connection) [parts addObject:@[@"connection", _connection]];
    return parts;
}

- (NSString *)summary {
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    for (NSArray<NSString *> *part in [self parts]) [texts addObject:[NSString stringWithFormat:@"\"%@\": %@", part[0], Quoted(part[1])]];
    return [NSString stringWithFormat:@"{ %@ }", [texts componentsJoinedByString:@", "]];
}

@end

static int HexValue(unichar c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int HexDigit(unichar c) {
    return HexValue(c);
}

// An expect pattern as values: 0–255 a byte, kAnyByte, kAnyRun. nil when malformed, empty, or longer than a payload may be
static const uint16_t kAnyByte = 0x100;
static const uint16_t kAnyRun = 0x200;

static NSData *PatternTokens(NSString *pattern) {
    NSMutableData *tokens = [NSMutableData data];
    NSUInteger bytes = 0;
    NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@" \t\n\r,"];
    for (NSString *word in [pattern componentsSeparatedByCharactersInSet:separators]) {
        if (!word.length) continue;
        uint16_t token;
        if ([word isEqualToString:@"*"]) {
            token = kAnyRun;
        } else if ([word isEqualToString:@"??"]) {
            token = kAnyByte;
            bytes++;
        } else if (word.length == 2 && HexValue([word characterAtIndex:0]) >= 0 && HexValue([word characterAtIndex:1]) >= 0) {
            token = (uint16_t)(HexValue([word characterAtIndex:0]) << 4 | HexValue([word characterAtIndex:1]));
            bytes++;
        } else {
            return nil;
        }
        [tokens appendBytes:&token length:sizeof(token)];
    }
    return bytes && bytes <= HeadsetCommandMaxPayloadBytes ? tokens : nil;
}

@implementation HeadsetCommandStep

- (id)copyWithZone:(NSZone *)zone {
    HeadsetCommandStep *copy = [HeadsetCommandStep new];
    copy.kind = _kind;
    copy.payload = _payload;
    copy.seconds = _seconds;
    copy.pattern = _pattern;
    copy.continueOnFail = _continueOnFail;
    copy.nackPattern = _nackPattern;
    copy.recipe = _recipe;
    return copy;
}

+ (instancetype)sendStepWithRecipe:(HeadsetFrameRecipe *)recipe error:(NSString **)error {
    NSData *payload = [recipe bytesWithSequence:0 error:error];
    if (!payload) return nil;
    HeadsetCommandStep *step = [self sendStep:payload];
    step.recipe = recipe;
    return step;
}

+ (instancetype)sendStep:(NSData *)payload {
    HeadsetCommandStep *step = [HeadsetCommandStep new];
    step.kind = HeadsetStepSend;
    step.payload = payload;
    return step;
}

+ (instancetype)waitStep:(double)seconds {
    HeadsetCommandStep *step = [HeadsetCommandStep new];
    step.kind = HeadsetStepWait;
    step.seconds = seconds;
    return step;
}

+ (instancetype)expectStep:(NSString *)pattern timeout:(double)seconds continueOnFail:(BOOL)continueOnFail {
    if (!PatternTokens(pattern)) return nil;
    HeadsetCommandStep *step = [HeadsetCommandStep new];
    step.kind = HeadsetStepExpect;
    step.pattern = pattern;
    step.seconds = seconds;
    step.continueOnFail = continueOnFail;
    return step;
}

// The pattern anywhere in the data: a wildcard match of "* pattern *" against all of it, with the usual single point to
// fall back to (the last "*"), so the work stays within pattern length × data length
+ (BOOL)pattern:(NSString *)pattern matches:(NSData *)data {
    NSData *tokenData = PatternTokens(pattern);
    if (!tokenData) return NO;
    NSMutableData *whole = [NSMutableData data];
    [whole appendBytes:&kAnyRun length:sizeof(kAnyRun)];
    [whole appendData:tokenData];
    [whole appendBytes:&kAnyRun length:sizeof(kAnyRun)];
    const uint16_t *tokens = whole.bytes;
    NSUInteger tokenCount = whole.length / sizeof(uint16_t);
    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length;
    NSUInteger t = 0, b = 0, starToken = NSNotFound, starByte = 0;
    while (b < length) {
        if (t < tokenCount && tokens[t] == kAnyRun) {
            starToken = t++;
            starByte = b;
        } else if (t < tokenCount && (tokens[t] == kAnyByte || tokens[t] == bytes[b])) {
            t++;
            b++;
        } else if (starToken != NSNotFound) {
            t = starToken + 1;
            b = ++starByte;
        } else {
            return NO;
        }
    }
    while (t < tokenCount && tokens[t] == kAnyRun) t++;
    return t == tokenCount;
}

// The pattern against a prefix of data from start (as if it ended in "*"); *end gets where its last fixed byte or "??" ends
static BOOL PatternMatchesAt(const uint16_t *tokens, NSUInteger count, const uint8_t *bytes, NSUInteger length, NSUInteger start, NSUInteger *end) {
    NSUInteger t = 0, b = start, starToken = NSNotFound, starByte = 0;
    while (YES) {
        if (t == count) {
            *end = b;
            return YES;
        }
        if (tokens[t] == kAnyRun) {
            starToken = t++;
            starByte = b;
        } else if (b < length && (tokens[t] == kAnyByte || tokens[t] == bytes[b])) {
            t++;
            b++;
        } else if (starToken != NSNotFound && starByte < length) {
            t = starToken + 1;
            b = ++starByte;
        } else {
            return NO;
        }
    }
}

+ (NSRange)rangeOfPattern:(NSString *)pattern in:(NSData *)data {
    NSData *tokenData = PatternTokens(pattern);
    if (!tokenData) return NSMakeRange(NSNotFound, 0);
    const uint16_t *tokens = tokenData.bytes;
    NSUInteger count = tokenData.length / sizeof(uint16_t);
    // A leading "*" adds nothing to where the match starts
    while (count && tokens[0] == kAnyRun) {
        tokens++;
        count--;
    }
    const uint8_t *bytes = data.bytes;
    for (NSUInteger start = 0; start < data.length; start++) {
        if (tokens[0] < 0x100 && tokens[0] != bytes[start]) continue;
        NSUInteger end = start;
        if (PatternMatchesAt(tokens, count, bytes, data.length, start, &end)) return NSMakeRange(start, end - start);
    }
    return NSMakeRange(NSNotFound, 0);
}

@end

@implementation HeadsetCommand

- (instancetype)init {
    if ((self = [super init])) {
        _identifier = @"";
        _name = @"";
        _icon = @"";
        _group = @"";
        _provides = @"";
        _steps = @[];
        _retryInterval = kDefaultRetryInterval;
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    HeadsetCommand *copy = [HeadsetCommand new];
    copy.identifier = _identifier;
    copy.name = _name;
    copy.icon = _icon;
    copy.group = _group;
    copy.trigger = _trigger;
    copy.channel = _channel;
    copy.serviceUUID = _serviceUUID;
    copy.steps = [[NSArray alloc] initWithArray:_steps copyItems:YES];
    copy.afterwards = _afterwards;
    copy.condition = _condition;
    copy.success = _success;
    copy.retries = _retries;
    copy.retryInterval = _retryInterval;
    copy.provides = _provides;
    copy.importance = _importance;
    copy.retryBackoff = _retryBackoff;
    copy.order = _order;
    copy.delay = _delay;
    copy.controlIdentifier = _controlIdentifier;
    copy.controlValue = _controlValue;
    return copy;
}

- (double)retryDelayBefore:(NSUInteger)attempt jitter:(double)jitter {
    if (_retryBackoff <= 0) return _retryInterval;
    double delay = _retryInterval * pow(_retryBackoff, (double)(attempt > 0 ? attempt - 1 : 0));
    delay *= 1 + 0.2 * MAX(-1, MIN(1, jitter));
    return MAX(0, MIN(delay, HeadsetCommandMaxRetryDelaySeconds));
}

- (BOOL)needsFormat3 {
    if (_trigger == HeadsetCommandTriggerLinkReady || _trigger == HeadsetCommandTriggerReconnected) return YES;
    if (_importance != HeadsetCommandImportanceOptional || _retryBackoff > 0 || _order != 0 || _delay > 0) return YES;
    for (HeadsetCommandStep *step in _steps) {
        if (step.nackPattern.length) return YES;
    }
    return NO;
}

- (BOOL)sameActionAs:(HeadsetCommand *)other {
    if (_channel != other.channel || ![(_serviceUUID ?: @"") isEqualToString:other.serviceUUID ?: @""] || _steps.count != other.steps.count) return NO;
    for (NSUInteger i = 0; i < _steps.count; i++) {
        HeadsetCommandStep *a = _steps[i], *b = other.steps[i];
        if (a.kind != b.kind || a.seconds != b.seconds || a.continueOnFail != b.continueOnFail) return NO;
        if (![(a.nackPattern ?: @"") isEqualToString:b.nackPattern ?: @""] || (a.recipe.usesSequence != b.recipe.usesSequence)) return NO;
        if (![(a.payload ?: NSData.data) isEqualToData:b.payload ?: NSData.data] || ![(a.pattern ?: @"") isEqualToString:b.pattern ?: @""]) return NO;
    }
    return YES;
}

+ (instancetype)commandWithPayload:(NSData *)payload channel:(uint8_t)channel wait:(double)seconds {
    HeadsetCommand *command = [HeadsetCommand new];
    command.channel = channel;
    command.steps = @[[HeadsetCommandStep sendStep:payload], [HeadsetCommandStep waitStep:MAX(0, MIN(seconds, HeadsetCommandMaxWaitSeconds))]];
    return command;
}

- (NSData *)firstPayload {
    for (HeadsetCommandStep *step in _steps) {
        if (step.kind == HeadsetStepSend) return step.payload;
    }
    return nil;
}

- (double)runSeconds {
    double seconds = 0;
    for (HeadsetCommandStep *step in _steps) {
        if (step.kind != HeadsetStepSend) seconds += MAX(0, step.seconds);
    }
    return seconds;
}

- (double)longestSeconds {
    double waits = 0;
    for (NSUInteger retry = 1; retry <= _retries; retry++) waits += [self retryDelayBefore:retry jitter:1];
    return self.runSeconds * (_retries + 1) + waits;
}

+ (NSData *)dataFromHex:(NSString *)hex {
    NSMutableData *data = [NSMutableData data];
    NSUInteger length = hex.length;
    NSUInteger i = 0;
    while (i < length) {
        unichar c = [hex characterAtIndex:i];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == ',' || c == ':' || c == '-') {
            i++;
            continue;
        }
        // "0x" only where a byte starts, so "0x5A" is one byte and "00 x" is not accepted
        if (c == '0' && i + 1 < length && ([hex characterAtIndex:i + 1] == 'x' || [hex characterAtIndex:i + 1] == 'X')) {
            i += 2;
            if (i >= length || HexValue([hex characterAtIndex:i]) < 0) return nil;
            continue;
        }
        int high = HexValue(c);
        int low = i + 1 < length ? HexValue([hex characterAtIndex:i + 1]) : -1;
        if (high < 0 || low < 0) return nil;
        uint8_t byte = (uint8_t)(high << 4 | low);
        [data appendBytes:&byte length:1];
        i += 2;
    }
    return data.length && data.length <= HeadsetCommandMaxPayloadBytes ? data : nil;
}

+ (NSString *)hexFromData:(NSData *)data {
    return BBHex(data.bytes, data.length);
}

+ (instancetype)commandFromSpec:(NSString *)spec {
    NSRange colon = [spec rangeOfString:@":"];
    if (colon.location == NSNotFound) return nil;
    NSString *target = [spec substringToIndex:colon.location].lowercaseString;
    NSData *payload = [self dataFromHex:[spec substringFromIndex:colon.location + 1]];
    if (!payload) return nil;
    uint8_t number = 0;
    if (![target isEqualToString:@"spp"]) {
        NSInteger channel = target.integerValue;
        if (channel < 1 || channel > 30 || ![@(channel).stringValue isEqualToString:target]) return nil;
        number = (uint8_t)channel;
    }
    HeadsetCommand *command = [HeadsetCommand commandWithPayload:payload channel:number wait:HeadsetCommandDefaultWaitSeconds];
    command.name = spec;
    command.identifier = spec;
    return command;
}

- (NSString *)target {
    if (_channel) return [NSString stringWithFormat:@"RFCOMM channel %u", _channel];
    if (_serviceUUID.length) return [NSString stringWithFormat:@"service %@", _serviceUUID];
    return @"the Serial Port service";
}

static NSArray<NSString *> *TriggerNames(void) {
    return @[@"button", @"beforeCodecSelection", @"codecSelected", @"streamStart", @"streamPause", @"beforeDisconnect", @"systemConnected",
             @"appEnabled", @"appDisabling", @"appQuitting", @"wake", @"linkReady", @"reconnected"];
}

+ (NSString *)nameOfTrigger:(HeadsetCommandTrigger)trigger {
    NSArray<NSString *> *names = TriggerNames();
    return trigger >= 0 && (NSUInteger)trigger < names.count ? names[(NSUInteger)trigger] : @"button";
}

+ (BOOL)getTrigger:(HeadsetCommandTrigger *)trigger named:(NSString *)name {
    NSUInteger index = [TriggerNames() indexOfObject:name];
    if (index == NSNotFound) return NO;
    if (trigger) *trigger = (HeadsetCommandTrigger)index;
    return YES;
}

@end

@implementation HeadsetCommandPlan

- (instancetype)init {
    if ((self = [super init])) _commands = @[];
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    HeadsetCommandPlan *copy = [HeadsetCommandPlan new];
    copy.commands = [[NSArray alloc] initWithArray:_commands copyItems:YES];
    return copy;
}

- (NSArray<HeadsetCommand *> *)commandsForTrigger:(HeadsetCommandTrigger)trigger {
    NSMutableArray<HeadsetCommand *> *matching = [NSMutableArray array];
    for (HeadsetCommand *command in _commands) {
        if (command.trigger == trigger) [matching addObject:command];
    }
    return matching;
}

@end

#pragma mark Controls

@implementation HeadsetControlOption
@end

@implementation HeadsetValueEncoding

- (instancetype)init {
    if ((self = [super init])) {
        _scale = 1;
        _map = @{};
    }
    return self;
}

+ (NSString *)keyForValue:(double)value {
    if (value == floor(value) && fabs(value) < 1e15) return [NSString stringWithFormat:@"%lld", (long long)value];
    return [NSString stringWithFormat:@"%g", value];
}

- (NSData *)bytesForValue:(double)value {
    NSData *mapped = _map[[HeadsetValueEncoding keyForValue:value]];
    if (mapped) return mapped;
    double raw = round(value * _scale + _offset);
    if (!isfinite(raw) || fabs(raw) > 4294967296.0) return nil;
    return [HeadsetBytes bytesOfInteger:(int64_t)raw type:_type];
}

@end

@implementation HeadsetValueField

- (instancetype)init {
    if ((self = [super init])) {
        _scale = 1;
        _map = @{};
    }
    return self;
}

- (NSRange)byteRangeInData:(NSData *)data matchStart:(NSUInteger)start {
    NSUInteger width = [HeadsetBytes widthOfIntegerType:_type];
    NSInteger position = _offset >= 0 ? (NSInteger)start + _offset : (NSInteger)data.length + _offset;
    if (position < 0 || (NSUInteger)position + width > data.length) return NSMakeRange(NSNotFound, 0);
    return NSMakeRange((NSUInteger)position, width);
}

- (BOOL)getRaw:(int64_t *)raw from:(NSData *)data matchStart:(NSUInteger)start error:(NSString **)error {
    NSInteger position = _offset >= 0 ? (NSInteger)start + _offset : (NSInteger)data.length + _offset;
    int64_t value = 0;
    if (position < 0 || ![HeadsetBytes getInteger:&value type:_type from:data at:(NSUInteger)position]) {
        if (error) *error = [NSString stringWithFormat:@"the answer has no %@ at %ld (%lu bytes)", [HeadsetBytes nameOfIntegerType:_type], (long)_offset,
                             (unsigned long)data.length];
        return NO;
    }
    if (_mask || _shift) {
        NSUInteger bits = [HeadsetBytes widthOfIntegerType:_type] * 8;
        uint64_t unsignedValue = (uint64_t)value & (bits == 64 ? UINT64_MAX : (((uint64_t)1 << bits) - 1));
        if (_mask) unsignedValue &= _mask;
        unsignedValue >>= MIN(_shift, 31);
        value = (int64_t)unsignedValue;
    }
    if (raw) *raw = value;
    return YES;
}

@end

@implementation HeadsetControlRequest

- (instancetype)init {
    if ((self = [super init])) _timeout = 1;
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    return self;   // Not changed once read
}

@end

@interface HeadsetControl ()
@property (nonatomic, readwrite, copy) NSArray<NSString *> *refreshControls;
@end

@implementation HeadsetControl

- (instancetype)init {
    if ((self = [super init])) {
        _pluginIdentifier = @"";
        _identifier = @"";
        _name = @"";
        _icon = @"";
        _provides = @"";
        _confirm = @"";
        _options = @[];
        _step = 1;
        _unit = @"";
        _actionSteps = @[];
        _refreshControls = @[];
        _sync = HeadsetControlSyncWriteOnly;
        _onConnect = HeadsetControlOnConnectNothing;
    }
    return self;
}

- (NSString *)key {
    return [NSString stringWithFormat:@"%@/%@", _pluginIdentifier, _identifier];
}

- (BOOL)hasState {
    return _kind != HeadsetControlKindAction;
}

- (BOOL)isNumeric {
    return _kind == HeadsetControlKindSlider || _kind == HeadsetControlKindStepper;
}

- (BOOL)canQuery {
    return _query != nil && _query.replyPattern.length && _query.field;
}

+ (NSString *)nameOfKind:(HeadsetControlKind)kind {
    NSArray<NSString *> *names = @[@"toggle", @"choice", @"slider", @"stepper", @"action"];
    return kind >= 0 && (NSUInteger)kind < names.count ? names[(NSUInteger)kind] : @"action";
}

- (HeadsetControlOption *)optionWithValue:(NSString *)value {
    for (HeadsetControlOption *option in _options) {
        if ([option.value isEqualToString:value]) return option;
    }
    return nil;
}

- (id)normalizedValue:(id)value {
    if (self.isNumeric) {
        double number;
        if (IsJSONNumber(value)) {
            number = [value doubleValue];
        } else if ([value isKindOfClass:NSString.class]) {
            NSScanner *scanner = [NSScanner scannerWithString:value];
            if (![scanner scanDouble:&number] || !scanner.isAtEnd) return nil;
        } else {
            return nil;
        }
        if (!isfinite(number)) return nil;
        number = MAX(_minimum, MIN(_maximum, number));
        double positions = round((number - _minimum) / _step);
        number = MIN(_maximum, _minimum + positions * _step);
        // Away from the noise of binary fractions (0.1 × 3)
        number = round(number * 1e9) / 1e9;
        return @(number);
    }
    if (_kind == HeadsetControlKindToggle && (value == (id)kCFBooleanTrue || value == (id)kCFBooleanFalse)) {
        value = [value boolValue] ? @"on" : @"off";
    }
    if (![value isKindOfClass:NSString.class] || ![self optionWithValue:value]) return nil;
    return [value copy];
}

- (NSString *)describeValue:(id)value {
    if (self.isNumeric && [value isKindOfClass:NSNumber.class]) {
        NSString *number = [HeadsetValueEncoding keyForValue:[value doubleValue]];
        return _unit.length ? [NSString stringWithFormat:@"%@ %@", number, _unit] : number;
    }
    HeadsetControlOption *option = [value isKindOfClass:NSString.class] ? [self optionWithValue:value] : nil;
    return option ? option.label : [NSString stringWithFormat:@"%@", value];
}

- (HeadsetCommand *)commandNamed:(NSString *)suffix steps:(NSArray<HeadsetCommandStep *> *)steps {
    HeadsetCommand *command = [HeadsetCommand new];
    command.identifier = [NSString stringWithFormat:@"%@#%@", self.key, suffix];
    command.name = _name;
    command.icon = _icon;
    command.provides = _provides;
    command.trigger = HeadsetCommandTriggerButton;
    command.channel = _channel;
    command.serviceUUID = _serviceUUID;
    command.steps = steps;
    return command;
}

- (HeadsetCommand *)writeCommandForValue:(id)value error:(NSString **)error {
    if (!_write) {
        if (error) *error = [NSString stringWithFormat:@"control \"%@\" cannot be written", _identifier];
        return nil;
    }
    id normalized = [self normalizedValue:value];
    if (!normalized) {
        if (error) *error = [NSString stringWithFormat:@"\"%@\" is not a value of control \"%@\"", value, _identifier];
        return nil;
    }
    NSData *valueBytes = nil, *optionBytes = nil;
    if (self.isNumeric) {
        valueBytes = [_encoding bytesForValue:[normalized doubleValue]];
        if (!valueBytes) {
            if (error) *error = [NSString stringWithFormat:@"%@ does not fit the encoding of control \"%@\"", normalized, _identifier];
            return nil;
        }
    } else {
        optionBytes = [self optionWithValue:normalized].bytes;
    }
    HeadsetFrameRecipe *recipe = [[HeadsetFrameRecipe alloc] initWithLayout:_write.layout body:_write.body value:valueBytes optionBytes:optionBytes];
    HeadsetCommandStep *send = [HeadsetCommandStep sendStepWithRecipe:recipe error:error];
    if (!send) return nil;
    NSMutableArray<HeadsetCommandStep *> *steps = [NSMutableArray arrayWithObject:send];
    if (_write.ackPattern.length) {
        HeadsetCommandStep *ack = [HeadsetCommandStep expectStep:_write.ackPattern timeout:_write.timeout continueOnFail:NO];
        ack.nackPattern = _write.nackPattern;
        if (ack) [steps addObject:ack];
    }
    HeadsetCommand *command = [self commandNamed:@"set" steps:steps];
    command.controlIdentifier = _identifier;
    command.controlValue = normalized;
    return command;
}

- (HeadsetCommand *)queryCommand {
    if (!self.canQuery) return nil;
    HeadsetFrameRecipe *recipe = [[HeadsetFrameRecipe alloc] initWithLayout:_query.layout body:_query.body value:nil optionBytes:nil];
    HeadsetCommandStep *send = [HeadsetCommandStep sendStepWithRecipe:recipe error:NULL];
    HeadsetCommandStep *reply = [HeadsetCommandStep expectStep:_query.replyPattern timeout:_query.timeout continueOnFail:NO];
    if (!send || !reply) return nil;
    reply.nackPattern = _query.nackPattern;
    HeadsetCommand *command = [self commandNamed:@"query" steps:@[send, reply]];
    command.controlIdentifier = _identifier;
    return command;
}

- (HeadsetCommand *)actionCommand {
    if (_kind != HeadsetControlKindAction || !_actionSteps.count) return nil;
    return [self commandNamed:@"action" steps:[[NSArray alloc] initWithArray:_actionSteps copyItems:YES]];
}

- (id)valueFromReply:(NSData *)reply error:(NSString **)error {
    if (!self.canQuery) {
        if (error) *error = @"the control has no query";
        return nil;
    }
    NSRange match = [HeadsetCommandStep rangeOfPattern:_query.replyPattern in:reply ?: NSData.data];
    if (match.location == NSNotFound) {
        if (error) *error = [NSString stringWithFormat:@"the answer does not match \"%@\"", _query.replyPattern];
        return nil;
    }
    HeadsetValueField *field = _query.field;
    int64_t raw = 0;
    if (![field getRaw:&raw from:reply matchStart:match.location error:error]) return nil;
    NSString *key = [NSString stringWithFormat:@"%lld", (long long)raw];
    if (field.map.count) {
        id mapped = field.map[key];
        id value = mapped ? [self normalizedValue:mapped] : nil;
        // A number from the map must be one of the control's own, not just near one
        if (value && self.isNumeric && [value doubleValue] != [mapped doubleValue]) value = nil;
        if (!value && error) *error = [NSString stringWithFormat:@"the value %@ read from the answer is not in the map", key];
        return value;
    }
    if (self.isNumeric) {
        double number = raw * field.scale + field.valueOffset;
        if (number < _minimum - 1e-9 || number > _maximum + 1e-9) {
            if (error) *error = [NSString stringWithFormat:@"the value %g read from the answer is outside %g…%g", number, _minimum, _maximum];
            return nil;
        }
        return [self normalizedValue:@(number)];
    }
    for (HeadsetControlOption *option in _options) {
        int64_t optionValue = 0;
        if (option.bytes.length != [HeadsetBytes widthOfIntegerType:field.type]) continue;
        if ([HeadsetBytes getInteger:&optionValue type:field.type from:option.bytes at:0] && optionValue == raw) return option.value;
    }
    if (error) *error = [NSString stringWithFormat:@"the value %@ read from the answer is none of the options", key];
    return nil;
}

@end

static BOOL NameFits(NSString *pattern, NSString *name);

@implementation HeadsetPluginMatch

- (BOOL)matchesVendorID:(NSNumber *)vendorID productID:(NSNumber *)productID name:(NSString *)name {
    if (_vendorID && ![_vendorID isEqualToNumber:vendorID ?: @(-1)]) return NO;
    if (_productID && ![_productID isEqualToNumber:productID ?: @(-1)]) return NO;
    if (_namePattern && !NameFits(_namePattern, name ?: @"")) return NO;
    return YES;
}

@end

@implementation HeadsetPlugin

- (instancetype)init {
    if ((self = [super init])) {
        _identifier = @"";
        _version = @"";
        _minAppVersion = @"";
        _name = @"";
        _summary = @"";
        _author = @"";
        _homepage = @"";
        _matches = @[];
        _commands = @[];
        _format = HeadsetPluginMinFormat;
        _requires = @[];
        _frames = @{};
        _controls = @[];
    }
    return self;
}

- (HeadsetControl *)controlWithIdentifier:(NSString *)identifier {
    for (HeadsetControl *control in _controls) {
        if ([control.identifier isEqualToString:identifier]) return control;
    }
    return nil;
}

+ (NSArray<NSString *> *)knownCapabilities {
    NSMutableArray<NSString *> *names = [@[@"controls", @"frames", @"toggle", @"choice", @"slider", @"stepper", @"action", @"query", @"sequence",
                                           @"importance", @"backoff", @"linkReady", @"reconnected", @"nack"] mutableCopy];
    for (NSString *checksum in ChecksumNames()) [names addObject:[@"checksum." stringByAppendingString:checksum]];
    return names;
}

- (NSArray<NSString *> *)usedCapabilities {
    NSMutableOrderedSet<NSString *> *used = [NSMutableOrderedSet orderedSet];
    if (_controls.count) [used addObject:@"controls"];
    if (_frames.count) [used addObject:@"frames"];
    NSMutableArray<HeadsetCommandStep *> *steps = [NSMutableArray array];
    for (HeadsetControl *control in _controls) {
        [used addObject:[HeadsetControl nameOfKind:control.kind]];
        if (control.query) [used addObject:@"query"];
        if (control.write.nackPattern.length || control.query.nackPattern.length) [used addObject:@"nack"];
        for (HeadsetFrameTemplate *template in @[control.write.body ?: (id)NSNull.null, control.query.body ?: (id)NSNull.null]) {
            if ([template isKindOfClass:HeadsetFrameTemplate.class] && template.usesSequence) [used addObject:@"sequence"];
        }
        [steps addObjectsFromArray:control.actionSteps];
    }
    for (HeadsetCommand *command in _commands) {
        if (command.importance == HeadsetCommandImportanceCritical) [used addObject:@"importance"];
        if (command.retryBackoff > 0) [used addObject:@"backoff"];
        if (command.trigger == HeadsetCommandTriggerLinkReady) [used addObject:@"linkReady"];
        if (command.trigger == HeadsetCommandTriggerReconnected) [used addObject:@"reconnected"];
        [steps addObjectsFromArray:command.steps];
    }
    for (HeadsetCommandStep *step in steps) {
        if (step.nackPattern.length) [used addObject:@"nack"];
        if (step.recipe.body.usesSequence) [used addObject:@"sequence"];
    }
    for (NSString *name in [_frames.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        HeadsetFrameTemplate *frame = _frames[name];
        if (frame.usesSequence) [used addObject:@"sequence"];
        for (NSString *checksum in ChecksumNames()) {
            if ([frame.text containsString:[NSString stringWithFormat:@"{crc:%@}", checksum]]) [used addObject:[@"checksum." stringByAppendingString:checksum]];
        }
    }
    return used.array;
}

// A JSON number that is a whole number, not a boolean (NSJSONSerialization gives both as NSNumber)
static BOOL IsNumber(id value) {
    return [value isKindOfClass:NSNumber.class] && value != (id)kCFBooleanTrue && value != (id)kCFBooleanFalse;
}

static BOOL IsInteger(id value) {
    return IsNumber(value) && [value doubleValue] == floor([value doubleValue]);
}

// A text given as one string, or per language: the first preferred language that has one (also by its language part, so
// "zh-Hans-CN" finds "zh-Hans" and "en-GB" finds "en"), then English, then any
static NSString *LocalizedText(id value, NSArray<NSString *> *languages) {
    if ([value isKindOfClass:NSString.class]) return value;
    if (![value isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *texts = value;
    for (id key in texts) {
        if (![key isKindOfClass:NSString.class] || ![texts[key] isKindOfClass:NSString.class]) return nil;
    }
    for (NSString *language in [languages arrayByAddingObject:@"en"]) {
        NSString *candidate = language;
        while (candidate.length) {
            if (texts[candidate]) return texts[candidate];
            NSRange dash = [candidate rangeOfString:@"-" options:NSBackwardsSearch];
            if (dash.location == NSNotFound) break;
            candidate = [candidate substringToIndex:dash.location];
        }
    }
    NSArray<NSString *> *keys = [texts.allKeys sortedArrayUsingSelector:@selector(compare:)];
    return keys.count ? texts[keys[0]] : @"";
}

// A 16-bit number as JSON gives it: a number, or text like "0x027D"
static NSNumber *ID16(id value) {
    if (IsInteger(value)) return [value integerValue] >= 0 && [value integerValue] <= 0xFFFF ? @([value integerValue]) : nil;
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *text = [value lowercaseString];
    if (![text hasPrefix:@"0x"] || text.length < 3 || text.length > 6) return nil;
    NSInteger number = 0;
    for (NSUInteger i = 2; i < text.length; i++) {
        int digit = HexValue([text characterAtIndex:i]);
        if (digit < 0) return nil;
        number = number << 4 | digit;
    }
    return @(number);
}

// A service as plugins name it, to the text HeadsetCommand keeps: "spp" → nil (the default), "0x1101"/"1101" → "1101", a 128-bit
// UUID → its usual form. *ok says whether it could be read
static NSString *ServiceName(id value, BOOL *ok) {
    *ok = YES;
    if (![value isKindOfClass:NSString.class]) {
        *ok = NO;
        return nil;
    }
    NSString *text = [value lowercaseString];
    if ([text isEqualToString:@"spp"]) return nil;
    if ([text hasPrefix:@"0x"]) text = [text substringFromIndex:2];
    if (text.length == 4) {
        for (NSUInteger i = 0; i < 4; i++) {
            if (HexValue([text characterAtIndex:i]) < 0) *ok = NO;
        }
        return *ok ? text.uppercaseString : nil;
    }
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:value];
    if (!uuid) *ok = NO;
    return uuid.UUIDString;
}

// A service a plugin may not write to (kForbiddenServices), as ServiceName gives it: 16-bit, or 128-bit on the Bluetooth base
static BOOL IsForbiddenService(NSString *name) {
    if (!name.length) return NO;
    NSString *short16 = nil;
    if (name.length == 4) short16 = name;
    else if (name.length == 36 && [name hasPrefix:@"0000"] && [name.uppercaseString hasSuffix:@"-0000-1000-8000-00805F9B34FB"]) short16 = [name substringWithRange:NSMakeRange(4, 4)];
    if (!short16) return NO;
    unsigned int number = 0;
    [[NSScanner scannerWithString:short16] scanHexInt:&number];
    return IsForbiddenService16((uint16_t)number);
}

// Refuse the file, saying why
// (variadic: the commas inside a message expression's brackets would otherwise split the argument)
#define FAIL(...) do { if (error) *error = (__VA_ARGS__); return nil; } while (0)
#define FORMAT(...) [NSString stringWithFormat:__VA_ARGS__]

// "when" and "success": unlike elsewhere a key that is not known is refused, since ignoring part of a condition changes
// when bytes are sent
static HeadsetCondition *ConditionFrom(id value, NSString *where, NSString **error) {
    if (![value isKindOfClass:NSDictionary.class] || ![value count]) FAIL(FORMAT(@"%@ is not an object with conditions", where));
    HeadsetCondition *condition = [HeadsetCondition new];
    for (NSString *key in value) {
        NSString *text = [value objectForKey:key];
        if (![text isKindOfClass:NSString.class] || !text.length) FAIL(FORMAT(@"%@: \"%@\" is not text", where, key));
        if ([key isEqualToString:@"codecOffered"]) condition.codecOffered = text;
        else if ([key isEqualToString:@"codecNotOffered"]) condition.codecNotOffered = text;
        else if ([key isEqualToString:@"codecInUse"]) condition.codecInUse = text;
        else if ([key isEqualToString:@"codecNotInUse"]) condition.codecNotInUse = text;
        else if ([key isEqualToString:@"connection"]) {
            if (![text isEqualToString:@"blueBloom"] && ![text isEqualToString:@"macOS"]) {
                FAIL(FORMAT(@"%@: \"connection\" is not \"blueBloom\" or \"macOS\"", where));
            }
            condition.connection = text;
        } else {
            FAIL(FORMAT(@"%@: \"%@\" is not a condition this version of Blue Bloom knows", where, key));
        }
    }
    return condition;
}

// "transport": { "type": "rfcomm", "service": …, "channel": … } onto a command; NO (with *error) when it cannot be read
static BOOL ApplyTransport(id value, HeadsetCommand *command, NSString *where, NSString **error) {
    NSString *(^refuse)(NSString *) = ^NSString *(NSString *message) { return message; };
    NSString *problem = nil;
    if (![value isKindOfClass:NSDictionary.class]) {
        problem = refuse(@"is not an object");
    } else {
        id type = [value objectForKey:@"type"];
        id service = [value objectForKey:@"service"];
        id channel = [value objectForKey:@"channel"];
        if (type && !([type isKindOfClass:NSString.class] && [type isEqualToString:@"rfcomm"])) {
            problem = refuse(@"has a \"type\" other than \"rfcomm\", the only one this version of Blue Bloom knows");
        } else if (channel && !(IsInteger(channel) && [channel integerValue] >= 1 && [channel integerValue] <= 30)) {
            problem = refuse(@"has a \"channel\" that is not a number from 1 to 30");
        } else if (channel && !service) {
            // A bare channel number says nothing of what is on it: it could be the hands-free or A2DP service
            problem = refuse(@"has a \"channel\" without the \"service\" on it; name the service (\"spp\" or its UUID)");
        } else {
            BOOL ok = YES;
            NSString *name = service ? ServiceName(service, &ok) : nil;
            if (!ok) {
                problem = refuse(@"has a \"service\" that is not \"spp\", a 16-bit UUID like \"0x1101\" or a 128-bit UUID");
            } else if (IsForbiddenService(name)) {
                problem = refuse(@"names a hands-free, headset, AVRCP or A2DP service, which plugins may not write to");
            } else {
                command.channel = channel ? (uint8_t)[channel integerValue] : 0;
                command.serviceUUID = name;
            }
        }
    }
    if (problem && error) *error = FORMAT(@"%@ %@", where, problem);
    return !problem;
}

// A send step's bytes: hexadecimal text, or (format 3) { "frame": "<name in frames>", "body": "<bytes with {seq:u8}>" }
static HeadsetCommandStep *SendStepFrom(id send, NSDictionary<NSString *, HeadsetFrameTemplate *> *frames, NSString *here, NSString **error) {
    if ([send isKindOfClass:NSString.class]) {
        NSData *payload = [HeadsetCommand dataFromHex:send];
        if (!payload) FAIL(FORMAT(@"%@: \"send\" is not hexadecimal bytes (1 to %lu of them)", here, (unsigned long)HeadsetCommandMaxPayloadBytes));
        return [HeadsetCommandStep sendStep:payload];
    }
    if (![send isKindOfClass:NSDictionary.class]) FAIL(FORMAT(@"%@: \"send\" is neither hexadecimal bytes nor a frame", here));
    HeadsetFrameTemplate *layout = nil;
    id frameName = send[@"frame"];
    if (frameName) {
        layout = [frameName isKindOfClass:NSString.class] ? frames[frameName] : nil;
        if (!layout) FAIL(FORMAT(@"%@: \"frame\" is not one of the plugin's \"frames\"", here));
    }
    NSString *problem = nil;
    HeadsetFrameTemplate *body = [HeadsetFrameTemplate bodyFromText:send[@"body"] error:&problem];
    if (!body) FAIL(FORMAT(@"%@: \"body\" %@", here, problem ?: @"is missing"));
    if (body.usesValue || body.usesOptionBytes) FAIL(FORMAT(@"%@: {value} and {bytes} are for controls, not for steps", here));
    HeadsetCommandStep *step = [HeadsetCommandStep sendStepWithRecipe:[[HeadsetFrameRecipe alloc] initWithLayout:layout body:body value:nil optionBytes:nil] error:&problem];
    if (!step) FAIL(FORMAT(@"%@: %@", here, problem));
    return step;
}

static NSArray<HeadsetCommandStep *> *StepsFrom(id value, NSDictionary<NSString *, HeadsetFrameTemplate *> *frames, NSString *where, NSString **error) {
    if (![value isKindOfClass:NSArray.class] || ![value count]) FAIL(FORMAT(@"%@: no \"steps\" list, or it is empty", where));
    if ([value count] > HeadsetCommandMaxSteps) FAIL(FORMAT(@"%@: more than %lu steps", where, (unsigned long)HeadsetCommandMaxSteps));
    NSMutableArray<HeadsetCommandStep *> *steps = [NSMutableArray array];
    BOOL sends = NO;
    for (NSUInteger i = 0; i < [value count]; i++) {
        NSString *here = FORMAT(@"%@, step %lu", where, (unsigned long)i + 1);
        NSDictionary *item = [value objectAtIndex:i];
        if (![item isKindOfClass:NSDictionary.class]) FAIL(FORMAT(@"%@: not an object", here));
        id send = item[@"send"], wait = item[@"wait"], expect = item[@"expect"];
        if ((send != nil) + (wait != nil) + (expect != nil) != 1) FAIL(FORMAT(@"%@: needs exactly one of \"send\", \"wait\" and \"expect\"", here));
        if (send) {
            HeadsetCommandStep *step = SendStepFrom(send, frames, here, error);
            if (!step) return nil;
            [steps addObject:step];
            sends = YES;
        } else if (wait) {
            if (!IsNumber(wait) || [wait doubleValue] < 0 || [wait doubleValue] > HeadsetCommandMaxWaitSeconds) {
                FAIL(FORMAT(@"%@: \"wait\" is not a number of seconds from 0 to %.0f", here, HeadsetCommandMaxWaitSeconds));
            }
            [steps addObject:[HeadsetCommandStep waitStep:[wait doubleValue]]];
        } else {
            id timeout = item[@"timeout"], onFail = item[@"onFail"], nack = item[@"nack"];
            if (timeout && (!IsNumber(timeout) || [timeout doubleValue] <= 0 || [timeout doubleValue] > HeadsetCommandMaxWaitSeconds)) {
                FAIL(FORMAT(@"%@: \"timeout\" is not a number of seconds above 0 and up to %.0f", here, HeadsetCommandMaxWaitSeconds));
            }
            BOOL goOn = NO;
            if (onFail) {
                if (![onFail isKindOfClass:NSString.class] || !([onFail isEqualToString:@"stop"] || [onFail isEqualToString:@"continue"])) {
                    FAIL(FORMAT(@"%@: \"onFail\" is not \"stop\" or \"continue\"", here));
                }
                goOn = [onFail isEqualToString:@"continue"];
            }
            HeadsetCommandStep *step = [expect isKindOfClass:NSString.class]
                ? [HeadsetCommandStep expectStep:expect timeout:timeout ? [timeout doubleValue] : kDefaultExpectSeconds continueOnFail:goOn] : nil;
            if (!step) FAIL(FORMAT(@"%@: \"expect\" is not a pattern of hexadecimal bytes, \"??\" and \"*\"", here));
            if (nack) {
                if (![nack isKindOfClass:NSString.class] || ![HeadsetCommandStep expectStep:nack timeout:1 continueOnFail:NO]) {
                    FAIL(FORMAT(@"%@: \"nack\" is not a pattern of hexadecimal bytes, \"??\" and \"*\"", here));
                }
                step.nackPattern = nack;
            }
            [steps addObject:step];
        }
    }
    if (!sends) FAIL(FORMAT(@"%@: no step sends anything", where));
    return steps;
}

static BOOL IsWhole(id value, double low, double high) {
    return IsInteger(value) && [value doubleValue] >= low && [value doubleValue] <= high;
}

// A pattern key of a control's "ack" or "reply": nil (with *error) when given and malformed
static BOOL PatternKey(NSDictionary *object, NSString *key, NSString *where, NSString **into, NSString **error) {
    id value = object[key];
    if (!value) return YES;
    if (![value isKindOfClass:NSString.class] || ![HeadsetCommandStep expectStep:value timeout:1 continueOnFail:NO]) {
        if (error) *error = FORMAT(@"%@: \"%@\" is not a pattern of hexadecimal bytes, \"??\" and \"*\"", where, key);
        return NO;
    }
    *into = value;
    return YES;
}

// "set" or "query" of a control: { "frame": …, "body": …, "ack": { "match", "nack", "timeout" } } or with "reply": { "match",
// "nack", "timeout", "field" }
static HeadsetControlRequest *RequestFrom(id value, BOOL query, HeadsetControl *control, NSDictionary<NSString *, HeadsetFrameTemplate *> *frames,
                                          NSString *where, NSString **error) {
    if (![value isKindOfClass:NSDictionary.class]) FAIL(FORMAT(@"%@ is not an object", where));
    HeadsetControlRequest *request = [HeadsetControlRequest new];
    id frameName = value[@"frame"];
    if (frameName) {
        request.layout = [frameName isKindOfClass:NSString.class] ? frames[frameName] : nil;
        if (!request.layout) FAIL(FORMAT(@"%@: \"frame\" is not one of the plugin's \"frames\"", where));
    }
    NSString *problem = nil;
    request.body = [HeadsetFrameTemplate bodyFromText:value[@"body"] error:&problem];
    if (!request.body) FAIL(FORMAT(@"%@: \"body\" %@", where, problem ?: @"is missing"));
    if (query && (request.body.usesValue || request.body.usesOptionBytes)) FAIL(FORMAT(@"%@: a query's body has no {value} or {bytes}", where));
    if (!query) {
        BOOL numeric = control.isNumeric;
        if (numeric ? !request.body.usesValue || request.body.usesOptionBytes : !request.body.usesOptionBytes || request.body.usesValue) {
            FAIL(FORMAT(@"%@: the body of a %@ has %@", where, [HeadsetControl nameOfKind:control.kind], numeric ? @"{value} (not {bytes})" : @"{bytes} (not {value})"));
        }
    }
    id answer = value[query ? @"reply" : @"ack"];
    if (query && !answer) FAIL(FORMAT(@"%@: a query needs a \"reply\"", where));
    if (answer) {
        NSString *here = FORMAT(@"%@: \"%@\"", where, query ? @"reply" : @"ack");
        if (![answer isKindOfClass:NSDictionary.class]) FAIL(FORMAT(@"%@ is not an object", here));
        NSString *match = nil, *nack = nil;
        if (!PatternKey(answer, @"match", here, &match, error) || !PatternKey(answer, @"nack", here, &nack, error)) return nil;
        if (!match) FAIL(FORMAT(@"%@ needs a \"match\" pattern", here));
        if (query) request.replyPattern = match; else request.ackPattern = match;
        request.nackPattern = nack;
        id timeout = answer[@"timeout"];
        if (timeout && (!IsNumber(timeout) || [timeout doubleValue] <= 0 || [timeout doubleValue] > HeadsetCommandMaxWaitSeconds)) {
            FAIL(FORMAT(@"%@: \"timeout\" is not a number of seconds above 0 and up to %.0f", here, HeadsetCommandMaxWaitSeconds));
        }
        if (timeout) request.timeout = [timeout doubleValue];
        if (query) {
            id field = answer[@"field"];
            if (![field isKindOfClass:NSDictionary.class]) FAIL(FORMAT(@"%@ needs a \"field\" object", here));
            HeadsetValueField *read = [HeadsetValueField new];
            id offset = field[@"offset"], type = field[@"type"], mask = field[@"mask"], shift = field[@"shift"];
            id scale = field[@"scale"], valueOffset = field[@"valueOffset"], map = field[@"map"];
            if (!IsWhole(offset, -HeadsetFieldMaxOffset, HeadsetFieldMaxOffset)) {
                FAIL(FORMAT(@"%@: the field's \"offset\" is not a whole number from %ld to %ld", here, (long)-HeadsetFieldMaxOffset, (long)HeadsetFieldMaxOffset));
            }
            read.offset = [offset integerValue];
            HeadsetIntegerType integerType = HeadsetIntegerU8;
            if (type && ![HeadsetBytes getIntegerType:&integerType named:type]) FAIL(FORMAT(@"%@: the field's \"type\" is not one of %@", here, [IntegerTypeNames() componentsJoinedByString:@", "]));
            read.type = integerType;
            if (mask && !IsWhole(mask, 1, 4294967295.0)) FAIL(FORMAT(@"%@: the field's \"mask\" is not a whole number above 0", here));
            if (shift && !IsWhole(shift, 0, 31)) FAIL(FORMAT(@"%@: the field's \"shift\" is not a whole number from 0 to 31", here));
            if (scale && (!IsNumber(scale) || [scale doubleValue] == 0 || !isfinite([scale doubleValue]))) FAIL(FORMAT(@"%@: the field's \"scale\" is not a number other than 0", here));
            if (valueOffset && !IsNumber(valueOffset)) FAIL(FORMAT(@"%@: the field's \"valueOffset\" is not a number", here));
            read.mask = (uint32_t)[mask unsignedIntValue];
            read.shift = (NSUInteger)[shift integerValue];
            if (scale) read.scale = [scale doubleValue];
            if (valueOffset) read.valueOffset = [valueOffset doubleValue];
            if (map) {
                if (![map isKindOfClass:NSDictionary.class] || ![map count] || [map count] > HeadsetControlMaxPositions + 1) {
                    FAIL(FORMAT(@"%@: the field's \"map\" is not an object of 1 to %lu entries", here, (unsigned long)HeadsetControlMaxPositions + 1));
                }
                NSMutableDictionary<NSString *, id> *entries = [NSMutableDictionary dictionary];
                for (NSString *key in map) {
                    NSScanner *scanner = [NSScanner scannerWithString:key];
                    long long number = 0;
                    id target = map[key];
                    if (![scanner scanLongLong:&number] || !scanner.isAtEnd || !(control.isNumeric ? IsNumber(target) : [target isKindOfClass:NSString.class]) ||
                        ![control normalizedValue:target]) {
                        FAIL(FORMAT(@"%@: the field's \"map\" entry \"%@\" is not a whole number to a value of the control", here, key));
                    }
                    entries[[NSString stringWithFormat:@"%lld", number]] = target;
                }
                read.map = entries;
            }
            request.field = read;
        }
    }
    return request;
}

static NSString *Word(id value, NSArray<NSString *> *allowed) {
    return [value isKindOfClass:NSString.class] && [allowed containsObject:value] ? value : nil;
}

static HeadsetControl *ControlFrom(id item, NSString *where, HeadsetPlugin *plugin, HeadsetCommand *defaults, NSArray<NSString *> *languages, NSString **error) {
    if (![item isKindOfClass:NSDictionary.class]) FAIL(FORMAT(@"%@: not an object", where));
    HeadsetControl *control = [HeadsetControl new];
    control.pluginIdentifier = plugin.identifier;
    NSString *identifier = item[@"id"];
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"];
    if (![identifier isKindOfClass:NSString.class] || !identifier.length || identifier.length > 64 || [identifier rangeOfCharacterFromSet:allowed.invertedSet].location != NSNotFound) {
        FAIL(FORMAT(@"%@: no \"id\", or it is not 1 to 64 letters, digits, dots, dashes and underscores", where));
    }
    if ([plugin controlWithIdentifier:identifier]) FAIL(FORMAT(@"%@: another control has the id \"%@\"", where, identifier));
    control.identifier = identifier;
    where = FORMAT(@"%@ (\"%@\")", where, identifier);
    NSUInteger kind = [item[@"type"] isKindOfClass:NSString.class] ? [@[@"toggle", @"choice", @"slider", @"stepper", @"action"] indexOfObject:item[@"type"]] : NSNotFound;
    if (kind == NSNotFound) FAIL(FORMAT(@"%@: no \"type\", or not toggle, choice, slider, stepper or action", where));
    control.kind = (HeadsetControlKind)kind;
    NSString *name = item[@"name"] ? LocalizedText(item[@"name"], languages) : nil;
    if (!name.length) FAIL(FORMAT(@"%@: no \"name\"", where));
    control.name = name;
    for (NSString *key in @[@"icon", @"provides"]) {
        id value = item[key];
        if (!value) continue;
        if (![value isKindOfClass:NSString.class] || [value length] > 64) FAIL(FORMAT(@"%@: \"%@\" is not a short text", where, key));
        [control setValue:value forKey:key];
    }
    control.channel = defaults.channel;
    control.serviceUUID = defaults.serviceUUID;
    if (item[@"transport"]) {
        HeadsetCommand *own = [HeadsetCommand new];
        if (!ApplyTransport(item[@"transport"], own, FORMAT(@"%@: \"transport\"", where), error)) return nil;
        control.channel = own.channel;
        control.serviceUUID = own.serviceUUID;
    }
    id refresh = item[@"refreshControls"];
    if (refresh) {
        if (![refresh isKindOfClass:NSArray.class] || [refresh count] > HeadsetControlMaxRefreshTargets) {
            FAIL(FORMAT(@"%@: \"refreshControls\" is not a list of at most %lu control ids", where, (unsigned long)HeadsetControlMaxRefreshTargets));
        }
        NSMutableArray<NSString *> *targets = [NSMutableArray array];
        for (id entry in refresh) {
            if (![entry isKindOfClass:NSString.class] || ![entry length] || [entry length] > 64) {
                FAIL(FORMAT(@"%@: \"refreshControls\" entries must be non-empty control id strings", where));
            }
            if (![targets containsObject:entry]) [targets addObject:entry];
        }
        control.refreshControls = targets;
    }

    if (control.kind == HeadsetControlKindAction) {
        for (NSString *key in @[@"set", @"query", @"options", @"on", @"off", @"min", @"max", @"encode"]) {
            if (item[key]) FAIL(FORMAT(@"%@: an action has \"steps\", not \"%@\"", where, key));
        }
        NSArray<HeadsetCommandStep *> *steps = StepsFrom(item[@"steps"], plugin.frames, where, error);
        if (!steps) return nil;
        double seconds = 0;
        for (HeadsetCommandStep *step in steps) if (step.kind != HeadsetStepSend) seconds += step.seconds;
        if (seconds > HeadsetCommandMaxRunSeconds) FAIL(FORMAT(@"%@: its waits and timeouts add up to more than %.0f s", where, HeadsetCommandMaxRunSeconds));
        control.actionSteps = steps;
        if (item[@"confirm"]) {
            NSString *confirm = LocalizedText(item[@"confirm"], languages);
            if (!confirm.length) FAIL(FORMAT(@"%@: \"confirm\" is not text", where));
            control.confirm = confirm;
        }
        return control;
    }
    if (item[@"steps"]) FAIL(FORMAT(@"%@: only an action has \"steps\"", where));
    if (item[@"confirm"]) FAIL(FORMAT(@"%@: only an action has \"confirm\"", where));

    if (control.kind == HeadsetControlKindToggle || control.kind == HeadsetControlKindChoice) {
        NSMutableArray<HeadsetControlOption *> *options = [NSMutableArray array];
        id list = item[@"options"];
        if (control.kind == HeadsetControlKindToggle && !list && item[@"on"] && item[@"off"]) {
            list = @[@{@"value": @"off", @"bytes": item[@"off"]}, @{@"value": @"on", @"bytes": item[@"on"]}];
        }
        NSUInteger most = control.kind == HeadsetControlKindToggle ? 2 : HeadsetControlMaxOptions;
        if (![list isKindOfClass:NSArray.class] || [list count] < 2 || [list count] > most) {
            FAIL(FORMAT(@"%@: a %@ has %@", where, [HeadsetControl nameOfKind:control.kind],
                        control.kind == HeadsetControlKindToggle ? @"\"on\" and \"off\" bytes, or two \"options\" valued \"off\" and \"on\""
                                                                 : FORMAT(@"2 to %lu \"options\"", (unsigned long)HeadsetControlMaxOptions)));
        }
        for (NSUInteger i = 0; i < [list count]; i++) {
            NSDictionary *entry = list[i];
            NSString *here = FORMAT(@"%@, option %lu", where, (unsigned long)i + 1);
            if (![entry isKindOfClass:NSDictionary.class]) FAIL(FORMAT(@"%@: not an object", here));
            HeadsetControlOption *option = [HeadsetControlOption new];
            if (![entry[@"value"] isKindOfClass:NSString.class] || ![entry[@"value"] length] || [entry[@"value"] length] > 64) FAIL(FORMAT(@"%@: no \"value\" text", here));
            option.value = entry[@"value"];
            for (HeadsetControlOption *other in options) {
                if ([other.value isEqualToString:option.value]) FAIL(FORMAT(@"%@: the value \"%@\" is there twice", here, option.value));
            }
            NSData *bytes = [entry[@"bytes"] isKindOfClass:NSString.class] ? [HeadsetCommand dataFromHex:entry[@"bytes"]] : nil;
            if (!bytes) FAIL(FORMAT(@"%@: \"bytes\" is not hexadecimal bytes", here));
            option.bytes = bytes;
            NSString *label = entry[@"label"] ? LocalizedText(entry[@"label"], languages) : option.value;
            if (!label.length) FAIL(FORMAT(@"%@: \"label\" is not text", here));
            option.label = label;
            [options addObject:option];
        }
        if (control.kind == HeadsetControlKindToggle) {
            NSSet *values = [NSSet setWithArray:[options valueForKey:@"value"]];
            if (![values isEqualToSet:[NSSet setWithArray:@[@"on", @"off"]]]) FAIL(FORMAT(@"%@: the options of a toggle are valued \"off\" and \"on\"", where));
            // Always off first
            if ([options[0].value isEqualToString:@"on"]) [options exchangeObjectAtIndex:0 withObjectAtIndex:1];
        }
        control.options = options;
    } else {
        id minimum = item[@"min"], maximum = item[@"max"], step = item[@"step"], unit = item[@"unit"], encode = item[@"encode"];
        if (!IsNumber(minimum) || !IsNumber(maximum) || [minimum doubleValue] >= [maximum doubleValue] || !isfinite([minimum doubleValue]) || !isfinite([maximum doubleValue])) {
            FAIL(FORMAT(@"%@: \"min\" and \"max\" are numbers, min below max", where));
        }
        if (step && (!IsNumber(step) || [step doubleValue] <= 0)) FAIL(FORMAT(@"%@: \"step\" is not a number above 0", where));
        control.minimum = [minimum doubleValue];
        control.maximum = [maximum doubleValue];
        if (step) control.step = [step doubleValue];
        double positions = (control.maximum - control.minimum) / control.step;
        if (positions > HeadsetControlMaxPositions + 1e-9 || fabs(positions - round(positions)) > 1e-6) {
            FAIL(FORMAT(@"%@: from min to max are more than %lu steps, or not a whole number of them", where, (unsigned long)HeadsetControlMaxPositions));
        }
        if (unit && (![unit isKindOfClass:NSString.class] || [unit length] > 16)) FAIL(FORMAT(@"%@: \"unit\" is not a short text", where));
        control.unit = unit ?: @"";
        if (![encode isKindOfClass:NSDictionary.class]) FAIL(FORMAT(@"%@: a %@ needs \"encode\"", where, [HeadsetControl nameOfKind:control.kind]));
        HeadsetValueEncoding *encoding = [HeadsetValueEncoding new];
        HeadsetIntegerType type;
        if (![HeadsetBytes getIntegerType:&type named:encode[@"type"]]) FAIL(FORMAT(@"%@: the \"type\" of \"encode\" is not one of %@", where, [IntegerTypeNames() componentsJoinedByString:@", "]));
        encoding.type = type;
        id scale = encode[@"scale"], offset = encode[@"offset"], map = encode[@"map"];
        if (scale && (!IsNumber(scale) || !isfinite([scale doubleValue]))) FAIL(FORMAT(@"%@: the \"scale\" of \"encode\" is not a number", where));
        if (offset && (!IsNumber(offset) || !isfinite([offset doubleValue]))) FAIL(FORMAT(@"%@: the \"offset\" of \"encode\" is not a number", where));
        if (scale) encoding.scale = [scale doubleValue];
        if (offset) encoding.offset = [offset doubleValue];
        if (map) {
            if (![map isKindOfClass:NSDictionary.class] || [map count] > HeadsetControlMaxPositions + 1) FAIL(FORMAT(@"%@: the \"map\" of \"encode\" is not an object", where));
            NSMutableDictionary<NSString *, NSData *> *entries = [NSMutableDictionary dictionary];
            for (NSString *key in map) {
                NSScanner *scanner = [NSScanner scannerWithString:key];
                double number = 0;
                NSData *bytes = [map[key] isKindOfClass:NSString.class] ? [HeadsetCommand dataFromHex:map[key]] : nil;
                if (![scanner scanDouble:&number] || !scanner.isAtEnd || !bytes || bytes.length > 8) {
                    FAIL(FORMAT(@"%@: the \"map\" entry \"%@\" is not a number to hexadecimal bytes", where, key));
                }
                entries[[HeadsetValueEncoding keyForValue:number]] = bytes;
            }
            encoding.map = entries;
        }
        control.encoding = encoding;
        // Every position must have bytes: found now, not when the user drags to the end
        for (NSUInteger i = 0; i <= (NSUInteger)llround(positions); i++) {
            NSNumber *value = [control normalizedValue:@(control.minimum + i * control.step)];
            if (![encoding bytesForValue:value.doubleValue]) FAIL(FORMAT(@"%@: the value %@ does not fit the encoding", where, value));
        }
    }

    if (item[@"set"] && !(control.write = RequestFrom(item[@"set"], NO, control, plugin.frames, FORMAT(@"%@: \"set\"", where), error))) return nil;
    if (item[@"query"] && !(control.query = RequestFrom(item[@"query"], YES, control, plugin.frames, FORMAT(@"%@: \"query\"", where), error))) return nil;
    if (!control.write && !control.query) FAIL(FORMAT(@"%@: needs \"set\", \"query\" or both", where));
    id sync = item[@"sync"];
    if (sync) {
        NSString *word = Word(sync, @[@"query", @"writeOnly"]);
        if (!word) FAIL(FORMAT(@"%@: \"sync\" is not \"query\" or \"writeOnly\" (\"event\" is not supported by this version)", where));
        control.sync = [word isEqualToString:@"query"] ? HeadsetControlSyncQuery : HeadsetControlSyncWriteOnly;
    } else {
        control.sync = control.query ? HeadsetControlSyncQuery : HeadsetControlSyncWriteOnly;
    }
    if (control.sync == HeadsetControlSyncQuery && !control.query) FAIL(FORMAT(@"%@: \"sync\": \"query\" needs a \"query\"", where));
    id readback = item[@"readback"];
    if (readback) {
        NSString *word = Word(readback, @[@"afterSet", @"none"]);
        if (!word) FAIL(FORMAT(@"%@: \"readback\" is not \"afterSet\" or \"none\"", where));
        control.readbackAfterSet = [word isEqualToString:@"afterSet"];
        if (control.readbackAfterSet && (!control.query || !control.write)) FAIL(FORMAT(@"%@: \"readback\": \"afterSet\" needs \"set\" and \"query\"", where));
    }
    id remember = item[@"remember"];
    if (remember) {
        NSString *word = Word(remember, @[@"none", @"device"]);
        if (!word) FAIL(FORMAT(@"%@: \"remember\" is not \"none\" or \"device\"", where));
        control.remember = [word isEqualToString:@"device"] ? HeadsetControlRememberDevice : HeadsetControlRememberNone;
    }
    id onConnect = item[@"onConnect"];
    if (onConnect) {
        NSString *word = Word(onConnect, @[@"query", @"restore", @"nothing"]);
        if (!word) FAIL(FORMAT(@"%@: \"onConnect\" is not \"query\", \"restore\" or \"nothing\"", where));
        control.onConnect = [word isEqualToString:@"query"] ? HeadsetControlOnConnectQuery
                          : [word isEqualToString:@"restore"] ? HeadsetControlOnConnectRestore : HeadsetControlOnConnectNothing;
        if (control.onConnect == HeadsetControlOnConnectQuery && !control.query) FAIL(FORMAT(@"%@: \"onConnect\": \"query\" needs a \"query\"", where));
        if (control.onConnect == HeadsetControlOnConnectRestore && !control.write) FAIL(FORMAT(@"%@: \"onConnect\": \"restore\" needs \"set\"", where));
    } else {
        control.onConnect = control.query ? HeadsetControlOnConnectQuery : HeadsetControlOnConnectNothing;
    }
    return control;
}

+ (instancetype)pluginFromData:(NSData *)data languages:(NSArray<NSString *> *)languages appVersion:(NSString *)appVersion error:(NSString **)error {
    if (!languages) languages = NSBundle.mainBundle.preferredLocalizations;
    id root = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    if (![root isKindOfClass:NSDictionary.class]) FAIL(@"not a JSON object");
    id format = root[@"format"];
    if (!IsInteger(format)) FAIL(@"no \"format\" number: not a Blue Bloom plugin");
    NSInteger formatNumber = [format integerValue];
    if (formatNumber < HeadsetPluginMinFormat || formatNumber > HeadsetPluginFormat) {
        FAIL(FORMAT(@"format %ld is not known to this version of Blue Bloom (it reads formats %ld to %ld)", (long)formatNumber, (long)HeadsetPluginMinFormat,
                    (long)HeadsetPluginFormat));
    }
    HeadsetPlugin *plugin = [HeadsetPlugin new];
    plugin.format = formatNumber;
    // Format 2 files are read by versions that ignore keys they do not know: these would be left out without a word
    if (formatNumber < 3) {
        for (NSString *key in @[@"requires", @"frames", @"controls"]) {
            if (root[key]) FAIL(FORMAT(@"\"%@\" needs \"format\": 3", key));
        }
    }
    id requires = root[@"requires"];
    if (requires) {
        if (![requires isKindOfClass:NSArray.class]) FAIL(@"\"requires\" is not a list");
        NSArray<NSString *> *known = [HeadsetPlugin knownCapabilities];
        for (id capability in requires) {
            if (![capability isKindOfClass:NSString.class]) FAIL(@"\"requires\" has an entry that is not text");
            if (![known containsObject:capability]) FAIL(FORMAT(@"needs a capability this version of Blue Bloom does not know: \"%@\"", capability));
        }
        plugin.requires = requires;
    }
    // The id becomes part of file names and of the commands' identifiers
    NSString *identifier = root[@"id"];
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"];
    if (![identifier isKindOfClass:NSString.class] || !identifier.length || identifier.length > 100 ||
        [identifier rangeOfCharacterFromSet:allowed.invertedSet].location != NSNotFound || [identifier hasPrefix:@"."]) {
        FAIL(@"no \"id\", or it is not 1 to 100 letters, digits, dots, dashes and underscores");
    }
    plugin.identifier = identifier;
    for (NSString *key in @[@"version", @"minAppVersion", @"author", @"homepage"]) {
        id value = root[key];
        if (!value) continue;
        if (![value isKindOfClass:NSString.class]) FAIL(FORMAT(@"\"%@\" is not text", key));
        [plugin setValue:value forKey:key];
    }
    if (!plugin.version.length) FAIL(@"no \"version\"");
    if (appVersion && plugin.minAppVersion.length && [self compareVersion:appVersion to:plugin.minAppVersion] == NSOrderedAscending) {
        FAIL(FORMAT(@"needs Blue Bloom %@ or later (this is %@)", plugin.minAppVersion, appVersion));
    }
    for (NSString *key in @[@"name", @"description"]) {
        id value = root[key];
        if (!value) continue;
        NSString *text = LocalizedText(value, languages);
        if (!text) FAIL(FORMAT(@"\"%@\" is not text", key));
        if ([key isEqualToString:@"name"]) plugin.name = text; else plugin.summary = text;
    }
    if (!plugin.name.length) FAIL(@"no \"name\"");

    id rules = root[@"match"];
    if (rules) {
        if (![rules isKindOfClass:NSArray.class]) FAIL(@"\"match\" is not a list");
        NSMutableArray<HeadsetPluginMatch *> *matches = [NSMutableArray array];
        for (NSUInteger i = 0; i < [rules count]; i++) {
            NSDictionary *rule = rules[i];
            NSString *where = FORMAT(@"match %lu", (unsigned long)i + 1);
            if (![rule isKindOfClass:NSDictionary.class]) FAIL(FORMAT(@"%@: not an object", where));
            HeadsetPluginMatch *match = [HeadsetPluginMatch new];
            if (rule[@"vendorId"] && !(match.vendorID = ID16(rule[@"vendorId"]))) FAIL(FORMAT(@"%@: \"vendorId\" is not a 16-bit number like \"0x027D\"", where));
            if (rule[@"productId"] && !(match.productID = ID16(rule[@"productId"]))) FAIL(FORMAT(@"%@: \"productId\" is not a 16-bit number like \"0x1234\"", where));
            if (rule[@"name"]) {
                if (![rule[@"name"] isKindOfClass:NSString.class] || ![rule[@"name"] length]) FAIL(FORMAT(@"%@: \"name\" is not text", where));
                match.namePattern = rule[@"name"];
            }
            // A rule that asks nothing would fit everything
            if (!match.vendorID && !match.productID && !match.namePattern) FAIL(FORMAT(@"%@: has none of \"vendorId\", \"productId\" and \"name\"", where));
            [matches addObject:match];
        }
        plugin.matches = matches;
    }

    HeadsetCommand *defaults = [HeadsetCommand new];
    if (root[@"transport"] && !ApplyTransport(root[@"transport"], defaults, @"\"transport\"", error)) return nil;

    id frameList = root[@"frames"];
    if (frameList) {
        if (![frameList isKindOfClass:NSDictionary.class] || ![frameList count] || [frameList count] > HeadsetPluginMaxFrames) {
            FAIL(FORMAT(@"\"frames\" is not an object of 1 to %lu frame templates", (unsigned long)HeadsetPluginMaxFrames));
        }
        NSMutableDictionary<NSString *, HeadsetFrameTemplate *> *frames = [NSMutableDictionary dictionary];
        for (NSString *name in [[frameList allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
            if (!name.length || name.length > 32) FAIL(@"\"frames\": a frame's name is 1 to 32 characters");
            NSString *problem = nil;
            HeadsetFrameTemplate *frame = [HeadsetFrameTemplate layoutNamed:name fromJSON:frameList[name] error:&problem];
            if (!frame) FAIL(problem);
            frames[name] = frame;
        }
        plugin.frames = frames;
    }

    id controlList = root[@"controls"];
    if (controlList) {
        if (![controlList isKindOfClass:NSArray.class] || [controlList count] > HeadsetPluginMaxControls) {
            FAIL(FORMAT(@"\"controls\" is not a list of at most %lu controls", (unsigned long)HeadsetPluginMaxControls));
        }
        for (NSUInteger i = 0; i < [controlList count]; i++) {
            HeadsetControl *control = ControlFrom(controlList[i], FORMAT(@"control %lu", (unsigned long)i + 1), plugin, defaults, languages, error);
            if (!control) return nil;
            plugin.controls = [plugin.controls arrayByAddingObject:control];
        }
        for (NSUInteger i = 0; i < plugin.controls.count; i++) {
            HeadsetControl *control = plugin.controls[i];
            NSString *where = FORMAT(@"control %lu (\"%@\")", (unsigned long)i + 1, control.identifier);
            for (NSString *targetID in control.refreshControls) {
                if ([targetID isEqualToString:control.identifier]) {
                    FAIL(FORMAT(@"%@: \"refreshControls\" cannot include itself (\"%@\")", where, targetID));
                }
                if (![plugin controlWithIdentifier:targetID]) {
                    FAIL(FORMAT(@"%@: \"refreshControls\" names \"%@\", which is not a control of this plugin", where, targetID));
                }
            }
        }
    }

    id list = root[@"commands"];
    BOOL needsCommands = !plugin.controls.count;
    if (list ? ![list isKindOfClass:NSArray.class] || (needsCommands && ![list count]) : needsCommands) {
        FAIL(formatNumber < 3 ? @"no \"commands\" list, or it is empty" : @"no \"commands\" list, or it is empty, and no \"controls\"");
    }
    if ([list count] > HeadsetCommandMaxPerPlugin) FAIL(FORMAT(@"more than %lu commands", (unsigned long)HeadsetCommandMaxPerPlugin));
    NSMutableArray<HeadsetCommand *> *commands = [NSMutableArray array];
    NSUInteger critical = 0;
    for (NSUInteger i = 0; i < [list count]; i++) {
        NSString *where = FORMAT(@"command %lu", (unsigned long)i + 1);
        NSDictionary *item = list[i];
        if (![item isKindOfClass:NSDictionary.class]) FAIL(FORMAT(@"%@: not an object", where));
        HeadsetCommand *command = [HeadsetCommand new];
        command.identifier = FORMAT(@"%@#%lu", identifier, (unsigned long)i);
        command.channel = defaults.channel;
        command.serviceUUID = defaults.serviceUUID;
        if (item[@"transport"] && !ApplyTransport(item[@"transport"], command, FORMAT(@"%@: \"transport\"", where), error)) return nil;
        if (item[@"name"]) {
            NSString *text = LocalizedText(item[@"name"], languages);
            if (!text) FAIL(FORMAT(@"%@: \"name\" is not text", where));
            command.name = text;
        }
        for (NSString *key in @[@"icon", @"group", @"provides"]) {
            id value = item[key];
            if (!value) continue;
            if (![value isKindOfClass:NSString.class] || [value length] > 64) FAIL(FORMAT(@"%@: \"%@\" is not a short text", where, key));
            [command setValue:value forKey:key];
        }
        id word = item[@"trigger"];
        HeadsetCommandTrigger trigger = HeadsetCommandTriggerButton;
        if (![word isKindOfClass:NSString.class] || ![HeadsetCommand getTrigger:&trigger named:word]) {
            FAIL(FORMAT(@"%@: no \"trigger\", or not one this version of Blue Bloom knows", where));
        }
        if (formatNumber < 3 && (trigger == HeadsetCommandTriggerLinkReady || trigger == HeadsetCommandTriggerReconnected)) {
            FAIL(FORMAT(@"%@: the trigger \"%@\" needs \"format\": 3", where, word));
        }
        command.trigger = trigger;
        if (trigger == HeadsetCommandTriggerButton && !command.name.length) FAIL(FORMAT(@"%@: a button needs a \"name\"", where));
        id set = item[@"set"];
        if (set) {
            if (formatNumber < 3) FAIL(FORMAT(@"%@: \"set\" needs \"format\": 3", where));
            if (item[@"steps"]) FAIL(FORMAT(@"%@: has both \"set\" and \"steps\"", where));
            if (item[@"transport"]) FAIL(FORMAT(@"%@: a command that sets a control goes where the control does, without a \"transport\" of its own", where));
            id controlName = [set isKindOfClass:NSDictionary.class] ? set[@"control"] : nil;
            HeadsetControl *control = [controlName isKindOfClass:NSString.class] ? [plugin controlWithIdentifier:controlName] : nil;
            if (!control || !control.write) FAIL(FORMAT(@"%@: \"set\" does not name a control of this plugin that can be written", where));
            NSString *problem = nil;
            HeadsetCommand *write = [control writeCommandForValue:set[@"value"] ?: NSNull.null error:&problem];
            if (!write) FAIL(FORMAT(@"%@: \"set\": %@", where, problem));
            command.steps = write.steps;
            // Time for the headphones to apply it, before what follows (reading the codecs again)
            id settle = set[@"wait"];
            if (settle) {
                if (!IsNumber(settle) || [settle doubleValue] < 0 || [settle doubleValue] > HeadsetCommandMaxWaitSeconds) {
                    FAIL(FORMAT(@"%@: the \"wait\" of \"set\" is not a number of seconds from 0 to %.0f", where, HeadsetCommandMaxWaitSeconds));
                }
                command.steps = [command.steps arrayByAddingObject:[HeadsetCommandStep waitStep:[settle doubleValue]]];
            }
            command.channel = write.channel;
            command.serviceUUID = write.serviceUUID;
            command.controlIdentifier = write.controlIdentifier;
            command.controlValue = write.controlValue;
            if (!command.name.length) command.name = [NSString stringWithFormat:@"%@: %@", control.name, [control describeValue:write.controlValue]];
            if (!command.provides.length) command.provides = control.provides;
        } else {
            NSArray<HeadsetCommandStep *> *steps = StepsFrom(item[@"steps"], plugin.frames, where, error);
            if (!steps) return nil;
            command.steps = steps;
        }
        if (command.runSeconds > HeadsetCommandMaxRunSeconds) {
            FAIL(FORMAT(@"%@: its waits and timeouts add up to more than %.0f s", where, HeadsetCommandMaxRunSeconds));
        }
        id then = item[@"then"];
        if (then) {
            NSUInteger index = [then isKindOfClass:NSString.class] ? [@[@"rereadCodecs", @"reconnect", @"none"] indexOfObject:then] : NSNotFound;
            if (index == NSNotFound) FAIL(FORMAT(@"%@: \"then\" is not \"rereadCodecs\", \"reconnect\" or \"none\"", where));
            if (trigger != HeadsetCommandTriggerBeforeCodecSelection) FAIL(FORMAT(@"%@: \"then\" only goes with the trigger \"beforeCodecSelection\"", where));
            command.afterwards = (HeadsetCommandAfterwards)index;
        }
        if (item[@"when"] && !(command.condition = ConditionFrom(item[@"when"], FORMAT(@"%@: \"when\"", where), error))) return nil;
        if (item[@"success"] && !(command.success = ConditionFrom(item[@"success"], FORMAT(@"%@: \"success\"", where), error))) return nil;
        id retry = item[@"retry"];
        if (retry) {
            id times = [retry isKindOfClass:NSDictionary.class] ? retry[@"times"] : nil;
            id interval = [retry isKindOfClass:NSDictionary.class] ? retry[@"interval"] : nil;
            id backoff = [retry isKindOfClass:NSDictionary.class] ? retry[@"backoff"] : nil;
            if (!IsInteger(times) || [times integerValue] < 1 || [times integerValue] > (NSInteger)HeadsetCommandMaxRetries) {
                FAIL(FORMAT(@"%@: \"retry\" needs \"times\" from 1 to %lu", where, (unsigned long)HeadsetCommandMaxRetries));
            }
            if (interval && (!IsNumber(interval) || [interval doubleValue] < HeadsetCommandMinRetryInterval || [interval doubleValue] > HeadsetCommandMaxWaitSeconds)) {
                FAIL(FORMAT(@"%@: the \"interval\" of \"retry\" is not a number of seconds from %.1f to %.0f", where, HeadsetCommandMinRetryInterval,
                            HeadsetCommandMaxWaitSeconds));
            }
            if (backoff && (formatNumber < 3 || !IsNumber(backoff) || [backoff doubleValue] < 1 || [backoff doubleValue] > kMaxRetryBackoff)) {
                FAIL(FORMAT(@"%@: the \"backoff\" of \"retry\" is not a number from 1 to %.0f (format 3)", where, kMaxRetryBackoff));
            }
            command.retries = (NSUInteger)[times integerValue];
            if (interval) command.retryInterval = [interval doubleValue];
            if (backoff) command.retryBackoff = [backoff doubleValue];
        }
        id importance = item[@"importance"], order = item[@"order"], delay = item[@"delay"];
        if ((importance || order || delay) && formatNumber < 3) FAIL(FORMAT(@"%@: \"importance\", \"order\" and \"delay\" need \"format\": 3", where));
        if (importance) {
            NSString *level = Word(importance, @[@"critical", @"optional"]);
            if (!level) FAIL(FORMAT(@"%@: \"importance\" is not \"critical\" or \"optional\"", where));
            if (trigger == HeadsetCommandTriggerButton && [level isEqualToString:@"critical"]) FAIL(FORMAT(@"%@: a button is not critical: the user sees how it went", where));
            command.importance = [level isEqualToString:@"critical"] ? HeadsetCommandImportanceCritical : HeadsetCommandImportanceOptional;
            if (command.importance == HeadsetCommandImportanceCritical && ++critical > HeadsetPluginMaxCriticalHooks) {
                FAIL(FORMAT(@"more than %lu commands are \"critical\"", (unsigned long)HeadsetPluginMaxCriticalHooks));
            }
        }
        if (order && !IsWhole(order, -1000, 1000)) FAIL(FORMAT(@"%@: \"order\" is not a whole number from -1000 to 1000", where));
        command.order = [order integerValue];
        if (delay && (!IsNumber(delay) || [delay doubleValue] < 0 || [delay doubleValue] > HeadsetCommandMaxDelaySeconds)) {
            FAIL(FORMAT(@"%@: \"delay\" is not a number of seconds from 0 to %.0f", where, HeadsetCommandMaxDelaySeconds));
        }
        command.delay = [delay doubleValue];
        if (formatNumber < 3) {
            for (HeadsetCommandStep *step in command.steps) {
                if (step.nackPattern.length) FAIL(FORMAT(@"%@: \"nack\" needs \"format\": 3", where));
            }
        }
        [commands addObject:command];
    }
    // By order, as written where it is the same (a sort that keeps equal ones in place)
    NSArray<HeadsetCommand *> *sorted = [commands sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(HeadsetCommand *a, HeadsetCommand *b) {
        return a.order == b.order ? NSOrderedSame : a.order < b.order ? NSOrderedAscending : NSOrderedDescending;
    }];
    plugin.commands = sorted;
    return plugin;
}

#undef FAIL
#undef FORMAT

// "*" and "?" against a name, without regard to case
static BOOL NameFits(NSString *pattern, NSString *name) {
    NSString *p = pattern.lowercaseString, *n = name.lowercaseString;
    NSUInteger pi = 0, ni = 0, star = NSNotFound, starName = 0;
    while (ni < n.length) {
        if (pi < p.length && [p characterAtIndex:pi] == '*') {
            star = pi++;
            starName = ni;
        } else if (pi < p.length && ([p characterAtIndex:pi] == '?' || [p characterAtIndex:pi] == [n characterAtIndex:ni])) {
            pi++;
            ni++;
        } else if (star != NSNotFound) {
            pi = star + 1;
            ni = ++starName;
        } else {
            return NO;
        }
    }
    while (pi < p.length && [p characterAtIndex:pi] == '*') pi++;
    return pi == p.length;
}

- (BOOL)matchesVendorID:(NSNumber *)vendorID productID:(NSNumber *)productID name:(NSString *)name {
    for (HeadsetPluginMatch *match in _matches) {
        if ([match matchesVendorID:vendorID productID:productID name:name]) return YES;
    }
    return NO;
}

+ (NSComparisonResult)compareVersion:(NSString *)a to:(NSString *)b {
    NSArray<NSNumber *> *(^numbers)(NSString *) = ^NSArray<NSNumber *> *(NSString *version) {
        NSMutableArray<NSNumber *> *parts = [NSMutableArray array];
        NSScanner *scanner = [NSScanner scannerWithString:version];
        scanner.charactersToBeSkipped = nil;
        NSInteger number;
        while ([scanner scanInteger:&number]) {
            [parts addObject:@(number)];
            if (![scanner scanString:@"." intoString:NULL]) break;
        }
        return parts;
    };
    NSArray<NSNumber *> *left = numbers(a), *right = numbers(b);
    for (NSUInteger i = 0; i < MAX(left.count, right.count); i++) {
        NSInteger l = i < left.count ? left[i].integerValue : 0, r = i < right.count ? right[i].integerValue : 0;
        if (l != r) return l < r ? NSOrderedAscending : NSOrderedDescending;
    }
    return NSOrderedSame;
}

// Written by hand: NSJSONSerialization orders keys by its own rules (sorted or not at all), and people read these files
static NSString *ConditionJSON(HeadsetCondition *condition) {
    return condition.summary;
}

- (NSData *)jsonData {
    BOOL format3 = NO;
    for (HeadsetCommand *command in _commands) format3 = format3 || command.needsFormat3;
    NSMutableString *text = [NSMutableString stringWithFormat:@"{\n  \"format\": %ld,\n", (long)(format3 ? 3 : HeadsetPluginMinFormat)];
    if (_minAppVersion.length) [text appendFormat:@"  \"minAppVersion\": %@,\n", Quoted(_minAppVersion)];
    [text appendFormat:@"  \"id\": %@,\n  \"version\": %@,\n  \"name\": %@,\n", Quoted(_identifier), Quoted(_version), Quoted(_name)];
    if (_summary.length) [text appendFormat:@"  \"description\": %@,\n", Quoted(_summary)];
    if (_author.length) [text appendFormat:@"  \"author\": %@,\n", Quoted(_author)];
    if (_homepage.length) [text appendFormat:@"  \"homepage\": %@,\n", Quoted(_homepage)];
    if (_matches.count) {
        NSMutableArray<NSString *> *rules = [NSMutableArray array];
        for (HeadsetPluginMatch *match in _matches) {
            NSMutableArray<NSString *> *parts = [NSMutableArray array];
            if (match.vendorID) [parts addObject:[NSString stringWithFormat:@"\"vendorId\": \"0x%04X\"", match.vendorID.unsignedIntValue]];
            if (match.productID) [parts addObject:[NSString stringWithFormat:@"\"productId\": \"0x%04X\"", match.productID.unsignedIntValue]];
            if (match.namePattern) [parts addObject:[NSString stringWithFormat:@"\"name\": %@", Quoted(match.namePattern)]];
            [rules addObject:[NSString stringWithFormat:@"{ %@ }", [parts componentsJoinedByString:@", "]]];
        }
        [text appendFormat:@"  \"match\": [%@],\n", [rules componentsJoinedByString:@", "]];
    }
    [text appendString:@"  \"commands\": [\n"];
    for (NSUInteger i = 0; i < _commands.count; i++) {
        HeadsetCommand *command = _commands[i];
        [text appendString:@"    {\n"];
        if (command.name.length) [text appendFormat:@"      \"name\": %@,\n", Quoted(command.name)];
        if (command.icon.length) [text appendFormat:@"      \"icon\": %@,\n", Quoted(command.icon)];
        if (command.group.length) [text appendFormat:@"      \"group\": %@,\n", Quoted(command.group)];
        if (command.provides.length) [text appendFormat:@"      \"provides\": %@,\n", Quoted(command.provides)];
        [text appendFormat:@"      \"trigger\": \"%@\",\n", [HeadsetCommand nameOfTrigger:command.trigger]];
        if (command.channel) {
            // A plugin's channel goes with the service on it (a bare channel is refused when read)
            [text appendFormat:@"      \"transport\": { \"type\": \"rfcomm\", \"service\": %@, \"channel\": %u },\n",
                Quoted(command.serviceUUID.length ? command.serviceUUID : @"spp"), command.channel];
        } else {
            [text appendFormat:@"      \"transport\": { \"type\": \"rfcomm\", \"service\": %@ },\n", Quoted(command.serviceUUID.length ? command.serviceUUID : @"spp")];
        }
        if (command.condition) [text appendFormat:@"      \"when\": %@,\n", ConditionJSON(command.condition)];
        NSMutableArray<NSString *> *steps = [NSMutableArray array];
        for (HeadsetCommandStep *step in command.steps) {
            // %g keeps "0.5" and "2" short
            switch (step.kind) {
                case HeadsetStepSend: [steps addObject:[NSString stringWithFormat:@"        { \"send\": \"%@\" }", [HeadsetCommand hexFromData:step.payload]]]; break;
                case HeadsetStepWait: [steps addObject:[NSString stringWithFormat:@"        { \"wait\": %g }", step.seconds]]; break;
                case HeadsetStepExpect:
                    [steps addObject:[NSString stringWithFormat:@"        { \"expect\": %@, \"timeout\": %g, \"onFail\": \"%@\"%@ }", Quoted(step.pattern),
                                      step.seconds, step.continueOnFail ? @"continue" : @"stop",
                                      step.nackPattern.length ? [NSString stringWithFormat:@", \"nack\": %@", Quoted(step.nackPattern)] : @""]];
                    break;
            }
        }
        [text appendFormat:@"      \"steps\": [\n%@\n      ]", [steps componentsJoinedByString:@",\n"]];
        if (command.trigger == HeadsetCommandTriggerBeforeCodecSelection) {
            [text appendFormat:@",\n      \"then\": \"%@\"", @[@"rereadCodecs", @"reconnect", @"none"][(NSUInteger)command.afterwards]];
        }
        if (command.success) [text appendFormat:@",\n      \"success\": %@", ConditionJSON(command.success)];
        if (command.retries) {
            [text appendFormat:@",\n      \"retry\": { \"times\": %lu, \"interval\": %g%@ }", (unsigned long)command.retries, command.retryInterval,
                command.retryBackoff > 0 ? [NSString stringWithFormat:@", \"backoff\": %g", command.retryBackoff] : @""];
        }
        if (command.importance == HeadsetCommandImportanceCritical) [text appendString:@",\n      \"importance\": \"critical\""];
        if (command.order) [text appendFormat:@",\n      \"order\": %ld", (long)command.order];
        if (command.delay > 0) [text appendFormat:@",\n      \"delay\": %g", command.delay];
        [text appendFormat:@"\n    }%@\n", i + 1 < _commands.count ? @"," : @""];
    }
    [text appendString:@"  ]\n}\n"];
    return [text dataUsingEncoding:NSUTF8StringEncoding];
}

@end

// The keys a plugin says it sets, by its commands and its controls
static NSSet<NSString *> *ProvidedKeys(HeadsetPlugin *plugin) {
    NSMutableSet<NSString *> *keys = [NSMutableSet set];
    for (HeadsetCommand *command in plugin.commands) {
        if (command.provides.length) [keys addObject:command.provides];
    }
    for (HeadsetControl *control in plugin.controls) {
        if (control.provides.length) [keys addObject:control.provides];
    }
    return keys;
}

@implementation HeadsetCommandSelection

+ (instancetype)selectionOfOwnCommands:(NSArray<HeadsetCommand *> *)own plugins:(NSArray<HeadsetPlugin *> *)plugins {
    NSMutableArray<HeadsetCommand *> *run = [own mutableCopy];
    NSMutableArray<HeadsetCommand *> *dropped = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSString *> *reasons = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *droppedByProvidesOwners = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *droppedDuplicateTargets = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *owners = [NSMutableDictionary dictionary];
    for (HeadsetPlugin *plugin in plugins) {
        for (HeadsetCommand *command in plugin.commands) {
            NSString *reason = nil;
            NSString *owner = command.provides.length ? owners[command.provides] : nil;
            NSString *duplicateTarget = nil;
            if (owner) {
                reason = [NSString stringWithFormat:@"%@ comes first for \"%@\"", owner, command.provides];
            } else if (command.trigger != HeadsetCommandTriggerButton) {
                for (HeadsetCommand *earlier in run) {
                    if (earlier.trigger != command.trigger || ![earlier sameActionAs:command]) continue;
                    duplicateTarget = [earlier.identifier containsString:@"#"] ? earlier.identifier : (earlier.identifier.length ? earlier.identifier : @"own");
                    reason = [NSString stringWithFormat:@"does the same as %@", [earlier.identifier containsString:@"#"] ? earlier.identifier : @"an own command"];
                    break;
                }
            }
            if (!reason) {
                [run addObject:command];
                continue;
            }
            [dropped addObject:command];
            if (command.identifier.length) {
                reasons[command.identifier] = reason;
                if (owner) droppedByProvidesOwners[command.identifier] = owner;
                else if (duplicateTarget) droppedDuplicateTargets[command.identifier] = duplicateTarget;
            }
        }
        // Only once the whole plugin is through: its own commands may share a key. Its controls own their keys as well (as
        // the app's controls and its overlap warning have it): a plugin of controls only still wins over a later one's commands
        for (NSString *key in ProvidedKeys(plugin)) {
            if (!owners[key]) owners[key] = plugin.identifier ?: @"";
        }
    }
    HeadsetCommandSelection *selection = [HeadsetCommandSelection new];
    selection->_commands = [run copy];
    selection->_dropped = [dropped copy];
    selection->_reasons = [reasons copy];
    selection->_droppedByProvidesOwners = [droppedByProvidesOwners copy];
    selection->_droppedDuplicateTargets = [droppedDuplicateTargets copy];
    return selection;
}

+ (HeadsetPlugin *)pluginIn:(NSArray<HeadsetPlugin *> *)plugins winningOver:(HeadsetPlugin *)plugin {
    NSSet<NSString *> *keys = ProvidedKeys(plugin);
    if (!keys.count) return nil;
    for (HeadsetPlugin *other in plugins) {
        if ([other.identifier isEqualToString:plugin.identifier]) return nil;
        if ([keys intersectsSet:ProvidedKeys(other)]) return other;
    }
    return nil;
}

+ (NSArray<HeadsetCommand *> *)withoutRepeats:(NSArray<HeadsetCommand *> *)commands {
    NSMutableArray<HeadsetCommand *> *kept = [NSMutableArray array];
    for (HeadsetCommand *command in commands) {
        BOOL repeated = NO;
        for (HeadsetCommand *earlier in kept) repeated = repeated || [earlier sameActionAs:command];
        if (!repeated) [kept addObject:command];
    }
    return kept;
}

+ (NSArray<HeadsetPlugin *> *)plugins:(NSArray<HeadsetPlugin *> *)plugins inOrder:(NSArray<NSString *> *)order {
    return [plugins sortedArrayUsingComparator:^NSComparisonResult(HeadsetPlugin *a, HeadsetPlugin *b) {
        NSUInteger ia = [order indexOfObject:a.identifier ?: @""], ib = [order indexOfObject:b.identifier ?: @""];
        if (ia != ib) return ia < ib ? NSOrderedAscending : NSOrderedDescending;
        NSComparisonResult byName = [(a.name ?: @"").lowercaseString compare:(b.name ?: @"").lowercaseString];
        return byName != NSOrderedSame ? byName : [(a.identifier ?: @"") compare:b.identifier ?: @""];
    }];
}

@end

@interface HeadsetCommandLink ()
@property (nonatomic, readonly) id<HeadsetCommandTransport> session;
@property (nonatomic, readonly) NSUUID *device;
@property (nonatomic, readonly, nullable) L2CAPSocket *socket;
// Bytes from the headphones go to the runner that is using the link, and so does the news that they closed the channel
@property (nonatomic, copy, nullable) void (^received)(NSData *data);
@property (nonatomic, copy, nullable) void (^closedByHeadphones)(uint8_t channel, double durationMs, int result);
// The service bluetoothd said is on the open channel (16-bit UUID); 0 when it did not say, or none is open
@property (nonatomic, readonly) uint16_t service16;
// Diagnostic snapshot of the most recent remote close on this link (cleared on next open)
@property (nonatomic, readonly) uint8_t lastRemoteCloseChannel;
@property (nonatomic, readonly) double lastRemoteCloseDurationMs;
@property (nonatomic, readonly) int lastRemoteCloseResult;
- (void)opened:(uint8_t)channel fd:(int)fd mtu:(uint16_t)mtu service:(uint16_t)service16;
- (void)setChannel:(uint8_t)channel forService:(NSString *)service;
- (void)forgetChannel:(uint8_t)channel;
// Closes the open channel but keeps the channels found (another service's channel is about to open on the same link)
- (void)closeSocket;
// The runner's open requests go through these, so a close while one is unanswered waits for its answer: asked for, given up
// by the runner (no answer in time), answered. settleOpening: says whether the link wants what opened (a close came
// meanwhile, or the request had been given up): then takeAnswer: closes it gracefully (or keeps it for the close that waits)
- (void)beginOpening:(uint8_t)channel;
- (void)abandonOpening:(uint8_t)channel;
- (BOOL)settleOpening:(uint8_t)channel;
- (void)takeAnswer:(uint8_t)channel result:(int)result fd:(int)fd mtu:(uint16_t)mtu service:(uint16_t)service16;
// SDP over the air (the transport's queryRFCOMMChannelsOverAir…) for a command's service, on this link's device: the query is
// the link's while it runs and while its PSM 1 channel closes (hasOpenChannel, closeWithTimeout: ends it). completion as the
// transport gives it; nil channels when it was cancelled
- (void)queryOverAirForServiceUUID:(nullable NSString *)uuidText
                        completion:(void (^)(NSArray<NSNumber *> *_Nullable channels, NSString *detail))completion;
// Ends the query over the air that runs, if any (its runner was cancelled); completion as HeadsetAirQuery's
- (void)cancelAirQueryWithTimeout:(double)timeoutSeconds completion:(nullable dispatch_block_t)completion;
@end

// ClassicSession's query over the air is an SDPOverAirQuery, which ends early as HeadsetAirQuery asks
@interface SDPOverAirQuery (HeadsetCommands) <HeadsetAirQuery>
@end

@implementation SDPOverAirQuery (HeadsetCommands)
@end

// What a command's channel is looked up by: its service, the Serial Port service when it names none
static NSString *ServiceKey(HeadsetCommand *command) {
    return command.serviceUUID.length ? command.serviceUUID : @"spp";
}

static NSString *RemoteCloseDetail(uint8_t channel, double durationMs, int result) {
    NSString *resultPart = result != 0 ? [NSString stringWithFormat:@" (result %d)", result] : @"";
    if (durationMs >= 0 && durationMs < kRapidRemoteCloseMs) {
        return [NSString stringWithFormat:@"RFCOMM channel %u closed by the headphones %.0f ms after opening%@; headset may be rejecting SPP — try restarting the headphones or disconnecting a phone app",
                channel, durationMs, resultPart];
    }
    if (durationMs >= 0) {
        return [NSString stringWithFormat:@"RFCOMM channel %u closed by the headphones after %.0f ms%@",
                channel, durationMs, resultPart];
    }
    return [NSString stringWithFormat:@"RFCOMM channel %u closed by the headphones%@", channel, resultPart];
}

@implementation HeadsetCommandLink {
    NSMutableDictionary<NSString *, NSNumber *> *_channels;   // By service key (ServiceKey): where each was found
    uint8_t _closingChannel;
    NSUInteger _closingToken;
    uint64_t _closeDeadlineTicks;
    NSMutableArray<dispatch_block_t> *_closeCompletions;
    // Count of timed-out or superseded closes per channel, used to absorb late kMsgRFCOMMClosed events after reopen
    NSMutableDictionary<NSNumber *, NSNumber *> *_timedOutCloses;
    uint64_t _openTicks;
    uint8_t _recentRemoteCloseChannel;
    double _recentRemoteCloseDurationMs;
    uint64_t _recentRemoteCloseTicks;
    // An open request bluetoothd has not answered yet (0: none), closes waiting for its answer, requests given up whose
    // answer is closed when it comes
    uint8_t _openingChannel;
    NSUInteger _openWaitGeneration;
    NSMutableArray<dispatch_block_t> *_openWaiters;
    NSMutableSet<NSNumber *> *_abandonedOpens;
    // Channels asked to close aside from _closingChannel (an open answered while another channel was closing), by count, until
    // bluetoothd confirms each; closes waiting for them
    NSMutableDictionary<NSNumber *, NSNumber *> *_sideCloses;
    NSMutableArray<dispatch_block_t> *_sideCloseWaiters;
    // SDP over the air running on this link, or closing its PSM 1 channel
    id<HeadsetAirQuery> _airQuery;
}

- (instancetype)initWithSession:(id<HeadsetCommandTransport>)session device:(NSUUID *)device address:(NSString *)address {
    if ((self = [super init])) {
        _session = session;
        _device = device;
        _address = [address copy];
        _rateLimiter = [[HeadsetRateLimiter alloc] initWithRate:HeadsetFramesPerSecond burst:HeadsetFrameBurst];
        _channels = [NSMutableDictionary dictionary];
        _closeCompletions = [NSMutableArray array];
        _timedOutCloses = [NSMutableDictionary dictionary];
        _openWaiters = [NSMutableArray array];
        _abandonedOpens = [NSMutableSet set];
        _sideCloses = [NSMutableDictionary dictionary];
        _sideCloseWaiters = [NSMutableArray array];
        _lastRemoteCloseDurationMs = -1;
        __weak typeof(self) weakSelf = self;
        _session.rfcommClosedHandler = ^(uint8_t channel, int result) {
            [weakSelf handleRFCOMMClosed:channel result:result];
        };
    }
    return self;
}

- (BOOL)hasOpenChannel {
    return _channel != 0 || _closingChannel != 0 || _openingChannel != 0 || _sideCloses.count > 0 || _airQuery != nil;
}

- (void)beginOpening:(uint8_t)channel {
    if (_openingChannel && _openingChannel != channel) [_abandonedOpens addObject:@(_openingChannel)];
    _openingChannel = channel;
}

- (void)abandonOpening:(uint8_t)channel {
    if (channel != _openingChannel) return;
    [_abandonedOpens addObject:@(channel)];
    _openingChannel = 0;
    _openWaitGeneration++;
    [self runOpenWaiters];
}

- (BOOL)settleOpening:(uint8_t)channel {
    if (channel && channel == _openingChannel) {
        _openingChannel = 0;
        _openWaitGeneration++;
        return _openWaiters.count > 0;
    }
    if ([_abandonedOpens containsObject:@(channel)]) {
        [_abandonedOpens removeObject:@(channel)];
        return YES;
    }
    return NO;
}

- (void)takeAnswer:(uint8_t)channel result:(int)result fd:(int)fd mtu:(uint16_t)mtu service:(uint16_t)service16 {
    if (fd >= 0) {
        if (_openWaiters.count && _channel == 0 && _closingChannel == 0) {
            // A close waits for this answer: it closes the channel as any open one, and hears bluetoothd confirm
            [self opened:channel fd:fd mtu:mtu service:service16];
        } else if (_channel == 0 && _closingChannel == 0) {
            BBLog(@"RFCOMM channel %u opened after it was given up, closing it", channel);
            [self opened:channel fd:fd mtu:mtu service:service16];
            [self closeSocket];
        } else {
            // Another channel is open or closing on this link: this one is closed aside, and a close waits for both
            close(fd);
            [self closeAside:channel];
        }
    }
    [self runOpenWaiters];
}

- (void)closeAside:(uint8_t)channel {
    _sideCloses[@(channel)] = @(_sideCloses[@(channel)].unsignedIntegerValue + 1);
    [_session closeRFCOMM:_device channel:channel];
    // Bounded: a confirmation that never comes does not hold the link open
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kRFCOMMCloseSafetyTimeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (![self takeSideClose:channel]) return;
        BBLog(@"RFCOMM channel %u close did not confirm within %.0f ms, proceeding", channel, kRFCOMMCloseSafetyTimeout * 1000);
        // Absorbed if it comes later
        self->_timedOutCloses[@(channel)] = @(self->_timedOutCloses[@(channel)].unsignedIntegerValue + 1);
    });
}

// One close aside of channel is over (confirmed or given up): NO when there was none
- (BOOL)takeSideClose:(uint8_t)channel {
    NSUInteger count = _sideCloses[@(channel)].unsignedIntegerValue;
    if (!count) return NO;
    _sideCloses[@(channel)] = count > 1 ? @(count - 1) : nil;
    if (!_sideCloses.count && _sideCloseWaiters.count) {
        NSArray<dispatch_block_t> *waiters = [_sideCloseWaiters copy];
        [_sideCloseWaiters removeAllObjects];
        for (dispatch_block_t waiter in waiters) waiter();
    }
    return YES;
}

// completion once every close aside is over, or after timeoutSeconds; at once when there is none or timeoutSeconds <= 0
- (void)whenSideClosesEndWithTimeout:(double)timeoutSeconds completion:(dispatch_block_t)completion {
    if (!_sideCloses.count || timeoutSeconds <= 0) {
        completion();
        return;
    }
    __block BOOL ran = NO;
    dispatch_block_t once = ^{
        if (ran) return;
        ran = YES;
        completion();
    };
    [_sideCloseWaiters addObject:once];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), once);
}

- (void)queryOverAirForServiceUUID:(NSString *)uuidText completion:(void (^)(NSArray<NSNumber *> *, NSString *))completion {
    __block BOOL ended = NO;
    __block id<HeadsetAirQuery> query = nil;
    __weak typeof(self) weakSelf = self;
    query = [_session queryRFCOMMChannelsOverAirForServiceUUID:uuidText device:_device address:_address
                                                    completion:^(NSArray<NSNumber *> *channels, NSString *detail) {
        ended = YES;
        typeof(self) strongSelf = weakSelf;
        if (strongSelf && query && strongSelf->_airQuery == query) strongSelf->_airQuery = nil;
        query = nil;
        completion(channels, detail);
    }];
    if (!ended) _airQuery = query;
}

- (void)cancelAirQueryWithTimeout:(double)timeoutSeconds completion:(dispatch_block_t)completion {
    if (!_airQuery) {
        if (completion) completion();
        return;
    }
    BBLog(@"SDP over the air to %@ cut short: closing its L2CAP channel", _address);
    [_airQuery cancelWithTimeout:timeoutSeconds completion:completion];
}

- (void)runOpenWaiters {
    if (!_openWaiters.count) return;
    NSArray<dispatch_block_t> *waiters = [_openWaiters copy];
    [_openWaiters removeAllObjects];
    for (dispatch_block_t waiter in waiters) waiter();
}

- (void)scheduleOpenWaitTimeout {
    NSUInteger generation = _openWaitGeneration;
    // Bounded (kOpenSettleOnCloseSeconds): holds the link so the closes waiting are always answered
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kOpenSettleOnCloseSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_openWaitGeneration != generation || !self->_openingChannel) return;
        BBLog(@"RFCOMM channel %u: the open request was not answered within %.0f ms of closing, closing without it", self->_openingChannel,
            kOpenSettleOnCloseSeconds * 1000);
        [self abandonOpening:self->_openingChannel];
    });
}

- (uint8_t)channelForService:(NSString *)service {
    return (uint8_t)_channels[service].unsignedIntValue;
}

- (void)setChannel:(uint8_t)channel forService:(NSString *)service {
    _channels[service] = channel ? @(channel) : nil;
}

// A channel that would not open: the next command for its service looks it up again
- (void)forgetChannel:(uint8_t)channel {
    for (NSString *service in _channels.allKeys) {
        if (_channels[service].unsignedIntValue == channel) [_channels removeObjectForKey:service];
    }
}

- (void)scheduleCloseTimeout:(double)timeoutSeconds token:(NSUInteger)token logTimeout:(BOOL)logTimeout {
    uint64_t deadline = mach_absolute_time() + BBSecondsToTicks(timeoutSeconds);
    if (_closeDeadlineTicks && deadline >= _closeDeadlineTicks) return;
    _closeDeadlineTicks = deadline;
    double timeoutMs = timeoutSeconds * 1000.0;
    // Bounded one-shot timer (<= 0.5 s): strongly capture self so caller-provided close completions always fire even if
    // the caller releases its reference to the link while waiting for close confirmation
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self finishGracefulCloseForToken:token timedOut:YES logTimeout:logTimeout timeoutMs:timeoutMs];
    });
}

- (void)finishGracefulCloseForToken:(NSUInteger)token timedOut:(BOOL)timedOut logTimeout:(BOOL)logTimeout timeoutMs:(double)timeoutMs {
    if (_closingChannel == 0 || _closingToken != token) return;
    uint8_t ch = _closingChannel;
    _closingChannel = 0;
    _closingToken++;
    _closeDeadlineTicks = 0;
    if (timedOut) {
        _timedOutCloses[@(ch)] = @(_timedOutCloses[@(ch)].unsignedIntegerValue + 1);
        if (logTimeout) {
            BBLog(@"RFCOMM channel %u close did not confirm within %.0f ms, proceeding", ch, timeoutMs);
        }
    } else {
        [_timedOutCloses removeObjectForKey:@(ch)];
    }
    NSArray<dispatch_block_t> *completions = [_closeCompletions copy];
    [_closeCompletions removeAllObjects];
    for (dispatch_block_t completion in completions) completion();
}

- (void)handleRFCOMMClosed:(uint8_t)channel result:(int)result {
    if (_closingChannel && channel == _closingChannel) {
        BBLog(@"RFCOMM channel %u closed (result %d)", channel, result);
        [self finishGracefulCloseForToken:_closingToken timedOut:NO logTimeout:NO timeoutMs:0];
        return;
    }
    if ([self takeSideClose:channel]) {
        BBLog(@"RFCOMM channel %u closed (result %d)", channel, result);
        return;
    }
    NSUInteger stale = _timedOutCloses[@(channel)].unsignedIntegerValue;
    if (stale > 0) {
        _timedOutCloses[@(channel)] = stale > 1 ? @(stale - 1) : nil;
        BBLog(@"Ignoring late RFCOMM channel %u close confirmation (result %d) from an earlier timed-out close", channel, result);
        return;
    }
    if (_channel && channel == _channel) {
        double durationMs = _openTicks ? BBTicksToSeconds(mach_absolute_time() - _openTicks) * 1000.0 : -1;
        _lastRemoteCloseChannel = channel;
        _lastRemoteCloseDurationMs = durationMs;
        _lastRemoteCloseResult = result;
        _recentRemoteCloseChannel = 0;
        NSString *detail = RemoteCloseDetail(channel, durationMs, result);
        BBLog(@"%@", detail);
        [HeadsetDiagnosticsLog.sharedLog recordNote:detail address:_address];
        _socket.closedHandler = nil;
        _socket.packetHandler = nil;
        [_socket close];
        _socket = nil;
        _channel = 0;
        _service16 = 0;
        _openTicks = 0;
        // The link may have gone with it (the next connection can list the services on other channels): looked up again
        [_channels removeAllObjects];
        void (^closed)(uint8_t, double, int) = self.closedByHeadphones;
        if (closed) closed(channel, durationMs, result);
        return;
    }
    if (_recentRemoteCloseChannel == channel && BBTicksToSeconds(mach_absolute_time() - _recentRemoteCloseTicks) < 2.0) {
        _lastRemoteCloseResult = result;
        double durationMs = _recentRemoteCloseDurationMs;
        _recentRemoteCloseChannel = 0;
        NSString *detail = RemoteCloseDetail(channel, durationMs, result);
        BBLog(@"%@ (confirmed by bluetoothd)", detail);
        [HeadsetDiagnosticsLog.sharedLog recordNote:detail address:_address];
    }
}

- (void)opened:(uint8_t)channel fd:(int)fd mtu:(uint16_t)mtu service:(uint16_t)service16 {
    [self closeSocket];
    if (_closingChannel == channel) {
        [self finishGracefulCloseForToken:_closingToken timedOut:NO logTimeout:NO timeoutMs:0];
    }
    _channel = channel;
    _service16 = service16;
    _openTicks = mach_absolute_time();
    _recentRemoteCloseChannel = 0;
    _lastRemoteCloseChannel = 0;
    _lastRemoteCloseDurationMs = -1;
    _lastRemoteCloseResult = 0;
    _socket = [[L2CAPSocket alloc] initWithFD:fd outMTU:mtu];
    __weak typeof(self) weakSelf = self;
    _socket.packetHandler = ^(NSData *data) {
        NSUInteger shown = MIN(data.length, kLoggedAnswerBytes);
        BBLog(@"← RFCOMM %u: %@%@", channel, BBHex(data.bytes, shown),
            data.length > shown ? [NSString stringWithFormat:@" … (%lu bytes)", (unsigned long)data.length] : @"");
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        [HeadsetDiagnosticsLog.sharedLog recordFrame:data direction:HeadsetTrafficReceived address:strongSelf->_address note:[NSString stringWithFormat:@"RFCOMM %u", channel]];
        void (^received)(NSData *) = strongSelf.received;
        if (received) received(data);
    };
    _socket.closedHandler = ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_channel != channel) return;
        double durationMs = strongSelf->_openTicks ? BBTicksToSeconds(mach_absolute_time() - strongSelf->_openTicks) * 1000.0 : -1;
        [strongSelf->_timedOutCloses removeObjectForKey:@(channel)];
        strongSelf->_lastRemoteCloseChannel = channel;
        strongSelf->_lastRemoteCloseDurationMs = durationMs;
        strongSelf->_lastRemoteCloseResult = 0;
        strongSelf->_recentRemoteCloseChannel = channel;
        strongSelf->_recentRemoteCloseDurationMs = durationMs;
        strongSelf->_recentRemoteCloseTicks = mach_absolute_time();
        NSString *detail = RemoteCloseDetail(channel, durationMs, 0);
        BBLog(@"%@", detail);
        [HeadsetDiagnosticsLog.sharedLog recordNote:detail address:strongSelf->_address];
        strongSelf->_socket = nil;
        strongSelf->_channel = 0;
        strongSelf->_service16 = 0;
        strongSelf->_openTicks = 0;
        // The link may have gone with it (the next connection can list the services on other channels): looked up again
        [strongSelf->_channels removeAllObjects];
        void (^closed)(uint8_t, double, int) = strongSelf.closedByHeadphones;
        if (closed) closed(channel, durationMs, 0);
    };
}

- (void)close {
    [self closeWithTimeout:0 completion:nil];
}

- (void)closeWithTimeout:(double)timeoutSeconds completion:(nullable dispatch_block_t)completion {
    // The channels found belong to this connection: after a reconnect the headphones may list the services elsewhere
    [_channels removeAllObjects];
    if (_openingChannel) {
        // What the open request opens has to be closed too: first its answer, then the close as below
        BOOL waits = timeoutSeconds > 0 && completion;
        dispatch_block_t then = waits ? [completion copy] : nil;
        [_openWaiters addObject:[^{ [self closeWithTimeout:timeoutSeconds completion:then]; } copy]];
        [self scheduleOpenWaitTimeout];
        if (!waits && completion) completion();
        return;
    }
    if (!_airQuery && !_sideCloses.count) {
        [self closeRFCOMMWithTimeout:timeoutSeconds completion:completion];
        return;
    }
    // Everything this link has open or closing is waited for: the query over the air (ended now), the channels closing aside,
    // and the channel open or closing
    dispatch_block_t part = nil;
    if (completion) {
        __block NSInteger pending = 1 + (_airQuery ? 1 : 0) + (_sideCloses.count ? 1 : 0);
        dispatch_block_t then = [completion copy];
        part = ^{
            if (--pending == 0) then();
        };
    }
    BOOL sides = _sideCloses.count > 0;
    if (_airQuery) [self cancelAirQueryWithTimeout:timeoutSeconds completion:part];
    if (sides && part) [self whenSideClosesEndWithTimeout:timeoutSeconds completion:part];
    [self closeRFCOMMWithTimeout:timeoutSeconds completion:part];
}

- (void)closeRFCOMMWithTimeout:(double)timeoutSeconds completion:(nullable dispatch_block_t)completion {
    if (_channel == 0 && _closingChannel == 0) {
        if (completion) completion();
        return;
    }
    if (_channel == 0 && _closingChannel != 0) {
        if (timeoutSeconds <= 0) {
            if (completion) completion();
            return;
        }
        if (completion) [_closeCompletions addObject:[completion copy]];
        [self scheduleCloseTimeout:timeoutSeconds token:_closingToken logTimeout:YES];
        return;
    }
    uint8_t previousClosing = _closingChannel;
    if (previousClosing != 0 && previousClosing != _channel) {
        // Previous channel's close confirmation has not arrived yet; absorb it if it arrives later
        _timedOutCloses[@(previousClosing)] = @(_timedOutCloses[@(previousClosing)].unsignedIntegerValue + 1);
    }
    uint8_t ch = _channel;
    _socket.closedHandler = nil;
    _socket.packetHandler = nil;
    [_socket close];
    _socket = nil;
    _channel = 0;
    _service16 = 0;
    _openTicks = 0;
    _closingChannel = ch;
    _closeDeadlineTicks = 0;
    NSUInteger token = ++_closingToken;
    if (timeoutSeconds > 0 && completion) {
        [_closeCompletions addObject:[completion copy]];
    }
    [_session closeRFCOMM:_device channel:ch];
    if (_closingChannel == ch && _closingToken == token) {
        if (timeoutSeconds > 0) {
            [self scheduleCloseTimeout:timeoutSeconds token:token logTimeout:YES];
        } else if (_closeCompletions.count > 0) {
            [self scheduleCloseTimeout:kRFCOMMGracefulCloseTimeout token:token logTimeout:YES];
        } else {
            [self scheduleCloseTimeout:kRFCOMMCloseSafetyTimeout token:token logTimeout:NO];
        }
    }
    if (timeoutSeconds <= 0 && completion) {
        completion();
    }
}

- (void)closeSocket {
    if (!_channel) return;
    uint8_t previousClosing = _closingChannel;
    if (previousClosing != 0 && previousClosing != _channel) {
        _timedOutCloses[@(previousClosing)] = @(_timedOutCloses[@(previousClosing)].unsignedIntegerValue + 1);
    }
    uint8_t ch = _channel;
    _socket.closedHandler = nil;
    _socket.packetHandler = nil;
    [_socket close];
    _socket = nil;
    _channel = 0;
    _service16 = 0;
    _openTicks = 0;
    _closingChannel = ch;
    _closeDeadlineTicks = 0;
    NSUInteger token = ++_closingToken;
    [_session closeRFCOMM:_device channel:ch];
    if (_closingChannel == ch && _closingToken == token) {
        if (_closeCompletions.count > 0) {
            [self scheduleCloseTimeout:kRFCOMMGracefulCloseTimeout token:token logTimeout:YES];
        } else {
            [self scheduleCloseTimeout:kRFCOMMCloseSafetyTimeout token:token logTimeout:NO];
        }
    }
}

@end

@implementation ClassicSession (HeadsetCommands)

- (void)resolveRFCOMMChannelForServiceUUID:(NSString *)uuidText address:(NSString *)address
                                completion:(void (^)(uint8_t, NSString *))completion {
    [self lookupRecordForAddress:address completion:^(ClassicDeviceRecord *record) {
        uint8_t channel = uuidText.length ? [record rfcommChannelForServiceUUID:uuidText] : [record rfcommChannelForService:HeadsetCommandSerialPortService];
        completion(channel, channel ? nil : record ? record.rfcommServicesDescription : @"(bluetoothd did not say)");
    }];
}

- (id<HeadsetAirQuery>)queryRFCOMMChannelsOverAirForServiceUUID:(NSString *)uuidText device:(NSUUID *)device address:(NSString *)address
                                                      completion:(void (^)(NSArray<NSNumber *> *, NSString *))completion {
    NSData *uuid = [SDPLookupBytes serviceUUIDFromText:uuidText];
    if (!uuid) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, @"the service UUID cannot be asked for"); });
        return nil;
    }
    return [self queryRFCOMMChannelsOverAirForServiceUUID:uuid device:device timeout:SDPLookupDefaultTimeout completion:completion];
}

- (void)checkLinkForAddress:(NSString *)address completion:(void (^)(NSUUID *, BOOL, NSString *))completion {
    [self lookupRecordForAddress:address completion:^(ClassicDeviceRecord *record) {
        // 2 while a link is up (see linkStateForAddress:); without one a channel request would fail anyway
        completion(record.device, record.linkState == 2, record ? record.rfcommServicesDescription : @"(bluetoothd did not say)");
    }];
}

@end

@interface HeadsetCommandRunner ()
- (void)cancelWithTimeout:(double)timeoutSeconds completion:(nullable dispatch_block_t)completion;
@end

@implementation HeadsetCommandRunner {
    HeadsetCommandLink *_link;
    BOOL _ownsLink;
    NSArray<HeadsetCommand *> *_commands;
    void (^_completion)(NSUInteger);
    NSMutableDictionary<NSString *, NSNumber *> *_outcomes;
    NSUInteger _index;
    NSUInteger _sent;
    // Channels that could not be opened, and why: later commands for them fail without trying again
    NSMutableDictionary<NSNumber *, NSNumber *> *_refused;
    // A refused channel was looked up over the air (SDP) once already: never twice in one batch
    BOOL _airRefreshUsed;
    NSUInteger _openAttempts;
    NSUInteger _openGeneration;
    // The command being run
    NSUInteger _step;
    NSUInteger _attempt;       // 0 for the first run, up to the command's retries
    BOOL _wrote;               // Some run of it handed bytes to the channel
    BOOL _matched;             // An expect step of this run got its answer
    BOOL _expecting;           // An expect step is waiting for bytes
    NSUInteger _stepGeneration;   // Timers of a step that has been left do nothing
    NSMutableData *_received;  // What the headphones sent since the last send step
    BOOL _cancelled;
    BOOL _finished;
    // The command being run: why its last run failed, what it wrote last, what the last expect matched in
    HeadsetFailureKind _failure;
    NSString *_failureDetail;
    NSData *_lastSent;
    NSData *_reply;
    NSMutableDictionary<NSString *, HeadsetCommandReport *> *_reports;
}

- (instancetype)initWithSession:(id<HeadsetCommandTransport>)session device:(NSUUID *)device address:(NSString *)address
                       commands:(NSArray<HeadsetCommand *> *)commands {
    self = [self initWithLink:[[HeadsetCommandLink alloc] initWithSession:session device:device address:address] commands:commands];
    if (self) _ownsLink = YES;
    return self;
}

- (instancetype)initWithLink:(HeadsetCommandLink *)link commands:(NSArray<HeadsetCommand *> *)commands {
    if ((self = [super init])) {
        _link = link;
        _commands = [[NSArray alloc] initWithArray:commands copyItems:YES];
        _outcomes = [NSMutableDictionary dictionary];
        _reports = [NSMutableDictionary dictionary];
        _received = [NSMutableData data];
        _refused = [NSMutableDictionary dictionary];
    }
    return self;
}

- (NSDictionary<NSString *, HeadsetCommandReport *> *)reports {
    return [_reports copy];
}

- (void)failWith:(HeadsetFailureKind)kind detail:(NSString *)detail {
    _failure = kind;
    _failureDetail = detail;
}

- (void)runWithCompletion:(void (^)(NSUInteger))completion {
    _completion = [completion copy];
    __weak typeof(self) weakSelf = self;
    [_link.session whenReady:^{ [weakSelf startCommand]; }];
}

- (NSUInteger)sent {
    return _sent;
}

- (NSDictionary<NSString *, NSNumber *> *)outcomes {
    return [_outcomes copy];
}

- (void)cancel {
    if (_cancelled || _finished) return;
    _cancelled = YES;
    _completion = nil;
    // A query over the air for this runner ends with it (on a link of its own, closing the link does that too)
    if (!_ownsLink) [_link cancelAirQueryWithTimeout:0 completion:nil];
    [self closeChannel];
}

- (void)detachLink {
    _openGeneration++;
    _link.received = nil;
    _link.closedByHeadphones = nil;
}

- (void)closeChannel {
    [self detachLink];
    // A link that outlives this runner keeps its channel: the next runner uses it (see HeadsetCommandLink)
    if (_ownsLink) [_link close];
}

- (void)cancelWithTimeout:(double)timeoutSeconds completion:(nullable dispatch_block_t)completion {
    if (!_cancelled && !_finished) {
        _cancelled = YES;
        _completion = nil;
        [self detachLink];
    }
    if (_ownsLink) {
        [_link closeWithTimeout:timeoutSeconds completion:completion];
        return;
    }
    [_link cancelAirQueryWithTimeout:timeoutSeconds completion:completion];
}

- (void)finish {
    if (_cancelled || _finished) return;
    _finished = YES;
    void (^completion)(NSUInteger) = _completion;
    _completion = nil;
    NSUInteger sent = _sent;
    [self detachLink];
    if (_ownsLink) {
        [_link closeWithTimeout:kRFCOMMGracefulCloseTimeout completion:^{
            if (completion) completion(sent);
        }];
        return;
    }
    if (completion) completion(sent);
}

- (BOOL)stopped {
    return _cancelled || _finished;
}

- (NSString *)label:(HeadsetCommand *)command {
    return command.name.length ? [NSString stringWithFormat:@"Headset command %lu (%@)", (unsigned long)_index + 1, command.name]
                               : [NSString stringWithFormat:@"Headset command %lu", (unsigned long)_index + 1];
}

- (void)after:(double)seconds do:(void (^)(HeadsetCommandRunner *runner))block {
    NSUInteger generation = _stepGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0, seconds) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || [strongSelf stopped] || strongSelf->_stepGeneration != generation) return;
        block(strongSelf);
    });
}

- (void)conclude:(HeadsetCommandOutcome)outcome {
    HeadsetCommand *command = _commands[_index];
    _stepGeneration++;
    _expecting = NO;
    if (_wrote) _sent++;
    HeadsetFailureKind failure = outcome == HeadsetCommandOutcomeFailed || outcome == HeadsetCommandOutcomeNotRun ? _failure : HeadsetFailureNone;
    HeadsetCommandReport *report = [HeadsetCommandReport reportWithOutcome:outcome failure:failure detail:failure != HeadsetFailureNone ? _failureDetail : nil
                                                                      sent:_lastSent reply:_reply attempts:_wrote || _attempt ? _attempt + 1 : 0];
    if (command.identifier.length) {
        _outcomes[command.identifier] = @(outcome);
        _reports[command.identifier] = report;
    }
    BBLog(@"%@: %@", [self label:command], report);
    [HeadsetDiagnosticsLog.sharedLog recordNote:[NSString stringWithFormat:@"%@: %@", command.name.length ? command.name : command.identifier, report] address:_link.address];
    _index++;
    // Not from inside the step that ended it: commands that conclude at once would nest
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf startCommand]; });
}

- (void)startCommand {
    if ([self stopped]) return;
    if (_index >= _commands.count) {
        [self finish];
        return;
    }
    HeadsetCommand *command = _commands[_index];
    _attempt = 0;
    _wrote = NO;
    _openAttempts = 0;
    _failure = HeadsetFailureNone;
    _failureDetail = nil;
    _lastSent = nil;
    _reply = nil;
    if (command.condition) {
        HeadsetState *state = _stateProvider ? _stateProvider() : nil;
        if (!state || ![command.condition holdsIn:state]) {
            BBLog(@"%@: its condition %@ does not hold%@", [self label:command], command.condition.summary, state ? @"" : @" (nothing is known about the connection)");
            [self conclude:HeadsetCommandOutcomeNotRun];
            return;
        }
    }
    if (command.delay > 0) {
        _stepGeneration++;
        [self after:MIN(command.delay, HeadsetCommandMaxDelaySeconds) do:^(HeadsetCommandRunner *runner) { [runner openThenRun]; }];
        return;
    }
    [self openThenRun];
}

- (void)openThenRun {
    if ([self stopped]) return;
    HeadsetCommand *command = _commands[_index];
    uint8_t channel = command.channel;
    if (!channel) {
        // Where its service was found on this link: a channel that is open is used without asking bluetoothd (slider writes
        // come one after another on it); otherwise the lookup goes off the main queue's back, never blocking it
        NSString *service = ServiceKey(command);
        channel = [_link channelForService:service];
        if (!channel) {
            [self lookUpChannelOf:command service:service];
            return;
        }
    }
    [self openChannel:channel];
}

- (void)lookUpChannelOf:(HeadsetCommand *)command service:(NSString *)service {
    NSUInteger generation = _openGeneration, index = _index;
    __weak typeof(self) weakSelf = self;
    HeadsetCommandLink *link = _link;
    [link.session resolveRFCOMMChannelForServiceUUID:command.serviceUUID.length ? command.serviceUUID : nil address:link.address
                                          completion:^(uint8_t channel, NSString *listed) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || [strongSelf stopped] || strongSelf->_openGeneration != generation || strongSelf->_index != index) return;
        if (!channel) {
            BBLog(@"%@: the headphones list no RFCOMM channel for %@ (they list: %@)", [strongSelf label:command], command.target, listed ?: @"?");
            [strongSelf failWith:HeadsetFailureServiceMissing detail:[NSString stringWithFormat:@"no RFCOMM channel for %@", command.target]];
            [strongSelf conclude:HeadsetCommandOutcomeFailed];
            return;
        }
        [link setChannel:channel forService:service];
        [strongSelf openChannel:channel];
    }];
}

// A plugin's command on a channel that carries a service plugins may not write to (a hands-free, headset, AVRCP or A2DP
// service: the plugin named it by channel number, or the headphones moved it there): refused, whatever the plugin file said
- (BOOL)refuseForbiddenService:(uint16_t)service16 channel:(uint8_t)channel command:(HeadsetCommand *)command {
    if (!service16 || !IsForbiddenService16(service16) || !IsPluginCommand(command)) return NO;
    BBLog(@"%@: RFCOMM channel %u carries service 0x%04X, which plugins may not write to", [self label:command], channel, service16);
    _refused[@(channel)] = @(HeadsetFailurePluginInvalid);
    [self failWith:HeadsetFailurePluginInvalid detail:[NSString stringWithFormat:@"RFCOMM channel %u carries service 0x%04X, which plugins may not write to", channel, service16]];
    [self conclude:HeadsetCommandOutcomeFailed];
    return YES;
}

- (void)openChannel:(uint8_t)channel {
    HeadsetCommand *command = _commands[_index];
    NSNumber *refusal = _refused[@(channel)];
    if (refusal) {
        HeadsetFailureKind kind = (HeadsetFailureKind)refusal.integerValue;
        BBLog(@"%@: RFCOMM channel %u could not be opened", [self label:command], channel);
        [self failWith:kind detail:kind == HeadsetFailurePluginInvalid
            ? [NSString stringWithFormat:@"RFCOMM channel %u carries a service plugins may not write to", channel]
            : [NSString stringWithFormat:@"RFCOMM channel %u could not be opened", channel]];
        [self conclude:HeadsetCommandOutcomeFailed];
        return;
    }
    if (_link.channel == channel && _link.socket) {
        if ([self refuseForbiddenService:_link.service16 channel:channel command:command]) return;
        [self listen];
        [self runSteps];
        return;
    }
    // Another channel than the one that is open: one at a time
    _openGeneration++;
    [_link closeSocket];
    _openAttempts++;
    NSUInteger generation = _openGeneration;
    __weak typeof(self) weakSelf = self;
    HeadsetCommandLink *link = _link;
    [link beginOpening:channel];
    [link.session openRFCOMM:link.device channel:channel handler:^(int result, uint16_t mtu, uint16_t service16, int fd) {
        BOOL linkWantsIt = [link settleOpening:channel];
        typeof(self) strongSelf = weakSelf;
        if (linkWantsIt || !strongSelf || strongSelf->_openGeneration != generation || [strongSelf stopped]) {
            // An answer that came after the request was given up, or while the link is being closed: nobody uses this
            // channel, and the link closes it gracefully (the close waiting for it hears bluetoothd confirm)
            [link takeAnswer:channel result:result fd:fd mtu:mtu service:service16];
            return;
        }
        [strongSelf channel:channel opened:result mtu:mtu service:service16 fd:fd];
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kOpenTimeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_openGeneration != generation || [strongSelf stopped]) return;
        strongSelf->_openGeneration++;
        // Its answer may still come: the link closes what it opens then
        [link abandonOpening:channel];
        [strongSelf channel:channel opened:-1 mtu:0 service:0 fd:-1];
    });
}

- (void)channel:(uint8_t)channel opened:(int)result mtu:(uint16_t)mtu service:(uint16_t)service16 fd:(int)fd {
    _openGeneration++;
    HeadsetCommand *command = _commands[_index];
    if (result != 0) {
        NSString *why = result == -1 ? [NSString stringWithFormat:@"no answer within %.0f s", kOpenTimeout]
                      : result == kChannelBusy ? [NSString stringWithFormat:@"result %d, refused: the channel is in use, or the service is no longer on it", result]
                      : [NSString stringWithFormat:@"result %d", result];
        // A channel macOS holds stays held, and an unanswered request may still be pending in bluetoothd
        if (result != kChannelBusy && result != -1 && _openAttempts < kOpenAttempts) {
            BBLog(@"%@: RFCOMM channel %u did not open (%@), trying again", [self label:command], channel, why);
            // Forget any cached service channel before retrying so a shifted SDP channel is re-queried
            [_link forgetChannel:channel];
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kOpenRetryInterval * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf openThenRun]; });
            return;
        }
        if (result == kChannelBusy && [self refreshRefusedChannel:channel overAirFor:command]) return;
        [self channel:channel refused:result why:why];
        return;
    }
    if (IsForbiddenService16(service16) && IsPluginCommand(command)) {
        // Closed at once: nothing of the plugin's goes to it
        close(fd);
        [_link.session closeRFCOMM:_link.device channel:channel];
        [_link forgetChannel:channel];
        [self refuseForbiddenService:service16 channel:channel command:command];
        return;
    }
    [_link opened:channel fd:fd mtu:mtu service:service16];
    BBLog(@"Opened RFCOMM channel %u for headset commands (service %@, MTU %u)", channel,
        service16 ? [NSString stringWithFormat:@"0x%04X", service16] : @"not reported", mtu);
    [self listen];
    [self runSteps];
}

// The channel did not open: commands for it in this batch fail without asking again
- (void)channel:(uint8_t)channel refused:(int)result why:(NSString *)why {
    HeadsetCommand *command = _commands[_index];
    BBLog(@"%@: RFCOMM channel %u did not open (%@)", [self label:command], channel, why);
    [_link forgetChannel:channel];
    HeadsetFailureKind kind = result == -1 ? HeadsetFailureOpenTimeout : HeadsetFailureChannelRefused;
    _refused[@(channel)] = @(kind);
    [self failWith:kind detail:[NSString stringWithFormat:@"RFCOMM channel %u: %@", channel, why]];
    [self conclude:HeadsetCommandOutcomeFailed];
}

// Result 913 on a channel found by the command's service: the headphones may have moved the service since bluetoothd last
// looked (Qualcomm ADK headphones such as the Focal Bathys move their Serial Port record between channels each time its
// channel is closed, and bluetoothd's list is as old as the link). Ask the headphones themselves over SDP (SDPLookup.h) and
// try once on the channel they name. Once per batch at most: a second refusal is final, so this can never loop. Not for a
// channel the command names by number (the plugin said where), nor for a service plugins may not write to. NO when it does
// not apply (the caller fails the command as before)
- (BOOL)refreshRefusedChannel:(uint8_t)refused overAirFor:(HeadsetCommand *)command {
    if (_airRefreshUsed || command.channel != 0) return NO;
    id<HeadsetCommandTransport> session = _link.session;
    if (![session respondsToSelector:@selector(queryRFCOMMChannelsOverAirForServiceUUID:device:address:completion:)]) return NO;
    if (![SDPLookupBytes serviceUUIDFromText:command.serviceUUID] || IsForbiddenService(command.serviceUUID)) return NO;
    _airRefreshUsed = YES;
    NSString *service = ServiceKey(command);
    [_link forgetChannel:refused];
    BBLog(@"%@: RFCOMM channel %u refused (result %d) where bluetoothd lists %@; asking the headphones over SDP where it is now",
        [self label:command], refused, kChannelBusy, command.target);
    NSUInteger generation = _openGeneration, index = _index;
    __weak typeof(self) weakSelf = self;
    HeadsetCommandLink *link = _link;
    // One channel per session and device at a time: whatever this link was closing has to be gone before PSM 1 opens
    [link closeWithTimeout:kRFCOMMGracefulCloseTimeout completion:^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || [strongSelf stopped] || strongSelf->_openGeneration != generation || strongSelf->_index != index) return;
        [link queryOverAirForServiceUUID:command.serviceUUID.length ? command.serviceUUID : nil
                              completion:^(NSArray<NSNumber *> *channels, NSString *detail) {
            typeof(self) innerSelf = weakSelf;
            if (!innerSelf || [innerSelf stopped] || innerSelf->_openGeneration != generation || innerSelf->_index != index) return;
            uint8_t fresh = 0;
            for (NSNumber *channel in channels) {
                unsigned value = channel.unsignedIntValue;
                if (value >= 1 && value <= 30 && value != refused) {
                    fresh = (uint8_t)value;
                    break;
                }
            }
            if (!fresh) {
                NSString *why = !channels ? [NSString stringWithFormat:@"result %d, refused; SDP over the air failed: %@", kChannelBusy, detail]
                              : channels.count ? [NSString stringWithFormat:@"result %d, refused; SDP over the air still names channel %u (%@)", kChannelBusy, refused, detail]
                              : [NSString stringWithFormat:@"result %d, refused; SDP over the air lists no RFCOMM channel for %@ (%@)", kChannelBusy, command.target, detail];
                [innerSelf channel:refused refused:kChannelBusy why:why];
                return;
            }
            BBLog(@"%@: SDP over the air: %@ is on RFCOMM channel %u now, not %u (%@); trying it", [innerSelf label:command], command.target,
                fresh, refused, detail);
            [HeadsetDiagnosticsLog.sharedLog recordNote:[NSString stringWithFormat:@"%@ moved from RFCOMM channel %u to %u (SDP over the air)",
                                                         command.target, refused, fresh] address:link.address];
            [innerSelf->_refused removeObjectForKey:@(refused)];
            [link setChannel:fresh forService:service];
            [innerSelf openChannel:fresh];
        }];
    }];
    return YES;
}

- (void)listen {
    __weak typeof(self) weakSelf = self;
    _link.received = ^(NSData *data) { [weakSelf received:data]; };
    _link.closedByHeadphones = ^(uint8_t channel, double durationMs, int result) {
        [weakSelf channelClosed:channel durationMs:durationMs result:result];
    };
}

// The headphones closed the channel while a command was under way: what it waits for will not come
- (void)channelClosed:(uint8_t)channel durationMs:(double)durationMs result:(int)result {
    if ([self stopped] || _index >= _commands.count) return;
    NSString *detail = RemoteCloseDetail(channel, durationMs, result);
    BBLog(@"%@: %@", [self label:_commands[_index]], detail);
    if (!_expecting) return;
    [self failWith:HeadsetFailureChannelClosed detail:detail];
    [self stepsDone:NO];
}

- (void)received:(NSData *)data {
    if ([self stopped]) return;
    [_received appendData:data];
    if (_received.length > kReceivedLimit) [_received replaceBytesInRange:NSMakeRange(0, _received.length - kReceivedLimit) withBytes:NULL length:0];
    if (!_expecting || _index >= _commands.count) return;
    HeadsetCommandStep *step = _commands[_index].steps[_step];
    if (step.nackPattern.length && [HeadsetCommandStep pattern:step.nackPattern matches:_received]) {
        BBLog(@"%@: the headphones refused (\"%@\")", [self label:_commands[_index]], step.nackPattern);
        _reply = [_received copy];
        [self failWith:HeadsetFailureNack detail:[NSString stringWithFormat:@"the answer matched the refusal \"%@\"", step.nackPattern]];
        [self stepsDone:NO];
        return;
    }
    if (![HeadsetCommandStep pattern:step.pattern matches:_received]) return;
    _expecting = NO;
    _stepGeneration++;
    _matched = YES;
    _reply = [_received copy];
    _step++;
    [self doStep];
}

- (void)runSteps {
    _step = 0;
    _matched = NO;
    _expecting = NO;
    _stepGeneration++;
    _received.length = 0;
    [self doStep];
}

- (void)doStep {
    if ([self stopped]) return;
    HeadsetCommand *command = _commands[_index];
    while (_step < command.steps.count) {
        HeadsetCommandStep *step = command.steps[_step];
        if (step.kind == HeadsetStepSend) {
            if (!_link.socket) {
                NSString *detail = _link.lastRemoteCloseChannel
                    ? RemoteCloseDetail(_link.lastRemoteCloseChannel, _link.lastRemoteCloseDurationMs, _link.lastRemoteCloseResult)
                    : @"the channel was closed before the bytes could be written";
                BBLog(@"%@: %@", [self label:command], detail);
                [self failWith:HeadsetFailureChannelClosed detail:detail];
                [self stepsDone:NO];
                return;
            }
            // Frames go out at most HeadsetFramesPerSecond: the channel shares the radio link with the audio stream
            double now = MonotonicSeconds();
            double wait = [_link.rateLimiter waitAt:now];
            if (wait > 0) {
                _stepGeneration++;
                [self after:wait do:^(HeadsetCommandRunner *runner) { [runner doStep]; }];
                return;
            }
            NSData *payload = step.payload;
            if (step.recipe.usesSequence) {
                NSString *problem = nil;
                payload = [step.recipe bytesWithSequence:_link.nextSequence error:&problem];
                if (!payload) {
                    BBLog(@"%@: the frame cannot be made (%@)", [self label:command], problem);
                    [self failWith:HeadsetFailurePluginInvalid detail:problem ?: @"the frame cannot be made"];
                    [self stepsDone:NO];
                    return;
                }
                _link.nextSequence++;
            }
            if (_link.socket.outMTU && payload.length > _link.socket.outMTU) {
                BBLog(@"%@: %lu bytes are more than the channel carries in one frame (%u); not sent", [self label:command],
                    (unsigned long)payload.length, _link.socket.outMTU);
                [self failWith:HeadsetFailureWriteFailed detail:[NSString stringWithFormat:@"%lu bytes are more than the channel's MTU (%u)",
                    (unsigned long)payload.length, _link.socket.outMTU]];
                [self stepsDone:NO];
                return;
            }
            [_link.rateLimiter takeAt:now];
            _received.length = 0;
            _lastSent = payload;
            if (![_link.socket send:payload]) {
                int code = errno;
                uint8_t ch = _link.channel;
                BBLog(@"%@: writing to RFCOMM channel %u failed (errno %d)", [self label:command], ch, code);
                [_link closeSocket];
                [_link forgetChannel:ch];
                [self failWith:HeadsetFailureWriteFailed detail:[NSString stringWithFormat:@"errno %d", code]];
                [self stepsDone:NO];
                return;
            }
            _wrote = YES;
            BBLog(@"%@ → RFCOMM %u: %@", [self label:command], _link.channel, [HeadsetCommand hexFromData:payload]);
            [HeadsetDiagnosticsLog.sharedLog recordFrame:payload direction:HeadsetTrafficSent address:_link.address
                                                   note:[NSString stringWithFormat:@"RFCOMM %u", _link.channel]];
            _step++;
        } else if (step.kind == HeadsetStepWait) {
            _stepGeneration++;
            [self after:MIN(step.seconds, HeadsetCommandMaxWaitSeconds) do:^(HeadsetCommandRunner *runner) {
                runner->_step++;
                [runner doStep];
            }];
            return;
        } else {
            if (step.nackPattern.length && [HeadsetCommandStep pattern:step.nackPattern matches:_received]) {
                _reply = [_received copy];
                [self failWith:HeadsetFailureNack detail:[NSString stringWithFormat:@"the answer matched the refusal \"%@\"", step.nackPattern]];
                [self stepsDone:NO];
                return;
            }
            if ([HeadsetCommandStep pattern:step.pattern matches:_received]) {
                _matched = YES;
                _reply = [_received copy];
                _step++;
                continue;
            }
            _stepGeneration++;
            _expecting = YES;
            double timeout = MIN(step.seconds, HeadsetCommandMaxWaitSeconds);
            [self after:timeout do:^(HeadsetCommandRunner *runner) {
                if (!runner->_expecting) return;
                runner->_expecting = NO;
                HeadsetCommand *current = runner->_commands[runner->_index];
                BBLog(@"%@: no answer matching \"%@\" within %g s%@", [runner label:current], step.pattern, timeout,
                    step.continueOnFail ? @", going on" : @"");
                if (!step.continueOnFail) {
                    [runner failWith:HeadsetFailureNoReply detail:[NSString stringWithFormat:@"no answer matching \"%@\" within %g s", step.pattern, timeout]];
                    [runner stepsDone:NO];
                    return;
                }
                runner->_step++;
                [runner doStep];
            }];
            return;
        }
    }
    [self stepsDone:YES];
}

- (void)stepsDone:(BOOL)ok {
    HeadsetCommand *command = _commands[_index];
    _stepGeneration++;
    _expecting = NO;
    BOOL checked = NO;
    if (ok && command.success && !_leavesSuccessToOwner) {
        HeadsetState *state = _stateProvider ? _stateProvider() : nil;
        checked = YES;
        ok = state && [command.success holdsIn:state];
        if (!ok) {
            BBLog(@"%@: its success condition %@ does not hold", [self label:command], command.success.summary);
            [self failWith:HeadsetFailureSuccessNotMet detail:[NSString stringWithFormat:@"its success condition %@ does not hold", command.success.summary]];
        }
    }
    if (!ok) {
        if (_failure == HeadsetFailureNone) [self failWith:HeadsetFailureWriteFailed detail:@"the command did not go through"];
        if (_attempt < MIN(command.retries, HeadsetCommandMaxRetries) && HeadsetFailureKindIsRetryable(_failure)) {
            _attempt++;
            double jitter = _jitter ? _jitter() : (double)arc4random_uniform(2001) / 1000.0 - 1;
            double delay = [command retryDelayBefore:_attempt jitter:jitter];
            BBLog(@"%@: trying again in %.2f s (retry %lu of %lu)", [self label:command], delay, (unsigned long)_attempt,
                (unsigned long)command.retries);
            [self after:delay do:^(HeadsetCommandRunner *runner) { [runner openThenRun]; }];
            return;
        }
        [self conclude:HeadsetCommandOutcomeFailed];
        return;
    }
    [self conclude:_matched || checked ? HeadsetCommandOutcomeOK : HeadsetCommandOutcomeSent];
}

@end

const double HeadsetCommandSenderIdleSeconds = 2.5;
const double HeadsetCommandSenderCloseTimeout = 0.2;

// How long to wait for bluetoothd to take the session before giving up
static const double kSenderReadyTimeout = 3;

static double gSenderLinkIdleSeconds = 0;
// Tests: where a sender's session comes from (nil, or a factory giving nil: a ClassicSession of its own), and a fixed time
// limit per batch (0: from its commands)
static id<HeadsetCommandTransport> _Nullable (^gSenderTransportFactory)(NSString *address);
static double gSenderBudgetOverride = 0;

typedef void (^HeadsetSenderCompletion)(NSDictionary<NSString *, HeadsetCommandReport *> *reports);

// One batch given to a sender: what sendCommands:toAddress:state:reportCompletion: was called with
@interface HeadsetCommandSenderBatch : NSObject
@property (nonatomic, copy) NSArray<HeadsetCommand *> *commands;
@property (nonatomic, strong, nullable) HeadsetState *state;
@property (nonatomic, copy, nullable) HeadsetSenderCompletion completion;
@end

@implementation HeadsetCommandSenderBatch
@end

// The headphones' address as senders are kept by: colons, lower case
static NSString *SenderKey(NSString *address) {
    return [address stringByReplacingOccurrencesOfString:@"-" withString:@":"].lowercaseString;
}

// The senders at work, by SenderKey: one per pair of headphones (two at once would ask for the same RFCOMM channel, and the
// second would be refused). Nothing else holds them
static NSMutableDictionary<NSString *, HeadsetCommandSender *> *Senders(void) {
    static NSMutableDictionary *senders;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ senders = [NSMutableDictionary dictionary]; });
    return senders;
}

static NSDictionary<NSString *, HeadsetCommandReport *> *SenderNotRunReports(NSArray<HeadsetCommand *> *commands, HeadsetFailureKind kind,
                                                                             NSString *detail) {
    NSMutableDictionary<NSString *, HeadsetCommandReport *> *reports = [NSMutableDictionary dictionary];
    for (HeadsetCommand *command in commands) {
        if (command.identifier.length) {
            reports[command.identifier] = [HeadsetCommandReport reportWithOutcome:HeadsetCommandOutcomeNotRun failure:kind detail:detail
                                                                             sent:nil reply:nil attempts:0];
        }
    }
    return reports;
}

@implementation HeadsetCommandSender {
    NSString *_address;
    id<HeadsetCommandTransport> _transport;
    ClassicSession *_session;   // Its own session; nil when the tests gave the transport
    NSUUID *_device;
    HeadsetCommandLink *_link;
    NSMutableArray<HeadsetCommandSenderBatch *> *_queue;
    HeadsetCommandSenderBatch *_current;
    HeadsetCommandRunner *_runner;
    NSUInteger _batchGeneration;   // Timers of a batch that has ended do nothing
    NSUInteger _idleGeneration;    // The idle timer does nothing once anything happened after it was set
    BOOL _ready;                   // bluetoothd took the session
    BOOL _checking;                // Asking whether the headphones are connected
    BOOL _closing;
    BOOL _fenced;                  // Closed for a change of the link: batches that come now are not run
    BOOL _ended;
    NSMutableArray<dispatch_block_t> *_closeWaiters;
}

+ (double)linkIdleSeconds {
    return gSenderLinkIdleSeconds;
}

+ (void)setLinkIdleSeconds:(double)seconds {
    gSenderLinkIdleSeconds = MAX(0, seconds);
}

+ (void)setTransportFactoryForTesting:(id<HeadsetCommandTransport> _Nullable (^)(NSString *address))factory {
    gSenderTransportFactory = [factory copy];
}

+ (void)setBatchBudgetForTesting:(double)seconds {
    gSenderBudgetOverride = seconds;
}

+ (BOOL)hasOpenChannelToAddress:(NSString *)address {
    HeadsetCommandSender *sender = Senders()[SenderKey(address)];
    return sender && sender->_link.hasOpenChannel;
}

+ (void)closeConnectionsToAddress:(NSString *)address completion:(dispatch_block_t)completion {
    HeadsetCommandSender *sender = Senders()[SenderKey(address)];
    if (!sender) {
        if (completion) completion();
        return;
    }
    [sender closeFailingQueued:YES fence:YES detail:@"the headphones' link is about to change"
                  closeTimeout:HeadsetCommandSenderCloseTimeout completion:completion];
}

+ (void)closeAllConnectionsWithCompletion:(dispatch_block_t)completion {
    NSArray<HeadsetCommandSender *> *senders = Senders().allValues;
    __block NSUInteger pending = senders.count + 1;
    dispatch_block_t part = ^{
        if (--pending == 0 && completion) completion();
    };
    for (HeadsetCommandSender *sender in senders) {
        [sender closeFailingQueued:YES fence:YES detail:@"closing every command channel" closeTimeout:HeadsetCommandSenderCloseTimeout
                        completion:part];
    }
    part();
}

+ (void)sendCommands:(NSArray<HeadsetCommand *> *)commands toAddress:(NSString *)address state:(HeadsetState *)state
          completion:(void (^)(NSDictionary<NSString *, NSNumber *> *))completion {
    [self sendCommands:commands toAddress:address state:state reportCompletion:completion ? ^(NSDictionary<NSString *, HeadsetCommandReport *> *reports) {
        completion([HeadsetCommandReport outcomesOf:reports]);
    } : nil];
}

+ (void)sendCommands:(NSArray<HeadsetCommand *> *)commands toAddress:(NSString *)address state:(HeadsetState *)state
    reportCompletion:(void (^)(NSDictionary<NSString *, HeadsetCommandReport *> *))completion {
    HeadsetCommandSenderBatch *batch = [HeadsetCommandSenderBatch new];
    batch.commands = [[NSArray alloc] initWithArray:commands copyItems:YES];
    batch.state = state;
    batch.completion = completion;
    [self enqueue:batch address:SenderKey(address)];
}

+ (void)enqueue:(HeadsetCommandSenderBatch *)batch address:(NSString *)key {
    HeadsetCommandSender *sender = Senders()[key];
    if (sender) {
        [sender enqueue:batch];
        return;
    }
    sender = [[HeadsetCommandSender alloc] initWithAddress:key];
    Senders()[key] = sender;
    [sender->_queue addObject:batch];
    [sender begin];
}

- (instancetype)initWithAddress:(NSString *)address {
    if ((self = [super init])) {
        _address = [address copy];
        _queue = [NSMutableArray array];
        _closeWaiters = [NSMutableArray array];
    }
    return self;
}

- (void)begin {
    id<HeadsetCommandTransport> transport = gSenderTransportFactory ? gSenderTransportFactory(_address) : nil;
    __weak typeof(self) weakSelf = self;
    if (!transport) {
        ClassicSession *session = [[ClassicSession alloc] initWithLabel:@"command session"];
        session.connectionLostHandler = ^(NSString *reason) {
            BBLog(@"Headset commands: lost connection to bluetoothd (%@)", reason);
            [weakSelf closeFailingQueued:YES fence:NO detail:@"lost connection to bluetoothd" closeTimeout:0 completion:nil];
        };
        _session = session;
        transport = session;
    }
    _transport = transport;
    [transport whenReady:^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_ended || strongSelf->_ready) return;
        strongSelf->_ready = YES;
        [strongSelf pump];
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kSenderReadyTimeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_ready || strongSelf->_ended) return;
        BBLog(@"Headset commands not sent: bluetoothd did not take the session within %.0f s", kSenderReadyTimeout);
        [strongSelf closeFailingQueued:YES fence:NO detail:@"bluetoothd did not take the session" closeTimeout:0 completion:nil];
    });
}

- (void)enqueue:(HeadsetCommandSenderBatch *)batch {
    if (_fenced) {
        // Being closed before the headphones' link changes (taken over, dropped): nothing may open a channel now
        BBLog(@"Headset commands not sent: the headphones' command channel is being closed before their link changes");
        [self completeBatch:batch reports:SenderNotRunReports(batch.commands, HeadsetFailureNotConnected, @"the headphones' link is changing") async:YES];
        return;
    }
    // While an idle close is under way the batch waits, and runs on a new sender once it is through (end)
    [_queue addObject:batch];
    [self pump];
}

- (void)completeBatch:(HeadsetCommandSenderBatch *)batch reports:(NSDictionary<NSString *, HeadsetCommandReport *> *)reports async:(BOOL)async {
    HeadsetSenderCompletion completion = batch.completion;
    if (!completion) return;
    if (async) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(reports); });
    } else {
        completion(reports);
    }
}

// The next batch, when the sender can run one: on the open channel at once; otherwise once the headphones are known to be
// connected (one lookup, answered on the main queue: nothing here waits for bluetoothd)
- (void)pump {
    if (_ended || _closing || !_ready || _current || _checking) return;
    if (!_queue.count) {
        [self scheduleIdleClose];
        return;
    }
    _idleGeneration++;
    if (_link.hasOpenChannel) {
        [self runNext];
        return;
    }
    _checking = YES;
    __weak typeof(self) weakSelf = self;
    void (^checked)(NSUUID *, BOOL, NSString *) = ^(NSUUID *device, BOOL connected, NSString *services) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_ended) return;
        strongSelf->_checking = NO;
        if (strongSelf->_closing) return;
        if (!device || !connected) {
            NSString *why = device ? @"the headphones are not connected to this Mac" : @"bluetoothd cannot find the headphones";
            BBLog(@"Headset commands not sent: %@", why);
            [strongSelf closeFailingQueued:YES fence:NO detail:why closeTimeout:HeadsetCommandSenderCloseTimeout completion:nil];
            return;
        }
        if (!strongSelf->_link || ![strongSelf->_device isEqual:device]) {
            strongSelf->_device = device;
            strongSelf->_link = [[HeadsetCommandLink alloc] initWithSession:strongSelf->_transport device:device address:strongSelf->_address];
        }
        BBLog(@"Headset commands: the headphones' RFCOMM services: %@", services);
        [strongSelf runNext];
    };
    if ([_transport respondsToSelector:@selector(checkLinkForAddress:completion:)]) {
        [_transport checkLinkForAddress:_address completion:checked];
    } else {
        NSUUID *device = _device ?: [NSUUID UUID];
        dispatch_async(dispatch_get_main_queue(), ^{ checked(device, YES, @"(not asked)"); });
    }
}

- (void)runNext {
    if (_ended || _closing || _current || !_queue.count) return;
    HeadsetCommandSenderBatch *batch = _queue.firstObject;
    [_queue removeObjectAtIndex:0];
    _current = batch;
    // On the sender's link: whatever channel the batch opened stays open for the next one
    HeadsetCommandRunner *runner = [[HeadsetCommandRunner alloc] initWithLink:_link commands:batch.commands];
    HeadsetState *state = batch.state;
    if (state) runner.stateProvider = ^{ return state; };
    _runner = runner;
    NSUInteger generation = ++_batchGeneration;
    // Opening the channel, and whatever the commands ask for, each after its delay
    double budget = gSenderBudgetOverride;
    if (budget <= 0) {
        budget = 10;
        for (HeadsetCommand *command in batch.commands) budget += command.longestSeconds + command.delay;
    }
    BBLog(@"Running %lu headset command(s)%@", (unsigned long)batch.commands.count,
        _link.channel ? [NSString stringWithFormat:@" on RFCOMM channel %u, still open", _link.channel] : @"");
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(budget * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_batchGeneration != generation) return;
        BBLog(@"Headset commands not finished after %.0f s, giving up on the rest", budget);
        [strongSelf finishBatch:generation notRun:HeadsetFailureBudgetExceeded detail:nil];
    });
    [runner runWithCompletion:^(NSUInteger sent) { [weakSelf finishBatch:generation notRun:HeadsetFailureNotConnected detail:nil]; }];
}

// The batch is through (or given up): reports for every command, those it did not get to as not run for kind
- (void)finishBatch:(NSUInteger)generation notRun:(HeadsetFailureKind)kind detail:(NSString *)detail {
    if (generation != _batchGeneration || !_current) return;
    _batchGeneration++;
    HeadsetCommandSenderBatch *batch = _current;
    HeadsetCommandRunner *runner = _runner;
    _current = nil;
    _runner = nil;
    NSMutableDictionary<NSString *, HeadsetCommandReport *> *reports = [SenderNotRunReports(batch.commands, kind, detail) mutableCopy];
    [reports addEntriesFromDictionary:runner.reports ?: @{}];
    // Stops what is under way (timers, an expect); the link and its channel stay
    [runner cancel];
    if (_closing || _ended) {
        // Given up by a close: reported once the close is under way, never from inside it
        [self completeBatch:batch reports:reports async:YES];
        return;
    }
    if (!_queue.count && gSenderLinkIdleSeconds <= 0) {
        // Nothing kept between batches: the channel is closed and confirmed before the batch is reported (a one-shot tool
        // exits right after)
        HeadsetSenderCompletion completion = batch.completion;
        [self closeFailingQueued:NO fence:NO detail:nil closeTimeout:HeadsetCommandSenderCloseTimeout completion:^{
            if (completion) completion(reports);
        }];
        return;
    }
    [self completeBatch:batch reports:reports async:NO];
    [self pump];
}

- (void)scheduleIdleClose {
    NSUInteger generation = ++_idleGeneration;
    double idle = gSenderLinkIdleSeconds;
    if (idle <= 0) {
        [self closeFailingQueued:NO fence:NO detail:nil closeTimeout:HeadsetCommandSenderCloseTimeout completion:nil];
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(idle * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_idleGeneration != generation || strongSelf->_current || strongSelf->_queue.count ||
            strongSelf->_closing || strongSelf->_ended) {
            return;
        }
        [strongSelf closeFailingQueued:NO fence:NO detail:[NSString stringWithFormat:@"nothing more to send for %.1f s", idle]
                          closeTimeout:HeadsetCommandSenderCloseTimeout completion:nil];
    });
}

// Closes the channel gracefully and ends the sender; completion once it has ended. failQueued: the batches waiting and the
// one under way are given up (reported not run). fence: so are those that come until it has ended
- (void)closeFailingQueued:(BOOL)failQueued fence:(BOOL)fence detail:(nullable NSString *)detail closeTimeout:(double)closeTimeout
                completion:(nullable dispatch_block_t)completion {
    if (_ended) {
        if (completion) completion();
        return;
    }
    if (completion) [_closeWaiters addObject:[completion copy]];
    BOOL alreadyClosing = _closing;
    _closing = YES;
    _idleGeneration++;
    if (fence) _fenced = YES;
    if (failQueued || fence) {
        NSArray<HeadsetCommandSenderBatch *> *queued = [_queue copy];
        [_queue removeAllObjects];
        for (HeadsetCommandSenderBatch *batch in queued) {
            [self completeBatch:batch reports:SenderNotRunReports(batch.commands, HeadsetFailureNotConnected, detail) async:YES];
        }
        if (_current) [self finishBatch:_batchGeneration notRun:HeadsetFailureNotConnected detail:detail];
    }
    if (alreadyClosing) return;
    HeadsetCommandLink *link = _link;
    if (!link) {
        [self end];
        return;
    }
    if (link.hasOpenChannel) BBLog(@"Closing the headset command RFCOMM channel%@", detail.length ? [NSString stringWithFormat:@" (%@)", detail] : @"");
    // Synchronous when nothing is open: no delay for whoever waits on it
    [link closeWithTimeout:closeTimeout completion:^{ [self end]; }];
}

- (void)end {
    if (_ended) return;
    _ended = YES;
    _closing = NO;
    _idleGeneration++;
    _batchGeneration++;
    if (Senders()[_address] == self) [Senders() removeObjectForKey:_address];
    _link = nil;
    NSArray<dispatch_block_t> *waiters = [_closeWaiters copy];
    [_closeWaiters removeAllObjects];
    NSArray<HeadsetCommandSenderBatch *> *later = [_queue copy];
    [_queue removeAllObjects];
    for (dispatch_block_t waiter in waiters) waiter();
    // Disconnected from bluetoothd only once the channel's close was confirmed (or given up on)
    _session.connectionLostHandler = nil;
    [_session invalidate];
    _session = nil;
    // Batches that came while an idle close was under way: on a sender of their own
    for (HeadsetCommandSenderBatch *batch in later) [HeadsetCommandSender enqueue:batch address:_address];
}

@end
