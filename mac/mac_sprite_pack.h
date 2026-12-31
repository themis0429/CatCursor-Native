#pragma once

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

#include "../src/cat_controller.h"
#include "mac_sprite.h"
#include "mac_system.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <string>
#include <sys/stat.h>
#include <unordered_map>
#include <vector>

namespace catmac {

struct SkinClipSpec {
    std::string dir;          // relative subfolder or single .gif/.png file inside skin root
    double fps = 10.0;        // default playback fps (GIFs use embedded frame delays when present)
    bool faceRight = true;    // natural facing direction of source artwork
    bool flip = false;        // allow horizontal mirroring when moving left/right
    bool hop = false;         // optional gentle procedural hop while moving
};

struct SkinMeta {
    std::string id;
    std::string rootDir;
    std::string nameZh;
    std::string nameEn;
    double scaleMul = 1.0;
    double anchorY = 0.90;    // foot baseline ratio inside sprite box (0..1)
    bool shadow = true;
    bool isCodexPet = false;  // standard Codex Pet v1 (8x9) / v2 (8x11 + 16-dir look) atlas
    int codexVersion = 1;
    std::string codexSheetPath;
    uint64_t sourceMtime = 0; // combined manifest+sheet mtime for zero-restart hot-reload
    std::unordered_map<std::string, SkinClipSpec> clips;

    std::string displayName(bool en) const {
        if (en) return !nameEn.empty() ? nameEn : (!nameZh.empty() ? nameZh : id);
        return !nameZh.empty() ? nameZh : (!nameEn.empty() ? nameEn : id);
    }
};

// Native macOS 120Hz animated character sprite-pack engine (PNG sequences, WebP & animated GIFs).
// Pre-decodes & scales frames once into native display-colorspace CGImageRefs (with optional soft
// ground shadow baked underneath), achieving ~0.2ms/frame at 120Hz ProMotion with 0% GPU usage.
class MacSpritePack {
public:
    ~MacSpritePack() { unload(); }

    static std::string userSkinsDir() {
        @autoreleasepool {
            NSArray<NSString*>* dirs = NSSearchPathForDirectoriesInDomains(
                NSApplicationSupportDirectory, NSUserDomainMask, YES);
            if (dirs && dirs.count > 0) {
                return std::string(dirs[0].UTF8String) + "/CatCursor/skins";
            }
        }
        return getPortableDir() + "/skins";
    }

    static std::string codexPetsDir() {
        @autoreleasepool {
            NSString* home = NSHomeDirectory();
            if (home && home.length > 0) {
                return std::string(home.UTF8String) + "/.codex/pets";
            }
        }
        return "";
    }

    static std::vector<std::string> skinSearchDirs() {
        std::vector<std::string> dirs;
        dirs.push_back(userSkinsDir());
        std::string codexDir = codexPetsDir();
        if (!codexDir.empty()) dirs.push_back(codexDir);
        dirs.push_back(getPortableDir() + "/skins");
        @autoreleasepool {
            NSString* resPath = [[NSBundle mainBundle] resourcePath];
            if (resPath && resPath.length > 0) {
                dirs.push_back(std::string(resPath.UTF8String) + "/skins");
            }
        }
        std::string exe = getExePath();
        if (!exe.empty()) {
            std::string exeDir = exe.substr(0, exe.rfind('/'));
            dirs.push_back(exeDir + "/../Resources/skins");
        }
        return dirs;
    }

