#pragma once

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>

#include "../src/canvas2d.h"
#include "../src/laser.h"
#include "mac_sprite.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <vector>

namespace catmac {

struct SystemCursorState {
    bool isArrow = false;
    bool isText = false;
    bool isBusy = false;
    int resizeKind = -1; // -1=none, 0=NWSE, 1=NESW, 2=WE, 3=NS, 4=ALL
};

// Dynamic CGS symbol bridge (safe across macOS 12..26, Intel & Apple Silicon, zero hard link deps).
struct CgsBridge {
    using MainConnFn    = int (*)(void);
    using SetPropFn     = CGError (*)(int, int, CFStringRef, CFTypeRef);
    using CursorSeedFn  = int (*)(void);
    using CursorVisFn   = boolean_t (*)(void);

    MainConnFn mainConn = nullptr;
    SetPropFn setProp = nullptr;
    CursorSeedFn cursorSeed = nullptr;
    CursorVisFn cursorVis = nullptr;

    static const CgsBridge& get() {
        static CgsBridge inst = []() {
            CgsBridge b;
            b.mainConn   = reinterpret_cast<MainConnFn>(dlsym(RTLD_DEFAULT, "CGSMainConnectionID"));
            b.setProp    = reinterpret_cast<SetPropFn>(dlsym(RTLD_DEFAULT, "CGSSetConnectionProperty"));
            b.cursorSeed = reinterpret_cast<CursorSeedFn>(dlsym(RTLD_DEFAULT, "CGSCurrentCursorSeed"));
            b.cursorVis  = reinterpret_cast<CursorVisFn>(dlsym(RTLD_DEFAULT, "CGCursorIsVisible"));
            return b;
        }();
        return inst;
    }

    bool enableBackgroundCursorControl() const {
        if (!mainConn || !setProp) return false;
        int cid = mainConn();
        if (cid == 0) return false;
        return setProp(cid, cid, CFSTR("SetsCursorInBackground"), kCFBooleanTrue) == kCGErrorSuccess;
    }

    int currentSeed() const {
        return cursorSeed ? cursorSeed() : -1;
    }

    // Returns true if macOS WindowServer currently displays the native hardware cursor.
    // O(1) non-blocking query (returns false if symbol unavailable so callers never loop).
    bool isCursorVisible() const {
        return cursorVis ? (cursorVis() != 0) : false;
    }

    bool hasCursorVisQuery() const {
        return cursorVis != nullptr;
    }
};

// Fast O(1) seed-gated global macOS cursor classifier (I-Beam, directional resize arrows, busy beachball).
class SystemCursorClassifier {
public:
    SystemCursorState classify() {
        int seed = CgsBridge::get().currentSeed();
        if (seed >= 0 && seed == lastSeed_) {
            return lastState_;
        }
        lastSeed_ = seed;
        ensureSignatures();

        SystemCursorState st{};
        @autoreleasepool {
            NSCursor* cur = [NSCursor currentSystemCursor];
            if (!cur || !cur.image) {
                lastState_ = st;
                return st;
            }
            Sig curSig = makeFastSig(cur);
            if (curSig.w == 0 || curSig.h == 0) {
                lastState_ = st;
                return st;
            }

            // Fast reject if it matches arrow or pointing hand (most common cursors -> zero pixel hashing!)
            if (matchesAny(cur, curSig, normalSigs_)) {
                st.isArrow = true;
                lastState_ = st;
                return st;
            }
            if (matchesAny(cur, curSig, textSigs_)) {
                st.isText = true;
                lastState_ = st;
                return st;
            }
            for (const auto& rs : resizeSigs_) {
                if (matchesSig(cur, curSig, rs.sig)) {
                    st.resizeKind = rs.kind;
                    lastState_ = st;
                    return st;
                }
            }
            // Fallback heuristic for third-party / Electron / Chrome diagonal resize cursors
            // and macOS spinning beachball (wait cursor):
            // Spinning wait cursor is a small square (~16..24pt) centered hotspot with vivid rainbow colors.
            if (curSig.w >= 14 && curSig.w <= 36 && std::abs(curSig.w - curSig.h) <= 2 &&
                std::abs(curSig.hx * 2 - curSig.w) <= 3 && std::abs(curSig.hy * 2 - curSig.h) <= 3) {
                st.isBusy = isRainbowWaitCursor(cur.image);
            }
        }
        lastState_ = st;
        return st;
    }

