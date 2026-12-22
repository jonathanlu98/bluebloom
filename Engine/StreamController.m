#import "StreamController.h"
#import "BBExperiments.h"
#import "BBLog.h"
#include <mach/mach_time.h>

// A session that starts by itself this soon after connect commands were sent does not send them again: commands that make the
// headphones drop the link and connect again would otherwise run on every one of those connections
static const double kCommandRepeatGuardSeconds = 30;

@implementation StreamController {
    BOOL _virtualDevice;
    uint64_t _commandsSentTicks;  // When a session last handed connect commands to the headphones; 0 if never
    A2DPSource *_session;
    NSMutableArray<dispatch_block_t> *_stopCompletions;  // completions from stop calls made while already stopping are queued and called together once the session really ends
    NSUInteger _generation;
    // Capabilities found by the last session: the UI can still show them between sessions (while waiting to reconnect)
    NSArray<RemoteCodec *> *_lastRemoteCodecs;
    BOOL _connectRequested;   // The next session is an attempt the user asked for (connectNow)
    LinkStatus _outcome;      // How the last attempt ended, shown while waiting for the headphones; LinkStatusStandby when there is nothing to report
    LinkStatus _sessionStatus;  // Last status the current session reported
    BOOL _releaseNextLink;      // The last session's headphones left (powered off) with the link still up
    uint64_t _launchTicks;
    BOOL _relinkNext;           // The last session dropped the link to rebuild it
    BOOL _skipPassiveWarmupNext; // The last passive in-place takeover lost the link: grab directly on the next passive reconnect once
    SourceTakeover _lastTakeover;
    BOOL _hadLink;              // The headphones were ready (linkReady) once while the app ran: the next time is a reconnection
    BOOL _systemLinkUp;         // The controls are on the macOS connection (systemLinkReady)
    BOOL _launchWaiting;        // A session waits for HeadsetCommandSender to close its channel before it starts
}

- (instancetype)initWithDevice:(IOBluetoothDevice *)device virtualDevice:(BOOL)virtualDevice {
    if ((self = [super init])) {
        _device = device;
        _virtualDevice = virtualDevice;
        _status = LinkStatusStopped;
        _stopCompletions = [NSMutableArray array];
        (void)[BBExperiments shared];  // Watches the defaults, and posts the notification, only once it exists
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(experimentsDidChange:)
                                                   name:BBExperimentsDidChangeNotification object:nil];
        _healthMonitor = [[HeadsetHealthMonitor alloc] initWithClock:HeadsetMainQueueClock.sharedClock];
        __weak typeof(self) weakSelf = self;
        // Control operations go where buttons go: through the session when it has the headphones, otherwise on a connection
        // of their own. Their commands have no conditions, so no state is needed for them
        _controlChannel = [[HeadsetControlChannel alloc] initWithAddress:device.addressString ?: @"" controls:@[] clock:HeadsetMainQueueClock.sharedClock
                                                               executor:^(NSArray<HeadsetCommand *> *commands, HeadsetCommandExecutorCompletion completion) {
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) {
                completion(@{});
                return;
            }
            [strongSelf sendCommands:commands systemState:nil reportCompletion:completion];
        }];
        _controlChannel.reportHandler = ^(HeadsetCommand *command, HeadsetCommandReport *report) {
            typeof(self) strongSelf = weakSelf;
            if (strongSelf) [strongSelf->_healthMonitor recordReport:report ofCommand:command address:strongSelf->_device.addressString ?: @""];
        };
    }
    return self;
}

// Posted on whatever thread changed the switch
- (void)experimentsDidChange:(NSNotification *)notification {
    NSString *key = notification.userInfo[BBExperimentChangedKey];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf experimentChanged:key]; });
}

