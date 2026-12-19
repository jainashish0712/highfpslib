#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <os/lock.h>
#include <string.h>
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
#define SCROLL_SETTLE_HOLD_SECONDS 1.0

typedef NS_ENUM(int, RefreshRateMode) {
    RefreshRateModeAuto = 0,     // 120Hz active/decel/1s settle, stock-except-80 when idle (default)
    RefreshRateModeForce60 = 1,  // Force constant 60/60/60 (debug comparison)
    RefreshRateModeForce120 = 2  // Force constant 120/120/120 (debug comparison)
};

// Lock-free touch/deceleration state: keeps refresh pinned at 120/120/120 while a scroll
// view is dragged, coasting, or settling, then reverts cleanly to the stock-except-80 rule.
static atomic_int s_rateMode; // defaults to RefreshRateModeAuto (0)
static atomic_bool s_isTouching;
static _Atomic double s_lastScrollActivityTime;

#if TARGET_OS_IOS
static void WakeCoastDriver(void);
#endif

static inline void MarkScrollActivity(void) {
    atomic_store_explicit(&s_lastScrollActivityTime, CACurrentMediaTime(), memory_order_relaxed);
#if TARGET_OS_IOS
    WakeCoastDriver();
#endif
}

static inline BOOL IsScrollMotionActive(void) {
    if (atomic_load_explicit(&s_isTouching, memory_order_relaxed)) return YES;
    double last = atomic_load_explicit(&s_lastScrollActivityTime, memory_order_relaxed);
    if (last <= 0.0) return NO;
    return (CACurrentMediaTime() - last) < SCROLL_SETTLE_HOLD_SECONDS;
}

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

static inline CAFrameRateRange EffectiveRange(CAFrameRateRange r) {
    int mode = atomic_load_explicit(&s_rateMode, memory_order_relaxed);
    if (mode == RefreshRateModeForce60) {
        return CAFrameRateRangeMake(FPS_STOCK_MAX, FPS_STOCK_MAX, FPS_STOCK_MAX);
    }
    if (mode == RefreshRateModeForce120 || IsScrollMotionActive()) {
        return CAFrameRateRangeMake(FPS_HIGH, FPS_HIGH, FPS_HIGH);
    }
    return NoEightyRange(r);
}

static inline NSInteger EffectiveFPS(NSInteger fps) {
    int mode = atomic_load_explicit(&s_rateMode, memory_order_relaxed);
    if (mode == RefreshRateModeForce60) {
        return (NSInteger)FPS_STOCK_MAX;
    }
    if (mode == RefreshRateModeForce120 || IsScrollMotionActive()) {
        return (NSInteger)FPS_HIGH;
    }
    return NoEightyFPS(fps);
}

static inline CFTimeInterval EffectiveDuration(CFTimeInterval duration) {
    int mode = atomic_load_explicit(&s_rateMode, memory_order_relaxed);
    if (mode == RefreshRateModeForce60) {
        return 1.0 / FPS_STOCK_MAX;
    }
    if (mode == RefreshRateModeForce120) {
        return 1.0 / FPS_HIGH;
    }
    return NoEightyDuration(duration);
}

#pragma mark - Passive Probe Telemetry (Zero-Guesswork Measurement)

typedef NS_ENUM(int, NoEightySource) { SrcScroll, SrcGesture, SrcAnim, SrcLink, SrcCount };

static const char *kProbeSourceNames[SrcCount] = { "scroll", "gesture", "anim", "link" };
static atomic_bool s_probeActive; // default NO: zero cost & zero behavior change when off

#define PROBE_REQ_CAP 16
#define PROBE_SLOW_CAP 20

typedef struct {
    int src;
    CAFrameRateRange orig;
    CAFrameRateRange mapped;
    const char *phase;
} ProbeReqEntry;

typedef struct {
    double t;
    double dtMs;
    int vsyncHz;
    double vsyncMs;
    const char *phase;
} ProbeSlowFrame;

static os_unfair_lock s_probeLock = OS_UNFAIR_LOCK_INIT;
static double s_probeStartTime;
static double s_probeEndTime;
static uint32_t s_probeFrames;
static double s_probeSumMs;
static double s_probeMaxMs;
static int s_probeMinHz;
static uint32_t s_probeHzBuckets[5]; // 120+, 90-114, 75-89 (80), 55-74 (60), <55
static uint32_t s_probeDtBuckets[5]; // <=9.5, <=13.5, <=18.5, <=28, >28
static uint32_t s_probeSrcCounts[SrcCount];
static ProbeReqEntry s_probeReqs[PROBE_REQ_CAP];
static uint32_t s_probeReqHead;
static uint32_t s_probeReqCount;
static ProbeSlowFrame s_probeSlows[PROBE_SLOW_CAP];
static uint32_t s_probeSlowHead;
static uint32_t s_probeSlowCount;

static inline const char *ProbePhaseName(void) {
    if (atomic_load_explicit(&s_isTouching, memory_order_relaxed)) return "TOUCH";
    double last = atomic_load_explicit(&s_lastScrollActivityTime, memory_order_relaxed);
    if (last <= 0.0) return "IDLE";
    double dt = CACurrentMediaTime() - last;
    if (dt < 0.25) return "COAST";
    if (dt < SCROLL_SETTLE_HOLD_SECONDS) return "SETTLE";
    return "IDLE";
}

static inline void ProbeResetLocked(double now) {
    s_probeStartTime = now;
    s_probeEndTime = 0.0;
    s_probeFrames = 0;
    s_probeSumMs = 0.0;
    s_probeMaxMs = 0.0;
    s_probeMinHz = 0;
    memset(s_probeHzBuckets, 0, sizeof(s_probeHzBuckets));
    memset(s_probeDtBuckets, 0, sizeof(s_probeDtBuckets));
    memset(s_probeSrcCounts, 0, sizeof(s_probeSrcCounts));
    s_probeReqHead = 0;
    s_probeReqCount = 0;
    s_probeSlowHead = 0;
    s_probeSlowCount = 0;
}

