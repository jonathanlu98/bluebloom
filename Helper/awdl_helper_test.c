// Tests for the Blue Bloom AWDL helper that run without root.
// 1. ManagedInterfaces logic against fake interfaces: snapshot, push-down, restore policy, route message parsing.
// 2. Socket protocol of the built helper (argv[1]) on a temporary socket path: --version, '?', '0'.
//    The '1' command is not sent because it would touch the real awdl0 / nan0.
// bazel test //Helper:awdl_helper_test; exit code is 0 when everything passes.

#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <errno.h>
#include <stdbool.h>
#include <net/if.h>
#include <net/route.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "Helper/ManagedInterfaces.h"

extern char **environ;

static int gFailures = 0;

#define CHECK(cond)                                                       \
    do {                                                                  \
        if (!(cond)) {                                                    \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            gFailures++;                                                  \
        }                                                                 \
    } while (0)

// MARK: - Fake interfaces

typedef struct {
    const char *name;
    bool exists;
    short flags;
    unsigned int index;
    int setCalls;
} FakeInterface;

typedef struct {
    FakeInterface ifs[3];
    int nameToIndexCalls;
} FakeSystem;

static FakeInterface *FindFake(FakeSystem *sys, const char *name) {
    for (size_t i = 0; i < sizeof(sys->ifs) / sizeof(sys->ifs[0]); i++) {
        if (sys->ifs[i].name && strcmp(sys->ifs[i].name, name) == 0 && sys->ifs[i].exists) return &sys->ifs[i];
    }
    return NULL;
}

static bool FakeGetFlags(void *ctx, const char *name, short *flags) {
    FakeInterface *fi = FindFake(ctx, name);
    if (!fi) return false;
    *flags = fi->flags;
    return true;
}

static bool FakeSetFlags(void *ctx, const char *name, short flags) {
    FakeInterface *fi = FindFake(ctx, name);
    if (!fi) return false;
    fi->flags = flags;
    fi->setCalls++;
    return true;
}

static unsigned int FakeNameToIndex(void *ctx, const char *name) {
    FakeSystem *sys = ctx;
    sys->nameToIndexCalls++;
    FakeInterface *fi = FindFake(sys, name);
    return fi ? fi->index : 0;
}

enum { kAwdl = 0, kNan = 1, kEn0 = 2 };

static void FakeSystemInit(FakeSystem *sys, bool awdlUp, bool nanExists, bool nanUp) {
    memset(sys, 0, sizeof(*sys));
    sys->ifs[kAwdl] = (FakeInterface){"awdl0", true, (short)(IFF_BROADCAST | (awdlUp ? IFF_UP : 0)), 12, 0};
    sys->ifs[kNan] = (FakeInterface){"nan0", nanExists, (short)(IFF_BROADCAST | (nanUp ? IFF_UP : 0)), 17, 0};
    sys->ifs[kEn0] = (FakeInterface){"en0", true, (short)(IFF_BROADCAST | IFF_UP), 4, 0};
}

static InterfaceOps FakeOps(FakeSystem *sys) {
    return (InterfaceOps){.getFlags = FakeGetFlags, .setFlags = FakeSetFlags, .nameToIndex = FakeNameToIndex, .ctx = sys};
}

static void TableInit(ManagedInterface table[2]) {
    table[0] = (ManagedInterface){.name = "awdl0", .restoreAlwaysUp = true, .wasUp = false};
    table[1] = (ManagedInterface){.name = "nan0", .restoreAlwaysUp = false, .wasUp = false};
}

static bool IsUp(const FakeSystem *sys, int i) { return (sys->ifs[i].flags & IFF_UP) != 0; }

// Appends an RTM_IFINFO message for the given interface index; returns the new length
static size_t AppendIfInfo(uint8_t *buf, size_t len, unsigned short index, int flags) {
    struct if_msghdr ifm;
    memset(&ifm, 0, sizeof(ifm));
    ifm.ifm_msglen = sizeof(ifm);
    ifm.ifm_version = RTM_VERSION;
    ifm.ifm_type = RTM_IFINFO;
    ifm.ifm_index = index;
    ifm.ifm_flags = flags;
    memcpy(buf + len, &ifm, sizeof(ifm));
    return len + sizeof(ifm);
}

