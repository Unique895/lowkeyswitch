//
//  LKSThemeSwitch.m
//  低调开关 - 独立主题控件
//
//  结构照搬参考的 14 个主题类：trackView + knobView + CAShapeLayer 装饰，
//  _on / _moved / _dragging / _onBeforeDrag / _didSetupUI / _lastLayoutBounds
//  状态字段，自己接管 tap / pan 手势，装配只发生一次。
//

#import "LKSThemeSwitch.h"
#import <QuartzCore/QuartzCore.h>

NSInteger const LKSThemeSwitchTag = 0x4C4B54;   // 'LKST'

@interface LKSThemeSwitch () <UIGestureRecognizerDelegate>
@end

@implementation LKSThemeSwitch {
    UIImageView  *_trackView;      // 关闭态轨道（不透明，盖住原生开关）
    UIImageView  *_dayView;        // 开启态轨道，靠 alpha 淡入
    UIImageView  *_knobView;       // 滑块
    CAShapeLayer *_trackDecor;     // 轨道上的装饰（星辰 / 高光）
    CAShapeLayer *_knobDecor;      // 滑块上的装饰（写轮眼勾玉）
    CAShapeLayer *_shapeMask;      // 整颗开关的圆角遮罩

    BOOL   _on;
    BOOL   _moved;
    BOOL   _dragging;
    BOOL   _onBeforeDrag;
    BOOL   _didSetupUI;
    BOOL   _hasRenderedState;
    CGRect _lastLayoutBounds;
    CGFloat _dragStartX;
}

#pragma mark - 初始化（照搬 commonInit / didSetupUI，只跑一次）

- (instancetype)initWithFrame:(CGRect)frame style:(LKSTheme)style {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    _style = style;
    _on = NO;
    _animationsDisabled = NO;
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;
    self.clipsToBounds = NO;
    self.userInteractionEnabled = YES;
    self.tag = LKSThemeSwitchTag;
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    [self commonInit];
    return self;
}

- (instancetype)initWithFrame:(CGRect)frame {
    return [self initWithFrame:frame style:LKSThemeSharingan];
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    return [self initWithFrame:CGRectZero style:LKSThemeSharingan];
}

- (void)commonInit {
    if (_didSetupUI) return;
    _didSetupUI = YES;

    CGRect b = self.bounds;

    _trackView = [[UIImageView alloc] initWithFrame:b];
    _trackView.contentMode = UIViewContentModeScaleToFill;
    _trackView.userInteractionEnabled = NO;
    [self addSubview:_trackView];

    _dayView = [[UIImageView alloc] initWithFrame:b];
    _dayView.contentMode = UIViewContentModeScaleToFill;
    _dayView.alpha = 0.0;
    _dayView.userInteractionEnabled = NO;
    [self addSubview:_dayView];

    _trackDecor = [CAShapeLayer layer];
    _trackDecor.frame = b;
    _trackDecor.fillColor = UIColor.whiteColor.CGColor;
    _trackDecor.strokeColor = NULL;
    _trackDecor.actions = @{ @"opacity": [NSNull null], @"path": [NSNull null] };
    [_trackView.layer addSublayer:_trackDecor];

    _knobView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _knobView.contentMode = UIViewContentModeScaleToFill;
    _knobView.userInteractionEnabled = NO;
    [self addSubview:_knobView];

    _knobDecor = [CAShapeLayer layer];
    _knobDecor.fillColor = NULL;
    _knobDecor.lineWidth = 0.9;
    _knobDecor.actions = @{ @"opacity": [NSNull null], @"transform": [NSNull null] };
    [_knobView.layer addSublayer:_knobDecor];

    _shapeMask = [CAShapeLayer layer];
    _shapeMask.frame = b;
    _shapeMask.fillColor = UIColor.whiteColor.CGColor;
    _shapeMask.actions = @{ @"path": [NSNull null], @"frame": [NSNull null] };
    self.layer.mask = _shapeMask;

    UITapGestureRecognizer *tap =
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapGestureOccurred:)];
    tap.cancelsTouchesInView = NO;
    [self addGestureRecognizer:tap];

    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(panGestureOccurred:)];
    pan.cancelsTouchesInView = NO;
    pan.delegate = self;
    [self addGestureRecognizer:pan];

    [self reloadArtwork];
    [self setupDecorations];
    [self applyVisualStateAnimated:NO];
}