static inline void ProbeRecordRequest(NoEightySource src, CAFrameRateRange orig, CAFrameRateRange mapped) {
    if (!atomic_load_explicit(&s_probeActive, memory_order_relaxed)) return;
    const char *phase = ProbePhaseName();
    os_unfair_lock_lock(&s_probeLock);
    if (src >= 0 && src < SrcCount) s_probeSrcCounts[src]++;
    ProbeReqEntry *e = &s_probeReqs[s_probeReqHead];
    e->src = (int)src;
    e->orig = orig;
    e->mapped = mapped;
    e->phase = phase;
    s_probeReqHead = (s_probeReqHead + 1) % PROBE_REQ_CAP;
    if (s_probeReqCount < PROBE_REQ_CAP) s_probeReqCount++;
    os_unfair_lock_unlock(&s_probeLock);
}

#pragma mark - Debug Badge (only in builds made with -DCAHIGHFPS_DEBUG=1)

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

// EffectiveRange plus optional passive probe recording and (in debug builds) badge notes.
static inline CAFrameRateRange MapRange(NoEightySource src, CAFrameRateRange r) {
    CAFrameRateRange mapped = EffectiveRange(r);
    ProbeRecordRequest(src, r, mapped);
#if CAHIGHFPS_DEBUG && TARGET_OS_IOS
    if (!RangeEqual(r, mapped)) DebugNote(src, r, mapped);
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
static __thread BOOL s_inProbeLink; // lets PassiveFrameProbe register without altering its frame rate

@interface CADisplayLink (HighFPS)
@end

@implementation CADisplayLink (HighFPS)

- (void)highfps_addToRunLoop:(NSRunLoop *)runloop forMode:(NSRunLoopMode)mode {
    if (s_inProbeLink) {
        [self highfps_addToRunLoop:runloop forMode:mode];
        return;
    }
    if (@available(iOS 15.0, *)) {
        // A link the app never configured (or any link added during scroll/coast or forced mode) runs through our hook.
        int mode = atomic_load_explicit(&s_rateMode, memory_order_relaxed);
        if (self.preferredFramesPerSecond == 0 || mode != RefreshRateModeAuto || IsScrollMotionActive()) {
            self.preferredFrameRateRange = self.preferredFrameRateRange; // re-set through the hook below
        }
    }
    [self highfps_addToRunLoop:runloop forMode:mode];
}

- (void)highfps_setPreferredFrameRateRange:(CAFrameRateRange)range {
    if (s_inProbeLink) {
        [self highfps_setPreferredFrameRateRange:range];
        return;
    }
    [self highfps_setPreferredFrameRateRange:MapRange(SrcLink, range)];
}

- (void)highfps_setPreferredFramesPerSecond:(NSInteger)fps {
    NSInteger mapped = EffectiveFPS(fps);
#if CAHIGHFPS_DEBUG
    if (mapped != fps) (void)MapRange(SrcLink, CAFrameRateRangeMake(0, (float)fps, (float)fps)); // badge note only
#endif
    [self highfps_setPreferredFramesPerSecond:mapped];
    if (s_inSetFPS) return;
    if (@available(iOS 15.0, *)) {
        // fps alone leaves a range iOS may satisfy at 80 (or fail to lock 60 in debug Force60 mode); pin it too.
        if (mapped == (NSInteger)FPS_HIGH || atomic_load_explicit(&s_rateMode, memory_order_relaxed) == RefreshRateModeForce60) {
            s_inSetFPS = YES;
            float f = (float)mapped;
            self.preferredFrameRateRange = CAFrameRateRangeMake(f, f, f);
            s_inSetFPS = NO;
        }
    }
}

@end

#pragma mark - UIScrollView / UIGestureRecognizer Hooks (private UIKit frame-rate requests)

@interface UIScrollView (HighFPS)
@end

@implementation UIScrollView (HighFPS)

- (void)highfps_setContentOffset:(CGPoint)contentOffset {
    if (self.isDragging || self.isDecelerating) {
        MarkScrollActivity();
    }
    [self highfps_setContentOffset:contentOffset];
}

- (void)highfps_setFrameRateRange:(CAFrameRateRange)range {
    MarkScrollActivity();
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
    MarkScrollActivity();
    [self highfps_setFrameRateRange:MapRange(SrcGesture, range)];
}

- (CAFrameRateRange)highfps_frameRateRange {
    return MapRange(SrcGesture, [self highfps_frameRateRange]);
}

@end

#pragma mark - UIWindow Touch Tracking (Multi-Touch Safe)

@interface UIWindow (HighFPS)
@end

@implementation UIWindow (HighFPS)

- (void)highfps_sendEvent:(UIEvent *)event {
    if (event.type == UIEventTypeTouches) {
        BOOL anyActive = NO;
        BOOL sawTouch = NO;
        for (UITouch *touch in [event allTouches]) {
            sawTouch = YES;
            UITouchPhase phase = touch.phase;
            if (phase == UITouchPhaseBegan ||
                phase == UITouchPhaseMoved ||
                phase == UITouchPhaseStationary) {
                anyActive = YES;
                break;
            }
        }
        if (sawTouch) {
            atomic_store_explicit(&s_isTouching, anyActive, memory_order_relaxed);
            MarkScrollActivity();
        }
    }
    [self highfps_sendEvent:event];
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
        [self highfps_setFrameRateRange:EffectiveRange(range)];
    } @catch (NSException *e) {
    }
}

- (CAFrameRateRange)highfps_frameRateRange {
    return EffectiveRange([self highfps_frameRateRange]);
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
        orig_presentAfterMinimumDuration(self, _cmd, EffectiveDuration(duration));
    }
}

static void (*orig_presentDrawable_afterMinimumDuration)(id self, SEL _cmd, id drawable, CFTimeInterval duration);
static void highfps_presentDrawable_afterMinimumDuration(id self, SEL _cmd, id drawable, CFTimeInterval duration) {
    if (orig_presentDrawable_afterMinimumDuration) {
        orig_presentDrawable_afterMinimumDuration(self, _cmd, drawable, EffectiveDuration(duration));
    }
}

