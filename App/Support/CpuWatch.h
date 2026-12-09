// CpuWatch: records Blue Bloom's own CPU use in the log, to catch a rise that only shows after hours of running.
// Every minute it measures the process's CPU time and memory footprint; every 10 minutes it logs a summary line. When a
// minute averages above the threshold it logs which threads used the CPU over the next 2 seconds (thread name or dispatch
// queue label), and at most once every 30 minutes it also saves a 3-second `sample` of the process next to the log.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CpuWatch : NSObject
+ (void)start;
@end

NS_ASSUME_NONNULL_END
