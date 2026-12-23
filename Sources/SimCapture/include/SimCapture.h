#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>

NS_ASSUME_NONNULL_BEGIN

/// A booted simulator's main screen, read straight from its framebuffer through CoreSimulator and SimulatorKit
/// (private: the screen is a `SimDisplayIOSurfaceRenderable` IO port). Every change of the screen calls the
/// handler with the framebuffer and the host's `mach_absolute_time` of the change, at the display's own cadence.
@interface SCFramebuffer : NSObject
- (nullable instancetype)initWithUDID:(NSString *)udid error:(NSError **)error;
@property (nonatomic, readonly) CGSize size;
/// The current framebuffer (it can be replaced, e.g. on rotation; the handler always gets the current one).
@property (nonatomic, readonly, nullable) IOSurfaceRef surface;
- (void)startWithHandler:(void (^)(IOSurfaceRef surface, uint64_t machTime))handler;
- (void)stop;
@end

NS_ASSUME_NONNULL_END