// Appends a non-interface routing message (RTM_ADD) whose payload looks like an "up" ifinfo for awdl0
static size_t AppendRouteAdd(uint8_t *buf, size_t len) {
    struct if_msghdr ifm;
    memset(&ifm, 0, sizeof(ifm));
    ifm.ifm_msglen = sizeof(ifm);
    ifm.ifm_version = RTM_VERSION;
    ifm.ifm_type = RTM_ADD;
    ifm.ifm_index = 12;
    ifm.ifm_flags = IFF_UP;
    memcpy(buf + len, &ifm, sizeof(ifm));
    return len + sizeof(ifm);
}

// MARK: - Logic tests

static void TestBothUpRestoresBoth(void) {
    FakeSystem sys;
    FakeSystemInit(&sys, true, true, true);
    InterfaceOps ops = FakeOps(&sys);
    ManagedInterface table[2];
    TableInit(table);

    ManagedInterfacesBeginSuppression(table, 2, &ops);
    CHECK(table[0].wasUp && table[1].wasUp);
    CHECK(!IsUp(&sys, kAwdl) && !IsUp(&sys, kNan));
    CHECK(IsUp(&sys, kEn0) && sys.ifs[kEn0].setCalls == 0);
    // Other flags survive the toggle
    CHECK(sys.ifs[kAwdl].flags & IFF_BROADCAST);

    ManagedInterfacesEndSuppression(table, 2, &ops);
    CHECK(IsUp(&sys, kAwdl) && IsUp(&sys, kNan));
    CHECK(!table[0].wasUp && !table[1].wasUp);
}

static void TestNanDownIsNeverForcedUp(void) {
    FakeSystem sys;
    FakeSystemInit(&sys, true, true, false);
    InterfaceOps ops = FakeOps(&sys);
    ManagedInterface table[2];
    TableInit(table);

    ManagedInterfacesBeginSuppression(table, 2, &ops);
    CHECK(table[0].wasUp && !table[1].wasUp);
    CHECK(sys.ifs[kNan].setCalls == 0);

    // AirPlay brings nan0 up mid-stream: the route event reports it and it is pushed back down
    sys.ifs[kNan].flags |= IFF_UP;
    uint8_t buf[512];
    size_t len = AppendIfInfo(buf, 0, 17, IFF_UP);
    uint32_t mask = ManagedInterfacesParseRouteMessages(buf, len, table, 2, &ops);
    CHECK(mask == (UINT32_C(1) << 1));
    ManagedInterfacesPushDown(table, 2, &ops, mask);
    CHECK(!IsUp(&sys, kNan));
    CHECK(!IsUp(&sys, kAwdl) && sys.ifs[kAwdl].setCalls == 1);

    ManagedInterfacesEndSuppression(table, 2, &ops);
    CHECK(IsUp(&sys, kAwdl));
    CHECK(!IsUp(&sys, kNan));
}

static void TestAwdlAlwaysRestored(void) {
    FakeSystem sys;
    FakeSystemInit(&sys, false, true, false);
    InterfaceOps ops = FakeOps(&sys);
    ManagedInterface table[2];
    TableInit(table);

    ManagedInterfacesBeginSuppression(table, 2, &ops);
    CHECK(!table[0].wasUp);
    CHECK(sys.ifs[kAwdl].setCalls == 0);
    ManagedInterfacesEndSuppression(table, 2, &ops);
    CHECK(IsUp(&sys, kAwdl));
    CHECK(!IsUp(&sys, kNan));
}

