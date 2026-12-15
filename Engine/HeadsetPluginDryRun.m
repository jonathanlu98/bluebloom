#import "HeadsetPluginDryRun.h"

#pragma mark - Value Objects

@implementation HeadsetDryRunDiagnostic
- (instancetype)initWithSeverity:(HeadsetDryRunSeverity)severity
                           scope:(NSString *)scope
                       itemIndex:(NSInteger)itemIndex
                       stepIndex:(NSInteger)stepIndex
                  itemIdentifier:(nullable NSString *)itemIdentifier
                            line:(NSInteger)line
                          column:(NSInteger)column
                         message:(NSString *)message {
    if ((self = [super init])) {
        _severity = severity;
        _scope = [scope copy];
        _itemIndex = itemIndex;
        _stepIndex = stepIndex;
        _itemIdentifier = [itemIdentifier copy];
        _line = line;
        _column = column;
        _message = [message copy];
    }
    return self;
}
@end

@implementation HeadsetDryRunInspection
- (instancetype)initWithPlugin:(nullable HeadsetPlugin *)plugin
                   diagnostics:(NSArray<HeadsetDryRunDiagnostic *> *)diagnostics
               missingRequires:(NSArray<NSString *> *)missingRequires
             redundantRequires:(NSArray<NSString *> *)redundantRequires {
    if ((self = [super init])) {
        _plugin = plugin;
        _valid = (plugin != nil);
        _diagnostics = [diagnostics copy];
        _missingRequires = [missingRequires copy];
        _redundantRequires = [redundantRequires copy];
    }
    return self;
}
@end

@implementation HeadsetDryRunCompiledStep
- (instancetype)initWithStepIndex:(NSUInteger)stepIndex
                             kind:(HeadsetStepKind)kind
                            bytes:(nullable NSData *)bytes
                              hex:(nullable NSString *)hex
                       byteLength:(NSUInteger)byteLength
                     usesSequence:(BOOL)usesSequence
                     sequenceUsed:(uint8_t)sequenceUsed
                        mtuStatus:(HeadsetDryRunMTUStatus)mtuStatus
                          seconds:(double)seconds
                          pattern:(nullable NSString *)pattern
                      nackPattern:(nullable NSString *)nackPattern
                   continueOnFail:(BOOL)continueOnFail
                     errorMessage:(nullable NSString *)errorMessage {
    if ((self = [super init])) {
        _stepIndex = stepIndex;
        _kind = kind;
        _bytes = [bytes copy];
        _hex = [hex copy];
        _byteLength = byteLength;
        _usesSequence = usesSequence;
        _sequenceUsed = sequenceUsed;
        _mtuStatus = mtuStatus;
        _seconds = seconds;
        _pattern = [pattern copy];
        _nackPattern = [nackPattern copy];
        _continueOnFail = continueOnFail;
        _errorMessage = [errorMessage copy];
    }
    return self;
}
@end

@implementation HeadsetDryRunCompiledCommand
- (instancetype)initWithIdentifier:(NSString *)identifier
                              name:(NSString *)name
                           trigger:(HeadsetCommandTrigger)trigger
                            target:(NSString *)target
                             steps:(NSArray<HeadsetDryRunCompiledStep *> *)steps
                        runSeconds:(double)runSeconds
                    longestSeconds:(double)longestSeconds
                  exceedsRunBudget:(BOOL)exceedsRunBudget
                     hasMTUWarning:(BOOL)hasMTUWarning
                          hasError:(BOOL)hasError {
    if ((self = [super init])) {
        _identifier = [identifier copy];
        _name = [name copy];
        _trigger = trigger;
        _target = [target copy];
        _steps = [steps copy];
        _runSeconds = runSeconds;
        _longestSeconds = longestSeconds;
        _exceedsRunBudget = exceedsRunBudget;
        _hasMTUWarning = hasMTUWarning;
        _hasError = hasError;
    }
    return self;
}
@end

@implementation HeadsetDryRunCompiledControlSample
- (instancetype)initWithLabel:(NSString *)label
                        value:(id)value
               formattedValue:(NSString *)formattedValue
                        steps:(NSArray<HeadsetDryRunCompiledStep *> *)steps
                 errorMessage:(nullable NSString *)errorMessage {
    if ((self = [super init])) {
        _label = [label copy];
        _value = value;
        _formattedValue = [formattedValue copy];
        _steps = [steps copy];
        _errorMessage = [errorMessage copy];
    }
    return self;
}
@end

@implementation HeadsetDryRunCompiledControl
- (instancetype)initWithKey:(NSString *)key
                 identifier:(NSString *)identifier
                       name:(NSString *)name
                       kind:(HeadsetControlKind)kind
                    samples:(NSArray<HeadsetDryRunCompiledControlSample *> *)samples
                 querySteps:(NSArray<HeadsetDryRunCompiledStep *> *)querySteps
          queryReplyPattern:(nullable NSString *)queryReplyPattern
           queryNackPattern:(nullable NSString *)queryNackPattern
          queryFieldSummary:(nullable NSString *)queryFieldSummary
                actionSteps:(NSArray<HeadsetDryRunCompiledStep *> *)actionSteps
              hasMTUWarning:(BOOL)hasMTUWarning
                   hasError:(BOOL)hasError {
    if ((self = [super init])) {
        _key = [key copy];
        _identifier = [identifier copy];
        _name = [name copy];
        _kind = kind;
        _samples = [samples copy];
        _querySteps = [querySteps copy];
        _queryReplyPattern = [queryReplyPattern copy];
        _queryNackPattern = [queryNackPattern copy];
        _queryFieldSummary = [queryFieldSummary copy];
        _actionSteps = [actionSteps copy];
        _hasMTUWarning = hasMTUWarning;
        _hasError = hasError;
    }
    return self;
}
@end

@implementation HeadsetDryRunCompilation
- (instancetype)initWithInitialSequence:(uint8_t)initialSequence
                           simulatedMTU:(uint16_t)simulatedMTU
                               commands:(NSArray<HeadsetDryRunCompiledCommand *> *)commands
                               controls:(NSArray<HeadsetDryRunCompiledControl *> *)controls {
    if ((self = [super init])) {
        _initialSequence = initialSequence;
        _simulatedMTU = simulatedMTU;
        _commands = [commands copy];
        _controls = [controls copy];
    }
    return self;
}
@end

