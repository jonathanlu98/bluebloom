// Offline dry-run engine test (Engine/HeadsetPluginDryRun): static inspection with JSON line/column and capability
// diagnostics, full multi-step command and control frame compilation with sequence rollover and MTU thresholds, condition
// and priority simulation, and mock RX reply testing (nack-first priority, negative offset + mask/shift, ParseMismatch
// preserving rawInteger). Zero Bluetooth or network dependencies.
// bazel test //tools/codectest:headset_plugin_dryrun; exit code is 0 when everything passes.

#import <Foundation/Foundation.h>
#import "HeadsetPluginDryRun.h"

static int gFailures;

static void Check(BOOL ok, NSString *what) {
    printf("  %s %s\n", ok ? "ok  " : "FAIL", what.UTF8String);
    if (!ok) gFailures++;
}

static NSData *UTF8(NSString *text) {
    return [text dataUsingEncoding:NSUTF8StringEncoding];
}

// Exact copy of docs/plugins/huawei-freebuds-sound-quality.bbplugin for sandboxed deterministic testing
static NSString *HuaweiFreeBudsPluginJSON(void) {
    return @"{\n"
           @"  \"format\": 3,\n"
           @"  \"requires\": [\"controls\", \"frames\", \"choice\", \"importance\", \"backoff\", \"checksum.crc16-xmodem\"],\n"
           @"  \"minAppVersion\": \"1.2.0\",\n"
           @"  \"id\": \"app.bluebloom.huawei-freebuds-sound-quality\",\n"
           @"  \"version\": \"2.0.0\",\n"
           @"  \"name\": { \"en\": \"HUAWEI FreeBuds: prioritise sound quality\", \"zh-Hans\": \"华为 FreeBuds：音质优先\" },\n"
           @"  \"author\": \"Blue Bloom\",\n"
           @"  \"match\": [ { \"name\": \"*FreeBuds*\" } ],\n"
           @"  \"transport\": { \"type\": \"rfcomm\", \"service\": \"spp\" },\n"
           @"  \"frames\": {\n"
           @"    \"huawei\": {\n"
           @"      \"layout\": \"5A {len:u16be} 00 {body} {crc:crc16-xmodem}\",\n"
           @"      \"len\": { \"covers\": \"rest\" },\n"
           @"      \"crc\": { \"from\": 0 }\n"
           @"    }\n"
           @"  },\n"
           @"  \"controls\": [\n"
           @"    {\n"
           @"      \"id\": \"sound-mode\",\n"
           @"      \"type\": \"choice\",\n"
           @"      \"provides\": \"huawei.sound-mode\",\n"
           @"      \"name\": { \"en\": \"Audio priority\", \"zh-Hans\": \"音频优先\" },\n"
           @"      \"options\": [\n"
           @"        { \"value\": \"quality\", \"label\": { \"en\": \"Sound quality\" }, \"bytes\": \"01\" },\n"
           @"        { \"value\": \"connection\", \"label\": { \"en\": \"Connection\" }, \"bytes\": \"00\" }\n"
           @"      ],\n"
           @"      \"set\": { \"frame\": \"huawei\", \"body\": \"2B A2 01 01 {bytes}\" },\n"
           @"      \"sync\": \"writeOnly\",\n"
           @"      \"remember\": \"none\"\n"
           @"    }\n"
           @"  ],\n"
           @"  \"commands\": [\n"
           @"    {\n"
           @"      \"name\": { \"en\": \"Prioritise sound quality\" },\n"
           @"      \"trigger\": \"beforeCodecSelection\",\n"
           @"      \"when\": { \"codecNotOffered\": \"LDAC\" },\n"
           @"      \"set\": { \"control\": \"sound-mode\", \"value\": \"quality\", \"wait\": 0.5 },\n"
           @"      \"then\": \"rereadCodecs\",\n"
           @"      \"success\": { \"codecOffered\": \"LDAC\" },\n"
           @"      \"importance\": \"critical\",\n"
           @"      \"retry\": { \"times\": 1, \"interval\": 1, \"backoff\": 2 }\n"
           @"    }\n"
           @"  ]\n"
           @"}\n";
}

#pragma mark - 1. Static Inspection Tests

