#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <TargetConditionals.h>

#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#endif

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#pragma clang diagnostic ignored "-Wunguarded-availability-new"

#if !__has_include(<QuartzCore/CAFrameRateRange.h>)
typedef struct CAFrameRateRange {
    float minimum;
    float maximum;
    float preferred;
} CAFrameRateRange;

static inline CAFrameRateRange CAFrameRateRangeMake(float minimum, float maximum, float preferred) {
    CAFrameRateRange range;
    range.minimum = minimum;
    range.maximum = maximum;
    range.preferred = preferred;
    return range;
}
#endif

#define FPS_HIGH 120.0f
#define FPS_STOCK_MAX 60.0f   // at or below this, Apple's own choice is kept

#pragma mark - Stock-Except-80 Rule

// Stock iOS behaviour, except 80Hz: a request that may run above 60Hz is pinned to 120 so iOS
// can't settle on 80; a request at or below 60Hz keeps Apple's choice, capped at 60 so it can't
// be rounded up to 80. A 0 maximum/preferred means "display maximum", i.e. above 60.
static inline CAFrameRateRange NoEightyRange(CAFrameRateRange r) {
    float target = (r.preferred > 0.0f) ? r.preferred : r.maximum;
    if (target <= 0.0f || target > FPS_STOCK_MAX) {
        return CAFrameRateRangeMake(FPS_HIGH, FPS_HIGH, FPS_HIGH);
    }
    float maximum = (r.maximum <= 0.0f || r.maximum > FPS_STOCK_MAX) ? FPS_STOCK_MAX : r.maximum;
    float minimum = (r.minimum > maximum) ? maximum : r.minimum;
    return CAFrameRateRangeMake(minimum, maximum, r.preferred);
}

static inline BOOL RangeEqual(CAFrameRateRange a, CAFrameRateRange b) {
    return a.minimum == b.minimum && a.maximum == b.maximum && a.preferred == b.preferred;
}

// Legacy fps API: 0 means "display maximum".
static inline NSInteger NoEightyFPS(NSInteger fps) {
    return (fps <= 0 || fps > (NSInteger)FPS_STOCK_MAX) ? (NSInteger)FPS_HIGH : fps;
}

// Metal: an interval shorter than a 60Hz frame asks for more than 60fps, so give it 120.
static inline CFTimeInterval NoEightyDuration(CFTimeInterval duration) {
    return (duration < (1.0 / FPS_STOCK_MAX) * 0.99) ? (1.0 / FPS_HIGH) : duration;
}

#pragma mark - Debug Badge (only in builds made with -DCAHIGHFPS_DEBUG=1)

typedef NS_ENUM(int, NoEightySource) { SrcScroll, SrcGesture, SrcAnim, SrcLink, SrcCount };

#if CAHIGHFPS_DEBUG && TARGET_OS_IOS
#import <stdatomic.h>
#import <os/lock.h>

// Shows which request paths the rule actually changed. It has no display link and only redraws
// (at most ~3x/s) while requests are being changed, so it doesn't hold the screen at 120 itself.
static const char *kSourceNames[SrcCount] = { "scroll", "gesture", "anim", "link" };
static atomic_uint s_pinned[SrcCount];
static atomic_uint s_capped;
static os_unfair_lock s_lastLock = OS_UNFAIR_LOCK_INIT;
static char s_last[96];
static atomic_bool s_renderScheduled;
static UIWindow *s_badge;       // main thread only
static UILabel *s_badgeLabel;   // main thread only