@implementation HeadsetDryRunCommandSimulation
- (instancetype)initWithCommandIdentifier:(NSString *)commandIdentifier
                              commandName:(NSString *)commandName
                                  trigger:(HeadsetCommandTrigger)trigger
                              disposition:(HeadsetDryRunCommandDisposition)disposition
                         conditionSummary:(nullable NSString *)conditionSummary
                      hasSuccessCondition:(BOOL)hasSuccessCondition
                      successCurrentlyMet:(BOOL)successCurrentlyMet
                  successConditionSummary:(nullable NSString *)successConditionSummary
                  winningPluginIdentifier:(nullable NSString *)winningPluginIdentifier
                        winningPluginName:(nullable NSString *)winningPluginName
                              providesKey:(nullable NSString *)providesKey
                duplicateTargetIdentifier:(nullable NSString *)duplicateTargetIdentifier
                                   reason:(NSString *)reason {
    if ((self = [super init])) {
        _commandIdentifier = [commandIdentifier copy];
        _commandName = [commandName copy];
        _trigger = trigger;
        _disposition = disposition;
        _conditionSummary = [conditionSummary copy];
        _hasSuccessCondition = hasSuccessCondition;
        _successCurrentlyMet = successCurrentlyMet;
        _successConditionSummary = [successConditionSummary copy];
        _winningPluginIdentifier = [winningPluginIdentifier copy];
        _winningPluginName = [winningPluginName copy];
        _providesKey = [providesKey copy];
        _duplicateTargetIdentifier = [duplicateTargetIdentifier copy];
        _reason = [reason copy];
    }
    return self;
}
@end

@implementation HeadsetDryRunControlSimulation
- (instancetype)initWithControlKey:(NSString *)controlKey
                 controlIdentifier:(NSString *)controlIdentifier
                       controlName:(NSString *)controlName
                       disposition:(HeadsetDryRunControlDisposition)disposition
           winningPluginIdentifier:(nullable NSString *)winningPluginIdentifier
                 winningPluginName:(nullable NSString *)winningPluginName
                       providesKey:(nullable NSString *)providesKey {
    if ((self = [super init])) {
        _controlKey = [controlKey copy];
        _controlIdentifier = [controlIdentifier copy];
        _controlName = [controlName copy];
        _disposition = disposition;
        _winningPluginIdentifier = [winningPluginIdentifier copy];
        _winningPluginName = [winningPluginName copy];
        _providesKey = [providesKey copy];
    }
    return self;
}
@end

@implementation HeadsetDryRunSimulation
- (instancetype)initWithDeviceMatchStatus:(HeadsetDryRunDeviceMatchStatus)deviceMatchStatus
                            matchesDevice:(BOOL)matchesDevice
                       matchedRuleIndices:(NSArray<NSNumber *> *)matchedRuleIndices
                                 commands:(NSArray<HeadsetDryRunCommandSimulation *> *)commands
                                 controls:(NSArray<HeadsetDryRunControlSimulation *> *)controls {
    if ((self = [super init])) {
        _deviceMatchStatus = deviceMatchStatus;
        _matchesDevice = matchesDevice;
        _matchedRuleIndices = [matchedRuleIndices copy];
        _commands = [commands copy];
        _controls = [controls copy];
    }
    return self;
}
@end

@implementation HeadsetDryRunReplyResult
- (instancetype)initWithOutcome:(HeadsetDryRunReplyOutcome)outcome
                    parsedBytes:(nullable NSData *)parsedBytes
                 matchedPattern:(nullable NSString *)matchedPattern
                   matchedRange:(NSRange)matchedRange
                     fieldRange:(NSRange)fieldRange
                  hasRawInteger:(BOOL)hasRawInteger
                     rawInteger:(int64_t)rawInteger
                   decodedValue:(nullable id)decodedValue
                 formattedValue:(nullable NSString *)formattedValue
                         detail:(NSString *)detail {
    if ((self = [super init])) {
        _outcome = outcome;
        _parsedBytes = [parsedBytes copy];
        _matchedPattern = [matchedPattern copy];
        _matchedRange = matchedRange;
        _fieldRange = fieldRange;
        _hasRawInteger = hasRawInteger;
        _rawInteger = rawInteger;
        _decodedValue = decodedValue;
        _formattedValue = [formattedValue copy];
        _detail = [detail copy];
    }
    return self;
}
@end

#pragma mark - Helpers

// Converts a 0-based UTF-8 byte offset in data into 1-based line and column numbers.
static void LineAndColumnForByteOffset(NSData *data, NSUInteger byteOffset, NSInteger *outLine, NSInteger *outColumn) {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger limit = MIN(byteOffset, data.length);
    NSInteger line = 1;
    NSInteger column = 1;
    for (NSUInteger i = 0; i < limit; i++) {
        uint8_t b = bytes[i];
        if (b == '\n') {
            line++;
            column = 1;
        } else if (b == '\r') {
            if (i + 1 < limit && bytes[i + 1] == '\n') continue;
            line++;
            column = 1;
        } else if ((b & 0xC0) != 0x80) {
            // Count UTF-8 codepoint leading bytes for column position
            column++;
        }
    }
    if (outLine) *outLine = line;
    if (outColumn) *outColumn = column;
}

// Extracts 1-based line/column from NSJSONSerialization error userInfo.
static void ExtractJSONErrorLocation(NSData *data, NSError *error, NSInteger *outLine, NSInteger *outColumn) {
    NSInteger line = -1, column = -1;
    // Prefer NSJSONSerializationErrorIndex (UTF-8 byte offset) so multi-byte characters report character columns
    // accurately and unexpected-EOF errors never report column 0.
    NSNumber *indexObj = error.userInfo[@"NSJSONSerializationErrorIndex"];
    if ([indexObj isKindOfClass:NSNumber.class] && indexObj.integerValue >= 0) {
        LineAndColumnForByteOffset(data, (NSUInteger)indexObj.integerValue, &line, &column);
    }
    if (line < 0) {
        NSString *debugDesc = error.userInfo[NSDebugDescriptionErrorKey];
        if ([debugDesc isKindOfClass:NSString.class]) {
            NSRegularExpression *lineColRx = [NSRegularExpression regularExpressionWithPattern:@"line\\s+(\\d+),\\s*column\\s+(\\d+)"
                                                                                       options:NSRegularExpressionCaseInsensitive
                                                                                         error:NULL];
            NSTextCheckingResult *match = [lineColRx firstMatchInString:debugDesc options:0 range:NSMakeRange(0, debugDesc.length)];
            if (match && match.numberOfRanges >= 3) {
                line = [[debugDesc substringWithRange:[match rangeAtIndex:1]] integerValue];
                column = [[debugDesc substringWithRange:[match rangeAtIndex:2]] integerValue];
            } else {
                NSRegularExpression *charRx = [NSRegularExpression regularExpressionWithPattern:@"character\\s+(\\d+)"
                                                                                      options:NSRegularExpressionCaseInsensitive
                                                                                        error:NULL];
                NSTextCheckingResult *charMatch = [charRx firstMatchInString:debugDesc options:0 range:NSMakeRange(0, debugDesc.length)];
                if (charMatch && charMatch.numberOfRanges >= 2) {
                    NSUInteger offset = (NSUInteger)[[debugDesc substringWithRange:[charMatch rangeAtIndex:1]] integerValue];
                    LineAndColumnForByteOffset(data, offset, &line, &column);
                }
            }
        }
    }
    if (line < 0 && data.length > 0) {
        // Fallback for unexpected EOF: point to the end of input
        LineAndColumnForByteOffset(data, data.length, &line, &column);
    }
    if (line > 0 && column < 1) {
        column = 1;
    }
    if (outLine) *outLine = line;
    if (outColumn) *outColumn = column;
}