static void TestMissingNanOnOlderMacOS(void) {
    FakeSystem sys;
    FakeSystemInit(&sys, true, false, false);
    InterfaceOps ops = FakeOps(&sys);
    ManagedInterface table[2];
    TableInit(table);

    ManagedInterfacesBeginSuppression(table, 2, &ops);
    CHECK(table[0].wasUp && !table[1].wasUp);
    CHECK(!IsUp(&sys, kAwdl));

    // nan0 appears late and comes up: the index is resolved at parse time so the event is caught
    uint8_t buf[512];
    size_t len = AppendIfInfo(buf, 0, 17, IFF_UP);
    CHECK(ManagedInterfacesParseRouteMessages(buf, len, table, 2, &ops) == 0);
    sys.ifs[kNan].exists = true;
    sys.ifs[kNan].flags |= IFF_UP;
    CHECK(ManagedInterfacesParseRouteMessages(buf, len, table, 2, &ops) == (UINT32_C(1) << 1));

    // Periodic safety poll pushes every managed interface down
    ManagedInterfacesPushDown(table, 2, &ops, kAllManagedInterfaces);
    CHECK(!IsUp(&sys, kNan));

    ManagedInterfacesEndSuppression(table, 2, &ops);
    CHECK(IsUp(&sys, kAwdl));
    CHECK(!IsUp(&sys, kNan));
}

static void TestWasUpClearedBetweenCycles(void) {
    FakeSystem sys;
    FakeSystemInit(&sys, true, true, true);
    InterfaceOps ops = FakeOps(&sys);
    ManagedInterface table[2];
    TableInit(table);

    ManagedInterfacesBeginSuppression(table, 2, &ops);
    ManagedInterfacesEndSuppression(table, 2, &ops);
    CHECK(IsUp(&sys, kNan));

    // Between streams macOS takes nan0 down on its own; the next cycle must not restore it
    sys.ifs[kNan].flags &= ~IFF_UP;
    ManagedInterfacesBeginSuppression(table, 2, &ops);
    CHECK(!table[1].wasUp);
    ManagedInterfacesEndSuppression(table, 2, &ops);
    CHECK(!IsUp(&sys, kNan));
}

static void TestPushDownMaskIsSelective(void) {
    FakeSystem sys;
    FakeSystemInit(&sys, true, true, true);
    InterfaceOps ops = FakeOps(&sys);
    ManagedInterface table[2];
    TableInit(table);

    ManagedInterfacesPushDown(table, 2, &ops, UINT32_C(1) << 0);
    CHECK(!IsUp(&sys, kAwdl));
    CHECK(IsUp(&sys, kNan) && sys.ifs[kNan].setCalls == 0);
    ManagedInterfacesPushDown(table, 2, &ops, 0);
    CHECK(IsUp(&sys, kNan));
    // Already down: no redundant SIOCSIFFLAGS
    ManagedInterfacesPushDown(table, 2, &ops, kAllManagedInterfaces);
    CHECK(sys.ifs[kAwdl].setCalls == 1 && sys.ifs[kNan].setCalls == 1);
}

static void TestRouteParsing(void) {
    FakeSystem sys;
    FakeSystemInit(&sys, true, true, true);
    InterfaceOps ops = FakeOps(&sys);
    ManagedInterface table[2];
    TableInit(table);
    uint8_t buf[1024];
    size_t len;

    // Unrelated interface up, managed interface down, non-IFINFO message: nothing reported
    len = AppendIfInfo(buf, 0, 4, IFF_UP);
    len = AppendIfInfo(buf, len, 12, 0);
    len = AppendRouteAdd(buf, len);
    CHECK(ManagedInterfacesParseRouteMessages(buf, len, table, 2, &ops) == 0);

    // Both managed interfaces up in one batch
    len = AppendIfInfo(buf, 0, 4, IFF_UP);
    len = AppendIfInfo(buf, len, 12, IFF_UP);
    len = AppendIfInfo(buf, len, 17, IFF_UP | IFF_RUNNING);
    sys.nameToIndexCalls = 0;
    CHECK(ManagedInterfacesParseRouteMessages(buf, len, table, 2, &ops) == 0x3);
    // Indexes are resolved once per buffer, not once per message
    CHECK(sys.nameToIndexCalls == 2);

    // Truncated trailing message is ignored, earlier complete ones still count
    len = AppendIfInfo(buf, 0, 12, IFF_UP);
    size_t full = AppendIfInfo(buf, len, 17, IFF_UP);
    CHECK(ManagedInterfacesParseRouteMessages(buf, full - 1, table, 2, &ops) == 0x1);

    // Zero-length header stops parsing instead of looping
    memset(buf, 0, sizeof(struct rt_msghdr));
    CHECK(ManagedInterfacesParseRouteMessages(buf, sizeof(struct rt_msghdr), table, 2, &ops) == 0);

    // Unaligned buffer
    uint8_t raw[sizeof(struct if_msghdr) + 1];
    len = AppendIfInfo(raw, 0, 0, 0);
    struct if_msghdr ifm;
    memcpy(&ifm, raw, sizeof(ifm));
    ifm.ifm_index = 17;
    ifm.ifm_flags = IFF_UP;
    memcpy(raw + 1, &ifm, sizeof(ifm));
    CHECK(ManagedInterfacesParseRouteMessages(raw + 1, sizeof(ifm), table, 2, &ops) == 0x2);
}

