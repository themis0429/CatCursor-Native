#pragma once

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>

#include "../src/canvas2d.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <vector>

namespace catmac {

// Cached primary display height in AppKit points (avoids allocating [NSScreen screens] 4-8x per 120Hz frame).
inline double& cachedPrimaryScreenHeight() {
    static double h = 0.0;
    return h;
}

inline double refreshPrimaryScreenHeight() {
    NSArray<NSScreen*>* screens = [NSScreen screens];
    if (!screens || screens.count == 0) {
        cachedPrimaryScreenHeight() = 1080.0;
        return 1080.0;
    }
    for (NSScreen* s in screens) {
        if (std::fabs(s.frame.origin.x) < 0.5 && std::fabs(s.frame.origin.y) < 0.5) {
            double h = static_cast<double>(s.frame.size.height);
            cachedPrimaryScreenHeight() = h;
            return h;
        }
    }
    double h = static_cast<double>(screens[0].frame.size.height);
    cachedPrimaryScreenHeight() = h;
    return h;
}

inline double primaryScreenHeight() {
    double h = cachedPrimaryScreenHeight();
    return (h > 0.0) ? h : refreshPrimaryScreenHeight();
}

inline NSRect cgToAppKitRect(double cgX, double cgY, double dipW, double dipH) {
    double ph = primaryScreenHeight();
    return NSMakeRect(cgX, ph - (cgY + dipH), dipW, dipH);
}

// Pure CPU software-rendered transparent click-through floating NSPanel.
// Zero Metal / OpenGL / WebKit context created in this process (0 MiB VRAM).
class MacLayeredSprite {
public:
    ~MacLayeredSprite() { destroy(); }

    bool create(NSInteger windowLevel) {
        if (panel_) return true;
        level_ = windowLevel;

        NSPanel* panel = [[NSPanel alloc]
            initWithContentRect:NSMakeRect(0, 0, 64, 64)
                      styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                        backing:NSBackingStoreBuffered
                          defer:NO];
        if (!panel) return false;

        panel.opaque = NO;
        panel.backgroundColor = [NSColor clearColor];
        panel.hasShadow = NO;
        panel.ignoresMouseEvents = YES;
        panel.hidesOnDeactivate = NO;
        panel.floatingPanel = YES;
        panel.worksWhenModal = YES;
        panel.releasedWhenClosed = NO;
        panel.level = windowLevel;
        panel.collectionBehavior = (NSWindowCollectionBehaviorCanJoinAllSpaces |
                                    NSWindowCollectionBehaviorStationary |
                                    NSWindowCollectionBehaviorFullScreenAuxiliary |
                                    NSWindowCollectionBehaviorIgnoresCycle);
        panel.sharingType = excludeCapture_ ? NSWindowSharingNone : NSWindowSharingReadOnly;

        NSView* view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 64, 64)];
        view.wantsLayer = YES;
        CALayer* layer = view.layer;
        layer.opaque = NO;
        layer.backgroundColor = nullptr;
        layer.contentsGravity = kCAGravityResize;
        layer.magnificationFilter = kCAFilterLinear;
        layer.minificationFilter = kCAFilterLinear;
        layer.actions = @{
            @"contents": [NSNull null],
            @"bounds":   [NSNull null],
            @"position": [NSNull null],
            @"opacity":  [NSNull null],
        };