// Parses HeadsetPlugin error prefixes ("match N:", "frame \"x\":", "control N (\"id\"), step M:", "command N, step M:")
// into structured diagnostic scope/index/identifier fields.
static void ParsePluginErrorScope(NSString *message,
                                  NSString *__autoreleasing *outScope,
                                  NSInteger *outItemIndex,
                                  NSInteger *outStepIndex,
                                  NSString *__autoreleasing *outItemIdentifier) {
    NSString *scope = @"root";
    NSInteger itemIndex = -1;
    NSInteger stepIndex = -1;
    NSString *itemIdentifier = nil;
    NSRange full = NSMakeRange(0, message.length);

    NSTextCheckingResult *(^match)(NSString *) = ^NSTextCheckingResult *(NSString *pattern) {
        NSRegularExpression *rx = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];
        return [rx firstMatchInString:message options:0 range:full];
    };

    NSTextCheckingResult *m = nil;
    if ((m = match(@"^match (\\d+):"))) {
        scope = @"match";
        itemIndex = [[message substringWithRange:[m rangeAtIndex:1]] integerValue] - 1;
    } else if ((m = match(@"^frame \"([^\"]+)\""))) {
        scope = @"frame";
        itemIdentifier = [message substringWithRange:[m rangeAtIndex:1]];
    } else if ((m = match(@"^control (\\d+) \\(\"([^\"]+)\"\\), (?:step|option) (\\d+):"))) {
        scope = @"control";
        itemIndex = [[message substringWithRange:[m rangeAtIndex:1]] integerValue] - 1;
        itemIdentifier = [message substringWithRange:[m rangeAtIndex:2]];
        stepIndex = [[message substringWithRange:[m rangeAtIndex:3]] integerValue] - 1;
    } else if ((m = match(@"^control (\\d+) \\(\"([^\"]+)\"\\):"))) {
        scope = @"control";
        itemIndex = [[message substringWithRange:[m rangeAtIndex:1]] integerValue] - 1;
        itemIdentifier = [message substringWithRange:[m rangeAtIndex:2]];
    } else if ((m = match(@"^control (\\d+):"))) {
        scope = @"control";
        itemIndex = [[message substringWithRange:[m rangeAtIndex:1]] integerValue] - 1;
    } else if ((m = match(@"^command (\\d+), step (\\d+):"))) {
        scope = @"command";
        itemIndex = [[message substringWithRange:[m rangeAtIndex:1]] integerValue] - 1;
        stepIndex = [[message substringWithRange:[m rangeAtIndex:2]] integerValue] - 1;
    } else if ((m = match(@"^command (\\d+):"))) {
        scope = @"command";
        itemIndex = [[message substringWithRange:[m rangeAtIndex:1]] integerValue] - 1;
    } else if ([message hasPrefix:@"\"match\""]) {
        scope = @"match";
    } else if ([message hasPrefix:@"\"frames\""]) {
        scope = @"frame";
    } else if ([message hasPrefix:@"\"controls\""]) {
        scope = @"control";
    } else if ([message hasPrefix:@"\"requires\""] || [message hasPrefix:@"needs a capability"]) {
        scope = @"requires";
    } else if ([message hasPrefix:@"no \"commands\""] || [message containsString:@"commands are \"critical\""] || ([message containsString:@"more than"] && [message containsString:@"commands"])) {
        scope = @"command";
    }

    if (outScope) *outScope = scope;
    if (outItemIndex) *outItemIndex = itemIndex;
    if (outStepIndex) *outStepIndex = stepIndex;
    if (outItemIdentifier) *outItemIdentifier = itemIdentifier;
}

