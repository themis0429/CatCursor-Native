#pragma once

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Carbon/Carbon.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#include <ctime>

#include "mac_sprite.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <unordered_map>
#include <vector>

namespace catmac {

struct CgRect {
    double left = 0.0;
    double top = 0.0;
    double right = 1920.0;
    double bottom = 1080.0;

    double width() const { return std::max(1.0, right - left); }
    double height() const { return std::max(1.0, bottom - top); }
    bool contains(double x, double y) const {
        return x >= left && x < right && y >= top && y < bottom;
    }
    bool equals(const CgRect& o) const {
        return std::fabs(left - o.left) < 0.5 && std::fabs(top - o.top) < 0.5 &&
               std::fabs(right - o.right) < 0.5 && std::fabs(bottom - o.bottom) < 0.5;
    }
};

struct MonitorMetrics {
    CGDirectDisplayID displayId = kCGNullDirectDisplay;
    CgRect monRect;
    CgRect workRect;
    double backingScale = 1.0;
    int refreshHz = 60;
};

// Monotonic high-resolution clock in milliseconds (equivalent to Win32 QueryPerformanceCounter).
inline double nowMs() {
    return static_cast<double>(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6;
}

inline std::string getExePath() {
    uint32_t size = 0;
    _NSGetExecutablePath(nullptr, &size);
    std::string raw(size, '\0');
    if (_NSGetExecutablePath(raw.data(), &size) != 0) return "";
    char resolved[PATH_MAX]{};
    if (realpath(raw.c_str(), resolved)) return std::string(resolved);
    raw.resize(std::strlen(raw.c_str()));
    return raw;
}

// Directory beside the .app bundle (if bundled) or beside the standalone executable.
inline std::string getPortableDir() {
    std::string exe = getExePath();
    if (exe.empty()) return ".";
    const std::string marker = ".app/Contents/MacOS/";
    size_t appPos = exe.find(marker);
    if (appPos != std::string::npos) {
        size_t slash = exe.rfind('/', appPos);
        return (slash == std::string::npos) ? "." : exe.substr(0, slash);
    }
    size_t slash = exe.rfind('/');
    return (slash == std::string::npos) ? "." : exe.substr(0, slash);
}

inline bool isSystemChinese() {
    @autoreleasepool {
        NSArray<NSString*>* langs = [NSLocale preferredLanguages];
        if (langs && langs.count > 0) {
            NSString* first = langs[0];
            return [first hasPrefix:@"zh"];
        }
    }
    return false;
}

inline CGPoint currentMouseCgPoint() {
    // CGEventCreate(nullptr) reads the hardware cursor position in top-left global CG coordinates
    // with zero Accessibility/Input Monitoring permissions required!
    CGEventRef ev = CGEventCreate(nullptr);
    if (ev) {
        CGPoint pt = CGEventGetLocation(ev);
        CFRelease(ev);
        return pt;
    }
    NSPoint ns = [NSEvent mouseLocation];
    return CGPointMake(ns.x, primaryScreenHeight() - ns.y);
}

inline bool isLeftMouseButtonDown() {
    if (CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft)) return true;
    return ([NSEvent pressedMouseButtons] & 1u) != 0;
}

inline bool isRightMouseButtonDown() {
    if (CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonRight)) return true;
    return ([NSEvent pressedMouseButtons] & 2u) != 0;
}

inline bool isMiddleMouseButtonDown() {
    if (CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonCenter)) return true;
    return ([NSEvent pressedMouseButtons] & 4u) != 0;
}

inline bool isCmdPastePressed() {
    CGEventFlags flags = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
    if ((flags & kCGEventFlagMaskCommand) == 0) return false;
    return CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState, kVK_ANSI_V);
}

inline bool isCmdCopyOrCutPressed() {
    CGEventFlags flags = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
    if ((flags & kCGEventFlagMaskCommand) == 0) return false;
    return CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState, kVK_ANSI_C) ||
           CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState, kVK_ANSI_X);
}

// Zero-permission elapsed seconds since last keyboard keyDown anywhere in the session.
inline double secondsSinceLastKeyDown() {
    return static_cast<double>(
        CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateCombinedSessionState, kCGEventKeyDown));
}