    static std::vector<SkinMeta> discoverSkins() {
        std::vector<SkinMeta> out;
        std::unordered_map<std::string, bool> seen;
        @autoreleasepool {
            NSFileManager* fm = [NSFileManager defaultManager];
            for (const auto& baseDir : skinSearchDirs()) {
                NSString* nsBase = [NSString stringWithUTF8String:baseDir.c_str()];
                BOOL isDir = NO;
                if (!nsBase || ![fm fileExistsAtPath:nsBase isDirectory:&isDir] || !isDir) continue;
                NSArray<NSString*>* entries = [fm contentsOfDirectoryAtPath:nsBase error:nil];
                if (!entries) continue;
                NSArray<NSString*>* sorted = [entries sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
                for (NSString* entry in sorted) {
                    if ([entry hasPrefix:@"."]) continue;
                    NSString* full = [nsBase stringByAppendingPathComponent:entry];
                    BOOL subIsDir = NO;
                    if (![fm fileExistsAtPath:full isDirectory:&subIsDir] || !subIsDir) continue;
                    SkinMeta meta;
                    if (parseSkinDir(std::string(full.UTF8String), std::string(entry.UTF8String), meta)) {
                        if (!seen[meta.id]) {
                            seen[meta.id] = true;
                            out.push_back(std::move(meta));
                        }
                    }
                }
            }
        }
        return out;
    }

    static int computeTightBoxDip(const SkinMeta& meta, int maxBoxDip, int sizeVal) {
        double targetDip = std::clamp(122.0 * (static_cast<double>(std::clamp(sizeVal, 40, 160)) / 100.0) * meta.scaleMul,
                                      44.0, static_cast<double>(std::max(64, maxBoxDip)) * 0.84);
        // Tight square canvas just big enough for character + soft ground shadow (cuts RAM & WindowServer fillrate ~4.3x!)
        double minByAnchor = targetDip / std::max(0.50, meta.anchorY - 0.04);
        int tight = static_cast<int>(std::ceil(std::max(targetDip * 1.18, minByAnchor)));
        tight = ((tight + 3) / 4) * 4;
        return std::clamp(tight, 72, std::max(72, maxBoxDip));
    }

    bool load(const SkinMeta& meta, int boxDip, int sizeVal, double backingScale, CGColorSpaceRef colorSpace) {
        int tightDip = computeTightBoxDip(meta, boxDip, sizeVal);
        if (loaded_ && meta_.id == meta.id && meta_.rootDir == meta.rootDir &&
            meta_.sourceMtime == meta.sourceMtime &&
            boxDip_ == tightDip && sizeVal_ == sizeVal &&
            std::fabs(scale_ - backingScale) < 0.01 &&
            colorSpace_ && colorSpace && CFEqual(colorSpace_, colorSpace)) {
            return true;
        }
        unload();
        meta_ = meta;
        boxDip_ = tightDip;
        sizeVal_ = std::clamp(sizeVal, 40, 160);
        scale_ = std::max(1.0, backingScale);
        physSize_ = std::max(64, static_cast<int>(std::lround(boxDip_ * scale_)));
        colorSpace_ = colorSpace ? CGColorSpaceRetain(colorSpace) : CGColorSpaceCreateDeviceRGB();

        if (meta_.isCodexPet) {
            if (!loadCodexPetAtlas()) {
                unload();
                return false;
            }
        } else {
            for (const auto& kv : meta_.clips) {
                ClipData cd;
                cd.spec = kv.second;
                if (loadClipFrames(meta_.rootDir, kv.second, cd)) {
                    clips_[kv.first] = std::move(cd);
                }
            }
        }
        if (clips_.empty()) {
            unload();
            return false;
        }
        loaded_ = true;
        activeClip_ = pickFallback("idle");
        clipTime_ = 0.0;
        frameIdx_ = 0;
        facingRight_ = true;
        clickHoldUntil_ = 0.0;
        altToggle_ = 0;
        idleAltTimer_ = 0.0;
        idleAltActive_ = false;
        smoothLookDeg_ = 180.0;
        hasLookDeg_ = false;
        return true;
    }

    void unload() {
        for (auto& kv : clips_) {
            for (auto& fr : kv.second.frames) {
                if (fr.img) CGImageRelease(fr.img);
                if (fr.imgFlipped) CGImageRelease(fr.imgFlipped);
            }
        }
        clips_.clear();
        for (CGImageRef img : look16_) {
            if (img) CGImageRelease(img);
        }
        look16_.clear();
        if (colorSpace_) {
            CGColorSpaceRelease(colorSpace_);
            colorSpace_ = nullptr;
        }
        loaded_ = false;
        activeClip_.clear();
        boxDip_ = 0;
        sizeVal_ = 78;
        physSize_ = 0;
        scale_ = 1.0;
        hasLookDeg_ = false;
    }

    bool isLoaded() const { return loaded_ && !clips_.empty(); }
    bool hasLook16() const { return look16_.size() == 16; }
    const SkinMeta& meta() const { return meta_; }
    int boxDip() const { return boxDip_; }
    int physSize() const { return physSize_; }

    std::vector<std::string> loadedClipNames() const {
        std::vector<std::string> names;
        names.reserve(clips_.size());
        for (const auto& kv : clips_) names.push_back(kv.first);
        std::sort(names.begin(), names.end());
        return names;
    }

    void onPointerClick(double nowMs) {
        if (!loaded_) return;
        ++clickCounter_;
        clickHoldUntil_ = nowMs + 720.0;
    }

    // Advances animation clock & selects the exact pre-decoded CGImageRef for this 120Hz tick.
    // For Codex Pet v2 packs (11-row atlas), smoothly tracks the cursor across 16 compass angles while idle.
    CGImageRef stepAndGetFrame(const cat::CatController::FrameOut& p,
                               double dt, double nowMs,
                               bool isDragging,
                               double& outOffsetDipY,
                               double lookDx = 0.0,
                               double lookDy = 0.0,
                               bool cursorRecent = false) {
        outOffsetDipY = 0.0;
        if (!loaded_ || clips_.empty()) return nullptr;

        // Track horizontal facing direction with hysteresis so vertical motion never causes flicker
        double sinYaw = std::sin(p.pose.root.yaw);
        if (sinYaw > 0.20) facingRight_ = true;
        else if (sinYaw < -0.20) facingRight_ = false;

        // Map CatController's rich 22-clip state machine onto skin clips with graceful fallbacks
        const char* st = p.state ? p.state : "idle";
        std::string want = "idle";

        bool isClickAnim = (std::strcmp(st, "pawLeft") == 0 ||
                            std::strcmp(st, "pawRight") == 0 ||
                            std::strcmp(st, "pawBoth") == 0 ||
                            std::strcmp(st, "meow") == 0 ||
                            nowMs < clickHoldUntil_);
        bool isDragAnim  = isDragging || (std::strcmp(st, "stretch") == 0);
        bool isFunAnim   = (std::strcmp(st, "spinFall") == 0 ||
                            std::strcmp(st, "purr360") == 0 ||
                            std::strcmp(st, "pounceWiggle") == 0 ||
                            std::strcmp(st, "bigStretch") == 0 ||
                            std::strcmp(st, "tailChase") == 0 ||
                            std::strcmp(st, "headShake") == 0 ||
                            std::strcmp(st, "groomPaw") == 0 ||
                            std::strcmp(st, "wallStretch") == 0 ||
                            std::strcmp(st, "roll") == 0);
        bool isSleepAnim = (std::strcmp(st, "sleep") == 0 || std::strcmp(st, "lieDown") == 0);
        bool isSitAnim   = (std::strcmp(st, "sit") == 0 || std::strcmp(st, "loading") == 0);
        bool isRunAnim   = (std::strcmp(st, "run") == 0);
        bool isWalkAnim  = (std::strcmp(st, "walk") == 0);
        bool isPlainIdle = false;
        double speedMul = 1.0;

        auto pickDirRun = [&]() -> std::string {
            if (facingRight_ && hasClip("run_right")) return "run_right";
            if (!facingRight_ && hasClip("run_left")) return "run_left";
            if (hasClip("run_right")) return "run_right";
            if (hasClip("run_left")) return "run_left";
            return "";
        };

        if (isDragAnim) {
            if (hasClip("drag")) want = "drag";
            else if (meta_.isCodexPet && hasClip("click_alt")) want = "click_alt";
            else {
                std::string dr = pickDirRun();
                want = !dr.empty() ? dr : pickFallback("run", "walk", "idle");
            }
        } else if (isClickAnim) {
            bool useAlt = ((clickCounter_ & 1) != 0) && hasClip("click_alt");
            want = useAlt ? "click_alt" : pickFallback("click", "fun", "idle");
        } else if (isRunAnim) {
            if (!wasRunning_) {
                wasRunning_ = true;
                ++runCounter_;
            }
            std::string dr = pickDirRun();
            if (!dr.empty()) {
                want = dr;
                speedMul = 1.08;
            } else {
                bool useAlt = ((runCounter_ & 1) != 0) && hasClip("run_alt");
                want = useAlt ? "run_alt" : pickFallback("run", "walk", "idle");
            }
        } else {
            wasRunning_ = false;
            if (isWalkAnim) {
                std::string dr = pickDirRun();
                if (!dr.empty()) {
                    want = dr;
                    speedMul = 0.78;
                } else {
                    want = pickFallback("walk", "run", "idle");
                }
            } else if (isFunAnim) {
                want = pickFallback("fun", "click", "idle");
            } else if (isSleepAnim) {
                want = pickFallback("sleep", "sit", "idle");
            } else if (isSitAnim) {
                want = pickFallback("sit", "sleep", "idle");
            } else {
                // Codex Pet v2: when cursor moved recently while idle, smoothly watch cursor across 16 angles!
                if (look16_.size() == 16 && cursorRecent) {
                    double dist = std::hypot(lookDx, lookDy);
                    if (dist > 14.0 && dist < 960.0) {
                        isPlainIdle = true;
                    }
                }
                if (!isPlainIdle && hasClip("idle_alt")) {
                    idleAltTimer_ += dt;
                    double span = idleAltActive_ ? 3.2 : 5.5;
                    if (idleAltTimer_ >= span) {
                        idleAltTimer_ = 0.0;
                        idleAltActive_ = !idleAltActive_;
                    }
                    want = idleAltActive_ ? "idle_alt" : pickFallback("idle");
                } else {
                    want = pickFallback("idle");
                }
            }
        }

        // 16-direction cursor-looking overlay for Codex Pet v2 (rows 9 & 10: 0°=Up, 90°=Right, 180°=Down, 270°=Left)
        if (isPlainIdle && look16_.size() == 16) {
            double targetDeg = std::atan2(lookDx, -lookDy) * (180.0 / 3.14159265358979323846);
            if (targetDeg < 0.0) targetDeg += 360.0;
            if (!hasLookDeg_) {
                smoothLookDeg_ = targetDeg;
                hasLookDeg_ = true;
            } else {
                double diff = std::fmod(targetDeg - smoothLookDeg_ + 540.0, 360.0) - 180.0;
                double alpha = 1.0 - std::exp(-std::clamp(dt, 0.0, 0.05) / 0.042);
                smoothLookDeg_ = std::fmod(smoothLookDeg_ + diff * alpha + 360.0, 360.0);
            }
            int dirIdx = static_cast<int>(std::lround(smoothLookDeg_ / 22.5)) & 15;
            if (look16_[dirIdx]) return look16_[dirIdx];
        } else {
            hasLookDeg_ = false;
        }

        if (want != activeClip_) {
            activeClip_ = want;
            clipTime_ = 0.0;
            frameIdx_ = 0;
        }

        auto it = clips_.find(activeClip_);
        if (it == clips_.end() || it->second.frames.empty()) {
            it = clips_.begin();
        }
        ClipData& cd = it->second;

        // Advance frame using per-frame duration (respects GIF delays & clip fps)
        clipTime_ += std::clamp(dt, 0.0, 0.05) * speedMul;
        double fdur = std::max(0.02, cd.frames[frameIdx_].durationSec);
        while (clipTime_ >= fdur) {
            clipTime_ -= fdur;
            frameIdx_ = (frameIdx_ + 1) % cd.frames.size();
            fdur = std::max(0.02, cd.frames[frameIdx_].durationSec);
        }

        // Gentle procedural hop when configured (e.g. Shiro bouncing along to chase cursor)
        if (cd.spec.hop && (isWalkAnim || isRunAnim || isClickAnim || isDragAnim)) {
            hopPhase_ += dt * (isRunAnim ? 4.8 : 3.4);
            double h = std::fabs(std::sin(hopPhase_ * 3.14159265));
            outOffsetDipY = -h * 8.0 * p.scale;
        } else {
            hopPhase_ = 0.0;
        }

        Frame& fr = cd.frames[frameIdx_];
        bool wantFlip = cd.spec.flip && (facingRight_ != cd.spec.faceRight);
        if (wantFlip) {
            if (!fr.imgFlipped) {
                fr.imgFlipped = createFlippedCopy(fr.img);
            }
            return fr.imgFlipped ? fr.imgFlipped : fr.img;
        }
        return fr.img;
    }

    // Returns the first frame of a named clip (used by --self-test & offscreen preview export).
    CGImageRef previewFrame(const std::string& clipName) const {
        auto it = clips_.find(clipName);
        if (it == clips_.end() || it->second.frames.empty()) {
            if (clips_.empty() || clips_.begin()->second.frames.empty()) return nullptr;
            return clips_.begin()->second.frames[0].img;
        }
        return it->second.frames[0].img;
    }

    CGImageRef previewLookFrame(int dirIdx) const {
        if (look16_.size() != 16) return nullptr;
        return look16_[dirIdx & 15];
    }

private:
    struct Frame {
        CGImageRef img = nullptr;
        CGImageRef imgFlipped = nullptr;
        double durationSec = 0.1;
    };
    struct ClipData {
        SkinClipSpec spec;
        std::vector<Frame> frames;
    };

    bool hasClip(const std::string& name) const {
        auto it = clips_.find(name);
        return it != clips_.end() && !it->second.frames.empty();
    }

    std::string pickFallback(const std::string& a,
                             const std::string& b = "",
                             const std::string& c = "") const {
        if (hasClip(a)) return a;
        if (!b.empty() && hasClip(b)) return b;
        if (!c.empty() && hasClip(c)) return c;
        if (hasClip("idle")) return "idle";
        return clips_.empty() ? std::string() : clips_.begin()->first;
    }

    static uint64_t fileMtimeKey(const std::string& path) {
        struct stat st{};
        if (stat(path.c_str(), &st) != 0) return 0;
        return static_cast<uint64_t>(st.st_mtimespec.tv_sec) * 1000000000ULL +
               static_cast<uint64_t>(st.st_mtimespec.tv_nsec);
    }

    static bool isImageFile(NSString* name) {
        NSString* ext = name.pathExtension.lowercaseString;
        return [ext isEqualToString:@"png"] ||
               [ext isEqualToString:@"gif"] ||
               [ext isEqualToString:@"webp"];
    }

    static bool parseSkinDir(const std::string& fullDir, const std::string& folderName, SkinMeta& out) {
        @autoreleasepool {
            NSFileManager* fm = [NSFileManager defaultManager];
            NSString* nsDir = [NSString stringWithUTF8String:fullDir.c_str()];
            NSString* manifestPath = [nsDir stringByAppendingPathComponent:@"skin.json"];
            out = {};
            out.id = folderName;
            out.rootDir = fullDir;
            out.nameZh = folderName;
            out.nameEn = folderName;

            if ([fm fileExistsAtPath:manifestPath]) {
                NSData* data = [NSData dataWithContentsOfFile:manifestPath];
                if (!data) return false;
                id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if (![obj isKindOfClass:[NSDictionary class]]) return false;
                NSDictionary* dict = (NSDictionary*)obj;
                if ([dict[@"id"] isKindOfClass:[NSString class]]) out.id = [dict[@"id"] UTF8String];
                if ([dict[@"nameZh"] isKindOfClass:[NSString class]]) out.nameZh = [dict[@"nameZh"] UTF8String];
                if ([dict[@"nameEn"] isKindOfClass:[NSString class]]) out.nameEn = [dict[@"nameEn"] UTF8String];
                if ([dict[@"scaleMul"] isKindOfClass:[NSNumber class]]) {
                    out.scaleMul = std::clamp([dict[@"scaleMul"] doubleValue], 0.4, 2.2);
                }
                if ([dict[@"anchorY"] isKindOfClass:[NSNumber class]]) {
                    out.anchorY = std::clamp([dict[@"anchorY"] doubleValue], 0.4, 0.98);
                }
                if ([dict[@"shadow"] isKindOfClass:[NSNumber class]]) {
                    out.shadow = [dict[@"shadow"] boolValue] ? true : false;
                }
                if ([dict[@"clips"] isKindOfClass:[NSDictionary class]]) {
                    NSDictionary* cdict = dict[@"clips"];
                    for (NSString* key in cdict) {
                        id val = cdict[key];
                        if (![val isKindOfClass:[NSDictionary class]]) continue;
                        NSDictionary* cd = (NSDictionary*)val;
                        SkinClipSpec sp;
                        if ([cd[@"dir"] isKindOfClass:[NSString class]]) sp.dir = [cd[@"dir"] UTF8String];
                        else sp.dir = key.UTF8String;
                        if ([cd[@"fps"] isKindOfClass:[NSNumber class]]) {
                            sp.fps = std::clamp([cd[@"fps"] doubleValue], 1.0, 60.0);
                        }
                        if ([cd[@"faceRight"] isKindOfClass:[NSNumber class]]) sp.faceRight = [cd[@"faceRight"] boolValue];
                        if ([cd[@"flip"] isKindOfClass:[NSNumber class]]) sp.flip = [cd[@"flip"] boolValue];
                        if ([cd[@"hop"] isKindOfClass:[NSNumber class]]) sp.hop = [cd[@"hop"] boolValue];
                        out.clips[key.UTF8String] = sp;
                    }
                }
                out.sourceMtime = fileMtimeKey(manifestPath.UTF8String);
                return !out.clips.empty();
            }

            // Native Codex Pet v1/v2 support (pet.json + 8x9 or 8x11 transparent spritesheet.webp/.png)
            NSString* petJsonPath = [nsDir stringByAppendingPathComponent:@"pet.json"];
            if ([fm fileExistsAtPath:petJsonPath]) {
                NSData* data = [NSData dataWithContentsOfFile:petJsonPath];
                if (!data) return false;
                id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if (![obj isKindOfClass:[NSDictionary class]]) return false;
                NSDictionary* dict = (NSDictionary*)obj;
                if ([dict[@"id"] isKindOfClass:[NSString class]] && [dict[@"id"] length] > 0) {
                    out.id = [dict[@"id"] UTF8String];
                }
                if ([dict[@"displayName"] isKindOfClass:[NSString class]] && [dict[@"displayName"] length] > 0) {
                    out.nameZh = [dict[@"displayName"] UTF8String];
                    out.nameEn = out.nameZh;
                }
                if ([dict[@"nameZh"] isKindOfClass:[NSString class]] && [dict[@"nameZh"] length] > 0) {
                    out.nameZh = [dict[@"nameZh"] UTF8String];
                }
                if ([dict[@"nameEn"] isKindOfClass:[NSString class]] && [dict[@"nameEn"] length] > 0) {
                    out.nameEn = [dict[@"nameEn"] UTF8String];
                }
                out.scaleMul = 1.04;
                out.anchorY = 0.89;
                out.shadow = true;
                if ([dict[@"scaleMul"] isKindOfClass:[NSNumber class]]) {
                    out.scaleMul = std::clamp([dict[@"scaleMul"] doubleValue], 0.4, 2.2);
                }
                if ([dict[@"anchorY"] isKindOfClass:[NSNumber class]]) {
                    out.anchorY = std::clamp([dict[@"anchorY"] doubleValue], 0.4, 0.98);
                }
                if ([dict[@"shadow"] isKindOfClass:[NSNumber class]]) {
                    out.shadow = [dict[@"shadow"] boolValue] ? true : false;
                }
                if ([dict[@"spriteVersionNumber"] isKindOfClass:[NSNumber class]]) {
                    out.codexVersion = std::clamp([dict[@"spriteVersionNumber"] intValue], 1, 2);
                }
                NSString* relSheet = [dict[@"spritesheetPath"] isKindOfClass:[NSString class]]
                                         ? dict[@"spritesheetPath"] : @"spritesheet.webp";
                NSString* sheetFull = [nsDir stringByAppendingPathComponent:relSheet];
                if (![fm fileExistsAtPath:sheetFull]) {
                    NSString* altWebp = [nsDir stringByAppendingPathComponent:@"spritesheet.webp"];
                    NSString* altPng  = [nsDir stringByAppendingPathComponent:@"spritesheet.png"];
                    if ([fm fileExistsAtPath:altWebp]) sheetFull = altWebp;
                    else if ([fm fileExistsAtPath:altPng]) sheetFull = altPng;
                    else return false;
                }
                out.isCodexPet = true;
                out.codexSheetPath = sheetFull.UTF8String;
                out.sourceMtime = fileMtimeKey(petJsonPath.UTF8String) ^ (fileMtimeKey(out.codexSheetPath) * 1315423911ULL);
                return true;
            }

            // Auto-discovery fallback: drop any folder with PNGs/GIFs (or idle/walk/run/sleep/click subfolders)
            NSArray<NSString*>* items = [fm contentsOfDirectoryAtPath:nsDir error:nil];
            if (!items || items.count == 0) return false;
            bool hasRootImages = false;
            for (NSString* item in items) {
                if ([item hasPrefix:@"."]) continue;
                NSString* p = [nsDir stringByAppendingPathComponent:item];
                BOOL isDir = NO;
                [fm fileExistsAtPath:p isDirectory:&isDir];
                if (isDir) {
                    NSString* low = item.lowercaseString;
                    if ([low isEqualToString:@"idle"] || [low isEqualToString:@"walk"] ||
                        [low isEqualToString:@"run"]  || [low isEqualToString:@"sleep"] ||
                        [low isEqualToString:@"click"]|| [low isEqualToString:@"fun"] ||
                        [low isEqualToString:@"sit"]  || [low isEqualToString:@"drag"]) {
                        SkinClipSpec sp;
                        sp.dir = item.UTF8String;
                        sp.fps = 10.0;
                        sp.flip = ([low isEqualToString:@"walk"] || [low isEqualToString:@"run"]);
                        out.clips[low.UTF8String] = sp;
                    }
                } else if (isImageFile(item)) {
                    hasRootImages = true;
                }
            }
            if (out.clips.empty() && hasRootImages) {
                SkinClipSpec sp;
                sp.dir = ".";
                sp.fps = 10.0;
                sp.flip = true;
                out.clips["idle"] = sp;
            }
            return !out.clips.empty();
        }
    }

    // Slices a standard Codex Pet v1 (8x9) or v2 (8x11 + 16-dir look) spritesheet in ONE decode pass,
    // computing a unified alpha crop box so feet stay rock-steady across every state transition.
    bool loadCodexPetAtlas() {
        @autoreleasepool {
            if (meta_.codexSheetPath.empty()) return false;
            NSString* nsPath = [NSString stringWithUTF8String:meta_.codexSheetPath.c_str()];
            if (!nsPath) return false;
            NSURL* url = [NSURL fileURLWithPath:nsPath];
            CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, nullptr);
            if (!src) return false;
            CGImageRef sheet = CGImageSourceCreateImageAtIndex(src, 0, nullptr);
            CFRelease(src);
            if (!sheet) return false;

            size_t imgW = CGImageGetWidth(sheet);
            size_t imgH = CGImageGetHeight(sheet);
            if (imgW < 64 || imgH < 64 || imgW > 8192 || imgH > 8192) {
                CGImageRelease(sheet);
                return false;
            }

            constexpr int kCols = 8;
            int rows = (meta_.codexVersion >= 2 || static_cast<double>(imgH) > static_cast<double>(imgW) * 1.35) ? 11 : 9;
            int cellW = static_cast<int>(imgW) / kCols;
            int cellH = static_cast<int>(imgH) / rows;
            if (cellW < 16 || cellH < 16) {
                CGImageRelease(sheet);
                return false;
            }

            // Decode entire spritesheet ONCE to scan non-empty cells & unified character bounding box
            CGColorSpaceRef scanCs = CGColorSpaceCreateDeviceRGB();
            CGBitmapInfo scanBi = static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Little) |
                                  static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst);
            CGContextRef scanCtx = CGBitmapContextCreate(nullptr, imgW, imgH, 8, imgW * 4, scanCs, scanBi);
            CGColorSpaceRelease(scanCs);
            if (!scanCtx) {
                CGImageRelease(sheet);
                return false;
            }
            auto* px = static_cast<uint32_t*>(CGBitmapContextGetData(scanCtx));
            if (!px) {
                CGContextRelease(scanCtx);
                CGImageRelease(sheet);
                return false;
            }
            std::memset(px, 0, imgW * imgH * 4);
            CGContextDrawImage(scanCtx, CGRectMake(0, 0, imgW, imgH), sheet);

