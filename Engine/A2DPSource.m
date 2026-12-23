#import "A2DPSource.h"
#import <AVFoundation/AVFoundation.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <math.h>
#include <unistd.h>
#import "BBExperiments.h"
#import "BBLog.h"
#import "BitrateAdapter.h"
#import "A2DPProtocol.h"
#import "AVDTPSignaling.h"
#import "ClassicXPC.h"
#import "Coexistence.h"
#import "MediaStreamer.h"
#import "AvrcpController.h"
#import "HandsfreeGateway.h"
#import "HeadsetAudioGuard.h"
#import "SystemAudio.h"
#import "TestSources.h"
#include "VirtualDeviceProtocol.h"

static const uint8_t kLocalSeid = 1;
static const size_t kAVDTPMaxFragmentBytes = 8192;
static const NSUInteger kAVDTPMaxEndpoints = 62;
static const uint16_t kMinL2CAPMediaMTU = 48;
static const size_t kMaxLoggedPacketBytes = 256;
static const double kRequestTimeout = 5;
// When the media channel is stalled (baseband flow-off / DSP deadlock), our Classic L2CAP queue has non-flushable TX packets
// ahead of ABORT, so ABORT either gets answered right away or never leaves the controller: fail fast and force a fresh link
static const double kStallAbortTimeout = 1.5;
// How often to check whether Wi-Fi switched between 2.4 GHz and 5 GHz while streaming (to cap/uncap effective MTU to 2-DH5),
// and whether a Bluetooth LE pointer is connected (Coexistence.h: slow adaptive bitrate recovery, 2-DH3 packets where the codec allows)
static const double kWiFiCheckInterval = 5.0;
// Grabbing the signaling channel: one request at a time, sent every 40ms from the next free session (overlapping requests on
// the same session get 1803 "Already connected" from bluetoothd) until we win or time out. Before the link is up a request is
// refused within about a millisecond (1804), so this costs no reaction time; once the link is up only one request reaches the
// headphones. More requests in flight on the link only did harm: in every round of the log in GitHub issue #2 (2026-10-18) the
// first request was answered 40–150 ms before macOS connected AVDTP, and a round failed exactly when a later request was
// still unanswered at OPEN (the headphones never answered it, nor later requests on that link); requests left in flight across a
// forced disconnect completed on the next link, after which the headphones ignored our DISCOVER (Bathys, 2026-10-18 22:16:34).
// A request unanswered this long no longer holds back the next one
static const NSUInteger kRaceSessions = 6;
static const double kRaceInterval = 0.04;
// Once streaming with the AVRCP and HFP channels held (or given up on for now), nothing needs a 40 ms reaction: tick at this
// interval instead. Before, the 40 ms timer woke the main thread 25 times a second for the whole session. A channel we held
// that drops gets the 40 ms race again, so macOS cannot take it back first (review of PR #13, 2026-12-10)
static const double kRaceIdleInterval = 0.5;
static const double kSignalRequestStuckSeconds = 2;
// Result of a channel request when there is no link: bluetoothd refuses it itself within about a millisecond, nothing goes over the air
static const int kNoLinkResult = 1804;
// A passive round sends a request only when the link was seen down this recently (a request refused with 1804, or bluetoothd's
// state for the device), so its requests reach the headphones only on a link that has just come up
static const double kLinkDownFreshSeconds = 0.5;
// How often a passive round asks bluetoothd about the link while it is up or not yet known to be down
static const double kLinkPollSeconds = 0.5;
// The headphones close every channel when powering off but leave the link up (Bathys kept it until switched on again, then
// reconnected A2DP on it to macOS: 2026-10-19 00:25:58, 00:36:27, 00:43:24). bluetoothd drops such a link 1.45 s after its own
// services close (00:48:21, macOS holding the headphones), not after ours; release it this long after our session ended
static const double kLingeringLinkSeconds = 1.5;
// When the link was already up as a round started, this many consecutive refusals (454) mean macOS holds the signaling channel:
// give the round up at once instead of after kRoundTimeout (Bathys, 2026-10-18 22:16:27: all 38 requests of such a round were refused)
static const NSUInteger kHeldRefusalLimit = 3;
static const double kRoundTimeout = 6;
// Taking the link over in place (measured with Bathys, 2026-11-04, tools/linkexp): a forced disconnect closes macOS's HFP, A2DP
// and AVRCP within 50–280 ms, but bluetoothd keeps the link 2 s longer ("override disconnection timeout to 2s"); a signaling
// request made in that window is accepted on the same link, and with our channel open the link stays. No page, no SDP and no
// round of system connections follows, and with AVRCP and HFP ours as well macOS connected nothing in the next 20 s (otherwise
// the headphones connect AVRCP to the Mac by themselves, and 7 s later bluetoothd forces HFP and A2DP after it). Requests wait
// until macOS's audio devices for the headphones are gone: their unpublishing came in the same millisecond as macOS's AVDTP
// signaling channel closing, and requests made before that got a fake signaling channel once (that teardown took 276 ms)
static const double kTakeoverMaxWaitSeconds = 0.8;
// With inheritACLPriority on, the warmup's silence goes on after the forced disconnect until macOS's audio devices
// for the headphones are gone, at most this long: by then bluetoothd is closing the stream (which takes 50–280 ms), and the
// output stopping no longer makes it suspend the stream and lower the link's priority (NativeWarmup)
static const double kWarmupReleaseSeconds = 0.3;
// Dropping the link to rebuild it: bluetoothd keeps a link up to 2 s after a forced disconnect; go on after this long anyway
static const double kRelinkMaxWaitSeconds = 5;
// A fake signaling channel on a link taken over in place: give it up and request again on the same link (2026-11-04 23:57:33:
// the first channel never answered DISCOVER; a second request on that link got a real one)
static const NSUInteger kInPlaceSignalRetries = 2;
// Connecting headphones that are not connected: bluetoothd's round of connections after the link comes up cannot be stopped
// (cancelling with Force right after link-up tears the whole link down, our channels included; without Force it is ignored), so
// let macOS connect their audio first, then take the link over in place. If macOS has not published their music output this long
// after the link came up, take it over anyway
static const double kSystemConnectWaitSeconds = 8;
// After macOS publishes the music output, let its remaining connections (AVRCP, HFP) land before the forced disconnect
static const double kSystemConnectSettleSeconds = 0.3;
static const NSUInteger kRaceRounds = 4;
// A round asks bluetoothd to connect once: it pages only 3 times (about 5.4 s each, then logs "No pending connection to
// process"; observed 2026-10-15) and then stops looking for the headphones, so give up after this long. The controller then
// waits for the headphones to connect by themselves instead of paging again (a page that finds no headphones keeps the radio
// busy: other headphones' connections waited behind it for a minute on 2026-10-18 21:58)
static const double kLinkWaitTimeout = 20;
// When grabbing the HFP channel, this many consecutive 913s (observed: macOS already holds that RFCOMM channel) means this
// round is lost; stop retrying
static const NSUInteger kHandsfreeBusyLimit = 5;
static const int kRFCOMMChannelBusy = 913;
// AVCTP control channel (AVRCP): BlueZ lib/sdp.h AVCTP_PSM
static const uint16_t kAVCTPPSM = 0x17;
// After the media channel opens, this many consecutive refusals (454) while grabbing the AVRCP channel means this connection
// will not get it (the headphones may already have AVRCP with macOS; Bathys returns 454 to everyone once the media channel is
// open, see kAvrcpSetupWindow)
static const NSUInteger kAvrcpBusyLimit = 5;
// When the AVRCP channel cannot be had, retry at this interval: macOS may let go later, and only after grabbing it back can
// volume be handed to the headphone amp (with software volume the headphone amp stays at the last synced value, e.g. 48/127,
// and the Mac volume is attenuated again in software, so it sounds quiet)
static const double kAvrcpRetrySeconds = 10;
// 0.1–0.7 s after the link comes up, bluetoothd connects A2DP, AVRCP and HFP once each ("handling connection that was pending",
// only once per link setup); the headphones often take a few hundred ms, sometimes nearly 1 s, to answer. If its AVDTP connection
// request lands after our stream is configured, the headphones misbehave: if it is still pending when OPEN is accepted, it is
// taken as this stream's media channel and our own media channel gets 454 (2026-10-15 05:25:56, 05:29:06); if it arrives after
// configuration but before OPEN, the headphones ABORT the stream about 0.6 s later (05:59:36). If it arrives when there is only
// signaling and no configuration yet, the headphones just return 454. So configure only this long after the link comes up
static const double kConfigureAfterLinkSeconds = 1.8;
// The AVRCP channel must connect before the media channel: in the 2026-10-15 bluetoothd log every AVRCP channel Bathys accepted
// came before the media channel opened; after the media channel opened, both macOS's and our requests got 454 for the whole
// connection (retrying every 10 s, for minutes). Keep grabbing the AVRCP channel while waiting to configure
static const double kAvrcpSetupWindow = kConfigureAfterLinkSeconds;
// SUSPEND after the capture source has been silent this long, freeing the air interface; START again when there is sound
// (the headphones buffer about 220ms; the first bit is covered by the capture ring buffer)
static const double kIdleSuspendSeconds = 4;
NSString *const VirtualDeviceUID = @kBBDeviceUID;
// Maximum number of close-and-reopen attempts after the media channel is refused
static const NSUInteger kMediaRetries = 2;
// Number of retries when SET_CONFIGURATION is rejected because the endpoint is not idle (0x31)
static const NSUInteger kConfigureRetries = 3;
// Number of resends and interval when OPEN returns 0x31
static const NSUInteger kOpenRetries = 5;
static const double kOpenRetryInterval = 0.3;
// Grace window for waiting on bluetoothd's RFCOMM close confirmation before dropping the ACL or tearing down
static const double kRFCOMMGracefulCloseTimeout = 0.15;


static NSString *SignalName(uint8_t signal) {
    static NSString *const names[] = {
        @"?", @"DISCOVER", @"GET_CAPABILITIES", @"SET_CONFIGURATION", @"GET_CONFIGURATION",
        @"RECONFIGURE", @"OPEN", @"START", @"CLOSE", @"SUSPEND", @"ABORT", @"SECURITY_CONTROL",
        @"GET_ALL_CAPABILITIES", @"DELAY_REPORT",
    };
    return signal < sizeof(names) / sizeof(names[0]) ? names[signal] : [NSString stringWithFormat:@"0x%02X", signal];
}

static NSString *MessageTypeName(uint8_t type) {
    switch (type) {
        case kMsgCommand: return @"command";
        case kMsgGeneralReject: return @"general reject";
        case kMsgAccept: return @"accept";
        default: return @"reject";
    }
}

typedef NS_ENUM(NSInteger, SourceState) {
    SourceStateIdle,
    SourceStateReconnecting,
    SourceStateConnecting,
    SourceStateRacing,
    SourceStateSignalReady,
    SourceStateConfigured,
    SourceStateOpeningMedia,
    SourceStateMediaReady,
    SourceStateStreaming,
};

typedef void (^ReplyBlock)(uint8_t messageType, const uint8_t *payload, size_t length);

@interface SinkEndpoint : NSObject
@property (nonatomic) uint8_t seid;
@property (nonatomic) BOOL inUse;
@property (nonatomic) uint8_t mediaType;
@property (nonatomic) uint8_t sepType;
@property (nonatomic, copy, nullable) NSData *codecElement;      // Contents of the media codec service category (from the media type byte);
                                                                 // any number of our codecs may recognize it (A2DPCodec matchesElement:)
@property (nonatomic) BOOL delayReporting;
@property (nonatomic) BOOL busy;                                 // Configuring it returned 0x31/0x13 during this connection
@end

@implementation SinkEndpoint
@end

// Result of chooseCodec
@interface CodecChoice : NSObject
@property (nonatomic, strong, nullable) SinkEndpoint *endpoint;
@property (nonatomic, strong, nullable) A2DPCodec *codec;        // Our codec configured on that endpoint
@property (nonatomic, strong, nullable) CodecConfiguration *configuration;
@property (nonatomic, copy, nullable) CodecID fallbackCodec;
@property (nonatomic) CodecFallbackReason fallbackReason;
@end

@implementation CodecChoice
@end

@interface A2DPSource () <IOBluetoothDevicePairDelegate>
@end


@implementation A2DPSource {
    IOBluetoothDevice *_device;
    SourceMode _mode;
    double _requestedRate;
    NSString *_filePath;
    double _seconds;
    BOOL _useSystemAudio;
    SystemAudioSource *_systemAudio;
    HeadsetAudioGuard *_audioGuard;

    ClassicSession *_handsfreeSession;
    uint8_t _handsfreeChannel;
    HandsfreeGateway *_gateway;
    BOOL _handsfreeLost;
    BOOL _handsfreeGrabbed;           // Held at some point since the last reset
    uint64_t _handsfreeDroppedTicks;  // When the HFP channel we held last closed
    NSUInteger _handsfreeAttempts;
    NSUInteger _handsfreeBusyStreak;
    uint64_t _handsfreeLookupTicks;

    ClassicSession *_avrcpSession;
    AvrcpController *_avrcp;
    BOOL _avrcpLost;
    uint64_t _avrcpLostTicks;  // When it was last confirmed to be held by macOS
    NSUInteger _avrcpAttempts;
    NSUInteger _avrcpBusyStreak;
    NSMutableDictionary<NSNumber *, NSNumber *> *_handsfreeRefusals;

    ClassicSession *_commandSession;
    HeadsetCommandLink *_commandLink;   // Its channel stays open for all the commands of this session
    HeadsetCommandRunner *_commandRunner;
    dispatch_block_t _abortCommandRunner;   // Settles an in-flight queued command batch cleanly without starting the next (e.g. before sleep)
    BOOL _commandsDone;             // The connect commands were run (or tried) in this session; they are not run again
    BOOL _commandPhase;             // From the start of the connect commands until the codecs have been read again
    BOOL _systemFirstRound;         // The next round lets macOS connect first like round 1 (reconnectAfterCommands)
    NSArray<HeadsetCommand *> *_connectCommands;    // The plan's commands run before a codec is chosen
    NSArray<HeadsetCommand *> *_connectRun;         // Those being run now: all of them, or the ones being tried again
    NSMutableDictionary<NSString *, NSNumber *> *_connectOutcomes;   // By command identifier
    NSMutableDictionary<NSString *, HeadsetCommandReport *> *_connectReports;   // The runners' reports of them
    NSMutableDictionary<NSString *, NSNumber *> *_connectTries;      // Runs repeated because the success condition did not hold
    BOOL _connectSettled;           // The connect commands' outcomes are final and reported
    BOOL _reconnectedForCommands;   // The link was dropped and made again after the connect commands
    // Commands asked for outside the connect phase (streaming start, buttons), waiting their turn: @[commands, completion or NSNull]
    NSMutableArray<NSArray *> *_queuedCommands;

    SourceState _state;
    BOOL _wasConnected;
    NSUUID *_uuid;
    IOBluetoothDevicePair *_pairing;

    NSMutableArray<ClassicSession *> *_raceSessions;
    ClassicSession *_mediaSession;
    ClassicSession *_signalSession;
    dispatch_source_t _raceTimer;
    BOOL _raceTimerIdle;
    NSUInteger _round;
    uint64_t _roundDeadline;
    uint64_t _roundStartTicks;
    uint64_t _linkTicks;            // When this round's link came up (or signaling was grabbed); 0 means not yet
    uint64_t _signalRequestTicks;   // When the last signaling request was sent
    BOOL _linkUpAtRoundStart;
    BOOL _inPlace;                  // This round took over the link macOS had instead of paging (takeOverInPlace)
    NSUInteger _inPlaceRetries;     // Fake signaling channels given up on that link
    BOOL _retryingAfterFakeSignal;  // _roundDeadline runs from giving up a fake signaling channel (abandonSignal), not from the link coming up
    uint64_t _takeoverTicks;        // When the forced disconnect of a takeover was sent
    NSUInteger _takeoverGeneration; // Changes with every takeover and when the session stops: delayed steps of an older one do nothing
    NativeWarmup *_warmup;          // Plays silence through macOS's output until macOS is off the link; nil otherwise
    SourceTakeover _takeover;
    uint64_t _systemLinkTicks;      // When the link came up while macOS connects first (waitForSystemConnection); 0 means not yet
    uint64_t _systemAudioReadyTicks; // When macOS's music output first appeared during waitForSystemConnection; 0 means not yet
    NSUInteger _systemWaitGeneration; // Changes whenever a system-connection wait starts or ends: stale polls do nothing
    BOOL _systemWaitPaged;          // Whether an active waitForSystemConnection has already sent connectDevice:
    BOOL _passiveRound;            // This round waits for the link to come up by itself (waitForLink)
    BOOL _awaitingLinkDown;         // A passive round has not seen the link down yet (or found it up) and waits for that
    BOOL _passiveFallbackToRace;    // A passive system-first wait timed out without a system audio device and fell back to grabbing
    BOOL _passiveLinkConfirmed;     // A passive system-first wait has observed linkState == 2 at least once
    BOOL _linkStateKnown;
    uint64_t _linkDownTicks;        // When a passive round last saw the link down
    uint64_t _linkPollTicks;        // When a passive round last asked bluetoothd about the link
    uint64_t _lingerTicks;          // When a passive round set to release a lingering link first found it up
    BOOL _lingerReleased;
    NSString *_address;             // Bluetooth address with colons, as bluetoothd takes it
    BOOL _endedByPeer;              // The headphones or the link ended the session (CLOSE/ABORT, a channel closed)
    BOOL _streamedOnce;
    NSUInteger _refusalStreak;      // Consecutive 454s for signaling requests in this round
    BOOL _waitHintShown;
    NSUInteger _attempts;
    NSMutableDictionary<NSNumber *, NSNumber *> *_refusals;

    L2CAPSocket *_signal;
    L2CAPSocket *_media;
    NSMutableData *_signalBuffer;

    uint8_t _nextLabel;
    uint8_t _pendingLabel;
    uint8_t _pendingSignal;
    ReplyBlock _pendingReply;
    NSUInteger _pendingSequence;

    NSMutableData *_fragment;
    uint8_t _fragmentSignal;
    uint8_t _fragmentLabel;
    uint8_t _fragmentMessageType;
    uint8_t _fragmentRemaining;

    NSMutableArray<SinkEndpoint *> *_endpoints;
    BOOL _useGetAllCapabilities;
    SinkEndpoint *_chosen;          // Currently configured endpoint
    BOOL _configuredDelayReporting; // The SET_CONFIGURATION for _configuration carried the Delay Reporting category
    A2DPCodec *_codec;
    NSMutableDictionary<CodecID, NSNumber *> *_failedCodecs;  // Codecs that failed in this session → CodecFallbackReason
    NSMutableSet<NSNumber *> *_unsettableRates;               // Virtual device sample rates tried but not settable (old driver, or the write was refused)
    double _awaitingRate;           // Sample rate the virtual device was asked to switch to, waiting to take effect
    NSUInteger _rateRequests;
    BOOL _pendingReconfigure;
    BOOL _pendingStallRecovery;
    BOOL _handToSystem;

    MediaStreamer *_streamer;
    NSUInteger _mediaRetries;
    NSUInteger _configureRetries;
    NSUInteger _openRetries;
    dispatch_source_t _idleTimer;
    LinkStatus _linkStatus;
    int _batteryPercent;
    BOOL _idleSuspended;
    BOOL _remoteSuspended;
    BOOL _remoteSuspendSawSilence;
    uint64_t _suspendedTicks;
    uint64_t _streamingSinceTicks;
    BOOL _wifi24GHz;
    BOOL _bleHIDCoex;             // a Bluetooth LE pointer shares the radio (A2DPBLEHIDCoexActiveCached at the last check)
    int _wifiRank;                // A2DPWiFiCoexistenceRank() last seen while streaming, -1 not known
    uint16_t _encoderMTU;
    uint64_t _lastWiFiCheckTicks;
    BOOL _testFinished;
    BOOL _commandInFlight;

    BOOL _stopping;
    BOOL _tornDown;
    int _exitCode;
}

- (instancetype)initWithDevice:(IOBluetoothDevice *)device mode:(SourceMode)mode rate:(double)rate file:(NSString *)file
                       seconds:(double)seconds systemAudio:(BOOL)systemAudio {
    if ((self = [super init])) {
        _device = device;
        _mode = mode;
        _requestedRate = rate;
        _filePath = [file copy];
        _seconds = seconds;
        _useSystemAudio = systemAudio;
        _raceSessions = [NSMutableArray array];
        _refusals = [NSMutableDictionary dictionary];
        _signalBuffer = [NSMutableData data];
        _endpoints = [NSMutableArray array];
        _failedCodecs = [NSMutableDictionary dictionary];
        _unsettableRates = [NSMutableSet set];
        _wifiRank = -1;
        _options = [CodecOptions new];
        _useGetAllCapabilities = YES;
        _batteryPercent = -1;
        _inheritACLPriority = YES;
    }
    return self;
}

NSString *A2DPDeviceIdentity(IOBluetoothDevice *device) {
    NSMutableString *text = [NSMutableString stringWithFormat:@"class 0x%06X", (unsigned)device.classOfDevice];
    IOBluetoothSDPServiceRecord *record = [device getServiceRecordForUUID:[IOBluetoothSDPUUID uuid16:kBluetoothSDPUUID16ServiceClassPnPInformation]];
    if (!record) {
        [text appendString:@", no Device ID record"];
        return text;
    }
    // Device ID profile attributes: 0x0201 vendor ID, 0x0202 product ID, 0x0203 version, 0x0205 vendor ID source (1 Bluetooth SIG, 2 USB-IF)
    NSNumber *(^value)(BluetoothSDPServiceAttributeID) = ^NSNumber *(BluetoothSDPServiceAttributeID attribute) {
        return [[record getAttributeDataElement:attribute] getNumberValue];
    };
    NSNumber *source = value(0x0205);
    NSString *sourceName = source.intValue == 1 ? @"Bluetooth SIG" : source.intValue == 2 ? @"USB-IF" : [NSString stringWithFormat:@"source %@", source ?: @"?"];
    [text appendFormat:@", vendor 0x%04X (%@), product 0x%04X, version 0x%04X", value(0x0201).unsignedIntValue, sourceName,
                       value(0x0202).unsignedIntValue, value(0x0203).unsignedIntValue];
    return text;
}

BOOL A2DPDeviceIDs(IOBluetoothDevice *device, uint16_t *vendorID, uint16_t *productID) {
    IOBluetoothSDPServiceRecord *record = [device getServiceRecordForUUID:[IOBluetoothSDPUUID uuid16:kBluetoothSDPUUID16ServiceClassPnPInformation]];
    NSNumber *vendor = [[record getAttributeDataElement:0x0201] getNumberValue];
    NSNumber *product = [[record getAttributeDataElement:0x0202] getNumberValue];
    if (!vendor || !product) return NO;
    if (vendorID) *vendorID = vendor.unsignedShortValue;
    if (productID) *productID = product.unsignedShortValue;
    return YES;
}

