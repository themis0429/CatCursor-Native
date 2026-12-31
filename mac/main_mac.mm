#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <Carbon/Carbon.h>
#import <ApplicationServices/ApplicationServices.h>

#include "../src/app_version.h"
#include "../src/canvas2d.h"
#include "../src/cat_pose.h"
#include "../src/cat_clips.h"
#include "../src/cat_rig.h"
#include "../src/cat_controller.h"
#include "../src/yarn.h"
#include "../src/laser.h"

#include "mac_sprite.h"
#include "mac_metal_sprite.h"
#include "mac_sprite_pack.h"
#include "mac_glb_engine.h"
#include "mac_cursor.h"
#include "mac_system.h"
#include "mac_menu.h"

#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <memory>
#include <string>
#include <vector>

// Captures GitHub releases/latest 302 Location header without following redirect (0 API rate-limit, 0 JSON)
@interface CatUpdateRedirectBlocker : NSObject <NSURLSessionTaskDelegate>
@property (nonatomic, copy) NSString* capturedLocation;
@end

@implementation CatUpdateRedirectBlocker
- (void)URLSession:(NSURLSession*)session
              task:(NSURLSessionTask*)task
willPerformHTTPRedirection:(NSHTTPURLResponse*)response
        newRequest:(NSURLRequest*)request
 completionHandler:(void (^)(NSURLRequest* _Nullable))completionHandler {
    (void)session; (void)task; (void)response;
    if (request && request.URL) {
        self.capturedLocation = request.URL.absoluteString;
    }
    completionHandler(nil);
}
@end

// Native macOS 27+ hardware VSync CADisplayLink target (eliminates VSync phase-slip judder)
@interface CatDisplayLinkTarget : NSObject
@property (nonatomic, copy) void (^onTick)(double dlTimestamp, double dlTargetTimestamp);
- (void)handleDisplayLink:(CADisplayLink*)link;
@end

@implementation CatDisplayLinkTarget
- (void)handleDisplayLink:(CADisplayLink*)link {
    double ts = link ? static_cast<double>(link.timestamp) : 0.0;
    double targetTs = link ? static_cast<double>(link.targetTimestamp) : 0.0;
    if (self.onTick) self.onTick(ts, targetTs);
}
@end

namespace {

enum class YarnMode : int {
    Always         = 0, // 始终显示毛线球
    HideOnFileDrag = 1, // 拖动文件时自动隐藏毛线球（保持光标可见）
    Disabled       = 2  // 仅伸爪推动（关闭毛线球）
};

enum class LangMode : int {
    Auto = 0, // 跟随系统语言
    Zh   = 1, // 简体中文
    En   = 2  // English
};

struct SpriteBox {
    double dipSize;
    double anchorX;
    double anchorY;
    double yarnDip;
};

SpriteBox spriteBoxForSize(int sizeVal) {
    if (sizeVal <= 55) return {200.0, 100.0, 127.0, 180.0};
    if (sizeVal <= 78) return {240.0, 120.0, 152.0, 220.0};
    return {300.0, 150.0, 190.0, 300.0};
}

enum class MouseEvKind : uint8_t {
    LeftDown = 0,
    LeftUp,
    RightDown,
    MiddleDown,
    Scroll
};

struct MouseEventItem {
    MouseEvKind kind = MouseEvKind::LeftDown;
    double cgX = 0.0;
    double cgY = 0.0;
    double dx = 0.0;
    double dy = 0.0;
};

// Lock-free SPSC ring buffer between background CGEventTap thread and main runloop.
struct MouseRing {
    static constexpr size_t CAP = 256;
    MouseEventItem buf[CAP]{};
    std::atomic<size_t> head{0};
    std::atomic<size_t> tail{0};

    bool push(const MouseEventItem& it) {
        size_t h = head.load(std::memory_order_relaxed);
        size_t next = (h + 1) & (CAP - 1);
        if (next == tail.load(std::memory_order_acquire)) return false;
        buf[h] = it;
        head.store(next, std::memory_order_release);
        return true;
    }

    bool empty() const {
        return tail.load(std::memory_order_relaxed) == head.load(std::memory_order_acquire);
    }

    bool pop(MouseEventItem& out) {
        size_t t = tail.load(std::memory_order_relaxed);
        if (t == head.load(std::memory_order_acquire)) return false;
        out = buf[t];
        tail.store((t + 1) & (CAP - 1), std::memory_order_release);
        return true;
    }
};

struct MacApp;
MacApp* g_app = nullptr;

struct MacApp {
    // Windows & renderer (dual-mode: Metal 3D SDF hybrid panel or 0 MiB VRAM CPU software pipeline)
    cat::RasterScratch sharedScratch;
    catmac::MacLayeredSprite catWin;
    catmac::MacMetalSprite metalCatWin;
    catmac::MacLayeredSprite yarnWin;
    struct PawprintSlot {
        catmac::MacLayeredSprite win;
        bool active = false;
        double bornMs = 0.0;
        uint8_t lastAlpha = 0;
    };
    static constexpr int PAW_POOL_SIZE = 6;
    static constexpr double PAW_LIFE_MS = 1450.0;
    static constexpr int PAW_BANK_BINS = 24;
    PawprintSlot pawPool[PAW_POOL_SIZE]{};
    int pawNextIdx = 0;
    std::array<CGImageRef, PAW_BANK_BINS> pawBank{};
    int pawBankSizeVal = 0;
    double pawBankScale = 0.0;
    CGDirectDisplayID pawBankDisplay = kCGNullDirectDisplay;
    catmac::MacCursorManager cursorMgr;
    catmac::MacTrayMenu trayMenu;
    cat::CatRig rig;
    std::unique_ptr<cat::CatController> ctrl;
    cat::YarnBall yarn;
    std::vector<catmac::SkinMeta> availableSkins;
    std::string activeSkinId;
    catmac::MacSpritePack spritePack;
    std::vector<catmac::GlbModelMeta> availableModels;
    std::string activeModelId;
    catmac::MacGlbEngine glbEngine;
    std::vector<dispatch_source_t> assetWatchers;
    bool assetReloadQueued = false;

    // Input plumbing
    MouseRing mouseRing;
    pthread_t tapThread{};
    bool tapThreadStarted = false;
    CFRunLoopRef tapRunLoop = nullptr;
    CFMachPortRef eventTap = nullptr;
    id globalMonitor = nil;
    id localMonitor = nil;
    std::atomic<bool> hookActive{false};
    std::atomic<bool> inLowPowerTier{false};
    std::atomic<bool> wakeSignaled{false};
    std::atomic<bool> drainSignaled{false};
    bool eventTapRunning = false;

    // Native macOS 27+ hardware VSync CADisplayLink + low-frequency fullscreen/watchdog timer
    CFRunLoopTimerRef fsTimer = nullptr;
    CADisplayLink* displayLink = nil;
    CatDisplayLinkTarget* displayLinkTarget = nil;
    int lastDisplayLinkHz = 0;
    bool budgetThrottled = false;

    // Settings (exact parity with Windows v1.1.4)
    cat::CatCoat coat = cat::CatCoat::Calico;
    int sizeVal = 78;
    int opacityPct = 100; // Global opacity ceiling: continuous 20..100%
    bool opacityDirty = false;
    bool followSpeedDirty = false;
    int fpsCap = 120; // 120=Locked 120Hz ProMotion (default), 0=Auto Adaptive, 60, 30
    int followSpeed = cat::kFollowSpeedDefault; // 50..300 (0.5x..3.0x continuous) or 2=Classic (v1.0.0)
    std::atomic<bool> updateCheckRunning{false};
    cat::CursorStyle cursorStyle = cat::CursorStyle::CatnipWand;
    YarnMode yarnMode = YarnMode::HideOnFileDrag;
    LangMode langMode = LangMode::Auto;
    bool autoPauseFullscreen = true;
    bool hideFromCapture = false;
    bool funAnimations = true;
    bool showPawPads = true;    // default ON; toggleable in Settings
    bool showPawprints = false; // default OFF; toggleable in Settings
    bool fadeOnTextSelect = true;
    bool preferMetal = true;    // default Metal high-quality SDF (auto-falls back to CPU if no MTLDevice)
    bool metalActive = false;
    bool metalAvailable = true;
    bool userPaused = false;
    bool autoPaused = false;
    bool suspended = false;
    bool closing = false;
    bool menuOpen = false;
    bool drawn = false;
    bool selfTest = false;

    // Monitor & DPI state (logical points + Retina backingScaleFactor)
    CGDirectDisplayID curDisplayId = kCGNullDirectDisplay;
    catmac::CgRect monRect;
    catmac::CgRect workRect;
    double backingScale = 1.0;
    double viewW = 1920.0, viewH = 1080.0;
    int monHz = 60;

    // System cursor & clipboard polling state
    catmac::SystemCursorState curSysCursor{};
    catmac::ImeWindowInfo activeIme{};
    dispatch_queue_t bgPollQueue = nil;
    std::atomic<bool> imePollInFlight{false};
    std::atomic<bool> fsPollInFlight{false};
    id<NSObject> napActivity = nil;
    double lastBusyPollMs = 0.0;
    double busySinceMs = 0.0;
    double lastTextPollMs = 0.0;
    double textHoverSinceMs = 0.0;
    double textLeftSinceMs = 0.0;
    bool textHoverActive = false;
    bool typingActive = false;
    double lastKeySec = 999.0;
    double catAlpha = 255.0;
    double catAlphaTarget = 255.0;
    NSInteger lastGenPbCount = 0;
    double lastClipPollMs = 0.0;
    bool prevCmdCopyDown = false;
    bool prevCmdPasteDown = false;
    bool prevLeftBtnDown = false;
    bool prevRightBtnDown = false;
    bool prevMiddleBtnDown = false;
    double lastAuxBtnPollMs = 0.0;
    double lastHookClickMs = -1e9;

    // Pointer / drag state
    bool hasOrigin = false;
    double dragOriginX = 0.0, dragOriginY = 0.0;
    double dragDownMs = 0.0;
    bool dragSeenHwDown = false;
    bool dragFromHook = false;
    int selfTestLeftDown = -1; // -1=default(follow hasOrigin in selfTest), 0=up, 1=down
    NSInteger dragPbCountAtDown = 0;
    bool dragOriginIsFileArea = false;
    bool dragOriginIsResizeBorder = false;
    int dragResizeKind = -1;
    bool dragOriginIsText = false;
    bool textSelecting = false;
    bool suppressYarnThisDrag = false;
    bool hasPrevPt = false;
    double prevCgX = 0.0, prevCgY = 0.0;
    bool dragging = false;
    bool fileDragging = false;
    bool filePushGrabbed = false;
    bool resizeDragging = false;
    bool resizeTugGrabbed = false;
    bool yarnActive = false;
    bool yarnHeld = false;
    bool yarnGrabbed = false;
    int yarnZState = 0; // 0=unsynced, 1=yarn behind cat, 2=yarn in front
    double yarnReleasedMs = 0.0;
    double yarnGripTime = 0.0;

    // 2D elastic wand spring-damper physics
    bool wandInited = false;
    double wandLastDipX = 0.0, wandLastDipY = 0.0;
    double wandSmVx = 0.0, wandSmVy = 0.0;
    double wandBx = 0.0, wandBy = 0.0;
    double wandBvx = 0.0, wandBvy = 0.0;
    int wandQx = 0, wandQy = 0;
    double wandLastSwapMs = 0.0;

    // Timing & FPS telemetry
    double lastTickMs = 0.0;
    double lastRenderedFrameMs = 0.0;
    double lastMoveMs = 0.0;
    double fpsStartMs = 0.0;
    int fpsFrames = 0;
    double fpsWorstMs = 0.0;
    double lastLiveFps = 0.0;
    double lastLiveWorstMs = 0.0;
    double avgRenderMs = 2.0;
    double lastTopmostMs = 0.0;
    int lastTargetHz = 60;

    // Optional live frame-pacing trace logger (--trace-log <path> or CATCURSOR_TRACE_LOG)
    struct LastFrameProfile {
        double cursorMs = 0.0;
        double catWorkMs = 0.0;
        double catCommitMs = 0.0;
        double totalMs = 0.0;
        catmac::MacMetalSprite::FrameTiming metal{};
        const char* state = "idle";
    };
    LastFrameProfile lastProf{};
    bool enableProfile = false;
    bool separateCursorFlush = false; // single atomic CoreAnimation commit per VSync avoids double WindowServer Mach IPC stalls!
    std::ofstream traceFile;
    double traceWinStartMs = 0.0;
    double tracePrevTickMs = 0.0;
    double tracePrevDlTs = 0.0;
    std::vector<double> traceTickGaps;
    std::vector<double> traceDlPeriods;
    std::vector<double> traceMainMs;
    int traceStutter12 = 0, traceStutter17 = 0, traceStutter25 = 0;
    double traceSumCursor = 0.0, traceSumNextDraw = 0.0, traceSumWaitSched = 0.0;
    double traceSumFx = 0.0, traceSumCommit = 0.0;

    void openTraceLog(const std::string& path) {
        if (path.empty()) return;
        traceFile.open(path, std::ios::out | std::ios::trunc);
        if (traceFile.is_open()) {
            enableProfile = true;
            traceFile << "# CatCursor live frame-pacing trace\n";
            traceFile.flush();
        }
    }

    void recordFrameTrace(double now, double dlTs, double dlTargetTs) {
        if (!enableProfile) return;
        double tickGap = (tracePrevTickMs > 0.0) ? (now - tracePrevTickMs) : 0.0;
        tracePrevTickMs = now;
        double dlPeriod = (dlTargetTs > dlTs && dlTs > 0.0) ? ((dlTargetTs - dlTs) * 1000.0) : 0.0;
        double dlGap = (tracePrevDlTs > 0.0 && dlTs > tracePrevDlTs) ? ((dlTs - tracePrevDlTs) * 1000.0) : 0.0;
        if (dlTs > 0.0) tracePrevDlTs = dlTs;

        if (tickGap > 0.0) {
            traceTickGaps.push_back(tickGap);
            if (tickGap > 11.5) ++traceStutter12;
            if (tickGap > 16.7) ++traceStutter17;
            if (tickGap > 25.0) ++traceStutter25;
        }
        if (dlPeriod > 0.0) traceDlPeriods.push_back(dlPeriod);
        traceMainMs.push_back(lastProf.totalMs);
        traceSumCursor += lastProf.cursorMs;
        traceSumNextDraw += lastProf.metal.nextDrawableMs;
        traceSumWaitSched += lastProf.metal.waitSchedMs;
        traceSumFx += lastProf.metal.fxMs;
        traceSumCommit += lastProf.catCommitMs;

        if (traceFile.is_open() && (tickGap > 12.0 || lastProf.totalMs > 5.0)) {
            char line[384];
            std::snprintf(line, sizeof(line),
                          "[STUTTER t=%.0fms] gap=%.2fms dlGap=%.2fms dlPeriod=%.2fms main=%.2fms "
                          "(cur=%.2f nextD=%.2f enc=%.2f waitS=%.2f pres=%.2f fx=%.2f commit=%.2f) "
                          "state=%s targetHz=%d monHz=%d metal=%d sync=%d",
                          now, tickGap, dlGap, dlPeriod, lastProf.totalMs,
                          lastProf.cursorMs, lastProf.metal.nextDrawableMs, lastProf.metal.encodeMs,
                          lastProf.metal.waitSchedMs, lastProf.metal.presentMs, lastProf.metal.fxMs,
                          lastProf.catCommitMs, lastProf.state ? lastProf.state : "?",
                          lastTargetHz, monHz, metalActive ? 1 : 0,
                          metalCatWin.presentsWithTransaction() ? 1 : 0);
            traceFile << line << "\n";
        }
        if (traceWinStartMs == 0.0) traceWinStartMs = now;
        if (traceFile.is_open() && (now - traceWinStartMs >= 2000.0) && !traceTickGaps.empty()) {
            auto pct = [](std::vector<double> v, double p) {
                if (v.empty()) return 0.0;
                std::sort(v.begin(), v.end());
                size_t idx = std::min(v.size() - 1, static_cast<size_t>(v.size() * p));
                return v[idx];
            };
            double durSec = (now - traceWinStartMs) / 1000.0;
            double fps = traceMainMs.size() / std::max(0.1, durSec);
            double n = static_cast<double>(std::max<size_t>(1, traceMainMs.size()));
            double sumMain = 0.0;
            for (double m : traceMainMs) sumMain += m;
            auto mem = catmac::queryProcessMemory();
            char sum[448];
            std::snprintf(sum, sizeof(sum),
                          "[SUMMARY %.1fs] fps=%.1f frames=%zu stutters(>11.5ms=%d >16.7ms=%d >25ms=%d) "
                          "gap(p50=%.2f p95=%.2f p99=%.2f max=%.2f) dlPer(p50=%.2f max=%.2f) "
                          "main(avg=%.2f max=%.2f cur=%.2f waitS=%.2f fx=%.2f commit=%.2f) "
                          "mem=%.1fMB targetHz=%d",
                          durSec, fps, traceMainMs.size(), traceStutter12, traceStutter17, traceStutter25,
                          pct(traceTickGaps, 0.50), pct(traceTickGaps, 0.95), pct(traceTickGaps, 0.99), pct(traceTickGaps, 1.0),
                          pct(traceDlPeriods, 0.50), pct(traceDlPeriods, 1.0),
                          sumMain / n, pct(traceMainMs, 1.0),
                          traceSumCursor / n, traceSumWaitSched / n, traceSumFx / n, traceSumCommit / n,
                          mem.physFootprintMB, lastTargetHz);
            traceFile << sum << "\n";
            traceFile.flush();
            traceWinStartMs = now;
            traceTickGaps.clear();
            traceDlPeriods.clear();
            traceMainMs.clear();
            traceStutter12 = traceStutter17 = traceStutter25 = 0;
            traceSumCursor = traceSumNextDraw = traceSumWaitSched = traceSumFx = traceSumCommit = 0.0;
        }
    }

    bool useEnglish() const {
        return (langMode == LangMode::En) || (langMode == LangMode::Auto && !catmac::isSystemChinese());
    }

    std::string trayTipRunning() const { return useEnglish() ? "CatCursor" : "猫猫光标"; }
    std::string trayTipPaused() const  { return useEnglish() ? "CatCursor · Paused" : "猫猫光标 · 已暂停"; }
    std::string trayTipSilent() const  { return useEnglish() ? "CatCursor · Fullscreen Silent" : "猫猫光标 · 全屏自动静默中"; }

    std::string prefsPath() const { return catmac::getPortableDir() + "/preferences.txt"; }

    static cat::CatCoat parseCoatName(const std::string& raw) {
        std::string c = raw;
        if (c.size() >= 3 && static_cast<unsigned char>(c[0]) == 0xEF &&
            static_cast<unsigned char>(c[1]) == 0xBB && static_cast<unsigned char>(c[2]) == 0xBF) {
            c.erase(0, 3);
        }
        while (!c.empty() && (c.back() == '\r' || c.back() == ' ' || c.back() == '\t')) c.pop_back();
        while (!c.empty() && (c.front() == ' ' || c.front() == '\t')) c.erase(c.begin());
        if (c == "orange")   return cat::CatCoat::Orange;
        if (c == "black")    return cat::CatCoat::Black;
        if (c == "jianzhou") return cat::CatCoat::Jianzhou;
        return cat::CatCoat::Calico;
    }

    const char* coatNameStr() const {
        return (coat == cat::CatCoat::Orange)   ? "orange"
             : (coat == cat::CatCoat::Black)    ? "black"
             : (coat == cat::CatCoat::Jianzhou) ? "jianzhou"
                                                : "calico";
    }

    bool loadPrefsFromFile(const std::string& path) {
        std::ifstream f(path);
        if (!f) return false;
        std::string c;
        int s = 0;
        if (!std::getline(f, c) || !(f >> s)) return false;
        if (s == 55 || s == 78 || s == 116) {
            coat = parseCoatName(c);
            sizeVal = s;
        }
        int fc = 120; if (f >> fc && (fc == 0 || fc == 30 || fc == 60 || fc == 120)) fpsCap = fc;
        int cs = 0;
        if (f >> cs && (cs >= 0 && cs <= 4)) {
            cursorStyle = (cs == 2) ? cat::CursorStyle::CatnipWand : static_cast<cat::CursorStyle>(cs);
        }
        int af = 1; if (f >> af && (af == 0 || af == 1)) autoPauseFullscreen = (af != 0);
        int ym = 1; if (f >> ym && (ym >= 0 && ym <= 2)) yarnMode = static_cast<YarnMode>(ym);
        int hc = 0; if (f >> hc && (hc == 0 || hc == 1)) hideFromCapture = (hc != 0);
        int fa = 1; if (f >> fa && (fa == 0 || fa == 1)) funAnimations = (fa != 0);
        int tf = 1; if (f >> tf && (tf == 0 || tf == 1)) fadeOnTextSelect = (tf != 0);
        int lm = 0; if (f >> lm && (lm >= 0 && lm <= 2)) langMode = static_cast<LangMode>(lm);
        int op = 100; if (f >> op && (op >= 20 && op <= 100)) opacityPct = op;
        int fs = cat::kFollowSpeedDefault;
        if (f >> fs && (fs == 0 || fs == 1 || fs == cat::kFollowSpeedClassic ||
                        (fs >= cat::kFollowSpeedMinPct && fs <= cat::kFollowSpeedMaxPct))) {
            followSpeed = cat::normalizeFollowSpeed(fs);
        }
        int sp = 0; if (f >> sp && (sp == 0 || sp == 1)) showPawprints = (sp != 0);
        int pp = 1; if (f >> pp && (pp == 0 || pp == 1)) showPawPads = (pp != 0);
        int rm = 1; if (f >> rm && (rm == 0 || rm == 1)) preferMetal = (rm != 0);
        std::string skLine;
        std::getline(f, skLine); // finish line 15
        if (std::getline(f, skLine)) {
            while (!skLine.empty() && (skLine.back() == '\r' || skLine.back() == ' ' || skLine.back() == '\t')) skLine.pop_back();
            while (!skLine.empty() && (skLine.front() == ' ' || skLine.front() == '\t')) skLine.erase(skLine.begin());
            if (skLine == "-" || skLine.empty()) {
                activeSkinId.clear();
                activeModelId.clear();
            } else if (skLine.rfind("glb:", 0) == 0 && skLine.size() > 4) {
                activeModelId = skLine.substr(4);
                activeSkinId.clear();
            } else {
                activeSkinId = skLine;
                activeModelId.clear();
            }
        } else {
            activeSkinId.clear();
            activeModelId.clear();
        }
        catAlpha = catAlphaTarget = 255.0 * (opacityPct / 100.0);
        return true;
    }

    std::string serializedCharacterId() const {
        if (!activeModelId.empty()) return "glb:" + activeModelId;
        if (!activeSkinId.empty()) return activeSkinId;
        return "-";
    }

    bool savePrefsToFile(const std::string& path) const {
        std::ofstream f(path, std::ios::trunc);
        if (!f) return false;
        f << coatNameStr() << "\n"
          << sizeVal << "\n" << fpsCap << "\n" << static_cast<int>(cursorStyle) << "\n"
          << (autoPauseFullscreen ? 1 : 0) << "\n"
          << static_cast<int>(yarnMode) << "\n"
          << (hideFromCapture ? 1 : 0) << "\n"
          << (funAnimations ? 1 : 0) << "\n"
          << (fadeOnTextSelect ? 1 : 0) << "\n"
          << static_cast<int>(langMode) << "\n"
          << opacityPct << "\n"
          << static_cast<int>(followSpeed) << "\n"
          << (showPawprints ? 1 : 0) << "\n"
          << (showPawPads ? 1 : 0) << "\n"
          << (preferMetal ? 1 : 0) << "\n"
          << serializedCharacterId() << "\n";
        f.flush();
        return f.good();
    }

