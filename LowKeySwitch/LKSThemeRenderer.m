//
//  LKSThemeRenderer.m
//  低调开关 - 主题渲染引擎
//
//  八套主题全部由 Core Graphics 程序化绘制，不需要任何 png 素材。
//
//  设计约束（来自 1.0.9 的教训）：
//    1. 只产出固定尺寸纹理，不产出「整颗开关」的合成图 —— 合成图没法做
//       滑块位移动画，而且尺寸一变就要重画。
//    2. 每张纹理在一个进程里只画一次，之后一直复用同一份 CGImage。
//    3. 1.1.1 起改用 UIGraphicsImageRenderer 绘制。它是官方文档明确说明
//       线程安全的绘制入口（UIGraphicsBeginImageContext 不是），
//       因此可以在 App 启动时把纹理放后台队列画好，主线程只做赋值。
//       1.1.0 之前在主线程同步绘制，正是「打开 App 卡一下」的原因之一。
//    4. 缓存读写用 os_unfair_lock 保护：后台预热在写，主线程在读。
//

#import "LKSThemeRenderer.h"
#import "LKSThemeFX.h"
#import <os/lock.h>
#import <dispatch/dispatch.h>
#import <math.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static const CGSize kLKSTrackSize = { 51.0, 31.0 };
static const CGSize kLKSKnobSize  = { 24.0, 24.0 };

/// 轨道与滑块统一按 4 倍超采样绘制，尺寸缩小时不会发虚。
static const CGFloat kLKSScale = 4.0;

/// 缓存按「主题编号」存进字典，不预分配数组 —— 主题数量因此没有上限。
///   track  key = theme*4 + on*2 + rtl
///   knob   key = theme*2 + on
///   preview key = theme
static NSMutableDictionary<NSNumber *, UIImage *> *gLKSTrack;
static NSMutableDictionary<NSNumber *, UIImage *> *gLKSKnob;
static NSMutableDictionary<NSNumber *, UIImage *> *gLKSPreview;
/// 清晰条纹切换动画专用素材（裸轨道 + 单条白条），不进主题注册表。
static NSMutableDictionary<NSNumber *, UIImage *> *gLKSStripeBare;
static NSMutableDictionary<NSNumber *, UIImage *> *gLKSStripeBar;

/// 缓存锁：后台线程预热写入，主线程读取。
static os_unfair_lock gLKSCacheLock = OS_UNFAIR_LOCK_INIT;

/// 霓虹呼吸液态玻璃的外观模式：NO=深色玻璃壳，YES=浅色玻璃壳。
/// 用线程局部存储：预热在后台队列、绘制在离屏同步块里，各自读自己线程的
/// 值，不会串色；写入方（注入层）只写主线程这一份。
static __thread BOOL gLKSNeonLight = NO;

#pragma mark - 颜色与基础图元

static inline UIColor *LKSColor(unsigned rgb, CGFloat alpha) {
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0
                           alpha:alpha];
}

static void LKSVerticalGradient(CGContextRef ctx, CGRect rect, unsigned top, unsigned bottom) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (!space) return;
    NSArray *colors = @[(__bridge id)LKSColor(top, 1).CGColor,
                        (__bridge id)LKSColor(bottom, 1).CGColor];
    CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, NULL);
    if (gradient) {
        // 端点之外继续延展：轨道 rect 与渐变范围等大，看似不会越界，
        // 但抗锯齿会在上下边缘留一圈半透明，露出底下的白色（球缘白边就是这么来的）。
        CGContextDrawLinearGradient(ctx, gradient,
                                    CGPointMake(CGRectGetMidX(rect), CGRectGetMinY(rect)),
                                    CGPointMake(CGRectGetMidX(rect), CGRectGetMaxY(rect)),
                                    kCGGradientDrawsBeforeStartLocation |
                                    kCGGradientDrawsAfterEndLocation);
        CGGradientRelease(gradient);
    }
    CGColorSpaceRelease(space);
}

/// 径向光晕：真实渐变，不是「一个实心圆」——1.0.6 的「只有纯色」就是这里画错了。
static void LKSGlow(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat radius,
                    unsigned rgb, CGFloat alpha) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (!space) return;
    NSArray *colors = @[(__bridge id)LKSColor(rgb, alpha).CGColor,
                        (__bridge id)LKSColor(rgb, 0).CGColor];
    CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, NULL);
    if (gradient) {
        CGContextDrawRadialGradient(ctx, gradient, CGPointMake(x, y), 0,
                                    CGPointMake(x, y), radius, 0);
        CGGradientRelease(gradient);
    }
    CGColorSpaceRelease(space);
}

static void LKSOval(CGContextRef ctx, CGRect rect, unsigned rgb, CGFloat alpha) {
    CGContextSetFillColorWithColor(ctx, LKSColor(rgb, alpha).CGColor);
    CGContextFillEllipseInRect(ctx, rect);
}

static void LKSStrokeOval(CGContextRef ctx, CGRect rect, unsigned rgb, CGFloat alpha, CGFloat width) {
    CGContextSetStrokeColorWithColor(ctx, LKSColor(rgb, alpha).CGColor);
    CGContextSetLineWidth(ctx, width);
    CGContextStrokeEllipseInRect(ctx, rect);
}

/// 45 度斜纹。spacing / width 都是点。
static void LKSDiagonalStripes(CGContextRef ctx, CGRect rect,
                               unsigned rgb, CGFloat alpha,
                               CGFloat spacing, CGFloat width) {
    CGContextSetStrokeColorWithColor(ctx, LKSColor(rgb, alpha).CGColor);
    CGContextSetLineWidth(ctx, width);
    CGFloat height = CGRectGetHeight(rect);
    for (CGFloat x = CGRectGetMinX(rect) - height; x < CGRectGetMaxX(rect) + height; x += spacing) {
        CGContextMoveToPoint(ctx, x, CGRectGetMaxY(rect));
        CGContextAddLineToPoint(ctx, x + height, CGRectGetMinY(rect));
        CGContextStrokePath(ctx);
    }
}

/// 沿胶囊上沿的一圈内高光，让轨道看起来有厚度。
///
/// 旧实现只画 -169°~-11° 的圆弧，半径是 height/2-1.8：
/// 弧的两端落在轨道高度的 42% 处（y≈13），既没贴住两端的圆角，也没接到腰线，
/// 就在轨道中间留下两个硬断头 —— 深色底上看起来像"中间多了一条横线"。
/// 现在按胶囊的真实几何走：从左腰 → 左上圆角 → 顶边 → 右上圆角 → 右腰，
/// 两端收在轨道最宽处，被滑块盖住或自然收边，不会再有悬空的断头。
static void LKSTopSheen(CGContextRef ctx, CGRect rect, CGFloat alpha) {
    CGRect inner = CGRectInset(rect, 1.8, 1.8);
    CGFloat radius = CGRectGetHeight(inner) / 2.0;
    if (radius <= 0) return;
    CGFloat cy   = CGRectGetMidY(rect);
    CGFloat left = CGRectGetMinX(inner);
    CGFloat right = CGRectGetMaxX(inner);
    CGFloat top  = CGRectGetMinY(inner);

    CGContextSetLineWidth(ctx, 1.1);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1 alpha:alpha].CGColor);
    // 用 AddArcToPoint 走两段 1/4 圆角，不碰角度正负：
    // UIKit 的坐标系 y 向下，AddArc 的 start/end/clockwise 在翻转空间里很容易画反。
    CGContextMoveToPoint(ctx, left, cy);
    CGContextAddArcToPoint(ctx, left, top, left + radius, top, radius);       // 左上圆角
    CGContextAddLineToPoint(ctx, right - radius, top);                        // 顶边
    CGContextAddArcToPoint(ctx, right, top, right, cy, radius);               // 右上圆角
    CGContextAddLineToPoint(ctx, right, cy);                                  // 右腰
    CGContextStrokePath(ctx);
}

/// 三段垂直渐变（顶 / 中 / 底）。开态那道绿需要腰段最饱和，
/// 只给两端的话中间会发灰。
static inline void LKSGradient3(CGContextRef ctx, CGRect rect,
                         unsigned top, unsigned mid, unsigned bottom) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (!space) return;
    NSArray *colors = @[(__bridge id)LKSColor(top, 1).CGColor,
                        (__bridge id)LKSColor(mid, 1).CGColor,
                        (__bridge id)LKSColor(bottom, 1).CGColor];
    CGFloat stops[] = { 0.0, 0.55, 1.0 };
    CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
    if (gradient) {
        // 端点之外继续延展：轨道 rect 与渐变范围等大，看似不会越界，
        // 但抗锯齿会在上下边缘留一圈半透明，露出底下的白色（球缘白边就是这么来的）。
        CGContextDrawLinearGradient(ctx, gradient,
                                    CGPointMake(CGRectGetMidX(rect), CGRectGetMinY(rect)),
                                    CGPointMake(CGRectGetMidX(rect), CGRectGetMaxY(rect)),
                                    kCGGradientDrawsBeforeStartLocation |
                                    kCGGradientDrawsAfterEndLocation);
        CGGradientRelease(gradient);
    }
    CGColorSpaceRelease(space);
}

/// 三段径向渐变：光源在 (x,y)，radius 处收到最外色，midStop 处是中间色。
/// 玻璃球的上亮下暗全靠它，实心圆做不出那层透光。
///
/// radius 必须大于「球心到光源距离 + 球半径」，否则光源对侧那一块没有渐变，
/// 只能被最外色铺平，球缘会像贴了一块死色。调用方传的组合已按这条校过：
///   条纹 0.26/0.34 → 1.428r，传 1.45r；鲸鱼开 0.32/0.44 → 1.544r，传 1.56r；
///   鲸鱼关 0.20/0.48 → 1.520r，传 1.54r。
/// midStop 按 radius 缩放，保持球面亮部比例不变（0.60×旧半径 ÷ 新半径）。
static inline void LKSRadial3(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat radius,
                              CGFloat midStop,
                              unsigned inner, unsigned mid, unsigned outer) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (!space) return;
    NSArray *colors = @[(__bridge id)LKSColor(inner, 1).CGColor,
                        (__bridge id)LKSColor(mid, 1).CGColor,
                        (__bridge id)LKSColor(outer, 1).CGColor];
    CGFloat stops[] = { 0.0, midStop, 1.0 };
    CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
    if (gradient) {
        // 光源偏左上，球的右下/右上到光源的距离会超过 radius（最远 1.5r）。
        // options 传 0 时超出部分完全透明，球底那层白色就会透出来，
        // 表现为球缘一道白月牙。必须延展外圈，让最外色铺满剩下的面积。
        CGContextDrawRadialGradient(ctx, gradient, CGPointMake(x, y), 0,
                                    CGPointMake(x, y), radius,
                                    kCGGradientDrawsBeforeStartLocation |
                                    kCGGradientDrawsAfterEndLocation);
        CGGradientRelease(gradient);
    }
    CGColorSpaceRelease(space);
}

#pragma mark - 写轮眼：几何常量（想改形状只改这一段）

// 全部按 UISwitch 的原生美术尺寸写死：
//   轨道 51 x 31，滑块 24 x 24（圆心恒在 12,12）。
static CGFloat const kSharinganArcCX    = 34.6;   // C 形描边圆心（关态朝向）
static CGFloat const kSharinganArcCY    = 15.5;
static CGFloat const kSharinganArcR     = 12.95;  // 由素材图 row31 / 顶端灰度剖面定标
static CGFloat const kSharinganArcW     = 3.20;
static CGFloat const kSharinganArcSweep = 92.0;   // 端点角度 -92° → +92°，开口朝滑块
static CGFloat const kSharinganFlowerX  = 37.0;   // 花槽中心（关态朝向）
static CGFloat const kSharinganFlowerY  = 15.5;
static CGFloat const kSharinganPetalOrbit = 4.72; // 花瓣圆心到花心的距离
static CGFloat const kSharinganPetalR     = 2.05;
static CGFloat const kSharinganFlowerR    = 3.15; // 花心圆（略小于月亮，让月牙占满花心）
static CGFloat const kSharinganMoonR      = 3.35; // 满月 / 月牙半径
static CGFloat const kSharinganFlowerAlpha = 0.34;// 花槽：纯白叠在轨道上的不透明度

static CGFloat const kSharinganTomoeOrbit = 6.45;  // 勾玉头圆心到滑块中心的距离
static CGFloat const kSharinganTomoeHead  = 2.40;  // 勾玉头半径
static CGFloat const kSharinganTomoeSweep = 1.20;  // 勾玉尾扫过的弧度
static CGFloat const kSharinganTomoeIn    = 0.22;  // 勾玉尾向圆心收的比例
static CGFloat const kSharinganTomoeTaper = 1.15;  // 勾玉尾收细的幂次
static CGFloat const kSharinganTomoeWidth = 0.70;  // 尾巴根部宽度 = 头半径 * 该系数
#define kSharinganPupilR 2.60  // 中心白点
static CGFloat const kSharinganDiscR      = 11.65; // 圆盘半径（24 坐标系，正好贴合滑块）

#pragma mark - 写轮眼：基础图元

static void LKSDot(CGContextRef ctx, CGFloat cx, CGFloat cy, CGFloat r, unsigned rgb, CGFloat alpha) {
    LKSOval(ctx, CGRectMake(cx - r, cy - r, r * 2, r * 2), rgb, alpha);
}

/// 五角星（points 顶点数，R 外半径，r 内半径）。
static UIBezierPath *LKSStarPath(CGPoint c, CGFloat R, CGFloat r, NSUInteger points) {
    UIBezierPath *path = [UIBezierPath bezierPath];
    NSUInteger n = points * 2;
    for (NSUInteger i = 0; i < n; i++) {
        CGFloat ang = (CGFloat)i / n * 2 * M_PI - M_PI / 2;
        CGFloat rad = (i % 2 == 0) ? R : r;
        CGPoint p = CGPointMake(c.x + cos(ang) * rad, c.y + sin(ang) * rad);
        if (i == 0) [path moveToPoint:p]; else [path addLineToPoint:p];
    }
    [path closePath];
    return path;
}

/// 勾玉的尾巴：沿圆周走 sweep 弧度、同时朝圆心收 inward，
/// 宽度按 (1-s)^taper 收细。头部那个圆由调用方单独补。
static UIBezierPath *LKSTomoeTailPath(CGFloat cx, CGFloat cy, CGFloat R, CGFloat B,
                                      CGFloat a, CGFloat sweep, CGFloat inward, CGFloat taper) {
    enum { n = 40 };
    CGPoint left[n + 1], right[n + 1];
    for (int i = 0; i <= n; i++) {
        CGFloat s = (CGFloat)i / n;
        CGFloat ang = a + sweep * s;
        CGFloat rad = R * (1 - inward * s);
        CGFloat px = cx + cos(ang) * rad;
        CGFloat py = cy + sin(ang) * rad;
        CGFloat ds = 0.002;
        CGFloat ang2 = a + sweep * (s + ds);
        CGFloat rad2 = R * (1 - inward * (s + ds));
        CGFloat qx = cx + cos(ang2) * rad2;
        CGFloat qy = cy + sin(ang2) * rad2;
        CGFloat tx = qx - px, ty = qy - py;
        CGFloat len = hypot(tx, ty);
        if (len < 1e-9) len = 1;
        CGFloat ux = -ty / len, uy = tx / len;          // 中心线法向
        CGFloat w = B * kSharinganTomoeWidth * pow(1 - s, taper);   // 头粗尾细
        left[i]  = CGPointMake(px + ux * w, py + uy * w);
        right[i] = CGPointMake(px - ux * w, py - uy * w);
    }
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:left[0]];
    for (int i = 1; i <= n; i++) [p addLineToPoint:left[i]];
    for (int i = n; i >= 0; i--) [p addLineToPoint:right[i]];
    [p closePath];
    return p;
}

/// 径向「镜片」：coreStop 之前是纯色，之后柔化到全透明。
/// 用真实渐变而不是一个实心圆，边缘才不会出现一圈硬台阶。
static void LKSLens(CGContextRef ctx, CGFloat cx, CGFloat cy, CGFloat r,
                    unsigned rgb, CGFloat coreStop) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (!space) return;
    NSArray *colors = @[(__bridge id)LKSColor(rgb, 1).CGColor,
                        (__bridge id)LKSColor(rgb, 1).CGColor,
                        (__bridge id)LKSColor(rgb, 0).CGColor];
    CGFloat stops[] = { 0.0, coreStop, 1.0 };
    CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
    if (gradient) {
        CGContextDrawRadialGradient(ctx, gradient, CGPointMake(cx, cy), 0,
                                    CGPointMake(cx, cy), r, 0);
        CGGradientRelease(gradient);
    }
    CGColorSpaceRelease(space);
}

#pragma mark - 各主题的轨道

/// 写轮眼轨道：灰底渐变 + C 形白描边 + 8 瓣花槽（内嵌月牙 / 满月）+ 星点。
/// 所有装饰只按「关态朝向」画一次，on 时把整张 51x31 左右镜像 ——
/// 这样滑块换到哪一边，装饰永远精确落在另一侧，不会因为两套坐标写歪。
static void LKSDrawSharinganTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 打这个宏编译时把绘制体整段编掉：设置页二进制小一截，
    // 表里的函数指针依旧有效，行为与完整版完全一致。
    return;
#endif
    LKSVerticalGradient(ctx, rect, on ? 0x9DB2C2 : 0x8E8E8E,
                                  on ? 0x7492A8 : 0x6A6A6A);

    CGContextSaveGState(ctx);
    if (on) {
        CGContextTranslateCTM(ctx, CGRectGetWidth(rect), 0);
        CGContextScaleCTM(ctx, -1, 1);
    }

    static unsigned const kInk = 0xFDFEFF;

    // 1) C 形白描边：从 -92° 顺时针扫到 +92°，开口对准滑块
    UIBezierPath *arc = [UIBezierPath bezierPath];
    [arc addArcWithCenter:CGPointMake(kSharinganArcCX, kSharinganArcCY)
                   radius:kSharinganArcR
               startAngle:-kSharinganArcSweep * M_PI / 180
                 endAngle: kSharinganArcSweep * M_PI / 180
                clockwise:YES];
    CGContextSetStrokeColorWithColor(ctx, LKSColor(kInk, 1).CGColor);
    CGContextSetLineWidth(ctx, kSharinganArcW);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextAddPath(ctx, arc.CGPath);
    CGContextStrokePath(ctx);

    // 2) 固定装饰：一颗亮星 + 一颗暗星 + 上下各一对小圆点
    UIBezierPath *star = LKSStarPath(CGPointMake(28.8, 8.2), 1.50, 0.62, 5);
    CGContextSetFillColorWithColor(ctx, LKSColor(kInk, 1).CGColor);
    CGContextAddPath(ctx, star.CGPath);
    CGContextFillPath(ctx);

    UIBezierPath *spark = LKSStarPath(CGPointMake(33.6, 5.0), 1.05, 0.45, 5);
    CGContextSetFillColorWithColor(ctx, LKSColor(kInk, 0.50).CGColor);
    CGContextAddPath(ctx, spark.CGPath);
    CGContextFillPath(ctx);

    LKSDot(ctx, 23.4,  3.4, 0.95, kInk, 0.75);
    LKSDot(ctx, 26.8,  3.2, 1.00, kInk, 0.24);
    LKSDot(ctx, 23.4, 27.6, 0.95, kInk, 0.75);
    LKSDot(ctx, 26.8, 27.8, 1.00, kInk, 0.23);

    // 3) 8 瓣花凹槽：8 个小圆 + 花心圆合成一条路径，一次非零填充，
    //    重叠处不会因为多次叠加而颜色加深。
    CGMutablePathRef flower = CGPathCreateMutable();
    for (int i = 0; i < 8; i++) {
        CGFloat ang = (CGFloat)i / 8 * 2 * M_PI;
        CGFloat px = kSharinganFlowerX + cos(ang) * kSharinganPetalOrbit;
        CGFloat py = kSharinganFlowerY + sin(ang) * kSharinganPetalOrbit;
        CGPathAddEllipseInRect(flower, NULL,
            CGRectMake(px - kSharinganPetalR, py - kSharinganPetalR,
                       kSharinganPetalR * 2, kSharinganPetalR * 2));
    }
    CGPathAddEllipseInRect(flower, NULL,
        CGRectMake(kSharinganFlowerX - kSharinganFlowerR,
                   kSharinganFlowerY - kSharinganFlowerR,
                   kSharinganFlowerR * 2, kSharinganFlowerR * 2));
    CGContextSetFillColorWithColor(ctx, LKSColor(kInk, kSharinganFlowerAlpha).CGColor);
    CGContextAddPath(ctx, flower);
    CGContextFillPath(ctx);
    CGPathRelease(flower);

    // 4) 月亮：开态满月；关态白圆挖掉偏右下的一块变成月牙（偶奇填充，镂空处透出花槽）
    if (on) {
        LKSDot(ctx, kSharinganFlowerX, kSharinganFlowerY, kSharinganMoonR, kInk, 1.0);
    } else {
        UIBezierPath *moon = [UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(kSharinganFlowerX - kSharinganMoonR,
                       kSharinganFlowerY - kSharinganMoonR,
                       kSharinganMoonR * 2, kSharinganMoonR * 2)];
        [moon appendPath:[UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(kSharinganFlowerX + 2.05 - 2.62,
                       kSharinganFlowerY - 1.65 - 2.62, 5.24, 5.24)]];
        CGContextSetFillColorWithColor(ctx, LKSColor(kInk, 1).CGColor);
        CGContextAddPath(ctx, moon.CGPath);
        CGContextEOFillPath(ctx);
    }

    CGContextRestoreGState(ctx);
}

static void LKSDrawCelestialTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 打这个宏编译时把绘制体整段编掉：设置页二进制小一截，
    // 表里的函数指针依旧有效，行为与完整版完全一致。
    return;
#endif
    // 素材图：关态=炭灰夜空(球在左,星在右); 开态=晴空天蓝(球在右,白云在左下)。
    if (on) {
        // 晴天蓝底 + 左下角一朵白云，右半被太阳球压住。
        LKSVerticalGradient(ctx, rect, 0xA4E6FA, 0x83D2F0);
        CGContextSaveGState(ctx);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, 0.6), 1.2,
                                    LKSColor(0x4A6B7A, 0.22).CGColor);
        CGMutablePathRef cloud = CGPathCreateMutable();
        CGPathAddEllipseInRect(cloud, NULL, CGRectMake(8.0, 19.5, 17.0, 7.5));
        CGPathAddEllipseInRect(cloud, NULL, CGRectMake(11.0, 16.8, 8.0, 8.0));
        CGPathAddEllipseInRect(cloud, NULL, CGRectMake(16.5, 15.2, 7.5, 9.0));
        CGPathAddEllipseInRect(cloud, NULL, CGRectMake(7.2, 18.6, 6.5, 7.0));
        CGContextSetFillColorWithColor(ctx, LKSColor(0xFCFDFD, 0.98).CGColor);
        CGContextAddPath(ctx, cloud); CGContextFillPath(ctx);
        CGContextSetStrokeColorWithColor(ctx, LKSColor(0xC6CFD6, 0.75).CGColor);
        CGContextSetLineWidth(ctx, 0.7);
        CGContextAddPath(ctx, cloud); CGContextStrokePath(ctx);
        CGPathRelease(cloud);
        CGContextRestoreGState(ctx);
    } else {
        // 炭灰夜空（不是深蓝），球在左边，星星全部布在球右侧 x>28.5。
        LKSVerticalGradient(ctx, rect, 0x44494D, 0x33383C);
        LKSGlow(ctx, 15.5, 15.5, 20, 0x9AA6B0, 0.10);
        struct { CGFloat x, y, r, a; } stars[] = {
            { 33.0,  7.5, 1.25, 0.95}, { 43.5,  6.5, 0.95, 0.85},
            { 39.0, 13.5, 1.15, 0.92}, { 47.5, 15.0, 0.85, 0.80},
            { 31.5, 22.5, 1.05, 0.88}, { 44.0, 24.0, 1.30, 0.95},
            { 37.5, 26.5, 0.70, 0.70}, { 29.5, 15.5, 0.60, 0.65},
        };
        for (NSUInteger i = 0; i < sizeof stars / sizeof stars[0]; i++) {
            LKSGlow(ctx, stars[i].x, stars[i].y, stars[i].r * 3.0, 0xFFFFFF, stars[i].a * 0.30);
            LKSDot(ctx, stars[i].x, stars[i].y, stars[i].r, 0xFFFFFF, stars[i].a);
        }
    }
    // 不叠 LKSTopSheen：关态是深炭灰夜空，10% 的白弧在暗底上非常显眼，
    // 又被星星的光晕压断成几截，看着像一条断断续续的虚线；
    // 开态的 30% 白弧也在云和太阳球之间多出一道横线。星空/云朵本身就够看，
    // 这层高光只会变成划线，两态都去掉。
}

// 清晰条纹：三条白色圆角横条,按素材视频,长度自上而下递增 —— 上短、中中、下长。
// 起点对齐滑块边缘(2.8.0 起球径 31*0.90=27.9 单位,视觉直径约 25.6),
// 并留出一点余量,避免球边缘的抗锯齿把条纹根部吃掉。
//   关态球心 x=15.5,右缘 28.28 —— 条纹从 x≈29.0 向右生长;
//   开态球心 x=35.5,左缘 22.72 —— 条纹右端 x≈22.0,向左生长。
static const CGFloat kLKSStripeBarY[3]   = { 10.0, 15.5, 21.0 };
static const CGFloat kLKSStripeBarLen[3] = { 8.0, 13.0, 18.0 };  // 上短 → 中中 → 下长
static const CGFloat kLKSStripeBarH      = 2.0;

/// 2.8.0：换成参考图的鼠尾草绿 —— 开态 #ACB3A7 系，关态压深两档。
/// 两态依旧一眼能分出开合，但都不再是高饱和色；原来关态是石墨灰，
/// 现在改成灰绿，和球上的灰绿环是同一套色。
static void LKSStripeBase(CGContextRef ctx, CGRect rect, BOOL on) {
    LKSVerticalGradient(ctx, rect, on ? 0xBDC3B8 : 0x92998E,
                             on ? 0xACB3A7 : 0x858C81);
}

/// 单条白条（圆角横条）；调用方负责 shadow / 填充色。
static void LKSAddStripeBar(CGContextRef ctx, BOOL on, int i) {
    CGFloat y = kLKSStripeBarY[i] - kLKSStripeBarH / 2.0;
    CGRect bar = on
        ? CGRectMake(22.0 - kLKSStripeBarLen[i], y, kLKSStripeBarLen[i], kLKSStripeBarH)   // 开态:右端贴球左缘
        : CGRectMake(29.0, y, kLKSStripeBarLen[i], kLKSStripeBarH);                        // 关态:左端贴球右缘
    UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:bar
                                                cornerRadius:kLKSStripeBarH / 2.0];
    CGContextAddPath(ctx, p.CGPath);
    CGContextFillPath(ctx);
}

static void LKSDrawStripeTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 打这个宏编译时把绘制体整段编掉：设置页二进制小一截，
    // 表里的函数指针依旧有效，行为与完整版完全一致。
    return;
#endif
    LKSStripeBase(ctx, rect, on);
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 0.5), 0.9, LKSColor(0x000000, 0.12).CGColor);
    CGContextSetFillColorWithColor(ctx, LKSColor(0xFAFAFA, 0.98).CGColor);
    for (int i = 0; i < 3; i++) LKSAddStripeBar(ctx, on, i);
    CGContextRestoreGState(ctx);
}

#pragma mark - 半透简约：几何常量（51 x 31 设计坐标）

// 整个主题只有两块东西：一颗圆润的胶囊轨道，和嵌在上下边缘里的白色牙列。
// 牙齿是「宽口朝外、窄口朝内」的楔形圆角块 —— 外侧贴住胶囊边（随后被胶囊
// 裁掉，看起来像从边缘咬进去），内侧收窄并带大圆角，牙与牙之间留一道细缝。
//   牙数 5、牙距 9.17、牙宽 7.95 —— 牙缝 1.2，正是视频里那条清楚的粉色窄槽。
//   深度从 1.4 渐变到 6.3：贴着球的那一颗几乎看不见，最远的一颗咬得最深。
static CGFloat const kGlassW = 51.0;
static CGFloat const kGlassH = 31.0;
static CGFloat const kGlassToothOutW  = 7.95;   // 牙在外缘的宽度
static CGFloat const kGlassToothInW   = 7.00;   // 牙在内缘的宽度
static CGFloat const kGlassToothRIn   = 2.70;   // 内缘圆角（牙根）
static CGFloat const kGlassToothROut  = 0.34;   // 外缘圆角（很小，会被裁掉）
static CGFloat const kGlassToothPitch = 9.17;   // 牙距
static CGFloat const kGlassToothBase  = 28.30;  // 关态牙列中心 x
enum { kGlassToothCount = 5 };   // 用 enum 而不是 const int：
                                 // 后面要拿它当数组长度，const int 在 C 里是 VLA。
static CGFloat const kGlassDepthNear  = 1.40;   // 贴球那一颗的深度
static CGFloat const kGlassDepthFar   = 6.30;   // 最远那一颗的深度
static CGFloat const kGlassDepthRange = 26.30;  // 深度从近到远跨过的距离
static CGFloat const kGlassKnobOffX   = 15.50;  // 关态球心 x

/// 按比例压暗一个 RGB（0xRRGGBB），用于从主色推出阴影色。
static inline unsigned LKSShadeRGB(unsigned rgb, CGFloat f) {
    unsigned r = (unsigned)lround(((rgb >> 16) & 0xFF) * f);
    unsigned g = (unsigned)lround(((rgb >>  8) & 0xFF) * f);
    unsigned b = (unsigned)lround(( rgb        & 0xFF) * f);
    return (MIN(r, 255u) << 16) | (MIN(g, 255u) << 8) | MIN(b, 255u);
}

/// 单侧淡出：从 rect 的一端（alpha）线性淡到另一端（0）。
static void LKSVerticalFade(CGContextRef ctx, CGRect rect, unsigned rgb,
                            CGFloat alpha, BOOL fromTop) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (!space) return;
    NSArray *colors = @[(__bridge id)LKSColor(rgb, alpha).CGColor,
                        (__bridge id)LKSColor(rgb, 0).CGColor];
    CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, NULL);
    if (g) {
        CGPoint p0 = CGPointMake(CGRectGetMidX(rect),
                                 fromTop ? CGRectGetMinY(rect) : CGRectGetMaxY(rect));
        CGPoint p1 = CGPointMake(CGRectGetMidX(rect),
                                 fromTop ? CGRectGetMaxY(rect) : CGRectGetMinY(rect));
        CGContextDrawLinearGradient(ctx, g, p0, p1, 0);
        CGGradientRelease(g);
    }
    CGColorSpaceRelease(space);
}

/// 四角分别指定圆角的凸四边形，一次成路径（牙齿就是这样一个四边形）。
static void LKSAddRoundQuad(CGMutablePathRef path, const CGPoint *pts,
                            const CGFloat *radii, int n) {
    for (int i = 0; i < n; i++) {
        CGPoint p0 = pts[(i + n - 1) % n], p1 = pts[i], p2 = pts[(i + 1) % n];
        CGFloat v1x = p1.x - p0.x, v1y = p1.y - p0.y;
        CGFloat v2x = p2.x - p1.x, v2y = p2.y - p1.y;
        CGFloat l1 = hypot(v1x, v1y), l2 = hypot(v2x, v2y);
        if (l1 < 1e-6 || l2 < 1e-6) continue;
        CGFloat t1 = MIN(radii[i], l1 * 0.48), t2 = MIN(radii[i], l2 * 0.48);
        CGPoint a = CGPointMake(p1.x - v1x / l1 * t1, p1.y - v1y / l1 * t1);
        CGPoint b = CGPointMake(p1.x + v2x / l2 * t2, p1.y + v2y / l2 * t2);
        if (i == 0) CGPathMoveToPoint(path, NULL, a.x, a.y);
        else        CGPathAddLineToPoint(path, NULL, a.x, a.y);
        CGPathAddQuadCurveToPoint(path, NULL, p1.x, p1.y, b.x, b.y);
    }
    CGPathCloseSubpath(path);
}