#pragma mark - Animation Speed & Floating Selector HUD (from AnimBoost)

#if TARGET_OS_IOS
#include <mach-o/dyld.h>
#include <math.h>

#ifndef ANIM_SPEED_DEFAULT
#define ANIM_SPEED_DEFAULT 2.0f // default speed: 2x faster == Android "animation scale 0.5x"
#endif

static const float kAnimSpeeds[] = {1.0f, 1.25f, 1.5f, 2.0f, 3.0f, 4.0f};
static const NSInteger kAnimSpeedCount = (NSInteger)(sizeof(kAnimSpeeds) / sizeof(kAnimSpeeds[0]));
static NSString *const kAnimSpeedKey = @"CAHighFPS.AnimSpeed";
static NSString *const kRateModeKey = @"CAHighFPS.RateMode";
static NSString *const kAnimShowHUDKey = @"CAHighFPS.AnimShowHUD";
static NSString *const kAnimHUDPosKey = @"CAHighFPS.AnimHUDPosition";

static float s_animSpeed = ANIM_SPEED_DEFAULT;
static BOOL s_showAnimHUD = YES;

static NSNumber *AnimNum(id value) {
    return [value isKindOfClass:[NSNumber class]] ? value : nil;
}

static BOOL IsDebugBadgeWindow(UIWindow *window) {
#if CAHIGHFPS_DEBUG
    return (s_badge && window == s_badge);
#else
    (void)window;
    return NO;
#endif
}

static void LoadAnimSpeedSettings(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    s_animSpeed = ANIM_SPEED_DEFAULT;
    NSNumber *savedSpeed = AnimNum([ud objectForKey:kAnimSpeedKey]);
    if (savedSpeed) {
        float speed = savedSpeed.floatValue;
        if (speed >= 0.25f && speed <= 10.0f) {
            s_animSpeed = speed;
        }
    }
    int savedRate = RefreshRateModeAuto;
    NSNumber *savedRateNum = AnimNum([ud objectForKey:kRateModeKey]);
    if (savedRateNum) {
        int val = savedRateNum.intValue;
        if (val == RefreshRateModeAuto || val == RefreshRateModeForce60 || val == RefreshRateModeForce120) {
            savedRate = val;
        }
    }
    atomic_store_explicit(&s_rateMode, savedRate, memory_order_relaxed);
    s_showAnimHUD = YES;
    NSNumber *savedShow = AnimNum([ud objectForKey:kAnimShowHUDKey]);
    if (savedShow) {
        s_showAnimHUD = savedShow.boolValue;
    }
}

static NSArray<UIWindow *> *AnimAppWindows(void) {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                [windows addObjectsFromArray:((UIWindowScene *)scene).windows];
            }
        }
    } else {
        [windows addObjectsFromArray:[UIApplication sharedApplication].windows];
    }
    return windows;
}

// Speeds up a window's Core Animation clock (keeps spring physics; timeOffset keeps local time continuous
// so lowering speed never pushes running animations into the "future").
static void SetWindowAnimationSpeed(UIWindow *window, float speed) {
    if (!window || IsDebugBadgeWindow(window)) return;
    if (speed < 0.25f || speed > 10.0f) return;
    CALayer *layer = window.layer;
    if (!layer || layer.speed == speed) return;
    CFTimeInterval parentNow = CACurrentMediaTime();
    CFTimeInterval localNow = [layer convertTime:parentNow fromLayer:nil];
    layer.speed = speed;
    layer.timeOffset = localNow - (parentNow - layer.beginTime) * speed;
}

static void ApplyAnimationSpeedToAllWindows(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            ApplyAnimationSpeedToAllWindows();
        });
        return;
    }
    for (UIWindow *window in AnimAppWindows()) {
        SetWindowAnimationSpeed(window, s_animSpeed);
    }
}

#pragma mark - Active Coast DisplayLink Driver (Forces Real ProMotion 120Hz During Scroll/Coast)

@interface CoastRefreshDriver : NSObject
+ (instancetype)sharedInstance;
- (void)start;
- (void)wake;
- (void)pause;
@end

static CADisplayLink *s_coastLink = nil;

@implementation CoastRefreshDriver

+ (instancetype)sharedInstance {
    static CoastRefreshDriver *driver = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        driver = [[CoastRefreshDriver alloc] init];
    });
    return driver;
}

- (void)applyRangeForMode:(int)mode onLink:(CADisplayLink *)link {
    if (@available(iOS 15.0, *)) {
        float target = (mode == RefreshRateModeForce60) ? FPS_STOCK_MAX : FPS_HIGH;
        CAFrameRateRange wanted = CAFrameRateRangeMake(target, target, target);
        if (!RangeEqual(link.preferredFrameRateRange, wanted)) {
            s_inProbeLink = YES;
            link.preferredFrameRateRange = wanted;
            s_inProbeLink = NO;
        }
    }
}

- (void)onTick:(CADisplayLink *)link {
    int mode = atomic_load_explicit(&s_rateMode, memory_order_relaxed);
    if (mode == RefreshRateModeAuto && !IsScrollMotionActive()) {
        link.paused = YES;
        return;
    }
    [self applyRangeForMode:mode onLink:link];
}

- (void)start {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self start];
        });
        return;
    }
    if (s_coastLink) {
        [self wake];
        return;
    }
    s_coastLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onTick:)];
    int mode = atomic_load_explicit(&s_rateMode, memory_order_relaxed);
    [self applyRangeForMode:mode onLink:s_coastLink];
    s_inProbeLink = YES;
    [s_coastLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    s_inProbeLink = NO;
    if (mode == RefreshRateModeAuto && !IsScrollMotionActive()) {
        s_coastLink.paused = YES;
    }
}

