// Simulator-only dylib injected by `showcase record` (DYLD_INSERT_LIBRARIES): draws every touch the app
// receives as an indicator in a pass-through window above the app, so the recording itself carries the
// fingers (taps, holds, drags) at their exact place and time; and logs each touch phase to a JSON-lines
// file for the renderer. Configured through environment variables (SHOWCASE_TOUCH_*).
// It also types text: a touch at the screen's left edge (x < 1.5, the scene's typing signal) never reaches
// the app or the indicators; when it lifts, the next string of SHOWCASE_TYPE_JOBS (a JSON array of
// {"text", "cps"}) is inserted into the first responder one character at a time, caret hidden meanwhile,
// so the keyboard shows no key presses and the field fills as if typed. A job {"tilt": [pitch, roll], "duration"}
// turns the phone instead: with SHOWCASE_MOTION=1, CMMotionManager's device motion is faked (the simulator has
// none) from a pose the tilts ease between, logged as "pose" lines (x pitch, y roll, degrees) for the 3D phone.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <mach/mach_time.h>
#import <TargetConditionals.h>
#import <CoreMotion/CoreMotion.h>
#if !TARGET_OS_SIMULATOR
#error ShowcaseTouches is for the iOS Simulator only.
#endif

static UIWindow *overlay;
static NSMapTable<UITouch *, CALayer *> *indicators;
static FILE *logFile;
static CGFloat diameter = 44;
static UIColor *fillColor;
static UIColor *strokeColor;
static NSArray<NSDictionary *> *typingJobs;
static NSUInteger nextTypingJob;
static NSHashTable<UITouch *> *signalTouches;
static BOOL drawIndicators;
static CALayer *marker;

static UIColor *colorFromHex(NSString *hex, CGFloat alpha) {
    unsigned int value = 0;
    [[NSScanner scannerWithString:[hex stringByReplacingOccurrencesOfString:@"#" withString:@""]] scanHexInt:&value];
    return [UIColor colorWithRed:((value >> 16) & 0xFF) / 255.0 green:((value >> 8) & 0xFF) / 255.0
                            blue:(value & 0xFF) / 255.0 alpha:alpha];
}

