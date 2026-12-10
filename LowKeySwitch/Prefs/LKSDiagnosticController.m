//
//  LKSDiagnosticController.m
//  低调开关 - 诊断报告页
//
//  1.9.6：把诊断做进设置面板。设置面板跑在 Preferences 进程（非沙盒、权限大），
//  它能读到全局日志文件，也能读到所有 App 通过 com.lowkeyswitch.probe 域
//  写下的日志（沙盒 App 写不进 /var/mobile/Library/Logs，但 cfprefsd 是全局的）。
//  用户在 App 内一键复制整份报告发回即可，不再依赖 Filza 导出（那只会拿到
//  ft=7 的路径引用卡片）。
//

#import "LKSDiagnosticController.h"
#import "LKSPrefs.h"
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#include <notify.h>

#define LKS_DIAG_VERSION @"2.1.0"

/// 读取某个进程的阶段状态（主 dylib LKSReportStage 写进 notifyd）。
/// 返回值：阶段码在 value 低 8 位；-1 表示该进程从未上报（没被注入）。
static NSInteger LKSStageForProcess(const char *prog, uint64_t *outState) {
    char name[256];
    snprintf(name, sizeof(name), "com.lowkeyswitch.diag.%s", prog);
    int token = -1;
    if (notify_register_check(name, &token) != NOTIFY_STATUS_OK || token < 0) return -1;
    uint64_t state = 0;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK) return -1;
    if (outState) *outState = state;
    return (NSInteger)(state & 0xff);
}

static NSString *LKSStageText(NSInteger stage, uint64_t state) {
    int enabled = (int)((state >> 8) & 0xff);
    NSInteger theme = (NSInteger)((state >> 16) & 0xffff) - 1;
    switch (stage) {
        case 0:  return @"0 · 从未上报";
        case 1:  return @"1 · dylib已加载,hook未装 ← 卡在这";
        case 2:  return @"2 · hook已装,未读到状态 ← 卡在这";
        case 3:  return [NSString stringWithFormat:@"3 · 读到状态 enabled=%d theme=%ld,未绘制 ← 卡在这", enabled, (long)theme];
        case 4:  return [NSString stringWithFormat:@"4 · 已绘制 enabled=%d theme=%ld ✓ 生效", enabled, (long)theme];
        default: return [NSString stringWithFormat:@"%ld · 未知", (long)stage];
    }
}

@interface LKSDiagnosticController ()
@property (nonatomic, strong) UITextView *textView;
@end

@implementation LKSDiagnosticController

- (NSString *)archName {
#if defined(__arm64e__)
    return @"arm64e";
#elif defined(__arm64__)
    return @"arm64";
#else
    return @"unknown";
#endif
}

/// 读一个日志文件的正文；若内容是 bplist（Filza 的路径引用卡片）则给出提示。
static NSString *LKSReadLogFile(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data || data.length == 0) return @"(文件不存在或为空)";
    const unsigned char *bytes = data.bytes;
    if (data.length >= 8 && memcmp(bytes, "bplist00", 8) == 0) {
        return @"(这是 Filza 生成的路径引用卡片，不是日志正文)";
    }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) return @"(无法解码为文本)";
    // 只留最后 6000 字符，避免报告过长。
    if (text.length > 6000) text = [text substringFromIndex:text.length - 6000];
    return text;
}