- (void)wake {
    if (!s_coastLink) return;
    int mode = atomic_load_explicit(&s_rateMode, memory_order_relaxed);
    if (mode == RefreshRateModeAuto && !IsScrollMotionActive()) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self wake];
        });
        return;
    }
    [self applyRangeForMode:mode onLink:s_coastLink];
    if (s_coastLink.paused) {
        s_coastLink.paused = NO;
    }
}

- (void)pause {
    if (!s_coastLink) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self pause];
        });
        return;
    }
    s_coastLink.paused = YES;
}

@end

static void WakeCoastDriver(void) {
    if (!s_coastLink) return;
    int mode = atomic_load_explicit(&s_rateMode, memory_order_relaxed);
    if (mode == RefreshRateModeAuto && !IsScrollMotionActive()) return;
    if ([NSThread isMainThread]) {
        if (s_coastLink.paused) {
            [[CoastRefreshDriver sharedInstance] wake];
        }
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[CoastRefreshDriver sharedInstance] wake];
        });
    }
}

#pragma mark - Passive Frame Probe (Read-Only CADisplayLink Observer)

@interface PassiveFrameProbe : NSObject
+ (instancetype)sharedInstance;
- (BOOL)isRunning;
- (void)start;
- (void)stop;
- (NSString *)shortSummary;
- (NSString *)buildReport;
@end

@implementation PassiveFrameProbe {
    CADisplayLink *_link;
    double _lastTimestamp;
}

+ (instancetype)sharedInstance {
    static PassiveFrameProbe *probe = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        probe = [[PassiveFrameProbe alloc] init];
    });
    return probe;
}

- (BOOL)isRunning {
    return atomic_load_explicit(&s_probeActive, memory_order_relaxed);
}

- (void)start {
    if (_link) return;
    double now = CACurrentMediaTime();
    os_unfair_lock_lock(&s_probeLock);
    ProbeResetLocked(now);
    os_unfair_lock_unlock(&s_probeLock);
    _lastTimestamp = 0.0;
    atomic_store_explicit(&s_probeActive, YES, memory_order_relaxed);

    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(onTick:)];
    if (@available(iOS 15.0, *)) {
        // Explicit 120/120/120 lets CADisplayLink observe real ProMotion 120Hz cadence
        // (CAFrameRateRangeDefault can be throttled to 60Hz by Core Animation).
        _link.preferredFrameRateRange = CAFrameRateRangeMake(FPS_HIGH, FPS_HIGH, FPS_HIGH);
    }
    s_inProbeLink = YES;
    [_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    s_inProbeLink = NO;
}

- (void)stop {
    atomic_store_explicit(&s_probeActive, NO, memory_order_relaxed);
    if (_link) {
        [_link invalidate];
        _link = nil;
    }
    _lastTimestamp = 0.0;
    os_unfair_lock_lock(&s_probeLock);
    if (s_probeStartTime > 0.0 && s_probeEndTime <= 0.0) {
        s_probeEndTime = CACurrentMediaTime();
    }
    os_unfair_lock_unlock(&s_probeLock);
}

- (void)onTick:(CADisplayLink *)link {
    double ts = link.timestamp;
    double vsyncDur = link.targetTimestamp - ts;
    int vsyncHz = (vsyncDur > 0.0001) ? (int)lround(1.0 / vsyncDur) : 0;
    double vsyncMs = (vsyncDur > 0.0001) ? (vsyncDur * 1000.0) : 0.0;
    double dtMs = (_lastTimestamp > 0.0) ? ((ts - _lastTimestamp) * 1000.0) : 0.0;
    _lastTimestamp = ts;

    if (dtMs <= 0.5 || dtMs >= 500.0) return;

    const char *phase = ProbePhaseName();
    os_unfair_lock_lock(&s_probeLock);
    s_probeFrames++;
    s_probeSumMs += dtMs;
    if (dtMs > s_probeMaxMs) s_probeMaxMs = dtMs;
    if (vsyncHz > 0) {
        if (s_probeMinHz == 0 || vsyncHz < s_probeMinHz) s_probeMinHz = vsyncHz;
        if (vsyncHz >= 115) s_probeHzBuckets[0]++;
        else if (vsyncHz >= 90) s_probeHzBuckets[1]++;
        else if (vsyncHz >= 75) s_probeHzBuckets[2]++;
        else if (vsyncHz >= 55) s_probeHzBuckets[3]++;
        else s_probeHzBuckets[4]++;
    }
    if (dtMs <= 9.5) s_probeDtBuckets[0]++;
    else if (dtMs <= 13.5) s_probeDtBuckets[1]++;
    else if (dtMs <= 18.5) s_probeDtBuckets[2]++;
    else if (dtMs <= 28.0) s_probeDtBuckets[3]++;
    else s_probeDtBuckets[4]++;

    if (dtMs > 11.5) {
        ProbeSlowFrame *sf = &s_probeSlows[s_probeSlowHead];
        sf->t = ts - s_probeStartTime;
        sf->dtMs = dtMs;
        sf->vsyncHz = vsyncHz;
        sf->vsyncMs = vsyncMs;
        sf->phase = phase;
        s_probeSlowHead = (s_probeSlowHead + 1) % PROBE_SLOW_CAP;
        if (s_probeSlowCount < PROBE_SLOW_CAP) s_probeSlowCount++;
    }
    os_unfair_lock_unlock(&s_probeLock);
}

- (NSString *)shortSummary {
    os_unfair_lock_lock(&s_probeLock);
    uint32_t frames = s_probeFrames;
    int minHz = s_probeMinHz;
    double maxMs = s_probeMaxMs;
    uint32_t slowTotal = s_probeDtBuckets[1] + s_probeDtBuckets[2] + s_probeDtBuckets[3] + s_probeDtBuckets[4];
    os_unfair_lock_unlock(&s_probeLock);
    if (frames == 0) {
        return [self isRunning] ? @"Probe: recording..." : @"Probe: off (tap Probe to measure)";
    }
    return [NSString stringWithFormat:@"Probe: %uf · minHz %d · max %.1fms · >9.5ms:%u",
            frames, minHz, maxMs, slowTotal];
}

