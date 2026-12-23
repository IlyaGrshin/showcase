// Slows the app's time by SHOWCASE_TIME_SCALE (N), so a recording gives the render server N times longer for every
// frame of every animation; the renderer plays the capture back N times faster. Injected only for such takes.
//
// The app sees a clock that runs N times slower than the host's from the moment this loads: CACurrentMediaTime,
// display link and touch timestamps are mapped onto it (so frame-driven animations, SwiftUI's and the app's own, and
// gesture velocities stay true in it), and everything that waits is stretched N times (dispatch_after, dispatch
// timers, Task.sleep, NSTimer, performSelector:afterDelay:, and the network: responses and web socket messages are
// held back so they take as long on the slow clock as they did on the host's). Core Animation runs in the render server on the host's
// clock, so every animation is added with its speed divided by N and its begin time moved onto the host's clock.
// Only this dylib's own calls aren't interposed (ShowcaseTouches' are: it logs touches in mach time, the host's).

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <time.h>

static double gScale = 1;
static double gOrigin = 0;  // host media time when the slow clock starts; both clocks agree there

static inline double toVirtual(double real) { return gOrigin + (real - gOrigin) / gScale; }
static inline double toReal(double virtual) { return gOrigin + (virtual - gOrigin) * gScale; }

#define INTERPOSE(replacement, original) \
    __attribute__((used)) static const struct { const void *r; const void *o; } _interpose_##original \
    __attribute__((section("__DATA,__interpose"))) = { (const void *)(unsigned long)&replacement, (const void *)(unsigned long)&original };

// MARK: - The clock

static CFTimeInterval st_CACurrentMediaTime(void) {
    return gScale == 1 ? CACurrentMediaTime() : toVirtual(CACurrentMediaTime());
}
INTERPOSE(st_CACurrentMediaTime, CACurrentMediaTime)

// MARK: - Waits

/// A deadline N times as far away. libdispatch's encoding: uptime in mach ticks, continuous time in mach ticks with
/// bit 63 set (Swift concurrency's sleeps), wall clock with bits 63 and 62 (left alone).
static dispatch_time_t stretch(dispatch_time_t when) {
    if (gScale == 1 || when == DISPATCH_TIME_NOW || when == DISPATCH_TIME_FOREVER || (when >> 62) == 3) return when;
    const uint64_t continuousFlag = 1ull << 63;
    BOOL continuous = (when & continuousFlag) != 0;
    uint64_t value = when & ~continuousFlag;
    uint64_t now = continuous ? mach_continuous_time() : mach_absolute_time();
    if (value <= now) return when;
    double later = (double)(value - now) * gScale;
    if (later > (double)(UINT64_MAX >> 3)) return DISPATCH_TIME_FOREVER;
    return (now + (uint64_t)later) | (continuous ? continuousFlag : 0);
}

static void st_dispatch_after(dispatch_time_t when, dispatch_queue_t queue, dispatch_block_t block) {
    dispatch_after(stretch(when), queue, block);
}
INTERPOSE(st_dispatch_after, dispatch_after)

static void st_dispatch_after_f(dispatch_time_t when, dispatch_queue_t queue, void *context, dispatch_function_t work) {
    dispatch_after_f(stretch(when), queue, context, work);
}
INTERPOSE(st_dispatch_after_f, dispatch_after_f)

static void st_dispatch_source_set_timer(dispatch_source_t source, dispatch_time_t start, uint64_t interval, uint64_t leeway) {
    if (gScale != 1 && interval != DISPATCH_TIME_FOREVER) interval = (uint64_t)((double)interval * gScale);
    dispatch_source_set_timer(source, stretch(start), interval, leeway);
}
INTERPOSE(st_dispatch_source_set_timer, dispatch_source_set_timer)

// Swift concurrency's global executor hooks (swift/Runtime/ConcurrencyHooks.def): Task.sleep goes through these.
typedef void (*DelayOriginal)(unsigned long long delay, void *job);
typedef void (*DelayHook)(unsigned long long delay, void *job, DelayOriginal original);
typedef void (*DeadlineOriginal)(long long sec, long long nsec, long long tsec, long long tnsec, int clock, void *job);
typedef void (*DeadlineHook)(long long sec, long long nsec, long long tsec, long long tnsec, int clock, void *job, DeadlineOriginal original);

static void delayHook(unsigned long long delay, void *job, DelayOriginal original) {
    original((unsigned long long)((double)delay * gScale), job);
}

