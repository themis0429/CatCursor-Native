#pragma once

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h>

#include "../src/canvas2d.h"
#include "../src/cat_rig.h"
#include "mac_glb_engine.h"
#include "mac_sprite.h"
#include "mac_system.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

namespace catmac {

// Dual-layer hybrid transparent click-through floating NSPanel powered by pure Metal SDF:
//   Sublayer 0 (lazy): backFxLayer_  (Canvas2D, hidden unless purr/rear stars/rear impacts active)
//   Sublayer 1 (core): metalLayer_   (CAMetalLayer, analytical 3D SDF + 4x adaptive SSAA, zero per-frame makeBuffer)
//   Sublayer 2 (lazy): frontFxLayer_ (Canvas2D, hidden unless MEOW!/Zzz/hearts/front stars/clipNote active)
// Mirrors MacLayeredSprite's exact window behavior (NSWindowSharingNone, dynamic setLevel,
// placeBehindWindowNumber, rootLayer.opacity zero-fence fade, native display colorspace).
class MacMetalSprite {
public:
    ~MacMetalSprite() { destroy(); }

    bool create(NSInteger windowLevel) {
        if (panel_ && ready()) return true;
        level_ = windowLevel;

        if (!initMetalPipeline()) {
            return false;
        }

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

        NSDictionary* noActions = @{
            @"contents":      [NSNull null],
            @"bounds":        [NSNull null],
            @"position":      [NSNull null],
            @"opacity":       [NSNull null],
            @"hidden":        [NSNull null],
            @"sublayers":     [NSNull null],
            @"contentsScale": [NSNull null],
            @"drawableSize":  [NSNull null],
        };

        NSView* view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 64, 64)];
        view.wantsLayer = YES;
        CALayer* rootLayer = view.layer;
        rootLayer.opaque = NO;
        rootLayer.backgroundColor = nullptr;
        rootLayer.actions = noActions;

        colorSpace_ = MacLayeredSprite::copyDisplayColorSpace(panel);

        // Sublayer 0: lazy 2D back FX layer (hidden & empty when inactive -> 0 overhead)
        CALayer* backFx = [CALayer layer];
        backFx.opaque = NO;
        backFx.backgroundColor = nullptr;
        backFx.contentsGravity = kCAGravityResize;
        backFx.magnificationFilter = kCAFilterLinear;
        backFx.minificationFilter = kCAFilterLinear;
        backFx.actions = noActions;
        backFx.frame = rootLayer.bounds;
        backFx.hidden = YES;

        // Sublayer 1: core CAMetalLayer (transparent, framebufferOnly, external CADisplayLink pacing,
        // presentsWithTransaction = YES locks panel setFrameOrigin: + Metal pixels atomically onto the
        // exact same VSync, eliminating 1-frame position/texture judder during high-speed sprinting!)
        CAMetalLayer* metalLayer = [CAMetalLayer layer];
        metalLayer.device = device_;
        metalLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        metalLayer.opaque = NO;
        metalLayer.backgroundColor = nullptr;
        metalLayer.framebufferOnly = YES;
        metalLayer.displaySyncEnabled = NO;
        metalLayer.presentsWithTransaction = presentsWithTransaction_ ? YES : NO;
        metalLayer.maximumDrawableCount = 3;
        metalLayer.colorspace = colorSpace_;
        metalLayer.actions = noActions;
        metalLayer.frame = rootLayer.bounds;

        // Sublayer 2: lazy 2D front FX + clipNote layer (hidden & empty when inactive -> 0 overhead)
        CALayer* frontFx = [CALayer layer];
        frontFx.opaque = NO;
        frontFx.backgroundColor = nullptr;
        frontFx.contentsGravity = kCAGravityResize;
        frontFx.magnificationFilter = kCAFilterLinear;
        frontFx.minificationFilter = kCAFilterLinear;
        frontFx.actions = noActions;
        frontFx.frame = rootLayer.bounds;
        frontFx.hidden = YES;

        [rootLayer addSublayer:backFx];
        [rootLayer addSublayer:metalLayer];
        [rootLayer addSublayer:frontFx];