- (NSString *)buildReport {
    const char *execPath = _dyld_get_image_name(0);
    NSString *hostPath = execPath ? [@(execPath) stringByDeletingLastPathComponent] : nil;
    NSBundle *hostBundle = hostPath ? [NSBundle bundleWithPath:hostPath] : [NSBundle mainBundle];
    id hostKey = hostBundle.infoDictionary[@"CADisableMinimumFrameDurationOnPhone"];
    NSInteger maxFPS = [UIScreen mainScreen].maximumFramesPerSecond;
    BOOL lpm = [NSProcessInfo processInfo].lowPowerModeEnabled;
    int rateMode = atomic_load_explicit(&s_rateMode, memory_order_relaxed);
    NSString *rateText = (rateMode == RefreshRateModeForce60) ? @"Force 60Hz"
        : (rateMode == RefreshRateModeForce120) ? @"Force 120Hz"
        : @"Auto";

    ProbeSlowFrame slowsCopy[PROBE_SLOW_CAP];
    ProbeReqEntry reqsCopy[PROBE_REQ_CAP];
    os_unfair_lock_lock(&s_probeLock);
    double start = s_probeStartTime;
    double end = (s_probeEndTime > 0.0) ? s_probeEndTime : CACurrentMediaTime();
    uint32_t frames = s_probeFrames;
    double avgMs = (frames > 0) ? (s_probeSumMs / frames) : 0.0;
    double maxMs = s_probeMaxMs;
    int minHz = s_probeMinHz;
    uint32_t hzB[5], dtB[5], srcC[SrcCount];
    memcpy(hzB, s_probeHzBuckets, sizeof(hzB));
    memcpy(dtB, s_probeDtBuckets, sizeof(dtB));
    memcpy(srcC, s_probeSrcCounts, sizeof(srcC));
    uint32_t slowCount = s_probeSlowCount;
    uint32_t slowStart = (s_probeSlowCount < PROBE_SLOW_CAP) ? 0 : s_probeSlowHead;
    for (uint32_t i = 0; i < slowCount; i++) {
        slowsCopy[i] = s_probeSlows[(slowStart + i) % PROBE_SLOW_CAP];
    }
    uint32_t reqCount = s_probeReqCount;
    uint32_t reqStart = (s_probeReqCount < PROBE_REQ_CAP) ? 0 : s_probeReqHead;
    for (uint32_t i = 0; i < reqCount; i++) {
        reqsCopy[i] = s_probeReqs[(reqStart + i) % PROBE_REQ_CAP];
    }
    os_unfair_lock_unlock(&s_probeLock);

    double dur = (start > 0.0 && end > start) ? (end - start) : 0.0;
    NSMutableString *out = [NSMutableString string];
    [out appendString:@"=== CAHighFPS Probe ===\n"];
    [out appendFormat:@"host: %@ | plistKey: %@ | maxFPS: %ld | LPM: %@\n",
                      hostPath.lastPathComponent ?: @"?",
                      hostKey ? @"yes" : @"MISSING",
                      (long)maxFPS,
                      lpm ? @"ON" : @"off"];
    [out appendFormat:@"mode: %@ | speed: %gx | dur: %.2fs | frames: %u | avg: %.2fms | max: %.2fms | minHz: %d\n",
                      rateText, s_animSpeed, dur, frames, avgMs, maxMs, minHz];
    [out appendFormat:@"vsyncHz: 120+:%u | 90-114:%u | 80:%u | 60:%u | <60:%u\n",
                      hzB[0], hzB[1], hzB[2], hzB[3], hzB[4]];
    [out appendFormat:@"actualMs: <=9.5:%u | <=13.5:%u | <=18.5:%u | <=28:%u | >28:%u\n",
                      dtB[0], dtB[1], dtB[2], dtB[3], dtB[4]];
    [out appendFormat:@"reqCounts: scroll:%u | gesture:%u | anim:%u | link:%u\n",
                      srcC[SrcScroll], srcC[SrcGesture], srcC[SrcAnim], srcC[SrcLink]];
    [out appendFormat:@"slowFrames (last %u):\n", slowCount];
    for (uint32_t i = 0; i < slowCount; i++) {
        ProbeSlowFrame *sf = &slowsCopy[i];
        [out appendFormat:@"  t=%.2fs dt=%.1fms vsync=%dHz(%.1fms) [%s]\n",
                          sf->t, sf->dtMs, sf->vsyncHz, sf->vsyncMs, sf->phase ?: "?"];
    }
    [out appendFormat:@"requests (last %u):\n", reqCount];
    for (uint32_t i = 0; i < reqCount; i++) {
        ProbeReqEntry *e = &reqsCopy[i];
        const char *sname = (e->src >= 0 && e->src < SrcCount) ? kProbeSourceNames[e->src] : "?";
        [out appendFormat:@"  %s %.0f-%.0f/%.0f -> %.0f-%.0f/%.0f [%s]\n",
                          sname,
                          e->orig.minimum, e->orig.maximum, e->orig.preferred,
                          e->mapped.minimum, e->mapped.maximum, e->mapped.preferred,
                          e->phase ?: "?"];
    }
    return out;
}

@end

