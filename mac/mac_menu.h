#pragma once

#import <Cocoa/Cocoa.h>

#include "../src/app_version.h"
#include "../src/canvas2d.h"

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <string>
#include <vector>

namespace catmac {

enum TrayCmd : NSInteger {
    CMD_COAT_BLACK        = 1001,
    CMD_COAT_ORANGE       = 1002,
    CMD_COAT_CALICO       = 1003,
    CMD_COAT_JIANZHOU     = 1004,
    CMD_SIZE_SMALL        = 1010,
    CMD_SIZE_MEDIUM       = 1011,
    CMD_SIZE_LARGE        = 1012,
    CMD_FPS_AUTO          = 1015,
    CMD_FPS_60            = 1016,
    CMD_FPS_30            = 1017,
    CMD_FPS_120           = 1018,
    CMD_CUR_CATNIP        = 1030,
    CMD_CUR_NATIVE        = 1031,
    CMD_CUR_LASER_DOT     = 1033,
    CMD_CUR_DOT           = 1034,
    CMD_AUTO_FS           = 1035,
    CMD_AUTOSTART         = 1036,
    CMD_HIDE_CAPTURE      = 1037,
    CMD_FUN_ANIMS         = 1038,
    CMD_TEXT_FADE         = 1039,
    CMD_YARN_ALWAYS       = 1040,
    CMD_YARN_HIDE_FILE    = 1041,
    CMD_YARN_OFF          = 1042,
    CMD_PAWPRINTS         = 1043,
    CMD_PAW_PADS          = 1044,
    CMD_LANG_AUTO         = 1045,
    CMD_LANG_ZH           = 1046,
    CMD_LANG_EN           = 1047,
    CMD_RENDER_METAL      = 1048,
    CMD_RENDER_CPU        = 1049,
    CMD_OPACITY_RESET     = 1050,
    CMD_FOLLOW_RESET      = 1051,
    CMD_FOLLOW_CLASSIC    = 1053,
    CMD_CHECK_UPDATES     = 1055,
    CMD_OPEN_SKINS_DIR    = 1056,
    CMD_OPEN_MODELS_DIR   = 1057,
    CMD_TOGGLE            = 1020,
    CMD_EXIT              = 1021,
    CMD_SKIN_BASE         = 2000,
    CMD_MODEL_BASE        = 3000,
};

struct SkinMenuItem {
    std::string id;
    std::string title;
};

struct TrayMenuState {
    int coat = 2;              // 0=Black, 1=Orange, 2=Calico, 3=Jianzhou
    std::string activeModelId; // non-empty = pure Metal 3D GLB/VRM character
    std::string activeModelTitle;
    std::vector<SkinMenuItem> models;
    std::string activeSkinId;  // non-empty = 2D animated GIF/PNG skin
    std::string activeSkinTitle;
    std::vector<SkinMenuItem> skins;
    int sizeVal = 78;          // 55, 78, 116
    int opacityPct = 100;      // 20..100 continuous custom opacity
    int cursorStyle = 0;       // 0=CatnipWand, 1=Native, 3=LaserDot, 4=Dot
    int yarnMode = 1;          // 0=Always, 1=HideOnFileDrag, 2=Disabled
    int followSpeed = 100;     // 50..300 (0.5x..3.0x continuous) or 2=Classic (v1.0.0)
    int fpsCap = 120;          // 120=Locked 120Hz ProMotion (default), 0=Auto Adaptive, 60, 30
    int langMode = 0;          // 0=Auto, 1=Zh, 2=En
    bool isEnglish = false;
    bool autoPauseFs = true;
    bool funAnims = true;
    bool showPawPads = true;
    bool showPawprints = false;
    bool textFade = true;
    bool hideCapture = false;
    bool autoStart = false;
    bool userPaused = false;
    bool autoPaused = false;
    bool eventTapActive = false;
    bool useMetal = true;
    bool metalAvailable = true;
    double liveFps = 0.0;
    double worstMs = 0.0;
};

} // namespace catmac

