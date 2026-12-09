#import "CpuWatch.h"
#import "BBLog.h"
#include <libproc.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <sys/resource.h>
#include <unistd.h>

// A minute above this (percent of one core) counts as high: while streaming LDAC the app uses about 3 % (2026-11-30).
// `defaults write app.bluebloom CpuWatchHighPercent <n>` overrides it (e.g. 1 to try the details out)
static double kHighPercent = 25;
static const double kCheckSeconds = 60;
static const int kSummaryMinutes = 10;
static const double kThreadWindowSeconds = 2;
static const double kSampleCooldownSeconds = 30 * 60;
static const int kSampleSeconds = 3;
static const NSUInteger kSampleFilesKept = 5;

static dispatch_queue_t gQueue;
static dispatch_source_t gTimer;
static double gLastCPU;          // process CPU seconds at the last check
static double gLastWall;         // wall seconds at the last check
static double gSummaryCPU, gSummaryWall, gSummaryMax;
static int gSummaryCount;
static double gLastSampleWall = -1e9;
static BOOL gBreakdownRunning;
static uint64_t gMainHandle;     // the main thread's handle (THREAD_IDENTIFIER_INFO thread_handle, as PROC_PIDLISTTHREADS lists it)

static double WallSeconds(void) {
    return BBTicksToSeconds(mach_absolute_time());
}

static double ProcessCPUSeconds(void) {
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage) != 0) return 0;
    return usage.ru_utime.tv_sec + usage.ru_utime.tv_usec / 1e6 + usage.ru_stime.tv_sec + usage.ru_stime.tv_usec / 1e6;
}

static double FootprintMB(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint / 1048576.0;
}

// Per thread: CPU nanoseconds and name (the kernel fills in the dispatch queue label for queue threads), keyed by thread handle
static NSDictionary<NSNumber *, NSArray *> *ThreadTimes(void) {
    pid_t pid = getpid();
    // Asking for the size with a NULL buffer returns 0 for PROC_PIDLISTTHREADS (checked 2026-11-30), so use a buffer that
    // grows until the list fits
    NSMutableData *buffer = [NSMutableData dataWithLength:512 * sizeof(uint64_t)];
    int bytes = 0;
    for (;;) {
        bytes = proc_pidinfo(pid, PROC_PIDLISTTHREADS, 0, buffer.mutableBytes, (int)buffer.length);
        if (bytes <= 0) return @{};
        if ((NSUInteger)bytes < buffer.length || buffer.length >= 16384 * sizeof(uint64_t)) break;
        buffer.length *= 2;
    }
    const uint64_t *handles = buffer.bytes;
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (int i = 0; i < bytes / (int)sizeof(uint64_t); i++) {
        struct proc_threadinfo info;
        if (proc_pidinfo(pid, PROC_PIDTHREADINFO, handles[i], &info, sizeof(info)) != (int)sizeof(info)) continue;
        // Queue threads have no name; the main thread is recognised by its handle, the others carry their priority (47 for
        // the user-interactive streaming and capture queues, 4 to 37 for the rest). The saved sample has the queue names
        NSString *name = info.pth_name[0] ? @(info.pth_name)
                       : handles[i] == gMainHandle ? @"main thread"
                       : [NSString stringWithFormat:@"thread %llx (priority %d)", handles[i], info.pth_curpri];
        result[@(handles[i])] = @[@(info.pth_user_time + info.pth_system_time), name];
    }
    return result;
}

static void PruneSamples(NSURL *folder) {
    NSArray<NSURL *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:folder includingPropertiesForKeys:nil options:0 error:nil];
    NSArray<NSURL *> *samples = [[files filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"lastPathComponent BEGINSWITH 'BlueBloom-cpu-'"]]
        sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) { return [a.lastPathComponent compare:b.lastPathComponent]; }];
    for (NSUInteger i = 0; i + kSampleFilesKept < samples.count; i++) [NSFileManager.defaultManager removeItemAtURL:samples[i] error:nil];
}

static void SaveSample(void) {
    NSURL *folder = [NSFileManager.defaultManager.homeDirectoryForCurrentUser URLByAppendingPathComponent:@"Library/Logs"];
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyy-MM-dd-HHmmss";
    NSURL *file = [folder URLByAppendingPathComponent:[NSString stringWithFormat:@"BlueBloom-cpu-%@.txt", [formatter stringFromDate:[NSDate date]]]];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/sample"];
    task.arguments = @[[NSString stringWithFormat:@"%d", getpid()], [NSString stringWithFormat:@"%d", kSampleSeconds], @"-file", file.path];
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    task.terminationHandler = ^(NSTask *finished) {
        dispatch_async(gQueue, ^{
            BBLog(@"CPU watch: %@ %@", finished.terminationStatus == 0 ? @"saved a sample of the process to" : @"could not sample the process into",
                file.path);
            PruneSamples(folder);
        });
    };
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) BBLog(@"CPU watch: cannot run sample: %@", error.localizedDescription);
}

