//
//  LKSThemeRenderer.h
//  低调开关 - 主题渲染引擎
//
//  1.1.0 起不再输出「整颗开关的合成快照」，而是拆成两张固定尺寸纹理：
//    · 轨道 track 51 x 31（不透明，直接盖住原生开关）
//    · 滑块 knob 24 x 24（透明，圆形之外留 1pt 给烘焙投影）
//  这样注入层可以用两个 CALayer 拼装，滑块能做位移/缩放动画，
//  而每张纹理在一个进程里只绘制一次，之后永远复用同一份 CGImage。
//

#import <UIKit/UIKit.h>

// 内部头文件闸门：本工程所有编译单元都必须带 LKS_INTERNAL_BUILD。
// 单独把头文件抽出去复用时会在预处理阶段直接报错，而不是"能编译就抄走"。
#ifndef LKS_INTERNAL_BUILD
#error "LowKeySwitch 内部头文件，禁止单独引用（missing -DLKS_INTERNAL_BUILD）。"
#endif

NS_ASSUME_NONNULL_BEGIN

/// 主题编号。这里只列「内置主题」的常量名，供代码里按名字引用；
/// 主题总数不在这里写死 —— 真实清单在 LKSThemeRenderer.m 的
/// kLKSThemeTable 里，加一行就是加一个主题，编号往上接（7、8、9…）即可，
/// 设置页会自动多出一行，不需要改任何 switch。
typedef NS_ENUM(NSInteger, LKSTheme) {
    LKSThemeSharingan = 0,   // 写轮眼
    LKSThemeCelestial = 1,   // 日月星辰
    LKSThemeStripes   = 2,   // 清晰条纹
    LKSThemeWhale     = 3,   // 鲸鱼
    LKSThemeGlass     = 4,   // 半透简约
    LKSThemeClearSky  = 5,   // 晴云星月
    LKSThemeLiquid    = 6,   // 昼夜琉璃
    LKSThemeWhaleSong = 7,   // 星海鲸歌
    LKSThemeCloudMirror = 8, // 晨昏云镜
    LKSThemeNeonBreath  = 9, // 霓虹呼吸
    LKSThemeLiquidAmber = 10, // 流光琥珀
    LKSThemePikaBowl    = 11, // 碗中星野
    LKSThemeGlassWeather = 12, // 晴雨凝珠
    LKSThemeSharinganGlass = 13, // 写轮眼 · 半透
    LKSThemeMidAutumn = 14,  // 月夜 · 中秋
    LKSThemeOrbit     = 15,  // 星轨漫游
    LKSThemeEclipse   = 16,  // 日蚀
    LKSThemeNeonGlow  = 17,  // 霓虹流光
    LKSThemeDayNight  = 18,  // 昼夜模式
    LKSThemeNetStatus = 19,  // 网络状态
    LKSThemeScene     = 20,  // 昼夜场景
    LKSThemeNone      = -1,  // 尚未选择任何主题：保持系统原生
};

/// 运行期注册名与源码里的类名不同：strip 之后 __objc_classname 段里
/// 只剩下这个无意义标识，反汇编/类转储看不到 LKSThemeRenderer。
__attribute__((objc_runtime_name("_lks_R7")))
@interface LKSThemeRenderer : NSObject

/// 注册表里有多少个主题（不写死，增删主题后自动生效）。
+ (NSUInteger)themeCount;

/// 编号是否存在于注册表。任意整数都能安全传进来。
+ (BOOL)isValidTheme:(NSInteger)theme;

/// 注册表第 index 项的主题编号（用于设置页按行取主题）。
/// 编号允许不连续 —— 删掉中间某个主题后，后面的行会自动往前补。
+ (LKSTheme)themeAtIndex:(NSUInteger)index;

+ (NSString *)nameForTheme:(LKSTheme)theme;
+ (NSString *)detailForTheme:(LKSTheme)theme;
+ (UIColor *)accentColorForTheme:(LKSTheme)theme;

/// 滑块直径相对轨道高的系数（纹理边长 = 高度 × 该值）。
+ (CGFloat)knobScaleForTheme:(LKSTheme)theme;

/// 纹理缺失时的兜底纯色。
+ (UIColor *)fallbackColorForTheme:(LKSTheme)theme on:(BOOL)on;

/// 轨道纹理圆角外侧的衬底色（nil 表示不加）。
///
/// 纹理是按胶囊圆角裁好的，圆角之外透明；而底下还压着系统 UISwitch 的原生轨道。
/// 原生轨道的边缘抗锯齿会多出半像素，从我们的圆角外透出来 —— 浅色主题上看不出，
/// 半透简约那种白色牙列贴着边缘时就会显成一圈淡蓝色描边（系统 onTint 的蓝）。
/// 注入层用这个颜色垫一层比纹理大 0.75pt 的胶囊把它盖住。
/// 轨道是渐变时不要用这个（单一纯色会对不上），改用 backingGradientForTheme:on:。
/// 轨道本身半透明的主题（球体玻璃感）在这里返回 nil。
+ (nullable UIColor *)backingColorForTheme:(LKSTheme)theme on:(BOOL)on;