- (NSUUID *)deviceIdentifier {
    return _uuid;
}

- (void)reportStatus:(LinkStatus)status {
    _linkStatus = status;
    if (_statusHandler) _statusHandler(status, _configuration.sampleRate, _batteryPercent);
}

#pragma mark Connecting and grabbing the signaling channel

- (void)start {
    _wasConnected = _device.isConnected;
    // A passive session did not bring the link up; when it ends, the headphones stay connected to macOS
    if (_waitForLink) _wasConnected = YES;
    BBLog(@"Target: %@ [%@], paired=%d, currently connected=%d", _device.name, _device.addressString, _device.isPaired, _wasConnected);
    BBLog(@"Headphones: %@", A2DPDeviceIdentity(_device));
    // Guard the default device first, then build the tap: the tap's aggregate device uses the default output at that moment
    // as its clock source, and that must not be the headphones' call device
    _audioGuard = [[HeadsetAudioGuard alloc] initWithAddress:_device.addressString];
    _audioGuard.logHandler = ^(NSString *message) { BBLog(@"%@", message); };
    [_audioGuard start];
    if (_useSystemAudio || _useVirtualDevice) {
        // Build the capture source first to get its sample rate, so codec selection can match it and avoid resampling
        NSString *error = nil;
        _systemAudio = _useVirtualDevice ? [[SystemAudioSource alloc] initWithDeviceUID:VirtualDeviceUID sampleRate:0 error:&error]
                                         : [[SystemAudioSource alloc] initWithError:&error];
        if (!_systemAudio) {
            [self stopWithReason:error exitCode:7];
            return;
        }
        BBLog(@"System audio source: %@", _systemAudio.formatDescription);
        [self watchSampleRate];
    }
    __weak typeof(self) weakSelf = self;
    void (^watchSession)(ClassicSession *, BOOL) = ^(ClassicSession *session, BOOL critical) {
        NSString *label = session.label;
        __weak ClassicSession *weakSession = session;
        session.connectionLostHandler = ^(NSString *reason) {
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf || strongSelf->_stopping) return;
            ClassicSession *s = weakSession;
            BOOL isCritical = critical || (s && s == strongSelf->_signalSession);
            if (isCritical) {
                [strongSelf stopWithReason:[NSString stringWithFormat:@"Lost connection to bluetoothd on %@ (%@)", label, reason] exitCode:2];
            } else {
                BBLog(@"%@: lost connection to bluetoothd (%@)", label, reason);
            }
        };
    };
    for (NSUInteger i = 0; i < kRaceSessions; i++) {
        ClassicSession *session = [[ClassicSession alloc] initWithLabel:[NSString stringWithFormat:@"session %lu", (unsigned long)i]];
        watchSession(session, i == 0);
        [_raceSessions addObject:session];
    }
    // bluetoothd allows only one channel per session per device, so the media channel uses its own session
    _mediaSession = [[ClassicSession alloc] initWithLabel:@"media session"];
    watchSession(_mediaSession, YES);
    // The HFP channel number comes from the system's SDP cache; once we grab it macOS cannot connect HFP, so it does not
    // publish the headphones' call device
    _handsfreeChannel = [self handsfreeChannelFromSDP];
    _handsfreeRefusals = [NSMutableDictionary dictionary];
    _handsfreeSession = [[ClassicSession alloc] initWithLabel:@"hands-free session"];
    watchSession(_handsfreeSession, NO);
    // About 2 s after connecting, the headphones connect AVRCP themselves (observed RecvConnectReq psm=23); connecting first
    // keeps macOS from getting the AVRCP channel
    _avrcpSession = [[ClassicSession alloc] initWithLabel:@"AVRCP session"];
    watchSession(_avrcpSession, NO);
    _connectCommands = [_commandPlan commandsForTrigger:HeadsetCommandTriggerBeforeCodecSelection];
    _connectOutcomes = [NSMutableDictionary dictionary];
    _connectReports = [NSMutableDictionary dictionary];
    _connectTries = [NSMutableDictionary dictionary];
    _queuedCommands = [NSMutableArray array];
    // Always there, not only with commands in the plan: a button may ask for commands at any time (sendCommands:completion:)
    _commandSession = [[ClassicSession alloc] initWithLabel:@"command session"];
    watchSession(_commandSession, NO);
    if (_commandPlan.commands.count) {
        BBLog(@"Headset commands for these headphones: %lu, of which %lu before a codec is chosen", (unsigned long)_commandPlan.commands.count,
            (unsigned long)_connectCommands.count);
    }
    if (_handsfreeChannel) {
        BBLog(@"Headphones' HFP service is on RFCOMM channel %u, grabbing it while connecting", _handsfreeChannel);
    } else {
        // Observed: right after app launch IOBluetooth has not loaded the device's SDP cache yet and reads come back empty;
        // reading continues during the grab
        BBLog(@"Cannot read the headphones' HFP service channel yet, will keep reading while connecting");
    }
    [_raceSessions[0] whenReady:^{ [weakSelf sessionsReady]; }];
}

- (void)sessionsReady {
    NSString *address = [_device.addressString stringByReplacingOccurrencesOfString:@"-" withString:@":"];
    _address = address;
    _uuid = [_raceSessions[0] lookupAddress:address];
    BBLog(@"Direct to bluetoothd: %lu+1 sessions checked in, device UUID %@", (unsigned long)kRaceSessions, _uuid.UUIDString ?: @"(not found)");
    if (!_uuid) {
        [self stopWithReason:@"bluetoothd cannot find this device" exitCode:2];
        return;
    }
    _commandLink = [[HeadsetCommandLink alloc] initWithSession:_commandSession device:_uuid address:_address];
    uint8_t listed = [_raceSessions[0] rfcommChannelForService:kBluetoothSDPUUID16ServiceClassHandsFree address:address];
    if (listed && listed != _handsfreeChannel) {
        if (_handsfreeChannel) {
            BBLog(@"bluetoothd lists the headphones' HFP service on RFCOMM channel %u (the SDP cache said %u), using %u", listed, _handsfreeChannel, listed);
        } else {
            BBLog(@"bluetoothd lists the headphones' HFP service on RFCOMM channel %u, grabbing it while connecting", listed);
        }
        _handsfreeChannel = listed;
    }
    if (!_device.isPaired) {
        [self pair];
        return;
    }
    [self connect];
}

- (void)connect {
    if (_waitForLink) {
        BBLog(@"Not requesting a connection: waiting for the headphones to connect to this Mac by themselves");
    } else if (_wasConnected) {
        BBLog(@"Note: the headphones are already connected to this Mac and macOS most likely holds A2DP; if the first round fails, will force a disconnect and reconnect");
    }
    __weak typeof(self) weakSelf = self;
    _raceSessions[0].peerConnectedHandler = ^(NSUUID *device) {
        [weakSelf handlePeerConnected:device];
    };
    _raceTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_raceTimer, DISPATCH_TIME_NOW, (uint64_t)(kRaceInterval * NSEC_PER_SEC), NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_raceTimer, ^{ [weakSelf raceTick]; });
    dispatch_resume(_raceTimer);
    [self startRoundPagingAfter:_waitForLink ? -1 : 0];
}

- (BOOL)shouldUsePassiveSystemFirst {
    return _passiveRound && !_passiveFallbackToRace && _inheritACLPriority && !_skipPassiveWarmup;
}

- (void)handlePeerConnected:(nullable NSUUID *)device {
    if (_stopping) return;
    if (_passiveRound && _state == SourceStateConnecting && !_awaitingLinkDown && [self shouldUsePassiveSystemFirst]) {
        // Strict UUID match in passive system-first mode: another device's event (or one without a UUID) must not leave standby
        if (!device || ![device isEqual:_uuid]) return;
        [self beginPassiveSystemConnection:@"session 0 received device-connected event"];
        return;
    }
    // Also received when other headphones connect to the Mac; without a device UUID, treat it as the target (old behavior)
    if (device && ![device isEqual:_uuid]) return;
    [self linkReady:@"session 0 received device-connected event"];
}

- (void)beginPassiveSystemConnection:(NSString *)reason {
    if (_stopping || _state != SourceStateConnecting || !_passiveRound || _awaitingLinkDown) return;
    uint64_t now = mach_absolute_time();
    _roundStartTicks = now;
    _systemLinkTicks = now;
    _systemAudioReadyTicks = 0;
    _systemWaitPaged = NO;
    _passiveLinkConfirmed = NO;
    _state = SourceStateReconnecting;
    [self updateRaceTimerRate];
    BBLog(@"Round %lu/%lu: the headphones connected to this Mac (%@), waiting for macOS to connect their audio first",
          (unsigned long)_round, (unsigned long)kRaceRounds, reason);
    [self reportStatus:LinkStatusConnecting];
    NSUInteger generation = ++_systemWaitGeneration;
    [self waitForSystemConnection:generation];
}

// The only chance to grab is while macOS is setting up A2DP (just after the link comes up, or colliding with macOS opening
// the media channel); once the system's stream is up there is no way in (all 454), so each round is time-limited and on
// failure we force a disconnect, bring the link up again and retry
- (void)startRound {
    [self startRoundPagingAfter:0];
}

// pageDelay: seconds before asking bluetoothd to connect, negative to wait for the link to come up by itself; grabbing starts
// right away either way
- (void)startRoundPagingAfter:(double)pageDelay {
    _round++;
    _state = SourceStateConnecting;
    [self updateRaceTimerRate];
    _passiveRound = pageDelay < 0;
    _awaitingLinkDown = _passiveRound;
    _passiveFallbackToRace = NO;
    _passiveLinkConfirmed = NO;
    _linkStateKnown = NO;
    _linkPollTicks = 0;
    _systemLinkTicks = 0;
    _systemAudioReadyTicks = 0;
    _systemWaitPaged = NO;
    _systemWaitGeneration++;
    // The round timer starts when the link comes up; until then a round that paged gives up after kLinkWaitTimeout, and a
    // passive round waits without limit
    _roundDeadline = 0;
    _roundStartTicks = mach_absolute_time();
    _linkTicks = 0;
    _waitHintShown = NO;
    _refusalStreak = 0;
    _inPlace = NO;
    _inPlaceRetries = 0;
    _retryingAfterFakeSignal = NO;
    _linkUpAtRoundStart = !_passiveRound && _device.isConnected;
    if (_passiveRound) {
        [self reportStatus:LinkStatusStandby];
        return;
    }
    BBLog(@"Round %lu/%lu: connecting and grabbing the signaling channel", (unsigned long)_round, (unsigned long)kRaceRounds);
    [self reportStatus:LinkStatusConnecting];
    BOOL systemFirst = _round == 1 || _systemFirstRound;
    _systemFirstRound = NO;
    if (systemFirst && pageDelay == 0) {
        int64_t linkState = [_raceSessions[0] linkStateForAddress:_address];
        BOOL inheritPriority = _inheritACLPriority;
        BOOL hasDevice = [_audioGuard systemHasHeadphonesDevice];
        BOOL hasMusic = hasDevice && [_audioGuard systemHasHeadphonesMusicOutput];
        if (linkState == 2 && hasDevice && !((_relinking || inheritPriority) && !hasMusic)) {
            // macOS has the headphones' audio on the current link: requests on it while macOS holds it only get stuck or
            // bounced (AN01, GitHub issue #2, answered none of them; Bathys refused them, or accepted and closed them right
            // away, 2026-10-19 00:38:52), and paging again brings bluetoothd's round of connections back. Take it over in place
            BBLog(@"macOS has the headphones' audio on the current link, closing its connections and taking the link over in place");
            [self takeOverInPlace];
            return;
        }
        if (linkState == 0 || _relinking || (inheritPriority && (linkState == 1 || linkState == 2))) {
            BOOL shouldPage = _relinking || (linkState != 2);
            BBLog(@"%@", shouldPage ? @"Asking macOS to connect the headphones first, then taking the link over from it"
                                    : @"Waiting for macOS to finish connecting the headphones' audio, then taking the link over from it");
            _state = SourceStateReconnecting;
            _systemLinkTicks = 0;
            _systemAudioReadyTicks = 0;
            _systemWaitPaged = shouldPage;
            if (shouldPage) [_raceSessions[0] connectDevice:_uuid];
            NSUInteger generation = ++_systemWaitGeneration;
            [self waitForSystemConnection:generation];
            return;
        }
    }
    if (pageDelay == 0) {
        [_raceSessions[0] connectDevice:_uuid];
        return;
    }
    NSUInteger round = _round;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(pageDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_stopping || strongSelf->_round != round || strongSelf->_state != SourceStateConnecting) return;
        // If the headphones came back by themselves, a connection request would only add bluetoothd's own round of connections
        if (strongSelf->_device.isConnected) return;
        [strongSelf->_raceSessions[0] connectDevice:strongSelf->_uuid];
    });
}

// See kTakeoverMaxWaitSeconds. A link that goes down meanwhile falls back to paging (startRoundAfterDisconnect).
// With inheritACLPriority on, the forced disconnect waits for the warmup (NativeWarmup); whatever goes wrong with
// the warmup, the takeover goes on as without it
- (void)takeOverInPlace {
    _state = SourceStateReconnecting;
    _systemWaitGeneration++;
    NSUInteger generation = ++_takeoverGeneration;
    [self releaseWarmup];
    _takeover = (SourceTakeover){ .method = SourceTakeoverInPlace, .warmup = ACLWarmupNone };
    if (!_inheritACLPriority) {
        [self forceSystemOffLink:generation];
        return;
    }
    AudioObjectID output = [_audioGuard musicOutputDevice];
    if (output == kAudioObjectUnknown) {
        BBLog(@"ACL priority warmup: skipped, macOS has no A2DP output for the headphones");
        _takeover.warmup = ACLWarmupSkipped;
        [self forceSystemOffLink:generation];
        return;
    }
    _warmup = [[NativeWarmup alloc] initWithDevice:output];
    __weak typeof(self) weakSelf = self;
    [_warmup startThen:^(ACLWarmupState state, NSString *reason) { [weakSelf warmup:generation ended:state reason:reason]; }];
}

- (void)warmup:(NSUInteger)generation ended:(ACLWarmupState)state reason:(NSString *)reason {
    if (_stopping || generation != _takeoverGeneration || _state != SourceStateReconnecting) return;
    double silence = _warmup.silenceMs, elapsed = _warmup.elapsedMs;
    _takeover.warmup = state;
    _takeover.warmupMs = elapsed;
    // First the disconnect, with the silence still playing: stopping it before makes bluetoothd lower the priority again
    [self forceSystemOffLink:generation];
    if (state == ACLWarmupSucceeded) {
        BBLog(@"ACL priority warmup: streamed %.0f ms silence to native A2DP before forced disconnect (output started in %.0f ms)", silence, elapsed - silence);
    } else {
        BBLog(@"ACL priority warmup: failed after %.0f ms (%@), forced the disconnect without it", elapsed, reason);
    }
}

- (void)releaseWarmup {
    [_warmup stop];
    _warmup = nil;
}

- (void)forceSystemOffLink:(NSUInteger)generation {
    __weak typeof(self) weakSelf = self;
    [self closeRFCOMMChannelsBeforeDisconnectThen:^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_stopping || generation != strongSelf->_takeoverGeneration || strongSelf->_state != SourceStateReconnecting) return;
        strongSelf->_takeoverTicks = mach_absolute_time();
        [strongSelf->_raceSessions[0] cancelConnection:strongSelf->_uuid];
        [strongSelf takeOverWhenSystemGone:generation];
    }];
}

- (void)takeOverWhenSystemGone:(NSUInteger)generation {
    if (_stopping || generation != _takeoverGeneration || _state != SourceStateReconnecting) return;
    double waited = BBTicksToSeconds(mach_absolute_time() - _takeoverTicks);
    int64_t linkState = [_raceSessions[0] linkStateForAddress:_address];
    if (linkState < 0) {
        if (waited >= kWarmupReleaseSeconds) [self releaseWarmup];
        if (waited < kTakeoverMaxWaitSeconds) {
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [weakSelf takeOverWhenSystemGone:generation]; });
            return;
        }
        [self releaseWarmup];
    } else if (linkState != 2) {
        if (_passiveRound) {
            if (linkState != 0 && waited < kTakeoverMaxWaitSeconds) {
                if (waited >= kWarmupReleaseSeconds) [self releaseWarmup];
                __weak typeof(self) weakSelf = self;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [weakSelf takeOverWhenSystemGone:generation]; });
                return;
            }
            [self releaseWarmup];
            if (_takeover.warmup == ACLWarmupSucceeded) {
                BBLog(@"ACL priority warmup: lost with the link");
                _takeover.warmup = ACLWarmupFailed;
            }
            BBLog(@"The link went down %.0f ms into the passive takeover (bluetoothd state %lld), ending without paging (next reconnect will grab directly)", waited * 1000, linkState);
            _passiveWarmupDroppedLink = YES;
            _takeover.warmup = ACLWarmupFailed;
            [self stopWithReason:@"The link went down during passive in-place takeover" exitCode:2];
            return;
        }
        [self releaseWarmup];
        if (_takeover.warmup == ACLWarmupSucceeded) {
            BBLog(@"ACL priority warmup: lost with the link");
            _takeover.warmup = ACLWarmupFailed;
        }
        BBLog(@"The link went down %.0f ms into the takeover, connecting again", waited * 1000);
        [self startRoundAfterDisconnect:0];
        return;
    }
    BOOL gone = ![_audioGuard systemHasHeadphonesDevice];
    if (gone || waited >= kWarmupReleaseSeconds) [self releaseWarmup];
    if (!gone && waited < kTakeoverMaxWaitSeconds) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [weakSelf takeOverWhenSystemGone:generation]; });
        return;
    }
    if (gone) {
        BBLog(@"macOS closed its connections %.0f ms after the forced disconnect, grabbing on the same link", waited * 1000);
    } else {
        BBLog(@"macOS still has audio devices for the headphones %.0f ms after the forced disconnect, grabbing on the same link anyway", waited * 1000);
    }
    _inPlace = YES;
    _state = SourceStateConnecting;
    [self updateRaceTimerRate];
    [self linkReady:@"taken over in place"];
}

// Connecting headphones that are not connected (see kSystemConnectWaitSeconds): wait for the link and for macOS to connect their
// audio, then take the link over
- (void)waitForSystemConnection:(NSUInteger)generation {
    if (_stopping || _state != SourceStateReconnecting || generation != _systemWaitGeneration) return;
    uint64_t now = mach_absolute_time();
    double waited = BBTicksToSeconds(now - _roundStartTicks);
    int64_t linkState = [_raceSessions[0] linkStateForAddress:_address];
    if (_passiveRound && linkState < 0) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [weakSelf waitForSystemConnection:generation];
        });
        return;
    }
    double sinceLink = _systemLinkTicks ? BBTicksToSeconds(now - _systemLinkTicks) : waited;
    if (_passiveRound && linkState == 0 && (_passiveLinkConfirmed || sinceLink >= 0.3)) {
        BBLog(@"The link went down before macOS connected the headphones' audio, returning to standby");
        _systemWaitGeneration++;
        _state = SourceStateConnecting;
        _awaitingLinkDown = NO;
        _linkStateKnown = YES;
        _passiveLinkConfirmed = NO;
        _linkDownTicks = now;
        _linkPollTicks = now;
        _systemLinkTicks = 0;
        _systemAudioReadyTicks = 0;
        [self updateRaceTimerRate];
        [self reportStatus:LinkStatusStandby];
        return;
    }
    BOOL linkUp = linkState == 2;
    if (linkUp) {
        if (_passiveRound) _passiveLinkConfirmed = YES;
        if (!_systemLinkTicks) {
            _systemLinkTicks = now;
            sinceLink = 0;
            _systemAudioReadyTicks = 0;
            BBLog(@"Link is up after %.0f ms, waiting for macOS to connect the headphones' audio", waited * 1000);
        }
    } else if (!_passiveRound) {
        if (_systemLinkTicks) {
            BBLog(@"The link went down again before macOS connected the headphones' audio");
            _systemLinkTicks = 0;
            _systemAudioReadyTicks = 0;
        }
        if (linkState == 0 && !_systemWaitPaged) {
            BBLog(@"Link dropped before macOS connected; paging now");
            _systemWaitPaged = YES;
            _roundStartTicks = now;
            waited = 0;
            [_raceSessions[0] connectDevice:_uuid];
        }
    }
    if (_systemLinkTicks) {
        if (linkUp && [_audioGuard systemHasHeadphonesMusicOutput]) {
            if (!_systemAudioReadyTicks) {
                _systemAudioReadyTicks = now;
                BBLog(@"macOS connected the headphones' audio %.0f ms after the link came up, taking the link over", sinceLink * 1000);
            }
            if (BBTicksToSeconds(now - _systemAudioReadyTicks) >= kSystemConnectSettleSeconds) {
                [self takeOverInPlace];
                return;
            }
        } else {
            _systemAudioReadyTicks = 0;
            if (sinceLink > kSystemConnectWaitSeconds) {
                if (_passiveRound && ![_audioGuard systemHasHeadphonesDevice]) {
                    BBLog(@"macOS did not connect the headphones' audio within %.0f s of the link coming up (no audio device), grabbing the signaling channel directly",
                          kSystemConnectWaitSeconds);
                    _systemWaitGeneration++;
                    _passiveFallbackToRace = YES;
                    _systemLinkTicks = 0;
                    _systemAudioReadyTicks = 0;
                    _takeover.warmup = ACLWarmupSkipped;
                    _state = SourceStateConnecting;
                    [self updateRaceTimerRate];
                    [self linkReady:@"macOS did not connect audio"];
                    return;
                }
                BBLog(@"macOS did not connect the headphones' audio within %.0f s of the link coming up, taking the link over anyway", kSystemConnectWaitSeconds);
                [self takeOverInPlace];
                return;
            }
        }
    } else {
        if (waited > 8 && !_waitHintShown) {
            _waitHintShown = YES;
            [self reportStatus:LinkStatusWaitingHeadset];
            BBLog(@"The headphones have not answered the connection for 8 s: they may be off, or connected to another device such as a phone "
                  @"(they do not accept the Mac when single-point, or when multipoint is full). Disconnect on that device, or turn the "
                  @"headphones off and on again; when they reconnect to this Mac the tool will grab the channels at that moment");
        }
        if (waited > kLinkWaitTimeout) {
            [self stopWithReason:[NSString stringWithFormat:@"The headphones did not connect within %.0f s", kLinkWaitTimeout] exitCode:2];
            return;
        }
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [weakSelf waitForSystemConnection:generation];
    });
}

