#import "AudioPropertyListener.h"
#include <stdatomic.h>

@implementation AudioPropertyListener {
    AudioObjectID _object;
    AudioObjectPropertyAddress _address;
    dispatch_queue_t _queue;
    AudioObjectPropertyListenerBlock _block;  // The very block Core Audio has, see the header
    atomic_bool _invalidated;
}

+ (instancetype)listenerForObject:(AudioObjectID)object
                         selector:(AudioObjectPropertySelector)selector
                            queue:(dispatch_queue_t)queue
                          handler:(dispatch_block_t)handler {
    AudioPropertyListener *listener = [[self alloc] initWithObject:object selector:selector queue:queue handler:handler];
    return AudioObjectAddPropertyListenerBlock(object, &listener->_address, queue, listener->_block) == noErr ? listener : nil;
}

- (instancetype)initWithObject:(AudioObjectID)object
                      selector:(AudioObjectPropertySelector)selector
                         queue:(dispatch_queue_t)queue
                       handler:(dispatch_block_t)handler {
    if ((self = [super init])) {
        _object = object;
        _address = (AudioObjectPropertyAddress){ selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        _queue = queue;
        // A change already on its way to the queue when the listener is removed still arrives there; it is dropped here
        __weak typeof(self) weakSelf = self;
        _block = [^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
            typeof(self) strongSelf = weakSelf;
            if (strongSelf && !atomic_load(&strongSelf->_invalidated)) handler();
        } copy];
    }
    return self;
}

- (void)invalidate {
    if (atomic_exchange(&_invalidated, true)) return;
    AudioObjectRemovePropertyListenerBlock(_object, &_address, _queue, _block);
}

- (void)dealloc {
    [self invalidate];
}

@end