/// 渐变轨道的衬底（@[顶部色, 底部色]，nil 表示不加）。
///
/// 昼夜琉璃的轨道是整条垂直渐变，圆角外若垫单一纯色，那一圈会比轨道边缘
/// 差出一截，看着像描了一道暗边。这里把同一组端点交给注入层，用
/// CAGradientLayer 垫一层同渐变的胶囊：上下端色与轨道完全一致，接缝为零。
+ (nullable NSArray<UIColor *> *)backingGradientForTheme:(LKSTheme)theme on:(BOOL)on;

/// 轨道纹理，51 x 31 pt，scale 4，不透明。
/// rtl 为真时左右镜像，让主题装饰跟随从右往左的界面。
+ (nullable UIImage *)trackImageForTheme:(LKSTheme)theme on:(BOOL)on rtl:(BOOL)rtl;

/// 清晰条纹：不含三条白条的裸轨道纹理（切换浮层动画专用，尺寸/坐标同 track）。
+ (nullable UIImage *)stripeBareTrackImageForOn:(BOOL)on rtl:(BOOL)rtl;

/// 清晰条纹：单条白条贴图（index 0/1/2 = 上短 / 中中 / 下长），51 x 31 全幅透明底，
/// 坐标与轨道纹理逐点对齐；浮层用它在切换时按 1→2→3 依次显形。
+ (nullable UIImage *)stripeBarImageAtIndex:(NSInteger)index on:(BOOL)on rtl:(BOOL)rtl;

/// 滑块纹理，24 x 24 pt，scale 4，透明背景，投影已烘焙进图。
+ (nullable UIImage *)knobImageForTheme:(LKSTheme)theme on:(BOOL)on;

/// 液态玻璃的深浅外观（霓虹呼吸、流光琥珀共用）。注入层从
/// sw.traitCollection.userInterfaceStyle 读出来后写入这里，再取纹理。
/// 只有玻璃类主题会把这一位编进缓存 key，其余主题不受影响。默认深色（NO）。
+ (void)setNeonLightAppearance:(BOOL)light;

/// 写轮眼的三勾玉路径，坐标系为 24 x 24（原点左上，中心 12,12）。
/// 注入层把它放进独立的 CAShapeLayer，空闲时可以缓慢旋转。
+ (UIBezierPath *)tomoePath;

/// 写轮眼·半透的三勾玉路径，坐标系同为 24 x 24。
/// 比 0 号写轮眼更靠内、头更小，装进 35% 白的半透眼白后不会顶到盘子边缘。
+ (UIBezierPath *)glassTomoePath;

/// 日月星辰的动态装饰路径，坐标系为 24 x 24。
+ (UIBezierPath *)celestialOnEffectsPath;
+ (UIBezierPath *)celestialOffEffectsPath;

/// 晴雨凝珠的太阳光芒，坐标系为 24 x 24，绕日面中心 (9.6, 10) 的八道短线。
///
/// 纹理里只画了一圈 22% 的底光，真正亮的那层由注入层用它做 CAShapeLayer
/// 并按 anchorPoint 绕日心旋转 —— 太阳才会「动」。坐标必须和
/// LKSDrawWeatherKnob 里的日面位置保持一致，否则光会绕着球心转。
+ (UIBezierPath *)weatherSunRaysPath;

/// 晴雨凝珠的一道雨滴，坐标系为 24 x 24：起点 (0,0)，向左下 0.5 / 1.8。
/// 注入层把它平移到云底下的不同起点，各自循环下落，才有「在下雨」的感觉。
+ (UIBezierPath *)weatherRainDropPath;

/// 星轨漫游的轨道线色（深浅两档）。注入层画三条动态椭圆时用它取色，
/// 保证和纹理里那圈描边是同一套判据 —— 两处各写一份，改了颜色必然漂移。
+ (UIColor *)orbitRingColorForLight:(BOOL)light;

/// 月夜 · 中秋的月面贴图，24 x 24 pt，横向可无缝平铺，只有坑与月海、
/// 没有球体本身。注入层把它并排放两层、整体横向匀速推移 ——
/// 月球的光照与轮廓烘焙在滑块纹理里固定不动，只有表面的斑纹在走，
/// 这才是「自转」，而不是整颗球在轨道上滚。
/// 底色的明暗不在这一层里：它要压在半透的月面上，自带明暗会和光照打架。
+ (nullable UIImage *)midAutumnMoonTile;

/// 设置页用的静态预览：轨道 + 滑块合成的 51 x 31 圆角图。
+ (nullable UIImage *)previewImageForTheme:(LKSTheme)theme;

/// 在后台线程把某个主题的全部纹理（2 状态 × 2 方向 + 2 滑块）提前画好。
/// 1.1.1 起注入层在进程启动时就用它预热，主线程第一次画开关时直接命中缓存，
/// 不再同步跑 Core Graphics。绘制与读取都用锁保护，可从任意线程调用。
+ (void)prewarmTheme:(LKSTheme)theme;

+ (void)clearCache;

@end

NS_ASSUME_NONNULL_END