- (void)restartRound:(NSString *)reason {
    if (_round >= kRaceRounds) {
        [self stopWithReason:[NSString stringWithFormat:@"No usable signaling channel in %lu rounds (last round: %@; %lu requests in total, refusals %@)",
                              (unsigned long)_round, reason, (unsigned long)_attempts, _refusals] exitCode:2];
        return;
    }
    if (_waitForLink) {
        if (_inPlace) {
            _passiveWarmupDroppedLink = YES;
            if (_takeover.warmup != ACLWarmupFailed) _takeover.warmup = ACLWarmupFailed;
            [self stopWithReason:[NSString stringWithFormat:@"Passive in-place takeover failed (%@); ending session", reason] exitCode:2];
            return;
        }
        // Grabbing by itself only takes the chance the headphones' own connection gives: no forced disconnect, no paging
        [self stopWithReason:[NSString stringWithFormat:@"Not grabbed when the headphones connected (%@), leaving them to macOS", reason] exitCode:2];
        return;
    }
    BBLog(@"Round %lu failed (%@), forcing a disconnect and retrying", (unsigned long)_round, reason);
    _state = SourceStateReconnecting;
    [self dropQueuedCommands];
    [self resetHandsfree];
    [self resetAvrcp];
    __weak typeof(self) weakSelf = self;
    [self closeRFCOMMChannelsBeforeDisconnectThen:^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_stopping || strongSelf->_state != SourceStateReconnecting) return;
        [strongSelf->_raceSessions[0] cancelConnection:strongSelf->_uuid];
        [strongSelf startRoundAfterDisconnect:0];
    }];
}

- (void)startRoundAfterDisconnect:(int)checks {
    if (_stopping) return;
    if (_device.isConnected && checks < 40) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self startRoundAfterDisconnect:checks + 1]; });
        return;
    }
    // Grab again as soon as the link is down and page a second later: the link often comes back by itself within a few hundred
    // ms (bluetoothd reconnects; Bathys, 2026-10-18 22:16:34: back 330 ms after the forced disconnect, when we were still
    // waiting to start the next round)
    [self startRoundPagingAfter:1];
}

// The link is ours to grab channels on: record how it came up (an in-place takeover recorded it already). A round after a failed
// in-place takeover is on a new link: the warmup's result stays, as failed, so it shows that it was tried
- (void)noteTakeover {
    if (_inPlace) return;
    _takeover.method = _passiveRound ? SourceTakeoverPassive : SourceTakeoverPaged;
    if (_takeover.warmup == ACLWarmupSucceeded) _takeover.warmup = ACLWarmupFailed;
}

- (void)linkReady:(NSString *)reason {
    if (_state != SourceStateConnecting || _awaitingLinkDown) return;
    _state = SourceStateRacing;
    [self noteTakeover];
    if (_passiveRound && !_inPlace) {
        BBLog(@"Round %lu/%lu: the headphones connected to this Mac, grabbing the signaling channel", (unsigned long)_round, (unsigned long)kRaceRounds);
        [self reportStatus:LinkStatusConnecting];
    }
    _linkTicks = mach_absolute_time();
    _roundDeadline = _linkTicks + BBSecondsToTicks(kRoundTimeout);
    _retryingAfterFakeSignal = NO;
    BBLog(@"Link is up (%@)", reason);
}

- (uint8_t)handsfreeChannelFromSDP {
    IOBluetoothSDPUUID *handsfree = [IOBluetoothSDPUUID uuid16:kBluetoothSDPUUID16ServiceClassHandsFree];
    for (IOBluetoothSDPServiceRecord *record in _device.services) {
        BluetoothRFCOMMChannelID channel = 0;
        if ([record matchesUUIDArray:@[handsfree]] && [record getRFCOMMChannelID:&channel] == kIOReturnSuccess) return channel;
    }
    return 0;
}

- (BOOL)offersHandsfree {
    if (_gateway || _handsfreeChannel) return YES;
    ClassicSession *session = _raceSessions.firstObject;
    if (_address && session.ready && [session rfcommChannelForService:kBluetoothSDPUUID16ServiceClassHandsFree address:_address]) return YES;
    return [self handsfreeChannelFromSDP] != 0;
}

// macOS connects HFP about 1 s after SDP completes (observed "Attempting to connect handsfree"); we request it as soon as
// the link is up, right behind the signaling request (raceTick).
// Between grabbing signaling and the media channel opening (configure, OPEN, open media channel): send no new HFP requests,
// so the headphones handle one thing at a time; the AVRCP channel is the exception and is still grabbed within
// kAvrcpSetupWindow (the headphones stop accepting it once the media channel is open; this is exactly when we are waiting to
// configure), and OPEN waits until its request has a result (openWhenQuiet).
// Observed (2026-10-13 20:47:21, WH-1000XM4): with the AVRCP channel just up and the HFP RFCOMM being set up, our media channel
// request got an L2CAP Command Reject (OI 445) from the headphones and the stream was dead; opening the media channel alone
// always succeeded
- (BOOL)settingUpStream {
    return _state == SourceStateSignalReady || _state == SourceStateConfigured || _state == SourceStateOpeningMedia;
}

- (void)handsfreeTick {
    if (!_handsfreeSession.ready || _handsfreeSession.rfcommInFlight || _gateway || _handsfreeLost || _stopping) return;
    if (_state == SourceStateIdle || _state == SourceStateReconnecting) return;
    // One RFCOMM request to the headphones at a time: the connect commands open a channel of their own
    if (_commandRunner) return;
    // On a link taken over in place macOS's HFP is already closed and nothing competes, so request it right after signaling
    // instead of after the media channel opens (the headphones would otherwise be left without HFP for seconds)
    if ([self settingUpStream] && !(_inPlace && _state == SourceStateSignalReady)) return;
    if (!_handsfreeChannel) {
        // Re-read every 0.5 s (reads go over XPC; no need to read every 40ms cycle)
        uint64_t now = mach_absolute_time();
        if (now - _handsfreeLookupTicks < BBSecondsToTicks(0.5)) return;
        _handsfreeLookupTicks = now;
        _handsfreeChannel = [_raceSessions[0] rfcommChannelForService:kBluetoothSDPUUID16ServiceClassHandsFree address:_address];
        if (!_handsfreeChannel) _handsfreeChannel = [self handsfreeChannelFromSDP];
        if (!_handsfreeChannel) return;
        BBLog(@"Found the headphones' HFP service: RFCOMM channel %u, starting to grab it", _handsfreeChannel);
    }
    _handsfreeAttempts++;
    __weak typeof(self) weakSelf = self;
    [_handsfreeSession openRFCOMM:_uuid channel:_handsfreeChannel handler:^(int result, uint16_t mtu, uint16_t service16, int fd) {
        [weakSelf handsfreeOpened:result mtu:mtu service:service16 fd:fd];
    }];
}

- (void)handsfreeOpened:(int)result mtu:(uint16_t)mtu service:(uint16_t)service16 fd:(int)fd {
    if (result != 0) {
        _handsfreeRefusals[@(result)] = @(_handsfreeRefusals[@(result)].integerValue + 1);
        _handsfreeBusyStreak = result == kRFCOMMChannelBusy ? _handsfreeBusyStreak + 1 : 0;
        if (_handsfreeBusyStreak >= kHandsfreeBusyLimit && !_handsfreeLost) {
            _handsfreeLost = YES;
            BBLog(@"macOS took the HFP channel first (%lu consecutive %d): this round macOS may publish the headphones' call device; the default device guard covers it",
                (unsigned long)_handsfreeBusyStreak, kRFCOMMChannelBusy);
        }
        return;
    }
    if (_stopping || _state == SourceStateReconnecting || _gateway) {
        close(fd);
        [_handsfreeSession closeRFCOMM:_uuid channel:_handsfreeChannel];
        return;
    }
    // bluetoothd reports the service class from the SDP record; Bathys's HFP record lists both 0x111E (hands-free) and
    // 0x1203 (generic audio), and both are reported in practice (observed); 0 means none was reported. Any other value means
    // the channel number is stale (observed: the headphones' HFP channel number changes, 12 then 10 on the same day)
    BOOL handsfreeService = service16 == kBluetoothSDPUUID16ServiceClassHandsFree || service16 == kBluetoothSDPUUID16ServiceClassGenericAudio || service16 == 0;
    if (!handsfreeService) {
        // Close this one, re-read the channel number from the latest SDP cache and grab again
        close(fd);
        [_handsfreeSession closeRFCOMM:_uuid channel:_handsfreeChannel];
        uint8_t refreshed = [self handsfreeChannelFromSDP];
        BBLog(@"RFCOMM %u is not the HFP service (0x%04X), switching to channel %u from the latest SDP cache", _handsfreeChannel, service16, refreshed);
        _handsfreeChannel = refreshed;
        return;
    }
    BBLog(@"Grabbed the HFP channel: RFCOMM %u, request #%lu (earlier failures %@), MTU %u", _handsfreeChannel, (unsigned long)_handsfreeAttempts,
        _handsfreeRefusals.count ? _handsfreeRefusals : @"none", mtu);
    _handsfreeGrabbed = YES;
    _gateway = [[HandsfreeGateway alloc] initWithSocket:[[L2CAPSocket alloc] initWithFD:fd outMTU:mtu]];
    _gateway.logHandler = ^(NSString *message) { BBLog(@"%@", message); };
    __weak typeof(self) weakSelf = self;
    _gateway.batteryHandler = ^(int percent) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_batteryPercent = percent;
        [strongSelf reportStatus:strongSelf->_linkStatus];
    };
    _gateway.closedHandler = ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        BBLog(@"HFP channel closed");
        strongSelf->_gateway = nil;
        strongSelf->_handsfreeDroppedTicks = mach_absolute_time();
        // Race for it again at once, before macOS takes it
        [strongSelf updateRaceTimerRate];
        // From now on battery level goes to macOS (if it connects HFP); our value is void
        if (strongSelf->_batteryPercent >= 0) {
            strongSelf->_batteryPercent = -1;
            [strongSelf reportStatus:strongSelf->_linkStatus];
        }
    };
}

- (void)resetHandsfree {
    if (_gateway) {
        [_gateway close];
        _gateway = nil;
        [_handsfreeSession closeRFCOMM:_uuid channel:_handsfreeChannel];
    }
    _handsfreeLost = NO;
    _handsfreeGrabbed = NO;
    _handsfreeDroppedTicks = 0;
    _handsfreeBusyStreak = 0;
}

// The first kAvrcpSetupWindow seconds after the link comes up
- (BOOL)inAvrcpSetupWindow {
    return _linkTicks && BBTicksToSeconds(mach_absolute_time() - _linkTicks) < kAvrcpSetupWindow;
}

- (void)avrcpTick {
    if (!_avrcpSession.ready || _avrcpSession.openInFlight || _avrcp || _stopping) return;
    if (_avrcpLost && BBTicksToSeconds(mach_absolute_time() - _avrcpLostTicks) < kAvrcpRetrySeconds) return;
    if (_state == SourceStateIdle || _state == SourceStateReconnecting || _state == SourceStateOpeningMedia) return;
    if ([self settingUpStream] && ![self inAvrcpSetupWindow]) return;
    _avrcpAttempts++;
    __weak typeof(self) weakSelf = self;
    [_avrcpSession openChannel:_uuid psm:kAVCTPPSM handler:^(int result, uint16_t cid, uint16_t outMTU, int fd) {
        [weakSelf avrcpOpened:result mtu:outMTU fd:fd];
    }];
}

- (void)avrcpOpened:(int)result mtu:(uint16_t)mtu fd:(int)fd {
    if (result != 0) {
        // Refusals before the media channel opens do not count: right after the link comes up, macOS's requests and our
        // signaling requests pile up and the headphones return 454; retrying a bit later often connects
        if (_state < SourceStateMediaReady) return;
        _avrcpBusyStreak = result == 454 ? _avrcpBusyStreak + 1 : 0;
        if (_avrcpBusyStreak >= kAvrcpBusyLimit) {
            if (!_avrcpLost) {
                BBLog(@"Cannot connect the AVRCP channel (%lu consecutive 454s, held by macOS or no longer accepted by the headphones): volume is not synced with the headphones for now, using software volume, retrying every %.0f s", (unsigned long)_avrcpBusyStreak,
                    kAvrcpRetrySeconds);
                if (_remoteControlBlockedHandler) _remoteControlBlockedHandler(YES);
            }
            _avrcpLost = YES;
            _avrcpLostTicks = mach_absolute_time();
        }
        return;
    }
    if (_stopping || _state == SourceStateReconnecting || _avrcp) {
        close(fd);
        [_avrcpSession closeChannel:_uuid psm:kAVCTPPSM];
        return;
    }
    BBLog(@"Grabbed the AVRCP channel: request #%lu, outgoing MTU %u", (unsigned long)_avrcpAttempts, mtu);
    if (_avrcpLost && _remoteControlBlockedHandler) _remoteControlBlockedHandler(NO);
    _avrcpLost = NO;
    _avrcpBusyStreak = 0;
    _avrcp = [[AvrcpController alloc] initWithSocket:[[L2CAPSocket alloc] initWithFD:fd outMTU:mtu]];
    _avrcp.logHandler = ^(NSString *message) { BBLog(@"%@", message); };
    __weak typeof(self) weakSelf = self;
    _avrcp.volumeHandler = ^(int volume) {
        typeof(self) strongSelf = weakSelf;
        if (strongSelf && strongSelf->_remoteVolumeHandler) strongSelf->_remoteVolumeHandler(volume);
    };
    _avrcp.operationHandler = ^(AvrcpOperation operation) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf->_remoteOperationHandler) return;
        BOOL playing = strongSelf->_state == SourceStateStreaming && strongSelf->_systemAudio.secondsSinceSound < 1;
        strongSelf->_remoteOperationHandler(operation, playing);
    };
    _avrcp.closedHandler = ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        BBLog(@"AVRCP channel closed");
        strongSelf->_avrcp = nil;
        if (strongSelf->_remoteVolumeHandler) strongSelf->_remoteVolumeHandler(-1);
        [strongSelf updateRaceTimerRate];
    };
    [_avrcp start];
}

- (BOOL)setRemoteVolume:(int)volume {
    if (!_avrcp.absoluteVolumeSupported) return NO;
    [_avrcp setAbsoluteVolume:volume];
    return YES;
}

- (void)resetAvrcp {
    if (_avrcp) {
        [_avrcp close];
        _avrcp = nil;
        [_avrcpSession closeChannel:_uuid psm:kAVCTPPSM];
        if (_remoteVolumeHandler) _remoteVolumeHandler(-1);
    }
    if (_avrcpLost && _remoteControlBlockedHandler) _remoteControlBlockedHandler(NO);
    _avrcpLost = NO;
    _avrcpBusyStreak = 0;
}

// Signaling alone first: requests made together right after the link comes up go out to the headphones one after another, in
// no fixed order (going by bluetoothd's security check of each channel), while macOS's own requests (made when SDP
// completes, 115–410 ms after the link comes up) go out at once. Bathys, 2026-10-18: HFP, AVRCP and signaling requests made at
// +18 ms went out at +18, +91 and +199 ms (22:55:34); signaling, AVRCP and HFP made at +6 ms went out AVRCP first and signaling
// at +133 ms (22:59:21); both times macOS's AVDTP request was accepted and ours refused. So until the link is known to be up,
// request only the signaling channel; a signaling request still unanswered a tick later means the link is up and it is first in
// line, and the AVRCP and HFP requests follow it (macOS connects HFP about 1 s after SDP)
- (void)raceTick {
    // Checked before this tick's signaling request, which would otherwise always look in flight
    BOOL linkUnknown = _state == SourceStateConnecting;
    BOOL signalOnLink = NO;
    for (ClassicSession *session in _raceSessions) {
        if (session.openInFlight) signalOnLink = YES;
    }
    [self signalTick];
    if (linkUnknown && !signalOnLink) return;
    // On a link taken over in place: signaling first, AVRCP and HFP once it is grabbed (the order measured on 2026-11-04)
    if (_inPlace && !_signal) return;
    [self avrcpTick];
    [self handsfreeTick];
    [self updateRaceTimerRate];
}

// Fast while connecting or setting up the stream, or while a channel still waits to be grabbed; slow otherwise
- (void)updateRaceTimerRate {
    if (!_raceTimer) return;
    // HFP: held, given up on, or never grabbed and still missing 10 s after the link came up (headphones without HFP, or
    // macOS holds it from the start: the retries then go on at the slow rate). One we held that dropped races at 40 ms again
    // until it is grabbed back, given up on (macOS took it: kHandsfreeBusyLimit busy refusals in a row) or 10 s have passed
    uint64_t raceFrom = _handsfreeGrabbed ? _handsfreeDroppedTicks : _linkTicks;
    BOOL handsfreeSettled = _gateway || _handsfreeLost || !_handsfreeSession.ready ||
                            (raceFrom && BBTicksToSeconds(mach_absolute_time() - raceFrom) > 10);
    // AVRCP: held or given up on; one that dropped (neither) keeps the timer fast the same way
    BOOL settled = (_state == SourceStateMediaReady || _state == SourceStateStreaming) && (_avrcp || _avrcpLost || !_avrcpSession.ready) &&
                   handsfreeSettled && !_stopping;
    if (settled == _raceTimerIdle) return;
    _raceTimerIdle = settled;
    double interval = settled ? kRaceIdleInterval : kRaceInterval;
    dispatch_source_set_timer(_raceTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(interval * NSEC_PER_SEC)), (uint64_t)(interval * NSEC_PER_SEC),
                              settled ? 50 * NSEC_PER_MSEC : NSEC_PER_MSEC);
}

// Whether a passive round may send a request now: only when the link was just seen down, so a request reaches the headphones
// only on a link that has come up since. Never on a link that is already up: taking the headphones from macOS needs a forced
// disconnect, which only the user asks for, and even probing is not harmless (Bathys, 2026-10-19 00:38:52: with macOS holding
// A2DP it accepted our signaling channel and closed it 90 ms later instead of refusing it as at 00:29:33; probed about 10 times
// in 7 s it stopped answering and the link timed out). The link state comes from bluetoothd: IOBluetooth's isConnected said "not
// connected" while the link was up (00:43:24) and set that loop off
- (BOOL)passiveMaySend {
    uint64_t now = mach_absolute_time();
    if (!_awaitingLinkDown && now - _linkDownTicks < BBSecondsToTicks(kLinkDownFreshSeconds)) return YES;
    // A request sent while the link was down and still unanswered: bluetoothd holds it while the headphones' connection is set
    // up, so the link coming up now is the one it rides (2026-10-19 01:13:31: no 1804 for 0.5 s as the headphones connected, and
    // the new link was taken for an existing one)
    if (!_awaitingLinkDown) {
        for (ClassicSession *session in _raceSessions) {
            if (session.openInFlight) return YES;
        }
    }
    if (now - _linkPollTicks < BBSecondsToTicks(kLinkPollSeconds)) return NO;
    _linkPollTicks = now;
    int64_t state = [_raceSessions[0] linkStateForAddress:_address];
    if (state < 0) return NO;
    if (state != 0) {
        if (!_awaitingLinkDown || !_linkStateKnown) {
            BBLog(@"The headphones are connected to this Mac (bluetoothd state %lld), leaving that link alone until it goes down", state);
        }
        _awaitingLinkDown = YES;
        _linkStateKnown = YES;
        [self releaseLingeringLinkIfIdle:now];
        return NO;
    }
    if (_awaitingLinkDown && _linkStateKnown) BBLog(@"The link to the headphones went down, waiting for them to connect again");
    _awaitingLinkDown = NO;
    _linkStateKnown = YES;
    _linkDownTicks = now;
    return YES;
}

// After the headphones closed every channel of ours (the last session's headphonesLeft), their link may linger: release it once,
// unless macOS has their audio (they may have reconnected to it meanwhile)
- (void)releaseLingeringLinkIfIdle:(uint64_t)now {
    if (!_releaseLingeringLink || _lingerReleased) return;
    if (!_lingerTicks) _lingerTicks = now;
    if (now - _lingerTicks < BBSecondsToTicks(kLingeringLinkSeconds)) return;
    _lingerReleased = YES;
    if ([_audioGuard systemHasHeadphonesDevice]) {
        BBLog(@"The headphones' link is still up but macOS has their audio now, leaving it");
        return;
    }
    BBLog(@"The headphones closed every channel but their link is still up (as when they power off), releasing it");
    __weak typeof(self) weakSelf = self;
    [self closeRFCOMMChannelsBeforeDisconnectThen:^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_stopping || strongSelf->_state != SourceStateConnecting) return;
        [strongSelf->_raceSessions[0] cancelConnection:strongSelf->_uuid];
    }];
}

// Passive system-first standby: never sends openChannel(PSM 25) while waiting; listens via peerConnectedHandler and polls
// bluetoothd's local link state every kLinkPollSeconds so macOS can establish native A2DP first when the headphones reconnect
- (void)passiveSystemFirstTick {
    uint64_t now = mach_absolute_time();
    if (_linkPollTicks && now - _linkPollTicks < BBSecondsToTicks(kLinkPollSeconds)) return;
    _linkPollTicks = now;
    int64_t state = [_raceSessions[0] linkStateForAddress:_address];
    if (state < 0) return;
    if (_awaitingLinkDown) {
        if (state != 0) {
            if (!_linkStateKnown) {
                BBLog(@"The headphones are connected to this Mac (bluetoothd state %lld), leaving that link alone until it goes down", state);
            }
            _linkStateKnown = YES;
            [self releaseLingeringLinkIfIdle:now];
            return;
        }
        if (_linkStateKnown) BBLog(@"The link to the headphones went down, waiting for them to connect again");
        _awaitingLinkDown = NO;
        _linkStateKnown = YES;
        _linkDownTicks = now;
        return;
    }
    if (state == 0) {
        _linkDownTicks = now;
        return;
    }
    if (state == 2) {
        [self beginPassiveSystemConnection:@"polling"];
    }
}