- (void)experimentChanged:(NSString *)key {
    if (!_running) return;
    if ([key isEqualToString:BBExperimentShortPacketsKey]) {
        [_session shortPacketsChanged];
    } else if ([key isEqualToString:BBExperimentInheritACLPriorityKey]) {
        // While waiting for the link (LinkStatusStandby), relinkWithReason: is a no-op: the passive session reads
        // inheritACLPriority live and picks up the new setting when the headphones reconnect
        _skipPassiveWarmupNext = NO;
        BOOL on = [BBExperiments shared].inheritACLPriority;
        [_session relinkWithReason:[NSString stringWithFormat:@"inherit-acl-priority turned %@, reconnecting the headphones on a new link", on ? @"on" : @"off"]];
    }
}

- (void)systemLinkReady {
    [self systemLinkReadyRunningOnConnect:YES];
}

- (void)systemLinkReadyRunningOnConnect:(BOOL)onConnect {
    // Once per macOS connection: called again while it lasts (the app's systemConnected retries) it would read and restore
    // the controls again. After systemLinkLost the next connection is ready again
    if (_session.canSendCommands || _systemLinkUp) return;
    _systemLinkUp = YES;
    _hadLink = YES;
    if (!onConnect) BBLog(@"Headset controls ready on the macOS connection, without reading them now");
    [_controlChannel linkReadyRunningOnConnect:onConnect];
}

- (void)systemLinkLost {
    if (!_systemLinkUp) return;
    _systemLinkUp = NO;
    [_controlChannel linkLost];
}

- (void)refreshCommandPlan {
    A2DPSource *session = _session;
    if (!session) return;
    // The commands for connecting were taken when the session started; what changes is what runs at its later moments and
    // what its reports are matched against
    session.commandPlan = _commandPlanProvider ? _commandPlanProvider() : nil;
}

- (void)report:(LinkStatus)status rate:(double)rate battery:(int)battery {
    _status = status;
    if (_statusHandler) _statusHandler(status, rate, battery);
}

// While a session only waits for the headphones, keep showing how the last attempt ended
- (void)session:(NSUInteger)generation reported:(LinkStatus)status rate:(double)rate battery:(int)battery {
    if (generation != _generation) return;
    _sessionStatus = status;
    if (status == LinkStatusStandby) {
        [self report:_outcome rate:0 battery:-1];
        return;
    }
    _outcome = LinkStatusStandby;
    [self report:status rate:rate battery:battery];
}

- (void)start {
    if (_running) return;
    if ([self ignoredWhileStopping:@"Start"]) return;
    _running = YES;
    _outcome = LinkStatusStandby;
    [self launch];
}

// Stopped, but the session has not ended yet: a new one now would take over the generation, and the end of the old one, with
// the completions of stopWithCompletion: waiting for it, would be dropped (the app could not quit). So the stop goes on; who
// wants to connect again does so from its completion
- (BOOL)ignoredWhileStopping:(NSString *)what {
    if (_running || !_session) return NO;
    BBLog(@"%@ ignored: still stopping", what);
    return YES;
}

- (void)connectNow {
    if ([self ignoredWhileStopping:@"Connect"]) return;
    _connectRequested = YES;
    _skipPassiveWarmupNext = NO;
    if (!_running) {
        [self start];
        return;
    }
    BBLog(@"Connecting at the user's request");
    if (_session) {
        if (_controlChannel.linkUp && !_systemLinkUp) [_controlChannel linkLost];
        [_session stopWithReason:@"connect requested" exitCode:SourceExitRetryNow];
        return;
    }
    [self launch];
}

// A session may take the link over (a forced disconnect) or grab the headphones' channels at any time once it starts: an RFCOMM
// channel HeadsetCommandSender holds on them for the app (controls, buttons while macOS has them) is closed gracefully first,
// and confirmed (a channel still open when the link is cut leaks the Bathys' single SPP slot: result 927 until it restarts).
// Synchronous, no delay, when it holds none. Meanwhile batches wait (sendCommands) and further launches fold into this one
- (void)launch {
    if (!_running || _launchWaiting) return;
    _launchWaiting = YES;
    __weak typeof(self) weakSelf = self;
    [HeadsetCommandSender closeConnectionsToAddress:_device.addressString ?: @"" completion:^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_launchWaiting = NO;
        [strongSelf launchSession];
    }];
}

