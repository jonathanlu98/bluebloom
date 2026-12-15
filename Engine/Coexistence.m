#import "Coexistence.h"
#import "A2DPCodec.h"
#import "BBExperiments.h"
#include <IOKit/IOKitLib.h>
#include <IOKit/hid/IOHIDKeys.h>
#include <IOKit/hid/IOHIDUsageTables.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdatomic.h>
#import "BBLog.h"

static _Atomic int gBLEHIDCoexCache = 0;  // 1 while a Bluetooth LE pointer was seen within kA2DPBLEHIDCoexHoldSeconds
static os_unfair_lock gCensusLock = OS_UNFAIR_LOCK_INIT;
static uint64_t gLastPointerTicks;  // gCensusLock: when a census last found a Bluetooth LE pointer (0 never)

typedef NS_ENUM(int, HIDTransportKind) {
    HIDTransportOther,
    HIDTransportBLE,
    HIDTransportClassic,
};

// The registry spells it "Bluetooth Low Energy" on some releases and "BluetoothLowEnergy" (kIOHIDTransportBluetoothLowEnergyValue)
// on others: compare without spaces and case
static HIDTransportKind TransportKind(CFTypeRef value) {
    if (!value || CFGetTypeID(value) != CFStringGetTypeID()) return HIDTransportOther;
    NSString *normalized = [[(__bridge NSString *)value stringByReplacingOccurrencesOfString:@" " withString:@""] lowercaseString];
    if ([normalized isEqualToString:[@kIOHIDTransportBluetoothLowEnergyValue lowercaseString]]) return HIDTransportBLE;
    if ([normalized isEqualToString:[@kIOHIDTransportBluetoothValue lowercaseString]]) return HIDTransportClassic;
    return HIDTransportOther;
}

static BOOL ReadInt(CFTypeRef value, long long *result) {
    if (!value || CFGetTypeID(value) != CFNumberGetTypeID()) return NO;
    return CFNumberGetValue((CFNumberRef)value, kCFNumberLongLongType, result);
}

static void NoteUsage(long long page, long long usage, BOOL *pointer, BOOL *keyboard) {
    if (page != kHIDPage_GenericDesktop) return;
    if (usage == kHIDUsage_GD_Pointer || usage == kHIDUsage_GD_Mouse) *pointer = YES;
    if (usage == kHIDUsage_GD_Keyboard || usage == kHIDUsage_GD_Keypad) *keyboard = YES;
}

static CFTypeRef CopyProperty(io_registry_entry_t entry, const char *key) {
    CFStringRef name = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    if (!name) return NULL;
    CFTypeRef value = IORegistryEntryCreateCFProperty(entry, name, kCFAllocatorDefault, 0);
    CFRelease(name);
    return value;
}

enum { kHIDKindPointer = 1, kHIDKindKeyboard = 2, kHIDKindSeen = 4 };