@interface CatTrayMenuDelegate : NSObject <NSMenuDelegate>
@property (nonatomic, assign) std::function<catmac::TrayMenuState()>* stateGetter;
@property (nonatomic, assign) std::function<void(NSInteger)>* onCommand;
@property (nonatomic, assign) std::function<void(int, bool)>* onOpacityChanged;
@property (nonatomic, assign) std::function<void(int, bool)>* onFollowSpeedChanged;
@property (nonatomic, assign) std::function<void(bool)>* onMenuVisibility;
@property (nonatomic, weak) NSTextField* opacityValueLabel;
@property (nonatomic, weak) NSTextField* followSpeedValueLabel;
- (void)onMenuItemClicked:(id)sender;
- (void)onOpacitySliderChanged:(id)sender;
- (void)onFollowSpeedSliderChanged:(id)sender;
@end

@implementation CatTrayMenuDelegate

static NSMenuItem* makeItem(NSString* title, NSInteger tag, id target, BOOL checked, BOOL enabled = YES) {
    NSMenuItem* it = [[NSMenuItem alloc] initWithTitle:title
                                                action:(enabled ? @selector(onMenuItemClicked:) : nil)
                                         keyEquivalent:@""];
    it.tag = tag;
    it.target = enabled ? target : nil;
    it.state = checked ? NSControlStateValueOn : NSControlStateValueOff;
    it.enabled = enabled;
    return it;
}

static NSMenuItem* makeSectionHeader(NSString* title) {
    return [NSMenuItem sectionHeaderWithTitle:title];
}

static NSMenuItem* makeSubmenu(NSString* title, NSArray<NSMenuItem*>* children) {
    NSMenuItem* parent = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
    NSMenu* sub = [[NSMenu alloc] initWithTitle:title];
    sub.autoenablesItems = NO;
    for (NSMenuItem* c in children) [sub addItem:c];
    parent.submenu = sub;
    return parent;
}

- (void)menuWillOpen:(NSMenu*)menu {
    (void)menu;
    if (self.onMenuVisibility && *self.onMenuVisibility) {
        (*self.onMenuVisibility)(true);
    }
}

- (void)menuDidClose:(NSMenu*)menu {
    (void)menu;
    if (self.onMenuVisibility && *self.onMenuVisibility) {
        (*self.onMenuVisibility)(false);
    }
}

