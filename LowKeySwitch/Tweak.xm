//
//  Tweak.xm
//  低调开关 — 注入层 1.8.0
//
//  ── 1.8.0 这一版解决什么 ──────────────────────────────────────────
//  1.7.x 的「开关不生效」有两个叠加原因：
//    (a) 主题层是作为一个 UIControl 子视图塞进 UISwitch 的，在
//        didMoveToWindow 时用 sw.bounds 创建。但 UISwitch 走 Auto Layout
//        时，那一刻 bounds 还是 0×0，主题层从 0 尺寸起步（0 宽再弹性也
//        是 0），结果不可见。
//    (b) Filter 多带了 Executables: MobileTimer，把注入范围收窄成了
//        「只有闹钟」，其它 App 根本没装 hook。
//
//  1.8.0 的做法完全照搬参考插件（DayNightSwitch / DiDiaoSwitch 同作者）：
//    · 不再把 UIControl 塞进 UISwitch，而是往 **UISwitch.layer 直接叠一层
//      CALayer overlay**（track + dayTrack + knob 三个 sublayer）。
//      不透明轨道天然盖住原生开关，不需要隐藏原生子视图，也就不会跟
//      UISwitch 自己的子视图布局打架。
//    · 新增 layoutSubviews hook：每次布局都用**当前** bounds 重设 overlay
//      几何。这是「尺寸永远正确、确实可见」的命脉。
//    · 重绘统一走 ScheduleSwitch（dispatch 到主队列 + pending 去重），
//      绝不在布局周期里同步画，保持 1.7.0 已验证的「不卡」。
//    · 外观指纹（开/关 + 方向 + 可用 + 主题）相同且几何一致时直接短路，
//      不在滚动 / 反复布局时做无用功。
//
//  主题内容仍是我们自己的三套（写轮眼 / 日月星辰 / 清晰条纹），纹理由
//  LKSThemeRenderer 出（每进程只画一次，缓存复用）。启动期依旧零 IPC、
//  零绘制：偏好只在「第一个 UISwitch 真正出现」时读一次。
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <notify.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <string.h>
#import <QuartzCore/QuartzCore.h>
#import <fcntl.h>
#import <unistd.h>
#import <stdarg.h>
#import <stdio.h>
#import <stdlib.h>
#import <sys/stat.h>
#include <dlfcn.h>
#import "LKSThemeRenderer.h"
#import "LKSPrefs.h"

#pragma mark - 诊断日志（1.9.1 改为纯 C 实现）
//
//  1.9.0 的日志函数在 constructor 里调用了
//  NSSearchPathForDirectoriesInDomains —— 那是 Foundation 的沙盒容器查询，
//  而 constructor 阶段沙盒容器还没建立，直接崩。表现就是「所有 App 秒退」，
//  连 dpkg 解包时 fork 出来的 rm 都一起崩。
//
//  现在只用 libc：mkdir / open / write / getenv，不碰 Foundation、不碰
//  autoreleasepool，在任何阶段调用都安全。
//  路径顺序：/var/mobile/Library/Logs（非沙盒进程）→ $HOME/Documents（沙盒内）。

/// 只有在主队列回调里才允许用 CoreFoundation 落盘（见 LKSLog 里的说明）。
static BOOL gLKSAllowPrefsSink = NO;

static void LKSLog(const char *fmt, ...) {
    char line[600];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(line, sizeof(line) - 2, fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    if (n > (int)sizeof(line) - 2) n = (int)sizeof(line) - 2;
    line[n++] = '\n';
    line[n] = '\0';

    mkdir("/var/mobile/Library/Logs", 0755);
    mkdir("/var/mobile/Documents", 0755);
    BOOL fileOK = NO;
    int fd = open("/var/mobile/Library/Logs/LowKeySwitch.log",
                  O_WRONLY | O_CREAT | O_APPEND, 0644);
    // 1.9.5：App 沙盒进程写不进 /var/mobile/Library/Logs，依次退到
    // /var/mobile/Documents（部分进程可用）和本进程容器内。
    if (fd < 0) {
        fd = open("/var/mobile/Documents/LowKeySwitch.log",
                  O_WRONLY | O_CREAT | O_APPEND, 0644);
    }
    if (fd >= 0) {
        ssize_t ignored = write(fd, line, (size_t)n);
        (void)ignored;
        close(fd);
        fileOK = YES;
    } else {
        const char *home = getenv("HOME");
        if (home && home[0]) {
            char path[512];
            int m = snprintf(path, sizeof(path), "%s/Documents/LowKeySwitch.log", home);
            if (m > 0 && m < (int)sizeof(path)) {
                fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
                if (fd >= 0) {
                    ssize_t ignored = write(fd, line, (size_t)n);
                    (void)ignored;
                    close(fd);
                    fileOK = YES;
                }
            }
        }
    }

    // 最后一条通道：写进偏好域 com.lowkeyswitch.probe，键名带进程名。
    // 这条通道和 App 读写自己的偏好走同一套 cfprefsd，Filza 可以直接
    // 打开 /var/mobile/Library/Preferences/com.lowkeyswitch.probe.plist 看。
    // 只在主队列里做，避免 constructor 阶段触碰容器查询（1.9.0 的崩溃点）。
    if (!fileOK && gLKSAllowPrefsSink) {
        static char sinkBuffer[8000];
        static size_t sinkLen = 0;
        if (sinkLen + (size_t)n + 1 < sizeof(sinkBuffer)) {
            memcpy(sinkBuffer + sinkLen, line, (size_t)n);
            sinkLen += (size_t)n;
            sinkBuffer[sinkLen] = '\0';
        }
        NSString *blob = [NSString stringWithUTF8String:sinkBuffer];
        NSString *key = [NSString stringWithFormat:@"log-%s", getprogname() ?: "unknown"];
        if (blob && key) {
            CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                     (__bridge CFPropertyListRef)blob,
                                     CFSTR("com.lowkeyswitch.probe"));
            CFPreferencesAppSynchronize(CFSTR("com.lowkeyswitch.probe"));
        }
    }
}

