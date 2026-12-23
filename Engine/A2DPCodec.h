// A2DPCodec: common interface for A2DP codecs. One subclass per codec (built-in SBC, AAC, aptX, aptX HD, LDAC, LHDC V5, SSC; codec plugins can
// also be linked in), responsible for: recognizing the codec information element declared by a headphone endpoint, listing the
// sample rates it supports, building the configuration for SET_CONFIGURATION from the sample rate and user options, and creating
// the encoder once the media channel is open (MTU known). The encoder turns PCM into complete media packets that can be written
// straight to the media channel (including the RTP header when needed).
// Plugin model: each codec registers in its own +load and declares its own vendor, default priority, bitrate tiers, etc.; the
// rest of the engine, the app and the CLI know codecs only through these declarations and hard-code none of them.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NSString *CodecID NS_TYPED_EXTENSIBLE_ENUM;
extern CodecID const CodecIDSBC NS_SWIFT_NAME(sbc);           // @"sbc"
extern CodecID const CodecIDAAC NS_SWIFT_NAME(aac);           // @"aac"
extern CodecID const CodecIDAptX NS_SWIFT_NAME(aptX);          // @"aptx"
extern CodecID const CodecIDAptXHD NS_SWIFT_NAME(aptXHD);        // @"aptx-hd"
extern CodecID const CodecIDLDAC NS_SWIFT_NAME(ldac);          // @"ldac"
extern CodecID const CodecIDLHDCV5 NS_SWIFT_NAME(lhdcV5);       // @"lhdc-v5"
extern CodecID const CodecIDSSC NS_SWIFT_NAME(ssc);           // @"ssc"

// Bitrate tier: declared by the codec itself; the Settings page, menu and CLI list tiers from it. Adaptive tiers move between minimumKbps and the cap according to the link
@interface CodecPreset : NSObject
@property (nonatomic, readonly) NSInteger identifier;  // Stored in settings; unique within a codec and stable across versions
@property (nonatomic, readonly, getter=isAdaptive) BOOL adaptive;
@property (nonatomic, readonly) double kbps;           // Nominal bitrate for the 48k family (the cap for adaptive tiers)
@property (nonatomic, readonly) double kbps44;         // Nominal bitrate for the 44.1k family
@property (nonatomic, readonly) double minimumKbps;    // Floor for adaptive tiers; same as kbps for fixed tiers
+ (instancetype)presetWithID:(NSInteger)identifier kbps:(double)kbps kbps44:(double)kbps44;
+ (instancetype)adaptivePresetWithID:(NSInteger)identifier kbps:(double)kbps kbps44:(double)kbps44 minimumKbps:(double)minimumKbps;
// For codecs whose bitrates depend on the sample rate itself, not only on its family (SSC): nominal bitrate (kbps) by sample rate (Hz).
// kbps and kbps44 are then the one at the highest rate
+ (instancetype)presetWithID:(NSInteger)identifier kbpsBySampleRate:(NSDictionary<NSNumber *, NSNumber *> *)kbps;
+ (instancetype)adaptivePresetWithID:(NSInteger)identifier kbpsBySampleRate:(NSDictionary<NSNumber *, NSNumber *> *)kbps minimumKbps:(double)minimumKbps;
// Nominal bitrate at a sample rate; rate 0 means the 48k family (the highest rate for presets with bitrates by sample rate)
- (double)kbpsAtSampleRate:(double)rate NS_SWIFT_NAME(kbps(atSampleRate:));
@end

