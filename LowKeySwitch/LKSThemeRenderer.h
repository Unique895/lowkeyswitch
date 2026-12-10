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

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, LKSTheme) {
    LKSThemeSharingan = 0,   // 写轮眼
    LKSThemeCelestial = 1,   // 日月星辰
    LKSThemeStripes   = 2,   // 清晰条纹
    LKSThemeCount     = 3,
    LKSThemeNone      = -1,  // 尚未选择任何主题：保持系统原生
};

@interface LKSThemeRenderer : NSObject

+ (NSUInteger)themeCount;

+ (NSString *)nameForTheme:(LKSTheme)theme;
+ (NSString *)detailForTheme:(LKSTheme)theme;
+ (UIColor *)accentColorForTheme:(LKSTheme)theme;

/// 轨道纹理，51 x 31 pt，scale 4，不透明。
/// rtl 为真时左右镜像，让主题装饰跟随从右往左的界面。
+ (nullable UIImage *)trackImageForTheme:(LKSTheme)theme on:(BOOL)on rtl:(BOOL)rtl;

/// 滑块纹理，24 x 24 pt，scale 4，透明背景，投影已烘焙进图。
+ (nullable UIImage *)knobImageForTheme:(LKSTheme)theme on:(BOOL)on;

/// 写轮眼的三勾玉路径，坐标系为 24 x 24（原点左上，中心 12,12）。
/// 注入层把它放进独立的 CAShapeLayer，空闲时可以缓慢旋转。
+ (UIBezierPath *)tomoePath;

/// 设置页用的静态预览：轨道 + 滑块合成的 51 x 31 圆角图。
+ (nullable UIImage *)previewImageForTheme:(LKSTheme)theme;

/// 在后台线程把某个主题的全部纹理（2 状态 × 2 方向 + 2 滑块）提前画好。
/// 1.1.1 起注入层在进程启动时就用它预热，主线程第一次画开关时直接命中缓存，
/// 不再同步跑 Core Graphics。绘制与读取都用锁保护，可从任意线程调用。
+ (void)prewarmTheme:(LKSTheme)theme;

+ (void)clearCache;

@end

NS_ASSUME_NONNULL_END