        panel.contentView = view;
        panel_ = panel;
        layer_ = layer;
        colorSpace_ = copyDisplayColorSpace(panel);
        visible_ = false;
        lastAlpha_ = 255;
        return true;
    }

    // Re-match the target display's native color space when moving to a monitor with a different profile.
    void syncDisplayColorSpace(CGDirectDisplayID targetDisplayId = kCGNullDirectDisplay) {
        CGColorSpaceRef target = copyDisplayColorSpace(panel_, targetDisplayId);
        if (!target) return;
        if (colorSpace_ && CFEqual(colorSpace_, target)) {
            CGColorSpaceRelease(target);
            return;
        }
        int prevW = w_, prevH = h_;
        bool hadSurface = (bitmapCtx_ != nullptr);
        releaseSurface();
        if (colorSpace_) CGColorSpaceRelease(colorSpace_);
        colorSpace_ = target;
        if (hadSurface && prevW > 0 && prevH > 0) {
            ensureSize(prevW, prevH);
        }
    }

    void ensureSize(int physW, int physH) {
        if (physW == w_ && physH == h_ && bitmapCtx_) return;
        releaseSurface();
        w_ = std::max(1, physW);
        h_ = std::max(1, physH);

        // Let CoreGraphics allocate and own the SIMD-aligned CPU pixel buffer so
        // CGBitmapContextCreateImage copy-on-write snapshots never dangle on resize/release.
        // Canvas2D stores premultiplied BGRA32 ((a<<24)|(r<<16)|(g<<8)|b); on little-endian
        // macOS (x86_64 & arm64) memory layout is [B,G,R,A], matching ByteOrder32Little|PremulFirst.
        CGBitmapInfo info = static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Little) |
                            static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst);
        bitmapCtx_ = CGBitmapContextCreate(
            nullptr,
            static_cast<size_t>(w_),
            static_cast<size_t>(h_),
            8,
            static_cast<size_t>(w_) * 4,
            colorSpace_,
            info);
        pixels_ = bitmapCtx_ ? static_cast<uint32_t*>(CGBitmapContextGetData(bitmapCtx_)) : nullptr;
        if (pixels_) {
            std::memset(pixels_, 0, static_cast<size_t>(w_) * h_ * 4);
            canvas_.resize(w_, h_, pixels_);
        } else {
            w_ = h_ = 0;
            canvas_.resize(0, 0, nullptr);
        }
    }

    void releaseSurface() {
        if (layer_) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            layer_.contents = nil;
            [CATransaction commit];
        }
        if (bitmapCtx_) {
            CGContextRelease(bitmapCtx_);
            bitmapCtx_ = nullptr;
        }
        canvas_.resize(0, 0, nullptr);
        pixels_ = nullptr;
        w_ = h_ = 0;
        lastPresentedImg_ = nullptr;
    }

    void destroy() {
        releaseSurface();
        if (panel_) {
            [panel_ orderOut:nil];
            [panel_ close];
            panel_ = nil;
            layer_ = nil;
        }
        if (colorSpace_) {
            CGColorSpaceRelease(colorSpace_);
            colorSpace_ = nullptr;
        }
        visible_ = false;
    }

    void show() {
        if (panel_ && !visible_) {
            [panel_ orderFrontRegardless];
            visible_ = true;
        }
    }

    void hide(bool freeBuffers = false) {
        if (panel_ && visible_) {
            [panel_ orderOut:nil];
            visible_ = false;
        }
        if (freeBuffers) {
            releaseSurface();
        }
    }

    void setExcludeFromCapture(bool exclude) {
        excludeCapture_ = exclude;
        if (panel_) {
            panel_.sharingType = exclude ? NSWindowSharingNone : NSWindowSharingReadOnly;
        }
    }

    void setLevel(NSInteger windowLevel) {
        if (level_ == windowLevel) return;
        level_ = windowLevel;
        if (panel_) panel_.level = windowLevel;
    }

    NSInteger level() const { return level_; }

    void placeBehindWindowNumber(NSInteger otherWindowNumber) {
        if (panel_ && visible_ && otherWindowNumber > 0) {
            [panel_ orderWindow:NSWindowBelow relativeTo:otherWindowNumber];
        }
    }

    void ensureTopmost() {
        if (panel_ && visible_) {
            panel_.level = level_;
            [panel_ orderFrontRegardless];
        }
    }

    void placeBehind(MacLayeredSprite& front) {
        if (panel_ && front.panel_ && visible_ && front.visible_) {
            [panel_ orderWindow:NSWindowBelow relativeTo:front.panel_.windowNumber];
        }
    }

    // Zero-allocation, zero-WindowServer-fence hardware opacity update via CALayer.opacity.
    // Avoids NSWindow.alphaValue which triggers _NSCGSTransactionGetEntanglingHandle_ / _CASCreateFencePort IPC!
    void setAlpha(uint8_t alpha) {
        if (!layer_ || !visible_ || alpha == lastAlpha_) return;
        layer_.opacity = static_cast<float>(alpha) / 255.0f;
        lastAlpha_ = alpha;
    }

    // Present Canvas2D's rendered CPU buffer onto the floating panel.
    bool present(double cgX, double cgY, double dipW, double dipH, double backingScale, uint8_t alpha = 255) {
        if (!panel_ || !layer_ || !bitmapCtx_ || w_ <= 0 || h_ <= 0) return false;
        lastPresentedImg_ = nullptr;
        CGImageRef img = CGBitmapContextCreateImage(bitmapCtx_);
        if (!img) return false;
        bool ok = presentImageInternal(img, cgX, cgY, dipW, dipH, backingScale, alpha, true);
        CGImageRelease(img);
        return ok;
    }

    void clearPresentedCache() { lastPresentedImg_ = nullptr; }

    // Present a pre-cached CGImageRef directly (zero per-frame rasterization; used for cursor bank).
    bool presentCachedImage(CGImageRef img, double cgX, double cgY, double dipW, double dipH,
                            double backingScale, uint8_t alpha = 255) {
        if (!panel_ || !layer_ || !img) return false;
        bool imgChanged = (img != lastPresentedImg_);
        lastPresentedImg_ = img;
        return presentImageInternal(img, cgX, cgY, dipW, dipH, backingScale, alpha, imgChanged);
    }

    cat::Canvas2D& canvas() { return canvas_; }
    const cat::Canvas2D& canvas() const { return canvas_; }
    const uint32_t* pixels() const { return pixels_; }
    int width() const { return w_; }
    int height() const { return h_; }
    bool visible() const { return visible_; }
    NSPanel* panel() const { return panel_; }

    static CGColorSpaceRef copyDisplayColorSpace(NSPanel* panel, CGDirectDisplayID targetDisplayId = kCGNullDirectDisplay) {
        // Match the target display's native color space so QuartzCore's CARequiresColorMatching
        // returns false and skips per-frame CPU vImage sRGB->Display P3 conversion.
        NSScreen* scr = nil;
        if (targetDisplayId != kCGNullDirectDisplay) {
            for (NSScreen* cand in [NSScreen screens]) {
                NSNumber* num = cand.deviceDescription[@"NSScreenNumber"];
                if (num && static_cast<CGDirectDisplayID>(num.unsignedIntValue) == targetDisplayId) {
                    scr = cand;
                    break;
                }
            }
            if (!scr) {
                CGColorSpaceRef cgCs = CGDisplayCopyColorSpace(targetDisplayId);
                if (cgCs) return cgCs;
            }
        }
        if (!scr) scr = (panel && panel.screen) ? panel.screen : [NSScreen mainScreen];
        CGColorSpaceRef cs = (scr && scr.colorSpace) ? scr.colorSpace.CGColorSpace : nullptr;
        if (cs) return CGColorSpaceRetain(cs);
        return CGColorSpaceCreateDeviceRGB();
    }