- (void)signalTick {
    // Start requesting without waiting for the link: macOS connects AVDTP right after SDP completes (observed about 20ms
    // before isConnected turns true), so waiting for the link is too late; requests before the link is up just fail, at little cost
    if (_passiveRound && _state == SourceStateConnecting) {
        if ([self shouldUsePassiveSystemFirst]) {
            [self passiveSystemFirstTick];
            return;
        }
        if (![self passiveMaySend]) return;
    } else if (_state == SourceStateConnecting && _device.isConnected) {
        [self linkReady:@"polling"];
    }
    if (_state != SourceStateConnecting && _state != SourceStateRacing) return;
    if (_roundDeadline && mach_absolute_time() > _roundDeadline) {
        // After a fake signaling channel was given up the time runs from then (abandonSignal), and this is the retry failing
        NSString *since = _retryingAfterFakeSignal ? @"giving up a fake signaling channel" : @"the link came up";
        [self restartRound:[NSString stringWithFormat:@"not grabbed within %.0f s after %@", kRoundTimeout, since]];
        return;
    }
    double waited = BBTicksToSeconds(mach_absolute_time() - _roundStartTicks);
    if (_state == SourceStateConnecting && !_passiveRound && waited > 8 && !_waitHintShown) {
        _waitHintShown = YES;
        [self reportStatus:LinkStatusWaitingHeadset];
        // Only elapsed time is known here, not a page timeout: on 2026-11-04 the link came up 1 s after the request and was lost
        // 4.5 s later in authentication while this message was shown
        BBLog(@"No usable link to the headphones 8 s after the connection request: they may be off, or connected to another device such as a phone "
              @"(they do not accept the Mac when single-point, or when multipoint is full). Disconnect on that device, or turn the "
              @"headphones off and on again; when they reconnect to this Mac the tool will grab the channels at that moment");
    }
    if (_state == SourceStateConnecting && !_passiveRound && waited > kLinkWaitTimeout) {
        [self stopWithReason:[NSString stringWithFormat:@"The headphones did not connect within %.0f s", kLinkWaitTimeout] exitCode:2];
        return;
    }
    uint64_t now = mach_absolute_time();
    for (ClassicSession *session in _raceSessions) {
        if (session.openInFlight && now - _signalRequestTicks < BBSecondsToTicks(kSignalRequestStuckSeconds)) return;
    }
    for (ClassicSession *session in _raceSessions) {
        if (!session.ready || session.openInFlight) continue;
        _attempts++;
        _signalRequestTicks = now;
        __weak typeof(self) weakSelf = self;
        __weak ClassicSession *weakSession = session;
        [session openChannel:_uuid psm:kAVDTPPSM handler:^(int result, uint16_t cid, uint16_t outMTU, int fd) {
            [weakSelf session:weakSession opened:result cid:cid mtu:outMTU fd:fd];
        }];
        return;
    }
}

- (void)session:(ClassicSession *)session opened:(int)result cid:(uint16_t)cid mtu:(uint16_t)mtu fd:(int)fd {
    if (result != 0) {
        // 454 = OI_L2CAP_CONNECT_REFUSED_NO_RESOURCES (AOSP embdrv/sbc/decoder/include/oi_status.h L133): the headphones already have a signaling channel
        _refusals[@(result)] = @(_refusals[@(result)].integerValue + 1);
        _refusalStreak = result == 454 ? _refusalStreak + 1 : 0;
        if (result == kNoLinkResult) _linkDownTicks = mach_absolute_time();
        // Any other answer means the link is up: in a passive round it has just come up (see passiveMaySend)
        else if (_passiveRound && _state == SourceStateConnecting && !_stopping && ![self shouldUsePassiveSystemFirst]) [self linkReady:@"the headphones answered a request"];
        if (_refusalStreak >= kHeldRefusalLimit && _linkUpAtRoundStart && _state == SourceStateRacing && !_stopping) {
            [self restartRound:[NSString stringWithFormat:@"%lu consecutive refusals on a link that was already up, macOS holds the signaling channel",
                                (unsigned long)_refusalStreak]];
        }
        return;
    }
    if ((_state != SourceStateRacing && _state != SourceStateConnecting) || _stopping ||
        (_passiveRound && _state == SourceStateConnecting && [self shouldUsePassiveSystemFirst])) {
        // A success arriving after we already won (or from an in-flight standby request after passive system-first was turned on):
        // close only this session's own channel, leaving the grabbed one alone
        if (fd >= 0) close(fd);
        [session closeChannel:_uuid psm:kAVDTPPSM];
        BBLog(@"%@: late success (CID 0x%04X) closed", session.label, cid);
        return;
    }
    _signalSession = session;
    _retryingAfterFakeSignal = NO;
    // Grabbed before the link-up event or polling reported it: count from now
    if (!_linkTicks) _linkTicks = mach_absolute_time();
    [self noteTakeover];
    _signal = [[L2CAPSocket alloc] initWithFD:fd outMTU:mtu];
    BBLog(@"Grabbed the signaling channel: %@, request #%lu (earlier refusals %@), CID 0x%04X, outgoing MTU %u, %@", session.label, (unsigned long)_attempts,
        _refusals.count ? _refusals : @"none", cid, mtu, [_signal describeType]);
    __weak typeof(self) weakSelf = self;
    _signal.packetHandler = ^(NSData *packet) { [weakSelf signalReceived:packet]; };
    _signal.closedHandler = ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (strongSelf->_commandPhase) {
            // Headphones that take a setting by restarting their audio connections (reported for HUAWEI FreeBuds Pro 4 by
            // OpenFreebuds): connect again and read the codecs then
            [strongSelf reconnectAfterCommands:@"the signaling channel was closed after the connect commands"];
            return;
        }
        if (strongSelf->_state == SourceStateSignalReady && strongSelf->_endpoints.count == 0) {
            [strongSelf abandonSignal:@"channel closed before DISCOVER"];
            return;
        }
        strongSelf->_endedByPeer = YES;
        [strongSelf stopWithReason:@"Signaling channel closed by the peer or macOS" exitCode:5];
    };
    _state = SourceStateSignalReady;
    [self discover];
    // A connection grabbed while colliding with macOS opening its media channel is taken by the headphones as the system's
    // media channel (observed: closed shortly after); if DISCOVER gets no answer, give it up and keep grabbing
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        // Not while the codecs are read a second time after connect commands: that channel has already answered once
        if (strongSelf && !strongSelf->_stopping && strongSelf->_state == SourceStateSignalReady && strongSelf->_endpoints.count == 0 &&
            strongSelf->_signalSession == session && !strongSelf->_commandPhase) {
            [strongSelf abandonSignal:@"no response to DISCOVER within 1.5 s"];
        }
    });
}

- (void)abandonSignal:(NSString *)reason {
    if (_stopping) return;
    _signal.closedHandler = nil;
    [_signal close];
    _signal = nil;
    [_signalSession closeChannel:_uuid psm:kAVDTPPSM];
    _signalSession = nil;
    _pendingReply = nil;
    _signalBuffer.length = 0;
    _fragment = nil;
    _fragmentRemaining = 0;
    NSUInteger maxRetries = _inPlace ? kInPlaceSignalRetries : 1;
    BOOL canRetryOnLink = _inPlace || ![_audioGuard systemHasHeadphonesMusicOutput];
    if (canRetryOnLink && _inPlaceRetries < maxRetries && [_raceSessions[0] linkStateForAddress:_address] == 2) {
        _inPlaceRetries++;
        BBLog(@"Gave up a fake signaling channel (%@), requesting another on the same link (%lu/%lu)", reason,
            (unsigned long)_inPlaceRetries, (unsigned long)maxRetries);
        _state = SourceStateRacing;
        _refusalStreak = 0;
        _roundDeadline = mach_absolute_time() + BBSecondsToTicks(kRoundTimeout);
        _retryingAfterFakeSignal = YES;
        return;
    }
    // A fake signaling channel usually means the system's stream is already up; grabbing more would only get 454, so go
    // straight to the next round
    [self restartRound:[NSString stringWithFormat:@"grabbed a fake signaling channel, %@", reason]];
}

#pragma mark Pairing

- (void)pair {
    BBLog(@"Device is not paired with this Mac, pairing from this tool (the headphones must be in pairing mode)");
    _pairing = [IOBluetoothDevicePair pairWithDevice:_device];
    _pairing.delegate = self;
    IOReturn result = [_pairing start];
    BBLog(@"Pairing started: IOReturn 0x%08X", result);
    if (result != kIOReturnSuccess) [self stopWithReason:@"Cannot start pairing" exitCode:2];
}

- (void)devicePairingUserConfirmationRequest:(id)sender numericValue:(BluetoothNumericValue)numericValue {
    if (!isatty(STDIN_FILENO)) {
        BBLog(@"Pairing: refusing automatic confirmation of code %06u (non-interactive session); pair the headphones in macOS System Settings > Bluetooth", numericValue);
        [sender replyUserConfirmation:NO];
        return;
    }
    fprintf(stderr, "Bluetooth pairing confirmation code %06u — accept? [y/N]: ", numericValue);
    fflush(stderr);
    char line[32] = {0};
    BOOL accepted = NO;
    if (fgets(line, sizeof(line), stdin)) {
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        size_t len = strcspn(p, " \t\r\n");
        p[len] = '\0';
        accepted = (strcasecmp(p, "y") == 0 || strcasecmp(p, "yes") == 0);
    }
    BBLog(@"Pairing: confirmation code %06u %@", numericValue, accepted ? @"accepted by user" : @"rejected by user");
    [sender replyUserConfirmation:accepted];
}

- (void)devicePairingPINCodeRequest:(id)sender {
    if (!isatty(STDIN_FILENO)) {
        BBLog(@"Pairing: refusing hardcoded PIN in non-interactive session; pair the headphones in macOS System Settings > Bluetooth");
        [(IOBluetoothDevicePair *)sender stop];
        return;
    }
    fprintf(stderr, "Bluetooth device requested a PIN (1-16 ASCII characters, empty to cancel): ");
    fflush(stderr);
    char line[64] = {0};
    if (!fgets(line, sizeof(line), stdin)) {
        [(IOBluetoothDevicePair *)sender stop];
        return;
    }
    size_t len = strcspn(line, "\r\n");
    BOOL valid = len >= 1 && len <= 16;
    for (size_t i = 0; i < len && valid; i++) {
        unsigned char c = (unsigned char)line[i];
        if (c < 0x20 || c > 0x7E) valid = NO;
    }
    if (!valid) {
        BBLog(@"Pairing: cancelled or invalid PIN entered");
        [(IOBluetoothDevicePair *)sender stop];
        return;
    }
    BluetoothPINCode pin;
    memset(&pin, 0, sizeof(pin));
    memcpy(pin.data, line, len);
    [sender replyPINCode:(ByteCount)len PINCode:&pin];
}

- (void)devicePairingFinished:(id)sender error:(IOReturn)error {
    _pairing = nil;
    BBLog(@"Pairing finished: IOReturn 0x%08X, paired=%d", error, _device.isPaired);
    if (error != kIOReturnSuccess) {
        [self stopWithReason:@"Pairing failed (are the headphones in pairing mode?)" exitCode:2];
        return;
    }
    // Right after pairing the headphones often leave the system's AVDTP connection pending, a good moment to get in first (observed)
    [self connect];
}

#pragma mark Signaling I/O

- (void)write:(NSData *)data {
    if (![_signal send:data]) BBLog(@"Signaling write failed: errno %d", errno);
}

- (void)sendCommand:(uint8_t)signal payload:(const uint8_t *)payload length:(size_t)length reply:(ReplyBlock)reply {
    [self sendCommand:signal payload:payload length:length timeout:kRequestTimeout exitCode:4 reply:reply];
}

- (void)sendCommand:(uint8_t)signal payload:(const uint8_t *)payload length:(size_t)length timeout:(double)timeout exitCode:(int)exitCode reply:(ReplyBlock)reply {
    uint8_t label = _nextLabel;
    _nextLabel = (_nextLabel + 1) & 0x0F;
    NSMutableData *packet = [NSMutableData dataWithLength:2 + length];
    uint8_t *bytes = packet.mutableBytes;
    bytes[0] = (uint8_t)(label << 4 | kPktSingle << 2 | kMsgCommand);
    bytes[1] = signal & 0x3F;
    if (length) memcpy(bytes + 2, payload, length);
    if (_pendingReply && signal != kSigAbort) {
        BBLog(@"Warning: sending %@ while %@ (label %u) still awaits its response; that response will be ignored",
            SignalName(signal), SignalName(_pendingSignal), _pendingLabel);
    }
    _pendingLabel = label;
    _pendingSignal = signal;
    _pendingReply = [reply copy];
    NSUInteger sequence = ++_pendingSequence;
    BBLog(@"→ %@ command  %@", SignalName(signal), BBHex(bytes, packet.length));
    [self write:packet];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_pendingReply && self->_pendingSequence == sequence) {
            self->_pendingReply = nil;
            if (self->_commandPhase) {
                // The headphones may be restarting their audio side to apply what the commands set
                [self reconnectAfterCommands:[NSString stringWithFormat:@"no response to %@ after the connect commands", SignalName(signal)]];
                return;
            }
            [self stopWithReason:[NSString stringWithFormat:@"No response to %@ within %.1f s", SignalName(signal), timeout] exitCode:exitCode];
        }
    });
}

- (void)respond:(uint8_t)signal label:(uint8_t)label messageType:(uint8_t)messageType payload:(const uint8_t *)payload length:(size_t)length {
    NSMutableData *packet = [NSMutableData dataWithLength:2 + length];
    uint8_t *bytes = packet.mutableBytes;
    bytes[0] = (uint8_t)(label << 4 | kPktSingle << 2 | messageType);
    bytes[1] = signal & 0x3F;
    if (length) memcpy(bytes + 2, payload, length);
    BBLog(@"→ %@ %@  %@", SignalName(signal), MessageTypeName(messageType), BBHex(bytes, packet.length));
    [self write:packet];
}

- (void)signalReceived:(NSData *)data {
    [_signalBuffer appendData:data];
    while (_signalBuffer.length > 0) {
        size_t length = AVDTPMessageLength(_signalBuffer.bytes, _signalBuffer.length);
        if (length == 0 || length > _signalBuffer.length) break;
        if (length < _signalBuffer.length) BBLog(@"(one read contains several signals, splitting by format)");
        NSData *packet = [_signalBuffer subdataWithRange:NSMakeRange(0, length)];
        [_signalBuffer replaceBytesInRange:NSMakeRange(0, length) withBytes:NULL length:0];
        [self handlePacket:packet.bytes length:packet.length];
    }
}

- (void)handlePacket:(const uint8_t *)bytes length:(size_t)length {
    if (length < 1) return;
    uint8_t label = bytes[0] >> 4;
    uint8_t packetType = (bytes[0] >> 2) & 0x03;
    uint8_t messageType = bytes[0] & 0x03;
    NSString *loggedHex = BBHex(bytes, MIN(length, kMaxLoggedPacketBytes));
    NSString *trunc = length > kMaxLoggedPacketBytes ? @" …" : @"";
    switch (packetType) {
        case kPktSingle:
            if (length < 2) return;
            BBLog(@"← %@ %@  %@%@", SignalName(bytes[1] & 0x3F), MessageTypeName(messageType), loggedHex, trunc);
            [self handleSignal:bytes[1] & 0x3F label:label messageType:messageType payload:bytes + 2 length:length - 2
                      packet:bytes packetLength:length];
            break;
        case kPktStart: {
            if (length < 3) return;
            uint8_t nosp = bytes[1];
            if (nosp < 2 || length - 3 > kAVDTPMaxFragmentBytes) {
                BBLog(@"← Discarding malformed or oversized AVDTP fragment start (%u fragments, %zu B)", nosp, length);
                _fragment = nil;
                _fragmentRemaining = 0;
                return;
            }
            BBLog(@"← fragment start (%u fragments)  %@%@", nosp, loggedHex, trunc);
            _fragment = [NSMutableData dataWithBytes:bytes + 3 length:length - 3];
            _fragmentSignal = bytes[2] & 0x3F;
            _fragmentLabel = label;
            _fragmentMessageType = messageType;
            _fragmentRemaining = (uint8_t)(nosp - 1);
            break;
        }
        case kPktContinue:
        case kPktEnd:
            if (!_fragment || label != _fragmentLabel || messageType != _fragmentMessageType || _fragmentRemaining == 0 ||
                (packetType == kPktContinue && _fragmentRemaining <= 1) ||
                length - 1 > kAVDTPMaxFragmentBytes - _fragment.length) {
                BBLog(@"← Discarding malformed or oversized AVDTP fragment (%@, %zu B)", packetType == kPktEnd ? @"end" : @"continue", length);
                _fragment = nil;
                _fragmentRemaining = 0;
                return;
            }
            BBLog(@"← fragment %@  %@%@", packetType == kPktEnd ? @"end" : @"continue", loggedHex, trunc);
            [_fragment appendBytes:bytes + 1 length:length - 1];
            _fragmentRemaining--;
            if (packetType == kPktEnd) {
                NSData *whole = _fragment;
                _fragment = nil;
                _fragmentRemaining = 0;
                [self handleSignal:_fragmentSignal label:_fragmentLabel messageType:_fragmentMessageType payload:whole.bytes length:whole.length
                          packet:bytes packetLength:length];
            }
            break;
    }
}

// packet: the bytes as received, for the log (the last fragment of a fragmented signal)
- (void)handleSignal:(uint8_t)signal label:(uint8_t)label messageType:(uint8_t)messageType payload:(const uint8_t *)payload length:(size_t)length
              packet:(const uint8_t *)packet packetLength:(size_t)packetLength {
    AVDTPSignalKind kind = AVDTPClassifySignal(messageType, label, signal, _pendingReply != nil, _pendingLabel, _pendingSignal);
    switch (kind) {
        case AVDTPSignalKindCommand:
            [self handleCommand:signal label:label payload:payload length:length];
            return;
        case AVDTPSignalKindUnmatchedResponse:
            BBLog(@"  Ignoring unmatched response (label %u)", label);
            return;
        case AVDTPSignalKindMalformedGetAllCapabilitiesReject:
            // Not answered: the reply below sends GET_CAPABILITIES instead, and what the peer still sends for this label is ignored
            BBLog(@"  Malformed reject of GET_ALL_CAPABILITIES (0x0C): %@ (label %u, message type %u %@, signal ID 0x00), falling back to GET_CAPABILITIES (0x02)",
                BBHex(packet, packetLength), label, messageType, MessageTypeName(messageType));
            messageType = kMsgReject;
            break;
        case AVDTPSignalKindReject:
        case AVDTPSignalKindGeneralReject:
            BBLog(@"  %@ got %@, error info: %@", SignalName(_pendingSignal), MessageTypeName(messageType), length ? BBHex(payload, length) : @"none");
            break;
        case AVDTPSignalKindAccept:
            break;
    }
    ReplyBlock reply = _pendingReply;
    _pendingReply = nil;
    reply(messageType, payload, length);
}

#pragma mark Answering the headphones as ACP

// How far our own setup is, for the log when the headphones start theirs
- (NSString *)setupStage {
    NSString *stage;
    if (_state >= SourceStateStreaming) stage = @"streaming";
    else if (_state >= SourceStateMediaReady) stage = @"media channel open";
    else if (_state >= SourceStateOpeningMedia) stage = @"opening the media channel";
    else if (_state >= SourceStateConfigured) stage = @"configured";
    else if (_remoteCodecs) stage = @"capabilities known, not configured";
    else if (_endpoints.count) stage = @"querying capabilities";
    else stage = @"discovering endpoints";
    if (!_pendingReply) return stage;
    return [stage stringByAppendingFormat:@", awaiting the response to %@ (label %u)", SignalName(_pendingSignal), _pendingLabel];
}

- (void)handleCommand:(uint8_t)signal label:(uint8_t)label payload:(const uint8_t *)payload length:(size_t)length {
    uint8_t seid = length ? payload[0] >> 2 : 0;
    switch (signal) {
        case kSigDiscover: {
            BBLog(@"  Headphones sent DISCOVER; our stage: %@", [self setupStage]);
            uint8_t sep[2] = {
                (uint8_t)(kLocalSeid << 2 | (_state >= SourceStateConfigured) << 1),
                (uint8_t)(kMediaAudio << 4 | kSepSource << 3),
            };
            [self respond:signal label:label messageType:kMsgAccept payload:sep length:sizeof(sep)];
            break;
        }
        case kSigGetCapabilities:
        case kSigGetAllCapabilities: {
            if (seid != kLocalSeid) {
                uint8_t error = kErrBadAcpSeid;
                [self respond:signal label:label messageType:kMsgReject payload:&error length:1];
                break;
            }
            [self respondElement:_configuration.element ?: [self defaultCapability] signal:signal label:label];
            break;
        }
        case kSigGetConfiguration: {
            if (_state < SourceStateConfigured || seid != kLocalSeid || !_configuration) {
                uint8_t error = kErrBadState;
                [self respond:signal label:label messageType:kMsgReject payload:&error length:1];
                break;
            }
            [self respondElement:_configuration.element signal:signal label:label];
            break;
        }
        case kSigDelayReport:
            // Delay is big-endian 16-bit in units of 0.1ms: BlueZ avdtp.c struct delay_req and L2054 ntohs(req->delay)
            if (length >= 3) {
                _headsetDelayMs = (payload[1] << 8 | payload[2]) / 10.0;
                BBLog(@"  Headphones report playback delay %.1f ms", _headsetDelayMs);
            }
            [self respond:signal label:label messageType:kMsgAccept payload:NULL length:0];
            break;
        case kSigStart:
        case kSigSuspend: {
            // START and SUSPEND rejects carry the first failing SEID and the error code (AVDTP 1.3 §8.12.3, §8.15.3)
            BOOL start = signal == kSigStart;
            if (length < 1 || seid != kLocalSeid) {
                uint8_t reject[2] = { (uint8_t)(seid << 2), kErrBadAcpSeid };
                [self respond:signal label:label messageType:kMsgReject payload:reject length:sizeof(reject)];
                break;
            }
            if (_state != (start ? SourceStateMediaReady : SourceStateStreaming)) {
                uint8_t reject[2] = { (uint8_t)(kLocalSeid << 2), kErrBadState };
                [self respond:signal label:label messageType:kMsgReject payload:reject length:sizeof(reject)];
                break;
            }
            [self respond:signal label:label messageType:kMsgAccept payload:NULL length:0];
            if (start) {
                [self beginStreaming];
                break;
            }
            [_streamer pause];
            _state = SourceStateMediaReady;
            _remoteSuspended = YES;
            _remoteSuspendSawSilence = !_systemAudio || _systemAudio.secondsSinceSound > 1.0;
            _suspendedTicks = mach_absolute_time();
            [self reportStatus:LinkStatusIdle];
            BBLog(@"Headphones suspended the stream (SUSPEND); waiting for START or new playback");
            [self runTrigger:HeadsetCommandTriggerStreamPause];
            break;
        }
        case kSigClose:
            if (length < 1 || seid != kLocalSeid || _state < SourceStateConfigured) {
                uint8_t error = (length < 1 || seid != kLocalSeid) ? kErrBadAcpSeid : kErrBadState;
                [self respond:signal label:label messageType:kMsgReject payload:&error length:1];
                break;
            }
            [self respond:signal label:label messageType:kMsgAccept payload:NULL length:0];
            _endedByPeer = YES;
            [self stopWithReason:[NSString stringWithFormat:@"Headphones sent %@", SignalName(signal)] exitCode:SourceExitHeadsetBusy];
            break;
        case kSigAbort:
            // ABORT has no reject (AVDTP 1.3 §8.16): one for another SEID is ignored
            if (length < 1 || seid != kLocalSeid) {
                BBLog(@"  Ignoring ABORT for SEID %u (ours is %u)", seid, kLocalSeid);
                break;
            }
            [self respond:signal label:label messageType:kMsgAccept payload:NULL length:0];
            if (_pendingReply && _pendingSignal == kSigAbort) {
                // We are sending ABORT to reconfigure and the headphones' ABORT crossed it (2026-10-15 05:29:07 Bathys, after
                // the media channel was refused): the stream is aborted, carry on without waiting for the reply to ours (the
                // headphones may never send it); a late reply will not match the label and is ignored
                BBLog(@"The headphones' ABORT crossed ours, stream aborted, reconfiguring as usual");
                ReplyBlock reply = _pendingReply;
                _pendingReply = nil;
                reply(kMsgAccept, NULL, 0);
                break;
            }
            _endedByPeer = YES;
            [self stopWithReason:[NSString stringWithFormat:@"Headphones sent %@", SignalName(signal)] exitCode:SourceExitHeadsetBusy];
            break;
        case kSigSetConfiguration:
        case kSigReconfigure: {
            // We always configure the headphones as INT and do not accept configuration the other way; reject format is
            // [service category, error code]
            BBLog(@"  Refusing the headphones' %@ with BAD_STATE (0x31); our stage: %@", SignalName(signal), [self setupStage]);
            uint8_t reject[2] = { kCatMediaCodec, kErrBadState };
            [self respond:signal label:label messageType:kMsgReject payload:reject length:sizeof(reject)];
            break;
        }
        case kSigOpen: {
            // OPEN is mandatory for an ACP, but our stream is only ever configured (and opened) by us as INT, so a peer's
            // OPEN is never valid in the current state
            uint8_t error = (length < 1 || seid != kLocalSeid) ? kErrBadAcpSeid : kErrBadState;
            [self respond:signal label:label messageType:kMsgReject payload:&error length:1];
            break;
        }
        case kSigSecurityControl: {
            uint8_t error = kErrNotSupportedCommand;
            [self respond:signal label:label messageType:kMsgReject payload:&error length:1];
            break;
        }
        default:
            [self respond:signal label:label messageType:kMsgGeneralReject payload:NULL length:0];
            break;
    }
}