            struct CellInfo {
                bool used = false;
                int minX = 0, minY = 0, maxX = -1, maxY = -1;
            };
            std::vector<CellInfo> cells(static_cast<size_t>(rows * kCols));
            int uMinX = cellW, uMinY = cellH, uMaxX = -1, uMaxY = -1;

            for (int r = 0; r < rows; ++r) {
                for (int c = 0; c < kCols; ++c) {
                    int ox = c * cellW;
                    int oy = r * cellH;
                    int cMinX = cellW, cMinY = cellH, cMaxX = -1, cMaxY = -1;
                    int visible = 0;
                    for (int y = 0; y < cellH; ++y) {
                        const uint32_t* rowPtr = px + static_cast<size_t>(oy + y) * imgW + ox;
                        for (int x = 0; x < cellW; ++x) {
                            if (((rowPtr[x] >> 24) & 0xFFu) > 16u) {
                                ++visible;
                                if (x < cMinX) cMinX = x;
                                if (x > cMaxX) cMaxX = x;
                                if (y < cMinY) cMinY = y;
                                if (y > cMaxY) cMaxY = y;
                            }
                        }
                    }
                    CellInfo& ci = cells[static_cast<size_t>(r * kCols + c)];
                    if (visible > 32 && cMaxX >= cMinX && cMaxY >= cMinY) {
                        ci.used = true;
                        ci.minX = cMinX; ci.minY = cMinY; ci.maxX = cMaxX; ci.maxY = cMaxY;
                        // Compute unified crop box from primary standing/running rows (0..4, 6..8) so floor-slump
                        // row 5 doesn't push down or distort normal standing scale unnecessarily, then expand gently
                        if (r != 5 && r < 9) {
                            uMinX = std::min(uMinX, cMinX);
                            uMinY = std::min(uMinY, cMinY);
                            uMaxX = std::max(uMaxX, cMaxX);
                            uMaxY = std::max(uMaxY, cMaxY);
                        }
                    }
                }
            }
            // Also ensure floor-slump / look16 pixels never clip outside the unified crop box
            for (int r = 0; r < rows; ++r) {
                for (int c = 0; c < kCols; ++c) {
                    const CellInfo& ci = cells[static_cast<size_t>(r * kCols + c)];
                    if (ci.used) {
                        uMinX = std::min(uMinX, ci.minX);
                        uMinY = std::min(uMinY, ci.minY);
                        uMaxX = std::max(uMaxX, ci.maxX);
                        uMaxY = std::max(uMaxY, ci.maxY);
                    }
                }
            }
            CGContextRelease(scanCtx);