static void RenderBadge(void) {
    if (!s_badge) {
        UIWindowScene *scene = nil;
        for (UIScene *candidate in [UIApplication sharedApplication].connectedScenes) {
            if ([candidate isKindOfClass:[UIWindowScene class]] &&
                candidate.activationState == UISceneActivationStateForegroundActive) {
                scene = (UIWindowScene *)candidate;
                break;
            }
        }
        if (!scene) return; // no foreground scene yet; the next change retries
        s_badge = [[UIWindow alloc] initWithWindowScene:scene];
        s_badge.frame = CGRectMake(8, 50, 250, 30);
        s_badge.windowLevel = UIWindowLevelAlert + 1000.0f;
        s_badge.userInteractionEnabled = NO; // touches pass through to the app
        UIViewController *vc = [[UIViewController alloc] init];
        vc.view.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.75f];
        vc.view.layer.cornerRadius = 6.0f;
        s_badgeLabel = [[UILabel alloc] initWithFrame:CGRectMake(6, 1, 238, 28)];
        s_badgeLabel.numberOfLines = 2;
        s_badgeLabel.font = [UIFont monospacedDigitSystemFontOfSize:9.0 weight:UIFontWeightSemibold];
        s_badgeLabel.textColor = [UIColor whiteColor];
        s_badgeLabel.adjustsFontSizeToFitWidth = YES;
        s_badgeLabel.minimumScaleFactor = 0.6;
        [vc.view addSubview:s_badgeLabel];
        s_badge.rootViewController = vc;
        s_badge.hidden = NO;
    }
    char last[sizeof(s_last)];
    os_unfair_lock_lock(&s_lastLock);
    memcpy(last, s_last, sizeof(last));
    os_unfair_lock_unlock(&s_lastLock);
    s_badgeLabel.text = [NSString stringWithFormat:@"→120 scroll:%u gest:%u anim:%u link:%u | ≤60 kept:%u\nlast: %s",
                         atomic_load(&s_pinned[SrcScroll]), atomic_load(&s_pinned[SrcGesture]),
                         atomic_load(&s_pinned[SrcAnim]), atomic_load(&s_pinned[SrcLink]),
                         atomic_load(&s_capped), last];
}

// May be called from any thread (animations and display links are not main-thread only).
static void DebugNote(NoEightySource src, CAFrameRateRange from, CAFrameRateRange to) {
    if (to.minimum == FPS_HIGH) atomic_fetch_add(&s_pinned[src], 1);
    else atomic_fetch_add(&s_capped, 1);
    os_unfair_lock_lock(&s_lastLock);
    snprintf(s_last, sizeof(s_last), "%s %g-%g/%g → %g-%g/%g", kSourceNames[src],
             from.minimum, from.maximum, from.preferred, to.minimum, to.maximum, to.preferred);
    os_unfair_lock_unlock(&s_lastLock);
    if (!atomic_exchange(&s_renderScheduled, 1)) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            atomic_store(&s_renderScheduled, 0);
            RenderBadge();
        });
    }
}
#endif

// NoEightyRange plus, in debug builds, a badge note whenever the rule changed the request.
static inline CAFrameRateRange MapRange(NoEightySource src, CAFrameRateRange r) {
    CAFrameRateRange mapped = NoEightyRange(r);
#if CAHIGHFPS_DEBUG && TARGET_OS_IOS
    if (!RangeEqual(r, mapped)) DebugNote(src, r, mapped);
#else
    (void)src;
#endif
    return mapped;
}

#pragma mark - Method Swizzling Utilities

static void SwizzleInstanceMethod(Class cls, SEL origSEL, SEL swizzledSEL) {
    if (!cls) return;
    Method origMethod = class_getInstanceMethod(cls, origSEL);
    Method swizzledMethod = class_getInstanceMethod(cls, swizzledSEL);
    if (!origMethod || !swizzledMethod) return;

    BOOL didAddMethod = class_addMethod(cls,
                                        origSEL,
                                        method_getImplementation(swizzledMethod),
                                        method_getTypeEncoding(swizzledMethod));
    if (didAddMethod) {
        class_replaceMethod(cls,
                            swizzledSEL,
                            method_getImplementation(origMethod),
                            method_getTypeEncoding(origMethod));
    } else {
        method_exchangeImplementations(origMethod, swizzledMethod);
    }
}

#if TARGET_OS_IOS
#pragma mark - CADisplayLink Hooks

static __thread BOOL s_inSetFPS; // guards against CA's fps/range setters calling each other

@interface CADisplayLink (HighFPS)
@end

@implementation CADisplayLink (HighFPS)

- (void)highfps_addToRunLoop:(NSRunLoop *)runloop forMode:(NSRunLoopMode)mode {
    if (@available(iOS 15.0, *)) {
        // A link the app never configured runs at "display maximum", where iOS may pick 80.
        if (self.preferredFramesPerSecond == 0) {
            self.preferredFrameRateRange = self.preferredFrameRateRange; // re-set through the hook below
        }
    }
    [self highfps_addToRunLoop:runloop forMode:mode];
}

- (void)highfps_setPreferredFrameRateRange:(CAFrameRateRange)range {
    [self highfps_setPreferredFrameRateRange:MapRange(SrcLink, range)];
}