// User options (app settings), passed in at the start of each session
@interface CodecOptions : NSObject <NSCopying>
// Codec priority, highest first; codecs not in the list are not used. Defaults to each codec's declared rank
@property (nonatomic, copy) NSArray<CodecID> *priority;
// Codec chosen by the user for this device; used first when the headphones support it, nil means auto
@property (nonatomic, copy, nullable) CodecID preferredCodec;
// Bitrate tier chosen per codec (CodecPreset identifier); codecs without a choice use their defaultPresetID
@property (nonatomic, copy) NSDictionary<CodecID, NSNumber *> *presets;
// Highest bitrate (kbps) per codec these headphones can take, found at runtime (see A2DPEncoder mediaStalled), stored per device and passed back; codecs without an entry follow the spec
@property (nonatomic, copy) NSDictionary<CodecID, NSNumber *> *maxKbps;
// AAC target bitrate (bit/s); 0 means auto: at most 320k and one frame fits in one media packet
@property (nonatomic) NSInteger aacBitrate;
// AAC uses per-frame capped variable bitrate (default YES; the headphones must support it); NO means constant bitrate
@property (nonatomic) BOOL aacVBR;
// SBC uses dual channel with a high bitpool (known as SBC XQ, about 450–550 kbps); falls back to high-quality joint stereo when the headphones do not support dual channel
@property (nonatomic) BOOL sbcXQ;
// SBC and AAC automatically lower the bitrate when the link is congested and raise it again later (BitrateAdapter, default YES); the maximum still follows the settings above
@property (nonatomic) BOOL sbcAdaptive;
@property (nonatomic) BOOL aacAdaptive;
// Maximum sample rate (Hz); 0 means no limit
@property (nonatomic) double maxSampleRate;
// The user fixed the sample rate (default NO): codecs with a sample rate of their own (A2DPCodec preferredSampleRateAmong:capability:) follow it too
@property (nonatomic) BOOL fixedSampleRate;
// Target Bluetooth device address, filled in by A2DPSource so adaptive bitrate backoff state is scoped per device
@property (nonatomic, copy, nullable) NSString *deviceAddress;
+ (NSArray<CodecID> *)defaultPriority;
@end

// Chosen configuration: the codec information element for SET_CONFIGURATION and the matching stream parameters
@interface CodecConfiguration : NSObject
@property (nonatomic, readonly) CodecID codec;
@property (nonatomic, readonly) NSData *element;      // Starts at the media type byte
@property (nonatomic, readonly) double sampleRate;
@property (nonatomic, readonly) int bitsPerSample;    // Effective bit depth of the codec (for display); 0 means not applicable (AAC)
@property (nonatomic, readonly) double nominalKbps;   // Nominal bitrate (for display; varies with adaptive bitrate and AAC VBR)
@property (nonatomic, readonly) NSString *summary;    // Short description for logs
// Codec-private parameters (e.g. SBC bitpool), interpreted by each subclass
@property (nonatomic, readonly, nullable) NSDictionary *parameters;
- (instancetype)initWithCodec:(CodecID)codec element:(NSData *)element sampleRate:(double)rate bitsPerSample:(int)bits
                   nominalKbps:(double)kbps summary:(NSString *)summary parameters:(nullable NSDictionary *)parameters;
@end

// One codec declared by the headphones (one Sink endpoint), for UI display and caching. When read from the cache it is re-recognized against the current registry (a codec plugin takes effect as soon as it is built in)
@interface RemoteCodec : NSObject <NSSecureCoding>
@property (nonatomic, readonly, nullable) CodecID codec;  // Implemented codec; nil if not implemented
@property (nonatomic, readonly) NSString *name;         // Display name; the codec ID for unimplemented codecs (e.g. D7/AD)
@property (nonatomic, readonly) NSArray<NSNumber *> *sampleRates;  // Sample rates we can stream
@property (nonatomic, readonly) NSData *element;
- (instancetype)initWithCodec:(nullable CodecID)codec name:(NSString *)name sampleRates:(NSArray<NSNumber *> *)rates element:(NSData *)element;
@end

