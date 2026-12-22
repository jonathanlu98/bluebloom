// Headset controls at run time: the state of each control of a pair of headphones (HeadsetControl, read from a format 3
// plugin), the serial channel their writes and reads go through, the health of automatic commands, and the log of the frames
// exchanged with the headphones for diagnostics.
//
// The state of a control has three independent parts (HeadsetControlState): what is known of its value (unknown, confirmed
// by bytes from the headphones, or assumed: sent without an answer, or kept from before), what is under way (writing a
// target, querying) and the last error. Only bytes from the headphones confirm a value: a write the headphones do not answer
// is assumed, never shown as confirmed.
//
// Everything here runs on the main queue. Nothing in it touches the media path (MediaStreamer, SystemAudio): the channel
// talks to the headphones through an executor (StreamController: the session's command link, or a connection of its own),
// whose sockets are non-blocking, and waits with timers, never by blocking.

#import <Foundation/Foundation.h>
#import "HeadsetCommands.h"

NS_ASSUME_NONNULL_BEGIN

#pragma mark Time

// Monotonic seconds and timers on the main queue. HeadsetMainQueueClock is the real one; the tests drive a simulated one
@protocol HeadsetControlClock <NSObject>
@property (nonatomic, readonly) double now;
// block runs on the main queue once seconds have passed (0: soon, never from inside this call)
- (void)after:(double)seconds perform:(dispatch_block_t)block;
@end

@interface HeadsetMainQueueClock : NSObject <HeadsetControlClock>
+ (instancetype)sharedClock;
@end

#pragma mark State

typedef NS_ENUM(NSInteger, HeadsetControlKnown) {
    HeadsetControlKnownUnknown,     // Nothing is known of the value
    HeadsetControlKnownConfirmed,   // The headphones said so (an ack, or the answer to a query)
    HeadsetControlKnownAssumed,     // Sent without an answer, or kept from before the link was lost
};

// What a known value rests on: for confirmed a query or an ack, for assumed a write without an answer or a value kept
typedef NS_ENUM(NSInteger, HeadsetControlBasis) {
    HeadsetControlBasisNone,
    HeadsetControlBasisQuery,
    HeadsetControlBasisAck,
    HeadsetControlBasisSentNoAck,
    HeadsetControlBasisRestored,
};

typedef NS_ENUM(NSInteger, HeadsetControlPending) {
    HeadsetControlPendingNone,
    HeadsetControlPendingWriting,    // pendingTarget is being written (or waits its turn)
    HeadsetControlPendingQuerying,
};

@interface HeadsetControlError : NSObject
@property (nonatomic, readonly) HeadsetFailureKind kind;
@property (nonatomic, readonly) double at;   // HeadsetControlClock seconds
@property (nonatomic, readonly, copy) NSString *detail;
+ (instancetype)errorWithKind:(HeadsetFailureKind)kind at:(double)at detail:(NSString *)detail;
@end

// One control's state; immutable, a new one for every change
@interface HeadsetControlState : NSObject <NSCopying>
@property (nonatomic, readonly) HeadsetControlKnown known;
// An option's value (NSString) or a number (NSNumber); nil while unknown
@property (nonatomic, readonly, nullable) id value;
@property (nonatomic, readonly) HeadsetControlBasis basis;
@property (nonatomic, readonly) double knownAt;
@property (nonatomic, readonly) HeadsetControlPending pending;
@property (nonatomic, readonly, nullable) id pendingTarget;
@property (nonatomic, readonly) double pendingSince;
@property (nonatomic, readonly, nullable) HeadsetControlError *error;
+ (instancetype)unknownState;
- (instancetype)stateWithKnown:(HeadsetControlKnown)known value:(nullable id)value basis:(HeadsetControlBasis)basis at:(double)at;
- (instancetype)stateWithPending:(HeadsetControlPending)pending target:(nullable id)target since:(double)since;
- (instancetype)stateWithError:(nullable HeadsetControlError *)error;
// "confirmed quality (ack), writing connection, error noReply": for logs and the tests
@property (nonatomic, readonly) NSString *summary;
@end

#pragma mark Diagnostics

extern const NSUInteger HeadsetDiagnosticsCapacity;   // 200 entries per pair of headphones
extern const NSUInteger HeadsetDiagnosticsMaxBytes;   // 96 bytes of a frame are kept

typedef NS_ENUM(NSInteger, HeadsetTrafficDirection) {
    HeadsetTrafficSent,
    HeadsetTrafficReceived,
    HeadsetTrafficNote,   // How a command or a control operation went
};

@interface HeadsetTrafficEntry : NSObject
@property (nonatomic, readonly) NSDate *date;
@property (nonatomic, readonly) HeadsetTrafficDirection direction;
@property (nonatomic, readonly, copy) NSString *hex;    // Up to HeadsetDiagnosticsMaxBytes bytes; empty for a note
@property (nonatomic, readonly) NSUInteger length;      // Of the whole frame
@property (nonatomic, readonly, copy) NSString *note;
// "12:03:04.512 TX 5A 00 06 … (11 bytes) RFCOMM 7"
@property (nonatomic, readonly) NSString *line;
@end

