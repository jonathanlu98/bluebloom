// Pure in-memory offline dry-run engine for Blue Bloom plugins: static inspection with JSON line/column and capability
// diagnostics, full command and control frame compilation with sequence/MTU checks, condition and priority simulation, and
// mock RX reply testing (matching the live runner's nack-first order and field decoding).
//
// Read-only and completely isolated from Bluetooth, ClassicXPC, MediaStreamer and live control channels.

#import <Foundation/Foundation.h>
#import "HeadsetCommands.h"

NS_ASSUME_NONNULL_BEGIN

#pragma mark - 1. Static Inspection & Diagnostics

typedef NS_ENUM(NSInteger, HeadsetDryRunSeverity) {
    HeadsetDryRunSeverityInfo,
    HeadsetDryRunSeverityWarning,
    HeadsetDryRunSeverityError,
};

@interface HeadsetDryRunDiagnostic : NSObject
@property (nonatomic, readonly) HeadsetDryRunSeverity severity;
// "json" | "root" | "match" | "frame" | "control" | "command" | "requires"
@property (nonatomic, readonly, copy) NSString *scope;
// 0-based index in the array (match / control / command); -1 when not applicable
@property (nonatomic, readonly) NSInteger itemIndex;
// 0-based step or option index inside a command or control; -1 when not applicable
@property (nonatomic, readonly) NSInteger stepIndex;
// Frame name, control id, or command identifier when known
@property (nonatomic, readonly, copy, nullable) NSString *itemIdentifier;
// 1-based line and column for JSON syntax errors; -1 when unknown
@property (nonatomic, readonly) NSInteger line;
@property (nonatomic, readonly) NSInteger column;
@property (nonatomic, readonly, copy) NSString *message;
@end

@interface HeadsetDryRunInspection : NSObject
@property (nonatomic, readonly, nullable) HeadsetPlugin *plugin;
@property (nonatomic, readonly) BOOL valid;
@property (nonatomic, readonly) NSArray<HeadsetDryRunDiagnostic *> *diagnostics;
// Capabilities used by a format 3+ plugin that are missing from its "requires" array
@property (nonatomic, readonly) NSArray<NSString *> *missingRequires;
// Known capabilities listed in "requires" that the plugin does not actually use
@property (nonatomic, readonly) NSArray<NSString *> *redundantRequires;
@end

#pragma mark - 2. Frame Compilation

typedef NS_ENUM(NSInteger, HeadsetDryRunMTUStatus) {
    HeadsetDryRunMTUStatusOK,
    HeadsetDryRunMTUStatusExceedsSimulatedMTU,
    HeadsetDryRunMTUStatusExceedsHardLimit1024,
};

@interface HeadsetDryRunCompiledStep : NSObject
@property (nonatomic, readonly) NSUInteger stepIndex;
@property (nonatomic, readonly) HeadsetStepKind kind;
@property (nonatomic, readonly, copy, nullable) NSData *bytes;
@property (nonatomic, readonly, copy, nullable) NSString *hex;
@property (nonatomic, readonly) NSUInteger byteLength;
@property (nonatomic, readonly) BOOL usesSequence;
@property (nonatomic, readonly) uint8_t sequenceUsed;
@property (nonatomic, readonly) HeadsetDryRunMTUStatus mtuStatus;
@property (nonatomic, readonly) double seconds;
@property (nonatomic, readonly, copy, nullable) NSString *pattern;
@property (nonatomic, readonly, copy, nullable) NSString *nackPattern;
@property (nonatomic, readonly) BOOL continueOnFail;
@property (nonatomic, readonly, copy, nullable) NSString *errorMessage;
@end

@interface HeadsetDryRunCompiledCommand : NSObject
@property (nonatomic, readonly, copy) NSString *identifier;
@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly) HeadsetCommandTrigger trigger;
@property (nonatomic, readonly, copy) NSString *target;
@property (nonatomic, readonly) NSArray<HeadsetDryRunCompiledStep *> *steps;
@property (nonatomic, readonly) double runSeconds;
@property (nonatomic, readonly) double longestSeconds;
@property (nonatomic, readonly) BOOL exceedsRunBudget;
@property (nonatomic, readonly) BOOL hasMTUWarning;
@property (nonatomic, readonly) BOOL hasError;
@end

@interface HeadsetDryRunCompiledControlSample : NSObject
// Option label ("Sound quality") or numeric sample label ("Min", "Mid", "Max", "Sample")
@property (nonatomic, readonly, copy) NSString *label;
@property (nonatomic, readonly) id value;
@property (nonatomic, readonly, copy) NSString *formattedValue;
@property (nonatomic, readonly) NSArray<HeadsetDryRunCompiledStep *> *steps;
@property (nonatomic, readonly, copy, nullable) NSString *errorMessage;
@end