- (void)menuNeedsUpdate:(NSMenu*)menu {
    [menu removeAllItems];
    if (!self.stateGetter || !(*self.stateGetter)) return;

    catmac::TrayMenuState st = (*self.stateGetter)();
    BOOL en = st.isEnglish ? YES : NO;

    // Live status header (non-clickable small status readout)
    bool hasModel = !st.activeModelId.empty();
    bool hasSkin = !hasModel && !st.activeSkinId.empty();
    NSString* modelTitle = hasModel
                               ? ([NSString stringWithUTF8String:st.activeModelTitle.c_str()] ?: @"3D Model")
                               : nil;
    NSString* skinTitle = hasSkin
                              ? ([NSString stringWithUTF8String:st.activeSkinTitle.c_str()] ?: @"Skin")
                              : nil;
    NSString* statusText = nil;
    if (st.userPaused) {
        statusText = en ? @"CatCursor · Paused" : @"猫猫光标 · 已暂停";
    } else if (st.autoPaused) {
        statusText = en ? @"CatCursor · Fullscreen Silent" : @"猫猫光标 · 全屏自动静默中";
    } else if (hasModel) {
        if (st.liveFps > 0.5) {
            statusText = [NSString stringWithFormat:(en ? @"%@ (Metal 3D) · %.1f fps (worst %.1f ms)"
                                                        : @"%@ (Metal 3D) · %.1f fps (峰值 %.1f ms)"),
                                                    modelTitle, st.liveFps, st.worstMs];
        } else {
            statusText = [NSString stringWithFormat:(en ? @"%@ · Metal 3D GLB"
                                                        : @"%@ · Metal 3D 模型"),
                                                    modelTitle];
        }
    } else if (hasSkin) {
        if (st.liveFps > 0.5) {
            statusText = [NSString stringWithFormat:(en ? @"%@ (2D) · %.1f fps (worst %.1f ms)"
                                                        : @"%@ (2D) · %.1f fps (峰值 %.1f ms)"),
                                                    skinTitle, st.liveFps, st.worstMs];
        } else {
            statusText = [NSString stringWithFormat:(en ? @"%@ · Animated Sprite"
                                                        : @"%@ · 动画角色包"),
                                                    skinTitle];
        }
    } else if (st.liveFps > 0.5) {
        NSString* modeTag = st.useMetal ? @"Metal" : @"CPU";
        statusText = [NSString stringWithFormat:(en ? @"CatCursor (%@) · %.1f fps (worst %.1f ms)"
                                                    : @"猫猫光标 (%@) · %.1f fps (峰值 %.1f ms)"),
                                                modeTag, st.liveFps, st.worstMs];
    } else if (st.useMetal) {
        statusText = en ? @"CatCursor · Metal SDF" : @"猫猫光标 · Metal 高画质";
    } else {
        statusText = en ? @"CatCursor · Native (0 MiB VRAM)" : @"猫猫光标 · 原生零显存";
    }
    [menu addItem:makeItem(statusText, 0, self, NO, NO)];
    [menu addItem:[NSMenuItem separatorItem]];

    // Group 1: Character / Coat & Appearance submenus
    {
        bool isBuiltInCat = !hasModel && !hasSkin;
        NSMutableArray<NSMenuItem*>* charItems = [NSMutableArray array];
        [charItems addObject:makeSectionHeader(en ? @"Built-in 3D Cats" : @"内置 3D 猫猫")];
        [charItems addObject:makeItem(en ? @"Black"    : @"黑猫",   catmac::CMD_COAT_BLACK,    self, isBuiltInCat && st.coat == 0)];
        [charItems addObject:makeItem(en ? @"Orange"   : @"橘猫",   catmac::CMD_COAT_ORANGE,   self, isBuiltInCat && st.coat == 1)];
        [charItems addObject:makeItem(en ? @"Calico"   : @"三花猫", catmac::CMD_COAT_CALICO,   self, isBuiltInCat && st.coat == 2)];
        [charItems addObject:makeItem(en ? @"Jianzhou" : @"简州猫", catmac::CMD_COAT_JIANZHOU, self, isBuiltInCat && st.coat == 3)];

        [charItems addObject:[NSMenuItem separatorItem]];
        [charItems addObject:makeSectionHeader(en ? @"3D Models (GLB / VRM)" : @"3D 骨骼模型（GLB / VRM）")];
        if (st.models.empty()) {
            [charItems addObject:makeItem(en ? @"Drop .glb / .vrm into Models…" : @"将 .glb / .vrm 放入 3D 模型目录…",
                                          0, self, NO, NO)];
        } else {
            for (size_t i = 0; i < st.models.size(); ++i) {
                NSString* mName = [NSString stringWithUTF8String:st.models[i].title.c_str()] ?: @"3D Model";
                BOOL checked = hasModel && (st.activeModelId == st.models[i].id);
                [charItems addObject:makeItem(mName, catmac::CMD_MODEL_BASE + static_cast<NSInteger>(i),
                                              self, checked, st.metalAvailable ? YES : NO)];
            }
        }
        [charItems addObject:makeItem(en ? @"Open 3D Models Folder…" : @"打开 3D 模型文件夹…",
                                      catmac::CMD_OPEN_MODELS_DIR, self, NO)];

        [charItems addObject:[NSMenuItem separatorItem]];
        [charItems addObject:makeSectionHeader(en ? @"2D / Codex Pet Skins" : @"2D / Codex Pet 动画角色")];
        if (st.skins.empty()) {
            [charItems addObject:makeItem(en ? @"Drop Codex Pet or GIF/PNG into Skins…" : @"将 Codex Pet 或 GIF/PNG 放入角色目录…",
                                          0, self, NO, NO)];
        } else {
            for (size_t i = 0; i < st.skins.size(); ++i) {
                NSString* sName = [NSString stringWithUTF8String:st.skins[i].title.c_str()] ?: @"Skin";
                BOOL checked = hasSkin && (st.activeSkinId == st.skins[i].id);
                [charItems addObject:makeItem(sName, catmac::CMD_SKIN_BASE + static_cast<NSInteger>(i), self, checked)];
            }
        }
        [charItems addObject:makeItem(en ? @"Open 2D Skins Folder…" : @"打开 2D 角色文件夹…",
                                      catmac::CMD_OPEN_SKINS_DIR, self, NO)];
        [menu addItem:makeSubmenu(en ? @"Character & Coat" : @"角色与花色", charItems)];
    }

    [menu addItem:makeSubmenu(en ? @"Size" : @"角色尺寸", @[
        makeItem(en ? @"Small"  : @"小", catmac::CMD_SIZE_SMALL,  self, st.sizeVal == 55),
        makeItem(en ? @"Medium" : @"中", catmac::CMD_SIZE_MEDIUM, self, st.sizeVal == 78),
        makeItem(en ? @"Large"  : @"大", catmac::CMD_SIZE_LARGE,  self, st.sizeVal == 116),
    ])];

    // Custom continuous 20%..100% native NSSlider inside the cascading Opacity submenu
    {
        int curOp = std::clamp(st.opacityPct, 20, 100);
        NSView* container = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 208, 32)];

        NSSlider* slider = [[NSSlider alloc] initWithFrame:NSMakeRect(14, 7, 138, 18)];
        slider.minValue = 20.0;
        slider.maxValue = 100.0;
        slider.doubleValue = static_cast<double>(curOp);
        slider.continuous = YES;
        slider.controlSize = NSControlSizeSmall;
        slider.target = self;
        slider.action = @selector(onOpacitySliderChanged:);
        [container addSubview:slider];

        NSTextField* valLabel = [NSTextField labelWithString:[NSString stringWithFormat:@"%d%%", curOp]];
        valLabel.frame = NSMakeRect(156, 7, 40, 18);
        valLabel.alignment = NSTextAlignmentRight;
        valLabel.font = [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightMedium];
        valLabel.textColor = [NSColor labelColor];
        [container addSubview:valLabel];
        self.opacityValueLabel = valLabel;

        NSMenuItem* sliderItem = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
        sliderItem.view = container;

        NSMenuItem* resetItem = makeItem(en ? @"Reset to 100%" : @"恢复默认 (100%)",
                                         catmac::CMD_OPACITY_RESET, self, curOp == 100);

        [menu addItem:makeSubmenu(en ? @"Opacity" : @"全局透明度", @[
            sliderItem,
            [NSMenuItem separatorItem],
            resetItem,
        ])];
    }

    [menu addItem:makeSubmenu(en ? @"Cursor Style" : @"指针样式", @[
        makeItem(en ? @"Catnip Wand"          : @"绿色逗猫棒",   catmac::CMD_CUR_CATNIP,    self, st.cursorStyle == 0),
        makeItem(en ? @"Red Laser Dot"        : @"小红点激光笔", catmac::CMD_CUR_LASER_DOT, self, st.cursorStyle == 3),
        makeItem(en ? @"Black Dot"            : @"黑色圆点",     catmac::CMD_CUR_DOT,       self, st.cursorStyle == 4),
        makeItem(en ? @"Native macOS Cursor"  : @"保留系统指针", catmac::CMD_CUR_NATIVE,    self, st.cursorStyle == 1),
    ])];

    [menu addItem:[NSMenuItem separatorItem]];

    // Group 2: Two clean grouped 2-level submenus (1:1 parity with Windows compact layout)
    {
        bool isClassic = (st.followSpeed == 2);
        int curSpd = isClassic ? 300 : std::clamp(st.followSpeed, 50, 300);
        NSView* spdBox = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 214, 32)];

        NSSlider* spdSlider = [[NSSlider alloc] initWithFrame:NSMakeRect(14, 7, 138, 18)];
        spdSlider.minValue = 50.0;
        spdSlider.maxValue = 300.0;
        spdSlider.doubleValue = static_cast<double>(curSpd);
        spdSlider.continuous = YES;
        spdSlider.controlSize = NSControlSizeSmall;
        spdSlider.target = self;
        spdSlider.action = @selector(onFollowSpeedSliderChanged:);
        [spdBox addSubview:spdSlider];

        NSString* spdTxt = isClassic ? (en ? @"Classic" : @"经典")
                                     : [NSString stringWithFormat:@"%.1f×", curSpd / 100.0];
        NSTextField* spdLabel = [NSTextField labelWithString:spdTxt];
        spdLabel.frame = NSMakeRect(154, 7, 48, 18);
        spdLabel.alignment = NSTextAlignmentRight;
        spdLabel.font = [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightMedium];
        spdLabel.textColor = [NSColor labelColor];
        [spdBox addSubview:spdLabel];
        self.followSpeedValueLabel = spdLabel;

        NSMenuItem* spdSliderItem = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
        spdSliderItem.view = spdBox;

        [menu addItem:makeSubmenu(en ? @"Behavior & Follow" : @"互动与跟随", @[
            makeSectionHeader(en ? @"Follow Speed" : @"跟随指针速度"),
            spdSliderItem,
            makeItem(en ? @"Reset to 1.0×"     : @"恢复默认 (1.0×)",   catmac::CMD_FOLLOW_RESET,   self, st.followSpeed == 100),
            makeItem(en ? @"Classic"           : @"经典跟手",          catmac::CMD_FOLLOW_CLASSIC, self, isClassic),
            [NSMenuItem separatorItem],
            makeSectionHeader(en ? @"Drag Yarn Ball" : @"拖动毛线球"),
            makeItem(en ? @"Hide on File Drag"    : @"拖动文件时隐藏", catmac::CMD_YARN_HIDE_FILE, self, st.yarnMode == 1),
            makeItem(en ? @"Always Show"          : @"始终显示",       catmac::CMD_YARN_ALWAYS,    self, st.yarnMode == 0),
            makeItem(en ? @"Off (Push Pose Only)" : @"仅伸爪推动",     catmac::CMD_YARN_OFF,       self, st.yarnMode == 2),
        ])];
    }

    NSString* verStr = [NSString stringWithUTF8String:cat::kAppVersion] ?: @CATCURSOR_VERSION_STR;
    NSString* updTitle = en ? [NSString stringWithFormat:@"Check for Updates (v%@)", verStr]
                            : [NSString stringWithFormat:@"检查更新 (v%@)", verStr];

    [menu addItem:makeSubmenu(en ? @"Settings" : @"设置", @[
        makeSectionHeader(en ? @"Renderer" : @"渲染模式"),
        makeItem(en ? @"Metal High Quality (Recommended)" : @"Metal 高画质（推荐）",
                 catmac::CMD_RENDER_METAL, self, st.useMetal, st.metalAvailable),
        makeItem(en ? @"CPU Zero-VRAM" : @"CPU 零显存",
                 catmac::CMD_RENDER_CPU, self, !st.useMetal, YES),
        [NSMenuItem separatorItem],
        makeSectionHeader(en ? @"Frame Rate Cap" : @"刷新率上限"),
        makeItem(en ? @"120 FPS (ProMotion)" : @"120 FPS（高刷锁定）", catmac::CMD_FPS_120,  self, st.fpsCap == 120),
        makeItem(en ? @"Auto (Adaptive)"     : @"自动高刷（闲置省电）", catmac::CMD_FPS_AUTO, self, st.fpsCap == 0),
        makeItem(@"60 FPS",                                            catmac::CMD_FPS_60,   self, st.fpsCap == 60),
        makeItem(@"30 FPS",                                            catmac::CMD_FPS_30,   self, st.fpsCap == 30),
        [NSMenuItem separatorItem],
        makeItem(en ? @"Auto-Pause in Fullscreen" : @"全屏/游戏自动静默",     catmac::CMD_AUTO_FS,      self, st.autoPauseFs),
        makeItem(en ? @"Playful Animations"       : @"趣味互动彩蛋",          catmac::CMD_FUN_ANIMS,    self, st.funAnims),
        makeItem(en ? @"Pink Paw Pads"            : @"小粉肉垫",              catmac::CMD_PAW_PADS,     self, st.showPawPads),
        makeItem(en ? @"Walking Pawprints"        : @"走路脚印",              catmac::CMD_PAWPRINTS,    self, st.showPawprints),
        makeItem(en ? @"Auto-Fade on Text Select" : @"选字/输入时自动半透明", catmac::CMD_TEXT_FADE,    self, st.textFade),
        makeItem(en ? @"Hide from Screen Capture" : @"截图/录屏时隐藏",       catmac::CMD_HIDE_CAPTURE, self, st.hideCapture),
        makeItem(en ? @"Launch at Login"          : @"开机自启动",            catmac::CMD_AUTOSTART,    self, st.autoStart),
        [NSMenuItem separatorItem],
        makeSectionHeader(en ? @"Language / 语言" : @"语言 / Language"),
        makeItem(en ? @"Auto (System)" : @"跟随系统", catmac::CMD_LANG_AUTO, self, st.langMode == 0),
        makeItem(@"简体中文",                          catmac::CMD_LANG_ZH,   self, st.langMode == 1),
        makeItem(@"English",                           catmac::CMD_LANG_EN,   self, st.langMode == 2),
        [NSMenuItem separatorItem],
        makeItem(updTitle, catmac::CMD_CHECK_UPDATES, self, NO),
    ])];

    [menu addItem:[NSMenuItem separatorItem]];

    // Group 3: Pause/Resume + Quit
    NSString* pauseTitle = st.userPaused ? (en ? @"Resume Cat" : @"恢复猫猫")
                                         : (en ? @"Pause Cat"  : @"暂停猫猫");
    [menu addItem:makeItem(pauseTitle, catmac::CMD_TOGGLE, self, NO)];
    [menu addItem:makeItem(en ? @"Quit" : @"退出", catmac::CMD_EXIT, self, NO)];
}