static NSArray<HeadsetDryRunCompiledStep *> *CompileSteps(NSArray<HeadsetCommandStep *> *steps,
                                                          uint8_t initialSequence,
                                                          uint16_t simulatedMTU,
                                                          BOOL *outHasMTUWarning,
                                                          BOOL *outHasError) {
    NSMutableArray<HeadsetDryRunCompiledStep *> *compiled = [NSMutableArray arrayWithCapacity:steps.count];
    uint8_t seq = initialSequence;
    BOOL hasMTUWarning = NO;
    BOOL hasError = NO;

    for (NSUInteger i = 0; i < steps.count; i++) {
        HeadsetCommandStep *step = steps[i];
        if (step.kind == HeadsetStepSend) {
            NSData *payload = step.payload;
            BOOL usesSeq = step.recipe.usesSequence;
            uint8_t usedSeq = usesSeq ? seq : 0;
            NSString *errorMessage = nil;
            HeadsetDryRunMTUStatus mtuStatus = HeadsetDryRunMTUStatusOK;

            if (step.recipe) {
                NSString *problem = nil;
                payload = [step.recipe bytesWithSequence:seq error:&problem];
                if (usesSeq) seq++;
                if (!payload) {
                    errorMessage = problem ?: @"the frame cannot be built";
                    hasError = YES;
                    if ([errorMessage containsString:@"more than"]) {
                        mtuStatus = HeadsetDryRunMTUStatusExceedsHardLimit1024;
                        hasMTUWarning = YES;
                    }
                }
            }
            if (payload) {
                if (payload.length > HeadsetCommandMaxPayloadBytes) {
                    mtuStatus = HeadsetDryRunMTUStatusExceedsHardLimit1024;
                    hasMTUWarning = YES;
                    hasError = YES;
                } else if (simulatedMTU > 0 && payload.length > simulatedMTU) {
                    mtuStatus = HeadsetDryRunMTUStatusExceedsSimulatedMTU;
                    hasMTUWarning = YES;
                }
            }
            [compiled addObject:[[HeadsetDryRunCompiledStep alloc] initWithStepIndex:i
                                                                                kind:step.kind
                                                                               bytes:payload
                                                                                 hex:payload ? [HeadsetCommand hexFromData:payload] : nil
                                                                          byteLength:payload.length
                                                                        usesSequence:usesSeq
                                                                        sequenceUsed:usedSeq
                                                                           mtuStatus:mtuStatus
                                                                             seconds:0
                                                                             pattern:nil
                                                                         nackPattern:nil
                                                                      continueOnFail:NO
                                                                        errorMessage:errorMessage]];
        } else if (step.kind == HeadsetStepWait) {
            [compiled addObject:[[HeadsetDryRunCompiledStep alloc] initWithStepIndex:i
                                                                                kind:step.kind
                                                                               bytes:nil
                                                                                 hex:nil
                                                                          byteLength:0
                                                                        usesSequence:NO
                                                                        sequenceUsed:0
                                                                           mtuStatus:HeadsetDryRunMTUStatusOK
                                                                             seconds:step.seconds
                                                                             pattern:nil
                                                                         nackPattern:nil
                                                                      continueOnFail:NO
                                                                        errorMessage:nil]];
        } else {
            [compiled addObject:[[HeadsetDryRunCompiledStep alloc] initWithStepIndex:i
                                                                                kind:step.kind
                                                                               bytes:nil
                                                                                 hex:nil
                                                                          byteLength:0
                                                                        usesSequence:NO
                                                                        sequenceUsed:0
                                                                           mtuStatus:HeadsetDryRunMTUStatusOK
                                                                             seconds:step.seconds
                                                                             pattern:step.pattern
                                                                         nackPattern:step.nackPattern
                                                                      continueOnFail:step.continueOnFail
                                                                        errorMessage:nil]];
        }
    }

    if (outHasMTUWarning) *outHasMTUWarning = hasMTUWarning;
    if (outHasError) *outHasError = hasError;
    return compiled;
}

static NSString *FieldSummary(HeadsetValueField *field) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    [parts addObject:[NSString stringWithFormat:@"offset %ld", (long)field.offset]];
    [parts addObject:[HeadsetBytes nameOfIntegerType:field.type]];
    if (field.mask) [parts addObject:[NSString stringWithFormat:@"mask 0x%X", field.mask]];
    if (field.shift) [parts addObject:[NSString stringWithFormat:@"shift %lu", (unsigned long)field.shift]];
    if (field.scale != 1.0) [parts addObject:[NSString stringWithFormat:@"scale %g", field.scale]];
    if (field.valueOffset != 0.0) [parts addObject:[NSString stringWithFormat:@"valueOffset %g", field.valueOffset]];
    if (field.map.count) [parts addObject:[NSString stringWithFormat:@"map(%lu)", (unsigned long)field.map.count]];
    return [parts componentsJoinedByString:@", "];
}

static NSSet<NSString *> *PluginProvidedKeys(HeadsetPlugin *plugin) {
    NSMutableSet<NSString *> *keys = [NSMutableSet set];
    for (HeadsetCommand *command in plugin.commands) {
        if (command.provides.length) [keys addObject:command.provides];
    }
    for (HeadsetControl *control in plugin.controls) {
        if (control.provides.length) [keys addObject:control.provides];
    }
    return keys;
}

static HeadsetDryRunReplyResult *TestReplyAgainstPattern(NSString *hex,
                                                         NSString *matchPattern,
                                                         NSString *nackPattern,
                                                         HeadsetControl *queryControl) {
    NSData *rxData = [HeadsetCommand dataFromHex:hex ?: @""];
    if (!rxData) {
        return [[HeadsetDryRunReplyResult alloc] initWithOutcome:HeadsetDryRunReplyInvalidHex
                                                     parsedBytes:nil
                                                  matchedPattern:nil
                                                    matchedRange:NSMakeRange(NSNotFound, 0)
                                                      fieldRange:NSMakeRange(NSNotFound, 0)
                                                   hasRawInteger:NO
                                                      rawInteger:0
                                                    decodedValue:nil
                                                  formattedValue:nil
                                                          detail:@"input is not valid hexadecimal bytes"];
    }

    // 1:1 with HeadsetCommandRunner (Engine/HeadsetCommands.m:2885): nack ALWAYS takes priority over expect/ack/reply.
    if (nackPattern.length) {
        NSRange nackRange = [HeadsetCommandStep rangeOfPattern:nackPattern in:rxData];
        if (nackRange.location != NSNotFound) {
            NSString *detail = [NSString stringWithFormat:@"the answer matched the refusal \"%@\"", nackPattern];
            return [[HeadsetDryRunReplyResult alloc] initWithOutcome:HeadsetDryRunReplyNack
                                                         parsedBytes:rxData
                                                      matchedPattern:nackPattern
                                                        matchedRange:nackRange
                                                          fieldRange:NSMakeRange(NSNotFound, 0)
                                                       hasRawInteger:NO
                                                          rawInteger:0
                                                        decodedValue:nil
                                                      formattedValue:nil
                                                              detail:detail];
        }
    }

    NSRange matchRange = [HeadsetCommandStep rangeOfPattern:matchPattern in:rxData];
    if (matchRange.location == NSNotFound) {
        NSString *detail = [NSString stringWithFormat:@"the answer did not match \"%@\"", matchPattern];
        return [[HeadsetDryRunReplyResult alloc] initWithOutcome:HeadsetDryRunReplyNoMatch
                                                     parsedBytes:rxData
                                                  matchedPattern:nil
                                                    matchedRange:NSMakeRange(NSNotFound, 0)
                                                      fieldRange:NSMakeRange(NSNotFound, 0)
                                                   hasRawInteger:NO
                                                      rawInteger:0
                                                    decodedValue:nil
                                                  formattedValue:nil
                                                          detail:detail];
    }

    if (!queryControl) {
        return [[HeadsetDryRunReplyResult alloc] initWithOutcome:HeadsetDryRunReplyMatched
                                                     parsedBytes:rxData
                                                  matchedPattern:matchPattern
                                                    matchedRange:matchRange
                                                      fieldRange:NSMakeRange(NSNotFound, 0)
                                                   hasRawInteger:NO
                                                      rawInteger:0
                                                    decodedValue:nil
                                                  formattedValue:nil
                                                          detail:[NSString stringWithFormat:@"matched \"%@\"", matchPattern]];
    }

    HeadsetValueField *field = queryControl.query.field;
    NSRange fieldRange = field ? [field byteRangeInData:rxData matchStart:matchRange.location] : NSMakeRange(NSNotFound, 0);
    int64_t raw = 0;
    NSString *rawErr = nil;
    BOOL hasRaw = field ? [field getRaw:&raw from:rxData matchStart:matchRange.location error:&rawErr] : NO;

    NSString *valErr = nil;
    id decoded = [queryControl valueFromReply:rxData error:&valErr];
    if (!decoded) {
        return [[HeadsetDryRunReplyResult alloc] initWithOutcome:HeadsetDryRunReplyParseMismatch
                                                     parsedBytes:rxData
                                                  matchedPattern:matchPattern
                                                    matchedRange:matchRange
                                                      fieldRange:fieldRange
                                                   hasRawInteger:hasRaw
                                                      rawInteger:hasRaw ? raw : 0
                                                    decodedValue:nil
                                                  formattedValue:nil
                                                          detail:valErr ?: rawErr ?: @"value could not be decoded"];
    }

    NSString *formatted = [queryControl describeValue:decoded];
    return [[HeadsetDryRunReplyResult alloc] initWithOutcome:HeadsetDryRunReplyMatched
                                                 parsedBytes:rxData
                                              matchedPattern:matchPattern
                                                matchedRange:matchRange
                                                  fieldRange:fieldRange
                                               hasRawInteger:hasRaw
                                                  rawInteger:hasRaw ? raw : 0
                                                decodedValue:decoded
                                              formattedValue:formatted
                                                      detail:[NSString stringWithFormat:@"decoded %@", formatted]];
}