    bool loadPrefsFromDefaults() {
        @autoreleasepool {
            NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
            if (![ud objectForKey:@"CatCursor.Saved"]) return false;
            NSString* cs = [ud stringForKey:@"CatCursor.Coat"];
            if (cs) coat = parseCoatName(cs.UTF8String);
            NSInteger s = [ud integerForKey:@"CatCursor.Size"];
            if (s == 55 || s == 78 || s == 116) sizeVal = static_cast<int>(s);
            if ([ud objectForKey:@"CatCursor.FpsCap"]) {
                NSInteger fc = [ud integerForKey:@"CatCursor.FpsCap"];
                if (fc == 0 || fc == 30 || fc == 60 || fc == 120) fpsCap = static_cast<int>(fc);
            }
            NSInteger cur = [ud integerForKey:@"CatCursor.CursorStyle"];
            if (cur >= 0 && cur <= 4) {
                cursorStyle = (cur == 2) ? cat::CursorStyle::CatnipWand : static_cast<cat::CursorStyle>(cur);
            }
            if ([ud objectForKey:@"CatCursor.AutoPauseFullscreen"])
                autoPauseFullscreen = [ud boolForKey:@"CatCursor.AutoPauseFullscreen"];
            NSInteger ym = [ud integerForKey:@"CatCursor.YarnMode"];
            if (ym >= 0 && ym <= 2) yarnMode = static_cast<YarnMode>(ym);
            if ([ud objectForKey:@"CatCursor.HideFromCapture"])
                hideFromCapture = [ud boolForKey:@"CatCursor.HideFromCapture"];
            if ([ud objectForKey:@"CatCursor.FunAnimations"])
                funAnimations = [ud boolForKey:@"CatCursor.FunAnimations"];
            if ([ud objectForKey:@"CatCursor.FadeOnTextSelect"])
                fadeOnTextSelect = [ud boolForKey:@"CatCursor.FadeOnTextSelect"];
            NSInteger lm = [ud integerForKey:@"CatCursor.Language"];
            if (lm >= 0 && lm <= 2) langMode = static_cast<LangMode>(lm);
            if ([ud objectForKey:@"CatCursor.OpacityPct"]) {
                NSInteger op = [ud integerForKey:@"CatCursor.OpacityPct"];
                if (op >= 20 && op <= 100) opacityPct = static_cast<int>(op);
            }
            if ([ud objectForKey:@"CatCursor.FollowSpeed"]) {
                NSInteger fs = [ud integerForKey:@"CatCursor.FollowSpeed"];
                if (fs == 0 || fs == 1 || fs == cat::kFollowSpeedClassic ||
                    (fs >= cat::kFollowSpeedMinPct && fs <= cat::kFollowSpeedMaxPct)) {
                    followSpeed = cat::normalizeFollowSpeed(static_cast<int>(fs));
                }
            }
            if ([ud objectForKey:@"CatCursor.ShowPawprints"])
                showPawprints = [ud boolForKey:@"CatCursor.ShowPawprints"];
            if ([ud objectForKey:@"CatCursor.ShowPawPads"])
                showPawPads = [ud boolForKey:@"CatCursor.ShowPawPads"];
            if ([ud objectForKey:@"CatCursor.RenderMode"])
                preferMetal = ([ud integerForKey:@"CatCursor.RenderMode"] != 0);
            NSString* sk = [ud stringForKey:@"CatCursor.SkinId"];
            if (sk && sk.length > 0 && ![sk isEqualToString:@"-"]) {
                std::string sVal = sk.UTF8String;
                if (sVal.rfind("glb:", 0) == 0 && sVal.size() > 4) {
                    activeModelId = sVal.substr(4);
                    activeSkinId.clear();
                } else {
                    activeSkinId = sVal;
                    activeModelId.clear();
                }
            } else {
                activeSkinId.clear();
                activeModelId.clear();
            }
            catAlpha = catAlphaTarget = 255.0 * (opacityPct / 100.0);
            return true;
        }
    }

    void savePrefsToDefaults() const {
        @autoreleasepool {
            NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
            [ud setBool:YES forKey:@"CatCursor.Saved"];
            [ud setObject:[NSString stringWithUTF8String:coatNameStr()] forKey:@"CatCursor.Coat"];
            [ud setInteger:sizeVal forKey:@"CatCursor.Size"];
            [ud setInteger:fpsCap forKey:@"CatCursor.FpsCap"];
            [ud setInteger:static_cast<NSInteger>(cursorStyle) forKey:@"CatCursor.CursorStyle"];
            [ud setBool:autoPauseFullscreen forKey:@"CatCursor.AutoPauseFullscreen"];
            [ud setInteger:static_cast<NSInteger>(yarnMode) forKey:@"CatCursor.YarnMode"];
            [ud setBool:hideFromCapture forKey:@"CatCursor.HideFromCapture"];
            [ud setBool:funAnimations forKey:@"CatCursor.FunAnimations"];
            [ud setBool:fadeOnTextSelect forKey:@"CatCursor.FadeOnTextSelect"];
            [ud setInteger:static_cast<NSInteger>(langMode) forKey:@"CatCursor.Language"];
            [ud setInteger:opacityPct forKey:@"CatCursor.OpacityPct"];
            [ud setInteger:static_cast<NSInteger>(followSpeed) forKey:@"CatCursor.FollowSpeed"];
            [ud setBool:showPawprints forKey:@"CatCursor.ShowPawprints"];
            [ud setBool:showPawPads forKey:@"CatCursor.ShowPawPads"];
            [ud setInteger:(preferMetal ? 1 : 0) forKey:@"CatCursor.RenderMode"];
            std::string serChar = serializedCharacterId();
            [ud setObject:[NSString stringWithUTF8String:serChar.c_str()]
                   forKey:@"CatCursor.SkinId"];
        }
    }

    // Dual-layer persistence: portable preferences.txt beside .app wins, NSUserDefaults backs up read-only locations.
    void loadPrefs() {
        if (!loadPrefsFromFile(prefsPath())) {
            loadPrefsFromDefaults();
        }
    }

    void savePrefs() const {
        if (selfTest) return;
        savePrefsToFile(prefsPath());
        savePrefsToDefaults();
    }

    NSPanel* activeCatPanel() const { return metalActive ? metalCatWin.panel() : catWin.panel(); }
    NSInteger activeCatLevel() const { return metalActive ? metalCatWin.level() : catWin.level(); }
    bool activeCatVisible() const { return metalActive ? metalCatWin.visible() : catWin.visible(); }

    void setCatLevel(NSInteger lvl) {
        if (metalActive) metalCatWin.setLevel(lvl);
        else catWin.setLevel(lvl);
    }

    void placeCatBehindWindowNumber(NSInteger otherWindowNumber) {
        if (metalActive) metalCatWin.placeBehindWindowNumber(otherWindowNumber);
        else catWin.placeBehindWindowNumber(otherWindowNumber);
    }

    void ensureCatTopmost() {
        if (metalActive) metalCatWin.ensureTopmost();
        else catWin.ensureTopmost();
    }

    void hideCat(bool freeBuf) {
        if (metalActive) metalCatWin.hide(freeBuf);
        else catWin.hide(freeBuf);
    }

    bool usingSkin() const { return !activeSkinId.empty() && spritePack.isLoaded(); }
    bool usingModel() const { return !activeModelId.empty() && metalActive && glbEngine.isLoaded(); }

    void refreshAvailableSkins() {
        availableSkins = catmac::MacSpritePack::discoverSkins();
    }

    void refreshAvailableModels() {
        availableModels = catmac::MacGlbEngine::discoverModels();
    }

    const catmac::SkinMeta* findSkinMeta(const std::string& id) const {
        for (const auto& m : availableSkins) {
            if (m.id == id) return &m;
        }
        return nullptr;
    }

    const catmac::GlbModelMeta* findModelMeta(const std::string& id) const {
        for (const auto& m : availableModels) {
            if (m.id == id) return &m;
        }
        return nullptr;
    }

    bool ensureActiveModelLoaded() {
        if (activeModelId.empty() || !metalActive) {
            glbEngine.unloadModel();
            return false;
        }
        const catmac::GlbModelMeta* meta = findModelMeta(activeModelId);
        if (!meta) {
            refreshAvailableModels();
            meta = findModelMeta(activeModelId);
        }
        if (!meta) {
            activeModelId.clear();
            glbEngine.unloadModel();
            return false;
        }
        if (!glbEngine.initGpu(metalCatWin.device(), metalCatWin.library())) {
            activeModelId.clear();
            glbEngine.unloadModel();
            return false;
        }
        if (!glbEngine.loadModel(*meta, metalCatWin.commandQueue())) {
            activeModelId.clear();
            glbEngine.unloadModel();
            return false;
        }
        return true;
    }

    bool ensureActiveSkinLoaded() {
        if (activeSkinId.empty()) {
            spritePack.unload();
            catWin.clearPresentedCache();
            return false;
        }
        const catmac::SkinMeta* meta = findSkinMeta(activeSkinId);
        if (!meta) {
            refreshAvailableSkins();
            meta = findSkinMeta(activeSkinId);
        }
        if (!meta) {
            activeSkinId.clear();
            spritePack.unload();
            catWin.clearPresentedCache();
            return false;
        }
        SpriteBox box = spriteBoxForSize(sizeVal);
        CGColorSpaceRef cs = catmac::MacLayeredSprite::copyDisplayColorSpace(activeCatPanel(), curDisplayId);
        bool ok = spritePack.load(*meta, static_cast<int>(std::lround(box.dipSize)), sizeVal, backingScale, cs);
        if (cs) CGColorSpaceRelease(cs);
        catWin.clearPresentedCache();
        if (!ok) {
            activeSkinId.clear();
            spritePack.unload();
            return false;
        }
        return true;
    }

    bool initActiveCatWindow(NSInteger spriteLevel) {
        bool wantMetal = (!activeModelId.empty() || (activeSkinId.empty() && preferMetal)) && metalAvailable;
        if (wantMetal) {
            if (metalCatWin.create(spriteLevel)) {
                metalActive = true;
                if (activeModelId.empty()) {
                    metalCatWin.prewarmCoat(static_cast<uint32_t>(coat));
                }
                metalCatWin.setExcludeFromCapture(hideFromCapture);
                if (curDisplayId != kCGNullDirectDisplay) metalCatWin.syncDisplayColorSpace(curDisplayId);
                return true;
            }
            // No MTLDevice or shader unavailable -> transparent fallback to CPU software backend
            metalAvailable = false;
            metalActive = false;
            activeModelId.clear();
        }
        metalActive = false;
        if (!catWin.create(spriteLevel)) return false;
        catWin.setExcludeFromCapture(hideFromCapture);
        if (curDisplayId != kCGNullDirectDisplay) catWin.syncDisplayColorSpace(curDisplayId);
        return true;
    }

    void rebindDisplayLink() {
        if (!displayLinkTarget) return;
        if (displayLink) {
            [displayLink invalidate];
            displayLink = nil;
        }
        NSPanel* p = activeCatPanel();
        if (!p) return;
        CADisplayLink* dl = [p displayLinkWithTarget:displayLinkTarget
                                            selector:@selector(handleDisplayLink:)];
        dl.paused = YES;
        [dl addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        displayLink = dl;
        lastDisplayLinkHz = 0;
    }

    void swapActiveCatWindow(bool wantMetal) {
        if (wantMetal == metalActive) return;
        NSInteger curLvl = activeCatLevel();
        if (metalActive) {
            glbEngine.destroy();
            metalCatWin.destroy();
        } else {
            catWin.destroy();
        }

        if (!initActiveCatWindow(curLvl)) return;
        yarnZState = 0;
        budgetThrottled = false;
        avgRenderMs = 2.0;
        rebindDisplayLink();
    }

    void switchRenderBackend(bool wantMetal) {
        if (wantMetal && !metalAvailable) return;
        preferMetal = wantMetal;
        savePrefs();
        if (!activeSkinId.empty() || !activeModelId.empty()) return; // takes effect on built-in 3D cats
        if (wantMetal == metalActive) return;

        swapActiveCatWindow(wantMetal);
        updateSpriteSizes();

        if (!suspended && !closing) {
            double now = catmac::nowMs();
            renderFrame(now);
            armNextTimer(now);
        }
    }

    void selectGlbModel(const std::string& modelId) {
        if (modelId.empty() || !metalAvailable) return;
        if (!findModelMeta(modelId)) refreshAvailableModels();
        if (!findModelMeta(modelId)) return;

        activeSkinId.clear();
        spritePack.unload();
        catWin.clearPresentedCache();
        activeModelId = modelId;

        if (!metalActive) {
            swapActiveCatWindow(true);
        }
        if (!ensureActiveModelLoaded()) {
            selectBuiltInCoat(coat);
            return;
        }
        updateSpriteSizes();
        clearPawprints(true);
        savePrefs();
        if (!suspended && !closing) {
            double now = catmac::nowMs();
            renderFrame(now);
            armNextTimer(now);
        }
    }

    void selectCustomSkin(const std::string& skinId) {
        if (skinId.empty()) return;
        if (!findSkinMeta(skinId)) refreshAvailableSkins();
        if (!findSkinMeta(skinId)) return;

        activeModelId.clear();
        glbEngine.unloadModel();
        activeSkinId = skinId;
        if (metalActive) {
            swapActiveCatWindow(false);
        }
        catWin.releaseSurface();
        if (!ensureActiveSkinLoaded()) {
            selectBuiltInCoat(coat);
            return;
        }
        clearPawprints(true);
        savePrefs();
        if (!suspended && !closing) {
            double now = catmac::nowMs();
            renderFrame(now);
            armNextTimer(now);
        }
    }

    void selectBuiltInCoat(cat::CatCoat c) {
        coat = c;
        bool wasSkin = !activeSkinId.empty() || spritePack.isLoaded();
        bool wasModel = !activeModelId.empty() || glbEngine.isLoaded();
        activeSkinId.clear();
        activeModelId.clear();
        spritePack.unload();
        glbEngine.unloadModel();
        catWin.clearPresentedCache();
        if (wasSkin || wasModel) {
            bool wantMetal = preferMetal && metalAvailable;
            if (wantMetal != metalActive) {
                swapActiveCatWindow(wantMetal);
            }
            if (metalActive) metalCatWin.prewarmCoat(static_cast<uint32_t>(coat));
            updateSpriteSizes();
            if (showPawprints) prewarmPawprints();
        }
        savePrefs();
        if (!suspended && !closing) {
            double now = catmac::nowMs();
            renderFrame(now);
            armNextTimer(now);
        }
    }

    void startAssetHotWatchers() {
        if (selfTest) return;
        stopAssetHotWatchers();
        @autoreleasepool {
            NSFileManager* fm = [NSFileManager defaultManager];
            std::vector<std::string> watchDirs = {
                catmac::MacSpritePack::userSkinsDir(),
                catmac::MacGlbEngine::userModelsDir(),
                catmac::MacSpritePack::codexPetsDir()
            };
            for (size_t i = 0; i < watchDirs.size(); ++i) {
                const std::string& dir = watchDirs[i];
                if (dir.empty()) continue;
                NSString* nsDir = [NSString stringWithUTF8String:dir.c_str()];
                if (!nsDir) continue;
                // Ensure CatCursor's own skins/ and models/ folders exist so VNODE hot-watch works immediately
                if (i < 2) {
                    [fm createDirectoryAtPath:nsDir withIntermediateDirectories:YES attributes:nil error:nil];
                }
                BOOL isDir = NO;
                if (![fm fileExistsAtPath:nsDir isDirectory:&isDir] || !isDir) continue;
                int fd = open(dir.c_str(), O_EVTONLY);
                if (fd < 0) continue;
                dispatch_source_t src = dispatch_source_create(
                    DISPATCH_SOURCE_TYPE_VNODE, static_cast<uintptr_t>(fd),
                    DISPATCH_VNODE_WRITE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_EXTEND,
                    dispatch_get_main_queue());
                if (!src) { close(fd); continue; }
                MacApp* appPtr = this;
                dispatch_source_set_event_handler(src, ^{
                    if (!appPtr || appPtr->closing) return;
                    if (appPtr->assetReloadQueued) return;
                    appPtr->assetReloadQueued = true;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250LL * NSEC_PER_MSEC),
                                   dispatch_get_main_queue(), ^{
                        if (!appPtr || appPtr->closing) return;
                        appPtr->assetReloadQueued = false;
                        appPtr->hotReloadAssets();
                    });
                });
                dispatch_source_set_cancel_handler(src, ^{ close(fd); });
                dispatch_resume(src);
                assetWatchers.push_back(src);
            }
        }
    }

    void stopAssetHotWatchers() {
        for (dispatch_source_t src : assetWatchers) {
            if (src) dispatch_source_cancel(src);
        }
        assetWatchers.clear();
        assetReloadQueued = false;
    }

    void hotReloadAssets() {
        refreshAvailableSkins();
        refreshAvailableModels();
        if (!activeSkinId.empty()) {
            const catmac::SkinMeta* m = findSkinMeta(activeSkinId);
            if (!m) {
                selectBuiltInCoat(coat);
            } else if (!spritePack.isLoaded() || spritePack.meta().sourceMtime != m->sourceMtime ||
                       spritePack.meta().rootDir != m->rootDir) {
                if (ensureActiveSkinLoaded() && !suspended && !closing) {
                    renderFrame(catmac::nowMs());
                }
            }
        } else if (!activeModelId.empty()) {
            const catmac::GlbModelMeta* mm = findModelMeta(activeModelId);
            if (!mm) {
                selectBuiltInCoat(coat);
            } else if (!glbEngine.isLoaded() || glbEngine.meta().filePath != mm->filePath) {
                if (ensureActiveModelLoaded() && !suspended && !closing) {
                    renderFrame(catmac::nowMs());
                }
            }
        }
    }

