# ==========================================================
#  LowKeySwitch / 低调开关
#  支持系统: iOS 16.0 - 17.0 (rootless / rootful 均可)
#  构建命令:
#    cd LowKeySwitch
#    make THEOS_PACKAGE_SCHEME=rootless package   # Dopamine / palera1n rootless
#    make THEOS_PACKAGE_SCHEME=rootful  package   # palera1n rootful
# ==========================================================

# 默认按 rootless 打包；命令行传入 THEOS_PACKAGE_SCHEME=rootful 可覆盖
THEOS_PACKAGE_SCHEME = rootless

# SDK 版本与最低系统版本（16.0 起）
TARGET := iphone:clang:latest:16.0
# 1.6.0：安装后只让「设置」重新加载入口，不再 kill SpringBoard。
INSTALL_TARGET_PROCESSES := Preferences

include $(THEOS)/makefiles/common.mk

# 1.9.10：回到【纯 arm64 单架构】——这是用崩溃日志和 A/B/C/D 诊断包
# 逐字节比对后确认的唯一稳定配置。
#
# 根因（MobileTimer 崩溃日志 + 参考插件对照）：
#   本构建环境只有 clang-11（Theos）和 clang-18+lld，都【无法产出
#   iOS 15+ 的 versioned arm64e ABI】——即 objc 类指针带 PAC 签名的
#   arm64e 切片。参考插件 Switch 1.2.8 由 Xcode/ld64 编译，其类指针
#   bits=0x8025...（高位 0x80 = 已签名），能正常 readClass；
#   我们的 arm64e 类指针 bits=0x0000000000014048（裸值，无签名）。
#   1.9.8/1.9.9 强行把 cpusubtype patch 成 0x80000002（new ABI），
#   objc runtime 用 PAC 去解一个没签名的裸指针，得到 0xdac11a30，
#   Address size fault → SIGBUS。这就是闹钟闪退、以及卡顿的根。
#
# 证据：A/B/C 诊断包（双架构 arm64+arm64e）都卡；D 包（纯 arm64）
#   不卡不闪退。差异只有一个 arm64e 切片。
#
# 取舍：纯 arm64 在 arm64e 系统进程（时钟/设置/现代 App）里不会被
#   加载 → 那些进程的开关保持系统原生；第三方 arm64 App 仍生效。
#   以「稳定不崩不卡」优先，这是用户明确选择的方向。
#
# 一旦换到带 Apple ld64 的 macOS 构建环境，可恢复 arm64 arm64e
# 双架构（见 build 脚本注释），届时系统 App 也会生效且不崩。
ARCHS = arm64

TWEAK_NAME = LowKeySwitch

# 1.8.0：改用参考式 CALayer overlay，不再需要 LKSThemeSwitch（UIControl 子视图方案）。
LowKeySwitch_FILES = Tweak.xm LKSThemeRenderer.m LKSPrefs.m
LowKeySwitch_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-deprecated-declarations
LowKeySwitch_FRAMEWORKS = UIKit CoreGraphics QuartzCore
# 1.9.0：去掉 substrate 依赖。
# 本插件不再使用 MSHookMessageEx / MSHookFunction，hook 全部用
# method_setImplementation + class_addMethod 自己完成，因此完全不需要
# libsubstrate。而链接它会在 Mach-O 里留下
#   @rpath/CydiaSubstrate.framework/CydiaSubstrate
# 这条依赖：Dopamine 用的是 elleKit，只提供 /usr/lib/libsubstrate.dylib，
# 没有 CydiaSubstrate.framework 时这条 rpath 解析失败，dyld 会直接
# 拒绝加载整个 dylib —— 插件等于根本没被注入，表现就是「全系统原生
# 开关、也不卡、也不闪退」。去掉后依赖只剩系统框架，加载必然成功。

include $(THEOS_MAKE_PATH)/tweak.mk

# 偏好设置面板子工程
SUBPROJECTS += Prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