/// 本进程内只打印一次（避免任何可能的重复写盘）。
/// name 只是给每个调用点生成唯一的静态标志位，不会输出。
#define LKS_LOG_ONCE(name, ...) do {                        \
    static int _lks_logged_##name = 0;                      \
    if (_lks_logged_##name) break;                          \
    _lks_logged_##name = 1;                                 \
    LKSLog(__VA_ARGS__);                                    \
} while (0)

/// 本进程实际跑的是哪个切片。arm64e 进程如果被 dyld 跳过 arm64e 切片，
/// 根本不会执行到这里；所以只要这行能打出来，就说明切片选对了。
static const char *LKSArchName(void) {
#if defined(__arm64e__)
    return "arm64e";
#elif defined(__arm64__)
    return "arm64";
#else
    return "other";
#endif
}

#pragma mark - 关联键

static char kLKSOverlayKey;      // CALayer overlay
static char kLKSPendingKey;      // 重绘去重标记
static char kLKSAppearanceKey;   // 上次外观指纹
static char kLKSActionKey;       // 已挂 valueChanged target 的标记
static char kLKSTouchKey;        // 最近一次「用户真的拨了」的时间戳（2.4.1）
static char kLKSTouchOnKey;      // 那次拨动的目标状态（0/1）

#pragma mark - 1.9.7 进程内阶段上报（写进 notify 状态，诊断页可读）
//
//  沙盒 App 的日志文件写不进全局目录，诊断页也读不到别的进程容器，
//  所以把「本进程走到哪一步」编码成一个整数写进 notifyd 的 state。
//  notifyd 是系统服务、跨沙盒全局可读，设置面板能逐进程读出来。
//  阶段码：0=未开始 1=dylib加载(ctor) 2=hook已装 3=读到状态 4=已绘制
//  高位带上 enabled / theme，诊断页一次就能看出是哪个 App 卡在哪一步。

static void LKSReportStage(int stage, int enabled, NSInteger theme) {
    // name 里带进程名，诊断页按已知进程名逐个 get_state。
    static char diagName[256];
    static int diagToken = -1;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const char *prog = getprogname() ?: "unknown";
        snprintf(diagName, sizeof(diagName), "com.lowkeyswitch.diag.%s", prog);
        notify_register_check(diagName, &diagToken);
    });
    if (diagToken < 0) return;
    // 1.9.10：阶段只升不降。LKSEnsurePrefs() 在 reload 时会再次上报
    // stage=3，把已经达到的 stage=4（已绘制）覆盖掉，导致诊断页误报
    // 「读到状态但未绘制」。取历史最高阶段即可让诊断说真话。
    static int highStage = 0;
    if (stage < highStage) stage = highStage;
    if (stage > highStage) highStage = stage;
    // 低 8 位=阶段，bit8=enabled，bit9..=theme+1。
    uint64_t state = (uint64_t)(stage & 0xff) |
                     ((uint64_t)(enabled ? 1 : 0) << 8) |
                     (((uint64_t)(theme + 1) & 0xffffu) << 16);
    // 状态没变就不再发 IPC，避免滚动/复用时持续跨进程通信。
    static uint64_t lastState = ~0ull;
    if (state == lastState) return;
    lastState = state;
    notify_set_state(diagToken, state);
}

#pragma mark - 全局状态（只在主线程读写）

static BOOL     gLKSEnabled = NO;
static LKSTheme gLKSTheme  = LKSThemeNone;
static NSHashTable<UISwitch *> *gLKSVisible;
static BOOL     gLKSPrefsLoaded = NO;

#pragma mark - 进程门控（纯 libc 字符串比较，零 IPC / 零 Foundation）
//
//  1.9.0 起 Filter 与参考插件一致（全部加载 UIKit 的进程都会被注入），
//  「哪些进程保持原生」改由这里决定。之所以从 plist 挪到运行时，是因为
//  ExcludedBundles / ExcludedExecutables 不是 Substrate 的标准字段，
//  elleKit 遇到它们可能直接把整个 Filter 判为不匹配 —— 那样就一个进程
//  都不注入，表现就是「怎么装都没反应」。

static BOOL LKSCheckProcess(void) {
    const char *prog = getprogname();
    if (!prog || !prog[0]) return NO;

    static const char *const kBlocked[] = {
        // 桌面 / 锁屏 / 控制中心 / 通知中心：统一在 SpringBoard 进程里，
        // 这一条就是「这三个地方保持原生」的全部实现。
        "SpringBoard",
        "backboardd", "frontboardd",
        "ControlCenter", "CoverSheet", "NotificationCenter",
        "Spotlight", "Search", "SiriViewService", "assistantd",
        "WallpaperAgent", "PosterBoard", "PosterBoardUIService",
        // 纯系统守护进程，没有 UIKit UI，注入只会添乱。
        "cfprefsd", "notifyd", "configd", "assertiond", "UserEventAgent",
        "launchd", "runningboardd", "watchdogd", "logd",
        NULL
    };
    for (const char *const *p = kBlocked; *p; ++p) {
        if (strcmp(prog, *p) == 0) return NO;
    }
    return YES;
}

/// dyld 的 constructor 串行执行，静态缓存无需加锁。
static BOOL LKSAllowed(void) {
    static int cached = -1;
    if (cached < 0) cached = LKSCheckProcess() ? 1 : 0;
    return cached == 1;
}

#pragma mark - 偏好：参考式懒加载（一次读全部，之后缓存）