    void invalidate() { lastSeed_ = -999999; }
    void prewarm() { ensureSignatures(); }

private:
    struct Sig {
        int w = 0, h = 0, hx = 0, hy = 0;
        uint64_t hash = 0;
    };
    struct ResizeSig {
        Sig sig;
        int kind;
    };

    static Sig makeFastSig(NSCursor* c) {
        Sig s{};
        if (!c || !c.image) return s;
        NSSize sz = c.image.size;
        NSPoint hp = c.hotSpot;
        s.w  = static_cast<int>(std::lround(sz.width));
        s.h  = static_cast<int>(std::lround(sz.height));
        s.hx = static_cast<int>(std::lround(hp.x));
        s.hy = static_cast<int>(std::lround(hp.y));
        return s;
    }

    static uint64_t hashCursorImage(NSCursor* c) {
        if (!c || !c.image) return 0;
        NSImage* img = c.image;
        // Fast direct 16x16 bitmap hash (~15 us, zero multi-rep TIFFRepresentation encoding stall!)
        constexpr int S = 16;
        uint32_t buf[S * S]{};
        static CGColorSpaceRef sRgb = CGColorSpaceCreateDeviceRGB();
        CGBitmapInfo bi = static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Little) |
                          static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst);
        CGContextRef ctx = CGBitmapContextCreate(buf, S, S, 8, S * 4, sRgb, bi);
        if (!ctx) return 0;
        CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
        CGImageRef cg = [img CGImageForProposedRect:nullptr context:nil hints:nil];
        if (cg) {
            CGContextDrawImage(ctx, CGRectMake(0, 0, S, S), cg);
        } else {
            NSGraphicsContext* prev = [NSGraphicsContext currentContext];
            NSGraphicsContext* ngc = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
            if (ngc) {
                [NSGraphicsContext setCurrentContext:ngc];
                [img drawInRect:NSMakeRect(0, 0, S, S)
                       fromRect:NSZeroRect
                      operation:NSCompositingOperationCopy
                       fraction:1.0];
                [NSGraphicsContext setCurrentContext:prev];
            }
        }
        CGContextRelease(ctx);

