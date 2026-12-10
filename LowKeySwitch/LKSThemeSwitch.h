//
//  LKSThemeSwitch.h
//  低调开关 - 独立主题控件
//
//  1.6.0：照搬参考插件 14 个主题类的**写法**，主题内容仍是我们自己的三套。
//
//  参考的 14 个主题既不是 HTML，也不是往 UISwitch.layer 上贴 CALayer，而是
//  一个个独立的 UIControl/UIView 子类（DayNightSwitch / StripedSwitch / ...），
//  统一接口：
//
//      hideNativeSwitch / setOn:animated: / changeAction /
//      didMoveToWindow / intrinsicContentSize / dns_disableAnimations /
//      dns_syncCustomSwitchState:animated: / dns_bypass
//
//  内部一律是 trackView + knobView + CAShapeLayer/CAGradientLayer 装饰层，
//  状态字段 _on / _moved / _dragging / _onBeforeDrag，并自己接管 tap/pan 手势。
//  装配只在 didSetupUI 里发生一次，之后状态变化只改 frame / alpha / 图片，
//  绝不重新建视图、绝不重绘纹理、绝不碰父视图的 layoutSubviews。
//
//  本类就是这个结构的最小实现：三套主题共用同一个控件，靠 setupDecorations
//  换装饰层。复杂质感由 LKSThemeRenderer 一次性烘焙的纹理提供（等价于参考
//  把重活交给 Metal GPU 的思路：主线程运行时零绘制）。
//

#import <UIKit/UIKit.h>
#import "LKSThemeRenderer.h"

NS_ASSUME_NONNULL_BEGIN

/// 主题控件在 UISwitch 视图树里的标记，隐藏原生子视图时要跳过它。
extern NSInteger const LKSThemeSwitchTag;

@interface LKSThemeSwitch : UIControl

/// 当前样式。setStyle: 会换纹理与装饰层，不重建视图。
@property (nonatomic) LKSTheme style;

/// 开 / 关。照搬参考的 _on。
@property (nonatomic, getter=isOn) BOOL on;

/// 减弱动效、进后台时置 YES：所有动画退化成直接赋值。
/// 对应参考的 dns_disableAnimations / _animationsDisabled。
@property (nonatomic) BOOL animationsDisabled;

/// 防递归标记。对应参考的 dns_bypass：注入层把状态回写 UISwitch 时先置 YES，
/// 避免 setOn: 的 hook 又反过来同步本控件。
@property (nonatomic) BOOL bypass;

/// 手势导致状态变化时回调，注入层用它把值回写给原生 UISwitch 并发送
/// UIControlEventValueChanged。对应参考的 changeAction。
@property (nonatomic, copy, nullable) void (^changeAction)(BOOL on);

- (instancetype)initWithFrame:(CGRect)frame style:(LKSTheme)style;

- (void)setOn:(BOOL)on animated:(BOOL)animated;

/// 对应参考 hook 的私有方法 setOn:animated:notifyingVisualElement:。
/// notify = NO 时只改视觉、不回调 changeAction。
- (void)setOn:(BOOL)on animated:(BOOL)animated notifyingVisualElement:(BOOL)notify;

- (void)setStyle:(LKSTheme)style animated:(BOOL)animated;

/// 对应参考的 dns_syncCustomSwitchState:animated:：由外部把原生 UISwitch
/// 的状态推过来，只更新视觉，不反向通知。
- (void)syncCustomSwitchState:(BOOL)on animated:(BOOL)animated;

/// 对应参考的 applyVisualStateAnimated: / layoutForCurrentStateAnimated:。
- (void)applyVisualStateAnimated:(BOOL)animated;

/// 对应参考的 dns_disableAnimations：停掉装饰层上的动画。
- (void)disableAnimations;

@end

NS_ASSUME_NONNULL_END
