//
//  LKSPrefs.m
//  低调开关 - 偏好读写（Tweak 与设置面板共用一份实现）
//
//  1.9.4 更正：沙盒里的第三方 App 读不到别的 domain 的偏好（cfprefsd 会拒），
//  1.6.0 把 notify 状态通道去掉是错的 —— 「App 里也生效」靠的
//  正是 notify_set_state / notify_get_state（数据存在 notifyd，不受沙盒限制）。
//  现在两条通道都保留：
//    · notify 状态整数：任何进程都能读到 enabled / theme（首选）
//    · cfprefsd 偏好：设置页自己用，也是拿不到状态时的次选
//
//  注入层启动链上依旧没有 IPC：偏好只在真正出现 UISwitch 时才读一次。
//

#import "LKSPrefs.h"
#import <CoreFoundation/CoreFoundation.h>
#import <os/lock.h>
#include <notify.h>
#include <dispatch/dispatch.h>

// ── 名称混淆 ────────────────────────────────────────────────────────
//  偏好域和通知名如果以明文躺在二进制里，strings 一扫就知道这个插件
//  挂在哪个域、监听哪条广播，照着改个名字就能出一份"自己的"。
//  这里改成编译期异或、运行时还原：明文不再出现，静态分析要先定位
//  这段解码逻辑才能把名字拼回去。域名本身没变，旧版本的设置照样读得到。
//  注意：这两个属性不是装饰。2.4.8 里忘了写，-O2 把 const 数组和 key
//  一起常量折叠、循环展开，最后在 __cstring 里直接写出了明文 —— 异或
//  等于没做。volatile 让 key 每次都真的从内存读，编译器就无法预先算出
//  结果；noinline 避免被内联回调用点后又被优化掉。

static NSString *__attribute__((noinline))
LKSDecodedName(const uint8_t *bytes, size_t len, uint8_t key) {
    char buffer[96];
    if (len == 0 || len >= sizeof(buffer)) return @"";
    volatile uint8_t opaqueKey = key;
    for (size_t i = 0; i < len; i++) {
        buffer[i] = (char)(bytes[i] ^ opaqueKey);
    }
    buffer[len] = '\0';
    return [NSString stringWithUTF8String:buffer];
}

static const uint8_t kLKSNameKey = 0x5A;

static const uint8_t kLKSPrefsDomainBytes[] = {
    0x39, 0x35, 0x37, 0x74, 0x36, 0x35, 0x2D, 0x31, 0x3F, 0x23, 0x29,
    0x2D, 0x33, 0x2E, 0x39, 0x32, 0x74, 0x2A, 0x28, 0x3F, 0x3C, 0x29
};
static const uint8_t kLKSPrefsNotifyNameBytes[] = {
    0x39, 0x35, 0x37, 0x74, 0x36, 0x35, 0x2D, 0x31, 0x3F, 0x23, 0x29,
    0x2D, 0x33, 0x2E, 0x39, 0x32, 0x74, 0x2A, 0x28, 0x3F, 0x3C, 0x29,
    0x74, 0x39, 0x32, 0x3B, 0x34, 0x3D, 0x3F, 0x3E
};
static const uint8_t kLKSPrefsStateNameBytes[] = {
    0x39, 0x35, 0x37, 0x74, 0x36, 0x35, 0x2D, 0x31, 0x3F, 0x23, 0x29,
    0x2D, 0x33, 0x2E, 0x39, 0x32, 0x74, 0x2A, 0x28, 0x3F, 0x3C, 0x29,
    0x74, 0x29, 0x2E, 0x3B, 0x2E, 0x3F
};

NSString *LKSPrefsDomain(void) {
    static NSString *value;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        value = LKSDecodedName(kLKSPrefsDomainBytes,
                               sizeof(kLKSPrefsDomainBytes), kLKSNameKey);
    });
    return value;
}

NSString *LKSPrefsNotifyName(void) {
    static NSString *value;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        value = LKSDecodedName(kLKSPrefsNotifyNameBytes,
                               sizeof(kLKSPrefsNotifyNameBytes), kLKSNameKey);
    });
    return value;
}