static void configure(void) {
    NSDictionary<NSString *, NSString *> *env = NSProcessInfo.processInfo.environment;
    if (env[@"SHOWCASE_TOUCH_SIZE"]) diameter = env[@"SHOWCASE_TOUCH_SIZE"].doubleValue;
    // Defaults read like iOS's own "Show Touches": a light translucent disc with a soft rim.
    NSString *color = env[@"SHOWCASE_TOUCH_COLOR"] ?: @"FFFFFF";
    CGFloat alpha = env[@"SHOWCASE_TOUCH_ALPHA"] ? env[@"SHOWCASE_TOUCH_ALPHA"].doubleValue : 0.55;
    fillColor = colorFromHex(color, alpha);
    strokeColor = colorFromHex(env[@"SHOWCASE_TOUCH_STROKE"] ?: @"000000", 0.12);
    NSString *path = env[@"SHOWCASE_TOUCH_LOG"];
    if (path.length) logFile = fopen(path.fileSystemRepresentation, "w");
    indicators = [NSMapTable weakToStrongObjectsMapTable];
    signalTouches = [NSHashTable weakObjectsHashTable];
    // The renderer draws touches by default (it knows when each starts and ends, so a ring can lead into the
    // touch); SHOWCASE_TOUCH_DRAW=1 draws them live in the app instead.
    drawIndicators = [env[@"SHOWCASE_TOUCH_DRAW"] isEqualToString:@"1"];
    NSString *jobs = env[@"SHOWCASE_TYPE_JOBS"];
    if (jobs.length) typingJobs = [NSJSONSerialization JSONObjectWithData:[jobs dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
}

static UIWindowScene *activeScene(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
        if ([scene isKindOfClass:UIWindowScene.class] && scene.activationState == UISceneActivationStateForegroundActive)
            return (UIWindowScene *)scene;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
        if ([scene isKindOfClass:UIWindowScene.class]) return (UIWindowScene *)scene;
    return nil;
}

static UIWindow *overlayWindow(void) {
    if (overlay) return overlay;
    UIWindowScene *scene = activeScene();
    if (!scene) return nil;
    overlay = [[UIWindow alloc] initWithWindowScene:scene];
    // Above the app's own overlay windows (alerts, the island transfer), never interactive.
    overlay.windowLevel = UIWindowLevelStatusBar + 1000;
    overlay.userInteractionEnabled = NO;
    overlay.backgroundColor = UIColor.clearColor;
    overlay.hidden = NO;
    return overlay;
}

/// Host media time (CACurrentMediaTime's clock), read from mach time: with the app's time slowed (ShowcaseTime.m)
/// CACurrentMediaTime is interposed here too, and the log must stay in host time, the capture's.
static double hostTime(void) {
    static mach_timebase_info_data_t timebase;
    if (timebase.denom == 0) mach_timebase_info(&timebase);
    return (double)mach_absolute_time() * timebase.numer / timebase.denom / 1e9;
}

static void logTouch(UITouch *touch, NSString *phase, CGPoint point) {
    if (!logFile) return;
    fprintf(logFile, "{\"t\":%.6f,\"id\":\"%p\",\"phase\":\"%s\",\"x\":%.2f,\"y\":%.2f}\n",
            hostTime(), (__bridge void *)touch, phase.UTF8String, point.x, point.y);
    fflush(logFile);
}

static void logMark(const char *phase) {
    if (!logFile) return;
    fprintf(logFile, "{\"t\":%.6f,\"id\":\"typing\",\"phase\":\"%s\",\"x\":0,\"y\":0}\n", hostTime(), phase);
    fflush(logFile);
}

static __weak UIResponder *foundResponder;

@interface UIResponder (ShowcaseTyping)
@end

@implementation UIResponder (ShowcaseTyping)
- (void)showcase_reportFirstResponder:(id)sender { foundResponder = self; }
@end

static UIResponder *firstResponder(void) {
    foundResponder = nil;
    [UIApplication.sharedApplication sendAction:@selector(showcase_reportFirstResponder:) to:nil from:nil forEvent:nil];
    return foundResponder;
}

static void startTilt(NSDictionary *job);

static void typeNext(void) {
    if (nextTypingJob >= typingJobs.count) { logMark("type-missing"); return; }
    NSDictionary *job = typingJobs[nextTypingJob++];
    if (job[@"tilt"]) { startTilt(job); return; }
    NSString *text = job[@"text"] ?: @"";
    double cps = [job[@"cps"] doubleValue] > 0 ? [job[@"cps"] doubleValue] : 12;
    UIResponder *responder = firstResponder();
    if (![responder conformsToProtocol:@protocol(UIKeyInput)]) { logMark("type-failed"); return; }
    id<UIKeyInput> input = (id<UIKeyInput>)responder;
    // The caret (and selection) take the field's tint: clear while typing, back with the last character.
    UIView *view = [responder isKindOfClass:UIView.class] ? (UIView *)responder : nil;
    UIColor *tint = view.tintColor;
    view.tintColor = UIColor.clearColor;
    NSMutableArray<NSString *> *characters = [NSMutableArray array];
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length) options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *character, NSRange range, NSRange enclosing, BOOL *stop) { [characters addObject:character]; }];
    logMark("type-began");
    if (characters.count == 0) { view.tintColor = tint; logMark("type-ended"); return; }
    for (NSUInteger i = 0; i < characters.count; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i / cps * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [input insertText:characters[i]];
            if (i == characters.count - 1) { view.tintColor = tint; logMark("type-ended"); }
        });
    }
}

/// Where a touch is on the screen, in the app's orientation.
static CGPoint screenPoint(UITouch *touch) {
    CGPoint inWindow = [touch locationInView:nil];
    CGPoint point = [touch.window convertPoint:inWindow toCoordinateSpace:touch.window.screen.coordinateSpace];
    // The keyboard's window gives infinity in landscape; it fills the screen.
    return isfinite(point.x) && isfinite(point.y) ? point : inWindow;
}