static NSString *AnimSpeedStatusText(void) {
    NSInteger eligible = 0;
    NSInteger matched = 0;
    for (UIWindow *window in AnimAppWindows()) {
        if (IsDebugBadgeWindow(window) || window.hidden) continue;
        eligible++;
        if (window.layer && fabsf(window.layer.speed - s_animSpeed) < 0.01f) {
            matched++;
        }
    }
    const char *execPath = _dyld_get_image_name(0);
    NSString *hostPath = execPath ? [@(execPath) stringByDeletingLastPathComponent] : nil;
    NSBundle *hostBundle = hostPath ? [NSBundle bundleWithPath:hostPath] : [NSBundle mainBundle];
    id hostKey = hostBundle.infoDictionary[@"CADisableMinimumFrameDurationOnPhone"];
    NSString *speedText = (fabsf(s_animSpeed - 1.0f) < 0.01f)
        ? @"Off (1x)"
        : [NSString stringWithFormat:@"%gx", s_animSpeed];
    int rateMode = atomic_load_explicit(&s_rateMode, memory_order_relaxed);
    NSString *rateText = (rateMode == RefreshRateModeForce60) ? @"Force 60Hz"
        : (rateMode == RefreshRateModeForce120) ? @"Force 120Hz"
        : @"Auto (120Hz scroll/1s settle)";
    return [NSString stringWithFormat:@"Speed: %@ (%ld/%ld windows)\nRate: %@\n%@\nplist key in %@: %@ · Low Power: %@\n%@",
            speedText,
            (long)matched,
            (long)eligible,
            rateText,
            [[PassiveFrameProbe sharedInstance] shortSummary],
            hostPath.lastPathComponent ?: @"?",
            hostKey ? @"yes" : @"MISSING (no 120Hz)",
            [NSProcessInfo processInfo].lowPowerModeEnabled ? @"ON (caps 60)" : @"off",
            [NSBundle mainBundle].bundleIdentifier ?: @"?"];
}

@interface AnimSpeedHUDView : UIView <UIGestureRecognizerDelegate>
- (void)expand;
- (void)collapse;
- (void)refresh;
@end

static AnimSpeedHUDView *s_animHUD = nil;

@implementation AnimSpeedHUDView {
    UIView *_pill;
    UIView *_panel;
    UILabel *_pillLabel;
    UILabel *_statusLabel;
    UISegmentedControl *_speedControl;
    UISegmentedControl *_rateControl;
    UIButton *_probeButton;
    UIButton *_copyButton;
    BOOL _expanded;
    BOOL _dragging;
    CGPoint _position; // pill center as fraction of safe area: x 0 = left edge, 1 = right edge
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.backgroundColor = [UIColor clearColor];

    NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:kAnimHUDPosKey];
    if (saved.count == 2 && AnimNum(saved[0]) && AnimNum(saved[1])) {
        _position = CGPointMake([saved[0] doubleValue] < 0.5 ? 0.0 : 1.0,
                                fmin(fmax([saved[1] doubleValue], 0.0), 1.0));
    } else {
        // Right edge, 70% down safe area — stays clear of the optional top-left debug badge
        _position = CGPointMake(1.0, 0.7);
    }

    _pill = [[UIView alloc] init];
    _pill.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.55f];
    _pill.layer.cornerRadius = 14.0f;
    _pill.accessibilityLabel = @"Animation Speed";

    _pillLabel = [[UILabel alloc] init];
    _pillLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightSemibold];
    _pillLabel.textColor = [UIColor whiteColor];
    _pillLabel.textAlignment = NSTextAlignmentCenter;
    [_pill addSubview:_pillLabel];

    [_pill addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggle)]];
    [_pill addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)]];
    [self addSubview:_pill];

    _panel = [[UIView alloc] init];
    _panel.backgroundColor = [UIColor colorWithWhite:0.1f alpha:0.94f];
    _panel.layer.cornerRadius = 14.0f;
    if (@available(iOS 13.0, *)) {
        _panel.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    }
    _panel.hidden = YES;

    UILabel *title = [[UILabel alloc] init];
    title.text = @"Animation Speed · Refresh Rate";
    title.font = [UIFont boldSystemFontOfSize:13.0];
    title.textColor = [UIColor whiteColor];

    _speedControl = [[UISegmentedControl alloc] initWithItems:@[@"Off", @"1.25x", @"1.5x", @"2x", @"3x", @"4x"]];
    _speedControl.apportionsSegmentWidthsByContent = YES;
    [_speedControl addTarget:self action:@selector(speedChanged) forControlEvents:UIControlEventValueChanged];

    _rateControl = [[UISegmentedControl alloc] initWithItems:@[@"Auto", @"60Hz", @"120Hz"]];
    [_rateControl addTarget:self action:@selector(rateChanged) forControlEvents:UIControlEventValueChanged];

    _statusLabel = [[UILabel alloc] init];
    _statusLabel.numberOfLines = 0;
    _statusLabel.font = [UIFont systemFontOfSize:11.0];
    _statusLabel.textColor = [UIColor lightGrayColor];

    _probeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_probeButton setTitle:@"Probe: ON" forState:UIControlStateNormal];
    [_probeButton addTarget:self action:@selector(probeTapped) forControlEvents:UIControlEventTouchUpInside];

    _copyButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_copyButton setTitle:@"Copy Log" forState:UIControlStateNormal];
    [_copyButton addTarget:self action:@selector(copyLogTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *probeButtons = [[UIStackView alloc] initWithArrangedSubviews:@[_probeButton, _copyButton]];
    probeButtons.distribution = UIStackViewDistributionFillEqually;

    UIButton *hideButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [hideButton setTitle:@"Hide HUD" forState:UIControlStateNormal];
    [hideButton addTarget:self action:@selector(hideTapped) forControlEvents:UIControlEventTouchUpInside];

    UIButton *resetButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [resetButton setTitle:@"Reset" forState:UIControlStateNormal];
    [resetButton addTarget:self action:@selector(resetTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[hideButton, resetButton]];
    buttons.distribution = UIStackViewDistributionFillEqually;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, _speedControl, _rateControl, _statusLabel, probeButtons, buttons]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_panel addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:_panel.topAnchor constant:12.0],
        [stack.bottomAnchor constraintEqualToAnchor:_panel.bottomAnchor constant:-8.0],
        [stack.leadingAnchor constraintEqualToAnchor:_panel.leadingAnchor constant:12.0],
        [stack.trailingAnchor constraintEqualToAnchor:_panel.trailingAnchor constant:-12.0],
    ]];
    [self addSubview:_panel];

    UITapGestureRecognizer *outside = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(collapse)];
    outside.delegate = self;
    [self addGestureRecognizer:outside];

    [self refresh];
    return self;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldReceiveTouch:(UITouch *)touch {
    return touch.view == self;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return _expanded || CGRectContainsPoint(CGRectInset(_pill.frame, -6.0, -6.0), point);
}