- (void)highfps_setPreferredFramesPerSecond:(NSInteger)fps {
    NSInteger mapped = NoEightyFPS(fps);
#if CAHIGHFPS_DEBUG
    if (mapped != fps) (void)MapRange(SrcLink, CAFrameRateRangeMake(0, (float)fps, (float)fps)); // badge note only
#endif
    [self highfps_setPreferredFramesPerSecond:mapped];
    if (s_inSetFPS) return;
    if (@available(iOS 15.0, *)) {
        // fps alone leaves a range iOS may satisfy at 80; pin it too.
        if (mapped == (NSInteger)FPS_HIGH) {
            s_inSetFPS = YES;
            self.preferredFrameRateRange = CAFrameRateRangeMake(FPS_HIGH, FPS_HIGH, FPS_HIGH);
            s_inSetFPS = NO;
        }
    }
}

@end

#pragma mark - UIScrollView / UIGestureRecognizer Hooks (private UIKit frame-rate requests)

@interface UIScrollView (HighFPS)
@end

@implementation UIScrollView (HighFPS)

- (void)highfps_setFrameRateRange:(CAFrameRateRange)range {
    [self highfps_setFrameRateRange:MapRange(SrcScroll, range)];
}

- (CAFrameRateRange)highfps_frameRateRange {
    return MapRange(SrcScroll, [self highfps_frameRateRange]);
}

@end

@interface UIGestureRecognizer (HighFPS)
@end

@implementation UIGestureRecognizer (HighFPS)

- (void)highfps_setFrameRateRange:(CAFrameRateRange)range {
    [self highfps_setFrameRateRange:MapRange(SrcGesture, range)];
}

- (CAFrameRateRange)highfps_frameRateRange {
    return MapRange(SrcGesture, [self highfps_frameRateRange]);
}

@end
#endif

#pragma mark - CAAnimation Hooks

@interface CAAnimation (HighFPS)
@end

@implementation CAAnimation (HighFPS)

- (void)highfps_setPreferredFrameRateRange:(CAFrameRateRange)range {
    @try {
        [self highfps_setPreferredFrameRateRange:MapRange(SrcAnim, range)];
    } @catch (NSException *e) {
        // Read-only (already attached) animations throw; leave them as they are.
    }
}

@end

#pragma mark - CALayer Hooks

@interface CALayer (HighFPS)
@end

@implementation CALayer (HighFPS)

- (void)highfps_addAnimation:(CAAnimation *)anim forKey:(NSString *)key {
    // The layer copies the animation, so its rate must be fixed before it is added.
    if (anim && [anim respondsToSelector:@selector(setPreferredFrameRateRange:)]) {
        CAFrameRateRange current = anim.preferredFrameRateRange;
        CAFrameRateRange mapped = MapRange(SrcAnim, current);
        if (!RangeEqual(current, mapped)) {
            @try {
                anim.preferredFrameRateRange = mapped;
                [self highfps_addAnimation:anim forKey:key];
                return;
            } @catch (NSException *exception) {
                // Read-only animation (e.g. Spotify, LiveContainer): retry on a mutable copy.
                @try {
                    CAAnimation *mutableAnim = [anim copy];
                    if (mutableAnim) {
                        mutableAnim.preferredFrameRateRange = mapped;
                        [self highfps_addAnimation:mutableAnim forKey:key];
                        return;
                    }
                } @catch (NSException *copyEx) {
                }
            }
        }
    }
    [self highfps_addAnimation:anim forKey:key];
}

- (void)highfps_setFrameRateRange:(CAFrameRateRange)range {
    @try {
        [self highfps_setFrameRateRange:NoEightyRange(range)];
    } @catch (NSException *e) {
    }
}

- (CAFrameRateRange)highfps_frameRateRange {
    return NoEightyRange([self highfps_frameRateRange]);
}

@end

#pragma mark - NSBundle Hooks (Safe Read-Only)

@interface NSBundle (HighFPS)
@end

@implementation NSBundle (HighFPS)

// Without this key iOS caps app animations at 60Hz, so 120 could never be granted.
- (id)highfps_objectForInfoDictionaryKey:(NSString *)key {
    if ([key isEqualToString:@"CADisableMinimumFrameDurationOnPhone"] ||
        [key isEqualToString:@"CADisableMinimumFrameDuration"]) {
        return (id)kCFBooleanTrue;
    }
    return [self highfps_objectForInfoDictionaryKey:key];
}

@end

#pragma mark - Metal Presentation Hooks

static void (*orig_presentAfterMinimumDuration)(id self, SEL _cmd, CFTimeInterval duration);
static void highfps_presentAfterMinimumDuration(id self, SEL _cmd, CFTimeInterval duration) {
    if (orig_presentAfterMinimumDuration) {
        orig_presentAfterMinimumDuration(self, _cmd, NoEightyDuration(duration));
    }
}

