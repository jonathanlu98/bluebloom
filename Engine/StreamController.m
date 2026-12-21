#import "StreamController.h"
#import "BBExperiments.h"
#import "BBLog.h"
#include <mach/mach_time.h>

@implementation StreamController {
    BOOL _virtualDevice;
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
        [_session stopWithReason:@"connect requested" exitCode:SourceExitRetryNow];
        return;
    }
    [self launch];
}

- (void)launch {
    if (!_running) return;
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
    session.desiredSampleRate = _desiredSampleRate;
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = ++_generation;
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

- (void)updateOptions:(CodecOptions *)options {
    [_session updateOptions:options];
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
    _connectRequested = NO;
    _skipPassiveWarmupNext = NO;
    if (!_running) {
        // Stopping in progress (the session has not ended yet): call back once it ends; if already stopped, call back right away
        if (_session && completion) [_stopCompletions addObject:[completion copy]];
        else if (completion) completion();
        return;
    }
    _running = NO;
    if (_session) {
        if (completion) [_stopCompletions addObject:[completion copy]];
        [_session stopWithReason:@"disabled" exitCode:0];
    } else {
        [self report:LinkStatusStopped rate:0 battery:-1];
        if (completion) completion();
    }
}

@end