        uint64_t h = 1469598103934665603ULL;
        const auto* bytes = reinterpret_cast<const uint8_t*>(buf);
        for (size_t i = 0; i < sizeof(buf); ++i) {
            h ^= bytes[i];
            h *= 1099511628211ULL;
        }
        return h ? h : 1ULL;
    }

    static Sig makeFullSig(NSCursor* c) {
        Sig s = makeFastSig(c);
        s.hash = hashCursorImage(c);
        return s;
    }

    static bool matchesSig(NSCursor* cur, Sig& curSig, const Sig& ref) {
        if (ref.w == 0 || curSig.w != ref.w || curSig.h != ref.h ||
            curSig.hx != ref.hx || curSig.hy != ref.hy) {
            return false;
        }
        if (curSig.hash == 0) curSig.hash = hashCursorImage(cur);
        return curSig.hash != 0 && curSig.hash == ref.hash;
    }

    static bool matchesAny(NSCursor* cur, Sig& curSig, const std::vector<Sig>& list) {
        for (const auto& ref : list) {
            if (matchesSig(cur, curSig, ref)) return true;
        }
        return false;
    }

    // Detects the macOS rainbow spinning wait cursor ("beachball") without blocking any app IPC.
    static bool isRainbowWaitCursor(NSImage* img) {
        if (!img) return false;
        CGImageRef cg = [img CGImageForProposedRect:nullptr context:nil hints:nil];
        if (!cg) return false;
        constexpr int S = 16;
        uint32_t buf[S * S]{};
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGBitmapInfo bi = static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Little) |
                          static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst);
        CGContextRef ctx = CGBitmapContextCreate(buf, S, S, 8, S * 4, cs, bi);
        CGColorSpaceRelease(cs);
        if (!ctx) return false;
        CGContextDrawImage(ctx, CGRectMake(0, 0, S, S), cg);
        CGContextRelease(ctx);

        int colorful = 0;
        bool hasRed = false, hasGreen = false, hasBlue = false, hasYellow = false;
        for (int i = 0; i < S * S; ++i) {
            uint32_t p = buf[i];
            int a = (p >> 24) & 0xFF;
            if (a < 180) continue;
            int r = (p >> 16) & 0xFF;
            int g = (p >> 8) & 0xFF;
            int b = p & 0xFF;
            int mx = std::max({r, g, b});
            int mn = std::min({r, g, b});
            if (mx - mn > 70) {
                ++colorful;
                if (r > 170 && g < 110 && b < 110) hasRed = true;
                if (g > 150 && r < 120) hasGreen = true;
                if (b > 160 && r < 120) hasBlue = true;
                if (r > 170 && g > 150 && b < 100) hasYellow = true;
            }
        }
        return colorful >= 45 && ((hasRed ? 1 : 0) + (hasGreen ? 1 : 0) + (hasBlue ? 1 : 0) + (hasYellow ? 1 : 0) >= 3);
    }

    void ensureSignatures() {
        if (inited_) return;
        inited_ = true;
        @autoreleasepool {
            auto addNormal = [&](NSCursor* c) { if (c) normalSigs_.push_back(makeFullSig(c)); };
            auto addText   = [&](NSCursor* c) { if (c) textSigs_.push_back(makeFullSig(c)); };
            auto addResize = [&](NSCursor* c, int kind) { if (c) resizeSigs_.push_back({makeFullSig(c), kind}); };

            addNormal([NSCursor arrowCursor]);
            addNormal([NSCursor pointingHandCursor]);
            addNormal([NSCursor openHandCursor]);
            addNormal([NSCursor closedHandCursor]);

            addText([NSCursor IBeamCursor]);
            addText([NSCursor IBeamCursorForVerticalLayout]);

            // Pure macOS 27+ modern resize cursors (zero API_TO_BE_DEPRECATED legacy resize*Cursor calls!)
            addResize([NSCursor columnResizeCursor], 2);
            addResize([NSCursor columnResizeCursorInDirections:NSHorizontalDirectionsLeft], 2);
            addResize([NSCursor columnResizeCursorInDirections:NSHorizontalDirectionsRight], 2);
            addResize([NSCursor rowResizeCursor], 3);
            addResize([NSCursor rowResizeCursorInDirections:NSVerticalDirectionsUp], 3);
            addResize([NSCursor rowResizeCursorInDirections:NSVerticalDirectionsDown], 3);

            addResize([NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionTopLeft
                                                 inDirections:NSCursorFrameResizeDirectionsAll], 0);
            addResize([NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionBottomRight
                                                 inDirections:NSCursorFrameResizeDirectionsAll], 0);
            addResize([NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionTopRight
                                                 inDirections:NSCursorFrameResizeDirectionsAll], 1);
            addResize([NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionBottomLeft
                                                 inDirections:NSCursorFrameResizeDirectionsAll], 1);
            addResize([NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionLeft
                                                 inDirections:NSCursorFrameResizeDirectionsAll], 2);
            addResize([NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionRight
                                                 inDirections:NSCursorFrameResizeDirectionsAll], 2);
            addResize([NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionTop
                                                 inDirections:NSCursorFrameResizeDirectionsAll], 3);
            addResize([NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionBottom
                                                 inDirections:NSCursorFrameResizeDirectionsAll], 3);
        }
    }

    bool inited_ = false;
    int lastSeed_ = -999999;
    SystemCursorState lastState_{};
    std::vector<Sig> normalSigs_;
    std::vector<Sig> textSigs_;
    std::vector<ResizeSig> resizeSigs_;
};

// Pure CPU cached cursor bank + micro kCGCursorWindowLevel overlay panel.
// Hides the native macOS cursor globally (via SetsCursorInBackground + CGDisplayHideCursor)
// and draws our crisp 2D elastic green Catnip Wand, Red Laser Dot, or centered sticker resize arrows
// with 0 MiB VRAM and automatic OS cursor restoration even if the process terminates abruptly.
class MacCursorManager {
public:
    static constexpr double LOGICAL_CANVAS = 36.0; // 32 logical units + 2pt safety margin on each side
    static constexpr double PAD_OFFSET     = 2.0;

    ~MacCursorManager() { shutdown(); }