static void TestStaticInspection(void) {
    printf("1. Static inspection & capability diagnostics\n");

    // Empty data
    HeadsetDryRunInspection *empty = [HeadsetPluginDryRun inspectPluginData:[NSData data] languages:@[@"en"] appVersion:nil];
    Check(!empty.valid && empty.plugin == nil, @"empty data is invalid");
    Check(empty.diagnostics.count == 1 && [empty.diagnostics[0].scope isEqualToString:@"json"] &&
          empty.diagnostics[0].line == 1 && empty.diagnostics[0].column == 1, @"empty data reports json line 1 col 1");

    // Multiline JSON syntax error (line 4 has trailing comma / bad token)
    NSString *badJSON = @"{\n  \"format\": 3,\n  \"id\": \"test.bad\",\n  \"version\": ,\n  \"name\": \"Bad\"\n}\n";
    HeadsetDryRunInspection *syntax = [HeadsetPluginDryRun inspectPluginData:UTF8(badJSON) languages:@[@"en"] appVersion:nil];
    Check(!syntax.valid && syntax.diagnostics.count == 1, @"syntax error produces 1 diagnostic");
    HeadsetDryRunDiagnostic *sd = syntax.diagnostics[0];
    Check(sd.severity == HeadsetDryRunSeverityError && [sd.scope isEqualToString:@"json"], @"syntax error scope is json");
    Check(sd.line == 4 && sd.column >= 1, [NSString stringWithFormat:@"syntax error line=4 col>=1 (got %ld:%ld)", (long)sd.line, (long)sd.column]);

    // UTF-8 multibyte Chinese string before syntax error: column must be character-based (19, not UTF-8 byte column 27) and >= 1
    NSString *utf8BadJSON = @"{\n  \"name\": \"华为音质\", ,\n  \"version\": \"1.0.0\"\n}\n";
    HeadsetDryRunInspection *utf8Syntax = [HeadsetPluginDryRun inspectPluginData:UTF8(utf8BadJSON) languages:@[@"en"] appVersion:nil];
    Check(!utf8Syntax.valid && utf8Syntax.diagnostics.count == 1, @"UTF-8 syntax error produces 1 diagnostic");
    HeadsetDryRunDiagnostic *usd = utf8Syntax.diagnostics[0];
    Check([usd.scope isEqualToString:@"json"] && usd.line == 2 && usd.column == 19,
          [NSString stringWithFormat:@"UTF-8 syntax error line=2 char col=19 (got %ld:%ld)", (long)usd.line, (long)usd.column]);

    // Truncated EOF JSON error must report column >= 1 (never 0)
    NSString *eofBadJSON = @"{\"name\": \"华为\"";
    HeadsetDryRunInspection *eofSyntax = [HeadsetPluginDryRun inspectPluginData:UTF8(eofBadJSON) languages:@[@"en"] appVersion:nil];
    Check(!eofSyntax.valid && eofSyntax.diagnostics.count == 1 && eofSyntax.diagnostics[0].line == 1 && eofSyntax.diagnostics[0].column >= 1,
          [NSString stringWithFormat:@"truncated EOF reports line=1 col>=1 (got %ld:%ld)",
           (long)eofSyntax.diagnostics.firstObject.line, (long)eofSyntax.diagnostics.firstObject.column]);

    // Match scope error
    NSString *badMatch = @"{\"format\": 2, \"id\": \"t.m\", \"version\": \"1.0.0\", \"name\": \"M\", \"match\": [{\"name\": \"A\"}, {\"vendorId\": \"nope\"}], \"commands\": [{\"trigger\": \"streamStart\", \"steps\": [{\"send\": \"01\"}]}]}";
    HeadsetDryRunInspection *matchIns = [HeadsetPluginDryRun inspectPluginData:UTF8(badMatch) languages:@[@"en"] appVersion:nil];
    Check(!matchIns.valid && [matchIns.diagnostics[0].scope isEqualToString:@"match"] && matchIns.diagnostics[0].itemIndex == 1,
          @"match 2 error maps to scope=match itemIndex=1");

    // Frame scope error
    NSString *badFrame = @"{\"format\": 3, \"id\": \"t.f\", \"version\": \"1.0.0\", \"name\": \"F\", \"frames\": {\"hdr\": {\"layout\": \"AA BB\"}}, \"commands\": [{\"trigger\": \"streamStart\", \"steps\": [{\"send\": \"01\"}]}]}";
    HeadsetDryRunInspection *frameIns = [HeadsetPluginDryRun inspectPluginData:UTF8(badFrame) languages:@[@"en"] appVersion:nil];
    Check(!frameIns.valid && [frameIns.diagnostics[0].scope isEqualToString:@"frame"] &&
          [frameIns.diagnostics[0].itemIdentifier isEqualToString:@"hdr"],
          @"frame error maps to scope=frame itemIdentifier=hdr");

    // Control scope error (control 2 ("anc"), step 1)
    NSString *badCtrl = @"{\"format\": 3, \"id\": \"t.c\", \"version\": \"1.0.0\", \"name\": \"C\", \"controls\": ["
                        @"{\"id\": \"ok\", \"type\": \"toggle\", \"name\": \"OK\", \"on\": \"01\", \"off\": \"00\", \"set\": {\"body\": \"AA {bytes}\"}},"
                        @"{\"id\": \"act\", \"type\": \"action\", \"name\": \"Act\", \"steps\": [{\"send\": \"ZZ\"}]}]}";
    HeadsetDryRunInspection *ctrlIns = [HeadsetPluginDryRun inspectPluginData:UTF8(badCtrl) languages:@[@"en"] appVersion:nil];
    Check(!ctrlIns.valid && [ctrlIns.diagnostics[0].scope isEqualToString:@"control"] &&
          ctrlIns.diagnostics[0].itemIndex == 1 && ctrlIns.diagnostics[0].stepIndex == 0 &&
          [ctrlIns.diagnostics[0].itemIdentifier isEqualToString:@"act"],
          @"control action step error maps to scope=control itemIndex=1 stepIndex=0 id=act");

    // Command step scope error (command 1, step 2)
    NSString *badCmd = @"{\"format\": 2, \"id\": \"t.cmd\", \"version\": \"1.0.0\", \"name\": \"Cmd\", \"commands\": ["
                       @"{\"trigger\": \"streamStart\", \"steps\": [{\"send\": \"01\"}, {\"wait\": 999}]}]}";
    HeadsetDryRunInspection *cmdIns = [HeadsetPluginDryRun inspectPluginData:UTF8(badCmd) languages:@[@"en"] appVersion:nil];
    Check(!cmdIns.valid && [cmdIns.diagnostics[0].scope isEqualToString:@"command"] &&
          cmdIns.diagnostics[0].itemIndex == 0 && cmdIns.diagnostics[0].stepIndex == 1,
          @"command 1 step 2 error maps to scope=command itemIndex=0 stepIndex=1");

    // Valid HUAWEI FreeBuds plugin: zero missing, zero redundant
    HeadsetDryRunInspection *hwIns = [HeadsetPluginDryRun inspectPluginData:UTF8(HuaweiFreeBudsPluginJSON()) languages:@[@"en"] appVersion:@"1.3.0"];
    Check(hwIns.valid && hwIns.plugin != nil, @"HUAWEI FreeBuds plugin parses cleanly");
    Check(hwIns.missingRequires.count == 0 && hwIns.redundantRequires.count == 0 && hwIns.diagnostics.count == 0,
          @"HUAWEI FreeBuds plugin has zero missing/redundant requires");

    // Missing & redundant requires detection
    NSString *capPlugin = @"{\"format\": 3, \"requires\": [\"controls\", \"slider\"], \"id\": \"t.cap\", \"version\": \"1.0.0\", \"name\": \"Cap\","
                          @"\"frames\": {\"f\": {\"layout\": \"AA {body} {crc:crc8}\"}},"
                          @"\"controls\": [{\"id\": \"sw\", \"type\": \"toggle\", \"name\": \"Sw\", \"on\": \"01\", \"off\": \"00\","
                          @"\"set\": {\"frame\": \"f\", \"body\": \"01 {bytes}\"}}]}";
    HeadsetDryRunInspection *capIns = [HeadsetPluginDryRun inspectPluginData:UTF8(capPlugin) languages:@[@"en"] appVersion:nil];
    Check(capIns.valid, @"capability warning plugin is still valid");
    Check([capIns.missingRequires containsObject:@"frames"] &&
          [capIns.missingRequires containsObject:@"toggle"] &&
          [capIns.missingRequires containsObject:@"checksum.crc8"],
          @"missingRequires detects frames, toggle, checksum.crc8");
    Check([capIns.redundantRequires isEqualToArray:@[@"slider"]], @"redundantRequires detects unused slider");
    Check(capIns.diagnostics.count == 2 &&
          capIns.diagnostics[0].severity == HeadsetDryRunSeverityWarning &&
          capIns.diagnostics[1].severity == HeadsetDryRunSeverityInfo,
          @"emits Warning for missing and Info for redundant requires");
}

