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
set -Eeuo pipefail

# 任何命令失败，都把「第几行 + 是哪条命令」写进 GitHub 的 annotation，
# 这样不用翻几十行日志也能定位（本地运行时就是一行普通报错）。
#
# 3.7.4：退出码必须存在全局变量里，不能写 `local rc=$?`。
# macOS 自带的 bash 3.2 在函数里一执行 local 就把 $? 冲成 0，
# 于是「编译失败」被这里的 exit 0 伪装成「构建成功」——
# 3.7.2 / 3.7.3 两次「返回成功但没有任何 deb 产出」都是这么来的，
# 真正的报错一直躺在日志里没人看见。
LKS_ONERR_CODE=0
on_err() {
  LKS_ONERR_CODE=$?
  local cmd
  cmd="$(printf '%s' "$BASH_COMMAND" | tr -d '\r' | cut -c1-200)"
  echo "::error::build-macos.sh 第 ${LINENO} 行失败（exit $LKS_ONERR_CODE）：$cmd"
  exit "$LKS_ONERR_CODE"
}
trap on_err ERR

cd "$(dirname "$0")"

# CI 上关掉 brew 的自动更新/清理，否则首次调用会卡很久甚至失败
export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_INSTALL_CLEANUP=1
export HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1

echo "====== 环境信息 ======"
sw_vers
xcodebuild -version
CC="$(xcrun --sdk iphoneos --find clang)"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "CC  = $CC"
echo "SDK = $SDK"

# 越狱签名与打包工具（GitHub macOS runner 未预装，按需安装）
need_brew() {   # need_brew <命令名> <formula>
  if command -v "$1" >/dev/null 2>&1; then
    echo "已存在: $1 ($(command -v "$1"))"
    return 0
  fi
  echo "缺少 $1，尝试 brew install $2 ..."
  if ! brew install "$2"; then
    echo "ERROR: 安装 $2 失败。请检查上方 brew 输出。" >&2
    exit 1
  fi
  command -v "$1" >/dev/null 2>&1 || {
    echo "ERROR: brew 报告成功，但仍找不到 $1。" >&2
    exit 1
  }
}
need_brew ldid ldid
need_brew dpkg-deb dpkg

VERSION="$(sed -n 's/^Version: //p' control)"
echo "版本 = $VERSION"

# 注意：macOS 的 mktemp 是 BSD 版，必须给模板。
# 只写 `mktemp -d` 会打印 usage 并以 64 退出（Linux 上不会有这个问题）。
work="$(mktemp -d /tmp/lks.XXXXXX)"
echo "临时目录 = $work"

# 构建只负责编译和打包，不回写或强推仓库。
#
# 3.7.4：EXIT trap 必须自己把退出码带出去。
# 裸写 `trap 'rm -rf "$work"' EXIT` 时，bash 3.2 会用 rm 的返回值（0）
# 顶掉真正的退出码 —— 编译失败的脚本因此对外宣称「成功」。
LKS_EXIT_CODE=0
on_exit() {
  LKS_EXIT_CODE=$?
  if [ -n "${work:-}" ]; then rm -rf "$work" 2>/dev/null || true; fi
  exit "$LKS_EXIT_CODE"
}
trap on_exit EXIT

# Tweak.xm 无 Logos 语法（纯 ObjC + C），可直接按 ObjC 编译。
# clang 不认 .xm 扩展名，复制成 .m。
cp Tweak.xm "$work/Tweak.m"

COMMON=(-isysroot "$SDK" -fobjc-arc -fblocks -O2 -Wall
        -Wno-unused-parameter -Wno-deprecated-declarations
        -DLKS_INTERNAL_BUILD=1
        -fvisibility=hidden -fvisibility-inlines-hidden
        -fno-standalone-debug
        -framework UIKit -framework Foundation -framework CoreFoundation)