- (void)onMenuItemClicked:(id)sender {
    NSMenuItem* item = (NSMenuItem*)sender;
    if (self.onCommand && *self.onCommand) {
        (*self.onCommand)(item.tag);
    }
}

- (void)onOpacitySliderChanged:(id)sender {
    NSSlider* slider = (NSSlider*)sender;
    int pct = std::clamp(static_cast<int>(std::lround(slider.doubleValue)), 20, 100);
    if (self.opacityValueLabel) {
        self.opacityValueLabel.stringValue = [NSString stringWithFormat:@"%d%%", pct];
    }
    NSEvent* ev = [NSApp currentEvent];
    bool isFinal = (!ev || ev.type == NSEventTypeLeftMouseUp || ev.type == NSEventTypeOtherMouseUp);
    if (self.onOpacityChanged && *self.onOpacityChanged) {
        (*self.onOpacityChanged)(pct, isFinal);
    }
}

- (void)onFollowSpeedSliderChanged:(id)sender {
    NSSlider* slider = (NSSlider*)sender;
    int spd = std::clamp(static_cast<int>(std::lround(slider.doubleValue / 10.0)) * 10, 50, 300);
    if (self.followSpeedValueLabel) {
        self.followSpeedValueLabel.stringValue = [NSString stringWithFormat:@"%.1f×", spd / 100.0];
    }
    NSEvent* ev = [NSApp currentEvent];
    bool isFinal = (!ev || ev.type == NSEventTypeLeftMouseUp || ev.type == NSEventTypeOtherMouseUp);
    if (self.onFollowSpeedChanged && *self.onFollowSpeedChanged) {
        (*self.onFollowSpeedChanged)(spd, isFinal);
    }
}

