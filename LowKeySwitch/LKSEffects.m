//
//  LKSEffects.m
//  低调开关 - 主题特效层
//
//  全部用 CAShapeLayer / CAGradientLayer + CAAnimation 实现。
//  这些动画在渲染服务器（render server）里跑，不占主线程，
//  所以十几个开关同时有星光闪烁也不会掉帧。
//

#import "LKSEffects.h"
#import <UIKit/UIKit.h>
#import <math.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static NSString * const kLKSKeySpin     = @"lks.spin";
static NSString * const kLKSKeyTwinkle  = @"lks.twinkle";

static inline UIColor *LKSFXInk(unsigned rgb, CGFloat alpha) {
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0
                           alpha:alpha];
}

static UIBezierPath *LKSStarPath(CGFloat radius) {
    UIBezierPath *path = [UIBezierPath bezierPath];
    CGFloat waist = radius * 0.23;
    [path moveToPoint:CGPointMake(0, -radius)];
    [path addLineToPoint:CGPointMake(waist, -waist)];
    [path addLineToPoint:CGPointMake(radius, 0)];
    [path addLineToPoint:CGPointMake(waist, waist)];
    [path addLineToPoint:CGPointMake(0, radius)];
    [path addLineToPoint:CGPointMake(-waist, waist)];
    [path addLineToPoint:CGPointMake(-radius, 0)];
    [path addLineToPoint:CGPointMake(-waist, -waist)];
    [path closePath];
    return path;
}

#pragma mark - 换场特效

/// 一圈从滑块位置扩散（或收缩）的细环。
static void LKSRing(CALayer *canvas, CGPoint center, CGFloat radius, CGFloat width,
                    unsigned rgb, CGFloat alpha,
                    CFTimeInterval duration, BOOL expand) {
    CAShapeLayer *ring = [CAShapeLayer layer];
    ring.bounds = CGRectMake(0, 0, radius * 2, radius * 2);
    ring.position = center;
    ring.fillColor = nil;
    ring.strokeColor = LKSFXInk(rgb, alpha).CGColor;
    ring.lineWidth = width;
    ring.path = [UIBezierPath bezierPathWithOvalInRect:
        CGRectInset(ring.bounds, width / 2, width / 2)].CGPath;
    [canvas addSublayer:ring];

    CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    scale.fromValue = @(expand ? 0.42 : 1.55);
    scale.toValue   = @(expand ? 1.60 : 0.50);
    scale.duration  = duration;
    scale.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [ring addAnimation:scale forKey:@"scale"];

    CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
    fade.fromValue = @(expand ? 0.90 : 0.65);
    fade.toValue   = @0;
    fade.duration  = duration;
    [ring addAnimation:fade forKey:@"opacity"];
    ring.opacity = 0;
}

/// 一道倾斜的高光从另一侧扫过。
static void LKSBeam(CALayer *canvas, CGRect bounds, unsigned rgb, CGFloat alpha, CGFloat angle) {
    CGFloat width = bounds.size.width;
    CGFloat height = bounds.size.height;

    CAGradientLayer *beam = [CAGradientLayer layer];
    beam.bounds = CGRectMake(0, 0, height * 1.15, height * 2.6);
    beam.position = CGPointMake(-height, height / 2);
    UIColor *core = LKSFXInk(rgb, alpha);
    UIColor *clear = LKSFXInk(rgb, 0);
    beam.colors = @[(__bridge id)clear.CGColor,
                    (__bridge id)core.CGColor,
                    (__bridge id)clear.CGColor];
    beam.locations = @[@0, @0.5, @1];
    beam.transform = CATransform3DMakeRotation(angle, 0, 0, 1);
    [canvas addSublayer:beam];

    CABasicAnimation *move = [CABasicAnimation animationWithKeyPath:@"position.x"];
    move.fromValue = @(-height * 1.2);
    move.toValue   = @(width + height * 1.2);
    move.duration  = 0.46;
    move.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [beam addAnimation:move forKey:@"position.x"];
}

/// 一次性的暖光脉冲，用于写轮眼开启。
static void LKSFlash(CALayer *canvas, CGRect bounds, unsigned rgb, CGFloat alpha) {
    CGFloat height = bounds.size.height;
    LKSBeam(canvas, bounds, rgb, alpha, -0.30);
    CAShapeLayer *halo = [CAShapeLayer layer];
    halo.frame = bounds;
    halo.fillColor = nil;
    halo.strokeColor = LKSFXInk(rgb, alpha * 0.55).CGColor;
    halo.lineWidth = height * 0.06;
    halo.path = [UIBezierPath bezierPathWithRoundedRect:
        CGRectInset(bounds, height * 0.03, height * 0.03) cornerRadius:height / 2].CGPath;
    [canvas addSublayer:halo];

    CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
    fade.fromValue = @1;
    fade.toValue = @0;
    fade.duration = 0.5;
    [halo addAnimation:fade forKey:@"opacity"];
    halo.opacity = 0;
}