private:

    bool presentImageInternal(CGImageRef img, double cgX, double cgY, double dipW, double dipH,
                              double backingScale, uint8_t alpha, bool updateContents) {
        NSRect targetFrame = cgToAppKitRect(cgX, cgY, dipW, dipH);
        bool posChanged = (!hasFrame_ ||
                           std::fabs(targetFrame.origin.x - lastFrame_.origin.x) > 0.01 ||
                           std::fabs(targetFrame.origin.y - lastFrame_.origin.y) > 0.01);
        bool sizeChanged = (!hasFrame_ ||
                            std::fabs(targetFrame.size.width - lastFrame_.size.width) > 0.01 ||
                            std::fabs(targetFrame.size.height - lastFrame_.size.height) > 0.01);

        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (backingScale > 0.0 && std::fabs(layer_.contentsScale - backingScale) > 0.01) {
            layer_.contentsScale = backingScale;
        }
        if (updateContents) {
            layer_.contents = (__bridge id)img;
        }
        if (sizeChanged) {
            [panel_ setFrame:targetFrame display:NO];
            lastFrame_ = targetFrame;
            hasFrame_ = true;
        } else if (posChanged) {
            [panel_ setFrameOrigin:targetFrame.origin];
            lastFrame_.origin = targetFrame.origin;
        }
        if (alpha != lastAlpha_) {
            layer_.opacity = static_cast<float>(alpha) / 255.0f;
            lastAlpha_ = alpha;
        }
        if (!visible_) {
            [panel_ orderFrontRegardless];
            visible_ = true;
        }
        [CATransaction commit];
        return true;
    }

    NSPanel* panel_ = nil;
    CALayer* layer_ = nil;
    CGColorSpaceRef colorSpace_ = nullptr;
    CGContextRef bitmapCtx_ = nullptr;
    uint32_t* pixels_ = nullptr;
    cat::Canvas2D canvas_;
    NSInteger level_ = kCGStatusWindowLevel + 1;
    int w_ = 0, h_ = 0;
    bool visible_ = false;
    bool excludeCapture_ = false;
    bool hasFrame_ = false;
    NSRect lastFrame_{};
    uint8_t lastAlpha_ = 255;
    CGImageRef lastPresentedImg_ = nullptr;
};

} // namespace catmac