/// True when the event is only the typing signal's touch: it then goes neither to the app nor to the indicators.
static BOOL handleSignal(UIEvent *event) {
    if (event.type != UIEventTypeTouches || event.allTouches.count == 0) return NO;
    for (UITouch *touch in event.allTouches) {
        if (touch.phase == UITouchPhaseBegan) {
            CGPoint point = screenPoint(touch);
            if (point.x < 1.5) [signalTouches addObject:touch];
        }
        if (![signalTouches containsObject:touch]) return NO;
    }
    for (UITouch *touch in event.allTouches) {
        if (touch.phase == UITouchPhaseEnded) typeNext();
        if (touch.phase == UITouchPhaseEnded || touch.phase == UITouchPhaseCancelled) [signalTouches removeObject:touch];
    }
    return YES;
}

static CALayer *makeIndicator(void) {
    CALayer *layer = [CALayer layer];
    layer.bounds = CGRectMake(0, 0, diameter, diameter);
    layer.cornerRadius = diameter / 2;
    layer.backgroundColor = fillColor.CGColor;
    layer.borderColor = strokeColor.CGColor;
    layer.borderWidth = 1;
    layer.shadowColor = UIColor.blackColor.CGColor;
    layer.shadowOpacity = 0.18;
    layer.shadowRadius = 6;
    layer.shadowOffset = CGSizeMake(0, 2);
    return layer;
}

/// A 2 pt mid-gray square at the screen's top-left pixel for a tenth of a second on every touch-down: the
/// renderer aligns the touch log to the video by it, and the phone frame's rounded corner hides it.
static void flashMarker(UIWindow *window) {
    if (!marker) {
        marker = [CALayer layer];
        marker.frame = CGRectMake(0, 0, 2, 2);
        marker.backgroundColor = [UIColor colorWithWhite:0.5 alpha:1].CGColor;
        marker.hidden = YES;
        [window.layer addSublayer:marker];
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    marker.hidden = NO;
    [CATransaction commit];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        marker.hidden = YES;
        [CATransaction commit];
    });
}

static void handle(UIEvent *event) {
    if (event.type != UIEventTypeTouches) return;
    UIWindow *window = overlayWindow();
    if (!window) return;
    if (!drawIndicators) {
        for (UITouch *touch in event.allTouches) {
            CGPoint point = screenPoint(touch);
            switch (touch.phase) {
                case UITouchPhaseBegan: flashMarker(window); logTouch(touch, @"began", point); break;
                case UITouchPhaseMoved: logTouch(touch, @"moved", point); break;
                case UITouchPhaseEnded: logTouch(touch, @"ended", point); break;
                case UITouchPhaseCancelled: logTouch(touch, @"cancelled", point); break;
                default: break;
            }
        }
        return;
    }
    for (UITouch *touch in event.allTouches) {
        CGPoint point = screenPoint(touch);
        CALayer *layer = [indicators objectForKey:touch];
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        switch (touch.phase) {
            case UITouchPhaseBegan: {
                if (layer) [layer removeFromSuperlayer];
                layer = makeIndicator();
                layer.position = point;
                [window.layer addSublayer:layer];
                [indicators setObject:layer forKey:touch];
                CABasicAnimation *grow = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
                grow.fromValue = @0.6; grow.toValue = @1; grow.duration = 0.12;
                grow.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
                CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
                fade.fromValue = @0; fade.toValue = @1; fade.duration = 0.08;
                [layer addAnimation:grow forKey:@"grow"];
                [layer addAnimation:fade forKey:@"fade"];
                logTouch(touch, @"began", point);
                break;
            }
            case UITouchPhaseMoved:
            case UITouchPhaseStationary:
                layer.position = point;
                if (touch.phase == UITouchPhaseMoved) logTouch(touch, @"moved", point);
                break;
            case UITouchPhaseEnded:
            case UITouchPhaseCancelled: {
                layer.position = point;
                layer.opacity = 0;
                layer.transform = CATransform3DMakeScale(1.25, 1.25, 1);
                CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
                fade.fromValue = @1; fade.toValue = @0; fade.duration = 0.22;
                fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
                CABasicAnimation *grow = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
                grow.fromValue = @1; grow.toValue = @1.25; grow.duration = 0.22;
                grow.timingFunction = fade.timingFunction;
                [layer addAnimation:fade forKey:@"fade"];
                [layer addAnimation:grow forKey:@"grow"];
                CALayer *finished = layer;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [finished removeFromSuperlayer];
                });
                [indicators removeObjectForKey:touch];
                logTouch(touch, touch.phase == UITouchPhaseEnded ? @"ended" : @"cancelled", point);
                break;
            }
            default: break;
        }
        [CATransaction commit];
    }
}

