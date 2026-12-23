// Blue Bloom AWDL helper: keeps the macOS peer-to-peer Wi-Fi interfaces (AWDL awdl0 and Wi-Fi Aware /
// NAN nan0) down while Blue Bloom is actively streaming, and restores them as soon as streaming pauses,
// stops, or the client disconnects.
//
// Why this exists: on Macs with shared Wi-Fi/Bluetooth radios (notably Apple N1), macOS AWDL discovery
// hops onto 2.4 GHz (channel 6) even when Wi-Fi is on 5 GHz, starving third-party Classic A2DP streams
// for 1.5-2.6 s. On macOS 26 and later, AirPlay discovery also brings up nan0, whose channel sequence
// sits on 2.4 GHz channel 6 with fast discovery beacons and blocks high-bitrate LDAC for 110-150 ms
// every ~2 s. Because SIOCSIFFLAGS requires root, this small LaunchDaemon performs only that single
// operation on these two interfaces, driven by a crash-safe Unix stream socket.

#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <mach/message.h>
#include <net/if.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include "ManagedInterfaces.h"

#define kHelperVersion "3"
#define kSocketPath "/var/run/app.bluebloom.awdl-helper.sock"
#define kDefaultClientReqPath "/Library/PrivilegedHelperTools/app.bluebloom.awdl-helper.client-req"
#define kMaxRequirementBytes 4096
#define kMaxClients 8
#define kActivePollTimeoutMs 500

typedef struct {
    const char *requirementFilePath;
    const char *inlineRequirement;  // non-root testing only
    bool teamChecked;
    bool inlineCompiled;
    SecRequirementRef teamReq;
    SecRequirementRef inlineReq;
    SecRequirementRef fileReq;
    ino_t fileIno;
    struct timespec fileMtime;
} AuthConfig;

static void AuthConfigDestroy(AuthConfig *auth) {
    if (auth->teamReq) { CFRelease(auth->teamReq); auth->teamReq = NULL; }
    if (auth->inlineReq) { CFRelease(auth->inlineReq); auth->inlineReq = NULL; }
    if (auth->fileReq) { CFRelease(auth->fileReq); auth->fileReq = NULL; }
}

static bool IsAlphanumericTeamID(const char *s, size_t len) {
    if (len < 1 || len > 32) return false;
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'))) return false;
    }
    return true;
}

static SecRequirementRef GetSelfTeamRequirement(AuthConfig *auth) {
    if (!auth->teamChecked) {
        auth->teamChecked = true;
        SecCodeRef selfCode = NULL;
        SecStaticCodeRef staticSelf = NULL;
        CFDictionaryRef info = NULL;
        if (SecCodeCopySelf(kSecCSDefaultFlags, &selfCode) == errSecSuccess && selfCode &&
            SecCodeCopyStaticCode(selfCode, kSecCSDefaultFlags, &staticSelf) == errSecSuccess && staticSelf &&
            SecCodeCopySigningInformation(staticSelf, kSecCSSigningInformation, &info) == errSecSuccess && info) {
            CFStringRef teamID = CFDictionaryGetValue(info, kSecCodeInfoTeamIdentifier);
            char teamBuf[64];
            if (teamID && CFGetTypeID(teamID) == CFStringGetTypeID() &&
                CFStringGetCString(teamID, teamBuf, (CFIndex)sizeof(teamBuf), kCFStringEncodingASCII) &&
                IsAlphanumericTeamID(teamBuf, strlen(teamBuf))) {
                char reqBuf[256];
                int n = snprintf(reqBuf, sizeof(reqBuf),
                                 "anchor apple generic and (identifier \"app.bluebloom\" or identifier \"app.bluebloom.cli\") and certificate leaf[subject.OU] = \"%s\"",
                                 teamBuf);
                if (n > 0 && (size_t)n < sizeof(reqBuf)) {
                    CFStringRef reqStr = CFStringCreateWithCString(NULL, reqBuf, kCFStringEncodingUTF8);
                    if (reqStr) {
                        if (SecRequirementCreateWithString(reqStr, kSecCSDefaultFlags, &auth->teamReq) != errSecSuccess) {
                            auth->teamReq = NULL;
                        }
                        CFRelease(reqStr);
                    }
                }
            }
        }
        if (info) CFRelease(info);
        if (staticSelf) CFRelease(staticSelf);
        if (selfCode) CFRelease(selfCode);
    }
    return auth->teamReq;
}