    void openSkinsFolder() {
        @autoreleasepool {
            std::string dir = catmac::MacSpritePack::userSkinsDir();
            NSString* nsDir = [NSString stringWithUTF8String:dir.c_str()];
            if (!nsDir) return;
            [[NSFileManager defaultManager] createDirectoryAtPath:nsDir
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:nil];
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:nsDir]];
        }
    }

    void openModelsFolder() {
        @autoreleasepool {
            std::string dir = catmac::MacGlbEngine::userModelsDir();
            NSString* nsDir = [NSString stringWithUTF8String:dir.c_str()];
            if (!nsDir) return;
            [[NSFileManager defaultManager] createDirectoryAtPath:nsDir
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:nil];
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:nsDir]];
        }
    }

    void applyCaptureVisibility() {
        if (metalActive) metalCatWin.setExcludeFromCapture(hideFromCapture);
        else catWin.setExcludeFromCapture(hideFromCapture);
        yarnWin.setExcludeFromCapture(hideFromCapture);
        cursorMgr.setExcludeFromCapture(hideFromCapture);
        for (auto& s : pawPool) {
            if (s.win.panel()) s.win.setExcludeFromCapture(hideFromCapture);
        }
    }

    bool hasActivePawprints() const {
        for (const auto& s : pawPool) if (s.active) return true;
        return false;
    }

    void releasePawBank() {
        for (auto& img : pawBank) {
            if (img) { CGImageRelease(img); img = nullptr; }
        }
        pawBankSizeVal = 0;
        pawBankScale = 0.0;
        pawBankDisplay = kCGNullDirectDisplay;
    }

    double pawprintBoxDip() const {
        return (sizeVal <= 55) ? 22.0 : (sizeVal <= 78 ? 26.0 : 32.0);
    }

    CGImageRef getPawprintImage(double angle, double scale, double boxDip) {
        if (pawBankSizeVal != sizeVal ||
            std::fabs(pawBankScale - backingScale) > 0.01 ||
            pawBankDisplay != curDisplayId) {
            releasePawBank();
            pawBankSizeVal = sizeVal;
            pawBankScale = backingScale;
            pawBankDisplay = curDisplayId;
        }
        double norm = std::fmod(angle, cat::TAU);
        if (norm < 0.0) norm += cat::TAU;
        int bin = static_cast<int>(std::lround(norm / cat::TAU * PAW_BANK_BINS)) % PAW_BANK_BINS;
        if (bin < 0) bin += PAW_BANK_BINS;
        if (pawBank[bin]) return pawBank[bin];

        int physSz = std::max(24, static_cast<int>(std::lround(boxDip * backingScale)));
        CGColorSpaceRef cs = catmac::MacLayeredSprite::copyDisplayColorSpace(activeCatPanel(), curDisplayId);
        if (!cs) cs = CGColorSpaceCreateDeviceRGB();
        CGBitmapInfo bi = static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Little) |
                          static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst);
        CGContextRef ctx = CGBitmapContextCreate(nullptr, static_cast<size_t>(physSz), static_cast<size_t>(physSz),
                                                 8, static_cast<size_t>(physSz) * 4, cs, bi);
        CGColorSpaceRelease(cs);
        if (!ctx) return nullptr;
        auto* px = static_cast<uint32_t*>(CGBitmapContextGetData(ctx));
        if (!px) { CGContextRelease(ctx); return nullptr; }
        std::memset(px, 0, static_cast<size_t>(physSz) * physSz * 4);
        cat::Canvas2D c;
        c.setScratch(&sharedScratch);
        c.resize(physSz, physSz, px);
        c.resetState();
        c.save();
        c.scale(backingScale, backingScale);
        double qAngle = static_cast<double>(bin) * (cat::TAU / PAW_BANK_BINS);
        cat::CatRig::drawPawprint(c, boxDip * 0.5, boxDip * 0.5, qAngle, scale);
        c.restore();
        CGImageRef img = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        pawBank[bin] = img;
        return img;
    }

    void clearPawprints(bool destroyPanels = false) {
        for (auto& s : pawPool) {
            s.active = false;
            s.lastAlpha = 0;
            if (destroyPanels) s.win.destroy();
            else s.win.setAlpha(0);
        }
        if (destroyPanels) releasePawBank();
    }

    void prewarmPawprints() {
        if (!showPawprints || usingSkin() || usingModel() || selfTest) return;
        NSInteger pawLevel = std::max<NSInteger>(1, activeCatLevel() - 1);
        for (auto& slot : pawPool) {
            if (!slot.win.panel()) {
                if (slot.win.create(pawLevel)) {
                    slot.win.setExcludeFromCapture(hideFromCapture);
                    if (curDisplayId != kCGNullDirectDisplay) slot.win.syncDisplayColorSpace(curDisplayId);
                }
            }
        }
        double boxDip = pawprintBoxDip();
        double sc = sizeVal / 100.0;
        for (int b = 0; b < PAW_BANK_BINS; ++b) {
            getPawprintImage(static_cast<double>(b) * (cat::TAU / PAW_BANK_BINS), sc, boxDip);
        }
    }

    void spawnPawprint(double dipX, double dipY, double angle, double scale, double now) {
        if (!showPawprints || suspended || closing) return;
        int slotIdx = -1;
        for (int i = 0; i < PAW_POOL_SIZE; ++i) {
            int cand = (pawNextIdx + i) % PAW_POOL_SIZE;
            if (!pawPool[cand].active) { slotIdx = cand; break; }
        }
        if (slotIdx < 0) slotIdx = pawNextIdx;
        pawNextIdx = (slotIdx + 1) % PAW_POOL_SIZE;

        auto& slot = pawPool[slotIdx];
        // Place pawprints one level below catWin/yarnWin so hardware window-level sorting keeps them
        // permanently behind the cat & yarn with ZERO per-footstep orderWindow WindowServer IPC!
        NSInteger pawLevel = std::max<NSInteger>(1, activeCatLevel() - 1);
        if (!slot.win.panel()) {
            if (!slot.win.create(pawLevel)) return;
            slot.win.setExcludeFromCapture(hideFromCapture);
            if (curDisplayId != kCGNullDirectDisplay) slot.win.syncDisplayColorSpace(curDisplayId);
        }
        slot.win.setLevel(pawLevel);

        double boxDip = pawprintBoxDip();
        CGImageRef img = getPawprintImage(angle, scale, boxDip);
        if (!img) return;

        slot.bornMs = now;
        slot.active = true;
        uint8_t initAlpha = static_cast<uint8_t>(std::lround(std::clamp(0.18 * (catAlpha / 255.0) * 120.0, 4.0, 128.0)));
        slot.win.presentCachedImage(img, monRect.left + dipX - boxDip * 0.5, monRect.top + dipY - boxDip * 0.5,
                                    boxDip, boxDip, backingScale, initAlpha);
        slot.lastAlpha = initAlpha;
    }

    void updatePawprints(double now) {
        if (!showPawprints) {
            if (hasActivePawprints()) clearPawprints(true);
            return;
        }
        double alphaCeiling = 136.0 * std::clamp(catAlpha / 255.0, 0.0, 1.0);
        for (auto& slot : pawPool) {
            if (!slot.active) continue;
            double age = now - slot.bornMs;
            if (age >= PAW_LIFE_MS || age < -50.0) {
                slot.active = false;
                slot.lastAlpha = 0;
                slot.win.setAlpha(0);
                continue;
            }
            double env = 1.0;
            if (age < 70.0) {
                double u = std::clamp(age / 70.0, 0.0, 1.0);
                env = u * u * (3.0 - 2.0 * u);
            } else if (age > 300.0) {
                double u = std::clamp((age - 300.0) / (PAW_LIFE_MS - 300.0), 0.0, 1.0);
                double rem = 1.0 - u;
                env = rem * rem * (1.0 + 0.35 * u);
            }
            uint8_t a = static_cast<uint8_t>(std::lround(std::clamp(env * alphaCeiling, 0.0, 148.0)));
            if (a <= 1) {
                if (age > 300.0) {
                    slot.active = false;
                    slot.lastAlpha = 0;
                    slot.win.setAlpha(0);
                }
                continue;
            }
            if (a != slot.lastAlpha) {
                slot.win.setAlpha(a);
                slot.lastAlpha = a;
            }
        }
    }

    void syncYarnZOrder(bool wantYarnInFront, bool force = false) {
        if (!yarnActive || !yarnWin.visible() || !activeCatVisible()) return;
        int wantState = wantYarnInFront ? 2 : 1;
        if (!force && wantState == yarnZState) return;
        yarnZState = wantState;
        NSPanel* catP = activeCatPanel();
        NSPanel* yarnP = yarnWin.panel();
        if (wantState == 1) {
            if (catP) yarnWin.placeBehindWindowNumber(catP.windowNumber);
        } else {
            if (yarnP) placeCatBehindWindowNumber(yarnP.windowNumber);
        }
    }

    bool isWandSettling() const {
        return cursorStyle == cat::CursorStyle::CatnipWand && !dragging &&
               (wandQx != 0 || wandQy != 0 ||
                std::fabs(wandBx) > 0.03 || std::fabs(wandBy) > 0.03 ||
                std::fabs(wandBvx) > 0.08 || std::fabs(wandBvy) > 0.08);
    }

    void updateWandBend(double dipX, double dipY, double dt, double now) {
        if (selfTest || suspended || dragging || cursorStyle != cat::CursorStyle::CatnipWand) {
            wandInited = false;
            return;
        }
        if (!wandInited) {
            wandInited = true;
            wandLastDipX = dipX;
            wandLastDipY = dipY;
            wandSmVx = wandSmVy = 0.0;
            return;
        }
        double invDt = 1.0 / std::max(dt, 0.004);
        double rawVx = std::clamp((dipX - wandLastDipX) * invDt, -4000.0, 4000.0);
        double rawVy = std::clamp((dipY - wandLastDipY) * invDt, -4000.0, 4000.0);
        wandLastDipX = dipX;
        wandLastDipY = dipY;

        double vf = 1.0 - std::exp(-dt / 0.035);
        wandSmVx += (rawVx - wandSmVx) * vf;
        wandSmVy += (rawVy - wandSmVy) * vf;

        double targetBx = std::tanh(wandSmVx / 620.0);
        double targetBy = std::tanh(wandSmVy / 620.0);
        if (std::fabs(wandSmVx) < 30.0) targetBx = 0.0;
        if (std::fabs(wandSmVy) < 30.0) targetBy = 0.0;

        constexpr double omega = 24.0;
        constexpr double zeta  = 0.46;
        int sub = std::max(1, static_cast<int>(std::ceil(dt / 0.008)));
        double sdt = dt / sub;
        for (int s = 0; s < sub; ++s) {
            double ax = omega * omega * (targetBx - wandBx) - 2.0 * zeta * omega * wandBvx;
            double ay = omega * omega * (targetBy - wandBy) - 2.0 * zeta * omega * wandBvy;
            wandBvx += ax * sdt;
            wandBvy += ay * sdt;
            wandBx = std::clamp(wandBx + wandBvx * sdt, -1.0, 1.0);
            wandBy = std::clamp(wandBy + wandBvy * sdt, -1.0, 1.0);
        }

        if (targetBx == 0.0 && std::fabs(wandBx) < 0.025 && std::fabs(wandBvx) < 0.08) {
            wandBx = 0.0; wandBvx = 0.0;
        }
        if (targetBy == 0.0 && std::fabs(wandBy) < 0.025 && std::fabs(wandBvy) < 0.08) {
            wandBy = 0.0; wandBvy = 0.0;
        }

        int nqx = std::clamp(static_cast<int>(std::lround(wandBx * cat::LaserCursor::QX_HALF)),
                             -cat::LaserCursor::QX_HALF, cat::LaserCursor::QX_HALF);
        int nqy = std::clamp(static_cast<int>(std::lround(wandBy * cat::LaserCursor::QY_HALF)),
                             -cat::LaserCursor::QY_HALF, cat::LaserCursor::QY_HALF);
        bool returningToRest = (nqx == 0 && nqy == 0 && (wandQx != 0 || wandQy != 0));
        if ((nqx != wandQx || nqy != wandQy) && (returningToRest || (now - wandLastSwapMs >= 32.0))) {
            wandQx = nqx;
            wandQy = nqy;
            wandLastSwapMs = now;
        }
    }

    void updateSpriteSizes() {
        SpriteBox box = spriteBoxForSize(sizeVal);
        int physCat = std::max(64, static_cast<int>(std::lround(box.dipSize * backingScale)));
        yarnWin.canvas().setScratch(&sharedScratch);
        if (!activeModelId.empty()) {
            if (!ensureActiveModelLoaded()) {
                bool wantMetal = preferMetal && metalAvailable;
                if (wantMetal != metalActive) swapActiveCatWindow(wantMetal);
            }
            if (metalActive) metalCatWin.ensureSize(physCat, physCat);
            else {
                catWin.canvas().setScratch(&sharedScratch);
                catWin.ensureSize(physCat, physCat);
            }
        } else if (!activeSkinId.empty()) {
            if (ensureActiveSkinLoaded()) {
                catWin.releaseSurface();
            } else {
                // Skin disappeared on disk -> recover gracefully back to built-in 3D cat
                bool wantMetal = preferMetal && metalAvailable;
                if (wantMetal != metalActive) swapActiveCatWindow(wantMetal);
                if (metalActive) metalCatWin.ensureSize(physCat, physCat);
                else {
                    catWin.canvas().setScratch(&sharedScratch);
                    catWin.ensureSize(physCat, physCat);
                }
            }
        } else if (metalActive) {
            metalCatWin.ensureSize(physCat, physCat);
        } else {
            catWin.canvas().setScratch(&sharedScratch);
            catWin.ensureSize(physCat, physCat);
        }
        if (yarnWin.visible()) {
            int physYarn = std::max(64, static_cast<int>(std::lround(box.yarnDip * backingScale)));
            yarnWin.ensureSize(physYarn, physYarn);
        }
        sharedScratch.shrinkTo(physCat, physCat);
    }

    bool updateMonitorFor(double cgX, double cgY, bool forceRefresh = false) {
        bool outside = (curDisplayId != kCGNullDirectDisplay) && !monRect.contains(cgX, cgY);
        if (!forceRefresh && !outside && curDisplayId != kCGNullDirectDisplay) return false;

        catmac::MonitorMetrics nm = catmac::queryMonitorForCgPoint(cgX, cgY);
        bool hadPrev = (curDisplayId != kCGNullDirectDisplay);
        catmac::CgRect oldRect = monRect;

        bool monChanged  = (!hadPrev || nm.displayId != curDisplayId);
        bool rectChanged = !nm.monRect.equals(monRect);
        bool workChanged = !nm.workRect.equals(workRect);
        bool dpiChanged  = (std::fabs(nm.backingScale - backingScale) > 1e-4);
        bool hzChanged   = (nm.refreshHz != monHz);

        if (!monChanged && !rectChanged && !dpiChanged && !hzChanged) {
            if (workChanged) workRect = nm.workRect;
            return false;
        }

        curDisplayId = nm.displayId;
        monRect = nm.monRect;
        workRect = nm.workRect;
        backingScale = nm.backingScale;
        monHz = nm.refreshHz;
        viewW = monRect.width();
        viewH = monRect.height();
        if (monChanged) {
            if (metalActive) metalCatWin.syncDisplayColorSpace(curDisplayId);
            else catWin.syncDisplayColorSpace(curDisplayId);
            yarnWin.syncDisplayColorSpace(curDisplayId);
            cursorMgr.syncDisplayColorSpace(curDisplayId);
            for (auto& s : pawPool) {
                if (s.win.panel()) s.win.syncDisplayColorSpace(curDisplayId);
            }
            releasePawBank();
        }
        if (monChanged || dpiChanged) {
            if (!selfTest) cursorMgr.prewarm(cursorStyle, backingScale);
        }
        updateSpriteSizes();

        if (ctrl) {
            if (hadPrev) {
                // macOS global CG coordinates are already in unified logical points (scale=1.0 between monitors)
                ctrl->remapMonitor(oldRect.left, oldRect.top, 1.0,
                                   monRect.left, monRect.top, 1.0,
                                   viewW, viewH);
            } else {
                ctrl->setBounds(viewW, viewH);
            }
        }
        if (yarnActive) {
            if (hadPrev) {
                double nyDipX = yarn.x + (oldRect.left - monRect.left);
                double nyDipY = yarn.z * cat::YarnBall::SE + (oldRect.top - monRect.top);
                yarn.x = nyDipX;
                yarn.z = nyDipY / cat::YarnBall::SE;
            }
            yarn.setBounds(0.0, viewW, 0.0, viewH, sizeVal / 100.0, false);
        }
        wandInited = false;
        return true;
    }

    void refreshDisplayMetrics(bool redrawIfChanged = true) {
        if (selfTest || closing) return;
        CGPoint pt = catmac::currentMouseCgPoint();
        bool changed = updateMonitorFor(pt.x, pt.y, true);
        if (changed && redrawIfChanged && !suspended) {
            double now = catmac::nowMs();
            hasPrevPt = false;
            pollPointer(pt.x, pt.y, now);
            renderFrame(now);
            armNextTimer(now);
        }
    }

    void ensureController(double dipX, double dipY, double now) {
        if (!ctrl) {
            ctrl = std::make_unique<cat::CatController>(dipX, dipY, sizeVal / 100.0, false);
            ctrl->setBounds(viewW, viewH);
            ctrl->setFollowSpeed(followSpeed);
            ctrl->setFunAnimations(funAnimations);
            lastTickMs = now - 16.0;
        }
    }

    void beginYarn(double dipX, double dipY) {
        double scale = sizeVal / 100.0;
        yarn.beginAt(dipX, dipY, viewW, viewH, scale);
        yarnActive = true;
        yarnHeld = true;
        yarnZState = 0;
        yarnGripTime = 0.0;
        yarnGrabbed = ctrl ? ctrl->grab(yarn.r * 1.45 / scale, yarn.r * cat::YarnBall::CE) : false;
        SpriteBox box = spriteBoxForSize(sizeVal);
        int physYarn = std::max(64, static_cast<int>(std::lround(box.yarnDip * backingScale)));
        yarnWin.canvas().setScratch(&sharedScratch);
        yarnWin.ensureSize(physYarn, physYarn);
    }

    void releaseYarn(double now) {
        if (!yarnHeld) return;
        if (ctrl) ctrl->drop();
        yarnHeld = false;
        yarnReleasedMs = now;
        yarn.releaseVelocity();
    }

    void beginFilePush() {
        fileDragging = true;
        filePushGrabbed = ctrl ? ctrl->grab(0.0, 0.0) : false;
    }

    void beginResizeTug() {
        resizeDragging = true;
        resizeTugGrabbed = ctrl ? ctrl->setResizeTug(true) : false;
    }

    void switchYarnToFilePush() {
        dragging = false;
        yarnHeld = false;
        yarnActive = false;
        yarnGrabbed = false;
        yarnZState = 0;
        yarnWin.hide(true);
        beginFilePush();
    }

    void switchYarnToResizeTug() {
        dragging = false;
        yarnHeld = false;
        yarnActive = false;
        yarnGrabbed = false;
        yarnZState = 0;
        yarnWin.hide(true);
        beginResizeTug();
    }

    void switchYarnToTextSelect() {
        dragging = false;
        if (yarnHeld && ctrl) ctrl->drop();
        yarnHeld = false;
        yarnActive = false;
        yarnGrabbed = false;
        yarnZState = 0;
        yarnWin.hide(true);
        textSelecting = true;
    }

    void cancelYarnImmediately() {
        dragging = false;
        if ((yarnHeld || fileDragging || resizeDragging) && ctrl) ctrl->drop();
        fileDragging = false;
        filePushGrabbed = false;
        resizeDragging = false;
        resizeTugGrabbed = false;
        dragResizeKind = -1;
        yarnHeld = false;
        yarnActive = false;
        yarnGrabbed = false;
        yarnZState = 0;
        yarnWin.hide(true);
    }

    void releaseBallFromInput(double cgX, double cgY, double now) {
        hasOrigin = false;
        dragSeenHwDown = false;
        dragFromHook = false;
        dragOriginIsFileArea = false;
        dragOriginIsResizeBorder = false;
        dragResizeKind = -1;
        dragOriginIsText = false;
        textSelecting = false;
        suppressYarnThisDrag = false;
        if (resizeDragging) {
            resizeDragging = false;
            resizeTugGrabbed = false;
            if (ctrl) ctrl->setResizeTug(false);
        }
        if (fileDragging) {
            fileDragging = false;
            filePushGrabbed = false;
            if (ctrl) ctrl->drop();
        }
        if (!dragging) return;
        dragging = false;
        updateMonitorFor(cgX, cgY);
        double dipX = cgX - monRect.left;
        double dipY = cgY - monRect.top;
        ensureController(dipX, dipY, now);
        ctrl->pointerMove(dipX, dipY, now);
        releaseYarn(now);
    }

    bool shouldSuppressYarnDrag(bool activeFileDrag) const {
        if (yarnMode == YarnMode::Disabled) return true;
        if (yarnMode == YarnMode::HideOnFileDrag) return activeFileDrag;
        return false;
    }

    bool isActiveFileDragNow() const {
        return catmac::isActiveFileDragSince(dragPbCountAtDown, dragOriginIsFileArea);
    }

    void onLeftButtonDown(double cgX, double cgY, double now, bool fromHook = true) {
        if (!selfTest) cursorMgr.onMouseClick(now);
        updateMonitorFor(cgX, cgY);
        double dipX = cgX - monRect.left;
        double dipY = cgY - monRect.top;
        ensureController(dipX, dipY, now);
        lastMoveMs = now;

        hasOrigin = true;
        dragOriginX = cgX;
        dragOriginY = cgY;
        dragDownMs = now;
        dragFromHook = fromHook;
        bool hwDown = selfTest ? (selfTestLeftDown >= 0 ? selfTestLeftDown > 0 : true)
                               : catmac::isLeftMouseButtonDown();
        dragSeenHwDown = (!fromHook) || hwDown;
        dragPbCountAtDown = selfTest ? 0 : catmac::getDragPasteboardChangeCount();
        curSysCursor = selfTest ? catmac::SystemCursorState{true, false, false, -1}
                                : cursorMgr.classifySystemCursor();
        int borderKind = curSysCursor.resizeKind;
        if (borderKind < 0 && !curSysCursor.isArrow && !curSysCursor.isText && !selfTest) {
            borderKind = catmac::detectWindowResizeBorderAt(cgX, cgY);
        }
        dragOriginIsResizeBorder = (borderKind >= 0);
        dragResizeKind = borderKind;
        dragOriginIsText = (!dragOriginIsResizeBorder && fadeOnTextSelect) ? curSysCursor.isText : false;
        dragOriginIsFileArea = (!dragOriginIsResizeBorder && !dragOriginIsText && !selfTest &&
                                yarnMode == YarnMode::HideOnFileDrag)
                                   ? catmac::isFileDragOrigin(cgX, cgY) : false;
        textSelecting = false;
        suppressYarnThisDrag = false;
        ctrl->press(cat::PawSide::Left, dipX, dipY, now);
        if (usingSkin()) spritePack.onPointerClick(now);
        if (usingModel()) glbEngine.onPointerClick(now);
    }

    void handleMouseEvents(double now) {
        MouseEventItem ev{};
        bool woke = false;
        while (mouseRing.pop(ev)) {
            if (suspended || closing || menuOpen) continue;
            woke = true;
            updateMonitorFor(ev.cgX, ev.cgY);
            double dipX = ev.cgX - monRect.left;
            double dipY = ev.cgY - monRect.top;
            ensureController(dipX, dipY, now);
            lastMoveMs = now;

            switch (ev.kind) {
                case MouseEvKind::LeftDown:
                    lastHookClickMs = now;
                    prevLeftBtnDown = true;
                    if (hasOrigin && !dragFromHook && (now - dragDownMs < 150.0)) {
                        dragFromHook = true;
                    } else {
                        if (hasOrigin) releaseBallFromInput(ev.cgX, ev.cgY, now);
                        onLeftButtonDown(ev.cgX, ev.cgY, now, true);
                    }
                    break;
                case MouseEvKind::LeftUp:
                    lastHookClickMs = now;
                    prevLeftBtnDown = false;
                    cursorMgr.onMouseClick(now);
                    releaseBallFromInput(ev.cgX, ev.cgY, now);
                    break;
                case MouseEvKind::RightDown:
                    lastHookClickMs = now;
                    prevRightBtnDown = true;
                    cursorMgr.onMouseClick(now);
                    ctrl->press(cat::PawSide::Right, dipX, dipY, now);
                    if (usingSkin()) spritePack.onPointerClick(now);
                    if (usingModel()) glbEngine.onPointerClick(now);
                    break;
                case MouseEvKind::MiddleDown:
                    lastHookClickMs = now;
                    prevMiddleBtnDown = true;
                    cursorMgr.onMouseClick(now);
                    ctrl->press(cat::PawSide::Both, dipX, dipY, now);
                    if (usingSkin()) spritePack.onPointerClick(now);
                    if (usingModel()) glbEngine.onPointerClick(now);
                    break;
                case MouseEvKind::Scroll:
                    ctrl->scroll(ev.dx, ev.dy, now);
                    break;
            }
        }
        if (woke && inLowPowerTier.load(std::memory_order_relaxed)) {
            inLowPowerTier.store(false, std::memory_order_relaxed);
            wakeSignaled.store(false, std::memory_order_relaxed);
            armNextTimer(now);
        }
    }

    void pollPointer(double cgX, double cgY, double now) {
        // Zero-permission hardware mouse button edge detection guarantees drags/clicks ALWAYS work
        // even if TCC / Secure Input / Input Monitoring blocks CGEventTap or NSEvent global monitor!
        bool leftBtnDown = selfTest ? (selfTestLeftDown >= 0 ? selfTestLeftDown > 0 : hasOrigin)
                                    : catmac::isLeftMouseButtonDown();
        if (!selfTest) {
            if (leftBtnDown && !prevLeftBtnDown) {
                prevLeftBtnDown = true;
                cursorMgr.onMouseClick(now);
                if (!hasOrigin && !menuOpen) {
                    onLeftButtonDown(cgX, cgY, now, false);
                }
            } else if (!leftBtnDown && prevLeftBtnDown) {
                prevLeftBtnDown = false;
                cursorMgr.onMouseClick(now);
            }

            // Right/middle buttons already arrive via EventTap/globalMonitor; poll fallback at 30Hz (saves 240 HID syscalls/s!)
            if (!eventTapRunning && (now - lastAuxBtnPollMs >= 33.0)) {
                lastAuxBtnPollMs = now;
                bool rightDown = catmac::isRightMouseButtonDown();
                if (rightDown && !prevRightBtnDown && (now - lastHookClickMs > 80.0) && !menuOpen) {
                    updateMonitorFor(cgX, cgY);
                    double dipX = cgX - monRect.left, dipY = cgY - monRect.top;
                    ensureController(dipX, dipY, now);
                    cursorMgr.onMouseClick(now);
                    ctrl->press(cat::PawSide::Right, dipX, dipY, now);
                    if (usingSkin()) spritePack.onPointerClick(now);
                    if (usingModel()) glbEngine.onPointerClick(now);
                }
                prevRightBtnDown = rightDown;

                bool midDown = catmac::isMiddleMouseButtonDown();
                if (midDown && !prevMiddleBtnDown && (now - lastHookClickMs > 80.0) && !menuOpen) {
                    updateMonitorFor(cgX, cgY);
                    double dipX = cgX - monRect.left, dipY = cgY - monRect.top;
                    ensureController(dipX, dipY, now);
                    cursorMgr.onMouseClick(now);
                    ctrl->press(cat::PawSide::Both, dipX, dipY, now);
                    if (usingSkin()) spritePack.onPointerClick(now);
                    if (usingModel()) glbEngine.onPointerClick(now);
                }
                prevMiddleBtnDown = midDown;
            }
        }

        if (hasOrigin) {
            if (leftBtnDown) dragSeenHwDown = true;
            if (dragSeenHwDown && !leftBtnDown) {
                releaseBallFromInput(cgX, cgY, now);
            } else if (dragging) {
                if (!selfTest) curSysCursor = cursorMgr.classifySystemCursor();
                if (curSysCursor.resizeKind >= 0) {
                    dragResizeKind = curSysCursor.resizeKind;
                    suppressYarnThisDrag = true;
                    switchYarnToResizeTug();
                } else if (fadeOnTextSelect && curSysCursor.isText) {
                    suppressYarnThisDrag = true;
                    switchYarnToTextSelect();
                } else if (!selfTest && yarnMode == YarnMode::HideOnFileDrag && isActiveFileDragNow()) {
                    suppressYarnThisDrag = true;
                    switchYarnToFilePush();
                }
            } else if (!fileDragging && !resizeDragging && !textSelecting && !suppressYarnThisDrag) {
                double dx = cgX - dragOriginX;
                double dy = cgY - dragOriginY;
                double distSq = dx * dx + dy * dy;
                bool activeResize = dragOriginIsResizeBorder;
                bool activeTextSel = (!activeResize && fadeOnTextSelect && dragOriginIsText);
                bool activeDrag = (!selfTest && !activeResize && !activeTextSel && yarnMode == YarnMode::HideOnFileDrag)
                                      ? isActiveFileDragNow() : false;

                if (activeResize && distSq >= 4.0) {
                    suppressYarnThisDrag = true;
                    updateMonitorFor(cgX, cgY);
                    double dipX = cgX - monRect.left;
                    double dipY = cgY - monRect.top;
                    ensureController(dipX, dipY, now);
                    ctrl->pointerMove(dipX, dipY, now);
                    beginResizeTug();
                } else if (activeTextSel && distSq >= 4.0) {
                    textSelecting = true;
                    suppressYarnThisDrag = true;
                } else if (activeDrag) {
                    suppressYarnThisDrag = true;
                    updateMonitorFor(cgX, cgY);
                    double dipX = cgX - monRect.left;
                    double dipY = cgY - monRect.top;
                    ensureController(dipX, dipY, now);
                    ctrl->pointerMove(dipX, dipY, now);
                    beginFilePush();
                } else if (distSq >= 9.0) {
                    if (shouldSuppressYarnDrag(false)) {
                        suppressYarnThisDrag = true;
                        updateMonitorFor(cgX, cgY);
                        double dipX = cgX - monRect.left;
                        double dipY = cgY - monRect.top;
                        ensureController(dipX, dipY, now);
                        ctrl->pointerMove(dipX, dipY, now);
                        beginFilePush();
                    } else {
                        bool pastGrace = !dragOriginIsFileArea || distSq >= 100.0 || (now - dragDownMs >= 90.0);
                        if (pastGrace) {
                            dragging = true;
                            updateMonitorFor(cgX, cgY);
                            double dipX = cgX - monRect.left;
                            double dipY = cgY - monRect.top;
                            ensureController(dipX, dipY, now);
                            ctrl->pointerMove(dipX, dipY, now);
                            beginYarn(dipX, dipY);
                        }
                    }
                }
            }
        }

        if (!hasPrevPt || std::fabs(prevCgX - cgX) > 0.05 || std::fabs(prevCgY - cgY) > 0.05) {
            hasPrevPt = true;
            prevCgX = cgX;
            prevCgY = cgY;
            lastMoveMs = now;
            updateMonitorFor(cgX, cgY);
            double dipX = cgX - monRect.left;
            double dipY = cgY - monRect.top;
            ensureController(dipX, dipY, now);
            ctrl->setScale(sizeVal / 100.0);
            ctrl->pointerMove(dipX, dipY, now);
        }

        // Zero-keyboard-hook clipboard copy & Cmd+V paste detection
        if (!selfTest && funAnimations && ctrl) {
            if (now - lastClipPollMs >= 120.0) {
                lastClipPollMs = now;
                NSInteger pb = catmac::getGeneralPasteboardChangeCount();
                if (pb != lastGenPbCount) {
                    lastGenPbCount = pb;
                    ctrl->onClipboardCopy(now);
                }
            }
            bool copyDown = false, pasteDown = false;
            catmac::pollClipboardShortcuts(copyDown, pasteDown);
            if (copyDown && !prevCmdCopyDown) ctrl->onClipboardCopy(now);
            if (pasteDown && !prevCmdPasteDown) ctrl->onClipboardPaste(now);
            prevCmdCopyDown = copyDown;
            prevCmdPasteDown = pasteDown;
        } else {
            prevCmdCopyDown = false;
            prevCmdPasteDown = false;
        }
    }

    void renderFrame(double now) {
        if (suspended || closing || !ctrl) return;
        if (fpsStartMs == 0.0) fpsStartMs = now;
        if (now > fpsStartMs + 500.0) {
            fpsFrames++;
            fpsWorstMs = std::max(fpsWorstMs, now - lastTickMs);
            if (now > fpsStartMs + 3500.0) {
                lastLiveFps = 1000.0 * fpsFrames / (now - fpsStartMs - 500.0);
                lastLiveWorstMs = fpsWorstMs;
                char tip[128];
                std::snprintf(tip, sizeof(tip),
                              useEnglish() ? "CatCursor · fps %.1f worstMs %.1f"
                                           : "猫猫光标 · fps %.1f worstMs %.1f",
                              lastLiveFps, lastLiveWorstMs);
                trayMenu.updateTooltip(tip);
                fpsStartMs = now;
                fpsFrames = 0;
                fpsWorstMs = 0.0;
            }
        }

        double frameStartMs = catmac::nowMs();
        double dt = std::clamp((now - lastTickMs) / 1000.0, 0.001, 0.05);
        lastTickMs = now;

        ctrl->setScale(sizeVal / 100.0);
        ctrl->setFunAnimations(funAnimations);

        // O(1) seed-gated global system cursor check (I-beam, resize border, busy wait)
        if (!selfTest) {
            curSysCursor = cursorMgr.classifySystemCursor();
        }

        // 1) Low-frequency busy wait cursor check -> seated Loading spinner
        if (!selfTest && funAnimations && (now - lastBusyPollMs >= 250.0)) {
            lastBusyPollMs = now;
            if (curSysCursor.isBusy) {
                if (busySinceMs == 0.0) busySinceMs = now;
                ctrl->setSystemLoading(now - busySinceMs >= 150.0);
            } else {
                busySinceMs = 0.0;
                ctrl->setSystemLoading(false);
            }
        } else if (!funAnimations) {
            busySinceMs = 0.0;
            ctrl->setSystemLoading(false);
        }

        const auto& p = ctrl->update(dt, now);

        // 7) Dock edge perch check: if cursor rests near bottom Dock edge, dangle tail!
        if (!selfTest && funAnimations && (monRect.bottom - workRect.bottom) >= 16.0) {
            double workBottomDip = workRect.bottom - monRect.top;
            bool nearBottomDock = (std::fabs(p.hotY - workBottomDip) <= 55.0) && (p.hotY <= workBottomDip + 22.0);
            ctrl->setEdgePerch(nearBottomDock);
        } else if (!selfTest) {
            ctrl->setEdgePerch(false);
        }

        // 9) Outer left/right physical screen edge check for upright WallStretch (zero false triggers on multi-monitor seams!)
        if (!selfTest && funAnimations) {
            int wallSide = 0;
            bool hasHeadroom = (p.y >= 140.0 * p.scale);
            if (hasHeadroom) {
                double edgeZone = std::max(54.0, 68.0 * p.scale);
                bool nearLeft  = (p.hotX <= edgeZone) && (p.x <= edgeZone + 48.0 * p.scale);
                bool nearRight = (p.hotX >= viewW - edgeZone) && (p.x >= viewW - edgeZone - 48.0 * p.scale);
                if (nearLeft || nearRight) {
                    double probeY = std::clamp(monRect.top + p.y, monRect.top + 10.0, monRect.bottom - 10.0);
                    if (nearLeft) {
                        if (!catmac::hasDisplayAtCgPoint(monRect.left - 16.0, probeY)) wallSide = -1;
                    } else if (nearRight) {
                        if (!catmac::hasDisplayAtCgPoint(monRect.right + 16.0, probeY)) wallSide = 1;
                    }
                }
            }
            ctrl->setWallEdge(wallSide);
        } else if (!selfTest) {
            ctrl->setWallEdge(0);
        }

        updateWandBend(p.hotX, p.hotY, dt, now);

        // Low-frequency (80ms) I-beam + active typing + visible IME candidate bar check (zero keyboard hook!)
        if (!selfTest && (now - lastTextPollMs >= 80.0)) {
            lastTextPollMs = now;
            if (fadeOnTextSelect) {
                if (curSysCursor.isText) {
                    textLeftSinceMs = 0.0;
                    if (textHoverSinceMs == 0.0) textHoverSinceMs = now;
                    if (now - textHoverSinceMs >= 160.0) textHoverActive = true;
                } else {
                    textHoverSinceMs = 0.0;
                    if (textHoverActive) {
                        if (textLeftSinceMs == 0.0) textLeftSinceMs = now;
                        if (now - textLeftSinceMs >= 240.0) textHoverActive = false;
                    }
                }
            } else {
                textHoverSinceMs = textLeftSinceMs = 0.0;
                textHoverActive = false;
                textSelecting = false;
            }

            lastKeySec = catmac::secondsSinceLastKeyDown();
            typingActive = (lastKeySec < 1.4) && ((now - lastMoveMs) > 150.0);
            if (lastKeySec < 3.0 || activeIme.visible) {
                if (bgPollQueue && !imePollInFlight.exchange(true, std::memory_order_acq_rel)) {
                    dispatch_async(bgPollQueue, ^{
                        catmac::ImeWindowInfo info = catmac::findVisibleImeCandidateWindow();
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (g_app && !g_app->closing) {
                                g_app->activeIme = info;
                            }
                            if (g_app) g_app->imePollInFlight.store(false, std::memory_order_release);
                        });
                    });
                }
            }
        } else if (!fadeOnTextSelect) {
            textHoverSinceMs = textLeftSinceMs = 0.0;
            textHoverActive = false;
            textSelecting = false;
        }

        // Dynamic Z-order yield behind visible IME candidate windows (e.g. Apple Pinyin SCIM at layer 1..25)
        const NSInteger baseSpriteLevel = kCGStatusWindowLevel + 1;
        if (!selfTest) {
            NSInteger targetLevel = (activeIme.visible && activeIme.layer > 0 && activeIme.layer <= baseSpriteLevel)
                                        ? std::max<NSInteger>(1, activeIme.layer - 1)
                                        : baseSpriteLevel;
            bool levelChanged = (activeCatLevel() != targetLevel);
            setCatLevel(targetLevel);
            yarnWin.setLevel(targetLevel);
            if (levelChanged) {
                NSInteger pawLevel = std::max<NSInteger>(1, targetLevel - 1);
                for (auto& s : pawPool) {
                    if (s.win.panel()) s.win.setLevel(pawLevel);
                }
            }
        }

        double hotCgX = monRect.left + p.hotX;
        double hotCgY = monRect.top + p.hotY;
        double catCgX = monRect.left + p.x;
        double catCgY = monRect.top + p.y;
        catmac::CgRect catBodyRect{
            catCgX - 60.0 * p.scale, catCgY - 84.0 * p.scale,
            catCgX + 60.0 * p.scale, catCgY + 28.0 * p.scale
        };
        bool imeOverlapCat = !selfTest && activeIme.visible &&
                             catmac::rectsOverlapExpanded(catBodyRect, activeIme.bounds, 16.0);
        bool imeOverlapWand = !selfTest && activeIme.visible &&
                              (lastKeySec < 2.0 && (now - lastMoveMs) > 120.0) &&
                              catmac::rectsOverlapExpanded({hotCgX - 18.0, hotCgY - 18.0, hotCgX + 18.0, hotCgY + 18.0},
                                                           activeIme.bounds, 10.0);

        // 1) Floating cursor overlay update (optional legacy 2-tx diagnostic mode only)
        if (enableProfile) {
            lastProf = {};
            lastProf.state = p.state;
        }
        if (!selfTest && separateCursorFlush) {
            double tCur0 = enableProfile ? catmac::nowMs() : 0.0;
            CGPoint freshCursorPt = catmac::currentMouseCgPoint();
            int activeResizeKind = resizeDragging ? std::max(0, dragResizeKind) : curSysCursor.resizeKind;
            uint8_t wandAlpha = imeOverlapWand ? 0 : 255;
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            cursorMgr.update(dragging, cursorStyle, wandQx, wandQy, activeResizeKind,
                             freshCursorPt.x, freshCursorPt.y, backingScale, now, wandAlpha);
            [CATransaction commit];
            [CATransaction flush];
            if (enableProfile) lastProf.cursorMs = catmac::nowMs() - tCur0;
        }

        // 2) Batch cat, yarn, pawprints, and late-sampled cursor overlay into ONE atomic CoreAnimation transaction
        // per VSync (single WindowServer Mach IPC + atomic presentsWithTransaction sync + freshest pointer coords!)
        [CATransaction begin];
        [CATransaction setDisableActions:YES];

        // Subpixel-exact DIP top-left of the size-adaptive cat sprite window
        SpriteBox box = spriteBoxForSize(sizeVal);
        double idealX = std::round(p.x) - box.anchorX;
        double idealY = std::round(p.y) - box.anchorY;

        cat::CatRig::DrawOpts opts;
        opts.x = p.x;
        opts.y = p.y;
        opts.scale = p.scale;
        opts.coat = coat;
        opts.hasView = true;
        opts.view[0] = 0.0; opts.view[1] = 0.0; opts.view[2] = viewW; opts.view[3] = viewH;
        opts.showPawPads = showPawPads;
        opts.clipNoteAlpha = p.clipNoteAlpha;
        opts.clipNoteToss = p.clipNoteToss;

        // Smooth hardware-alpha fade matching Windows (text hover/select) + macOS typing/IME protection,
        // capped by the user's global opacity ceiling (cat & yarn follow it; cursor wand stays 100% crisp).
        double maxGlobalAlpha = 255.0 * (std::clamp(opacityPct, 20, 100) / 100.0);
        double contextAlpha = imeOverlapCat      ? 32.0   // ~12% sheer when overlapping IME candidates
                            : (!fadeOnTextSelect) ? 255.0
                            : textSelecting       ? 58.0   // ~23% during active text drag-selection
                            : typingActive        ? 78.0   // ~31% while actively typing on keyboard
                            : textHoverActive     ? 125.0  // ~49% while hovering/editing text
                                                  : 255.0;
        catAlphaTarget = std::min(maxGlobalAlpha, contextAlpha);
        double alphaTau = (imeOverlapCat || textSelecting) ? 0.045 : 0.085;
        catAlpha += (catAlphaTarget - catAlpha) * (1.0 - std::exp(-dt / alphaTau));
        if (std::fabs(catAlpha - catAlphaTarget) < 0.6) catAlpha = catAlphaTarget;
        uint8_t presentAlpha = static_cast<uint8_t>(std::lround(std::clamp(catAlpha, 24.0, 255.0)));

        if (usingModel()) {
            bool isDragPose = dragging || fileDragging || resizeDragging;
            glbEngine.stepAnimation(p, dt, now, isDragPose);
            double glbIdealX = std::round(p.x) - box.dipSize * 0.5;
            double glbIdealY = std::round(p.y) - box.dipSize * catmac::MacGlbEngine::kFootAnchorY;
            metalCatWin.renderAndPresentGlb(glbEngine,
                                            monRect.left + glbIdealX, monRect.top + glbIdealY,
                                            box.dipSize, box.dipSize, backingScale, sizeVal, presentAlpha);
        } else if (usingSkin()) {
            double hopOffY = 0.0;
            bool isDragPose = dragging || fileDragging || resizeDragging;
            double lookDx = p.hotX - p.x;
            double lookDy = p.hotY - (p.y - 44.0 * p.scale);
            bool cursorRecent = (now - lastMoveMs) < 2800.0;
            CGImageRef skinImg = spritePack.stepAndGetFrame(p, dt, now, isDragPose, hopOffY,
                                                            lookDx, lookDy, cursorRecent);
            if (skinImg) {
                double skinDip = static_cast<double>(spritePack.boxDip());
                double skinIdealX = std::round(p.x) - skinDip * 0.5;
                double skinIdealY = std::round(p.y) - skinDip * spritePack.meta().anchorY + hopOffY;
                catWin.presentCachedImage(skinImg, monRect.left + skinIdealX, monRect.top + skinIdealY,
                                          skinDip, skinDip, backingScale, presentAlpha);
            }
        } else if (metalActive) {
            int physCat = std::max(64, static_cast<int>(std::lround(box.dipSize * backingScale)));
            cat::CatRig::SolvedRig solved = rig.solvePose(p.pose, coat);
            cat::CatMetalScene scene = cat::CatRig::packMetalScene(
                solved, p.pose, opts, physCat, physCat, backingScale, idealX, idealY, true);
            metalCatWin.renderAndPresent(scene, p.pose, solved, opts, rig, &sharedScratch,
                                         idealX, idealY,
                                         monRect.left + idealX, monRect.top + idealY,
                                         box.dipSize, box.dipSize, backingScale, presentAlpha,
                                         enableProfile ? &lastProf.metal : nullptr);
        } else {
            auto& ctx = catWin.canvas();
            ctx.resetState();
            ctx.clear();
            ctx.save();
            ctx.scale(backingScale, backingScale);
            ctx.translate(-idealX, -idealY);
            rig.draw(ctx, p.pose, opts);
            ctx.restore();
            catWin.present(monRect.left + idealX, monRect.top + idealY,
                           box.dipSize, box.dipSize, backingScale, presentAlpha);
        }
        if (!selfTest && activeIme.visible && activeIme.layer == activeCatLevel() && activeIme.windowNumber > 0) {
            placeCatBehindWindowNumber(activeIme.windowNumber);
        }

        if (fileDragging && !filePushGrabbed) {
            filePushGrabbed = ctrl->grab(0.0, 0.0);
        }
        if (resizeDragging && !resizeTugGrabbed) {
            resizeTugGrabbed = ctrl->setResizeTug(true);
        }

        // Lazy-allocated Yarn Ball sprite window with 3D depth-sorted Z-order & hysteresis
        if (yarnActive) {
            if (yarnHeld) {
                if (!yarnGrabbed) yarnGrabbed = ctrl->grab(yarn.r * 1.45 / p.scale, yarn.r * cat::YarnBall::CE);
                yarnGripTime += dt;
                double g = p.grip.valid ? p.grip.g : 0.0;
                double angle = p.pose.root.yaw;
                double hx = p.hotX, hy = p.hotY + yarn.r * cat::YarnBall::CE;
                double gx = p.grip.valid ? p.grip.x : 0.0;
                double gy = p.grip.valid ? p.grip.y : 0.0;
                double tx = hx + g * (gx + std::sin(angle) * yarn.r * 0.85 - hx);
                double ty = hy + g * (gy + std::cos(angle) * yarn.r * 0.85 * cat::YarnBall::SE - hy);
                double blend = std::max(1.0 - std::exp(-dt / 0.035), std::min(1.0, yarnGripTime / 0.3));
                yarn.carry(yarn.x + (tx - yarn.x) * blend,
                           yarn.z + (ty / cat::YarnBall::SE - yarn.z) * blend, dt);
            } else if (now - yarnReleasedMs >= 900.0) {
                yarnActive = false;
                yarnZState = 0;
                yarnWin.hide(true); // free bitmap buffer immediately when not dragging
            }
            if (yarnActive) {
                yarn.step(dt, yarnHeld);
                double yarnGroundY = yarn.z * cat::YarnBall::SE;
                double halfY = box.yarnDip * 0.5;
                double yIdealX = std::round(yarn.x) - halfY;
                double yIdealY = std::round(yarnGroundY) - halfY;

                auto& yctx = yarnWin.canvas();
                yctx.resetState();
                yctx.clear();
                yctx.save();
                yctx.scale(backingScale, backingScale);
                yctx.translate(-yIdealX, -yIdealY);
                yarn.draw(yctx);
                yctx.restore();

                bool wasVisible = yarnWin.visible();
                double op = yarnHeld ? 1.0 : std::clamp((900.0 - (now - yarnReleasedMs)) / 500.0, 0.0, 1.0);
                uint8_t yarnAlpha = static_cast<uint8_t>(std::lround(std::clamp(op * catAlpha, 0.0, 255.0)));
                yarnWin.present(monRect.left + yIdealX, monRect.top + yIdealY,
                                box.yarnDip, box.yarnDip, backingScale, yarnAlpha);

                double splitY = p.y + yarn.r * 0.35;
                bool wantYarnInFront = (yarnZState == 2) ? (yarnGroundY > splitY - 2.5)
                                                         : (yarnGroundY > splitY + 2.5);
                syncYarnZOrder(wantYarnInFront, !wasVisible);
            }
        }

        // Scheme B real screen-anchored walking pawprints (spawn on exact touchdown, hardware-alpha fade)
        if (showPawprints && !usingSkin() && !usingModel() && p.footprintCount > 0 && !textSelecting && !typingActive && !imeOverlapCat) {
            for (int fi = 0; fi < p.footprintCount; ++fi) {
                const auto& fp = p.footprints[fi];
                spawnPawprint(fp.x, fp.y, fp.angle, fp.scale, now);
            }
        }
        updatePawprints(now);

        // Late-sample freshest hardware mouse position right before committing the single VSync transaction
        // so cursor overlay latency is minimal without paying a second WindowServer Mach IPC roundtrip!
        if (!selfTest && !separateCursorFlush) {
            double tC2 = enableProfile ? catmac::nowMs() : 0.0;
            CGPoint freshCursorPt = catmac::currentMouseCgPoint();
            int activeResizeKind = resizeDragging ? std::max(0, dragResizeKind) : curSysCursor.resizeKind;
            uint8_t wandAlpha = imeOverlapWand ? 0 : 255;
            cursorMgr.update(dragging, cursorStyle, wandQx, wandQy, activeResizeKind,
                             freshCursorPt.x, freshCursorPt.y, backingScale, now, wandAlpha);
            if (enableProfile) lastProf.cursorMs = catmac::nowMs() - tC2;
        }

        double tCom0 = enableProfile ? catmac::nowMs() : 0.0;
        [CATransaction commit];
        if (enableProfile) {
            lastProf.catCommitMs = catmac::nowMs() - tCom0;
            lastProf.totalMs = catmac::nowMs() - frameStartMs;
        }

        if (now - lastTopmostMs > 2500.0 && !menuOpen) {
            lastTopmostMs = now;
            reassertTopmost();
        }

        drawn = true;
        double renderElapsed = catmac::nowMs() - frameStartMs;
        if (renderElapsed >= 0.0 && renderElapsed < 100.0) {
            avgRenderMs = avgRenderMs * 0.9 + renderElapsed * 0.1;
        }
    }

    void reassertTopmost() {
        if (suspended || closing || menuOpen) return;
        if (!activeIme.visible) {
            if (yarnActive && yarnWin.visible()) {
                if (yarnZState == 2) {
                    yarnWin.ensureTopmost();
                    if (yarnWin.panel()) placeCatBehindWindowNumber(yarnWin.panel().windowNumber);
                } else {
                    ensureCatTopmost();
                    if (activeCatPanel()) yarnWin.placeBehindWindowNumber(activeCatPanel().windowNumber);
                }
            } else {
                ensureCatTopmost();
            }
        }
        cursorMgr.ensureTopmost();
    }

    void armNextTimer(double now, CFAbsoluteTime tickStartSec = 0.0) {
        (void)tickStartSec;
        if (!displayLink || suspended || closing) return;
        bool alphaFading = (std::fabs(catAlpha - catAlphaTarget) > 1.5);
        bool pawFading = hasActivePawprints();
        int tier = (ctrl && !yarnActive && !isWandSettling() && !alphaFading &&
                    !cursorMgr.isClickWatchActive(now) && (now - lastMoveMs > 350.0))
                       ? ctrl->motionTier() : 0;
        if (pawFading && tier > 1) tier = 1;

        // Always snap to clean integer divisors of monitor refresh rate (120 / 60 / 30) with hysteresis
        // so we NEVER run at non-divisor rates (like 54Hz on a 60Hz display) that cause beat-frequency judder!
        int monitorCap = (monHz >= 100) ? 120 : 60;
        int budgetHz = monitorCap;
        if (monitorCap >= 120) {
            if (!budgetThrottled && avgRenderMs > 7.0) budgetThrottled = true;
            else if (budgetThrottled && avgRenderMs < 4.8) budgetThrottled = false;
            budgetHz = budgetThrottled ? 60 : 120;
        } else {
            if (!budgetThrottled && avgRenderMs > 13.0) budgetThrottled = true;
            else if (budgetThrottled && avgRenderMs < 9.5) budgetThrottled = false;
            budgetHz = budgetThrottled ? 30 : 60;
        }

        int activeHz = (fpsCap > 0) ? std::min(fpsCap, monitorCap) : budgetHz;
        int idleMinHz = (!eventTapRunning && cursorStyle != cat::CursorStyle::SystemNative) ? 60 : 30;
        int targetHz = (fpsCap == 120) ? activeHz
                     : (tier == 2) ? std::min(idleMinHz, activeHz)
                     : (tier == 1) ? std::min(60, activeHz)
                                   : activeHz;
        lastTargetHz = targetHz;
        bool lowPower = (targetHz < activeHz);
        inLowPowerTier.store(lowPower, std::memory_order_relaxed);
        if (!lowPower) wakeSignaled.store(false, std::memory_order_relaxed);

        if (targetHz != lastDisplayLinkHz) {
            displayLink.preferredFrameRateRange = CAFrameRateRangeMake(
                static_cast<float>(targetHz),
                static_cast<float>(targetHz),
                static_cast<float>(targetHz));
            lastDisplayLinkHz = targetHz;
        }
        if (displayLink.paused) displayLink.paused = NO;
    }

    void updateAppNap(bool active) {
        if (selfTest) return;
        if (active && !napActivity) {
            napActivity = [[NSProcessInfo processInfo]
                beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                                  reason:@"CatCursor smooth desktop animation"];
        } else if (!active && napActivity) {
            [[NSProcessInfo processInfo] endActivity:napActivity];
            napActivity = nil;
        }
    }

    void suspendAnimTimer() {
        if (displayLink) {
            displayLink.paused = YES;
        }
    }

    catmac::TrayMenuState getTrayMenuState() const {
        catmac::TrayMenuState st;
        bool en = useEnglish();
        st.coat = static_cast<int>(coat);
        st.activeModelId = activeModelId;
        if (!activeModelId.empty()) {
            const catmac::GlbModelMeta* mm = findModelMeta(activeModelId);
            st.activeModelTitle = mm ? mm->displayName(en) : activeModelId;
        }
        st.models.reserve(availableModels.size());
        for (const auto& mm : availableModels) {
            st.models.push_back({mm.id, mm.displayName(en)});
        }
        st.activeSkinId = activeSkinId;
        if (!activeSkinId.empty()) {
            const catmac::SkinMeta* m = findSkinMeta(activeSkinId);
            st.activeSkinTitle = m ? m->displayName(en) : activeSkinId;
        }
        st.skins.reserve(availableSkins.size());
        for (const auto& m : availableSkins) {
            st.skins.push_back({m.id, m.displayName(en)});
        }
        st.sizeVal = sizeVal;
        st.opacityPct = opacityPct;
        st.cursorStyle = static_cast<int>(cursorStyle);
        st.yarnMode = static_cast<int>(yarnMode);
        st.followSpeed = static_cast<int>(followSpeed);
        st.fpsCap = fpsCap;
        st.langMode = static_cast<int>(langMode);
        st.isEnglish = en;
        st.autoPauseFs = autoPauseFullscreen;
        st.funAnims = funAnimations;
        st.showPawPads = showPawPads;
        st.showPawprints = showPawprints;
        st.textFade = fadeOnTextSelect;
        st.hideCapture = hideFromCapture;
        st.autoStart = catmac::isAutoStartEnabled();
        st.userPaused = userPaused;
        st.autoPaused = autoPaused;
        st.eventTapActive = eventTapRunning;
        st.useMetal = (activeSkinId.empty() && activeModelId.empty()) ? metalActive : preferMetal;
        st.metalAvailable = metalAvailable;
        st.liveFps = lastLiveFps;
        st.worstMs = lastLiveWorstMs;
        return st;
    }

    void handleCommand(NSInteger cmdId) {
        if (cmdId >= catmac::CMD_MODEL_BASE) {
            size_t idx = static_cast<size_t>(cmdId - catmac::CMD_MODEL_BASE);
            if (idx < availableModels.size()) {
                selectGlbModel(availableModels[idx].id);
            }
            return;
        }
        if (cmdId >= catmac::CMD_SKIN_BASE) {
            size_t idx = static_cast<size_t>(cmdId - catmac::CMD_SKIN_BASE);
            if (idx < availableSkins.size()) {
                selectCustomSkin(availableSkins[idx].id);
            }
            return;
        }
        bool redrawNow = false;
        switch (cmdId) {
            case catmac::CMD_RENDER_METAL:  switchRenderBackend(true);  return;
            case catmac::CMD_RENDER_CPU:    switchRenderBackend(false); return;
            case catmac::CMD_COAT_BLACK:    selectBuiltInCoat(cat::CatCoat::Black);    return;
            case catmac::CMD_COAT_ORANGE:   selectBuiltInCoat(cat::CatCoat::Orange);   return;
            case catmac::CMD_COAT_CALICO:   selectBuiltInCoat(cat::CatCoat::Calico);   return;
            case catmac::CMD_COAT_JIANZHOU: selectBuiltInCoat(cat::CatCoat::Jianzhou); return;
            case catmac::CMD_OPEN_SKINS_DIR: openSkinsFolder(); return;
            case catmac::CMD_OPEN_MODELS_DIR: openModelsFolder(); return;
            case catmac::CMD_SIZE_SMALL:    sizeVal = 55;  updateSpriteSizes(); savePrefs(); redrawNow = true; break;
            case catmac::CMD_SIZE_MEDIUM:   sizeVal = 78;  updateSpriteSizes(); savePrefs(); redrawNow = true; break;
            case catmac::CMD_SIZE_LARGE:    sizeVal = 116; updateSpriteSizes(); savePrefs(); redrawNow = true; break;
            case catmac::CMD_OPACITY_RESET:
                opacityPct = 100;
                opacityDirty = false;
                catAlpha = catAlphaTarget = 255.0;
                savePrefs();
                redrawNow = true;
                break;
            case catmac::CMD_FOLLOW_RESET:
            case catmac::CMD_FOLLOW_CLASSIC:
                followSpeed = (cmdId == catmac::CMD_FOLLOW_CLASSIC) ? cat::kFollowSpeedClassic : cat::kFollowSpeedDefault;
                followSpeedDirty = false;
                if (ctrl) ctrl->setFollowSpeed(followSpeed);
                savePrefs();
                break;
            case catmac::CMD_FPS_120:       fpsCap = 120;  savePrefs(); redrawNow = true; break;
            case catmac::CMD_FPS_AUTO:      fpsCap = 0;    savePrefs(); redrawNow = true; break;
            case catmac::CMD_FPS_60:        fpsCap = 60;   savePrefs(); redrawNow = true; break;
            case catmac::CMD_FPS_30:        fpsCap = 30;   savePrefs(); redrawNow = true; break;
            case catmac::CMD_LANG_AUTO:
                langMode = LangMode::Auto; savePrefs();
                trayMenu.updateTooltip(suspended ? (userPaused ? trayTipPaused() : trayTipSilent()) : trayTipRunning());
                break;
            case catmac::CMD_LANG_ZH:
                langMode = LangMode::Zh; savePrefs();
                trayMenu.updateTooltip(suspended ? (userPaused ? trayTipPaused() : trayTipSilent()) : trayTipRunning());
                break;
            case catmac::CMD_LANG_EN:
                langMode = LangMode::En; savePrefs();
                trayMenu.updateTooltip(suspended ? (userPaused ? trayTipPaused() : trayTipSilent()) : trayTipRunning());
                break;
            case catmac::CMD_CUR_CATNIP:
                cursorStyle = cat::CursorStyle::CatnipWand;
                wandQx = wandQy = 0; wandInited = false;
                if (!selfTest) cursorMgr.prewarm(cursorStyle, backingScale);
                savePrefs(); redrawNow = true;
                break;
            case catmac::CMD_CUR_LASER_DOT:
                cursorStyle = cat::CursorStyle::LaserDot;
                wandBx = wandBy = wandBvx = wandBvy = 0.0; wandQx = wandQy = 0; wandInited = false;
                if (!selfTest) cursorMgr.prewarm(cursorStyle, backingScale);
                savePrefs(); redrawNow = true;
                break;
            case catmac::CMD_CUR_DOT:
                cursorStyle = cat::CursorStyle::Dot;
                wandBx = wandBy = wandBvx = wandBvy = 0.0; wandQx = wandQy = 0; wandInited = false;
                if (!selfTest) cursorMgr.prewarm(cursorStyle, backingScale);
                savePrefs(); redrawNow = true;
                break;
            case catmac::CMD_CUR_NATIVE:
                cursorStyle = cat::CursorStyle::SystemNative;
                savePrefs();
                cursorMgr.restoreSystemCursor();
                break;
            case catmac::CMD_YARN_ALWAYS:    yarnMode = YarnMode::Always; savePrefs(); break;
            case catmac::CMD_YARN_HIDE_FILE: yarnMode = YarnMode::HideOnFileDrag; savePrefs(); break;
            case catmac::CMD_YARN_OFF:
                yarnMode = YarnMode::Disabled;
                cancelYarnImmediately();
                savePrefs();
                break;
            case catmac::CMD_AUTO_FS:
                autoPauseFullscreen = !autoPauseFullscreen;
                savePrefs();
                checkFullscreen();
                break;
            case catmac::CMD_FUN_ANIMS:
                funAnimations = !funAnimations;
                if (ctrl) ctrl->setFunAnimations(funAnimations);
                savePrefs(); redrawNow = true;
                break;
            case catmac::CMD_PAW_PADS:
                showPawPads = !showPawPads;
                savePrefs(); redrawNow = true;
                break;
            case catmac::CMD_PAWPRINTS:
                showPawprints = !showPawprints;
                if (!showPawprints) clearPawprints(true);
                else prewarmPawprints();
                savePrefs();
                break;
            case catmac::CMD_TEXT_FADE:
                fadeOnTextSelect = !fadeOnTextSelect;
                if (!fadeOnTextSelect) {
                    textHoverActive = false;
                    textSelecting = false;
                    typingActive = false;
                    catAlphaTarget = 255.0 * (std::clamp(opacityPct, 20, 100) / 100.0);
                }
                savePrefs(); redrawNow = true;
                break;
            case catmac::CMD_HIDE_CAPTURE:
                hideFromCapture = !hideFromCapture;
                applyCaptureVisibility();
                savePrefs();
                break;
            case catmac::CMD_AUTOSTART:
                catmac::setAutoStart(!catmac::isAutoStartEnabled());
                break;
            case catmac::CMD_CHECK_UPDATES:
                triggerUpdateCheck();
                break;
            case catmac::CMD_TOGGLE:
                togglePause();
                break;
            case catmac::CMD_EXIT:
                [NSApp terminate:nil];
                break;
        }
        if (redrawNow && !suspended) {
            double now = catmac::nowMs();
            renderFrame(now);
            armNextTimer(now);
        }
    }

    void triggerUpdateCheck() {
        if (selfTest || closing) return;
        if (updateCheckRunning.exchange(true, std::memory_order_acq_rel)) return;

        BOOL en = useEnglish() ? YES : NO;
        NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 6.0;
        cfg.timeoutIntervalForResource = 8.0;
        CatUpdateRedirectBlocker* blocker = [[CatUpdateRedirectBlocker alloc] init];
        NSURLSession* session = [NSURLSession sessionWithConfiguration:cfg delegate:blocker delegateQueue:nil];

        NSURL* url = [NSURL URLWithString:[NSString stringWithUTF8String:cat::kReleasesLatestUrl]];
        NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:url];
        req.HTTPMethod = @"HEAD";
        [req setValue:@"CatCursor-Updater/1.0" forHTTPHeaderField:@"User-Agent"];

        MacApp* appPtr = this;
        NSURLSessionDataTask* task = [session dataTaskWithRequest:req completionHandler:^(NSData* data, NSURLResponse* resp, NSError* err) {
            (void)data; (void)resp;
            NSString* locStr = blocker.capturedLocation;
            [session finishTasksAndInvalidate];

            std::string locUtf8 = (locStr && locStr.length > 0) ? std::string(locStr.UTF8String) : std::string();
            std::string latestTag = (!err && !locUtf8.empty()) ? cat::extractTagFromReleaseUrl(locUtf8) : std::string();
            std::string targetUrl = !locUtf8.empty() ? locUtf8 : std::string(cat::kReleasesLatestUrl);

            dispatch_async(dispatch_get_main_queue(), ^{
                if (!appPtr->closing) {
                    [NSApp activate];
                    NSString* curVer = [NSString stringWithUTF8String:cat::kAppVersion] ?: @CATCURSOR_VERSION_STR;
                    NSAlert* alert = [[NSAlert alloc] init];
                    if (!latestTag.empty()) {
                        std::string dispTag = (latestTag[0] == 'v' || latestTag[0] == 'V') ? latestTag : ("v" + latestTag);
                        NSString* nsLatest = [NSString stringWithUTF8String:dispTag.c_str()];
                        int cmp = cat::compareSemVer(cat::kAppVersion, latestTag);
                        if (cmp < 0) {
                            alert.alertStyle = NSAlertStyleInformational;
                            alert.messageText = en ? [NSString stringWithFormat:@"New Version %@ Available", nsLatest]
                                                   : [NSString stringWithFormat:@"发现新版本 %@", nsLatest];
                            alert.informativeText = en ? [NSString stringWithFormat:@"Current version: v%@. Open the GitHub release page to download?", curVer]
                                                       : [NSString stringWithFormat:@"当前版本：v%@，是否打开 GitHub 发布页下载？", curVer];
                            [alert addButtonWithTitle:en ? @"Open Release Page" : @"前往下载"];
                            [alert addButtonWithTitle:en ? @"Later" : @"稍后"];
                            if ([alert runModal] == NSAlertFirstButtonReturn) {
                                NSURL* openUrl = [NSURL URLWithString:[NSString stringWithUTF8String:targetUrl.c_str()]];
                                if (openUrl) [[NSWorkspace sharedWorkspace] openURL:openUrl];
                            }
                        } else {
                            alert.alertStyle = NSAlertStyleInformational;
                            alert.messageText = en ? @"You're Up to Date" : @"当前已是最新版本";
                            alert.informativeText = en ? [NSString stringWithFormat:@"CatCursor v%@ is the latest release.", curVer]
                                                       : [NSString stringWithFormat:@"猫猫光标 v%@ 已是最新版本。", curVer];
                            [alert addButtonWithTitle:en ? @"OK" : @"好"];
                            [alert runModal];
                        }
                    } else {
                        alert.alertStyle = NSAlertStyleWarning;
                        alert.messageText = en ? @"Could Not Reach GitHub" : @"暂时无法连接到 GitHub";
                        alert.informativeText = en ? @"Please check your network or proxy settings, or open the Releases page manually."
                                                   : @"请检查网络或代理设置，也可以直接打开项目发布页查看。";
                        [alert addButtonWithTitle:en ? @"Open Releases Page" : @"打开项目发布页"];
                        [alert addButtonWithTitle:en ? @"Close" : @"关闭"];
                        if ([alert runModal] == NSAlertFirstButtonReturn) {
                            NSURL* openUrl = [NSURL URLWithString:[NSString stringWithUTF8String:cat::kReleasesLatestUrl]];
                            if (openUrl) [[NSWorkspace sharedWorkspace] openURL:openUrl];
                        }
                    }
                }
                appPtr->updateCheckRunning.store(false, std::memory_order_release);
            });
        }];
        [task resume];
    }

    bool installInputHooks();
    void uninstallInputHooks();

    void syncActiveState() {
        if (selfTest || closing) return;
        bool wantSuspend = userPaused || (autoPauseFullscreen && autoPaused);
        if (wantSuspend == suspended) {
            if (suspended) trayMenu.updateTooltip(userPaused ? trayTipPaused() : trayTipSilent());
            return;
        }
        suspended = wantSuspend;
        dragging = false;
        fileDragging = false;
        filePushGrabbed = false;
        resizeDragging = false;
        resizeTugGrabbed = false;
        dragResizeKind = -1;
        hasOrigin = hasPrevPt = false;
        dragSeenHwDown = dragFromHook = false;
        dragOriginIsFileArea = dragOriginIsResizeBorder = dragOriginIsText = textSelecting = suppressYarnThisDrag = false;
        textHoverActive = false;
        typingActive = false;
        activeIme = {};
        textHoverSinceMs = textLeftSinceMs = 0.0;
        catAlpha = catAlphaTarget = 255.0 * (std::clamp(opacityPct, 20, 100) / 100.0);
        lastRenderedFrameMs = 0.0;
        inLowPowerTier.store(false, std::memory_order_relaxed);
        wakeSignaled.store(false, std::memory_order_relaxed);
        yarnHeld = false;
        yarnActive = false;
        yarnZState = 0;
        yarnWin.hide(true);
        clearPawprints(true);
        wandBx = wandBy = wandBvx = wandBvy = wandSmVx = wandSmVy = 0.0;
        wandQx = wandQy = 0;
        wandInited = false;

        if (suspended) {
            updateAppNap(false);
            suspendAnimTimer();
            uninstallInputHooks();
            cursorMgr.restoreSystemCursor();
            ctrl.reset();
            hideCat(false);
            trayMenu.updateTooltip(userPaused ? trayTipPaused() : trayTipSilent());
        } else {
            updateAppNap(true);
            prewarmPawprints();
            installInputHooks();
            CGPoint pt = catmac::currentMouseCgPoint();
            updateMonitorFor(pt.x, pt.y, true);
            CFAbsoluteTime tickAbs = CFAbsoluteTimeGetCurrent();
            double now = catmac::nowMs();
            pollPointer(pt.x, pt.y, now);
            renderFrame(now);
            if (funAnimations && ctrl) ctrl->meow(0.65);
            trayMenu.updateTooltip(trayTipRunning());
            armNextTimer(now, tickAbs);
        }
    }

    void togglePause() {
        if (selfTest) return;
        userPaused = !userPaused;
        syncActiveState();
    }

    void checkFullscreen() {
        if (selfTest || closing) return;
        refreshDisplayMetrics(!suspended);
        if (!autoPauseFullscreen) {
            if (autoPaused) {
                autoPaused = false;
                syncActiveState();
            }
            return;
        }
        if (bgPollQueue) {
            if (fsPollInFlight.exchange(true, std::memory_order_acq_rel)) return;
            CGDirectDisplayID disp = curDisplayId;
            catmac::CgRect mon = monRect;
            catmac::CgRect work = workRect;
            dispatch_async(bgPollQueue, ^{
                bool fs = catmac::isFullscreenOrGameActive(disp, mon, work);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (g_app && !g_app->closing) {
                        bool wantFs = g_app->autoPauseFullscreen ? fs : false;
                        if (wantFs != g_app->autoPaused) {
                            g_app->autoPaused = wantFs;
                            g_app->syncActiveState();
                        }
                    }
                    if (g_app) g_app->fsPollInFlight.store(false, std::memory_order_release);
                });
            });
        } else {
            bool fs = catmac::isFullscreenOrGameActive(curDisplayId, monRect, workRect);
            if (fs != autoPaused) {
                autoPaused = fs;
                syncActiveState();
            }
        }
    }

    void shutdown() {
        if (closing) return;
        closing = true;
        updateAppNap(false);
        if (displayLink) {
            [displayLink invalidate];
            displayLink = nil;
        }
        displayLinkTarget = nil;
        if (fsTimer) {
            CFRunLoopTimerInvalidate(fsTimer);
            CFRelease(fsTimer);
            fsTimer = nullptr;
        }
        uninstallInputHooks();
        stopAssetHotWatchers();
        cursorMgr.shutdown();
        trayMenu.destroy();
        clearPawprints(true);
        spritePack.unload();
        glbEngine.destroy();
        yarnWin.destroy();
        metalCatWin.destroy();
        catWin.destroy();
    }
};