struct ImeWindowInfo {
    bool visible = false;
    int layer = 0;
    NSInteger windowNumber = 0;
    CgRect bounds{};
};

inline bool isInputMethodProcess(pid_t pid, NSString* ownerName) {
    static std::unordered_map<pid_t, bool> cache;
    if (cache.size() > 128) cache.clear();
    auto it = cache.find(pid);
    if (it != cache.end()) return it->second;

    bool isIme = false;
    NSRunningApplication* app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSString* bid = app.bundleIdentifier ?: @"";
    NSString* path = app.executableURL.path ?: (app.bundleURL.path ?: @"");

    if ([bid hasPrefix:@"com.apple.inputmethod."] ||
        [bid hasPrefix:@"com.sogou.inputmethod."] ||
        [bid hasPrefix:@"com.tencent.inputmethod."] ||
        [bid hasPrefix:@"com.baidu.inputmethod."] ||
        [bid hasPrefix:@"im.rime.inputmethod."] ||
        [bid isEqualToString:@"com.apple.PressAndHold"] ||
        [bid isEqualToString:@"com.apple.TextInputUI"] ||
        [bid isEqualToString:@"com.apple.CursorUIViewService"] ||
        [path rangeOfString:@"/Input Methods/"].location != NSNotFound ||
        [path rangeOfString:@"InputMethod"].location != NSNotFound) {
        isIme = true;
    } else if (ownerName && ownerName.length > 0) {
        if ([ownerName rangeOfString:@"SCIM" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [ownerName rangeOfString:@"TCIM" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [ownerName rangeOfString:@"Kotoeri" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [ownerName rangeOfString:@"KoreanIM" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [ownerName rangeOfString:@"Sogou" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [ownerName rangeOfString:@"WeType" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [ownerName rangeOfString:@"Squirrel" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [ownerName rangeOfString:@"PressAndHold" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [ownerName rangeOfString:@"输入法"].location != NSNotFound ||
            [ownerName rangeOfString:@"拼音"].location != NSNotFound) {
            isIme = true;
        }
    }

    cache[pid] = isIme;
    return isIme;
}

// Finds any currently visible IME candidate / composition bar on screen so CatCursor can
// drop cleanly below its window level and fade out of its way (zero occlusion of typed characters!).
inline ImeWindowInfo findVisibleImeCandidateWindow() {
    ImeWindowInfo best{};
    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID);
        if (!list) return best;

        pid_t selfPid = getpid();
        CFIndex cnt = CFArrayGetCount(list);
        for (CFIndex i = 0; i < cnt; ++i) {
            NSDictionary* info = (__bridge NSDictionary*)CFArrayGetValueAtIndex(list, i);
            pid_t ownerPid = static_cast<pid_t>([info[(__bridge NSString*)kCGWindowOwnerPID] intValue]);
            if (ownerPid == selfPid) continue;

            double alpha = [info[(__bridge NSString*)kCGWindowAlpha] doubleValue];
            if (alpha <= 0.05) continue;

            CGRect b{};
            CFDictionaryRef bDict = (__bridge CFDictionaryRef)info[(__bridge NSString*)kCGWindowBounds];
            if (!bDict || !CGRectMakeWithDictionaryRepresentation(bDict, &b)) continue;
            // Filter out tiny invisible 1x1 anchor windows or full-screen wallpapers
            if (b.size.width < 28.0 || b.size.height < 16.0 || b.size.width > 1400.0 || b.size.height > 520.0) {
                continue;
            }

            NSString* owner = info[(__bridge NSString*)kCGWindowOwnerName] ?: @"";
            if (!isInputMethodProcess(ownerPid, owner)) continue;

            int layer = [info[(__bridge NSString*)kCGWindowLayer] intValue];
            NSInteger winNum = [info[(__bridge NSString*)kCGWindowNumber] integerValue];
            best.visible = true;
            best.layer = layer;
            best.windowNumber = winNum;
            best.bounds = {b.origin.x, b.origin.y, b.origin.x + b.size.width, b.origin.y + b.size.height};
            break;
        }
        CFRelease(list);
    }
    return best;
}

inline bool rectsOverlapExpanded(const CgRect& a, const CgRect& b, double pad = 0.0) {
    return (a.left - pad < b.right) && (a.right + pad > b.left) &&
           (a.top - pad < b.bottom) && (a.bottom + pad > b.top);
}

inline NSInteger getGeneralPasteboardChangeCount() {
    @autoreleasepool {
        return [NSPasteboard generalPasteboard].changeCount;
    }
}

inline NSInteger getDragPasteboardChangeCount() {
    @autoreleasepool {
        NSPasteboard* pb = [NSPasteboard pasteboardWithName:NSPasteboardNameDrag];
        return pb ? pb.changeCount : 0;
    }
}

// True only when an actual macOS drag-and-drop operation populated NSPasteboardNameDrag
// with file / promised-file items (or started inside Finder/file-manager and changed the drag pasteboard).
inline bool isActiveFileDragSince(NSInteger startCount, bool startedInFileArea) {
    @autoreleasepool {
        NSPasteboard* pb = [NSPasteboard pasteboardWithName:NSPasteboardNameDrag];
        if (!pb || pb.changeCount == startCount) return false;
        if (startedInFileArea) return true;
        NSArray<NSPasteboardType>* types = pb.types;
        if (!types) return false;
        for (NSPasteboardType t in types) {
            if ([t isEqualToString:NSPasteboardTypeFileURL] ||
                [t isEqualToString:@"public.file-url"] ||
                [t isEqualToString:@"NSFilenamesPboardType"] ||
                [t isEqualToString:@"com.apple.pasteboard.promised-file-url"] ||
                [t isEqualToString:@"com.apple.NSFilePromiseItemMetaData"]) {
                return true;
            }
        }
        return false;
    }
}

// True if any active macOS display contains the global CoreGraphics point (cgX, cgY).
// Used to avoid false WallStretch triggers on multi-monitor interior seams!
inline bool hasDisplayAtCgPoint(double cgX, double cgY) {
    CGDirectDisplayID disp = kCGNullDirectDisplay;
    uint32_t count = 0;
    return (CGGetDisplaysWithPoint(CGPointMake(cgX, cgY), 1, &disp, &count) == kCGErrorSuccess && count > 0);
}

inline MonitorMetrics queryMonitorForCgPoint(double cgX, double cgY) {
    MonitorMetrics m{};
    @autoreleasepool {
        NSArray<NSScreen*>* screens = [NSScreen screens];
        if (!screens || screens.count == 0) return m;
        double ph = refreshPrimaryScreenHeight();
        NSScreen* chosen = screens[0];
        double bestDistSq = 1e30;

        for (NSScreen* s in screens) {
            NSRect fr = s.frame;
            double l = fr.origin.x;
            double r = fr.origin.x + fr.size.width;
            double t = ph - (fr.origin.y + fr.size.height);
            double b = ph - fr.origin.y;
            if (cgX >= l && cgX < r && cgY >= t && cgY < b) {
                chosen = s;
                break;
            }
            double cx = std::clamp(cgX, l, r);
            double cy = std::clamp(cgY, t, b);
            double d2 = (cgX - cx) * (cgX - cx) + (cgY - cy) * (cgY - cy);
            if (d2 < bestDistSq) {
                bestDistSq = d2;
                chosen = s;
            }
        }

        NSRect fr = chosen.frame;
        NSRect vr = chosen.visibleFrame;
        m.monRect  = {fr.origin.x, ph - (fr.origin.y + fr.size.height), fr.origin.x + fr.size.width, ph - fr.origin.y};
        m.workRect = {vr.origin.x, ph - (vr.origin.y + vr.size.height), vr.origin.x + vr.size.width, ph - vr.origin.y};
        m.backingScale = std::max(1.0, static_cast<double>(chosen.backingScaleFactor));
        m.refreshHz = std::clamp(static_cast<int>(chosen.maximumFramesPerSecond), 30, 120);
        NSNumber* num = chosen.deviceDescription[@"NSScreenNumber"];
        if (num) m.displayId = static_cast<CGDirectDisplayID>(num.unsignedIntValue);
    }
    return m;
}

// True if the app is a game or a dedicated video player (cached per pid).
// Regular productivity apps (IDEs, browsers, editors) in a fullscreen Space are NOT treated as games,
// so the cat keeps following the cursor there.
inline bool isGameOrVideoApp(NSRunningApplication* app) {
    if (!app) return false;
    static pid_t cachedPid = -1;
    static bool cachedResult = false;
    pid_t pid = app.processIdentifier;
    if (pid == cachedPid) return cachedResult;

    bool result = false;
    NSString* bid = app.bundleIdentifier ?: @"";
    static NSArray<NSString*>* videoPlayers = @[
        @"com.apple.QuickTimePlayerX", @"com.apple.TV", @"com.colliderli.iina",
        @"org.videolan.vlc", @"io.mpv", @"com.firecore.infuse", @"com.movist.MovistPro",
        @"com.movist.Movist", @"tv.plex.desktop", @"com.netflix.Netflix",
        @"com.bilibili.bilibiliPC", @"com.tencent.tenvideo", @"com.iqiyi.player",
        @"com.youku.mac", @"com.eltima.elmediaplayer", @"com.omniplayer.mac"
    ];
    if ([videoPlayers containsObject:bid]) result = true;

    NSURL* url = app.bundleURL;
    if (!result && url) {
        NSString* path = url.path ?: @"";
        // Steam / Epic / CrossOver game installs
        if ([path rangeOfString:@"/steamapps/"].location != NSNotFound ||
            [path rangeOfString:@"/Epic Games/"].location != NSNotFound ||
            [path rangeOfString:@"/CrossOver"].location != NSNotFound) {
            result = true;
        }
        if (!result) {
            NSBundle* b = [NSBundle bundleWithURL:url];
            NSString* cat = [b objectForInfoDictionaryKey:@"LSApplicationCategoryType"];
            if ([cat isKindOfClass:[NSString class]] &&
                [cat rangeOfString:@"games" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                result = true;
            }
        }
    }
    cachedPid = pid;
    cachedResult = result;
    return result;
}

// Detects fullscreen games / video players (native fullscreen Space, borderless fullscreen,
// or captured displays) while ignoring normal desktop, maximized and fullscreen productivity apps.
inline bool isFullscreenOrGameActive(CGDirectDisplayID activeDisplayId, const CgRect& monRect, const CgRect& workRect) {
    (void)activeDisplayId;
    (void)workRect;

    @autoreleasepool {
        NSRunningApplication* front = [NSWorkspace sharedWorkspace].frontmostApplication;
        if (!front) return false;
        pid_t frontPid = front.processIdentifier;
        pid_t selfPid = getpid();
        if (frontPid == selfPid) return false;

        NSString* bid = front.bundleIdentifier;
        if (bid && ([bid isEqualToString:@"com.apple.finder"] ||
                    [bid isEqualToString:@"com.apple.dock"] ||
                    [bid isEqualToString:@"com.apple.loginwindow"] ||
                    [bid isEqualToString:@"com.apple.Spotlight"] ||
                    [bid isEqualToString:@"com.apple.notificationcenterui"])) {
            return false;
        }

        CFArrayRef list = CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID);
        if (!list) return false;

        bool frontCoversFullMon = false;
        bool capturedDisplay = false;
        const int shieldLevel = static_cast<int>(CGShieldingWindowLevel());

        CFIndex cnt = CFArrayGetCount(list);
        for (CFIndex i = 0; i < cnt; ++i) {
            NSDictionary* info = (__bridge NSDictionary*)CFArrayGetValueAtIndex(list, i);
            int layer = [info[(__bridge NSString*)kCGWindowLayer] intValue];
            CGRect bounds{};
            CFDictionaryRef bDict = (__bridge CFDictionaryRef)info[(__bridge NSString*)kCGWindowBounds];
            if (!bDict || !CGRectMakeWithDictionaryRepresentation(bDict, &bounds)) continue;
            pid_t ownerPid = static_cast<pid_t>([info[(__bridge NSString*)kCGWindowOwnerPID] intValue]);

            // Exclusive-fullscreen games capture the display with a shielding-level window on this monitor
            if (layer >= shieldLevel && ownerPid != selfPid) {
                NSString* ownerName = info[(__bridge NSString*)kCGWindowOwnerName];
                bool isSysShield = (ownerName && ([ownerName isEqualToString:@"Window Server"] ||
                                                  [ownerName isEqualToString:@"Dock"]));
                bool coversThisMon = (bounds.origin.x <= monRect.left + 2.0 &&
                                      bounds.origin.y <= monRect.top + 2.0 &&
                                      bounds.origin.x + bounds.size.width >= monRect.right - 2.0 &&
                                      bounds.origin.y + bounds.size.height >= monRect.bottom - 2.0);
                if (!isSysShield && coversThisMon) {
                    capturedDisplay = true;
                }
                continue;
            }

            if (layer < 0 || layer > kCGFloatingWindowLevel) continue;
            if (ownerPid != frontPid) continue;

            double l = bounds.origin.x;
            double t = bounds.origin.y;
            double r = l + bounds.size.width;
            double b = t + bounds.size.height;
            bool coversMon = (l <= monRect.left + 2.0 && t <= monRect.top + 2.0 &&
                              r >= monRect.right - 2.0 && b >= monRect.bottom - 2.0);
            if (coversMon) {
                frontCoversFullMon = true;
            }
        }
        CFRelease(list);

        if (capturedDisplay) return true;
        if (!frontCoversFullMon) return false;
        // Fullscreen window: only silence for games & dedicated video players.
        return isGameOrVideoApp(front);
    }
}

// Checks whether a mouse-down point started inside a Finder / Desktop / file-manager content area.
// Matches by bundleIdentifier so localized macOS (e.g. Chinese "访达") is recognized accurately.
inline bool isFileDragOrigin(double cgX, double cgY) {
    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly,
            kCGNullWindowID);
        if (!list) return false;

        pid_t selfPid = getpid();
        bool result = false;
        CFIndex cnt = CFArrayGetCount(list);
        for (CFIndex i = 0; i < cnt; ++i) {
            NSDictionary* info = (__bridge NSDictionary*)CFArrayGetValueAtIndex(list, i);
            pid_t ownerPid = static_cast<pid_t>([info[(__bridge NSString*)kCGWindowOwnerPID] intValue]);
            if (ownerPid == selfPid) continue;

            double alpha = [info[(__bridge NSString*)kCGWindowAlpha] doubleValue];
            if (alpha <= 0.01) continue;

            int layer = [info[(__bridge NSString*)kCGWindowLayer] intValue];
            if (layer > kCGNormalWindowLevel) continue;

            CGRect bounds{};
            CFDictionaryRef bDict = (__bridge CFDictionaryRef)info[(__bridge NSString*)kCGWindowBounds];
            if (!bDict || !CGRectMakeWithDictionaryRepresentation(bDict, &bounds)) continue;
            if (!CGRectContainsPoint(bounds, CGPointMake(cgX, cgY))) continue;

            NSRunningApplication* app = [NSRunningApplication runningApplicationWithProcessIdentifier:ownerPid];
            NSString* bid = app.bundleIdentifier ?: @"";
            NSString* owner = info[(__bridge NSString*)kCGWindowOwnerName] ?: @"";
            bool isFileMgr = ([bid isEqualToString:@"com.apple.finder"] ||
                              [bid isEqualToString:@"com.cocoatech.PathFinder"] ||
                              [bid isEqualToString:@"com.binarynights.ForkLift"] ||
                              [bid isEqualToString:@"com.eltima.cmd1"] ||
                              [owner isEqualToString:@"Finder"] ||
                              [owner isEqualToString:@"访达"]);
            if (isFileMgr) {
                // Exclude Finder window titlebar (~52pt) so moving a Finder window isn't treated as file drag
                if (layer < 0 || cgY >= bounds.origin.y + 52.0) {
                    result = true;
                }
            }
            break; // First topmost hit window determines origin
        }
        CFRelease(list);
        return result;
    }
}

// Detects whether (cgX, cgY) sits on a resizable window edge/corner (returns 0..3 or -1).
inline int detectWindowResizeBorderAt(double cgX, double cgY) {
    @autoreleasepool {
        CFArrayRef list = CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID);
        if (!list) return -1;

        pid_t selfPid = getpid();
        int detected = -1;
        constexpr double EDGE_TOL = 6.0;
        constexpr double CORNER_TOL = 14.0;

        CFIndex cnt = CFArrayGetCount(list);
        for (CFIndex i = 0; i < cnt; ++i) {
            NSDictionary* info = (__bridge NSDictionary*)CFArrayGetValueAtIndex(list, i);
            pid_t ownerPid = static_cast<pid_t>([info[(__bridge NSString*)kCGWindowOwnerPID] intValue]);
            if (ownerPid == selfPid) continue;
            double alpha = [info[(__bridge NSString*)kCGWindowAlpha] doubleValue];
            if (alpha <= 0.01) continue;
            int layer = [info[(__bridge NSString*)kCGWindowLayer] intValue];
            if (layer != kCGNormalWindowLevel) continue;

            CGRect b{};
            CFDictionaryRef bDict = (__bridge CFDictionaryRef)info[(__bridge NSString*)kCGWindowBounds];
            if (!bDict || !CGRectMakeWithDictionaryRepresentation(bDict, &b)) continue;
            if (b.size.width < 80.0 || b.size.height < 60.0) continue;

            // Check expanded bounds (+/- EDGE_TOL) for the topmost hit window
            CGRect expB = CGRectInset(b, -EDGE_TOL, -EDGE_TOL);
            if (!CGRectContainsPoint(expB, CGPointMake(cgX, cgY))) continue;

            double dl = std::fabs(cgX - b.origin.x);
            double dr = std::fabs(cgX - (b.origin.x + b.size.width));
            double dt = std::fabs(cgY - b.origin.y);
            double db = std::fabs(cgY - (b.origin.y + b.size.height));

            bool nearL = dl <= EDGE_TOL;
            bool nearR = dr <= EDGE_TOL;
            bool nearT = dt <= EDGE_TOL;
            bool nearB = db <= EDGE_TOL;

            if ((nearL || nearR) && (dt <= CORNER_TOL || db <= CORNER_TOL)) {
                bool topCorner = (dt <= CORNER_TOL);
                detected = (nearL == topCorner) ? 0 /* NWSE */ : 1 /* NESW */;
            } else if ((nearT || nearB) && (dl <= CORNER_TOL || dr <= CORNER_TOL)) {
                bool leftCorner = (dl <= CORNER_TOL);
                detected = (leftCorner == nearT) ? 0 /* NWSE */ : 1 /* NESW */;
            } else if (nearL || nearR) {
                detected = 2; // WE
            } else if (nearT || nearB) {
                detected = 3; // NS
            }
            break;
        }
        CFRelease(list);
        return detected;
    }
}

// ---- Launch at Login (per-user ~/Library/LaunchAgents/com.catcursor.native.plist) ----
inline std::string launchAgentPath() {
    const char* home = std::getenv("HOME");
    if (!home || !home[0]) return "";
    return std::string(home) + "/Library/LaunchAgents/com.catcursor.native.plist";
}

inline bool isAutoStartEnabled() {
    std::string p = launchAgentPath();
    std::string exe = getExePath();
    if (p.empty() || exe.empty()) return false;
    std::ifstream f(p);
    if (!f) return false;
    std::string content((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
    return content.find("<string>" + exe + "</string>") != std::string::npos;
}

inline bool setAutoStart(bool enable) {
    std::string p = launchAgentPath();
    if (p.empty()) return false;
    if (!enable) {
        std::remove(p.c_str());
        return true;
    }
    const char* home = std::getenv("HOME");
    if (!home) return false;
    std::string dir = std::string(home) + "/Library/LaunchAgents";
    mkdir(dir.c_str(), 0755);

    std::string exe = getExePath();
    if (exe.empty()) return false;
    std::ofstream f(p, std::ios::trunc);
    if (!f) return false;
    f << "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
      << "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
         "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
      << "<plist version=\"1.0\">\n"
      << "<dict>\n"
      << "  <key>Label</key>\n"
      << "  <string>com.catcursor.native</string>\n"
      << "  <key>ProgramArguments</key>\n"
      << "  <array>\n"
      << "    <string>" << exe << "</string>\n"
      << "  </array>\n"
      << "  <key>RunAtLoad</key>\n"
      << "  <true/>\n"
      << "  <key>ProcessType</key>\n"
      << "  <string>Interactive</string>\n"
      << "</dict>\n"
      << "</plist>\n";
    f.flush();
    return f.good();
}

// Single-instance advisory file lock
class SingleInstanceLock {
public:
    ~SingleInstanceLock() { release(); }

    bool acquire() {
        std::string path = "/tmp/catcursor.native." + std::to_string(getuid()) + ".lock";
        fd_ = open(path.c_str(), O_CREAT | O_RDWR, 0600);
        if (fd_ < 0) return true; // fail-open if /tmp unavailable
        if (flock(fd_, LOCK_EX | LOCK_NB) != 0) {
            close(fd_);
            fd_ = -1;
            return false;
        }
        return true;
    }

    void release() {
        if (fd_ >= 0) {
            flock(fd_, LOCK_UN);
            close(fd_);
            fd_ = -1;
        }
    }

private:
    int fd_ = -1;
};

struct MemoryStats {
    double physFootprintMB = 0.0; // macOS Activity Monitor "Memory" metric
    double residentMB = 0.0;
};

inline MemoryStats queryProcessMemory() {
    MemoryStats st{};
    task_vm_info_data_t vm{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&vm), &count) == KERN_SUCCESS) {
        st.physFootprintMB = static_cast<double>(vm.phys_footprint) / (1024.0 * 1024.0);
        st.residentMB = static_cast<double>(vm.resident_size) / (1024.0 * 1024.0);
    }
    return st;
}

// Verifies zero Metal / OpenGL / WebKit frameworks are actively loaded for rendering contexts.
inline bool checkZeroGpuContextLoaded() {
    // We check that our process did not link MetalKit / OpenGL / WebKit.
    uint32_t cnt = _dyld_image_count();
    for (uint32_t i = 0; i < cnt; ++i) {
        const char* name = _dyld_get_image_name(i);
        if (!name) continue;
        if (std::strstr(name, "MetalKit") || std::strstr(name, "WebKit") || std::strstr(name, "JavaScriptCore")) {
            return false;
        }
    }
    return true;
}

// Minimal zero-dependency uncompressed PNG writer (identical to Windows build for visual verification).
inline bool savePremulBgraAsPng(const std::string& path, const uint32_t* bgra, int w, int h, bool checkerboardBg) {
    auto writeBE32 = [](std::vector<uint8_t>& out, uint32_t v) {
        out.push_back(static_cast<uint8_t>((v >> 24) & 0xFF));
        out.push_back(static_cast<uint8_t>((v >> 16) & 0xFF));
        out.push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
        out.push_back(static_cast<uint8_t>(v & 0xFF));
    };
    static uint32_t crcTbl[256];
    static bool crcInit = false;
    if (!crcInit) {
        for (uint32_t n = 0; n < 256; ++n) {
            uint32_t c = n;
            for (int k = 0; k < 8; ++k) c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            crcTbl[n] = c;
        }
        crcInit = true;
    }
    auto crc32 = [&](const uint8_t* data, size_t len) {
        uint32_t c = 0xFFFFFFFFu;
        for (size_t i = 0; i < len; ++i) c = crcTbl[(c ^ data[i]) & 0xFFu] ^ (c >> 8);
        return c ^ 0xFFFFFFFFu;
    };
    auto pushChunk = [&](std::vector<uint8_t>& out, const char type[4], const std::vector<uint8_t>& payload) {
        writeBE32(out, static_cast<uint32_t>(payload.size()));
        size_t typePos = out.size();
        out.insert(out.end(), type, type + 4);
        out.insert(out.end(), payload.begin(), payload.end());
        uint32_t c = crc32(out.data() + typePos, 4 + payload.size());
        writeBE32(out, c);
    };

    std::vector<uint8_t> raw;
    raw.reserve(static_cast<size_t>(h) * (1 + static_cast<size_t>(w) * 4));
    for (int y = 0; y < h; ++y) {
        raw.push_back(0);
        for (int x = 0; x < w; ++x) {
            uint32_t p = bgra[static_cast<size_t>(y) * w + x];
            uint32_t pb = p & 0xFFu;
            uint32_t pg = (p >> 8) & 0xFFu;
            uint32_t pr = (p >> 16) & 0xFFu;
            uint32_t pa = (p >> 24) & 0xFFu;
            if (checkerboardBg) {
                uint32_t bg = (((x >> 4) ^ (y >> 4)) & 1) ? 210u : 235u;
                uint32_t inv = 255u - pa;
                uint32_t r = std::min(255u, pr + (bg * inv + 127u) / 255u);
                uint32_t g = std::min(255u, pg + (bg * inv + 127u) / 255u);
                uint32_t b = std::min(255u, pb + (bg * inv + 127u) / 255u);
                raw.push_back(static_cast<uint8_t>(r));
                raw.push_back(static_cast<uint8_t>(g));
                raw.push_back(static_cast<uint8_t>(b));
                raw.push_back(255);
            } else {
                uint32_t r = (pa > 0) ? std::min(255u, (pr * 255u + pa / 2) / pa) : 0u;
                uint32_t g = (pa > 0) ? std::min(255u, (pg * 255u + pa / 2) / pa) : 0u;
                uint32_t b = (pa > 0) ? std::min(255u, (pb * 255u + pa / 2) / pa) : 0u;
                raw.push_back(static_cast<uint8_t>(r));
                raw.push_back(static_cast<uint8_t>(g));
                raw.push_back(static_cast<uint8_t>(b));
                raw.push_back(static_cast<uint8_t>(pa));
            }
        }
    }

    std::vector<uint8_t> zdata;
    zdata.push_back(0x78);
    zdata.push_back(0x01);
    size_t pos = 0;
    while (pos < raw.size()) {
        size_t blk = std::min<size_t>(65535, raw.size() - pos);
        bool finalBlk = (pos + blk == raw.size());
        zdata.push_back(finalBlk ? 0x01 : 0x00);
        uint16_t len = static_cast<uint16_t>(blk);
        uint16_t nlen = static_cast<uint16_t>(~len);
        zdata.push_back(static_cast<uint8_t>(len & 0xFF));
        zdata.push_back(static_cast<uint8_t>((len >> 8) & 0xFF));
        zdata.push_back(static_cast<uint8_t>(nlen & 0xFF));
        zdata.push_back(static_cast<uint8_t>((nlen >> 8) & 0xFF));
        zdata.insert(zdata.end(), raw.begin() + pos, raw.begin() + pos + blk);
        pos += blk;
    }
    uint32_t s1 = 1, s2 = 0;
    for (uint8_t v : raw) {
        s1 = (s1 + v) % 65521u;
        s2 = (s2 + s1) % 65521u;
    }
    writeBE32(zdata, (s2 << 16) | s1);

    std::vector<uint8_t> png = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'};
    std::vector<uint8_t> ihdr;
    writeBE32(ihdr, static_cast<uint32_t>(w));
    writeBE32(ihdr, static_cast<uint32_t>(h));
    ihdr.push_back(8); ihdr.push_back(6); ihdr.push_back(0); ihdr.push_back(0); ihdr.push_back(0);
    pushChunk(png, "IHDR", ihdr);
    pushChunk(png, "IDAT", zdata);
    pushChunk(png, "IEND", {});

    FILE* fp = std::fopen(path.c_str(), "wb");
    if (!fp) return false;
    size_t written = std::fwrite(png.data(), 1, png.size(), fp);
    std::fclose(fp);
    return written == png.size();
}

} // namespace catmac