/// 单颗牙：外缘略微伸出胶囊（-0.9 / H+0.9），由外层 clip 裁掉，
/// 于是牙看起来是从胶囊边缘「咬」进去的，而不是贴在里面的贴纸。
static CGMutablePathRef LKSGlassToothPath(CGFloat cx, CGFloat depth, BOOL bottom) {
    CGFloat yo = bottom ? kGlassH + 0.9 : -0.9;
    CGFloat yi = bottom ? kGlassH - depth : depth;
    CGPoint pts[4] = {
        { cx - kGlassToothOutW / 2, yo }, { cx + kGlassToothOutW / 2, yo },
        { cx + kGlassToothInW  / 2, yi }, { cx - kGlassToothInW  / 2, yi },
    };
    CGFloat radii[4] = { kGlassToothROut, kGlassToothROut,
                         kGlassToothRIn,  kGlassToothRIn };
    CGMutablePathRef p = CGPathCreateMutable();
    LKSAddRoundQuad(p, pts, radii, 4);
    return p;
}

/// 牙列位置与深度：越远离滑块越深。靠近滑块的那一颗几乎贴着轨道边，
/// 所以滑块一侧永远是光滑的圆头，只有另一端才露出齿列。
static void LKSGlassTeeth(CGFloat *cxs, CGFloat *depths) {
    for (int i = 0; i < kGlassToothCount; i++) {
        CGFloat cx = kGlassToothBase + (i - (kGlassToothCount - 1) / 2.0) * kGlassToothPitch;
        cx = MIN(MAX(cx, 3.51), kGlassW - 3.51);
        CGFloat d = MIN(1.0, fabs(cx - kGlassKnobOffX) / kGlassDepthRange);
        d = pow(d, 0.60);
        cxs[i] = cx;
        depths[i] = kGlassDepthNear + (kGlassDepthFar - kGlassDepthNear) * d;
    }
}

/// 半透简约轨道：胶囊底色 + 上下边缘各 5 颗嵌入式白牙。
/// 关态按「球在左、牙列偏右」画一次；开态把整张纹理水平镜像，牙齿自动换边。
/// 牙色固定取近白：浅色界面里几乎与白色 cell 融为一体（看起来像被咬出的缺口），
/// 深色界面下则是干净的象牙白 —— 一套纹理同时适配明暗两种外观，不用重画。
static void LKSDrawGlassTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 打这个宏编译时把绘制体整段编掉：设置页二进制小一截，
    // 表里的函数指针依旧有效，行为与完整版完全一致。
    return;
#endif
    CGContextSaveGState(ctx);
    if (on) {
        CGContextTranslateCTM(ctx, CGRectGetWidth(rect), 0);
        CGContextScaleCTM(ctx, -1, 1);
    }

    unsigned base = on ? 0xA6BE7F : 0xD18A8D;
    unsigned ink  = LKSShadeRGB(base, 0.56);

    // 1) 胶囊底色。视频里是均匀的哑光色，没有可见的纵向渐变。
    CGContextSetFillColorWithColor(ctx, LKSColor(base, 1.0).CGColor);
    CGContextFillRect(ctx, rect);

    // 2) 上下边缘压暗：牙齿嵌进轨道的地方要有一层内阴影，
    //    否则牙会像贴纸一样浮在胶囊上，没有「咬进去」的厚度。
    CGFloat band = 5.0;
    LKSVerticalFade(ctx, CGRectMake(0, 0, kGlassW, band),
                    LKSShadeRGB(base, 0.88), 0.34, YES);
    LKSVerticalFade(ctx, CGRectMake(0, kGlassH - band, kGlassW, band),
                    LKSShadeRGB(base, 0.88), 0.34, NO);

    CGFloat cxs[kGlassToothCount], depths[kGlassToothCount];
    LKSGlassTeeth(cxs, depths);

    // 3) 牙列：整体打一层柔和阴影再填色。阴影沿每条子路径内外同时扩散，
    //    牙缝因此自然发暗 —— 这就是白天唯一能看见的「齿痕」。
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 0.1), 0.85, LKSColor(ink, 0.36).CGColor);
    CGContextSetFillColorWithColor(ctx, LKSColor(0xF4F2F2, 1.0).CGColor);
    CGMutablePathRef teeth = CGPathCreateMutable();
    for (int i = 0; i < kGlassToothCount; i++) {
        for (int b = 0; b < 2; b++) {
            CGMutablePathRef t = LKSGlassToothPath(cxs[i], depths[i], b == 1);
            CGPathAddPath(teeth, NULL, t);
            CGPathRelease(t);
        }
    }
    CGContextAddPath(ctx, teeth);
    CGContextFillPath(ctx);
    CGPathRelease(teeth);
    CGContextRestoreGState(ctx);

    // 4) 牙缝里的一根细刺：从牙龈一直划到胶囊边缘，白天是齿痕的延伸。
    CGContextSetStrokeColorWithColor(ctx, LKSColor(ink, 0.30).CGColor);
    CGContextSetLineWidth(ctx, 0.34);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    for (int i = 0; i < kGlassToothCount - 1; i++) {
        CGFloat gx = (cxs[i] + cxs[i + 1]) / 2.0;
        CGFloat dep = MIN(depths[i], depths[i + 1]);
        CGFloat lean = (i >= (kGlassToothCount - 1) / 2) ? 0.35 : -0.35;
        CGContextMoveToPoint(ctx, gx, dep * 0.60);
        CGContextAddLineToPoint(ctx, gx + lean, 0.0);
        CGContextMoveToPoint(ctx, gx, kGlassH - dep * 0.60);
        CGContextAddLineToPoint(ctx, gx + lean, kGlassH);
    }
    CGContextStrokePath(ctx);

    CGContextRestoreGState(ctx);
}

#pragma mark - 晴云星月（关 = 白天橙 + 粉云 + 太阳，开 = 夜蓝 + 紫月牙 + 星）

// 全部数值直接取自设计稿（51 x 31 逻辑坐标），改一个数就能整体调位置。
static void LKSClearSkyStar(CGContextRef ctx, CGFloat cx, CGFloat cy, CGFloat r,
                            unsigned rgb, CGFloat waist) {
    // 四角闪光星：四个尖在 0/90/180/270，四个腰点收进 waist 倍。
    // 不用 LKSStarPath（那个是五角星），素材里是四角小闪。
    CGMutablePathRef path = CGPathCreateMutable();
    for (int i = 0; i < 8; i++) {
        CGFloat a  = -M_PI_2 + i * M_PI / 4.0;
        CGFloat rr = (i % 2 == 0) ? r : r * waist;
        CGFloat x  = cx + cos(a) * rr;
        CGFloat y  = cy + sin(a) * rr;
        if (i == 0) CGPathMoveToPoint(path, NULL, x, y);
        else        CGPathAddLineToPoint(path, NULL, x, y);
    }
    CGPathCloseSubpath(path);
    CGContextSetFillColorWithColor(ctx, LKSColor(rgb, 1.0).CGColor);
    CGContextAddPath(ctx, path);
    CGContextFillPath(ctx);
    CGPathRelease(path);
}

static void LKSClearSkyCrescent(CGContextRef ctx, CGFloat cx, CGFloat cy,
                                CGFloat R, CGFloat r, CGFloat dx, CGFloat dy,
                                unsigned rgb) {
    // 两个圆做奇偶填充：外圆减去偏移的内圆，剩下的就是弯月。
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathAddEllipseInRect(path, NULL, CGRectMake(cx - R, cy - R, R * 2, R * 2));
    CGPathAddEllipseInRect(path, NULL,
        CGRectMake(cx + dx - r, cy + dy - r, r * 2, r * 2));
    CGContextSetFillColorWithColor(ctx, LKSColor(rgb, 1.0).CGColor);
    CGContextAddPath(ctx, path);
    CGContextEOFillPath(ctx);
    CGPathRelease(path);
}

static void LKSClearSkySun(CGContextRef ctx, CGFloat cx, CGFloat cy,
                           CGFloat d, int rays) {
    CGFloat r = d / 2.0;
    CGContextSaveGState(ctx);
    // 光芒只铺在左上到右上的半圈，被云挡住下半部分
    CGContextSetStrokeColorWithColor(ctx, LKSColor(0xFFC72A, 1.0).CGColor);
    CGContextSetLineWidth(ctx, 0.55);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    for (int i = 0; i < rays; i++) {
        CGFloat a = -M_PI * 1.08 + i * (M_PI * 0.86 / (CGFloat)MAX(1, rays - 1));
        CGContextMoveToPoint(ctx, cx + cos(a) * (r + 0.45),
                                  cy + sin(a) * (r + 0.45));
        CGContextAddLineToPoint(ctx, cx + cos(a) * (r + 2.05),
                                     cy + sin(a) * (r + 2.05));
    }
    CGContextStrokePath(ctx);
    CGContextSetFillColorWithColor(ctx, LKSColor(0xFCA511, 1.0).CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(cx - r, cy - r, d, d));
    CGContextRestoreGState(ctx);
}

static void LKSClearSkyCloud(CGContextRef ctx, CGFloat cx, CGFloat cy,
                             CGFloat w, CGFloat h, unsigned rgb) {
    // 三团圆弧 + 平底：左小、中最大、右中，和素材里的云朵轮廓一致
    CGFloat left = cx - w / 2, right = cx + w / 2;
    CGFloat top  = cy - h / 2, bot   = cy + h / 2;
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathAddEllipseInRect(path, NULL,
        CGRectMake(left, bot - h * 0.82, h * 0.82, h * 0.82));
    CGPathAddEllipseInRect(path, NULL,
        CGRectMake(left + w * 0.20, top, h * 1.02, h * 1.02));
    CGPathAddEllipseInRect(path, NULL,
        CGRectMake(right - h * 0.74, bot - h * 0.74, h * 0.74, h * 0.74));
    CGFloat bx = left + h * 0.18;
    CGFloat bw = (right - h * 0.22) - bx;
    CGPathAddRoundedRect(path, NULL,
        CGRectMake(bx, bot - h * 0.46, bw, h * 0.46), h * 0.23, h * 0.23);
    CGContextSetFillColorWithColor(ctx, LKSColor(rgb, 1.0).CGColor);
    CGContextAddPath(ctx, path);
    CGContextFillPath(ctx);
    CGPathRelease(path);
}

// 2.8.1：轨道渐变端点抽成一处，注入层的衬底要垫同一条渐变。
// 开态的系统轨道是绿色，纹理底边那一行抗锯齿是半透明的，绿会从胶囊
// 下沿透出来，在靛蓝底上成一条青绿细线；关态透出的是系统灰，橙底上
// 让边缘发脏。垫同色渐变后两种状态都严丝合缝。
static void LKSClearSkyTrackColors(BOOL on, uint32_t *top, uint32_t *bottom) {
    if (top)    *top    = on ? 0x3C15FF : 0xFF5A3C;
    if (bottom) *bottom = on ? 0x3209F2 : 0xF24A2C;
}

static void LKSDrawClearSkyTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 打这个宏编译时把绘制体整段编掉：设置页二进制小一截，
    // 表里的函数指针依旧有效，行为与完整版完全一致。
    return;
#endif
    uint32_t top = 0, bottom = 0;
    LKSClearSkyTrackColors(on, &top, &bottom);
    if (on) {
        // 夜晚：靛蓝，色差不做大，避免和系统的「开关已开」蓝混淆
        LKSVerticalGradient(ctx, rect, top, bottom);
        // 左下的紫月牙 + 四颗星（2 金 2 紫）
        LKSClearSkyCrescent(ctx, 12.2, 18.2, 5.8, 5.2, 2.2, 1.0, 0x7D51FF);
        LKSClearSkyStar(ctx, 15.2, 15.4, 2.40, 0xCCA64E, 0.38);
        LKSClearSkyStar(ctx, 18.7,  7.7, 1.62, 0xCCA64E, 0.38);
        LKSClearSkyStar(ctx, 13.9,  9.9, 1.80, 0x7D51FF, 0.36);
        LKSClearSkyStar(ctx, 19.8, 12.5, 1.52, 0x7D51FF, 0.36);
    } else {
        // 白天：橙红，右侧一朵大云 + 一小朵，太阳从云后露出来
        LKSVerticalGradient(ctx, rect, top, bottom);
        LKSClearSkySun(ctx, 36.9, 11.8, 9.8, 5);
        LKSClearSkyCloud(ctx, 39.0, 17.6, 15.0, 8.6, 0xFDC7BC);
        LKSClearSkyCloud(ctx, 31.2, 23.9,  9.4, 5.5, 0xFDC7BC);
    }
    // 不叠 LKSTopSheen：素材是纯色平面插画，那道 1.1 宽的白弧在深蓝上
    // 会变成一条浅紫划痕，反而破坏干净感。
}

#pragma mark - 昼夜琉璃（关 = 琥珀黄 + work + 太阳，开 = 琉璃紫 + sleep + 月牙）

// 数值取自素材：玻璃珠与轨道等高，文字贴在球另一侧，字号 5.1 是为了在
// 51 x 31 里既看得清又不压到球。球径系数（1.091）现在放在主题注册表里，
// 注入层和预览图都从这里取，不再各写一份。
static CGFloat const kLiquidLabelOffX = 40.4;
static CGFloat const kLiquidLabelOnX  = 11.6;
static CGFloat const kLiquidLabelSize = 5.1;

// 2.8.1：轨道渐变端点抽成一处。注入层的衬底要垫同一条渐变，
// 否则圆角外会露出一圈与轨道色不同的边（顶部亮紫、衬底中间紫）。
static void LKSLiquidTrackColors(BOOL on, uint32_t *top, uint32_t *bottom) {
    if (top)    *top    = on ? 0x8A4BEC : 0xFFE07A;
    if (bottom) *bottom = on ? 0x40138A : 0xF7AE0D;
}

static void LKSDrawLiquidLabel(CGContextRef ctx, BOOL on) {
    NSString *text = on ? @"sleep" : @"work";
    CGFloat cx = on ? kLiquidLabelOnX : kLiquidLabelOffX;
    UIFont *font = [UIFont systemFontOfSize:kLiquidLabelSize weight:UIFontWeightSemibold];
    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.94],
    };
    CGSize size = [text sizeWithAttributes:attrs];

    // rtl 时整张轨道纹理被水平翻转（LKSMakeTrack 里做的），文字要再翻回来，
    // 否则会变成镜像的 "krow"。
    CGAffineTransform t = CGContextGetCTM(ctx);
    BOOL mirrored = (t.a < 0);

    CGContextSaveGState(ctx);
    if (mirrored) {
        CGContextTranslateCTM(ctx, kLKSTrackSize.width, 0);
        CGContextScaleCTM(ctx, -1, 1);
    }
    UIGraphicsPushContext(ctx);
    [text drawAtPoint:CGPointMake(cx - size.width / 2.0, 15.5 - size.height / 2.0)
       withAttributes:attrs];
    UIGraphicsPopContext();
    CGContextRestoreGState(ctx);
}

static void LKSDrawLiquidTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 打这个宏编译时把绘制体整段编掉：设置页二进制小一截，
    // 表里的函数指针依旧有效，行为与完整版完全一致。
    return;
#endif
    // 2.4.6：原来在轨道上沿贴了一道反光弧，又在里面套了一圈内描边。
    // 这两道在 51 x 31 的尺寸下缩小后就是两条白线，压在饱和的黄/紫上
    // 特别扎眼。现在整条轨道只剩「上亮下暗」的纯渐变，厚度全靠明暗。
    uint32_t top = 0, bottom = 0;
    LKSLiquidTrackColors(on, &top, &bottom);
    LKSVerticalGradient(ctx, rect, top, bottom);

    LKSDrawLiquidLabel(ctx, on);
}

static void LKSDrawLiquidKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 打这个宏编译时把绘制体整段编掉：设置页二进制小一截，
    // 表里的函数指针依旧有效，行为与完整版完全一致。
    return;
#endif
    CGFloat r  = CGRectGetWidth(circle) / 2.0;
    CGFloat cx = CGRectGetMidX(circle), cy = CGRectGetMidY(circle);

    // 2.4.6：原来这里画了一整圈细环、又在球顶叠了一段亮弧，缩到 24 点后
    // 就是「球里还套着一个圆」。现在球体只靠三段渐变撑起来——上白下透的
    // 主体、左上柔光、底部反光，边界全部交给 LKSMakeKnob 烘焙的投影。
    CGContextSaveGState(ctx);
    UIBezierPath *clip = [UIBezierPath bezierPathWithOvalInRect:circle];
    [clip addClip];

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) { CGContextRestoreGState(ctx); return; }
    CGFloat stops2[2] = { 0.0, 1.0 };
    CGFloat stops3[3] = { 0.0, 0.55, 1.0 };

    // 主体：上 0.63 / 下 0.34。LKSMakeKnob 已经铺了 0.30 的底，
    // 按 1-(1-.3)(1-a) 折算，叠完正好是设计稿的 0.74 → 0.54。
    CGFloat bodyComp[8] = { 1, 1, 1, 0.63,   1, 1, 1, 0.34 };
    CGGradientRef body = CGGradientCreateWithColorComponents(cs, bodyComp, stops2, 2);
    if (body) {
        CGContextDrawLinearGradient(ctx, body,
            CGPointMake(cx, CGRectGetMinY(circle)),
            CGPointMake(cx, CGRectGetMaxY(circle)), 0);
        CGGradientRelease(body);
    }

    // 左上柔光：用渐变代替「填一个半透椭圆」，不然会看到一圈清晰的分界。
    CGFloat hiComp[12] = { 1, 1, 1, 0.24,   1, 1, 1, 0.09,   1, 1, 1, 0.0 };
    CGGradientRef hi = CGGradientCreateWithColorComponents(cs, hiComp, stops3, 3);
    if (hi) {
        CGContextDrawRadialGradient(ctx, hi,
            CGPointMake(cx - r * 0.16, cy - r * 0.50), 0,
            CGPointMake(cx - r * 0.16, cy - r * 0.50), r * 1.12, 0);
        CGGradientRelease(hi);
    }

    // 底部反光
    CGFloat loComp[12] = { 1, 1, 1, 0.10,   1, 1, 1, 0.03,   1, 1, 1, 0.0 };
    CGGradientRef lo = CGGradientCreateWithColorComponents(cs, loComp, stops3, 3);
    if (lo) {
        CGContextDrawRadialGradient(ctx, lo,
            CGPointMake(cx, cy + r * 0.72), 0,
            CGPointMake(cx, cy + r * 0.72), r * 0.72, 0);
        CGGradientRelease(lo);
    }

    // 底部一点暗，让玻璃珠有落地的重量，不至于像张白贴纸
    CGFloat dkComp[12] = { 0.35, 0.27, 0.24, 0.05,   0.35, 0.27, 0.24, 0.02,
                           0.35, 0.27, 0.24, 0.0 };
    CGGradientRef dk = CGGradientCreateWithColorComponents(cs, dkComp, stops3, 3);
    if (dk) {
        CGContextDrawRadialGradient(ctx, dk,
            CGPointMake(cx, cy + r * 0.62), 0,
            CGPointMake(cx, cy + r * 0.62), r * 0.92, 0);
        CGGradientRelease(dk);
    }

    CGColorSpaceRelease(cs);
    CGContextRestoreGState(ctx);

    if (on) {
        // 月牙：比例取自设计稿（R = 0.302 球半径，咬口偏移 -0.118/-0.066）
        CGFloat R  = r * 0.302;
        CGFloat ri = r * 0.262;
        CGFloat dx = -r * 0.118, dy = -r * 0.066;
        CGMutablePathRef path = CGPathCreateMutable();
        CGPathAddEllipseInRect(path, NULL, CGRectMake(cx - R, cy - R, R * 2, R * 2));
        CGPathAddEllipseInRect(path, NULL,
            CGRectMake(cx + dx - ri, cy + dy - ri, ri * 2, ri * 2));
        CGContextSetFillColorWithColor(ctx,
            [UIColor colorWithWhite:1.0 alpha:0.98].CGColor);
        CGContextAddPath(ctx, path);
        CGContextEOFillPath(ctx);
        CGPathRelease(path);
    } else {
        // 太阳：实心圆 + 八道短光芒，比例同样按球半径换算
        CGFloat sr     = r * 0.160;
        CGFloat rayIn  = r * 0.196;
        CGFloat rayOut = r * 0.282;
        CGContextSaveGState(ctx);
        CGContextSetLineWidth(ctx, r * 0.041);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetStrokeColorWithColor(ctx,
            LKSColor(0xFFFAE1, 0.95).CGColor);
        for (int i = 0; i < 8; i++) {
            CGFloat a = i * M_PI / 4.0;
            CGContextMoveToPoint(ctx, cx + cos(a) * rayIn, cy + sin(a) * rayIn);
            CGContextAddLineToPoint(ctx, cx + cos(a) * rayOut, cy + sin(a) * rayOut);
        }
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);
        CGContextSetFillColorWithColor(ctx, LKSColor(0xFFFCEB, 0.99).CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(cx - sr, cy - sr, sr * 2, sr * 2));
    }
}

static void LKSDrawWhaleTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 打这个宏编译时把绘制体整段编掉：设置页二进制小一截，
    // 表里的函数指针依旧有效，行为与完整版完全一致。
    return;
#endif
    // 重新设计：深海光束 + 三层海浪，亮态像浮出水面。
    LKSVerticalGradient(ctx, rect, on ? 0x0B91AA : 0xDDEFF4,
                             on ? 0x063F5B : 0x9BCBD8);
    if (on) {
        UIBezierPath *ray = [UIBezierPath bezierPath];
        [ray moveToPoint:CGPointMake(20, 0)];
        [ray addLineToPoint:CGPointMake(36, 0)];
        [ray addLineToPoint:CGPointMake(8, 31)];
        [ray addLineToPoint:CGPointMake(-2, 31)];
        [ray closePath];
        CGContextSetFillColorWithColor(ctx, LKSColor(0xBDF7FF, 0.11).CGColor);
        CGContextAddPath(ctx, ray.CGPath); CGContextFillPath(ctx);
    }
    for (int row = 0; row < 3; row++) {
        CGFloat baseY = 18 + row * 6;
        CGContextSetStrokeColorWithColor(ctx,
            LKSColor(row == 0 ? 0xFFFFFF : 0x57C7D9, row == 0 ? 0.50 : 0.28).CGColor);
        CGContextSetLineWidth(ctx, row == 0 ? 1.1 : 0.7);
        CGContextMoveToPoint(ctx, -4, baseY);
        for (CGFloat x = -4; x <= CGRectGetWidth(rect) + 8; x += 6) {
            CGContextAddCurveToPoint(ctx, x + 1.5, baseY - 2.8,
                                     x + 4.5, baseY + 2.8, x + 6, baseY);
        }
        CGContextStrokePath(ctx);
    }
    CGFloat bubbles[][3] = {{9,8,1.0},{16,5,0.55},{44,9,0.7},{48,22,0.5}};
    for (NSUInteger i = 0; i < sizeof bubbles / sizeof bubbles[0]; i++) {
        LKSStrokeOval(ctx, CGRectMake(bubbles[i][0] - bubbles[i][2],
                                     bubbles[i][1] - bubbles[i][2],
                                     bubbles[i][2] * 2, bubbles[i][2] * 2),
                      0xFFFFFF, on ? 0.52 : 0.70, 0.6);
    }
    // 不叠 LKSTopSheen：鲸鱼轨道已经有渐变、光束、三层浪和气泡，
    // 再加一圈白高光反而在球左侧留一条明显的横线（旧弧两端就断在轨道中部）。
    // 需要厚度感时宁可少一层，也不要让高光变成一道划线。
}

#pragma mark - 各主题的滑块

/// 写轮眼滑块：灰色圆盘 + 更亮的内盘（镜片感）+ 三勾玉 + 中心白点。
/// 三勾玉直接烘焙进纹理，而不是交给独立的 CAShapeLayer —— 因为注入层
/// 只建 track / day / knob 三个子层，没有第四层可以放勾玉（这也是 2.0.0
/// 真机上只看得到「一只红眼、没有勾玉」的原因）。烘焙进纹理还有一个好处：
/// 滑块纹理是 24 单位被整张缩放到实际尺寸的，勾玉跟着一起缩放，比例永远对。
static void LKSDrawSharinganKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 打这个宏编译时把绘制体整段编掉：设置页二进制小一截，
    // 表里的函数指针依旧有效，行为与完整版完全一致。
    return;
#endif
    CGFloat radius = CGRectGetWidth(circle) / 2.0;
    // 24x24 设计坐标 → 实际圆半径的比例（circle 直径 22 时约 0.944）
    CGFloat u = radius / kSharinganDiscR;

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, CGRectGetMidX(circle), CGRectGetMidY(circle));
    CGContextScaleCTM(ctx, u, u);
    CGContextTranslateCTM(ctx, -12, -12);

    // 先裁圆再上色，否则渐变会铺到画布四角、把圆画成圆角方
    UIBezierPath *disc = [UIBezierPath bezierPathWithOvalInRect:
        CGRectMake(12 - kSharinganDiscR, 12 - kSharinganDiscR,
                   kSharinganDiscR * 2, kSharinganDiscR * 2)];
    [disc addClip];

    // 外圈：极轻的上下渐变（不用径向高光，勾玉旋转时高光会跟着晃，显脏）
    LKSVerticalGradient(ctx, CGRectMake(12 - kSharinganDiscR, 12 - kSharinganDiscR,
                                        kSharinganDiscR * 2, kSharinganDiscR * 2),
                        on ? 0xBFD0DC : 0xB2B2B2, on ? 0xB4C4D0 : 0xA8A8A8);
    // 内盘：更亮的一圈，最后 10% 才柔化边缘
    LKSLens(ctx, 12, 12, 8.60, on ? 0xD8E4EE : 0xC4C4C4, 0.86);

    // 三勾玉与中心白点由注入层的独立 CAShapeLayer 绘制并持续旋转。
    // 这里只保留灰蓝色底盘，避免静态纹理与旋转层重叠。

    CGContextRestoreGState(ctx);
}

static void LKSDrawCelestialKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 打这个宏编译时把绘制体整段编掉：设置页二进制小一截，
    // 表里的函数指针依旧有效，行为与完整版完全一致。
    return;
#endif
    // 先用球自身的颜色铺满（外扩 1pt，多出来的一圈被 clip 裁掉）：
    // 纹理画在白底上，clip 边缘的抗锯齿会混进白像素，球缘就会有一圈浅白。
    LKSOval(ctx, CGRectInset(circle, -1.0, -1.0),
            on ? 0xF2C64F : 0xE8EAD2, 1.0);

    if (on) {
        // 打开 = 太阳：金黄圆盘 + 橙色描边（素材图无光芒射线，是实心圆盘）。
        LKSVerticalGradient(ctx, circle, 0xFBE07C, 0xF2C64F);
        LKSStrokeOval(ctx, CGRectInset(circle, 1.1, 1.1), 0xE9A92E, 0.95, 1.8);
        // 高光用暖金而不是米白：0xFFF4C4 叠 42% 会在球心糊出一块发白的斑，
        // 看着像底色没盖住。改用 0xFFD86A 只提亮、不改色相。
        LKSGlow(ctx, CGRectGetMidX(circle), CGRectGetMidY(circle) - 1.2,
                8.0, 0xFFD86A, 0.30);
    } else {
        // 关闭 = 满月：米白盘 + 3 个淡黄环形山（素材图是满月，不是月牙）。
        LKSVerticalGradient(ctx, circle, 0xFDFDF4, 0xE8EAD2);
        LKSGlow(ctx, 9, 8, 11, 0xFFFFFF, 0.55);
        LKSDot(ctx,  8.4,  8.0, 1.6, 0xDCE0B4, 0.60);
        LKSDot(ctx, 15.2,  8.6, 1.9, 0xDCE0B4, 0.55);
        LKSDot(ctx, 12.4, 15.4, 1.5, 0xDCE0B4, 0.55);
        // 环形山内壁的一点亮边，让坑有凹陷感
        LKSDot(ctx,  8.9,  7.5, 0.65, 0xFFFFFF, 0.55);
        LKSDot(ctx, 15.8,  8.1, 0.75, 0xFFFFFF, 0.50);
    }
}

static void LKSDrawStripeKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 打这个宏编译时把绘制体整段编掉：设置页二进制小一截，
    // 表里的函数指针依旧有效，行为与完整版完全一致。
    return;
#endif
    // 2.8.0：参考图那颗球不是整颗白球，而是「一圈鼠尾草绿 + 一个白心」。
    // 外环用三段径向渐变做出弧面，白盘留 58%，51x31 下环厚约 2.6pt。
    CGFloat r  = CGRectGetWidth(circle) / 2.0;
    CGFloat cx = CGRectGetMidX(circle);
    CGFloat cy = CGRectGetMidY(circle);

    // 先用外环最外色铺满（外扩 1pt，多出来的一圈被 clip 裁掉）：
    // 纹理是画在白底上的，clip 边缘的抗锯齿会带半透明像素，不铺底就有一圈白丝。
    LKSOval(ctx, CGRectInset(circle, -1.0, -1.0),
            on ? 0xC2C9BE : 0xBAC1B6, 1.0);

    // 最远边缘在 1.428r，半径必须盖住它，否则右下会被最外色铺平。
    LKSRadial3(ctx, cx - r * 0.26, cy - r * 0.34, r * 1.45, 0.55,
               on ? 0xDAE0D6 : 0xD2D9CF,
               on ? 0xCED5CB : 0xC6CCC3,
               on ? 0xC2C9BE : 0xBAC1B6);

    CGFloat ir = r * 0.58;
    CGRect inner = CGRectMake(cx - ir, cy - ir, ir * 2, ir * 2);
    // 白盘直接落在灰绿环上，不再描白边：0.5pt 的白线在浅底上会显得
    // 像是白心外面又套了一圈，参考图里是干净的一颗白盘。
    LKSOval(ctx, inner, 0xFDFDFB, 1.0);
}

/// 半透简约滑块：温润白珠 + 三条短杠。
/// 短杠的方向跟着开关走 —— 关态三竖（|||）、开态三横（≡），
/// 对应视频里「滑动之间，唇齿轻启」那一下的转向。
static void LKSDrawGlassKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 打这个宏编译时把绘制体整段编掉：设置页二进制小一截，
    // 表里的函数指针依旧有效，行为与完整版完全一致。
    return;
#endif
    // 哑光白珠：上亮下暗，只有 6% 的明度差，避免出现塑料高光。
    LKSVerticalGradient(ctx, circle, 0xF8F6F6, 0xE9E6E6);

    CGFloat cx = CGRectGetMidX(circle), cy = CGRectGetMidY(circle);
    CGFloat len = 4.60, gap = 3.33;

    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, LKSColor(0xB27478, 0.94).CGColor);
    CGContextSetLineWidth(ctx, 0.78);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    for (int i = -1; i <= 1; i++) {
        // 横排时三条沿 y 排开，竖排时沿 x 排开。
        CGFloat ox = on ? 0 : i * gap;
        CGFloat oy = on ? i * gap : 0;
        CGFloat dx = on ? len / 2 : 0;
        CGFloat dy = on ? 0 : len / 2;
        CGContextMoveToPoint(ctx, cx + ox - dx, cy + oy - dy);
        CGContextAddLineToPoint(ctx, cx + ox + dx, cy + oy + dy);
    }
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

static void LKSDrawClearSkyKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 打这个宏编译时把绘制体整段编掉：设置页二进制小一截，
    // 表里的函数指针依旧有效，行为与完整版完全一致。
    return;