// Before configuration, our SEP's capability is answered with the mandatory SBC set: 44.1k/48k, all channel modes, block
// lengths, subbands, allocation methods, bitpool 2–53 (A2DP spec 4.3.2)
- (NSData *)defaultCapability {
    uint8_t sbc[] = { kMediaAudio << 4, kCodecSBC, 0x3F, 0xFF, 2, 53 };
    return [NSData dataWithBytes:sbc length:sizeof(sbc)];
}

// Delay Reporting: GET_ALL_CAPABILITIES lists it (AVDTP 1.3 §8.8), GET_CAPABILITIES must not (§8.7, the category postdates
// it), GET_CONFIGURATION only when the stream was configured with it
- (void)respondElement:(NSData *)element signal:(uint8_t)signal label:(uint8_t)label {
    NSMutableData *reply = [NSMutableData data];
    uint8_t head[] = { kCatMediaTransport, 0, kCatMediaCodec, (uint8_t)element.length };
    [reply appendBytes:head length:sizeof(head)];
    [reply appendData:element];
    if (signal == kSigGetAllCapabilities || (signal == kSigGetConfiguration && _configuredDelayReporting)) {
        uint8_t delay[] = { kCatDelayReporting, 0 };
        [reply appendBytes:delay length:sizeof(delay)];
    }
    [self respond:signal label:label messageType:kMsgAccept payload:reply.bytes length:reply.length];
}

#pragma mark Querying capabilities as INT

- (void)discover {
    [self sendCommand:kSigDiscover payload:NULL length:0 reply:^(uint8_t messageType, const uint8_t *payload, size_t length) {
        if (messageType != kMsgAccept) {
            [self stopWithReason:@"DISCOVER rejected" exitCode:3];
            return;
        }
        BOOL seen[64] = {0};
        NSUInteger ignored = 0;
        for (size_t i = 0; i + 1 < length; i += 2) {
            uint8_t seid = payload[i] >> 2;
            if (seid == 0 || seid >= 63 || seen[seid] || self->_endpoints.count >= kAVDTPMaxEndpoints) {
                ignored++;
                continue;
            }
            seen[seid] = YES;
            SinkEndpoint *endpoint = [SinkEndpoint new];
            endpoint.seid = seid;
            endpoint.inUse = (payload[i] >> 1) & 1;
            endpoint.mediaType = payload[i + 1] >> 4;
            endpoint.sepType = (payload[i + 1] >> 3) & 1;
            [self->_endpoints addObject:endpoint];
            BBLog(@"  Endpoint SEID %u: %@ %@%@", endpoint.seid,
                endpoint.mediaType == kMediaAudio ? @"audio" : [NSString stringWithFormat:@"media type %u", endpoint.mediaType],
                endpoint.sepType == kSepSink ? @"Sink" : @"Source", endpoint.inUse ? @", in use" : @"");
        }
        if (ignored > 0) BBLog(@"  Ignored %lu invalid, duplicate, or excess DISCOVER endpoint(s)", (unsigned long)ignored);
        [self chooseCapabilityCommand];
        [self queryCapabilitiesAtIndex:0];
    }];
}

// GET_ALL_CAPABILITIES came with AVDTP 1.3, and older headphones may not refuse it properly (Ruark MR1, GitHub issue #19): when
// the cached SDP record names an older version, do not send it at all
- (void)chooseCapabilityCommand {
    uint16_t version = AVDTPCachedSinkVersion(_device);
    _useGetAllCapabilities = !AVDTPVersionPrefersGetCapabilities(version);
    NSString *command = _useGetAllCapabilities ? @"GET_ALL_CAPABILITIES (0x0C)" : @"GET_CAPABILITIES (0x02)";
    if (version) BBLog(@"AVDTP version in the cached Audio Sink (0x110B) SDP record: 0x%04X, using %@", version, command);
    else BBLog(@"AVDTP version in the cached Audio Sink (0x110B) SDP record: not cached, defaulting to %@", command);
}

- (void)queryCapabilitiesAtIndex:(NSUInteger)index {
    while (index < _endpoints.count) {
        SinkEndpoint *candidate = _endpoints[index];
        if (candidate.mediaType == kMediaAudio && candidate.sepType == kSepSink) break;
        index++;
    }
    if (index >= _endpoints.count) {
        [self capabilitiesDone];
        return;
    }
    SinkEndpoint *endpoint = _endpoints[index];
    uint8_t request = (uint8_t)(endpoint.seid << 2);
    uint8_t signal = _useGetAllCapabilities ? kSigGetAllCapabilities : kSigGetCapabilities;
    [self sendCommand:signal payload:&request length:1 reply:^(uint8_t messageType, const uint8_t *payload, size_t length) {
        if (messageType != kMsgAccept) {
            if (self->_useGetAllCapabilities) {
                // The peer may only support AVDTP 1.2 or earlier; fall back to GET_CAPABILITIES and retry
                self->_useGetAllCapabilities = NO;
                [self queryCapabilitiesAtIndex:index];
            } else {
                [self queryCapabilitiesAtIndex:index + 1];
            }
            return;
        }
        BBLog(@"  SEID %u raw capabilities (%zu B): %@%@", endpoint.seid, length, BBHex(payload, MIN(length, kMaxLoggedPacketBytes)),
              length > kMaxLoggedPacketBytes ? @" …" : @"");
        [self parseCapabilities:payload length:length endpoint:endpoint];
        [self queryCapabilitiesAtIndex:index + 1];
    }];
}

- (void)parseCapabilities:(const uint8_t *)payload length:(size_t)length endpoint:(SinkEndpoint *)endpoint {
    size_t offset = 0;
    while (offset + 2 <= length) {
        uint8_t category = payload[offset];
        uint8_t size = payload[offset + 1];
        const uint8_t *data = payload + offset + 2;
        if (offset + 2 + size > length) break;
        if (category == kCatMediaCodec && size >= 2) {
            endpoint.codecElement = [NSData dataWithBytes:data length:size];
            BBLog(@"  SEID %u codec: %@", endpoint.seid, [A2DPCodec describeElement:endpoint.codecElement]);
        } else if (category == kCatDelayReporting) {
            endpoint.delayReporting = YES;
        } else if (category == kCatContentProtection && size >= 2) {
            BBLog(@"  SEID %u content protection type 0x%04X", endpoint.seid, A2DPReadLE16(data));
        }
        offset += 2 + size;
    }
}

- (void)capabilitiesDone {
    NSMutableArray<RemoteCodec *> *codecs = [NSMutableArray array];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (SinkEndpoint *endpoint in _endpoints) {
        if (!endpoint.codecElement) continue;
        // One endpoint may be recognized by several of our codecs (a shared SEID), and one codec may have several endpoints
        // (the XM4 keeps two sets per codec for multipoint); report each codec once, from an endpoint with sample rates we
        // can stream when there is one; endpoint selection tries endpoints one by one separately
        for (RemoteCodec *codec in [A2DPCodec remoteCodecsForElement:endpoint.codecElement]) {
            NSUInteger index = [names indexOfObject:codec.name];
            if (index == NSNotFound) {
                [codecs addObject:codec];
                [names addObject:codec.name];
            } else if (codecs[index].sampleRates.count == 0 && codec.sampleRates.count > 0) {
                codecs[index] = codec;
            }
        }
    }
    _remoteCodecs = codecs;
    BBLog(@"Result: the headphones declare %@", names.count ? [names componentsJoinedByString:@", "] : @"(no audio Sink endpoint)");
    if (_connectCommands.count && !_commandsDone) {
        [self runConnectCommands];
        return;
    }
    if (_commandsDone && !_connectSettled) {
        [self connectCommandsSettled];
        return;
    }
    _commandPhase = NO;
    [self capabilitiesReady];
}

- (void)capabilitiesReady {
    NSArray<RemoteCodec *> *codecs = _remoteCodecs;
    if (_mode == SourceModeProbe) {
        [self stopWithReason:@"Probe complete" exitCode:0];
        return;
    }
    if (_capabilitiesHandler && !_capabilitiesHandler(codecs)) {
        _handToSystem = YES;
        [self stopWithReason:@"None of the headphones' codecs beats the system's, handing the connection back to macOS" exitCode:SourceExitHandedToSystem];
        return;
    }
    [self configureAfterLinkSettles];
}

// Right after the link comes up, hold off configuring until bluetoothd's round of connection attempts has passed
// (kConfigureAfterLinkSeconds); keep grabbing the AVRCP channel meanwhile
- (void)configureAfterLinkSettles {
    double remaining = _linkTicks ? kConfigureAfterLinkSeconds - BBTicksToSeconds(mach_absolute_time() - _linkTicks) : 0;
    if (remaining <= 0) {
        [self configure];
        return;
    }
    BBLog(@"Link just came up, waiting %.0f ms for the system's round of connection attempts to pass before configuring%@", remaining * 1000, _avrcp ? @"" : @" (still connecting the AVRCP channel meanwhile)");
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(remaining * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (strongSelf && !strongSelf->_stopping && strongSelf->_state == SourceStateSignalReady) [strongSelf configure];
    });
}

#pragma mark Connect commands

// How long the commands wait for an HFP channel request of ours that is still unanswered (one RFCOMM request at a time)
static const double kCommandQuietWaitSeconds = 1.5;
// Time allowed for the commands as a whole, on top of the waits they ask for: opening the channels (HeadsetCommandRunner gives
// each up after 4 s) and a command session that lost bluetoothd and will never run them
static const double kCommandBudgetSeconds = 10;

// What is known about this connection, for the commands' conditions
- (HeadsetState *)commandState {
    HeadsetState *state = [HeadsetState new];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (RemoteCodec *codec in _remoteCodecs) [names addObject:codec.name];
    state.offeredCodecs = names;
    state.codecInUse = _state >= SourceStateConfigured ? _codec.displayName : nil;
    state.throughBlueBloom = YES;
    return state;
}

// Outcomes, with the runner's reports where they say the same; where the outcome was decided afterwards (a success condition
// checked once the codecs were read again) the report says so
- (void)reportOutcomes:(NSDictionary<NSString *, NSNumber *> *)outcomes reports:(nullable NSDictionary<NSString *, HeadsetCommandReport *> *)reports {
    for (NSString *identifier in outcomes) {
        HeadsetCommandOutcome outcome = (HeadsetCommandOutcome)outcomes[identifier].integerValue;
        if (_commandOutcomeHandler) _commandOutcomeHandler(identifier, outcome);
        if (!_commandReportHandler) continue;
        HeadsetCommandReport *report = reports[identifier];
        if (!report || report.outcome != outcome) {
            HeadsetFailureKind failure = HeadsetFailureNone;
            if (outcome == HeadsetCommandOutcomeFailed) failure = report.failure != HeadsetFailureNone ? report.failure : HeadsetFailureSuccessNotMet;
            report = [HeadsetCommandReport reportWithOutcome:outcome failure:failure detail:report.detail sent:report.sent reply:report.reply attempts:report.attempts];
        }
        _commandReportHandler(identifier, report);
    }
}

// The plan's commands for linkReady (and reconnected, on a reconnection), then the controls are told
- (void)linkReady {
    [self runTrigger:HeadsetCommandTriggerLinkReady];
    if (_reconnection) [self runTrigger:HeadsetCommandTriggerReconnected];
    if (_linkReadyHandler) _linkReadyHandler();
}

// The first codec query proved the signaling channel real (a fake one never answers DISCOVER, see abandonSignal) and shows in the
// log what the headphones offered before the commands
- (void)runConnectCommands {
    _commandsDone = YES;
    _commandPhase = YES;
    [self runConnectCommandsNow:_connectCommands];
}

- (void)runConnectCommandsNow:(NSArray<HeadsetCommand *> *)commands {
    _connectRun = commands;
    BBLog(@"Running %lu headset command(s) before settling on a codec", (unsigned long)commands.count);
    // What the headphones list, for the log: looked up without holding up the main queue
    [_raceSessions[0] lookupRecordForAddress:_address completion:^(ClassicDeviceRecord *record) {
        BBLog(@"The headphones' RFCOMM services: %@", record ? record.rfcommServicesDescription : @"(bluetoothd did not say)");
    }];
    HeadsetCommandRunner *runner = [[HeadsetCommandRunner alloc] initWithLink:_commandLink commands:commands];
    // Whether a command did what it promises shows only once the codecs have been read again (connectCommandsSettled)
    runner.leavesSuccessToOwner = YES;
    __weak typeof(self) weakSelf = self;
    runner.stateProvider = ^HeadsetState *{ return [weakSelf commandState] ?: [HeadsetState new]; };
    _commandRunner = runner;
    [self startConnectCommandsWhenQuiet:mach_absolute_time()];
}

- (void)startConnectCommandsWhenQuiet:(uint64_t)since {
    if (_stopping || !_commandPhase || !_commandRunner) return;
    __weak typeof(self) weakSelf = self;
    if (_handsfreeSession.rfcommInFlight && BBTicksToSeconds(mach_absolute_time() - since) < kCommandQuietWaitSeconds) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [weakSelf startConnectCommandsWhenQuiet:since]; });
        return;
    }
    HeadsetCommandRunner *runner = _commandRunner;
    double budget = kCommandBudgetSeconds;
    for (HeadsetCommand *command in _connectRun) budget += command.longestSeconds + command.delay;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(budget * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_commandRunner != runner) return;
        BBLog(@"Headset commands not finished after %.0f s, going on without the rest", budget);
        NSUInteger sent = runner.sent;
        [strongSelf->_connectOutcomes addEntriesFromDictionary:runner.outcomes];
        [strongSelf->_connectReports addEntriesFromDictionary:runner.reports];
        [runner cancel];
        [strongSelf connectCommandsFinished:sent];
    });
    [runner runWithCompletion:^(NSUInteger sent) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_commandRunner != runner) return;
        [strongSelf->_connectOutcomes addEntriesFromDictionary:runner.outcomes];
        [strongSelf->_connectReports addEntriesFromDictionary:runner.reports];
        [strongSelf connectCommandsFinished:sent];
    }];
}

- (void)connectCommandsFinished:(NSUInteger)sent {
    _commandRunner = nil;
    if (_stopping || !_commandPhase) return;
    // Commands asked for meanwhile go next; with a reconnect ahead they are dropped there (reconnectAfterCommands)
    dispatch_async(dispatch_get_main_queue(), ^{ [self sendQueuedCommandsWhenQuiet:mach_absolute_time()]; });
    if (!sent) {
        BBLog(@"No headset command was sent, going on with the codecs found");
        [self connectCommandsSettled];
        return;
    }
    _connectCommandsSentTicks = mach_absolute_time();
    // What the commands that ran ask for: a reconnect if any does, else a new codec query if any does
    BOOL reconnect = NO, reread = NO;
    for (HeadsetCommand *command in _connectRun) {
        NSNumber *outcome = _connectOutcomes[command.identifier];
        if (outcome && outcome.integerValue == HeadsetCommandOutcomeNotRun) continue;
        if (command.afterwards == HeadsetCommandAfterwardsReconnect) reconnect = YES;
        else if (command.afterwards == HeadsetCommandAfterwardsRereadCodecs) reread = YES;
    }
    if (reconnect && !_reconnectedForCommands) {
        [self reconnectAfterCommands:@"as the commands ask"];
        return;
    }
    if (!reread) {
        [self connectCommandsSettled];
        return;
    }
    if (!_signal || _state != SourceStateSignalReady) return;
    BBLog(@"Headset commands sent (%lu), reading the headphones' codecs again", (unsigned long)sent);
    [_endpoints removeAllObjects];
    [self discover];
}

// The codecs are known as they are after the commands: check what the commands promised, run again those that may be, and
// go on connecting whatever came of them (commands never stand in the way of a connection)
- (void)connectCommandsSettled {
    if (_stopping || _connectSettled) return;
    HeadsetState *state = [self commandState];
    NSMutableArray<HeadsetCommand *> *again = [NSMutableArray array];
    double interval = 0;
    for (HeadsetCommand *command in _connectRun) {
        NSString *identifier = command.identifier;
        NSNumber *outcome = _connectOutcomes[identifier];
        if (!outcome || !command.success) continue;
        if (outcome.integerValue == HeadsetCommandOutcomeNotRun || outcome.integerValue == HeadsetCommandOutcomeFailed) continue;
        if ([command.success holdsIn:state]) {
            _connectOutcomes[identifier] = @(HeadsetCommandOutcomeOK);
            continue;
        }
        NSUInteger tries = _connectTries[identifier].unsignedIntegerValue;
        // Not after a reconnect: running it again would ask for another one
        if (tries < MIN(command.retries, HeadsetCommandMaxRetries) && command.afterwards == HeadsetCommandAfterwardsRereadCodecs &&
            !_reconnectedForCommands && _commandPhase && _signal && _state == SourceStateSignalReady) {
            _connectTries[identifier] = @(tries + 1);
            [again addObject:command];
            // Its backoff and ±20 % jitter, as the runner waits between the runs of a command
            double delay = [command retryDelayBefore:tries + 1 jitter:(double)arc4random_uniform(2001) / 1000.0 - 1];
            interval = MAX(interval, delay);
            BBLog(@"Headset command \"%@\": its success condition %@ does not hold yet, trying again in %.2f s (retry %lu of %lu)", command.name,
                command.success.summary, delay, (unsigned long)tries + 1, (unsigned long)command.retries);
        } else {
            _connectOutcomes[identifier] = @(HeadsetCommandOutcomeFailed);
            BBLog(@"Headset command \"%@\": failed, its success condition %@ does not hold", command.name, command.success.summary);
        }
    }
    if (again.count) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(interval * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf || strongSelf->_stopping || !strongSelf->_commandPhase || strongSelf->_commandRunner) return;
            [strongSelf runConnectCommandsNow:again];
        });
        return;
    }
    _connectSettled = YES;
    _commandPhase = NO;
    [self reportOutcomes:_connectOutcomes reports:_connectReports];
    [self capabilitiesReady];
}

// The plan's commands for a moment other than connecting: queued behind whatever is under way, nothing waits for them
- (void)runTrigger:(HeadsetCommandTrigger)trigger {
    NSArray<HeadsetCommand *> *commands = [_commandPlan commandsForTrigger:trigger];
    if (commands.count && _automaticCommandFilter) commands = _automaticCommandFilter(commands);
    if (!commands.count || _stopping) return;
    BBLog(@"%@: running %lu headset command(s)", [HeadsetCommand nameOfTrigger:trigger], (unsigned long)commands.count);
    [self sendCommands:commands automatic:YES reportCompletion:nil];
}

- (void)sendAutomaticCommands:(NSArray<HeadsetCommand *> *)commands completion:(void (^)(NSDictionary<NSString *, NSNumber *> *))completion {
    [self sendCommands:commands automatic:YES reportCompletion:completion ? ^(NSDictionary<NSString *, HeadsetCommandReport *> *reports) {
        completion([HeadsetCommandReport outcomesOf:reports]);
    } : nil];
}

- (BOOL)ranWhileConnecting:(HeadsetCommand *)command {
    for (HeadsetCommand *ran in _connectCommands) {
        NSNumber *outcome = _connectOutcomes[ran.identifier];
        if (!outcome || outcome.integerValue == HeadsetCommandOutcomeNotRun || outcome.integerValue == HeadsetCommandOutcomeFailed) continue;
        if ([ran sameActionAs:command]) return YES;
    }
    return NO;
}

- (BOOL)canSendCommands {
    return _commandSession && !_stopping && _state >= SourceStateSignalReady;
}

- (BOOL)isStopping {
    return _stopping;
}

// Every command of a batch as "not run", and why: what its completion gets when nothing concluded
static NSMutableDictionary<NSString *, HeadsetCommandReport *> *NotRunReports(NSArray<HeadsetCommand *> *commands, HeadsetFailureKind why) {
    NSMutableDictionary<NSString *, HeadsetCommandReport *> *reports = [NSMutableDictionary dictionary];
    for (HeadsetCommand *command in commands) {
        if (command.identifier.length) {
            reports[command.identifier] = [HeadsetCommandReport reportWithOutcome:HeadsetCommandOutcomeNotRun failure:why detail:nil sent:nil reply:nil attempts:0];
        }
    }
    return reports;
}