- (void)launchSession {
    if (!_running || _session) return;
    BOOL requested = _connectRequested;
    _connectRequested = NO;
    A2DPSource *session = [[A2DPSource alloc] initWithDevice:_device mode:SourceModePlay rate:0 file:nil seconds:0 systemAudio:!_virtualDevice];
    session.useVirtualDevice = _virtualDevice;
    session.waitForLink = !requested;
    session.releaseLingeringLink = !requested && _releaseNextLink;
    _releaseNextLink = NO;
    session.relinking = requested && _relinkNext;
    _relinkNext = NO;
    session.skipPassiveWarmup = !requested && _skipPassiveWarmupNext;
    _skipPassiveWarmupNext = NO;
    _launchTicks = mach_absolute_time();
    if (_optionsProvider) session.options = _optionsProvider();
    HeadsetCommandPlan *plan = _commandPlanProvider ? _commandPlanProvider() : nil;
    if ([plan commandsForTrigger:HeadsetCommandTriggerBeforeCodecSelection].count && !requested && _commandsSentTicks) {
        double since = BBTicksToSeconds(mach_absolute_time() - _commandsSentTicks);
        if (since < kCommandRepeatGuardSeconds) {
            BBLog(@"Headset commands were sent %.0f s ago while connecting, not sending them again on this connection", since);
            // The others stay: they do not make this guard necessary
            NSMutableArray<HeadsetCommand *> *rest = [NSMutableArray array];
            for (HeadsetCommand *command in plan.commands) {
                if (command.trigger != HeadsetCommandTriggerBeforeCodecSelection) [rest addObject:command];
            }
            plan = [plan copy];
            plan.commands = rest;
        }
    }
    session.commandPlan = plan;
    session.commandOutcomeHandler = _commandOutcomeHandler;
    // A new connection: what failed on the last one may run again
    NSString *address = _device.addressString ?: @"";
    [_healthMonitor startConnectionForAddress:address];
    // The controls move from the macOS connection to this session's link once it is ready
    if (_systemLinkUp) {
        _systemLinkUp = NO;
        [_controlChannel linkLost];
    }
    session.reconnection = _hadLink;
    session.desiredSampleRate = _desiredSampleRate;
    __weak typeof(self) weakSelf = self;
    __weak A2DPSource *weakSession = session;
    NSUInteger generation = ++_generation;
    // Only what the session ran of its own accord comes here (A2DPSource sendCommands:reportCompletion: leaves the rest to
    // its caller). Matched against the session's plan as it is now (refreshCommandPlan), not as it was at the start
    session.commandReportHandler = ^(NSString *identifier, HeadsetCommandReport *report) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        for (HeadsetCommand *command in weakSession.commandPlan.commands) {
            if (![command.identifier isEqualToString:identifier]) continue;
            [strongSelf->_healthMonitor recordReport:report ofCommand:command address:address];
            // A command that sets a control ("set") moves the control as the control's own write would
            [strongSelf->_controlChannel applyReport:report ofCommand:command];
            break;
        }
        if (strongSelf->_commandReportHandler) strongSelf->_commandReportHandler(identifier, report);
    };
    session.automaticCommandFilter = ^NSArray<HeadsetCommand *> *(NSArray<HeadsetCommand *> *commands) {
        typeof(self) strongSelf = weakSelf;
        return strongSelf ? [strongSelf->_healthMonitor commandsToRunAutomatically:commands address:address] : commands;
    };
    session.linkReadyHandler = ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_generation != generation) return;
        strongSelf->_hadLink = YES;
        [strongSelf->_controlChannel linkReady];
    };
    session.statusHandler = ^(LinkStatus status, double rate, int battery) {
        [weakSelf session:generation reported:status rate:rate battery:battery];
    };
    session.capabilitiesHandler = ^BOOL(NSArray<RemoteCodec *> *codecs) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return YES;
        strongSelf->_lastRemoteCodecs = codecs;
        return strongSelf->_capabilitiesHandler ? strongSelf->_capabilitiesHandler(codecs) : YES;
    };
    session.remoteControlBlockedHandler = ^(BOOL blocked) {
        typeof(self) strongSelf = weakSelf;
        if (strongSelf && strongSelf->_remoteControlBlockedHandler) strongSelf->_remoteControlBlockedHandler(blocked);
    };
    session.codecLimitHandler = ^(CodecID codec, double maxKbps) {
        typeof(self) strongSelf = weakSelf;
        if (strongSelf && strongSelf->_codecLimitHandler) strongSelf->_codecLimitHandler(codec, maxKbps);
    };
    session.remoteVolumeHandler = ^(int volume) {
        typeof(self) strongSelf = weakSelf;
        if (strongSelf && strongSelf->_remoteVolumeHandler) strongSelf->_remoteVolumeHandler(volume);
    };
    session.remoteOperationHandler = ^(uint8_t operation, BOOL soundPlaying) {
        typeof(self) strongSelf = weakSelf;
        if (strongSelf && strongSelf->_remoteOperationHandler) strongSelf->_remoteOperationHandler(operation, soundPlaying);
    };
    session.terminationHandler = ^(int exitCode) { [weakSelf session:generation endedWithCode:exitCode]; };
    _session = session;
    [session start];
}