            if (uMaxX < uMinX || uMaxY < uMinY) {
                CGImageRelease(sheet);
                return false;
            }
            int cropX = std::max(0, uMinX - 2);
            int cropY = std::max(0, uMinY - 2);
            int cropW = std::min(cellW - cropX, (uMaxX - uMinX + 1) + 4);
            int cropH = std::min(cellH - cropY, (uMaxY - uMinY + 1) + 4);

            auto bakeCell = [&](int r, int c) -> CGImageRef {
                if (r < 0 || r >= rows || c < 0 || c >= kCols) return nullptr;
                if (!cells[static_cast<size_t>(r * kCols + c)].used) return nullptr;
                CGRect rect = CGRectMake(c * cellW + cropX, r * cellH + cropY, cropW, cropH);
                CGImageRef sub = CGImageCreateWithImageInRect(sheet, rect);
                if (!sub) return nullptr;
                CGImageRef baked = bakeFrameImage(sub);
                CGImageRelease(sub);
                return baked;
            };

            auto buildRowClip = [&](const char* clipName, int rowIdx, int maxCols, double fps,
                                    bool faceRight, bool allowFlip, bool holdTailRest) {
                if (rowIdx >= rows) return;
                ClipData cd;
                cd.spec.fps = fps;
                cd.spec.faceRight = faceRight;
                cd.spec.flip = allowFlip;
                cd.spec.hop = false;
                double dur = 1.0 / std::clamp(fps, 1.0, 60.0);
                int limit = std::min(kCols, maxCols);
                for (int c = 0; c < limit; ++c) {
                    CGImageRef baked = bakeCell(rowIdx, c);
                    if (baked) cd.frames.push_back({baked, nullptr, dur});
                }
                if (holdTailRest && cd.frames.size() >= 6) {
                    // Hold resting/slump frames slightly longer so sleep feels calm rather than frantic
                    size_t n = cd.frames.size();
                    cd.frames[n - 3].durationSec = dur * 2.2;
                    cd.frames[n - 2].durationSec = dur * 2.8;
                    cd.frames[n - 1].durationSec = dur * 3.0;
                }
                if (!cd.frames.empty()) {
                    clips_[clipName] = std::move(cd);
                }
            };