// ---- Background CGEventTap Thread + NSEvent Fallback ----

void scheduleMainDrain() {
    if (!g_app || g_app->closing) return;
    if (!g_app->drainSignaled.exchange(true, std::memory_order_acq_rel)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!g_app || g_app->closing) return;
            g_app->drainSignaled.store(false, std::memory_order_release);
            g_app->handleMouseEvents(catmac::nowMs());
        });
    }
}

void scheduleLowPowerWake() {
    if (!g_app || g_app->closing) return;
    if (!g_app->wakeSignaled.exchange(true, std::memory_order_acq_rel)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!g_app || g_app->suspended || g_app->closing) return;
            g_app->inLowPowerTier.store(false, std::memory_order_relaxed);
            g_app->wakeSignaled.store(false, std::memory_order_relaxed);
            CFAbsoluteTime tickAbs = CFAbsoluteTimeGetCurrent();
            double now = catmac::nowMs();
            g_app->handleMouseEvents(now);
            CGPoint pt = catmac::currentMouseCgPoint();
            g_app->pollPointer(pt.x, pt.y, now);
            g_app->renderFrame(now);
            g_app->armNextTimer(now, tickAbs);
        });
    }
}

CGEventRef eventTapCallback(CGEventTapProxy /*proxy*/, CGEventType type, CGEventRef event, void* userInfo) {
    auto* app = static_cast<MacApp*>(userInfo);
    if (!app || !app->hookActive.load(std::memory_order_acquire)) return event;

    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (app->eventTap) CGEventTapEnable(app->eventTap, true);
        return event;
    }

    if (type == kCGEventMouseMoved || type == kCGEventLeftMouseDragged || type == kCGEventRightMouseDragged) {
        if (app->inLowPowerTier.load(std::memory_order_relaxed)) {
            scheduleLowPowerWake();
        }
        return event;
    }

    CGPoint loc = CGEventGetLocation(event);
    MouseEventItem item{};
    item.cgX = loc.x;
    item.cgY = loc.y;

    switch (type) {
        case kCGEventLeftMouseDown:
            item.kind = MouseEvKind::LeftDown;
            app->mouseRing.push(item);
            scheduleMainDrain();
            break;
        case kCGEventLeftMouseUp:
            item.kind = MouseEvKind::LeftUp;
            app->mouseRing.push(item);
            scheduleMainDrain();
            break;
        case kCGEventRightMouseDown:
            item.kind = MouseEvKind::RightDown;
            app->mouseRing.push(item);
            scheduleMainDrain();
            break;
        case kCGEventOtherMouseDown:
            item.kind = MouseEvKind::MiddleDown;
            app->mouseRing.push(item);
            scheduleMainDrain();
            break;
        case kCGEventScrollWheel: {
            item.kind = MouseEvKind::Scroll;
            bool continuous = CGEventGetIntegerValueField(event, kCGScrollWheelEventIsContinuous) != 0;
            if (continuous) {
                double ptY = CGEventGetDoubleValueField(event, kCGScrollWheelEventPointDeltaAxis1);
                double ptX = CGEventGetDoubleValueField(event, kCGScrollWheelEventPointDeltaAxis2);
                item.dy = -ptY * 14.0;
                item.dx = ptX * 14.0;
            } else {
                double lineY = static_cast<double>(CGEventGetIntegerValueField(event, kCGScrollWheelEventDeltaAxis1));
                double lineX = static_cast<double>(CGEventGetIntegerValueField(event, kCGScrollWheelEventDeltaAxis2));
                item.dy = -lineY * 120.0;
                item.dx = lineX * 120.0;
            }
            if (item.dx != 0.0 || item.dy != 0.0) {
                app->mouseRing.push(item);
                scheduleMainDrain();
            }
            break;
        }
        default:
            break;
    }
    return event;
}