#pragma mark - 纹理（全部来自缓存，运行时零 Core Graphics 绘制）

- (void)reloadArtwork {
    _trackView.image = [LKSThemeRenderer trackImageForTheme:_style on:NO  rtl:NO];
    _dayView.image   = [LKSThemeRenderer trackImageForTheme:_style on:YES rtl:NO];
    _knobView.image  = [LKSThemeRenderer knobImageForTheme:_style on:_on];
}

/// 照搬参考每个主题的 setupXXX：装饰层在这里建好，之后只改 opacity / transform。
- (void)setupDecorations {
    _knobDecor.strokeColor = NULL;
    _trackDecor.opacity = 0.0;
    _knobDecor.opacity = 0.0;

    switch (_style) {
        case LKSThemeSharingan: {
            // 三勾玉已经烘焙进滑块纹理（注入层只有 track/day/knob 三层，
            // 没有第四层放勾玉）。这里如果再把勾玉描一遍就会重影，
            // 所以装饰层保持透明。
            // 2.2.0：旋转直接作用在 _knobView.layer 上 —— 整块圆盘径向对称，
            // 转起来就是三勾玉在走，不需要单独的勾玉图层。
            _knobDecor.opacity = 0.0;
            break;
        }
        case LKSThemeCelestial: {
            // 夜空里的三颗星，只在关闭态（夜）显示。
            UIBezierPath *stars = [UIBezierPath bezierPath];
            NSArray<NSValue *> *pts = @[
                [NSValue valueWithCGPoint:CGPointMake(13.0, 9.0)],
                [NSValue valueWithCGPoint:CGPointMake(22.0, 15.0)],
                [NSValue valueWithCGPoint:CGPointMake(11.0, 21.0)],
            ];
            for (NSValue *v in pts) {
                CGPoint p = v.CGPointValue;
                [stars appendPath:[UIBezierPath bezierPathWithOvalInRect:
                                   CGRectMake(p.x - 1.1, p.y - 1.1, 2.2, 2.2)]];
            }
            _trackDecor.path = stars.CGPath;
            _trackDecor.fillColor = [UIColor colorWithWhite:1.0 alpha:0.85].CGColor;
            _trackDecor.opacity = 1.0;
            break;
        }
        case LKSThemeStripes: {
            // 一道随切换扫过的高光，静止时不显示。
            _trackDecor.path = [UIBezierPath bezierPathWithRect:CGRectMake(-18.0, 0, 16.0, 31.0)].CGPath;
            _trackDecor.fillColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
            _trackDecor.opacity = 0.0;
            break;
        }
        default: break;
    }
}

#pragma mark - 布局（只摆自己的子视图，且带 bounds 指纹短路）

- (CGSize)intrinsicContentSize {
    return CGSizeMake(51.0, 31.0);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    // 照搬参考的 _lastLayoutBounds：bounds 没变就什么都不做。
    // 这是本控件唯一的 layoutSubviews 实现，作用在**自己**身上，
    // 绝不去 hook 宿主 UISwitch 的 layoutSubviews。
    if (CGRectEqualToRect(self.bounds, _lastLayoutBounds)) return;
    _lastLayoutBounds = self.bounds;

    CGRect b = self.bounds;
    _trackView.frame = b;
    _dayView.frame = b;
    _trackDecor.frame = b;
    _shapeMask.frame = b;
    _shapeMask.path = [UIBezierPath bezierPathWithRoundedRect:b
                                                cornerRadius:CGRectGetHeight(b) / 2.0].CGPath;

    CGFloat side = CGRectGetHeight(b) * 0.82;   // 与注入层一致
    _knobView.bounds = CGRectMake(0, 0, side, side);
    _knobDecor.frame = CGRectMake((side - 24.0) / 2.0, (side - 24.0) / 2.0, 24.0, 24.0);
    [self applyVisualStateAnimated:NO];
}