- (void)session:(NSUInteger)generation endedWithCode:(int)exitCode {
    if (generation != _generation) return;
    A2DPSource *ended = _session;
    _session = nil;
    if (ended.takeover.method != SourceTakeoverNone) _lastTakeover = ended.takeover;
    if (_controlChannel.linkUp && !_systemLinkUp) [_controlChannel linkLost];
    if (ended.connectCommandsSentTicks) _commandsSentTicks = ended.connectCommandsSentTicks;
    if (!_running) {
        [self report:LinkStatusStopped rate:0 battery:-1];
        NSArray<dispatch_block_t> *completions = [_stopCompletions copy];
        [_stopCompletions removeAllObjects];
        for (dispatch_block_t completion in completions) completion();
        return;
    }
    if (exitCode == SourceExitHandedToSystem) {
        // Connect asked for while the headphones were being handed over (that takes up to 12 s): take them back
        if (_connectRequested) {
            BBLog(@"Headphones handed to macOS, but asked to connect meanwhile: taking them back");
            [self launch];
            return;
        }
        BBLog(@"Headphones handed to macOS to connect, not reconnecting (re-enabled when settings change)");
        [self report:LinkStatusSystem rate:0 battery:-1];
        return;
    }
    if (exitCode == SourceExitRetryNow) {
        [self launch];
        return;
    }
    if (exitCode == SourceExitRelink) {
        _connectRequested = YES;
        _relinkNext = YES;
        _skipPassiveWarmupNext = NO;
        [self launch];
        return;
    }
    if (exitCode == SourceExitStallRecovery) {
        BBLog(@"Media channel stall recovery: reconnecting in 1 s");
        _connectRequested = YES;
        NSUInteger current = _generation;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (self->_running && !self->_session && self->_generation == current) [self launch];
        });
        return;
    }
    // Never retry on our own (each attempt is another contest with macOS for the headphones, and pages that find no headphones
    // hold up the radio): wait for the headphones to connect by themselves right away, which also catches bluetoothd reconnecting
    // within a second after the link dropped (observed 0.3 s after link timeouts, 2026-10-18). A session that was streaming
    // ended normally (dropped link, headphones powered off); otherwise show why the attempt ended until the next one starts
    BOOL streamed = _sessionStatus == LinkStatusStreaming || _sessionStatus == LinkStatusIdle;
    if (streamed || _sessionStatus == LinkStatusStandby) _outcome = LinkStatusStandby;
    else if (exitCode == SourceExitHeadsetBusy) _outcome = LinkStatusBusy;
    else if (_sessionStatus == LinkStatusWaitingHeadset) _outcome = LinkStatusWaitingHeadset;
    else _outcome = LinkStatusFailed;
    _releaseNextLink = ended.headphonesLeft;
    _skipPassiveWarmupNext = ended.passiveWarmupDroppedLink;
    BBLog(@"Session ended (code %d), waiting for the headphones to connect by themselves", exitCode);
    // A waiting session that ended without streaming within 2 s: wait as long before the next, so nothing can cycle quickly
    if (ended.waitForLink && !streamed && BBTicksToSeconds(mach_absolute_time() - _launchTicks) < 2) {
        NSUInteger current = _generation;
        [self report:_outcome rate:0 battery:-1];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (self->_running && !self->_session && self->_generation == current) [self launch];
        });
        return;
    }
    [self launch];
}