// MARK: Fake CoreMotion

static BOOL fakeMotion;
/// The phone's pose from facing the camera, degrees: pitch tips its top toward the viewer, roll its right edge.
static double posePitch, poseRoll;
/// The pose follows its target on a critically damped spring, keeping its speed when a tilt retargets it mid-way,
/// so a run of tilts reads as one movement of the hand (eased tweens stopped dead between them).
static double tiltTo[2], tiltVelocity[2], tiltStart, tiltDuration, tiltResponse = 0.5, lastTick;
static BOOL tilting, settling;
/// The pose's attitude rests on a phone held up in front of the face (CoreMotion's pitch ~60°).
static const double restPitch = 60;
static NSHashTable *activeManagers;
static NSMapTable *motionHandlers;   // manager → @[queue, handler]
static CADisplayLink *motionLink;
static CMDeviceMotion *currentMotion;

static void logPose(void) {
    if (!logFile) return;
    fprintf(logFile, "{\"t\":%.6f,\"id\":\"pose\",\"phase\":\"pose\",\"x\":%.4f,\"y\":%.4f}\n", hostTime(), posePitch, poseRoll);
    fflush(logFile);
}

static void logTiltMark(const char *phase) {
    if (!logFile) return;
    fprintf(logFile, "{\"t\":%.6f,\"id\":\"tilt\",\"phase\":\"%s\",\"x\":%.4f,\"y\":%.4f}\n", hostTime(), phase, posePitch, poseRoll);
    fflush(logFile);
}

static CMQuaternion quatMul(CMQuaternion a, CMQuaternion b) {
    return (CMQuaternion){
        .w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
        .x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
        .y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
        .z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
    };
}

@interface ShowcaseAttitude : CMAttitude {
@public
    CMQuaternion q;
}
@end

@implementation ShowcaseAttitude
// CoreMotion's Euler angles are R = Rz(yaw) · Rx(pitch) · Ry(roll).
- (double)pitch { return asin(fmax(-1, fmin(1, 2 * (q.y * q.z + q.w * q.x)))); }
- (double)roll { return atan2(-2 * (q.x * q.z - q.w * q.y), 1 - 2 * (q.x * q.x + q.y * q.y)); }
- (double)yaw { return atan2(-2 * (q.x * q.y - q.w * q.z), 1 - 2 * (q.x * q.x + q.z * q.z)); }
- (CMQuaternion)quaternion { return q; }
- (CMRotationMatrix)rotationMatrix {
    double w = q.w, x = q.x, y = q.y, z = q.z;
    return (CMRotationMatrix){
        .m11 = 1 - 2 * (y * y + z * z), .m12 = 2 * (x * y + w * z), .m13 = 2 * (x * z - w * y),
        .m21 = 2 * (x * y - w * z), .m22 = 1 - 2 * (x * x + z * z), .m23 = 2 * (y * z + w * x),
        .m31 = 2 * (x * z + w * y), .m32 = 2 * (y * z - w * x), .m33 = 1 - 2 * (x * x + y * y),
    };
}
- (void)multiplyByInverseOfAttitude:(CMAttitude *)attitude {
    CMQuaternion r = attitude.quaternion;
    q = quatMul((CMQuaternion){ .w = r.w, .x = -r.x, .y = -r.y, .z = -r.z }, q);
}
- (id)copyWithZone:(NSZone *)zone {
    ShowcaseAttitude *copy = [[ShowcaseAttitude alloc] init];
    copy->q = q;
    return copy;
}
@end