- (void)sendCommands:(NSArray<HeadsetCommand *> *)commands completion:(void (^)(NSDictionary<NSString *, NSNumber *> *))completion {
    [self sendCommands:commands reportCompletion:completion ? ^(NSDictionary<NSString *, HeadsetCommandReport *> *reports) {
        completion([HeadsetCommandReport outcomesOf:reports]);
    } : nil];
}

- (void)sendCommands:(NSArray<HeadsetCommand *> *)commands reportCompletion:(void (^)(NSDictionary<NSString *, HeadsetCommandReport *> *))completion {
    [self sendCommands:commands automatic:NO reportCompletion:completion];
}

// automatic: the session runs them of its own accord (its moments, the plan's commands for leaving), and reports them through
// its handlers; otherwise the caller hears of them in completion only (a button, a control, Test Now, the app's moments), so
// nothing is reported twice
- (void)sendCommands:(NSArray<HeadsetCommand *> *)commands automatic:(BOOL)automatic
    reportCompletion:(void (^)(NSDictionary<NSString *, HeadsetCommandReport *> *))completion {
    if (!commands.count || !self.canSendCommands) {
        if (commands.count) BBLog(@"Headset commands not sent: the headphones are not connected");
        NSDictionary *reports = NotRunReports(commands, HeadsetFailureNotConnected);
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(reports); });
        return;
    }
    [_queuedCommands addObject:@[[[NSArray alloc] initWithArray:commands copyItems:YES], completion ? [completion copy] : NSNull.null, @(automatic)]];
    [self sendQueuedCommandsWhenQuiet:mach_absolute_time()];
}

// One batch at a time, after the connect commands and any HFP channel request of ours that is still unanswered
- (void)sendQueuedCommandsWhenQuiet:(uint64_t)since {
    if (_stopping || _commandRunner || !_queuedCommands.count) return;
    __weak typeof(self) weakSelf = self;
    if (_handsfreeSession.rfcommInFlight && BBTicksToSeconds(mach_absolute_time() - since) < kCommandQuietWaitSeconds) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [weakSelf sendQueuedCommandsWhenQuiet:since]; });
        return;
    }
    NSArray *batch = _queuedCommands[0];
    [_queuedCommands removeObjectAtIndex:0];
    NSArray<HeadsetCommand *> *commands = batch[0];
    void (^completion)(NSDictionary<NSString *, HeadsetCommandReport *> *) = batch[1] == NSNull.null ? nil : batch[1];
    BOOL automatic = [batch[2] boolValue];
    HeadsetCommandRunner *runner = [[HeadsetCommandRunner alloc] initWithLink:_commandLink commands:commands];
    runner.stateProvider = ^HeadsetState *{ return [weakSelf commandState] ?: [HeadsetState new]; };
    _commandRunner = runner;
    __block BOOL finished = NO;
    __block HeadsetFailureKind notRun = HeadsetFailureNotConnected;
    void (^finish)(BOOL) = ^(BOOL drainQueue) {
        if (finished) return;
        finished = YES;
        NSMutableDictionary<NSString *, HeadsetCommandReport *> *reports = NotRunReports(commands, notRun);
        [reports addEntriesFromDictionary:runner.reports];
        [runner cancel];
        typeof(self) strongSelf = weakSelf;
        if (strongSelf && strongSelf->_commandRunner == runner) {
            strongSelf->_commandRunner = nil;
            strongSelf->_abortCommandRunner = nil;
        }
        if (automatic) [strongSelf reportOutcomes:[HeadsetCommandReport outcomesOf:reports] reports:reports];
        if (completion) completion(reports);
        if (drainQueue) [strongSelf sendQueuedCommandsWhenQuiet:mach_absolute_time()];
    };
    _abortCommandRunner = ^{ finish(NO); };
    double budget = kCommandBudgetSeconds;
    for (HeadsetCommand *command in commands) budget += command.longestSeconds + command.delay;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(budget * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (finished) return;
        BBLog(@"Headset commands not finished after %.0f s, giving up on the rest", budget);
        notRun = HeadsetFailureBudgetExceeded;
        finish(YES);
    });
    [runner runWithCompletion:^(NSUInteger sent) { finish(YES); }];
}

- (void)closeCommandLink {
    // Stop any queued or in-flight command batch first so a pending retry or async open callback cannot reopen RFCOMM as
    // macOS enters sleep, while settling the active batch's completion cleanly
    [self dropQueuedCommands];
    if (_abortCommandRunner) {
        dispatch_block_t abort = _abortCommandRunner;
        _abortCommandRunner = nil;
        abort();
    } else if (_commandRunner) {
        [_commandRunner cancel];
        _commandRunner = nil;
    }
    if (_commandLink.hasOpenChannel) {
        BBLog(@"Gracefully closing headset command RFCOMM channel");
    }
    [_commandLink closeWithTimeout:kRFCOMMGracefulCloseTimeout completion:nil];
}

// Closes any open headset command RFCOMM channel before disconnecting the baseband link or invalidating XPC sessions.
// Runs block synchronously (0 ms) when no RFCOMM command channel is open or closing
- (void)closeRFCOMMChannelsThen:(dispatch_block_t)block {
    _abortCommandRunner = nil;
    [_commandRunner cancel];
    _commandRunner = nil;
    if (_commandLink.hasOpenChannel) {
        [_commandLink closeWithTimeout:kRFCOMMGracefulCloseTimeout completion:block];
        return;
    }
    [_commandLink close];
    if (block) block();
}

// The same before forcing the baseband link down (cancelConnection): also the RFCOMM channel HeadsetCommandSender may hold on
// these headphones for the app while macOS has them (controls, buttons), which this session's own link knows nothing of. Both
// close at once; block runs when both are confirmed (or timed out), synchronously (0 ms) when neither has anything open
- (void)closeRFCOMMChannelsBeforeDisconnectThen:(dispatch_block_t)block {
    __block NSInteger pending = 2;
    dispatch_block_t part = ^{
        if (--pending == 0 && block) block();
    };
    [self closeRFCOMMChannelsThen:part];
    [HeadsetCommandSender closeConnectionsToAddress:_address ?: _device.addressString ?: @"" completion:part];
}

// The link is going away: what was asked for and not run yet will not be
- (void)dropQueuedCommands {
    NSArray<NSArray *> *queued = [_queuedCommands copy];
    [_queuedCommands removeAllObjects];
    for (NSArray *batch in queued) {
        void (^completion)(NSDictionary<NSString *, HeadsetCommandReport *> *) = batch[1] == NSNull.null ? nil : batch[1];
        NSDictionary *reports = NotRunReports(batch[0], HeadsetFailureNotConnected);
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(reports); });
    }
}

// Drop the link and connect again, with the commands already done: the same way a first connection goes (macOS connects, then
// the link is taken over in place), also in a session that only waits for the headphones (waitForLink), since the user asked
// for these commands and the reconnect is part of them
- (void)reconnectAfterCommands:(NSString *)reason {
    if (_stopping) return;
    _commandPhase = NO;
    _reconnectedForCommands = YES;
    [_connectOutcomes addEntriesFromDictionary:_commandRunner.outcomes ?: @{}];
    [_connectReports addEntriesFromDictionary:_commandRunner.reports ?: @{}];
    [_commandRunner cancel];
    _commandRunner = nil;
    [self dropQueuedCommands];
    if (!_connectCommandsSentTicks) _connectCommandsSentTicks = mach_absolute_time();
    if (_round >= kRaceRounds) {
        [self stopWithReason:[NSString stringWithFormat:@"No rounds left to reconnect after the connect commands (%@)", reason] exitCode:2];
        return;
    }
    BBLog(@"Reconnecting the headphones after the connect commands (%@)", reason);
    _signal.closedHandler = nil;
    [_signal close];
    _signal = nil;
    [_signalSession closeChannel:_uuid psm:kAVDTPPSM];
    _signalSession = nil;
    _pendingReply = nil;
    _signalBuffer.length = 0;
    _fragment = nil;
    _fragmentRemaining = 0;
    [_endpoints removeAllObjects];
    _remoteCodecs = nil;
    _state = SourceStateReconnecting;
    [self resetHandsfree];
    [self resetAvrcp];
    // The commands' channel goes with the link, and so do the channel numbers found on it (looked up again after it).
    // Wait for RFCOMM DISC confirmation (or grace timeout) before forcing the baseband disconnect
    __weak typeof(self) weakSelf = self;
    [self closeRFCOMMChannelsBeforeDisconnectThen:^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_stopping || strongSelf->_state != SourceStateReconnecting) return;
        [strongSelf->_raceSessions[0] cancelConnection:strongSelf->_uuid];
        [strongSelf reconnectAfterCommandsWhenLinkDown:0];
    }];
}

- (void)reconnectAfterCommandsWhenLinkDown:(int)checks {
    if (_stopping || _state != SourceStateReconnecting) return;
    __weak typeof(self) weakSelf = self;
    // bluetoothd's state follows the link within about 0.1 s (see ClassicSession linkStateForAddress:)
    if ([_raceSessions[0] linkStateForAddress:_address] != 0 && checks < 40) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [weakSelf reconnectAfterCommandsWhenLinkDown:checks + 1]; });
        return;
    }
    // The same pause as before handing headphones back to macOS (reconnectForSystem): they need a moment after a link dropped
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_stopping || strongSelf->_state != SourceStateReconnecting) return;
        strongSelf->_systemFirstRound = YES;
        [strongSelf startRoundPagingAfter:0];
    });
}

#pragma mark Choosing codec and sample rate

- (double)captureDeviceRate {
    return _useVirtualDevice ? _systemAudio.deviceSampleRate : _systemAudio.sampleRate;
}

// Codec choice: the user's preferred codec first, then by priority; the sample rate is picked within the chosen codec
// (details below). Decides only, changes no state (can also be used while streaming to see whether to reconfigure)
- (CodecChoice *)chooseCodec {
    NSMutableArray<CodecID> *order = [NSMutableArray array];
    if (_options.preferredCodec) [order addObject:_options.preferredCodec];
    for (CodecID codec in _options.priority) {
        if (![order containsObject:codec]) [order addObject:codec];
    }
    // One candidate (codec, endpoint) per codec, in that order. Endpoints are matched by each codec's own matchesElement:, so an
    // endpoint several of our codecs recognize is a candidate for each of them
    NSMutableArray<CodecChoice *> *candidates = [NSMutableArray array];
    for (CodecID codecID in order) {
        A2DPCodec *implementation = [A2DPCodec codecWithID:codecID];
        if (!implementation) continue;
        SinkEndpoint *best = nil;
        for (SinkEndpoint *endpoint in _endpoints) {
            if (!endpoint.codecElement || ![implementation matchesElement:endpoint.codecElement]) continue;
            // Several endpoints for one codec (e.g. SEID 3 and 6 on WH-1000XM4): prefer one not in use and not reported busy this time
            if (!best || (best.inUse && !endpoint.inUse) || (best.busy && !endpoint.busy && !endpoint.inUse)) best = endpoint;
        }
        if (!best) continue;
        CodecChoice *candidate = [CodecChoice new];
        candidate.endpoint = best;
        candidate.codec = implementation;
        [candidates addObject:candidate];
    }
    // A process tap follows the system output device, so its sample rate cannot be changed; the virtual device is set by this
    // session (except values already tried and found unsettable, and all of them while another program holds the device
    // exclusively); test tone and file can use anything
    BOOL fixedRate = _systemAudio && !_useVirtualDevice;
    double current = _systemAudio ? [self captureDeviceRate] : 0;
    BOOL deviceHeld = _useVirtualDevice && _systemAudio.deviceExclusiveOwner != 0;
    double desired = fixedRate ? current : (_desiredSampleRate ?: (current ?: (_requestedRate ?: 48000)));
    // Pick the codec by priority first (the preferred codec at the front), then pick the sample rate among those this codec
    // supports: exact match, same family, finally cross-family (48k preferred); macOS resamples the difference. Same as Android
    // (a2dp_vendor_*.cc: user preference → audio config → default → best) and PipeWire (media_codec_select_config, default
    // target 48000): neither changes codec because of the source sample rate.
    // We used to filter all codecs by "same family" first: a 44.1k track knocked out codecs that only support 48k and fell
    // back to a lower codec, even when one was preferred (2026-10-14 02:26)
    CodecChoice *choice = [CodecChoice new];
    for (CodecChoice *candidate in candidates) {
        SinkEndpoint *endpoint = candidate.endpoint;
        A2DPCodec *implementation = candidate.codec;
        CodecID codec = implementation.identifier;
        CodecFallbackReason reason = CodecFallbackNone;
        double rate = 0;
        if (_failedCodecs[codec]) {
            reason = (CodecFallbackReason)_failedCodecs[codec].integerValue;
        } else if (endpoint.inUse) {
            reason = CodecFallbackEndpointBusy;
        } else {
            // rates: what the codec takes; reachable: those the capture device runs at or can be switched to
            NSMutableArray<NSNumber *> *rates = [NSMutableArray array];
            NSMutableArray<NSNumber *> *reachable = [NSMutableArray array];
            for (NSNumber *value in [implementation sampleRatesInCapability:endpoint.codecElement]) {
                if (_options.maxSampleRate > 0 && value.doubleValue > _options.maxSampleRate) continue;
                [rates addObject:value];
                if (_useVirtualDevice && value.doubleValue != current && (deviceHeld || [_unsettableRates containsObject:value])) continue;
                [reachable addObject:value];
            }
            if (fixedRate) {
                rate = [rates containsObject:@(current)] ? current : 0;
            } else {
                rate = A2DPBestSampleRate(reachable, desired, NO);
                // The virtual device is stuck at a rate this codec does not take (typically a player in exclusive mode playing a
                // 88.2/96 kHz track into headphones whose codec stops at 48 kHz): stream at the nearest rate the codec takes, and
                // the capture source converts. Giving the codec up instead would end with no codec at all and the headphones
                // handed back to macOS, which the user sees as Bluetooth disconnecting when the track starts (2026-11-29, Roon)
                if (!rate && _useVirtualDevice && _systemAudio) rate = A2DPBestSampleRate(rates, current, NO);
            }
            if (!rate) reason = CodecFallbackUnsupportedRate;
        }
        if (rate) {
            CodecConfiguration *configuration = [implementation configurationForCapability:endpoint.codecElement sampleRate:rate options:_options];
            if (configuration) {
                choice.endpoint = endpoint;
                choice.codec = implementation;
                choice.configuration = configuration;
                break;
            }
            reason = CodecFallbackUnsupportedRate;
        }
        // Report to the UI the first higher-priority codec that could not be used
        if (!choice.fallbackCodec) {
            choice.fallbackCodec = codec;
            choice.fallbackReason = reason;
        }
    }
    return choice;
}

// Choose a codec for the current options and sample rate and configure it (used for the first time, after sample rate or
// option changes, codec failures, and retries after the media channel was taken)
- (void)configure {
    if (_stopping) return;
    CodecChoice *choice = [self chooseCodec];
    _fallbackCodec = choice.fallbackCodec;
    _fallbackReason = choice.fallbackReason;
    if (!choice.endpoint) {
        // With unchanged conditions a retry fails the same way: hand back to macOS and take over again once settings change
        // (StreamController does not reconnect automatically)
        _handToSystem = YES;
        [self stopWithReason:@"None of the codecs the headphones declare is usable here right now, handing the connection back to macOS" exitCode:SourceExitHandedToSystem];
        return;
    }
    A2DPCodec *codec = choice.codec;
    NSString *error = nil;
    if (![codec prepareWithError:&error]) {
        BBLog(@"%@ encoder unavailable (%@), moving to the next codec by priority", codec.displayName, error);
        _failedCodecs[codec.identifier] = @(CodecFallbackEncoderUnavailable);
        [self configure];
        return;
    }
    double rate = choice.configuration.sampleRate;
    BOOL deviceDiffers = _useVirtualDevice && _systemAudio && [self captureDeviceRate] != rate;
    if (deviceDiffers && ![self deviceRateIsStuck:rate]) {
        [self requestDeviceRate:rate];
        return;
    }
    // The device stays at another rate when it could not be switched: the capture source then converts to the stream's rate
    if (_systemAudio && _systemAudio.sampleRate != rate && ![self replaceCaptureSourceAtRate:rate]) return;
    if (_fallbackCodec) {
        BBLog(@"Could not use %@ (%@), using %@ instead", [A2DPCodec codecWithID:_fallbackCodec].displayName ?: _fallbackCodec,
            FallbackReasonText(_fallbackReason), codec.displayName);
    }
    [self sendConfiguration:choice.configuration codec:codec endpoint:choice.endpoint];
}

static NSString *FallbackReasonText(CodecFallbackReason reason) {
    switch (reason) {
        case CodecFallbackNone: return @"none";
        case CodecFallbackUnsupportedRate: return @"sample rate not supported";
        case CodecFallbackEncoderUnavailable: return @"encoder cannot be opened";
        case CodecFallbackRejected: return @"headphones rejected the configuration";
        case CodecFallbackEncoderFailed: return @"encoder error";
        case CodecFallbackEndpointBusy: return @"endpoint in use";
    }
    return @"?";
}

static NSString *ProcessLabel(pid_t pid) {
    char name[2 * MAXCOMLEN + 1] = {0};
    return proc_name(pid, name, sizeof(name)) > 0 ? [NSString stringWithFormat:@"%s (pid %d)", name, pid] : [NSString stringWithFormat:@"pid %d", pid];
}

// Whether the virtual device cannot be switched to this rate: another program holds it exclusively (hog mode, e.g. a player
// set to exclusive access; macOS then refuses the write with '!hog'), or the write was tried before and did not take effect
- (BOOL)deviceRateIsStuck:(double)rate {
    pid_t owner = _systemAudio.deviceExclusiveOwner;
    if (owner != 0) {
        BBLog(@"Virtual device is held exclusively by %@ at %g kHz and cannot be switched to %g kHz", ProcessLabel(owner),
              [self captureDeviceRate] / 1000, rate / 1000);
        return YES;
    }
    return [_unsettableRates containsObject:@(rate)];
}

// Change the virtual device's nominal sample rate and configure once the driver applies it (sample rate change notification);
// if it has not taken effect within 2 s (e.g. an old driver that does not support that rate), note it and re-choose: at the
// current sample rate when the codec takes it, otherwise at the nearest one with the capture source converting
- (void)requestDeviceRate:(double)rate {
    double from = [self captureDeviceRate];
    _awaitingRate = rate;
    NSUInteger attempt = ++_rateRequests;
    BOOL ok = [_systemAudio setDeviceSampleRate:rate];
    BBLog(@"Virtual device sample rate %g → %g kHz%@", from / 1000, rate / 1000, ok ? @"" : @" (setting failed)");
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (ok ? 2 : 0) * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_stopping || strongSelf->_awaitingRate != rate || strongSelf->_rateRequests != attempt) return;
        strongSelf->_awaitingRate = 0;
        if ([strongSelf captureDeviceRate] != rate) {
            BBLog(@"Virtual device did not switch to %g kHz (held by another program, or the driver needs updating), re-choosing", rate / 1000);
            [strongSelf->_unsettableRates addObject:@(rate)];
        }
        [strongSelf configure];
    });
}

- (void)sendConfiguration:(CodecConfiguration *)configuration codec:(A2DPCodec *)codec endpoint:(SinkEndpoint *)endpoint {
    if (endpoint != _chosen) _configureRetries = 0;
    _chosen = endpoint;
    _codec = codec;
    _configuration = configuration;
    NSMutableData *request = [NSMutableData data];
    uint8_t head[] = { (uint8_t)(endpoint.seid << 2), kLocalSeid << 2, kCatMediaTransport, 0, kCatMediaCodec, (uint8_t)configuration.element.length };
    [request appendBytes:head length:sizeof(head)];
    [request appendData:configuration.element];
    if (endpoint.delayReporting) {
        uint8_t delay[] = { kCatDelayReporting, 0 };
        [request appendBytes:delay length:sizeof(delay)];
    }
    _configuredDelayReporting = endpoint.delayReporting;
    BBLog(@"Configuring SEID %u: %@", endpoint.seid, configuration.summary);
    [self sendCommand:kSigSetConfiguration payload:request.bytes length:request.length reply:^(uint8_t messageType, const uint8_t *payload, size_t length) {
        if (messageType != kMsgAccept) {
            // 0x31 BAD_STATE: the headphone endpoint is not idle yet (the previous stream's channels are not released);
            // 0x13 SEP_IN_USE: the endpoint is held by another connection
            BOOL badState = messageType == kMsgReject && length >= 2 && (payload[1] == kErrBadState || payload[1] == kErrSepInUse);
            if (badState && !endpoint.busy) {
                endpoint.busy = YES;
                // Observed (2026-10-13 19:35:21, WH-1000XM4): after ABORT, SEID 3 returned 0x31 for 2 s straight; it also has
                // SEID 6, another LDAC endpoint
                SinkEndpoint *alternate = [self idleEndpointLike:endpoint codec:codec];
                if (alternate) {
                    BBLog(@"SEID %u not idle (0x%02X), configuring SEID %u with the same codec instead", endpoint.seid, payload[1], alternate.seid);
                    [self configure];
                    return;
                }
            }
            if (badState && self->_configureRetries < kConfigureRetries) {
                self->_configureRetries++;
                BBLog(@"Headphone endpoint not idle yet (0x31), reconfiguring in 0.5 s (attempt %lu)", (unsigned long)self->_configureRetries);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    if (!self->_stopping) [self configure];
                });
                return;
            }
            if (badState) {
                // An endpoint that never frees up is a temporary state, not a problem with this codec: end this session and
                // let the controller reconnect later
                [self stopWithReason:@"Headphone endpoint never became idle (0x31)" exitCode:SourceExitHeadsetBusy];
                return;
            }
            BBLog(@"SET_CONFIGURATION for %@ rejected: %@, moving to the next codec by priority", self->_codec.displayName, BBHex(payload, length));
            self->_failedCodecs[self->_codec.identifier] = @(CodecFallbackRejected);
            self->_configuration = nil;
            self->_configuredDelayReporting = NO;
            [self configure];
            return;
        }
        self->_configureRetries = 0;
        self->_openRetries = 0;
        self->_state = SourceStateConfigured;
        [self runTrigger:HeadsetCommandTriggerCodecSelected];
        [self linkReady];
        [self openWhenQuiet:0];
    }];
}

#pragma mark Stream setup and streaming

// Before sending OPEN, wait until our own other in-flight channel requests have a result: the other signaling sessions,
// HFP, AVRCP. The media channel must be opened right after OPEN, and if its request is in flight together with others,
// WH-1000XM4 returns an L2CAP Command Reject (reason 2 invalid CID, OI 445) and the stream is dead. Observed 2026-10-13
// 21:03:33: after grabbing signaling, the other sessions' requests kept returning for a few hundred ms; one returned 454 at
// .453 and the media channel was refused at .457. Before OPEN the headphones do not treat any connection as the media
// channel, so waiting here is safe. Wait at most 1.5 s
static const NSUInteger kQuietPollLimit = 75;
static const double kQuietPollInterval = 0.02;