// Which threads use the CPU right now: measured over kThreadWindowSeconds
static void LogThreadBreakdown(void) {
    if (gBreakdownRunning) return;
    gBreakdownRunning = YES;
    NSDictionary *before = ThreadTimes();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kThreadWindowSeconds * NSEC_PER_SEC)), gQueue, ^{
        gBreakdownRunning = NO;
        NSDictionary *after = ThreadTimes();
        NSMutableArray<NSArray *> *rows = [NSMutableArray array];
        double total = 0;
        for (NSNumber *handle in after) {
            uint64_t now = [after[handle][0] unsignedLongLongValue];
            uint64_t then = before[handle] ? [before[handle][0] unsignedLongLongValue] : 0;  // new thread: all its time is in the window
            if (then > now) then = 0;  // handle reused by another thread
            double percent = (double)(now - then) / 1e9 / kThreadWindowSeconds * 100;
            total += percent;
            if (percent >= 0.5) [rows addObject:@[@(percent), after[handle][1]]];
        }
        [rows sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) { return [b[0] compare:a[0]]; }];
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (NSUInteger i = 0; i < MIN(rows.count, (NSUInteger)8); i++) [parts addObject:[NSString stringWithFormat:@"%@ %.1f%%", rows[i][1], [rows[i][0] doubleValue]]];
        BBLog(@"CPU watch: threads over the next %.0f s, %.1f%% in total, %lu threads: %@", kThreadWindowSeconds, total, (unsigned long)after.count,
            parts.count ? [parts componentsJoinedByString:@", "] : @"none above 0.5%");
    });
}

static void Check(void) {
    double wall = WallSeconds(), cpu = ProcessCPUSeconds();
    double elapsed = wall - gLastWall;
    if (elapsed <= 0) return;
    double percent = (cpu - gLastCPU) / elapsed * 100;
    gLastWall = wall;
    gLastCPU = cpu;
    gSummaryCPU += percent * elapsed;
    gSummaryWall += elapsed;
    gSummaryMax = MAX(gSummaryMax, percent);
    if (percent >= kHighPercent) {
        BBLog(@"CPU watch: %.1f%% of a core over the last minute (threshold %.0f%%), footprint %.0f MB", percent, kHighPercent, FootprintMB());
        LogThreadBreakdown();
        if (wall - gLastSampleWall >= kSampleCooldownSeconds) {
            gLastSampleWall = wall;
            SaveSample();
        }
    }
    if (++gSummaryCount >= kSummaryMinutes) {
        BBLog(@"CPU watch: %.1f%% of a core on average over the last %.0f min (highest minute %.1f%%), %.0f s CPU since launch, footprint %.0f MB",
            gSummaryCPU / gSummaryWall, gSummaryWall / 60, gSummaryMax, cpu, FootprintMB());
        gSummaryCPU = gSummaryWall = gSummaryMax = 0;
        gSummaryCount = 0;
    }
}

@implementation CpuWatch

+ (void)start {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (NSThread.isMainThread) {
            thread_identifier_info_data_t identifier;
            mach_msg_type_number_t count = THREAD_IDENTIFIER_INFO_COUNT;
            mach_port_t thread = mach_thread_self();
            if (thread_info(thread, THREAD_IDENTIFIER_INFO, (thread_info_t)&identifier, &count) == KERN_SUCCESS) gMainHandle = identifier.thread_handle;
            mach_port_deallocate(mach_task_self(), thread);
        }
        double configured = [NSUserDefaults.standardUserDefaults doubleForKey:@"CpuWatchHighPercent"];
        if (configured > 0) kHighPercent = configured;
        gQueue = dispatch_queue_create("bluebloom.cpuwatch", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        dispatch_async(gQueue, ^{
            gLastWall = WallSeconds();
            gLastCPU = ProcessCPUSeconds();
        });
        gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
        uint64_t interval = (uint64_t)(kCheckSeconds * NSEC_PER_SEC);
        dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval), interval, 5 * NSEC_PER_SEC);
        dispatch_source_set_event_handler(gTimer, ^{ Check(); });
        dispatch_resume(gTimer);
        BBLog(@"CPU watch: checking every %.0f s, details when a minute goes above %.0f%% of a core", kCheckSeconds, kHighPercent);
    });
}

@end
