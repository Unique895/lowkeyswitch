//
//  LKSPrefs.h
//  低调开关 - 偏好读写（Tweak 与设置面板共用一份实现）
//
//  1.6.0：偏好快照的结构 ——
//    CFPreferencesAppSynchronize + CFPreferencesCopyMultiple(NULL=全部键)
//    一次读完整份 domain，os_unfair_lock 保护缓存字典；变化只靠一条
//    Darwin 通知失效重读。删掉 1.2~1.5 自创的 notify_set_state /
//    notify_get_state 打包整数通道（那是多出来的一条启动期状态链路）。
//

#import <Foundation/Foundation.h>

// 内部头文件闸门（与 LKSThemeRenderer.h 同一套约定）。
#ifndef LKS_INTERNAL_BUILD
#error "LowKeySwitch 内部头文件，禁止单独引用（missing -DLKS_INTERNAL_BUILD）。"
#endif

NS_ASSUME_NONNULL_BEGIN

// Tweak.xm 是 Objective-C++，必须显式声明 C 链接，
// 否则会按 C++ 规则改名，和 LKSPrefs.m 的符号对不上（曾导致链接失败）。
#ifdef __cplusplus
extern "C" {
#endif

/// 偏好域（名称在实现里做了异或还原，二进制中不出现明文）。
NSString *LKSPrefsDomain(void);

/// 主题/开关变化的系统级广播名。设置面板写完立刻 post，
/// 已打开的 App 进程收到后当场换肤，不需要注销。
NSString *LKSPrefsNotifyName(void);

/// 总开关。默认 NO —— 必须由用户手动打开。
BOOL LKSPrefsEnabled(void);

/// 当前主题下标，未选择时返回 -1。
NSInteger LKSPrefsTheme(void);

/// 3.9.3 诊断报告开关。默认 NO —— 打开后才记录动画时序日志。
BOOL LKSPrefsDiagnostic(void);
void LKSPrefsSetDiagnostic(BOOL on);

void LKSPrefsSetEnabled(BOOL enabled);
void LKSPrefsSetTheme(NSInteger theme);

/// 1.9.4 新增：把状态放进 notifyd 的 state（跨进程、跨沙盒都能读）。
/// 第三方 App 是沙盒进程，cfprefsd 会拒绝它读别的 domain 的偏好，
/// 这也是 1.9.2「设置里生效、App 里原生」的真正原因。用 notify_set_state
/// 把状态广播出来，App 不必读别人的沙盒也能拿到。
NSString *LKSPrefsStateName(void);

/// 读取已发布的状态。返回 NO 表示还没发布过（或格式不合法）。
/// 3.9.3：diag 输出诊断报告开关（可为 NULL）。
BOOL LKSPrefsCopyPublishedState(BOOL * _Nullable enabled, NSInteger * _Nullable theme, BOOL * _Nullable diag);

/// 一次取回 domain 下全部键值。
/// 注入层只在「第一个 UISwitch 出现」和「收到变化通知」时调用，
/// 内部带 os_unfair_lock 缓存，一个进程正常只打一次 cfprefsd。
NSDictionary *LKSPrefsCopySnapshot(void);

/// 丢弃缓存快照。写值后、以及 Darwin 通知回调里调用，保证下次读到新值。
void LKSPrefsInvalidateCache(void);

/// 把调用方已知的 enabled / theme 发布出去。
/// 1.9.4 起恢复「notify_set_state 打包整数 + Darwin 通知」两条一起发：
/// 状态整数给沙盒里的 App 读，Darwin 通知让已经开着的进程立刻重绘。
void LKSPrefsPublishState(BOOL enabled, NSInteger theme);

/// 从 1.0.4 升级时把总开关复位成「关闭」，保证新版本需要人为启动一次。
void LKSPrefsMigrateIfNeeded(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