@end

namespace catmac {

// Native macOS Menu Bar status item + cascading NSMenu (zero resident UI memory,
// automatic Light/Dark/Liquid Glass appearance on macOS 12..26).
class MacTrayMenu {
public:
    ~MacTrayMenu() { destroy(); }

    void create(std::function<TrayMenuState()> getter,
                std::function<void(NSInteger)> onCmd,
                std::function<void(int, bool)> onOpacity,
                std::function<void(int, bool)> onFollowSpeed,
                std::function<void(bool)> onVis) {
        stateGetter_ = std::move(getter);
        onCommand_ = std::move(onCmd);
        onOpacityChanged_ = std::move(onOpacity);
        onFollowSpeedChanged_ = std::move(onFollowSpeed);
        onVisibility_ = std::move(onVis);

        statusItem_ = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
        if (!statusItem_) return;

        NSImage* icon = createTemplateCatIcon();
        statusItem_.button.image = icon;
        statusItem_.button.toolTip = @"CatCursor";

        delegate_ = [[CatTrayMenuDelegate alloc] init];
        delegate_.stateGetter = &stateGetter_;
        delegate_.onCommand = &onCommand_;
        delegate_.onOpacityChanged = &onOpacityChanged_;
        delegate_.onFollowSpeedChanged = &onFollowSpeedChanged_;
        delegate_.onMenuVisibility = &onVisibility_;

        menu_ = [[NSMenu alloc] initWithTitle:@"CatCursor"];
        menu_.autoenablesItems = NO;
        menu_.delegate = delegate_;
        statusItem_.menu = menu_;
    }