            // Standard Codex Pet v1/v2 row map:
            // Row 0: idle (cols 0..5 = animated breathing/blink loop; col 6 = neutral in v2)
            buildRowClip("idle",      0, 6, 7.0,  true,  false, false);
            if (!hasClip("idle")) buildRowClip("idle", 0, 8, 7.0, true, false, false);
            // Row 1 & Row 2: native 8-frame running-right & running-left (no mirror needed!)
            buildRowClip("run_right", 1, 8, 12.0, true,  false, false);
            buildRowClip("run_left",  2, 8, 12.0, false, false, false);
            if (hasClip("run_right") && !hasClip("run_left")) {
                clips_["run_right"].spec.flip = true;
            }
            // Row 3: waving (click), Row 4: jumping (click_alt & drag), Row 5: failed/slump (sleep)
            buildRowClip("click",     3, 8, 9.0,  true,  false, false);
            buildRowClip("click_alt", 4, 8, 10.0, true,  false, false);
            buildRowClip("sleep",     5, 8, 5.5,  true,  false, true);
            // Row 6: waiting (idle_alt), Row 7: running/working (fun), Row 8: review/thinking (sit/loading)
            buildRowClip("idle_alt",  6, 8, 7.0,  true,  false, false);
            buildRowClip("fun",       7, 8, 9.5,  true,  false, false);
            buildRowClip("sit",       8, 8, 6.5,  true,  false, false);