- (CGRect)usableArea {
    UIEdgeInsets safe = self.safeAreaInsets;
    return UIEdgeInsetsInsetRect(self.bounds, UIEdgeInsetsMake(safe.top + 4.0, safe.left + 4.0, safe.bottom + 4.0, safe.right + 4.0));
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect area = [self usableArea];
    CGSize pillSize = CGSizeMake(MAX(48.0, [_pillLabel sizeThatFits:CGSizeZero].width + 20.0), 28.0);
    if (!_dragging) {
        CGFloat x = (_position.x < 0.5)
            ? CGRectGetMinX(area) + pillSize.width / 2.0
            : CGRectGetMaxX(area) - pillSize.width / 2.0;
        CGFloat y = CGRectGetMinY(area) + pillSize.height / 2.0 + _position.y * MAX(0.0, area.size.height - pillSize.height);
        _pill.bounds = CGRectMake(0.0, 0.0, pillSize.width, pillSize.height);
        _pill.center = CGPointMake(x, y);
    }
    _pillLabel.frame = _pill.bounds;
    if (_expanded) {
        CGFloat width = MIN(280.0, area.size.width);
        CGFloat height = [_panel systemLayoutSizeFittingSize:CGSizeMake(width, 0.0)
                               withHorizontalFittingPriority:UILayoutPriorityRequired
                                     verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height;
        CGFloat x = (_position.x < 0.5) ? CGRectGetMinX(area) : CGRectGetMaxX(area) - width;
        CGFloat y = CGRectGetMaxY(_pill.frame) + 6.0;
        if (y + height > CGRectGetMaxY(area)) {
            y = CGRectGetMinY(_pill.frame) - 6.0 - height;
        }
        _panel.frame = CGRectMake(x, MAX(CGRectGetMinY(area), y), width, height);
    }
}

- (void)refresh {
    NSString *speedShort = (fabsf(s_animSpeed - 1.0f) < 0.01f)
        ? @"Off"
        : [NSString stringWithFormat:@"%gx", s_animSpeed];
    int rateMode = atomic_load_explicit(&s_rateMode, memory_order_relaxed);
    NSString *rateShort = (rateMode == RefreshRateModeForce60) ? @"60"
        : (rateMode == RefreshRateModeForce120) ? @"120"
        : @"A";
    BOOL probing = [[PassiveFrameProbe sharedInstance] isRunning];
    _pillLabel.text = [NSString stringWithFormat:@"%@ · %@%@", speedShort, rateShort, probing ? @" ●" : @""];
    NSInteger index = UISegmentedControlNoSegment;
    for (NSInteger i = 0; i < kAnimSpeedCount; i++) {
        if (fabsf(kAnimSpeeds[i] - s_animSpeed) < 0.01f) {
            index = i;
            break;
        }
    }
    _speedControl.selectedSegmentIndex = index;
    _rateControl.selectedSegmentIndex = rateMode;
    [_probeButton setTitle:(probing ? @"Probe: OFF" : @"Probe: ON") forState:UIControlStateNormal];
    _statusLabel.text = AnimSpeedStatusText();
    [self setNeedsLayout];
}

- (void)toggle {
    if (_expanded) {
        [self collapse];
    } else {
        [self expand];
    }
}

- (void)expand {
    _expanded = YES;
    _panel.hidden = NO;
    [self refresh];
}

- (void)collapse {
    _expanded = NO;
    _panel.hidden = YES;
    [self setNeedsLayout];
}

- (void)drag:(UIPanGestureRecognizer *)pan {
    CGPoint point = [pan locationInView:self];
    if (pan.state == UIGestureRecognizerStateBegan || pan.state == UIGestureRecognizerStateChanged) {
        if (_expanded) [self collapse];
        _dragging = YES;
        _pill.center = point;
        return;
    }
    if (pan.state != UIGestureRecognizerStateEnded && pan.state != UIGestureRecognizerStateCancelled) return;
    _dragging = NO;
    CGRect area = [self usableArea];
    CGFloat travel = MAX(1.0, area.size.height - _pill.bounds.size.height);
    _position = CGPointMake((point.x < CGRectGetMidX(self.bounds)) ? 0.0 : 1.0,
                            fmin(fmax((point.y - CGRectGetMinY(area) - _pill.bounds.size.height / 2.0) / travel, 0.0), 1.0));
    [[NSUserDefaults standardUserDefaults] setObject:@[@(_position.x), @(_position.y)] forKey:kAnimHUDPosKey];
    [self setNeedsLayout];
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.2 animations:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf layoutIfNeeded];
    }];
}

- (void)speedChanged {
    NSInteger i = _speedControl.selectedSegmentIndex;
    if (i < 0 || i >= kAnimSpeedCount) return;
    s_animSpeed = kAnimSpeeds[i];
    [[NSUserDefaults standardUserDefaults] setFloat:s_animSpeed forKey:kAnimSpeedKey];
    ApplyAnimationSpeedToAllWindows();
    [self refresh];
}

- (void)rateChanged {
    NSInteger i = _rateControl.selectedSegmentIndex;
    if (i < RefreshRateModeAuto || i > RefreshRateModeForce120) return;
    atomic_store_explicit(&s_rateMode, (int)i, memory_order_relaxed);
    [[NSUserDefaults standardUserDefaults] setInteger:i forKey:kRateModeKey];
    [[CoastRefreshDriver sharedInstance] wake];
    [self refresh];
}

- (void)probeTapped {
    PassiveFrameProbe *probe = [PassiveFrameProbe sharedInstance];
    if ([probe isRunning]) {
        [probe stop];
    } else {
        [probe start];
    }
    [self refresh];
}

