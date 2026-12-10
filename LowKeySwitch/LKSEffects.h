//
//  LKSEffects.h
//  低调开关 - 主题特效层
//
//  换场特效是「短命层」：动画播完自己从父层摘掉，不会留在开关的图层树里。
//  空闲动画是「长命层」：只有写轮眼的勾玉旋转和星辰闪烁，代价是纯粹的
//  GPU 合成，不经过主线程。
//

#import <QuartzCore/QuartzCore.h>
#import "LKSThemeRenderer.h"

NS_ASSUME_NONNULL_BEGIN

// Tweak.xm 是 Objective-C++，必须显式声明 C 链接，
// 否则会按 C++ 规则改名，和 LKSEffects.m 里的符号对不上。
#ifdef __cplusplus
extern "C" {
#endif

/// 播放一次换场特效。effect 是挂在开关覆盖层里的空容器。
void LKSPlayThemeEffect(CALayer *effect, LKSTheme theme, BOOL on, CGRect bounds);

/// 配置空闲动画。stars 是星点容器（内部自建三条星形），tomoe 是勾玉层。
/// 幂等：重复调用只会重设动画，不会叠加。
void LKSConfigureIdle(CALayer *stars, CALayer *tomoe,
                      LKSTheme theme, BOOL on, CGRect bounds);

/// 停掉全部空闲动画（开关滚出屏幕、进后台、关闭毛玻璃动效时调用）。
void LKSStopIdle(CALayer *stars, CALayer *tomoe);

/// 清空特效容器。
void LKSStopThemeEffect(CALayer *effect);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