struct TapThreadInit {
    MacApp* app = nullptr;
    dispatch_semaphore_t readySem = nullptr;
    bool ok = false;
};

void* tapThreadMain(void* param) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    auto* init = static_cast<TapThreadInit*>(param);
    MacApp* app = init->app;

    CGEventMask mask = CGEventMaskBit(kCGEventLeftMouseDown) |
                       CGEventMaskBit(kCGEventLeftMouseUp) |
                       CGEventMaskBit(kCGEventRightMouseDown) |
                       CGEventMaskBit(kCGEventOtherMouseDown) |
                       CGEventMaskBit(kCGEventScrollWheel) |
                       CGEventMaskBit(kCGEventMouseMoved) |
                       CGEventMaskBit(kCGEventLeftMouseDragged) |
                       CGEventMaskBit(kCGEventRightMouseDragged);

    CFMachPortRef tap = CGEventTapCreate(kCGSessionEventTap,
                                         kCGHeadInsertEventTap,
                                         kCGEventTapOptionListenOnly,
                                         mask,
                                         eventTapCallback,
                                         app);
    if (!tap) {
        init->ok = false;
        dispatch_semaphore_signal(init->readySem);
        return nullptr;
    }

    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    CFRunLoopRef rl = CFRunLoopGetCurrent();
    CFRetain(rl);
    app->eventTap = tap;
    app->tapRunLoop = rl;
    CFRunLoopAddSource(rl, src, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);

    init->ok = true;
    dispatch_semaphore_signal(init->readySem);

    CFRunLoopRun();

    CGEventTapEnable(tap, false);
    CFRunLoopRemoveSource(rl, src, kCFRunLoopCommonModes);
    CFRelease(src);
    CFRelease(tap);
    CFRelease(rl);
    app->eventTap = nullptr;
    app->tapRunLoop = nullptr;
    return nullptr;
}

bool MacApp::installInputHooks() {
    if (tapThreadStarted || globalMonitor) return true;
    hookActive.store(true, std::memory_order_release);

    // 1) Only use CGEventTap when Input Monitoring / Accessibility access is genuinely granted!
    // On macOS 15/26, CGEventTapCreate(kCGEventTapOptionListenOnly) can return a non-null tap
    // even when CGPreflightListenEventAccess()==false, yet silently drop global click events.
    bool hasTapAccess = CGPreflightListenEventAccess() || AXIsProcessTrusted();
    if (hasTapAccess) {
        TapThreadInit init{this, dispatch_semaphore_create(0), false};
        if (pthread_create(&tapThread, nullptr, tapThreadMain, &init) == 0) {
            dispatch_semaphore_wait(init.readySem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
            if (init.ok) {
                tapThreadStarted = true;
                eventTapRunning = true;
                return true;
            }
            pthread_join(tapThread, nullptr);
        }
    }

    // 2) Zero-permission global NSEvent mouse monitor for discrete clicks & scroll wheel ONLY.
    // Deliberately excludes NSEventMaskMouseMoved / LeftMouseDragged so WindowServer doesn't flood
    // the main RunLoop with 125-1000Hz HIToolbox datagrams (pollPointer samples position each VSync!).
    eventTapRunning = false;
    NSEventMask nsMask = NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp |
                         NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown |
                         NSEventMaskScrollWheel;
    globalMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:nsMask handler:^(NSEvent* ev) {
        if (!g_app || !g_app->hookActive.load(std::memory_order_acquire) || g_app->suspended || g_app->closing) return;
        NSEventType tp = ev.type;
        CGPoint cg = catmac::currentMouseCgPoint();
        MouseEventItem item{};
        item.cgX = cg.x;
        item.cgY = cg.y;
        switch (tp) {
            case NSEventTypeLeftMouseDown:  item.kind = MouseEvKind::LeftDown; break;
            case NSEventTypeLeftMouseUp:    item.kind = MouseEvKind::LeftUp; break;
            case NSEventTypeRightMouseDown: item.kind = MouseEvKind::RightDown; break;
            case NSEventTypeOtherMouseDown: item.kind = MouseEvKind::MiddleDown; break;
            case NSEventTypeScrollWheel:
                item.kind = MouseEvKind::Scroll;
                if (ev.hasPreciseScrollingDeltas) {
                    item.dy = -ev.scrollingDeltaY * 14.0;
                    item.dx =  ev.scrollingDeltaX * 14.0;
                } else {
                    item.dy = -ev.scrollingDeltaY * 120.0;
                    item.dx =  ev.scrollingDeltaX * 120.0;
                }
                if (item.dx == 0.0 && item.dy == 0.0) return;
                break;
            default:
                return;
        }
        g_app->mouseRing.push(item);
        scheduleMainDrain();
    }];
    return globalMonitor != nil;
}

void MacApp::uninstallInputHooks() {
    hookActive.store(false, std::memory_order_release);
    if (tapThreadStarted) {
        if (tapRunLoop) CFRunLoopStop(tapRunLoop);
        pthread_join(tapThread, nullptr);
        tapThreadStarted = false;
        eventTapRunning = false;
    }
    if (globalMonitor) {
        [NSEvent removeMonitor:globalMonitor];
        globalMonitor = nil;
    }
    if (localMonitor) {
        [NSEvent removeMonitor:localMonitor];
        localMonitor = nil;
    }
}