- (BOOL)setRemoteVolume:(int)volume {
    return [_session setRemoteVolume:volume];
}

- (void)closeCommandLink {
    [_session closeCommandLink];
    [HeadsetCommandSender closeConnectionsToAddress:_device.addressString ?: @"" completion:nil];
}

- (void)updateOptions:(CodecOptions *)options {
    [_session updateOptions:options];
}

// A batch asked for while the session is still getting the link waits this long at most for it to come through
static const double kCommandHoldSeconds = 20;
// A session that has just been launched has not said yet whether it is connecting
static const double kLaunchSettleSeconds = 2;

- (void)sendCommands:(NSArray<HeadsetCommand *> *)commands systemState:(HeadsetState *)state
          completion:(void (^)(NSDictionary<NSString *, NSNumber *> *))completion {
    [self sendCommands:commands systemState:state reportCompletion:completion ? ^(NSDictionary<NSString *, HeadsetCommandReport *> *reports) {
        completion([HeadsetCommandReport outcomesOf:reports]);
    } : nil];
}

- (void)sendCommands:(NSArray<HeadsetCommand *> *)commands systemState:(HeadsetState *)state
    reportCompletion:(void (^)(NSDictionary<NSString *, HeadsetCommandReport *> *))completion {
    [self sendCommands:commands systemState:state held:mach_absolute_time() completion:completion];
}