#pragma mark - 视觉状态（照搬 applyVisualStateAnimated / layoutForCurrentStateAnimated:）

- (void)applyVisualStateAnimated:(BOOL)animated {
    CGRect b = self.bounds;
    CGFloat w = CGRectGetWidth(b);
    CGFloat h = CGRectGetHeight(b);
    if (w < 1.0 || h < 1.0) return;

    CGFloat side = h * 0.82;   // 与注入层一致
    if (CGRectGetWidth(_knobView.bounds) < 1.0) {
        _knobView.bounds = CGRectMake(0, 0, side, side);
        _knobDecor.frame = CGRectMake((side - 24.0) / 2.0, (side - 24.0) / 2.0, 24.0, 24.0);
    }

    CGFloat endX = _on ? (w - h / 2.0) : (h / 2.0);
    CGFloat dayAlpha = _on ? 1.0 : 0.0;
    CGFloat decorAlpha = (_style == LKSThemeCelestial && !_on) ? 1.0 : 0.0;

    void (^apply)(void) = ^{
        _knobView.center = CGPointMake(endX, h / 2.0);
        _dayView.alpha = dayAlpha;
        if (_style == LKSThemeCelestial) _trackDecor.opacity = decorAlpha;
        self.accessibilityValue = _on ? @"1" : @"0";
    };

    if (animated && !_animationsDisabled) {
        [UIView animateWithDuration:0.25 delay:0
                            options:(UIViewAnimationOptionCurveEaseInOut |
                                     UIViewAnimationOptionBeginFromCurrentState)
                         animations:apply completion:nil];
        [self playSwitchEffectFrom:!_on];
    } else {
        apply();
    }
    _hasRenderedState = YES;
    [self updateIdleSpin];
}

/// 2.4.0：取消常驻慢转。设置页这颗演示开关和注入到 App 里的开关保持一致 ——
/// 平时盘面静止，只有拨动那一刻转满一圈（1.6 秒），转完停住。
- (void)updateIdleSpin {
    [LKSThemeRenderer stopIdleSpinOnLayer:_knobView.layer];
}

/// 一次性换场特效：动画结束自动移除，不留常驻动画（比参考更省）。
- (void)playSwitchEffectFrom:(BOOL)wasOn {
    if (_animationsDisabled) return;
    if (UIAccessibilityIsReduceMotionEnabled()) return;

    // 2.4.0：三套主题统一动效（写轮眼整圈 / 日月星辰半圈 / 条纹四分之一圈）
    [LKSThemeRenderer playKickEffectOnLayer:_knobView.layer
                                      theme:_style
                                  turningOn:!wasOn];

    if (_style == LKSThemeStripes) {
        CABasicAnimation *sweep = [CABasicAnimation animationWithKeyPath:@"position.x"];
        sweep.fromValue = @(-10.0);
        sweep.toValue = @(CGRectGetWidth(self.bounds) + 10.0);
        sweep.duration = 0.42;
        sweep.removedOnCompletion = YES;
        _trackDecor.opacity = 1.0;
        [_trackDecor addAnimation:sweep forKey:@"lksSweep"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.44 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            _trackDecor.opacity = 0.0;
        });
    } else if (_style == LKSThemeCelestial) {
        CABasicAnimation *twinkle = [CABasicAnimation animationWithKeyPath:@"opacity"];
        twinkle.fromValue = @0.15;
        twinkle.toValue = @(wasOn ? 1.0 : 0.0);
        twinkle.duration = 0.36;
        twinkle.removedOnCompletion = YES;
        [_trackDecor addAnimation:twinkle forKey:@"lksTwinkle"];
    }
}

#pragma mark - 状态接口（照搬 setOn:animated:notifyingVisualElement: / dns_syncCustomSwitchState:animated:）

// 属性 setter 必须显式转发，否则编译器合成的 setOn: 只会改 _on 而不更新视觉。
- (void)setOn:(BOOL)on {
    [self setOn:on animated:NO];
}

- (BOOL)isOn {
    return _on;
}