@interface ShowcaseDeviceMotion : CMDeviceMotion {
@public
    ShowcaseAttitude *attitudeValue;
    CMAcceleration gravityValue;
    NSTimeInterval timestampValue;
}
@end

@implementation ShowcaseDeviceMotion
- (CMAttitude *)attitude { return [attitudeValue copy]; }
- (CMAcceleration)gravity { return gravityValue; }
- (CMAcceleration)userAcceleration { return (CMAcceleration){ 0, 0, 0 }; }
- (CMRotationRate)rotationRate { return (CMRotationRate){ 0, 0, 0 }; }
- (CMCalibratedMagneticField)magneticField { return (CMCalibratedMagneticField){ { 0, 0, 0 }, CMMagneticFieldCalibrationAccuracyUncalibrated }; }
- (double)heading { return 0; }
- (NSTimeInterval)timestamp { return timestampValue; }
- (id)copyWithZone:(NSZone *)zone { return self; }
@end

static CMDeviceMotion *makeMotion(void) {
    double p = (restPitch + posePitch) * M_PI / 180, r = poseRoll * M_PI / 180;
    CMQuaternion qx = { .x = sin(p / 2), .y = 0, .z = 0, .w = cos(p / 2) };
    CMQuaternion qy = { .x = 0, .y = sin(r / 2), .z = 0, .w = cos(r / 2) };
    ShowcaseAttitude *attitude = [[ShowcaseAttitude alloc] init];
    attitude->q = quatMul(qx, qy);
    ShowcaseDeviceMotion *motion = [[ShowcaseDeviceMotion alloc] init];
    motion->attitudeValue = attitude;
    // Gravity in the device's frame: the reference frame's down, (0, 0, -1), turned back by the attitude.
    CMRotationMatrix m = attitude.rotationMatrix;
    motion->gravityValue = (CMAcceleration){ -m.m13, -m.m23, -m.m33 };
    motion->timestampValue = NSProcessInfo.processInfo.systemUptime;
    return motion;
}

@interface ShowcaseMotionTicker : NSObject
@end

@implementation ShowcaseMotionTicker
- (void)tick:(CADisplayLink *)link {
    // The app's clock (slowed with it in a slowed take); the log stays in host time.
    double now = CACurrentMediaTime();
    double dt = lastTick > 0 ? fmin(now - lastTick, 0.05) : 0;
    lastTick = now;
    if (settling && dt > 0) {
        double omega = 2 * M_PI / fmax(tiltResponse, 0.05);
        double *pose[2] = { &posePitch, &poseRoll };
        BOOL moving = NO;
        // Substeps keep the explicit integration stable at 60 Hz.
        for (int step = 0; step < 4; step++) {
            double h = dt / 4;
            for (int i = 0; i < 2; i++) {
                double a = omega * omega * (tiltTo[i] - *pose[i]) - 2 * omega * tiltVelocity[i];
                tiltVelocity[i] += a * h;
                *pose[i] += tiltVelocity[i] * h;
            }
        }
        for (int i = 0; i < 2; i++) moving = moving || fabs(tiltTo[i] - *pose[i]) > 0.01 || fabs(tiltVelocity[i]) > 0.01;
        logPose();
        if (!moving) settling = NO;
    }
    if (tilting && now - tiltStart >= tiltDuration) { tilting = NO; logTiltMark("tilt-ended"); }
    currentMotion = makeMotion();
    for (CMMotionManager *manager in activeManagers.allObjects) {
        NSArray *entry = [motionHandlers objectForKey:manager];
        if (!entry) continue;
        NSOperationQueue *queue = entry[0];
        CMDeviceMotionHandler handler = entry[1];
        CMDeviceMotion *motion = currentMotion;
        [queue addOperationWithBlock:^{ handler(motion, nil); }];
    }
}
@end

static ShowcaseMotionTicker *motionTicker;