static SecRequirementRef GetPinnedFileRequirement(AuthConfig *auth) {
    if (!auth->requirementFilePath) return NULL;
    int fd = open(auth->requirementFilePath, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) {
        if (auth->fileReq) { CFRelease(auth->fileReq); auth->fileReq = NULL; }
        return NULL;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != 0 ||
        (st.st_mode & (S_IWGRP | S_IWOTH)) != 0 || st.st_size <= 0 || st.st_size > kMaxRequirementBytes) {
        close(fd);
        if (auth->fileReq) { CFRelease(auth->fileReq); auth->fileReq = NULL; }
        return NULL;
    }
    if (auth->fileReq && st.st_ino == auth->fileIno &&
        st.st_mtimespec.tv_sec == auth->fileMtime.tv_sec && st.st_mtimespec.tv_nsec == auth->fileMtime.tv_nsec) {
        close(fd);
        return auth->fileReq;
    }
    char buf[kMaxRequirementBytes + 1];
    size_t want = (size_t)st.st_size;
    size_t got = 0;
    while (got < want) {
        ssize_t n = read(fd, buf + got, want - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;
        got += (size_t)n;
    }
    close(fd);
    if (got != want) {
        if (auth->fileReq) { CFRelease(auth->fileReq); auth->fileReq = NULL; }
        return NULL;
    }
    buf[got] = '\0';
    char *start = buf;
    while (*start == ' ' || *start == '\t' || *start == '\r' || *start == '\n') start++;
    char *end = start + strlen(start);
    while (end > start && (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '\r' || end[-1] == '\n')) end--;
    *end = '\0';
    if (start == end) {
        if (auth->fileReq) { CFRelease(auth->fileReq); auth->fileReq = NULL; }
        return NULL;
    }
    CFStringRef reqStr = CFStringCreateWithCString(NULL, start, kCFStringEncodingUTF8);
    SecRequirementRef compiled = NULL;
    if (reqStr) {
        if (SecRequirementCreateWithString(reqStr, kSecCSDefaultFlags, &compiled) != errSecSuccess) compiled = NULL;
        CFRelease(reqStr);
    }
    if (auth->fileReq) CFRelease(auth->fileReq);
    auth->fileReq = compiled;
    auth->fileIno = st.st_ino;
    auth->fileMtime = st.st_mtimespec;
    return auth->fileReq;
}

static SecRequirementRef ResolveClientRequirement(AuthConfig *auth) {
    if (auth->inlineRequirement) {
        if (!auth->inlineCompiled) {
            auth->inlineCompiled = true;
            CFStringRef reqStr = CFStringCreateWithCString(NULL, auth->inlineRequirement, kCFStringEncodingUTF8);
            if (reqStr) {
                if (SecRequirementCreateWithString(reqStr, kSecCSDefaultFlags, &auth->inlineReq) != errSecSuccess) {
                    auth->inlineReq = NULL;
                }
                CFRelease(reqStr);
            }
        }
        return auth->inlineReq;
    }
    SecRequirementRef req = GetSelfTeamRequirement(auth);
    if (req) return req;
    return GetPinnedFileRequirement(auth);
}

static bool IsPeerAuthorized(int cfd, AuthConfig *auth) {
    SecRequirementRef req = ResolveClientRequirement(auth);
    if (!req) return false;

    audit_token_t token;
    socklen_t tokenLen = sizeof(token);
    if (getsockopt(cfd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenLen) != 0 || tokenLen != sizeof(token)) {
        return false;
    }
    CFDataRef tokenData = CFDataCreate(NULL, (const UInt8 *)&token, (CFIndex)sizeof(token));
    if (!tokenData) return false;

    const void *keys[] = { kSecGuestAttributeAudit };
    const void *vals[] = { tokenData };
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, keys, vals, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFRelease(tokenData);
    if (!attrs) return false;

    SecCodeRef guest = NULL;
    OSStatus status = SecCodeCopyGuestWithAttributes(NULL, attrs, kSecCSDefaultFlags, &guest);
    CFRelease(attrs);
    bool authorized = false;
    if (status == errSecSuccess && guest) {
        authorized = (SecCodeCheckValidity(guest, kSecCSDefaultFlags, req) == errSecSuccess);
        CFRelease(guest);
    }
    return authorized;
}

typedef struct {
    int fd;
    bool suppressing;
} ClientSlot;

static volatile sig_atomic_t gRunning = 1;

static void HandleSignal(int sig) {
    (void)sig;
    gRunning = 0;
}

// awdl0 is always restored up, as before. nan0 (Wi-Fi Aware, absent on older macOS) is restored only if it
// was up when suppression began, so an idle nan0 is never forced up.
static ManagedInterface gManagedInterfaces[] = {
    {.name = "awdl0", .restoreAlwaysUp = true, .wasUp = false},
    {.name = "nan0", .restoreAlwaysUp = false, .wasUp = false},
};
#define kManagedInterfaceCount (sizeof(gManagedInterfaces) / sizeof(gManagedInterfaces[0]))
_Static_assert(kManagedInterfaceCount <= kManagedInterfaceMaxCount, "interface mask is 32 bits");

// InterfaceOps backed by SIOCGIFFLAGS / SIOCSIFFLAGS; ctx points at the AF_INET ioctl socket
static bool IoctlGetFlags(void *ctx, const char *name, short *flags) {
    struct ifreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    strlcpy(ifr.ifr_name, name, sizeof(ifr.ifr_name));
    if (ioctl(*(const int *)ctx, SIOCGIFFLAGS, &ifr) < 0) return false;
    *flags = ifr.ifr_flags;
    return true;
}

static bool IoctlSetFlags(void *ctx, const char *name, short flags) {
    struct ifreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    strlcpy(ifr.ifr_name, name, sizeof(ifr.ifr_name));
    ifr.ifr_flags = flags;
    return ioctl(*(const int *)ctx, SIOCSIFFLAGS, &ifr) == 0;
}

static unsigned int SystemNameToIndex(void *ctx, const char *name) {
    (void)ctx;
    return if_nametoindex(name);
}

static int OpenListenSocket(const char *path) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof(addr.sun_path)) {
        close(fd);
        return -1;
    }
    strlcpy(addr.sun_path, path, sizeof(addr.sun_path));
    unlink(path);
    mode_t oldMask = umask(0177);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        umask(oldMask);
        close(fd);
        return -1;
    }
    umask(oldMask);
    // Non-root GUI/CLI clients connect to send 1-byte '0'/'1'/'?' commands; accept() verifies peer code signature via LOCAL_PEERTOKEN.
    if (geteuid() == 0) {
        struct group *staff = getgrnam("staff");
        if (staff && chown(path, 0, staff->gr_gid) == 0) {
            chmod(path, 0660);
        } else {
            chmod(path, 0666);
        }
    } else {
        chmod(path, 0600);
    }
    if (listen(fd, kMaxClients) < 0) {
        unlink(path);
        close(fd);
        return -1;
    }
    return fd;
}