        panel.contentView = view;
        panel_ = panel;
        rootLayer_ = rootLayer;
        backFxLayer_ = backFx;
        metalLayer_ = metalLayer;
        frontFxLayer_ = frontFx;
        visible_ = false;
        hasFrame_ = false;
        lastAlpha_ = 255;
        backFxShown_ = false;
        frontFxShown_ = false;
        lastBackingScale_ = 0.0;
        lastDrawableW_ = 0;
        lastDrawableH_ = 0;
        return true;
    }

    // Compiles ONLY the active coat's specialized AGX pipeline upfront (saves ~5MB vs 4 coats, 0ms frame-0 hitch!)
    bool prewarmCoat(uint32_t coat) {
        return pipelineForCoat(coat) != nil;
    }

    // Initializes only the Metal device/pipeline (for headless offscreen sample export / self-test).
    bool initOffscreenOnly() {
        return initMetalPipeline();
    }

    void syncDisplayColorSpace(CGDirectDisplayID targetDisplayId = kCGNullDirectDisplay) {
        CGColorSpaceRef target = MacLayeredSprite::copyDisplayColorSpace(panel_, targetDisplayId);
        if (!target) return;
        if (colorSpace_ && CFEqual(colorSpace_, target)) {
            CGColorSpaceRelease(target);
            return;
        }
        releaseFxSurfaces();
        if (colorSpace_) CGColorSpaceRelease(colorSpace_);
        colorSpace_ = target;
        if (metalLayer_) {
            metalLayer_.colorspace = colorSpace_;
        }
    }

    void ensureSize(int physW, int physH) {
        w_ = std::max(1, physW);
        h_ = std::max(1, physH);
        if (backCtx_ && (backW_ != w_ || backH_ != h_)) releaseBackFxSurface();
        if (frontCtx_ && (frontW_ != w_ || frontH_ != h_)) releaseFrontFxSurface();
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
            releaseFxSurfaces();
            offscreenTex_ = nil;
            offscreenW_ = offscreenH_ = 0;
            benchTex_ = nil;
            benchW_ = benchH_ = 0;
        }
    }

    void destroy() {
        releaseFxSurfaces();
        offscreenTex_ = nil;
        offscreenW_ = offscreenH_ = 0;
        benchTex_ = nil;
        benchW_ = benchH_ = 0;
        if (panel_) {
            [panel_ orderOut:nil];
            [panel_ close];
            panel_ = nil;
            rootLayer_ = nil;
            backFxLayer_ = nil;
            metalLayer_ = nil;
            frontFxLayer_ = nil;
        }
        if (colorSpace_) {
            CGColorSpaceRelease(colorSpace_);
            colorSpace_ = nullptr;
        }
        for (int i = 0; i < 4; ++i) pipelines_[i] = nil;
        rpd_ = nil;
        vsFunc_ = nil;
        library_ = nil;
        cmdQueue_ = nil;
        device_ = nil;
        visible_ = false;
        hasFrame_ = false;
        backFxShown_ = false;
        frontFxShown_ = false;
        lastBackingScale_ = 0.0;
        lastDrawableW_ = 0;
        lastDrawableH_ = 0;
        w_ = h_ = 0;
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

    // Zero-allocation, zero-WindowServer-fence hardware opacity via rootLayer.opacity.
    void setAlpha(uint8_t alpha) {
        if (!rootLayer_ || !visible_ || alpha == lastAlpha_) return;
        rootLayer_.opacity = static_cast<float>(alpha) / 255.0f;
        lastAlpha_ = alpha;
    }

    struct FrameTiming {
        double originMs = 0.0;
        double nextDrawableMs = 0.0;
        double encodeMs = 0.0;
        double waitSchedMs = 0.0;
        double presentMs = 0.0;
        double fxMs = 0.0;
    };

    void setPresentsWithTransaction(bool sync) {
        presentsWithTransaction_ = sync;
        if (metalLayer_) {
            metalLayer_.presentsWithTransaction = sync ? YES : NO;
        }
    }

    bool presentsWithTransaction() const { return presentsWithTransaction_; }

    // Renders the 3D SDF cat into CAMetalLayer and lazily composites 2D FX / clipNote overlays.
    bool renderAndPresent(const cat::CatMetalScene& scene,
                          const cat::CatPose& pose,
                          const cat::CatRig::SolvedRig& solved,
                          const cat::CatRig::DrawOpts& opts,
                          const cat::CatRig& rig,
                          cat::RasterScratch* sharedScratch,
                          double idealX, double idealY,
                          double cgX, double cgY,
                          double dipW, double dipH,
                          double backingScale,
                          uint8_t alpha = 255,
                          FrameTiming* timing = nullptr) {
        if (!panel_ || !rootLayer_ || !metalLayer_ || !ready()) return false;
        id<MTLRenderPipelineState> pso = pipelineForCoat(scene.flags[0]);
        if (!pso) return false;

        int physW = std::max(1, static_cast<int>(std::lround(dipW * backingScale)));
        int physH = std::max(1, static_cast<int>(std::lround(dipH * backingScale)));
        ensureSize(physW, physH);

        NSRect targetFrame = cgToAppKitRect(cgX, cgY, dipW, dipH);
        bool posChanged = (!hasFrame_ ||
                           std::fabs(targetFrame.origin.x - lastFrame_.origin.x) > 0.01 ||
                           std::fabs(targetFrame.origin.y - lastFrame_.origin.y) > 0.01);
        bool sizeChanged = (!hasFrame_ ||
                            std::fabs(targetFrame.size.width - lastFrame_.size.width) > 0.01 ||
                            std::fabs(targetFrame.size.height - lastFrame_.size.height) > 0.01);

        [CATransaction begin];
        [CATransaction setDisableActions:YES];

        double t0 = timing ? nowMs() : 0.0;
        if (sizeChanged) {
            [panel_ setFrame:targetFrame display:NO];
            CGRect bounds = CGRectMake(0, 0, targetFrame.size.width, targetFrame.size.height);
            backFxLayer_.frame = bounds;
            metalLayer_.frame = bounds;
            frontFxLayer_.frame = bounds;
            lastFrame_ = targetFrame;
            hasFrame_ = true;
        } else if (posChanged) {
            [panel_ setFrameOrigin:targetFrame.origin];
            lastFrame_.origin = targetFrame.origin;
        }
        if (timing) timing->originMs = nowMs() - t0;

        if (backingScale > 0.0 && std::fabs(lastBackingScale_ - backingScale) > 0.01) {
            metalLayer_.contentsScale = backingScale;
            backFxLayer_.contentsScale = backingScale;
            frontFxLayer_.contentsScale = backingScale;
            lastBackingScale_ = backingScale;
        }
        if (lastDrawableW_ != physW || lastDrawableH_ != physH) {
            metalLayer_.drawableSize = CGSizeMake(static_cast<CGFloat>(physW), static_cast<CGFloat>(physH));
            lastDrawableW_ = physW;
            lastDrawableH_ = physH;
        }

        // 1) Encode & schedule Metal 3D SDF pass (zero per-frame MTLBuffer / RPD alloc!)
        @autoreleasepool {
            double tDraw0 = timing ? nowMs() : 0.0;
            id<CAMetalDrawable> drawable = [metalLayer_ nextDrawable];
            double tDraw1 = timing ? nowMs() : 0.0;
            if (timing) timing->nextDrawableMs = tDraw1 - tDraw0;
            if (drawable) {
                rpd_.colorAttachments[0].texture = drawable.texture;

                id<MTLCommandBuffer> cmd = [cmdQueue_ commandBuffer];
                id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd_];
                [enc setRenderPipelineState:pso];
                [enc setVertexBytes:&scene length:sizeof(scene) atIndex:0];
                [enc setFragmentBytes:&scene length:sizeof(scene) atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [enc endEncoding];
                rpd_.colorAttachments[0].texture = nil;
                double tEnc1 = timing ? nowMs() : 0.0;
                if (timing) timing->encodeMs = tEnc1 - tDraw1;

                if (presentsWithTransaction_) {
                    [cmd commit];
                    [cmd waitUntilScheduled];
                    double tSched1 = timing ? nowMs() : 0.0;
                    if (timing) timing->waitSchedMs = tSched1 - tEnc1;
                    [drawable present];
                    if (timing) timing->presentMs = nowMs() - tSched1;
                } else {
                    [cmd presentDrawable:drawable];
                    [cmd commit];
                    if (timing) timing->presentMs = nowMs() - tEnc1;
                }
            }
        }

        // 2) Lazy back & front 2D FX layers (pure C++ bool fast-path: 0 ObjC/QuartzCore calls when inactive!)
        double tFx0 = timing ? nowMs() : 0.0;
        bool needBack = opts.fx && cat::CatRig::hasBackFx(pose);
        bool needFront = (opts.fx && cat::CatRig::hasFrontFx(pose, opts.clipNoteAlpha)) ||
                         (opts.clipNoteAlpha > 0.01);
        if (needBack || needFront) {
            double fxNow = nowMs();
            bool fastFx = (pose.fx.impactL > 0.01 || pose.fx.impactR > 0.01 || opts.clipNoteToss > 0.01);
            if (needBack) {
                if (!backFxShown_ || posChanged || sizeChanged || fastFx || (fxNow - backFxLastMs_) >= 15.5) {
                    renderFxSublayer(true, pose, solved, opts, rig, sharedScratch,
                                     idealX, idealY, backingScale, physW, physH);
                    backFxShown_ = true;
                    backFxLastMs_ = fxNow;
                }
            } else if (backFxShown_) {
                backFxLayer_.hidden = YES;
                backFxLayer_.contents = nil;
                backFxShown_ = false;
                backFxLastMs_ = 0.0;
            }
            if (needFront) {
                if (!frontFxShown_ || posChanged || sizeChanged || fastFx || (fxNow - frontFxLastMs_) >= 15.5) {
                    renderFxSublayer(false, pose, solved, opts, rig, sharedScratch,
                                     idealX, idealY, backingScale, physW, physH);
                    frontFxShown_ = true;
                    frontFxLastMs_ = fxNow;
                }
            } else if (frontFxShown_) {
                frontFxLayer_.hidden = YES;
                frontFxLayer_.contents = nil;
                frontFxShown_ = false;
                frontFxLastMs_ = 0.0;
            }
        } else {
            if (backFxShown_) {
                backFxLayer_.hidden = YES;
                backFxLayer_.contents = nil;
                backFxShown_ = false;
                backFxLastMs_ = 0.0;
            }
            if (frontFxShown_) {
                frontFxLayer_.hidden = YES;
                frontFxLayer_.contents = nil;
                frontFxShown_ = false;
                frontFxLastMs_ = 0.0;
            }
        }
        if (timing) timing->fxMs = nowMs() - tFx0;

        if (alpha != lastAlpha_) {
            rootLayer_.opacity = static_cast<float>(alpha) / 255.0f;
            lastAlpha_ = alpha;
        }
        if (!visible_) {
            [panel_ orderFrontRegardless];
            visible_ = true;
        }

        [CATransaction commit];
        return true;
    }

    // Offscreen Metal + hybrid 2D FX render into premultiplied BGRA32 buffer (for samples, bench & self-test).
    bool renderOffscreen(const cat::CatMetalScene& scene,
                         const cat::CatPose& pose,
                         const cat::CatRig::SolvedRig& solved,
                         const cat::CatRig::DrawOpts& opts,
                         const cat::CatRig& rig,
                         cat::RasterScratch* sharedScratch,
                         double idealX, double idealY,
                         double backingScale,
                         int physW, int physH,
                         std::vector<uint32_t>& outBgra) {
        if (!ready()) {
            if (!initMetalPipeline()) return false;
        }
        id<MTLRenderPipelineState> pso = pipelineForCoat(scene.flags[0]);
        if (!pso) return false;
        if (!offscreenTex_ || offscreenW_ != physW || offscreenH_ != physH) {
            MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                            width:static_cast<NSUInteger>(physW)
                                                                                           height:static_cast<NSUInteger>(physH)
                                                                                        mipmapped:NO];
            desc.usage = MTLTextureUsageRenderTarget;
            desc.storageMode = MTLStorageModeShared;
            offscreenTex_ = [device_ newTextureWithDescriptor:desc];
            if (!offscreenTex_) return false;
            offscreenW_ = physW;
            offscreenH_ = physH;
        }

        @autoreleasepool {
            rpd_.colorAttachments[0].texture = offscreenTex_;
            id<MTLCommandBuffer> cmd = [cmdQueue_ commandBufferWithUnretainedReferences];
            id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd_];
            [enc setRenderPipelineState:pso];
            [enc setVertexBytes:&scene length:sizeof(scene) atIndex:0];
            [enc setFragmentBytes:&scene length:sizeof(scene) atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
            rpd_.colorAttachments[0].texture = nil;

            [cmd commit];
            [cmd waitUntilCompleted];
        }

        size_t pxCount = static_cast<size_t>(physW) * static_cast<size_t>(physH);
        outBgra.resize(pxCount);
        [offscreenTex_ getBytes:outBgra.data()
                    bytesPerRow:static_cast<NSUInteger>(physW) * 4
                     fromRegion:MTLRegionMake2D(0, 0, static_cast<NSUInteger>(physW), static_cast<NSUInteger>(physH))
                    mipmapLevel:0];

        // Composite lazy back/front 2D FX layers identically to the live hybrid window
        bool needBack = opts.fx && cat::CatRig::hasBackFx(pose);
        bool needFront = (opts.fx && cat::CatRig::hasFrontFx(pose, opts.clipNoteAlpha)) ||
                         (opts.clipNoteAlpha > 0.01);
        if (needBack || needFront) {
            cat::Canvas2D fxCanvas;
            if (sharedScratch) fxCanvas.setScratch(sharedScratch);
            fxCanvas.resize(physW, physH, nullptr);
            auto premulOver = [](uint32_t src, uint32_t dst) -> uint32_t {
                uint32_t sa = (src >> 24) & 0xFFu;
                if (sa == 0u) return dst;
                if (sa == 255u) return src;
                uint32_t inv = 255u - sa;
                uint32_t sr = (src >> 16) & 0xFFu, sg = (src >> 8) & 0xFFu, sb = src & 0xFFu;
                uint32_t da = (dst >> 24) & 0xFFu, dr = (dst >> 16) & 0xFFu, dg = (dst >> 8) & 0xFFu, db = dst & 0xFFu;
                uint32_t oa = std::min(255u, sa + (da * inv + 127u) / 255u);
                uint32_t or_ = std::min(255u, sr + (dr * inv + 127u) / 255u);
                uint32_t og = std::min(255u, sg + (dg * inv + 127u) / 255u);
                uint32_t ob = std::min(255u, sb + (db * inv + 127u) / 255u);
                return (oa << 24) | (or_ << 16) | (og << 8) | ob;
            };
            if (needBack) {
                fxCanvas.resetState();
                fxCanvas.clear();
                fxCanvas.save();
                fxCanvas.scale(backingScale, backingScale);
                fxCanvas.translate(-idealX, -idealY);
                rig.drawOverlayLayer(fxCanvas, pose, solved, opts, true);
                fxCanvas.restore();
                const uint32_t* backPx = fxCanvas.pixels();
                for (size_t i = 0; i < pxCount; ++i) {
                    if ((backPx[i] >> 24) != 0u) {
                        outBgra[i] = premulOver(outBgra[i], backPx[i]); // Metal cat OVER back FX
                    }
                }
            }
            if (needFront) {
                fxCanvas.resetState();
                fxCanvas.clear();
                fxCanvas.save();
                fxCanvas.scale(backingScale, backingScale);
                fxCanvas.translate(-idealX, -idealY);
                rig.drawOverlayLayer(fxCanvas, pose, solved, opts, false);
                fxCanvas.restore();
                const uint32_t* frontPx = fxCanvas.pixels();
                for (size_t i = 0; i < pxCount; ++i) {
                    if ((frontPx[i] >> 24) != 0u) {
                        outBgra[i] = premulOver(frontPx[i], outBgra[i]); // front FX OVER Metal cat
                    }
                }
            }
        }
        return true;
    }

    // Unthrottled GPU render benchmark pass (zero CPU pixel readback, measures true GPU + CPU packing time).
    bool renderBenchFrame(const cat::CatMetalScene& scene, int physW, int physH, double& outGpuMs) {
        outGpuMs = 0.0;
        if (!ready()) {
            if (!initMetalPipeline()) return false;
        }
        id<MTLRenderPipelineState> pso = pipelineForCoat(scene.flags[0]);
        if (!pso) return false;
        if (!benchTex_ || benchW_ != physW || benchH_ != physH) {
            MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                            width:static_cast<NSUInteger>(physW)
                                                                                           height:static_cast<NSUInteger>(physH)
                                                                                        mipmapped:NO];
            desc.usage = MTLTextureUsageRenderTarget;
            desc.storageMode = MTLStorageModePrivate;
            benchTex_ = [device_ newTextureWithDescriptor:desc];
            if (!benchTex_) return false;
            benchW_ = physW;
            benchH_ = physH;
        }
        @autoreleasepool {
            rpd_.colorAttachments[0].texture = benchTex_;
            id<MTLCommandBuffer> cmd = [cmdQueue_ commandBufferWithUnretainedReferences];
            id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd_];
            [enc setRenderPipelineState:pso];
            [enc setVertexBytes:&scene length:sizeof(scene) atIndex:0];
            [enc setFragmentBytes:&scene length:sizeof(scene) atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
            rpd_.colorAttachments[0].texture = nil;

            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.GPUEndTime > cmd.GPUStartTime) {
                outGpuMs = (cmd.GPUEndTime - cmd.GPUStartTime) * 1000.0;
            }
        }
        return true;
    }

    // Renders an animated 3D GLB/VRM character into the existing CAMetalLayer (shared panel, VSync & IME plumbing).
    bool renderAndPresentGlb(MacGlbEngine& glb,
                             double cgX, double cgY,
                             double dipW, double dipH,
                             double backingScale,
                             int sizeVal,
                             uint8_t alpha = 255) {
        if (!panel_ || !rootLayer_ || !metalLayer_ || !ready() || !glb.isLoaded()) return false;

        int physW = std::max(1, static_cast<int>(std::lround(dipW * backingScale)));
        int physH = std::max(1, static_cast<int>(std::lround(dipH * backingScale)));
        ensureSize(physW, physH);

        NSRect targetFrame = cgToAppKitRect(cgX, cgY, dipW, dipH);
        bool posChanged = (!hasFrame_ ||
                           std::fabs(targetFrame.origin.x - lastFrame_.origin.x) > 0.01 ||
                           std::fabs(targetFrame.origin.y - lastFrame_.origin.y) > 0.01);
        bool sizeChanged = (!hasFrame_ ||
                            std::fabs(targetFrame.size.width - lastFrame_.size.width) > 0.01 ||
                            std::fabs(targetFrame.size.height - lastFrame_.size.height) > 0.01);

        [CATransaction begin];
        [CATransaction setDisableActions:YES];

        if (sizeChanged) {
            [panel_ setFrame:targetFrame display:NO];
            CGRect bounds = CGRectMake(0, 0, targetFrame.size.width, targetFrame.size.height);
            backFxLayer_.frame = bounds;
            metalLayer_.frame = bounds;
            frontFxLayer_.frame = bounds;
            lastFrame_ = targetFrame;
            hasFrame_ = true;
        } else if (posChanged) {
            [panel_ setFrameOrigin:targetFrame.origin];
            lastFrame_.origin = targetFrame.origin;
        }

        if (backingScale > 0.0 && std::fabs(lastBackingScale_ - backingScale) > 0.01) {
            metalLayer_.contentsScale = backingScale;
            backFxLayer_.contentsScale = backingScale;
            frontFxLayer_.contentsScale = backingScale;
            lastBackingScale_ = backingScale;
        }
        if (lastDrawableW_ != physW || lastDrawableH_ != physH) {
            metalLayer_.drawableSize = CGSizeMake(static_cast<CGFloat>(physW), static_cast<CGFloat>(physH));
            lastDrawableW_ = physW;
            lastDrawableH_ = physH;
        }

        if (backFxShown_) {
            backFxLayer_.hidden = YES;
            backFxLayer_.contents = nil;
            backFxShown_ = false;
            backFxLastMs_ = 0.0;
        }
        if (frontFxShown_) {
            frontFxLayer_.hidden = YES;
            frontFxLayer_.contents = nil;
            frontFxShown_ = false;
            frontFxLastMs_ = 0.0;
        }

        @autoreleasepool {
            id<CAMetalDrawable> drawable = [metalLayer_ nextDrawable];
            if (drawable) {
                id<MTLCommandBuffer> cmd = [cmdQueue_ commandBuffer];
                if (glb.encodeInto(cmd, drawable.texture, physW, physH, backingScale, dipW, sizeVal)) {
                    if (presentsWithTransaction_) {
                        [cmd commit];
                        [cmd waitUntilScheduled];
                        [drawable present];
                    } else {
                        [cmd presentDrawable:drawable];
                        [cmd commit];
                    }
                }
            }
        }

        if (alpha != lastAlpha_) {
            rootLayer_.opacity = static_cast<float>(alpha) / 255.0f;
            lastAlpha_ = alpha;
        }
        if (!visible_) {
            [panel_ orderFrontRegardless];
            visible_ = true;
        }

        [CATransaction commit];
        return true;
    }

    // Offscreen 3D GLB/VRM render into premultiplied BGRA32 buffer (for --render-samples-glb & --self-test).
    bool renderOffscreenGlb(MacGlbEngine& glb,
                            int physW, int physH,
                            double backingScale,
                            double boxDip,
                            int sizeVal,
                            std::vector<uint32_t>& outBgra) {
        if (!ready() || !glb.isLoaded()) return false;
        if (!offscreenTex_ || offscreenW_ != physW || offscreenH_ != physH) {
            MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                            width:static_cast<NSUInteger>(physW)
                                                                                           height:static_cast<NSUInteger>(physH)
                                                                                        mipmapped:NO];
            desc.usage = MTLTextureUsageRenderTarget;
            desc.storageMode = MTLStorageModeShared;
            offscreenTex_ = [device_ newTextureWithDescriptor:desc];
            if (!offscreenTex_) return false;
            offscreenW_ = physW;
            offscreenH_ = physH;
        }
        @autoreleasepool {
            id<MTLCommandBuffer> cmd = [cmdQueue_ commandBuffer];
            if (!glb.encodeInto(cmd, offscreenTex_, physW, physH, backingScale, boxDip, sizeVal)) return false;
            [cmd commit];
            [cmd waitUntilCompleted];
        }
        outBgra.resize(static_cast<size_t>(physW) * static_cast<size_t>(physH));
        [offscreenTex_ getBytes:outBgra.data()
                    bytesPerRow:static_cast<NSUInteger>(physW) * 4
                     fromRegion:MTLRegionMake2D(0, 0, static_cast<NSUInteger>(physW), static_cast<NSUInteger>(physH))
                    mipmapLevel:0];
        return true;
    }

    // Unthrottled GPU render benchmark for 3D GLB/VRM characters.
    bool renderBenchGlb(MacGlbEngine& glb, int physW, int physH, double backingScale, double boxDip, int sizeVal, double& outGpuMs) {
        outGpuMs = 0.0;
        if (!ready() || !glb.isLoaded()) return false;
        if (!benchTex_ || benchW_ != physW || benchH_ != physH) {
            MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                            width:static_cast<NSUInteger>(physW)
                                                                                           height:static_cast<NSUInteger>(physH)
                                                                                        mipmapped:NO];
            desc.usage = MTLTextureUsageRenderTarget;
            desc.storageMode = MTLStorageModePrivate;
            benchTex_ = [device_ newTextureWithDescriptor:desc];
            if (!benchTex_) return false;
            benchW_ = physW;
            benchH_ = physH;
        }
        @autoreleasepool {
            id<MTLCommandBuffer> cmd = [cmdQueue_ commandBuffer];
            if (!glb.encodeInto(cmd, benchTex_, physW, physH, backingScale, boxDip, sizeVal)) return false;
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.GPUEndTime > cmd.GPUStartTime) {
                outGpuMs = (cmd.GPUEndTime - cmd.GPUStartTime) * 1000.0;
            }
        }
        return true;
    }

    int width() const { return w_; }
    int height() const { return h_; }
    bool visible() const { return visible_; }
    NSPanel* panel() const { return panel_; }
    id<MTLDevice> device() const { return device_; }
    id<MTLCommandQueue> commandQueue() const { return cmdQueue_; }
    id<MTLLibrary> library() const { return library_; }
    bool ready() const { return device_ != nil && cmdQueue_ != nil && library_ != nil && vsFunc_ != nil && rpd_ != nil; }
    bool loadedFromPrecompiledMetallib() const { return loadedMetallib_; }
    std::string deviceName() const {
        return device_ ? std::string(device_.name.UTF8String) : std::string("none");
    }