static void deadlineHook(long long sec, long long nsec, long long tsec, long long tnsec, int clock, void *job, DeadlineOriginal original) {
    // Swift's clock ids: 1 continuous (CLOCK_MONOTONIC_RAW), 2 suspending (CLOCK_UPTIME_RAW).
    uint64_t now = clock_gettime_nsec_np(clock == 1 ? CLOCK_MONOTONIC_RAW : CLOCK_UPTIME_RAW);
    long double deadline = (long double)sec * 1e9L + (long double)nsec;
    if (deadline > (long double)now) {
        long double later = (long double)now + (deadline - (long double)now) * gScale;
        sec = (long long)(later / 1e9L);
        nsec = (long long)(later - (long double)sec * 1e9L);
        long double tolerance = ((long double)tsec * 1e9L + (long double)tnsec) * gScale;
        tsec = (long long)(tolerance / 1e9L);
        tnsec = (long long)(tolerance - (long double)tsec * 1e9L);
    }
    original(sec, nsec, tsec, tnsec, clock, job);
}

// MARK: - Swizzles

static void swizzle(Class cls, SEL selector, IMP replacement, IMP *original) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return;
    *original = method_setImplementation(method, replacement);
}

static void swizzleClass(Class cls, SEL selector, IMP replacement, IMP *original) {
    swizzle(object_getClass(cls), selector, replacement, original);
}

static IMP origLinkTimestamp, origLinkTarget, origLinkDuration, origTouchTimestamp, origEventTimestamp;
static double st_linkTimestamp(id self, SEL _cmd) { return toVirtual(((double (*)(id, SEL))origLinkTimestamp)(self, _cmd)); }
static double st_linkTarget(id self, SEL _cmd) { return toVirtual(((double (*)(id, SEL))origLinkTarget)(self, _cmd)); }
static double st_linkDuration(id self, SEL _cmd) { return ((double (*)(id, SEL))origLinkDuration)(self, _cmd) / gScale; }
static double st_touchTimestamp(id self, SEL _cmd) { return toVirtual(((double (*)(id, SEL))origTouchTimestamp)(self, _cmd)); }
static double st_eventTimestamp(id self, SEL _cmd) { return toVirtual(((double (*)(id, SEL))origEventTimestamp)(self, _cmd)); }

/// Animations run in the render server on host time: slowed by their speed, and their begin time put on the host's
/// clock. UIKit's delayed animations give it relative to the commit (`beginTimeMode` "relative", e.g. 0.05): that
/// delay is stretched. An absolute one given on the app's clock (a start tied to CACurrentMediaTime) is moved onto the
/// host's; one given on the host's (code that read it before this loaded, or a framework's own) is told apart by
/// which clock it is closer to. `SHOWCASE_TIME_DEBUG` logs each conversion.
static IMP origAddAnimation;
static NSString *beginTimeMode(CAAnimation *animation) {
    static SEL selector;
    if (!selector) selector = NSSelectorFromString(@"beginTimeMode");
    return [animation respondsToSelector:selector] ? [animation valueForKey:@"beginTimeMode"] : nil;
}
static void st_addAnimation(CALayer *self, SEL _cmd, CAAnimation *animation, NSString *key) {
    if (animation && gScale != 1) {
        CAAnimation *slowed = [animation copy];
        slowed.speed = animation.speed / gScale;
        double begin = animation.beginTime;
        if (begin != 0) {
            double now = CACurrentMediaTime();  // host time: this dylib's own call
            if ([beginTimeMode(animation) isEqualToString:@"relative"]) {
                slowed.beginTime = begin * gScale;
            } else if (fabs(begin - toVirtual(now)) < fabs(begin - now)) {
                slowed.beginTime = toReal(begin);
            }
            if (getenv("SHOWCASE_TIME_DEBUG")) NSLog(@"[showcase-time] %@ %@ begin %.3f (%@) now %.3f, app %.3f → %.3f", NSStringFromClass([animation class]), key, begin, beginTimeMode(animation), now, toVirtual(now), slowed.beginTime);
        }
        animation = slowed;
    }
    ((void (*)(id, SEL, id, id))origAddAnimation)(self, _cmd, animation, key);
}