- (void)setOn:(BOOL)on animated:(BOOL)animated {
    [self setOn:on animated:animated notifyingVisualElement:YES];
}

- (void)setOn:(BOOL)on animated:(BOOL)animated notifyingVisualElement:(BOOL)notify {
    BOOL changed = (on != _on);
    _on = on;
    [self reloadKnobArtwork];
    [self applyVisualStateAnimated:animated && changed];

    if (notify && changed && !_bypass && self.changeAction) {
        self.changeAction(on);
    }
}

- (void)syncCustomSwitchState:(BOOL)on animated:(BOOL)animated {
    // 外部（原生 UISwitch 的 setOn: hook）推状态进来，只改视觉，不反向通知。
    _bypass = YES;
    [self setOn:on animated:animated notifyingVisualElement:NO];
    _bypass = NO;
}

- (void)reloadKnobArtwork {
    UIImage *art = [LKSThemeRenderer knobImageForTheme:_style on:_on];
    if (_knobView.image != art) _knobView.image = art;
}

- (void)setStyle:(LKSTheme)style animated:(__unused BOOL)animated {
    if (_style == style) return;
    _style = style;
    [self reloadArtwork];
    [self setupDecorations];
    [self reloadKnobArtwork];
    [self applyVisualStateAnimated:NO];
}

- (void)setStyle:(LKSTheme)style {
    [self setStyle:style animated:NO];
}

- (void)disableAnimations {
    // 对应参考的 dns_disableAnimations：停掉装饰层动画，之后只做直接赋值。
    _animationsDisabled = YES;
    [_knobDecor removeAllAnimations];
    [_trackDecor removeAllAnimations];
    [LKSThemeRenderer stopIdleSpinOnLayer:_knobView.layer];
    _trackDecor.opacity = (_style == LKSThemeCelestial && !_on) ? 1.0 : 0.0;
}

- (void)setAnimationsDisabled:(BOOL)animationsDisabled {
    if (_animationsDisabled == animationsDisabled) return;
    _animationsDisabled = animationsDisabled;
    if (animationsDisabled) {
        [self disableAnimations];
    }
}

#pragma mark - 手势（照搬 tapGestureOccurred: / panGestureOccurred:，自己接管交互）

- (BOOL)gestureRecognizer:(__unused UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(__unused UIGestureRecognizer *)other {
    return YES;
}

- (void)tapGestureOccurred:(UITapGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateEnded) return;
    if (!self.enabled) return;
    [self setOn:!_on animated:YES];
}

- (void)panGestureOccurred:(UIPanGestureRecognizer *)gesture {
    if (!self.enabled) return;
    CGPoint p = [gesture locationInView:self];
    CGFloat w = CGRectGetWidth(self.bounds);
    CGFloat h = CGRectGetHeight(self.bounds);

    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
            _dragging = YES;
            _moved = NO;
            _onBeforeDrag = _on;
            _dragStartX = p.x;
            break;
        case UIGestureRecognizerStateChanged: {
            if (fabs(p.x - _dragStartX) > 3.0) _moved = YES;
            CGFloat x = MIN(MAX(p.x, h / 2.0), w - h / 2.0);
            // 拖动期间直接改 center，不走动画；这是唯一一处运行时改 frame 的地方，
            // 且只发生在用户手指拖动时，不在布局周期里。
            _knobView.center = CGPointMake(x, h / 2.0);
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            _dragging = NO;
            BOOL target = _moved ? (p.x >= w / 2.0) : !_onBeforeDrag;
            [self setOn:target animated:YES];
            break;
        }
        default: break;
    }
}

#pragma mark - 外观同步

- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled];
    self.userInteractionEnabled = enabled;
    self.alpha = enabled ? 1.0 : 0.5;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    // 照搬参考：离开窗口就停动画，回到窗口再按状态恢复。不拆视图、不重建。
    if (!self.window) {
        [self disableAnimations];
    } else if (!UIAccessibilityIsReduceMotionEnabled()) {
        _animationsDisabled = NO;
    }
    // 2.2.0：常驻慢转跟随上屏状态，离屏一律停。
    [self updateIdleSpin];
}

@end