- (NSUInteger)otherRequestsInFlight {
    NSUInteger count = 0;
    for (ClassicSession *session in _raceSessions) {
        if (session.openInFlight) count++;
    }
    if (_handsfreeSession.rfcommInFlight) count++;
    if (_avrcpSession.openInFlight) count++;
    return count;
}

- (void)openWhenQuiet:(NSUInteger)polls {
    if (_stopping || _state != SourceStateConfigured) return;
    NSUInteger inFlight = [self otherRequestsInFlight];
    if (inFlight && polls < kQuietPollLimit) {
        if (polls == 0) BBLog(@"%lu channel requests still in flight, waiting for them to return before sending OPEN", (unsigned long)inFlight);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kQuietPollInterval * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self openWhenQuiet:polls + 1];
        });
        return;
    }
    if (polls) {
        BBLog(@"%@, sending OPEN after waiting %.0f ms", inFlight ? [NSString stringWithFormat:@"%lu requests still in flight", (unsigned long)inFlight] : @"All in-flight requests have returned",
            polls * kQuietPollInterval * 1000);
    }
    [self open];
}

// Another endpoint the same codec recognizes that is not in use and has not reported busy this time
- (nullable SinkEndpoint *)idleEndpointLike:(SinkEndpoint *)endpoint codec:(nullable A2DPCodec *)codec {
    if (!codec) return nil;
    for (SinkEndpoint *other in _endpoints) {
        if (other != endpoint && other.codecElement && [codec matchesElement:other.codecElement] && !other.inUse && !other.busy) return other;
    }
    return nil;
}

- (void)open {
    uint8_t request = (uint8_t)(_chosen.seid << 2);
    SinkEndpoint *endpoint = _chosen;
    [self sendCommand:kSigOpen payload:&request length:1 reply:^(uint8_t messageType, const uint8_t *payload, size_t length) {
        if (messageType != kMsgAccept) {
            // Observed (2026-10-13 19:35:29, 19:35:36, WH-1000XM4): while the headphones were also setting up the HFP
            // connection with us, OPEN returned 0x31; every OPEN sent after HFP was up was accepted. The endpoint is still
            // configured, so resend after a short wait
            BOOL badState = messageType == kMsgReject && length >= 1 && payload[0] == kErrBadState;
            if (badState && self->_openRetries < kOpenRetries) {
                self->_openRetries++;
                BBLog(@"OPEN returned 0x31, resending in %.1f s (attempt %lu)", kOpenRetryInterval, (unsigned long)self->_openRetries);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kOpenRetryInterval * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (!self->_stopping && self->_state == SourceStateConfigured && self->_chosen == endpoint) [self open];
                });
                return;
            }
            if ([self abortAndTryAlternate:@": OPEN keeps being rejected"]) return;
            [self stopWithReason:@"OPEN rejected" exitCode:SourceExitHeadsetBusy];
            return;
        }
        [self openMedia];
    }];
}

// Stream setup failed on the current endpoint: abort this stream (ABORT is valid in any state and requires both sides to
// release the stream's channels) and retry on another endpoint with the same codec; returns NO if there is none.
// Observed (2026-10-13 19:50:31, WH-1000XM4, also connected to an iPhone): OPEN on SEID 3 was accepted but START returned
// 0x12 (invalid endpoint); another time OPEN returned 0x31 six times in a row. It has two sets of endpoints (1–3, 4–6);
// with multipoint, one set may belong to the other device
- (BOOL)abortAndTryAlternate:(NSString *)reason {
    SinkEndpoint *failed = _chosen;
    failed.busy = YES;
    SinkEndpoint *alternate = [self idleEndpointLike:failed codec:_codec];
    if (!alternate) return NO;
    BBLog(@"SEID %u%@, aborting this stream and configuring SEID %u with the same codec instead", failed.seid, reason, alternate.seid);
    _state = SourceStateSignalReady;
    if (_media) {
        _media.closedHandler = nil;
        [_media close];
        _media = nil;
        [_mediaSession closeChannel:_uuid psm:kAVDTPPSM];
    }
    uint8_t request = (uint8_t)(failed.seid << 2);
    __weak typeof(self) weakSelf = self;
    [self sendCommand:kSigAbort payload:&request length:1 reply:^(uint8_t messageType, const uint8_t *payload, size_t length) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (strongSelf && !strongSelf->_stopping) [strongSelf configure];
        });
    }];
    return YES;
}

- (void)openMedia {
    // After OPEN is accepted, the INT opens a second L2CAP channel on the same PSM as the media transport channel
    _state = SourceStateOpeningMedia;
    __weak typeof(self) weakSelf = self;
    [_mediaSession openChannel:_uuid psm:kAVDTPPSM handler:^(int result, uint16_t cid, uint16_t outMTU, int fd) {
        [weakSelf mediaOpened:result cid:cid mtu:outMTU fd:fd];
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (strongSelf && strongSelf->_state == SourceStateOpeningMedia) [strongSelf stopWithReason:@"Media channel did not open within 10 s" exitCode:2];
    });
}

- (void)mediaOpened:(int)result cid:(uint16_t)cid mtu:(uint16_t)mtu fd:(int)fd {
    if (_state != SourceStateOpeningMedia || _stopping) {
        if (fd >= 0) close(fd);
        return;
    }
    if (result != 0) {
        if (_mediaRetries >= kMediaRetries) {
            [self stopWithReason:[NSString stringWithFormat:@"Media channel refused (result %d), already reopened %lu times", result, (unsigned long)_mediaRetries] exitCode:2];
            return;
        }
        // Observed (2026-10-12 04:52:43): after we took HFP, macOS failed to connect HFP and immediately connected A2DP; its
        // AVDTP connection request landed right after our OPEN was accepted and the headphones took it as this stream's media
        // channel, so our own request got 454.
        // Use ABORT rather than CLOSE: after CLOSE the INT must release the transport channel, but that channel is in macOS's
        // hands, so the headphones stay stuck closing and reconfiguring gets 0x31 (observed 05:22:32); ABORT requires both
        // sides to release all of the stream's channels (the AVDTP spec's Abort procedure), and the headphones drop that
        // connection themselves
        _mediaRetries++;
        // 454 = refused by the headphones (no resources): most likely a system connection request landed in the media channel
        // first; 445 = the headphones returned an L2CAP Command Reject (OI_L2CAP_CMD_REJECT_RCVD)
        NSString *why = result == 454 ? @"most likely a system connection request landed in the media channel first" : result == 445 ? @"the headphones returned an L2CAP Command Reject" : @"unknown reason";
        BBLog(@"Media channel refused (result %d, %@), aborting this stream and reconfiguring (attempt %lu)", result, why, (unsigned long)_mediaRetries);
        _state = SourceStateSignalReady;
        uint8_t request = (uint8_t)(_chosen.seid << 2);
        __weak typeof(self) weakSelf = self;
        [self sendCommand:kSigAbort payload:&request length:1 reply:^(uint8_t messageType, const uint8_t *payload, size_t length) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                typeof(self) strongSelf = weakSelf;
                if (strongSelf && !strongSelf->_stopping) [strongSelf configure];
            });
        }];
        return;
    }
    if (mtu < kMinL2CAPMediaMTU) {
        close(fd);
        [_mediaSession closeChannel:_uuid psm:kAVDTPPSM];
        [self stopWithReason:[NSString stringWithFormat:@"Media channel MTU %u is below Bluetooth L2CAP minimum (%u)", mtu, kMinL2CAPMediaMTU] exitCode:2];
        return;
    }
    _media = [[L2CAPSocket alloc] initWithFD:fd outMTU:mtu];
    BBLog(@"Media channel open: CID 0x%04X, outgoing MTU %u, %@", cid, mtu, [_media describeType]);
    __weak typeof(self) weakSelf = self;
    _media.packetHandler = ^(NSData *packet) { BBLog(@"Media channel received %lu bytes (ignored)", (unsigned long)packet.length); };
    _media.closedHandler = ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_endedByPeer = YES;
        [strongSelf stopWithReason:@"Media channel closed by the peer or macOS" exitCode:5];
    };
    _state = SourceStateMediaReady;
    [self sendStart];
}

- (void)sendStart {
    uint8_t request = (uint8_t)(_chosen.seid << 2);
    [self sendCommand:kSigStart payload:&request length:1 reply:^(uint8_t messageType, const uint8_t *payload, size_t length) {
        if (messageType != kMsgAccept) {
            if ([self abortAndTryAlternate:@": START rejected"]) return;
            [self stopWithReason:@"START rejected" exitCode:SourceExitHeadsetBusy];
            return;
        }
        [self beginStreaming];
    }];
}

- (CodecOptions *)encoderOptions {
    CodecOptions *options = [_options copy];
    options.deviceAddress = _address;
    return options;
}

- (void)beginStreaming {
    _state = SourceStateStreaming;
    _streamedOnce = YES;
    [self runTrigger:HeadsetCommandTriggerStreamStart];
    if (!_streamer) {
        id<PCMSource> source = nil;
        if (_systemAudio) {
            NSString *error = nil;
            if (![_systemAudio start:&error]) {
                [self stopWithReason:error exitCode:7];
                return;
            }
            source = _systemAudio;
            BBLog(_useVirtualDevice ? @"Taking audio from the virtual device: select it as the output in Sound settings; press Ctrl-C to stop"
                                    : @"Capturing system audio: the Mac speakers are muted while streaming; press Ctrl-C to stop and restore");
        } else if (_filePath) {
            NSError *error = nil;
            source = [[FileSource alloc] initWithPath:_filePath rate:_configuration.sampleRate error:&error];
            if (!source) {
                [self stopWithReason:[NSString stringWithFormat:@"Cannot read audio file: %@", error.localizedDescription] exitCode:7];
                return;
            }
        } else {
            source = [[ToneSource alloc] initWithRate:_configuration.sampleRate seconds:_seconds];
            BBLog(@"Test tone: left 440Hz, right 660Hz, %.0f s", _seconds);
        }
        // The virtual device sample rate changed during configuration (changed externally, or the requested rate took effect
        // only after the timeout): if the capture source does not match the configuration, reconfigure to avoid pitch shift
        if (_systemAudio && _systemAudio.sampleRate != _configuration.sampleRate) {
            [self reconfigure:[NSString stringWithFormat:@"capture source %g kHz does not match configured %g kHz", _systemAudio.sampleRate / 1000,
                               _configuration.sampleRate / 1000]];
            return;
        }
        _wifi24GHz = A2DPWiFiOn24GHz();
        _wifiRank = A2DPWiFiCoexistenceRank();
        [self refreshBLEHIDCoexistence];
        _lastWiFiCheckTicks = mach_absolute_time();
        uint16_t uncappedMTU = [_codec effectiveMTUForOutMTU:_media.outMTU prefer2DH5:_wifi24GHz];
        _encoderMTU = [self encoderMTUForConfiguration:_configuration];
        NSString *wifiSummary = A2DPWiFiSummary();
        if (_encoderMTU < uncappedMTU) {
            BBLog(@"Bluetooth LE pointer on the radio (Wi-Fi: %@): capping effective media MTU %u → %u (single 2-DH3 packet)", wifiSummary,
                _media.outMTU, _encoderMTU);
        } else if (_encoderMTU < _media.outMTU) {
            BBLog(@"Wi-Fi is on %@: capping effective media MTU %u → %u (single 2-DH5 slot)", wifiSummary, _media.outMTU, _encoderMTU);
        } else {
            BBLog(@"Wi-Fi: %@; effective media MTU %u (channel MTU %u)", wifiSummary, _encoderMTU, _media.outMTU);
        }
        NSString *error = nil;
        id<A2DPEncoder> encoder = [_codec encoderForConfiguration:_configuration outMTU:_encoderMTU options:[self encoderOptions] error:&error];
        if (!encoder && _encoderMTU < uncappedMTU) {
            // The short packet cap is an optimization: when the encoder cannot open at it, stream at the usual MTU instead
            BBLog(@"%@ encoder creation at the 2-DH3 MTU %u failed (%@), using effective media MTU %u instead", _codec.displayName,
                _encoderMTU, error, uncappedMTU);
            _encoderMTU = uncappedMTU;
            error = nil;
            encoder = [_codec encoderForConfiguration:_configuration outMTU:_encoderMTU options:[self encoderOptions] error:&error];
        }
        if (!encoder) {
            BBLog(@"%@ encoder creation failed: %@", _codec.displayName, error);
            _failedCodecs[_codec.identifier] = @(CodecFallbackEncoderUnavailable);
            [self reconfigure:@"encoder creation failed"];
            return;
        }
        _streamer = [[MediaStreamer alloc] initWithSocket:_media rate:_configuration.sampleRate source:source encoder:encoder label:_codec.displayName];
        __weak typeof(self) weakSelf = self;
        _streamer.failureHandler = ^(NSString *reason) { [weakSelf encoderFailed:reason]; };
        _streamer.stallHandler = ^(double maxKbps) { [weakSelf mediaStalled:maxKbps]; };
        _streamer.finishedHandler = ^{ [weakSelf stopWithReason:@"Audio playback finished" exitCode:0]; };
    } else {
        // Recheck Wi-Fi band and Bluetooth LE pointers on resume from idle suspend in case they changed while suspended
        BOOL wifi24 = A2DPWiFiOn24GHz();
        BOOL coexChanged = [self refreshBLEHIDCoexistence];
        _lastWiFiCheckTicks = mach_absolute_time();
        if (wifi24 != _wifi24GHz || coexChanged) {
            NSString *reason = [self linkChangeReasonWiFi:wifi24 != _wifi24GHz coexistence:coexChanged wifi24:wifi24];
            _wifi24GHz = wifi24;
            [self applyEffectiveMTUIfNeeded:reason];
        }
        [self noteWiFiConditions];
    }
    BBLog(@"START accepted, streaming %@", _configuration.summary);
    BOOL resumed = _idleSuspended || _remoteSuspended;
    double suspended = resumed ? BBTicksToSeconds(mach_absolute_time() - _suspendedTicks) : 0;
    _idleSuspended = NO;
    _remoteSuspended = NO;
    _remoteSuspendSawSilence = NO;
    _streamingSinceTicks = mach_absolute_time();
    if (resumed) BBLog(@"Resumed after %.0f s suspended", suspended);
    [self reportStatus:LinkStatusStreaming];
    // Start from the newest sound: a backlog sent at once overfills the headphones before they play (see dropBacklog)
    if (_systemAudio) [_systemAudio dropBacklog];
    // Back to the streaming fetch interval now, not at the next idle check (up to 200 ms later)
    _systemAudio.lowPower = NO;
    [_streamer start];
    if (_systemAudio && !_idleTimer) {
        __weak typeof(self) weakSelf = self;
        _idleTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(_idleTimer, DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC, 20 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(_idleTimer, ^{ [weakSelf idleTick]; });
        dispatch_resume(_idleTimer);
    }
}

- (double)recentKbps {
    return _state == SourceStateStreaming ? _streamer.recentKbps : 0;
}

- (void)braceFor:(double)seconds {
    if (_state == SourceStateStreaming) [_streamer braceFor:seconds];
}

// After the encoder has followed a Wi-Fi band change (applyEffectiveMTUIfNeeded), so the request reaches the encoder in use.
// Wi-Fi moving off 2.4 GHz or going off leaves Bluetooth more airtime, so bitrates that failed before may hold now: forget
// those failures (adaptive bitrate would otherwise wait up to 30 minutes to try them again). Moves the other way keep them.
// A band not reported (briefly, while roaming) changes nothing
- (void)noteWiFiConditions {
    int rank = A2DPWiFiCoexistenceRank();
    if (rank < 0) return;
    if (_wifiRank >= 0 && rank > _wifiRank) {
        BBLog(@"Wi-Fi now %@, leaving Bluetooth more airtime: trying higher bitrates again", A2DPWiFiSummary());
        [BitrateAdapter forgetSavedResults];
        [_streamer restartAdaptiveBitrate];
    }
    _wifiRank = rank;
}

- (double)droppedSeconds {
    SystemAudioSource *capture = _systemAudio;
    return capture && capture.sampleRate > 0 ? (double)capture.droppedFrames / capture.sampleRate : 0;
}

- (MediaStreamerBlockStats)writeBlockStats {
    MediaStreamer *streamer = _streamer;
    if (streamer) return streamer.blockStats;
    MediaStreamerBlockStats none = { .sendBufferBytes = -1, .sendLowWaterBytes = -1 };
    return none;
}

- (BOOL)shortPacketsActive {
    return _streamer && _media && _codec && _encoderMTU > 0 &&
           _encoderMTU < [_codec effectiveMTUForOutMTU:_media.outMTU prefer2DH5:_wifi24GHz];
}

- (uint16_t)effectiveMTU {
    return _streamer ? _encoderMTU : 0;
}

- (uint16_t)channelMTU {
    return _streamer ? _media.outMTU : 0;
}

- (SourceTakeover)takeover {
    return _takeover;
}

NSString *SourceTakeoverDescription(SourceTakeover takeover) {
    NSString *method = @"none yet", *warmup = @"none";
    switch (takeover.method) {
        case SourceTakeoverNone: break;
        case SourceTakeoverInPlace: method = @"in-place"; break;
        case SourceTakeoverPassive: method = @"passive"; break;
        case SourceTakeoverPaged: method = @"paged"; break;
    }
    switch (takeover.warmup) {
        case ACLWarmupNone: break;
        case ACLWarmupSucceeded: warmup = @"succeeded"; break;
        case ACLWarmupSkipped: warmup = @"skipped"; break;
        case ACLWarmupFailed: warmup = @"failed"; break;
    }
    if (takeover.warmupMs > 0) warmup = [warmup stringByAppendingFormat:@" (%.0f ms)", takeover.warmupMs];
    return [NSString stringWithFormat:@"%@, ACL warmup %@", method, warmup];
}

// Encoder error while streaming: with live capture (idle timer present), close the stream within this session and switch to
// the next codec by priority without disconnecting the headphones; otherwise end the session
- (void)encoderFailed:(NSString *)reason {
    if (_stopping) return;
    _failedCodecs[_codec.identifier] = @(CodecFallbackEncoderFailed);
    if (!_idleTimer) {
        [self stopWithReason:reason exitCode:7];
        return;
    }
    _pendingReconfigure = YES;
}

// Media channel stalled: the audio path on the headphones must be rebuilt to recover, so abort this stream and reconfigure
// (recoverStalledStream; not counted as a codec failure, codec unchanged); when the CLI is streaming a test tone, end the
// session. If the encoder decides the bitrate was too high, record the cap so the encoder after reconfiguring no longer uses
// such a high bitrate
- (void)mediaStalled:(double)maxKbps {
    if (_stopping) return;
    BBLog(@"Media channel stall snapshot: %@ (target %.0f kbps, recent %.1f kbps, effective MTU %u/%u), Wi-Fi: %@",
        _codec.displayName ?: @"?", _streamer.encoder.bitrateKbps, _streamer.recentKbps, _encoderMTU, _media.outMTU,
        A2DPWiFiSummary());
    if (maxKbps > 0 && _codec) {
        CodecOptions *options = [_options copy];
        NSMutableDictionary *limits = [options.maxKbps mutableCopy];
        limits[_codec.identifier] = @(maxKbps);
        options.maxKbps = limits;
        _options = options;
        if (_codecLimitHandler) _codecLimitHandler(_codec.identifier, maxKbps);
    }
    if (!_idleTimer) {
        [self stopWithReason:@"Media channel stalled, the headphones no longer accept data" exitCode:7];
        return;
    }
    _pendingStallRecovery = YES;
}

// Recovery after the media channel stalls: close the media channel, ABORT (valid in any state, requires both sides to release
// this stream's channels), then reconfigure; if the headphones do not even answer ABORT, the session ends on request timeout
// and reconnects. Not SUSPEND→CLOSE: on 2026-10-14 00:41, after Bathys froze, SUSPEND got no response for 5 s, the session
// failed, and disconnecting and reconnecting took 45 s
- (void)recoverStalledStream {
    BBLog(@"Media channel stalled, aborting this stream and reconfiguring");
    _commandInFlight = YES;
    _pendingReconfigure = NO;
    [_streamer pause];
    [_streamer logTotals];
    _streamer = nil;
    [_systemAudio stop];
    _state = SourceStateSignalReady;
    _mediaRetries = 0;
    if (_media) {
        _media.closedHandler = nil;
        [_media close];
        _media = nil;
        [_mediaSession closeChannel:_uuid psm:kAVDTPPSM];
    }
    _configuration = nil;
    _configuredDelayReporting = NO;
    uint8_t request = (uint8_t)(_chosen.seid << 2);
    [self sendCommand:kSigAbort payload:&request length:1 timeout:kStallAbortTimeout exitCode:SourceExitStallRecovery reply:^(uint8_t messageType, const uint8_t *payload, size_t length) {
        BBLog(@"Media channel stall recovery: ABORT %@, reconfiguring in 0.5 s", MessageTypeName(messageType));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            self->_commandInFlight = NO;
            if (self->_stopping) return;
            if (self->_systemAudio && ![self replaceCaptureSource]) return;
            [self configure];
        });
    }];
}

#pragma mark Idle suspend, sample rate and option changes

