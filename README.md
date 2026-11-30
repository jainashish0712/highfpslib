# CAHighFPS (Stock ProMotion, No 80Hz)

Keeps Apple's own ProMotion refresh-rate behaviour in injected apps (such as Instagram), with one change: **whenever iOS could run content at 80Hz (or anything between 61 and 119Hz), it runs at 120Hz instead.**

| What the app/UIKit asks for | Stock iOS | With CAHighFPS |
|---|---|---|
| Fast content: scrolling, UIKit animations, unconfigured display links (default = "display maximum") | 120Hz **or 80Hz**, system's choice | **120Hz** |
| Content at 60Hz or below (60fps animations, 30fps video, 24fps) | Apple's choice | Apple's choice (capped at 60, never rounded up to 80) |
| Static screen | Drops toward 10Hz | Unchanged (drops toward 10Hz) |
| Low Power Mode, thermal limits, *Limit Frame Rate* accessibility setting | Capped by iOS | Still capped by iOS (cannot be overridden) |

---

## How It Works

Every frame-rate request the app makes passes through one rule (`NoEightyRange`, identical in `CAHighFPS.m` and `Tweak.x`):

- If the request may run above 60Hz (preferred rate, or maximum when no preferred is set, is above 60 or is the 0 "display maximum" default), it is pinned to `CAFrameRateRangeMake(120, 120, 120)`, so iOS has no 80Hz option left.
- Otherwise the request is passed through unchanged, with its maximum capped at 60.

Hooked request points:

1. **`CADisplayLink`**: `setPreferredFrameRateRange:`, `setPreferredFramesPerSecond:`, and `addToRunLoop:forMode:` (for links the app never configured).
2. **`UIScrollView` / `UIGestureRecognizer`**: private `_setFrameRateRange:` / `_frameRateRange` requests UIKit makes while scrolling.
3. **`CAAnimation` / `CALayer`**: `setPreferredFrameRateRange:`, `addAnimation:forKey:` (applied before the layer copies the animation; read-only animations, as in Spotify and LiveContainer, are handled via a defensive copy), and private `_setFrameRateRange:` / `_frameRateRange`.
4. **Metal**: `presentAfterMinimumDuration:` / `presentDrawable:afterMinimumDuration:` intervals shorter than a 60Hz frame become 1/120s; longer ones pass through.
5. **Info.plist**: `CADisableMinimumFrameDurationOnPhone` reads as `YES` (without it iOS caps app animations at 60Hz), without modifying frozen bundle dictionaries.

There is no on-screen HUD: an app-side display link cannot see the real panel rate, and keeping one running would itself hold the screen at 120Hz. To verify behaviour, profile on a ProMotion device with Xcode Instruments (Core Animation FPS / Animation Hitches).

---

## Building the .dylib with GitHub Actions

The repository includes [`.github/workflows/build.yml`](.github/workflows/build.yml):
- Automatically triggers on every push to any branch.
- Runs runtime test suite (`tests/test_cahighfps.m`) to verify stability.
- Builds universal `arm64` + `arm64e` iOS dylibs: `CAHighFPS.dylib` (daily use) and `CAHighFPS-debug.dylib` (checking).
- Uploads both as the workflow artifact on every push; on `main`/`master`/tags also attaches them to GitHub Releases.

---

## Checking It Works (no Mac needed)

Inject `CAHighFPS-debug.dylib` instead of `CAHighFPS.dylib`. A small badge appears top-left (touches pass through it):

```
→120 scroll:12 gest:3 anim:340 link:2 | ≤60 kept:5
last: scroll 80-120/120 → 120-120/120
```

- **`scroll` rising while you scroll the feed** = UIKit's scroll requests go through the tweak and anything that could have been 80Hz is being pinned to 120. This is the main check.
- **`scroll` staying at 0 while scrolling** = Instagram's scrolling doesn't use the hooked path, so 80Hz drops may remain. Please report it.
- `last` shows the most recent request that was changed: what was asked for → what was sent to iOS.

The badge shows that the requests were changed, not the panel's actual refresh rate (no public iOS API reports that). Switch back to `CAHighFPS.dylib` for daily use.

---

## Injecting into Instagram IPA

- **Sideloadly**: Select `Instagram.ipa` -> **Advanced Options** -> **Inject dylibs/frameworks** -> Select `CAHighFPS.dylib` (Standalone / no Substrate).
- **TrollStore / Esign / Feather**: Import `Instagram.ipa` and `CAHighFPS.dylib` -> Add dylib -> Sign and install.
- **Azule (CLI)**:
  ```bash
  azule -i Instagram.ipa -o Instagram_Pixel120.ipa -f CAHighFPS.dylib
  ```