// Encoder: takes framesPerCall frames of PCM per call and returns zero or more complete media packets. Called only on the streaming thread,
// or by MediaStreamer on the caller's thread while the streaming thread is held off (replaceEncoderWith:, applyConfiguration: etc.)
@protocol A2DPEncoder <NSObject>
@property (nonatomic, readonly) size_t framesPerCall;
// Current target bitrate (kbps); changes with adaptive bitrate
@property (nonatomic, readonly) double bitrateKbps;
// pcm: framesPerCall frames of 24-bit little-endian interleaved stereo (6 bytes per frame). Returns nil with a reason on error
- (nullable NSArray<NSData *> *)encode:(const uint8_t *)pcm error:(NSString *_Nullable *_Nullable)error;
@optional
// Before each encode the streamer reports how many packets are still queued and not yet written to the media channel (for adaptive bitrate).
// Only for encoders that do not implement tickAdaptiveBitrate:queueDepth: (the streamer never calls both)
- (void)reportQueueDepth:(NSUInteger)depth;
// Adaptive bitrate on the wall clock: the streamer calls this on the streaming thread on every pump (about every 2 ms), also while the
// media channel is blocked and nothing is encoded, with the wall-clock seconds since the previous call (capped at 0.25) and the current
// queue depth (packets, as for reportQueueDepth:; 0 during the warm-up after start). An encoder implementing it gets no reportQueueDepth:
// calls and must no longer advance its adaptive bitrate by encoded audio duration, so congestion step-downs, step-up backoff and braces
// keep running while the link is stalled
- (void)tickAdaptiveBitrate:(double)dt queueDepth:(NSUInteger)depth;
// Adaptive encoders: hold one tier lower for this long, ahead of radio activity known to be coming (BitrateAdapter braceFor:)
- (void)braceFor:(double)seconds;
// Adaptive encoders: the radio conditions improved (Wi-Fi left 2.4 GHz or went off) or the user changed the bitrate settings, so
// forget earlier failed raises and try higher tiers again (BitrateAdapter restartProbing)
- (void)restartAdaptiveBitrate;
// RTP sequence number and timestamp of the next packet. When the encoder is replaced while streaming (MediaStreamer replaceEncoderWith:) the new encoder continues counting from the old one, so the headphones do not see packet loss or reordering
@property (nonatomic) uint16_t rtpSequence;
@property (nonatomic) uint32_t rtpTimestamp;
// Called on the streaming thread when the media channel cannot take data for several seconds (headphones stopped receiving). If the encoder decides the headphones cannot take the current bitrate, return the highest bitrate (kbps) to use from now on,
// otherwise return 0 (e.g. for some codecs the frame length varies with bitrate and the headphones cannot take overly long frames)
- (double)mediaStalled;
// When only codec parameters change while streaming (configuration bytes unchanged), first ask the encoder whether it can switch in place: YES means no new encoder is needed (for some codecs a new encoder resets the encoding state)
- (BOOL)applyConfiguration:(CodecConfiguration *)configuration;
// When the effective outgoing MTU changes while streaming (e.g. Wi-Fi switching between 2.4 GHz and 5 GHz), first ask the encoder whether it can adjust in place without resetting encoding state
- (BOOL)applyOutMTU:(uint16_t)outMTU;
@end

@interface A2DPCodec : NSObject
@property (nonatomic, readonly) CodecID identifier;
@property (nonatomic, readonly) NSString *displayName;
// Codec registration: each codec (including plugins) calls this in its own +load (+load is not inherited; subclasses must write their own)
+ (void)registerCodecClass:(Class)codecClass;
// All registered codecs, sorted by rank ascending
+ (NSArray<A2DPCodec *> *)allCodecs;
+ (nullable A2DPCodec *)codecWithID:(CodecID)identifier NS_SWIFT_NAME(codec(id:));
// Recognize which implemented codec a codec information element belongs to (the media codec service category content, starting at the media type byte)
+ (nullable A2DPCodec *)codecForElement:(NSData *)element NS_SWIFT_NAME(codec(element:));
// For logs: describe any codec information element (including unimplemented vendor codecs)
+ (NSString *)describeElement:(NSData *)element;
// Display name of a codec information element: implemented codecs use their own name, others the codec ID (hex; vendor codecs e.g. D7/AD)
+ (NSString *)nameForElement:(NSData *)element;
// One entry per implemented codec that recognizes the element (matchesElement:), in rank order: a Sink endpoint (SEID) may be
// shared by several codecs that use the same codec information element. An element no implemented codec recognizes gives
// one unimplemented entry (codec nil, named by its codec ID)
+ (NSArray<RemoteCodec *> *)remoteCodecsForElement:(NSData *)element;
// The first of remoteCodecsForElement: (kept for callers that need a single entry, e.g. codec plugins)
+ (RemoteCodec *)remoteCodecForElement:(NSData *)element;