static void (*orig_presentDrawable_afterMinimumDuration)(id self, SEL _cmd, id drawable, CFTimeInterval duration);
static void highfps_presentDrawable_afterMinimumDuration(id self, SEL _cmd, id drawable, CFTimeInterval duration) {
    if (orig_presentDrawable_afterMinimumDuration) {
        orig_presentDrawable_afterMinimumDuration(self, _cmd, drawable, NoEightyDuration(duration));
    }
}

#pragma mark - Initialization

static void InitSwizzling(void) {
    @try {
        SEL setRangeSEL = sel_registerName("_setFrameRateRange:");
        SEL getRangeSEL = sel_registerName("_frameRateRange");

#if TARGET_OS_IOS
        // 1. CADisplayLink
        Class dlClass = [CADisplayLink class];
        if (dlClass) {
            SwizzleInstanceMethod(dlClass, @selector(addToRunLoop:forMode:), @selector(highfps_addToRunLoop:forMode:));
            SwizzleInstanceMethod(dlClass, @selector(setPreferredFrameRateRange:), @selector(highfps_setPreferredFrameRateRange:));
            SwizzleInstanceMethod(dlClass, @selector(setPreferredFramesPerSecond:), @selector(highfps_setPreferredFramesPerSecond:));
        }

        // 2. UIScrollView / UIGestureRecognizer private frame-rate requests
        Class uikitClasses[] = { [UIScrollView class], [UIGestureRecognizer class] };
        for (size_t i = 0; i < sizeof(uikitClasses) / sizeof(uikitClasses[0]); i++) {
            Class cls = uikitClasses[i];
            if (class_getInstanceMethod(cls, setRangeSEL)) {
                SwizzleInstanceMethod(cls, setRangeSEL, @selector(highfps_setFrameRateRange:));
            }
            if (class_getInstanceMethod(cls, getRangeSEL)) {
                SwizzleInstanceMethod(cls, getRangeSEL, @selector(highfps_frameRateRange));
            }
        }
#endif

        // 3. CAAnimation
        Class animClass = [CAAnimation class];
        if (animClass) {
            SwizzleInstanceMethod(animClass, @selector(setPreferredFrameRateRange:), @selector(highfps_setPreferredFrameRateRange:));
        }

        // 4. CALayer
        Class layerClass = [CALayer class];
        if (layerClass) {
            SwizzleInstanceMethod(layerClass, @selector(addAnimation:forKey:), @selector(highfps_addAnimation:forKey:));
            if (class_getInstanceMethod(layerClass, setRangeSEL)) {
                SwizzleInstanceMethod(layerClass, setRangeSEL, @selector(highfps_setFrameRateRange:));
            }
            if (class_getInstanceMethod(layerClass, getRangeSEL)) {
                SwizzleInstanceMethod(layerClass, getRangeSEL, @selector(highfps_frameRateRange));
            }
        }

        // 5. Metal presentation
        Class metalDrawableClass = objc_getClass("CAMetalDrawable");
        if (metalDrawableClass) {
            Method m = class_getInstanceMethod(metalDrawableClass, @selector(presentAfterMinimumDuration:));
            if (m) {
                orig_presentAfterMinimumDuration = (void (*)(id, SEL, CFTimeInterval))method_getImplementation(m);
                method_setImplementation(m, (IMP)highfps_presentAfterMinimumDuration);
            }
        }

        Class cmdBufferClass = objc_getClass("_MTLCommandBuffer") ?: objc_getClass("MTLCommandBuffer");
        if (cmdBufferClass) {
            Method m = class_getInstanceMethod(cmdBufferClass, @selector(presentDrawable:afterMinimumDuration:));
            if (m) {
                orig_presentDrawable_afterMinimumDuration = (void (*)(id, SEL, id, CFTimeInterval))method_getImplementation(m);
                method_setImplementation(m, (IMP)highfps_presentDrawable_afterMinimumDuration);
            }
        }

        // 6. NSBundle
        SwizzleInstanceMethod([NSBundle class], @selector(objectForInfoDictionaryKey:), @selector(highfps_objectForInfoDictionaryKey:));
    } @catch (NSException *e) {
        NSLog(@"[CAHighFPS] Warning during InitSwizzling: %@", e);
    }
}

__attribute__((constructor))
static void CAHighFPS_Init(void) {
    @autoreleasepool {
        InitSwizzling();
        NSLog(@"[CAHighFPS] Loaded into %@ - stock refresh behaviour, 80Hz requests promoted to 120Hz.", [NSBundle mainBundle].bundleIdentifier);
    }
}

#pragma clang diagnostic pop