#endif
    if (!on) {
        // 关：纯白圆珠，只留 4% 的上亮下暗，别做出塑料感
        LKSVerticalGradient(ctx, circle, 0xFFFFFF, 0xF4F3F7);
        return;
    }
    // 开：把圆咬成弯月。外轮廓沿用滑块自身的圆，内圆更大、向左上偏移，
    // 用 clear 混合把咬口擦成透明 —— 纹理背景本来就透明，擦掉后运行时
    // 露出来的是底下的轨道，而不是某个写死的颜色，开合过渡时不会串色。
    CGFloat r  = CGRectGetWidth(circle) / 2.0;
    CGFloat cx = CGRectGetMidX(circle), cy = CGRectGetMidY(circle);
    // 内圆比例取自设计稿：r_in / R = 12.8 / 11.4，偏移 -6.2 / -2.6（同为 /11.4）
    CGFloat ri = r * 1.1228;
    CGFloat dx = -r * 0.5439, dy = -r * 0.2281;

    LKSVerticalGradient(ctx, circle, 0xFFFFFF, 0xF4F3F7);

    // 2.8.1：咬口改成「填轨道色 + 硬边」，不再用 clear 擦成透明。
    // clear 挖孔的抗锯齿会在边缘留下一圈半透明白，叠在靛蓝轨道上，
    // 球中间就显出一个淡紫色的圆圈。填成夜空同色后两侧颜色一致，
    // 再把这层 AA 关掉，过渡带压到 1 个纹理像素以内，圆圈基本看不见。
    // 用 Save/Restore GState 临时关抗锯齿：GState 本身就保存了 antialias 标志，
    // 恢复时自动还原。CoreGraphics 没有「读取抗锯齿标志」的 Get API
    // （只有 Set），旧的隐式声明写法在新 SDK 的 C99 模式下会直接编译报错。
    CGContextSaveGState(ctx);
    CGContextSetShouldAntialias(ctx, NO);
    CGContextSetFillColorWithColor(ctx, LKSColor(0x370FF8, 1.0).CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(cx + dx - ri, cy + dy - ri,
                                               ri * 2, ri * 2));
    CGContextRestoreGState(ctx);
}

static void LKSDrawWhaleKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 打这个宏编译时把绘制体整段编掉：设置页二进制小一截，
    // 表里的函数指针依旧有效，行为与完整版完全一致。
    return;
#endif
    LKSVerticalGradient(ctx, circle, on ? 0x27B7C9 : 0x74CBD8,
                             on ? 0x075E79 : 0x368FA7);
    // 身体
    UIBezierPath *body = [UIBezierPath bezierPath];
    [body moveToPoint:CGPointMake(3.8, 13.8)];
    [body addCurveToPoint:CGPointMake(15.4, 7.4)
            controlPoint1:CGPointMake(8.2, 8.7) controlPoint2:CGPointMake(12.0, 7.4)];
    [body addCurveToPoint:CGPointMake(19.6, 13.2)
            controlPoint1:CGPointMake(18.9, 8.7) controlPoint2:CGPointMake(19.4, 10.7)];
    [body addCurveToPoint:CGPointMake(13.8, 18.8)
            controlPoint1:CGPointMake(18.5, 15.9) controlPoint2:CGPointMake(16.3, 17.8)];
    [body addCurveToPoint:CGPointMake(3.8, 13.8)
            controlPoint1:CGPointMake(6.5, 18.9) controlPoint2:CGPointMake(4.4, 16.4)];
    [body closePath];
    CGContextSetFillColorWithColor(ctx, LKSColor(on ? 0x063C57 : 0x155E76, 1).CGColor);
    CGContextAddPath(ctx, body.CGPath); CGContextFillPath(ctx);
    // 腹部高光
    UIBezierPath *belly = [UIBezierPath bezierPath];
    [belly moveToPoint:CGPointMake(4.7, 14.5)];
    [belly addCurveToPoint:CGPointMake(16.5, 15.9)
            controlPoint1:CGPointMake(11.4, 19.0) controlPoint2:CGPointMake(14.6, 18.0)];
    [belly addCurveToPoint:CGPointMake(8.5, 18.9)
            controlPoint1:CGPointMake(12.4, 18.8) controlPoint2:CGPointMake(10.4, 19.1)];
    [belly closePath];
    CGContextSetFillColorWithColor(ctx, LKSColor(0xE2F8FB, 0.96).CGColor);
    CGContextAddPath(ctx, belly.CGPath); CGContextFillPath(ctx);
    // 尾鳍
    UIBezierPath *tail = [UIBezierPath bezierPath];
    [tail moveToPoint:CGPointMake(18.7, 12.1)];
    [tail addCurveToPoint:CGPointMake(21.0, 6.7)
            controlPoint1:CGPointMake(20.4, 10.1) controlPoint2:CGPointMake(20.8, 8.2)];
    [tail addCurveToPoint:CGPointMake(18.1, 10.3)
            controlPoint1:CGPointMake(18.9, 8.9) controlPoint2:CGPointMake(18.5, 9.6)];
    [tail addCurveToPoint:CGPointMake(21.1, 17.2)
            controlPoint1:CGPointMake(20.6, 15.3) controlPoint2:CGPointMake(21.0, 16.3)];
    [tail addCurveToPoint:CGPointMake(18.0, 14.0)
            controlPoint1:CGPointMake(18.8, 15.9) controlPoint2:CGPointMake(18.4, 15.0)];
    [tail closePath];
    CGContextSetFillColorWithColor(ctx, LKSColor(on ? 0x063C57 : 0x155E76, 1).CGColor);
    CGContextAddPath(ctx, tail.CGPath); CGContextFillPath(ctx);
    // 眼睛、笑纹和鳍
    LKSDot(ctx, 7.6, 11.9, 0.92, 0xFFFFFF, 1.0);
    LKSDot(ctx, 7.86, 11.9, 0.42, 0x102F43, 1.0);
    LKSOval(ctx, CGRectMake(12.7, 13.5, 4.0, 2.1), on ? 0x0A506A : 0x20738A, 0.85);
    CGContextSetStrokeColorWithColor(ctx, LKSColor(0xDDF7FA, 0.88).CGColor);
    CGContextSetLineWidth(ctx, 0.55); CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextAddArc(ctx, 8.1, 13.5, 1.7, 0.12 * M_PI, 0.70 * M_PI, 0);
    CGContextStrokePath(ctx);
    // 水花
    CGContextSetStrokeColorWithColor(ctx, LKSColor(0xEBFCFF, 0.95).CGColor);
    CGContextSetLineWidth(ctx, 0.8);
    CGContextMoveToPoint(ctx, 11.5, 7.5); CGContextAddLineToPoint(ctx, 11.2, 4.0);
    CGContextMoveToPoint(ctx, 11.5, 6.8);
    CGContextAddCurveToPoint(ctx, 12.6, 6.0, 13.1, 5.0, 13.8, 4.0);
    CGContextMoveToPoint(ctx, 11.4, 6.4);
    CGContextAddCurveToPoint(ctx, 10.2, 5.8, 9.6, 5.0, 9.1, 4.3);
    CGContextStrokePath(ctx);
}

#pragma mark - 星海鲸歌（第 8 主题）
//
//  设计稿是 51 x 31 的矢量图：开态一条绿色海面、一头浅绿小鲸、一颗白星；
//  关态月光白、右端一弯黄弧、一头粉色线稿鲸。
//  两种状态的鲸鱼共用同一条路径，只换填充 / 描边与缩放 —— 开合之间
//  鲸鱼不会「换一个物种」，只是从游在光里变成留在月光里。
//
//  鲸鱼、星芒、黄弧全部画在轨道纹理上；滑块纹理只画球。
//  这样滑块位移时装饰留在原地，鲸鱼不会被球拖着走。

#if !defined(LKS_REGISTRY_ONLY)

/// 四角星芒：腰线收到 0.13 / 0.30，缩到 3pt 也不会糊成一个圆点。
static void LKSSparkle(CGContextRef ctx, CGFloat cx, CGFloat cy,
                       CGFloat r, unsigned rgb, CGFloat alpha) {
    CGMutablePathRef p = CGPathCreateMutable();
    CGPathMoveToPoint(p, NULL, cx, cy - r);
    CGPathAddCurveToPoint(p, NULL, cx + r * 0.13, cy - r * 0.30,
                          cx + r * 0.30, cy - r * 0.13, cx + r, cy);
    CGPathAddCurveToPoint(p, NULL, cx + r * 0.30, cy + r * 0.13,
                          cx + r * 0.13, cy + r * 0.30, cx, cy + r);
    CGPathAddCurveToPoint(p, NULL, cx - r * 0.13, cy + r * 0.30,
                          cx - r * 0.30, cy + r * 0.13, cx - r, cy);
    CGPathAddCurveToPoint(p, NULL, cx - r * 0.30, cy - r * 0.13,
                          cx - r * 0.13, cy - r * 0.30, cx, cy - r);
    CGPathCloseSubpath(p);
    CGContextSetFillColorWithColor(ctx, LKSColor(rgb, alpha).CGColor);
    CGContextAddPath(ctx, p);
    CGContextFillPath(ctx);
    CGPathRelease(p);
}

/// 侧视鲸鱼：头朝左，尾鳍右上翘；原点在身体中心，包围盒约 21 x 11。
/// 路径与设计稿逐点一致 —— 背线塌不塌，全看这几段曲线的控制点。
static UIBezierPath *LKSWhaleSongPath(void) {
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(-10.2, 0.4)];
    [p addCurveToPoint:CGPointMake(-3.0, -5.4)
          controlPoint1:CGPointMake(-10.2, -3.2) controlPoint2:CGPointMake(-6.8, -5.4)];
    [p addCurveToPoint:CGPointMake(5.1, -1.1)
          controlPoint1:CGPointMake(1.0, -5.4)   controlPoint2:CGPointMake(4.0, -3.7)];
    [p addLineToPoint:CGPointMake(9.2, -4.1)];
    [p addCurveToPoint:CGPointMake(10.6, -3.2)
          controlPoint1:CGPointMake(10.1, -4.8)  controlPoint2:CGPointMake(11.0, -4.2)];
    [p addLineToPoint:CGPointMake(7.6, 0.2)];
    [p addLineToPoint:CGPointMake(10.6, 3.6)];
    [p addCurveToPoint:CGPointMake(9.2, 4.5)
          controlPoint1:CGPointMake(11.0, 4.6)   controlPoint2:CGPointMake(10.1, 5.2)];
    [p addLineToPoint:CGPointMake(5.1, 1.4)];
    [p addCurveToPoint:CGPointMake(-3.0, 5.4)
          controlPoint1:CGPointMake(4.0, 4.0)    controlPoint2:CGPointMake(1.0, 5.4)];
    [p addCurveToPoint:CGPointMake(-10.2, 0.4)
          controlPoint1:CGPointMake(-6.8, 5.4)   controlPoint2:CGPointMake(-10.2, 3.3)];
    [p closePath];
    return p;
}

#endif  // !LKS_REGISTRY_ONLY

static void LKSDrawWhaleSongTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    // 这一套的绘制体比较大，直接整段编掉；表里的函数指针仍然有效。
    return;
#else
    if (on) {
        // 海面：上沿被光照亮，腰部最饱和，底部收深
        LKSGradient3(ctx, rect, 0xBBC2B7, 0xB2B9AD, 0xA6ADA1);

        // 左内缘的一道白弧：设计稿里只贴左半边、不闭环，像水面反光
        UIBezierPath *sheen = [UIBezierPath bezierPath];
        [sheen moveToPoint:CGPointMake(12.6, 2.4)];
        [sheen addCurveToPoint:CGPointMake(2.1, 15.4)
               controlPoint1:CGPointMake(6.4, 3.6) controlPoint2:CGPointMake(2.2, 8.6)];
        [sheen addCurveToPoint:CGPointMake(5.8, 25.8)
               controlPoint1:CGPointMake(2.1, 19.6) controlPoint2:CGPointMake(3.4, 23.2)];
        CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1 alpha:0.55].CGColor);
        CGContextSetLineWidth(ctx, 2.2);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextAddPath(ctx, sheen.CGPath);
        CGContextStrokePath(ctx);

        // 四个小点：内侧一对深绿、外侧一对白，像溅起的水星
        LKSDot(ctx, 13.6, 3.7, 1.25, 0x818B7B, 1.0);
        LKSDot(ctx, 17.6, 3.7, 1.10, 0xFFFFFF, 0.95);
        LKSDot(ctx, 13.6, 27.3, 1.25, 0x818B7B, 1.0);
        LKSDot(ctx, 17.6, 27.3, 1.10, 0xFFFFFF, 0.95);

        // 鲸鱼：浅绿身体 + 深绿描边，眼睛是同色实心点
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, 10.4, 15.6);
        CGContextScaleCTM(ctx, 0.65, 0.65);
        UIBezierPath *whale = LKSWhaleSongPath();
        CGContextSetFillColorWithColor(ctx, LKSColor(0xE2E8DF, 1.0).CGColor);
        CGContextAddPath(ctx, whale.CGPath);
        CGContextFillPath(ctx);
        CGContextSetStrokeColorWithColor(ctx, LKSColor(0x737D6D, 1.0).CGColor);
        CGContextSetLineWidth(ctx, 1.5);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextAddPath(ctx, whale.CGPath);
        CGContextStrokePath(ctx);
        LKSDot(ctx, -7.2, -1.0, 0.62, 0x737D6D, 1.0);
        CGContextRestoreGState(ctx);

        // 白星：落在鲸背右上方，正好在滑块左缘外侧
        LKSSparkle(ctx, 20.8, 9.2, 3.2, 0xFFFFFF, 1.0);
    } else {
        // 月光白：只留 4% 的上下明度差，避免轨道发灰
        LKSGradient3(ctx, rect, 0xF9FAF9, 0xF4F5F4, 0xEFF0EF);

        // 右端黄弧：沿圆角内侧走半圈，两端各探出一小截直线
        UIBezierPath *arc = [UIBezierPath bezierPath];
        [arc moveToPoint:CGPointMake(27.6, 3.2)];
        [arc addLineToPoint:CGPointMake(35.0, 2.7)];
        [arc addArcWithCenter:CGPointMake(35.0, 15.5) radius:12.8
                    startAngle:-M_PI_2 endAngle:M_PI_2 clockwise:YES];
        [arc addLineToPoint:CGPointMake(27.6, 28.8)];
        CGContextSetStrokeColorWithColor(ctx, LKSColor(0xF4E199, 1.0).CGColor);
        CGContextSetLineWidth(ctx, 3.0);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextAddPath(ctx, arc.CGPath);
        CGContextStrokePath(ctx);

        // 黄弧两侧的点：靠内黄、靠外灰
        LKSDot(ctx, 26.2, 3.4, 1.10, 0xF4E199, 1.0);
        LKSDot(ctx, 29.8, 3.4, 0.95, 0xA2A2A2, 1.0);
        LKSDot(ctx, 26.2, 27.6, 1.10, 0xF4E199, 1.0);
        LKSDot(ctx, 29.8, 27.6, 0.95, 0xA2A2A2, 1.0);

        // 鲸鱼线稿：不填色，只留粉色轮廓；比开态略小，安静地停在月光里
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, 36.8, 15.6);
        CGContextScaleCTM(ctx, 0.62, 0.62);
        CGContextSetStrokeColorWithColor(ctx, LKSColor(0xF2C4CF, 1.0).CGColor);
        CGContextSetLineWidth(ctx, 1.9);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        UIBezierPath *outline = LKSWhaleSongPath();
        CGContextAddPath(ctx, outline.CGPath);
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);
    }
#endif  // LKS_REGISTRY_ONLY
}

static void LKSDrawWhaleSongKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表（数量 / 名称 / 配色 / 比例），从不渲染纹理。
    return;
#else
    CGFloat r  = CGRectGetWidth(circle) / 2.0;
    CGFloat cx = CGRectGetMidX(circle);
    CGFloat cy = CGRectGetMidY(circle);

    // 同清晰条纹：先铺外环最外色，压掉 clip 边缘那圈白丝
    LKSOval(ctx, CGRectInset(circle, -1.0, -1.0),
            on ? 0xB1B8AC : 0xDEDEDE, 1.0);

    if (on) {
        // 深绿玻璃球：光源在左上（设计稿 0.32 / 0.44），球缘收到 #B1B8AC。
        // 最远边缘 1.544r，半径给 1.56r 才盖得住，右下的暗部才是渐变出来的。
        LKSRadial3(ctx, cx - r * 0.32, cy - r * 0.44, r * 1.56, 0.48,
                   0xD9DFD5, 0xCAD0C6, 0xB1B8AC);
        // 左上那道 14% 白高光：压扁成 0.95 x 0.44 球半径的椭圆
        CGContextSaveGState(ctx);
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1 alpha:0.14].CGColor);
        CGContextFillEllipseInRect(ctx,
            CGRectMake(cx - r * 0.18 - r * 0.476, cy - r * 0.365 - r * 0.222,
                       r * 0.952, r * 0.444));
        CGContextRestoreGState(ctx);
    } else {
        // 银灰球：几乎不绿，靠 4% 的明度差做出磨砂感。
        // 2.8.1：半径 1.54r 时，光源偏移 (0.20, 0.48) 后球缘最远点是 1.52r，
        // 只剩 0.02r 余量，@3x 下不到 1 个像素 —— 右下边缘就漏出一圈白底，
        // 看起来像「球内右下贴了一道白月牙」。现在给到 1.62r，留 0.10r 余量；
        // mid 停点按半径等比换算（0.51 × 1.54 ÷ 1.62），亮部比例与原来一致。
        LKSRadial3(ctx, cx - r * 0.20, cy - r * 0.48, r * 1.62, 0.485,
                   0xFCFCFC, 0xEBEBEB, 0xDEDEDE);
    }
#endif  // LKS_REGISTRY_ONLY
}

#pragma mark - 晨昏云镜（关 = 亮蓝 Light + 太阳白云，开 = 深紫 Dark + 月牙云星）
//
//  参考动效：球比轨道高，外面套一层更亮的玻璃壳，壳里才是实心内芯；
//  关态亮蓝放太阳和云、文字 Light，开态深紫放月牙和云、文字 Dark。
//  文字永远贴在球的另一侧，所以开关翻转时字也跟着换边。

/// Light / Dark 文字：粗斜体，纯白，带一点点垂直偏移贴合视觉中线。
/// rtl 时整张轨道纹理被水平翻转（LKSMakeTrack 里做的），文字要再翻回来。
static void LKSCloudMirrorLabel(CGContextRef ctx, BOOL on) {
    NSString *text = on ? @"Dark" : @"Light";
    CGFloat cx = on ? 12.0 : 40.6;
    CGFloat size = 5.6;

    UIFont *base = [UIFont systemFontOfSize:size weight:UIFontWeightBold];
    UIFontDescriptorSymbolicTraits traits = (UIFontDescriptorSymbolicTraits)
        (UIFontDescriptorTraitBold | UIFontDescriptorTraitItalic);
    UIFontDescriptor *desc = [base.fontDescriptor fontDescriptorWithSymbolicTraits:traits];
    UIFont *font = desc ? [UIFont fontWithDescriptor:desc size:size] : base;

    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.97],
    };
    CGSize sz = [text sizeWithAttributes:attrs];

    CGAffineTransform t = CGContextGetCTM(ctx);
    BOOL mirrored = (t.a < 0);

    CGContextSaveGState(ctx);
    if (mirrored) {
        CGContextTranslateCTM(ctx, kLKSTrackSize.width, 0);
        CGContextScaleCTM(ctx, -1, 1);
    }
    UIGraphicsPushContext(ctx);
    [text drawAtPoint:CGPointMake(cx - sz.width / 2.0, 15.7 - sz.height / 2.0)
       withAttributes:attrs];
    UIGraphicsPopContext();
    CGContextRestoreGState(ctx);
}

static void LKSDrawCloudMirrorTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#else
    // 轨道色差做得很小：亮蓝是饱和的宝石蓝，深紫是接近黑的夜紫，
    // 两层都只做 6~8 级明度变化，保持「纯色胶囊」的干净感。
    if (on) {
        LKSVerticalGradient(ctx, rect, 0x2B1252, 0x170A2E);
    } else {
        LKSVerticalGradient(ctx, rect, 0x2166FF, 0x0D4EDE);
    }
    LKSCloudMirrorLabel(ctx, on);
#endif
}

/// 粉色月牙：两个圆做奇偶裁剪，然后只在这块形状里铺渐变。
static void LKSCloudMirrorCrescent(CGContextRef ctx, CGFloat cx, CGFloat cy,
                                   CGFloat R, CGFloat r, CGFloat dx, CGFloat dy) {
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathAddEllipseInRect(path, NULL, CGRectMake(cx - R, cy - R, R * 2, R * 2));
    CGPathAddEllipseInRect(path, NULL,
        CGRectMake(cx + dx - r, cy + dy - r, r * 2, r * 2));

    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path);
    CGContextEOClip(ctx);

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        NSArray *colors = @[(__bridge id)LKSColor(0xFF8FD0, 1).CGColor,
                            (__bridge id)LKSColor(0xB84BFF, 1).CGColor];
        CGFloat stops[] = { 0.0, 1.0 };
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
        if (g) {
            CGContextDrawLinearGradient(ctx, g,
                CGPointMake(cx - R, cy - R), CGPointMake(cx + R, cy + R),
                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }
    CGContextRestoreGState(ctx);
    CGPathRelease(path);
}

static void LKSDrawCloudMirrorKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#else
    CGFloat cx = CGRectGetMidX(circle);
    CGFloat cy = CGRectGetMidY(circle);
    CGFloat r  = CGRectGetWidth(circle) / 2.0;   // 11
    CGFloat ri = r * 0.945;                      // 内芯 10.4

    // 1) 玻璃壳：整圆铺一层亮色渐变，内芯盖上去后只剩外圈那一道
    if (on) {
        LKSVerticalGradient(ctx, circle, 0x6046A8, 0x2A1656);
    } else {
        LKSVerticalGradient(ctx, circle, 0x5E93F7, 0x2E62D8);
    }

    // 2) 实心内芯：光源在左上 (0.30, 0.34)，最远边缘 1.453ri，半径给 1.56ri
    CGContextSaveGState(ctx);
    UIBezierPath *core = [UIBezierPath bezierPathWithOvalInRect:
        CGRectMake(cx - ri, cy - ri, ri * 2, ri * 2)];
    [core addClip];
    if (on) {
        LKSRadial3(ctx, cx - ri * 0.30, cy - ri * 0.34, ri * 1.56, 0.52,
                   0x523098, 0x351D66, 0x1B0D36);
    } else {
        LKSRadial3(ctx, cx - ri * 0.30, cy - ri * 0.34, ri * 1.56, 0.52,
                   0x4197FF, 0x1B66F8, 0x0A44CC);
    }
    CGContextRestoreGState(ctx);

    if (on) {
        // 3) 夜：粉紫月牙 + 紫蓝云 + 两颗小星
        CGFloat mR = ri * 0.38, mr = ri * 0.315;
        LKSCloudMirrorCrescent(ctx, cx + ri * 0.12, cy - ri * 0.32,
                               mR, mr, ri * 0.23, -ri * 0.09);

        LKSGlow(ctx, cx + ri * 0.34, cy - ri * 0.52, ri * 0.30, 0xFFE08A, 0.75);
        LKSGlow(ctx, cx - ri * 0.62, cy - ri * 0.12, ri * 0.22, 0xC79BFF, 0.65);

        // 云：先深后浅，浅色偏左上，自然露出下缘的暗边
        LKSClearSkyCloud(ctx, cx - ri * 0.04, cy + ri * 0.40, ri * 0.94, ri * 0.56, 0x5A42B2);
        LKSClearSkyCloud(ctx, cx - ri * 0.10, cy + ri * 0.32, ri * 0.86, ri * 0.50, 0x7E63D4);
        // 云顶那道冷白反光
        CGContextSaveGState(ctx);
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1 alpha:0.26].CGColor);
        CGContextFillEllipseInRect(ctx,
            CGRectMake(cx - ri * 0.50, cy - ri * 0.12, ri * 0.74, ri * 0.30));
        CGContextRestoreGState(ctx);
    } else {
        // 3) 昼：暖黄太阳 + 两层白云（云压住太阳下半）
        LKSGlow(ctx, cx + ri * 0.26, cy - ri * 0.44, ri * 0.74, 0xFFC64A, 0.60);

        CGFloat sunR = ri * 0.30;
        CGFloat sx = cx + ri * 0.26, sy = cy - ri * 0.44;
        CGContextSaveGState(ctx);
        UIBezierPath *sun = [UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(sx - sunR, sy - sunR, sunR * 2, sunR * 2)];
        [sun addClip];
        LKSRadial3(ctx, sx - sunR * 0.34, sy - sunR * 0.40, sunR * 1.62, 0.55,
                   0xFFF3B4, 0xFFC22E, 0xFF9300);
        CGContextRestoreGState(ctx);

        LKSClearSkyCloud(ctx, cx - ri * 0.02, cy + ri * 0.30, ri * 1.02, ri * 0.60, 0xA8C6F2);
        LKSClearSkyCloud(ctx, cx - ri * 0.08, cy + ri * 0.21, ri * 0.94, ri * 0.54, 0xE6F2FF);
        CGContextSaveGState(ctx);
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1 alpha:0.42].CGColor);
        CGContextFillEllipseInRect(ctx,
            CGRectMake(cx - ri * 0.52, cy + ri * 0.06, ri * 0.74, ri * 0.30));
        CGContextRestoreGState(ctx);
    }

    // 4) 玻璃壳高光：左上一条圆头弧，长度约 140°
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx,
        [UIColor colorWithWhite:1 alpha:on ? 0.40 : 0.55].CGColor);
    CGContextSetLineWidth(ctx, 0.85);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextAddArc(ctx, cx, cy, r - 0.85, -M_PI * 0.855, -M_PI * 0.175, 0);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
#endif
}

#pragma mark - 霓虹呼吸（关 = 琥珀光球，开 = 青绿光球，无文字）
//
//  参考视频：纯黑胶囊上浮着一颗被高斯模糊过的光球，球心极亮、边缘完全散开，
//  轨道只剩一圈被球光染亮的细边。本主题不画 ON/OFF 文字，只有光球。
//  视频里开态球在左；iOS 的开关方向相反（开态球在右），
//  这里整组左右镜像，动效方向才与系统一致。

/// 液态玻璃壳的渐变端点抽成一处：注入层的 backing 垫同一条渐变，
/// 轨道纹理本身半透明、只画玻璃高光与球色光晕，底色全部交给 backing 透上来。
/// 深浅两套：深色是深灰蓝玻璃，浅色是冷白玻璃。
static void LKSNeonTrackColors(BOOL on, uint32_t *top, uint32_t *bottom) {
    BOOL light = gLKSNeonLight;
    if (top) {
        if (light)      *top = 0xF2F4F6;   // 浅色玻璃顶
        else if (on)    *top = 0x2E4239;   // 深色开态顶（墨绿玻璃）
        else            *top = 0x363B43;   // 深色关态顶（深灰蓝玻璃）
    }
    if (bottom) {
        if (light)      *bottom = 0xC9CFD6; // 浅色玻璃底
        else if (on)    *bottom = 0x0A130E; // 深色开态底
        else            *bottom = 0x0E0F12; // 深色关态底
    }
}


/// 沿胶囊内缘的玻璃壁折射亮线。球那一端被强光照亮，向另一端衰减。
/// 浅色透明壳用冷灰描边（白边在白底上看不见），深色用暖/冷彩边。
static void LKSDrawNeonRim(CGContextRef ctx, CGRect rect, BOOL on) {
    CGRect rim = CGRectInset(rect, 0.4, 0.4);
    CGFloat radius = CGRectGetHeight(rim) / 2.0;
    if (radius <= 0) return;

    UIBezierPath *capsule = [UIBezierPath bezierPathWithRoundedRect:rim cornerRadius:radius];
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, capsule.CGPath);
    CGContextSetLineWidth(ctx, 1.3);
    CGContextReplacePathWithStrokedPath(ctx);
    CGContextClip(ctx);

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        unsigned rgb;
        CGFloat lo, hi;
        if (gLKSNeonLight) {
            rgb = 0x8A94A0; lo = 0.18; hi = 0.62;   // 浅色：冷灰玻璃壁
        } else {
            rgb = on ? 0xDFFFE9 : 0xFFD8BC; lo = 0.06; hi = 0.42;
        }
        NSArray *colors = @[ (__bridge id)LKSColor(rgb, lo).CGColor,
                             (__bridge id)LKSColor(rgb, hi).CGColor ];
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, NULL);
        if (g) {
            // 从球那一端向另一端衰减：开态球在右、关态球在左。
            CGPoint start = CGPointMake(on ? CGRectGetMaxX(rect) : CGRectGetMinX(rect), 0);
            CGPoint end   = CGPointMake(on ? CGRectGetMinX(rect) : CGRectGetMaxX(rect), 0);
            CGContextDrawLinearGradient(ctx, g, start, end,
                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }
    CGContextRestoreGState(ctx);
}

/// 轨道纹理：不画不透明底色（底色由 backing 的液态玻璃渐变透上来），
/// 只叠三样让玻璃"活"起来的东西——球色在液体里扩散的光晕、
/// 顶部一道横向柔光、内缘的玻璃壁折射线。深浅配色分别走各自端点。
static void LKSDrawNeonTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置页只读注册表，从不渲染纹理；整段绘制体编掉，PREFS 二进制更小。
    return;
#else
    // 1) 球色光在液态玻璃里扩散：球周围不再是死黑，而是被自己的色光晕染。
    //    浅色玻璃上光晕收敛一些，否则会把白壳整片染成色块。
    CGFloat ballX = on ? (kLKSTrackSize.width - kLKSTrackSize.height / 2.0)
                       : (kLKSTrackSize.height / 2.0);
    LKSGlow(ctx, ballX, kLKSTrackSize.height / 2.0, 26.0,
            on ? 0x2BF87C : 0xFFA40F, gLKSNeonLight ? 0.26 : 0.38);

    // 2) 玻璃表面顶部的一道柔光带（沿胶囊上半部，两端自然收掉）。
    CGContextSaveGState(ctx);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        CGFloat topA = gLKSNeonLight ? 0.42 : 0.16;
        NSArray *colors = @[ (__bridge id)LKSColor(0xFFFFFF, topA).CGColor,
                             (__bridge id)LKSColor(0xFFFFFF, 0.0).CGColor ];
        CGFloat stops[] = { 0.0, 0.62 };
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
        if (g) {
            CGContextDrawLinearGradient(ctx, g,
                CGPointMake(CGRectGetMidX(rect), CGRectGetMinY(rect)),
                CGPointMake(CGRectGetMidX(rect), CGRectGetMaxY(rect)),
                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }
    CGContextRestoreGState(ctx);

    // 3) 玻璃壁折射亮线。
    LKSDrawNeonRim(ctx, rect, on);
#endif
}

#if !defined(LKS_REGISTRY_ONLY)
/// 玻璃球的折射环：一个椭圆环，alpha 沿垂直方向从 aTop 衰减到 aBottom。
/// 在透明层里先用径向渐变画出环的剖面，再以 DestinationIn 乘上垂直渐变，
/// 于是环的两端自然消失，不会在水平中线留下切边。
static void LKSNeonRing(CGContextRef ctx, CGFloat cx, CGFloat cy,
                        CGFloat rx, CGFloat ry,
                        CGFloat inner, CGFloat outer,
                        uint32_t rgb, CGFloat aTop, CGFloat aBottom) {
    CGFloat mid = (inner + outer) * 0.5;
    CGContextBeginTransparencyLayer(ctx, NULL);

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, cx, cy);
    CGContextScaleCTM(ctx, 1.0, ry / rx);
    CGContextAddEllipseInRect(ctx, CGRectMake(-rx * outer, -rx * outer,
                                              rx * outer * 2, rx * outer * 2));
    CGContextClip(ctx);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        NSArray *colors = @[ (__bridge id)LKSColor(rgb, 0).CGColor,
                             (__bridge id)LKSColor(rgb, 1).CGColor,
                             (__bridge id)LKSColor(rgb, 0).CGColor ];
        CGFloat stops[] = { inner, mid, outer };
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
        if (g) {
            CGContextDrawRadialGradient(ctx, g, CGPointZero, 0, CGPointZero, rx, 0);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }
    CGContextRestoreGState(ctx);

    CGContextSetBlendMode(ctx, kCGBlendModeDestinationIn);
    space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        NSArray *colors = @[ (__bridge id)LKSColor(0xFFFFFF, aTop).CGColor,
                             (__bridge id)LKSColor(0xFFFFFF, aBottom).CGColor ];
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, NULL);
        if (g) {
            CGContextDrawLinearGradient(ctx, g,
                CGPointMake(cx, cy - ry * outer), CGPointMake(cx, cy + ry * outer),
                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }
    CGContextEndTransparencyLayer(ctx);
}
#endif