#pragma mark - HeadsetPluginDryRun

@implementation HeadsetPluginDryRun

+ (HeadsetDryRunInspection *)inspectPluginData:(NSData *)data
                                     languages:(NSArray<NSString *> *)languages
                                    appVersion:(NSString *)appVersion {
    NSMutableArray<HeadsetDryRunDiagnostic *> *diagnostics = [NSMutableArray array];
    if (!data.length) {
        [diagnostics addObject:[[HeadsetDryRunDiagnostic alloc] initWithSeverity:HeadsetDryRunSeverityError
                                                                           scope:@"json"
                                                                       itemIndex:-1
                                                                       stepIndex:-1
                                                                  itemIdentifier:nil
                                                                            line:1
                                                                          column:1
                                                                         message:@"empty plugin file"]];
        return [[HeadsetDryRunInspection alloc] initWithPlugin:nil diagnostics:diagnostics missingRequires:@[] redundantRequires:@[]];
    }

    NSError *jsonError = nil;
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
    if (!root) {
        NSInteger line = -1, column = -1;
        ExtractJSONErrorLocation(data, jsonError, &line, &column);
        NSString *msg = jsonError.userInfo[NSDebugDescriptionErrorKey] ?: jsonError.localizedDescription ?: @"invalid JSON";
        [diagnostics addObject:[[HeadsetDryRunDiagnostic alloc] initWithSeverity:HeadsetDryRunSeverityError
                                                                           scope:@"json"
                                                                       itemIndex:-1
                                                                       stepIndex:-1
                                                                  itemIdentifier:nil
                                                                            line:line
                                                                          column:column
                                                                         message:msg]];
        return [[HeadsetDryRunInspection alloc] initWithPlugin:nil diagnostics:diagnostics missingRequires:@[] redundantRequires:@[]];
    }

    NSString *parseError = nil;
    HeadsetPlugin *plugin = [HeadsetPlugin pluginFromData:data languages:languages appVersion:appVersion error:&parseError];
    if (!plugin) {
        NSString *message = parseError ?: @"plugin could not be parsed";
        NSString *scope = @"root";
        NSInteger itemIndex = -1, stepIndex = -1;
        NSString *itemIdentifier = nil;
        ParsePluginErrorScope(message, &scope, &itemIndex, &stepIndex, &itemIdentifier);
        [diagnostics addObject:[[HeadsetDryRunDiagnostic alloc] initWithSeverity:HeadsetDryRunSeverityError
                                                                           scope:scope
                                                                       itemIndex:itemIndex
                                                                       stepIndex:stepIndex
                                                                  itemIdentifier:itemIdentifier
                                                                            line:-1
                                                                          column:-1
                                                                         message:message]];
        return [[HeadsetDryRunInspection alloc] initWithPlugin:nil diagnostics:diagnostics missingRequires:@[] redundantRequires:@[]];
    }

    NSArray<NSString *> *used = plugin.usedCapabilities;
    NSSet<NSString *> *usedSet = [NSSet setWithArray:used];
    NSSet<NSString *> *declaredSet = [NSSet setWithArray:plugin.requires];
    NSSet<NSString *> *knownSet = [NSSet setWithArray:[HeadsetPlugin knownCapabilities]];

    NSMutableArray<NSString *> *missing = [NSMutableArray array];
    if (plugin.format >= 3) {
        for (NSString *cap in used) {
            if (![declaredSet containsObject:cap]) [missing addObject:cap];
        }
        if (missing.count) {
            NSString *msg = [NSString stringWithFormat:@"uses %@ without listing %@ in \"requires\"",
                             [missing componentsJoinedByString:@", "], missing.count == 1 ? @"it" : @"them"];
            [diagnostics addObject:[[HeadsetDryRunDiagnostic alloc] initWithSeverity:HeadsetDryRunSeverityWarning
                                                                               scope:@"requires"
                                                                           itemIndex:-1
                                                                           stepIndex:-1
                                                                      itemIdentifier:nil
                                                                                line:-1
                                                                              column:-1
                                                                             message:msg]];
        }
    }

    NSMutableOrderedSet<NSString *> *redundant = [NSMutableOrderedSet orderedSet];
    for (NSString *cap in plugin.requires) {
        if ([knownSet containsObject:cap] && ![usedSet containsObject:cap]) [redundant addObject:cap];
    }
    if (redundant.count) {
        NSString *msg = [NSString stringWithFormat:@"\"requires\" lists unused capability: %@",
                         [redundant.array componentsJoinedByString:@", "]];
        [diagnostics addObject:[[HeadsetDryRunDiagnostic alloc] initWithSeverity:HeadsetDryRunSeverityInfo
                                                                           scope:@"requires"
                                                                       itemIndex:-1
                                                                       stepIndex:-1
                                                                  itemIdentifier:nil
                                                                            line:-1
                                                                          column:-1
                                                                         message:msg]];
    }

    for (NSUInteger i = 0; i < plugin.controls.count; i++) {
        HeadsetControl *control = plugin.controls[i];
        for (NSString *targetID in control.refreshControls) {
            HeadsetControl *target = [plugin controlWithIdentifier:targetID];
            if (target && !target.canQuery) {
                NSString *msg = [NSString stringWithFormat:@"\"refreshControls\" names \"%@\", which has no \"query\" and will not be refreshed",
                                 targetID];
                [diagnostics addObject:[[HeadsetDryRunDiagnostic alloc] initWithSeverity:HeadsetDryRunSeverityWarning
                                                                                   scope:@"control"
                                                                               itemIndex:(NSInteger)i
                                                                               stepIndex:-1
                                                                          itemIdentifier:control.identifier
                                                                                    line:-1
                                                                                  column:-1
                                                                                 message:msg]];
            }
        }
    }

    return [[HeadsetDryRunInspection alloc] initWithPlugin:plugin
                                               diagnostics:diagnostics
                                           missingRequires:missing
                                         redundantRequires:redundant.array];
}

