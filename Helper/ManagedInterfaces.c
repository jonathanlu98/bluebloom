#include "ManagedInterfaces.h"

#include <net/if.h>
#include <net/route.h>
#include <string.h>

bool ManagedInterfaceSetUp(const InterfaceOps *ops, const char *name, bool up) {
    short flags = 0;
    if (!ops->getFlags(ops->ctx, name, &flags)) return false;
    bool isUp = (flags & IFF_UP) != 0;
    if (isUp == up) return true;
    if (up) {
        flags |= IFF_UP;
    } else {
        flags &= ~IFF_UP;
    }
    return ops->setFlags(ops->ctx, name, flags);
}

void ManagedInterfacesBeginSuppression(ManagedInterface *ifs, size_t count, const InterfaceOps *ops) {
    // Snapshot every interface first so the restore decision reflects the state before any change
    for (size_t i = 0; i < count; i++) {
        short flags = 0;
        ifs[i].wasUp = ops->getFlags(ops->ctx, ifs[i].name, &flags) && (flags & IFF_UP) != 0;
    }
    ManagedInterfacesPushDown(ifs, count, ops, kAllManagedInterfaces);
}

void ManagedInterfacesPushDown(const ManagedInterface *ifs, size_t count, const InterfaceOps *ops, uint32_t mask) {
    for (size_t i = 0; i < count && i < kManagedInterfaceMaxCount; i++) {
        if (mask & (UINT32_C(1) << i)) ManagedInterfaceSetUp(ops, ifs[i].name, false);
    }
}

void ManagedInterfacesEndSuppression(ManagedInterface *ifs, size_t count, const InterfaceOps *ops) {
    for (size_t i = 0; i < count; i++) {
        if (ifs[i].restoreAlwaysUp || ifs[i].wasUp) ManagedInterfaceSetUp(ops, ifs[i].name, true);
        ifs[i].wasUp = false;
    }
}

uint32_t ManagedInterfacesParseRouteMessages(const uint8_t *buf, size_t len, const ManagedInterface *ifs, size_t count,
                                             const InterfaceOps *ops) {
    if (count > kManagedInterfaceMaxCount) count = kManagedInterfaceMaxCount;
    unsigned int indexes[kManagedInterfaceMaxCount] = {0};
    bool resolved = false;
    uint32_t mask = 0;
    size_t offset = 0;
    while (offset + sizeof(struct rt_msghdr) <= len) {
        // Copy headers out instead of casting so an unaligned buffer is still read correctly
        struct rt_msghdr rtm;
        memcpy(&rtm, buf + offset, sizeof(rtm));
        if (rtm.rtm_msglen == 0 || offset + rtm.rtm_msglen > len) break;
        if (rtm.rtm_type == RTM_IFINFO && rtm.rtm_msglen >= sizeof(struct if_msghdr)) {
            struct if_msghdr ifm;
            memcpy(&ifm, buf + offset, sizeof(ifm));
            if (ifm.ifm_flags & IFF_UP) {
                if (!resolved) {
                    for (size_t i = 0; i < count; i++) indexes[i] = ops->nameToIndex(ops->ctx, ifs[i].name);
                    resolved = true;
                }
                for (size_t i = 0; i < count; i++) {
                    if (indexes[i] != 0 && ifm.ifm_index == indexes[i]) mask |= UINT32_C(1) << i;
                }
            }
        }
        offset += rtm.rtm_msglen;
    }
    return mask;
}