    void updateTooltip(const std::string& utf8Tip) {
        if (!statusItem_ || !statusItem_.button) return;
        NSString* s = [NSString stringWithUTF8String:utf8Tip.c_str()];
        if (s) statusItem_.button.toolTip = s;
    }

    void destroy() {
        if (statusItem_) {
            [[NSStatusBar systemStatusBar] removeStatusItem:statusItem_];
            statusItem_ = nil;
        }
        menu_ = nil;
        delegate_ = nil;
    }

private:
    // Crisp monochrome 18x18pt @2x Retina template cat-head silhouette rendered via Canvas2D.
    static NSImage* createTemplateCatIcon() {
        constexpr int S = 36; // 18pt * 2x
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGBitmapInfo bi = static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Little) |
                          static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst);
        CGContextRef ctx = CGBitmapContextCreate(nullptr, S, S, 8, S * 4, cs, bi);
        CGColorSpaceRelease(cs);
        if (!ctx) return nil;
        auto* px = static_cast<uint32_t*>(CGBitmapContextGetData(ctx));
        std::memset(px, 0, static_cast<size_t>(S) * S * 4);

        cat::Canvas2D c;
        c.resize(S, S, px);
        c.scale(2.0, 2.0); // draw in 18x18 logical pt

        // Cat silhouette (template uses alpha channel)
        c.setFillStyle(cat::RGBA{0, 0, 0, 255});
        // Left & right pointy ears
        c.beginPath();
        c.moveTo(3.2, 8.6);
        c.lineTo(2.4, 2.2);
        c.lineTo(7.4, 5.2);
        c.closePath();
        c.fill();