void fsTimerCallback(CFRunLoopTimerRef /*timer*/, void* info) {
    auto* app = static_cast<MacApp*>(info);
    if (!app || app->closing) return;
    @autoreleasepool {
        app->checkFullscreen();
        // Watchdog: if CADisplayLink ever went silent because catWin momentarily left a display on wake/space switch
        if (!app->suspended && app->displayLink && app->lastTickMs > 0.0) {
            double now = catmac::nowMs();
            if (now - app->lastTickMs > 450.0) {
                CFAbsoluteTime tickAbs = CFAbsoluteTimeGetCurrent();
                CGPoint pt = catmac::currentMouseCgPoint();
                app->pollPointer(pt.x, pt.y, now);
                app->renderFrame(now);
                app->armNextTimer(now, tickAbs);
            }
        }
    }
}

// ---- CLI Visual Sample Renderer, Cursor Sheet Renderer, Self-Test & Benchmark ----

int runRenderSamples(const std::string& outDir) {
    mkdir(outDir.c_str(), 0755);
    cat::CatRig rig;
    const auto& clips = cat::CatClips::instance();
    cat::Canvas2D canvas;
    constexpr int W = 450, H = 450;
    constexpr double DPI = 2.0; // Retina 2x verification
    canvas.resize(W, H, nullptr);

    struct Sample {
        const char* file;
        cat::CatCoat coat;
        cat::ClipId clip;
        double t;
        double yawDeg;
    };
    const std::vector<Sample> samples = {
        {"01_black_idle.png",       cat::CatCoat::Black,    cat::ClipId::Idle,         0.25, -45.0},
        {"02_orange_idle.png",      cat::CatCoat::Orange,   cat::ClipId::Idle,         0.25, -45.0},
        {"03_black_paw.png",        cat::CatCoat::Black,    cat::ClipId::PawLeft,      0.40, -45.0},
        {"04_orange_sleep.png",     cat::CatCoat::Orange,   cat::ClipId::Sleep,        0.50, -35.0},
        {"05_black_purr.png",       cat::CatCoat::Black,    cat::ClipId::Purr360,      0.50, -45.0},
        {"06_black_dizzy.png",      cat::CatCoat::Black,    cat::ClipId::SpinFall,     0.72, -45.0},
        {"07_orange_run.png",       cat::CatCoat::Orange,   cat::ClipId::Run,          0.30,  75.0},
        {"08_black_meow.png",       cat::CatCoat::Black,    cat::ClipId::Meow,         0.45, -35.0},
        {"09_calico_idle.png",      cat::CatCoat::Calico,   cat::ClipId::Idle,         0.25, -45.0},
        {"10_calico_run.png",       cat::CatCoat::Calico,   cat::ClipId::Run,          0.30,  75.0},
        {"11_calico_sleep.png",     cat::CatCoat::Calico,   cat::ClipId::Sleep,        0.50, -35.0},
        {"12_calico_paw.png",       cat::CatCoat::Calico,   cat::ClipId::PawLeft,      0.40, -45.0},
        {"13_calico_purr.png",      cat::CatCoat::Calico,   cat::ClipId::Purr360,      0.50, -45.0},
        {"14_calico_meow.png",      cat::CatCoat::Calico,   cat::ClipId::Meow,         0.45, -35.0},
        {"15_calico_stand.png",     cat::CatCoat::Calico,   cat::ClipId::Idle,         0.25,  45.0},
        {"16_jianzhou_idle.png",    cat::CatCoat::Jianzhou, cat::ClipId::Idle,         0.25, -45.0},
        {"17_jianzhou_run.png",     cat::CatCoat::Jianzhou, cat::ClipId::Run,          0.30,  75.0},
        {"18_jianzhou_sleep.png",   cat::CatCoat::Jianzhou, cat::ClipId::Sleep,        0.50, -35.0},
        {"19_jianzhou_paw.png",     cat::CatCoat::Jianzhou, cat::ClipId::PawLeft,      0.40, -45.0},
        {"20_jianzhou_purr.png",    cat::CatCoat::Jianzhou, cat::ClipId::Purr360,      0.50, -45.0},
        {"21_jianzhou_pounce.png",  cat::CatCoat::Jianzhou, cat::ClipId::PounceWiggle, 0.50, -45.0},
    };

    for (const auto& s : samples) {
        canvas.resetState();
        canvas.clear();
        canvas.save();
        canvas.scale(DPI, DPI);
        cat::CatPose pose = clips.eval(s.clip, s.t, s.yawDeg * cat::DEG);
        pose.root.yaw += s.yawDeg * cat::DEG;
        cat::CatRig::DrawOpts opts;
        opts.x = (W / DPI) * 0.5;
        opts.y = (H / DPI) * 0.65;
        opts.scale = 1.05;
        opts.coat = s.coat;
        rig.draw(canvas, pose, opts);
        canvas.restore();
        catmac::savePremulBgraAsPng(outDir + "/" + s.file, canvas.pixels(), W, H, true);
    }

    // Yarn ball sample
    canvas.resetState();
    canvas.clear();
    canvas.save();
    canvas.scale(DPI, DPI);
    cat::YarnBall yb;
    yb.beginAt(110.0, 120.0, 300.0, 300.0, 1.3);
    yb.carry(125.0, yb.z + 30.0, 0.016);
    yb.step(0.016, true);
    yb.draw(canvas);
    canvas.restore();
    catmac::savePremulBgraAsPng(outDir + "/22_yarn.png", canvas.pixels(), W, H, true);
    std::printf("Rendered %zu samples to %s\n", samples.size() + 1, outDir.c_str());
    return 0;
}

int runRenderSamplesMetal(const std::string& outDir) {
    mkdir(outDir.c_str(), 0755);
    @autoreleasepool {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];

        catmac::MacMetalSprite metalSprite;
        if (!metalSprite.initOffscreenOnly()) {
            std::fprintf(stderr, "Failed to initialize Metal offscreen renderer\n");
            return 1;
        }
        cat::RasterScratch scratch;
        cat::CatRig rig;
        const auto& clips = cat::CatClips::instance();
        constexpr int W = 450, H = 450;
        constexpr double DPI = 2.0;

        struct Sample {
            const char* file;
            cat::CatCoat coat;
            cat::ClipId clip;
            double t;
            double yawDeg;
            double clipNoteAlpha;
            double spinnerAlpha;
        };
        const std::vector<Sample> samples = {
            {"01_black_idle.png",       cat::CatCoat::Black,    cat::ClipId::Idle,         0.25, -45.0, 0.0, 0.0},
            {"02_orange_idle.png",      cat::CatCoat::Orange,   cat::ClipId::Idle,         0.25, -45.0, 0.0, 0.0},
            {"03_black_paw.png",        cat::CatCoat::Black,    cat::ClipId::PawLeft,      0.40, -45.0, 0.0, 0.0},
            {"04_orange_sleep.png",     cat::CatCoat::Orange,   cat::ClipId::Sleep,        0.50, -35.0, 0.0, 0.0},
            {"05_black_purr.png",       cat::CatCoat::Black,    cat::ClipId::Purr360,      0.50, -45.0, 0.0, 0.0},
            {"06_black_dizzy.png",      cat::CatCoat::Black,    cat::ClipId::SpinFall,     0.72, -45.0, 0.0, 0.0},
            {"07_orange_run.png",       cat::CatCoat::Orange,   cat::ClipId::Run,          0.30,  75.0, 0.0, 0.0},
            {"08_black_meow.png",       cat::CatCoat::Black,    cat::ClipId::Meow,         0.45, -35.0, 0.0, 0.0},
            {"09_calico_idle.png",      cat::CatCoat::Calico,   cat::ClipId::Idle,         0.25, -45.0, 0.0, 0.0},
            {"10_calico_run.png",       cat::CatCoat::Calico,   cat::ClipId::Run,          0.30,  75.0, 0.0, 0.0},
            {"11_calico_sleep.png",     cat::CatCoat::Calico,   cat::ClipId::Sleep,        0.50, -35.0, 0.0, 0.0},
            {"12_calico_paw.png",       cat::CatCoat::Calico,   cat::ClipId::PawLeft,      0.40, -45.0, 0.0, 0.0},
            {"13_calico_purr.png",      cat::CatCoat::Calico,   cat::ClipId::Purr360,      0.50, -45.0, 0.0, 0.0},
            {"14_calico_meow.png",      cat::CatCoat::Calico,   cat::ClipId::Meow,         0.45, -35.0, 0.0, 0.0},
            {"15_calico_stand.png",     cat::CatCoat::Calico,   cat::ClipId::Idle,         0.25,  45.0, 0.0, 0.0},
            {"16_jianzhou_idle.png",    cat::CatCoat::Jianzhou, cat::ClipId::Idle,         0.25, -45.0, 0.0, 0.0},
            {"17_jianzhou_run.png",     cat::CatCoat::Jianzhou, cat::ClipId::Run,          0.30,  75.0, 0.0, 0.0},
            {"18_jianzhou_sleep.png",   cat::CatCoat::Jianzhou, cat::ClipId::Sleep,        0.50, -35.0, 0.0, 0.0},
            {"19_jianzhou_paw.png",     cat::CatCoat::Jianzhou, cat::ClipId::PawLeft,      0.40, -45.0, 0.0, 0.0},
            {"20_jianzhou_purr.png",    cat::CatCoat::Jianzhou, cat::ClipId::Purr360,      0.50, -45.0, 0.0, 0.0},
            {"21_jianzhou_pounce.png",  cat::CatCoat::Jianzhou, cat::ClipId::PounceWiggle, 0.50, -45.0, 0.0, 0.0},
            {"22_calico_pads_spin.png", cat::CatCoat::Calico,   cat::ClipId::SpinFall,     0.66, -35.0, 0.0, 0.0},
            {"23_orange_pads_paw.png",  cat::CatCoat::Orange,   cat::ClipId::PawLeft,      0.24, -28.0, 0.0, 0.0},
            {"24_calico_clipnote.png",  cat::CatCoat::Calico,   cat::ClipId::Idle,         0.25, -30.0, 1.0, 0.0},
            {"25_black_spinner.png",    cat::CatCoat::Black,    cat::ClipId::Loading,      0.45, -20.0, 0.0, 1.0},
        };

        std::vector<uint32_t> bgra;
        for (const auto& s : samples) {
            cat::CatPose pose = clips.eval(s.clip, s.t, s.yawDeg * cat::DEG);
            pose.root.yaw += s.yawDeg * cat::DEG;
            if (s.spinnerAlpha > 0.01) {
                pose.spinner.alpha = s.spinnerAlpha;
                pose.spinner.phase = 0.35;
            }
            cat::CatRig::DrawOpts opts;
            opts.x = (W / DPI) * 0.5;
            opts.y = (H / DPI) * 0.65;
            opts.scale = 1.05;
            opts.coat = s.coat;
            opts.showPawPads = true;
            opts.clipNoteAlpha = s.clipNoteAlpha;

            cat::CatRig::SolvedRig solved = rig.solvePose(pose, s.coat);
            cat::CatMetalScene scene = cat::CatRig::packMetalScene(
                solved, pose, opts, W, H, DPI, 0.0, 0.0, true);
            if (!metalSprite.renderOffscreen(scene, pose, solved, opts, rig, &scratch,
                                             0.0, 0.0, DPI, W, H, bgra)) {
                std::fprintf(stderr, "Metal renderOffscreen failed on %s\n", s.file);
                return 1;
            }
            catmac::savePremulBgraAsPng(outDir + "/" + s.file, bgra.data(), W, H, true);
        }
        std::printf("Rendered %zu Metal SDF samples to %s (device=%s, precompiled=%s)\n",
                    samples.size(), outDir.c_str(), metalSprite.deviceName().c_str(),
                    metalSprite.loadedFromPrecompiledMetallib() ? "YES" : "NO");
        metalSprite.destroy();
    }
    return 0;
}

int runRenderSamplesGlb(const std::string& modelId, const std::string& outDir) {
    mkdir(outDir.c_str(), 0755);
    @autoreleasepool {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];

        auto models = catmac::MacGlbEngine::discoverModels();
        const catmac::GlbModelMeta* target = nullptr;
        for (const auto& m : models) {
            if (m.id == modelId) { target = &m; break; }
        }
        if (!target) {
            std::fprintf(stderr, "3D model '%s' not found (discovered %zu models)\n", modelId.c_str(), models.size());
            return 1;
        }
        catmac::MacMetalSprite metalSprite;
        if (!metalSprite.initOffscreenOnly()) {
            std::fprintf(stderr, "Metal init failed\n");
            return 1;
        }
        catmac::MacGlbEngine glb;
        if (!glb.initGpu(metalSprite.device(), metalSprite.library()) ||
            !glb.loadModel(*target, metalSprite.commandQueue())) {
            std::fprintf(stderr, "Failed to load 3D model '%s'\n", modelId.c_str());
            return 1;
        }

        struct PoseShot {
            const char* name;
            const char* slot;
            float frac;
            double yawDeg;
        };
        const std::vector<PoseShot> shots = {
            {"01_idle_front.png", "idle",  0.20f, -25.0},
            {"02_idle_side.png",  "idle",  0.40f,  55.0},
            {"03_walk.png",       "walk",  0.30f,  70.0},
            {"04_run.png",        "run",   0.35f, -65.0},
            {"05_click.png",      "click", 0.40f, -20.0},
            {"06_sleep.png",      "sleep", 0.65f, -35.0},
        };

        constexpr int W = 480, H = 480;
        constexpr double DPI = 2.0, BOX = 240.0;
        int cols = 3, rows = 2;
        std::vector<uint32_t> sheet(static_cast<size_t>(cols * W) * static_cast<size_t>(rows * H), 0);
        std::vector<uint32_t> bgra;

        for (size_t i = 0; i < shots.size(); ++i) {
            glb.setSamplePose(shots[i].slot, shots[i].frac, shots[i].yawDeg * cat::DEG);
            if (!metalSprite.renderOffscreenGlb(glb, W, H, DPI, BOX, 78, bgra)) {
                std::fprintf(stderr, "renderOffscreenGlb failed on %s\n", shots[i].name);
                return 1;
            }
            catmac::savePremulBgraAsPng(outDir + "/" + shots[i].name, bgra.data(), W, H, true);

            int col = static_cast<int>(i) % cols;
            int row = static_cast<int>(i) / cols;
            for (int y = 0; y < H; ++y) {
                uint32_t* dstRow = &sheet[static_cast<size_t>(row * H + y) * static_cast<size_t>(cols * W) + static_cast<size_t>(col * W)];
                std::memcpy(dstRow, &bgra[static_cast<size_t>(y) * W], static_cast<size_t>(W) * sizeof(uint32_t));
            }
        }
        catmac::savePremulBgraAsPng(outDir + "/_sheet.png", sheet.data(), cols * W, rows * H, true);
        std::printf("Rendered %zu 3D GLB poses + contact sheet for '%s' (%s, %zu tris, %zu anims) to %s\n",
                    shots.size(), modelId.c_str(), target->nameZh.c_str(), glb.triangleCount(),
                    glb.animationCount(), outDir.c_str());
        glb.destroy();
        metalSprite.destroy();
    }
    return 0;
}

int runBenchGlb(const std::string& modelId, int seconds) {
    @autoreleasepool {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];

        auto models = catmac::MacGlbEngine::discoverModels();
        const catmac::GlbModelMeta* target = nullptr;
        for (const auto& m : models) {
            if (m.id == modelId) { target = &m; break; }
        }
        if (!target) {
            std::fprintf(stderr, "3D model '%s' not found\n", modelId.c_str());
            return 1;
        }
        catmac::MacMetalSprite metalWin;
        if (!metalWin.initOffscreenOnly()) return 1;
        catmac::MacGlbEngine glb;
        if (!glb.initGpu(metalWin.device(), metalWin.library()) ||
            !glb.loadModel(*target, metalWin.commandQueue())) return 1;

        cat::CatController::FrameOut f{};
        f.state = "run";
        f.scale = 0.78;
        std::vector<double> times, gpus;
        double t0 = catmac::nowMs(), tEnd = t0 + seconds * 1000.0;
        double sim = t0;
        while (catmac::nowMs() < tEnd) {
            @autoreleasepool {
                double f0 = catmac::nowMs();
                sim += 8.33;
                f.pose.root.yaw += 0.05;
                glb.stepAnimation(f, 0.00833, sim, false);
                double gms = 0.0;
                metalWin.renderBenchGlb(glb, 480, 480, 2.0, 240.0, 78, gms);
                times.push_back(catmac::nowMs() - f0);
                if (gms > 0.0) gpus.push_back(gms);
            }
        }
        auto mem = catmac::queryProcessMemory();
        std::sort(times.begin(), times.end());
        double sum = 0.0, gsum = 0.0;
        for (double v : times) sum += v;
        for (double v : gpus) gsum += v;
        double avg = times.empty() ? 0.0 : sum / times.size();
        double gavg = gpus.empty() ? 0.0 : gsum / gpus.size();
        std::printf("[GLB %s] Bench %ds @ 2.0x (480x480, %zu tris, %zu anims): frames=%zu avg=%.2fms (gpu=%.2fms, %.0f FPS max) p50=%.2fms p95=%.2fms p99=%.2fms | physFootprint=%.2f MB\n",
                    modelId.c_str(), seconds, glb.triangleCount(), glb.animationCount(),
                    times.size(), avg, gavg, avg > 0.0 ? 1000.0 / avg : 0.0,
                    times[times.size() / 2], times[static_cast<size_t>(times.size() * 0.95)],
                    times[static_cast<size_t>(times.size() * 0.99)], mem.physFootprintMB);
        glb.destroy();
        metalWin.destroy();
    }
    return 0;
}

int runRenderSamplesSkin(const std::string& skinId, const std::string& outDir) {
    mkdir(outDir.c_str(), 0755);
    @autoreleasepool {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];

        auto skins = catmac::MacSpritePack::discoverSkins();
        const catmac::SkinMeta* target = nullptr;
        for (const auto& s : skins) {
            if (s.id == skinId) { target = &s; break; }
        }
        if (!target) {
            std::fprintf(stderr, "Skin '%s' not found (discovered %zu skins)\n", skinId.c_str(), skins.size());
            return 1;
        }
        catmac::MacSpritePack pack;
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        bool ok = pack.load(*target, 240, 78, 2.0, cs);
        CGColorSpaceRelease(cs);
        if (!ok) {
            std::fprintf(stderr, "Failed to load skin '%s'\n", skinId.c_str());
            return 1;
        }

        auto saveCgPng = [](CGImageRef img, const std::string& path) -> bool {
            if (!img) return false;
            NSString* ns = [NSString stringWithUTF8String:path.c_str()];
            NSURL* url = [NSURL fileURLWithPath:ns];
            CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)url,
                                                                        CFSTR("public.png"), 1, nullptr);
            if (!dst) return false;
            CGImageDestinationAddImage(dst, img, nullptr);
            bool res = CGImageDestinationFinalize(dst);
            CFRelease(dst);
            return res;
        };

        auto clipNames = pack.loadedClipNames();
        int cell = pack.physSize();
        int cols = std::min<int>(4, std::max<int>(1, static_cast<int>(clipNames.size())));
        int rows = (static_cast<int>(clipNames.size()) + cols - 1) / cols;
        int sheetW = cols * cell;
        int sheetH = rows * cell;
        CGColorSpaceRef scs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGBitmapInfo bi = static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Little) |
                          static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst);
        CGContextRef sctx = CGBitmapContextCreate(nullptr, static_cast<size_t>(sheetW),
                                                  static_cast<size_t>(sheetH), 8,
                                                  static_cast<size_t>(sheetW) * 4, scs, bi);
        CGColorSpaceRelease(scs);

        if (sctx) {
            // Subtle light checkerboard background on contact sheet to verify clean alpha & ground shadows
            const int sq = 24;
            for (int y = 0; y < sheetH; y += sq) {
                for (int x = 0; x < sheetW; x += sq) {
                    bool dark = (((x / sq) + (y / sq)) & 1) != 0;
                    double v = dark ? 0.88 : 0.96;
                    CGContextSetRGBFillColor(sctx, v, v, v, 1.0);
                    CGContextFillRect(sctx, CGRectMake(x, y, sq, sq));
                }
            }
        }

        for (size_t i = 0; i < clipNames.size(); ++i) {
            CGImageRef fr = pack.previewFrame(clipNames[i]);
            if (!fr) continue;
            saveCgPng(fr, outDir + "/" + clipNames[i] + ".png");
            if (sctx) {
                int col = static_cast<int>(i) % cols;
                int row = static_cast<int>(i) / cols;
                int gx = col * cell;
                int gy = (rows - 1 - row) * cell;
                CGContextDrawImage(sctx, CGRectMake(gx, gy, cell, cell), fr);
                // Hairline cell divider + faint baseline mark at anchorY
                CGContextSetRGBStrokeColor(sctx, 0.72, 0.72, 0.76, 0.6);
                CGContextSetLineWidth(sctx, 2.0);
                CGContextStrokeRect(sctx, CGRectMake(gx, gy, cell, cell));
                double footY = gy + (1.0 - target->anchorY) * cell;
                CGContextSetRGBStrokeColor(sctx, 0.95, 0.25, 0.25, 0.35);
                CGContextSetLineWidth(sctx, 1.5);
                CGContextMoveToPoint(sctx, gx + cell * 0.2, footY);
                CGContextAddLineToPoint(sctx, gx + cell * 0.8, footY);
                CGContextStrokePath(sctx);
            }
        }
        if (sctx) {
            CGImageRef sheetImg = CGBitmapContextCreateImage(sctx);
            if (sheetImg) {
                saveCgPng(sheetImg, outDir + "/_sheet.png");
                CGImageRelease(sheetImg);
            }
            CGContextRelease(sctx);
        }
        std::printf("Rendered %zu clips + contact sheet for skin '%s' (%s) to %s\n",
                    clipNames.size(), skinId.c_str(), target->nameZh.c_str(), outDir.c_str());
        pack.unload();
    }
    return 0;
}

int runRenderCursors(const std::string& outPath) {
    constexpr int CELL = 180;
    constexpr int W = CELL * 3, H = CELL * 3;
    cat::Canvas2D c;
    c.resize(W, H, nullptr);
    c.clear();

    const double bVals[3] = {-1.0, 0.0, 1.0};
    for (int row = 0; row < 3; ++row) {
        for (int col = 0; col < 3; ++col) {
            double x0 = col * CELL + 12.0;
            double y0 = row * CELL + 12.0;
            double sc = (CELL - 24.0) / 32.0;
            cat::LaserCursor::drawCatnipWand(c, x0, y0, sc, bVals[col], bVals[row]);
        }
    }
    catmac::savePremulBgraAsPng(outPath, c.pixels(), W, H, true);

    // Extra sheet: LaserDot + 5 green/red sticker resize arrows
    constexpr int EXW = CELL * 6, EXH = CELL * 2;
    cat::Canvas2D ex;
    ex.resize(EXW, EXH, nullptr);
    ex.clear();
    for (int row = 0; row < 2; ++row) {
        for (int col = 0; col < 6; ++col) {
            double x0 = col * CELL + 12.0;
            double y0 = row * CELL + 12.0;
            double sc = (CELL - 24.0) / 32.0;
            if (col == 0) {
                if (row == 0) cat::LaserCursor::drawCatnipWand(ex, x0, y0, sc, 0.0, 0.0);
                else cat::LaserCursor::drawLaserDot(ex, x0, y0, sc);
            } else {
                cat::LaserCursor::drawResizeArrow(ex, x0, y0, sc, col - 1, row == 1);
            }
        }
    }
    std::string exPath = outPath;
    size_t dot = exPath.rfind('.');
    if (dot != std::string::npos) exPath.insert(dot, "_extras");
    else exPath += "_extras.png";
    catmac::savePremulBgraAsPng(exPath, ex.pixels(), EXW, EXH, true);
    std::printf("Rendered cursor sheets: %s and %s\n", outPath.c_str(), exPath.c_str());
    return 0;
}