void LKSPlayThemeEffect(CALayer *effect, LKSTheme theme, BOOL on, CGRect bounds) {
    if (!effect || CGRectIsEmpty(bounds)) return;
    LKSStopThemeEffect(effect);

    CALayer *canvas = [CALayer layer];
    canvas.frame = effect.bounds;
    canvas.masksToBounds = YES;
    canvas.zPosition = 4;
    [effect addSublayer:canvas];

    CGFloat width = bounds.size.width;
    CGFloat height = bounds.size.height;
    CGPoint knobCenter = CGPointMake(on ? width - height / 2 : height / 2, height / 2);

    switch (theme) {
        case LKSThemeSharingan:
            LKSRing(canvas, knobCenter, height * 0.48, height * 0.075,
                    on ? 0xFF6B7E : 0x9AA0B4, 0.88, 0.50, on);
            if (on) LKSFlash(canvas, bounds, 0xFF4A60, 0.42);
            break;

        case LKSThemeCelestial:
            LKSBeam(canvas, bounds, on ? 0xFFF3C4 : 0xC4D8FF, on ? 0.72 : 0.46,
                    on ? -0.34 : 0.34);
            break;

        case LKSThemeStripes:
            LKSBeam(canvas, bounds, on ? 0xFFFFFF : 0xB6BDCA,
                    on ? 0.85 : 0.55, -0.62);
            break;

        default:
            break;
    }

    // 一次性画布：等到所有子动画播完，自己从开关图层树上摘掉。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.80 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (canvas.superlayer == effect) [canvas removeFromSuperlayer];
    });
}

void LKSStopThemeEffect(CALayer *effect) {
    if (!effect) return;
    NSArray<CALayer *> *children = [effect.sublayers copy];
    for (CALayer *layer in children) [layer removeFromSuperlayer];
}

#pragma mark - 空闲动画

static void LKSBuildStars(CALayer *stars, CGRect bounds) {
    // 先取快照再移除：sublayers 返回的是内部数组，边遍历边改会抛异常。
    NSArray<CALayer *> *stale = [stars.sublayers copy];
    for (CALayer *layer in stale) [layer removeFromSuperlayer];
    stars.frame = bounds;
    stars.masksToBounds = NO;

    CGFloat height = bounds.size.height;
    const CGFloat xs[] = {0.19, 0.55, 0.83};
    const CGFloat ys[] = {0.27, 0.71, 0.35};
    const CGFloat rs[] = {0.090, 0.068, 0.052};
    const CGFloat as[] = {0.86, 0.66, 0.52};

    for (NSUInteger i = 0; i < 3; i++) {
        CGFloat radius = height * rs[i];
        CAShapeLayer *star = [CAShapeLayer layer];
        star.bounds = CGRectMake(0, 0, radius * 2, radius * 2);
        star.position = CGPointMake(bounds.size.width * xs[i], bounds.size.height * ys[i]);
        star.path = LKSStarPath(radius).CGPath;
        star.fillColor = LKSFXInk(0xF2F7FF, 1).CGColor;
        star.shadowPath = star.path;
        star.shadowColor = LKSFXInk(0xBFD4FF, 1).CGColor;
        star.shadowOffset = CGSizeZero;
        star.shadowRadius = radius * 0.85;
        star.shadowOpacity = 0.55;
        star.opacity = as[i];
        [stars addSublayer:star];
    }
}

void LKSConfigureIdle(CALayer *stars, CALayer *tomoe,
                      LKSTheme theme, BOOL on, CGRect bounds) {
    LKSStopIdle(stars, tomoe);
    if (CGRectIsEmpty(bounds)) return;

    if (theme == LKSThemeSharingan && on && tomoe && !tomoe.hidden) {
        CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
        spin.fromValue = @0;
        spin.toValue = @(2 * M_PI);
        spin.duration = 7.0;
        spin.repeatCount = HUGE_VALF;
        spin.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        [tomoe addAnimation:spin forKey:kLKSKeySpin];
    }

    if (theme == LKSThemeCelestial && !on && stars) {
        if (stars.sublayers.count != 3) LKSBuildStars(stars, bounds);
        const CGFloat bases[] = {0.86, 0.66, 0.52};
        for (NSUInteger i = 0; i < stars.sublayers.count && i < 3; i++) {
            CALayer *star = stars.sublayers[i];
            CABasicAnimation *twinkle = [CABasicAnimation animationWithKeyPath:@"opacity"];
            twinkle.fromValue = @(bases[i]);
            twinkle.toValue = @(bases[i] * 0.24);
            twinkle.duration = 1.45 + i * 0.42;
            twinkle.autoreverses = YES;
            twinkle.repeatCount = HUGE_VALF;
            twinkle.timeOffset = i * 0.37;
            twinkle.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [star addAnimation:twinkle forKey:kLKSKeyTwinkle];
        }
    }
}

void LKSStopIdle(CALayer *stars, CALayer *tomoe) {
    [tomoe removeAnimationForKey:kLKSKeySpin];
    for (CALayer *star in stars.sublayers) [star removeAnimationForKey:kLKSKeyTwinkle];
}