#pragma mark - 2. Frame Compilation Tests

static void TestFrameCompilation(void) {
    printf("2. Frame compilation, sequence rollover & MTU checks\n");

    // HUAWEI FreeBuds exact frame bytes
    HeadsetDryRunInspection *hwIns = [HeadsetPluginDryRun inspectPluginData:UTF8(HuaweiFreeBudsPluginJSON()) languages:@[@"en"] appVersion:nil];
    HeadsetDryRunCompilation *hwComp = [HeadsetPluginDryRun compilePlugin:hwIns.plugin sequence:0 simulatedMTU:127 sampleNumericValues:nil];
    Check(hwComp.commands.count == 1 && hwComp.controls.count == 1, @"HUAWEI compilation has 1 command and 1 control");
    HeadsetDryRunCompiledCommand *hwCmd = hwComp.commands[0];
    Check(hwCmd.steps.count == 2 && hwCmd.steps[0].kind == HeadsetStepSend && hwCmd.steps[1].kind == HeadsetStepWait,
          @"HUAWEI command expands send + wait steps");
    Check([hwCmd.steps[0].hex isEqualToString:@"5A 00 06 00 2B A2 01 01 01 B5 EF"],
          [NSString stringWithFormat:@"HUAWEI sound-quality exact TX hex (got %@)", hwCmd.steps[0].hex]);
    Check(hwCmd.steps[0].mtuStatus == HeadsetDryRunMTUStatusOK && !hwCmd.hasMTUWarning && !hwCmd.hasError,
          @"HUAWEI 11-byte frame passes 127B MTU");
    Check(fabs(hwCmd.runSeconds - 0.5) < 1e-6 && hwCmd.longestSeconds > 1.5, @"HUAWEI runSeconds and longestSeconds reported");

    HeadsetDryRunCompiledControl *hwCtrl = hwComp.controls[0];
    Check(hwCtrl.samples.count == 2, @"HUAWEI choice control expands 2 options");
    Check([hwCtrl.samples[0].steps[0].hex isEqualToString:@"5A 00 06 00 2B A2 01 01 01 B5 EF"], @"choice option 0 hex matches");
    Check(hwCtrl.samples[1].steps[0].byteLength == 11 && ![hwCtrl.samples[1].steps[0].hex isEqualToString:hwCtrl.samples[0].steps[0].hex],
          @"choice option 1 produces distinct 11-byte CRC frame");

    // Multi-step sequence increment + rollover at 255 -> 0 + slider min/mid/max/sample + query + action + MTU 127B warning
    NSMutableString *bigPayloadHex = [NSMutableString string];
    for (int i = 0; i < 140; i++) [bigPayloadHex appendString:(i ? @" AA" : @"AA")];
    NSString *fullJSON = [NSString stringWithFormat:
        @"{\"format\": 3, \"id\": \"t.full\", \"version\": \"1.0.0\", \"name\": \"Full\","
        @"\"frames\": {\"seqf\": {\"layout\": \"AA {seq:u8} {body} {crc:sum8}\"}},"
        @"\"controls\": ["
        @"  {\"id\": \"bass\", \"type\": \"slider\", \"name\": \"Bass\", \"min\": -6, \"max\": 6, \"step\": 1, \"unit\": \"dB\", \"encode\": {\"type\": \"i8\"},"
        @"   \"set\": {\"frame\": \"seqf\", \"body\": \"10 {value}\", \"ack\": {\"match\": \"BB 10 00\", \"nack\": \"BB 10 FF\"}},"
        @"   \"query\": {\"frame\": \"seqf\", \"body\": \"11\", \"reply\": {\"match\": \"BB 11 ??\", \"field\": {\"offset\": 2, \"type\": \"i8\"}}}},"
        @"  {\"id\": \"beep\", \"type\": \"action\", \"name\": \"Beep\", \"steps\": [{\"send\": {\"frame\": \"seqf\", \"body\": \"20\"}}, {\"wait\": 0.2}]}"
        @"],"
        @"\"commands\": ["
        @"  {\"name\": \"TwoSeq\", \"trigger\": \"linkReady\", \"steps\": ["
        @"    {\"send\": {\"frame\": \"seqf\", \"body\": \"01\"}},"
        @"    {\"send\": {\"frame\": \"seqf\", \"body\": \"02\"}}"
        @"  ]},"
        @"  {\"name\": \"BigFrame\", \"trigger\": \"streamStart\", \"steps\": [{\"send\": \"%@\"}]}"
        @"]}", bigPayloadHex];
    HeadsetDryRunInspection *fullIns = [HeadsetPluginDryRun inspectPluginData:UTF8(fullJSON) languages:@[@"en"] appVersion:nil];
    Check(fullIns.valid, @"full sequence/slider/MTU test plugin parses");

    // seq = 0
    HeadsetDryRunCompilation *comp0 = [HeadsetPluginDryRun compilePlugin:fullIns.plugin sequence:0 simulatedMTU:127 sampleNumericValues:@{@"bass": @(3)}];
    Check([comp0.commands[0].steps[0].hex isEqualToString:@"AA 00 01 AB"], @"seq=0 step 0: AA 00 01 AB");
    Check([comp0.commands[0].steps[1].hex isEqualToString:@"AA 01 02 AD"], @"seq=0 step 1 increments to 1: AA 01 02 AD");
    Check(comp0.commands[0].steps[0].usesSequence && comp0.commands[0].steps[0].sequenceUsed == 0 && comp0.commands[0].steps[1].sequenceUsed == 1,
          @"sequenceUsed tracks 0 then 1");
    Check(comp0.commands[1].steps[0].byteLength == 140 &&
          comp0.commands[1].steps[0].mtuStatus == HeadsetDryRunMTUStatusExceedsSimulatedMTU &&
          comp0.commands[1].hasMTUWarning && !comp0.commands[1].hasError,
          @"140B frame triggers ExceedsSimulatedMTU at simulatedMTU=127");

    // seq = 255 -> wraps to 0 on step 1
    HeadsetDryRunCompilation *comp255 = [HeadsetPluginDryRun compilePlugin:fullIns.plugin sequence:255 simulatedMTU:0 sampleNumericValues:nil];
    Check([comp255.commands[0].steps[0].hex isEqualToString:@"AA FF 01 AA"], @"seq=255 step 0: AA FF 01 AA");
    Check([comp255.commands[0].steps[1].hex isEqualToString:@"AA 00 02 AC"], @"seq=255 step 1 wraps to 0: AA 00 02 AC");
    Check(comp255.commands[0].steps[0].sequenceUsed == 255 && comp255.commands[0].steps[1].sequenceUsed == 0,
          @"sequenceUsed wraps 255 -> 0");
    Check(comp255.commands[1].steps[0].mtuStatus == HeadsetDryRunMTUStatusOK, @"simulatedMTU=0 disables simulated MTU warning");

    // Slider samples: Min (-6), Mid (0), Max (6), Sample (3) + Query + Action
    HeadsetDryRunCompiledControl *bassCtrl = comp0.controls[0];
    Check(bassCtrl.samples.count == 4, [NSString stringWithFormat:@"slider compiles Min/Mid/Max/Sample (got %lu)", (unsigned long)bassCtrl.samples.count]);
    Check([bassCtrl.samples[0].label isEqualToString:@"Min"] && [bassCtrl.samples[0].formattedValue isEqualToString:@"-6 dB"], @"slider Min is -6 dB");
    Check([bassCtrl.samples[1].label isEqualToString:@"Mid"] && [bassCtrl.samples[1].formattedValue isEqualToString:@"0 dB"], @"slider Mid is 0 dB");
    Check([bassCtrl.samples[2].label isEqualToString:@"Max"] && [bassCtrl.samples[2].formattedValue isEqualToString:@"6 dB"], @"slider Max is 6 dB");
    Check([bassCtrl.samples[3].label isEqualToString:@"Sample"] && [bassCtrl.samples[3].formattedValue isEqualToString:@"3 dB"], @"slider Sample is 3 dB");
    Check(bassCtrl.samples[0].steps.count == 2 && bassCtrl.samples[0].steps[1].kind == HeadsetStepExpect, @"slider sample includes send + ack expect step");
    Check(bassCtrl.querySteps.count == 2 && [bassCtrl.queryReplyPattern isEqualToString:@"BB 11 ??"] && bassCtrl.queryFieldSummary.length > 0,
          @"slider compiles query steps and field summary");
    HeadsetDryRunCompiledControl *actionCtrl = comp0.controls[1];
    Check(actionCtrl.actionSteps.count == 2 && actionCtrl.actionSteps[0].kind == HeadsetStepSend && actionCtrl.actionSteps[1].kind == HeadsetStepWait,
          @"action control compiles all actionSteps");

    // Hard limit > 1024 bytes via direct HeadsetCommand construction
    NSMutableData *over1024 = [NSMutableData dataWithLength:1025];
    HeadsetCommand *oversizeCmd = [HeadsetCommand commandWithPayload:over1024 channel:0 wait:0];
    oversizeCmd.identifier = @"over#0";
    HeadsetDryRunCompiledCommand *overComp = [HeadsetPluginDryRun compileCommand:oversizeCmd sequence:0 simulatedMTU:127];
    Check(overComp.steps[0].mtuStatus == HeadsetDryRunMTUStatusExceedsHardLimit1024 && overComp.hasMTUWarning && overComp.hasError,
          @"1025B frame flagged as ExceedsHardLimit1024");
}

