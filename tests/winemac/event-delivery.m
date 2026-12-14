/* Test the actual event type, posting/pruning and claiming methods with a
 * minimal Cocoa queue shell. Payloads remain alive until all workers finish. */
#import <Foundation/Foundation.h>
#include <libkern/OSAtomic.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include "macdrv_cocoa.h"
#define ERR(...) ((void)0)

@class WineWindow;
#include "event-references.inc"

// Joined workers release Foundation's thread-local autorelease pages before
// LSan runs; libdispatch's persistent global worker pool cannot be joined.
static void *run_block(void *context)
{
    dispatch_block_t block = context;
    @autoreleasepool { block(); }
    Block_release(block);
    return NULL;
}

static pthread_t start_worker(dispatch_block_t block)
{
    pthread_t thread;
    int error = pthread_create(&thread, NULL, run_block, Block_copy(block));
    assert(error == 0);
    return thread;
}

static void concurrent_references(void)
{
    macdrv_event *event = macdrv_create_event(APP_ACTIVATED, nil);
    macdrv_query *query = macdrv_create_query();
    pthread_t threads[4];
    for (int i = 0; i < 4; ++i)
        threads[i] = start_worker(^{
            @autoreleasepool {
                for (int j = 0; j < 2000; ++j) {
                    macdrv_retain_event(event);
                    macdrv_retain_query(query);
                    macdrv_release_query(query);
                    macdrv_release_event(event);
                }
            }
        });
    for (int i = 0; i < 4; ++i) {
        int error = pthread_join(threads[i], NULL);
        assert(error == 0);
    }
    assert(atomic_load(&event->refs) == 1);
    assert(atomic_load(&query->refs) == 1);
    macdrv_release_event(event);
    macdrv_release_query(query);
    puts("PASS: concurrent event/query references and final release");
}

@interface MacDrvEvent : NSObject { @public macdrv_event *event; }
@end
@implementation MacDrvEvent
@end
@interface WineEventQueue : NSObject
{
    NSMutableArray *events;
    NSLock *eventsLock;
    int fds[2];
    BOOL pipeSignaled;
    _Atomic int signalCount;
}
- (void)signalEventAvailable;
- (void)postEventObject:(MacDrvEvent *)event;
- (MacDrvEvent *)getEventMatchingMask:(macdrv_event_mask)mask;
- (NSUInteger)count;
- (int)signalCount;
@end
@implementation WineEventQueue
- (id)init
{
    self = [super init];
    if (self) {
        events = [[NSMutableArray alloc] init];
        eventsLock = [[NSLock alloc] init];
        assert(pipe(fds) == 0);
        assert(fcntl(fds[0], F_SETFL, O_NONBLOCK) == 0);
        assert(fcntl(fds[1], F_SETFL, O_NONBLOCK) == 0);
    }
    return self;
}
- (void)signalEventAvailable
{
    atomic_fetch_add(&signalCount, 1);
    assert(write(fds[1], "x", 1) == 1);
}
- (int)signalCount
{
    return atomic_load(&signalCount);
}
#include "event-post.inc"
#include "event-get.inc"
- (NSUInteger)count
{
    [eventsLock lock];
    NSUInteger count = [events count];
    [eventsLock unlock];
    return count;
}
- (void)dealloc
{
    [events release];
    [eventsLock release];
    close(fds[0]);
    close(fds[1]);
    [super dealloc];
}
@end

static MacDrvEvent *wrap(macdrv_event *event, int type, int deliveries)
{
    event->type = type;
    atomic_init(&event->deliver, deliveries);
    MacDrvEvent *result = [[MacDrvEvent alloc] init];
    result->event = event;
    return [result autorelease];
}

