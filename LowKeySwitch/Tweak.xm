//
//  Tweak.xm
//  低调开关 — 注入层 2.5.0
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
//  1.8.0 的做法：
//    · 不再把 UIControl 塞进 UISwitch，而是往 **UISwitch.layer 直接叠一层
//      CALayer overlay**（backing + track + day + orbit + knob 五个 sublayer）。
//      不透明轨道天然盖住原生开关，不需要隐藏原生子视图，也就不会跟
//      UISwitch 自己的子视图布局打架。
//    · 新增 layoutSubviews hook：每次布局都用**当前** bounds 重设 overlay
//      几何。这是「尺寸永远正确、确实可见」的命脉。
//    · 重绘统一走 LKSScheduleSwitch（dispatch 到主队列 + pending 去重），
//      绝不在布局周期里同步画，保持 1.7.0 已验证的「不卡」。
//    · 外观指纹（开/关 + 方向 + 可用 + 主题）相同且几何一致时直接短路，
//      不在滚动 / 反复布局时做无用功。
//
//  主题全部自绘：写轮眼、日月星辰、清晰条纹、鲸鱼、半透简约、
//  晴云星月、昼夜琉璃、星海鲸歌。纹理由 LKSThemeRenderer 出（每进程只画一次，
//  缓存复用）。启动期依旧零 IPC、零绘制：偏好只在「第一个 UISwitch
//  真正出现」时读一次。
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
#include <float.h>
#include <math.h>
#import <sys/stat.h>
#import <sys/types.h>
#import <sys/sysctl.h>
#import <sys/proc.h>
#import <mach-o/dyld.h>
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

/// 2.6.8 安静版：正常使用时不再写任何诊断日志。
///
/// 只保留 constructor 里的那一行 `load ... v=2.6.8` —— 它是判断
/// 「装的是哪一版、dylib 有没有被注入」的唯一硬证据，一个进程启动
/// 只写一次，代价可以忽略。其余 trace / skip / draw / reuse 全部静音。
static const BOOL kLKSQuietMode = YES;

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

/// 2.6.6：定向诊断日志。
///
/// 只在这几个进程里记，并且每个进程有配额 —— 时钟页一次 reload 会重绘
/// 十几个开关，不限量的话日志会膨胀到几万行，反而看不出重点。
///
/// 记的不是「谁画了」，而是「谁在没被触摸的情况下被改了值」。这两者
/// 混在一起正是前几轮一直判断不出结论的原因：看到的滑动到底是状态真的
/// 变了，还是只是画错了，靠旧日志永远分不清。
static BOOL LKSTraceEnabled(void) {
    const char *p = getprogname();
    if (!p) return NO;
    return (strcmp(p, "MobileTimer") == 0 ||
            strcmp(p, "Preferences") == 0 ||
            strcmp(p, "SpringBoard") == 0);
}

static void LKSTraceImpl(const char *fmt, ...) {
    if (!LKSTraceEnabled()) return;
    static int budget = 600;
    if (budget <= 0) return;
    budget--;
    char line[400];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(line, sizeof(line) - 2, fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    if (n > (int)sizeof(line) - 2) n = (int)sizeof(line) - 2;
    line[n] = '\0';
    LKSLog("%s", line);
}

/// 安静版里宏会把整条调用折掉：连 LKSRowKeyOf 这种要遍历父视图、
/// 拼字符串的参数都不会被求值，热路径零开销。
#define LKSTrace(...) do { if (!kLKSQuietMode) LKSTraceImpl(__VA_ARGS__); } while (0)

/// 把一份散落的日志追加进主日志，然后把源文件截断（保留 inode，
/// 这样那个进程里仍然开着的追加句柄不会失效）。
static void LKSAppendLogFile(const char *src) {
    if (!src || !src[0]) return;
    int in = open(src, O_RDONLY);
    if (in < 0) return;
    int out = open("/var/mobile/Library/Logs/LowKeySwitch.log",
                   O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (out < 0) {
        close(in);
        return;
    }
    char buf[8192];
    ssize_t got = 0;
    while ((got = read(in, buf, sizeof(buf))) > 0) {
        ssize_t ignored = write(out, buf, (size_t)got);
        (void)ignored;
    }
    close(in);
    close(out);
    truncate(src, 0);
}

/// 2.6.2：沙盒 App（时钟 MobileTimer 最典型）写不进 /var/mobile/Library/Logs，
/// 只能落在自己容器的 Documents 里，用户在 Filza 里根本翻不到那一串 UUID。
/// 这里由 SpringBoard（不受 App 沙盒限制）在收到偏好变更广播时，把各容器里
/// 的日志收上来合并进主日志。于是「只装一次插件、正常用一次闹钟、再回设置页
/// 切一下主题」，闹钟页的 shift/draw 记录就会自动出现在主日志里。
static void LKSHarvestSandboxLogs(void) {
    if (kLKSQuietMode) return;            // 2.6.8 安静版：不做汇总、不碰任何文件
    if (strcmp(getprogname(), "SpringBoard") != 0) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *root = @"/var/mobile/Containers/Data/Application";
    NSArray<NSString *> *uids = [fm contentsOfDirectoryAtPath:root error:NULL];
    for (NSString *uid in uids) {
        NSString *path = [[root stringByAppendingPathComponent:uid]
                          stringByAppendingPathComponent:@"Documents/LowKeySwitch.log"];
        LKSAppendLogFile(path.fileSystemRepresentation);
    }
    // 第二通道（少数进程能写这里，跟主日志分开存）
    LKSAppendLogFile("/var/mobile/Documents/LowKeySwitch.log");
}

/// 节流：60 秒最多搬一次，避免切主题时连着几次广播都在遍历容器。
static void LKSScheduleHarvest(void) {
    static CFTimeInterval last = 0;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - last < 60.0) return;
    last = now;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        LKSHarvestSandboxLogs();
    });
}

/// 本进程内只打印一次（避免任何可能的重复写盘）。
/// name 只是给每个调用点生成唯一的静态标志位，不会输出。
#define LKS_LOG_ONCE(name, ...) do {                        \
    static int _lks_logged_##name = 0;                      \
    if (kLKSQuietMode) break;                               \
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

/// 版本号直接编进日志：以后拿到一份日志就能确定装的是哪一版，
/// 不用再靠「有没有某条日志」去反推（2.6.2 起）。
static const char *LKSVersionName(void) {
    return "3.7.8";
}

#pragma mark - 防逆向（2.6.0）
//
//  三道闸，全部只在本进程启动时跑一次，不开线程、不轮询、零额外开销：
//    1. 调试器附着：sysctl 读 P_TRACED
//    2. 动态分析框架：扫已加载镜像名（Frida / Cycript 一类）
//    3. 命中后只做一件事 —— 不接管开关，保持系统原生外观。
//       不崩溃、不弹窗：崩溃会被当成 bug 反馈，还会留下崩溃日志指向本插件；
//       「装了却完全没效果」对拆包的人才是最难判断的状态。
//
//  注意：Substrate / ElleKit / libhooker 是插件自己的宿主，绝不能算命中，
//  否则会把自己一起关掉。

static BOOL gLKSInspection = NO;

/// 是否正被调试器（lldb / debugserver / Xcode attach）盯着。
static BOOL LKSTraced(void) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    struct kinfo_proc info;
    size_t len = sizeof(info);
    memset(&info, 0, sizeof(info));
    if (sysctl(mib, 4, &info, &len, NULL, 0) != 0) return NO;
#ifndef P_TRACED
#define P_TRACED 0x00000800
#endif
    return (info.kp_proc.p_flag & P_TRACED) != 0;
}

/// 大小写不敏感的子串查找。不用 strcasestr —— 那是非标准扩展，
/// 不同 SDK 版本的可见性不一致，宁可自己写十行。
static BOOL LKSContainsNoCase(const char *hay, const char *needle) {
    if (!hay || !needle || !needle[0]) return NO;
    size_t n = strlen(needle);
    for (const char *p = hay; *p; p++) {
        size_t i = 0;
        for (; i < n; i++) {
            char a = p[i], b = needle[i];
            if (!a) break;
            if (a >= 'A' && a <= 'Z') a = (char)(a + 32);
            if (b >= 'A' && b <= 'Z') b = (char)(b + 32);
            if (a != b) break;
        }
        if (i == n) return YES;
    }
    return NO;
}

/// 已加载镜像里有没有现成的动态分析工具。
static BOOL LKSHasAnalysisTool(void) {
    static const char *needles[] = {
        "FridaGadget", "frida-agent", "frida_server", "libfrida",
        "cycript", "libcycript"
    };
    const size_t total = sizeof(needles) / sizeof(needles[0]);
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        for (size_t k = 0; k < total; k++) {
            if (LKSContainsNoCase(name, needles[k])) return YES;
        }
    }
    return NO;
}

static void LKSGuardInit(void) {
    BOOL traced = LKSTraced();
    BOOL tool = LKSHasAnalysisTool();
    if (!traced && !tool) return;
    gLKSInspection = YES;
    LKS_LOG_ONCE(guard, "guard prog=%s traced=%d tool=%d", getprogname(),
                 traced ? 1 : 0, tool ? 1 : 0);
}

#pragma mark - 关联键

static char kLKSOverlayKey;      // CALayer overlay
static char kLKSAppearanceKey;   // 上次外观指纹
static char kLKSActionKey;       // 已挂 valueChanged target 的标记
static char kLKSTouchTokenKey;   // 触摸令牌：@[@(时刻), @(目标开关位)]
static char kLKSOrbitGeometryKey;// 星轨容器上次建 path 时的轨道高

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
//  1.9.0 起 Filter 按 UIKit 加载判断（凡是加载了 UIKit 的进程都会被注入），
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

#pragma mark - 偏好：懒加载（一次读全部，之后缓存）

static void LKSEnsurePrefs(void) {
    if (gLKSPrefsLoaded) return;
    gLKSPrefsLoaded = YES;

    const char *source = "none";
    BOOL enabled = NO;
    NSInteger themeIndex = -1;

    // 1.9.4：先读 notify 状态。notifyd 的数据跨进程、跨沙盒，第三方 App
    // 也能读到 —— 这才是「App 里也生效」的关键。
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
    gLKSTheme = [LKSThemeRenderer isValidTheme:themeIndex]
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
    // 纹理没出来时的应急底色，同样来自主题注册表 —— 新增主题不必再改这里。
    return [LKSThemeRenderer fallbackColorForTheme:theme on:NO];
}

static UIColor *LKSFallbackOnColor(LKSTheme theme) {
    return [LKSThemeRenderer fallbackColorForTheme:theme on:YES];
}

/// 状态切换的过渡时长与曲线。
/// 0.26s 是量出来的：原生 UISwitch 的滑块位移在 0.25~0.28s 之间收敛，
/// 取同一条 ease-in-out 曲线，叠在上面的球才不会比底下的轨道快半拍。
static const CFTimeInterval kLKSShiftDuration = 0.26;

static CAMediaTimingFunction *LKSShiftTiming(void) {
    static CAMediaTimingFunction *fn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    });
    return fn;
}

/// 3.8.0：所有主题的滑块都改成「慢慢滑过去」。
///
/// 以前只有碗中星野（1.05s 果冻）和晴雨凝珠（0.62s Q 弹）有过渡，其余主题
/// 一点就硬切 —— 用户反馈「开关都有动画过程」，这里统一成一条对称缓入缓出
/// 的慢滑：起步慢、中段顺、收尾再慢下来，和日蚀预览里那条 1.5s 曲线同一
/// 种手感（按真机 51pt 的尺寸缩到 0.75s）。
static const CFTimeInterval kLKSGlideDuration = 0.75;

/// 日蚀专用：圆环比普通主题多滑一点点（0.95s），让「环从月亮滑到太阳」
/// 的日蚀过程看得清楚。再长会像卡住，再短就只剩硬滑。
static const CFTimeInterval kLKSEclipseDuration = 0.95;

/// 缓入缓出对称曲线 cubic-bezier(.37, 0, .63, 1)：和预览 HTML 里
/// 圆环滑行的曲线完全一致，中段线性、两端柔顺。
static CAMediaTimingFunction *LKSGlideTiming(void) {
    static CAMediaTimingFunction *fn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = [CAMediaTimingFunction functionWithControlPoints:0.37 :0.0 :0.63 :1.0];
    });
    return fn;
}

/// 通用慢滑位移：一条对称 ease-in-out 的 position 动画。
static CABasicAnimation *LKSGlideShiftAnimation(CGPoint from, CGPoint to,
                                                CFTimeInterval duration) {
    CABasicAnimation *shift =
        [CABasicAnimation animationWithKeyPath:@"position"];
    shift.fromValue = [NSValue valueWithCGPoint:from];
    shift.toValue = [NSValue valueWithCGPoint:to];
    shift.duration = duration;
    shift.timingFunction = LKSGlideTiming();
    return shift;
}