// Through the session when it has the link. While it is getting it (connecting, or only just launched) the batch waits:
// a channel request of its own would run into the session's, which is grabbing the headphones' channels (commands for Blue
// Bloom being switched on, or the Mac waking, come just then). Otherwise the headphones are not ours and may be macOS's
- (void)sendCommands:(NSArray<HeadsetCommand *> *)commands systemState:(HeadsetState *)state held:(uint64_t)since
          completion:(void (^)(NSDictionary<NSString *, HeadsetCommandReport *> *))completion {
    double held = BBTicksToSeconds(mach_absolute_time() - since);
    A2DPSource *session = _session;
    if (session && (!_running || session.isStopping)) {
        // Session teardown is in progress: never fall through to HeadsetCommandSender and open a new RFCOMM channel
        if (commands.count) BBLog(@"Headset commands not sent: the session is stopping");
        NSMutableDictionary<NSString *, HeadsetCommandReport *> *reports = [NSMutableDictionary dictionary];
        for (HeadsetCommand *command in commands) {
            if (command.identifier.length) {
                reports[command.identifier] = [HeadsetCommandReport reportWithOutcome:HeadsetCommandOutcomeNotRun
                                                                              failure:HeadsetFailureNotConnected
                                                                               detail:@"session is stopping"
                                                                                 sent:nil reply:nil attempts:0];
            }
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(reports); });
        return;
    }
    if (session.canSendCommands) {
        // What the connection did before choosing a codec is not done a second time for a moment that fell into it: Blue
        // Bloom being switched on and the Mac waking are both followed by a connection. A button is always obeyed
        BOOL justConnected = session.connectCommandsSentTicks && BBTicksToSeconds(mach_absolute_time() - session.connectCommandsSentTicks) < kCommandRepeatGuardSeconds;
        NSMutableArray<HeadsetCommand *> *rest = [NSMutableArray array];
        NSMutableDictionary<NSString *, HeadsetCommandReport *> *skipped = [NSMutableDictionary dictionary];
        for (HeadsetCommand *command in commands) {
            BOOL withConnection = command.trigger == HeadsetCommandTriggerAppEnabled || command.trigger == HeadsetCommandTriggerWake;
            if (justConnected && withConnection && [session ranWhileConnecting:command]) {
                BBLog(@"Headset command \"%@\" not run again: the connection just did the same before choosing a codec", command.name);
                if (command.identifier.length) {
                    skipped[command.identifier] = [HeadsetCommandReport reportWithOutcome:HeadsetCommandOutcomeNotRun failure:HeadsetFailureNone
                                                                                   detail:@"done while connecting" sent:nil reply:nil attempts:0];
                }
            } else {
                [rest addObject:command];
            }
        }
        if (!skipped.count) {
            [session sendCommands:commands reportCompletion:completion];
            return;
        }
        [session sendCommands:rest reportCompletion:^(NSDictionary<NSString *, HeadsetCommandReport *> *reports) {
            [skipped addEntriesFromDictionary:reports];
            if (completion) completion(skipped);
        }];
        return;
    }
    BOOL gettingLink = _running && ((session && (_status == LinkStatusConnecting || BBTicksToSeconds(mach_absolute_time() - _launchTicks) < kLaunchSettleSeconds)) ||
                                    _launchWaiting);
    if (gettingLink && held < kCommandHoldSeconds) {
        if (held < 0.1) BBLog(@"Headset commands wait for the connection that is being set up");
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (strongSelf) {
                [strongSelf sendCommands:commands systemState:state held:since completion:completion];
            } else if (completion) {
                completion(@{});
            }
        });
        return;
    }
    [HeadsetCommandSender sendCommands:commands toAddress:_device.addressString state:state reportCompletion:completion];
}

- (void)setDesiredSampleRate:(double)rate {
    _desiredSampleRate = rate;
    _session.desiredSampleRate = rate;
}

- (CodecConfiguration *)configuration {
    return _session.configuration;
}

- (NSArray<RemoteCodec *> *)remoteCodecs {
    return _session.remoteCodecs ?: _lastRemoteCodecs;
}

- (CodecID)fallbackCodec {
    return _session.fallbackCodec;
}

- (CodecFallbackReason)fallbackReason {
    return _session.fallbackReason;
}

- (double)recentKbps {
    return _session.recentKbps;
}

- (double)droppedSeconds {
    return _session.droppedSeconds;
}

- (MediaStreamerBlockStats)writeBlockStats {
    if (_session) return _session.writeBlockStats;
    MediaStreamerBlockStats none = { .sendBufferBytes = -1, .sendLowWaterBytes = -1 };
    return none;
}

- (BOOL)shortPacketsActive {
    return _session.shortPacketsActive;
}

- (uint16_t)effectiveMTU {
    return _session.effectiveMTU;
}

- (uint16_t)channelMTU {
    return _session.channelMTU;
}

- (SourceTakeover)takeover {
    if (_session && _session.takeover.method != SourceTakeoverNone) return _session.takeover;
    return _lastTakeover;
}

- (void)braceFor:(double)seconds {
    [_session braceFor:seconds];
}

- (double)headsetDelayMs {
    return _session.headsetDelayMs;
}

- (BOOL)offersHandsfree {
    return _session.offersHandsfree;
}

- (NSUUID *)deviceIdentifier {
    return _session.deviceIdentifier;
}

- (BOOL)handToSystemWithReason:(NSString *)reason {
    // NO also when the session is ending already, maybe to connect again (connectNow): that request stays
    if (!_running || ![_session handToSystemWithReason:reason]) return NO;
    _connectRequested = NO;
    return YES;
}