static int OpenRouteSocket(void) {
    int fd = socket(PF_ROUTE, SOCK_RAW, 0);
    if (fd < 0) return -1;
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    return fd;
}

// Drain queued kernel routing messages and return the mask of managed interfaces reported IFF_UP.
static uint32_t DrainRouteEvents(int routeFD, const InterfaceOps *ops) {
    uint8_t buf[4096];
    uint32_t upMask = 0;
    for (;;) {
        ssize_t n = read(routeFD, buf, sizeof(buf));
        if (n <= 0) break;
        upMask |= ManagedInterfacesParseRouteMessages(buf, (size_t)n, gManagedInterfaces, kManagedInterfaceCount, ops);
    }
    return upMask;
}

static int CountSuppressors(const ClientSlot *clients) {
    int count = 0;
    for (int i = 0; i < kMaxClients; i++) {
        if (clients[i].fd >= 0 && clients[i].suppressing) count++;
    }
    return count;
}

static void CloseClient(ClientSlot *slot) {
    if (slot->fd >= 0) close(slot->fd);
    slot->fd = -1;
    slot->suppressing = false;
}

static void SendReply(int fd, const char *reply) {
    size_t len = strlen(reply);
    ssize_t unused = write(fd, reply, len);
    (void)unused;
}

int main(int argc, char **argv) {
    const char *socketPath = kSocketPath;
    AuthConfig auth;
    memset(&auth, 0, sizeof(auth));
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--version") == 0) {
            printf("%s\n", kHelperVersion);
            return 0;
        }
        if (strcmp(argv[i], "--socket") == 0 && i + 1 < argc) {
            socketPath = argv[++i];
        } else if (strcmp(argv[i], "--client-requirement-file") == 0 && i + 1 < argc) {
            auth.requirementFilePath = argv[++i];
        } else if (strcmp(argv[i], "--client-requirement") == 0 && i + 1 < argc) {
            if (geteuid() == 0) {
                fprintf(stderr, "--client-requirement is not allowed when running as root\n");
                return 64;
            }
            auth.inlineRequirement = argv[++i];
        }
    }
    if (geteuid() == 0 && !auth.requirementFilePath) {
        auth.requirementFilePath = kDefaultClientReqPath;
    }

    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = HandleSignal;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);

    int ioctlFD = socket(AF_INET, SOCK_DGRAM, 0);
    if (ioctlFD < 0) return 1;
    const InterfaceOps ops = {
        .getFlags = IoctlGetFlags,
        .setFlags = IoctlSetFlags,
        .nameToIndex = SystemNameToIndex,
        .ctx = &ioctlFD,
    };

    int listenFD = OpenListenSocket(socketPath);
    if (listenFD < 0) {
        close(ioctlFD);
        return 2;
    }

    int routeFD = OpenRouteSocket();

    ClientSlot clients[kMaxClients];
    for (int i = 0; i < kMaxClients; i++) {
        clients[i].fd = -1;
        clients[i].suppressing = false;
    }

    int activeSuppressors = 0;

    while (gRunning) {
        struct pollfd fds[2 + kMaxClients];
        int mapSlot[2 + kMaxClients];
        nfds_t nfds = 0;

        fds[nfds].fd = listenFD;
        fds[nfds].events = POLLIN;
        fds[nfds].revents = 0;
        mapSlot[nfds++] = -1;

        int routeIdx = -1;
        if (routeFD >= 0) {
            routeIdx = (int)nfds;
            fds[nfds].fd = routeFD;
            fds[nfds].events = POLLIN;
            fds[nfds].revents = 0;
            mapSlot[nfds++] = -2;
        }

        for (int i = 0; i < kMaxClients; i++) {
            if (clients[i].fd < 0) continue;
            fds[nfds].fd = clients[i].fd;
            fds[nfds].events = POLLIN;
            fds[nfds].revents = 0;
            mapSlot[nfds++] = i;
        }

        int timeout = activeSuppressors > 0 ? kActivePollTimeoutMs : -1;
        int ready = poll(fds, nfds, timeout);
        if (ready < 0) {
            if (errno == EINTR) continue;
            break;
        }

        // Periodic safety check while active in case a routing event was dropped or an interface reappeared after wake
        if (ready == 0) {
            if (activeSuppressors > 0) {
                ManagedInterfacesPushDown(gManagedInterfaces, kManagedInterfaceCount, &ops, kAllManagedInterfaces);
            }
            continue;
        }

        // Accept new client connections
        if (fds[0].revents & POLLIN) {
            for (;;) {
                int cfd = accept(listenFD, NULL, NULL);
                if (cfd < 0) break;
                if (!IsPeerAuthorized(cfd, &auth)) {
                    close(cfd);
                    continue;
                }
                int flags = fcntl(cfd, F_GETFL, 0);
                if (flags >= 0) fcntl(cfd, F_SETFL, flags | O_NONBLOCK);
                int slot = -1;
                for (int i = 0; i < kMaxClients; i++) {
                    if (clients[i].fd < 0) {
                        slot = i;
                        break;
                    }
                }
                if (slot < 0) {
                    close(cfd);
                } else {
                    clients[slot].fd = cfd;
                    clients[slot].suppressing = false;
                }
            }
        }

        // Kernel interface state change notifications
        if (routeIdx >= 0 && (fds[routeIdx].revents & POLLIN)) {
            uint32_t upMask = DrainRouteEvents(routeFD, &ops);
            if (upMask != 0 && activeSuppressors > 0) {
                ManagedInterfacesPushDown(gManagedInterfaces, kManagedInterfaceCount, &ops, upMask);
            }
        }

        // Client commands and disconnect detection (EOF / HUP / ERR immediately releases suppression)
        for (nfds_t k = 0; k < nfds; k++) {
            int slot = mapSlot[k];
            if (slot < 0) continue;
            if (!(fds[k].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) continue;

            uint8_t buf[64];
            ssize_t n = read(clients[slot].fd, buf, sizeof(buf));
            if (n <= 0) {
                if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) continue;
                CloseClient(&clients[slot]);
                continue;
            }
            for (ssize_t i = 0; i < n; i++) {
                if (buf[i] == '1') {
                    clients[slot].suppressing = true;
                    SendReply(clients[slot].fd, "1\n");
                } else if (buf[i] == '0') {
                    clients[slot].suppressing = false;
                    SendReply(clients[slot].fd, "0\n");
                } else if (buf[i] == '?') {
                    SendReply(clients[slot].fd, "v" kHelperVersion "\n");
                }
            }
        }

        int nextSuppressors = CountSuppressors(clients);
        if (activeSuppressors == 0 && nextSuppressors > 0) {
            ManagedInterfacesBeginSuppression(gManagedInterfaces, kManagedInterfaceCount, &ops);
        } else if (activeSuppressors > 0 && nextSuppressors == 0) {
            ManagedInterfacesEndSuppression(gManagedInterfaces, kManagedInterfaceCount, &ops);
        }
        activeSuppressors = nextSuppressors;
    }

    // Always restore the interfaces if we were suppressing them when stopped/uninstalled
    if (activeSuppressors > 0) ManagedInterfacesEndSuppression(gManagedInterfaces, kManagedInterfaceCount, &ops);
    for (int i = 0; i < kMaxClients; i++) CloseClient(&clients[i]);
    if (routeFD >= 0) close(routeFD);
    close(listenFD);
    unlink(socketPath);
    close(ioctlFD);
    AuthConfigDestroy(&auth);
    return 0;
}