/// 液态玻璃球：半透明的有色球体 + 上白下暗的体积 + 球缘折射环 + 顶部月牙反光。
/// 和「霓虹发光球」的区别在于球体不是实心亮块，而是能透出底色的玻璃，
/// 亮的地方集中在球缘和上缘的一道弧上，像液体表面被光划了一下。
static void LKSDrawNeonKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#else
    CGFloat cx = CGRectGetMidX(circle);
    CGFloat cy = CGRectGetMidY(circle);
    CGFloat rx = 10.0;      // 24 纹理坐标系
    CGFloat ry = 9.7;
    CGFloat reach = 1.05;

    unsigned mid  = on ? 0x2BF87C : 0xFFA40F;   // 球体主色
    unsigned edge = on ? 0x10C74E : 0xF27900;   // 球缘更深的厚度色

    // 1) 球体：颜色与 alpha 写在同一条径向渐变里
    //    0.78 的不透明度让黑底透出一点，球才有玻璃的通透感
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, cx, cy);
    CGContextScaleCTM(ctx, 1.0, ry / rx);

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        NSArray *colors = @[ (__bridge id)LKSColor(mid, 0.78).CGColor,
                             (__bridge id)LKSColor(mid, 0.78).CGColor,
                             (__bridge id)LKSColor(edge, 0.74).CGColor,
                             (__bridge id)LKSColor(edge, 0.70).CGColor,
                             (__bridge id)LKSColor(edge, 0.05).CGColor,
                             (__bridge id)LKSColor(edge, 0.0).CGColor ];
        CGFloat stops[] = { 0.0, 0.25, 0.62, 0.88, 0.955, 1.0 };
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
        if (g) {
            CGContextDrawRadialGradient(ctx, g, CGPointZero, 0,
                CGPointZero, rx * reach,
                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }
    CGContextRestoreGState(ctx);

    // 2) 体积：上半被天光打亮、下半压一层淡影。SourceAtop 只改颜色，
    //    球外的透明像素不会被染黑。
    UIBezierPath *oval = [UIBezierPath bezierPathWithOvalInRect:
        CGRectMake(cx - rx * reach, cy - ry * reach,
                   rx * reach * 2, ry * reach * 2)];
    CGContextSaveGState(ctx);
    [oval addClip];
    CGContextSetBlendMode(ctx, kCGBlendModeSourceAtop);
    space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        NSArray *colors = @[ (__bridge id)LKSColor(0xFFFFFF, 0.18).CGColor,
                             (__bridge id)LKSColor(0xFFFFFF, 0.0).CGColor,
                             (__bridge id)LKSColor(0x000000, 0.08).CGColor ];
        CGFloat stops[] = { 0.0, 0.52, 1.0 };
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
        if (g) {
            CGContextDrawLinearGradient(ctx, g,
                CGPointMake(cx, cy - ry * reach), CGPointMake(cx, cy + ry * reach),
                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }
    CGContextRestoreGState(ctx);

    // 3) 球缘折射环：一圈淡白，顶部略强
    LKSNeonRing(ctx, cx, cy, rx, ry, 0.895, 0.968, 0xFFFFFF, 0.34, 0.14);
    // 4) 上缘月牙：贴着球缘内侧的一道窄弧，只在上半，两端自然收掉
    LKSNeonRing(ctx, cx, cy, rx, ry, 0.815, 0.872, 0xFFFFFF, 0.46, 0.0);
#endif
}

#pragma mark - 流光琥珀（关 = 月夜紫玻璃 + 月牙，开 = 琥珀流光 + 人像）
//
//  参考视频里的 Work / Sleep 两态合并成一个开关：
//    · 关态是月夜紫玻璃，球在左、月牙 + SLEEP；
//    · 开态是琥珀色流光，球在右、人像 + WORK。
//  玻璃壳、球缘折射环、上缘月牙反光沿用霓虹呼吸那条液态玻璃语言，
//  深浅两套端点由 gLKSNeonLight 决定：浅色是冷白玻璃 + 深色字，
//  深色是深彩玻璃 + 白字。

/// 玻璃壳渐变端点：注入层的 backing 垫同一条渐变，圆角外才不会露出
/// 系统轨道的蓝/绿。深色是月夜紫 / 琥珀棕，浅色是冷白 / 暖米白。
static void LKSAmberTrackColors(BOOL on, uint32_t *top, uint32_t *bottom) {
    BOOL light = gLKSNeonLight;
    if (top) {
        if (light)      *top = on ? 0xFBF0DC : 0xEDEFF7;
        else            *top = on ? 0x4A3316 : 0x2B2A45;
    }
    if (bottom) {
        if (light)      *bottom = on ? 0xE3BE84 : 0xC7C9DC;
        else            *bottom = on ? 0x1E1408 : 0x100F1C;
    }
}

/// 沿胶囊内缘的玻璃壁折射亮线。球那一端更亮，向另一端衰减。
/// 浅色玻璃用冷灰描边（白边在白壳上看不见），深色用月紫 / 暖金彩边。
static void LKSAmberRim(CGContextRef ctx, CGRect rect, BOOL on) {
    CGRect rim = CGRectInset(rect, 0.4, 0.4);
    CGFloat radius = CGRectGetHeight(rim) / 2.0;
    if (radius <= 0) return;

    UIBezierPath *capsule = [UIBezierPath bezierPathWithRoundedRect:rim cornerRadius:radius];
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, capsule.CGPath);
    CGContextSetLineWidth(ctx, 1.3);
    CGContextReplacePathWithStrokedPath(ctx);
    CGContextClip(ctx);

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        unsigned rgb;
        CGFloat lo, hi;
        if (gLKSNeonLight) {
            rgb = 0x8A94A0; lo = 0.16; hi = 0.55;
        } else {
            rgb = on ? 0xFFD79A : 0xB9A8FF; lo = 0.05; hi = 0.40;
        }
        NSArray *colors = @[ (__bridge id)LKSColor(rgb, lo).CGColor,
                             (__bridge id)LKSColor(rgb, hi).CGColor ];
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, NULL);
        if (g) {
            CGPoint start = CGPointMake(on ? CGRectGetMaxX(rect) : CGRectGetMinX(rect), 0);
            CGPoint end   = CGPointMake(on ? CGRectGetMinX(rect) : CGRectGetMaxX(rect), 0);
            CGContextDrawLinearGradient(ctx, g, start, end,
                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }
    CGContextRestoreGState(ctx);
}

/// WORK / SLEEP 小字：粗斜体，5.6pt。深色玻璃上是白字，
/// 浅色玻璃上换成同色系的深字（白字在白壳上等于没写）。
/// rtl 时整张轨道纹理被水平翻转，文字要翻回来才不镜像。
static void LKSAmberLabel(CGContextRef ctx, BOOL on) {
    NSString *text = on ? @"WORK" : @"SLEEP";
    CGFloat cx = on ? 11.2 : 39.8;
    CGFloat size = 5.6;

    UIFont *base = [UIFont systemFontOfSize:size weight:UIFontWeightBold];
    UIFontDescriptorSymbolicTraits traits = (UIFontDescriptorSymbolicTraits)
        (UIFontDescriptorTraitBold | UIFontDescriptorTraitItalic);
    UIFontDescriptor *desc = [base.fontDescriptor fontDescriptorWithSymbolicTraits:traits];
    UIFont *font = desc ? [UIFont fontWithDescriptor:desc size:size] : base;

    UIColor *ink;
    if (gLKSNeonLight) {
        ink = on ? LKSColor(0x6A4A16, 0.95) : LKSColor(0x3C3352, 0.95);
    } else {
        ink = [UIColor colorWithWhite:1.0 alpha:0.96];
    }

    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: ink,
    };
    CGSize sz = [text sizeWithAttributes:attrs];

    CGAffineTransform t = CGContextGetCTM(ctx);
    BOOL mirrored = (t.a < 0);

    CGContextSaveGState(ctx);
    if (mirrored) {
        CGContextTranslateCTM(ctx, kLKSTrackSize.width, 0);
        CGContextScaleCTM(ctx, -1, 1);
    }
    UIGraphicsPushContext(ctx);
    [text drawAtPoint:CGPointMake(cx - sz.width / 2.0, 15.6 - sz.height / 2.0)
       withAttributes:attrs];
    UIGraphicsPopContext();
    CGContextRestoreGState(ctx);
}

static void LKSDrawAmberTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#else
    // 1) 球色在液体里扩散：关态一圈月光紫，开态一圈暖琥珀。
    CGFloat ballX = on ? (kLKSTrackSize.width - kLKSTrackSize.height / 2.0)
                       : (kLKSTrackSize.height / 2.0);
    CGFloat glowA = gLKSNeonLight ? (on ? 0.24 : 0.14) : (on ? 0.42 : 0.28);
    LKSGlow(ctx, ballX, kLKSTrackSize.height / 2.0, 25.0,
            on ? 0xFFAE2E : 0x8F7BFF, glowA);

    // 2) 顶部柔光带：玻璃表面被天光压亮的一条。
    CGContextSaveGState(ctx);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        CGFloat topA = gLKSNeonLight ? 0.46 : 0.14;
        NSArray *colors = @[ (__bridge id)LKSColor(0xFFFFFF, topA).CGColor,
                             (__bridge id)LKSColor(0xFFFFFF, 0.0).CGColor ];
        CGFloat stops[] = { 0.0, 0.62 };
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
        if (g) {
            CGContextDrawLinearGradient(ctx, g,
                CGPointMake(CGRectGetMidX(rect), CGRectGetMinY(rect)),
                CGPointMake(CGRectGetMidX(rect), CGRectGetMaxY(rect)),
                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }
    CGContextRestoreGState(ctx);

    // 3) 球对侧的一道液面折射：横向椭圆高光，让玻璃"流动"起来。
    CGContextSaveGState(ctx);
    UIBezierPath *sheen = [UIBezierPath bezierPathWithRoundedRect:
        CGRectMake(on ? 6.0 : 24.0, 4.2, 18.0, 8.4) cornerRadius:4.2];
    [sheen addClip];
    space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        CGFloat a = gLKSNeonLight ? 0.34 : 0.10;
        NSArray *colors = @[ (__bridge id)LKSColor(0xFFFFFF, 0.0).CGColor,
                             (__bridge id)LKSColor(0xFFFFFF, a).CGColor,
                             (__bridge id)LKSColor(0xFFFFFF, 0.0).CGColor ];
        CGFloat stops[] = { 0.0, 0.5, 1.0 };
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
        if (g) {
            CGContextDrawLinearGradient(ctx, g,
                CGPointMake(on ? 6.0 : 42.0, 0), CGPointMake(on ? 24.0 : 24.0, 0),
                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }
    CGContextRestoreGState(ctx);

    // 4) 玻璃壁折射亮线
    LKSAmberRim(ctx, rect, on);

    // 5) WORK / SLEEP
    LKSAmberLabel(ctx, on);
#endif
}

#if !defined(LKS_REGISTRY_ONLY)
/// 白色月牙：两个圆做奇偶裁剪，只在月牙形状里填白。
static void LKSAmberCrescent(CGContextRef ctx, CGFloat cx, CGFloat cy,
                             CGFloat R, CGFloat r, CGFloat dx, CGFloat dy) {
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathAddEllipseInRect(path, NULL, CGRectMake(cx - R, cy - R, R * 2, R * 2));
    CGPathAddEllipseInRect(path, NULL,
        CGRectMake(cx + dx - r, cy + dy - r, r * 2, r * 2));

    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path);
    CGContextEOClip(ctx);
    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.96].CGColor);
    CGContextFillRect(ctx, CGRectMake(cx - R, cy - R, R * 2, R * 2));
    CGContextRestoreGState(ctx);
    CGPathRelease(path);
}

/// 人像剪影：一个头 + 一个圆肩。尺寸按球半径缩放，坐标是 24 纹理系。
static void LKSAmberPerson(CGContextRef ctx, CGFloat cx, CGFloat cy, CGFloat r) {
    CGFloat headR = r * 0.28;
    CGFloat headY = cy - r * 0.24;
    CGFloat shoulderW = r * 0.52;
    CGFloat shoulderY = cy + r * 0.14;

    CGContextSaveGState(ctx);
    CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.96].CGColor);

    // 头
    CGContextFillEllipseInRect(ctx, CGRectMake(cx - headR, headY - headR,
                                              headR * 2, headR * 2));
    // 肩：只取一个椭圆的上半，肩线自然是平滑的弧，不是方块。
    CGFloat shoulderH = r * 0.58;
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, CGRectMake(cx - shoulderW, shoulderY,
                                        shoulderW * 2, shoulderH));
    UIBezierPath *body = [UIBezierPath bezierPathWithOvalInRect:
        CGRectMake(cx - shoulderW, shoulderY, shoulderW * 2, shoulderH * 1.75)];
    CGContextAddPath(ctx, body.CGPath);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);
    CGContextRestoreGState(ctx);
}
#endif

/// 液态玻璃球：半透明彩色球 + 上白下暗体积 + 球缘折射环 + 上缘月牙，
/// 球心放月牙（关）或人像（开）。
static void LKSDrawAmberKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#else
    CGFloat cx = CGRectGetMidX(circle);
    CGFloat cy = CGRectGetMidY(circle);
    CGFloat rx = 10.0;
    CGFloat ry = 9.7;
    CGFloat reach = 1.05;

    unsigned mid  = on ? 0xFFC44E : 0x8468FF;
    unsigned edge = on ? 0xE8890C : 0x4F35C8;

    // 1) 球体
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, cx, cy);
    CGContextScaleCTM(ctx, 1.0, ry / rx);

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        NSArray *colors = @[ (__bridge id)LKSColor(mid, 0.84).CGColor,
                             (__bridge id)LKSColor(mid, 0.84).CGColor,
                             (__bridge id)LKSColor(edge, 0.80).CGColor,
                             (__bridge id)LKSColor(edge, 0.74).CGColor,
                             (__bridge id)LKSColor(edge, 0.05).CGColor,
                             (__bridge id)LKSColor(edge, 0.0).CGColor ];
        CGFloat stops[] = { 0.0, 0.25, 0.62, 0.88, 0.955, 1.0 };
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
        if (g) {
            CGContextDrawRadialGradient(ctx, g, CGPointZero, 0,
                CGPointZero, rx * reach,
                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }
    CGContextRestoreGState(ctx);

    // 2) 体积：上亮下暗，SourceAtop 只改球内颜色
    UIBezierPath *oval = [UIBezierPath bezierPathWithOvalInRect:
        CGRectMake(cx - rx * reach, cy - ry * reach,
                   rx * reach * 2, ry * reach * 2)];
    CGContextSaveGState(ctx);
    [oval addClip];
    CGContextSetBlendMode(ctx, kCGBlendModeSourceAtop);
    space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        NSArray *colors = @[ (__bridge id)LKSColor(0xFFFFFF, 0.20).CGColor,
                             (__bridge id)LKSColor(0xFFFFFF, 0.0).CGColor,
                             (__bridge id)LKSColor(0x000000, 0.10).CGColor ];
        CGFloat stops[] = { 0.0, 0.52, 1.0 };
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
        if (g) {
            CGContextDrawLinearGradient(ctx, g,
                CGPointMake(cx, cy - ry * reach), CGPointMake(cx, cy + ry * reach),
                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }
    CGContextRestoreGState(ctx);

    // 3) 球缘折射环 + 上缘月牙反光
    LKSNeonRing(ctx, cx, cy, rx, ry, 0.895, 0.968, 0xFFFFFF, 0.36, 0.14);
    LKSNeonRing(ctx, cx, cy, rx, ry, 0.815, 0.872, 0xFFFFFF, 0.48, 0.0);

    // 4) 图标
    if (on) {
        LKSAmberPerson(ctx, cx, cy, rx);
    } else {
        LKSAmberCrescent(ctx, cx + 0.5, cy - 0.6, 3.5, 2.9, 1.5, -0.35);
    }
#endif
}

#pragma mark - 碗中星野（关 = 灰碗里的深蓝圆顶，开 = 星夜里的圆脸小兽）
//
//  按实机录屏 1:1 重建。设计稿画布 122 x 80，轨道 103 x 63（圆角取半高），
//  滑块白盘 43.8，灰碗 44 x 15.9，深蓝圆顶 41，耳朵伸到 ±25.2。
//  这里把 (10,10)-(113,73) 这块轨道区域映射进 51 x 31 的纹理，
//  函数内部全部用设计坐标书写，跟录屏逐项对得上。
//
//  开合语义照录屏：关态小兽缩进碗里，只露深蓝圆顶和两点腮红；
//  开态整只探出来（耳朵、绿脸、眼睛、嘴），轨道底色从灰翻成浅蓝，
//  零散白点换成星芒。

/// 设计坐标 → 纹理坐标。轨道左上角对齐 rect 原点。
static void LKSPikaSpace(CGContextRef ctx, CGRect rect) {
    CGFloat kx = CGRectGetWidth(rect) / 103.0;
    CGFloat ky = CGRectGetHeight(rect) / 63.0;
    CGContextTranslateCTM(ctx, CGRectGetMinX(rect), CGRectGetMinY(rect));
    CGContextScaleCTM(ctx, kx, ky);
    CGContextTranslateCTM(ctx, -10.0, -10.0);
}

/// 三段竖直渐变。录屏里每一条 createLinearGradient 都是三停，
/// 中间那一停的位置由 loc1 给出。
static void LKSPikaVertical3(CGContextRef ctx, CGFloat top, CGFloat bottom,
                             uint32_t c0, uint32_t c1, uint32_t c2, CGFloat loc1) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (!space) return;
    NSArray *colors = @[ (__bridge id)LKSColor(c0, 1).CGColor,
                         (__bridge id)LKSColor(c1, 1).CGColor,
                         (__bridge id)LKSColor(c2, 1).CGColor ];
    CGFloat locs[3] = { 0.0, loc1, 1.0 };
    CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, locs);
    if (g) {
        CGContextDrawLinearGradient(ctx, g, CGPointMake(0, top), CGPointMake(0, bottom),
            kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
        CGGradientRelease(g);
    }
    CGColorSpaceRelease(space);
}

/// 三段径向渐变，用来做圆顶的体积感。
static void LKSPikaRadial3(CGContextRef ctx, CGPoint c, CGFloat r0, CGFloat r1,
                           uint32_t c0, uint32_t c1, uint32_t c2, CGFloat loc1) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (!space) return;
    NSArray *colors = @[ (__bridge id)LKSColor(c0, 1).CGColor,
                         (__bridge id)LKSColor(c1, 1).CGColor,
                         (__bridge id)LKSColor(c2, 1).CGColor ];
    CGFloat locs[3] = { 0.0, loc1, 1.0 };
    CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, locs);
    if (g) {
        CGContextDrawRadialGradient(ctx, g, c, r0, c, r1,
            kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
        CGGradientRelease(g);
    }
    CGColorSpaceRelease(space);
}

static void LKSPikaFillEllipse(CGContextRef ctx, CGFloat x, CGFloat y,
                               CGFloat rx, CGFloat ry, unsigned rgb, CGFloat alpha) {
    CGContextBeginPath(ctx);
    CGContextAddEllipseInRect(ctx, CGRectMake(x - rx, y - ry, rx * 2, ry * 2));
    CGContextSetFillColorWithColor(ctx, LKSColor(rgb, alpha).CGColor);
    CGContextFillPath(ctx);
}

/// 四角星芒：四条二次曲线，腰部收进 0.16 r，尖角才够利。
static UIBezierPath *LKSPikaSparkle(CGFloat cx, CGFloat cy, CGFloat r, CGFloat k) {
    CGFloat q = r * k;
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(cx, cy - r)];
    [p addQuadCurveToPoint:CGPointMake(cx + r, cy) controlPoint:CGPointMake(cx + q, cy - q)];
    [p addQuadCurveToPoint:CGPointMake(cx, cy + r) controlPoint:CGPointMake(cx + q, cy + q)];
    [p addQuadCurveToPoint:CGPointMake(cx - r, cy) controlPoint:CGPointMake(cx - q, cy + q)];
    [p addQuadCurveToPoint:CGPointMake(cx, cy - r) controlPoint:CGPointMake(cx - q, cy - q)];
    [p closePath];
    return p;
}

typedef struct { CGFloat x, y, r; } LKSPikaStar;

/// 开态星芒落在球让出来的左半边；关态白点落在右半边。
static const LKSPikaStar kLKSPikaStarsOn[] = {
    { 41.0, 26.5, 6.6 }, { 30.5, 50.0, 7.2 }, { 22.5, 34.5, 3.6 }, { 52.5, 19.5, 2.4 },
    { 27.0, 17.5, 1.9 }, { 24.0, 44.0, 1.6 }, { 46.5, 45.5, 2.2 }, { 38.5, 58.5, 1.5 },
};
static const LKSPikaStar kLKSPikaDotsOff[] = {
    { 66.0, 26.5, 1.60 }, { 85.0, 27.5, 2.20 }, { 63.0, 37.0, 1.50 }, { 93.0, 40.0, 2.50 },
    { 61.0, 50.5, 1.90 }, { 73.0, 51.5, 1.45 }, { 84.0, 44.0, 1.75 },
};

/// 轨道主色：关是中性灰，开是雾蓝。衬底层要同一组端点。
static void LKSPikaTrackColors(BOOL on, uint32_t *top, uint32_t *mid, uint32_t *bottom) {
    if (on) {
        if (top)    *top    = 0xD9E8F1;
        if (mid)    *mid    = 0xC7D9E4;
        if (bottom) *bottom = 0xBCD0DD;
    } else {
        if (top)    *top    = 0xD9D6D9;
        if (mid)    *mid    = 0xCFCCCF;
        if (bottom) *bottom = 0xC6C3C6;
    }
}

static UIBezierPath *LKSPikaPill(CGFloat cx, CGFloat cy, CGFloat w, CGFloat h) {
    return [UIBezierPath bezierPathWithRoundedRect:
        CGRectMake(cx - w / 2.0, cy - h / 2.0, w, h) cornerRadius:h / 2.0];
}

static void LKSDrawPikaTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#else
    CGContextSaveGState(ctx);
    LKSPikaSpace(ctx, rect);

    const CGFloat cx = 61.5, cy = 41.5, w = 103.0, h = 63.0;

    // 1) 轨道本体：三段竖直渐变（顶亮、腰正、底暗）
    uint32_t c0 = 0, c1 = 0, c2 = 0;
    LKSPikaTrackColors(on, &c0, &c1, &c2);

    UIBezierPath *pill = LKSPikaPill(cx, cy, w, h);
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, pill.CGPath);
    CGContextClip(ctx);
    LKSPikaVertical3(ctx, cy - h / 2.0, cy + h / 2.0, c0, c1, c2, 0.45);
    CGContextRestoreGState(ctx);

    // 2) 开态才有的蓝边圈。录屏里这道线一半在轨道外，纹理的胶囊裁切会把
    //    外侧那半切掉，所以整体内缩 1.5，视觉宽度才和录屏一致。
    if (on) {
        UIBezierPath *rim = LKSPikaPill(cx, cy, w - 3.0, h - 3.0);
        CGContextAddPath(ctx, rim.CGPath);
        CGContextSetStrokeColorWithColor(ctx, LKSColor(0x86ABC4, 0.50).CGColor);
        CGContextSetLineWidth(ctx, 3.0);
        CGContextStrokePath(ctx);

        UIBezierPath *seam = LKSPikaPill(cx, cy, w - 3.4, h - 3.4);
        CGContextAddPath(ctx, seam.CGPath);
        CGContextSetStrokeColorWithColor(ctx, LKSColor(0xFFFFFF, 0.32).CGColor);
        CGContextSetLineWidth(ctx, 1.25);
        CGContextStrokePath(ctx);
    }

    // 3) 内缘高光：一圈很淡的白线，给轨道一点厚度
    UIBezierPath *hi = LKSPikaPill(cx, cy, w - 2.6, h - 2.6);
    CGContextAddPath(ctx, hi.CGPath);
    CGContextSetStrokeColorWithColor(ctx,
        LKSColor(0xFFFFFF, on ? 0.50 : 0.30).CGColor);
    CGContextSetLineWidth(ctx, 0.85);
    CGContextStrokePath(ctx);

    // 4) 星子：开态是带光晕的四角星，关态是散落的白点
    if (on) {
        size_t n = sizeof(kLKSPikaStarsOn) / sizeof(kLKSPikaStarsOn[0]);
        for (size_t i = 0; i < n; i++) {
            LKSPikaStar s = kLKSPikaStarsOn[i];
            CGContextSaveGState(ctx);
            CGContextSetShadowWithColor(ctx, CGSizeZero, 7.0,
                                        LKSColor(0xFFFFFF, 0.85).CGColor);
            CGContextSetFillColorWithColor(ctx, LKSColor(0xFFFFFF, 1.0).CGColor);
            CGContextAddPath(ctx, LKSPikaSparkle(s.x, s.y, s.r, 0.16).CGPath);
            CGContextFillPath(ctx);
            CGContextRestoreGState(ctx);
        }
    } else {
        size_t n = sizeof(kLKSPikaDotsOff) / sizeof(kLKSPikaDotsOff[0]);
        for (size_t i = 0; i < n; i++) {
            LKSPikaStar s = kLKSPikaDotsOff[i];
            CGContextSaveGState(ctx);
            CGContextSetShadowWithColor(ctx, CGSizeZero, 4.5,
                                        LKSColor(0xFFFFFF, 0.80).CGColor);
            LKSPikaFillEllipse(ctx, s.x, s.y, s.r, s.r, 0xFFFFFF, 1.0);
            CGContextRestoreGState(ctx);
        }
    }

    CGContextRestoreGState(ctx);
#endif
}

/// 耳朵：一片带渐变的小三角，基部压在圆顶两侧。
static void LKSPikaEar(CGContextRef ctx, CGFloat side) {
    CGContextSaveGState(ctx);
    CGContextScaleCTM(ctx, side, 1.0);

    UIBezierPath *ear = [UIBezierPath bezierPath];
    [ear moveToPoint:CGPointMake(9.8, -5.2)];
    [ear addQuadCurveToPoint:CGPointMake(25.2, -4.4) controlPoint:CGPointMake(17.4, -9.2)];
    [ear addQuadCurveToPoint:CGPointMake(10.1, 2.6) controlPoint:CGPointMake(18.8, 1.2)];
    [ear addQuadCurveToPoint:CGPointMake(9.8, -5.2) controlPoint:CGPointMake(10.9, -1.2)];
    [ear closePath];

    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, ear.CGPath);
    CGContextClip(ctx);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        NSArray *colors = @[ (__bridge id)LKSColor(0xE2BAB3, 1).CGColor,
                             (__bridge id)LKSColor(0xD2A39D, 1).CGColor,
                             (__bridge id)LKSColor(0xC08F89, 1).CGColor ];
        CGFloat locs[3] = { 0.0, 0.55, 1.0 };
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, locs);
        if (g) {
            CGContextDrawLinearGradient(ctx, g, CGPointMake(11, -6), CGPointMake(27, -1),
                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }
    CGContextRestoreGState(ctx);
    CGContextRestoreGState(ctx);
}

/// 脸：中分尖顶的圆脸，尖角正好把圆顶切成两片「头发」。
static UIBezierPath *LKSPikaFacePath(void) {
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(-13.6, 7.0)];
    [p addCurveToPoint:CGPointMake(-7.1, -13.2)
          controlPoint1:CGPointMake(-15.2, -1.2)
          controlPoint2:CGPointMake(-13.2, -9.8)];
    [p addLineToPoint:CGPointMake(0, -16.4)];
    [p addLineToPoint:CGPointMake(6.9, -13.2)];
    [p addCurveToPoint:CGPointMake(13.6, 7.0)
          controlPoint1:CGPointMake(13.2, -9.8)
          controlPoint2:CGPointMake(15.2, -1.2)];
    [p closePath];
    return p;
}

/// 灰碗：碗口是一道浅弧，碗身收成一个圆肚子，底部三点是做旧的凹痕。
static void LKSPikaBowl(CGContextRef ctx) {
    const CGFloat R = 22.0, rimY = 6.0, bot = 21.9;

    UIBezierPath *bowl = [UIBezierPath bezierPath];
    [bowl moveToPoint:CGPointMake(-R, rimY - 0.9)];
    [bowl addQuadCurveToPoint:CGPointMake(R, rimY - 0.9)
         controlPoint:CGPointMake(0, rimY + 1.4)];
    [bowl addCurveToPoint:CGPointMake(0, bot)
         controlPoint1:CGPointMake(R, bot - 8.0)
         controlPoint2:CGPointMake(R * 0.58, bot)];
    [bowl addCurveToPoint:CGPointMake(-R, rimY - 0.9)
         controlPoint1:CGPointMake(-R * 0.58, bot)
         controlPoint2:CGPointMake(-R, bot - 8.0)];
    [bowl closePath];

    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, bowl.CGPath);
    CGContextClip(ctx);
    LKSPikaVertical3(ctx, rimY - 2.4, bot, 0xAEABAF, 0xA6A3A7, 0x99969A, 0.45);
    CGContextRestoreGState(ctx);

    // 碗口亮边
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, -R, rimY - 0.9);
    CGContextAddQuadCurveToPoint(ctx, 0, rimY + 1.4, R, rimY - 0.9);
    CGContextSetStrokeColorWithColor(ctx, LKSColor(0xCFC9CA, 0.62).CGColor);
    CGContextSetLineWidth(ctx, 1.5);
    CGContextStrokePath(ctx);

    // 底部三点
    LKSPikaFillEllipse(ctx, -4.3, rimY + 11.6, 1.05, 1.05, 0x87828A, 0.92);
    LKSPikaFillEllipse(ctx,  0.0, rimY + 12.3, 1.05, 1.05, 0x87828A, 0.92);
    LKSPikaFillEllipse(ctx,  4.3, rimY + 11.6, 1.05, 1.05, 0x87828A, 0.92);
}