// The last HeadsetDiagnosticsCapacity frames and results per pair of headphones, for exported diagnostics and the UI's
// folded frame log. Main queue only
@interface HeadsetDiagnosticsLog : NSObject
@property (class, nonatomic, readonly) HeadsetDiagnosticsLog *sharedLog;
- (void)recordFrame:(NSData *)frame direction:(HeadsetTrafficDirection)direction address:(NSString *)address note:(nullable NSString *)note;
- (void)recordNote:(NSString *)note address:(NSString *)address;
// Oldest first; the address in any of the usual spellings
- (NSArray<HeadsetTrafficEntry *> *)entriesForAddress:(NSString *)address;
@property (nonatomic, readonly) NSArray<NSString *> *addresses;
// One line per entry
- (NSString *)reportForAddress:(NSString *)address;
- (void)clearAddress:(NSString *)address;
@end

#pragma mark Health

extern const double HeadsetHealthCooldownSeconds;   // 1800: an event is shown again at most this often

// Failures of one automatic command or control operation (same headphones, plugin and target) on one connection, counted
@interface HeadsetHealthEvent : NSObject
@property (nonatomic, readonly, copy) NSString *address;
@property (nonatomic, readonly, copy) NSString *pluginIdentifier;
@property (nonatomic, readonly, copy) NSString *target;      // A command identifier or a control key
@property (nonatomic, readonly, copy) NSString *name;        // The command's or control's name
@property (nonatomic, readonly) HeadsetCommandImportance importance;
@property (nonatomic, readonly) HeadsetFailureKind kind;     // Of the last failure
@property (nonatomic, readonly) NSUInteger count;
@property (nonatomic, readonly) double firstAt;
@property (nonatomic, readonly) double lastAt;
@property (nonatomic, readonly, copy) NSString *lastDetail;
@property (nonatomic, readonly) BOOL dismissed;
// "<address>|<plugin>|<target>"
@property (nonatomic, readonly) NSString *key;
@end

// Gathers the failures of automatic commands (not buttons, not the user's own writes: the user sees those as they go) into
// events per connection, decides which are shown, and keeps a critical command whose retries ran out from running again
// automatically on the same connection: the user retries it, or the next connection does
@interface HeadsetHealthMonitor : NSObject
- (instancetype)initWithClock:(id<HeadsetControlClock>)clock;
// Called when an event is to be shown: its first failure on a connection, unless the same was shown less than
// HeadsetHealthCooldownSeconds ago (main queue)
@property (nonatomic, copy, nullable) void (^surfaceHandler)(HeadsetHealthEvent *event);
// Called when the events of a pair of headphones change: counted, cleared by a success, dismissed, a new connection
@property (nonatomic, copy, nullable) void (^changeHandler)(NSString *address);
// How a command went. A failure of an automatic one is counted; a critical one also stops running automatically for the
// rest of the connection (the runner has already tried it as often as it asks). A success clears its event. Returns the
// event the failure went into, nil when there is none
- (nullable HeadsetHealthEvent *)recordReport:(HeadsetCommandReport *)report ofCommand:(HeadsetCommand *)command address:(NSString *)address
    NS_SWIFT_NAME(record(_:of:address:));
// NO for a critical command whose retries ran out on this connection
- (BOOL)shouldRunAutomatically:(HeadsetCommand *)command address:(NSString *)address;
// The commands of the plan without those
- (NSArray<HeadsetCommand *> *)commandsToRunAutomatically:(NSArray<HeadsetCommand *> *)commands address:(NSString *)address
    NS_SWIFT_NAME(commandsToRunAutomatically(_:address:));
// A new connection: its events start over (when they were last shown is kept, for the cooldown)
- (void)startConnectionForAddress:(NSString *)address;
// The user closed the event's banner, or retried it by hand: it may run automatically again
- (void)dismissEvent:(NSString *)key;
- (void)allowAgain:(NSString *)key;
- (NSArray<HeadsetHealthEvent *> *)eventsForAddress:(NSString *)address;
// Critical events not dismissed (what the menu bar icon's dot and the banner show)
- (NSArray<HeadsetHealthEvent *> *)openCriticalEventsForAddress:(NSString *)address;
@end

#pragma mark Channel

// Runs commands on the headphones and gives one report per command (main queue, once). StreamController's
// sendCommands:systemState:reportCompletion: in the app; a fake in the tests
typedef void (^HeadsetCommandExecutorCompletion)(NSDictionary<NSString *, HeadsetCommandReport *> *reports);
typedef void (^HeadsetCommandExecutor)(NSArray<HeadsetCommand *> *commands, HeadsetCommandExecutorCompletion completion);