NSString *LKSPrefsStateName(void) {
    static NSString *value;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        value = LKSDecodedName(kLKSPrefsStateNameBytes,
                               sizeof(kLKSPrefsStateNameBytes), kLKSNameKey);
    });
    return value;
}

static NSString * const kLKSPrefsEnabledKey = @"enabled";
static NSString * const kLKSPrefsThemeKey   = @"theme";
// 3.9.3：诊断报告开关。打开后各进程把开关动画时序写进独立日志。
static NSString * const kLKSPrefsDiagKey    = @"diag";

#pragma mark - 整份偏好快照（锁 + 缓存字典）

static os_unfair_lock gLKSSnapshotLock = OS_UNFAIR_LOCK_INIT;
static NSDictionary  *gLKSSnapshot = nil;

NSDictionary *LKSPrefsCopySnapshot(void) {
    os_unfair_lock_lock(&gLKSSnapshotLock);
    NSDictionary *cached = gLKSSnapshot;
    os_unfair_lock_unlock(&gLKSSnapshotLock);
    if (cached) return cached;

    CFStringRef appID = (__bridge CFStringRef)LKSPrefsDomain();
    CFPreferencesAppSynchronize(appID);

    // 1.9.4：逐键 CFPreferencesCopyAppValue。它内部就是
    // currentUser + anyHost，这条路径是跨沙盒读全局偏好唯一可靠的，
    // 也是唯一被验证过在系统 App 里稳定返回值的读法。
    NSMutableDictionary *snapshot = [NSMutableDictionary dictionaryWithCapacity:2];
    id enabledValue = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("enabled"), appID));
    if (enabledValue) snapshot[@"enabled"] = enabledValue;
    id themeValue = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("theme"), appID));
    if (themeValue) snapshot[@"theme"] = themeValue;
    id diagValue = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("diag"), appID));
    if (diagValue) snapshot[@"diag"] = diagValue;

    // 次选：一次读回整份 domain（个别版本 CopyAppValue 拿不到时的兜底）。
    if (snapshot.count == 0) {
        NSArray *keys = @[ @"enabled", @"theme", @"diag" ];
        CFDictionaryRef dict = CFPreferencesCopyMultiple(
            (__bridge CFArrayRef)keys, appID,
            kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        if (dict) {
            NSDictionary *multi = (__bridge_transfer NSDictionary *)dict;
            if (multi.count) [snapshot addEntriesFromDictionary:multi];
        }
    }

    // 兜底二：沙盒 App 里 cfprefsd 拒绝跨 domain 读取时，直接读偏好文件。
    // （App Store 应用多半读不到，所以真正的跨沙盒通道是 notify 状态。）
    if (snapshot.count == 0) {
        NSString *path = [@"/var/mobile/Library/Preferences"
                          stringByAppendingPathComponent:
                          [LKSPrefsDomain() stringByAppendingPathExtension:@"plist"]];
        NSDictionary *fileSnapshot = [NSDictionary dictionaryWithContentsOfFile:path];
        if (fileSnapshot.count) [snapshot addEntriesFromDictionary:fileSnapshot];
    }

    NSDictionary *result = [snapshot copy];

    os_unfair_lock_lock(&gLKSSnapshotLock);
    if (!gLKSSnapshot) gLKSSnapshot = result;
    NSDictionary *cachedResult = gLKSSnapshot;
    os_unfair_lock_unlock(&gLKSSnapshotLock);
    return cachedResult;
}

void LKSPrefsInvalidateCache(void) {
    os_unfair_lock_lock(&gLKSSnapshotLock);
    gLKSSnapshot = nil;
    os_unfair_lock_unlock(&gLKSSnapshotLock);
}

#pragma mark - 读（设置面板用，逐键读即可）

static id LKSReadPreference(NSString *key) {
    CFStringRef appID = (__bridge CFStringRef)LKSPrefsDomain();
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key, appID);
    return value ? (__bridge_transfer id)value : nil;
}

BOOL LKSPrefsEnabled(void) {
    id value = LKSReadPreference(kLKSPrefsEnabledKey);
    // 默认关闭 —— 必须由用户手动打开。
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : NO;
}