static void LKSDrawPikaKnob(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#else
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, CGRectGetMidX(rect), CGRectGetMidY(rect));
    // 白盘 43.8 设计单位映射到 20.6pt；耳朵最远点 24.7 设计单位 × 0.47 = 11.6pt，
    // 正好落在纹理半径 12 以内，耳尖不会被切平（本主题开了 knobOverflow）。
    CGContextScaleCTM(ctx, 0.47, 0.47);

    const CGFloat d = on ? 0.0 : 1.0;   // 1 = 整只缩进碗里

    // 1) 白盘：开态 21.9、关态 18.2（关态收进圆顶后面，不露白圈）
    CGFloat plateR = on ? 21.9 : 18.2;
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 0.8), 3.0,
                                LKSColor(0x5F6E82, 0.16).CGColor);
    CGContextSetFillColorWithColor(ctx, LKSColor(0xFCFCFD, 1.0).CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(-plateR, -plateR, plateR * 2, plateR * 2));
    CGContextRestoreGState(ctx);

    // 2) 深蓝圆顶
    CGFloat headDy = 1.2 * (1.0 - d);
    CGFloat hairR  = 20.5 + 0.1 * d;
    CGFloat hairY  = headDy - 0.4 + 0.4 * d;

    CGContextSaveGState(ctx);
    CGContextAddEllipseInRect(ctx, CGRectMake(-hairR, hairY - hairR, hairR * 2, hairR * 2));
    CGContextClip(ctx);
    LKSPikaRadial3(ctx,
        CGPointMake(-hairR * 0.34, hairY - hairR * 0.44), 0, hairR * 1.10,
        0x5A5776, 0x4E4B67, 0x413E59, 0.62);
    CGContextRestoreGState(ctx);

    if (on) {
        // 3) 耳朵（压在圆顶两侧，基部可见）
        LKSPikaEar(ctx, -1.0);
        LKSPikaEar(ctx, 1.0);

        // 4) 脸
        CGContextSaveGState(ctx);
        UIBezierPath *face = LKSPikaFacePath();
        CGContextAddPath(ctx, face.CGPath);
        CGContextClip(ctx);
        LKSPikaVertical3(ctx, -17.4, 6.0, 0xBACAB1, 0xAFC0A7, 0xA2B49A, 0.55);
        CGContextRestoreGState(ctx);

        // 5) 五官：眼睛（带高光）、粉下唇、深上唇、鼻子
        LKSPikaFillEllipse(ctx, -6.2, -4.6, 2.55, 2.55, 0x3A3A36, 1.0);
        LKSPikaFillEllipse(ctx,  6.2, -4.6, 2.55, 2.55, 0x3A3A36, 1.0);
        LKSPikaFillEllipse(ctx, -6.75, -5.2, 0.95, 0.95, 0xF4F4EF, 1.0);
        LKSPikaFillEllipse(ctx,  5.65, -5.2, 0.95, 0.95, 0xF4F4EF, 1.0);

        LKSPikaFillEllipse(ctx, 0, 2.10, 10.3, 1.80, 0xC78F8C, 1.0);
        LKSPikaFillEllipse(ctx, 0, 0.10,  9.9, 1.60, 0x8A7361, 1.0);

        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, -0.9, -2.6);
        CGContextAddLineToPoint(ctx, 0.9, -2.6);
        CGContextAddLineToPoint(ctx, 0.5, -1.3);
        CGContextAddLineToPoint(ctx, -0.5, -1.3);
        CGContextClosePath(ctx);
        CGContextSetFillColorWithColor(ctx, LKSColor(0x8A7361, 1.0).CGColor);
        CGContextFillPath(ctx);
    } else {
        // 6) 关态：缩头之后只剩两点腮红露在碗口
        for (int s = -1; s <= 1; s += 2) {
            CGFloat x = 7.9 * s, y = 4.0, rx = 4.1, ry = 2.1;
            CGContextSaveGState(ctx);
            CGContextAddEllipseInRect(ctx,
                CGRectMake(x - rx, y - ry, rx * 2, ry * 2));
            CGContextClip(ctx);
            CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
            if (space) {
                NSArray *colors = @[ (__bridge id)LKSColor(0xE2A8A1, 0.95).CGColor,
                                     (__bridge id)LKSColor(0xC68A85, 0.50).CGColor ];
                CGGradientRef g = CGGradientCreateWithColors(space,
                    (__bridge CFArrayRef)colors, NULL);
                if (g) {
                    CGContextDrawRadialGradient(ctx, g,
                        CGPointMake(x - rx * 0.2, y - ry * 0.25), 0.3,
                        CGPointMake(x, y), rx * 1.05,
                        kCGGradientDrawsBeforeStartLocation |
                        kCGGradientDrawsAfterEndLocation);
                    CGGradientRelease(g);
                }
                CGColorSpaceRelease(space);
            }
            CGContextRestoreGState(ctx);
        }
    }

    // 7) 灰碗永远压在最上层，把半张脸切在碗里
    LKSPikaBowl(ctx);

    CGContextRestoreGState(ctx);
#endif
}

#pragma mark - 纹理生成

/// 统一的离屏绘制入口。UIGraphicsImageRenderer 线程安全，
/// 可以在后台队列里画，主线程因此不用承担首帧的绘制开销。
static UIImage *LKSRenderImage(CGSize size, BOOL opaque, CGFloat scale,
                               void (^draw)(CGContextRef ctx)) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = opaque;
    format.scale = scale;

    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        if (draw) draw(context.CGContext);
    }];
}

#pragma mark - 晴雨凝珠（液态玻璃 + 天气图标，51 x 31 坐标）
//
//  参考稿是一颗会发光的玻璃胶囊：球那一端被照亮，另一端压到近黑；
//  左边一句 Rainy / Sunny，右边一颗玻璃珠，珠里分别装着雨云和太阳。
//  真正做成开关时两态必须能看出「切换」，所以球随状态换边：
//    关（Rainy）球在左、字在右，整条冷蓝；
//    开（Sunny）球在右、字在左，整条暖橙。
//  换边的那一刻由注入层的 Q 弹动效负责（LKSPlayWeatherBounce）。

/// 一套状态色。deep 是两端压暗的底色，mid 是腰线，hot 是球端的高光，
/// rim 是玻璃壁的彩边，glow 是球漏出来的光。
typedef struct {
    uint32_t deep, mid, hot, rim, glow;
} LKSWeatherTone;

static LKSWeatherTone LKSWeatherToneFor(BOOL on) {
    LKSWeatherTone t;
    if (on) {
        t.deep = 0x160A02; t.mid = 0x743006; t.hot = 0xF98A2B;
        t.rim  = 0xFFC178; t.glow = 0xFF9A3C;
    } else {
        t.deep = 0x04121C; t.mid = 0x0B3450; t.hot = 0x1877A8;
        t.rim  = 0x63C8F5; t.glow = 0x2FA8E0;
    }
    return t;
}

/// 沿内缘的玻璃壁彩边。球那一端最亮，向另一端衰减到几乎看不见。
static void LKSWeatherRim(CGContextRef ctx, CGRect rect, BOOL on) {
    CGRect rim = CGRectInset(rect, 0.45, 0.45);
    CGFloat radius = CGRectGetHeight(rim) / 2.0;
    if (radius <= 0) return;

    LKSWeatherTone tone = LKSWeatherToneFor(on);
    UIBezierPath *capsule =
        [UIBezierPath bezierPathWithRoundedRect:rim cornerRadius:radius];

    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, capsule.CGPath);
    CGContextSetLineWidth(ctx, 0.9);
    CGContextReplacePathWithStrokedPath(ctx);
    CGContextClip(ctx);

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        NSArray *colors = @[ (__bridge id)LKSColor(tone.rim, 0.08).CGColor,
                             (__bridge id)LKSColor(tone.rim, 0.58).CGColor,
                             (__bridge id)LKSColor(tone.rim, 0.10).CGColor ];
        // 最亮放在「远端」：球那一端被球自己挡住了光，再亮就会和球沿
        // 叠成两道同心的圆环，看着像球外面又套了一个圈。
        CGFloat locs[3] = { 0.0, on ? 0.18 : 0.82, 1.0 };
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, locs);
        if (g) {
            CGContextDrawLinearGradient(ctx, g,
                CGPointMake(CGRectGetMinX(rect), 0), CGPointMake(CGRectGetMaxX(rect), 0), 0);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }
    CGContextRestoreGState(ctx);
}

/// Rainy / Sunny。字号只有 6.2pt —— 字要挤在「球挪走之后空出来的那一半」，
/// 球径 33.5 时剩下 18.7pt 的净宽，再大一点就会顶到球沿。
/// rtl 时整张轨道纹理被水平翻转，文字要翻回来才不镜像。
static void LKSWeatherLabel(CGContextRef ctx, BOOL on) {
    // 球在左（关）时字在右、球在右（开）时字在左：字永远待在空的那一半。
    // 两态各占一头，所以这行不是「原地换字」，而是两侧交叉 —— 球的左右
    // 换位和字的换边必须同时发生，否则中间的球会一路压着字滑过去。
    NSString *text = on ? @"Sunny" : @"Rainy";
    CGFloat cx = on ? 10.2 : 40.8;

    UIFont *font = [UIFont systemFontOfSize:6.2 weight:UIFontWeightSemibold];
    NSShadow *shadow = [[NSShadow alloc] init];
    shadow.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.16];
    shadow.shadowBlurRadius = 0.6;
    shadow.shadowOffset = CGSizeMake(0, 0.3);

    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.97],
        NSKernAttributeName: @(-0.15),
        NSShadowAttributeName: shadow,
    };
    CGSize sz = [text sizeWithAttributes:attrs];

    CGAffineTransform t = CGContextGetCTM(ctx);
    BOOL mirrored = (t.a < 0);

    CGContextSaveGState(ctx);
    if (mirrored) {
        CGContextTranslateCTM(ctx, kLKSTrackSize.width, 0);
        CGContextScaleCTM(ctx, -1, 1);
    }
    UIGraphicsPushContext(ctx);
    [text drawAtPoint:CGPointMake(cx - sz.width / 2.0,
                                  kLKSTrackSize.height / 2.0 - sz.height / 2.0 - 0.3)
       withAttributes:attrs];
    UIGraphicsPopContext();
    CGContextRestoreGState(ctx);
}

static void LKSDrawWeatherTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#else
    const CGFloat w = kLKSTrackSize.width;
    const CGFloat h = kLKSTrackSize.height;
    LKSWeatherTone tone = LKSWeatherToneFor(on);
    CGFloat ballX = on ? (w - h / 2.0) : (h / 2.0);

    UIBezierPath *pill =
        [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, w, h)
                                   cornerRadius:h / 2.0];

    // 1) 主体：三段竖直渐变。上下压到近黑，中间那条是玻璃的腰线。
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, pill.CGPath);
    CGContextClip(ctx);
    LKSPikaVertical3(ctx, 0, h, tone.deep, tone.mid, tone.deep, 0.46);

    // 2) 球端的光：玻璃被里面的图标点亮，越靠近球越亮。
    LKSGlow(ctx, ballX, h / 2.0, h * 0.55, tone.glow, 0.32);
    LKSGlow(ctx, ballX, h / 2.0, h * 0.26, tone.hot, 0.28);

    CGContextRestoreGState(ctx);

    // 4) 文案。球在左时字在右，反之亦然 —— 两态各占一半。
    LKSWeatherLabel(ctx, on);

    // 5) 玻璃壁彩边
    LKSWeatherRim(ctx, CGRectMake(0, 0, w, h), on);
#endif
}

#pragma mark - 晴雨凝珠的球

/// 一团云：三颗圆 + 一条圆角底托。都给同一个颜色，靠重叠自然连成一片。
static void LKSWeatherCloud(CGContextRef ctx, CGFloat cx, CGFloat cy, CGFloat w,
                            unsigned rgb, CGFloat alpha) {
    CGFloat h = w * 0.60;
    CGFloat r1 = h * 0.40, r2 = h * 0.56, r3 = h * 0.36;
    // 先铺一层浅灰蓝的底：白圆叠白圆只会是一个白团，没有厚度。
    CGContextSetFillColorWithColor(ctx, LKSColor(0x93AEC2, 0.50).CGColor);
    CGContextFillEllipseInRect(ctx,
        CGRectMake(cx - w * 0.42, cy + h * 0.04, w * 0.84, h * 0.52));

    // 第一遍：整体偏灰蓝，作为云的背光面
    CGContextSetFillColorWithColor(ctx, LKSColor(0xD3E2EC, alpha).CGColor);
    CGContextFillEllipseInRect(ctx,
        CGRectMake(cx - w * 0.28 - r1, cy + h * 0.10 - r1, r1 * 2, r1 * 2));
    CGContextFillEllipseInRect(ctx,
        CGRectMake(cx - r2, cy - h * 0.10 - r2, r2 * 2, r2 * 2));
    CGContextFillEllipseInRect(ctx,
        CGRectMake(cx + w * 0.26 - r3, cy + h * 0.12 - r3, r3 * 2, r3 * 2));
    UIBezierPath *base0 = [UIBezierPath bezierPathWithRoundedRect:
        CGRectMake(cx - w * 0.42, cy - h * 0.06, w * 0.84, h * 0.56)
        cornerRadius:h * 0.28];
    CGContextAddPath(ctx, base0.CGPath);
    CGContextFillPath(ctx);

    // 第二遍：同样的形状整体上移 0.6、缩 4%，只留下一条灰边当体积
    CGFloat k = 0.96, ny = -0.6;
    CGContextSetFillColorWithColor(ctx, LKSColor(rgb, alpha).CGColor);
    CGContextFillEllipseInRect(ctx,
        CGRectMake(cx - w * 0.28 - r1 * k, cy + h * 0.10 - r1 * k + ny, r1 * 2 * k, r1 * 2 * k));
    CGContextFillEllipseInRect(ctx,
        CGRectMake(cx - r2 * k, cy - h * 0.10 - r2 * k + ny, r2 * 2 * k, r2 * 2 * k));
    CGContextFillEllipseInRect(ctx,
        CGRectMake(cx + w * 0.26 - r3 * k, cy + h * 0.12 - r3 * k + ny, r3 * 2 * k, r3 * 2 * k));
    UIBezierPath *base = [UIBezierPath bezierPathWithRoundedRect:
        CGRectMake(cx - w * 0.42 * k, cy - h * 0.06 + ny, w * 0.84 * k, h * 0.55 * k)
        cornerRadius:h * 0.27 * k];
    CGContextAddPath(ctx, base.CGPath);
    CGContextFillPath(ctx);
}

/// 一道折线闪电。宽度由 s 控制，s=1 时高约 3.6pt。
static void LKSWeatherBolt(CGContextRef ctx, CGFloat cx, CGFloat cy, CGFloat s) {
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(cx + 0.9 * s, cy - 1.6 * s)];
    [p addLineToPoint:CGPointMake(cx - 0.6 * s, cy + 0.4 * s)];
    [p addLineToPoint:CGPointMake(cx + 0.2 * s, cy + 0.45 * s)];
    [p addLineToPoint:CGPointMake(cx - 0.5 * s, cy + 2.2 * s)];
    [p addLineToPoint:CGPointMake(cx + 1.5 * s, cy - 0.2 * s)];
    [p addLineToPoint:CGPointMake(cx + 0.5 * s, cy - 0.25 * s)];
    [p closePath];
    CGContextSetFillColorWithColor(ctx, LKSColor(0xFFD645, 1.0).CGColor);
    CGContextAddPath(ctx, p.CGPath);
    CGContextFillPath(ctx);
}

/// 八道光芒 + 一个圆。光芒用圆头短线，比画三角形干净。
///
/// 底纹这八道只画到 22%：真机上注入层会在同一位置再叠一层会转的光芒
/// （lks.weatherSun），两层都画满就会变成「一层亮光底下压着一层死光」，
/// 转起来像重影。这里只留一圈很淡的底光，转动的那层负责全部亮度；
/// 设置页的静态预览没有动态层，靠这 22% 也不至于让太阳变成光秃秃一个球。
static void LKSWeatherSun(CGContextRef ctx, CGFloat cx, CGFloat cy, CGFloat r) {
    CGContextSetStrokeColorWithColor(ctx, LKSColor(0xFFC93C, 0.22).CGColor);
    CGContextSetLineWidth(ctx, 0.95);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    for (int i = 0; i < 8; i++) {
        CGFloat a = i * (CGFloat)M_PI / 4.0;
        // 光芒要够长才「看得见在转」：从 r+0.8 拉到 r+2.4 是 1.6 个设计点，
        // 0.9pt 的短棍在 33pt 的球里只剩一个点，转起来像在抖。
        CGContextMoveToPoint(ctx, cx + cos(a) * (r + 0.8), cy + sin(a) * (r + 0.8));
        CGContextAddLineToPoint(ctx, cx + cos(a) * (r + 2.4), cy + sin(a) * (r + 2.4));
    }
    CGContextStrokePath(ctx);

    CGContextSetFillColorWithColor(ctx, LKSColor(0xFFCE3A, 1.0).CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(cx - r, cy - r, r * 2, r * 2));
    // 日面是纯色的一块：3.6.1 之前左上打过一团 0.85 的浅黄高光，
    // 在深色球里被衬成一个「脏点」，看着像太阳破了个洞。
}

static void LKSDrawWeatherKnob(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#else
    CGFloat cx = CGRectGetMidX(rect);
    CGFloat cy = CGRectGetMidY(rect);
    CGFloat r  = CGRectGetWidth(rect) / 2.0;
    LKSWeatherTone tone = LKSWeatherToneFor(on);
    CGRect ball = CGRectMake(cx - r, cy - r, r * 2, r * 2);

    // 1) 球体：中心透、边缘沉，玻璃的厚度就是这一层渐变。
    CGContextSaveGState(ctx);
    CGContextAddEllipseInRect(ctx, ball);
    CGContextClip(ctx);

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        // 边缘不能压暗：球是透的，压暗就会在亮轨道上箍出一圈黑环。
        // 越靠边越偏热色，球才像「被轨道的光从下面照亮」。
        // 中间偏暗、边缘偏亮：球的中心透出底下的深色，边缘被轨道的光照亮。
        // 反过来（中间亮、边缘黑）会在亮轨道上箍出一圈黑环，前几版栽过。
        NSArray *colors = @[ (__bridge id)LKSColor(tone.deep, 0.12).CGColor,
                             (__bridge id)LKSColor(tone.deep, 0.06).CGColor,
                             (__bridge id)LKSColor(tone.hot, 0.24).CGColor ];
        CGFloat locs[3] = { 0.0, 0.55, 1.0 };
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, locs);
        if (g) {
            CGContextDrawRadialGradient(ctx, g,
                CGPointMake(cx - r * 0.22, cy - r * 0.30), 0,
                CGPointMake(cx, cy), r * 1.04, 0);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }

    // 2) 图标
    if (on) {
        LKSWeatherSun(ctx, cx - 2.4, cy - 2.0, 3.2);
        LKSWeatherCloud(ctx, cx + 2.3, cy + 1.6, 6.2, 0xFFFFFF, 0.98);
    } else {
        LKSWeatherCloud(ctx, cx + 0.2, cy - 1.4, 9.6, 0xFFFFFF, 0.98);
        LKSWeatherBolt(ctx, cx - 1.5, cy + 2.1, 1.4);
        // 雨丝不再画进纹理：真机上的四道雨滴由注入层循环下落
        // （lks.weatherRainA/B），纹理里再钉两条不动的水线，会像「有两滴
        // 雨卡在半空」。静态预览里云底下这一点湿光就够交代雨天了。
        CGContextSetStrokeColorWithColor(ctx, LKSColor(0x8FD4FF, 0.20).CGColor);
        CGContextSetLineWidth(ctx, 0.7);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextMoveToPoint(ctx, cx - 3.4, cy + 2.9);
        CGContextAddLineToPoint(ctx, cx + 3.6, cy + 2.9);
        CGContextStrokePath(ctx);
    }
    CGContextRestoreGState(ctx);

    // 球沿不再描边。3.6.0 之前在贴边画了「整圈浅白 + 顶部亮弧」两条，
    // 两条几乎平行贴在一起，远看是球上一道刷白的圈；球体渐变本身
    // 已经把边缘照亮了，这两条只剩干扰。
#endif
}

#pragma mark - 写轮眼 · 半透（参考稿逆向重建）
//
//  参考稿是 53.4 x 33.4 的 SVG（原点 -1.2,-1.2），胶囊本体 48.96 x 29.76。
//  这里换到 51 x 31 的纹理坐标：x' = (x - 1.02) * 1.0417，
//                                y' = (y - 0.62) * 1.0417。
//  换算是线性的，所有参考稿坐标都按下式落到本主题的常量里，不再二次调参。
//
//  3.7.1 重做了一套「小尺寸可辨」的参数 —— 3.7.0 在真机上是一团粉：
//  白环 2.5pt 内缩、花盘 34% 白线稿、勾玉细、中心白点又大，51pt 下所有
//  细节糊在一起。这一版把每一笔的「面积」做大，同时保住参考稿的形状：
//    · 白环加粗到 3.1pt 并外推到半径 13.3，与滑块之间留 0.7pt 缝，
//      不再和球糊成一个白 U 形；
//    · 花盘从「16 点细线」改成「白圆盘 + 6 个内凹口 + 花心镂空」的
//      整块实心（0.94 白），凹口用朝内的半圆做奇偶填充，形状是齿轮不是多边形；
//    · 月牙缩小到 2.9pt 挪进花心镂空里独立成形，不然它和外圈那条边糊在一起；
//    · 轨道压深到 0xD24E66，白元素才有对比；勾玉头 2.55、尾巴扫 1.55rad，
//      中心那颗 2.45 的白点直接删掉 —— 它才是「三只虫绕白球」的元凶。
static CGFloat const kGlassArcCX    = 35.50;
static CGFloat const kGlassArcCY    = 15.50;
static CGFloat const kGlassArcR     = 13.30;
static CGFloat const kGlassArcW     = 3.10;
static CGFloat const kGlassFlowerX  = 37.70;
static CGFloat const kGlassFlowerY  = 15.90;
static CGFloat const kGlassFlowerRO = 7.15;
static CGFloat const kGlassNotchR   = 1.20;
static CGFloat const kGlassHoleR    = 3.95;
static CGFloat const kGlassMoonR    = 2.90;

/// 八角花盘：8 个凸台 + 8 个凹口，凸台之间用二次曲线收圆。
/// 参考稿那圈是「直边 + 圆角」的齿轮，这里用 16 个采样点加二次曲线近似，
/// 在 22pt 的球旁边看起来是一样的软齿轮，不必逐段还原贝塞尔。
static UIBezierPath *LKSGlassFlowerPath(CGFloat cx, CGFloat cy, CGFloat rOut,
                                        CGFloat notchR, CGFloat holeR) {
    // 实心圆盘打底，再追加 6 个「朝内的半圆」凹口和 1 个花心镂空。
    // 三者方向相反，调用方用 EO 规则一次填充：凹口和镂空处留空，
    // 露出轨道色 —— 这正是参考稿「白齿轮中心一个洞」的观感。
    UIBezierPath *path = [UIBezierPath bezierPathWithOvalInRect:
        CGRectMake(cx - rOut, cy - rOut, rOut * 2, rOut * 2)];
    for (int i = 0; i < 6; i++) {
        CGFloat a = -M_PI_2 + (CGFloat)i * 2.0 * M_PI / 6.0;
        CGFloat gx = cx + cos(a) * rOut;
        CGFloat gy = cy + sin(a) * rOut;
        UIBezierPath *notch = [UIBezierPath bezierPath];
        [notch addArcWithCenter:CGPointMake(gx, gy) radius:notchR
                     startAngle:a + M_PI_2
                       endAngle:a + M_PI_2 + M_PI
                      clockwise:YES];
        [notch closePath];
        [path appendPath:notch];
    }
    [path appendPath:[UIBezierPath bezierPathWithOvalInRect:
        CGRectMake(cx - holeR, cy - holeR, holeR * 2, holeR * 2)]];
    return path;
}

/// 轨道：粉红 / 灰底 + 白 C 环 + 八角花盘 + 月牙 + 小花 + 上下四点 + 一颗星。
/// 与 0 号写轮眼同一套做法 —— 只按「关态朝向」画一遍，开态整张 51x31 镜像，
/// 滑块换边时装饰永远精确落在另一侧，不会因为两套坐标写歪。
static void LKSDrawSharinganGlassTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    // 设置面板只读注册表，从不渲染纹理。
    return;
#endif
    // 轨道压深到玫红：3.7.0 那个浅粉太浅，白元素压不出对比，
    // 51pt 下整块看着像一团发灰的粉。
    LKSVerticalGradient(ctx, rect, on ? 0xD24E66 : 0x8E8E93,
                                  on ? 0xBF3F55 : 0x7C7C81);

    CGContextSaveGState(ctx);
    if (on) {
        CGContextTranslateCTM(ctx, CGRectGetWidth(rect), 0);
        CGContextScaleCTM(ctx, -1, 1);
    }

    static unsigned const kInk = 0xFFFFFF;

    // 1) 白 C 环：从 -92° 扫到 +92°，开口对准滑块，参考稿里它替掉了圆钮
    UIBezierPath *arc = [UIBezierPath bezierPath];
    [arc addArcWithCenter:CGPointMake(kGlassArcCX, kGlassArcCY)
                   radius:kGlassArcR
               startAngle:-92.0 * M_PI / 180.0
                 endAngle: 92.0 * M_PI / 180.0
                clockwise:YES];
    CGContextSetStrokeColorWithColor(ctx, LKSColor(kInk, 1.0).CGColor);
    CGContextSetLineWidth(ctx, kGlassArcW);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextAddPath(ctx, arc.CGPath);
    CGContextStrokePath(ctx);

    // 2) 花盘：整块 0.94 白的齿轮，6 个凹口 + 花心镂空一次 EO 填充。
    //    3.7.0 用的是「16 点细线 + 34% 填充」，在 51pt 里只剩一圈淡影，
    //    这是「花不像花」的主因 —— 小尺寸要靠面积，不能靠线稿。
    UIBezierPath *flower = LKSGlassFlowerPath(kGlassFlowerX, kGlassFlowerY,
                                              kGlassFlowerRO, kGlassNotchR,
                                              kGlassHoleR);
    CGContextSetFillColorWithColor(ctx, LKSColor(kInk, 0.94).CGColor);
    CGContextAddPath(ctx, flower.CGPath);
    CGContextEOFillPath(ctx);

    // 3) 月牙：缩到 2.9pt 挪进花心镂空里独立成形。
    //    3.7.0 的月牙半径 3.95、挖缺口只差 0.56pt，实际厚度不到半根头发，
    //    和外圈那条边完全糊在一起，等于没有。
    {
        CGFloat mcx = kGlassFlowerX - 0.15;
        CGFloat mcy = kGlassFlowerY - 0.10;
        UIBezierPath *moon = [UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(mcx - kGlassMoonR, mcy - kGlassMoonR,
                       kGlassMoonR * 2, kGlassMoonR * 2)];
        [moon appendPath:[UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(mcx + 1.55 - kGlassMoonR, mcy + 0.55 - kGlassMoonR,
                       kGlassMoonR * 2, kGlassMoonR * 2)]];
        CGContextSetFillColorWithColor(ctx, LKSColor(kInk, 0.98).CGColor);
        CGContextAddPath(ctx, moon.CGPath);
        CGContextEOFillPath(ctx);
    }

    // 4) 四角小花：月牙右上方一颗很小的星，参考稿里几乎只是个月牙的注脚
    UIBezierPath *bloom = LKSStarPath(CGPointMake(kGlassFlowerX + 2.30,
                                                 kGlassFlowerY - 4.10),
                                      1.70, 0.58, 4);
    CGContextSetFillColorWithColor(ctx, LKSColor(kInk, 0.95).CGColor);
    CGContextAddPath(ctx, bloom.CGPath);
    CGContextFillPath(ctx);

    // 5) 上下各一对小圆点，四颗亮度不同，参考稿里这是「刻度」
    LKSDot(ctx, 25.60,  2.60, 1.90, kInk, 0.88);
    LKSDot(ctx, 25.60, 28.40, 1.90, kInk, 0.88);
    LKSDot(ctx, 30.80, 28.40, 1.90, kInk, 0.98);
    LKSDot(ctx, 30.80,  2.60, 1.90, kInk, 0.62);

    // 6) 一颗五角星，位置随状态换边（整张镜像负责）
    UIBezierPath *star = LKSStarPath(CGPointMake(19.95, 6.25), 2.00, 0.66, 5);
    CGContextSetFillColorWithColor(ctx, LKSColor(kInk, 0.98).CGColor);
    CGContextAddPath(ctx, star.CGPath);
    CGContextFillPath(ctx);

    CGContextRestoreGState(ctx);
}

/// 滑块：52% 白外盘 + 42% 白内盘，两层同心圆叠出半透眼球。
/// 三勾玉与中心白点不烘焙进纹理 —— 由注入层的 lks.tomoe 独立旋转
/// （见 Tweak.xm 的 LKSUpdateSharinganTomoe），开关两态都在转。
static void LKSDrawSharinganGlassKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    CGFloat radius = CGRectGetWidth(circle) / 2.0;
    CGFloat u = radius / 11.0;   // 24 坐标系里圆盘半径 11，正好填满 22 直径

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, CGRectGetMidX(circle), CGRectGetMidY(circle));
    CGContextScaleCTM(ctx, u, u);
    CGContextTranslateCTM(ctx, -12, -12);

    // 外盘：52% 白。3.7.0 只有 35%，眼睛和轨道几乎同色，整只眼「消失」，
    // 只剩三勾玉浮在粉色上 —— 这是真机观感差的关键之一。
    CGContextSetFillColorWithColor(ctx, LKSColor(0xFFFFFF, 0.52).CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(1, 1, 22, 22));

    // 外盘描边：稍亮的一圈，把眼白的边缘从轨道里切出来
    CGContextSetStrokeColorWithColor(ctx, LKSColor(0xFFFFFF, 0.62).CGColor);
    CGContextSetLineWidth(ctx, 0.35);
    CGContextStrokeEllipseInRect(ctx, CGRectMake(1.15, 1.15, 21.7, 21.7));

    // 内盘：42% 白，叠在外盘上合成 0.72，形成内亮外暗的玻璃球
    CGContextSetFillColorWithColor(ctx, LKSColor(0xFFFFFF, 0.42).CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(12 - 7.20, 12 - 7.20, 14.4, 14.4));

    CGContextRestoreGState(ctx);
}

#pragma mark - 月夜 · 中秋（51 x 31 轨道 + 24 x 24 月球）
//
//  参考稿是一整条白色厚胶囊，里面装着一片深蓝夜空和一轮几乎顶满高度的满月。
//  落到 51 x 31 上有三处必须改：
//    · 白框从参考稿的 4pt 收到 2.05pt —— 再厚一点，夜空只剩 22pt 高，
//      24pt 的月亮就站不进去了；
//    · 月面只留 2 块月海 + 4 个大坑。参考图那种满月写真在 24pt 下会糊成
//      一片麻点，写轮眼 3.7.0 就是死在「细线+低对比」上；
//    · 文案与「MID-AUTUMN MODE ACTIVATED」徽章不做 —— 那是 51pt 里塞不下
//      的东西，硬塞会变成一团字。文案交给设置页的主题名。
//
//  自转拆成两层：球体（轮廓、光照、月海）烘焙进滑块纹理固定不动，
//  表面斑纹走注入层的两张滚动贴图（midAutumnMoonTile）。整颗球在轨道上
//  滚是「切换」，不是「自转」—— 这两件事在小尺寸下很容易被做混。

static CGFloat const kMidAutumnSkyInset  = 2.05;
static CGFloat const kMidAutumnSkyRadius = 13.45;   // 内区高 26.9 → 半高，完美胶囊
static CGFloat const kMidAutumnMoonCXOff = 15.50;   // 关闭：球在左
static CGFloat const kMidAutumnMoonCXOn  = 35.50;   // 开启：球在右
static CGFloat const kMidAutumnMoonCY    = 15.50;

/// 确定性伪随机。纹理只画一次并缓存，但同一台设备重装、两台设备并排
/// 比较时星图必须一模一样，所以不用 rand()。
static uint32_t LKSMidAutumnRand(uint32_t *state) {
    *state = (*state) * 1664525u + 1013904223u;
    return (*state) >> 8;
}

static CGFloat LKSMidAutumnUnit(uint32_t *state) {
    return (CGFloat)(LKSMidAutumnRand(state) % 1000u) / 1000.0;
}

/// 一团带柔边的暗斑。阴影只用来把边缘化开 —— 纯实心椭圆在 24pt 下
/// 会有硬台阶，看起来像贴了张灰纸片。
static void LKSMidAutumnBlob(CGContextRef ctx, CGFloat x, CGFloat y,
                             CGFloat rx, CGFloat ry, unsigned rgb, CGFloat alpha) {
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeZero, 0.35,
                               LKSColor(rgb, alpha * 1.10).CGColor);
    LKSOval(ctx, CGRectMake(x - rx, y - ry, rx * 2, ry * 2), rgb, alpha);
    CGContextRestoreGState(ctx);
}

