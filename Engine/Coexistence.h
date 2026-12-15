// Coexistence: what else shares the Bluetooth radio with the stream, for adaptive bitrate and packet sizing (GitHub issue #18).
// A Bluetooth LE mouse or keyboard polled every 7.5 ms / 15 ms gets the radio ahead of our A2DP link: bluetoothd marks LE HID
// links high priority (enableLEHIDHighPriority) and, with the headphones' link taken over by us, nothing marks ours. The free
// stretches left between their connection events are often shorter than one 2-DH5 packet (3.75 ms), so long packets wait
// and are retransmitted, and an adaptive bitrate that steps back up a few seconds after the user stops moving the mouse
// stutters again the moment it moves.
// Detection is read only and needs no permission: it lists the HID devices in the I/O Registry and reads their transport and
// usage properties. No HID device is opened (so no Input Monitoring prompt), and no address, serial number or name is read.
// The census runs on the main thread (or any thread that is not real time), about every 5 s while streaming; the media
// thread only reads the cached flag below.

#import <Foundation/Foundation.h>

@class A2DPCodec, CodecConfiguration;

NS_ASSUME_NONNULL_BEGIN

// Counts of connected Bluetooth HID devices, by kind. A device that declares both a pointer and a keyboard usage (some
// receivers and combo keyboards) counts in both. Nothing here identifies a device
typedef struct {
    int bleMice;        // Bluetooth LE HID devices with a pointer or mouse usage
    int bleKeyboards;   // Bluetooth LE HID devices with a keyboard or keypad usage
    int bleOther;       // other Bluetooth LE HID devices (remotes, game controllers, consumer controls only)
    int classicHID;     // Bluetooth Classic (BR/EDR) HID devices of any kind
} A2DPHIDCensus;

// Seconds the coexistence flag stays set after the last census that found a Bluetooth LE pointer: LE mice drop their link
// when idle for a while and reconnect on the next movement, and the flag should not flip (and the packet size change) each time
static const double kA2DPBLEHIDCoexHoldSeconds = 60;

// Lists the connected Bluetooth HID devices and updates the cached coexistence flag. Not on the real-time media thread
A2DPHIDCensus A2DPBluetoothHIDCensus(void);
// Lock-free: whether the last census (or one within kA2DPBLEHIDCoexHoldSeconds) found a Bluetooth LE pointer or mouse, the
// devices that keep the radio busiest. NO before the first census. Safe on the real-time media thread
BOOL A2DPBLEHIDCoexActiveCached(void);
// Privacy-safe summary for logs and diagnostics, e.g. "BLE pointer 1, BLE keyboard 1, BLE other 0, Classic HID 0"
NSString *A2DPHIDCensusSummary(A2DPHIDCensus census);

// Slow adaptive bitrate recovery (BitrateAdapter for SBC/AAC, ldac_a2dp_set_slow_recovery for LDAC): wait longer before
// trying a higher tier and much longer after a failed attempt, so the bitrate does not bounce between two tiers. On when Wi-Fi
// is on 2.4 GHz, when a Bluetooth LE pointer is connected, or always with the slow-abr experiment. Lock-free: safe on the
// real-time media thread
BOOL A2DPSlowRecoveryCached(void);

// Effective outgoing MTU for an encoder of this configuration on a media channel of outMTU: the codec's 2-DH5 cap on 2.4 GHz
// Wi-Fi, then its 2-DH3 cap while a Bluetooth LE pointer shares the radio, unless the short-packets experiment is off. Never above
// outMTU; the codec decides whether a cap applies
uint16_t A2DPEffectiveMTU(A2DPCodec *codec, CodecConfiguration *_Nullable configuration, uint16_t outMTU, BOOL wifiOn24GHz, BOOL blePointer);

NS_ASSUME_NONNULL_END