private:
    id<MTLRenderPipelineState> pipelineForCoat(uint32_t rawCoat) {
        uint32_t coat = std::min<uint32_t>(rawCoat, 3u);
        if (pipelines_[coat]) return pipelines_[coat];
        if (!device_ || !library_ || !vsFunc_) return nil;
        @autoreleasepool {
            NSError* err = nil;
            MTLFunctionConstantValues* fcv = [[MTLFunctionConstantValues alloc] init];
            [fcv setConstantValue:&coat type:MTLDataTypeUInt atIndex:0];
            id<MTLFunction> fs = [library_ newFunctionWithName:@"catFragment" constantValues:fcv error:&err];
            if (!fs) return nil;
            MTLRenderPipelineDescriptor* pdesc = [[MTLRenderPipelineDescriptor alloc] init];
            pdesc.vertexFunction = vsFunc_;
            pdesc.fragmentFunction = fs;
            pdesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            pdesc.colorAttachments[0].blendingEnabled = NO;
            pipelines_[coat] = [device_ newRenderPipelineStateWithDescriptor:pdesc error:&err];
            return pipelines_[coat];
        }
    }

    bool initMetalPipeline() {
        if (ready()) return true;
        device_ = MTLCreateSystemDefaultDevice();
        if (!device_) return false;
        cmdQueue_ = [device_ newCommandQueue];
        if (!cmdQueue_) { device_ = nil; return false; }

        library_ = loadShaderLibrary();
        if (!library_) {
            cmdQueue_ = nil;
            device_ = nil;
            return false;
        }

        vsFunc_ = [library_ newFunctionWithName:@"catVertex"];
        if (!vsFunc_) {
            library_ = nil;
            cmdQueue_ = nil;
            device_ = nil;
            return false;
        }

        rpd_ = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd_.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd_.colorAttachments[0].storeAction = MTLStoreActionStore;
        rpd_.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
        return true;
    }

    id<MTLLibrary> loadShaderLibrary() {
        @autoreleasepool {
            NSError* err = nil;
            std::string exe = getExePath();
            std::string exeDir = exe.empty() ? "." : exe.substr(0, exe.rfind('/'));
            std::string portDir = getPortableDir();

            // 1) Prefer precompiled cat.metallib (zero startup compilation overhead)
            std::vector<std::string> libPaths;
            NSURL* bundleLib = [[NSBundle mainBundle] URLForResource:@"cat" withExtension:@"metallib"];
            if (bundleLib && bundleLib.path) {
                libPaths.push_back(std::string(bundleLib.path.UTF8String));
            }
            libPaths.push_back(exeDir + "/../Resources/cat.metallib");
            libPaths.push_back(exeDir + "/cat.metallib");
            libPaths.push_back(portDir + "/build_mac/cat.metallib");
            libPaths.push_back(portDir + "/cat.metallib");

            for (const auto& p : libPaths) {
                NSString* nsPath = [NSString stringWithUTF8String:p.c_str()];
                if (nsPath && [[NSFileManager defaultManager] fileExistsAtPath:nsPath]) {
                    NSURL* url = [NSURL fileURLWithPath:nsPath];
                    id<MTLLibrary> lib = [device_ newLibraryWithURL:url error:&err];
                    if (lib) {
                        loadedMetallib_ = true;
                        return lib;
                    }
                }
            }

            // 2) Fallback: compile cat_shader.metal via macOS built-in MTLCompiler (cached by OS)
            std::vector<std::string> srcPaths;
            NSURL* bundleSrc = [[NSBundle mainBundle] URLForResource:@"cat_shader" withExtension:@"metal"];
            if (bundleSrc && bundleSrc.path) {
                srcPaths.push_back(std::string(bundleSrc.path.UTF8String));
            }
            srcPaths.push_back(exeDir + "/../Resources/cat_shader.metal");
            srcPaths.push_back(portDir + "/mac/cat_shader.metal");
            srcPaths.push_back("mac/cat_shader.metal");

            for (const auto& p : srcPaths) {
                NSString* nsPath = [NSString stringWithUTF8String:p.c_str()];
                if (nsPath && [[NSFileManager defaultManager] fileExistsAtPath:nsPath]) {
                    NSString* src = [NSString stringWithContentsOfFile:nsPath encoding:NSUTF8StringEncoding error:&err];
                    if (src && src.length > 0) {
                        MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
                        opts.mathMode = MTLMathModeFast;
                        opts.languageVersion = MTLLanguageVersion3_2;
                        id<MTLLibrary> lib = [device_ newLibraryWithSource:src options:opts error:&err];
                        if (lib) {
                            loadedMetallib_ = false;
                            return lib;
                        }
                    }
                }
            }
            return nil;
        }
    }

    void ensureFxBitmap(bool back, int physW, int physH) {
        CGContextRef& ctxRef = back ? backCtx_ : frontCtx_;
        uint32_t*& pxRef = back ? backPixels_ : frontPixels_;
        cat::Canvas2D& cRef = back ? backCanvas_ : frontCanvas_;
        int& bw = back ? backW_ : frontW_;
        int& bh = back ? backH_ : frontH_;

        if (ctxRef && bw == physW && bh == physH) return;
        if (back) releaseBackFxSurface();
        else releaseFrontFxSurface();

        bw = std::max(1, physW);
        bh = std::max(1, physH);
        CGBitmapInfo info = static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Little) |
                            static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst);
        ctxRef = CGBitmapContextCreate(nullptr, static_cast<size_t>(bw), static_cast<size_t>(bh),
                                       8, static_cast<size_t>(bw) * 4, colorSpace_, info);
        pxRef = ctxRef ? static_cast<uint32_t*>(CGBitmapContextGetData(ctxRef)) : nullptr;
        if (pxRef) {
            std::memset(pxRef, 0, static_cast<size_t>(bw) * bh * 4);
            cRef.resize(bw, bh, pxRef);
        } else {
            bw = bh = 0;
            cRef.resize(0, 0, nullptr);
        }
    }

    void renderFxSublayer(bool back,
                          const cat::CatPose& pose,
                          const cat::CatRig::SolvedRig& solved,
                          const cat::CatRig::DrawOpts& opts,
                          const cat::CatRig& rig,
                          cat::RasterScratch* sharedScratch,
                          double idealX, double idealY,
                          double backingScale,
                          int physW, int physH) {
        ensureFxBitmap(back, physW, physH);
        CGContextRef ctxRef = back ? backCtx_ : frontCtx_;
        cat::Canvas2D& c = back ? backCanvas_ : frontCanvas_;
        CALayer* layer = back ? backFxLayer_ : frontFxLayer_;
        if (!ctxRef || !layer) return;

        if (sharedScratch) c.setScratch(sharedScratch);
        c.resetState();
        c.clear();
        c.save();
        c.scale(backingScale, backingScale);
        c.translate(-idealX, -idealY);
        rig.drawOverlayLayer(c, pose, solved, opts, back);
        c.restore();

        CGImageRef img = CGBitmapContextCreateImage(ctxRef);
        if (img) {
            layer.contents = (__bridge id)img;
            layer.hidden = NO;
            CGImageRelease(img);
        }
    }

    void releaseBackFxSurface() {
        if (backFxLayer_) {
            backFxLayer_.hidden = YES;
            backFxLayer_.contents = nil;
        }
        backFxShown_ = false;
        if (backCtx_) { CGContextRelease(backCtx_); backCtx_ = nullptr; }
        backCanvas_.resize(0, 0, nullptr);
        backPixels_ = nullptr;
        backW_ = backH_ = 0;
    }

    void releaseFrontFxSurface() {
        if (frontFxLayer_) {
            frontFxLayer_.hidden = YES;
            frontFxLayer_.contents = nil;
        }
        frontFxShown_ = false;
        if (frontCtx_) { CGContextRelease(frontCtx_); frontCtx_ = nullptr; }
        frontCanvas_.resize(0, 0, nullptr);
        frontPixels_ = nullptr;
        frontW_ = frontH_ = 0;
    }

    void releaseFxSurfaces() {
        releaseBackFxSurface();
        releaseFrontFxSurface();
    }

    NSPanel* panel_ = nil;
    CALayer* rootLayer_ = nil;
    CALayer* backFxLayer_ = nil;
    CAMetalLayer* metalLayer_ = nil;
    CALayer* frontFxLayer_ = nil;
    CGColorSpaceRef colorSpace_ = nullptr;

    id<MTLDevice> device_ = nil;
    id<MTLCommandQueue> cmdQueue_ = nil;
    id<MTLLibrary> library_ = nil;
    id<MTLFunction> vsFunc_ = nil;
    MTLRenderPassDescriptor* rpd_ = nil;
    id<MTLRenderPipelineState> pipelines_[4]{};
    bool backFxShown_ = false;
    bool frontFxShown_ = false;
    double lastBackingScale_ = 0.0;
    int lastDrawableW_ = 0, lastDrawableH_ = 0;
    id<MTLTexture> offscreenTex_ = nil;
    int offscreenW_ = 0, offscreenH_ = 0;
    id<MTLTexture> benchTex_ = nil;
    int benchW_ = 0, benchH_ = 0;
    bool loadedMetallib_ = false;

    CGContextRef backCtx_ = nullptr;
    uint32_t* backPixels_ = nullptr;
    cat::Canvas2D backCanvas_;
    int backW_ = 0, backH_ = 0;
    double backFxLastMs_ = 0.0;

    CGContextRef frontCtx_ = nullptr;
    uint32_t* frontPixels_ = nullptr;
    cat::Canvas2D frontCanvas_;
    int frontW_ = 0, frontH_ = 0;
    double frontFxLastMs_ = 0.0;

    NSInteger level_ = kCGStatusWindowLevel + 1;
    int w_ = 0, h_ = 0;
    bool visible_ = false;
    bool excludeCapture_ = false;
    bool presentsWithTransaction_ = true;
    bool hasFrame_ = false;
    NSRect lastFrame_{};
    uint8_t lastAlpha_ = 255;
};

} // namespace catmac