/// 自转贴图专用的月海：比 LKSMidAutumnBlob 模糊得多（0.35 → 1.05）。
/// 贴图在球上以 24pt 铺开，还要跟着滚动，边缘一硬就变成「一串圆泡泡」；
/// 把边界化开之后，滚过去的是明暗轮廓，才像月面在自己转。
static void LKSMidAutumnHaze(CGContextRef ctx, CGFloat x, CGFloat y,
                             CGFloat rx, CGFloat ry, CGFloat alpha) {
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeZero, 1.05,
                               LKSColor(0x8A7F62, alpha * 1.15).CGColor);
    LKSOval(ctx, CGRectMake(x - rx, y - ry, rx * 2, ry * 2), 0x8A7F62, alpha);
    CGContextRestoreGState(ctx);
}

static void LKSDrawMidAutumnTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    // 1) 白胶囊。整张纹理已被胶囊圆角裁过，直接铺满 rect 即可，
    //    四个角不会露出方形色块。
    //    3.7.6：从 0xF8F9FB（纸白）提到纯白。原来那点灰在 3x 的 6px 边宽上
    //    不显眼，可一旦内侧有了阴影，灰白就会被读成「脏」—— 白框必须够白，
    //    阴影才立得住。
    CGContextSetFillColorWithColor(ctx, LKSColor(0xFFFFFF, 1.0).CGColor);
    CGContextFillRect(ctx, rect);

    CGRect inner = CGRectInset(rect, kMidAutumnSkyInset, kMidAutumnSkyInset);
    UIBezierPath *sky = [UIBezierPath bezierPathWithRoundedRect:inner
                                                  cornerRadius:kMidAutumnSkyRadius];

    CGContextSaveGState(ctx);
    [sky addClip];

    // 2) 夜空。开态整体抬一点蓝：同样的星图，亮起来才像「被月光照亮」。
    LKSGradient3(ctx, inner, 0x04060D, 0x070B16, on ? 0x101A36 : 0x0A1226);

    // 3) 银河：一道斜着的模糊光带。用粗线 + 阴影模糊而不是渐变椭圆，
    //    斜向的走向才拉得出来。
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeZero, 5.0,
                               LKSColor(0x7C9AE0, 0.26).CGColor);
    CGContextSetStrokeColorWithColor(ctx, LKSColor(0x93AEE8, 0.055).CGColor);
    CGContextSetLineWidth(ctx, 7.5);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextMoveToPoint(ctx, 11.0, 32.0);
    CGContextAddLineToPoint(ctx, 31.0, -1.0);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);

    // 4) 两团星云，压住银河中段，让带子有疏密
    LKSGlow(ctx, 21.0, 13.0, 9.5, 0x8098D8, 0.050);
    LKSGlow(ctx, 33.0, 21.0, 7.0, 0x8098D8, 0.038);

    // 5) 星点。34 颗，半径 0.16~0.42 —— 再大就成雪花了。
    uint32_t seed = 0x4D41554Eu;   // 'MAUN'
    for (int i = 0; i < 34; i++) {
        CGFloat x = kMidAutumnSkyInset + 1.2 + LKSMidAutumnUnit(&seed) * 44.6;
        CGFloat y = kMidAutumnSkyInset + 1.2 + LKSMidAutumnUnit(&seed) * 24.6;
        CGFloat a = 0.26 + LKSMidAutumnUnit(&seed) * 0.52;
        CGFloat r = 0.16 + LKSMidAutumnUnit(&seed) * 0.26;
        LKSDot(ctx, x, y, r, 0xEDF3FF, on ? MIN(1.0, a * 1.12) : a);
    }
    // 两颗带十字星芒的亮星
    static const CGFloat kSpark[2][3] = { { 12.6, 7.6, 0.62 }, { 40.2, 23.6, 0.42 } };
    for (int i = 0; i < 2; i++) {
        CGFloat x = kSpark[i][0], y = kSpark[i][1], a = kSpark[i][2];
        CGContextSetLineWidth(ctx, 0.30);
        CGContextSetStrokeColorWithColor(ctx, LKSColor(0xF0F6FF, a).CGColor);
        CGContextMoveToPoint(ctx, x - 1.1, y);
        CGContextAddLineToPoint(ctx, x + 1.1, y);
        CGContextMoveToPoint(ctx, x, y - 1.1);
        CGContextAddLineToPoint(ctx, x, y + 1.1);
        CGContextStrokePath(ctx);
        LKSDot(ctx, x, y, 0.38, 0xFFFFFF, 0.85);
    }

    // 6) 3.7.7：删掉内区上沿的 LKSTopSheen 高光弧。
    //    那是一条 1.1pt 的白线，沿顶边跑过两个圆角 —— 在这么小的胶囊上
    //    就是「开关上面挂着一条虚线」。理线主题（LKSThemeStripe）早就因为
    //    同样的毛病把它去掉了，注释里写得很清楚：10% 的白弧在暗底上会被
    //    星点光晕压断成几截。厚度改由白框内侧的阴影承担，够用了。



    // 7) 月晕。必须画在星空之上、球之下，而且只在球那一侧 ——
    //    开态球在右、关态球在左，两张纹理各自画一次。
    CGFloat moonCX = on ? kMidAutumnMoonCXOn : kMidAutumnMoonCXOff;
    LKSGlow(ctx, moonCX, kMidAutumnMoonCY, 15.0, 0x6E96E8, 0.20);
    LKSGlow(ctx, moonCX, kMidAutumnMoonCY, 12.6, 0x9CBCF0, 0.16);

    CGContextRestoreGState(ctx);

    // 8) 白框不再是一条「一刀切」的白线：沿夜空边界做两件事 ——
    //    · 内侧压一道淡蓝阴影（白框投在夜空上的影子），白框立刻有了厚度；
    //    · 内壁描一条 0.45pt 的亮线（白框内侧的受光面），把白和夜空断开。
    //    2.05pt 的白框在 3x 下只有 6px，靠的就是这两条线读出「框」的存在；
    //    只做阴影不描亮线，框会读成灰色描边；只描亮线不做阴影，框又贴回纸上。
    CGContextSaveGState(ctx);
    [sky addClip];
    CGContextSetShadowWithColor(ctx, CGSizeZero, 0.60,
                                LKSColor(0x0B142C, 0.55).CGColor);
    CGContextSetStrokeColorWithColor(ctx, LKSColor(0x0B142C, 0.16).CGColor);
    CGContextSetLineWidth(ctx, 1.20);
    CGContextAddPath(ctx, sky.CGPath);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);

    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeZero, 0.30,
                                LKSColor(0xFFFFFF, 0.55).CGColor);
    CGContextSetStrokeColorWithColor(ctx, LKSColor(0xFFFDF8, 0.62).CGColor);
    CGContextSetLineWidth(ctx, 0.45);
    CGContextAddPath(ctx, sky.CGPath);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

static void LKSDrawMidAutumnKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    (void)circle; (void)on;

    // 球径 23.2pt：轨道高 31，占 76.8%，和参考稿一致。
    // 直径超过 22 的 circle，所以注册表里这个主题开了 knobOverflow；
    // 纹理 24pt 还留 0.4 的余量，球缘不会被纹理边界切平。
    const CGFloat cx = 12.0, cy = 12.0, R = 11.60;
    CGRect ballRect = CGRectMake(cx - R, cy - R, R * 2, R * 2);
    UIBezierPath *ball = [UIBezierPath bezierPathWithOvalInRect:ballRect];

    CGContextSaveGState(ctx);
    [ball addClip];

    // 1) 球体基底：光源在左上，最外色一路铺到球缘。
    //    半径 16.2 必须大于「光源到球心 3.9 + 球半径 11.6 = 15.5」，
    //    否则右下角没有渐变，只会被最外色铺平，像贴了块死色。
    LKSRadial3(ctx, 9.4, 8.4, 16.2, 0.38, 0xFFFFFB, 0xFDF8EC, 0xEFE9DB);

    // 2) 边缘压暗环：球缘要沉下去一点，否则白球贴在深蓝上像一枚硬币。
    //    只往球内收 1pt，外侧被上面的 clip 裁掉，等于只压内缘。
    //    这里显式算一条内缩的椭圆，不走 CGRectInset(ball…)：
    //    那条写法在 3.6.2 是「玻璃球外面描一圈白边」的元凶，构建脚本
    //    留了反向断言禁止它再出现，别为了少写一行把它引回来。
    const CGFloat rimInset = 1.0;
    CGRect rimRect = CGRectMake(cx - R + rimInset, cy - R + rimInset,
                                (R - rimInset) * 2, (R - rimInset) * 2);
    CGContextSetLineWidth(ctx, 2.0);
    CGContextSetStrokeColorWithColor(ctx, LKSColor(0x8A7F63, 0.12).CGColor);
    CGContextStrokeEllipseInRect(ctx, rimRect);

    // 3) 月海。远看的满月主要靠这几块深灰 —— 不是一个个细密的坑：
    //    24pt 的球上画满小坑只会糊成一片麻点，写轮眼 3.7.0 就是这么翻车的。
    //    每块都由错位的椭圆叠出来，边缘才不是规整的圆。
    //    3.7.7：固定月海压到几乎看不见。表面暗区全部交给注入层的滚动贴图 ——
    //    两层都画，不动的斑会压住动的斑，球还发脏。这里只留一点底，
    //    防止贴图径向渐隐到球缘时那片区域完全空白。
    LKSMidAutumnBlob(ctx,  8.6, 15.8, 2.5, 3.0, 0x9C927A, 0.055);
    LKSMidAutumnBlob(ctx, 16.6, 11.2, 2.2, 1.9, 0x9C927A, 0.045);

    // 4) 两个不到 1pt 的小坑当点缀
    LKSMidAutumnBlob(ctx, 12.6,  8.6, 0.95, 0.95, 0x8A7E60, 0.10);
    LKSMidAutumnBlob(ctx, 13.2, 18.2, 0.80, 0.80, 0x8A7E60, 0.10);

    // 5) 暗侧：整颗球往右下沉进夜空蓝。中心放在球外，
    //    才不会在球心留下一块突兀的圆形阴影。
    LKSGlow(ctx, 18.2, 19.0, 13.4, 0x33496E, 0.22);

    CGContextRestoreGState(ctx);
}

#pragma mark - 星轨漫游（Orbit）
//
//  参考视频是一颗「只有描边」的胶囊：里面一颗哑光蓝球，球周围三条倾斜椭圆
//  轨道，一颗小卫星沿着最外那条慢慢公转。轨道和卫星都必须动 —— 它们是这个
//  主题的全部内容，所以由注入层的 lks.orbit 容器承担（42 秒自转 + 卫星 7 秒
//  一圈）。纹理只负责两件静态的事：那圈 0.55pt 的描边，和球本身。
//
//  为什么球不能同时画进轨道纹理会省事：轨道要从球后面穿过去，卫星绕到背面
//  要被球挡住。这需要一个「在轨道之上、在装饰之下」的独立球层，正是现有
//  overlay 的 knob 层；把轨道烘焙进纹理就再也做不出遮挡关系了。

static const CGFloat kOrbitCapInset = 0.60;
static const CGFloat kOrbitCapWidth = 0.55;

/// 描边与轨道线分深浅两档。深色沿用原型定值（用户就是在这一档上确认的）；
/// 浅色那档必须压深 —— 0xB6BECD 压在 #F7F8FA 上只有 1.36:1 对比度，
/// 等于没画，0x6A6D75 的描边也只有 2.3:1，看着像褪色。
/// 轨道线的颜色由 +orbitRingColorForLight: 给出，和这里成对，改一处要改两处。
static unsigned LKSOrbitEdgeColor(void) {
    return gLKSNeonLight ? 0x4F545D : 0x6A6D75;
}

static void LKSDrawOrbitTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    // 两态是同一条描边：开态那三条轨道是注入层画的，不在纹理里。
    (void)on;

    CGRect cap = CGRectInset(rect, kOrbitCapInset, kOrbitCapInset);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:cap
                                                   cornerRadius:CGRectGetHeight(cap) / 2.0];
    CGContextSetStrokeColorWithColor(ctx, LKSColor(LKSOrbitEdgeColor(), 1.0).CGColor);
    CGContextSetLineWidth(ctx, kOrbitCapWidth);
    CGContextAddPath(ctx, path.CGPath);
    CGContextStrokePath(ctx);
}

static void LKSDrawOrbitKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    (void)on;

    const CGFloat cx = CGRectGetMidX(circle);
    const CGFloat cy = CGRectGetMidY(circle);
    const CGFloat R  = CGRectGetWidth(circle) / 2.0;

    CGContextSaveGState(ctx);
    [[UIBezierPath bezierPathWithOvalInRect:circle] addClip];

    // 1) 球面：五档 stop 的径向渐变，光点偏左上 (-0.10R, -0.20R)。
    //    终点取 2.65R —— 原型里最外色（ld=1）正好落在距光点 2.65 个球半径处，
    //    小于这个距离右下角会提前被最外色铺平，成了一块死色。
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        NSArray *colors = @[ (__bridge id)LKSColor(0xA6C0FA, 1).CGColor,
                             (__bridge id)LKSColor(0x93B1F2, 1).CGColor,
                             (__bridge id)LKSColor(0x7C9AE0, 1).CGColor,
                             (__bridge id)LKSColor(0x6381C8, 1).CGColor,
                             (__bridge id)LKSColor(0x5774B8, 1).CGColor ];
        CGFloat stops[] = { 0.0, 0.32, 0.66, 0.88, 1.0 };
        CGGradientRef g = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
        if (g) {
            CGPoint light = CGPointMake(cx - 0.10 * R, cy - 0.20 * R);
            CGContextDrawRadialGradient(ctx, g, light, 0, light, R * 2.65,
                                        kCGGradientDrawsBeforeStartLocation |
                                        kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(space);
    }

    // 2) 球缘压暗 10%。只从 0.96R 开始压，球心那片亮部不受影响；
    //    没有这道边，蓝球贴在深色胶囊上会读成一枚贴纸。
    CGColorSpaceRef rimSpace = CGColorSpaceCreateDeviceRGB();
    if (rimSpace) {
        NSArray *rim = @[ (__bridge id)LKSColor(0x2B3A5C, 0.0).CGColor,
                          (__bridge id)LKSColor(0x2B3A5C, 0.10).CGColor ];
        CGGradientRef rg = CGGradientCreateWithColors(rimSpace, (__bridge CFArrayRef)rim, NULL);
        if (rg) {
            CGContextDrawRadialGradient(ctx, rg,
                                        CGPointMake(cx, cy), R * 0.96,
                                        CGPointMake(cx, cy), R,
                                        kCGGradientDrawsBeforeStartLocation);
            CGGradientRelease(rg);
        }
        CGColorSpaceRelease(rimSpace);
    }

    CGContextRestoreGState(ctx);
}

#pragma mark - 日蚀（Eclipse）
//
//  参考视频：深棕玻璃胶囊，左边线稿太阳、右边暖白月牙；一颗细圆环停在
//  右侧罩住月亮（关），点开后胶囊转暖米色、太阳变墨线，圆环缓缓滑到
//  左侧并亮起（开）。所有坐标按 51 x 31 的轨道写：预览稿是 408 x 248，
//  整体除以 8 即可，圆环的滑动交给注入层的 0.95s 慢滑动画。

static const CGFloat kEclipseSunCX  = 9.5;    // 76 / 8
static const CGFloat kEclipseSunCY  = 15.5;   // 124 / 8
static const CGFloat kEclipseSunR   = 2.19;   // 17.5 / 8
static const CGFloat kEclipseRayR0  = 4.95;   // 太阳光芒内端
static const CGFloat kEclipseRayR1  = 6.10;   // 太阳光芒外端
static const CGFloat kEclipseMoonCX = 41.5;   // 332 / 8
static const CGFloat kEclipseMoonCY = 15.5;
static const CGFloat kEclipseMoonR  = 4.63;   // 37 / 8
static const CGFloat kEclipseMoonCutX = 43.625; // 349 / 8（月牙缺口圆心）
static const CGFloat kEclipseMoonCutY = 14.125; // 113 / 8
static const CGFloat kEclipseMoonCutR = 4.00;   // 32 / 8

static void LKSDrawEclipseTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    // 3.8.1：开关的「开」呈现夜幕（深棕、圆环在右罩住月亮），「关」呈现
    // 日光（暖米、圆环在左罩住太阳）。函数内部仍以 on 代表日光态，所以
    // 这里先把开关状态取反，后面的配色逻辑一行都不用动。
    on = !on;
    // 1) 胶囊底色：日光态暖米色，夜幕态深棕玻璃。中间停点 0.55 与参考稿的
    //    46% / 52% 很接近，直接用现成的三段渐变。
    if (on) {
        LKSGradient3(ctx, rect, 0xC9BBAA, 0xB4A491, 0x988873);
    } else {
        LKSGradient3(ctx, rect, 0x3C332B, 0x2B241F, 0x1A1613);
    }

    // 2) 顶沿内高光：玻璃壳的厚度。暗底只给一点点白，亮底才拉满。
    LKSTopSheen(ctx, rect, on ? 0.50 : 0.12);

    // 3) 香槟色细描边。纹理已经被胶囊裁过，描边往里缩半个线宽，
    //    否则外半边会被裁掉、边缘发虚。
    CGRect rim = CGRectInset(rect, 0.12, 0.12);
    UIBezierPath *rimPath = [UIBezierPath bezierPathWithRoundedRect:rim
                                                       cornerRadius:CGRectGetHeight(rim) / 2.0];
    CGContextSetLineWidth(ctx, 0.22);
    CGContextSetStrokeColorWithColor(ctx,
        on ? LKSColor(0xFFF7E6, 0.82).CGColor : LKSColor(0xD8C4A4, 0.52).CGColor);
    CGContextAddPath(ctx, rimPath.CGPath);
    CGContextStrokePath(ctx);

    // 4) 太阳（左）：关态暗金线稿，开态压成深墨线稿。
    unsigned sunRGB = on ? 0x3C332B : 0xBFAE95;
    CGFloat sunAlpha = on ? 0.94 : 0.86;
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, LKSColor(sunRGB, sunAlpha).CGColor);
    // 参考稿 2.6px / 8 = 0.325pt；3x 下 1px 都不到，取 0.36 才能立住。
    CGContextSetLineWidth(ctx, 0.36);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextStrokeEllipseInRect(ctx,
        CGRectMake(kEclipseSunCX - kEclipseSunR, kEclipseSunCY - kEclipseSunR,
                   kEclipseSunR * 2.0, kEclipseSunR * 2.0));
    for (int i = 0; i < 8; i++) {
        CGFloat a = i * (CGFloat)M_PI / 4.0;
        CGContextMoveToPoint(ctx,
            kEclipseSunCX + cos(a) * kEclipseRayR0,
            kEclipseSunCY + sin(a) * kEclipseRayR0);
        CGContextAddLineToPoint(ctx,
            kEclipseSunCX + cos(a) * kEclipseRayR1,
            kEclipseSunCY + sin(a) * kEclipseRayR1);
    }
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);

    // 5) 月牙（右）：关态暖白亮起，开态退成暗褐。月牙用「满月圆减去
    //    右上偏移的圆」得到 —— 先裁进满月圆里，再对两个圆做 even-odd
    //    填充，重叠区不填，缺口刚好落在右上。
    CGRect moonRect = CGRectMake(kEclipseMoonCX - kEclipseMoonR,
                                 kEclipseMoonCY - kEclipseMoonR,
                                 kEclipseMoonR * 2.0, kEclipseMoonR * 2.0);
    CGContextSaveGState(ctx);
    [[UIBezierPath bezierPathWithOvalInRect:moonRect] addClip];
    if (!on) {
        // 关态的月光晕：只在暗底上给，亮底上加了会发灰。
        LKSGlow(ctx, kEclipseMoonCX, kEclipseMoonCY, 7.4, 0xFFE8BC, 0.16);
    }
    CGContextSetFillColorWithColor(ctx,
        on ? LKSColor(0x7D6D59, 0.75).CGColor : LKSColor(0xEFDDB2, 1.0).CGColor);
    CGContextAddEllipseInRect(ctx, moonRect);
    CGContextAddEllipseInRect(ctx,
        CGRectMake(kEclipseMoonCutX - kEclipseMoonCutR,
                   kEclipseMoonCutY - kEclipseMoonCutR,
                   kEclipseMoonCutR * 2.0, kEclipseMoonCutR * 2.0));
    CGContextEOFillPath(ctx);
    CGContextRestoreGState(ctx);
}

static void LKSDrawEclipseKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    // 3.8.1：与 LKSDrawEclipseTrack 一致 —— 开关打开时圆环是夜幕态
    // （暗环、亮晕关掉），关闭时才是日光态（亮环、柔白光晕）。
    on = !on;
    const CGFloat cx = CGRectGetMidX(circle);   // 12
    const CGFloat cy = CGRectGetMidY(circle);   // 12
    const CGFloat R  = CGRectGetWidth(circle) / 2.0;   // 11

    // 圆环本体：只画一圈细边 + 极淡的玻璃反光，中间是空的（透出底下的
    // 太阳/月亮）。描边缩到 22pt 圆内，纹理外的部分不会被裁掉。
    const CGFloat stroke = 0.44;
    CGRect ringRect = CGRectInset(circle, stroke / 2.0 + 0.12, stroke / 2.0 + 0.12);
    UIBezierPath *ring = [UIBezierPath bezierPathWithOvalInRect:ringRect];

    CGContextSaveGState(ctx);
    [[UIBezierPath bezierPathWithOvalInRect:circle] addClip];
    if (on) {
        // 开态：环内一层柔白，左上略亮，像被日光晒透的玻璃。
        LKSGlow(ctx, cx - 0.7, cy - 0.9, R * 1.04, 0xFFF6E2, 0.28);
        CGContextSetLineWidth(ctx, 1.10);
        CGContextSetStrokeColorWithColor(ctx, LKSColor(0xFFF3D9, 0.15).CGColor);
        CGContextAddPath(ctx,
            [UIBezierPath bezierPathWithOvalInRect:CGRectInset(circle, 1.05, 1.05)].CGPath);
        CGContextStrokePath(ctx);
    } else {
        // 关态：只有一点香槟色反光，整体沉下去。
        LKSGlow(ctx, cx - 0.7, cy - 0.9, R * 0.98, 0xFFF2D6, 0.10);
    }
    CGContextRestoreGState(ctx);

    CGContextSetLineWidth(ctx, stroke);
    CGContextSetStrokeColorWithColor(ctx,
        on ? LKSColor(0xFFF9EB, 0.96).CGColor : LKSColor(0xE8D8BC, 0.55).CGColor);
    CGContextAddPath(ctx, ring.CGPath);
    CGContextStrokePath(ctx);

    // 开态的环外亮晕交给注入层的 knob.shadow（静态烘焙进纹理会在
    // 24pt 画布边缘被切平，只有做在 layer 上才晕得开）。
}

#pragma mark - 17~20 视频预览四款主题（霓虹流光 / 昼夜模式 / 网络状态 / 昼夜场景）

/// 沿胶囊描边铺一条多色渐变环（霓虹流光、网络状态的彩色描边）。
/// 做法：把胶囊路径转成描边路径并裁进去，再在整张轨道上拉一条斜向多色渐变，
/// 这样颜色会沿胶囊边缘自然流转，不需要真做 conic-gradient。
static void __attribute__((unused)) LKSGradientCapsuleRing(CGContextRef ctx, CGRect rect, CGFloat inset,
                                   CGFloat lineWidth, const unsigned *rgbs,
                                   NSUInteger count, CGFloat alpha) {
    CGRect r = CGRectInset(rect, inset, inset);
    if (CGRectGetHeight(r) <= 1.0 || count == 0) return;
    UIBezierPath *capsule =
        [UIBezierPath bezierPathWithRoundedRect:r cornerRadius:CGRectGetHeight(r) / 2.0];
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, capsule.CGPath);
    CGContextSetLineWidth(ctx, lineWidth);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextReplacePathWithStrokedPath(ctx);
    CGContextClip(ctx);

    NSMutableArray *colors = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) {
        [colors addObject:(__bridge id)LKSColor(rgbs[i], alpha).CGColor];
    }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGGradientRef gradient =
        CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, NULL);
    if (gradient) {
        CGContextDrawLinearGradient(ctx, gradient,
            CGPointMake(CGRectGetMinX(rect), CGRectGetMinY(rect)),
            CGPointMake(CGRectGetMaxX(rect), CGRectGetMaxY(rect)),
            kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
        CGGradientRelease(gradient);
    }
    CGColorSpaceRelease(space);
    CGContextRestoreGState(ctx);
}

/// 粗斜体标签（网络状态的 Online / Offline）。rtl 时把被翻转的坐标再翻回来，
/// 否则文字会变成镜像。
static void __attribute__((unused)) LKSDrawItalicLabel(CGContextRef ctx, NSString *text, CGFloat cx, CGFloat cy,
                               CGFloat size, UIColor *color, BOOL preferSerif) {
    UIFont *font = preferSerif ? [UIFont fontWithName:@"TimesNewRomanPS-BoldItalicMT" size:size]
                               : nil;
    if (!font) {
        UIFont *base = [UIFont systemFontOfSize:size weight:UIFontWeightBold];
        UIFontDescriptorSymbolicTraits traits = (UIFontDescriptorSymbolicTraits)
            (UIFontDescriptorTraitBold | UIFontDescriptorTraitItalic);
        UIFontDescriptor *desc = [base.fontDescriptor fontDescriptorWithSymbolicTraits:traits];
        font = desc ? [UIFont fontWithDescriptor:desc size:size] : base;
    }
    NSDictionary *attrs = @{ NSFontAttributeName: font, NSForegroundColorAttributeName: color };
    CGSize sz = [text sizeWithAttributes:attrs];
    CGAffineTransform t = CGContextGetCTM(ctx);
    BOOL mirrored = (t.a < 0);
    CGContextSaveGState(ctx);
    if (mirrored) {
        CGContextTranslateCTM(ctx, kLKSTrackSize.width, 0);
        CGContextScaleCTM(ctx, -1, 1);
    }
    UIGraphicsPushContext(ctx);
    [text drawAtPoint:CGPointMake(cx - sz.width / 2.0, cy - sz.height / 2.0) withAttributes:attrs];
    UIGraphicsPopContext();
    CGContextRestoreGState(ctx);
}

/// 半透玻璃球（昼夜场景的玻璃旋钮）：径向透明渐变 + 内描边 + 高光点。
static void __attribute__((unused)) LKSDrawGlassBall(CGContextRef ctx, CGRect circle) {
    CGFloat cx = CGRectGetMidX(circle), cy = CGRectGetMidY(circle);
    CGFloat R  = CGRectGetWidth(circle) / 2.0;
    CGFloat lx = cx - R * 0.30, ly = cy - R * 0.44;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (space) {
        NSArray *colors = @[
            (__bridge id)LKSColor(0xFFFFFF, 0.92).CGColor,
            (__bridge id)LKSColor(0xF4F8FD, 0.55).CGColor,
            (__bridge id)LKSColor(0xDCE6F0, 0.42).CGColor
        ];
        CGFloat stops[] = { 0.0, 0.58, 1.0 };
        CGGradientRef gradient =
            CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
        if (gradient) {
            CGContextDrawRadialGradient(ctx, gradient, CGPointMake(lx, ly), 0,
                                        CGPointMake(lx, ly), R * 1.48,
                                        kCGGradientDrawsBeforeStartLocation |
                                        kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(gradient);
        }
        CGColorSpaceRelease(space);
    }
    // 玻璃边：贴着球缘的一圈细白线
    CGContextSetLineWidth(ctx, 0.85);
    CGContextSetStrokeColorWithColor(ctx, LKSColor(0xFFFFFF, 0.78).CGColor);
    CGContextStrokeEllipseInRect(ctx, CGRectInset(circle, 0.55, 0.55));
    // 左上角一点高光
    LKSGlow(ctx, cx - R * 0.34, cy - R * 0.42, R * 0.55, 0xFFFFFF, 0.55);
}


// ── 17 霓虹流光
static void LKSDrawNeonGlowTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    LKSVerticalGradient(ctx, rect, 0x17171C, 0x0C0C10);
    LKSTopSheen(ctx, rect, 0.07);
    if (!on) return;
    static const unsigned kRing[] = { 0x37C8FF, 0x7A5CFF, 0xFF5FA2, 0xFF9A3C, 0x37C8FF };
    // 宽描边低透明度 = 光晕；细描边 = 霓虹灯管本体
    LKSGradientCapsuleRing(ctx, rect, 1.1, 3.4, kRing, 5, 0.26);
    LKSGradientCapsuleRing(ctx, rect, 1.1, 1.15, kRing, 5, 0.98);
}

static void LKSDrawNeonGlowKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    CGFloat cx = CGRectGetMidX(circle), cy = CGRectGetMidY(circle);
    CGFloat R  = CGRectGetWidth(circle) / 2.0;
    // 白色玻璃球：左上受光，右下收灰
    LKSRadial3(ctx, cx - R * 0.30, cy - R * 0.44, R * 1.45, 0.62,
               0xFFFFFF, 0xF4F4F6, 0xD8D8DE);
    CGContextSetLineWidth(ctx, 0.35);
    CGContextSetStrokeColorWithColor(ctx, LKSColor(0xFFFFFF, 0.55).CGColor);
    CGContextStrokeEllipseInRect(ctx, CGRectInset(circle, 1.4, 1.4));
}

// ── 18 昼夜模式
static void LKSDrawDayNightTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    if (on) {
        // 白天：暖白底，顶部一点高光
        LKSVerticalGradient(ctx, rect, 0xF3F0EA, 0xDCD8D0);
        LKSTopSheen(ctx, rect, 0.55);
    } else {
        // 夜间：深蓝灰底，左下角一点冷蓝环境光
        LKSVerticalGradient(ctx, rect, 0x31384A, 0x1D2230);
        LKSGlow(ctx, rect.size.width * 0.26, rect.size.height * 0.78,
                rect.size.height * 0.80, 0x5AB4FF, 0.28);
        LKSTopSheen(ctx, rect, 0.10);
    }
}

static void LKSDrawDayNightKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    // 圆角方形按键垫：滑杆上的「推钮」质感，刻意不是圆形。
    // 主题注册表里 knobOverflow=YES，才不会被 22pt 圆形裁掉四个角。
    CGRect pad = CGRectMake(1.0, 1.0, 22.0, 22.0);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:pad cornerRadius:5.2];
    CGContextSaveGState(ctx);
    [path addClip];
    if (on) {
        LKSVerticalGradient(ctx, pad, 0xFFFFFF, 0xECEBE8);
        LKSGlow(ctx, 16.0, 17.0, 10.5, 0xFFD696, 0.42);
    } else {
        LKSVerticalGradient(ctx, pad, 0x3B4356, 0x262C3B);
        // 底部青色发光条
        LKSGlow(ctx, 12.0, 18.8, 7.4, 0x5EC8FF, 0.55);
        CGContextSetFillColorWithColor(ctx, LKSColor(0x5EC8FF, 0.96).CGColor);
        UIBezierPath *bar = [UIBezierPath bezierPathWithRoundedRect:
            CGRectMake(4.6, 17.5, 14.8, 1.5) cornerRadius:0.75];
        CGContextAddPath(ctx, bar.CGPath);
        CGContextFillPath(ctx);
    }
    CGContextRestoreGState(ctx);

    // 顶部内高光
    CGContextSetLineWidth(ctx, 0.45);
    CGContextSetStrokeColorWithColor(ctx,
        on ? LKSColor(0xFFFFFF, 0.90).CGColor : LKSColor(0xFFFFFF, 0.16).CGColor);
    UIBezierPath *hl = [UIBezierPath bezierPathWithRoundedRect:
        CGRectInset(pad, 0.5, 0.5) cornerRadius:4.8];
    CGContextAddPath(ctx, hl.CGPath);
    CGContextStrokePath(ctx);

    // 图标：关=月牙，开=太阳
    const CGFloat icx = 12.0, icy = 11.6;
    if (on) {
        LKSDot(ctx, icx, icy, 4.0, 0xFFCF5C, 1.0);
        CGContextSetStrokeColorWithColor(ctx, LKSColor(0xFFCF5C, 1.0).CGColor);
        CGContextSetLineWidth(ctx, 1.15);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        for (int i = 0; i < 8; i++) {
            CGFloat a = i * (CGFloat)M_PI / 4.0;
            CGContextMoveToPoint(ctx, icx + cos(a) * 5.5, icy + sin(a) * 5.5);
            CGContextAddLineToPoint(ctx, icx + cos(a) * 7.4, icy + sin(a) * 7.4);
        }
        CGContextStrokePath(ctx);
    } else {
        CGRect moon = CGRectMake(icx - 5.2, icy - 5.2, 10.4, 10.4);
        CGContextSaveGState(ctx);
        [[UIBezierPath bezierPathWithOvalInRect:moon] addClip];
        LKSGlow(ctx, icx, icy, 6.6, 0xF4F6FF, 0.30);
        CGContextSetFillColorWithColor(ctx, LKSColor(0xF4F6FF, 1.0).CGColor);
        CGContextAddEllipseInRect(ctx, moon);
        CGContextAddEllipseInRect(ctx, CGRectMake(icx - 3.6, icy - 7.4, 10.4, 10.4));
        CGContextEOFillPath(ctx);
        CGContextRestoreGState(ctx);
        LKSDot(ctx, 17.6, 6.4, 0.55, 0xFFFFFF, 0.90);
        LKSDot(ctx, 18.8, 9.8, 0.45, 0xFFFFFF, 0.80);
        LKSDot(ctx, 16.2, 4.4, 0.38, 0xFFFFFF, 0.80);
    }
}

