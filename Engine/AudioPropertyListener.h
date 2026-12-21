// AudioPropertyListener: one Core Audio property listener that can be removed again. AudioObjectRemovePropertyListenerBlock
// finds a listener by the block's address, and Swift makes a new block every time it passes a closure to it, so a listener
// added from Swift could never be removed (review of PR #17). Here one block is made once and kept for both calls.

#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface AudioPropertyListener : NSObject

// Calls handler on queue whenever the property (global scope, main element) of object changes; nil when Core Audio refuses
+ (nullable instancetype)listenerForObject:(AudioObjectID)object
                                  selector:(AudioObjectPropertySelector)selector
                                     queue:(dispatch_queue_t)queue
                                   handler:(dispatch_block_t)handler NS_SWIFT_NAME(init(object:selector:queue:handler:));
// Removes the listener; also done when it is released. Called on queue (a serial one), the handler never runs after it
- (void)invalidate;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