for arch in arm64 arm64e; do
  AF="-target ${arch}-apple-ios15.0"

  echo "====== 编译主 dylib ($arch) ======"
  "$CC" $AF "${COMMON[@]}" -dynamiclib -I. \
    -Wl,-S -Wl,-x \
    -framework CoreGraphics -framework QuartzCore \
    -install_name @loader_path/LowKeySwitch.dylib \
    "$work/Tweak.m" LKSThemeRenderer.m LKSThemeFX.m LKSThemeFXData.m LKSPrefs.m \
    -o "$work/render-$arch"

  # 设置面板 bundle：iOS SDK 不含 Preferences 私有框架头文件，
  # 因此用 PSHeaders/ 下的本地桩头文件（只声明 PSViewController 基类），
  # 链接时放开未定义符号，运行时由设置 App 的 Preferences 框架提供实现。
  echo "====== 编译设置面板 bundle ($arch) ======"
  # -DLKS_REGISTRY_ONLY：设置页只用到主题注册表的元数据（数量/名称/配色/
  # 比例），其余主题的绘制函数编成空实现，设置页二进制小一截。
  # 5.1.0：日月星辰 / 鲸鱼 / 星海鲸歌 改用离线贴图，设置页每一行的预览图
  # 直接取这些贴图，所以两个单元也要链进 prefs（数据表只有一套）。
  "$CC" $AF "${COMMON[@]}" -bundle -Wl,-undefined,dynamic_lookup \
    -DLKS_REGISTRY_ONLY=1 \
    -Wl,-S -Wl,-x \
    -I. -I./Prefs -I./PSHeaders \
    Prefs/LKSRootListController.m \
    LKSThemeRenderer.m LKSThemeFX.m LKSThemeFXData.m LKSPrefs.m \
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
  # 混淆第一层：逐切片去掉符号表（函数名、源码路径）。
  # 先在单架构文件上剥，再 lipo 合成 —— fat 文件直接 strip 在部分
  # Xcode 版本上会报架构不匹配，逐切片是唯一稳妥的顺序。
  # 只删 local symbol，不碰 __objc_* 段，类和方法照常注册；
  # 必须在 ldid 之前做，否则会把签名改坏。
  strip -x "$work/$product-arm64"  2>/dev/null || true
  strip -x "$work/$product-arm64e" 2>/dev/null || true
  lipo -create "$work/$product-arm64" "$work/$product-arm64e" -output "$work/$product"
  ldid -S "$work/$product"
done

echo "====== 打包 deb ======"
mkdir -p packages
# 只出两种越狱形态（有根不再需要），靠 control 的 Architecture 区分，文件名天然不冲突：
#   rootless → iphoneos-arm64  ，无根：文件装到 /var/jb
#   roothide → iphoneos-arm64e ，隐根：布局与有根相同（无 /var/jb 前缀），
#              由 roothide 的 dpkg 在安装时重定向进随机 jbroot，并自动生成
#              .jbroot 符号链接。dylib 只链接系统框架、install_name 用
#              @loader_path，因此不需要额外 rpath。
for scheme in rootless roothide; do
  case "$scheme" in
    rootless) prefix=/var/jb; pkgarch=iphoneos-arm64; tag=无根 ;;
    roothide) prefix=;        pkgarch=iphoneos-arm64e; tag=隐根 ;;
  esac
  stage="$work/$scheme"
  inject="$stage$prefix/Library/MobileSubstrate/DynamicLibraries"
  prefs="$stage$prefix/Library/PreferenceBundles/LowKeySwitchPrefs.bundle"
  loader="$stage$prefix/Library/PreferenceLoader/Preferences"
  mkdir -p "$inject" "$prefs" "$loader" "$stage/DEBIAN"
  install -m 755 "$work/render" "$inject/LowKeySwitch.dylib"
  install -m 644 LowKeySwitch.plist "$inject/LowKeySwitch.plist"
  install -m 755 "$work/prefs" "$prefs/LowKeySwitchPrefs"
  cp Prefs/Resources/Info.plist "$prefs/Info.plist"
  install -m 644 Prefs/Resources/icon.png "$prefs/icon.png"
  # 2x/3x 图标：PreferenceLoader 用 imageNamed: 找图，系统会按屏幕倍率自动
  # 挑 icon@2x / icon@3x。三份齐全，设置里的图标才不会在 3x 屏被压小。
  install -m 644 Prefs/Resources/icon@2x.png "$prefs/icon@2x.png"
  install -m 644 Prefs/Resources/icon@3x.png "$prefs/icon@3x.png"
  install -m 644 layout/Library/PreferenceLoader/Preferences/LowKeySwitch.plist "$loader/LowKeySwitch.plist"
  install -m 755 layout/DEBIAN/postinst "$stage/DEBIAN/postinst"
  # 越狱商店里显示的名字固定为「低调全局开关」，不带版本号也不带根类型：
  # 名字是身份，不是清单 —— 版本在详情页的 Version 里，根类型在 Architecture
  # 里，两处都已有，再塞进 Name 只会让每次升级都像换了个插件。
  # 交付文件名另按「低调全局开关<版本>-<无根|隐根>.deb」命名，用于区分下载。
  # Package 标识（com.lowkeyswitch.tweak）保持不变，否则升级会变成两个包并存。
  sed -e "s/^Architecture:.*/Architecture: $pkgarch/" \
      -e "s/^Name: .*/Name: 低调全局开关/" \
      control > "$stage/DEBIAN/control"
  dpkg-deb --root-owner-group -Zxz -z9 --build "$stage" \
    "packages/低调全局开关${VERSION}-${tag}.deb"