static IMP origScheduledTarget, origScheduledBlock, origTimerTarget, origTimerBlock, origPerformAfter, origPerformAfterModes;
static id st_scheduledTarget(id self, SEL _cmd, NSTimeInterval ti, id target, SEL sel, id info, BOOL repeats) {
    return ((id (*)(id, SEL, NSTimeInterval, id, SEL, id, BOOL))origScheduledTarget)(self, _cmd, ti * gScale, target, sel, info, repeats);
}
static id st_scheduledBlock(id self, SEL _cmd, NSTimeInterval ti, BOOL repeats, id block) {
    return ((id (*)(id, SEL, NSTimeInterval, BOOL, id))origScheduledBlock)(self, _cmd, ti * gScale, repeats, block);
}
static id st_timerTarget(id self, SEL _cmd, NSTimeInterval ti, id target, SEL sel, id info, BOOL repeats) {
    return ((id (*)(id, SEL, NSTimeInterval, id, SEL, id, BOOL))origTimerTarget)(self, _cmd, ti * gScale, target, sel, info, repeats);
}
static id st_timerBlock(id self, SEL _cmd, NSTimeInterval ti, BOOL repeats, id block) {
    return ((id (*)(id, SEL, NSTimeInterval, BOOL, id))origTimerBlock)(self, _cmd, ti * gScale, repeats, block);
}
static void st_performAfter(id self, SEL _cmd, SEL sel, id arg, NSTimeInterval delay) {
    ((void (*)(id, SEL, SEL, id, NSTimeInterval))origPerformAfter)(self, _cmd, sel, arg, delay * gScale);
}
static void st_performAfterModes(id self, SEL _cmd, SEL sel, id arg, NSTimeInterval delay, NSArray *modes) {
    ((void (*)(id, SEL, SEL, id, NSTimeInterval, id))origPerformAfterModes)(self, _cmd, sel, arg, delay * gScale, modes);
}

// MARK: - The network

/// A response is held back (N − 1) times as long as it took, so the app waits as long on its slow clock as it would
/// have on the host's: with live data arriving at host speed, a chart's fresh data came in 4× sooner than in a
/// normal take, in the middle of its entrance. Re-delivered on the queue the response came on.
static void deliverLater(double since, void (^deliver)(void)) {
    double waited = CACurrentMediaTime() - since;  // host time: this dylib's own call
    NSOperationQueue *queue = NSOperationQueue.currentQueue;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waited * (gScale - 1) * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (queue) [queue addOperationWithBlock:deliver]; else deliver();
    });
}

typedef void (^DataCompletion)(NSData *, NSURLResponse *, NSError *);
static DataCompletion slowed(DataCompletion handler) {
    if (!handler) return handler;
    double since = CACurrentMediaTime();
    return ^(NSData *data, NSURLResponse *response, NSError *error) {
        deliverLater(since, ^{ handler(data, response, error); });
    };
}

// The public methods call the underscored ones (async `data(for:)` uses those directly): a handler is slowed once.
static __thread int insideDataTask;
static IMP origDataRequest, origDataURL, origDataRequestDelegate, origDataURLDelegate, origReceive;
static id st_dataRequest(id self, SEL _cmd, id request, DataCompletion handler) {
    insideDataTask++;
    id task = ((id (*)(id, SEL, id, id))origDataRequest)(self, _cmd, request, slowed(handler));
    insideDataTask--;
    return task;
}
static id st_dataURL(id self, SEL _cmd, id url, DataCompletion handler) {
    insideDataTask++;
    id task = ((id (*)(id, SEL, id, id))origDataURL)(self, _cmd, url, slowed(handler));
    insideDataTask--;
    return task;
}
static id st_dataRequestDelegate(id self, SEL _cmd, id request, id delegate, DataCompletion handler) {
    return ((id (*)(id, SEL, id, id, id))origDataRequestDelegate)(self, _cmd, request, delegate, insideDataTask ? handler : slowed(handler));
}
static id st_dataURLDelegate(id self, SEL _cmd, id url, id delegate, DataCompletion handler) {
    return ((id (*)(id, SEL, id, id, id))origDataURLDelegate)(self, _cmd, url, delegate, insideDataTask ? handler : slowed(handler));
}
/// A web socket's next message, as late on the slow clock as it was on the host's: a ticker pushing every second
/// pushes every second of the app's time.
static void st_receive(id self, SEL _cmd, void (^handler)(id, NSError *)) {
    double since = CACurrentMediaTime();
    void (^wrapped)(id, NSError *) = handler ? ^(id message, NSError *error) {
        deliverLater(since, ^{ handler(message, error); });
    } : nil;
    ((void (*)(id, SEL, id))origReceive)(self, _cmd, wrapped);
}

// MARK: - Scrolling

/// UIKit steps a decelerating scroll view by its update cycle's time, the host's (it doesn't come through
/// CACurrentMediaTime or a display link), against a start taken on the app's clock: the first step saw seconds pass,
/// and a flicked list jumped to where it would have stopped. A host time is put on the app's clock; one already on it
/// (a nested call) is left as it is.
static double appTime(double t) {
    double now = CACurrentMediaTime();  // host time: this dylib's own call
    return fabs(t - now) < fabs(t - toVirtual(now)) ? toVirtual(t) : t;
}