NSInteger LKSPrefsTheme(void) {
    id value = LKSReadPreference(kLKSPrefsThemeKey);
    // 未选择返回 -1。
    return [value isKindOfClass:NSNumber.class] ? [value integerValue] : -1;
}

BOOL LKSPrefsDiagnostic(void) {
    id value = LKSReadPreference(kLKSPrefsDiagKey);
    // 默认关闭 —— 诊断日志默认不写盘。
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : NO;
}

#pragma mark - 写（CFPreferences SetAppValue + AppSynchronize）

static void LKSWritePreference(NSString *key, id value) {
    CFStringRef appID = (__bridge CFStringRef)LKSPrefsDomain();
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, appID);
    CFPreferencesAppSynchronize(appID);
    // 写完立刻让本进程的缓存失效，避免面板自己读到旧值。
    LKSPrefsInvalidateCache();
}

void LKSPrefsSetEnabled(BOOL enabled) {
    LKSWritePreference(kLKSPrefsEnabledKey, @(enabled));
}

void LKSPrefsSetTheme(NSInteger theme) {
    LKSWritePreference(kLKSPrefsThemeKey, @(theme));
}

void LKSPrefsSetDiagnostic(BOOL on) {
    LKSWritePreference(kLKSPrefsDiagKey, @(on));
}

#pragma mark - 状态广播（1.9.4：notify 状态整数 + Darwin 通知）

static int gLKSStateToken = -1;
static dispatch_once_t gLKSStateOnce;

static int LKSStateToken(void) {
    dispatch_once(&gLKSStateOnce, ^{
        int token = -1;
        if (notify_register_check(LKSPrefsStateName().UTF8String, &token) == NOTIFY_STATUS_OK) {
            gLKSStateToken = token;
        }
    });
    return gLKSStateToken;
}

void LKSPrefsPublishState(BOOL enabled, NSInteger theme) {
    int token = LKSStateToken();
    // 线格式：高位字节 1=开 / 2=关，低字节 theme+1（0 表示无）。
    // theme 为 -1（还没选主题）时按 0 发布，与注入层「未选主题回落到
    // 写轮眼」的行为保持一致，避免 App 因为低字节为 0 而读不到状态。
    // 低字节放 theme+1，所以最多支持 255 个主题 —— 主题清单改成注册表之后
    // 不再有 16 个的上限，这里跟着放开。
    NSInteger clamped = (theme >= 0 && theme < 255) ? theme : 0;
    // 3.9.3：bit16 携带诊断报告开关。沙盒 App 读不到偏好，只能靠这条
    // notify state 通道拿到诊断位，才能在时钟页里同步开始记录。
    uint64_t state = ((uint64_t)(enabled ? 1 : 2) << 8) |
                     ((uint64_t)(clamped + 1) & 0xffu) |
                     ((uint64_t)(LKSPrefsDiagnostic() ? 1 : 0) << 16);
    if (token >= 0) notify_set_state(token, state);
    // 已经开着的进程靠这条通知立刻失效缓存并重绘。
    notify_post(LKSPrefsNotifyName().UTF8String);
    LKSPrefsInvalidateCache();
}

BOOL LKSPrefsCopyPublishedState(BOOL *enabled, NSInteger *theme, BOOL *diag) {
    int token = LKSStateToken();
    if (token < 0) return NO;
    uint64_t state = 0;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK) return NO;
    if (state == 0) return NO;                 // 从未发布过
    uint64_t flag = (state >> 8) & 0xffu;
    uint64_t index = state & 0xffu;
    if ((flag != 1 && flag != 2) || index < 1) return NO;   // index 最大 255
    if (enabled) *enabled = (flag == 1);
    if (theme) *theme = (NSInteger)index - 1;
    // 3.9.3：bit16 = 诊断报告开关（旧版本发布的 state 该位为 0）。
    if (diag) *diag = ((state >> 16) & 0x1u) != 0;
    return YES;
}

void LKSPrefsMigrateIfNeeded(void) {
    // 1.0.4 的升级复位逻辑已不再需要：默认关闭由「读不到值」天然保证，
    // 不再写任何迁移标记，避免污染偏好文件。
}
