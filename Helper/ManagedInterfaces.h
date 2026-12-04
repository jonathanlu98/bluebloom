// Suppress / restore logic for the peer-to-peer Wi-Fi interfaces managed by the Blue Bloom AWDL helper
// (awdl0, nan0). Interface access goes through InterfaceOps so the logic can be tested without root.
#ifndef BLUEBLOOM_MANAGED_INTERFACES_H
#define BLUEBLOOM_MANAGED_INTERFACES_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    const char *name;
    // Bring the interface back up when suppression ends even if it was down when suppression began
    bool restoreAlwaysUp;
    // IFF_UP state snapshotted when suppression began (false if the interface did not exist)
    bool wasUp;
} ManagedInterface;

typedef struct {
    // Reads interface flags; returns false if the interface does not exist or cannot be queried
    bool (*getFlags)(void *ctx, const char *name, short *flags);
    // Writes interface flags; returns false on failure
    bool (*setFlags)(void *ctx, const char *name, short flags);
    // Returns the interface index, or 0 if the interface does not exist
    unsigned int (*nameToIndex)(void *ctx, const char *name);
    void *ctx;
} InterfaceOps;

// Bit i of an interface mask refers to entry i of the managed interface table (at most 32 entries)
#define kManagedInterfaceMaxCount 32
#define kAllManagedInterfaces UINT32_MAX

// Brings an interface up or down. Returns true on success or if it is already in that state.
bool ManagedInterfaceSetUp(const InterfaceOps *ops, const char *name, bool up);

// Suppression 0 -> >0: snapshots each existing interface's IFF_UP state into wasUp, then brings it down
void ManagedInterfacesBeginSuppression(ManagedInterface *ifs, size_t count, const InterfaceOps *ops);

// Brings down every interface in mask that is currently up
void ManagedInterfacesPushDown(const ManagedInterface *ifs, size_t count, const InterfaceOps *ops, uint32_t mask);

// Suppression >0 -> 0 (or shutdown while suppressing): brings an interface back up if restoreAlwaysUp or wasUp,
// then clears wasUp. An interface that was down when suppression began is never forced up unless restoreAlwaysUp.
void ManagedInterfacesEndSuppression(ManagedInterface *ifs, size_t count, const InterfaceOps *ops);

// Parses a buffer of PF_ROUTE messages and returns the mask of managed interfaces reported with IFF_UP in RTM_IFINFO.
// Interface indexes are resolved per call so interfaces that appear after startup (e.g. nan0) are caught.
uint32_t ManagedInterfacesParseRouteMessages(const uint8_t *buf, size_t len, const ManagedInterface *ifs, size_t count,
                                             const InterfaceOps *ops);

#endif