    void init(bool excludeCapture) {
        bgControlOk_ = CgsBridge::get().enableBackgroundCursorControl();
        NSScreen* scr = [NSScreen mainScreen];
        CGColorSpaceRef screenCs = (scr && scr.colorSpace) ? scr.colorSpace.CGColorSpace : nullptr;
        colorSpace_ = screenCs ? CGColorSpaceRetain(screenCs) : CGColorSpaceCreateDeviceRGB();
        excludeCapture_ = excludeCapture;
        overlay_.create(CGWindowLevelForKey(kCGCursorWindowLevelKey));
        overlay_.setExcludeFromCapture(excludeCapture);
        classifier_.prewarm();
    }

    // Pre-rasterizes cursor bank upfront (~3-4ms once, <0.5MB) so rapid mouse whips NEVER stall the main thread.
    void prewarm(cat::CursorStyle style, double backingScale) {
        if (style == cat::CursorStyle::SystemNative || !colorSpace_) return;
        double scale = (backingScale >= 1.5) ? 2.0 : 1.0;
        if (std::fabs(scale - cachedScale_) > 0.01) {
            cleanupCache();
            cachedScale_ = scale;
        }
        if (style == cat::CursorStyle::LaserDot) {
            if (!laserImg_) {
                laserImg_ = rasterizeCursor(scale, [&](cat::Canvas2D& c, double sc) {
                    cat::LaserCursor::drawLaserDot(c, PAD_OFFSET * sc, PAD_OFFSET * sc, sc);
                });
            }
        } else if (style == cat::CursorStyle::Dot) {
            if (!dotImg_) {
                dotImg_ = rasterizeCursor(scale, [&](cat::Canvas2D& c, double sc) {
                    cat::LaserCursor::drawDot(c, PAD_OFFSET * sc, PAD_OFFSET * sc, sc);
                });
            }
        } else {
            for (int qy = -cat::LaserCursor::QY_HALF; qy <= cat::LaserCursor::QY_HALF; ++qy) {
                for (int qx = -cat::LaserCursor::QX_HALF; qx <= cat::LaserCursor::QX_HALF; ++qx) {
                    int idx = (qy + cat::LaserCursor::QY_HALF) * cat::LaserCursor::QX_CNT + (qx + cat::LaserCursor::QX_HALF);
                    if (!wandBank_[idx]) {
                        double bx = static_cast<double>(qx) / cat::LaserCursor::QX_HALF;
                        double by = static_cast<double>(qy) / cat::LaserCursor::QY_HALF;
                        wandBank_[idx] = rasterizeCursor(scale, [&](cat::Canvas2D& c, double sc) {
                            cat::LaserCursor::drawCatnipWand(c, PAD_OFFSET * sc, PAD_OFFSET * sc, sc, bx, by);
                        });
                    }
                }
            }
        }
    }

    void shutdown() {
        restoreSystemCursor();
        overlay_.destroy();
        cleanupCache();
        if (colorSpace_) {
            CGColorSpaceRelease(colorSpace_);
            colorSpace_ = nullptr;
        }
    }

    void setExcludeFromCapture(bool exclude) {
        excludeCapture_ = exclude;
        overlay_.setExcludeFromCapture(exclude);
    }

    // Re-match cursor rasterization & overlay color space when moving onto a monitor with a different profile.
    void syncDisplayColorSpace(CGDirectDisplayID targetDisplayId = kCGNullDirectDisplay) {
        overlay_.syncDisplayColorSpace(targetDisplayId);
        CGColorSpaceRef target = MacLayeredSprite::copyDisplayColorSpace(overlay_.panel(), targetDisplayId);
        if (!target) return;
        if (colorSpace_ && CFEqual(colorSpace_, target)) {
            CGColorSpaceRelease(target);
            return;
        }
        if (colorSpace_) CGColorSpaceRelease(colorSpace_);
        colorSpace_ = target;
        cleanupCache();
    }

    void setMenuSuspended(bool suspended) {
        menuSuspended_ = suspended;
        if (suspended) {
            restoreSystemCursor();
            overlay_.hide(false);
        }
    }

    // Re-sync cursor visibility and topmost overlay after Space transitions, app activation, or screen wake.
    void onEnvironmentChanged(double nowMs = 0.0) {
        if (systemCursorHidden_) {
            rehideBalanced(nowMs);
            clickWatchUntilMs_ = std::max(clickWatchUntilMs_, nowMs + 600.0);
        }
        overlay_.ensureTopmost();
        classifier_.invalidate();
    }