done

# ---------------------------------------------------------------------
# 产物自检：详情标语 / 图标三件套 / 设置页署名，缺一不可。
# 这三项是反复确认过的硬要求，任何一项漏掉都直接让构建失败，
# 避免再把「预览图里有、真机上没有」的包交出去。
# ---------------------------------------------------------------------
SLOGAN="不要为了越狱放弃升级的快乐"
AUTHOR="作者:低调"
echo "====== 产物自检 ======"
for deb in packages/*.deb; do
  debname="$(basename "$deb")"
  desc="$(dpkg-deb -f "$deb" Description)"
  if [ "$desc" != "$SLOGAN" ]; then
    echo "::error::$debname 的 Description 不是「$SLOGAN」，实际：$desc" >&2
    exit 1
  fi
  listing="$(dpkg-deb -c "$deb")"
  for icon in icon.png icon@2x.png icon@3x.png; do
    if ! printf '%s' "$listing" | grep -q "/$icon\$"; then
      echo "::error::$debname 缺少 $icon" >&2
      exit 1
    fi
  done
  pkgname="$(dpkg-deb -f "$deb" Name)"
  if [ "$pkgname" != "低调全局开关" ]; then
    echo "::error::$debname 的 Name 应为「低调全局开关」（不带版本/根类型），实际：$pkgname" >&2
    exit 1
  fi
  echo "  [ok] $debname  Name=$pkgname  标语 + 图标三件套齐全"
done

# 设置页二进制里必须含署名两行（编译期字符串常量）。
# 如果这里找不到，说明打进去的是旧二进制 —— 正是「预览有、界面没有」的原因。
python3 - "$work/prefs" "$AUTHOR" "$SLOGAN" <<'PY'
import sys
data = open(sys.argv[1], 'rb').read()
author = sys.argv[2]
slogan = sys.argv[3]
# clang 对含非 ASCII 的 @"..." 字面量会放进 __ustring（UTF-16LE），
# 纯 ASCII 才留在 __cstring（UTF-8）。两种编码都要认，否则误判。
def present(s):
    return s.encode("utf-8") in data or s.encode("utf-16-le") in data
missing = [s for s in [author, slogan] if not present(s)]
if missing:
    print("::error::设置页二进制缺少署名文案：" + "、".join(missing))
    sys.exit(1)
print("  [ok] 设置页二进制含署名两行")
PY

# 2.6.9：设置页每一行要显示「该行主题」的真实样式，靠的是开关上的
# accessibilityIdentifier = "lks.preview.<编号>"。这句字符串两边都得有：
#   设置页负责写，注入层负责读。缺任何一边，七行就会退回同一种颜色。
python3 - "$work/prefs" "$work/render" <<'LKSCHK1'
import sys
needle = b"lks.preview."
bad = [p.split("/")[-1] for p in sys.argv[1:] if needle not in open(p, "rb").read()]
if bad:
    print("::error::缺少分行主题预览标记 lks.preview.：" + "、".join(bad))
    sys.exit(1)
print("  [ok] 分行主题预览标记已就位（设置页 + 注入层）")
LKSCHK1

# 2.7.1：设置页做减法，用「该在的都在 + 该没的都没」双向卡。
# 只在旧版存在的东西（分组标题、副标题、操作说明）必须消失 —— 否则说明
# 打进包里的还是旧界面，只是版本号改了。
python3 - "$work/prefs" <<'LKSCHK2'
import sys
data = open(sys.argv[1], "rb").read()

def has(s):
    return s.encode("utf-8") in data or s.encode("utf-16-le") in data

need = ["全局开关", "作者:低调", "不要为了越狱放弃升级的快乐", "版本 %@",
        "写轮眼", "日月星辰", "清晰条纹", "鲸鱼", "半透简约", "晴云星月", "昼夜琉璃",
        "星海鲸歌", "霓虹流光", "昼夜模式", "网络状态", "昼夜场景"]
gone = ["开关外观",                                # 2.7.1 删掉的分组标题
        "%lu 款",                                  # 标题右侧的款数标签
        "关掉后所有 App 恢复系统原生开关",          # 全局开关行的副标题
        "点任意一行切换，右侧开关就是该主题的真实样子",  # 分区头下的操作说明
        "诊断报告", "复制诊断报告"]                # 5.0.0 去掉的诊断入口

missing = [s for s in need if not has(s)]
stale = [s for s in gone if has(s)]
if missing:
    print("::error::设置页缺少必要文案：" + "、".join(missing))
    sys.exit(1)
if stale:
    print("::error::设置页仍带旧版标题或文案，界面没更新：" + "、".join(stale))
    sys.exit(1)
print("  [ok] 设置页已是 2.7.1 精简版（无分组标题 / 无副标题 / 无色块）")
LKSCHK2

# 5.0.0：诊断报告功能已整体删除，两个二进制里都不该再出现诊断日志文件名。
python3 - "$work/render" "$work/prefs" <<'LKSCHKDIAG'
import sys
needle = b"LowKeySwitch-diag.log"
bad = [p.split("/")[-1] for p in sys.argv[1:] if needle in open(p, "rb").read()]
if bad:
    print("::error::诊断报告已删除，但二进制里仍有诊断日志引用：" + "、".join(bad))
    sys.exit(1)
print("  [ok] 诊断报告已彻底移除")
LKSCHKDIAG

# 混淆自检：偏好域和通知名必须只以密文形式存在。
# 2.4.8 就栽在这里 —— -O2 把异或循环折叠成常量，明文原样回到了
# __cstring，strings 一扫就能看到。这里直接卡构建，不让它再发生。
python3 - "$work/render" "$work/prefs" <<'PY'
import sys
# 只查后缀：链接器会把相同前缀的串做 tail-merge，整串匹配会漏。
needles = [b"prefs.changed", b"prefs.state"]
bad = []
for path in sys.argv[1:]:
    data = open(path, "rb").read()
    for n in needles:
        if n in data:
            bad.append(path.split("/")[-1] + ":" + n.decode())
if bad:
    print("::error::混淆失效，二进制里出现明文串：" + "、".join(bad))
    sys.exit(1)
print("  [ok] 偏好域与通知名无明文")
PY

# ---------------------------------------------------------------------
# 防逆向自检（2.6.0）：
#   a) 类名混淆生效 —— 二进制里不得再出现 LKSThemeRenderer 明文；
#   b) 源码不外泄 —— deb 里不得有任何 .h/.m/.xm；
#   c) 本地符号已剥 —— 反汇编看不到函数名与源码路径。
# 这三条任何一条不满足，都说明"防逆向"没真正做进去，直接卡住构建。
# ---------------------------------------------------------------------
echo "====== 防逆向自检 ======"
python3 - "$work/render" "$work/prefs" <<'PY'
import sys
bad = []
for path in sys.argv[1:]:
    data = open(path, "rb").read()
    if b"LKSThemeRenderer" in data:
        bad.append(path.split("/")[-1])
if bad:
    print("::error::类名混淆未生效，二进制仍含 LKSThemeRenderer：" + "、".join(bad))
    sys.exit(1)
print("  [ok] 类名已混淆（无明文 LKSThemeRenderer）")
PY

count=0
for deb in packages/*.deb; do
  leaks="$(dpkg-deb -c "$deb" | grep -E '\.(h|m|mm|xm|swift)$' || true)"
  if [ -n "$leaks" ]; then
    echo "::error::$(basename "$deb") 混入源码文件：$leaks" >&2
    exit 1
  fi
  count=$((count + 1))
done
echo "  [ok] $count 个包内均无源码 / 头文件"

for product in render prefs; do
  if command -v nm >/dev/null 2>&1 && nm -a "$work/$product" 2>/dev/null | grep -qE ' [tTbBdD] _'; then
    echo "::error::$product 仍带本地符号表（strip 未生效）" >&2
    exit 1
  fi
done
echo "  [ok] 本地符号表已剥离"

echo "====== 完成 ======"
ls -lh packages/*.deb