@interface HeadsetDryRunCompiledControl : NSObject
@property (nonatomic, readonly, copy) NSString *key;
@property (nonatomic, readonly, copy) NSString *identifier;
@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly) HeadsetControlKind kind;
@property (nonatomic, readonly) NSArray<HeadsetDryRunCompiledControlSample *> *samples;
@property (nonatomic, readonly) NSArray<HeadsetDryRunCompiledStep *> *querySteps;
@property (nonatomic, readonly, copy, nullable) NSString *queryReplyPattern;
@property (nonatomic, readonly, copy, nullable) NSString *queryNackPattern;
@property (nonatomic, readonly, copy, nullable) NSString *queryFieldSummary;
@property (nonatomic, readonly) NSArray<HeadsetDryRunCompiledStep *> *actionSteps;
@property (nonatomic, readonly) BOOL hasMTUWarning;
@property (nonatomic, readonly) BOOL hasError;
@end

@interface HeadsetDryRunCompilation : NSObject
@property (nonatomic, readonly) uint8_t initialSequence;
@property (nonatomic, readonly) uint16_t simulatedMTU;
@property (nonatomic, readonly) NSArray<HeadsetDryRunCompiledCommand *> *commands;
@property (nonatomic, readonly) NSArray<HeadsetDryRunCompiledControl *> *controls;
@end

#pragma mark - 3. Condition & Priority Simulation

typedef NS_ENUM(NSInteger, HeadsetDryRunDeviceMatchStatus) {
    HeadsetDryRunDeviceMatchNoRules,
    HeadsetDryRunDeviceMatchMatched,
    HeadsetDryRunDeviceMatchNotMatched,
};

typedef NS_ENUM(NSInteger, HeadsetDryRunCommandDisposition) {
    HeadsetDryRunCommandWillRun,
    HeadsetDryRunCommandSkippedByCondition,
    HeadsetDryRunCommandOverriddenByProvides,
    HeadsetDryRunCommandDroppedDuplicateBytes,
};

@interface HeadsetDryRunCommandSimulation : NSObject
@property (nonatomic, readonly, copy) NSString *commandIdentifier;
@property (nonatomic, readonly, copy) NSString *commandName;
@property (nonatomic, readonly) HeadsetCommandTrigger trigger;
@property (nonatomic, readonly) HeadsetDryRunCommandDisposition disposition;
@property (nonatomic, readonly, copy, nullable) NSString *conditionSummary;
@property (nonatomic, readonly) BOOL hasSuccessCondition;
@property (nonatomic, readonly) BOOL successCurrentlyMet;
@property (nonatomic, readonly, copy, nullable) NSString *successConditionSummary;
@property (nonatomic, readonly, copy, nullable) NSString *winningPluginIdentifier;
@property (nonatomic, readonly, copy, nullable) NSString *winningPluginName;
@property (nonatomic, readonly, copy, nullable) NSString *providesKey;
@property (nonatomic, readonly, copy, nullable) NSString *duplicateTargetIdentifier;
@property (nonatomic, readonly, copy) NSString *reason;
@end

typedef NS_ENUM(NSInteger, HeadsetDryRunControlDisposition) {
    HeadsetDryRunControlVisible,
    HeadsetDryRunControlOverriddenByProvides,
};

@interface HeadsetDryRunControlSimulation : NSObject
@property (nonatomic, readonly, copy) NSString *controlKey;
@property (nonatomic, readonly, copy) NSString *controlIdentifier;
@property (nonatomic, readonly, copy) NSString *controlName;
@property (nonatomic, readonly) HeadsetDryRunControlDisposition disposition;
@property (nonatomic, readonly, copy, nullable) NSString *winningPluginIdentifier;
@property (nonatomic, readonly, copy, nullable) NSString *winningPluginName;
@property (nonatomic, readonly, copy, nullable) NSString *providesKey;
@end

@interface HeadsetDryRunSimulation : NSObject
@property (nonatomic, readonly) HeadsetDryRunDeviceMatchStatus deviceMatchStatus;
@property (nonatomic, readonly) BOOL matchesDevice;
// 0-based indices into plugin.matches that matched the simulated device
@property (nonatomic, readonly) NSArray<NSNumber *> *matchedRuleIndices;
@property (nonatomic, readonly) NSArray<HeadsetDryRunCommandSimulation *> *commands;
@property (nonatomic, readonly) NSArray<HeadsetDryRunControlSimulation *> *controls;
@end

#pragma mark - 4. Mock RX Reply Tester

typedef NS_ENUM(NSInteger, HeadsetDryRunReplyMode) {
    HeadsetDryRunReplyModeAck,
    HeadsetDryRunReplyModeQuery,
};