- (void)resetCopyButtonTitle {
    [_copyButton setTitle:@"Copy Log" forState:UIControlStateNormal];
}

- (void)copyLogTapped {
    NSString *report = [[PassiveFrameProbe sharedInstance] buildReport];
    [UIPasteboard generalPasteboard].string = report;
    [_copyButton setTitle:@"Copied!" forState:UIControlStateNormal];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf resetCopyButtonTitle];
    });
}

- (void)hideTapped {
    s_showAnimHUD = NO;
    [[NSUserDefaults standardUserDefaults] setBool:NO forKey:kAnimShowHUDKey];
    [self collapse];
    [self removeFromSuperview];
}

- (void)resetTapped {
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kAnimSpeedKey];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kRateModeKey];
    s_animSpeed = ANIM_SPEED_DEFAULT;
    atomic_store_explicit(&s_rateMode, RefreshRateModeAuto, memory_order_relaxed);
    [[CoastRefreshDriver sharedInstance] wake];
    ApplyAnimationSpeedToAllWindows();
    [self refresh];
}

@end

static UIWindow *AnimHostWindow(void) {
    UIWindow *fallback = nil;
    for (UIWindow *window in AnimAppWindows()) {
        NSString *name = NSStringFromClass(window.class);
        if (window.hidden ||
            IsDebugBadgeWindow(window) ||
            window.windowLevel >= UIWindowLevelStatusBar ||
            [name containsString:@"Keyboard"] ||
            [name containsString:@"TextEffects"]) {
            continue;
        }
        if (window.isKeyWindow) return window;
        if (!fallback) fallback = window;
    }
    return fallback;
}

static void AttachAnimSpeedHUD(void) {
    if (!s_showAnimHUD) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AttachAnimSpeedHUD();
        });
        return;
    }
    @try {
        UIWindow *window = AnimHostWindow();
        if (!window) return;
        if (!s_animHUD) {
            s_animHUD = [[AnimSpeedHUDView alloc] initWithFrame:window.bounds];
        }
        if (s_animHUD.superview != window) {
            s_animHUD.frame = window.bounds;
            [window addSubview:s_animHUD];
        } else if (window.subviews.lastObject != s_animHUD) {
            [window bringSubviewToFront:s_animHUD];
        }
    } @catch (NSException *e) {
    }
}

// 3-finger long press (0.8s) anywhere brings a hidden Animation Speed HUD back and expands it.
@interface AnimSpeedRestoreGesture : NSObject <UIGestureRecognizerDelegate>
@end

@implementation AnimSpeedRestoreGesture

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (void)restore:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    s_showAnimHUD = YES;
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kAnimShowHUDKey];
    AttachAnimSpeedHUD();
    [s_animHUD expand];
}

@end

static AnimSpeedRestoreGesture *s_animRestoreGesture = nil;

static void AddAnimRestoreGesture(UIWindow *window) {
    if (!window || IsDebugBadgeWindow(window)) return;
    static char key;
    if (objc_getAssociatedObject(window, &key)) return;
    UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:s_animRestoreGesture action:@selector(restore:)];
    press.numberOfTouchesRequired = 3;
    press.minimumPressDuration = 0.8;
    press.cancelsTouchesInView = NO;
    press.delaysTouchesBegan = NO;
    press.delaysTouchesEnded = NO;
    press.delegate = s_animRestoreGesture;
    [window addGestureRecognizer:press];
    objc_setAssociatedObject(window, &key, press, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void StartAnimHUDTimer(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSTimer *timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
            if (IsScrollMotionActive()) return;
            AttachAnimSpeedHUD();
        }];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
        dispatch_async(dispatch_get_main_queue(), ^{
            AttachAnimSpeedHUD();
        });
    });
}

static void InitAnimationSpeed(void) {
    LoadAnimSpeedSettings();
    s_animRestoreGesture = [[AnimSpeedRestoreGesture alloc] init];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIWindowDidBecomeVisibleNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        void (^applyBlock)(void) = ^{
            UIWindow *window = note.object;
            if (![window isKindOfClass:[UIWindow class]]) return;
            if (IsDebugBadgeWindow(window)) return;
            SetWindowAnimationSpeed(window, s_animSpeed);
            @try {
                AddAnimRestoreGesture(window);
            } @catch (NSException *e) {
            }
            StartAnimHUDTimer();
        };
        if ([NSThread isMainThread]) {
            applyBlock();
        } else {
            dispatch_async(dispatch_get_main_queue(), applyBlock);
        }
    }];
    [nc addObserverForName:UIWindowDidBecomeKeyNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        AttachAnimSpeedHUD();
    }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        ApplyAnimationSpeedToAllWindows();
        [[CoastRefreshDriver sharedInstance] wake];
    }];
    [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        [[CoastRefreshDriver sharedInstance] pause];
    }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        [[CoastRefreshDriver sharedInstance] pause];
    }];

    dispatch_async(dispatch_get_main_queue(), ^{
        ApplyAnimationSpeedToAllWindows();
        StartAnimHUDTimer();
        [[CoastRefreshDriver sharedInstance] start];
    });
}
#endif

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

        // 2. UIScrollView / UIGestureRecognizer scrolling & private frame-rate requests
        if (class_getInstanceMethod([UIScrollView class], @selector(setContentOffset:))) {
            SwizzleInstanceMethod([UIScrollView class], @selector(setContentOffset:), @selector(highfps_setContentOffset:));
        }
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

        // 2b. UIWindow touch tracking
        if (class_getInstanceMethod([UIWindow class], @selector(sendEvent:))) {
            SwizzleInstanceMethod([UIWindow class], @selector(sendEvent:), @selector(highfps_sendEvent:));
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
#if TARGET_OS_IOS
        InitAnimationSpeed();
#endif
        NSLog(@"[CAHighFPS] Loaded into %@ - stock refresh behaviour, 80Hz requests promoted to 120Hz.", [NSBundle mainBundle].bundleIdentifier);
    }
}

#pragma clang diagnostic pop