static void startTilt(NSDictionary *job) {
    NSArray *to = job[@"tilt"];
    tiltTo[0] = [to[0] doubleValue]; tiltTo[1] = to.count > 1 ? [to[1] doubleValue] : 0;
    tiltDuration = [job[@"duration"] doubleValue];
    if (job[@"response"]) tiltResponse = [job[@"response"] doubleValue];
    tiltStart = CACurrentMediaTime();
    tilting = YES;
    settling = YES;
    logTiltMark("tilt-began");
    logPose();
}

static void replace(Class cls, SEL selector, id block) {
    Method method = class_getInstanceMethod(cls, selector);
    if (method) method_setImplementation(method, imp_implementationWithBlock(block));
    else class_addMethod(cls, selector, imp_implementationWithBlock(block), "v@:");
}

static void installFakeMotion(void) {
    activeManagers = [NSHashTable weakObjectsHashTable];
    motionHandlers = [NSMapTable weakToStrongObjectsMapTable];
    currentMotion = makeMotion();
    Class cls = CMMotionManager.class;
    replace(cls, @selector(isDeviceMotionAvailable), ^BOOL(id self) { return YES; });
    replace(cls, @selector(isDeviceMotionActive), ^BOOL(id self) { return [activeManagers containsObject:self]; });
    replace(cls, @selector(deviceMotion), ^CMDeviceMotion *(id self) { return [activeManagers containsObject:self] ? currentMotion : nil; });
    replace(cls, @selector(startDeviceMotionUpdates), ^(id self) { [activeManagers addObject:self]; });
    replace(cls, @selector(startDeviceMotionUpdatesUsingReferenceFrame:), ^(id self, CMAttitudeReferenceFrame frame) { [activeManagers addObject:self]; });
    replace(cls, @selector(startDeviceMotionUpdatesToQueue:withHandler:), ^(id self, NSOperationQueue *queue, CMDeviceMotionHandler handler) {
        [activeManagers addObject:self];
        [motionHandlers setObject:@[queue ?: NSOperationQueue.mainQueue, [handler copy]] forKey:self];
    });
    replace(cls, @selector(startDeviceMotionUpdatesUsingReferenceFrame:toQueue:withHandler:),
            ^(id self, CMAttitudeReferenceFrame frame, NSOperationQueue *queue, CMDeviceMotionHandler handler) {
        [activeManagers addObject:self];
        [motionHandlers setObject:@[queue ?: NSOperationQueue.mainQueue, [handler copy]] forKey:self];
    });
    replace(cls, @selector(stopDeviceMotionUpdates), ^(id self) {
        [activeManagers removeObject:self];
        [motionHandlers removeObjectForKey:self];
    });
    Method frames = class_getClassMethod(cls, @selector(availableAttitudeReferenceFrames));
    if (frames) method_setImplementation(frames, imp_implementationWithBlock(^CMAttitudeReferenceFrame(id self) {
        return CMAttitudeReferenceFrameXArbitraryZVertical | CMAttitudeReferenceFrameXArbitraryCorrectedZVertical;
    }));
    dispatch_async(dispatch_get_main_queue(), ^{
        motionTicker = [ShowcaseMotionTicker new];
        motionLink = [CADisplayLink displayLinkWithTarget:motionTicker selector:@selector(tick:)];
        motionLink.preferredFrameRateRange = CAFrameRateRangeMake(60, 60, 60);
        [motionLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    });
}

@interface UIApplication (ShowcaseTouches)
@end

@implementation UIApplication (ShowcaseTouches)
- (void)showcase_sendEvent:(UIEvent *)event {
    if (handleSignal(event)) return;
    [self showcase_sendEvent:event];  // the original, after the exchange
    handle(event);
}
@end

__attribute__((constructor)) static void installShowcaseTouches(void) {
    configure();
    fakeMotion = [NSProcessInfo.processInfo.environment[@"SHOWCASE_MOTION"] isEqualToString:@"1"];
    if (fakeMotion) installFakeMotion();
    Method original = class_getInstanceMethod(UIApplication.class, @selector(sendEvent:));
    Method replacement = class_getInstanceMethod(UIApplication.class, @selector(showcase_sendEvent:));
    method_exchangeImplementations(original, replacement);
}