// MARK: - Socket protocol tests

static pid_t Spawn(const char *path, char *const argv[], int stdoutFD) {
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    if (stdoutFD >= 0) posix_spawn_file_actions_adddup2(&actions, stdoutFD, STDOUT_FILENO);
    pid_t pid = -1;
    int rc = posix_spawn(&pid, path, &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    return rc == 0 ? pid : -1;
}

static int ConnectUnix(const char *path) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, path, sizeof(addr.sun_path));
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

// Sends one command byte and reads the reply line (bounded to 2 s)
static bool Exchange(int fd, char cmd, char *reply, size_t cap) {
    if (write(fd, &cmd, 1) != 1) return false;
    size_t got = 0;
    while (got + 1 < cap) {
        struct pollfd pfd = {.fd = fd, .events = POLLIN};
        if (poll(&pfd, 1, 2000) <= 0) break;
        ssize_t n = read(fd, reply + got, cap - 1 - got);
        if (n <= 0) break;
        got += (size_t)n;
        if (reply[got - 1] == '\n') break;
    }
    reply[got] = '\0';
    return got > 0;
}

static bool CopySelfRequirement(char *buf, size_t cap) {
    SecCodeRef selfCode = NULL;
    SecRequirementRef req = NULL;
    CFStringRef text = NULL;
    bool ok = false;
    if (SecCodeCopySelf(kSecCSDefaultFlags, &selfCode) == errSecSuccess && selfCode &&
        SecCodeCopyDesignatedRequirement(selfCode, kSecCSDefaultFlags, &req) == errSecSuccess && req &&
        SecRequirementCopyString(req, kSecCSDefaultFlags, &text) == errSecSuccess && text) {
        ok = CFStringGetCString(text, buf, (CFIndex)cap, kCFStringEncodingUTF8) && buf[0] != '\0';
    }
    if (text) CFRelease(text);
    if (req) CFRelease(req);
    if (selfCode) CFRelease(selfCode);
    return ok;
}

static void TestVersionFlag(const char *helper) {
    int pipeFDs[2];
    CHECK(pipe(pipeFDs) == 0);
    char *argv[] = {(char *)helper, "--version", NULL};
    pid_t pid = Spawn(helper, argv, pipeFDs[1]);
    close(pipeFDs[1]);
    CHECK(pid > 0);
    char out[32] = {0};
    ssize_t n = read(pipeFDs[0], out, sizeof(out) - 1);
    close(pipeFDs[0]);
    int status = 0;
    if (pid > 0) waitpid(pid, &status, 0);
    CHECK(n > 0 && strcmp(out, "3\n") == 0);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
}

static int ConnectWithRetry(const char *sockPath) {
    int fd = -1;
    for (int attempt = 0; attempt < 100 && fd < 0; attempt++) {
        fd = ConnectUnix(sockPath);
        if (fd < 0) nanosleep(&(struct timespec){.tv_nsec = 50 * 1000 * 1000}, NULL);
    }
    return fd;
}