#pragma mark - 3. Condition & Priority Simulation Tests

static void TestSimulation(void) {
    printf("3. Condition, device match & priority simulation\n");

    NSString *winnerJSON = @"{\"format\": 3, \"id\": \"com.winner\", \"version\": \"1.0.0\", \"name\": \"Winner Plugin\","
                           @"\"controls\": [{\"id\": \"anc\", \"type\": \"toggle\", \"name\": \"ANC\", \"provides\": \"audio.anc\", \"on\": \"01\", \"off\": \"00\", \"set\": {\"body\": \"CC {bytes}\"}}],"
                           @"\"commands\": [{\"name\": \"WinnerMode\", \"provides\": \"audio.mode\", \"trigger\": \"beforeCodecSelection\", \"steps\": [{\"send\": \"01 02\"}]},"
                           @"{\"name\": \"WinnerDup\", \"trigger\": \"streamStart\", \"steps\": [{\"send\": \"DD EE\"}]}]}";
    NSString *draftJSON = @"{\"format\": 3, \"id\": \"com.draft\", \"version\": \"1.0.0\", \"name\": \"Draft Plugin\","
                          @"\"match\": [{\"vendorId\": \"0x027D\", \"name\": \"*FreeBuds*\"}, {\"name\": \"*Pro*\"}],"
                          @"\"controls\": ["
                          @"  {\"id\": \"anc\", \"type\": \"toggle\", \"name\": \"Draft ANC\", \"provides\": \"audio.anc\", \"on\": \"01\", \"off\": \"00\", \"set\": {\"body\": \"CC {bytes}\"}},"
                          @"  {\"id\": \"eq\", \"type\": \"toggle\", \"name\": \"Draft EQ\", \"provides\": \"audio.eq\", \"on\": \"01\", \"off\": \"00\", \"set\": {\"body\": \"EE {bytes}\"}}"
                          @"],"
                          @"\"commands\": ["
                          @"  {\"name\": \"WillRunCmd\", \"trigger\": \"beforeCodecSelection\", \"when\": {\"codecNotOffered\": \"LDAC\"}, \"success\": {\"codecOffered\": \"LDAC\"}, \"steps\": [{\"send\": \"AA 01\"}]},"
                          @"  {\"name\": \"SkippedCmd\", \"trigger\": \"codecSelected\", \"when\": {\"codecInUse\": \"LDAC\"}, \"steps\": [{\"send\": \"AA 02\"}]},"
                          @"  {\"name\": \"OverriddenCmd\", \"provides\": \"audio.mode\", \"trigger\": \"beforeCodecSelection\", \"steps\": [{\"send\": \"AA 03\"}]},"
                          @"  {\"name\": \"DupCmd\", \"trigger\": \"streamStart\", \"steps\": [{\"send\": \"DD EE\"}]}"
                          @"]}";

    HeadsetPlugin *winner = [HeadsetPluginDryRun inspectPluginData:UTF8(winnerJSON) languages:@[@"en"] appVersion:nil].plugin;
    HeadsetPlugin *draft = [HeadsetPluginDryRun inspectPluginData:UTF8(draftJSON) languages:@[@"en"] appVersion:nil].plugin;

    HeadsetState *state = [HeadsetState new];
    state.offeredCodecs = @[@"AAC", @"SBC"];
    state.codecInUse = @"AAC";
    state.throughBlueBloom = YES;

    // Draft placed AFTER Winner (insertAtIndex = 1)
    HeadsetDryRunSimulation *sim = [HeadsetPluginDryRun simulatePlugin:draft
                                                               inState:state
                                                        deviceVendorID:@(0x027D)
                                                             productID:@(0x1234)
                                                            deviceName:@"HUAWEI FreeBuds Pro 3"
                                                           ownCommands:@[]
                                                          otherPlugins:@[winner]
                                                         insertAtIndex:1];
    Check(sim.deviceMatchStatus == HeadsetDryRunDeviceMatchMatched && sim.matchesDevice, @"device matches VID + wildcard name");
    Check([sim.matchedRuleIndices isEqualToArray:@[@(0), @(1)]], @"both rule 0 and rule 1 matched");

    Check(sim.commands.count == 4, @"all 4 commands simulated");
    Check(sim.commands[0].disposition == HeadsetDryRunCommandWillRun &&
          sim.commands[0].hasSuccessCondition && !sim.commands[0].successCurrentlyMet,
          @"command 0: WillRun with successCurrentlyMet=NO");
    Check(sim.commands[1].disposition == HeadsetDryRunCommandSkippedByCondition &&
          [sim.commands[1].conditionSummary containsString:@"LDAC"],
          @"command 1: SkippedByCondition with condition summary");
    Check(sim.commands[2].disposition == HeadsetDryRunCommandOverriddenByProvides &&
          [sim.commands[2].winningPluginIdentifier isEqualToString:@"com.winner"] &&
          [sim.commands[2].winningPluginName isEqualToString:@"Winner Plugin"] &&
          [sim.commands[2].providesKey isEqualToString:@"audio.mode"],
          @"command 2: OverriddenByProvides identifies winner plugin & key");
    Check(sim.commands[3].disposition == HeadsetDryRunCommandDroppedDuplicateBytes &&
          [sim.commands[3].duplicateTargetIdentifier isEqualToString:@"com.winner#1"],
          @"command 3: DroppedDuplicateBytes identifies com.winner#1");

    Check(sim.controls.count == 2, @"both controls simulated");
    Check(sim.controls[0].disposition == HeadsetDryRunControlOverriddenByProvides &&
          [sim.controls[0].winningPluginIdentifier isEqualToString:@"com.winner"] &&
          [sim.controls[0].providesKey isEqualToString:@"audio.anc"],
          @"control 0: OverriddenByProvides by com.winner");
    Check(sim.controls[1].disposition == HeadsetDryRunControlVisible, @"control 1: Visible");

    // Place Draft BEFORE Winner (insertAtIndex = 0) -> no overrides, no duplicates
    HeadsetDryRunSimulation *simFirst = [HeadsetPluginDryRun simulatePlugin:draft
                                                                    inState:state
                                                             deviceVendorID:@(0x9999)
                                                                  productID:nil
                                                                 deviceName:@"Other Headphones"
                                                                ownCommands:@[]
                                                               otherPlugins:@[winner]
                                                              insertAtIndex:0];
    Check(simFirst.deviceMatchStatus == HeadsetDryRunDeviceMatchNotMatched && !simFirst.matchesDevice && simFirst.matchedRuleIndices.count == 0,
          @"non-matching device reports NotMatched");
    Check(simFirst.commands[2].disposition == HeadsetDryRunCommandWillRun &&
          simFirst.commands[3].disposition == HeadsetDryRunCommandWillRun &&
          simFirst.controls[0].disposition == HeadsetDryRunControlVisible,
          @"draft placed at index 0 wins over later plugin");
}