+ (HeadsetDryRunCompiledCommand *)compileCommand:(HeadsetCommand *)command
                                        sequence:(uint8_t)initialSequence
                                    simulatedMTU:(uint16_t)simulatedMTU {
    BOOL hasMTU = NO, hasErr = NO;
    NSArray<HeadsetDryRunCompiledStep *> *steps = CompileSteps(command.steps, initialSequence, simulatedMTU, &hasMTU, &hasErr);
    double runSeconds = command.runSeconds;
    double longestSeconds = command.longestSeconds;
    BOOL exceedsBudget = runSeconds > HeadsetCommandMaxRunSeconds;
    return [[HeadsetDryRunCompiledCommand alloc] initWithIdentifier:command.identifier ?: @""
                                                               name:command.name ?: @""
                                                            trigger:command.trigger
                                                             target:command.target ?: @""
                                                              steps:steps
                                                         runSeconds:runSeconds
                                                     longestSeconds:longestSeconds
                                                   exceedsRunBudget:exceedsBudget
                                                      hasMTUWarning:hasMTU
                                                           hasError:hasErr || exceedsBudget];
}

+ (HeadsetDryRunCompilation *)compilePlugin:(HeadsetPlugin *)plugin
                                   sequence:(uint8_t)initialSequence
                               simulatedMTU:(uint16_t)simulatedMTU
                        sampleNumericValues:(NSDictionary<NSString *, NSNumber *> *)sampleValues {
    NSMutableArray<HeadsetDryRunCompiledCommand *> *compiledCommands = [NSMutableArray arrayWithCapacity:plugin.commands.count];
    for (HeadsetCommand *command in plugin.commands) {
        [compiledCommands addObject:[self compileCommand:command sequence:initialSequence simulatedMTU:simulatedMTU]];
    }

    NSMutableArray<HeadsetDryRunCompiledControl *> *compiledControls = [NSMutableArray arrayWithCapacity:plugin.controls.count];
    for (HeadsetControl *control in plugin.controls) {
        NSMutableArray<HeadsetDryRunCompiledControlSample *> *samples = [NSMutableArray array];
        BOOL ctrlMTU = NO, ctrlErr = NO;

        if (control.write) {
            if (control.isNumeric) {
                // Min, normalized Mid (if distinct from Min/Max), Max, plus custom sample if given
                NSMutableArray<NSArray *> *targets = [NSMutableArray array];
                NSNumber *minVal = [control normalizedValue:@(control.minimum)] ?: @(control.minimum);
                NSNumber *maxVal = [control normalizedValue:@(control.maximum)] ?: @(control.maximum);
                NSNumber *midVal = [control normalizedValue:@((control.minimum + control.maximum) * 0.5)];
                [targets addObject:@[@"Min", minVal]];
                if (midVal && fabs(midVal.doubleValue - minVal.doubleValue) > 1e-9 && fabs(midVal.doubleValue - maxVal.doubleValue) > 1e-9) {
                    [targets addObject:@[@"Mid", midVal]];
                }
                [targets addObject:@[@"Max", maxVal]];
                NSNumber *custom = sampleValues[control.identifier];
                if (custom) {
                    NSNumber *normCustom = [control normalizedValue:custom] ?: custom;
                    [targets addObject:@[@"Sample", normCustom]];
                }
                for (NSArray *pair in targets) {
                    NSString *sampleLabel = pair[0];
                    id val = pair[1];
                    NSString *writeErr = nil;
                    HeadsetCommand *writeCmd = [control writeCommandForValue:val error:&writeErr];
                    NSArray<HeadsetDryRunCompiledStep *> *steps = @[];
                    if (writeCmd) {
                        BOOL sMTU = NO, sErr = NO;
                        steps = CompileSteps(writeCmd.steps, initialSequence, simulatedMTU, &sMTU, &sErr);
                        if (sMTU) ctrlMTU = YES;
                        if (sErr) ctrlErr = YES;
                    } else {
                        ctrlErr = YES;
                    }
                    [samples addObject:[[HeadsetDryRunCompiledControlSample alloc] initWithLabel:sampleLabel
                                                                                           value:val
                                                                                  formattedValue:[control describeValue:val]
                                                                                           steps:steps
                                                                                    errorMessage:writeErr]];
                }
            } else {
                for (HeadsetControlOption *option in control.options) {
                    NSString *writeErr = nil;
                    HeadsetCommand *writeCmd = [control writeCommandForValue:option.value error:&writeErr];
                    NSArray<HeadsetDryRunCompiledStep *> *steps = @[];
                    if (writeCmd) {
                        BOOL sMTU = NO, sErr = NO;
                        steps = CompileSteps(writeCmd.steps, initialSequence, simulatedMTU, &sMTU, &sErr);
                        if (sMTU) ctrlMTU = YES;
                        if (sErr) ctrlErr = YES;
                    } else {
                        ctrlErr = YES;
                    }
                    [samples addObject:[[HeadsetDryRunCompiledControlSample alloc] initWithLabel:option.label
                                                                                           value:option.value
                                                                                  formattedValue:[control describeValue:option.value]
                                                                                           steps:steps
                                                                                    errorMessage:writeErr]];
                }
            }
        }

        NSArray<HeadsetDryRunCompiledStep *> *querySteps = @[];
        NSString *queryReply = nil, *queryNack = nil, *queryFieldSummary = nil;
        if (control.canQuery) {
            HeadsetCommand *queryCmd = control.queryCommand;
            if (queryCmd) {
                BOOL qMTU = NO, qErr = NO;
                querySteps = CompileSteps(queryCmd.steps, initialSequence, simulatedMTU, &qMTU, &qErr);
                if (qMTU) ctrlMTU = YES;
                if (qErr) ctrlErr = YES;
            }
            queryReply = control.query.replyPattern;
            queryNack = control.query.nackPattern;
            if (control.query.field) queryFieldSummary = FieldSummary(control.query.field);
        }

        NSArray<HeadsetDryRunCompiledStep *> *actionSteps = @[];
        if (control.kind == HeadsetControlKindAction) {
            HeadsetCommand *actionCmd = control.actionCommand;
            if (actionCmd) {
                BOOL aMTU = NO, aErr = NO;
                actionSteps = CompileSteps(actionCmd.steps, initialSequence, simulatedMTU, &aMTU, &aErr);
                if (aMTU) ctrlMTU = YES;
                if (aErr) ctrlErr = YES;
            }
        }

        [compiledControls addObject:[[HeadsetDryRunCompiledControl alloc] initWithKey:control.key
                                                                           identifier:control.identifier
                                                                                 name:control.name
                                                                                 kind:control.kind
                                                                              samples:samples
                                                                           querySteps:querySteps
                                                                    queryReplyPattern:queryReply
                                                                     queryNackPattern:queryNack
                                                                    queryFieldSummary:queryFieldSummary
                                                                          actionSteps:actionSteps
                                                                        hasMTUWarning:ctrlMTU
                                                                             hasError:ctrlErr]];
    }

    return [[HeadsetDryRunCompilation alloc] initWithInitialSequence:initialSequence
                                                        simulatedMTU:simulatedMTU
                                                            commands:compiledCommands
                                                            controls:compiledControls];
}

