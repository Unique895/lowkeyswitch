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
+ (UIBezierPath *)tomoePath;

#pragma mark - 写轮眼旋转动效（2.2.0）

/// 常驻慢转：整块圆盘匀速旋转，默认 8 秒一圈。
/// 圆盘本身径向对称，转起来看到的就是三勾玉在走。
/// 动画由 CA 渲染服务器执行，不产生每帧回调、不占 CPU；
/// 层离开层树时动画随之消失，无需手动清理。
/// 已在转、或正处于「拨动加速」中时，重复调用是空操作。
+ (void)startIdleSpinOnLayer:(CALayer *)layer;

/// 停掉常驻慢转（离屏 / 关主题 / 减弱动态效果时调用）。
+ (void)stopIdleSpinOnLayer:(CALayer *)layer;

/// 拨动瞬间：转满一圈。开启（reverse=NO）走 0.52s ease-out，转完接回慢转；
/// 关闭（reverse=YES）反向转 0.46s，转完停住。两种方向结束时相位都回到
/// 起点（±2π），所以摘掉动画不会有跳帧。resumeIdle 为 NO 时不接慢转。
+ (void)playKickSpinOnLayer:(CALayer *)layer reverse:(BOOL)reverse resumeIdle:(BOOL)resumeIdle;

/// 兼容旧调用：等价于 reverse:NO resumeIdle:YES。
+ (void)playAcceleratedSpinOnLayer:(CALayer *)layer;

/// 2.4.0：三套主题统一的「拨动动效」入口。全部交给 CA 渲染服务器执行，
/// 不产生每帧回调：
///   写轮眼   → 整盘转满一圈（1.6s）
///   日月星辰 → 自转半圈 + 缩放脉冲（太阳/月亮像天体转过来）
///   清晰条纹 → 自转四分之一圈 + 缩放脉冲（斜纹盘卡到位）
/// turningOn 决定旋转方向；动画都以上屏默认值收尾，摘掉不跳帧。
+ (void)playKickEffectOnLayer:(CALayer *)layer theme:(LKSTheme)theme turningOn:(BOOL)on;

/// 设置页用的静态预览：轨道 + 滑块合成的 51 x 31 圆角图。
+ (nullable UIImage *)previewImageForTheme:(LKSTheme)theme;

/// 在后台线程把某个主题的全部纹理（2 状态 × 2 方向 + 2 滑块）提前画好。
/// 1.1.1 起注入层在进程启动时就用它预热，主线程第一次画开关时直接命中缓存，
/// 不再同步跑 Core Graphics。绘制与读取都用锁保护，可从任意线程调用。
+ (void)prewarmTheme:(LKSTheme)theme;

+ (void)clearCache;

@end

NS_ASSUME_NONNULL_END