#pragma mark - 4. Mock RX Reply Tester Tests

static void TestMockRX(void) {
    printf("4. Mock RX reply tester (nack-first, negative offset + mask/shift, ParseMismatch)\n");

    NSString *rxJSON = @"{\"format\": 3, \"id\": \"t.rx\", \"version\": \"1.0.0\", \"name\": \"RX\","
                       @"\"controls\": ["
                       @"  {\"id\": \"mode\", \"type\": \"choice\", \"name\": \"Mode\","
                       @"   \"options\": [{\"value\": \"anc\", \"label\": \"ANC\", \"bytes\": \"01\"}, {\"value\": \"off\", \"label\": \"Off\", \"bytes\": \"00\"}],"
                       @"   \"set\": {\"body\": \"10 {bytes}\", \"ack\": {\"match\": \"5A 10 ??\", \"nack\": \"5A 10 FF\"}},"
                       @"   \"query\": {\"body\": \"11\", \"reply\": {\"match\": \"5A 11 ??\", \"nack\": \"5A 11 FF\","
                       @"     \"field\": {\"offset\": -2, \"type\": \"u8\", \"mask\": 12, \"shift\": 2, \"map\": {\"1\": \"anc\", \"0\": \"off\"}}}}},"
                       @"  {\"id\": \"gain\", \"type\": \"slider\", \"name\": \"Gain\", \"min\": -6, \"max\": 6, \"step\": 1, \"unit\": \"dB\", \"encode\": {\"type\": \"i8\"},"
                       @"   \"set\": {\"body\": \"20 {value}\"},"
                       @"   \"query\": {\"body\": \"21\", \"reply\": {\"match\": \"5A 21 ??\", \"field\": {\"offset\": 2, \"type\": \"i8\"}}}}"
                       @"],"
                       @"\"commands\": ["
                       @"  {\"name\": \"Handshake\", \"trigger\": \"linkReady\", \"steps\": ["
                       @"    {\"send\": \"01\"},"
                       @"    {\"expect\": \"AA ?? BB\", \"nack\": \"AA FF BB\", \"timeout\": 1}"
                       @"  ]}"
                       @"]}";
    HeadsetPlugin *plugin = [HeadsetPluginDryRun inspectPluginData:UTF8(rxJSON) languages:@[@"en"] appVersion:nil].plugin;
    Check(plugin != nil, @"RX test plugin parses");

    HeadsetCommand *cmd = plugin.commands[0];
    HeadsetControl *modeCtrl = [plugin controlWithIdentifier:@"mode"];
    HeadsetControl *gainCtrl = [plugin controlWithIdentifier:@"gain"];

    // Invalid hex
    HeadsetDryRunReplyResult *badHex = [HeadsetPluginDryRun testReplyHex:@"ZZ 12" forCommand:cmd stepIndex:1];
    Check(badHex.outcome == HeadsetDryRunReplyInvalidHex, @"invalid hex returns InvalidHex");

    // Step not expect -> NotApplicable
    HeadsetDryRunReplyResult *notExp = [HeadsetPluginDryRun testReplyHex:@"AA 01 BB" forCommand:cmd stepIndex:0];
    Check(notExp.outcome == HeadsetDryRunReplyNotApplicable, @"send step returns NotApplicable");

    // NACK priority over expect when BOTH patterns match the exact same packet ("AA FF BB" matches both "AA ?? BB" and "AA FF BB")
    HeadsetDryRunReplyResult *nackWins = [HeadsetPluginDryRun testReplyHex:@"00 AA FF BB 99" forCommand:cmd stepIndex:1];
    Check(nackWins.outcome == HeadsetDryRunReplyNack && nackWins.matchedRange.location == 1 && nackWins.matchedRange.length == 3,
          @"command expect: nack beats expect when both match, returns matchedRange {1,3}");

    // Command expect match
    HeadsetDryRunReplyResult *cmdOk = [HeadsetPluginDryRun testReplyHex:@"00 AA 05 BB" forCommand:cmd stepIndex:1];
    Check(cmdOk.outcome == HeadsetDryRunReplyMatched && cmdOk.matchedRange.location == 1 && cmdOk.matchedRange.length == 3,
          @"command expect match returns Matched with range {1,3}");

    // Control set ack: nack priority over ack
    HeadsetDryRunReplyResult *ackNack = [HeadsetPluginDryRun testReplyHex:@"5A 10 FF" forControl:modeCtrl mode:HeadsetDryRunReplyModeAck];
    Check(ackNack.outcome == HeadsetDryRunReplyNack, @"control ack: nack beats ack when both match");
    HeadsetDryRunReplyResult *ackOk = [HeadsetPluginDryRun testReplyHex:@"5A 10 00" forControl:modeCtrl mode:HeadsetDryRunReplyModeAck];
    Check(ackOk.outcome == HeadsetDryRunReplyMatched, @"control ack match returns Matched");
    HeadsetDryRunReplyResult *ackNone = [HeadsetPluginDryRun testReplyHex:@"5A 99 00" forControl:modeCtrl mode:HeadsetDryRunReplyModeAck];
    Check(ackNone.outcome == HeadsetDryRunReplyNoMatch, @"control ack non-match returns NoMatch");

    // Control query: negative offset (-2), mask 0x0C (12), shift 2 -> byte 0x04 -> (0x04 & 0x0C) >> 2 = 1 -> "anc" ("ANC")
    // Packet: [5A 11 04 99] (length 4, offset -2 => index 2 => byte 0x04)
    HeadsetDryRunReplyResult *qOk = [HeadsetPluginDryRun testReplyHex:@"5A 11 04 99" forControl:modeCtrl mode:HeadsetDryRunReplyModeQuery];
    Check(qOk.outcome == HeadsetDryRunReplyMatched &&
          qOk.fieldRange.location == 2 && qOk.fieldRange.length == 1 &&
          qOk.hasRawInteger && qOk.rawInteger == 1 &&
          [qOk.decodedValue isEqualToString:@"anc"] && [qOk.formattedValue isEqualToString:@"ANC"],
          @"query negative offset + mask + shift decodes raw=1 -> ANC with fieldRange {2,1}");

    // Control query ParseMismatch: byte 0x0C -> (0x0C & 0x0C) >> 2 = 3 (not in map {0, 1}), MUST preserve hasRawInteger & rawInteger=3
    HeadsetDryRunReplyResult *qMismatch = [HeadsetPluginDryRun testReplyHex:@"5A 11 0C 99" forControl:modeCtrl mode:HeadsetDryRunReplyModeQuery];
    Check(qMismatch.outcome == HeadsetDryRunReplyParseMismatch &&
          qMismatch.matchedRange.location == 0 && qMismatch.fieldRange.location == 2 &&
          qMismatch.hasRawInteger && qMismatch.rawInteger == 3 && qMismatch.decodedValue == nil,
          @"query ParseMismatch preserves fieldRange {2,1} and rawInteger=3 for debugging");

    // Signed numeric query decode + out-of-range ParseMismatch preserving rawInteger
    HeadsetDryRunReplyResult *gainOk = [HeadsetPluginDryRun testReplyHex:@"5A 21 FE" forControl:gainCtrl mode:HeadsetDryRunReplyModeQuery];
    Check(gainOk.outcome == HeadsetDryRunReplyMatched && gainOk.hasRawInteger && gainOk.rawInteger == -2 &&
          [gainOk.formattedValue isEqualToString:@"-2 dB"],
          @"signed i8 query decodes 0xFE -> -2 dB");
    HeadsetDryRunReplyResult *gainOOR = [HeadsetPluginDryRun testReplyHex:@"5A 21 0A" forControl:gainCtrl mode:HeadsetDryRunReplyModeQuery];
    Check(gainOOR.outcome == HeadsetDryRunReplyParseMismatch && gainOOR.hasRawInteger && gainOOR.rawInteger == 10,
          @"out-of-range numeric query returns ParseMismatch while preserving rawInteger=10");

    // Control query nack beats reply
    HeadsetDryRunReplyResult *qNack = [HeadsetPluginDryRun testReplyHex:@"5A 11 FF 00" forControl:modeCtrl mode:HeadsetDryRunReplyModeQuery];
    Check(qNack.outcome == HeadsetDryRunReplyNack, @"control query: nack beats reply when both match");
}

int main(void) {
    @autoreleasepool {
        TestStaticInspection();
        TestFrameCompilation();
        TestSimulation();
        TestMockRX();
    }
    printf("\n%s (%d failure(s))\n", gFailures ? "FAILED" : "PASSED", gFailures);
    return gFailures ? 1 : 0;
}