#pragma mark - 点击反馈：玻璃球压扁 + 变透（仅昼夜琉璃）

/// 一次按压脉冲的时长。按下 0.09 ~ 0.12s 压到位，剩下时间回弹。
/// 之所以用「压下去再弹回来」的完整脉冲，而不是「按住保持压扁」：
/// UISwitch 在列表里滚动、cell 复用、被 removeFromSuperview 时都可能
/// 收不到抬起事件，保持态一旦丢失就会把球永远留在压扁的样子。
static const CFTimeInterval kLKSPressDuration = 0.34;

/// 碗中星野的切换节奏。3.4.0 试过「旧碗原地炸开 + 新碗弹出」的两段式，
/// 那层灰影在真机上会一直压在轨道上，脏得比硬切还难看，本版整段删掉。
/// 现在只剩一颗球自己变形，整段 1.05s：先鼓、再缩、再弹两下慢慢收住。
/// 1.05s 是刻意接近「一秒」的：再短就只是「缩一下」，感觉不到软；
/// 再长又会让人等，像动画卡住。
/// 其余主题保持 0.26s 的直接落位，不跟着变。
static const CFTimeInterval kLKSJellyDuration = 1.05;

/// 晴雨凝珠的整段时长。球从左弹到右（或反过来）只要 0.62s：
/// 这里没有「角色」需要看清，拖过 0.8s 会像卡了一下；
/// 但也不能短于 0.5s，否则「弹」的那两下会被吃掉，只剩硬滑。
static const CFTimeInterval kLKSWeatherDuration = 0.62;

/// 从开关上取回 knob 层。结构不符一律返回 nil，绝不越界。
static CALayer *LKSKnobLayerOf(UISwitch *sw) {
    CALayer *overlay = objc_getAssociatedObject(sw, &kLKSOverlayKey);
    if (!overlay || overlay.superlayer != sw.layer) return nil;
    NSArray<CALayer *> *subs = overlay.sublayers;
    if (subs.count != 5) return nil;
    return subs[4];
}

/// 触摸令牌的有效期。够覆盖「按下 → 改值 → reload → 绘制」整个过程，
/// 又不至于把半秒后才回来的无关重绘也算进去。
static CGFloat const kLKSTokenTTL = 0.60;

/// 全进程只有一张令牌：@[ 写入时刻, 行标识, @(目标开关位) ]。
///
/// 2.6.1 的关键改动 —— 令牌不再挂在 UISwitch 实例上，而是绑「行」。
/// 时钟的闹钟编辑页点一下开关会 reload，同一个 UISwitch 实例会被搬去
/// 另一行显示；令牌跟着实例走，于是「第 2 行的点击」被第 1 行消费掉，
/// 表现就是关 2 号、1 号滑一下（1↔2、3↔5 成对出现，正是复用的配对关系）。
/// 现在唯一的判据是 indexPath：只有「用户点的那一行」绘制时才认这张令牌。
static NSArray *gLKSHotToken = nil;

/// 这个开关此刻被哪一行显示。
/// UISwitch 在 cell 复用时会整体搬家，唯一稳定的身份是当前 indexPath。
/// 不在列表里时用「父容器 + 纵向位置 + tag」三重区分 —— 只靠父容器 + tag
/// 时，同一容器里的多个开关会算出同一个标识，等于没区分。
static NSString *LKSRowKeyOf(UISwitch *sw) {
    UIView *v = sw.superview;
    UITableViewCell *tcell = nil;
    UICollectionViewCell *ccell = nil;
    for (int depth = 0; v && depth < 14; depth++, v = v.superview) {
        if ([v isKindOfClass:[UITableViewCell class]]) {
            tcell = (UITableViewCell *)v;
            break;
        }
        if ([v isKindOfClass:[UICollectionViewCell class]]) {
            ccell = (UICollectionViewCell *)v;
            break;
        }
    }
    if (tcell) {
        UIView *p = tcell.superview;
        for (int depth = 0; p && depth < 6; depth++, p = p.superview) {
            if ([p isKindOfClass:[UITableView class]]) {
                NSIndexPath *ip = [(UITableView *)p indexPathForCell:tcell];
                if (ip) {
                    return [NSString stringWithFormat:@"t%p.%ld.%ld", (void *)p,
                            (long)ip.section, (long)ip.row];
                }
                break;
            }
        }
    }
    if (ccell) {
        UIView *p = ccell.superview;
        for (int depth = 0; p && depth < 6; depth++, p = p.superview) {
            if ([p isKindOfClass:[UICollectionView class]]) {
                NSIndexPath *ip = [(UICollectionView *)p indexPathForCell:ccell];
                if (ip) {
                    return [NSString stringWithFormat:@"c%p.%ld.%ld", (void *)p,
                            (long)ip.section, (long)ip.item];
                }
                break;
            }
        }
    }
    // 2.6.2：取不到精确行号就返回 nil，不再退化成「父容器 + 纵坐标 + tag」。
    // 那个退化写法在同一颗 cell 被复用给相邻行时算出的标识完全一样
    // （superview 还是那个 contentView、tag 还是 0、纵坐标也一样），
    // 等于给令牌开了一条后门 —— 关掉第 1 个、第 2 个仍可能滑一下。
    // 宁可这一帧不播动画（只落最终状态），也不能认错行。
    return nil;
}

/// 记录一次真实触摸。beginTracking 写「取反」，endTracking 用最终值覆盖。
static void LKSSetTouchToken(UISwitch *sw, BOOL want) {
    // 行号拿不到就不发牌：没有牌，绘制时就绝不会播过渡动画。
    NSString *key = LKSRowKeyOf(sw);
    if (!key) {
        gLKSHotToken = nil;
        return;
    }
    gLKSHotToken = @[ @(CACurrentMediaTime()), key, @(want) ];
}

/// 只读判断，不消耗。用于「要不要立刻绘制 / 要不要播放按压反馈」。
static BOOL LKSHasTouchToken(UISwitch *sw) {
    NSArray *token = gLKSHotToken;
    if (token.count != 3) return NO;
    if ((CACurrentMediaTime() - [token[0] doubleValue]) >= kLKSTokenTTL) {
        gLKSHotToken = nil;   // 过期就地清掉，不给后面任何一次重绘捡去用
        return NO;
    }
    NSString *key = LKSRowKeyOf(sw);
    if (!key) return NO;
    return [(NSString *)token[1] isEqualToString:key];
}