+ (HeadsetDryRunSimulation *)simulatePlugin:(HeadsetPlugin *)plugin
                                    inState:(HeadsetState *)state
                             deviceVendorID:(NSNumber *)vendorID
                                  productID:(NSNumber *)productID
                                 deviceName:(NSString *)deviceName
                                ownCommands:(NSArray<HeadsetCommand *> *)ownCommands
                               otherPlugins:(NSArray<HeadsetPlugin *> *)otherPlugins
                              insertAtIndex:(NSInteger)insertAtIndex {
    // 1. Device matching (using HeadsetPluginMatch directly)
    HeadsetDryRunDeviceMatchStatus matchStatus = HeadsetDryRunDeviceMatchNoRules;
    NSMutableArray<NSNumber *> *matchedIndices = [NSMutableArray array];
    BOOL matchesDevice = NO;
    if (plugin.matches.count > 0) {
        for (NSUInteger i = 0; i < plugin.matches.count; i++) {
            if ([plugin.matches[i] matchesVendorID:vendorID productID:productID name:deviceName ?: @""]) {
                [matchedIndices addObject:@(i)];
            }
        }
        matchesDevice = [plugin matchesVendorID:vendorID productID:productID name:deviceName ?: @""];
        matchStatus = matchesDevice ? HeadsetDryRunDeviceMatchMatched : HeadsetDryRunDeviceMatchNotMatched;
    }

    // 2. Build ordered plugin list with draft plugin inserted / replaced
    NSMutableArray<HeadsetPlugin *> *orderedPlugins = [NSMutableArray array];
    NSInteger existingIndex = -1;
    for (HeadsetPlugin *other in otherPlugins ?: @[]) {
        if ([other.identifier isEqualToString:plugin.identifier]) {
            if (existingIndex < 0) existingIndex = (NSInteger)orderedPlugins.count;
            continue;
        }
        [orderedPlugins addObject:other];
    }
    NSUInteger targetIndex;
    if (insertAtIndex < 0) {
        targetIndex = existingIndex >= 0 ? (NSUInteger)existingIndex : orderedPlugins.count;
    } else {
        targetIndex = MIN((NSUInteger)insertAtIndex, orderedPlugins.count);
    }
    [orderedPlugins insertObject:plugin atIndex:targetIndex];

    NSMutableDictionary<NSString *, HeadsetPlugin *> *pluginsByID = [NSMutableDictionary dictionary];
    for (HeadsetPlugin *p in orderedPlugins) {
        if (p.identifier.length) pluginsByID[p.identifier] = p;
    }

    // 3. Command selection & condition evaluation (100% reusing HeadsetCommandSelection & HeadsetCondition)
    HeadsetCommandSelection *selection = [HeadsetCommandSelection selectionOfOwnCommands:ownCommands ?: @[]
                                                                                 plugins:orderedPlugins];
    NSDictionary<NSString *, NSString *> *providesOwners = selection.droppedByProvidesOwners;
    NSDictionary<NSString *, NSString *> *duplicateTargets = selection.droppedDuplicateTargets;

    NSMutableArray<HeadsetDryRunCommandSimulation *> *commandSims = [NSMutableArray arrayWithCapacity:plugin.commands.count];
    for (HeadsetCommand *command in plugin.commands) {
        NSString *cid = command.identifier ?: @"";
        NSString *cname = command.name.length ? command.name : [HeadsetCommand nameOfTrigger:command.trigger];
        NSString *winnerID = providesOwners[cid];
        NSString *dupTarget = duplicateTargets[cid];

        HeadsetDryRunCommandDisposition disposition;
        NSString *condSummary = command.condition ? command.condition.summary : nil;
        BOOL hasSuccess = (command.success != nil);
        BOOL successMet = hasSuccess ? [command.success holdsIn:state] : NO;
        NSString *successSummary = hasSuccess ? command.success.summary : nil;
        NSString *winnerName = nil;
        NSString *providesKey = nil;
        NSString *reason = @"";

        if (winnerID) {
            disposition = HeadsetDryRunCommandOverriddenByProvides;
            winnerName = pluginsByID[winnerID].name ?: winnerID;
            providesKey = command.provides;
            reason = selection.reasons[cid] ?: [NSString stringWithFormat:@"%@ comes first for \"%@\"", winnerID, command.provides];
        } else if (dupTarget) {
            disposition = HeadsetDryRunCommandDroppedDuplicateBytes;
            reason = selection.reasons[cid] ?: [NSString stringWithFormat:@"does the same as %@", dupTarget];
        } else if (command.condition && ![command.condition holdsIn:state]) {
            disposition = HeadsetDryRunCommandSkippedByCondition;
            reason = [NSString stringWithFormat:@"condition not met: %@", condSummary ?: @""];
        } else {
            disposition = HeadsetDryRunCommandWillRun;
            if (hasSuccess) {
                reason = successMet ? @"will run (success condition already met)" : @"will run";
            } else {
                reason = @"will run";
            }
        }

        [commandSims addObject:[[HeadsetDryRunCommandSimulation alloc] initWithCommandIdentifier:cid
                                                                                     commandName:cname
                                                                                         trigger:command.trigger
                                                                                     disposition:disposition
                                                                                conditionSummary:condSummary
                                                                             hasSuccessCondition:hasSuccess
                                                                             successCurrentlyMet:successMet
                                                                         successConditionSummary:successSummary
                                                                         winningPluginIdentifier:winnerID
                                                                               winningPluginName:winnerName
                                                                                     providesKey:providesKey
                                                                       duplicateTargetIdentifier:dupTarget
                                                                                          reason:reason]];
    }

    // 4. Control visibility / provides occlusion (exact match with AppModel.headsetControls(for:))
    NSMutableDictionary<NSString *, HeadsetPlugin *> *controlOwners = [NSMutableDictionary dictionary];
    NSMutableArray<HeadsetDryRunControlSimulation *> *controlSims = [NSMutableArray arrayWithCapacity:plugin.controls.count];
    for (HeadsetPlugin *p in orderedPlugins) {
        if (p == plugin) {
            for (HeadsetControl *control in plugin.controls) {
                HeadsetPlugin *winner = control.provides.length ? controlOwners[control.provides] : nil;
                if (winner) {
                    [controlSims addObject:[[HeadsetDryRunControlSimulation alloc] initWithControlKey:control.key
                                                                                    controlIdentifier:control.identifier
                                                                                          controlName:control.name
                                                                                          disposition:HeadsetDryRunControlOverriddenByProvides
                                                                              winningPluginIdentifier:winner.identifier
                                                                                    winningPluginName:winner.name
                                                                                          providesKey:control.provides]];
                } else {
                    [controlSims addObject:[[HeadsetDryRunControlSimulation alloc] initWithControlKey:control.key
                                                                                    controlIdentifier:control.identifier
                                                                                          controlName:control.name
                                                                                          disposition:HeadsetDryRunControlVisible
                                                                              winningPluginIdentifier:nil
                                                                                    winningPluginName:nil
                                                                                          providesKey:control.provides.length ? control.provides : nil]];
                }
            }
            break;
        }
        for (NSString *key in PluginProvidedKeys(p)) {
            if (!controlOwners[key]) controlOwners[key] = p;
        }
    }

    return [[HeadsetDryRunSimulation alloc] initWithDeviceMatchStatus:matchStatus
                                                        matchesDevice:matchesDevice
                                                   matchedRuleIndices:matchedIndices
                                                             commands:commandSims
                                                             controls:controlSims];
}

