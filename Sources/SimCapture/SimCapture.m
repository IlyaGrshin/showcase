#import "SimCapture.h"
#import <objc/message.h>
#include <dlfcn.h>
#include <mach/mach_time.h>

@implementation SCFramebuffer {
    id _screen;
    NSUUID *_damageID;
    NSUUID *_surfacesID;
    IOSurfaceRef _surface;
    dispatch_queue_t _queue;
}

static id send(id target, NSString *selector) {
    return ((id(*)(id, SEL))objc_msgSend)(target, NSSelectorFromString(selector));
}

- (nullable instancetype)initWithUDID:(NSString *)udid error:(NSError **)error {
    if (!(self = [super init])) return nil;
    NSString *developer = [[[NSProcessInfo processInfo] environment] objectForKey:@"DEVELOPER_DIR"] ?: @"/Applications/Xcode.app/Contents/Developer";
    dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW);
    NSString *simulatorKit = [[developer stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"SharedFrameworks/SimulatorKit.framework/SimulatorKit"];
    dlopen(simulatorKit.fileSystemRepresentation, RTLD_NOW);
    Class contextClass = NSClassFromString(@"SimServiceContext");
    if (!contextClass) return [self fail:error message:@"CoreSimulator isn't available"];
    id context = ((id(*)(id, SEL, id, NSError **))objc_msgSend)(contextClass, NSSelectorFromString(@"sharedServiceContextForDeveloperDir:error:"), developer, error);
    id set = context ? ((id(*)(id, SEL, NSError **))objc_msgSend)(context, NSSelectorFromString(@"defaultDeviceSetWithError:"), error) : nil;
    id device = nil;
    for (id candidate in [set valueForKey:@"devices"]) {
        if ([[[candidate valueForKey:@"UDID"] UUIDString] isEqualToString:udid]) device = candidate;
    }
    if (!device) return [self fail:error message:[NSString stringWithFormat:@"No simulator %@", udid]];
    CGSize best = CGSizeZero;
    for (id port in [[device valueForKey:@"io"] valueForKey:@"ioPorts"]) {
        id descriptor = send(port, @"descriptor");
        if (![descriptor respondsToSelector:NSSelectorFromString(@"framebufferSurface")]) continue;
        CGSize size = ((CGSize(*)(id, SEL))objc_msgSend)(descriptor, NSSelectorFromString(@"displaySize"));
        if (size.width * size.height > best.width * best.height) { best = size; _screen = descriptor; }
    }
    if (!_screen) return [self fail:error message:@"The simulator has no framebuffer screen"];
    _size = best;
    _surface = (__bridge_retained IOSurfaceRef)send(_screen, @"framebufferSurface");
    _queue = dispatch_queue_create("showcase.framebuffer", DISPATCH_QUEUE_SERIAL);
    return self;
}

- (nullable instancetype)fail:(NSError **)error message:(NSString *)message {
    if (error) *error = [NSError errorWithDomain:@"SimCapture" code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
    return nil;
}

- (nullable IOSurfaceRef)surface { return _surface; }

- (void)startWithHandler:(void (^)(IOSurfaceRef, uint64_t))handler {
    __weak SCFramebuffer *weakSelf = self;
    _surfacesID = [NSUUID UUID];
    ((void(*)(id, SEL, id, id))objc_msgSend)(_screen, NSSelectorFromString(@"registerCallbackWithUUID:ioSurfacesChangeCallback:"), _surfacesID, ^(id surfaces) {
        SCFramebuffer *strongSelf = weakSelf;
        if (!strongSelf) return;
        id surface = send(strongSelf->_screen, @"framebufferSurface");
        dispatch_async(strongSelf->_queue, ^{
            if (strongSelf->_surface) CFRelease(strongSelf->_surface);
            strongSelf->_surface = (__bridge_retained IOSurfaceRef)surface;
        });
    });
    _damageID = [NSUUID UUID];
    ((void(*)(id, SEL, id, id))objc_msgSend)(_screen, NSSelectorFromString(@"registerCallbackWithUUID:damageRectanglesCallback:"), _damageID, ^(NSArray *rects) {
        uint64_t now = mach_absolute_time();
        SCFramebuffer *strongSelf = weakSelf;
        if (!strongSelf) return;
        dispatch_sync(strongSelf->_queue, ^{
            if (strongSelf->_surface) handler(strongSelf->_surface, now);
        });
    });
    // The first frame as it is now.
    dispatch_async(_queue, ^{ if (self->_surface) handler(self->_surface, mach_absolute_time()); });
}

- (void)stop {
    if (_damageID) ((void(*)(id, SEL, id))objc_msgSend)(_screen, NSSelectorFromString(@"unregisterDamageRectanglesCallbackWithUUID:"), _damageID);
    if (_surfacesID) ((void(*)(id, SEL, id))objc_msgSend)(_screen, NSSelectorFromString(@"unregisterIOSurfacesChangeCallbackWithUUID:"), _surfacesID);
    _damageID = nil; _surfacesID = nil;
    dispatch_sync(_queue, ^{});
}

- (void)dealloc {
    [self stop];
    if (_surface) CFRelease(_surface);
}
@end