- (void)idleTick {
    if (_commandInFlight || _stopping) return;
    if (_pendingStallRecovery) {
        if (_state == SourceStateStreaming || _state == SourceStateMediaReady) {
            _pendingStallRecovery = NO;
            [self recoverStalledStream];
        }
        return;
    }
    if (_pendingReconfigure) {
        if (_state == SourceStateStreaming || _state == SourceStateMediaReady) {
            _pendingReconfigure = NO;
            [self reconfigure:@"codec, sample rate or options changed"];
        }
        return;
    }
    double quiet = _systemAudio.secondsSinceSound;
    BBExperiments *experiments = [BBExperiments shared];
    uint64_t now = mach_absolute_time();

    if (_state == SourceStateStreaming && _streamer && _media && _codec && _configuration &&
        BBTicksToSeconds(now - _lastWiFiCheckTicks) >= kWiFiCheckInterval) {
        _lastWiFiCheckTicks = now;
        BOOL wifi24 = A2DPWiFiOn24GHz();
        BOOL coexChanged = [self refreshBLEHIDCoexistence];
        if (wifi24 != _wifi24GHz || coexChanged) {
            NSString *reason = [self linkChangeReasonWiFi:wifi24 != _wifi24GHz coexistence:coexChanged wifi24:wifi24];
            _wifi24GHz = wifi24;
            [self applyEffectiveMTUIfNeeded:reason];
        }
        [self noteWiFiConditions];
    }

    // Test harness: suspend and resume after fixed times, without depending on the audio source going silent
    BOOL testMode = experiments.testSuspendAfterSeconds > 0 && !_testFinished;
    if (testMode) {
        if (_state == SourceStateStreaming && !_idleSuspended &&
            BBTicksToSeconds(now - _streamingSinceTicks) >= experiments.testSuspendAfterSeconds) {
            [self suspendStreamWithReason:[NSString stringWithFormat:@"Test harness: streamed for %.0f s", experiments.testSuspendAfterSeconds]];
            return;
        }
        if (_state == SourceStateMediaReady && _idleSuspended &&
            BBTicksToSeconds(now - _suspendedTicks) >= experiments.testResumeAfterSeconds) {
            _testFinished = YES;
            BBLog(@"Test harness: resuming after %.0f s suspended, then streaming without further test pauses", BBTicksToSeconds(now - _suspendedTicks));
            [self resumeStreamFromSuspend];
            return;
        }
    }

    // Playback status reported to the headphones: streaming and sound within the last 1 s
    _avrcp.playing = _state == SourceStateStreaming && quiet < 1;
    BOOL suspended = _state == SourceStateMediaReady && (_idleSuspended || _remoteSuspended);
    if (suspended) [_systemAudio keepRecentOnly];
    _systemAudio.lowPower = suspended;
    if (_state == SourceStateMediaReady && _remoteSuspended && quiet > 1.0) _remoteSuspendSawSilence = YES;
    if (!testMode && !_testFinished) {
        if (_state == SourceStateStreaming && quiet > kIdleSuspendSeconds) {
            [self suspendStreamWithReason:[NSString stringWithFormat:@"Silent for %.0f s", kIdleSuspendSeconds]];
        } else if (_state == SourceStateMediaReady && (_idleSuspended || (_remoteSuspended && _remoteSuspendSawSilence)) &&
                   quiet < 0.5 && BBTicksToSeconds(now - _suspendedTicks) > 1) {
            [self resumeStreamFromSuspend];
        }
    }
}

- (void)suspendStreamWithReason:(NSString *)reason {
    if (_commandInFlight || _state != SourceStateStreaming) return;
    _commandInFlight = YES;
    uint8_t request = (uint8_t)(_chosen.seid << 2);
    [self sendCommand:kSigSuspend payload:&request length:1 reply:^(uint8_t messageType, const uint8_t *payload, size_t length) {
        self->_commandInFlight = NO;
        if (messageType != kMsgAccept || self->_state != SourceStateStreaming) return;
        [self->_streamer pause];
        self->_state = SourceStateMediaReady;
        self->_idleSuspended = YES;
        self->_suspendedTicks = mach_absolute_time();
        [self reportStatus:LinkStatusIdle];
        BBLog(@"%@, suspending the stream (SUSPEND); resumes automatically when there is sound", reason);
        [self runTrigger:HeadsetCommandTriggerStreamPause];
    }];
}

- (void)resumeStreamFromSuspend {
    if (_commandInFlight) return;
    _commandInFlight = YES;
    double suspended = BBTicksToSeconds(mach_absolute_time() - _suspendedTicks);
    BBLog(@"Sound detected, resuming the stream after %.0f s suspended (experiments: %@)", suspended, [BBExperiments shared].summary);
    uint8_t request = (uint8_t)(_chosen.seid << 2);
    [self sendCommand:kSigStart payload:&request length:1 reply:^(uint8_t messageType, const uint8_t *payload, size_t length) {
        self->_commandInFlight = NO;
        if (messageType != kMsgAccept) {
            [self stopWithReason:@"START rejected when resuming the stream" exitCode:SourceExitHeadsetBusy];
            return;
        }
        [self beginStreaming];
    }];
}

- (void)updateOptions:(CodecOptions *)options {
    BOOL newPreference = options.preferredCodec && ![options.preferredCodec isEqualToString:_options.preferredCodec ?: @""];
    // The user changed a bitrate setting: whatever adaptive bitrate learned about failed raises no longer applies
    BOOL bitrateChanged = _options && (![options.presets isEqualToDictionary:_options.presets ?: @{}] || options.aacBitrate != _options.aacBitrate ||
                                       options.aacVBR != _options.aacVBR || options.sbcXQ != _options.sbcXQ ||
                                       options.sbcAdaptive != _options.sbcAdaptive || options.aacAdaptive != _options.aacAdaptive);
    _options = [options copy];
    if (bitrateChanged) [BitrateAdapter forgetSavedResults];
    // The user just changed the preferred codec: retry it even if it failed before (other setting changes do not clear
    // failures, to avoid repeated retries interrupting playback)
    if (newPreference) [_failedCodecs removeObjectForKey:_options.preferredCodec];
    [self reconsiderConfiguration:@"Codec options changed"];
    if (bitrateChanged && _state == SourceStateStreaming) [_streamer restartAdaptiveBitrate];
}

- (void)setDesiredSampleRate:(double)rate {
    if (rate == _desiredSampleRate) return;
    _desiredSampleRate = rate;
    [self reconsiderConfiguration:[NSString stringWithFormat:@"Desired sample rate changed to %g kHz", rate / 1000]];
}

// When configured, check whether the codec and configuration chosen under the new conditions differ from the current ones;
// if so, close the stream and reconfigure at a safe moment
- (void)reconsiderConfiguration:(NSString *)reason {
    if (_state < SourceStateConfigured || !_configuration) return;
    CodecChoice *choice = [self chooseCodec];
    if ([self choiceIsCurrent:choice]) return;
    // Configuration bytes unchanged, only encoder parameters changed (LDAC tier, AAC bitrate): no renegotiation needed, just
    // swap the encoder (the LDAC tier is not part of the AVDTP configuration anyway).
    // Observed (2026-10-13 20:30:12, WH-1000XM4 streaming at 990 kbps): after closing the stream (CLOSE) to change tier, the
    // headphones stopped answering at baseband right away and the link timed out and dropped 5 s later
    if (choice.endpoint == _chosen && choice.codec == _codec && [choice.configuration.element isEqualToData:_configuration.element] &&
        [self swapEncoderFor:choice.configuration reason:reason]) {
        return;
    }
    BBLog(@"%@: switching to %@, will reconfigure", reason, choice.configuration.summary ?: @"(no usable codec)");
    _pendingReconfigure = YES;
}

// Main queue. Takes a census of the Bluetooth HID devices (Coexistence.h; this also updates the flag the media thread reads
// for slow adaptive bitrate recovery) and returns YES when _bleHIDCoex changed
- (BOOL)refreshBLEHIDCoexistence {
    A2DPHIDCensus census = A2DPBluetoothHIDCensus();
    BOOL coex = A2DPBLEHIDCoexActiveCached();
    if (coex == _bleHIDCoex) return NO;
    _bleHIDCoex = coex;
    if (coex) {
        BBLog(@"Bluetooth LE pointer on the radio (%@): coexistence mode on (slow adaptive bitrate recovery, 2-DH3 packets where the codec allows)",
              A2DPHIDCensusSummary(census));
    } else {
        BBLog(@"No Bluetooth LE pointer for %.0f s (%@): coexistence mode off", kA2DPBLEHIDCoexHoldSeconds, A2DPHIDCensusSummary(census));
    }
    return YES;
}

- (NSString *)linkChangeReasonWiFi:(BOOL)wifiChanged coexistence:(BOOL)coexChanged wifi24:(BOOL)wifi24 {
    NSMutableArray<NSString *> *reasons = [NSMutableArray array];
    if (wifiChanged) [reasons addObject:wifi24 ? @"Wi-Fi switched to 2.4 GHz" : @"Wi-Fi left 2.4 GHz"];
    if (coexChanged) [reasons addObject:_bleHIDCoex ? @"Bluetooth LE pointer connected" : @"Bluetooth LE pointer gone"];
    return [NSString stringWithFormat:@"%@ (Wi-Fi: %@)", [reasons componentsJoinedByString:@", "], A2DPWiFiSummary()];
}

- (uint16_t)encoderMTUForConfiguration:(CodecConfiguration *)configuration {
    return A2DPEffectiveMTU(_codec, configuration, _media.outMTU, _wifi24GHz, _bleHIDCoex);
}

- (void)applyEffectiveMTUIfNeeded:(NSString *)reason {
    if (!_streamer || !_media || !_codec || !_configuration) return;
    uint16_t targetMTU = [self encoderMTUForConfiguration:_configuration];
    if (targetMTU == _encoderMTU) {
        BBLog(@"%@; effective media MTU stays %u for %@", reason, _encoderMTU, _codec.displayName);
        return;
    }
    if ([_streamer applyOutMTU:targetMTU]) {
        BBLog(@"%@: effective media MTU %u → %u (applied in place by the encoder)", reason, _encoderMTU, targetMTU);
        _encoderMTU = targetMTU;
        return;
    }
    A2DPCodec *codec = _codec;
    CodecConfiguration *configuration = _configuration;
    CodecOptions *options = [self encoderOptions];
    __block NSString *error = nil;
    BOOL replaced = [_streamer replaceEncoderWith:^id<A2DPEncoder> {
        NSString *message = nil;
        id<A2DPEncoder> encoder = [codec encoderForConfiguration:configuration outMTU:targetMTU options:options error:&message];
        error = message;
        return encoder;
    }];
    if (replaced) {
        BBLog(@"%@: effective media MTU %u → %u (encoder swapped in place)", reason, _encoderMTU, targetMTU);
        _encoderMTU = targetMTU;
    } else {
        BBLog(@"%@: failed to adjust encoder MTU to %u (%@)", reason, targetMTU, error ?: @"unknown error");
    }
}

- (BOOL)swapEncoderFor:(CodecConfiguration *)configuration reason:(NSString *)reason {
    if (!_streamer) {
        // Not streaming yet: the encoder is built from the new configuration when streaming starts
        _configuration = configuration;
        BBLog(@"%@: switching to %@ (encoder parameters only, no renegotiation)", reason, configuration.summary);
        return YES;
    }
    if ([_streamer applyConfiguration:configuration]) {
        _configuration = configuration;
        BBLog(@"%@: switching to %@ while streaming (applied in place by the encoder)", reason, configuration.summary);
        return YES;
    }
    A2DPCodec *codec = _codec;
    uint16_t mtu = [self encoderMTUForConfiguration:configuration];
    CodecOptions *options = [self encoderOptions];
    __block NSString *error = nil;
    BOOL replaced = [_streamer replaceEncoderWith:^id<A2DPEncoder> {
        NSString *message = nil;
        id<A2DPEncoder> encoder = [codec encoderForConfiguration:configuration outMTU:mtu options:options error:&message];
        error = message;
        return encoder;
    }];
    if (!replaced) {
        BBLog(@"%@: creating the encoder with the new parameters failed (%@), closing the stream and reconfiguring instead", reason, error);
        return NO;
    }
    _encoderMTU = mtu;
    _configuration = configuration;
    BBLog(@"%@: switching to %@ while streaming (encoder swapped only, no renegotiation)", reason, configuration.summary);
    return YES;
}

- (void)watchSampleRate {
    __weak typeof(self) weakSelf = self;
    _systemAudio.sampleRateChangedHandler = ^(double rate) { [weakSelf sampleRateChanged:rate]; };
}

- (void)sampleRateChanged:(double)rate {
    if (_stopping) return;
    if (_awaitingRate) {
        if (rate != _awaitingRate) return;
        _awaitingRate = 0;
        if (![self replaceCaptureSource]) return;
        [self configure];
        return;
    }
    if (_state < SourceStateConfigured) {
        // Headphones not configured yet: just replace the capture source and configuration will use the new rate; if
        // SET_CONFIGURATION is already in flight with a different rate, it is caught and reconfigured before streaming starts
        [self replaceCaptureSource];
        return;
    }
    // Back at the stream's rate: the capture source stops converting by itself
    if (rate == _configuration.sampleRate) return;
    // Not changed by this session (the user changed it in Audio MIDI Setup, or another program did): re-choose codec and sample rate
    CodecChoice *choice = [self chooseCodec];
    if ([self choiceIsCurrent:choice]) {
        // The headphones would get the same codec at the same rate again: keep the stream open instead of closing and
        // reopening it for nothing (a player in exclusive mode changes the device's rate with every album), and leave the
        // device at the rate the other program chose; the capture source converts.
        // Setting it back is not an option: Roon in exclusive mode sets the rate first and takes hog mode a moment later, so
        // a write within that moment succeeds, and Roon then plays 96 kHz into a device at 48 kHz, resampled by macOS,
        // while reporting a lossless exclusive output (2026-11-30). The device returns to the stream's rate the next time
        // the stream is configured
        pid_t owner = _systemAudio.deviceExclusiveOwner;
        BBLog(@"Virtual device sample rate changed to %g kHz%@: the stream stays at %g kHz", rate / 1000,
              owner != 0 ? [NSString stringWithFormat:@" by %@, which holds it exclusively", ProcessLabel(owner)] : @" by another program",
              _configuration.sampleRate / 1000);
        return;
    }
    BBLog(@"Virtual device sample rate changed to %g kHz, re-choosing codec and sample rate", rate / 1000);
    _pendingReconfigure = YES;
}

- (BOOL)choiceIsCurrent:(CodecChoice *)choice {
    return choice.endpoint == _chosen && choice.codec == _codec && [choice.configuration.element isEqualToData:_configuration.element] &&
           (choice.configuration.parameters == _configuration.parameters || [choice.configuration.parameters isEqualToDictionary:_configuration.parameters]);
}

// Rebuild the capture source at the capture device's current sample rate
- (BOOL)replaceCaptureSource {
    return [self replaceCaptureSourceAtRate:0];
}

// rate is what the virtual device's sound is handed out at (0: the device's current rate); a process tap always follows its
// output device
- (BOOL)replaceCaptureSourceAtRate:(double)rate {
    [_systemAudio stop];
    NSString *error = nil;
    _systemAudio = _useVirtualDevice ? [[SystemAudioSource alloc] initWithDeviceUID:VirtualDeviceUID sampleRate:rate error:&error]
                                     : [[SystemAudioSource alloc] initWithError:&error];
    if (!_systemAudio) {
        [self stopWithReason:error exitCode:7];
        return NO;
    }
    [self watchSampleRate];
    BBLog(@"Capture source switched: %@", _systemAudio.formatDescription);
    return YES;
}

// Close the stream (CLOSE), re-choose the codec and run SET_CONFIGURATION → OPEN → media channel → START again; the
// signaling, HFP and AVRCP channels stay as they are
- (void)reconfigure:(NSString *)reason {
    BBLog(@"Closing the stream to reconfigure: %@", reason);
    _commandInFlight = YES;
    [_streamer pause];
    [_streamer logTotals];
    _streamer = nil;
    [_systemAudio stop];
    _media.closedHandler = nil;
    BOOL streaming = _state == SourceStateStreaming;
    _state = SourceStateSignalReady;
    _mediaRetries = 0;
    uint8_t request = (uint8_t)(_chosen.seid << 2);
    void (^close)(void) = ^{
        [self sendCommand:kSigClose payload:&request length:1 reply:^(uint8_t messageType, const uint8_t *payload, size_t length) {
            [self->_media close];
            self->_media = nil;
            [self->_mediaSession closeChannel:self->_uuid psm:kAVDTPPSM];
            self->_configuration = nil;
            self->_configuredDelayReporting = NO;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                self->_commandInFlight = NO;
                if (self->_stopping) return;
                // The capture source is stopped: rebuild it at the current device sample rate; configure changes it if needed
                if (self->_systemAudio && ![self replaceCaptureSource]) return;
                [self configure];
            });
        }];
    };
    if (!streaming) {
        close();
        return;
    }
    // While streaming, SUSPEND before CLOSE, as Android does (system/bta/av/bta_av_aact.cc bta_av_reconfig: suspend first if
    // already streaming). A direct CLOSE while streaming once made WH-1000XM4 drop off right away (see reconsiderConfiguration)
    [self sendCommand:kSigSuspend payload:&request length:1 reply:^(uint8_t messageType, const uint8_t *payload, size_t length) {
        if (self->_stopping) return;
        close();
    }];
}

#pragma mark Shutdown

- (BOOL)relinkWithReason:(NSString *)reason {
    if (_stopping || _takeover.method == SourceTakeoverNone) return NO;
    [self reportStatus:LinkStatusConnecting];
    [self stopWithReason:reason exitCode:SourceExitRelink];
    return YES;
}

- (BOOL)handToSystemWithReason:(NSString *)reason {
    if (_stopping || _takeover.method == SourceTakeoverNone) return NO;
    _handToSystem = YES;
    [self stopWithReason:reason exitCode:SourceExitHandedToSystem];
    return YES;
}

- (void)stopWithReason:(NSString *)reason exitCode:(int)exitCode {
    if (_stopping) return;
    _stopping = YES;
    _exitCode = exitCode;
    _retryingAfterFakeSignal = NO;
    _fragment = nil;
    _fragmentRemaining = 0;
    // A takeover under way ends here: its delayed steps do nothing anymore, and the warmup's silence stops
    _takeoverGeneration++;
    _systemWaitGeneration++;
    [self releaseWarmup];
    BOOL normal = exitCode == 0 || exitCode == 130 || exitCode == SourceExitHandedToSystem || exitCode == SourceExitRetryNow ||
                  exitCode == SourceExitRelink;
    BBLog(@"%@: %@", normal ? @"Ended" : @"Failed", reason);
    if (_raceTimer) {
        dispatch_source_cancel(_raceTimer);
        _raceTimer = nil;
    }
    if (_idleTimer) {
        dispatch_source_cancel(_idleTimer);
        _idleTimer = nil;
    }
    [_streamer pause];
    [_streamer logTotals];
    [_systemAudio stop];
    if (_signal && _chosen && _state >= SourceStateConfigured) {
        _pendingReply = nil;
        uint8_t request = (uint8_t)(_chosen.seid << 2);
        // A stream that is only configured and not yet OPEN cannot be CLOSEd (the headphones return 0x31, observed 19:35:29);
        // per AVDTP, use ABORT to return the endpoint to idle
        uint8_t signal = _state == SourceStateConfigured ? kSigAbort : kSigClose;
        [self sendCommand:signal payload:&request length:1 reply:^(uint8_t messageType, const uint8_t *payload, size_t length) {
            [self teardown];
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self teardown]; });
    } else {
        [self teardown];
    }
}

- (void)teardown {
    if (_tornDown) return;
    _tornDown = YES;
    // The headphones closed the stream and every other channel of ours while it was established (as when they power off)
    _headphonesLeft = _endedByPeer && _streamedOnce && !_gateway && !_avrcp;
    _pendingReply = nil;
    [_pairing stop];
    _pairing = nil;
    _commandPhase = NO;
    [self dropQueuedCommands];
    [_media close];
    [_signal close];
    [_audioGuard stop];
    __weak typeof(self) weakSelf = self;
    // Also any channel HeadsetCommandSender holds on these headphones: the link may be cut below (cancelConnection)
    [self closeRFCOMMChannelsBeforeDisconnectThen:^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (strongSelf->_uuid) {
            [strongSelf resetHandsfree];
            [strongSelf resetAvrcp];
            if (strongSelf->_media) [strongSelf->_mediaSession closeChannel:strongSelf->_uuid psm:kAVDTPPSM];
            if (strongSelf->_signalSession) [strongSelf->_signalSession closeChannel:strongSelf->_uuid psm:kAVDTPPSM];
            BOOL relink = strongSelf->_exitCode == SourceExitRelink;
            if ((((!strongSelf->_wasConnected || strongSelf->_handToSystem || strongSelf->_exitCode == SourceExitStallRecovery) && !strongSelf->_endedByPeer) || relink) && strongSelf->_raceSessions.count) {
                // A forced disconnect also drops all of macOS's services on this device; do it only when we initiated the
                // connection, when handing the headphones back to macOS, when recovering from a deadlocked media stall, or always
                // when the link is to be rebuilt.
                // Not when the headphones ended the session themselves (powering off, switching to another device): the link is theirs to keep or drop
                [strongSelf->_raceSessions[0] cancelConnection:strongSelf->_uuid];
                BBLog(@"Requested baseband disconnect");
            }
        }
        if (strongSelf->_handToSystem && strongSelf->_uuid && strongSelf->_raceSessions.count) {
            // Hand back to macOS: after disconnecting, we initiate one ordinary connection (no channel grabbing) and bluetoothd
            // connects A2DP/HFP/AVRCP as usual
            [strongSelf reconnectForSystem:0];
            return;
        }
        if (strongSelf->_exitCode == SourceExitRelink && strongSelf->_uuid && strongSelf->_raceSessions.count) {
            [strongSelf finishWhenLinkDown:mach_absolute_time()];
            return;
        }
        [strongSelf finishTeardown];
    }];
}

// The next session must not get the same link again, with whatever priority the controller gave it. Asked often: the headphones
// or bluetoothd can bring a new link up within a few hundred ms. Only state 0 proves the ACL is gone (not -1 on XPC error or a
// transient state while tearing down)
- (void)finishWhenLinkDown:(uint64_t)since {
    double waited = BBTicksToSeconds(mach_absolute_time() - since);
    int64_t state = [_raceSessions[0] linkStateForAddress:_address];
    BOOL down = state == 0;
    if (!down && waited < kRelinkMaxWaitSeconds) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self finishWhenLinkDown:since]; });
        return;
    }
    if (down) BBLog(@"The link is down after %.0f ms, connecting again on a new one", waited * 1000);
    else if (state < 0) BBLog(@"Could not confirm the link went down after %.0f s (bluetoothd state %lld): continuing anyway, its priority may be the old one", waited, state);
    else BBLog(@"The link is still not down after %.0f s (bluetoothd state %lld): something else keeps it, so its priority may be the old one", waited, state);
    [self finishTeardown];
}

- (void)reconnectForSystem:(int)checks {
    if (_device.isConnected && checks < 50) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self reconnectForSystem:checks + 1]; });
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        BBLog(@"Asking macOS to reconnect the headphones");
        [self->_raceSessions[0] connectDevice:self->_uuid];
        // Give the connection request time to arrive; disconnecting the XPC session afterwards does not affect the system's own connection
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self finishTeardown]; });
    });
}

- (void)finishTeardown {
    int code = _exitCode;
    void (^termination)(int) = _terminationHandler;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        // Disconnect the XPC sessions only after the close/disconnect messages sent above have arrived
        for (ClassicSession *session in self->_raceSessions) [session invalidate];
        [self->_mediaSession invalidate];
        [self->_handsfreeSession invalidate];
        [self->_avrcpSession invalidate];
        [self->_commandLink close];
        [self->_commandSession invalidate];
        if (termination) termination(code);
        else exit(code);
    });
}

@end