    // Arm fast post-click visibility monitoring: on macOS (especially Apple Silicon),
    // WindowServer may forcibly unhide a background-hidden cursor after repeated mouse clicks.
    void onMouseClick(double nowMs) {
        if (!systemCursorHidden_ || menuSuspended_) return;
        clickWatchUntilMs_ = std::max(clickWatchUntilMs_, nowMs + 500.0);
        if ((nowMs - lastHideCallMs_) >= 20.0 && CgsBridge::get().isCursorVisible()) {
            rehideBalanced(nowMs);
            overlay_.ensureTopmost();
        }
    }

    bool isClickWatchActive(double nowMs) const {
        return systemCursorHidden_ && !menuSuspended_ && (nowMs < clickWatchUntilMs_);
    }

    void ensureTopmost() {
        overlay_.ensureTopmost();
    }

    SystemCursorState classifySystemCursor() {
        return classifier_.classify();
    }

    void restoreSystemCursor() {
        clickWatchUntilMs_ = 0.0;
        if (systemCursorHidden_) {
            CGDisplayShowCursor(kCGNullDirectDisplay);
            systemCursorHidden_ = false;
        }
        overlay_.hide(false);
    }

    static void forceRestoreGlobal() {
        CgsBridge::get().enableBackgroundCursorControl();
        for (int i = 0; i < 4; ++i) CGDisplayShowCursor(kCGNullDirectDisplay);
    }

    bool bgControlSupported() const { return bgControlOk_; }

    void update(bool hiddenForYarn, cat::CursorStyle style, int qx, int qy, int resizeKind,
                double cgX, double cgY, double backingScale, double nowMs, uint8_t overlayAlpha = 255) {
        if (menuSuspended_ || style == cat::CursorStyle::SystemNative) {
            restoreSystemCursor();
            return;
        }

        // If background cursor hide isn't supported by the OS, avoid double cursors by staying native
        if (!bgControlOk_) {
            overlay_.hide(false);
            return;
        }

        // Ensure native OS cursor stays hidden, AND self-heal immediately if WindowServer
        // automatically unhid the hardware cursor (e.g. after repeated left clicks or app switch).
        if (!systemCursorHidden_) {
            CgsBridge::get().enableBackgroundCursorControl();
            CGDisplayHideCursor(kCGNullDirectDisplay);
            systemCursorHidden_ = true;
            lastHideCallMs_ = nowMs;
        } else {
            double checkCooldown = (nowMs < clickWatchUntilMs_) ? 24.0 : 60.0;
            if ((nowMs - lastHideCallMs_) >= checkCooldown && CgsBridge::get().isCursorVisible()) {
                rehideBalanced(nowMs);
                overlay_.ensureTopmost();
            }
        }

        // During yarn drag (and not resizing a window), or while hidden for IME typing, hide our overlay cleanly
        if ((hiddenForYarn && resizeKind < 0) || overlayAlpha == 0) {
            overlay_.hide(false);
            return;
        }

        double scale = (backingScale >= 1.5) ? 2.0 : 1.0;
        if (std::fabs(scale - cachedScale_) > 0.01) {
            cleanupCache();
            cachedScale_ = scale;
        }

        CGImageRef img = nullptr;
        double hotX = 16.0 + PAD_OFFSET;
        double hotY = 16.0 + PAD_OFFSET;

        if (resizeKind >= 0 && resizeKind <= 4) {
            int theme = (style == cat::CursorStyle::LaserDot) ? 1 : 0;
            if (!resizeBank_[theme][resizeKind]) {
                resizeBank_[theme][resizeKind] = rasterizeCursor(scale, [&](cat::Canvas2D& c, double sc) {
                    cat::LaserCursor::drawResizeArrow(c, PAD_OFFSET * sc, PAD_OFFSET * sc, sc, resizeKind, theme == 1);
                });
            }
            img = resizeBank_[theme][resizeKind];
        } else if (style == cat::CursorStyle::LaserDot) {
            if (!laserImg_) {
                laserImg_ = rasterizeCursor(scale, [&](cat::Canvas2D& c, double sc) {
                    cat::LaserCursor::drawLaserDot(c, PAD_OFFSET * sc, PAD_OFFSET * sc, sc);
                });
            }
            img = laserImg_;
        } else if (style == cat::CursorStyle::Dot) {
            if (!dotImg_) {
                dotImg_ = rasterizeCursor(scale, [&](cat::Canvas2D& c, double sc) {
                    cat::LaserCursor::drawDot(c, PAD_OFFSET * sc, PAD_OFFSET * sc, sc);
                });
            }
            img = dotImg_;
        } else {
            if (style == cat::CursorStyle::CatnipWandStatic) {
                qx = 0;
                qy = 0;
            }
            qx = std::clamp(qx, -cat::LaserCursor::QX_HALF, cat::LaserCursor::QX_HALF);
            qy = std::clamp(qy, -cat::LaserCursor::QY_HALF, cat::LaserCursor::QY_HALF);
            int idx = (qy + cat::LaserCursor::QY_HALF) * cat::LaserCursor::QX_CNT + (qx + cat::LaserCursor::QX_HALF);
            if (!wandBank_[idx]) {
                double bx = static_cast<double>(qx) / cat::LaserCursor::QX_HALF;
                double by = static_cast<double>(qy) / cat::LaserCursor::QY_HALF;
                wandBank_[idx] = rasterizeCursor(scale, [&](cat::Canvas2D& c, double sc) {
                    cat::LaserCursor::drawCatnipWand(c, PAD_OFFSET * sc, PAD_OFFSET * sc, sc, bx, by);
                });
            }
            img = wandBank_[idx];
            hotX = cat::LaserCursor::HOT_X + PAD_OFFSET;
            hotY = cat::LaserCursor::HOT_Y + PAD_OFFSET;
        }

        if (!img) return;
        // Align exact click hotspot onto (cgX, cgY)
        overlay_.presentCachedImage(img, cgX - hotX, cgY - hotY, LOGICAL_CANVAS, LOGICAL_CANVAS, scale, overlayAlpha);
    }