int runSelfTest() {
    std::string logPath = catmac::getPortableDir() + "/test_mac.log";
    std::ofstream log(logPath, std::ios::trunc);
    int fails = 0;
    auto check = [&](bool cond, const char* name) {
        log << (cond ? "[PASS] " : "[FAIL] ") << name << "\n";
        std::printf("%s %s\n", cond ? "[PASS]" : "[FAIL]", name);
        if (!cond) ++fails;
    };

    @autoreleasepool {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];

        // 1) Zero GPU context check (no MetalKit / WebKit / JSC loaded)
        check(catmac::checkZeroGpuContextLoaded(), "Zero MetalKit/WebKit/JSC loaded (0 MiB VRAM software pipeline)");

        // 2) Transparent premultiplied BGRA sprite rendering & pixel verification across all 4 coats
        cat::RasterScratch scratch;
        catmac::MacLayeredSprite sprite;
        check(sprite.create(kCGStatusWindowLevel + 1), "MacLayeredSprite create");
        sprite.canvas().setScratch(&scratch);
        sprite.ensureSize(480, 480);

        cat::CatRig rig;
        const auto& clips = cat::CatClips::instance();
        const cat::CatCoat coats[4] = {
            cat::CatCoat::Black, cat::CatCoat::Orange, cat::CatCoat::Calico, cat::CatCoat::Jianzhou
        };
        for (int ci = 0; ci < 4; ++ci) {
            auto& ctx = sprite.canvas();
            ctx.resetState();
            ctx.clear();
            ctx.save();
            ctx.scale(2.0, 2.0);
            cat::CatPose pose = clips.eval(cat::ClipId::Idle, 0.25, -45.0 * cat::DEG);
            pose.root.yaw += -45.0 * cat::DEG;
            cat::CatRig::DrawOpts opts;
            opts.x = 120.0; opts.y = 152.0; opts.scale = 0.78; opts.coat = coats[ci];
            rig.draw(ctx, pose, opts);
            ctx.restore();

            int opaque = 0, semi = 0, empty = 0;
            const uint32_t* px = sprite.pixels();
            for (int i = 0; i < 480 * 480; ++i) {
                uint32_t a = (px[i] >> 24) & 0xFFu;
                if (a == 0) ++empty;
                else if (a == 255) ++opaque;
                else ++semi;
            }
            bool ok = (opaque > 2000 && semi > 200 && empty > 150000);
            char buf[96];
            std::snprintf(buf, sizeof(buf), "Coat #%d render alpha (opaque=%d semi=%d empty=%d)", ci, opaque, semi, empty);
            check(ok, buf);
        }

        // 3) Evaluate all 21 animation clips cleanly (zero NaN/Inf)
        bool allClipsFinite = true;
        for (int i = 0; i < static_cast<int>(cat::ClipId::Count); ++i) {
            cat::CatPose p = clips.eval(static_cast<cat::ClipId>(i), 0.45, -45.0 * cat::DEG);
            double fields[cat::CatPose::TOTAL_FIELDS];
            p.packAll(fields);
            for (double v : fields) {
                if (!std::isfinite(v)) { allClipsFinite = false; break; }
            }
        }
        check(allClipsFinite, "All 21 CatClips evaluate finite poses");

        // 4) Controller state machine + multi-monitor remap + playful interactions
        cat::CatController ctrl(400.0, 300.0, 0.78, false);
        ctrl.setBounds(1440.0, 900.0);
        ctrl.setFunAnimations(true);
        double t = 1000.0;
        ctrl.pointerMove(900.0, 500.0, t);
        for (int k = 0; k < 20; ++k) { t += 16.0; ctrl.update(0.016, t); }
        ctrl.press(cat::PawSide::Left, 900.0, 500.0, t);
        const auto& fPaw = ctrl.update(0.016, t + 16.0);
        check(std::isfinite(fPaw.x) && std::isfinite(fPaw.y), "CatController chase & paw swat");

        ctrl.onClipboardCopy(t + 100.0);
        const auto& fClip = ctrl.update(0.016, t + 116.0);
        check(fClip.clipNoteAlpha > 0.5, "Clipboard copy paper-note animation active");

        ctrl.onClipboardPaste(t + 800.0);
        const auto& fPaste = ctrl.update(0.016, t + 816.0);
        check(fPaste.clipNoteToss > 0.0, "Clipboard paste paper-note toss active");

        ctrl.remapMonitor(0.0, 0.0, 1.0, 1440.0, 0.0, 1.0, 1920.0, 1080.0);
        const auto& fRemap = ctrl.update(0.016, t + 832.0);
        check(std::isfinite(fRemap.x) && std::isfinite(fRemap.y), "Multi-monitor coordinate remap");

        // 5) Elastic cursor art & YarnBall rasterization
        cat::Canvas2D cCur;
        cCur.resize(72, 72, nullptr);
        cCur.clear();
        cat::LaserCursor::drawCatnipWand(cCur, 4.0, 4.0, 2.0, -0.75, 0.5);
        int wandPx = 0;
        for (int i = 0; i < 72 * 72; ++i) if (((cCur.pixels()[i] >> 24) & 0xFFu) > 0) ++wandPx;
        check(wandPx > 300, "Elastic Catnip Wand cursor rasterization");

        cCur.clear();
        cat::LaserCursor::drawLaserDot(cCur, 4.0, 4.0, 2.0);
        int dotPx = 0;
        for (int i = 0; i < 72 * 72; ++i) if (((cCur.pixels()[i] >> 24) & 0xFFu) > 0) ++dotPx;
        check(dotPx > 80, "Red Laser Dot cursor rasterization");

        cCur.clear();
        cat::LaserCursor::drawResizeArrow(cCur, 4.0, 4.0, 2.0, 0, false);
        int arrPx = 0;
        for (int i = 0; i < 72 * 72; ++i) if (((cCur.pixels()[i] >> 24) & 0xFFu) > 0) ++arrPx;
        check(arrPx > 120, "Sticker resize arrow cursor rasterization");

        cat::YarnBall yb;
        yb.beginAt(120.0, 120.0, 400.0, 400.0, 1.0);
        yb.carry(140.0, yb.z + 25.0, 0.016);
        yb.step(0.016, true);
        sprite.canvas().resetState();
        sprite.canvas().clear();
        sprite.canvas().save();
        sprite.canvas().scale(2.0, 2.0);
        yb.draw(sprite.canvas());
        sprite.canvas().restore();
        int yarnPx = 0;
        for (int i = 0; i < 480 * 480; ++i) if (((sprite.pixels()[i] >> 24) & 0xFFu) > 128) ++yarnPx;
        check(yarnPx > 1200, "3D rotating YarnBall rasterization");

        // 6) Background cursor CGS bridge, CGCursorIsVisible watchdog & screen capture exclusion
        sprite.setExcludeFromCapture(true);
        check(sprite.panel().sharingType == NSWindowSharingNone, "Hide from screen capture (NSWindowSharingNone)");
        check(catmac::CgsBridge::get().enableBackgroundCursorControl(), "CGS SetsCursorInBackground available");
        check(catmac::CgsBridge::get().hasCursorVisQuery(), "CGCursorIsVisible watchdog query available");
        check(!catmac::isGameOrVideoApp([NSRunningApplication currentApplication]), "Non-game app not treated as game/video");

        // 7) Portable preferences round-trip
        MacApp tmpApp;
        tmpApp.selfTest = true;
        tmpApp.coat = cat::CatCoat::Jianzhou;
        tmpApp.sizeVal = 116;
        tmpApp.fpsCap = 120;
        tmpApp.cursorStyle = cat::CursorStyle::Dot;
        tmpApp.yarnMode = YarnMode::Disabled;
        tmpApp.hideFromCapture = true;
        tmpApp.langMode = LangMode::En;
        tmpApp.opacityPct = 70;
        tmpApp.followSpeed = 180;
        tmpApp.showPawprints = true;
        tmpApp.showPawPads = false;
        tmpApp.preferMetal = false;
        tmpApp.activeSkinId = "shinchan";
        std::string tmpPref = "/tmp/catcursor_mac_selftest_prefs.txt";
        check(tmpApp.savePrefsToFile(tmpPref), "Preferences save to file");
        MacApp loaded;
        check(loaded.loadPrefsFromFile(tmpPref) &&
              loaded.coat == cat::CatCoat::Jianzhou &&
              loaded.sizeVal == 116 &&
              loaded.fpsCap == 120 &&
              loaded.cursorStyle == cat::CursorStyle::Dot &&
              loaded.yarnMode == YarnMode::Disabled &&
              loaded.hideFromCapture == true &&
              loaded.langMode == LangMode::En &&
              loaded.opacityPct == 70 &&
              loaded.followSpeed == 180 &&
              loaded.showPawprints == true &&
              loaded.showPawPads == false &&
              loaded.preferMetal == false &&
              loaded.activeSkinId == "shinchan",
              "Preferences reload round-trip");
        check(cat::compareSemVer("1.1.4", "v1.1.5") == -1 &&
              cat::compareSemVer("1.1.5", "v1.1.5") == 0 &&
              cat::extractTagFromReleaseUrl("https://github.com/Nemo-TuTu/CatCursor-Native/releases/tag/v1.2.0") == "v1.2.0",
              "SemVer update comparison & tag extraction");
        std::remove(tmpPref.c_str());

        // 7a) Character Skin Pack discovery, alpha-cropped frame baking & 120Hz step check
        {
            auto skins = catmac::MacSpritePack::discoverSkins();
            if (!skins.empty()) {
                CGColorSpaceRef scs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                for (const auto& sk : skins) {
                    catmac::MacSpritePack sp;
                    bool okLoad = sp.load(sk, 240, 78, 2.0, scs);
                    CGImageRef fr = okLoad ? sp.previewFrame("idle") : nullptr;
                    size_t expectPx = static_cast<size_t>(sp.physSize());
                    bool okFrame = (fr != nullptr && expectPx >= 144 && expectPx <= 480 &&
                                    CGImageGetWidth(fr) == expectPx && CGImageGetHeight(fr) == expectPx);
                    double hopY = 0.0;
                    cat::CatController::FrameOut dummyOut{};
                    dummyOut.state = "walk";
                    dummyOut.scale = 0.78;
                    dummyOut.pose.root.yaw = -1.2; // facing left -> exercises lazy flip or native run_left
                    CGImageRef walkFr = okLoad ? sp.stepAndGetFrame(dummyOut, 0.016, 100.0, false, hopY) : nullptr;
                    bool okLook = true;
                    if (okLoad && sp.hasLook16()) {
                        cat::CatController::FrameOut idleOut{};
                        idleOut.state = "idle";
                        idleOut.scale = 0.78;
                        CGImageRef lkFr = sp.stepAndGetFrame(idleOut, 0.016, 100.0, false, hopY, 80.0, -60.0, true);
                        okLook = (lkFr != nullptr && CGImageGetWidth(lkFr) == expectPx);
                    }
                    char sbuf[180];
                    std::snprintf(sbuf, sizeof(sbuf), "Skin '%s' tight load & step (%zu clips%s, %zux%zu Retina)",
                                  sk.id.c_str(), sp.loadedClipNames().size(),
                                  sp.hasLook16() ? "+16dir" : "", expectPx, expectPx);
                    check(okLoad && okFrame && walkFr != nullptr && okLook, sbuf);
                    sp.unload();
                }
                CGColorSpaceRelease(scs);
            }
        }

        // 7a-2) 3D GLB/VRM Model Engine discovery, GPU skinning & offscreen alpha verification
        {
            MacApp mPref;
            mPref.selfTest = true;
            mPref.activeModelId = "shiba";
            std::string mTmp = "/tmp/catcursor_mac_selftest_glb_prefs.txt";
            MacApp mLoaded;
            bool mPrefOk = mPref.savePrefsToFile(mTmp) && mLoaded.loadPrefsFromFile(mTmp) &&
                           mLoaded.activeModelId == "shiba" && mLoaded.activeSkinId.empty();
            std::remove(mTmp.c_str());
            check(mPrefOk, "3D GLB model preferences round-trip (glb:<id>)");

            auto models = catmac::MacGlbEngine::discoverModels();
            if (!models.empty()) {
                catmac::MacMetalSprite mSp;
                if (mSp.initOffscreenOnly()) {
                    catmac::MacGlbEngine glb;
                    bool gpuOk = glb.initGpu(mSp.device(), mSp.library());
                    check(gpuOk, "MacGlbEngine Metal 3.2 GPU skinning + sticker pipeline init");
                    if (gpuOk) {
                        std::vector<uint32_t> gPx;
                        for (const auto& mm : models) {
                            bool loadedOk = glb.loadModel(mm, mSp.commandQueue());
                            cat::CatController::FrameOut df{};
                            df.state = "run";
                            df.scale = 0.78;
                            df.pose.root.yaw = -0.5;
                            if (loadedOk) glb.stepAnimation(df, 0.016, 100.0, false);
                            bool renOk = loadedOk && mSp.renderOffscreenGlb(glb, 480, 480, 2.0, 240.0, 78, gPx);
                            int opaque = 0, semi = 0, empty = 0;
                            for (uint32_t pxv : gPx) {
                                uint32_t a = (pxv >> 24) & 0xFFu;
                                if (a == 0) ++empty;
                                else if (a == 255) ++opaque;
                                else ++semi;
                            }
                            char gbuf[160];
                            std::snprintf(gbuf, sizeof(gbuf),
                                          "3D GLB '%s' load & render (%zu tris, %zu anims, opaque=%d semi=%d)",
                                          mm.id.c_str(), glb.triangleCount(), glb.animationCount(), opaque, semi);
                            check(renOk && opaque > 1500 && semi > 150 && empty > 100000, gbuf);
                        }
                    }
                    glb.destroy();
                    mSp.destroy();
                }
            }
        }

        // 7b) Metal SDF packing, offscreen 4-coat rendering & panel capture-exclusion check
        {
            check(sizeof(cat::CatMetalScene) <= 4096, "CatMetalScene fits in 4KB setFragmentBytes limit");
            bool allMetalScenesFinite = true;
            for (int i = 0; i < static_cast<int>(cat::ClipId::Count); ++i) {
                cat::CatPose p = clips.eval(static_cast<cat::ClipId>(i), 0.45, -45.0 * cat::DEG);
                cat::CatRig::DrawOpts o;
                o.x = 120.0; o.y = 152.0; o.scale = 0.78; o.coat = cat::CatCoat::Calico;
                auto solved = rig.solvePose(p, o.coat);
                auto sc = cat::CatRig::packMetalScene(solved, p, o, 480, 480, 2.0, 0.0, 0.0, true);
                const float* fptr = reinterpret_cast<const float*>(&sc);
                for (size_t k = 0; k < sizeof(sc) / sizeof(float); ++k) {
                    if (k >= offsetof(cat::CatMetalScene, flags) / sizeof(float) &&
                        k < (offsetof(cat::CatMetalScene, flags) + sizeof(sc.flags)) / sizeof(float)) continue;
                    if (!std::isfinite(fptr[k])) { allMetalScenesFinite = false; break; }
                }
            }
            check(allMetalScenesFinite, "All 21 CatClips pack finite CatMetalScene structs");

            catmac::MacMetalSprite metalSp;
            bool mCreated = metalSp.create(kCGStatusWindowLevel + 1);
            check(mCreated, "MacMetalSprite create & shader pipeline load");
            if (mCreated) {
                metalSp.setExcludeFromCapture(true);
                check(metalSp.panel().sharingType == NSWindowSharingNone,
                      "MacMetalSprite hide from screen capture (NSWindowSharingNone)");
                std::vector<uint32_t> mPx;
                for (int ci = 0; ci < 4; ++ci) {
                    cat::CatPose pose = clips.eval(cat::ClipId::Idle, 0.25, -45.0 * cat::DEG);
                    pose.root.yaw += -45.0 * cat::DEG;
                    cat::CatRig::DrawOpts o;
                    o.x = 120.0; o.y = 152.0; o.scale = 0.78; o.coat = coats[ci];
                    auto solved = rig.solvePose(pose, o.coat);
                    auto sc = cat::CatRig::packMetalScene(solved, pose, o, 480, 480, 2.0, 0.0, 0.0, true);
                    bool rok = metalSp.renderOffscreen(sc, pose, solved, o, rig, &scratch, 0.0, 0.0, 2.0, 480, 480, mPx);
                    int opaque = 0, semi = 0, empty = 0;
                    for (uint32_t pxv : mPx) {
                        uint32_t a = (pxv >> 24) & 0xFFu;
                        if (a == 0) ++empty;
                        else if (a == 255) ++opaque;
                        else ++semi;
                    }
                    bool ok = rok && (opaque > 2000 && semi > 200 && empty > 150000);
                    char mbuf[112];
                    std::snprintf(mbuf, sizeof(mbuf),
                                  "Metal coat #%d render alpha (opaque=%d semi=%d empty=%d, metallib=%s)",
                                  ci, opaque, semi, empty, metalSp.loadedFromPrecompiledMetallib() ? "YES" : "NO");
                    check(ok, mbuf);
                }
                metalSp.destroy();
            }
        }

        // 8) End-to-end Yarn Ball drag pipeline verification (LeftDown -> move >3pt -> beginYarn -> render)
        {
            MacApp dragApp;
            dragApp.selfTest = true;
            dragApp.preferMetal = false;
            dragApp.yarnMode = YarnMode::HideOnFileDrag;
            dragApp.initActiveCatWindow(kCGStatusWindowLevel + 1);
            dragApp.yarnWin.create(kCGStatusWindowLevel + 1);
            dragApp.applyCaptureVisibility();
            dragApp.yarnWin.setExcludeFromCapture(true);
            dragApp.updateMonitorFor(400.0, 400.0, true);
            double t0 = 5000.0;
            dragApp.onLeftButtonDown(400.0, 400.0, t0);
            dragApp.pollPointer(420.0, 415.0, t0 + 16.0);
            dragApp.renderFrame(t0 + 32.0);
            bool yarnOk = dragApp.dragging && dragApp.yarnActive && dragApp.yarnHeld &&
                          dragApp.yarnWin.visible() && dragApp.yarnWin.width() > 64;
            check(yarnOk, "End-to-end blank-area drag launches & renders YarnBall window");
            dragApp.releaseBallFromInput(420.0, 415.0, t0 + 48.0);
            check(!dragApp.dragging && !dragApp.yarnHeld, "YarnBall releases cleanly on LeftUp");
            // Also verify drag still launches YarnBall when hardware button query reads 0
            // (e.g. 3rd-party left-handed mouse remappers / Trackpad 3-finger drag / stylus)!
            dragApp.selfTestLeftDown = 0;
            dragApp.onLeftButtonDown(400.0, 400.0, t0 + 80.0, true);
            dragApp.pollPointer(425.0, 415.0, t0 + 96.0);
            dragApp.renderFrame(t0 + 112.0);
            check(dragApp.dragging && dragApp.yarnActive && dragApp.yarnHeld && !dragApp.dragSeenHwDown,
                  "Hook-originated drag survives zeroed hardware button state (3-finger / remapped mouse)");
            dragApp.releaseBallFromInput(425.0, 415.0, t0 + 128.0);
            dragApp.selfTestLeftDown = -1;
            dragApp.shutdown();
        }

        // 9) Top-edge anti-butt-cover rest yaw & exact cursor-hotspot occlusion auto-fade check
        {
            cat::CatController topCtrl(500.0, 300.0, 0.78, false);
            topCtrl.setBounds(1440.0, 900.0);
            double t = 1000.0;
            // Move straight north to y=42 near top bar (exact user screenshot scenario)
            for (int k = 1; k <= 30; ++k) {
                t += 16.0;
                topCtrl.pointerMove(500.0, 300.0 - (258.0 * k / 30.0), t);
                topCtrl.update(0.016, t);
            }
            // Wait 1.6s to settle into rest yaw
            for (int k = 0; k < 100; ++k) {
                t += 16.0;
                topCtrl.update(0.016, t);
            }
            const auto& settled = topCtrl.update(0.016, t + 16.0);
            bool avoidedButtCover = (std::fabs(std::sin(settled.pose.root.yaw)) > 0.45);
            check(avoidedButtCover, "Top-edge rest yaw parks beside cursor instead of facing straight North");
        }

        sprite.destroy();

        auto mem = catmac::queryProcessMemory();
        char memBuf[128];
        std::snprintf(memBuf, sizeof(memBuf), "Process memory (physFootprint=%.2f MB, RSS=%.2f MB)",
                      mem.physFootprintMB, mem.residentMB);
        log << "[INFO] " << memBuf << "\n";
        std::printf("[INFO] %s\n", memBuf);
    }

    log << "RESULT: " << (fails == 0 ? "ALL PASSED" : "FAILED") << " (fails=" << fails << ")\n";
    std::printf("Self-test complete: %s (fails=%d, log=%s)\n",
                fails == 0 ? "ALL PASSED" : "FAILED", fails, logPath.c_str());
    return fails == 0 ? 0 : 1;
}

int runBenchSingle(int seconds, bool useMetal, std::ofstream& log) {
    @autoreleasepool {
        catmac::MonitorMetrics mm = catmac::queryMonitorForCgPoint(100.0, 100.0);
        double scale = mm.backingScale;
        SpriteBox box = spriteBoxForSize(78);
        int physCat = static_cast<int>(std::lround(box.dipSize * scale));

        cat::RasterScratch scratch;
        catmac::MacLayeredSprite cpuWin;
        catmac::MacMetalSprite metalWin;
        if (useMetal) {
            if (!metalWin.create(kCGStatusWindowLevel + 1)) {
                std::fprintf(stderr, "[Metal] unavailable, skipping Metal benchmark\n");
                return 1;
            }
            metalWin.prewarmCoat(static_cast<uint32_t>(cat::CatCoat::Calico));
            metalWin.setExcludeFromCapture(true);
            metalWin.ensureSize(physCat, physCat);
        } else {
            cpuWin.create(kCGStatusWindowLevel + 1);
            cpuWin.setExcludeFromCapture(true);
            cpuWin.canvas().setScratch(&scratch);
            cpuWin.ensureSize(physCat, physCat);
        }

        cat::CatRig rig;
        cat::CatController ctrl(400.0, 300.0, 0.78, false);
        ctrl.setBounds(mm.monRect.width(), mm.monRect.height());

        std::vector<double> renderTimes;
        std::vector<double> gpuTimes;
        renderTimes.reserve(seconds * 1200);
        gpuTimes.reserve(seconds * 1200);

        double tStart = catmac::nowMs();
        double tEnd = tStart + seconds * 1000.0;
        double simNow = tStart;
        double angle = 0.0;

        while (catmac::nowMs() < tEnd) {
            @autoreleasepool {
                double f0 = catmac::nowMs();
                angle += 0.08;
                double mx = 400.0 + std::cos(angle) * 220.0;
                double my = 300.0 + std::sin(angle) * 140.0;
                simNow += 8.33;
                ctrl.pointerMove(mx, my, simNow);
                const auto& p = ctrl.update(0.00833, simNow);

                double idealX = std::round(p.x) - box.anchorX;
                double idealY = std::round(p.y) - box.anchorY;
                cat::CatRig::DrawOpts opts;
                opts.x = p.x; opts.y = p.y; opts.scale = p.scale; opts.coat = cat::CatCoat::Calico;
                opts.showPawPads = true;

                if (useMetal) {
                    auto solved = rig.solvePose(p.pose, opts.coat);
                    auto sc = cat::CatRig::packMetalScene(solved, p.pose, opts, physCat, physCat, scale, idealX, idealY, true);
                    double gpuMs = 0.0;
                    metalWin.renderBenchFrame(sc, physCat, physCat, gpuMs);
                    if (gpuMs > 0.0) gpuTimes.push_back(gpuMs);
                } else {
                    auto& ctx = cpuWin.canvas();
                    ctx.resetState();
                    ctx.clear();
                    ctx.save();
                    ctx.scale(scale, scale);
                    ctx.translate(-idealX, -idealY);
                    rig.draw(ctx, p.pose, opts);
                    ctx.restore();
                    cpuWin.present(mm.monRect.left + idealX, mm.monRect.top + idealY,
                                   box.dipSize, box.dipSize, scale, 255);
                }

                double dtMs = catmac::nowMs() - f0;
                renderTimes.push_back(dtMs);
            }
        }

        // Also run a real 120Hz RunLoop-paced live CAMetalLayer present pass with fast-moving origin
        // so we measure true live present CPU latency & physFootprint (including presentsWithTransaction sync).
        double livePresAvg = 0.0, livePresP95 = 0.0, livePresMax = 0.0;
        if (useMetal) {
            std::vector<double> presTimes;
            presTimes.reserve(60);
            for (int k = 0; k < 60; ++k) {
                @autoreleasepool {
                    angle += 0.14;
                    double mx = 400.0 + std::cos(angle) * 280.0;
                    double my = 300.0 + std::sin(angle) * 180.0;
                    simNow += 8.33;
                    ctrl.pointerMove(mx, my, simNow);
                    const auto& p = ctrl.update(0.00833, simNow);
                    double idealX = std::round(p.x) - box.anchorX;
                    double idealY = std::round(p.y) - box.anchorY;
                    cat::CatRig::DrawOpts opts;
                    opts.x = p.x; opts.y = p.y; opts.scale = p.scale; opts.coat = cat::CatCoat::Calico;
                    opts.showPawPads = true;
                    double p0 = catmac::nowMs();
                    auto solved = rig.solvePose(p.pose, opts.coat);
                    auto sc = cat::CatRig::packMetalScene(solved, p.pose, opts, physCat, physCat, scale, idealX, idealY, true);
                    metalWin.renderAndPresent(sc, p.pose, solved, opts, rig, &scratch,
                                              idealX, idealY, mm.monRect.left + idealX, mm.monRect.top + idealY,
                                              box.dipSize, box.dipSize, scale, 255);
                    [CATransaction flush];
                    presTimes.push_back(catmac::nowMs() - p0);
                    double spent = catmac::nowMs() - p0;
                    double remSec = std::max(0.0005, (8.33 - spent) / 1000.0);
                    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:remSec]];
                }
            }
            std::sort(presTimes.begin(), presTimes.end());
            double ps = 0.0;
            for (double v : presTimes) ps += v;
            livePresAvg = ps / presTimes.size();
            livePresP95 = presTimes[static_cast<size_t>(presTimes.size() * 0.95)];
            livePresMax = presTimes.back();
        }

        auto mem = catmac::queryProcessMemory();
        bool zeroGpu = catmac::checkZeroGpuContextLoaded();
        if (useMetal) metalWin.destroy();
        else cpuWin.destroy();

        std::sort(renderTimes.begin(), renderTimes.end());
        double sum = 0.0;
        for (double v : renderTimes) sum += v;
        double avg = renderTimes.empty() ? 0.0 : (sum / renderTimes.size());
        double p50 = renderTimes.empty() ? 0.0 : renderTimes[renderTimes.size() / 2];
        double p95 = renderTimes.empty() ? 0.0 : renderTimes[static_cast<size_t>(renderTimes.size() * 0.95)];
        double p99 = renderTimes.empty() ? 0.0 : renderTimes[static_cast<size_t>(renderTimes.size() * 0.99)];
        double mx  = renderTimes.empty() ? 0.0 : renderTimes.back();
        double maxFps = avg > 0.0 ? (1000.0 / avg) : 0.0;

        double gpuAvg = 0.0;
        if (!gpuTimes.empty()) {
            double gSum = 0.0;
            for (double v : gpuTimes) gSum += v;
            gpuAvg = gSum / gpuTimes.size();
        }

        char summary[512];
        if (useMetal) {
            std::snprintf(summary, sizeof(summary),
                          "[Metal] Bench %ds @ %.1fx (%dx%d px): frames=%zu avg=%.2fms (gpu=%.2fms, %.0f FPS max) p50=%.2fms p95=%.2fms p99=%.2fms max=%.2fms | 120Hz livePresent avg=%.2fms p95=%.2fms max=%.2fms | physFootprint=%.2f MB RSS=%.2f MB | zeroMetaKit=%s",
                          seconds, scale, physCat, physCat, renderTimes.size(), avg, gpuAvg, maxFps, p50, p95, p99, mx,
                          livePresAvg, livePresP95, livePresMax,
                          mem.physFootprintMB, mem.residentMB, zeroGpu ? "YES" : "NO");
        } else {
            std::snprintf(summary, sizeof(summary),
                          "[CPU  ] Bench %ds @ %.1fx (%dx%d px): frames=%zu avg=%.2fms (%.0f FPS max) p50=%.2fms p95=%.2fms p99=%.2fms max=%.2fms | physFootprint=%.2f MB RSS=%.2f MB | zeroMetaKit=%s",
                          seconds, scale, physCat, physCat, renderTimes.size(), avg, maxFps, p50, p95, p99, mx,
                          mem.physFootprintMB, mem.residentMB, zeroGpu ? "YES" : "NO");
        }
        log << summary << "\n";
        std::printf("%s\n", summary);
    }
    return 0;
}