// Which operation goes first when several wait: lower first, then in the order they came
typedef NS_ENUM(NSInteger, HeadsetControlPriority) {
    HeadsetControlPriorityCriticalHook,
    HeadsetControlPriorityUserWrite,
    HeadsetControlPriorityOptionalHook,
    HeadsetControlPriorityQuery,
};

extern const double HeadsetControlCoalesceSeconds;   // 0.15: writes of one control are this far apart at least
extern const double HeadsetControlMaxQueueSeconds;   // 10: an operation that waited longer is dropped as busy

// The controls of one pair of headphones and their operations, one at a time. A write is not sent at once: the latest
// value of a control waits HeadsetControlCoalesceSeconds (and that long after the previous write of it), and values given
// meanwhile replace it, so dragging a slider sends a few writes and the last one is the final value. Operations go in
// HeadsetControlPriority order and at most HeadsetFramesPerSecond. A lost link cancels everything: values become unknown
// (or assumed, for controls the headphones remember), without an error
@interface HeadsetControlChannel : NSObject

- (instancetype)initWithAddress:(NSString *)address controls:(NSArray<HeadsetControl *> *)controls clock:(id<HeadsetControlClock>)clock
                       executor:(HeadsetCommandExecutor)executor;
@property (nonatomic, readonly, copy) NSString *address;
// The controls (with state) of the plugins on for these headphones; states of controls no longer there are dropped
@property (nonatomic, copy) NSArray<HeadsetControl *> *controls;
// A control's state changed (main queue)
@property (nonatomic, copy, nullable) void (^stateHandler)(NSString *key, HeadsetControlState *state);
// How each operation went, hooks included (for HeadsetHealthMonitor and the log)
@property (nonatomic, copy, nullable) void (^reportHandler)(HeadsetCommand *command, HeadsetCommandReport *report);
// The most recent failure of a background automatic query, shown once at the top of the controls card instead of stamping
// an inline error under every control. Cleared on any successful control operation, Retry, dismiss, or linkLost
@property (nonatomic, readonly, nullable) HeadsetControlError *readFailure;
@property (nonatomic, copy, nullable) void (^readFailureHandler)(HeadsetControlError * _Nullable failure);

- (HeadsetControlState *)stateForControl:(NSString *)key;
@property (nonatomic, readonly) NSDictionary<NSString *, HeadsetControlState *> *states;
- (nullable HeadsetControl *)controlForKey:(NSString *)key;

// The user chose a value (key: HeadsetControl.key). NO when there is no such control with a write, or the value is not one
// of its values
- (BOOL)setValue:(id)value forControl:(NSString *)key NS_SWIFT_NAME(setValue(_:forControl:));
// Read the value now. NO when the control has no query
- (BOOL)queryControl:(NSString *)key;
// An action's steps; completion (main queue) with how it went. NO when the control is not an action
- (BOOL)runAction:(NSString *)key completion:(nullable void (^)(HeadsetCommandReport *report))completion;
// An automatic command, before user writes when critical, after them otherwise. A command that sets a control moves the
// control's state as a write does
- (void)runHook:(HeadsetCommand *)command completion:(nullable void (^)(HeadsetCommandReport *report))completion;
// A command that ran elsewhere (a "set" hook the session or the app ran, not through this channel) went as report: a
// command that sets one of these controls moves its state as the control's own write would, from the state it has now.
// Nothing for other commands, nor for a report of a command that did not run
- (void)applyReport:(HeadsetCommandReport *)report ofCommand:(HeadsetCommand *)command NS_SWIFT_NAME(apply(_:of:));
// A value kept from before (the app's saved state). Headphones that keep it (remember: device) show it as assumed,
// restored. A control that is only sent again (onConnect: restore) keeps it to send at the next linkReady, and shows it once
// sent: until then nothing says the headphones have it
- (void)restoreValue:(id)value forControl:(NSString *)key;
// The link to the headphones is ready (linkReady): controls read or written as their onConnect says
- (void)linkReady;
// The same; onConnect NO leaves the onConnect reads and restores out (the user's own operations work as after linkReady)
- (void)linkReadyRunningOnConnect:(BOOL)onConnect NS_SWIFT_NAME(linkReady(runningOnConnect:));
// The link is gone: everything waiting or under way is dropped
- (void)linkLost;
@property (nonatomic, readonly) BOOL linkUp;
// The error shown next to a control was seen
- (void)clearErrorForControl:(NSString *)key;
// Dismiss the top-slot notice for background automatic query failures
- (void)clearReadFailure;
// Re-queue automatic queries for all currently queryable controls (clears readFailure first)
- (void)refreshAllQueryableControls;
// Operations waiting (not counting the one under way, nor writes still being gathered)
@property (nonatomic, readonly) NSUInteger queuedOperations;
@property (nonatomic, readonly) BOOL busy;

@end

NS_ASSUME_NONNULL_END