static void LKSEnsurePrefs(void) {
    if (gLKSPrefsLoaded) return;
    gLKSPrefsLoaded = YES;

    const char *source = "none";
    BOOL enabled = NO;
    NSInteger themeIndex = -1;

    // 1.9.4：先读 notify 状态。notifyd 的数据跨进程、跨沙盒，第三方 App
    // 也能读到 —— 这才是「App 里也生效」的关键。参考插件走的就是这条。
    BOOL publishedEnabled = NO;
    NSInteger publishedTheme = -1;
    if (LKSPrefsCopyPublishedState(&publishedEnabled, &publishedTheme)) {
        enabled = publishedEnabled;
        themeIndex = publishedTheme;
        source = "notify";
    } else {
        NSDictionary *snap = LKSPrefsCopySnapshot();
        id enabledValue = snap[@"enabled"];
        id themeValue   = snap[@"theme"];
        if (enabledValue || themeValue) source = "prefs";
        enabled = [enabledValue isKindOfClass:NSNumber.class] ? [enabledValue boolValue] : NO;
        themeIndex = [themeValue isKindOfClass:NSNumber.class] ? [themeValue integerValue] : -1;
    }

    gLKSEnabled = enabled;
    gLKSTheme = (themeIndex >= 0 && themeIndex < (NSInteger)LKSThemeCount)
                    ? (LKSTheme)themeIndex : LKSThemeNone;

    // 3 = 读到了状态（无论 enabled 与否），供诊断页判断。
    LKSReportStage(3, (int)enabled, (NSInteger)gLKSTheme);

    LKS_LOG_ONCE(prefs, "prefs prog=%s arch=%s src=%s enabled=%d theme=%ld",
                 getprogname(), LKSArchName(), source,
                 (int)gLKSEnabled, (long)gLKSTheme);
}

#pragma mark - overlay 装配

/// 纹理缺失时的纯色兜底（只用到 UIColor，不依赖任何自定义类）。
static UIColor *LKSFallbackTrackColor(LKSTheme theme) {
    switch (theme) {
        case LKSThemeCelestial:
            return [UIColor colorWithRed:0.11 green:0.12 blue:0.23 alpha:1.0];
        case LKSThemeStripes:
            return [UIColor colorWithRed:0.23 green:0.23 blue:0.24 alpha:1.0];
        case LKSThemeSharingan:
        default:
            // 2.1.0：写轮眼改成灰底，兜底色也跟着换，缺纹理时不会跳成黑块
            return [UIColor colorWithRed:0.54 green:0.54 blue:0.54 alpha:1.0];
    }
}

static UIColor *LKSFallbackOnColor(LKSTheme theme) {
    switch (theme) {
        case LKSThemeCelestial:
            return [UIColor colorWithRed:0.23 green:0.29 blue:0.54 alpha:1.0];
        case LKSThemeStripes:
            return [UIColor colorWithRed:0.04 green:0.52 blue:1.00 alpha:1.0];
        case LKSThemeSharingan:
        default:
            return [UIColor colorWithRed:0.45 green:0.57 blue:0.66 alpha:1.0];
    }
}

/// 建 overlay 骨架：track（关闭态）/ day（开启态，靠 alpha 淡入）/ knob。
/// 三个 sublayer 位置固定，后续只改 contents / frame / opacity。
static CALayer *LKSCreateOverlay(void) {
    CALayer *overlay = [CALayer layer];
    // 这里刻意不设 masksToBounds：轨道纹理本身就是按胶囊圆角裁好的，
    // 再给 overlay 加一层圆角裁切，会把滑块的左右两端各啃掉一块，
    // 看起来像「白色圆点被压扁」。圆角交给纹理，层不裁。
    overlay.masksToBounds = NO;
    overlay.actions = @{ @"contents": NSNull.null, @"bounds": NSNull.null,
                         @"position": NSNull.null, @"opacity": NSNull.null,
                         @"contentsScale": NSNull.null };

    CALayer *track = [CALayer layer];
    track.contentsGravity = kCAGravityResize;
    track.actions = @{ @"contents": NSNull.null, @"bounds": NSNull.null,
                       @"position": NSNull.null, @"opacity": NSNull.null };
    [overlay addSublayer:track];

    CALayer *day = [CALayer layer];
    day.contentsGravity = kCAGravityResize;
    day.opacity = 0.0f;
    day.actions = @{ @"contents": NSNull.null, @"bounds": NSNull.null,
                     @"position": NSNull.null, @"opacity": NSNull.null };
    [overlay addSublayer:day];

    CALayer *knob = [CALayer layer];
    knob.contentsGravity = kCAGravityResize;
    knob.actions = @{ @"contents": NSNull.null, @"bounds": NSNull.null,
                      @"position": NSNull.null, @"opacity": NSNull.null };
    [overlay addSublayer:knob];

    return overlay;
}

static NSTimeInterval LKSSinceTouch(UISwitch *sw);

