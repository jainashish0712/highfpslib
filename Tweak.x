#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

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

#pragma mark - Stock-Except-80 Rule (keep identical to CAHighFPS.m)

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

static __thread BOOL s_inSetFPS; // guards against CA's fps/range setters calling each other

#pragma mark - Hooks

%hook CADisplayLink

- (void)addToRunLoop:(NSRunLoop *)runloop forMode:(NSRunLoopMode)mode {
    if (@available(iOS 15.0, *)) {
        // A link the app never configured runs at "display maximum", where iOS may pick 80.
        if (self.preferredFramesPerSecond == 0) {
            self.preferredFrameRateRange = self.preferredFrameRateRange; // re-set through the hook below
        }
    }
    %orig(runloop, mode);
}

- (void)setPreferredFrameRateRange:(CAFrameRateRange)range {
    %orig(NoEightyRange(range));
}

- (void)setPreferredFramesPerSecond:(NSInteger)fps {
    NSInteger mapped = NoEightyFPS(fps);
    %orig(mapped);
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

%end

%hook UIScrollView

- (void)_setFrameRateRange:(CAFrameRateRange)range {
    %orig(NoEightyRange(range));
}

- (CAFrameRateRange)_frameRateRange {
    return NoEightyRange(%orig);
}

%end

%hook UIGestureRecognizer

- (void)_setFrameRateRange:(CAFrameRateRange)range {
    %orig(NoEightyRange(range));
}

- (CAFrameRateRange)_frameRateRange {
    return NoEightyRange(%orig);
}

%end

%hook CAAnimation

- (void)setPreferredFrameRateRange:(CAFrameRateRange)range {
    @try {
        %orig(NoEightyRange(range));
    } @catch (NSException *e) {
        // Read-only (already attached) animations throw; leave them as they are.
    }
}

%end

%hook CALayer

- (void)addAnimation:(CAAnimation *)anim forKey:(NSString *)key {
    // The layer copies the animation, so its rate must be fixed before it is added.
    if (anim && [anim respondsToSelector:@selector(setPreferredFrameRateRange:)]) {
        CAFrameRateRange current = anim.preferredFrameRateRange;
        CAFrameRateRange mapped = NoEightyRange(current);
        if (!RangeEqual(current, mapped)) {
            @try {
                anim.preferredFrameRateRange = mapped;
                %orig(anim, key);
                return;
            } @catch (NSException *exception) {
                // Read-only animation (e.g. Spotify, LiveContainer): retry on a mutable copy.
                @try {
                    CAAnimation *mutableAnim = [anim copy];
                    if (mutableAnim) {
                        mutableAnim.preferredFrameRateRange = mapped;
                        %orig(mutableAnim, key);
                        return;
                    }
                } @catch (NSException *copyEx) {
                }
            }
        }
    }
    %orig(anim, key);
}

- (void)_setFrameRateRange:(CAFrameRateRange)range {
    @try {
        %orig(NoEightyRange(range));
    } @catch (NSException *e) {
    }
}

- (CAFrameRateRange)_frameRateRange {
    return NoEightyRange(%orig);
}

%end

%hook CAMetalDrawable

- (void)presentAfterMinimumDuration:(CFTimeInterval)duration {
    %orig(NoEightyDuration(duration));
}

%end

%hook MTLCommandBuffer

- (void)presentDrawable:(id)drawable afterMinimumDuration:(CFTimeInterval)minimumDuration {
    %orig(drawable, NoEightyDuration(minimumDuration));
}

%end

%hook NSBundle

// Without this key iOS caps app animations at 60Hz, so 120 could never be granted.
- (id)objectForInfoDictionaryKey:(NSString *)key {
    if ([key isEqualToString:@"CADisableMinimumFrameDurationOnPhone"] ||
        [key isEqualToString:@"CADisableMinimumFrameDuration"]) {
        return @YES;
    }
    return %orig(key);
}

%end

#pragma clang diagnostic pop