// ── 19 网络状态
static void LKSDrawNetStatusTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    LKSVerticalGradient(ctx, rect, 0x141418, 0x08080B);
    static const unsigned kOffRing[] = { 0xFF2E63, 0xFF5FA2, 0xB45CFF, 0xFF2E63 };
    static const unsigned kOnRing[]  = { 0x12D6A0, 0x37C8FF, 0x7A5CFF, 0x12D6A0 };
    const unsigned *ring = on ? kOnRing : kOffRing;
    LKSGradientCapsuleRing(ctx, rect, 1.1, 2.8, ring, 4, 0.30);
    LKSGradientCapsuleRing(ctx, rect, 1.1, 1.05, ring, 4, 0.96);
    // 文本总在球的对侧：关态球在左、字在右；开态球在右、字在左
    NSString *text = on ? @"Online" : @"Offline";
    CGFloat cx = on ? 14.8 : 36.2;
    LKSDrawItalicLabel(ctx, text, cx, 15.8, on ? 6.6 : 6.0,
                       [UIColor colorWithWhite:1.0 alpha:0.96], YES);
}

static void LKSDrawNetStatusKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    CGFloat cx = 12.0, cy = 12.0, R = 11.0;
    LKSRadial3(ctx, cx - R * 0.32, cy - R * 0.44, R * 1.45, 0.62,
               0xFFFFFF, 0xE9E9EE, 0xC9C9D2);
    // 地球经纬线
    const CGFloat gr = 8.2;
    CGContextSetStrokeColorWithColor(ctx, LKSColor(0x3B3B44, 0.92).CGColor);
    CGContextSetLineWidth(ctx, 0.62);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - gr, cy - gr, gr * 2, gr * 2));
    CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - gr * 0.44, cy - gr, gr * 0.88, gr * 2));
    CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - gr, cy - gr * 0.44, gr * 2, gr * 0.88));
    CGContextMoveToPoint(ctx, cx - gr, cy);
    CGContextAddLineToPoint(ctx, cx + gr, cy);
    CGContextMoveToPoint(ctx, cx, cy - gr);
    CGContextAddLineToPoint(ctx, cx, cy + gr);
    CGContextStrokePath(ctx);
}

// ── 20 昼夜场景
static void LKSDrawSceneHills(CGContextRef ctx, CGFloat yLeft, CGFloat yCtrl1,
                              CGFloat yMid, CGFloat yCtrl2, CGFloat yRight,
                              unsigned rgb) {
    // 参考稿 viewBox 280 x 150，换算到 51 x 31
    const CGFloat sx = 51.0 / 280.0, sy = 31.0 / 150.0;
    UIBezierPath *hills = [UIBezierPath bezierPath];
    [hills moveToPoint:CGPointMake(0, yLeft * sy)];
    [hills addQuadCurveToPoint:CGPointMake(140 * sx, yMid * sy)
                  controlPoint:CGPointMake(70 * sx, yCtrl1 * sy)];
    [hills addQuadCurveToPoint:CGPointMake(280 * sx, yRight * sy)
                  controlPoint:CGPointMake(210 * sx, yCtrl2 * sy)];
    [hills addLineToPoint:CGPointMake(280 * sx, 150 * sy)];
    [hills addLineToPoint:CGPointMake(0, 150 * sy)];
    [hills closePath];
    CGContextSetFillColorWithColor(ctx, LKSColor(rgb, 1.0).CGColor);
    CGContextAddPath(ctx, hills.CGPath);
    CGContextFillPath(ctx);
}

static void LKSDrawSceneHouse(CGContextRef ctx, unsigned wall, unsigned roof,
                              unsigned window, unsigned door, unsigned trunk,
                              unsigned leaf) {
    const CGFloat sx = 51.0 / 280.0, sy = 31.0 / 150.0;
    // 树
    CGContextSetFillColorWithColor(ctx, LKSColor(trunk, 1.0).CGColor);
    CGContextFillRect(ctx, CGRectMake(60 * sx, 96 * sy, 8 * sx, 30 * sy));
    LKSOval(ctx, CGRectMake((64 - 22) * sx, (88 - 22) * sy, 44 * sx, 44 * sy), leaf, 1.0);
    LKSOval(ctx, CGRectMake((52 - 15) * sx, (96 - 15) * sy, 30 * sx, 30 * sy), leaf, 1.0);
    LKSOval(ctx, CGRectMake((78 - 15) * sx, (96 - 15) * sy, 30 * sx, 30 * sy), leaf, 1.0);
    // 房子
    CGContextSetFillColorWithColor(ctx, LKSColor(wall, 1.0).CGColor);
    CGContextFillRect(ctx, CGRectMake(118 * sx, 86 * sy, 46 * sx, 40 * sy));
    UIBezierPath *roofPath = [UIBezierPath bezierPath];
    [roofPath moveToPoint:CGPointMake(112 * sx, 88 * sy)];
    [roofPath addLineToPoint:CGPointMake(141 * sx, 66 * sy)];
    [roofPath addLineToPoint:CGPointMake(170 * sx, 88 * sy)];
    [roofPath closePath];
    CGContextSetFillColorWithColor(ctx, LKSColor(roof, 1.0).CGColor);
    CGContextAddPath(ctx, roofPath.CGPath);
    CGContextFillPath(ctx);
    // 窗与门
    CGContextSetFillColorWithColor(ctx, LKSColor(window, 1.0).CGColor);
    CGContextFillRect(ctx, CGRectMake(132 * sx, 98 * sy, 12 * sx, 12 * sy));
    CGContextSetFillColorWithColor(ctx, LKSColor(door, 1.0).CGColor);
    CGContextFillRect(ctx, CGRectMake(152 * sx, 98 * sy, 8 * sx, 28 * sy));
}

static void LKSDrawSceneTrack(CGContextRef ctx, CGRect rect, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    const CGFloat sx = 51.0 / 280.0, sy = 31.0 / 150.0;
    if (!on) {
        // 夜景：深蓝夜空 + 星星 + 月牙 + 暗色山丘 / 房子 / 树
        LKSVerticalGradient(ctx, rect, 0x0B1636, 0x24335F);
        static const CGFloat kStars[7][2] = {
            { 40, 28 }, { 70, 18 }, { 105, 34 }, { 150, 20 },
            { 200, 30 }, { 235, 16 }, { 255, 40 }
        };
        for (int i = 0; i < 7; i++) {
            LKSDot(ctx, kStars[i][0] * sx, kStars[i][1] * sy,
                   0.38, 0xFFFFFF, 0.92);
        }
        // 月牙
        CGRect moon = CGRectMake((222 - 18) * sx, (42 - 18) * sy, 36 * sx, 36 * sy);
        CGContextSaveGState(ctx);
        [[UIBezierPath bezierPathWithOvalInRect:moon] addClip];
        CGContextSetFillColorWithColor(ctx, LKSColor(0xF6F2CF, 1.0).CGColor);
        CGContextAddEllipseInRect(ctx, moon);
        CGContextAddEllipseInRect(ctx, CGRectMake((230 - 16) * sx, (36 - 16) * sy,
                                                  32 * sx, 32 * sy));
        CGContextEOFillPath(ctx);
        CGContextRestoreGState(ctx);

        LKSDrawSceneHills(ctx, 118, 100, 116, 128, 112, 0x12233F);
        LKSDrawSceneHouse(ctx, 0x2B3550, 0x1A2540, 0xFFCF6E, 0x3A2B22,
                          0x3A2B22, 0x163A2E);
        // 窗灯光晕
        LKSGlow(ctx, 138 * sx, 104 * sy, 4.0, 0xFFD97A, 0.40);
    } else {
        // 日景：蓝天 + 太阳 + 白云 + 绿丘 / 暖色房子 / 绿树
        LKSVerticalGradient(ctx, rect, 0x5BB8E8, 0xBFE8F7);
        LKSDot(ctx, 222 * sx, 40 * sy, 17 * sy, 0xFFE27A, 1.0);
        LKSOval(ctx, CGRectMake((60 - 26) * sx, (34 - 11) * sy, 52 * sx, 22 * sy), 0xFFFFFF, 0.88);
        LKSOval(ctx, CGRectMake((80 - 18) * sx, (30 - 9) * sy, 36 * sx, 18 * sy), 0xFFFFFF, 0.90);
        LKSOval(ctx, CGRectMake((170 - 22) * sx, (26 - 9) * sy, 44 * sx, 18 * sy), 0xFFFFFF, 0.88);

        LKSDrawSceneHills(ctx, 116, 98, 114, 126, 108, 0x7CC45A);
        LKSDrawSceneHouse(ctx, 0xF6E7CF, 0xE8703A, 0x6FC7E8, 0x8A5A36,
                          0x6B4A2F, 0x3FA752);
    }
}

static void LKSDrawSceneKnob(CGContextRef ctx, CGRect circle, BOOL on) {
#if defined(LKS_REGISTRY_ONLY)
    return;
#endif
    // 玻璃旋钮：半透，能透出底下的昼夜场景
    LKSDrawGlassBall(ctx, circle);
}

#pragma mark - 主题注册表
//
//  ── 加主题只改这里 ────────────────────────────────────────────────
//  1. 在上面 LKSTheme 枚举里给新主题起个名字（编号接着往下写：7、8、9…），
//     或者直接用整数编号；
//  2. 写 drawTrack / drawKnob 两个绘制函数，签名统一为
//     (CGContextRef ctx, CGRect rect, BOOL on)；
//  3. 在下面的表里加一行，指向这两个函数。
//
//  不需要再改 switch、不需要扩数组、不需要动设置页 ——
//  themeCount 按表长度算，缓存用字典按编号存，数量没有上限。
//
//  字段：
//    ident          主题编号（必须唯一，等于设置页的行序）
//    name/summary   显示名与一句话描述（UTF-8）
//    accentRGB      设置页该行开关的开启色
//    offRGB/onRGB   纹理缺失时的兜底纯色
//    knobScale      滑块纹理边长 = 轨道高 × 该系数
//    shadow*        滑块投影（烘焙进纹理，运行时零开销）
//    baseAlpha      滑块白底不透明度（玻璃质感用 0.30，其余 1.0）
//    stroke*        滑块外圈细线；hasStroke=NO 表示不描边
//    drawTrack/drawKnob  绘制函数

typedef struct {
    NSInteger ident;
    const char *name;
    const char *summary;
    uint32_t accentRGB;
    uint32_t offRGB;
    uint32_t onRGB;
    CGFloat  knobScale;
    BOOL     hasShadow;
    CGFloat  shadowY;
    CGFloat  shadowBlur;
    CGFloat  shadowAlpha;
    uint32_t shadowRGB;
    CGFloat  baseAlpha;
    BOOL     hasStroke;
    uint32_t strokeOnRGB;
    uint32_t strokeOffRGB;
    CGFloat  strokeOnAlpha;
    CGFloat  strokeOffAlpha;
    /// 滑块绘制不裁到 22pt 圆。碗中星野的耳朵伸到白盘之外，裁圆会把耳尖
    /// 削平；其余主题的图案都在白盘里，默认 NO，行为不变。
    BOOL     knobOverflow;
    void (*drawTrack)(CGContextRef, CGRect, BOOL);
    void (*drawKnob)(CGContextRef, CGRect, BOOL);
} LKSThemeEntry;

static const LKSThemeEntry kLKSThemeTable[] = {
    // ── 0 写轮眼
    { .ident = LKSThemeSharingan, .name = "写轮眼",
      .summary = "灰色轨道与三勾玉滑块，低调中带一点锋芒",
      .accentRGB = 0x8FA8BD, .offRGB = 0x8A8A8A, .onRGB = 0x7391A8,
      .knobScale = 0.82,
      .hasShadow = YES, .shadowY = 0.7, .shadowBlur = 1.6,
      .shadowAlpha = 0.26, .shadowRGB = 0x000000,
      .baseAlpha = 1.0,
      .hasStroke = YES, .strokeOnRGB = 0xEAF3FA, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.42, .strokeOffAlpha = 0.30,
      .drawTrack = LKSDrawSharinganTrack, .drawKnob = LKSDrawSharinganKnob },

    // ── 1 日月星辰
    { .ident = LKSThemeCelestial, .name = "日月星辰",
      .summary = "深蓝夜空与暖金光环，安静而温柔",
      .accentRGB = 0x4C93FF, .offRGB = 0x1C1F3B, .onRGB = 0x3B4A8A,
      .knobScale = 0.984,
      .hasShadow = YES, .shadowY = 0.9, .shadowBlur = 1.9,
      .shadowAlpha = 0.34, .shadowRGB = 0x000000,
      .baseAlpha = 1.0,
      // 太阳球自己已经画了 1.8pt 的金环，外面再套一圈 34% 白线会压在金环上，
      // 金色被冲淡成「白里透金」的一道杂色；满月那边也会多一圈白。
      // 这一行关掉后，球的边界完全交给绘制函数自己控制。
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .drawTrack = LKSDrawCelestialTrack, .drawKnob = LKSDrawCelestialKnob },

    // ── 2 清晰条纹
    //    2.8.0 换色：轨道改成参考图的鼠尾草绿，球改成「灰绿环 + 白心」，
    //    三道白条不变。关态压深两档，仍旧一眼能看出开合。
    { .ident = LKSThemeStripes, .name = "清晰条纹",
      .summary = "宽幅玻璃斜带，清爽而有层次",
      .accentRGB = 0xB2B9AD, .offRGB = 0x858C81, .onRGB = 0xB2B9AD,
      .knobScale = 0.90,
      .hasShadow = YES, .shadowY = 0.75, .shadowBlur = 1.6,
      .shadowAlpha = 0.22, .shadowRGB = 0x2E3A2A,
      .baseAlpha = 1.0,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .drawTrack = LKSDrawStripeTrack, .drawKnob = LKSDrawStripeKnob },

    // ── 3 鲸鱼
    { .ident = LKSThemeWhale, .name = "鲸鱼",
      .summary = "深海蓝与跃出水面小鲸鱼",
      .accentRGB = 0x087E9B, .offRGB = 0xC4E3EB, .onRGB = 0x086B8C,
      .knobScale = 0.984,
      .hasShadow = YES, .shadowY = 0.9, .shadowBlur = 1.9,
      .shadowAlpha = 0.34, .shadowRGB = 0x000000,
      .baseAlpha = 1.0,
      .hasStroke = YES, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.34, .strokeOffAlpha = 0.34,
      .drawTrack = LKSDrawWhaleTrack, .drawKnob = LKSDrawWhaleKnob },

    // ── 4 半透简约
    { .ident = LKSThemeGlass, .name = "半透简约",
      .summary = "半透色块与牙齿凹口，圆润洁净、温润纯粹",
      .accentRGB = 0xB9C6C0, .offRGB = 0xD18A8D, .onRGB = 0xA6BE7F,
      .knobScale = 0.733,
      .hasShadow = YES, .shadowY = 0.6, .shadowBlur = 1.7,
      .shadowAlpha = 0.26, .shadowRGB = 0x6E4A4C,
      .baseAlpha = 1.0,
      .hasStroke = YES, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.16, .strokeOffAlpha = 0.16,
      .drawTrack = LKSDrawGlassTrack, .drawKnob = LKSDrawGlassKnob },

    // ── 5 晴云星月
    //    扁平插画风：不投影、不描边。月牙的咬口靠 clear 擦出来，
    //    外面再套一圈线会把「圆」的轮廓重新勾出来。
    { .ident = LKSThemeClearSky, .name = "晴云星月",
      .summary = "白天有云、夜里有星，一颗白珠从圆变成弯月",
      .accentRGB = 0x5B34FF, .offRGB = 0xFF5034, .onRGB = 0x380DFF,
      .knobScale = 0.781,
      .hasShadow = NO, .shadowY = 0.0, .shadowBlur = 0.0,
      .shadowAlpha = 0.0, .shadowRGB = 0x000000,
      .baseAlpha = 1.0,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .drawTrack = LKSDrawClearSkyTrack, .drawKnob = LKSDrawClearSkyKnob },

    // ── 6 昼夜琉璃
    //    玻璃球：白底只铺 0.30，其余由 LKSDrawLiquidKnob 的渐变补齐；
    //    与轨道等高（1.091），不描边，全靠投影分层。
    { .ident = LKSThemeLiquid, .name = "昼夜琉璃",
      .summary = "琥珀日色与琉璃夜色，玻璃珠划过时光随形变",
      .accentRGB = 0xF2B31A, .offRGB = 0xFBC744, .onRGB = 0x6530BB,
      .knobScale = 1.091,
      .hasShadow = YES, .shadowY = 0.55, .shadowBlur = 1.05,
      .shadowAlpha = 0.26, .shadowRGB = 0x34200E,
      .baseAlpha = 0.30,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .drawTrack = LKSDrawLiquidTrack, .drawKnob = LKSDrawLiquidKnob },

    // ── 7 星海鲸歌
    //    扁平插画风：绿海 + 浅绿小鲸 + 白星，关态是月光白 + 黄弧 + 粉线稿。
    //    鲸鱼与星芒都画在轨道上，滑块只负责那颗深绿玻璃球；
    //    0.86 是按「球视觉直径 24.4pt」反推的纹理边长系数（24/22 换算）。
    { .ident = LKSThemeWhaleSong, .name = "星海鲸歌",
      .summary = "星空落在鲸背上，绿意随潮汐亮起",
      .accentRGB = 0xB2B9AD, .offRGB = 0xF4F5F4, .onRGB = 0xB2B9AD,
      .knobScale = 0.984,
      .hasShadow = YES, .shadowY = 0.65, .shadowBlur = 1.8,
      .shadowAlpha = 0.26, .shadowRGB = 0x0A3A1C,
      .baseAlpha = 1.0,
      .hasStroke = YES, .strokeOnRGB = 0x737D6D, .strokeOffRGB = 0x787878,
      .strokeOnAlpha = 0.50, .strokeOffAlpha = 0.80,
      .drawTrack = LKSDrawWhaleSongTrack, .drawKnob = LKSDrawWhaleSongKnob },

    // ── 8 晨昏云镜
    //    参考 Liquid Glass 动效：球比轨道高（1.25），外面一层亮玻璃壳、
    //    里面实心内芯；开态深紫夜空 + 粉月牙，关态宝石蓝 + 太阳白云。
    //    文字 Light / Dark 直接烘焙进轨道纹理，随状态换边。
    { .ident = LKSThemeCloudMirror, .name = "晨昏云镜",
      .summary = "一颗玻璃珠里装着太阳与月亮，亮起时天色翻转",
      .accentRGB = 0x1C5DF6, .offRGB = 0x1C5DF6, .onRGB = 0x241040,
      .knobScale = 1.16,
      .hasShadow = YES, .shadowY = 0.9, .shadowBlur = 1.6,
      .shadowAlpha = 0.30, .shadowRGB = 0x0B1A3C,
      .baseAlpha = 1.0,
      // 玻璃壳的高光和厚边都画在绘制函数里，外面再套一圈白线会糊掉壳的层次。
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .drawTrack = LKSDrawCloudMirrorTrack, .drawKnob = LKSDrawCloudMirrorKnob },

    // ── 9 霓虹呼吸
    //    参考视频：纯黑胶囊 + 高斯模糊发光球，球心极亮、边缘散开；
    //    开态青绿、关态琥珀，文字贴在球的对侧。
    //    球是横向椭圆（1.03 的纹理边长让球宽约 29pt、高约 26pt），
    //    发光体本身没有硬边，所以不投影、不描白线。
    { .ident = LKSThemeNeonBreath, .name = "霓虹呼吸",
      .summary = "黑夜里一颗会呼吸的荧光球，亮起是青绿，熄灭是琥珀",
      .accentRGB = 0x18FA6C, .offRGB = 0xFFA005, .onRGB = 0x12F660,
      .knobScale = 1.07,
      .hasShadow = NO, .shadowY = 0.0, .shadowBlur = 0.0,
      .shadowAlpha = 0.0, .shadowRGB = 0x000000,
      .baseAlpha = 0.0,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .drawTrack = LKSDrawNeonTrack, .drawKnob = LKSDrawNeonKnob },

    // ── 10 流光琥珀
    //    参考视频里的 Work / Sleep 双主题合成一个开关：关态月夜紫玻璃 +
    //    月牙 + SLEEP，开态琥珀流光 + 人像 + WORK。玻璃壳、折射环、
    //    上缘反光与霓虹呼吸同一套语言，深浅两套端点各自独立。
    //    球是标准液态玻璃球（1.07 让球直径约 24pt），不描白线、投影很淡。
    { .ident = LKSThemeLiquidAmber, .name = "流光琥珀",
      .summary = "月夜紫玻璃里藏着一弯月，亮起时化成一片琥珀流光",
      .accentRGB = 0xFFB020, .offRGB = 0x8468FF, .onRGB = 0xFFB020,
      .knobScale = 0.93,
      .hasShadow = NO, .shadowY = 0.0, .shadowBlur = 0.0,
      .shadowAlpha = 0.0, .shadowRGB = 0x000000,
      .baseAlpha = 0.0,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .drawTrack = LKSDrawAmberTrack, .drawKnob = LKSDrawAmberKnob },

    // ── 11 碗中星野
    //    实机录屏 1:1：关态灰碗里缩着一颗深蓝圆顶，开态整只探出来，
    //    轨道从灰翻成雾蓝、白点换成星芒。滑块开了 knobOverflow，
    //    耳朵才不会被 22pt 圆裁掉；白盘自带投影，hasShadow 因此关掉。
    { .ident = LKSThemePikaBowl, .name = "碗中星野",
      .summary = "一只圆脸小兽蹲在灰碗里打盹，亮起时轨道里落满星子",
      .accentRGB = 0x86ABC4, .offRGB = 0xCFCCCF, .onRGB = 0xC7D9E4,
      .knobScale = 0.81,
      .hasShadow = NO, .shadowY = 0.0, .shadowBlur = 0.0,
      .shadowAlpha = 0.0, .shadowRGB = 0x000000,
      .baseAlpha = 0.0,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .knobOverflow = YES,
      .drawTrack = LKSDrawPikaTrack, .drawKnob = LKSDrawPikaKnob },

    // ── 12 晴雨凝珠
    //    参考稿是一颗会发光的玻璃胶囊：球那一端被照亮、字在另一端。
    //    两态靠「球换边 + 字换边 + 冷暖对调」表达，换边那一下由注入层
    //    的 Q 弹动效负责；球比轨道高，所以开了 knobOverflow。
    { .ident = LKSThemeGlassWeather, .name = "晴雨凝珠",
      .summary = "雨天是冷蓝，晴天是暖橙，玻璃珠里装着一整天的天气",
      .accentRGB = 0xE2761B, .offRGB = 0x0B3450, .onRGB = 0xE2761B,
      .knobScale = 1.08,
      .hasShadow = NO, .shadowY = 0.0, .shadowBlur = 0.0,
      .shadowAlpha = 0.0, .shadowRGB = 0x000000,
      .baseAlpha = 0.0,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .knobOverflow = YES,
      .drawTrack = LKSDrawWeatherTrack, .drawKnob = LKSDrawWeatherKnob },

    // ── 13 写轮眼 · 半透
    //    参考稿的 1:1 重制：粉红半透轨道 + 白 C 环 + 八角花盘 + 三勾玉。
    //    2 号位那颗眼睛是 35% 白的圆盘，直接透出轨道色，所以 baseAlpha 为 0
    //    （不要 LKSMakeKnob 再垫一层实心白底），投影和描边也都关掉。
    //    勾玉走独立的 lks.tomoe 层，两态恒定慢转 —— 关掉时轮眼仍在动。
    { .ident = LKSThemeSharinganGlass, .name = "写轮眼 · 半透",
      .summary = "半透的粉红轨道里一只眼睛，关掉也还在慢慢转",
      .accentRGB = 0xE07D80, .offRGB = 0x8E8E93, .onRGB = 0xE07D80,
      // 3.7.1：0.89 让 22pt 的球缩到 19.6pt，勾玉跟着小一圈。
      // 参考稿里眼球占轨道高 8 成，1.05 才够。
      .knobScale = 1.05,
      .hasShadow = NO, .shadowY = 0.0, .shadowBlur = 0.0,
      .shadowAlpha = 0.0, .shadowRGB = 0x000000,
      .baseAlpha = 0.0,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .drawTrack = LKSDrawSharinganGlassTrack,
      .drawKnob = LKSDrawSharinganGlassKnob },

    // ── 14 月夜 · 中秋
    //    白胶囊里一片深蓝夜空 + 一轮几乎顶满高度的满月。
    //    baseAlpha 为 0：月球自带明暗，再垫一层实心白底会把球缘压成白边。
    //    knobScale 0.79 让球直径落在 23.7pt（轨道高的 76.8%），
    //    自转交给 lks.moon 的两张滚动贴图，两态都在转。
    { .ident = LKSThemeMidAutumn, .name = "月夜 · 中秋",
      .summary = "深蓝夜空里一轮缓慢自转的满月，关掉也还亮着",
      .accentRGB = 0x2C4C8A, .offRGB = 0x0A1122, .onRGB = 0x1B2F63,
      .knobScale = 0.79,
      .hasShadow = NO, .shadowY = 0.0, .shadowBlur = 0.0,
      .shadowAlpha = 0.0, .shadowRGB = 0x000000,
      .baseAlpha = 0.0,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .knobOverflow = YES,
      .drawTrack = LKSDrawMidAutumnTrack, .drawKnob = LKSDrawMidAutumnKnob },

    // ── 15 星轨漫游
    //    参考视频：只有描边的胶囊 + 一颗哑光蓝球，球周围三条倾斜轨道，
    //    一颗小卫星沿最外那条公转。轨道（42 秒）与卫星（7 秒）都在注入层，
    //    纹理只画描边和球 —— 这样轨道能从球后面穿过去、卫星绕到背面被挡住。
    //    knobScale 0.774 = 24/31：纹理里球径 22/24，落到 31pt 轨道上正好 22pt。
    { .ident = LKSThemeOrbit, .name = "星轨漫游",
      .summary = "一颗哑光蓝球，拖着三条轨道在胶囊里慢慢转",
      .accentRGB = 0x93B1F2, .offRGB = 0x6A6D75, .onRGB = 0xB6BECD,
      .knobScale = 0.774,
      .hasShadow = YES, .shadowY = 0.85, .shadowBlur = 1.3,
      .shadowAlpha = 0.24, .shadowRGB = 0x101422,
      .baseAlpha = 1.0,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .drawTrack = LKSDrawOrbitTrack, .drawKnob = LKSDrawOrbitKnob },

    // ── 16 日蚀
    //    深棕玻璃胶囊里一颗线稿太阳、一弯暖白月牙；一颗香槟色细圆环
    //    （直径 26.4pt）停在月亮上。打开时换成暖米色，圆环缓缓滑到太阳
    //    一侧并亮起 —— 滑行由注入层的慢速缓动负责，底色与日月在中段交叉。
    //    圆环内部必须透出底下的图标，所以 baseAlpha 为 0、不描边、不烘投影：
    //    圆环本身画在 24pt 纹理里，开态的环外亮晕改由 knob layer 的 shadow 做。
    //    knobScale 0.928：31 × 0.928 × 22/24 ≈ 26.4pt，正是参考稿的比例。
    { .ident = LKSThemeEclipse, .name = "日蚀",
      .summary = "香槟色圆环缓缓滑过日月，像日蚀一样慢慢吞住光",
      .accentRGB = 0xD8C7A6, .offRGB = 0x2B241F, .onRGB = 0xC9BBAA,
      .knobScale = 0.928,
      .hasShadow = NO, .shadowY = 0.0, .shadowBlur = 0.0,
      .shadowAlpha = 0.0, .shadowRGB = 0x000000,
      .baseAlpha = 0.0,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .drawTrack = LKSDrawEclipseTrack, .drawKnob = LKSDrawEclipseKnob },

    // ── 17 霓虹流光
    //    来自预览视频 01：深黑胶囊，关态只有一点内凹的暗光；开态沿边缘亮起
    //    一圈蓝→紫→粉→橙的霓虹描边（带一层低透明宽描边当光晕），白玻璃球。
    { .ident = LKSThemeNeonGlow, .name = "霓虹流光",
      .summary = "深黑胶囊亮起一圈彩色霓虹流光，白玻璃球轻快滑过",
      .accentRGB = 0x7A5CFF, .offRGB = 0x0C0C10, .onRGB = 0x17171C,
      .knobScale = 0.88,
      .hasShadow = YES, .shadowY = 0.8, .shadowBlur = 1.8,
      .shadowAlpha = 0.35, .shadowRGB = 0x000000,
      .baseAlpha = 1.0,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .drawTrack = LKSDrawNeonGlowTrack, .drawKnob = LKSDrawNeonGlowKnob },

    // ── 18 昼夜模式
    //    来自预览视频 02：关态深蓝灰轨道 + 左下冷蓝环境光，圆角方形推钮里
    //    是月牙 + 底部青色光条；开态整条转暖白，推钮变白、图标换成太阳。
    //    推钮是圆角方形，knobOverflow 必须开，否则四角会被 22pt 圆裁掉。
    { .ident = LKSThemeDayNight, .name = "昼夜模式",
      .summary = "深蓝夜色与暖白晨光之间切换，月亮图标换成太阳",
      .accentRGB = 0x5EC8FF, .offRGB = 0x1D2230, .onRGB = 0xDCD8D0,
      .knobScale = 0.92,
      .hasShadow = NO, .shadowY = 0.0, .shadowBlur = 0.0,
      .shadowAlpha = 0.0, .shadowRGB = 0x000000,
      .baseAlpha = 0.0,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .knobOverflow = YES,
      .drawTrack = LKSDrawDayNightTrack, .drawKnob = LKSDrawDayNightKnob },

    // ── 19 网络状态
    //    来自预览视频 03：深黑胶囊 + 彩色描边环 + 白玻璃地球球。
    //    关态（Offline）红色警示环、球在左、字在右；开态（Online）青绿环、
    //    球在右、字在左 —— 字与球各占一侧，换态时两者一起换边。
    { .ident = LKSThemeNetStatus, .name = "网络状态",
      .summary = "一颗玻璃地球在胶囊里换边，离线红色警示、在线青绿流光",
      .accentRGB = 0x12D6A0, .offRGB = 0x08080B, .onRGB = 0x141418,
      .knobScale = 0.90,
      .hasShadow = YES, .shadowY = 0.7, .shadowBlur = 1.6,
      .shadowAlpha = 0.40, .shadowRGB = 0x000000,
      .baseAlpha = 1.0,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .drawTrack = LKSDrawNetStatusTrack, .drawKnob = LKSDrawNetStatusKnob },

    // ── 20 昼夜场景
    //    来自预览视频 04：整条胶囊本身是一幅小场景 —— 关态深蓝夜空、星点、
    //    月牙、暗色山丘与小屋；开态蓝天暖阳、白云、绿丘、橙顶小屋。
    //    旋钮是一颗半透玻璃球，透出底下的场景；baseAlpha 必须为 0。
    { .ident = LKSThemeScene, .name = "昼夜场景",
      .summary = "胶囊里装着一整幅夜景，打开后天亮成蓝天绿野",
      .accentRGB = 0x5BB8E8, .offRGB = 0x0B1636, .onRGB = 0x5BB8E8,
      .knobScale = 0.92,
      .hasShadow = NO, .shadowY = 0.0, .shadowBlur = 0.0,
      .shadowAlpha = 0.0, .shadowRGB = 0x000000,
      .baseAlpha = 0.0,
      .hasStroke = NO, .strokeOnRGB = 0xFFFFFF, .strokeOffRGB = 0xFFFFFF,
      .strokeOnAlpha = 0.0, .strokeOffAlpha = 0.0,
      .drawTrack = LKSDrawSceneTrack, .drawKnob = LKSDrawSceneKnob },
};