static void LKSDrawSwitch(UISwitch *sw) {
    if (!NSThread.isMainThread) return;

    // 设置页自己的总开关（LKS 自绘 cell 里那颗）保持系统原生外观：
    // 它就是用来控制插件的，若也被主题化，关闭的瞬间会立刻退回原生，
    // 看着像闪了一下；而且「用写轮眼开关控制写轮眼」也没有必要。
    if (sw.tag == 0x4C4B53) {
        CALayer *stale = objc_getAssociatedObject(sw, &kLKSOverlayKey);
        if (stale) {
            [stale removeFromSuperlayer];
            objc_setAssociatedObject(sw, &kLKSOverlayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(sw, &kLKSAppearanceKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }

    // 懒加载：到这一步才说明本进程真的出现了一个开关。只读一次、缓存。
    // （1.8.0 初稿漏了这一步，导致首启永远读不到偏好、gLKSEnabled 恒为 NO。）
    LKSEnsurePrefs();

    CGRect bounds = sw.bounds;
    CALayer *overlay = objc_getAssociatedObject(sw, &kLKSOverlayKey);

    BOOL active = gLKSEnabled;
    BOOL geometryOK = !CGRectIsEmpty(bounds) &&
                      bounds.size.height >= 8.0 &&
                      bounds.size.width >= bounds.size.height * 1.2;
    // 1.8.0 这里要求 sw.window 非空，但开关常常先 layout、后上屏，
    // 那一帧就被判为「不在窗口上」直接放弃，之后若没有新的布局事件
    // 就再也不会重画 —— 表现就是「永远原生」。
    // 1.9.0 放宽为「有 superview 即可」，上屏后自然可见。
    // 1.9.9 修正：改回「必须真正在 window 上」。didMoveToWindow 会在
    // 上屏那一刻再触发一次 schedule，所以不会漏画；而先前的 superview
    // 判据会让 offscreen/复用中的开关反复绘制，是卡顿与闹钟闪退的主因。
    BOOL onScreen = (sw.window != nil);

    if (!active || sw.hidden || !geometryOK || !onScreen) {
        if (!active)  LKS_LOG_ONCE(skip_off,   "skip prog=%s reason=disabled", getprogname());
        if (sw.hidden) LKS_LOG_ONCE(skip_hid,  "skip prog=%s reason=hidden", getprogname());
        if (!geometryOK) LKS_LOG_ONCE(skip_geo, "skip prog=%s reason=geometry %.0fx%.0f",
                                      getprogname(), bounds.size.width, bounds.size.height);
        if (!onScreen) LKS_LOG_ONCE(skip_sup, "skip prog=%s reason=offscreen", getprogname());
        if (overlay) {
            [overlay removeFromSuperlayer];
            objc_setAssociatedObject(sw, &kLKSOverlayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(sw, &kLKSAppearanceKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }

    LKSTheme theme = (gLKSTheme >= 0 && gLKSTheme < LKSThemeCount) ? gLKSTheme
                                                                  : LKSThemeSharingan;
    BOOL on  = sw.isOn;
    BOOL rtl = (sw.effectiveUserInterfaceLayoutDirection ==
                UIUserInterfaceLayoutDirectionRightToLeft);
    BOOL enabled = sw.enabled;

    NSUInteger appearance = (on ? 1u : 0u) |
                            (rtl ? 2u : 0u) |
                            (enabled ? 0u : 4u) |
                            (((NSUInteger)theme) << 3);

    UIScreen *screen = sw.window.screen ?: [UIScreen mainScreen];
    CGFloat scale = MAX(screen.scale, 2.0);
    // 1.9.9：overlay 必须仍在层树上、且恰好 3 个子层（track/day/knob）才算有效。
    // 闹钟编辑页高频复用开关时，曾出现关联对象仍在但子层树被改动的竞态，
    // 旧代码 overlay.sublayers[1] 越界直接 SIGSEGV。结构不符一律视为未挂载，
    // 后面会走重建路径，绝不越界。
    BOOL overlayValid = (overlay != nil && overlay.sublayers.count == 3);
    BOOL attached = overlayValid && (overlay.superlayer == sw.layer);
    BOOL sameGeometry = attached &&
                        CGRectEqualToRect(overlay.frame, bounds) &&
                        overlay.contentsScale == scale;
    NSNumber *prev = objc_getAssociatedObject(sw, &kLKSAppearanceKey);

    if (sameGeometry && prev && prev.unsignedIntegerValue == appearance) {
        return;   // 什么都没变，短路
    }

    UIImage *offTrack = [LKSThemeRenderer trackImageForTheme:theme on:NO  rtl:rtl];
    UIImage *onTrack  = [LKSThemeRenderer trackImageForTheme:theme on:YES rtl:rtl];
    UIImage *knobImg  = [LKSThemeRenderer knobImageForTheme:theme on:on];
    // 兜底：如果纹理没出来（例如渲染器类因链接问题没注册成功），
    // 绝不能静默返回让开关保持原生 —— 用纯色胶囊顶上，至少「生效」，
    // 并且日志里能明确看到 no-texture，方便定位。
    BOOL haveTexture = (offTrack.CGImage && onTrack.CGImage && knobImg.CGImage);
    if (!haveTexture) {
        LKS_LOG_ONCE(no_tex, "notexture prog=%s theme=%ld", getprogname(), (long)theme);
    }

    // 1.9.9：动画条件对齐参考 PermitsMotion —— 必须前台可见、未 reduce-motion。
    // 旧版只要 attached 且有 prev 就跑 CA 动画；在后台/离屏/切换瞬间跑动画
    // 会让 CA 在已脱离层树的层上提交事务，偶发崩溃与掉帧。
    BOOL motionOK = (sw.window != nil) && !sw.hidden && sw.enabled &&
                    !UIAccessibilityIsReduceMotionEnabled();
    // 2.4.1：动画只认「用户手指拨动」这条路 —— 时间戳与目标状态都由
    // valueChanged 写。程序化 setOn:（cell 复用、列表刷新）一个都不会动。
    NSNumber *touchOn = objc_getAssociatedObject(sw, &kLKSTouchOnKey);
    BOOL recentlyTouched = (LKSSinceTouch(sw) < 0.6) &&
                           touchOn != nil && touchOn.boolValue == on;
    BOOL animate = attached && prev && motionOK && recentlyTouched &&
                   (((prev.unsignedIntegerValue ^ appearance) & 1u) != 0);

    CGFloat w = bounds.size.width;
    CGFloat h = bounds.size.height;
    // 滑块直径取高度的 0.82（原生 UISwitch 约 0.77）。1.8.0 取 0.94，
    // 半径几乎等于半个高度，贴边太近，配合圆角裁切就会被啃掉。
    CGFloat side = h * 0.82;
    CGFloat endX = (on != rtl) ? (w - h / 2.0) : (h / 2.0);
    CGFloat startX = (on != rtl) ? (h / 2.0) : (w - h / 2.0);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    // 1.9.9：overlay 失效（子层结构被破坏 / 已脱离层树）时先彻底清理再重建。
    // 宁可重画一次，也绝不带着损坏的层树继续走下标访问。
    if (overlay && !overlayValid) {
        [overlay removeFromSuperlayer];
        objc_setAssociatedObject(sw, &kLKSOverlayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(sw, &kLKSAppearanceKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        overlay = nil;
        attached = NO;
        sameGeometry = NO;
    }
    if (!overlay) {
        overlay = LKSCreateOverlay();
        objc_setAssociatedObject(sw, &kLKSOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    overlay.frame = bounds;
    overlay.cornerRadius = 0;
    overlay.contentsScale = scale;

    // 1.9.9：最终保险 —— 用安全取层代替裸下标。即使前面任何路径漏判，
    // 这里也不会越界；拿不到三层就直接返回（等下一次布局再试）。
    NSArray<CALayer *> *subs = overlay.sublayers;
    if (subs.count != 3) return;
    CALayer *track = subs[0];
    CALayer *day   = subs[1];
    CALayer *knob  = subs[2];

    track.frame = CGRectMake(0, 0, w, h);
    track.contentsScale = scale;
    if (haveTexture) {
        track.backgroundColor = nil;
        if (track.contents != (__bridge id)offTrack.CGImage)
            track.contents = (__bridge id)offTrack.CGImage;
    } else {
        track.contents = nil;
        track.backgroundColor = LKSFallbackTrackColor(theme).CGColor;
        track.cornerRadius = h / 2.0;
    }

    day.frame = CGRectMake(0, 0, w, h);
    day.contentsScale = scale;
    if (haveTexture) {
        day.backgroundColor = nil;
        if (day.contents != (__bridge id)onTrack.CGImage)
            day.contents = (__bridge id)onTrack.CGImage;
    } else {
        day.contents = nil;
        day.backgroundColor = LKSFallbackOnColor(theme).CGColor;
        day.cornerRadius = h / 2.0;
    }
    day.opacity = on ? 1.0f : 0.0f;

    knob.bounds = CGRectMake(0, 0, side, side);
    knob.contentsScale = scale;
    if (haveTexture) {
        knob.backgroundColor = nil;
        if (knob.contents != (__bridge id)knobImg.CGImage)
            knob.contents = (__bridge id)knobImg.CGImage;
    } else {
        knob.contents = nil;
        knob.backgroundColor = UIColor.whiteColor.CGColor;
    }
    knob.cornerRadius = haveTexture ? 0 : side / 2.0;
    knob.opacity = enabled ? 1.0f : 0.72f;
    if (!animate) {
        knob.position = CGPointMake(endX, h / 2.0);
        // 2.4.0：不是动画帧就把滑块 / 日间层的过渡动画摘干净，
        // 免得复用到别的行时把上一次的动画再放一遍。
        [knob removeAnimationForKey:@"lksSlide"];
        [day removeAnimationForKey:@"lksFade"];
    }
    overlay.opacity = enabled ? 1.0f : 0.85f;
    // iOS 16 的 UISwitch 会在自己的 layer 里放内部视图层，个别界面
    // （时钟的闹钟编辑页就是）会把这些层插到最上面。zPosition 是同层
    // 渲染排序键，给一个足够大的值即可稳定压住原生内容，不用反复改层树。
    overlay.zPosition = 10000.0;

    if (!attached) [sw.layer addSublayer:overlay];
    [CATransaction commit];

    LKS_LOG_ONCE(draw, "draw prog=%s bounds=%.0fx%.0f theme=%ld on=%d scale=%.1f",
                 getprogname(), w, h, (long)theme, (int)on, scale);

    if (animate) {
        // 2.4.1：标记只消费一次 —— 同一帧里若因布局再排一次绘制，
        // 不会再把这个开关重播一遍。
        objc_setAssociatedObject(sw, &kLKSTouchOnKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // 滑块滑动 + 开启态淡入，延续参考的手感；动画结束自动移除。
        CABasicAnimation *slide = [CABasicAnimation animationWithKeyPath:@"position.x"];
        slide.fromValue = @(startX);
        slide.toValue   = @(endX);
        slide.duration  = 0.24;
        slide.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        slide.removedOnCompletion = YES;
        knob.position = CGPointMake(endX, h / 2.0);
        [knob addAnimation:slide forKey:@"lksSlide"];

        // 2.4.0：三套主题都有拨动动效 ——
        //   写轮眼：整盘转满一圈；日月星辰：自转半圈 + 缩放脉冲；
        //   清晰条纹：转四分之一圈 + 缩放脉冲。全部交给 CA 渲染服务器。
        [LKSThemeRenderer playKickEffectOnLayer:knob theme:theme turningOn:on];

        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @(on ? 0.0 : 1.0);
        fade.toValue   = @(on ? 1.0 : 0.0);
        fade.duration  = 0.24;
        fade.removedOnCompletion = YES;
        [day addAnimation:fade forKey:@"lksFade"];
    }

    // 2.2.0：写轮眼滑块常驻慢转（8 秒一圈）。
    // 只在真正上屏、且未被「减弱动态效果」抑制时挂；离屏、关闭开关、
    // 或换成别的主题时立刻摘掉，后台进程里不会有任何动画在跑。
    // 动画由 CA 渲染服务器执行，不产生每帧回调，也不占用 CPU。
    // 2.4.0：不再常驻慢转 —— 只在拨动的那一刻转（开：正向一圈；关：反向一圈），
    // 其余时间盘面完全静止。旧版一直转，列表里十几个开关同时在动，既分心也费电。
    [LKSThemeRenderer stopIdleSpinOnLayer:knob];

    objc_setAssociatedObject(sw, &kLKSAppearanceKey, @(appearance),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    // 4 = 成功绘制了一个主题开关（本进程确实生效了）。
    LKSReportStage(4, (int)gLKSEnabled, (long)theme);
}

#pragma mark - 主队列调度（照搬参考 ScheduleSwitch / DrawPendingSwitch）

static void LKSDrawPending(void *context) {
    UISwitch *sw = (__bridge_transfer UISwitch *)context;
    objc_setAssociatedObject(sw, &kLKSPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // 与参考 DrawPendingSwitch 对齐：执行时再确认一次 window，避免排队期间已离屏。
    if (sw.window) {
        if (gLKSVisible) [gLKSVisible addObject:sw];
        LKSDrawSwitch(sw);
    }
}

// 2.4.2：程序化改值时，同步把已经挂好的 overlay 切到新状态。
// 之前只 dispatch 到下一轮 runloop 重绘，中间会有一帧仍显示旧纹理 ——
// 闹钟列表刷新时看起来就是「拨上面那个，下面这个也跟着闪一下 / 滑一下」。
// 这里只改 opacity / position / knob 纹理三样，全部在 disableActions 里，
// 瞬时完成、不产生动画，也不需要重新布局。
static void LKSApplyVisualStateInline(UISwitch *sw, BOOL on) {
    if (!NSThread.isMainThread) return;
    CALayer *overlay = objc_getAssociatedObject(sw, &kLKSOverlayKey);
    if (!overlay || overlay.sublayers.count != 3 || overlay.superlayer != sw.layer) return;
    CGRect b = sw.bounds;
    if (CGRectIsEmpty(b)) return;

    LKSTheme theme = (gLKSTheme >= 0 && gLKSTheme < LKSThemeCount) ? gLKSTheme
                                                                  : LKSThemeSharingan;
    BOOL rtl = (sw.effectiveUserInterfaceLayoutDirection ==
                UIUserInterfaceLayoutDirectionRightToLeft);
    CGFloat w = b.size.width, h = b.size.height;
    CGFloat endX = (on != rtl) ? (w - h / 2.0) : (h / 2.0);

    CALayer *day  = overlay.sublayers[1];
    CALayer *knob = overlay.sublayers[2];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    day.opacity = on ? 1.0f : 0.0f;
    knob.position = CGPointMake(endX, h / 2.0);
    UIImage *ki = [LKSThemeRenderer knobImageForTheme:theme on:on];
    if (ki.CGImage) knob.contents = (__bridge id)ki.CGImage;
    [CATransaction commit];
}

static void LKSScheduleSwitch(UISwitch *sw) {
    if (!NSThread.isMainThread) return;
    // 1.9.9：与参考插件 ScheduleSwitch 对齐 —— 必须真正上屏（window 非空）
    // 才排绘制任务。旧版只判 superview，而列表滚动 / cell 复用 / 预布局阶段
    // 会有大量「有 superview 但不在任何 window 上」的开关被反复绘制，
    // 任务在主队列堆积，表现为卡顿，极端情况（闹钟编辑页大量复用）直接闪退。
    if (!sw.window) return;
    if (objc_getAssociatedObject(sw, &kLKSPendingKey)) return;
    objc_setAssociatedObject(sw, &kLKSPendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_async_f(dispatch_get_main_queue(), (__bridge_retained void *)sw, LKSDrawPending);
}

#pragma mark - valueChanged target（照搬参考：用户在开关上点一下也会触发重绘）

// 2.4.0：只有「值真的变了」的那一刻才允许播过渡动画。
// 之前是靠「上次外观指纹」判断，一旦某个开关的 isOn 被 App 绕过 setOn: 直接改掉，
// 指纹就会长期对不上，之后每次列表重排都会把它再「假动画」一遍 ——
// 表现就是拨第一个闹钟，下面几个跟着一起亮一下。这里记一个时间戳，
// 0.8 秒内才算有效，从源头上杜绝串台。
static void LKSMarkTouched(UISwitch *sw, BOOL on) {
    objc_setAssociatedObject(sw, &kLKSTouchKey, @(CFAbsoluteTimeGetCurrent()),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(sw, &kLKSTouchOnKey, @(on),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static NSTimeInterval LKSSinceTouch(UISwitch *sw) {
    NSNumber *stamp = objc_getAssociatedObject(sw, &kLKSTouchKey);
    if (!stamp) return 1.0e9;
    return CFAbsoluteTimeGetCurrent() - stamp.doubleValue;
}

// 2.4.1：一道兜底。人不可能在 80 毫秒内拨动两个不同的开关，所以只要
// 短时间内有第二个开关也发来 valueChanged，那一定是 App 在批量同步状态
//（闹钟列表刷新就是这么干的：拨一个，把所有行的开关重新过一遍）。
// 这种情况下把两边的动画标记一起撤掉 —— 宁可不播，也不要串台。
static __weak UISwitch *gLKSLastTouchSw;
static CFAbsoluteTime gLKSLastTouchAt;

static void LKSActionValueChanged(UISwitch *sw, __unused SEL selector, __unused id sender) {
    // 只有走到这里才算「用户真的拨了」。UISwitch 的 target-action 只在手指
    // 操作后发 UIControlEventValueChanged，App 调 setOn: 不会经过这里。
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    UISwitch *last = gLKSLastTouchSw;
    if (last && last != sw && (now - gLKSLastTouchAt) < 0.08) {
        objc_setAssociatedObject(sw,   &kLKSTouchOnKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(last, &kLKSTouchOnKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        gLKSLastTouchSw = nil;
    } else {
        gLKSLastTouchSw = sw;
        gLKSLastTouchAt = now;
        LKSMarkTouched(sw, sw.isOn);
    }
    LKSScheduleSwitch(sw);
}

static void LKSEnsureActionTarget(UISwitch *sw, SEL action) {
    if (!action) return;
    // 2.4.1：有些列表控制器会 removeTarget:action:forControlEvents:AllEvents
    // 把我们的 target 一起清掉，之后就再也收不到「用户真的拨了」的信号。
    // 这里每次都确认一次：已经被摘掉就重新挂（挂重复也只是多调一次，无害）。
    NSArray<NSString *> *acts = [sw actionsForTarget:sw
                                     forControlEvent:UIControlEventValueChanged];
    BOOL present = [acts containsObject:NSStringFromSelector(action)];
    if (present) {
        objc_setAssociatedObject(sw, &kLKSActionKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    objc_setAssociatedObject(sw, &kLKSActionKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [sw addTarget:sw action:action forControlEvents:UIControlEventValueChanged];
}

#pragma mark - Hook 回调

static void (*gOrigLayoutSubviews)(UISwitch *, SEL);
static void (*gOrigDidMoveToWindow)(UISwitch *, SEL);
static void (*gOrigSetOn)(UISwitch *, SEL, BOOL);
static void (*gOrigSetOnAnimated)(UISwitch *, SEL, BOOL, BOOL);
static void (*gOrigSetEnabled)(UISwitch *, SEL, BOOL);
static void (*gOrigSetHidden)(UISwitch *, SEL, BOOL);

static SEL gLKSValueChangedSelector;

static void LKSLayoutSubviews(UISwitch *sw, SEL selector) {
    if (gOrigLayoutSubviews) gOrigLayoutSubviews(sw, selector);
    // 1.9.9：与参考 Layout 对齐 —— 只处理真正在 window 上的开关。
    // superview 判据会让 offscreen/复用中的开关也进绘制队列，是卡顿主因。
    if (!NSThread.isMainThread || !sw.window) return;
    // 每次布局都校正一次：这是主题层尺寸永远正确、确实可见的命脉。
    LKSEnsureActionTarget(sw, gLKSValueChangedSelector);
    LKSScheduleSwitch(sw);
}

static void LKSDidMoveToWindow(UISwitch *sw, SEL selector) {
    if (gOrigDidMoveToWindow) gOrigDidMoveToWindow(sw, selector);
    if (!NSThread.isMainThread) return;

    if (sw.window) {
        LKSEnsureActionTarget(sw, gLKSValueChangedSelector);
        LKSScheduleSwitch(sw);
    } else {
        if (gLKSVisible) [gLKSVisible removeObject:sw];
        CALayer *overlay = objc_getAssociatedObject(sw, &kLKSOverlayKey);
        if (overlay) {
            [overlay removeFromSuperlayer];
            objc_setAssociatedObject(sw, &kLKSOverlayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(sw, &kLKSAppearanceKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
}

static void LKSSetOn(UISwitch *sw, SEL selector, BOOL on) {
    BOOL changed = NSThread.isMainThread && sw.window && (sw.isOn != on);
    if (gOrigSetOn) gOrigSetOn(sw, selector, on);
    // 2.4.1：这里绝不打「用户拨动」标记。UITableView 复用 cell 时，
    // App 会拿一个状态还停在旧值的开关重新 setOn:（值确实变了），
    // 2.4.0 把它当成用户操作，于是「拨第一个、第二个跟着动」。
    // 重绘照旧（纹理要对），但动画只认 valueChanged 这条路。
    if (changed) { LKSApplyVisualStateInline(sw, on); LKSScheduleSwitch(sw); }
}

static void LKSSetOnAnimated(UISwitch *sw, SEL selector, BOOL on, BOOL animated) {
    BOOL changed = NSThread.isMainThread && sw.window && (sw.isOn != on);
    if (gOrigSetOnAnimated) gOrigSetOnAnimated(sw, selector, on, animated);
    // 2.4.1：同上，程序化改值只重绘、不动画。
    // 2.4.2：同步切一次，避免「旧纹理 + 新值」的那一帧被看见。
    if (changed) { LKSApplyVisualStateInline(sw, on); LKSScheduleSwitch(sw); }
}

static void LKSSetEnabled(UISwitch *sw, SEL selector, BOOL enabled) {
    BOOL changed = NSThread.isMainThread && (sw.enabled != enabled);
    if (gOrigSetEnabled) gOrigSetEnabled(sw, selector, enabled);
    // 1.9.9：只在 enabled 真变化时才排重绘。列表滚动时 setEnabled 会被
    // 高频重复调用（值不变），旧版每次都 dispatch，任务在主队列堆积成卡顿。
    if (changed) LKSScheduleSwitch(sw);
}

static void LKSSetHidden(UISwitch *sw, SEL selector, BOOL hidden) {
    BOOL changed = NSThread.isMainThread && (sw.hidden != hidden);
    if (gOrigSetHidden) gOrigSetHidden(sw, selector, hidden);
    if (changed) LKSScheduleSwitch(sw);
}

#pragma mark - Darwin 通知（照搬参考 constructor #1 的单条通知）

static void LKSReloadOnMain(__unused void *context) {
    // 本进程缓存的是上一次读到的整份 domain，设置页在别的进程写盘，
    // 所以收到广播必须先丢缓存，再重读才能拿到新主题。
    LKSPrefsInvalidateCache();
    gLKSPrefsLoaded = NO;
    LKSEnsurePrefs();
    LKSLog("reload prog=%s enabled=%d theme=%ld switches=%lu",
           getprogname(), (int)gLKSEnabled, (long)gLKSTheme,
           (unsigned long)gLKSVisible.count);
    for (UISwitch *sw in gLKSVisible.allObjects) LKSScheduleSwitch(sw);
}

static void LKSPrefsChanged(__unused CFNotificationCenterRef center,
                            __unused void *observer,
                            __unused CFNotificationName name,
                            __unused const void *object,
                            __unused CFDictionaryRef userInfo) {
    dispatch_async_f(dispatch_get_main_queue(), NULL, LKSReloadOnMain);
}

static void LKSRegisterDarwinNotify(void) {
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    NULL, LKSPrefsChanged,
                                    (__bridge CFStringRef)LKSPrefsNotifyName,
                                    NULL, CFNotificationSuspensionBehaviorCoalesce);
}

#pragma mark - 安装（照搬参考：异步到主队列再装 hook）
//
//  关键：dylib 被 substrate 注入时 UIKit 通常还没加载完，此刻
//  objc_getClass("UISwitch") 会返回 nil。1.6.0~1.7.x 用同步 constructor
//  直接装 hook，正是因此一个都没装上（=「开关完全不生效」的主因）。
//  参考插件的 constructor 是 dispatch_async_f(main_q, InstallSwitch)，
//  等主队列跑起来、UIKit 就绪后再装，这里照搬。

static void LKSSetIMP(Class cls, SEL selector, IMP replacement, IMP *original) {
    Method m = class_getInstanceMethod(cls, selector);
    if (!m) return;
    // 照搬参考 Replace 的顺序：先取 IMP（可能是从父类继承来的），
    // 再 class_addMethod。add 成功说明类自身没有该实现，original 指向
    // 继承来的父类实现，hook 里照常转发；add 失败才改类自己的实现。
    // 关键：绝不直接 method_setImplementation 一个「继承来的」Method，
    // 否则会误改父类（如 UIView 的 layoutSubviews）→ 全局灾难。
    IMP inherited = method_getImplementation(m);
    if (class_addMethod(cls, selector, replacement, method_getTypeEncoding(m))) {
        if (original) *original = inherited;
        return;
    }
    Method own = class_getInstanceMethod(cls, selector);
    if (original) *original = method_getImplementation(own);
    method_setImplementation(own, replacement);
}

static void LKSInstallHooks(__unused void *context) {
    gLKSAllowPrefsSink = YES;
    Dl_info info = {0};
    const char *image = (dladdr((void *)&LKSInstallHooks, &info) && info.dli_fname)
                            ? info.dli_fname : "?";
    LKS_LOG_ONCE(ctor, "ctor prog=%s arch=%s image=%s", getprogname(), LKSArchName(), image);
    Class cls = objc_getClass("UISwitch");
    LKS_LOG_ONCE(install, "install prog=%s UISwitch=%p", getprogname(), (__bridge void *)cls);

    if (!gLKSVisible) gLKSVisible = [NSHashTable weakObjectsHashTable];

    // 通知注册不依赖 UISwitch 是否存在，先做。这样即使类还没就绪，
    // 设置页改主题时本进程也能收到广播。
    LKSRegisterDarwinNotify();

    if (!cls) return;

    // 参考的核心：hook layoutSubviews，持续校正几何。
    LKSSetIMP(cls, sel_registerName("layoutSubviews"),
              (IMP)LKSLayoutSubviews, (IMP *)&gOrigLayoutSubviews);

    SEL valueChanged = sel_registerName("lks_valueChanged:");
    if (class_addMethod(cls, valueChanged, (IMP)LKSActionValueChanged, "v@:@")) {
        gLKSValueChangedSelector = valueChanged;
    }

    LKSSetIMP(cls, sel_registerName("didMoveToWindow"),
              (IMP)LKSDidMoveToWindow, (IMP *)&gOrigDidMoveToWindow);
    LKSSetIMP(cls, sel_registerName("setOn:"),
              (IMP)LKSSetOn, (IMP *)&gOrigSetOn);
    LKSSetIMP(cls, sel_registerName("setOn:animated:"),
              (IMP)LKSSetOnAnimated, (IMP *)&gOrigSetOnAnimated);
    LKSSetIMP(cls, sel_registerName("setEnabled:"),
              (IMP)LKSSetEnabled, (IMP *)&gOrigSetEnabled);
    LKSSetIMP(cls, sel_registerName("setHidden:"),
              (IMP)LKSSetHidden, (IMP *)&gOrigSetHidden);

    // 注意：不 hook 私有的 setOn:animated:notifyingVisualElement:。
    // 那个方法最后一个参数签名不确定（可能是对象也可能不是），用 BOOL
    // 声明会破坏调用约定，属于「为了多刷一次而冒险搞崩 App」，不值得。
    // setOn: / setOn:animated: / valueChanged / layoutSubviews 四路已经
    // 覆盖了所有会改变开关外观的时机。

    // 2 = hook 全部装完（含 valueChanged target）。
    LKSReportStage(2, 0, -1);

    LKS_LOG_ONCE(hooked,
                 "hooked prog=%s layout=%p didMove=%p setOn=%p onAnim=%p valueChanged=%s",
                 getprogname(),
                 (void *)gOrigLayoutSubviews,
                 (void *)gOrigDidMoveToWindow,
                 (void *)gOrigSetOn,
                 (void *)gOrigSetOnAnimated,
                 gLKSValueChangedSelector ? "yes" : "no");
}

#pragma mark - SpringBoard：只发布状态，不装 hook
//
//  SpringBoard 是最早启动、又有权限读全局偏好的进程。开机后由它把
//  enabled / theme 写进 notifyd 的 state，第三方 App 即使在「设置一次
//  都没打开过」的情况下也能拿到正确值 —— 否则重启后 notify 状态是空的，
//  沙盒 App 又读不到偏好文件，就会退回原生外观。
//  这里刻意不装任何 UISwitch hook：桌面、锁屏、控制中心照旧原生。

static void LKSBootstrapState(__unused void *context) {
    gLKSAllowPrefsSink = YES;
    NSDictionary *snap = LKSPrefsCopySnapshot();
    id enabledValue = snap[@"enabled"];
    id themeValue   = snap[@"theme"];
    if (!enabledValue && !themeValue) {
        LKS_LOG_ONCE(boot_none, "boot prog=%s arch=%s src=none keep-state", getprogname(), LKSArchName());
        return;
    }
    BOOL enabled = [enabledValue isKindOfClass:NSNumber.class] ? [enabledValue boolValue] : NO;
    NSInteger theme = [themeValue isKindOfClass:NSNumber.class] ? [themeValue integerValue] : -1;
    LKSPrefsPublishState(enabled, theme);
    LKS_LOG_ONCE(boot, "boot prog=%s arch=%s published enabled=%d theme=%ld",
                 getprogname(), LKSArchName(), (int)enabled, (long)theme);
}

#pragma mark - 入口：1 个 constructor，只做门控 + 派发

/// constructor 里只允许做两件绝对安全的事：getprogname 字符串比较、
/// dispatch 到主队列。所有 UIKit / CoreFoundation / 文件操作都放在
/// 主队列回调里执行 —— 那时进程环境完全就绪，不会像 1.9.0 那样
/// 在 constructor 里访问沙盒容器而把所有 App 拖崩。
__attribute__((constructor))
static void LKSInit(void) {
    const char *prog = getprogname();
    if (!prog || !prog[0]) return;

    // 1.9.5：每个进程加载时留一行「我进来了」，这是判断 dylib 到底有没有
    // 被 dyld 加载的唯一硬证据。只 open/write 一次，不碰 ObjC / CF。
    LKSLog("load prog=%s arch=%s uid=%d", prog, LKSArchName(), (int)getuid());

    // 1.9.7：constructor 阶段就上报 stage=1，证明 dylib 真的被 dyld 加载了
    // （notify_register_check 是纯 C，constructor 里调用安全）。
    LKSReportStage(1, 0, -1);

    // SpringBoard 单独走「只发布状态」的分支，装在它身上的 hook 一律不装。
    if (strcmp(prog, "SpringBoard") == 0) {
        dispatch_async_f(dispatch_get_main_queue(), NULL, LKSBootstrapState);
        return;
    }

    if (!LKSAllowed()) return;
    dispatch_async_f(dispatch_get_main_queue(), NULL, LKSInstallHooks);
}