static IMP origSmooth, origSmoothSync, origSmoothAsync;
static void st_smooth(id self, SEL _cmd, double time) { ((void (*)(id, SEL, double))origSmooth)(self, _cmd, appTime(time)); }
static void st_smoothSync(id self, SEL _cmd, double time) { ((void (*)(id, SEL, double))origSmoothSync)(self, _cmd, appTime(time)); }
static void st_smoothAsync(id self, SEL _cmd, double time, id state) {
    ((void (*)(id, SEL, double, id))origSmoothAsync)(self, _cmd, appTime(time), state);
}

__attribute__((constructor)) static void showcaseTimeInit(void) {
    double scale = [NSProcessInfo.processInfo.environment[@"SHOWCASE_TIME_SCALE"] doubleValue];
    if (scale <= 1) return;
    gOrigin = CACurrentMediaTime();
    gScale = scale;

    void *concurrency = dlopen("/usr/lib/swift/libswift_Concurrency.dylib", RTLD_NOW);
    DelayHook *delay = concurrency ? (DelayHook *)dlsym(concurrency, "swift_task_enqueueGlobalWithDelay_hook") : NULL;
    DeadlineHook *deadline = concurrency ? (DeadlineHook *)dlsym(concurrency, "swift_task_enqueueGlobalWithDeadline_hook") : NULL;
    if (delay) *delay = delayHook;
    if (deadline) *deadline = deadlineHook;

    swizzle([CADisplayLink class], @selector(timestamp), (IMP)st_linkTimestamp, &origLinkTimestamp);
    swizzle([CADisplayLink class], @selector(targetTimestamp), (IMP)st_linkTarget, &origLinkTarget);
    swizzle([CADisplayLink class], @selector(duration), (IMP)st_linkDuration, &origLinkDuration);
    swizzle([UITouch class], @selector(timestamp), (IMP)st_touchTimestamp, &origTouchTimestamp);
    swizzle([UIEvent class], @selector(timestamp), (IMP)st_eventTimestamp, &origEventTimestamp);
    swizzle([CALayer class], @selector(addAnimation:forKey:), (IMP)st_addAnimation, &origAddAnimation);
    swizzleClass([NSTimer class], @selector(scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:), (IMP)st_scheduledTarget, &origScheduledTarget);
    swizzleClass([NSTimer class], @selector(scheduledTimerWithTimeInterval:repeats:block:), (IMP)st_scheduledBlock, &origScheduledBlock);
    swizzleClass([NSTimer class], @selector(timerWithTimeInterval:target:selector:userInfo:repeats:), (IMP)st_timerTarget, &origTimerTarget);
    swizzleClass([NSTimer class], @selector(timerWithTimeInterval:repeats:block:), (IMP)st_timerBlock, &origTimerBlock);
    swizzle([NSObject class], @selector(performSelector:withObject:afterDelay:), (IMP)st_performAfter, &origPerformAfter);
    swizzle([NSObject class], @selector(performSelector:withObject:afterDelay:inModes:), (IMP)st_performAfterModes, &origPerformAfterModes);
    swizzle([NSURLSession class], @selector(dataTaskWithRequest:completionHandler:), (IMP)st_dataRequest, &origDataRequest);
    swizzle([NSURLSession class], @selector(dataTaskWithURL:completionHandler:), (IMP)st_dataURL, &origDataURL);
    swizzle([NSURLSession class], NSSelectorFromString(@"_dataTaskWithRequest:delegate:completionHandler:"), (IMP)st_dataRequestDelegate, &origDataRequestDelegate);
    swizzle([NSURLSession class], NSSelectorFromString(@"_dataTaskWithURL:delegate:completionHandler:"), (IMP)st_dataURLDelegate, &origDataURLDelegate);
    swizzle([UIScrollView class], NSSelectorFromString(@"_smoothScrollWithUpdateTime:"), (IMP)st_smooth, &origSmooth);
    swizzle([UIScrollView class], NSSelectorFromString(@"_smoothScrollSyncWithUpdateTime:"), (IMP)st_smoothSync, &origSmoothSync);
    swizzle([UIScrollView class], NSSelectorFromString(@"_smoothScrollAsyncWithUpdateTime:state:"), (IMP)st_smoothAsync, &origSmoothAsync);
    Class webSocket = NSClassFromString(@"__NSURLSessionWebSocketTask") ?: NSURLSessionWebSocketTask.class;
    swizzle(webSocket, @selector(receiveMessageWithCompletionHandler:), (IMP)st_receive, &origReceive);
    NSLog(@"[showcase] time runs %.2gx slower (concurrency hooks: %s)", scale, delay && deadline ? "yes" : "no");
}
