#!/usr/bin/env bash
# =====================================================================
#  低调开关 LowKeySwitch —— macOS / Xcode 云构建脚本
# ---------------------------------------------------------------------
#  为什么必须用 macOS：
#    iOS 15+ 的 arm64e 切片要求 objc 类指针带 PAC 签名（versioned ABI,
#    cpusubtype=0x80000002）。只有 Apple 的 clang + ld64（Xcode 自带）
#    能产出。Linux 上的 clang/lld 编出来的是裸指针，会被 objc runtime
#    的 readClass 解成 0xdac11a30 → SIGBUS（闹钟闪退 / 卡顿根因）。
#
#  本脚本会自动校验产出的 arm64e 是否为正确的 versioned ABI，
#  如果不是就立即报错中止，绝不会再把坏包交到你手上。
#
#  运行方式：在 GitHub Actions（macos runner）里自动执行，或任意
#  装了 Xcode 的 Mac 上执行：  chmod +x build-macos.sh && ./build-macos.sh
# =====================================================================
set -euo pipefail
cd "$(dirname "$0")"

echo "====== 环境信息 ======"
sw_vers
xcodebuild -version
CC="$(xcrun --sdk iphoneos --find clang)"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "CC  = $CC"
echo "SDK = $SDK"

# 越狱签名与打包工具（GitHub macOS runner 未预装，按需安装）
command -v ldid >/dev/null 2>&1 || brew install ldid
command -v dpkg-deb >/dev/null 2>&1 || brew install dpkg

VERSION="$(sed -n 's/^Version: //p' control)"
echo "版本 = $VERSION"

work="$(mktemp -d)"

# ---------------------------------------------------------------------
#  CI 回传（只在 GitHub Actions 里生效）
#  GitHub 上的运行是「重跑旧提交」，本地分支天然落后于远端，
#  工作流里那句 git push 会被判成 non-fast-forward 而失败，日志就丢了。
#  所以在脚本退出时自己强推一次：把编译日志、源码树、packages/*.deb
#  全部推回 main，这样即使编译失败也能从仓库里读到完整报错。
# ---------------------------------------------------------------------
lks_ci_publish() {
  rc=$?
  if [ -n "${GITHUB_ACTIONS:-}" ]; then
    root="$(git rev-parse --show-toplevel 2>/dev/null || true)"
    if [ -n "$root" ]; then
      (
        cd "$root" || exit 0
        git config user.email ci@local
        git config user.name ci
        git add -A
        git commit -q -m "ci $(date +%s)" || true
        # 推到独立的 ci 分支：既不会把 main 推成非快进，
        # 也不会因为重跑旧提交而覆盖掉你后来的改动。
        git push --force origin HEAD:ci || echo "[ci] push failed"
      ) || true
    fi
  fi
  rm -rf "$work"
  exit $rc
}
trap lks_ci_publish EXIT

# Tweak.xm 无 Logos 语法（纯 ObjC + C），可直接按 ObjC 编译。
# clang 不认 .xm 扩展名，复制成 .m。
cp Tweak.xm "$work/Tweak.m"

COMMON=(-isysroot "$SDK" -fobjc-arc -fblocks -O2 -Wall
        -Wno-unused-parameter -Wno-deprecated-declarations
        -framework UIKit -framework Foundation -framework CoreFoundation)

for arch in arm64 arm64e; do
  AF="-target ${arch}-apple-ios15.0"

  echo "====== 编译主 dylib ($arch) ======"
  "$CC" $AF "${COMMON[@]}" -dynamiclib -I. \
    -framework CoreGraphics -framework QuartzCore \
    -install_name @loader_path/LowKeySwitch.dylib \
    "$work/Tweak.m" LKSThemeRenderer.m LKSPrefs.m \
    -o "$work/render-$arch"

  # 设置面板 bundle：iOS SDK 不含 Preferences 私有框架头文件，
  # 因此用 PSHeaders/ 下的本地桩头文件（只声明 PSViewController 基类），
  # 链接时放开未定义符号，运行时由设置 App 的 Preferences 框架提供实现。
  echo "====== 编译设置面板 bundle ($arch) ======"
  "$CC" $AF "${COMMON[@]}" -bundle -Wl,-undefined,dynamic_lookup \
    -I. -I./Prefs -I./PSHeaders \
    Prefs/LKSRootListController.m Prefs/LKSCells.m \
    LKSThemeRenderer.m LKSPrefs.m \
    -o "$work/prefs-$arch"
done

# ---------------------------------------------------------------------
# 关键校验：arm64e 必须是 versioned ABI（PAC 签名）。
# Mach-O header 第 8 字节起的 4 字节是 cpusubtype，小端应为 02 00 00 80。
# 只要不是这个值，就说明编译器没产出 PAC 签名，装到手机上必崩，立即中止。
# ---------------------------------------------------------------------
for product in render prefs; do
  subtype="$(od -An -t x1 -j 8 -N 4 "$work/$product-arm64e" | tr -d '[:space:]')"
  echo "$product arm64e cpusubtype = $subtype"
  if [[ "$subtype" != "02000080" ]]; then
    echo "ERROR: arm64e 缺少 PAC 签名（versioned ABI）！期望 02000080，实际 $subtype。" >&2
    echo "       这会产生 0xdac11a30 崩溃。请确认使用 Xcode 自带的 Apple clang/ld64。" >&2
    exit 1
  fi
done

for product in render prefs; do
  lipo -create "$work/$product-arm64" "$work/$product-arm64e" -output "$work/$product"
  ldid -S "$work/$product"
done

echo "====== 打包 deb ======"
mkdir -p packages
for scheme in rootless rootful; do
  if [[ "$scheme" == rootless ]]; then
    prefix=/var/jb; pkgarch=iphoneos-arm64
  else
    prefix=; pkgarch=iphoneos-arm
  fi
  stage="$work/$scheme"
  inject="$stage$prefix/Library/MobileSubstrate/DynamicLibraries"
  prefs="$stage$prefix/Library/PreferenceBundles/LowKeySwitchPrefs.bundle"
  loader="$stage$prefix/Library/PreferenceLoader/Preferences"
  mkdir -p "$inject" "$prefs" "$loader" "$stage/DEBIAN"
  install -m 755 "$work/render" "$inject/LowKeySwitch.dylib"
  install -m 644 LowKeySwitch.plist "$inject/LowKeySwitch.plist"
  install -m 755 "$work/prefs" "$prefs/LowKeySwitchPrefs"
  cp Prefs/Resources/Info.plist "$prefs/Info.plist"
  install -m 644 layout/Library/PreferenceLoader/Preferences/LowKeySwitch.plist "$loader/LowKeySwitch.plist"
  install -m 755 layout/DEBIAN/postinst "$stage/DEBIAN/postinst"
  # control 里没有 Architecture 字段（2.1.0 的 control 最后一行是 Depends），
  # 用 sed 替换会匹配不到、结果整份 control 里就是没有该字段，
  # dpkg-deb 会直接报「package architecture is missing or empty」。
  # 这里改成：有就替换，没有就追加到末尾。
  awk -v a="$pkgarch" '
    /^Architecture:/ { print "Architecture: " a; seen = 1; next }
    { print }
    END { if (!seen) print "Architecture: " a }
  ' control > "$stage/DEBIAN/control"
  dpkg-deb --root-owner-group -Zxz -z9 --build "$stage" \
    "packages/com.lowkeyswitch.tweak_${VERSION}_${pkgarch}.deb"
done

echo "====== 完成 ======"
ls -lh packages/*.deb