        c.beginPath();
        c.moveTo(14.8, 8.6);
        c.lineTo(15.6, 2.2);
        c.lineTo(10.6, 5.2);
        c.closePath();
        c.fill();

        // Chubby cat head ellipse
        c.beginPath();
        c.ellipse(9.0, 10.6, 6.7, 5.4, 0.0, 0.0, cat::TAU);
        c.fill();

        // Carve out cute eyes by clearing alpha on two tiny ovals (pure CPU cutout)
        auto clearOval = [&](double cx, double cy, double rx, double ry) {
            for (int y = 0; y < S; ++y) {
                double ly = (y + 0.5) * 0.5;
                for (int x = 0; x < S; ++x) {
                    double lx = (x + 0.5) * 0.5;
                    double d = ((lx - cx) * (lx - cx)) / (rx * rx) + ((ly - cy) * (ly - cy)) / (ry * ry);
                    if (d < 1.0) {
                        double edge = std::clamp((d - 0.55) / 0.45, 0.0, 1.0);
                        uint32_t p = px[y * S + x];
                        uint32_t a = static_cast<uint32_t>(((p >> 24) & 0xFFu) * edge);
                        px[y * S + x] = (a << 24);
                    }
                }
            }
        };
        clearOval(6.4, 10.4, 1.25, 1.45);
        clearOval(11.6, 10.4, 1.25, 1.45);

        CGImageRef cgImg = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        if (!cgImg) return nil;

        NSImage* img = [[NSImage alloc] initWithCGImage:cgImg size:NSMakeSize(18.0, 18.0)];
        CGImageRelease(cgImg);
        [img setTemplate:YES];
        return img;
    }

    NSStatusItem* statusItem_ = nil;
    NSMenu* menu_ = nil;
    CatTrayMenuDelegate* delegate_ = nil;
    std::function<TrayMenuState()> stateGetter_;
    std::function<void(NSInteger)> onCommand_;
    std::function<void(int, bool)> onOpacityChanged_;
    std::function<void(int, bool)> onFollowSpeedChanged_;
    std::function<void(bool)> onVisibility_;
};

} // namespace catmac