/// 从 com.lowkeyswitch.probe 域聚合所有进程写下的 log-* 键。
static NSString *LKSProbeDomainLogs(void) {
    CFDictionaryRef dict = CFPreferencesCopyMultiple(
        NULL, CFSTR("com.lowkeyswitch.probe"),
        kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    NSMutableString *out = [NSMutableString string];
    if (!dict) {
        [out appendString:@"(probe 域为空 —— 说明没有进程走过最后的偏好落盘通道)\n"];
        return out;
    }
    NSDictionary *d = (__bridge_transfer NSDictionary *)dict;
    NSArray *keys = [[d allKeys] sortedArrayUsingSelector:@selector(compare:)];
    if (keys.count == 0) {
        [out appendString:@"(probe 域没有任何键)\n"];
    }
    for (NSString *key in keys) {
        id value = d[key];
        [out appendFormat:@"----- %@ -----\n%@\n\n", key, value ?: @"(空)"];
    }
    return out;
}

/// 读某个偏好域原始键值，用于确认设置页写入是否真的落盘。
static NSString *LKSPrefsRawDomain(NSString *domain) {
    CFDictionaryRef dict = CFPreferencesCopyMultiple(
        NULL, (__bridge CFStringRef)domain,
        kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (!dict) return @"(读不到)";
    NSDictionary *d = (__bridge_transfer NSDictionary *)dict;
    if (d.count == 0) return @"(域为空 —— cfprefsd 里没有这个 domain)";
    return [d description];
}

- (NSString *)buildReport {
    NSMutableString *r = [NSMutableString string];

    [r appendString:@"===== 低调开关 诊断报告 =====\n"];
    [r appendFormat:@"生成时间: %@\n", [NSDate date]];
    [r appendFormat:@"版本: %@ (Preferences 进程, %@)\n\n", LKS_DIAG_VERSION, [self archName]];

    // 1. 设置面板自己读到的状态
    [r appendString:@"[1] 设置面板读到的偏好\n"];
    [r appendFormat:@"  enabled = %d\n", (int)LKSPrefsEnabled()];
    [r appendFormat:@"  theme   = %ld\n\n", (long)LKSPrefsTheme()];

    // 2. notify 状态通道（这是跨沙盒的关键）
    BOOL pubEnabled = NO;
    NSInteger pubTheme = -1;
    BOOL got = LKSPrefsCopyPublishedState(&pubEnabled, &pubTheme);
    [r appendString:@"[2] notify 状态通道 (com.lowkeyswitch.prefs.state)\n"];
    if (got) {
        [r appendFormat:@"  读取成功: enabled=%d theme=%ld\n", (int)pubEnabled, (long)pubTheme];
        [r appendString:@"  → 该状态存在 notifyd 里，沙盒 App 也能读到。\n"];
    } else {
        [r appendString:@"  读取失败 / 从未发布 (state=0)\n"];
        [r appendString:@"  → 若这里失败，说明设置页没发布成功，App 端必然读不到。\n"];
    }
    [r appendString:@"\n"];

    // 3. 偏好域原始内容
    [r appendString:@"[3] 偏好域原文 com.lowkeyswitch.prefs\n"];
    [r appendFormat:@"%@\n\n", LKSPrefsRawDomain(@"com.lowkeyswitch.prefs")];

    // 4. 全局日志正文
    [r appendString:@"[4] 全局日志 (Library/Logs)\n"];
    [r appendFormat:@"%@\n\n", LKSReadLogFile(@"/var/mobile/Library/Logs/LowKeySwitch.log")];

    [r appendString:@"[5] Documents 日志\n"];
    [r appendFormat:@"%@\n\n", LKSReadLogFile(@"/var/mobile/Documents/LowKeySwitch.log")];

    // 6. 各进程执行阶段（1.9.7 关键诊断）
    [r appendString:@"[6] 各进程执行阶段 (dylib加载→hook→读状态→绘制)\n"];
    static const char *const procs[] = {
        "MobileTimer",              // 时钟/闹钟（系统 App）
        "Preferences",              // 设置
        "WeChat", "WeChatAppEx",    // 微信
        "Quantumult X", "QuantumultX",
        "Safari", "MobileSafari",
        "Filza", "Sileo", "Zebra",
        "SpringBoard",
        NULL
    };
    for (const char *const *p = procs; *p; ++p) {
        uint64_t st = 0;
        NSInteger stage = LKSStageForProcess(*p, &st);
        [r appendFormat:@"  %-16s %@\n", *p, LKSStageText(stage, st)];
    }
    [r appendString:@"  说明: 0=该进程没被注入; 1=dylib进来了但hook没装; "
                    @"2=hook装了但没读到状态; 3=读到状态但没绘制; 4=已绘制生效。\n\n"];

    // 7. probe 域聚合日志
    [r appendString:@"[7] 各进程日志 (com.lowkeyswitch.probe 域聚合)\n"];
    [r appendFormat:@"%@\n", LKSProbeDomainLogs()];

    [r appendString:@"===== 报告结束 =====\n"];
    return r;
}

- (void)loadView {
    UIView *view = [[UIView alloc] initWithFrame:CGRectZero];
    view.backgroundColor = [UIColor systemGroupedBackgroundColor];

    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectZero];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.editable = NO;
    tv.selectable = YES;
    tv.font = [UIFont fontWithName:@"Menlo" size:11.0] ?: [UIFont systemFontOfSize:11.0];
    tv.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    tv.textColor = [UIColor labelColor];
    tv.layer.cornerRadius = 10.0;
    tv.clipsToBounds = YES;
    [view addSubview:tv];
    self.textView = tv;

    [NSLayoutConstraint activateConstraints:@[
        [tv.topAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.topAnchor constant:12],
        [tv.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:12],
        [tv.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-12],
        [tv.bottomAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.bottomAnchor constant:-12],
    ]];

    self.view = view;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"诊断报告";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;

    UIBarButtonItem *copy = [[UIBarButtonItem alloc] initWithTitle:@"复制"
                                                            style:UIBarButtonItemStyleDone
                                                           target:self
                                                           action:@selector(copyReport)];
    UIBarButtonItem *refresh = [[UIBarButtonItem alloc] initWithTitle:@"刷新"
                                                               style:UIBarButtonItemStylePlain
                                                              target:self
                                                              action:@selector(refreshReport)];
    self.navigationItem.rightBarButtonItems = @[ copy, refresh ];

    [self refreshReport];
}

- (void)refreshReport {
    self.textView.text = [self buildReport];
}

- (void)copyReport {
    [UIPasteboard generalPasteboard].string = self.textView.text ?: @"";

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已复制"
                                                                   message:@"整份诊断报告已复制到剪贴板，粘贴到微信/备忘录发回即可。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