// Declared by subclasses (the UI, settings and CLI look only at these)
@property (nonatomic, readonly) NSInteger rank;        // Default priority, lower first
// Clearly better than the AAC built into macOS: auto mode takes over when the headphones support it
@property (nonatomic, readonly, getter=isPremium) BOOL premium;
// Not yet verified across enough real headphones and firmware: the UI labels it Experimental; default NO
@property (nonatomic, readonly, getter=isExperimental) BOOL experimental;
// Selectable bitrate tiers (adaptive tiers first, the rest from high to low); empty means no tiers (constant bitrate, or separate settings as with AAC and SBC)
@property (nonatomic, readonly) NSArray<CodecPreset *> *presets;
@property (nonatomic, readonly) NSInteger defaultPresetID;
// About page credits: encoder origin, authors and license (English, shown as is, no trademarks); codecs with the same origin are merged into one line
@property (nonatomic, readonly, nullable) NSString *credit;
// Trademark notice for the codec name (English), placed in the notice at the bottom of the About page; each sentence is listed once
@property (nonatomic, readonly, nullable) NSString *trademark;
// Upstream project link attached to the credit line (project homepage, not a pinned commit; see third-party notices for exact versions); none for system-provided or private codecs
@property (nonatomic, readonly, nullable) NSURL *creditURL;
// Start and end colors of the badge gradient (0xRRGGBB)
@property (nonatomic, readonly) NSArray<NSNumber *> *badgeColors;
// Codec information element declaring all of our capabilities (starting at the media type byte): the UI lists sample rates and bit depths from it, and the CLI codectest runs through it offline
@property (nonatomic, readonly) NSData *fullCapabilityElement;
- (nullable CodecPreset *)presetWithID:(NSInteger)identifier;
// Bitrate tier chosen for this codec in options (the default tier if none chosen or it no longer exists); nil for codecs without tiers
- (nullable CodecPreset *)presetForOptions:(CodecOptions *)options;

// Implemented by subclasses
- (BOOL)matchesElement:(NSData *)element;
// Sample rates declared in the capability element that we can stream (ascending)
- (NSArray<NSNumber *> *)sampleRatesInCapability:(NSData *)element;
// The sample rate this codec wants whatever the source's, out of rates (the ones in the capability element the settings allow); 0, the
// default, follows the source (A2DPBestSampleRate). For codecs whose quality is tied to a sample rate: SSC has more than twice the
// bitrate at 96 kHz that it has at 44.1 or 48 kHz, which is worth more than sparing the source a resampling
- (double)preferredSampleRateAmong:(NSArray<NSNumber *> *)rates capability:(NSData *)element NS_SWIFT_NAME(preferredSampleRate(among:capability:));
// Build a configuration for a sample rate; nil when the headphone capabilities do not allow it
- (nullable CodecConfiguration *)configurationForCapability:(NSData *)element sampleRate:(double)rate options:(CodecOptions *)options;
// Called before configuring the headphones: whether the encoder itself can be opened (e.g. a codec library that needs initialization); default YES
- (BOOL)prepareWithError:(NSString *_Nullable *_Nullable)error;
// Effective media channel outgoing MTU to hand to the encoder. When prefer2DH5 is YES (e.g. Wi-Fi active on 2.4 GHz),
// defaults to capping at kA2DP2DH5L2CAPMTU so each media SDU fits in a single 2-DH5 baseband slot instead of fragmenting
// across multiple 2.4 GHz TX opportunities; codecs whose packet size is fixed or requires a larger MTU override this
- (uint16_t)effectiveMTUForOutMTU:(uint16_t)outMTU prefer2DH5:(BOOL)prefer2DH5;
// Short packets while a Bluetooth LE pointer shares the radio (A2DPBLEHIDCoexActiveCached, GitHub issue #18): the effective
// MTU to use instead of outMTU (already capped by effectiveMTUForOutMTU:prefer2DH5:) so each media SDU fits a 2-DH3 baseband
// packet (2.5 ms on air instead of 3.75 ms for 2-DH5), or outMTU itself when this codec should not be capped. The default
// keeps outMTU: codecs whose packet size is fixed (LDAC), that send one access unit per packet (AAC), or plugins that do not
// override it are left alone. An override returns kA2DP2DH3L2CAPMTU only when a packet that size still carries a whole number
// of frames and at least kA2DPShortPacketMinSamples samples, never more than outMTU
- (uint16_t)shortPacketMTUForOutMTU:(uint16_t)outMTU configuration:(CodecConfiguration *)configuration;
// Create the encoder after the media channel is open; outMTU is the media channel's outgoing MTU
- (nullable id<A2DPEncoder>)encoderForConfiguration:(CodecConfiguration *)configuration outMTU:(uint16_t)outMTU
                                             options:(CodecOptions *)options error:(NSString *_Nullable *_Nullable)error;