/// 昼夜琉璃的点击反馈：球被按下去的一瞬间横向撑开、纵向压扁，
/// 同时掉一点不透明度（玻璃被压薄，透出底下的轨道色），随后回弹。
/// transform / opacity 是两条独立 keyPath，和 lks.shift 的位移动画
/// 可以同时跑，互不打断。
static void LKSPlayPressPulse(UISwitch *sw) {
    if (gLKSTheme != LKSThemeLiquid) return;
    CALayer *knob = LKSKnobLayerOf(sw);
    if (!knob) return;

    [knob removeAnimationForKey:@"lks.press"];
    CAKeyframeAnimation *squash =
        [CAKeyframeAnimation animationWithKeyPath:@"transform"];
    // 1.05 / 0.90 是有意取的：横向只放大 5%，球在轨道两端时最多鼓出
    // 不到 1 点，不会明显溢出胶囊；纵向压 10% 才看得出「被按下去」。
    squash.values = @[
        [NSValue valueWithCATransform3D:CATransform3DIdentity],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(1.05, 0.90, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(0.985, 1.02, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DIdentity]
    ];
    squash.keyTimes = @[@0.0, @0.26, @0.68, @1.0];
    squash.duration = kLKSPressDuration;
    squash.timingFunction = LKSShiftTiming();
    [knob addAnimation:squash forKey:@"lks.press"];

    [knob removeAnimationForKey:@"lks.pressDim"];
    CAKeyframeAnimation *dim =
        [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    dim.values = @[@1.0, @0.74, @1.0];
    dim.keyTimes = @[@0.0, @0.30, @1.0];
    dim.duration = kLKSPressDuration;
    dim.timingFunction = LKSShiftTiming();
    [knob addAnimation:dim forKey:@"lks.pressDim"];
}

/// 碗中星野的「Q 弹落位」：全部戏都在一颗球上，不叠任何残影。
/// 3.4.0 在旧位置盖过一层压暗的旧纹理当作「炸开的影子」，实机上看
/// 就是一团灰糊糊的东西压在轨道上不散，比硬切还脏，本版整体删掉。
static void LKSPlayJellyPop(CALayer *knob, CGFloat targetOpacity) {
    [knob removeAnimationForKey:@"lks.jelly"];
    CAKeyframeAnimation *pop =
        [CAKeyframeAnimation animationWithKeyPath:@"transform"];
    // 各向异性：横向鼓 66%、纵向只鼓 48%，横着多鼓一点才像果冻被按了一下；
    // 等比放大只会像贴纸被整体拉大。后四帧是两次衰减震荡（压到 0.925 →
    // 再鼓 1.048 → 0.972），只有一次过冲会像被弹簧弹开后立刻定住。
    // 压在 0.925 是这版的重点：压得越深，回弹那一下的「弹」才越明显。
    pop.values = @[
        // 先从原尺寸「鼓」起来，这一下 84ms，约 5 帧 —— 没有它，切换的第一帧
        // 直接是 1.66 倍，看着像硬切了一张大图。
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(1.04, 1.03, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(1.66, 1.48, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(1.42, 1.30, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(1.06, 1.08, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(0.925, 0.945, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(1.048, 1.034, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(0.972, 0.980, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(1.008, 1.005, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DIdentity]
    ];
    // 1.05s 摊到 9 个关键帧：0.08 鼓到最大、0.48 缩到最小（压 7.5%），
    // 剩下的一半时间全给两次回弹。收缩别挤在前 0.2s，那会变成「闪一下」。
    pop.keyTimes = @[ @0.0, @0.08, @0.18, @0.34, @0.48, @0.62, @0.76, @0.90, @1.0 ];
    pop.duration = kLKSJellyDuration;
    // 关键帧之间用线性：节奏已经写在 keyTimes 里了，再叠 easeOut 会把前段
    // 二次加速，1.05s 的时长最后看起来还是只有半秒。
    pop.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
    [knob addAnimation:pop forKey:@"lks.jelly"];

    // 胀大时半透明，收小才变实：能透出轨道上的星子，不像贴纸。
    [knob removeAnimationForKey:@"lks.jellyDim"];
    CAKeyframeAnimation *dim = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    dim.values = @[ @0.34, @(targetOpacity) ];
    dim.keyTimes = @[ @0.0, @1.0 ];
    dim.duration = 0.40;
    dim.timingFunction = LKSShiftTiming();
    [knob addAnimation:dim forKey:@"lks.jellyDim"];
}

/// 长尾位移：把「甩到位之前先软一下」写成关键帧。
/// 0.09→20%、0.20→44%、0.36→66%、0.54→82%、0.78→94%，
/// 前 1/5 走掉四成半，最后两成时间只挪最后 6%。
static CAKeyframeAnimation *LKSJellyShiftAnimation(CGPoint from, CGPoint to) {
    CGFloat times[] = { 0.00, 0.09, 0.20, 0.36, 0.54, 0.78, 1.00 };
    CGFloat prog[]  = { 0.00, 0.20, 0.44, 0.66, 0.82, 0.94, 1.00 };
    NSMutableArray *vals = [NSMutableArray arrayWithCapacity:7];
    NSMutableArray *ks   = [NSMutableArray arrayWithCapacity:7];
    for (int i = 0; i < 7; i++) {
        CGPoint p = CGPointMake(from.x + (to.x - from.x) * prog[i],
                                from.y + (to.y - from.y) * prog[i]);
        [vals addObject:[NSValue valueWithCGPoint:p]];
        [ks addObject:@(times[i])];
    }

    CAKeyframeAnimation *shift =
        [CAKeyframeAnimation animationWithKeyPath:@"position"];
    shift.values = vals;
    shift.keyTimes = ks;
    shift.duration = kLKSJellyDuration;
    shift.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
    return shift;
}

/// 球自己的形变：起步被「甩」长，飞出去的过程中横向拉长、纵向收窄，
/// 落地那一下押扁，再两次小震荡收住。等比缩放没有方向感 —— 球在轨道上
/// 跑起来必须沿运动方向变形，才像被弹过去，而不是原地被捏。
static void LKSPlayWeatherJelly(CALayer *knob, CGFloat targetOpacity) {
    [knob removeAnimationForKey:@"lks.jelly"];
    CAKeyframeAnimation *pop =
        [CAKeyframeAnimation animationWithKeyPath:@"transform"];
    // 0.62s 摊在 8 帧上：0.12 甩到 1.12/0.915，0.62 落地压到 0.89/1.10。
    // 落地帧刻意比位移的「过冲最大点」(0.52) 稍晚 —— 球先冲过终点再被拉回来，
    // 押扁要发生在它「往回走」的那一刻，早了像撞墙、晚了像在漂。
    pop.values = @[
        [NSValue valueWithCATransform3D:CATransform3DIdentity],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(1.120, 0.915, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(1.020, 0.990, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(1.070, 0.945, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(0.890, 1.100, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(1.040, 0.975, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DMakeScale(0.990, 1.005, 1.0)],
        [NSValue valueWithCATransform3D:CATransform3DIdentity]
    ];
    pop.keyTimes = @[ @0.0, @0.12, @0.28, @0.44, @0.62, @0.76, @0.88, @1.0 ];
    pop.duration = kLKSWeatherDuration;
    pop.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
    [knob addAnimation:pop forKey:@"lks.jelly"];

    // 换图那一帧硬切会很利，0.12s 淡进来把缝糊住。
    [knob removeAnimationForKey:@"lks.jellyDim"];
    CAKeyframeAnimation *dim = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    dim.values = @[ @0.55, @(targetOpacity) ];
    dim.keyTimes = @[ @0.0, @1.0 ];
    dim.duration = 0.12;
    dim.timingFunction = LKSShiftTiming();
    [knob addAnimation:dim forKey:@"lks.jellyDim"];
}

/// 晴雨凝珠的位移：球从一端弹到另一端。
///
/// 和碗中星野一样用关键帧而不是 CABasicAnimation —— 区别在这条曲线带
/// **过冲**：0.52 处冲到 108%，然后 96.8% 回撤、101% 再收。球越过终点
/// 被拽回来那一下，就是「QQ 弹弹」的来源；单纯 easeOut 只会是滑过去停住。
static CAKeyframeAnimation *LKSWeatherShiftAnimation(CGPoint from, CGPoint to) {
    CGFloat times[] = { 0.00, 0.12, 0.30, 0.52, 0.68, 0.84, 1.00 };
    CGFloat prog[]  = { 0.00, 0.34, 0.72, 1.08, 0.968, 1.010, 1.00 };
    NSMutableArray *vals = [NSMutableArray arrayWithCapacity:7];
    NSMutableArray *ks   = [NSMutableArray arrayWithCapacity:7];
    for (int i = 0; i < 7; i++) {
        CGPoint p = CGPointMake(from.x + (to.x - from.x) * prog[i],
                                from.y + (to.y - from.y) * prog[i]);
        [vals addObject:[NSValue valueWithCGPoint:p]];
        [ks addObject:@(times[i])];
    }
    CAKeyframeAnimation *shift = [CAKeyframeAnimation animationWithKeyPath:@"position"];
    shift.values = vals;
    shift.keyTimes = ks;
    shift.duration = kLKSWeatherDuration;
    shift.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
    return shift;
}

/// 在滑块里按名字找子层（找不到就建）。写轮眼/日月星辰以前用
/// sublayers.firstObject 取自己的装饰层，加上晴雨凝珠的动效层之后，
/// firstObject 可能先拿到别人，误判成「不是我的」再建一层，层会越叠越多。
static CALayer *LKSChildLayerNamed(CALayer *parent, NSString *name, Class cls) {
    for (CALayer *l in parent.sublayers) {
        if ([l.name isEqualToString:name]) return l;
    }
    CALayer *l = [cls layer];
    l.name = name;
    [parent addSublayer:l];
    return l;
}

static void LKSRemoveChildLayers(CALayer *parent, NSArray<NSString *> *names) {
    if (parent.sublayers.count == 0) return;
    for (CALayer *l in [parent.sublayers copy]) {
        if (l.name && [names containsObject:l.name]) [l removeFromSuperlayer];
    }
}

/// 晴雨凝珠的两套持续动效：
///   · 太阳的光芒绕日心匀速转（9s 一圈），亮度同时做一次呼吸；
///   · 雨天四道雨滴从云底循环落下（0.86s 一趟），两组错开半拍。
/// 都挂在 knob 的子层上，不碰 overlay 的五层结构（subs.count == 5）。
static void LKSUpdateWeatherEffects(CALayer *knob, LKSTheme theme, CGFloat side,
                                    BOOL haveTexture, BOOL on) {
    NSArray *names = @[ @"lks.weatherSun", @"lks.weatherRainA", @"lks.weatherRainB" ];
    if (theme != LKSThemeGlassWeather || !haveTexture || side < 8.0) {
        LKSRemoveChildLayers(knob, names);
        return;
    }

    CGFloat s = side / 24.0;   // 24 坐标 → 滑块点数
    CGFloat cs = MAX(knob.contentsScale, 2.0);

    // ── 太阳：锚点放在日心，转起来光才是绕着太阳转，不是绕着球心转。
    CAShapeLayer *sun = (CAShapeLayer *)LKSChildLayerNamed(knob, @"lks.weatherSun",
                                                          CAShapeLayer.class);
    sun.bounds = CGRectMake(0, 0, side, side);
    sun.anchorPoint = CGPointMake(9.6 / 24.0, 10.0 / 24.0);
    sun.position = CGPointMake(side * 9.6 / 24.0, side * 10.0 / 24.0);
    sun.contentsScale = cs;
    UIBezierPath *rays = [[LKSThemeRenderer weatherSunRaysPath] copy];
    [rays applyTransform:CGAffineTransformMakeScale(s, s)];
    sun.path = rays.CGPath;
    sun.fillColor = NULL;
    sun.strokeColor = [UIColor colorWithRed:1.0 green:0.815 blue:0.30 alpha:0.95].CGColor;
    sun.lineWidth = MAX(0.75, 0.72 * s);
    sun.lineCap = kCALineCapRound;
    // 关态整体收掉（雨天才不转太阳）。开态的模型值是 1，可见度交给下面
    // 那条呼吸动画在 0.88~1.0 之间摆；就算动画被系统摘掉，太阳也还在。
    sun.opacity = on ? 1.0f : 0.0f;
    if (on) {
        if (![sun animationForKey:@"lks.sunspin"]) {
            CABasicAnimation *spin =
                [CABasicAnimation animationWithKeyPath:@"transform.rotation"];
            spin.fromValue = @0;
            spin.toValue = @(2.0 * M_PI);
            spin.duration = 9.0;
            spin.repeatCount = FLT_MAX;
            spin.removedOnCompletion = NO;
            spin.timingFunction =
                [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
            [sun addAnimation:spin forKey:@"lks.sunspin"];
        }
        if (![sun animationForKey:@"lks.sunglow"]) {
            CABasicAnimation *glow = [CABasicAnimation animationWithKeyPath:@"opacity"];
            glow.fromValue = @0.88;
            glow.toValue = @1.0;
            glow.duration = 1.9;
            glow.autoreverses = YES;
            glow.repeatCount = FLT_MAX;
            glow.removedOnCompletion = NO;
            glow.timingFunction = LKSShiftTiming();
            [sun addAnimation:glow forKey:@"lks.sunglow"];
        }
    } else {
        [sun removeAnimationForKey:@"lks.sunspin"];
        [sun removeAnimationForKey:@"lks.sunglow"];
    }

    // ── 雨滴：一条路径复制四份，两组各两条，相位差半拍。
    // 云在 24 坐标的中心 (12.2, 10.6)、宽 9.6，云底约 y = 13.5；
    // 落点从 y ≈ 13.8 走到 20.4，全都还在半径 11 的球里。
    static const CGFloat dropX[4] = { 9.9, 13.6, 11.4, 15.3 };
    static const CGFloat dropY[4] = { 13.9, 14.3, 14.9, 13.7 };
    for (int g = 0; g < 2; g++) {
        NSString *name = g == 0 ? @"lks.weatherRainA" : @"lks.weatherRainB";
        CAShapeLayer *rain = (CAShapeLayer *)LKSChildLayerNamed(knob, name, CAShapeLayer.class);
        rain.bounds = CGRectMake(0, 0, side, side);
        rain.anchorPoint = CGPointMake(0.5, 0.5);
        rain.position = CGPointMake(side / 2.0, side / 2.0);
        rain.contentsScale = cs;
        rain.fillColor = NULL;
        rain.strokeColor = [UIColor colorWithRed:0.56 green:0.83 blue:1.0 alpha:0.92].CGColor;
        rain.lineWidth = MAX(0.7, 0.60 * s);
        rain.lineCap = kCALineCapRound;
        rain.opacity = 0.0f;

        UIBezierPath *drops = [UIBezierPath bezierPath];
        for (int i = g * 2; i < g * 2 + 2; i++) {
            // 先缩后移：顺序反了，位移量会被一起缩小，雨滴会挤在球心。
            UIBezierPath *one = [[LKSThemeRenderer weatherRainDropPath] copy];
            [one applyTransform:CGAffineTransformMakeScale(s, s)];
            [one applyTransform:CGAffineTransformMakeTranslation(dropX[i] * s, dropY[i] * s)];
            [drops appendPath:one];
        }
        rain.path = drops.CGPath;

        if (!on) {
            if (![rain animationForKey:@"lks.rainfall"]) {
                // 落 4.6 个设计点：比雨滴本身（2.2）长得多，
                // 看起来才是「落下并消失在球底」，而不是一根线原地抖。
                CABasicAnimation *fall =
                    [CABasicAnimation animationWithKeyPath:@"position.y"];
                fall.fromValue = @(side / 2.0);
                fall.toValue = @(side / 2.0 + 4.6 * s);
                fall.duration = 0.86;
                fall.repeatCount = FLT_MAX;
                fall.removedOnCompletion = NO;
                fall.beginTime = CACurrentMediaTime() + (g == 0 ? 0.0 : 0.43);
                fall.timingFunction =
                    [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
                [rain addAnimation:fall forKey:@"lks.rainfall"];

                CAKeyframeAnimation *fade =
                    [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
                fade.values = @[ @0.0, @0.94, @0.94, @0.0 ];
                fade.keyTimes = @[ @0.0, @0.16, @0.70, @1.0 ];
                fade.duration = 0.86;
                fade.repeatCount = FLT_MAX;
                fade.removedOnCompletion = NO;
                fade.beginTime = fall.beginTime;
                fade.timingFunction =
                    [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
                [rain addAnimation:fade forKey:@"lks.rainfade"];
            }
        } else {
            [rain removeAnimationForKey:@"lks.rainfall"];
            [rain removeAnimationForKey:@"lks.rainfade"];
        }
    }
}

/// 月夜·中秋的自转：球体（轮廓、光照、月海）烘焙在滑块纹理里固定不动，
/// 只有表面的斑纹在走 —— 两张 24pt 的月面贴图并排塞进一个 48pt 宽的容器，
/// 容器从 0 匀速推到 -24，30 秒一轮回。第一张滚出去时第二张正好补上，
/// 接缝两侧是同一张图的两端，看不出来。
///
/// 为什么不是让整颗球绕 z 轴转：球是圆的，绕 z 轴转在视觉上等于没转；
/// 而让球在轨道上滚，那是「切换」，不是「自转」。
static void LKSUpdateMidAutumnMoon(CALayer *knob, LKSTheme theme, CGFloat side,
                                   BOOL haveTexture) {
    if (theme != LKSThemeMidAutumn || !haveTexture || side < 8.0) {
        LKSRemoveChildLayers(knob, @[ @"lks.moon" ]);
        return;
    }

    CGFloat cs = MAX(knob.contentsScale, 2.0);
    CALayer *clip = LKSChildLayerNamed(knob, @"lks.moon", CALayer.class);
    clip.frame = CGRectMake(0, 0, side, side);
    clip.masksToBounds = YES;
    clip.cornerRadius = side / 2.0;
    clip.contentsScale = cs;

    // 径向渐隐的遮罩。球缘的压暗、受光侧的暖白弧都在滑块纹理里，
    // 滚动层要是铺到边缘就会把那圈明暗盖掉，月亮看着像贴了张圆纸片。
    // 3.7.6：渐隐起点从 0.76 收到 0.86 —— 斑纹要一直铺到球缘附近，
    // 「球在转」才读得出来；留 14% 给球缘的压暗和暖白弧就够了。
    if (!clip.mask) {
        CAGradientLayer *mask = [CAGradientLayer layer];
        mask.type = kCAGradientLayerRadial;
        mask.startPoint = CGPointMake(0.5, 0.5);
        mask.endPoint = CGPointMake(1.0, 0.5);   // 半径 = 半个边长
        mask.colors = @[ (__bridge id)UIColor.blackColor.CGColor,
                         (__bridge id)UIColor.blackColor.CGColor,
                         (__bridge id)UIColor.clearColor.CGColor ];
        mask.locations = @[ @0.0, @0.86, @1.0 ];
        clip.mask = mask;
    }
    clip.mask.frame = CGRectMake(0, 0, side, side);
    clip.mask.contentsScale = cs;

    CALayer *wrap = LKSChildLayerNamed(clip, @"lks.moonWrap", CALayer.class);
    wrap.frame = CGRectMake(0, 0, side * 2.0, side);
    wrap.contentsScale = cs;

    UIImage *tile = [LKSThemeRenderer midAutumnMoonTile];
    for (int i = 0; i < 2; i++) {
        CALayer *t = LKSChildLayerNamed(wrap, i == 0 ? @"lks.moonTileA" : @"lks.moonTileB",
                                        CALayer.class);
        t.frame = CGRectMake(side * i, 0, side, side);
        t.contentsScale = cs;
        t.contentsGravity = kCAGravityResize;
        if (tile && t.contents != (__bridge id)tile.CGImage)
            t.contents = (__bridge id)tile.CGImage;
    }

    // 同一个 key 反复布局时命中已有动画，相位保持连续；切走主题时
    // 整层被摘掉，动画跟着一起走，不会留在层树上拖累 pop 快照。
    if (![wrap animationForKey:@"lks.moonspin"]) {
        CABasicAnimation *slide =
            [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
        slide.fromValue = @0;
        slide.toValue = @(-side);
        // 3.7.7：10 秒一圈。仪表盘式的「一眼能看出在动」比慢更值钱 ——
        // 这个主题的全部意思就是月亮挂在那儿慢慢转，转不出来就等于没有。
        slide.duration = 10.0;
        slide.repeatCount = FLT_MAX;
        slide.removedOnCompletion = NO;
        slide.timingFunction =
            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        [wrap addAnimation:slide forKey:@"lks.moonspin"];
    }
}

/// 星轨漫游：三条倾斜椭圆 + 一颗小卫星。
///
/// 为什么要分两层容器：
///   lks.orbit      位移 / 显隐 / 入场缩放
///     lks.orbitSpin  整体自转（42 秒一圈）
///       lks.orbitR0..2  三条椭圆
///       lks.orbitSat    沿最外那条公转的小球（7 秒一圈）
/// rotation 和 scale 都写在 transform 上，同一个层挂两个 key 会互相覆盖；
/// 外层只做缩放、内层只做旋转，两者才互不干扰。
///
/// 几何按「轨道高 31pt」写死，h 变了整体等比缩放（s = h/31）。
/// 轨道以球心为中心 —— 球滑到哪，环就跟到哪，这是「球在轨道里」的前提。
static void LKSUpdateOrbit(CALayer *orbit, CGFloat h, CGFloat endX,
                           LKSTheme theme, BOOL on, BOOL light, BOOL justOpened) {
    if (!orbit) return;

    if (theme != LKSThemeOrbit) {
        orbit.hidden = YES;
        orbit.opacity = 0.0f;
        return;
    }

    // 三条轨道的半径 / 倾角 / 浓度，与渲染器里的描边同一套坐标语言。
    // 最外那条最亮，往内逐条变淡 —— 只看一眼也能数出「三层」。
    static const CGFloat kRX[3]    = { 14.4, 12.4, 9.4 };
    static const CGFloat kRY[3]    = { 6.0, 5.0, 3.6 };
    static const CGFloat kRot[3]   = { -25.0, 13.0, 70.0 };
    static const CGFloat kAlpha[3] = { 0.90, 0.64, 0.34 };

    const CGFloat s = h / 31.0;
    // 容器边长：最外轨道 + 3pt 余量（线宽、卫星半身、抗锯齿）。
    const CGFloat box = 2.0 * (kRX[0] + 3.0) * s;
    CGFloat cs = MAX(orbit.contentsScale, 2.0);

    orbit.bounds = CGRectMake(0, 0, box, box);
    orbit.anchorPoint = CGPointMake(0.5, 0.5);
    orbit.position = CGPointMake(endX, h / 2.0);
    orbit.contentsScale = cs;

    CALayer *spin = LKSChildLayerNamed(orbit, @"lks.orbitSpin", CALayer.class);
    spin.bounds = CGRectMake(0, 0, box, box);
    spin.anchorPoint = CGPointMake(0.5, 0.5);
    spin.position = CGPointMake(box / 2.0, box / 2.0);
    spin.contentsScale = cs;

    // 尺寸变了才重画 path：滚动时这个函数会被反复调用（指纹相同会短路，
    // 但仍可能因行复用走到这里），每次都造 3 条 CGPath 是白费。
    NSNumber *lastH = objc_getAssociatedObject(orbit, &kLKSOrbitGeometryKey);
    BOOL geometryChanged = (!lastH || fabs(lastH.doubleValue - h) > 0.01);

    UIColor *ringColor = [LKSThemeRenderer orbitRingColorForLight:light];

    if (geometryChanged) {
        objc_setAssociatedObject(orbit, &kLKSOrbitGeometryKey, @(h),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        for (int i = 0; i < 3; i++) {
            CAShapeLayer *ring = (CAShapeLayer *)LKSChildLayerNamed(
                spin, [NSString stringWithFormat:@"lks.orbitR%d", i], CAShapeLayer.class);
            ring.frame = CGRectMake(0, 0, box, box);
            ring.contentsScale = cs;

            // 椭圆外接矩形的中心先摆在原点，旋转之后整体平移到容器中心，
            // 这样倾角是绕球心转的，不是绕画布左上角。
            CGAffineTransform t = CGAffineTransformMakeTranslation(box / 2.0, box / 2.0);
            t = CGAffineTransformRotate(t, kRot[i] * M_PI / 180.0);
            CGPathRef ellipse = CGPathCreateWithEllipseInRect(
                CGRectMake(-kRX[i] * s, -kRY[i] * s,
                           kRX[i] * 2.0 * s, kRY[i] * 2.0 * s), &t);
            ring.path = ellipse;
            CGPathRelease(ellipse);

            ring.fillColor = NULL;
            ring.strokeColor = [ringColor colorWithAlphaComponent:kAlpha[i]].CGColor;
            // 0.50pt 是原型定下的线宽；缩到小尺寸时至少留 0.42 才不会消失。
            ring.lineWidth = MAX(0.42, 0.50 * s);
            ring.lineCap = kCALineCapRound;
        }

        // 卫星：一颗 3.4pt 的小蓝球，取球面渐变的第二档色 —— 和主球同族，
        // 一眼能看出「这是同一颗球缩小的」。
        CGFloat satD = MAX(3.0, 3.4 * s);
        CAShapeLayer *satLayer = (CAShapeLayer *)LKSChildLayerNamed(
            spin, @"lks.orbitSat", CAShapeLayer.class);
        satLayer.bounds = CGRectMake(0, 0, satD, satD);
        satLayer.contentsScale = cs;
        satLayer.path = [UIBezierPath bezierPathWithOvalInRect:
                         CGRectMake(0, 0, satD, satD)].CGPath;
        satLayer.fillColor = [UIColor colorWithRed:0x93 / 255.0 green:0xB1 / 255.0
                                             blue:0xF2 / 255.0 alpha:1.0].CGColor;
        satLayer.position = CGPointMake(box / 2.0, box / 2.0);
        [satLayer removeAnimationForKey:@"lks.orbitSatGo"];
    }

    // 关态把两条常驻动画摘掉：隐藏层上的动画仍然要占一份 timing，
    // 一屏十几个开关全开着跑，纯属白烧电。打开时重新起步即可 ——
    // 轨道是椭圆，从 0° 开始和从任意角度开始看不出区别。
    CALayer *sat = nil;
    for (CALayer *l in spin.sublayers) {
        if ([l.name isEqualToString:@"lks.orbitSat"]) { sat = l; break; }
    }

    if (on) {
        if (![spin animationForKey:@"lks.orbitSpin"]) {
            CABasicAnimation *spinAnim =
                [CABasicAnimation animationWithKeyPath:@"transform.rotation"];
            spinAnim.fromValue = @0;
            spinAnim.toValue = @(2.0 * M_PI);
            // 42 秒一圈：比中秋的月亮慢四倍。轨道线本来就淡，转快了只会
            // 读成「抖」，慢到几乎静止、盯着才确认在走，才是轨道该有的节奏。
            spinAnim.duration = 42.0;
            spinAnim.repeatCount = FLT_MAX;
            spinAnim.removedOnCompletion = NO;
            spinAnim.timingFunction =
                [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
            [spin addAnimation:spinAnim forKey:@"lks.orbitSpin"];
        }
        if (sat && ![sat animationForKey:@"lks.orbitSatGo"]) {
            // 卫星沿最外那条轨道公转：7 秒一圈，是整颗开关里最快的一层，
            // 「有东西在动」这件事主要由它承担。
            CGAffineTransform t = CGAffineTransformMakeTranslation(box / 2.0, box / 2.0);
            t = CGAffineTransformRotate(t, kRot[0] * M_PI / 180.0);
            CGPathRef track = CGPathCreateWithEllipseInRect(
                CGRectMake(-kRX[0] * s, -kRY[0] * s,
                           kRX[0] * 2.0 * s, kRY[0] * 2.0 * s), &t);
            CAKeyframeAnimation *go =
                [CAKeyframeAnimation animationWithKeyPath:@"position"];
            go.path = track;
            go.duration = 7.0;
            go.repeatCount = FLT_MAX;
            go.removedOnCompletion = NO;
            go.calculationMode = kCAAnimationPaced;
            go.rotationMode = nil;   // 圆球没有朝向，不需要跟着切线转
            [sat addAnimation:go forKey:@"lks.orbitSatGo"];
            CGPathRelease(track);
        }
    } else {
        [spin removeAnimationForKey:@"lks.orbitSpin"];
        [sat removeAnimationForKey:@"lks.orbitSatGo"];
    }

    orbit.hidden = !on;
    orbit.opacity = on ? 1.0f : 0.0f;

    // 入场只在「这一帧之前还是关着」时播一次。滚动、旋转屏幕造成的重绘
    // 不会一遍遍弹 —— 那会让整页开关像在呼吸。
    if (on && justOpened) {
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @0.0;
        fade.toValue = @1.0;
        fade.duration = 0.24;
        [orbit addAnimation:fade forKey:@"lks.orbitIn"];

        CABasicAnimation *pop = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        pop.fromValue = @0.72;
        pop.toValue = @1.0;
        pop.duration = 0.30;
        pop.timingFunction = [CAMediaTimingFunction functionWithName:
                              kCAMediaTimingFunctionEaseOut];
        [orbit addAnimation:pop forKey:@"lks.orbitPop"];
    } else if (!on) {
        // 只在关态收动画。开态但不播入场（滚动重绘）时不要动它 ——
        // 那一帧正好在 0.24s 的淡入中间的话，轨道会突然全亮。
        [orbit removeAnimationForKey:@"lks.orbitIn"];
        [orbit removeAnimationForKey:@"lks.orbitPop"];
    }
}

/// 线框主题（星轨漫游）的胶囊内部是透明的，底下必须垫一层与宿主一致的底色。
/// 不垫的话，系统原生轨道的绿/灰会直接从胶囊里透出来 —— 整颗开关看着像没换皮。
/// 沿 superview 链找第一个不透明的背景色；找不到就按系统外观给黑白。
static UIColor *LKSBackdropColorNear(UIView *view) {
    for (UIView *v = view; v; v = v.superview) {
        UIColor *c = v.backgroundColor;
        if (!c) continue;
        CGFloat r = 0, g = 0, b = 0, a = 0;
        if ([c getRed:&r green:&g blue:&b alpha:&a] && a >= 0.99) return c;
    }
    if (@available(iOS 13.0, *)) {
        return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
            return (tc.userInterfaceStyle == UIUserInterfaceStyleDark)
                       ? [UIColor colorWithWhite:0.0 alpha:1.0]
                       : [UIColor colorWithWhite:1.0 alpha:1.0];
        }];
    }
    return [UIColor whiteColor];
}

/// 建 overlay 骨架：backing（衬底，挡住原生轨道的边缘）/
/// track（关闭态）/ day（开启态，靠 alpha 淡入）/ orbit（星轨）/ knob。
/// 五个 sublayer 位置固定，后续只改 contents / frame / opacity。
static CALayer *LKSCreateOverlay(void) {
    CALayer *overlay = [CALayer layer];
    // 这里刻意不设 masksToBounds：轨道纹理本身就是按胶囊圆角裁好的，
    // 再给 overlay 加一层圆角裁切，会把滑块的左右两端各啃掉一块，
    // 看起来像「白色圆点被压扁」。圆角交给纹理，层不裁。
    overlay.masksToBounds = NO;
    overlay.actions = @{ @"contents": NSNull.null, @"bounds": NSNull.null,
                         @"position": NSNull.null, @"opacity": NSNull.null,
                         @"contentsScale": NSNull.null };

    // 衬底：比轨道纹理大 0.75pt 的胶囊，挡住原生轨道从圆角/上下边透出的
    // 抗锯齿。用 CAGradientLayer：纯色主题填 backgroundColor；渐变主题
    // （昼夜琉璃）填一条与轨道同端点的渐变，圆角外那圈才不会差出色差。
    CAGradientLayer *backing = [CAGradientLayer layer];
    backing.name = @"lks.backing";
    // 渐变色是画进 contents 的，cornerRadius 只有配合 masksToBounds 才会裁圆角；
    // 不裁的话四个角会露出方形色块。这一层没有子层，裁它不会影响滑块。
    backing.masksToBounds = YES;
    backing.startPoint = CGPointMake(0.5, 0.0);
    backing.endPoint = CGPointMake(0.5, 1.0);
    backing.actions = @{ @"contents": NSNull.null, @"bounds": NSNull.null,
                         @"position": NSNull.null, @"opacity": NSNull.null,
                         @"backgroundColor": NSNull.null, @"cornerRadius": NSNull.null,
                         @"colors": NSNull.null, @"locations": NSNull.null,
                         @"startPoint": NSNull.null, @"endPoint": NSNull.null };
    [overlay addSublayer:backing];

    CALayer *track = [CALayer layer];
    track.name = @"lks.track";
    track.contentsGravity = kCAGravityResize;
    track.actions = @{ @"contents": NSNull.null, @"bounds": NSNull.null,
                       @"position": NSNull.null, @"opacity": NSNull.null };
    [overlay addSublayer:track];

    CALayer *day = [CALayer layer];
    day.name = @"lks.day";
    day.contentsGravity = kCAGravityResize;
    day.opacity = 0.0f;
    day.actions = @{ @"contents": NSNull.null, @"bounds": NSNull.null,
                     @"position": NSNull.null, @"opacity": NSNull.null };
    [overlay addSublayer:day];

    // 星轨漫游的轨道容器。位置在 day 之上、knob 之下 —— 轨道要从球后面穿过去，
    // 卫星绕到球的背面时才会被球挡住，这是「环绕」这件事唯一的视觉依据。
    // 其余主题这一层始终 hidden，不参与渲染。
    CALayer *orbit = [CALayer layer];
    orbit.name = @"lks.orbit";
    orbit.opacity = 0.0f;
    orbit.hidden = YES;
    orbit.actions = @{ @"contents": NSNull.null, @"bounds": NSNull.null,
                       @"position": NSNull.null, @"opacity": NSNull.null,
                       @"hidden": NSNull.null };
    [overlay addSublayer:orbit];

    CALayer *knob = [CALayer layer];
    knob.name = @"lks.knob";
    knob.contentsGravity = kCAGravityResize;
    knob.actions = @{ @"contents": NSNull.null, @"bounds": NSNull.null,
                      @"position": NSNull.null, @"opacity": NSNull.null };
    [overlay addSublayer:knob];

    return overlay;
}

/// 写轮眼保持 2.3.2 原始旋转实现；写轮眼·半透共用同一套层，只是路径更靠内、
/// 转速更慢（30 秒一圈）、勾玉透明度 92%，并且两态都在转。
static void LKSUpdateSharinganTomoe(CALayer *knob, LKSTheme theme, CGFloat side, BOOL haveTexture) {
    BOOL glass = (theme == LKSThemeSharinganGlass);
    CAShapeLayer *tomoe = nil;
    for (CALayer *l in knob.sublayers) {
        if ([l.name isEqualToString:@"lks.tomoe"]) { tomoe = (CAShapeLayer *)l; break; }
    }
    if (!((theme == LKSThemeSharingan || glass)) || !haveTexture) {
        if ([tomoe isKindOfClass:[CAShapeLayer class]]) [tomoe removeFromSuperlayer];
        return;
    }

    if (![tomoe isKindOfClass:[CAShapeLayer class]]) {
        if (tomoe) [tomoe removeFromSuperlayer];
        tomoe = [CAShapeLayer layer];
        tomoe.name = @"lks.tomoe";
        tomoe.strokeColor = NULL;
        [knob addSublayer:tomoe];
    }

    tomoe.fillColor = glass ? [UIColor colorWithWhite:1.0 alpha:0.92].CGColor
                            : [UIColor whiteColor].CGColor;
    tomoe.frame = CGRectMake(0, 0, side, side);
    CGAffineTransform transform = CGAffineTransformMakeScale(side / 24.0, side / 24.0);
    UIBezierPath *path = [(glass ? [LKSThemeRenderer glassTomoePath]
                                 : [LKSThemeRenderer tomoePath]) copy];
    [path applyTransform:transform];
    tomoe.path = path.CGPath;

    // 两个主题用不同的动画 key：切换主题时旧动画会被摘掉，
    // 同主题反复布局则命中已有 key、角度保持连续，不会每次刷新都跳回 0°。
    NSString *spinKey = glass ? @"lks.spinGlass" : @"lks.spin";
    if (![tomoe animationForKey:spinKey]) {
        [tomoe removeAnimationForKey:@"lks.spin"];
        [tomoe removeAnimationForKey:@"lks.spinGlass"];
        CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation"];
        spin.fromValue = @0;
        spin.toValue = @(2.0 * M_PI);
        // 半透版要「关掉也看得出在转」，30 秒一圈（12°/s）：比 0 号写轮眼的
        // 4 秒一圈慢 7.5 倍，扫一眼不抢戏，盯两秒能确认它活着。
        spin.duration = glass ? 30.0 : 4.0;
        spin.repeatCount = FLT_MAX;
        spin.removedOnCompletion = NO;
        spin.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        [tomoe addAnimation:spin forKey:spinKey];
    }
}


/// 日月星辰动态层：打开时日光环绕光点旋转，关闭时星光闪烁。
static void LKSUpdateCelestialEffects(CALayer *knob, LKSTheme theme, CGFloat side,
                                      BOOL haveTexture, BOOL on) {
    CAShapeLayer *effect = nil;
    for (CALayer *l in knob.sublayers) {
        if ([l.name isEqualToString:@"lks.celestial"]) { effect = (CAShapeLayer *)l; break; }
    }
    if (theme != LKSThemeCelestial || !haveTexture) {
        if ([effect isKindOfClass:CAShapeLayer.class]) [effect removeFromSuperlayer];
        return;
    }
    if (![effect isKindOfClass:CAShapeLayer.class]) {
        if (effect) [effect removeFromSuperlayer];
        effect = [CAShapeLayer layer];
        effect.name = @"lks.celestial";
        [knob addSublayer:effect];
    }
    CAShapeLayer *shape = (CAShapeLayer *)effect;
    shape.frame = CGRectMake(0, 0, side, side);
    CGAffineTransform transform = CGAffineTransformMakeScale(side / 24.0, side / 24.0);
    UIBezierPath *source = on ? [LKSThemeRenderer celestialOnEffectsPath]
                              : [LKSThemeRenderer celestialOffEffectsPath];
    UIBezierPath *path = [source copy];
    [path applyTransform:transform];
    shape.path = path.CGPath;
    shape.lineWidth = on ? 0.85 * side / 24.0 : 0;
    shape.lineCap = kCALineCapRound;
    shape.fillColor = on ? NULL : UIColor.whiteColor.CGColor;
    shape.strokeColor = on
        ? [UIColor colorWithRed:1.0 green:0.992 blue:0.941 alpha:0.86].CGColor : NULL;
    if (on) {
        [shape removeAnimationForKey:@"lks.twinkle"];
        if (![shape animationForKey:@"lks.spin"]) {
            CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation"];
            spin.fromValue = @0; spin.toValue = @(2.0 * M_PI);
            spin.duration = 14.0; spin.repeatCount = FLT_MAX; spin.removedOnCompletion = NO;
            spin.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
            [shape addAnimation:spin forKey:@"lks.spin"];
        }
    } else {
        [shape removeAnimationForKey:@"lks.spin"];
        CABasicAnimation *twinkle = [CABasicAnimation animationWithKeyPath:@"opacity"];
        twinkle.fromValue = @0.38; twinkle.toValue = @1.0;
        twinkle.duration = 1.8; twinkle.autoreverses = YES;
        twinkle.repeatCount = FLT_MAX; twinkle.removedOnCompletion = NO;
        twinkle.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [shape addAnimation:twinkle forKey:@"lks.twinkle"];
    }
}

/// 2.6.9：设置页要求「每一行用自己的主题渲染」。
///
/// 以前整列开关都读全局 gLKSTheme，于是选昼夜琉璃时七行全是琥珀色，
/// 选写轮眼时七行全变成灰蓝，看上去像一堆复制品，根本分不清哪行是哪个主题。
///
/// 设置页与注入层是两个二进制，没法共享符号，这里用 accessibilityIdentifier
/// 传一个纯字符串（"lks.preview.<编号>"）：不依赖链接、不受类名混淆影响，
/// 字符串是从 UISwitch 对象上读的，跨二进制完全可见。
/// 普通 App 里的开关没有这个标识，照旧用全局当前主题。
static NSInteger LKSPreviewThemeFor(UISwitch *sw) {
    NSString *ident = sw.accessibilityIdentifier;
    // "lks.preview." 正好 12 个字符
    if (ident.length <= 12 || ![ident hasPrefix:@"lks.preview."]) return NSIntegerMin;
    NSInteger t = (NSInteger)[ident substringFromIndex:12].integerValue;
    return [LKSThemeRenderer isValidTheme:t] ? t : NSIntegerMin;
}

static void LKSDrawSwitch(UISwitch *sw) {
    if (!NSThread.isMainThread) return;
    // 被调试 / 被动态框架附着：不接管外观，保持系统原生。
    if (gLKSInspection) return;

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
            objc_setAssociatedObject(sw, &kLKSTouchTokenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }

    // 主题清单在渲染器的注册表里，编号合法就直接用（新增主题无需改这里）。
    // 设置页里带 "lks.preview.<编号>" 标记的开关，按自己那一行的主题画，
    // 其余（所有 App 里的真实开关）跟着全局当前主题走。
    NSInteger previewTheme = LKSPreviewThemeFor(sw);
    NSInteger wantedTheme = (previewTheme != NSIntegerMin) ? previewTheme
                                                           : (NSInteger)gLKSTheme;
    LKSTheme theme = [LKSThemeRenderer isValidTheme:wantedTheme]
                         ? (LKSTheme)wantedTheme : LKSThemeSharingan;
    BOOL on  = sw.isOn;
    BOOL rtl = (sw.effectiveUserInterfaceLayoutDirection ==
                UIUserInterfaceLayoutDirectionRightToLeft);
    BOOL enabled = sw.enabled;

    // 霓虹呼吸的液态玻璃壳要跟随系统深浅：深色是深灰蓝玻璃、浅色是冷白玻璃，
    // 球周围的色光晕浓度也随之上调/收敛。其余主题不读这个标志。
    BOOL neonLight = NO;
    if (@available(iOS 13.0, *)) {
        neonLight = (sw.traitCollection.userInterfaceStyle == UIUserInterfaceStyleLight);
    }
    [LKSThemeRenderer setNeonLightAppearance:neonLight];

    NSUInteger appearance = (on ? 1u : 0u) |
                            (rtl ? 2u : 0u) |
                            (enabled ? 0u : 4u) |
                            (neonLight ? 8u : 0u) |
                            (((NSUInteger)theme) << 4);

    UIScreen *screen = sw.window.screen ?: [UIScreen mainScreen];
    CGFloat scale = MAX(screen.scale, 2.0);
    // 1.9.9：overlay 必须仍在层树上、且恰好 5 个子层
    // （backing/track/day/orbit/knob）才算有效。
    // 闹钟编辑页高频复用开关时，曾出现关联对象仍在但子层树被改动的竞态，
    // 旧代码 overlay.sublayers[1] 越界直接 SIGSEGV。结构不符一律视为未挂载，
    // 后面会走重建路径，绝不越界。
    BOOL overlayValid = (overlay != nil && overlay.sublayers.count == 5);
    BOOL attached = overlayValid && (overlay.superlayer == sw.layer);
    BOOL sameGeometry = attached &&
                        CGRectEqualToRect(overlay.frame, bounds) &&
                        overlay.contentsScale == scale;

    // ── 2.6.7：只比「这一个开关自己现在的样子」 ──────────────────
    // 之前几版在这里维护「行身份 / 触摸令牌 / 程序式标记」三套状态，
    // 目的都是猜「这次变化该不该播动画」。动画已经整段停用，这三套状态
    // 就只剩下制造错判的作用（令牌认错行 = 别的开关跟着动）。
    //
    // 现在判据退化成一句话：overlay 上画的东西，和此刻的
    //   「开/关 + 语言方向 + 可用 + 主题 + 尺寸 + 缩放」是否完全一致。
    // 一致就什么都不用做；不一致就照着当前值重画 —— 屏幕上永远不会
    // 出现「这一行显示着上一行的状态」。
    NSNumber *prev = objc_getAssociatedObject(sw, &kLKSAppearanceKey);
    NSUInteger fingerprint = appearance;
    fingerprint = fingerprint * 131u + (NSUInteger)lround(bounds.size.width * 100.0);
    fingerprint = fingerprint * 131u + (NSUInteger)lround(bounds.size.height * 100.0);
    fingerprint = fingerprint * 131u + (NSUInteger)lround(scale * 100.0);

    if (sameGeometry && prev && prev.unsignedIntegerValue == fingerprint) {
        return;   // 外观与几何都没变，短路（滚动时每帧都走这条）
    }
    // 只有真的要画了才去算行号：LKSRowKeyOf 要遍历父视图并格式化字符串，
    // 放进每帧都走的热路径纯属浪费（它现在只服务于日志）。
    BOOL userTouched = LKSHasTouchToken(sw);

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

    // 2.2.1：主题层只做即时状态同步，不再创建任何自定义 CA 动画。
    // UISwitch 本身已经负责点击反馈；额外动画会在列表复用时串到其它开关，
    // 造成“动一个，全部跟着动”的观感。这里始终直接更新模型层。
    //
    // 2.4.5 起改成「只在用户真的切换状态时」补一段短动画：
    //   旧做法是关掉全部隐式动画后直接把 model 值改掉，视觉上滑块和底色
    //   是「啪」一下跳过去的，和系统原生滑块不同步，看起来就是卡。
    //   现在只对「上一个外观存在、几何没变、只有开/关位变了」这一种情况，
    //   给单个 layer 挂显式 CABasicAnimation（不碰 CATransaction 全局，
    //   也就不会串到列表里的其它开关）。
    // 2.4.7：只有「用户亲手点过、且刚刚点过」的开关才允许播过渡动画。
    //
    // 2.4.5 的判断只看「开/关位变了」，于是时钟的闹钟编辑页一切换闹钟，
    // 整表 reload，每个可见 UISwitch 都会收到一次程序式 setOn:，
    // 每个都满足「开/关位变了」→ 整屏滑块一起滑，这就是「闹钟连动」。
    // valueChanged 只在真实点击时发出，用它打时间戳做门控，
    // 程序式改状态（cell 复用、reload、代码 setOn:）一律直接落位。
    // 2.5.0：动画许可来自「一次性令牌 + 容器身份」两道闸。
    //   令牌由 beginTrackingWithTouch: 写入、带目标开关位、取用即焚；
    //   容器身份在函数开头已经校验过，复用过的实例连 prev 都被清掉了。
    // 任何程序式 setOn:（reload、cell 配置、代码改值）两条闸都过不去。
    // 2.6.3：状态迁移的那段 0.26s 过渡整段停用。
    //
    // 三轮修补（实例级令牌 → 行级令牌 → 程序式标记）都只是把「串到别的行」
    // 的概率压小，没有把它变成不可能：只要某个 layer 上挂了 from→to 的插值，
    // UITableView 复用的一瞬间就有机会把「上一行的状态」插到「这一行」身上。
    // 而开关跟不跟手，并不靠这段过渡 —— LKSPlayPressPulse 的压扁 + 变透是
    // 立即回弹的，作用在被点那颗球上，不涉及任何状态迁移，天然不会跨行。
    //
    // 所以回到 2.2.1 的策略：每次绘制都直接落最终状态，屏幕上的每一帧都是
    // 「当前状态的正确渲染」，联动的物理基础就不存在了。
    // 3.3.1：碗中星野恢复过渡。它的动效不是「滑过去」，而是「先胀起来、
    // 再弹回来、最后长尾吸附」，就算极端情况下这一下动画串到相邻一行，
    // 那一行也只是弹一下，不会出现「球按别的行的方向滑走」那种错乱。
    // 其它主题继续直接落位，保持 3.3.0 之前验证过的观感。
    // 3.8.0：所有主题都允许过渡动画（仍然只在「用户亲手点的这一行 + 几何没变」
    // 两道闸都通过时放行），只是各主题的节奏不同：
    //   · 碗中星野 / 晴雨凝珠：沿用各自的果冻 / Q 弹动画；
    //   · 日蚀：0.95s 慢滑 + 环外亮晕与日月底色在中段翻；
    //   · 其余主题：0.75s 对称缓入缓出的慢滑 + 底色交叉淡入。
    BOOL animateShift = (userTouched && sameGeometry);
    if (!animateShift) (void)userTouched;   // 令牌仍然消费掉（取用即焚）

    CGFloat w = bounds.size.width;
    CGFloat h = bounds.size.height;
    // 滑块直径取高度的 0.82（原生 UISwitch 约 0.77）。1.8.0 取 0.94，
    // 半径几乎等于半个高度，贴边太近，配合圆角裁切就会被啃掉。
    // 半透简约例外：视频里这颗珠子明显更小（约为轨道高的 0.67），
    // 上下要留出空隙让嵌进边缘的牙列露出来，所以单独取 0.733
    // （纹理里圆只占 22/24，0.733 * 22/24 * 31 ≈ 20.8 点，正好是 0.67 倍）。
    // 滑块直径系数统一由渲染器的注册表给出，预览图和真机永远一致。
    CGFloat side = h * [LKSThemeRenderer knobScaleForTheme:theme];
    // 晴云星月取 0.781：设计稿里滑块圆直径是 22.2/31，而纹理里圆只占 22/24，
    // 所以纹理边长 = 22.2 * 24/22 / 31 ≈ 0.781。用 0.82 的话月牙会比稿子胖一圈。
    // 昼夜琉璃取 1.091：2.4.6 起玻璃珠与轨道等高（31/31），同样按 24/22 换算。
    // 30.5 时球外会露出 0.25 的轨道色，缩小后就是球边那条细线。
    CGFloat endX = (on != rtl) ? (w - h / 2.0) : (h / 2.0);

    // 星轨漫游的球比常规主题更靠近两端：原型里关态球心 12.9、开态 36.6
    // （按 51 x 31 的开关写）。系统默认的 15.5 / 35.5 会让关态球压到胶囊
    // 左内壁、开态球离右内壁太近，三条轨道就没有伸展的空间了。
    if (theme == LKSThemeOrbit) {
        CGFloat s = h / 31.0;
        CGFloat cx = (on ? 36.6 : 12.9) * s;
        endX = rtl ? (w - cx) : cx;
    }
    // 3.8.1：日蚀的开/关视觉对调 —— 打开是夜幕（圆环停在右侧罩住月亮），
    // 关闭才是日光（圆环在左侧罩住太阳），所以「开在右」与系统默认一致；
    // 这里仍显式写出，RTL 下按镜像规则同步。
    if (theme == LKSThemeEclipse) {
        endX = (on != rtl) ? (w - h / 2.0) : (h / 2.0);
    }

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
    // 这里也不会越界；拿不到五层就直接返回（等下一次布局再试）。
    NSArray<CALayer *> *subs = overlay.sublayers;
    if (subs.count != 5) {
        // 3.7.2：这里必须先把事务收尾。begin 之后不带 commit 就 return，
        // disableActions=YES 会留在 CATransaction 栈上，当前 runloop 里
        // 之后所有的 layer 变更统统丢掉动画 —— UIKit 的 push/pop 首当其冲。
        [CATransaction commit];
        return;
    }
    CAGradientLayer *backing = (CAGradientLayer *)subs[0];
    CALayer *track   = subs[1];
    CALayer *day     = subs[2];
    CALayer *orbit   = subs[3];
    CALayer *knob    = subs[4];

    // 0) 衬底：比纹理大 0.75pt 的胶囊。纹理是圆角裁好的，圆角外透明，
    //    底下系统轨道的边缘抗锯齿会从那圈透明里透出来 —— 半透简约的白色牙列
    //    贴着边缘就显成一圈淡蓝描边，昼夜琉璃开态则沿上下边透出一条绿线。
    //    衬底只放大自己，纹理尺寸不动，齿形和图案仍然像素对齐。
    //    纯色轨道填纯色；渐变轨道（昼夜琉璃）填同端点渐变，避免圆角外色差。
    CGFloat over = 0.75;
    backing.frame = CGRectMake(-over, -over, w + over * 2.0, h + over * 2.0);
    backing.cornerRadius = (h + over * 2.0) / 2.0;
    backing.contentsScale = scale;

    NSArray<UIColor *> *backingGrad = [LKSThemeRenderer backingGradientForTheme:theme on:on];
    UIColor *backingColor = backingGrad ? nil : [LKSThemeRenderer backingColorForTheme:theme on:on];
    // 星轨漫游的胶囊里没有填充，衬底必须等于宿主背景：不垫这一层，系统原生
    // 轨道的绿/灰就会从胶囊里整片透出来。取最近的 opaque 背景色，找不到按外观给黑白。
    if (!backingGrad && theme == LKSThemeOrbit) {
        backingColor = LKSBackdropColorNear(sw.superview ?: sw);
    }
    backing.hidden = (backingGrad.count != 2 && backingColor == nil);
    if (backingGrad.count == 2) {
        NSArray *colors = @[ (__bridge id)backingGrad[0].CGColor,
                             (__bridge id)backingGrad[1].CGColor ];
        // 布局调用很频繁（滚动、键盘弹出都会走），颜色没变就不重设：
        // CAGradientLayer 每次 setColors 都会重建一张渐变位图。
        BOOL same = backing.colors.count == 2
            && CFEqual((__bridge CFTypeRef)backing.colors[0], (__bridge CFTypeRef)colors[0])
            && CFEqual((__bridge CFTypeRef)backing.colors[1], (__bridge CFTypeRef)colors[1]);
        if (!same) {
            backing.colors = colors;
            backing.locations = @[ @0.0, @1.0 ];
        }
        backing.backgroundColor = nil;
    } else {
        if (backing.colors.count != 0) backing.colors = nil;
        backing.backgroundColor = backingColor.CGColor;
    }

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
    // 记下这一帧之前 day 的可见度：星轨漫游用它判断「是不是真的从关到开」，
    // 只在这种时候播一次入场动画，滚动重绘不会一遍遍弹。
    CGFloat prevDayOpacity = day.opacity;
    if (animateShift) {
        // 每次真正播动画都留一行：不同设备上若再出现「点一个、另一个滑」，
        // 直接看日志里这几行的 row 是不是同一个，就能判断令牌有没有绑错行。
        NSString *rowKey = LKSRowKeyOf(sw);
        LKSLog("shift prog=%s row=%s on=%d",
               getprogname(), rowKey.UTF8String ?: "?", (int)on);
        // 底色交叉淡入：day 是开态整张纹理，把它从 0 淡到 1 就等于做了
        // 一次颜色过渡，比直接换图柔和得多。显式动画不受 disableActions 影响。
        CGFloat fromOpacity = day.opacity;
        day.opacity = on ? 1.0f : 0.0f;
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @(fromOpacity);
        fade.toValue = @(day.opacity);
        // 碗中星野的底色 0.38s 翻完，正好在球开始回弹的时候稳住；
        // 晴雨凝珠只给 0.08s：两态的字在胶囊两端，叠影时间必须比球
        // 滑过一端的还短，否则会看到两个词一起挂在轨道上。
        CFTimeInterval fadeDur = kLKSShiftDuration;
        if (theme == LKSThemePikaBowl) {
            fadeDur = 0.38;
        } else if (theme == LKSThemeGlassWeather) {
            // 0.08s：两个词分处两端，day 每多透明一帧就多一帧「Sunny 和
            // Rainy 同框」。球本身正在动、会压掉一部分字，交叉只要一瞬，
            // 眼睛就当它是球滚过去时换的字；拖到 0.2s 以上就变成脏叠影。
            fadeDur = 0.08;
            fade.timingFunction =
                [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        } else if (theme == LKSThemeEclipse) {
            // 日蚀：先让圆环滑出去，滑到 18% 处底色与日月才开始翻，
            // 过半时正好翻到中间，收尾时稳住 —— 和预览里的节奏一致。
            fadeDur = kLKSEclipseDuration * 0.56;
            fade.beginTime = CACurrentMediaTime() + kLKSEclipseDuration * 0.18;
            fade.fillMode = kCAFillModeBackwards;
            fade.timingFunction = LKSGlideTiming();
        } else {
            // 其余主题：慢滑期间同步交叉淡入，时长取滑行的 0.62 倍，
            // 球到位前底色已经翻完，不会出现「球停了颜色才慢慢变」。
            fadeDur = kLKSGlideDuration * 0.62;
            fade.timingFunction = LKSGlideTiming();
        }
        fade.duration = fadeDur;
        if (!fade.timingFunction) fade.timingFunction = LKSShiftTiming();
        [day addAnimation:fade forKey:@"lks.fade"];
    } else {
        day.opacity = on ? 1.0f : 0.0f;
        // 摘掉上一次没播完的淡入。残留动画会在 cell 复用后继续跑，
        // 把新开关的底色从错误的方向淡进来。
        [day removeAnimationForKey:@"lks.fade"];
    }

    // 换图之前先记住球原来停在哪，位移关键帧要从那儿起步。
    CGPoint fromCenter = knob.position;
    BOOL willMorph = (animateShift && haveTexture);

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
    // 晴雨凝珠的球跟着状态换边：关在左（Rainy），开在右（Sunny）。
    // 文案同时换到另一头，所以球滑过去的时候压不到字。
    knob.position = CGPointMake(endX, h / 2.0);

    // 日蚀的环外亮晕：日光态（关）亮、夜幕态（开）暗。做在 layer 的 shadow
    // 上而不是烘焙进 24pt 纹理 —— 纹理边缘只有 1pt 余量，晕不开；shadow 会
    // 跟着环一起滑。其它主题（包括刚从日蚀切走时）一律清掉，避免残留暖光。
    BOOL eclipseShift = (theme == LKSThemeEclipse) && willMorph;
    const BOOL eclipseDay = !on;   // 3.8.1：日光态 = 开关关闭
    [knob removeAnimationForKey:@"lks.eclipseGlow"];
    [knob removeAnimationForKey:@"lks.eclipseShadow"];
    if (theme == LKSThemeEclipse) {
        knob.shadowColor = [UIColor colorWithRed:255.0 / 255.0
                                            green:236.0 / 255.0
                                             blue:200.0 / 255.0
                                            alpha:1.0].CGColor;
        knob.shadowOffset = CGSizeZero;
        knob.shadowRadius = eclipseDay ? 2.4 : 1.4;
        CGFloat toShadow = eclipseDay ? 0.55 : 0.10;
        if (eclipseShift) {
            // 亮晕慢慢亮起来（或暗下去），不是一点就跳。
            CABasicAnimation *sh =
                [CABasicAnimation animationWithKeyPath:@"shadowOpacity"];
            sh.fromValue = @(eclipseDay ? 0.08 : 0.50);
            sh.toValue = @(toShadow);
            sh.duration = kLKSEclipseDuration * 0.58;
            sh.timingFunction = LKSShiftTiming();
            [knob addAnimation:sh forKey:@"lks.eclipseShadow"];

            // 圆环纹理在点击瞬间已经换成新态，硬切会很利；用一圈「暗→亮→稳」
            // 的透明度关键帧把换图的缝糊住，观感和预览里环色中段渐亮一致。
            CAKeyframeAnimation *glow =
                [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
            glow.values = @[ @(knob.opacity),
                             @(knob.opacity * 0.42),
                             @(knob.opacity) ];
            glow.keyTimes = @[ @0.0, @0.34, @0.74 ];
            glow.duration = kLKSEclipseDuration;
            glow.timingFunction =
                [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [knob addAnimation:glow forKey:@"lks.eclipseGlow"];
        }
        knob.shadowOpacity = toShadow;
    } else {
        if (knob.shadowOpacity != 0.0f) {
            knob.shadowOpacity = 0.0f;
            knob.shadowRadius = 0.0;
            knob.shadowColor = nil;
        }
    }

    BOOL weatherShift = (theme == LKSThemeGlassWeather) && willMorph;
    BOOL pikaShift = (theme == LKSThemePikaBowl) && willMorph;
    if (weatherShift) {
        // 位移带 8% 过冲 + 沿运动方向的拉伸/落地压扁，两者同时起步、同时收尾。
        if (!CGPointEqualToPoint(fromCenter, knob.position)) {
            [knob addAnimation:LKSWeatherShiftAnimation(fromCenter, knob.position)
                        forKey:@"lks.shift"];
        }
        LKSPlayWeatherJelly(knob, knob.opacity);
    } else if (pikaShift && !CGPointEqualToPoint(fromCenter, knob.position)) {
        // 碗中星野：球一边缩一边被甩到终点，两段动画同时起步、同时收尾。
        // 不叠残影层 —— 灰影会一直压着轨道，实机上比硬切脏得多。
        [knob addAnimation:LKSJellyShiftAnimation(fromCenter, knob.position)
                    forKey:@"lks.shift"];
        LKSPlayJellyPop(knob, knob.opacity);
    } else if (willMorph && !CGPointEqualToPoint(fromCenter, knob.position)) {
        // 3.8.0：其余所有主题统一走慢滑 —— 日蚀 0.95s，别的主题 0.75s，
        // 同一条对称 ease-in-out 曲线。显式动画不受 disableActions 影响。
        CFTimeInterval glide = (theme == LKSThemeEclipse)
                                   ? kLKSEclipseDuration : kLKSGlideDuration;
        [knob addAnimation:LKSGlideShiftAnimation(fromCenter, knob.position, glide)
                    forKey:@"lks.shift"];
    } else {
        // 非用户触发的落位：摘掉残留的位移、按压和弹性动画。
        // 上一颗球的 lks.shift 还挂在 layer 上时，cell 被复用给另一行，
        // 动画会按旧终点把球拖过去 —— 看上去就像别的开关也被人点了。
        [knob removeAnimationForKey:@"lks.shift"];
        [knob removeAnimationForKey:@"lks.press"];
        [knob removeAnimationForKey:@"lks.pressDim"];
        [knob removeAnimationForKey:@"lks.jelly"];
        [knob removeAnimationForKey:@"lks.jellyDim"];
        knob.transform = CATransform3DIdentity;
    }
    LKSUpdateSharinganTomoe(knob, theme, side, haveTexture);
    LKSUpdateCelestialEffects(knob, theme, side, haveTexture, on);
    // 晴雨凝珠：太阳光芒常转、雨天持续落雨。两套动效都挂在 knob 子层，
    // 只在球真的在屏上时跑；换主题/换状态时在这里统一摘挂。
    LKSUpdateWeatherEffects(knob, theme, side, haveTexture, on);
    // 月夜·中秋：月球表面的斑纹 30 秒滚一圈。两态都在转 ——
    // 关掉时月亮仍然挂在天上，这正是这个主题的表达。
    LKSUpdateMidAutumnMoon(knob, theme, side, haveTexture);
    // 星轨漫游：三条轨道 42 秒自转、卫星 7 秒公转。挂在 overlay 的
    // lks.orbit 容器里（day 之上、knob 之下），轨道才能从球后面穿过去。
    LKSUpdateOrbit(orbit, h, endX, theme, on, neonLight,
                   (prevDayOpacity < 0.5 && on));
    overlay.opacity = enabled ? 1.0f : 0.85f;
    // iOS 16 的 UISwitch 会在自己的 layer 里放内部视图层，个别界面
    // （时钟的闹钟编辑页就是）会把这些层插到最上面。zPosition 是同层
    // 渲染排序键，给一个足够大的值即可稳定压住原生内容，不用反复改层树。
    overlay.zPosition = 10000.0;

    if (!attached) [sw.layer addSublayer:overlay];
    [CATransaction commit];

    LKS_LOG_ONCE(draw, "draw prog=%s bounds=%.0fx%.0f theme=%ld on=%d scale=%.1f",
                 getprogname(), w, h, (long)theme, (int)on, scale);
    LKSTrace("draw p=%s row=%s on=%d touch=%d",
             getprogname(), LKSRowKeyOf(sw).UTF8String ?: "?", (int)on, (int)userTouched);

    objc_setAssociatedObject(sw, &kLKSAppearanceKey, @(fingerprint),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // 2.6.7：不再有任何令牌/身份状态需要收拾，指纹就是全部状态。

    // 4 = 成功绘制了一个主题开关（本进程确实生效了）。
    LKSReportStage(4, (int)gLKSEnabled, (long)theme);
}

#pragma mark - 转场保护（3.7.2）
//
//  现象：主题列表页点返回（或侧滑返回）时，页面没有横向滑出，而是「滑到一
//  半就原地淡出」，设置页从下面透上来。系统自带的 push 是正常的 —— 只有
//  pop 不对，因为 pop 要拿「即将消失的那一页」去做整页快照。
//
//  两条都会让这次快照失败、转场被 UIKit 降级成 cross-dissolve：
//    1) 层树上挂着 repeatCount = FLT_MAX 的动画（勾玉 30s、太阳 9s、雨滴
//       0.86s 全在这条链上，挂在每个可见开关的 knob 子层里）；
//    2) 转场每一帧都同步重绘，把主线程占住，动画帧被挤掉。
//
//  所以 pop 期间整段停工：摘掉无限动画、跳过重绘。0.35 秒里勾玉停转、
//  雨滴停落，肉眼看不出来；换回来的是横滑恢复正常。

/// 定义在本段之后的主绘制入口。必须先声明：下面的恢复逻辑要调用它，
/// 而 C99 起「隐式函数声明」在新版 clang 里是错误（不是警告），
/// 少了这一行 Xcode 会直接以 exit 1 中止编译。
static void LKSScheduleSwitch(UISwitch *sw);

/// 找出这个视图所属的控制器。UISwitch 的 nextResponder 链依次是
/// 复用容器 → cell → tableView → VC.view → VC，深度不过五六层。
static UIViewController *LKSViewControllerOf(UIView *v) {
    UIResponder *r = v.nextResponder;
    while (r) {
        if ([r isKindOfClass:[UIViewController class]]) return (UIViewController *)r;
        r = r.nextResponder;
    }
    return nil;
}

/// 页面是否正在被弹走。两个判据都是公开属性，转场全程有效：
///   movingFromParentViewController —— pop / 侧滑返回
///   beingDismissed                 —— modal 关闭
/// push 时新页面是 movingToParentViewController，这里返回 NO，照常绘制，
/// 不会闪原生外观。
///
/// 3.7.4：这里必须写完整的属性名。iOS 的属性叫 movingFromParentViewController
/// （getter 是 isMovingFromParentViewController），写成 isMovingFromParent 在
/// iOS 18.5 SDK 下是硬编译错误 —— 3.7.2 / 3.7.3 就是死在这一行上。
static BOOL LKSIsLeavingScreen(UIView *v) {
    UIViewController *vc = LKSViewControllerOf(v);
    if (!vc) return NO;
    if (vc.movingFromParentViewController) return YES;
    if (vc.beingDismissed) return YES;
    return NO;
}

/// 摘掉所有无限循环动画（只摘这几个 key，点的按压/切换动画不受影响）。
static void LKSStripLoopAnimations(CALayer *layer) {
    if (!layer) return;
    static NSString *const keys[] = {
        @"lks.spin", @"lks.spinGlass",
        @"lks.sunspin", @"lks.sunglow",
        @"lks.rainfall", @"lks.rainfade", @"lks.twinkle",
        @"lks.moonspin",
        // 星轨漫游：两条常驻循环（轨道自转 / 卫星公转）。转场快照时
        // 它们还在跑的话，pop 出来的那张图会带着半个轨道的残影。
        @"lks.orbitSpin", @"lks.orbitSatGo",
    };
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        [layer removeAnimationForKey:keys[i]];
    }
    for (CALayer *sub in layer.sublayers.copy) LKSStripLoopAnimations(sub);
}

/// 侧滑返回中途松手（转场被取消）时，页面还在，得把动画重新挂回去。
/// 用关联对象去重：转场里 layoutSubviews 会跑几十次，不能排几十个任务。
static void LKSScheduleResumeAfterTransition(UISwitch *sw) {
    static char kResumeKey;
    if (objc_getAssociatedObject(sw, &kResumeKey)) return;
    objc_setAssociatedObject(sw, &kResumeKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UISwitch *weakSw = sw;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UISwitch *s = weakSw;
        if (!s) return;
        objc_setAssociatedObject(s, &kResumeKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!s.window || LKSIsLeavingScreen(s)) return;
        // 清掉指纹，强制下一帧重画 —— 顺便把摘掉的循环动画挂回去。
        objc_setAssociatedObject(s, &kLKSAppearanceKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        LKSScheduleSwitch(s);
    });
}

#pragma mark - 绘制入口（主线程同步，指纹短路）

/// 2.6.7：同步绘制，不再有任何延迟队列。
///
/// 之前那条「80ms 合并」是所有联动的最后一块拼图：cell 被复用的瞬间，
/// 新行会先显示几十毫秒上一行的画面；如果这个实例又从屏幕上被摘下，
/// 排队的任务还会把「已经不属于这一行」的状态补画上去。
/// 只要绘制是延时的，就永远存在「画面和这一行的值对不上」的时间窗。
///
/// 现在的代价是一次多余的调用，收益是屏幕上每一帧都只能是当前值。
/// 真正的短路交给 LKSDrawSwitch 里的指纹：几何和状态都没变时立刻返回，
/// 滚动过程里几乎不会产生任何实际绘制。
static void LKSScheduleSwitch(UISwitch *sw) {
    if (!NSThread.isMainThread) return;
    if (!sw.window) return;          // 不在窗口上就没有可见性，不画
    // 3.7.2：页面正在被弹出时彻底停工（见下方 LKSIsLeavingScreen 的注释）。
    if (LKSIsLeavingScreen(sw)) {
        CALayer *ov = objc_getAssociatedObject(sw, &kLKSOverlayKey);
        if (ov) LKSStripLoopAnimations(ov);
        LKSScheduleResumeAfterTransition(sw);
        return;
    }
    // 重入保护：绘制过程中若又触发一次布局（极端情况），直接忽略内层。
    static BOOL inDraw = NO;
    if (inDraw) return;
    inDraw = YES;
    if (gLKSVisible) [gLKSVisible addObject:sw];
    LKSDrawSwitch(sw);
    inDraw = NO;
}

#pragma mark - valueChanged target（用户在开关上点一下也会触发重绘）

static void LKSActionValueChanged(UISwitch *sw, __unused SEL selector, __unused id sender) {
    if (!NSThread.isMainThread || !sw.window) return;
    // 这里不再「补」令牌。2.4.8 曾用 isHighlighted 兜底，但 reload 时
    // 复用中的 cell 可能还留着 highlighted，补出来的令牌 want 恰好等于
    // 当前值，于是照样放行动画 —— 兜底本身就是一条漏路。
    // UISwitch 的点击必然经过 UIControl 的 beginTracking，令牌不会缺。
    // 宁可某些极端情况少一次动画，也不要再串到别人身上。
    //
    // 昼夜琉璃：给玻璃球一次压扁 + 变透的点击反馈。
    if (LKSHasTouchToken(sw)) LKSPlayPressPulse(sw);
    LKSScheduleSwitch(sw);
}

static void LKSEnsureActionTarget(UISwitch *sw, SEL action) {
    if (!action) return;
    if (objc_getAssociatedObject(sw, &kLKSActionKey)) return;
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
static BOOL (*gOrigBeginTracking)(UIControl *, SEL, UITouch *, UIEvent *);
static void (*gOrigEndTracking)(UIControl *, SEL, UITouch *, UIEvent *);

static SEL gLKSValueChangedSelector;

/// UIControl 收到手指按下的入口。只有这里写时间戳，才能把「用户真的在
/// 点这个开关」和「App 自己在改状态」区分开 —— 后者（cell 复用、reload、
/// 代码 setOn:）不会经过 tracking，也就永远拿不到动画许可。
static BOOL LKSBeginTracking(UIControl *control, SEL selector, UITouch *touch, UIEvent *event) {
    BOOL result = gOrigBeginTracking ? gOrigBeginTracking(control, selector, touch, event) : NO;
    if (NSThread.isMainThread && [control isKindOfClass:[UISwitch class]]) {
        // 参数类型是 UIControl（hook 的签名），isOn 只存在于 UISwitch 上，
        // 所以必须先落到具体类型再取属性，否则 clang 直接报错。
        UISwitch *sw = (UISwitch *)control;
        // 按下那一刻值还没翻，目标位就是「取反」。
        LKSSetTouchToken(sw, !sw.isOn);
    }
    return result;
}

/// 松手时用「实际落定的值」覆盖目标位，并把时刻刷新一次：
/// 长按超过令牌有效期再松手，也还算「刚被点过」。
static void LKSEndTracking(UIControl *control, SEL selector, UITouch *touch, UIEvent *event) {
    if (gOrigEndTracking) gOrigEndTracking(control, selector, touch, event);
    if (NSThread.isMainThread && [control isKindOfClass:[UISwitch class]]) {
        UISwitch *sw = (UISwitch *)control;
        // 只有「还在同一行」时才用最终值刷新令牌。
        // 长按期间列表若已经 reload、实例被搬走，这里就什么都不写，
        // 绝不能把令牌改挂到它现在所在的那一行上。
        if (LKSHasTouchToken(sw)) LKSSetTouchToken(sw, sw.isOn);
    }
}

static void LKSLayoutSubviews(UISwitch *sw, SEL selector) {
    if (gOrigLayoutSubviews) gOrigLayoutSubviews(sw, selector);
    // 1.9.9：只处理真正在 window 上的开关。
    // superview 判据会让 offscreen/复用中的开关也进绘制队列，是卡顿主因。
    if (!NSThread.isMainThread || !sw.window) return;
    // 每次布局都校正一次：这是主题层尺寸永远正确、确实可见的命脉。
    LKSEnsureActionTarget(sw, gLKSValueChangedSelector);
    // 复用后 bounds 一定变 → 指纹必然不匹配 → 这一帧当场重画。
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
            // 3.7.2：摘层同样包进禁用隐式动画的事务。
            // 裸 removeFromSuperlayer 会带一次 0.25s 的隐式过渡，
            // 页面的最后一帧就挂着一层「正在淡出的主题层」。
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            LKSStripLoopAnimations(overlay);
            [overlay removeFromSuperlayer];
            [CATransaction commit];
            objc_setAssociatedObject(sw, &kLKSOverlayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(sw, &kLKSAppearanceKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(sw, &kLKSTouchTokenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
}

static void LKSSetOn(UISwitch *sw, SEL selector, BOOL on) {
    BOOL wasOn = sw.isOn;
    BOOL changed = NSThread.isMainThread && sw.window && (wasOn != on);
    BOOL touched = NSThread.isMainThread && LKSHasTouchToken(sw);
    if (gOrigSetOn) gOrigSetOn(sw, selector, on);
    if (changed) {
        LKSTrace("seton p=%s row=%s %d->%d touch=%d anim=0",
                 getprogname(), LKSRowKeyOf(sw).UTF8String ?: "?",
                 (int)wasOn, (int)on, (int)touched);
    }
    // 2.6.7：无论这次 setOn: 有没有改变值，都再对一次指纹。
    // 值没变但 cell 被复用到另一行时，几何变了，照样要重画。
    LKSScheduleSwitch(sw);
}

static void LKSSetOnAnimated(UISwitch *sw, SEL selector, BOOL on, BOOL animated) {
    BOOL wasOn = sw.isOn;
    BOOL changed = NSThread.isMainThread && sw.window && (wasOn != on);
    BOOL touched = NSThread.isMainThread && LKSHasTouchToken(sw);
    // 2.6.5：animated 一律传 NO。
    //
    // 2.6.4 曾经把原生子视图 hidden 掉去挡这颗系统滑块，结果整个开关
    // 都按不动了 —— UISwitch 的触摸跟踪跟内部视图绑在一起，动它等于
    // 把交互一起关掉。这条思路是死路，撤回。
    //
    // 真正的解法是让系统那份滑动**根本不发生**：只要 animated 恒为 NO，
    // 原生白球就不会在半透明玻璃底下横穿过去，也就没有「旁边那个也在动」
    // 的画面。开关的观感本来就由我们的 overlay 决定（2.6.3 起直接落位），
    // 这里传 NO 不会让手感更差。
    if (changed) {
        LKSTrace("seton p=%s row=%s %d->%d touch=%d anim=%d",
                 getprogname(), LKSRowKeyOf(sw).UTF8String ?: "?",
                 (int)wasOn, (int)on, (int)touched, (int)animated);
    }
    (void)animated;
    if (gOrigSetOnAnimated) gOrigSetOnAnimated(sw, selector, on, NO);
    LKSScheduleSwitch(sw);
}

/// 2.6.7 血泪教训：私有通道 -[UISwitch setOn:animated:notifyingVisualElement:]
/// **绝对不要 hook**。
///
/// 2.6.5 为了把 animated 也压成 NO，按「第 5 个参数是对象」声明并代转：
///     (UISwitch *sw, SEL, BOOL on, BOOL animated, id element)
/// 结果第 5 个参数在真机上其实是 BOOL（值为 1）。ARC 在函数入口对
/// id 形参插了一句 objc_retain(element)，于是 objc_retain(0x1) —— SIGSEGV，
/// 地址 0x0000000000000001，任何一创建开关的 App 一打开就闪退。
/// 闪退栈：objc_retain ← LowKeySwitch ← 业务 cellForRow / 通知回调。
///
/// 公开的 setOn: / setOn:animated: 已经覆盖了所有我们能安全介入的时机，
/// 私有方法签名不可知，不碰。想再压原生动画，只能换别的思路。
/// （这里保留函数式说明，不保留代码，避免以后有人手滑加回来。）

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

#pragma mark - Darwin 通知（单条跨进程广播）

static void LKSReloadOnMain(__unused void *context) {
    // 本进程缓存的是上一次读到的整份 domain，设置页在别的进程写盘，
    // 所以收到广播必须先丢缓存，再重读才能拿到新主题。
    LKSPrefsInvalidateCache();
    gLKSPrefsLoaded = NO;
    LKSEnsurePrefs();
    // 没有开关的进程（backupd / sysdiagnose / gamecontrollerd 这类常驻守护）
    // 只需要丢掉缓存，不必每次广播都写一行盘。旧写法在切主题时能刷出
    // 上千行日志，每条都是一次 open/write/close。
    NSUInteger visible = gLKSVisible.count;
    if (visible == 0) {
        // 没有开关的进程只负责把散落的沙盒日志收一下（仅 SpringBoard 生效）。
        LKSScheduleHarvest();
        return;
    }
    if (!kLKSQuietMode) {
        LKSLog("reload prog=%s enabled=%d theme=%ld switches=%lu",
               getprogname(), (int)gLKSEnabled, (long)gLKSTheme, (unsigned long)visible);
    }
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
                                    (__bridge CFStringRef)LKSPrefsNotifyName(),
                                    NULL, CFNotificationSuspensionBehaviorCoalesce);
}

#pragma mark - 安装（异步到主队列再装 hook）
//
//  关键：dylib 被 substrate 注入时 UIKit 通常还没加载完，此刻
//  objc_getClass("UISwitch") 会返回 nil。1.6.0~1.7.x 用同步 constructor
//  直接装 hook，正是因此一个都没装上（=「开关完全不生效」的主因）。
//  constructor 只做 dispatch_async_f(main_q, ...)，等主队列跑起来、
//  UIKit 就绪后再装 hook。

static void LKSSetIMP(Class cls, SEL selector, IMP replacement, IMP *original) {
    Method m = class_getInstanceMethod(cls, selector);
    if (!m) return;
    // 替换顺序：先取 IMP（可能是从父类继承来的），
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
    // 2.6.7：幂等。hook 装第二遍时 class_addMethod 会失败，original 拿到的
    // 就是「我们自己的 replacement」，于是 gOrig* 指向自己 —— 一次调用
    // 变成无限自递归。以前没人检查过这件事，属于埋着的雷。
    static BOOL alreadyInstalled = NO;
    if (alreadyInstalled) return;
    alreadyInstalled = YES;

    gLKSAllowPrefsSink = YES;
    LKSGuardInit();
    Dl_info info = {0};
    const char *image = (dladdr((void *)&LKSInstallHooks, &info) && info.dli_fname)
                            ? info.dli_fname : "?";
    LKS_LOG_ONCE(ctor, "ctor prog=%s arch=%s v=%s image=%s", getprogname(), LKSArchName(), LKSVersionName(), image);
    Class cls = objc_getClass("UISwitch");
    LKS_LOG_ONCE(install, "install prog=%s UISwitch=%p", getprogname(), (__bridge void *)cls);

    if (!gLKSVisible) gLKSVisible = [NSHashTable weakObjectsHashTable];

    // 通知注册不依赖 UISwitch 是否存在，先做。这样即使类还没就绪，
    // 设置页改主题时本进程也能收到广播。
    LKSRegisterDarwinNotify();

    // 启动 3 秒后收一次沙盒日志（只有 SpringBoard 会真的干活，其余进程秒退）。
    // 放到延迟队列里做，绝不在 constructor 阶段碰文件系统。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        LKSHarvestSandboxLogs();
    });

    if (!cls) return;

    // 核心：hook layoutSubviews，持续校正几何。
    LKSSetIMP(cls, sel_registerName("layoutSubviews"),
              (IMP)LKSLayoutSubviews, (IMP *)&gOrigLayoutSubviews);

    // 触摸起点：动画许可的唯一来源（见 LKSBeginTracking 的注释）。
    LKSSetIMP(cls, sel_registerName("beginTrackingWithTouch:withEvent:"),
              (IMP)LKSBeginTracking, (IMP *)&gOrigBeginTracking);
    LKSSetIMP(cls, sel_registerName("endTrackingWithTouch:withEvent:"),
              (IMP)LKSEndTracking, (IMP *)&gOrigEndTracking);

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

    // 2.6.7：私有方法一律不 hook。上一版 hook 了
    // setOn:animated:notifyingVisualElement:，把 BOOL 参数当 id 交给 ARC，
    // 一个 objc_retain(0x1) 让所有带开关的 App 全部闪退。
    // 现在只挂 5 个公开方法 + 1 个自己加的 selector，全部签名确定。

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
    // 2.6.4：开机 45 秒后自动收一次沙盒日志。时钟这类进程写不进
    // /var/mobile/Library/Logs，只能落在自己容器的 Documents 里；以前要用户
    // 特意回设置页切一次主题才会汇总进来，现在正常用一会儿就会自己并好。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        LKSHarvestSandboxLogs();
    });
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
    LKSLog("load prog=%s arch=%s uid=%d v=%s", prog, LKSArchName(), (int)getuid(), LKSVersionName());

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