int runDiagPacingMode(const char* label, int seconds, bool useMetal, bool syncTx, bool sepCursorFlush, bool simulateSleepFx) {
    @autoreleasepool {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        MacApp app;
        app.selfTest = false;
        app.preferMetal = useMetal;
        app.coat = cat::CatCoat::Black;
        app.sizeVal = 55;
        app.fpsCap = 120;
        app.cursorStyle = cat::CursorStyle::Dot;
        app.showPawprints = false;
        app.hideFromCapture = true;
        app.autoPauseFullscreen = false;
        app.enableProfile = true;
        app.separateCursorFlush = sepCursorFlush;

        NSInteger spriteLevel = kCGStatusWindowLevel + 1;
        if (!app.initActiveCatWindow(spriteLevel) || !app.yarnWin.create(spriteLevel)) return 1;
        if (useMetal) app.metalCatWin.setPresentsWithTransaction(syncTx);
        app.cursorMgr.init(true);
        app.applyCaptureVisibility();
        app.updateMonitorFor(400.0, 400.0, true);
        app.ensureController(400.0, 400.0, catmac::nowMs());
        app.pollPointer(400.0, 400.0, catmac::nowMs());
        app.renderFrame(catmac::nowMs()); // orders window on-screen so NSWindow displayLink attaches to display!

        struct rusage ruStart{};
        getrusage(RUSAGE_SELF, &ruStart);
        double wallStart = catmac::nowMs();
        double wallEnd = wallStart + seconds * 1000.0;

        struct DiagData {
            std::vector<double> tickGaps, dlGaps, dlPeriods, mainTimes;
            std::vector<double> curTimes, nextDTimes, encTimes, waitSTimes, presTimes, fxTimes, comTimes;
            double prevTick = 0.0;
            double prevDlTs = 0.0;
            double simAngle = 0.0;
            int st12 = 0, st17 = 0, st25 = 0;
            bool done = false;
        } d;
        d.tickGaps.reserve(seconds * 140);
        d.dlGaps.reserve(seconds * 140);
        d.dlPeriods.reserve(seconds * 140);
        d.mainTimes.reserve(seconds * 140);

        DiagData* dp = &d;
        MacApp* appPtr = &app;
        app.displayLinkTarget = [[CatDisplayLinkTarget alloc] init];
        app.displayLinkTarget.onTick = ^(double dlTs, double dlTargetTs) {
            double now = catmac::nowMs();
            if (now >= wallEnd) {
                dp->done = true;
                return;
            }
            @autoreleasepool {
                if (dp->prevTick > 0.0) {
                    double g = now - dp->prevTick;
                    dp->tickGaps.push_back(g);
                    if (g > 11.5) ++dp->st12;
                    if (g > 16.7) ++dp->st17;
                    if (g > 25.0) ++dp->st25;
                }
                dp->prevTick = now;
                if (dlTs > 0.0 && dlTargetTs > dlTs) {
                    dp->dlPeriods.push_back((dlTargetTs - dlTs) * 1000.0);
                }
                if (dp->prevDlTs > 0.0 && dlTs > dp->prevDlTs) {
                    dp->dlGaps.push_back((dlTs - dp->prevDlTs) * 1000.0);
                }
                if (dlTs > 0.0) dp->prevDlTs = dlTs;

                double mx = 400.0, my = 400.0;
                if (!simulateSleepFx) {
                    // Fast 2000+ DIP/s figure-8 whip across screen
                    dp->simAngle += 0.11;
                    mx = appPtr->monRect.left + appPtr->viewW * 0.5 + std::cos(dp->simAngle) * 420.0;
                    my = appPtr->monRect.top + appPtr->viewH * 0.5 + std::sin(dp->simAngle * 2.0) * 220.0;
                } else {
                    mx = appPtr->monRect.left + 400.0;
                    my = appPtr->monRect.top + 400.0;
                }
                appPtr->pollPointer(mx, my, now);
                if (simulateSleepFx && appPtr->ctrl && (now - wallStart) > 200.0) {
                    appPtr->ctrl->meow(0.8); // activates frontFxLayer_ MEOW! bubble continuously
                }
                appPtr->renderFrame(now);
                appPtr->armNextTimer(now, CFAbsoluteTimeGetCurrent());

                dp->mainTimes.push_back(appPtr->lastProf.totalMs);
                dp->curTimes.push_back(appPtr->lastProf.cursorMs);
                dp->nextDTimes.push_back(appPtr->lastProf.metal.nextDrawableMs);
                dp->encTimes.push_back(appPtr->lastProf.metal.encodeMs);
                dp->waitSTimes.push_back(appPtr->lastProf.metal.waitSchedMs);
                dp->presTimes.push_back(appPtr->lastProf.metal.presentMs);
                dp->fxTimes.push_back(appPtr->lastProf.metal.fxMs);
                dp->comTimes.push_back(appPtr->lastProf.catCommitMs);
            }
        };
        app.rebindDisplayLink();
        app.armNextTimer(wallStart, CFAbsoluteTimeGetCurrent());

        while (!d.done && catmac::nowMs() < wallEnd + 300.0) {
            @autoreleasepool {
                NSEvent* ev = [NSApp nextEventMatchingMask:NSEventMaskAny
                                                 untilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]
                                                    inMode:NSDefaultRunLoopMode
                                                   dequeue:YES];
                if (ev) [NSApp sendEvent:ev];
            }
        }

        double wallDurMs = std::max(1.0, catmac::nowMs() - wallStart);
        struct rusage ruEnd{};
        getrusage(RUSAGE_SELF, &ruEnd);
        auto tvMs = [](const struct timeval& tv) { return tv.tv_sec * 1000.0 + tv.tv_usec / 1000.0; };
        double cpuMs = (tvMs(ruEnd.ru_utime) - tvMs(ruStart.ru_utime)) +
                       (tvMs(ruEnd.ru_stime) - tvMs(ruStart.ru_stime));
        double cpuPct = cpuMs / wallDurMs * 100.0;
        auto mem = catmac::queryProcessMemory();

        app.shutdown();

        auto pct = [](std::vector<double> v, double p) {
            if (v.empty()) return 0.0;
            std::sort(v.begin(), v.end());
            return v[std::min(v.size() - 1, static_cast<size_t>(v.size() * p))];
        };
        auto avg = [](const std::vector<double>& v) {
            if (v.empty()) return 0.0;
            double s = 0.0;
            for (double x : v) s += x;
            return s / v.size();
        };

        double fps = d.mainTimes.size() / (wallDurMs / 1000.0);
        std::printf("[DIAG %-18s] fps=%5.1f n=%3zu stut(>11.5=%2d >16.7=%2d >25=%2d) | "
                    "gap(p50=%4.2f p95=%4.2f p99=%5.2f max=%5.2f) dlPer(p50=%4.2f max=%5.2f) | "
                    "main(avg=%4.2f p95=%4.2f max=%5.2f) [cur=%4.2f nd=%4.2f enc=%4.2f waitS=%4.2f fx=%4.2f com=%4.2f] | "
                    "cpu=%4.1f%% mem=%4.1fMB\n",
                    label, fps, d.mainTimes.size(), d.st12, d.st17, d.st25,
                    pct(d.tickGaps, 0.50), pct(d.tickGaps, 0.95), pct(d.tickGaps, 0.99), pct(d.tickGaps, 1.0),
                    pct(d.dlPeriods, 0.50), pct(d.dlPeriods, 1.0),
                    avg(d.mainTimes), pct(d.mainTimes, 0.95), pct(d.mainTimes, 1.0),
                    avg(d.curTimes), avg(d.nextDTimes), avg(d.encTimes), avg(d.waitSTimes), avg(d.fxTimes), avg(d.comTimes),
                    cpuPct, mem.physFootprintMB);
        std::fflush(stdout);
        return 0;
    }
}

int runDiagPacing(int seconds) {
    @autoreleasepool {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        std::printf("=== Real CADisplayLink 120Hz Pacing Diagnostic (%ds/mode, fast whip + FX) ===\n", seconds);
        runDiagPacingMode("metal_sync+2tx",    seconds, true,  true,  true,  false);
        runDiagPacingMode("metal_sync+1tx",    seconds, true,  true,  false, false);
        runDiagPacingMode("metal_async+1tx",   seconds, true,  false, false, false);
        runDiagPacingMode("metal_sync+fx120",  seconds, true,  true,  false, true);
        runDiagPacingMode("metal_async+fx120", seconds, true,  false, false, true);
        runDiagPacingMode("cpu+1tx",           seconds, false, false, false, false);
    }
    return 0;
}

int runBench(int seconds, int mode) {
    // mode: 0 = compare CPU then Metal, 1 = CPU only, 2 = Metal only
    std::string logPath = catmac::getPortableDir() + "/bench_mac.log";
    std::ofstream log(logPath, std::ios::trunc);

    @autoreleasepool {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];

        if (mode == 0 || mode == 1) runBenchSingle(seconds, false, log);
        if (mode == 0 || mode == 2) runBenchSingle(seconds, true, log);
    }
    return 0;
}

} // namespace

@interface CatAppDelegate : NSObject <NSApplicationDelegate>
@end

@implementation CatAppDelegate
- (void)applicationDidChangeScreenParameters:(NSNotification*)notification {
    (void)notification;
    if (g_app) g_app->refreshDisplayMetrics(true);
}
- (void)applicationWillTerminate:(NSNotification*)notification {
    (void)notification;
    if (g_app) g_app->shutdown();
}
- (void)onSpaceOrWake:(NSNotification*)notification {
    (void)notification;
    if (g_app && !g_app->closing) {
        double now = catmac::nowMs();
        g_app->cursorMgr.onEnvironmentChanged(now);
        g_app->refreshDisplayMetrics(!g_app->suspended);
        g_app->checkFullscreen();
        g_app->reassertTopmost();
        // Re-assert topmost & cursor hide right after macOS Space-swipe transition finishes (~320ms)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 320 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (g_app && !g_app->closing && !g_app->suspended) {
                double t = catmac::nowMs();
                g_app->cursorMgr.onEnvironmentChanged(t);
                g_app->reassertTopmost();
            }
        });
    }
}
@end

int main(int argc, const char* argv[]) {
    std::string traceLogPath;
    if (const char* envTrace = std::getenv("CATCURSOR_TRACE_LOG")) {
        if (*envTrace) traceLogPath = envTrace;
    }
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--trace-log") == 0 && i + 1 < argc) {
            traceLogPath = argv[++i];
            continue;
        }
        if (std::strcmp(argv[i], "--diag-pacing") == 0) {
            int sec = (i + 1 < argc) ? std::max(1, std::atoi(argv[i + 1])) : 3;
            return runDiagPacing(sec);
        }
        if (std::strcmp(argv[i], "--restore") == 0) {
            catmac::MacCursorManager::forceRestoreGlobal();
            return 0;
        }
        if (std::strcmp(argv[i], "--self-test") == 0) {
            return runSelfTest();
        }
        if (std::strcmp(argv[i], "--bench") == 0) {
            int sec = (i + 1 < argc) ? std::max(1, std::atoi(argv[i + 1])) : 4;
            return runBench(sec, 0);
        }
        if (std::strcmp(argv[i], "--bench-cpu") == 0) {
            int sec = (i + 1 < argc) ? std::max(1, std::atoi(argv[i + 1])) : 4;
            return runBench(sec, 1);
        }
        if (std::strcmp(argv[i], "--bench-metal") == 0) {
            int sec = (i + 1 < argc) ? std::max(1, std::atoi(argv[i + 1])) : 4;
            return runBench(sec, 2);
        }
        if (std::strcmp(argv[i], "--bench-glb") == 0 && i + 1 < argc) {
            std::string mid = argv[i + 1];
            int sec = (i + 2 < argc) ? std::max(1, std::atoi(argv[i + 2])) : 3;
            return runBenchGlb(mid, sec);
        }
        if (std::strcmp(argv[i], "--render-samples") == 0 && i + 1 < argc) {
            return runRenderSamples(argv[i + 1]);
        }
        if (std::strcmp(argv[i], "--render-samples-metal") == 0 && i + 1 < argc) {
            return runRenderSamplesMetal(argv[i + 1]);
        }
        if (std::strcmp(argv[i], "--render-samples-glb") == 0 && i + 2 < argc) {
            return runRenderSamplesGlb(argv[i + 1], argv[i + 2]);
        }
        if (std::strcmp(argv[i], "--render-samples-skin") == 0 && i + 2 < argc) {
            return runRenderSamplesSkin(argv[i + 1], argv[i + 2]);
        }
        if (std::strcmp(argv[i], "--render-cursors") == 0 && i + 1 < argc) {
            return runRenderCursors(argv[i + 1]);
        }
    }

    catmac::SingleInstanceLock instanceLock;
    if (!instanceLock.acquire()) {
        return 2;
    }

    @autoreleasepool {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        [NSApplication sharedApplication];
        // Pure menu-bar agent app: no Dock icon, never steals focus
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

        CatAppDelegate* delegate = [[CatAppDelegate alloc] init];
        [NSApp setDelegate:delegate];

        MacApp app;
        g_app = &app;
        app.bgPollQueue = dispatch_queue_create("com.catcursor.bgpoll",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        app.loadPrefs();
        app.refreshAvailableModels();
        app.refreshAvailableSkins();
        if (!app.activeModelId.empty() && !app.findModelMeta(app.activeModelId)) {
            app.activeModelId.clear();
        }
        if (!app.activeSkinId.empty() && !app.findSkinMeta(app.activeSkinId)) {
            app.activeSkinId.clear();
        }
        if (!traceLogPath.empty()) app.openTraceLog(traceLogPath);

        // Ensure cursor is always restored even on SIGTERM / SIGINT
        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        dispatch_source_t sigTerm = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigTerm, ^{ [NSApp terminate:nil]; });
        dispatch_resume(sigTerm);
        dispatch_source_t sigInt = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigInt, ^{ [NSApp terminate:nil]; });
        dispatch_resume(sigInt);

        // Register Space, App-Switch & Sleep/Wake observers
        NSNotificationCenter* wsnc = [NSWorkspace sharedWorkspace].notificationCenter;
        [wsnc addObserver:delegate selector:@selector(onSpaceOrWake:) name:NSWorkspaceActiveSpaceDidChangeNotification object:nil];
        [wsnc addObserver:delegate selector:@selector(onSpaceOrWake:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
        [wsnc addObserver:delegate selector:@selector(onSpaceOrWake:) name:NSWorkspaceScreensDidWakeNotification object:nil];
        [wsnc addObserver:delegate selector:@selector(onSpaceOrWake:) name:NSWorkspaceDidWakeNotification object:nil];

        // Create floating sprite windows (Metal hybrid by default, auto-falling back to CPU if unavailable)
        NSInteger spriteLevel = kCGStatusWindowLevel + 1;
        if (!app.initActiveCatWindow(spriteLevel) || !app.yarnWin.create(spriteLevel)) {
            g_app = nullptr;
            return 1;
        }
        app.cursorMgr.init(app.hideFromCapture);
        app.applyCaptureVisibility();
        app.startAssetHotWatchers();
        app.lastGenPbCount = catmac::getGeneralPasteboardChangeCount();

        // Native macOS Menu Bar status item + cascading NSMenu
        app.trayMenu.create(
            [&app]() { return app.getTrayMenuState(); },
            [&app](NSInteger cmdId) { app.handleCommand(cmdId); },
            [&app](int pct, bool saveNow) {
                app.opacityPct = std::clamp(pct, 20, 100);
                app.catAlpha = app.catAlphaTarget = 255.0 * (app.opacityPct / 100.0);
                if (saveNow) {
                    app.opacityDirty = false;
                    app.savePrefs();
                } else {
                    app.opacityDirty = true;
                }
                if (!app.suspended && !app.closing) {
                    double now = catmac::nowMs();
                    app.renderFrame(now);
                    app.armNextTimer(now);
                }
            },
            [&app](int spd, bool saveNow) {
                app.followSpeed = cat::normalizeFollowSpeed(spd);
                if (app.ctrl) app.ctrl->setFollowSpeed(app.followSpeed);
                if (saveNow) {
                    app.followSpeedDirty = false;
                    app.savePrefs();
                } else {
                    app.followSpeedDirty = true;
                }
            },
            [&app](bool open) {
                app.menuOpen = open;
                app.cursorMgr.setMenuSuspended(open);
                if (open) {
                    app.refreshAvailableModels();
                    app.refreshAvailableSkins();
                }
                if (open && (app.hasOrigin || app.dragging || app.yarnActive)) {
                    app.hasOrigin = false;
                    app.dragSeenHwDown = false;
                    app.dragFromHook = false;
                    app.cancelYarnImmediately();
                } else if (!open) {
                    bool needSave = false;
                    if (app.opacityDirty) { app.opacityDirty = false; needSave = true; }
                    if (app.followSpeedDirty) { app.followSpeedDirty = false; needSave = true; }
                    if (needSave) app.savePrefs();
                    if (!app.suspended) {
                        double now = catmac::nowMs();
                        CGPoint pt = catmac::currentMouseCgPoint();
                        app.pollPointer(pt.x, pt.y, now);
                        app.renderFrame(now);
                        app.armNextTimer(now);
                    }
                }
            });

        // Create native macOS 27+ hardware VSync CADisplayLink
        CFRunLoopTimerContext tctx{};
        tctx.info = &app;
        app.displayLinkTarget = [[CatDisplayLinkTarget alloc] init];
        MacApp* appPtr = &app;
        app.displayLinkTarget.onTick = ^(double dlTs, double dlTargetTs) {
            if (!appPtr || appPtr->suspended || appPtr->closing) return;
            @autoreleasepool {
                CFAbsoluteTime tickAbs = CFAbsoluteTimeGetCurrent();
                double now = catmac::nowMs();
                CGPoint pt = catmac::currentMouseCgPoint();
                // Software VSync divisor skip is ONLY needed when dividing below native display refresh
                // (e.g. 30/60 FPS cap or idle nap). Never skip at native monHz (e.g. 120Hz ProMotion),
                // otherwise a tiny 1.7ms tick jitter triggers a spurious full-frame drop!
                if (appPtr->lastTargetHz > 0 && appPtr->lastTargetHz < appPtr->monHz && appPtr->lastRenderedFrameMs > 0.0) {
                    double minGapMs = (1000.0 / static_cast<double>(appPtr->lastTargetHz)) * 0.72;
                    if ((now - appPtr->lastRenderedFrameMs) < minGapMs) {
                        bool pointerMoved = !appPtr->hasPrevPt ||
                                            std::fabs(pt.x - appPtr->prevCgX) > 0.5 ||
                                            std::fabs(pt.y - appPtr->prevCgY) > 0.5;
                        bool wakeFromNap = appPtr->inLowPowerTier.load(std::memory_order_relaxed) &&
                                           (!appPtr->mouseRing.empty() || pointerMoved);
                        if (!wakeFromNap) return;
                    }
                }
                appPtr->lastRenderedFrameMs = now;
                appPtr->handleMouseEvents(now);
                appPtr->pollPointer(pt.x, pt.y, now);
                appPtr->renderFrame(now);
                appPtr->armNextTimer(now, tickAbs);
                appPtr->recordFrameTrace(now, dlTs, dlTargetTs);
            }
        };
        app.rebindDisplayLink();

        app.fsTimer = CFRunLoopTimerCreate(kCFAllocatorDefault,
                                           CFAbsoluteTimeGetCurrent() + 0.5,
                                           0.5, 0, 0, fsTimerCallback, &tctx);
        CFRunLoopTimerSetTolerance(app.fsTimer, 0.1);
        CFRunLoopAddTimer(CFRunLoopGetMain(), app.fsTimer, kCFRunLoopCommonModes);

        // Initial monitor & fullscreen check
        CGPoint pt0 = catmac::currentMouseCgPoint();
        app.updateMonitorFor(pt0.x, pt0.y, true);
        app.autoPaused = app.autoPauseFullscreen
                             ? catmac::isFullscreenOrGameActive(app.curDisplayId, app.monRect, app.workRect)
                             : false;
        if (app.autoPaused) {
            app.suspended = true;
            app.trayMenu.updateTooltip(app.trayTipSilent());
        } else {
            app.updateAppNap(true);
            app.prewarmPawprints();
            app.installInputHooks();
            CFAbsoluteTime tickAbs = CFAbsoluteTimeGetCurrent();
            double tNow = catmac::nowMs();
            app.pollPointer(pt0.x, pt0.y, tNow);
            app.renderFrame(tNow);
            app.armNextTimer(tNow, tickAbs);
            app.trayMenu.updateTooltip(app.trayTipRunning());
        }

        [NSApp run];

        app.shutdown();
        dispatch_source_cancel(sigTerm);
        dispatch_source_cancel(sigInt);
        g_app = nullptr;
    }
    return 0;
}