@end

// Largest L2CAP SDU payload that fits in a single Bluetooth EDR 2-DH5 packet (679 B ACL payload minus 4 B L2CAP header)
static const uint16_t kA2DP2DH5L2CAPMTU = 675;
// Largest L2CAP SDU payload that fits in a single Bluetooth EDR 2-DH3 packet (367 B ACL payload minus 4 B L2CAP header): 3
// slots plus the 1-slot reply, 2.5 ms on air, short enough for the gaps a 7.5 ms Bluetooth LE mouse leaves
static const uint16_t kA2DP2DH3L2CAPMTU = 363;
// Fewest samples (per channel) a 2-DH3 packet must carry for the cap to apply: 256 is what LDAC already sends per packet at its
// highest tier (2 frames of 128), so short packets never go out more often than the link already handles; below that the
// extra packets cost more airtime than the shorter ones save
static const size_t kA2DPShortPacketMinSamples = 256;

// YES when the Mac's Wi-Fi interface is powered on and associated on a 2.4 GHz channel (shares the 2.4 GHz ISM band with Bluetooth)
BOOL A2DPWiFiOn24GHz(void);
// Lock-free cached result of the last A2DPWiFiOn24GHz() query, safe to call on real-time streaming queues; NO until the first
// query (it never queries CoreWLAN itself)
BOOL A2DPWiFiOn24GHzCached(void);
// Privacy-safe Wi-Fi band/width summary for logs (e.g. "2.4 GHz (20 MHz)", "5 GHz (80 MHz)", "not connected", "off"; no SSID, BSSID or channel number)
NSString *A2DPWiFiSummary(void);
// How much Wi-Fi competes with Bluetooth for the radio: 0 on 2.4 GHz, 1 on 5 or 6 GHz, 2 off or not connected; -1 when not known
// (no interface, or connected on a band not reported, which happens briefly while roaming). Higher leaves Bluetooth more airtime
int A2DPWiFiCoexistenceRank(void);

// RTP header (RFC 3550, 12 bytes, network byte order): V=2, no padding/extension/CSRC
static const size_t kRTPHeaderBytes = 12;
static const uint8_t kRTPPayloadType = 96;
void A2DPWriteRTPHeader(uint8_t *p, uint16_t sequence, uint32_t timestamp, uint32_t ssrc, BOOL marker);

// Pick a sample rate: use desired if it is in rates; otherwise, within the same family (44.1/88.2 or 48/96), the highest rate not above desired,
// or failing that the lowest rate above it; when strict, do not cross families (return 0), otherwise when crossing families prefer 48k, then the highest
double A2DPBestSampleRate(NSArray<NSNumber *> *rates, double desired, BOOL strict);

// Helpers for codec information elements
uint32_t A2DPReadLE32(const uint8_t *p);
uint16_t A2DPReadLE16(const uint8_t *p);
// Vendor codec element: [media type, 0xFF, vendor ID(4, little-endian), codec ID(2, little-endian), ...]
BOOL A2DPIsVendorElement(NSData *element, uint32_t vendor, uint16_t codec, size_t minimumLength);
// Key scoping adaptive bitrate backoff state to a codec and (when streaming to real headphones) its device address
NSString *A2DPGuardKey(CodecID codec, CodecOptions *_Nullable options);

NS_ASSUME_NONNULL_END