    void cleanupCache() {
        if (laserImg_) { CGImageRelease(laserImg_); laserImg_ = nullptr; }
        if (dotImg_)   { CGImageRelease(dotImg_);   dotImg_   = nullptr; }
        for (auto& h : wandBank_) {
            if (h) { CGImageRelease(h); h = nullptr; }
        }
        for (auto& row : resizeBank_) {
            for (auto& h : row) {
                if (h) { CGImageRelease(h); h = nullptr; }
            }
        }
        cachedScale_ = 0.0;
    }

private:
    template <typename DrawFn>
    CGImageRef rasterizeCursor(double scale, DrawFn&& fn) {
        int phys = static_cast<int>(std::lround(LOGICAL_CANVAS * scale));
        CGBitmapInfo bi = static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Little) |
                          static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst);
        CGContextRef ctx = CGBitmapContextCreate(nullptr, phys, phys, 8, phys * 4, colorSpace_, bi);
        if (!ctx) return nullptr;
        auto* px = static_cast<uint32_t*>(CGBitmapContextGetData(ctx));
        if (!px) {
            CGContextRelease(ctx);
            return nullptr;
        }
        std::memset(px, 0, static_cast<size_t>(phys) * phys * 4);
        cat::Canvas2D c;
        c.resize(phys, phys, px);
        fn(c, scale);

        CGImageRef img = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        return img;
    }

    // Re-hide without EVER accumulating hide reference count: Show clamps safely at 0,
    // then Hide cleanly sets our connection's hide count back to 1.
    void rehideBalanced(double nowMs) {
        CgsBridge::get().enableBackgroundCursorControl();
        CGDisplayShowCursor(kCGNullDirectDisplay);
        CGDisplayHideCursor(kCGNullDirectDisplay);
        lastHideCallMs_ = nowMs;
    }

    MacLayeredSprite overlay_;
    SystemCursorClassifier classifier_;
    CGColorSpaceRef colorSpace_ = nullptr;
    bool bgControlOk_ = false;
    bool systemCursorHidden_ = false;
    bool menuSuspended_ = false;
    bool excludeCapture_ = false;
    double cachedScale_ = 0.0;
    double lastHideCallMs_ = -1e9;
    double clickWatchUntilMs_ = 0.0;

    CGImageRef laserImg_ = nullptr;
    CGImageRef dotImg_ = nullptr;
    std::array<CGImageRef, cat::LaserCursor::QX_CNT * cat::LaserCursor::QY_CNT> wandBank_{};
    std::array<std::array<CGImageRef, 5>, 2> resizeBank_{};
};

} // namespace catmac
