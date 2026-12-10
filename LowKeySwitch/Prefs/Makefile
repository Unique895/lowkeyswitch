include $(THEOS)/makefiles/common.mk

# 1.7.1：PreferenceBundle 必须是 fat(arm64+arm64e)。
# 「设置」Preferences 进程在 arm64e 设备上以 arm64e 运行，dlopen 本 bundle
# 时明确要求 arm64e slice（否则报 incompatible architecture: have arm64 need arm64e）。
# 卡顿/闹钟闪退的根因是注入到所有 App 的【主 dylib】arm64e slice 指针修复段损坏，
# 与仅被 Preferences 单独加载的 PreferenceBundle 无关，两者架构必须分开处理。
ARCHS = arm64 arm64e
BUNDLE_NAME = LowKeySwitchPrefs
LowKeySwitchPrefs_INSTALL_PATH = /Library/PreferenceBundles
LowKeySwitchPrefs_BUNDLE_RESOURCE_DIRS = Resources

# 复用主工程的主题渲染器（提供主题名称/描述/主色）
# 2.3.0：诊断报告、二级预览页、顶部大卡片全部下线，对应源文件不再参与编译。
LowKeySwitchPrefs_FILES = LKSRootListController.m LKSCells.m \
                          ../LKSThemeRenderer.m ../LKSPrefs.m
LowKeySwitchPrefs_CFLAGS = -fobjc-arc -I../
LowKeySwitchPrefs_FRAMEWORKS = UIKit Preferences

include $(THEOS_MAKE_PATH)/bundle.mk