typedef NS_ENUM(NSInteger, HeadsetDryRunReplyOutcome) {
    HeadsetDryRunReplyInvalidHex,
    HeadsetDryRunReplyNack,
    HeadsetDryRunReplyNoMatch,
    HeadsetDryRunReplyMatched,
    HeadsetDryRunReplyParseMismatch,
    HeadsetDryRunReplyNotApplicable,
};

@interface HeadsetDryRunReplyResult : NSObject
@property (nonatomic, readonly) HeadsetDryRunReplyOutcome outcome;
@property (nonatomic, readonly, copy, nullable) NSData *parsedBytes;
@property (nonatomic, readonly, copy, nullable) NSString *matchedPattern;
// Byte range in parsedBytes where nack or match pattern matched; {NSNotFound, 0} when none
@property (nonatomic, readonly) NSRange matchedRange;
// Byte range in parsedBytes read by query.reply.field; {NSNotFound, 0} when none or out of bounds
@property (nonatomic, readonly) NSRange fieldRange;
// YES when query.reply.field extracted a raw integer (kept even on ParseMismatch to aid offset/map debugging)
@property (nonatomic, readonly) BOOL hasRawInteger;
@property (nonatomic, readonly) int64_t rawInteger;
@property (nonatomic, readonly, nullable) id decodedValue;
@property (nonatomic, readonly, copy, nullable) NSString *formattedValue;
@property (nonatomic, readonly, copy) NSString *detail;
@end

#pragma mark - Entry Point

@interface HeadsetPluginDryRun : NSObject

// 1. Static validation + JSON line/column errors + capability diagnostics
+ (HeadsetDryRunInspection *)inspectPluginData:(NSData *)data
                                     languages:(nullable NSArray<NSString *> *)languages
                                    appVersion:(nullable NSString *)appVersion
    NS_SWIFT_NAME(inspect(_:languages:appVersion:));

// 2. Full frame compilation for all commands and controls (simulatedMTU == 0 disables simulated MTU check)
+ (HeadsetDryRunCompilation *)compilePlugin:(HeadsetPlugin *)plugin
                                   sequence:(uint8_t)initialSequence
                               simulatedMTU:(uint16_t)simulatedMTU
                        sampleNumericValues:(nullable NSDictionary<NSString *, NSNumber *> *)sampleValues
    NS_SWIFT_NAME(compile(_:sequence:simulatedMTU:sampleNumericValues:));

// Compiles a single command's steps starting at sequence (useful for interactive preview traffic)
+ (HeadsetDryRunCompiledCommand *)compileCommand:(HeadsetCommand *)command
                                        sequence:(uint8_t)initialSequence
                                    simulatedMTU:(uint16_t)simulatedMTU
    NS_SWIFT_NAME(compileCommand(_:sequence:simulatedMTU:));

// 3. Condition, device-match and plugin-priority simulation.
// insertAtIndex: 0-based position in the effective plugin list (after removing any existing copy of plugin.identifier
// from otherPlugins); pass -1 to replace an existing copy in place or append at the end if new.
+ (HeadsetDryRunSimulation *)simulatePlugin:(HeadsetPlugin *)plugin
                                    inState:(HeadsetState *)state
                             deviceVendorID:(nullable NSNumber *)vendorID
                                  productID:(nullable NSNumber *)productID
                                 deviceName:(NSString *)deviceName
                                ownCommands:(nullable NSArray<HeadsetCommand *> *)ownCommands
                               otherPlugins:(nullable NSArray<HeadsetPlugin *> *)otherPlugins
                              insertAtIndex:(NSInteger)insertAtIndex
    NS_SWIFT_NAME(simulate(_:in:vendorID:productID:deviceName:ownCommands:otherPlugins:insertAt:));

// 4. Mock RX reply testers (nack checked before expect/ack/reply, matching HeadsetCommandRunner)
+ (HeadsetDryRunReplyResult *)testReplyHex:(NSString *)hex
                                forCommand:(HeadsetCommand *)command
                                 stepIndex:(NSUInteger)stepIndex
    NS_SWIFT_NAME(testReply(_:for:stepIndex:));

+ (HeadsetDryRunReplyResult *)testReplyHex:(NSString *)hex
                                forControl:(HeadsetControl *)control
                                      mode:(HeadsetDryRunReplyMode)mode
    NS_SWIFT_NAME(testReply(_:for:mode:));

+ (HeadsetDryRunReplyResult *)testReplyHex:(NSString *)hex
                                forControl:(HeadsetControl *)control
                           actionStepIndex:(NSUInteger)stepIndex
    NS_SWIFT_NAME(testReply(_:for:actionStepIndex:));

@end

NS_ASSUME_NONNULL_END
