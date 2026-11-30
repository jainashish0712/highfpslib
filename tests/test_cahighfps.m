#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <assert.h>
#include <stdio.h>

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

// Direct property calls (not KVC) so the swizzled ObjC setter is exercised exactly as app code would.
static void SetRange(CAAnimation *anim, CAFrameRateRange r) {
    anim.preferredFrameRateRange = r;
}

static CAFrameRateRange GetRange(CAAnimation *anim) {
    return anim.preferredFrameRateRange;
}

static void AssertRange(CAFrameRateRange r, float min, float max, float pref, const char *what) {
    if (r.minimum != min || r.maximum != max || r.preferred != pref) {
        printf("  ✗ %s: got (%g, %g, %g), expected (%g, %g, %g)\n", what, r.minimum, r.maximum, r.preferred, min, max, pref);
        assert(0);
    }
    printf("  ✓ %s -> (%g, %g, %g)\n", what, r.minimum, r.maximum, r.preferred);
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        printf("========================================\n");
        printf("Running CAHighFPS Runtime Verification Tests\n");
        printf("========================================\n\n");

        // TEST 1: NSBundle Hook Verification
        printf("[Test 1] Testing NSBundle ProMotion Keys & Info Dictionary...\n");
        NSBundle *bundle = [NSBundle mainBundle];
        id val1 = [bundle objectForInfoDictionaryKey:@"CADisableMinimumFrameDurationOnPhone"];
        assert(val1 != nil && [val1 boolValue] == YES);
        printf("  ✓ CADisableMinimumFrameDurationOnPhone returns YES\n");

        id val2 = [bundle objectForInfoDictionaryKey:@"CADisableMinimumFrameDuration"];
        assert(val2 != nil && [val2 boolValue] == YES);
        printf("  ✓ CADisableMinimumFrameDuration returns YES\n");

        // CRITICAL CHECK: infoDictionary must NOT crash with __NSFrozenDictionaryM unrecognized selector!
        NSDictionary *dict = [bundle infoDictionary];
        printf("  ✓ [NSBundle infoDictionary] called successfully without crash (returned class: %s)\n",
               dict ? object_getClassName(dict) : "nil");

        CABasicAnimation *probe = [CABasicAnimation animationWithKeyPath:@"opacity"];
        if ([probe respondsToSelector:@selector(setPreferredFrameRateRange:)]) {
            // TEST 2: Stock-except-80 rule on CAAnimation requests
            printf("\n[Test 2] Testing stock-except-80 rule on CAAnimation...\n");
            CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"opacity"];

            SetRange(a, CAFrameRateRangeMake(30, 60, 60));
            AssertRange(GetRange(a), 30, 60, 60, "60Hz request kept as Apple chose");

            SetRange(a, CAFrameRateRangeMake(10, 30, 30));
            AssertRange(GetRange(a), 10, 30, 30, "30Hz request kept as Apple chose");

            SetRange(a, CAFrameRateRangeMake(10, 120, 60));
            AssertRange(GetRange(a), 10, 60, 60, "60Hz-preferred request capped at 60 (no round-up to 80)");

            SetRange(a, CAFrameRateRangeMake(80, 120, 120));
            AssertRange(GetRange(a), 120, 120, 120, "80-120Hz request pinned to 120");

            SetRange(a, CAFrameRateRangeMake(60, 120, 80));
            AssertRange(GetRange(a), 120, 120, 120, "80Hz-preferred request pinned to 120");

            SetRange(a, CAFrameRateRangeMake(0, 0, 0));
            AssertRange(GetRange(a), 120, 120, 120, "default (display maximum) pinned to 120");

            // TEST 3: CALayer addAnimation:forKey: applies the rule before the layer copies the animation
            printf("\n[Test 3] Testing CALayer addAnimation:forKey: ...\n");
            CALayer *layer = [[CALayer alloc] init];
            CABasicAnimation *defaultAnim = [CABasicAnimation animationWithKeyPath:@"bounds.origin"];
            [layer addAnimation:defaultAnim forKey:@"scrollDecel"];
            AssertRange(GetRange(defaultAnim), 120, 120, 120, "unconfigured animation pinned to 120");

            CABasicAnimation *slowAnim = [CABasicAnimation animationWithKeyPath:@"opacity"];
            SetRange(slowAnim, CAFrameRateRangeMake(15, 30, 30));
            [layer addAnimation:slowAnim forKey:@"slow"];
            AssertRange(GetRange(slowAnim), 15, 30, 30, "30Hz animation left alone");
        } else {
            printf("\n  - CAAnimation does not support preferredFrameRateRange on this host; Tests 2-3 skipped\n");
        }

        // TEST 4: Read-Only CAAnimation Safety (Spotify / LiveContainer fix)
        printf("\n[Test 4] Testing Read-Only CAAnimation Safety (Spotify crash regression test)...\n");
        CALayer *sourceLayer = [[CALayer alloc] init];
        CALayer *destLayer = [[CALayer alloc] init];
        CABasicAnimation *baseAnim = [CABasicAnimation animationWithKeyPath:@"opacity"];
        baseAnim.fromValue = @(0.0);
        baseAnim.toValue = @(1.0);
        [sourceLayer addAnimation:baseAnim forKey:@"testAnim"];

        // An animation retrieved from a layer or action dictionary is marked read-only by CoreAnimation
        CAAnimation *attachedAnim = [sourceLayer animationForKey:@"testAnim"];
        if (attachedAnim) {
            // Re-adding this read-only animation must NOT crash with "attempting to modify read-only animation"
            [destLayer addAnimation:attachedAnim forKey:@"copiedAnim"];
            printf("  ✓ [CALayer addAnimation:forKey:] with read-only animation executed safely without crash\n");

            // Direct setter call on read-only animation must NOT crash
            if ([attachedAnim respondsToSelector:@selector(setPreferredFrameRateRange:)]) {
                SetRange(attachedAnim, CAFrameRateRangeMake(80, 120, 120));
                printf("  ✓ [CAAnimation setPreferredFrameRateRange:] on read-only animation caught safely\n");
            }
        } else {
            // Even if running animation is detached immediately on headless host, re-adding baseAnim must succeed
            [destLayer addAnimation:baseAnim forKey:@"copiedAnim"];
            printf("  ✓ Secondary animation addition completed without crash\n");
        }

        printf("\n========================================\n");
        printf("ALL TESTS PASSED SUCCESSFULLY! No crashes detected.\n");
        printf("========================================\n");
    }
    return 0;
}