static const NSUInteger kLKSThemeTableCount =
    sizeof(kLKSThemeTable) / sizeof(kLKSThemeTable[0]);

/// 按编号查表。找不到返回 NULL，所有调用点都按「不存在」处理，绝不越界。
static const LKSThemeEntry *LKSThemeEntryFor(NSInteger theme) {
    for (NSUInteger i = 0; i < kLKSThemeTableCount; i++) {
        if (kLKSThemeTable[i].ident == theme) return &kLKSThemeTable[i];
    }
    return NULL;
}

static UIImage *LKSMakeTrack(LKSTheme theme, BOOL on, BOOL rtl) {
    // 5.1.0：三主题（日月星辰 / 鲸鱼 / 星海鲸歌）改用离线渲染的整幅底图，
    // 与预览页逐像素一致；会动的元素作为精灵在注入层叠加（LKSThemeFX）。
    if (LKSFXThemeUsesAssets(theme)) {
        return LKSFXSceneBaseImage(theme, on, rtl);
    }
    const LKSThemeEntry *entry = LKSThemeEntryFor(theme);
    if (!entry || !entry->drawTrack) return nil;
    // 1.9.0：opaque 改成 NO。轨道现在要按胶囊圆角裁切，圆角之外必须
    // 是透明的；用不透明上下文的话那块会被填成黑色，开关四个角会发黑。
    return LKSRenderImage(kLKSTrackSize, NO, kLKSScale, ^(CGContextRef ctx) {
        CGRect rect = CGRectMake(0, 0, kLKSTrackSize.width, kLKSTrackSize.height);

        if (rtl) {
            CGContextTranslateCTM(ctx, kLKSTrackSize.width, 0);
            CGContextScaleCTM(ctx, -1, 1);
        }

        // 圆角裁切放进纹理本身，运行时就不用给 overlay 设 masksToBounds，
        // 滑块因此不会被层裁切啃掉左右两端。
        UIBezierPath *capsule =
            [UIBezierPath bezierPathWithRoundedRect:rect
                                       cornerRadius:kLKSTrackSize.height / 2.0];
        CGContextSaveGState(ctx);
        [capsule addClip];

        entry->drawTrack(ctx, rect, on);

        CGContextRestoreGState(ctx);
    });
}

static UIImage *LKSMakeKnob(LKSTheme theme, BOOL on) {
    // 5.1.0：三主题的新滑块（球面高光/内阴影/外发光全部烘焙进贴图）。
    if (LKSFXThemeUsesAssets(theme)) {
        return LKSFXKnobImage(theme, on);
    }
    const LKSThemeEntry *entry = LKSThemeEntryFor(theme);
    if (!entry || !entry->drawKnob) return nil;
    return LKSRenderImage(kLKSKnobSize, NO, kLKSScale, ^(CGContextRef ctx) {
        CGRect circle = CGRectMake(1, 1, 22, 22);

        // 投影烘焙进纹理，运行时就不需要给每个滑块开 shadow（那是一笔真实的
        // 离屏合成开销，一屏十几个开关会明显拖慢滚动）。
        CGContextSaveGState(ctx);
        if (entry->hasShadow) {
            CGContextSetShadowWithColor(ctx,
                CGSizeMake(0, entry->shadowY), entry->shadowBlur,
                LKSColor(entry->shadowRGB, entry->shadowAlpha).CGColor);
        }
        CGContextSetFillColorWithColor(ctx,
            [UIColor colorWithWhite:1.0 alpha:entry->baseAlpha].CGColor);
        CGContextFillEllipseInRect(ctx, circle);
        CGContextRestoreGState(ctx);

        CGContextSaveGState(ctx);
        if (!entry->knobOverflow) {
            UIBezierPath *clip = [UIBezierPath bezierPathWithOvalInRect:circle];
            [clip addClip];
        }
        entry->drawKnob(ctx, circle, on);
        CGContextRestoreGState(ctx);

        if (entry->hasStroke) {
            LKSStrokeOval(ctx, CGRectInset(circle, 0.45, 0.45),
                          on ? entry->strokeOnRGB : entry->strokeOffRGB,
                          on ? entry->strokeOnAlpha : entry->strokeOffAlpha,
                          0.6);
        }
    });
}

#pragma mark - 写轮眼勾玉（24 x 24 坐标，仅供设置页的装饰层预览使用）

/// 三个逗号勾玉的填充路径。注入层里勾玉已经烘焙进滑块纹理，
/// 这个接口留给设置页预览：想单独给勾玉加动画时可以直接用。
static UIBezierPath *LKSTomoePath24(void) {
    UIBezierPath *path = [UIBezierPath bezierPath];
    for (int i = 0; i < 3; i++) {
        CGFloat a = -M_PI_2 + i * 2 * M_PI / 3;
        [path appendPath:LKSTomoeTailPath(12, 12, kSharinganTomoeOrbit, kSharinganTomoeHead,
                                          a, kSharinganTomoeSweep,
                                          kSharinganTomoeIn, kSharinganTomoeTaper)];
        [path appendPath:[UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(12 + cos(a) * kSharinganTomoeOrbit - kSharinganTomoeHead,
                       12 + sin(a) * kSharinganTomoeOrbit - kSharinganTomoeHead,
                       kSharinganTomoeHead * 2, kSharinganTomoeHead * 2)]];
    }
    // 中心白点也必须跟着转，否则视觉重心会固定在底盘上。
    [path appendPath:[UIBezierPath bezierPathWithOvalInRect:
        CGRectMake(12 - kSharinganPupilR, 12 - kSharinganPupilR,
                   kSharinganPupilR * 2, kSharinganPupilR * 2)]];
    return path;
}

/// 写轮眼·半透的勾玉：比 0 号写轮眼更靠内、头更小。
/// 参考稿里勾玉轨道半径 5.7 / 头半径 2.3（相对外圈 12.48），换成 24 坐标的
/// 11 半径就是 5.02 / 2.03；0 号写轮眼用的是 6.45 / 2.40，套到这套半透眼白上
/// 会顶到盘子边缘。勾玉尾的参数保持与 0 号一致，形状语言统一。
static UIBezierPath *LKSGlassTomoePath24(void) {
    // 3.7.1：头半径 2.05 → 2.55，尾巴扫过 1.20 → 1.55rad，收细幂 1.15 → 0.90。
    // 原来尾巴在 s=0.5 处就细没了，三个勾玉看着像三滴水；加长加粗之后
    // 才在 19.6pt 的球上留下「勾」的形状。中心那颗 2.45 的白点直接删掉 ——
    // 它比勾玉头还大，视觉重心全被它抓住，是「不像写轮眼」的第二个原因。
    CGFloat const orbit = 5.40;
    CGFloat const head  = 2.55;
    UIBezierPath *path = [UIBezierPath bezierPath];
    for (int i = 0; i < 3; i++) {
        CGFloat a = -M_PI_2 + i * 2 * M_PI / 3;
        [path appendPath:LKSTomoeTailPath(12, 12, orbit, head,
                                          a, 1.55, 0.30, 0.90)];
        [path appendPath:[UIBezierPath bezierPathWithOvalInRect:
            CGRectMake(12 + cos(a) * orbit - head,
                       12 + sin(a) * orbit - head,
                       head * 2, head * 2)]];
    }
    return path;
}

#pragma mark - 对外接口

@implementation LKSThemeRenderer

+ (void)initialize {
    if (self != [LKSThemeRenderer class]) return;
    gLKSTrack   = [NSMutableDictionary dictionary];
    gLKSKnob    = [NSMutableDictionary dictionary];
    gLKSPreview = [NSMutableDictionary dictionary];
    gLKSStripeBare = [NSMutableDictionary dictionary];
    gLKSStripeBar  = [NSMutableDictionary dictionary];
}

+ (void)setNeonLightAppearance:(BOOL)light {
    gLKSNeonLight = light;
}

+ (NSUInteger)themeCount { return kLKSThemeTableCount; }

+ (BOOL)isValidTheme:(NSInteger)theme { return LKSThemeEntryFor(theme) != NULL; }

+ (LKSTheme)themeAtIndex:(NSUInteger)index {
    if (index >= kLKSThemeTableCount) return LKSThemeNone;
    return (LKSTheme)kLKSThemeTable[index].ident;
}

+ (NSString *)nameForTheme:(LKSTheme)theme {
    const LKSThemeEntry *entry = LKSThemeEntryFor(theme);
    return entry ? [NSString stringWithUTF8String:entry->name] : @"未选择";
}

+ (NSString *)detailForTheme:(LKSTheme)theme {
    const LKSThemeEntry *entry = LKSThemeEntryFor(theme);
    return entry ? [NSString stringWithUTF8String:entry->summary] : @"尚未选择主题";
}

+ (UIColor *)accentColorForTheme:(LKSTheme)theme {
    const LKSThemeEntry *entry = LKSThemeEntryFor(theme);
    return entry ? LKSColor(entry->accentRGB, 1.0) : [UIColor systemGrayColor];
}

+ (CGFloat)knobScaleForTheme:(LKSTheme)theme {
    const LKSThemeEntry *entry = LKSThemeEntryFor(theme);
    return entry ? entry->knobScale : 0.82;
}

+ (UIColor *)fallbackColorForTheme:(LKSTheme)theme on:(BOOL)on {
    const LKSThemeEntry *entry = LKSThemeEntryFor(theme);
    if (!entry) return [UIColor systemGrayColor];
    return LKSColor(on ? entry->onRGB : entry->offRGB, 1.0);
}

+ (UIColor *)backingColorForTheme:(LKSTheme)theme on:(BOOL)on {
    // 只有半透简约需要，也只有在它身上安全：轨道是整块纯色，
    // 注册表里的 onRGB/offRGB 就是边缘的准确颜色，垫上去看不出接缝。
    // 渐变主题（鲸鱼、星海鲸歌…）的边缘色和代表色差一截，垫一层反而会在
    // 圆角外显出一圈色差，所以这里只认这一个主题。
    // 月夜·中秋整条是白胶囊，圆角外的抗锯齿一旦露出系统轨道的蓝/绿，
    // 白边就会镶一圈脏描边 —— 白底最容易显这个。轨道两端同色，纯色够用。
    if (theme == LKSThemeMidAutumn) return LKSColor(0xFFFFFF, 1.0);
    if (theme != LKSThemeGlass) return nil;
    const LKSThemeEntry *entry = LKSThemeEntryFor(theme);
    if (!entry) return nil;
    // 半透明轨道（baseAlpha 0.30）必须透出下面的内容，垫不透明色会毁掉玻璃感。
    if (entry->baseAlpha < 0.999) return nil;
    return LKSColor(on ? entry->onRGB : entry->offRGB, 1.0);
}

+ (NSArray<UIColor *> *)backingGradientForTheme:(LKSTheme)theme on:(BOOL)on {
    // 2.8.1：昼夜琉璃开态的系统轨道是绿色，纹理上下边缘的抗锯齿半透明，
    // 绿会从胶囊上下边透出来一条细线。关态底色偏亮看不出来，开态的深色
    // 背景上就成了明显的绿边。衬底用同一条垂直渐变，圆角与上下边都能
    // 严丝合缝地盖住，不留色差。
    if (theme == LKSThemeLiquid) {
        uint32_t top = 0, bottom = 0;
        LKSLiquidTrackColors(on, &top, &bottom);
        return @[LKSColor(top, 1.0), LKSColor(bottom, 1.0)];
    }
    // 晴云星月同一个毛病，只是它开态是靛蓝、关态是橙红：开态透出系统轨道的
    // 绿，在靛蓝上是一条青绿细线；关态透出系统灰，让橙边发脏。
    // 两种状态都垫同端点渐变。
    if (theme == LKSThemeClearSky) {
        uint32_t top = 0, bottom = 0;
        LKSClearSkyTrackColors(on, &top, &bottom);
        return @[LKSColor(top, 1.0), LKSColor(bottom, 1.0)];
    }
    // 霓虹呼吸是整条深色渐变，圆角外一旦露出系统轨道的蓝/绿，
    // 黑胶囊边上就会多一圈彩色描边；垫同端点渐变即可完全盖住。
    if (theme == LKSThemeNeonBreath) {
        uint32_t top = 0, bottom = 0;
        LKSNeonTrackColors(on, &top, &bottom);
        return @[LKSColor(top, 1.0), LKSColor(bottom, 1.0)];
    }
    // 流光琥珀同样是整条半透明玻璃渐变，圆角外露出系统蓝/绿就是一圈脏边。
    if (theme == LKSThemeLiquidAmber) {
        uint32_t top = 0, bottom = 0;
        LKSAmberTrackColors(on, &top, &bottom);
        return @[LKSColor(top, 1.0), LKSColor(bottom, 1.0)];
    }
    // 晴雨凝珠整条压到近黑，圆角外露出一点系统蓝/绿就是一圈脏边。
    if (theme == LKSThemeGlassWeather) {
        LKSWeatherTone tone = LKSWeatherToneFor(on);
        return @[LKSColor(tone.deep, 1.0), LKSColor(tone.mid, 1.0)];
    }
    // 碗中星野也是整条三段竖直渐变，圆角外透出系统蓝/绿会有一圈脏边。
    if (theme == LKSThemePikaBowl) {
        uint32_t top = 0, mid = 0, bottom = 0;
        LKSPikaTrackColors(on, &top, &mid, &bottom);
        return @[LKSColor(top, 1.0), LKSColor(bottom, 1.0)];
    }
    // 日蚀的胶囊也是整条竖直渐变（开态夜幕深棕、关态日光暖米），圆角外
    // 必须垫同端点渐变，否则系统轨道的绿/灰会从圆角边缘透出一圈脏描边。
    if (theme == LKSThemeEclipse) {
        return on ? @[LKSColor(0x3C332B, 1.0), LKSColor(0x1A1613, 1.0)]
                  : @[LKSColor(0xC9BBAA, 1.0), LKSColor(0x988873, 1.0)];
    }
    // 17~20：全部是整条竖直渐变底，圆角外露一点系统轨道的蓝/绿就是一圈脏边。
    if (theme == LKSThemeNeonGlow) {
        return @[LKSColor(0x17171C, 1.0), LKSColor(0x0C0C10, 1.0)];
    }
    if (theme == LKSThemeDayNight) {
        return on ? @[LKSColor(0xF3F0EA, 1.0), LKSColor(0xDCD8D0, 1.0)]
                  : @[LKSColor(0x31384A, 1.0), LKSColor(0x1D2230, 1.0)];
    }
    if (theme == LKSThemeNetStatus) {
        return @[LKSColor(0x141418, 1.0), LKSColor(0x08080B, 1.0)];
    }
    if (theme == LKSThemeScene) {
        return on ? @[LKSColor(0x5BB8E8, 1.0), LKSColor(0xBFE8F7, 1.0)]
                  : @[LKSColor(0x0B1636, 1.0), LKSColor(0x24335F, 1.0)];
    }
    return nil;
}

+ (UIImage *)trackImageForTheme:(LKSTheme)theme on:(BOOL)on rtl:(BOOL)rtl {
    if (![self isValidTheme:theme]) return nil;
    // 液态玻璃主题按深浅各缓存一份玻璃壳（霓虹呼吸、流光琥珀）；
    // 星轨漫游的描边也分深浅两档，同样要各存一份。
    // 其余主题不读深浅标志，key 不变。
    // 缓存 key 统一按 8 进：低 3 位分别给 on / rtl / 深浅外观。
    // （旧版普通主题按 4 进、外观主题按 8 进，编号超过 16 后 18*4 会撞上
    //   9*8；统一成 8 进之后任意编号都不会互相覆盖。）
    BOOL appearanceAware = (theme == LKSThemeNeonBreath ||
                            theme == LKSThemeLiquidAmber ||
                            theme == LKSThemeOrbit);
    NSUInteger base = (NSUInteger)theme * 8 + ((appearanceAware && gLKSNeonLight) ? 4 : 0);
    NSNumber *key = @(base + (on ? 2 : 0) + (rtl ? 1 : 0));

    os_unfair_lock_lock(&gLKSCacheLock);
    UIImage *image = gLKSTrack[key];
    os_unfair_lock_unlock(&gLKSCacheLock);
    if (image) return image;

    image = LKSMakeTrack(theme, on, rtl);
    if (!image) return nil;

    os_unfair_lock_lock(&gLKSCacheLock);
    UIImage *cached = gLKSTrack[key];
    if (!cached) gLKSTrack[key] = image;
    else image = cached;
    os_unfair_lock_unlock(&gLKSCacheLock);
    return image;
}

/// 清晰条纹：不带三条白条的裸轨道底图（51 x 31 pt，胶囊圆角烘焙在图里）。
/// 只给切换浮层动画用：浮层把白条拆成三个独立图层，按 1→2→3 依次显形；
/// 真开关的静态纹理仍用烘焙了白条的 trackImageForTheme，两者同一套底色。
+ (nullable UIImage *)stripeBareTrackImageForOn:(BOOL)on rtl:(BOOL)rtl {
    NSNumber *key = @((on ? 2 : 0) + (rtl ? 1 : 0));
    os_unfair_lock_lock(&gLKSCacheLock);
    UIImage *image = gLKSStripeBare[key];
    os_unfair_lock_unlock(&gLKSCacheLock);
    if (image) return image;

    image = LKSRenderImage(kLKSTrackSize, NO, kLKSScale, ^(CGContextRef ctx) {
        CGRect rect = CGRectMake(0, 0, kLKSTrackSize.width, kLKSTrackSize.height);
        if (rtl) {
            CGContextTranslateCTM(ctx, kLKSTrackSize.width, 0);
            CGContextScaleCTM(ctx, -1, 1);
        }
        UIBezierPath *capsule =
            [UIBezierPath bezierPathWithRoundedRect:rect
                                       cornerRadius:kLKSTrackSize.height / 2.0];
        CGContextSaveGState(ctx);
        [capsule addClip];
        LKSStripeBase(ctx, rect, on);
        CGContextRestoreGState(ctx);
    });
    if (!image) return nil;

    os_unfair_lock_lock(&gLKSCacheLock);
    UIImage *cached = gLKSStripeBare[key];
    if (!cached) gLKSStripeBare[key] = image;
    else image = cached;
    os_unfair_lock_unlock(&gLKSCacheLock);
    return image;
}

/// 清晰条纹：单条白条贴图（index 0/1/2 = 上短 / 中中 / 下长，51 x 31 全幅透明底）。
/// 与轨道同尺寸、同一坐标系，浮层直接把 frame 设成轨道大小即可对齐；
/// 几何与 LKSDrawStripeTrack 里的三条白条逐点一致（含投影）。
+ (nullable UIImage *)stripeBarImageAtIndex:(NSInteger)index on:(BOOL)on rtl:(BOOL)rtl {
    if (index < 0 || index > 2) return nil;
    NSNumber *key = @(index * 4 + (on ? 2 : 0) + (rtl ? 1 : 0));
    os_unfair_lock_lock(&gLKSCacheLock);
    UIImage *image = gLKSStripeBar[key];
    os_unfair_lock_unlock(&gLKSCacheLock);
    if (image) return image;

    image = LKSRenderImage(kLKSTrackSize, NO, kLKSScale, ^(CGContextRef ctx) {
        if (rtl) {
            CGContextTranslateCTM(ctx, kLKSTrackSize.width, 0);
            CGContextScaleCTM(ctx, -1, 1);
        }
        CGContextSaveGState(ctx);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, 0.5), 0.9,
                                    LKSColor(0x000000, 0.12).CGColor);
        CGContextSetFillColorWithColor(ctx, LKSColor(0xFAFAFA, 0.98).CGColor);
        LKSAddStripeBar(ctx, on, (int)index);
        CGContextRestoreGState(ctx);
    });
    if (!image) return nil;

    os_unfair_lock_lock(&gLKSCacheLock);
    UIImage *cached = gLKSStripeBar[key];
    if (!cached) gLKSStripeBar[key] = image;
    else image = cached;
    os_unfair_lock_unlock(&gLKSCacheLock);
    return image;
}

+ (UIImage *)knobImageForTheme:(LKSTheme)theme on:(BOOL)on {
    if (![self isValidTheme:theme]) return nil;
    NSNumber *key = @(theme * 2 + (on ? 1 : 0));

    os_unfair_lock_lock(&gLKSCacheLock);
    UIImage *image = gLKSKnob[key];
    os_unfair_lock_unlock(&gLKSCacheLock);
    if (image) return image;

    image = LKSMakeKnob(theme, on);
    if (!image) return nil;

    os_unfair_lock_lock(&gLKSCacheLock);
    UIImage *cached = gLKSKnob[key];
    if (!cached) gLKSKnob[key] = image;
    else image = cached;
    os_unfair_lock_unlock(&gLKSCacheLock);
    return image;
}

+ (void)prewarmTheme:(LKSTheme)theme {
    if (![self isValidTheme:theme]) return;
    // 5.1.0：三主题的贴图组（6 幕底图 + 全部精灵 + 滑块）一次解码好，
    // 主线程第一次挂上时不再现场解 PNG。
    if (LKSFXThemeUsesAssets(theme)) LKSFXPreheat(theme);
    for (NSUInteger on = 0; on < 2; on++) {
        for (NSUInteger rtl = 0; rtl < 2; rtl++) {
            [self trackImageForTheme:theme on:(on != 0) rtl:(rtl != 0)];
        }
        [self knobImageForTheme:theme on:(on != 0)];
    }
    // 月夜·中秋还要多画一张自转贴图：24pt 的月面坑，主线程第一次
    // 挂 lks.moon 时才画的话，球会先亮一下再出现纹理。
    if (theme == LKSThemeMidAutumn) [self midAutumnMoonTile];
    // 液态玻璃主题的深浅两套都预画，主线程首次按系统外观取纹理时直接命中。
    if (theme == LKSThemeNeonBreath || theme == LKSThemeLiquidAmber ||
        theme == LKSThemeOrbit) {
        gLKSNeonLight = YES;
        for (NSUInteger on = 0; on < 2; on++) {
            for (NSUInteger rtl = 0; rtl < 2; rtl++) {
                [self trackImageForTheme:theme on:(on != 0) rtl:(rtl != 0)];
            }
        }
        gLKSNeonLight = NO;
    }
}

+ (UIBezierPath *)tomoePath {
    return LKSTomoePath24();
}

/// 写轮眼·半透的三勾玉，坐标系同为 24 x 24（中心 12,12）。
/// 注入层按主题选这一条：比例更靠内，才装得进 35% 白的半透眼白。
+ (UIBezierPath *)glassTomoePath {
    return LKSGlassTomoePath24();
}

+ (UIColor *)orbitRingColorForLight:(BOOL)light {
    return LKSColor(light ? 0x8A93A3 : 0xB6BECD, 1.0);
}

+ (UIImage *)midAutumnMoonTile {
#if defined(LKS_REGISTRY_ONLY)
    // 设置页预览只取整张合成图，用不到这张贴图；打这个宏时整段编掉。
    return nil;
#else
    static UIImage *tile = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        tile = LKSRenderImage(kLKSKnobSize, NO, kLKSScale, ^(CGContextRef ctx) {
            // 坑与月海都要在 x-24 / x / x+24 各画一份：贴图是横向拼接的，
            // 落在边上的斑点只画一份，接缝处就会突然断掉半个坑。
            //
            // 3.7.7：从「5 块独立小斑」改成「三片月海」。每片由 2~3 个错位
            // 椭圆叠出来，再走大模糊（LKSMidAutumnHaze）。
            // 独立小圆斑在 24pt 的球上读作一串泡泡，而且太小太淡，滚过去
            // 眼睛根本抓不住 —— 3.7.6 被反馈「球不转」就是这两条凑一起。
            // 连片的暗区有轮廓可追，位移一小段就能看出来。
            static const CGFloat kSea[9][5] = {
                //  x      y     rx    ry    alpha
                {  1.8,   8.2,  2.3,  2.8,  0.125 },
                {  6.2,  15.6,  2.6,  3.0,  0.150 },
                {  8.8,  17.0,  2.4,  2.5,  0.150 },
                { 11.0,  17.6,  1.9,  1.9,  0.140 },
                { 15.6,  10.2,  3.0,  2.4,  0.160 },
                { 17.8,   9.0,  2.3,  2.1,  0.150 },
                { 13.9,  12.2,  1.7,  1.5,  0.130 },
                { 19.8,  16.6,  1.5,  1.3,  0.140 },
                { 21.2,  18.0,  1.0,  0.9,  0.120 },
            };
            for (int i = 0; i < 9; i++) {
                for (int k = -1; k <= 1; k++) {
                    CGFloat px = kSea[i][0] + k * 24.0;
                    if (px < -9.0 || px > 33.0) continue;
                    LKSMidAutumnHaze(ctx, px, kSea[i][1],
                                     kSea[i][2], kSea[i][3], kSea[i][4]);
                }
            }
            // 一道很淡的亮环收边：月球上的第谷环形山那种放射亮斑，
            // 让滚动层在球缘渐隐之前有一点「受光」的层次。
            for (int i = 0; i < 2; i++) {
                CGFloat cx2 = (i == 0) ? 6.8 : 17.4;
                CGFloat cy2 = (i == 0) ? 21.6 : 4.4;
                for (int k = -1; k <= 1; k++) {
                    CGFloat px = cx2 + k * 24.0;
                    if (px < -5.0 || px > 29.0) continue;
                    CGContextSetLineWidth(ctx, 0.40);
                    CGContextSetLineCap(ctx, kCGLineCapRound);
                    CGContextSetStrokeColorWithColor(ctx,
                        LKSColor(0xFFF8E8, 0.10).CGColor);
                    CGContextAddArc(ctx, px, cy2, 1.55,
                                    200.0 * M_PI / 180.0, 300.0 * M_PI / 180.0, 0);
                    CGContextStrokePath(ctx);
                }
            }
        });
    });
    return tile;
#endif
}

+ (UIBezierPath *)celestialOnEffectsPath {
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path addArcWithCenter:CGPointMake(12, 12) radius:9.1
                 startAngle:-M_PI_2 endAngle:1.5 * M_PI clockwise:YES];
    UIBezierPath *star = LKSStarPath(CGPointMake(12, 2.9), 1.25, 0.52, 5);
    [path appendPath:star];
    return path;
}

+ (UIBezierPath *)celestialOffEffectsPath {
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path appendPath:LKSStarPath(CGPointMake(16.7, 6.2), 1.55, 0.64, 5)];
    [path appendPath:LKSStarPath(CGPointMake(5.9, 17.6), 1.00, 0.42, 5)];
    return path;
}

+ (UIBezierPath *)weatherSunRaysPath {
    // 日面的圆心在 24 坐标的 (9.6, 10)：knob 里写的是 cx - 2.4 / cy - 2.0，
    // 即 (12 - 2.4, 12 - 2.0)。半径 3.2，光芒从 4.1 到 5.1。
    UIBezierPath *path = [UIBezierPath bezierPath];
    CGPoint c = CGPointMake(9.6, 10.0);
    for (int i = 0; i < 8; i++) {
        CGFloat a = i * (CGFloat)M_PI / 4.0;
        // 4.0 = 3.2 + 0.8，5.6 = 3.2 + 2.4：和 LKSWeatherSun 里的长短一致。
        [path moveToPoint:CGPointMake(c.x + cos(a) * 4.0, c.y + sin(a) * 4.0)];
        [path addLineToPoint:CGPointMake(c.x + cos(a) * 5.6, c.y + sin(a) * 5.6)];
    }
    return path;
}

+ (UIBezierPath *)weatherRainDropPath {
    // 只有一条，起点在原点、向左下 1.8：注入层负责把它平移到四个落点，
    // 一条路径配四份动画，比在渲染器里排四个固定坐标更省事，
    // 也让「雨滴落在哪」这件事跟绘制代码解耦。
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:CGPointMake(0, 0)];
    [path addLineToPoint:CGPointMake(-0.55, 2.2)];
    return path;
}

+ (UIImage *)previewImageForTheme:(LKSTheme)theme {
    if (![self isValidTheme:theme]) return nil;
    NSNumber *key = @(theme);
    os_unfair_lock_lock(&gLKSCacheLock);
    UIImage *cached = gLKSPreview[key];
    os_unfair_lock_unlock(&gLKSCacheLock);
    if (cached) return cached;

    UIImage *track = [self trackImageForTheme:theme on:YES rtl:NO];
    UIImage *knob  = [self knobImageForTheme:theme on:YES];
    if (!track || !knob) return nil;

    UIGraphicsBeginImageContextWithOptions(kLKSTrackSize, NO, kLKSScale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return nil;
    }
    // 滑块图案超出白盘的主题（碗中星野的耳朵）不能裁胶囊，
    // 否则预览图里的耳尖会被圆角切掉一截；轨道纹理自己已经是圆角。
    const LKSThemeEntry *entry = LKSThemeEntryFor(theme);
    if (!entry || !entry->knobOverflow) {
        UIBezierPath *capsule = [UIBezierPath bezierPathWithRoundedRect:
            CGRectMake(0, 0, kLKSTrackSize.width, kLKSTrackSize.height) cornerRadius:15.5];
        [capsule addClip];
    }
    [track drawInRect:CGRectMake(0, 0, kLKSTrackSize.width, kLKSTrackSize.height)];

    // 与注入层共用同一个系数，避免预览和真机滑块大小不一致。
    CGFloat side = kLKSTrackSize.height * [self knobScaleForTheme:theme];
    // 预览图取的是开态纹理；日蚀的「开」呈现夜幕、圆环停在右侧罩住月亮，
    // 与注入层一致（默认的右侧位置），设置页里的预览才不会左右颠倒。
    CGFloat centerX = kLKSTrackSize.width - kLKSTrackSize.height / 2;
    [knob drawInRect:CGRectMake(centerX - side / 2,
                                (kLKSTrackSize.height - side) / 2, side, side)];

    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    os_unfair_lock_lock(&gLKSCacheLock);
    gLKSPreview[key] = image;
    os_unfair_lock_unlock(&gLKSCacheLock);
    return image;
}

+ (void)clearCache {
    os_unfair_lock_lock(&gLKSCacheLock);
    [gLKSTrack removeAllObjects];
    [gLKSKnob removeAllObjects];
    [gLKSPreview removeAllObjects];
    [gLKSStripeBare removeAllObjects];
    [gLKSStripeBar removeAllObjects];
    os_unfair_lock_unlock(&gLKSCacheLock);
}

@end