static void StopHelper(pid_t pid, const char *sockPath) {
    kill(pid, SIGTERM);
    int status = 0;
    waitpid(pid, &status, 0);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    // The daemon removes its socket on shutdown
    CHECK(access(sockPath, F_OK) != 0);
    unlink(sockPath);
}

static void TestSocketProtocol(const char *helper) {
    // sun_path is limited to 104 bytes, so use a short directory instead of TEST_TMPDIR
    char dir[] = "/tmp/bbawdl-XXXXXX";
    if (!mkdtemp(dir)) {
        fprintf(stderr, "FAIL mkdtemp: %s\n", strerror(errno));
        gFailures++;
        return;
    }
    char sockPath[64];
    snprintf(sockPath, sizeof(sockPath), "%s/s.sock", dir);

    char selfReq[512] = {0};
    CHECK(CopySelfRequirement(selfReq, sizeof(selfReq)));

    // 1. Authorized peer matching --client-requirement is accepted
    char *allowArgv[] = {(char *)helper, "--socket", sockPath, "--client-requirement", selfReq, NULL};
    pid_t pid = Spawn(helper, allowArgv, -1);
    CHECK(pid > 0);
    if (pid > 0) {
        int fd = ConnectWithRetry(sockPath);
        CHECK(fd >= 0);
        if (fd >= 0) {
            char reply[32];
            CHECK(Exchange(fd, '?', reply, sizeof(reply)) && strcmp(reply, "v3\n") == 0);
            CHECK(Exchange(fd, '0', reply, sizeof(reply)) && strcmp(reply, "0\n") == 0);

            // A second concurrent authorized client is served independently
            int fd2 = ConnectUnix(sockPath);
            CHECK(fd2 >= 0);
            if (fd2 >= 0) {
                CHECK(Exchange(fd2, '?', reply, sizeof(reply)) && strcmp(reply, "v3\n") == 0);
                close(fd2);
            }
            close(fd);
        }
        StopHelper(pid, sockPath);
    }

    // 2. Peer failing --client-requirement is rejected immediately on accept
    char *denyArgv[] = {(char *)helper, "--socket", sockPath, "--client-requirement", "identifier \"com.example.not-bluebloom\"", NULL};
    pid = Spawn(helper, denyArgv, -1);
    CHECK(pid > 0);
    if (pid > 0) {
        int fd = ConnectWithRetry(sockPath);
        CHECK(fd >= 0);
        if (fd >= 0) {
            char reply[32];
            CHECK(!Exchange(fd, '?', reply, sizeof(reply)));
            close(fd);
        }
        StopHelper(pid, sockPath);
    }

    // 3. Ad-hoc helper with no client requirement fails closed
    char *failClosedArgv[] = {(char *)helper, "--socket", sockPath, NULL};
    pid = Spawn(helper, failClosedArgv, -1);
    CHECK(pid > 0);
    if (pid > 0) {
        int fd = ConnectWithRetry(sockPath);
        CHECK(fd >= 0);
        if (fd >= 0) {
            char reply[32];
            CHECK(!Exchange(fd, '?', reply, sizeof(reply)));
            close(fd);
        }
        StopHelper(pid, sockPath);
    }

    rmdir(dir);
}

int main(int argc, char **argv) {
    TestBothUpRestoresBoth();
    TestNanDownIsNeverForcedUp();
    TestAwdlAlwaysRestored();
    TestMissingNanOnOlderMacOS();
    TestWasUpClearedBetweenCycles();
    TestPushDownMaskIsSelective();
    TestRouteParsing();

    if (argc > 1) {
        TestVersionFlag(argv[1]);
        TestSocketProtocol(argv[1]);
    } else {
        fprintf(stderr, "FAIL: helper binary path argument missing\n");
        gFailures++;
    }

    if (gFailures > 0) {
        fprintf(stderr, "%d check(s) failed\n", gFailures);
        return 1;
    }
    printf("All AWDL helper checks passed\n");
    return 0;
}