- (void)stopWithCompletion:(dispatch_block_t)completion {
    [self stopAfterCommands:@[] completion:completion];
}

- (void)stopAfterCommands:(NSArray<HeadsetCommand *> *)commands completion:(dispatch_block_t)completion {
    _connectRequested = NO;
    _skipPassiveWarmupNext = NO;
    // Whoever waits for the stop (switching off, quitting, other headphones chosen) hears back only once no RFCOMM channel of
    // HeadsetCommandSender is left open on these headphones either (at once when there is none)
    NSString *address = _device.addressString ?: @"";
    dispatch_block_t stopped = completion;
    completion = ^{ [HeadsetCommandSender closeConnectionsToAddress:address completion:stopped]; };
    if (!_running) {
        // Stopping in progress (the session has not ended yet): call back once it ends; if already stopped, call back right away
        if (_session && completion) [_stopCompletions addObject:[completion copy]];
        else if (completion) completion();
        return;
    }
    _running = NO;
    A2DPSource *session = _session;
    if (commands.count && !session.canSendCommands) {
        // The headphones are not ours and may be macOS's: the caller's commands go on a connection of their own while the
        // session ends, and the caller hears back once both are through (the commands within their time limit)
        BBLog(@"Before leaving: running %lu headset command(s) for headphones Blue Bloom does not hold, for %.1f s at most", (unsigned long)commands.count, HeadsetCommandLeaveBudgetSeconds);
        __block NSInteger parts = 2;
        dispatch_block_t part = ^{
            if (--parts == 0 && completion) completion();
        };
        __block BOOL sent = NO;
        dispatch_block_t sentPart = ^{
            if (sent) return;
            sent = YES;
            part();
        };
        HeadsetState *state = [HeadsetState new];
        [HeadsetCommandSender sendCommands:commands toAddress:_device.addressString state:state completion:^(NSDictionary<NSString *, NSNumber *> *outcomes) { sentPart(); }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(HeadsetCommandLeaveBudgetSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), sentPart);
        completion = part;
        commands = @[];
    }
    if (session) {
        if (completion) [_stopCompletions addObject:[completion copy]];
        // Giving the headphones up of our own accord: the commands for that moment first, while the link is still there, the
        // caller's (Blue Bloom being switched off or quitting) and the plan's as one round with one time limit, and what
        // both ask for only once
        NSMutableArray<HeadsetCommand *> *leaving = [NSMutableArray array];
        if (session.canSendCommands) {
            [leaving addObjectsFromArray:[HeadsetCommandSelection withoutRepeats:
                [commands arrayByAddingObjectsFromArray:[session.commandPlan commandsForTrigger:HeadsetCommandTriggerBeforeDisconnect]]]];
        }
        if (!leaving.count) {
            if (_controlChannel.linkUp && !_systemLinkUp) [_controlChannel linkLost];
            [session stopWithReason:@"disabled" exitCode:0];
            return;
        }
        BBLog(@"Before giving the headphones up: running %lu headset command(s), for %.1f s at most", (unsigned long)leaving.count, HeadsetCommandLeaveBudgetSeconds);
        __block BOOL stopped = NO;
        __weak typeof(self) weakSelf = self;
        dispatch_block_t stop = ^{
            if (stopped) return;
            stopped = YES;
            typeof(self) strongSelf = weakSelf;
            if (strongSelf && strongSelf->_controlChannel.linkUp && !strongSelf->_systemLinkUp) {
                [strongSelf->_controlChannel linkLost];
            }
            [session stopWithReason:@"disabled" exitCode:0];
        };
        [session sendAutomaticCommands:leaving completion:^(NSDictionary<NSString *, NSNumber *> *outcomes) { stop(); }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(HeadsetCommandLeaveBudgetSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), stop);
    } else {
        [self report:LinkStatusStopped rate:0 battery:-1];
        if (completion) completion();
    }
}

@end