+ (HeadsetDryRunReplyResult *)testReplyHex:(NSString *)hex
                                forCommand:(HeadsetCommand *)command
                                 stepIndex:(NSUInteger)stepIndex {
    if (stepIndex >= command.steps.count) {
        return [[HeadsetDryRunReplyResult alloc] initWithOutcome:HeadsetDryRunReplyNotApplicable
                                                     parsedBytes:nil
                                                  matchedPattern:nil
                                                    matchedRange:NSMakeRange(NSNotFound, 0)
                                                      fieldRange:NSMakeRange(NSNotFound, 0)
                                                   hasRawInteger:NO
                                                      rawInteger:0
                                                    decodedValue:nil
                                                  formattedValue:nil
                                                          detail:@"step index out of range"];
    }
    HeadsetCommandStep *step = command.steps[stepIndex];
    if (step.kind != HeadsetStepExpect || !step.pattern.length) {
        return [[HeadsetDryRunReplyResult alloc] initWithOutcome:HeadsetDryRunReplyNotApplicable
                                                     parsedBytes:nil
                                                  matchedPattern:nil
                                                    matchedRange:NSMakeRange(NSNotFound, 0)
                                                      fieldRange:NSMakeRange(NSNotFound, 0)
                                                   hasRawInteger:NO
                                                      rawInteger:0
                                                    decodedValue:nil
                                                  formattedValue:nil
                                                          detail:@"step is not an expect step"];
    }
    return TestReplyAgainstPattern(hex, step.pattern, step.nackPattern, nil);
}

+ (HeadsetDryRunReplyResult *)testReplyHex:(NSString *)hex
                                forControl:(HeadsetControl *)control
                                      mode:(HeadsetDryRunReplyMode)mode {
    if (mode == HeadsetDryRunReplyModeAck) {
        if (!control.write.ackPattern.length) {
            return [[HeadsetDryRunReplyResult alloc] initWithOutcome:HeadsetDryRunReplyNotApplicable
                                                         parsedBytes:nil
                                                      matchedPattern:nil
                                                        matchedRange:NSMakeRange(NSNotFound, 0)
                                                          fieldRange:NSMakeRange(NSNotFound, 0)
                                                       hasRawInteger:NO
                                                          rawInteger:0
                                                        decodedValue:nil
                                                      formattedValue:nil
                                                              detail:@"control has no set ack pattern"];
        }
        return TestReplyAgainstPattern(hex, control.write.ackPattern, control.write.nackPattern, nil);
    }
    if (!control.canQuery) {
        return [[HeadsetDryRunReplyResult alloc] initWithOutcome:HeadsetDryRunReplyNotApplicable
                                                     parsedBytes:nil
                                                  matchedPattern:nil
                                                    matchedRange:NSMakeRange(NSNotFound, 0)
                                                      fieldRange:NSMakeRange(NSNotFound, 0)
                                                   hasRawInteger:NO
                                                      rawInteger:0
                                                    decodedValue:nil
                                                  formattedValue:nil
                                                          detail:@"control has no query"];
    }
    return TestReplyAgainstPattern(hex, control.query.replyPattern, control.query.nackPattern, control);
}

+ (HeadsetDryRunReplyResult *)testReplyHex:(NSString *)hex
                                forControl:(HeadsetControl *)control
                           actionStepIndex:(NSUInteger)stepIndex {
    HeadsetCommand *action = control.actionCommand;
    if (!action) {
        return [[HeadsetDryRunReplyResult alloc] initWithOutcome:HeadsetDryRunReplyNotApplicable
                                                     parsedBytes:nil
                                                  matchedPattern:nil
                                                    matchedRange:NSMakeRange(NSNotFound, 0)
                                                      fieldRange:NSMakeRange(NSNotFound, 0)
                                                   hasRawInteger:NO
                                                      rawInteger:0
                                                    decodedValue:nil
                                                  formattedValue:nil
                                                          detail:@"control is not an action"];
    }
    return [self testReplyHex:hex forCommand:action stepIndex:stepIndex];
}

@end