static void concurrent_delivery(int budget)
{
    enum { queue_count = 4 };
    for (int iteration = 0; iteration < 64; ++iteration) @autoreleasepool {
        macdrv_event event = {0}, noise = {0};
        MacDrvEvent *shared = wrap(&event, APP_DEACTIVATED, budget);
        MacDrvEvent *unrelated = wrap(&noise, APP_QUIT_REQUESTED, INT_MAX);
        NSMutableArray *queues = [NSMutableArray array];
        for (int i = 0; i < queue_count; ++i) {
            WineEventQueue *queue = [[WineEventQueue alloc] init];
            [queue postEventObject:shared];
            assert(![queue getEventMatchingMask:event_mask_for_type(APP_ACTIVATED)]);
            [queues addObject:queue];
            [queue release];
        }
        assert(atomic_load(&event.deliver) == budget);
        pthread_t threads[queue_count];
        dispatch_semaphore_t start = dispatch_semaphore_create(0);
        __block atomic_int delivered = 0;
        for (int i = 0; i < queue_count; ++i) {
            WineEventQueue *queue = queues[i];
            threads[i] = start_worker(^{
                @autoreleasepool {
                    dispatch_semaphore_wait(start, DISPATCH_TIME_FOREVER);
                    // Pruning on one queue races with claiming on another.
                    [queue postEventObject:unrelated];
                    if ([queue getEventMatchingMask:event_mask_for_type(APP_DEACTIVATED)])
                        atomic_fetch_add(&delivered, 1);
                    [queue postEventObject:unrelated];
                }
            });
        }
        for (int i = 0; i < queue_count; ++i) dispatch_semaphore_signal(start);
        for (int i = 0; i < queue_count; ++i) {
            int error = pthread_join(threads[i], NULL);
            assert(error == 0);
        }
        int expected = budget < queue_count ? budget : queue_count;
        assert(atomic_load(&delivered) == expected);
        if (budget == INT_MAX) assert(atomic_load(&event.deliver) == INT_MAX);
        else if (budget > queue_count) assert(atomic_load(&event.deliver) == budget - queue_count);
        else assert(atomic_load(&event.deliver) <= 0);
        for (WineEventQueue *queue in queues)
            assert(![queue getEventMatchingMask:event_mask_for_type(APP_DEACTIVATED)]);
        dispatch_release(start);
    }
}

static void mouse_coalescing(int first_budget, int second_budget)
{
    @autoreleasepool {
        WineEventQueue *queue = [[[WineEventQueue alloc] init] autorelease];
        macdrv_event first = {0}, second = {0};
        MacDrvEvent *one = wrap(&first, MOUSE_MOVED_RELATIVE, first_budget);
        MacDrvEvent *two = wrap(&second, MOUSE_MOVED_RELATIVE, second_budget);
        first.mouse_moved.x = 1;
        first.mouse_moved.y = 2;
        second.mouse_moved.x = 3;
        second.mouse_moved.y = 4;
        second.mouse_moved.time_ms = 9;
        [queue postEventObject:one];
        [queue postEventObject:two];
        BOOL merged = first_budget == INT_MAX && second_budget == INT_MAX;
        assert([queue count] == (merged ? 1 : 2));
        assert([queue signalCount] == 1);
        assert([queue getEventMatchingMask:event_mask_for_type(MOUSE_MOVED_RELATIVE)]->event == &first);
        assert(first.mouse_moved.x == (merged ? 4 : 1));
        assert(first.mouse_moved.y == (merged ? 6 : 2));
        if (merged) assert(first.mouse_moved.time_ms == 9);
        else assert([queue getEventMatchingMask:event_mask_for_type(MOUSE_MOVED_RELATIVE)]->event == &second);
    }
}

static void mouse_signal_coalescing(void)
{
    @autoreleasepool {
        WineEventQueue *queue = [[[WineEventQueue alloc] init] autorelease];
        macdrv_event first = {0}, next = {0};
        MacDrvEvent *one = wrap(&first, MOUSE_MOVED_ABSOLUTE, INT_MAX);
        [queue postEventObject:one];
        for (int i = 1; i < 500; ++i) {
            next.mouse_moved.x = i;
            next.mouse_moved.y = i * 2;
            next.mouse_moved.time_ms = (unsigned long)i;
            MacDrvEvent *ev = wrap(&next, MOUSE_MOVED_ABSOLUTE, INT_MAX);
            [queue postEventObject:ev];
        }
        /* 500 coalesced moves must write to the wakeup pipe exactly once. */
        assert([queue count] == 1);
        assert([queue signalCount] == 1);
        /* A non-matching mask must re-signal so the queued move still wakes the event loop. */
        assert([queue getEventMatchingMask:event_mask_for_type(APP_ACTIVATED)] == nil);
        assert([queue signalCount] == 2);
        MacDrvEvent *popped = [queue getEventMatchingMask:event_mask_for_type(MOUSE_MOVED_ABSOLUTE)];
        assert(popped && popped->event == &first);
        assert(first.mouse_moved.x == 499 && first.mouse_moved.y == 998 && first.mouse_moved.time_ms == 499);
    }
}

int main(void)
{
    alarm(60);
    concurrent_references();
    for (int budget = 0; budget <= 2; ++budget) concurrent_delivery(budget);
    concurrent_delivery(6);
    concurrent_delivery(INT_MAX);
    mouse_coalescing(INT_MAX, INT_MAX);
    mouse_coalescing(1, INT_MAX);
    mouse_coalescing(INT_MAX, 1);
    mouse_signal_coalescing();
    puts("PASS: event delivery quotas, concurrent pruning, broadcast, masks and mouse coalescing");
}