            // Rows 9 & 10 (Codex Pet v2): 16 clockwise compass look directions (0°=Up .. 337.5°)
            if (rows >= 11) {
                std::vector<CGImageRef> dirs;
                dirs.reserve(16);
                bool allOk = true;
                for (int i = 0; i < 16; ++i) {
                    int r = (i < 8) ? 9 : 10;
                    int c = i & 7;
                    CGImageRef baked = bakeCell(r, c);
                    if (!baked) { allOk = false; break; }
                    dirs.push_back(baked);
                }
                if (allOk && dirs.size() == 16) {
                    look16_ = std::move(dirs);
                } else {
                    for (CGImageRef img : dirs) if (img) CGImageRelease(img);
                }
            }

            CGImageRelease(sheet);
            return !clips_.empty();
        }
    }

    bool loadClipFrames(const std::string& rootDir, const SkinClipSpec& spec, ClipData& out) {
        @autoreleasepool {
            NSFileManager* fm = [NSFileManager defaultManager];
            NSString* nsRoot = [NSString stringWithUTF8String:rootDir.c_str()];
            NSString* target = (spec.dir == "." || spec.dir.empty())
                                   ? nsRoot
                                   : [nsRoot stringByAppendingPathComponent:[NSString stringWithUTF8String:spec.dir.c_str()]];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:target isDirectory:&isDir]) return false;

            NSMutableArray<NSURL*>* urls = [NSMutableArray array];
            if (isDir) {
                NSArray<NSString*>* files = [fm contentsOfDirectoryAtPath:target error:nil];
                if (!files) return false;
                NSArray<NSString*>* sorted = [files sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
                for (NSString* f in sorted) {
                    if ([f hasPrefix:@"."]) continue;
                    if (!isImageFile(f)) continue;
                    [urls addObject:[NSURL fileURLWithPath:[target stringByAppendingPathComponent:f]]];
                }
            } else {
                [urls addObject:[NSURL fileURLWithPath:target]];
            }
            if (urls.count == 0) return false;

            struct RawFrame {
                CGImageRef img = nullptr;
                double dur = 0.1;
                size_t w = 0, h = 0;
                int minX = 0, minY = 0, maxX = 0, maxY = 0; // top-left pixel coords of non-transparent content
                bool hasAlpha = false;
            };
            std::vector<RawFrame> raws;
            double defaultDur = 1.0 / std::clamp(spec.fps, 1.0, 60.0);
            for (NSURL* u in urls) {
                CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)u, nullptr);
                if (!src) continue;
                size_t cnt = CGImageSourceGetCount(src);
                for (size_t i = 0; i < cnt; ++i) {
                    CGImageRef raw = CGImageSourceCreateImageAtIndex(src, i, nullptr);
                    if (!raw) continue;
                    double dur = defaultDur;
                    if (cnt > 1) {
                        CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, i, nullptr);
                        if (props) {
                            CFDictionaryRef gif = (CFDictionaryRef)CFDictionaryGetValue(props, kCGImagePropertyGIFDictionary);
                            if (gif) {
                                CFNumberRef unclamped = (CFNumberRef)CFDictionaryGetValue(gif, kCGImagePropertyGIFUnclampedDelayTime);
                                CFNumberRef delay = unclamped ? unclamped : (CFNumberRef)CFDictionaryGetValue(gif, kCGImagePropertyGIFDelayTime);
                                double d = 0.0;
                                if (delay && CFNumberGetValue(delay, kCFNumberDoubleType, &d) && d > 0.01) {
                                    dur = std::clamp(d, 0.02, 2.0);
                                }
                            }
                            CFRelease(props);
                        }
                    }
                    RawFrame rf;
                    rf.img = raw;
                    rf.dur = dur;
                    rf.w = CGImageGetWidth(raw);
                    rf.h = CGImageGetHeight(raw);
                    rf.hasAlpha = computeAlphaBounds(raw, rf.minX, rf.minY, rf.maxX, rf.maxY);
                    raws.push_back(rf);
                }
                CFRelease(src);
            }
            if (raws.empty()) return false;

            // Compute union alpha crop box when all frames in a clip share canvas dimensions so
            // intra-clip jumps/waves are 100% preserved while transparent padding is trimmed away.
            bool sameDims = true;
            size_t refW = raws[0].w, refH = raws[0].h;
            int uMinX = static_cast<int>(refW), uMinY = static_cast<int>(refH), uMaxX = -1, uMaxY = -1;
            for (const auto& rf : raws) {
                if (rf.w != refW || rf.h != refH) sameDims = false;
                if (rf.hasAlpha) {
                    uMinX = std::min(uMinX, rf.minX);
                    uMinY = std::min(uMinY, rf.minY);
                    uMaxX = std::max(uMaxX, rf.maxX);
                    uMaxY = std::max(uMaxY, rf.maxY);
                }
            }
            bool useUnion = sameDims && (uMaxX >= uMinX) && (uMaxY >= uMinY);

            for (auto& rf : raws) {
                CGRect cropRect = CGRectNull;
                if (useUnion) {
                    cropRect = CGRectMake(uMinX, uMinY, uMaxX - uMinX + 1, uMaxY - uMinY + 1);
                } else if (rf.hasAlpha && rf.maxX >= rf.minX && rf.maxY >= rf.minY) {
                    cropRect = CGRectMake(rf.minX, rf.minY, rf.maxX - rf.minX + 1, rf.maxY - rf.minY + 1);
                }
                CGImageRef srcForBake = rf.img;
                CGImageRef cropped = nullptr;
                if (!CGRectIsNull(cropRect) &&
                    (cropRect.size.width < rf.w || cropRect.size.height < rf.h)) {
                    cropped = CGImageCreateWithImageInRect(rf.img, cropRect);
                    if (cropped) srcForBake = cropped;
                }
                CGImageRef baked = bakeFrameImage(srcForBake);
                if (cropped) CGImageRelease(cropped);
                CGImageRelease(rf.img);
                if (baked) {
                    out.frames.push_back({baked, nullptr, rf.dur});
                }
            }
            return !out.frames.empty();
        }
    }

    static bool computeAlphaBounds(CGImageRef img, int& outMinX, int& outMinY, int& outMaxX, int& outMaxY) {
        if (!img) return false;
        size_t w = CGImageGetWidth(img);
        size_t h = CGImageGetHeight(img);
        if (w == 0 || h == 0 || w > 2048 || h > 2048) return false;
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGBitmapInfo bi = static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Little) |
                          static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst);
        CGContextRef ctx = CGBitmapContextCreate(nullptr, w, h, 8, w * 4, cs, bi);
        CGColorSpaceRelease(cs);
        if (!ctx) return false;
        auto* px = static_cast<uint32_t*>(CGBitmapContextGetData(ctx));
        if (!px) { CGContextRelease(ctx); return false; }
        std::memset(px, 0, w * h * 4);
        CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img);
        int minX = static_cast<int>(w), minY = static_cast<int>(h), maxX = -1, maxY = -1;
        for (size_t y = 0; y < h; ++y) {
            const uint32_t* row = px + y * w;
            for (size_t x = 0; x < w; ++x) {
                if (((row[x] >> 24) & 0xFFu) > 16u) {
                    if (static_cast<int>(x) < minX) minX = static_cast<int>(x);
                    if (static_cast<int>(x) > maxX) maxX = static_cast<int>(x);
                    if (static_cast<int>(y) < minY) minY = static_cast<int>(y);
                    if (static_cast<int>(y) > maxY) maxY = static_cast<int>(y);
                }
            }
        }
        CGContextRelease(ctx);
        if (maxX < minX || maxY < minY) return false;
        // 1px safety pad to keep antialiased edge pixels intact
        outMinX = std::max(0, minX - 1);
        outMinY = std::max(0, minY - 1);
        outMaxX = std::min(static_cast<int>(w) - 1, maxX + 1);
        outMaxY = std::min(static_cast<int>(h) - 1, maxY + 1);
        return true;
    }

    // Scales raw RGBA frame cleanly into physSize_ x physSize_ in native display color space,
    // matching CatCursor's Small/Medium/Large visual footprint (sizeVal 55/78/116) with an optional
    // soft elliptical ground shadow directly underneath the character's shoes/feet.
    CGImageRef bakeFrameImage(CGImageRef raw) const {
        if (!raw || physSize_ <= 0) return nullptr;
        size_t rw = CGImageGetWidth(raw);
        size_t rh = CGImageGetHeight(raw);
        if (rw == 0 || rh == 0) return nullptr;

        CGBitmapInfo bi = static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Little) |
                          static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst);
        CGContextRef ctx = CGBitmapContextCreate(nullptr, static_cast<size_t>(physSize_),
                                                 static_cast<size_t>(physSize_), 8,
                                                 static_cast<size_t>(physSize_) * 4, colorSpace_, bi);
        if (!ctx) return nullptr;
        auto* px = static_cast<uint32_t*>(CGBitmapContextGetData(ctx));
        if (px) std::memset(px, 0, static_cast<size_t>(physSize_) * physSize_ * 4);

        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);

        // Scale proportionally with sizeVal (Small=55 -> ~67pt, Medium=78 -> ~95pt, Large=116 -> ~141pt),
        // capped cleanly inside the sprite panel so tall poses never clip.
        double targetDip = std::clamp(122.0 * (static_cast<double>(sizeVal_) / 100.0) * meta_.scaleMul,
                                      44.0, static_cast<double>(boxDip_) * 0.88);
        double maxSide = targetDip * scale_;
        double s = maxSide / static_cast<double>(std::max(rw, rh));
        double dw = static_cast<double>(rw) * s;
        double dh = static_cast<double>(rh) * s;

        // CoreGraphics origin is bottom-left: anchorY = 0.90 from top -> bottomY = (1 - anchorY) * physSize_
        double footY = (1.0 - meta_.anchorY) * static_cast<double>(physSize_);
        double dx = (static_cast<double>(physSize_) - dw) * 0.5;
        double dy = std::clamp(footY, 2.0, std::max(2.0, static_cast<double>(physSize_) - dh - 2.0));

        // Optional subtle soft elliptical ground shadow right under feet
        if (meta_.shadow) {
            CGContextSaveGState(ctx);
            double shW = std::min(dw * 0.64, static_cast<double>(physSize_) * 0.46);
            double shH = std::max(4.0, shW * 0.24);
            double cx = static_cast<double>(physSize_) * 0.5;
            double cy = dy + shH * 0.16;
            const double layers[3][2] = { {1.00, 0.055}, {0.72, 0.075}, {0.46, 0.085} };
            for (int i = 0; i < 3; ++i) {
                double lw = shW * layers[i][0];
                double lh = shH * layers[i][0];
                CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, layers[i][1]);
                CGContextFillEllipseInRect(ctx, CGRectMake(cx - lw * 0.5, cy - lh * 0.5, lw, lh));
            }
            CGContextRestoreGState(ctx);
        }

        CGContextDrawImage(ctx, CGRectMake(dx, dy, dw, dh), raw);
        CGImageRef out = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        return out;
    }

    CGImageRef createFlippedCopy(CGImageRef src) const {
        if (!src || physSize_ <= 0) return nullptr;
        CGBitmapInfo bi = static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Little) |
                          static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst);
        CGContextRef ctx = CGBitmapContextCreate(nullptr, static_cast<size_t>(physSize_),
                                                 static_cast<size_t>(physSize_), 8,
                                                 static_cast<size_t>(physSize_) * 4, colorSpace_, bi);
        if (!ctx) return nullptr;
        auto* px = static_cast<uint32_t*>(CGBitmapContextGetData(ctx));
        if (px) std::memset(px, 0, static_cast<size_t>(physSize_) * physSize_ * 4);
        CGContextTranslateCTM(ctx, static_cast<CGFloat>(physSize_), 0.0);
        CGContextScaleCTM(ctx, -1.0, 1.0);
        CGContextDrawImage(ctx, CGRectMake(0, 0, physSize_, physSize_), src);
        CGImageRef out = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        return out;
    }

    SkinMeta meta_{};
    std::unordered_map<std::string, ClipData> clips_;
    std::vector<CGImageRef> look16_;
    CGColorSpaceRef colorSpace_ = nullptr;
    bool loaded_ = false;
    int boxDip_ = 0;
    int sizeVal_ = 78;
    int physSize_ = 0;
    double scale_ = 1.0;

    std::string activeClip_;
    double clipTime_ = 0.0;
    size_t frameIdx_ = 0;
    bool facingRight_ = true;
    double clickHoldUntil_ = 0.0;
    int clickCounter_ = 0;
    int runCounter_ = 0;
    bool wasRunning_ = false;
    int altToggle_ = 0;
    double idleAltTimer_ = 0.0;
    bool idleAltActive_ = false;
    double hopPhase_ = 0.0;
    double smoothLookDeg_ = 180.0;
    bool hasLookDeg_ = false;
};

} // namespace catmac