A2DPHIDCensus A2DPBluetoothHIDCensus(void) {
    A2DPHIDCensus census = { 0, 0, 0, 0 };
    io_iterator_t iterator = IO_OBJECT_NULL;
    // IOServiceGetMatchingServices consumes the matching dictionary
    kern_return_t result = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOHIDDeviceKey), &iterator);
    if (result != KERN_SUCCESS) {
        BBLog(@"Bluetooth HID census: I/O Registry lookup failed (kern_return %d)", result);
    } else {
        // A device that publishes several HID interfaces (a keyboard with consumer keys, a mouse with a vendor interface)
        // counts once: its interfaces are gathered under its location ID, or under the registry entry ID of the interface when
        // it has none (or the 0 placeholder), in separate namespaces so the two can never collide. Used only here to tell
        // devices apart, never stored or logged. Kinds are counted per device afterwards
        NSMutableDictionary<NSString *, NSNumber *> *devices = [NSMutableDictionary dictionary];
        io_service_t service;
        while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
            @autoreleasepool {
                CFTypeRef transport = CopyProperty(service, kIOHIDTransportKey);
                HIDTransportKind kind = TransportKind(transport);
                if (transport) CFRelease(transport);
                if (kind != HIDTransportOther) {
                    BOOL pointer = NO, keyboard = NO;
                    long long page = 0, usage = 0;
                    CFTypeRef primaryPage = CopyProperty(service, kIOHIDPrimaryUsagePageKey);
                    CFTypeRef primaryUsage = CopyProperty(service, kIOHIDPrimaryUsageKey);
                    if (ReadInt(primaryPage, &page) && ReadInt(primaryUsage, &usage)) NoteUsage(page, usage, &pointer, &keyboard);
                    if (primaryPage) CFRelease(primaryPage);
                    if (primaryUsage) CFRelease(primaryUsage);
                    CFTypeRef pairs = CopyProperty(service, kIOHIDDeviceUsagePairsKey);
                    if (pairs && CFGetTypeID(pairs) == CFArrayGetTypeID()) {
                        for (id pair in (__bridge NSArray *)pairs) {
                            if (![pair isKindOfClass:NSDictionary.class]) continue;
                            NSDictionary *entry = pair;
                            CFTypeRef pairPage = (__bridge CFTypeRef)entry[@kIOHIDDeviceUsagePageKey];
                            CFTypeRef pairUsage = (__bridge CFTypeRef)entry[@kIOHIDDeviceUsageKey];
                            if (ReadInt(pairPage, &page) && ReadInt(pairUsage, &usage)) NoteUsage(page, usage, &pointer, &keyboard);
                        }
                    }
                    if (pairs) CFRelease(pairs);
                    long long location = 0;
                    CFTypeRef locationValue = CopyProperty(service, kIOHIDLocationIDKey);
                    BOOL hasLocation = ReadInt(locationValue, &location);
                    if (locationValue) CFRelease(locationValue);
                    NSString *device = nil;
                    uint64_t entryID = 0;
                    if (hasLocation && location != 0) {
                        device = [NSString stringWithFormat:@"%d/loc/%llx", kind, (unsigned long long)location];
                    } else if (IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS) {
                        device = [NSString stringWithFormat:@"%d/id/%llx", kind, entryID];
                    } else {
                        // Neither identifies it: count the interface on its own rather than merge it with an unrelated one
                        device = [NSString stringWithFormat:@"%d/n/%lu", kind, (unsigned long)devices.count];
                    }
                    int flags = devices[device].intValue | kHIDKindSeen | (pointer ? kHIDKindPointer : 0) | (keyboard ? kHIDKindKeyboard : 0);
                    devices[device] = @(flags);
                }
            }
            IOObjectRelease(service);
        }
        IOObjectRelease(iterator);
        NSString *classicPrefix = [NSString stringWithFormat:@"%d/", HIDTransportClassic];
        for (NSString *device in devices) {
            int flags = devices[device].intValue;
            if ([device hasPrefix:classicPrefix]) {
                census.classicHID++;
                continue;
            }
            if (flags & kHIDKindPointer) census.bleMice++;
            if (flags & kHIDKindKeyboard) census.bleKeyboards++;
            if (!(flags & (kHIDKindPointer | kHIDKindKeyboard))) census.bleOther++;
        }
    }
    // The clock read, the hold window and the cached flag change together under the lock, so censuses on several threads
    // (Coexistence.h) cannot store an older result over a newer one
    os_unfair_lock_lock(&gCensusLock);
    uint64_t now = mach_absolute_time();
    if (census.bleMice > 0) gLastPointerTicks = now;
    BOOL active = gLastPointerTicks != 0 && BBTicksToSeconds(now - gLastPointerTicks) < kA2DPBLEHIDCoexHoldSeconds;
    atomic_store_explicit(&gBLEHIDCoexCache, active ? 1 : 0, memory_order_relaxed);
    os_unfair_lock_unlock(&gCensusLock);
    return census;
}

BOOL A2DPBLEHIDCoexActiveCached(void) {
    return atomic_load_explicit(&gBLEHIDCoexCache, memory_order_relaxed) == 1;
}

NSString *A2DPHIDCensusSummary(A2DPHIDCensus census) {
    return [NSString stringWithFormat:@"BLE pointer %d, BLE keyboard %d, BLE other %d, Classic HID %d", census.bleMice,
            census.bleKeyboards, census.bleOther, census.classicHID];
}

BOOL A2DPSlowRecoveryCached(void) {
    return [BBExperiments shared].slowABR || A2DPWiFiOn24GHzCached() || A2DPBLEHIDCoexActiveCached();
}

uint16_t A2DPEffectiveMTU(A2DPCodec *codec, CodecConfiguration *configuration, uint16_t outMTU, BOOL wifiOn24GHz, BOOL blePointer) {
    uint16_t mtu = [codec effectiveMTUForOutMTU:outMTU prefer2DH5:wifiOn24GHz];
    if (!blePointer || !configuration || ![BBExperiments shared].shortPackets) return mtu;
    uint16_t shortMTU = [codec shortPacketMTUForOutMTU:mtu configuration:configuration];
    return shortMTU > 0 && shortMTU < mtu ? shortMTU : mtu;
}
