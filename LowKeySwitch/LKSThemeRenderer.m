//
//  LKSThemeRenderer.m
//  低调开关 - 主题渲染引擎
//
//  三套主题全部由 Core Graphics 程序化绘制，不需要任何 png 素材。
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
#import <os/lock.h>
#import <objc/runtime.h>
#import <math.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static const CGSize kLKSTrackSize = { 51.0, 31.0 };
static const CGSize kLKSKnobSize  = { 24.0, 24.0 };

/// 轨道与滑块统一按 4 倍超采样绘制，尺寸缩小时不会发虚。
static const CGFloat kLKSScale = 4.0;

static UIImage *gLKSTrack[LKSThemeCount][2][2];   // [theme][on][rtl]
static UIImage *gLKSKnob[LKSThemeCount][2];       // [theme][on]
static UIImage *gLKSPreview[LKSThemeCount];

/// 缓存锁：后台线程预热写入，主线程读取。
static os_unfair_lock gLKSCacheLock = OS_UNFAIR_LOCK_INIT;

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
        CGContextDrawLinearGradient(ctx, gradient,
                                    CGPointMake(CGRectGetMidX(rect), CGRectGetMinY(rect)),
                                    CGPointMake(CGRectGetMidX(rect), CGRectGetMaxY(rect)), 0);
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

/// 沿胶囊上沿的一道内高光，让轨道看起来有厚度。
static void LKSTopSheen(CGContextRef ctx, CGRect rect, CGFloat alpha) {
    CGContextSetLineWidth(ctx, 1.1);
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1 alpha:alpha].CGColor);
    CGContextAddArc(ctx, CGRectGetMidX(rect), CGRectGetMidY(rect),
                    CGRectGetHeight(rect) / 2 - 1.8, -M_PI * 0.94, -M_PI * 0.06, 0);
    CGContextStrokePath(ctx);
}

#pragma mark - 写轮眼：几何常量（想改形状只改这一段）

// 全部按 UISwitch 的原生美术尺寸写死：
//   轨道 51 x 31，滑块 24 x 24（圆心恒在 12,12）。
static CGFloat const kSharinganArcCX    = 34.6;   // C 形描边圆心（关态朝向）
static CGFloat const kSharinganArcCY    = 15.5;
static CGFloat const kSharinganArcR     = 12.95;  // 由参考图 row31 / 顶端灰度剖面定标
static CGFloat const kSharinganArcW     = 3.70;   // 2.4.0：描边加粗，做成「粗开口环」
static CGFloat const kSharinganArcSweep = 92.0;   // 端点角度 -92° → +92°，开口朝滑块
static CGFloat const kSharinganFlowerX  = 37.0;   // 花槽中心（关态朝向）
static CGFloat const kSharinganFlowerY  = 15.5;
static CGFloat const kSharinganPetalOrbit = 4.60; // 花瓣圆心到花心的距离
static CGFloat const kSharinganPetalR     = 1.95;
static CGFloat const kSharinganFlowerR    = 3.02; // 花心圆（略小于月亮，让月牙占满花心）
static CGFloat const kSharinganMoonR      = 3.30; // 满月 / 月牙半径
static CGFloat const kSharinganFlowerAlpha = 0.40;// 花槽：纯白叠在轨道上的不透明度

static CGFloat const kSharinganTomoeOrbit = 5.05;  // 勾玉头圆心到滑块中心的距离（2.4.0 收小，给白圈留位置）
static CGFloat const kSharinganTomoeHead  = 2.10;  // 勾玉头半径
static CGFloat const kSharinganTomoeSweep = 1.30;  // 勾玉尾扫过的弧度
static CGFloat const kSharinganTomoeIn    = 0.26;  // 勾玉尾向圆心收的比例
static CGFloat const kSharinganTomoeTaper = 1.15;  // 勾玉尾收细的幂次
static CGFloat const kSharinganTomoeWidth = 0.56;  // 尾巴根部宽度 = 头半径 * 该系数
static CGFloat const kSharinganPupilR     = 1.55;  // 中心瞳（2.4.0 收小）
static CGFloat const kSharinganDiscR      = 11.65; // 白钮半径（24 坐标系，正好贴合滑块）
static CGFloat const kSharinganScleraR    = 9.15;  // 内圈眼白半径
static CGFloat const kSharinganIrisR      = 7.55;  // 虹膜盘半径（三勾玉画在它上面）

#pragma mark - 写轮眼：基础图元

static void LKSDot(CGContextRef ctx, CGFloat cx, CGFloat cy, CGFloat r, unsigned rgb, CGFloat alpha) {
    LKSOval(ctx, CGRectMake(cx - r, cy - r, r * 2, r * 2), rgb, alpha);
}

/// 五角星（points 顶点数，R 外半径，r 内半径）。
// 2.4.0：圆形内做垂直渐变（先裁圆再铺色），用来画旋钮的白圆 / 眼白 / 虹膜。
// 直接铺渐变会画到圆外，所以必须先裁。
static void LKSShadeDot(CGContextRef ctx, CGFloat cx, CGFloat cy, CGFloat r,
                        unsigned top, unsigned bottom) {
    CGContextSaveGState(ctx);
    CGContextAddEllipseInRect(ctx, CGRectMake(cx - r, cy - r, r * 2, r * 2));
    CGContextClip(ctx);
    LKSVerticalGradient(ctx, CGRectMake(cx - r, cy - r, r * 2, r * 2), top, bottom);
    CGContextRestoreGState(ctx);
}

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

#pragma mark - 三套主题的轨道

/// 写轮眼轨道：灰底渐变 + C 形白描边 + 8 瓣花槽（内嵌月牙 / 满月）+ 星点。
/// 所有装饰只按「关态朝向」画一次，on 时把整张 51x31 左右镜像 ——
/// 这样滑块换到哪一边，装饰永远精确落在另一侧，不会因为两套坐标写歪。
static void LKSDrawSharinganTrack(CGContextRef ctx, CGRect rect, BOOL on) {
    // 2.4.0：开 rgb(120,158,190) 蓝灰 / 关 rgb(120,116,120) 深灰，
    // 上下各浮动约 6% 给一点体积感。
    LKSVerticalGradient(ctx, rect, on ? 0x82A6C5 : 0x827E82,
                                  on ? 0x6E96B7 : 0x6E6A6E);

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

    // 2) 固定装饰：一颗四角星 + 上下各两颗小圆点（开 / 关同一套）
    UIBezierPath *star = LKSStarPath(CGPointMake(28.5, 7.2), 2.10, 0.50, 4);
    CGContextSetFillColorWithColor(ctx, LKSColor(kInk, 0.95).CGColor);
    CGContextAddPath(ctx, star.CGPath);
    CGContextFillPath(ctx);

    LKSDot(ctx, 23.0,  3.8, 0.98, kInk, 0.78);
    LKSDot(ctx, 26.4,  3.3, 1.06, kInk, 0.42);
    LKSDot(ctx, 23.0, 27.2, 0.98, kInk, 0.78);
    LKSDot(ctx, 26.4, 27.7, 1.06, kInk, 0.42);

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

    // 4) 空端的花心：开态是一颗白点；关态白圆挖掉偏右下的一块变成弯月
    //    （偶奇填充，镂空处透出花槽）
    if (on) {
        LKSDot(ctx, kSharinganFlowerX, kSharinganFlowerY, kSharinganMoonR - 0.45, kInk, 1.0);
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
    if (on) {
        // 白昼：浅蓝到近白的天空
        LKSVerticalGradient(ctx, rect, 0x5FB0E0, 0xD8F0FF);
        LKSGlow(ctx, CGRectGetMaxX(rect) - 9, CGRectGetMinY(rect) + 2, 26, 0xFFF3B8, 0.70);
        LKSGlow(ctx, CGRectGetMinX(rect) + 6, CGRectGetMaxY(rect) - 4, 20, 0xFFFFFF, 0.40);
        // 三团云
        LKSOval(ctx, CGRectMake(-5, 21, 24, 11), 0xFFFFFF, 0.58);
        LKSOval(ctx, CGRectMake(15, 23, 31, 10), 0xF4FCFF, 0.66);
        LKSOval(ctx, CGRectMake(27, 20, 15, 8),  0xFFFFFF, 0.44);
        LKSOval(ctx, CGRectMake(4, 25, 13, 7),   0xFFFFFF, 0.34);
    } else {
        // 夜空：深靛蓝，带一点银河的偏紫
        LKSVerticalGradient(ctx, rect, 0x0E1730, 0x1F2D5C);
        LKSGlow(ctx, CGRectGetMaxX(rect) - 11, CGRectGetMinY(rect) + 5, 26, 0x5C7BFF, 0.38);
        LKSGlow(ctx, CGRectGetMinX(rect) + 10, CGRectGetMaxY(rect) - 7, 22, 0x22305C, 0.60);
        LKSGlow(ctx, CGRectGetMidX(rect), CGRectGetMidY(rect), 30, 0x3B4E9E, 0.24);

        struct { CGFloat x, y, r, a; } dots[] = {
            { 8.0,  7.5, 0.52, 0.90}, {15.5, 21.0, 0.40, 0.55},
            {27.0,  5.5, 0.38, 0.62}, {34.5, 19.5, 0.48, 0.72},
            {43.5, 11.0, 0.34, 0.50}, {22.0, 14.5, 0.28, 0.42},
            {47.0, 22.0, 0.30, 0.38},
        };
        for (NSUInteger i = 0; i < sizeof dots / sizeof dots[0]; i++) {
            LKSOval(ctx, CGRectMake(dots[i].x - dots[i].r, dots[i].y - dots[i].r,
                                    dots[i].r * 2, dots[i].r * 2), 0xEAF1FF, dots[i].a);
        }
    }
    LKSTopSheen(ctx, rect, on ? 0.20 : 0.10);
}

static void LKSDrawStripeTrack(CGContextRef ctx, CGRect rect, BOOL on) {
    if (on) {
        LKSVerticalGradient(ctx, rect, 0x4C93FF, 0x2A62D8);
        LKSDiagonalStripes(ctx, rect, 0x8FBCFF, 0.42, 4.2, 1.15);
        LKSTopSheen(ctx, rect, 0.26);
    } else {
        LKSVerticalGradient(ctx, rect, 0xEDEFF4, 0xD6D9E1);
        LKSDiagonalStripes(ctx, rect, 0xBBC0CB, 0.55, 4.2, 1.15);
        LKSTopSheen(ctx, rect, 0.55);
    }
}

#pragma mark - 三套主题的滑块

/// 写轮眼滑块：灰色圆盘 + 更亮的内盘（镜片感）+ 三勾玉 + 中心白点。
/// 三勾玉直接烘焙进纹理，而不是交给独立的 CAShapeLayer —— 因为注入层
/// 只建 track / day / knob 三个子层，没有第四层可以放勾玉（这也是 2.0.0
/// 真机上只看得到「一只红眼、没有勾玉」的原因）。烘焙进纹理还有一个好处：
/// 滑块纹理是 24 单位被整张缩放到实际尺寸的，勾玉跟着一起缩放，比例永远对。
static void LKSDrawSharinganKnob(CGContextRef ctx, CGRect circle, BOOL on) {
    CGFloat radius = CGRectGetWidth(circle) / 2.0;
    // 24x24 设计坐标 → 实际圆半径的比例（circle 直径 22 时约 0.944）
    CGFloat u = radius / kSharinganDiscR;

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, CGRectGetMidX(circle), CGRectGetMidY(circle));
    CGContextScaleCTM(ctx, u, u);
    CGContextTranslateCTM(ctx, -12, -12);

    // 2.4.0 结构（由外到内）：
    //   白色大圆钮 → 内圈眼白 → 深色虹膜盘 → 三颗白勾玉 + 中心瞳。
    // 开 / 关是同一颗白色圆钮，只有虹膜盘随状态微调冷暖。

    // 1) 白色大圆钮：上纯白、下略压暗，避免在浅色轨道上看不出边界
    LKSShadeDot(ctx, 12, 12, kSharinganDiscR, 0xFFFFFF, 0xEFF4F8);

    // 2) 内圈眼白：比钮身暗一档，做出「眼白包住虹膜」的层次
    LKSShadeDot(ctx, 12, 12, kSharinganScleraR, 0xE8EFF6, 0xD6E1EB);

    // 3) 虹膜盘：深灰蓝；勾玉是纯白，压在深盘上才立得住
    LKSShadeDot(ctx, 12, 12, kSharinganIrisR,
                on ? 0x606D7C : 0x625E63,
                on ? 0x4A5563 : 0x4E4A4F);

    // 4) 三勾玉：头圆 + 螺旋尾，逐个填充（纯白不透明，重叠也不会镂空）
    UIColor *white = LKSColor(0xFFFFFF, 1.0);
    CGContextSetFillColorWithColor(ctx, white.CGColor);
    for (int i = 0; i < 3; i++) {
        CGFloat a = -M_PI_2 + i * 2 * M_PI / 3;
        CGContextAddPath(ctx, LKSTomoeTailPath(12, 12, kSharinganTomoeOrbit,
                                               kSharinganTomoeHead, a,
                                               kSharinganTomoeSweep,
                                               kSharinganTomoeIn,
                                               kSharinganTomoeTaper).CGPath);
        CGContextFillPath(ctx);
        CGContextSetFillColorWithColor(ctx, white.CGColor);
        LKSOval(ctx, CGRectMake(12 + cos(a) * kSharinganTomoeOrbit - kSharinganTomoeHead,
                                12 + sin(a) * kSharinganTomoeOrbit - kSharinganTomoeHead,
                                kSharinganTomoeHead * 2, kSharinganTomoeHead * 2),
                0xFFFFFF, 1.0);
    }

    // 5) 中心瞳
    LKSDot(ctx, 12, 12, kSharinganPupilR, 0xFFFFFF, 1.0);

    CGContextRestoreGState(ctx);
}

static void LKSDrawCelestialKnob(CGContextRef ctx, CGRect circle, BOOL on) {
    if (on) {
        // 太阳：暖金球，中心亮核 + 八道短射线
        LKSVerticalGradient(ctx, circle, 0xFFE7A2, 0xFFA623);
        LKSGlow(ctx, 12, 12, 11, 0xFFF8D0, 0.85);
        CGContextSetLineWidth(ctx, 0.85);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetStrokeColorWithColor(ctx, LKSColor(0xFFFDF0, 0.80).CGColor);
        for (int i = 0; i < 8; i++) {
            CGFloat angle = i * M_PI / 4;
            CGFloat inner = 6.4, outer = 9.0;
            CGContextMoveToPoint(ctx, 12 + cos(angle) * inner, 12 + sin(angle) * inner);
            CGContextAddLineToPoint(ctx, 12 + cos(angle) * outer, 12 + sin(angle) * outer);
            CGContextStrokePath(ctx);
        }
        LKSOval(ctx, CGRectMake(12 - 4.4, 12 - 4.4, 8.8, 8.8), 0xFFF6C2, 0.92);
        LKSOval(ctx, CGRectMake(9.6, 9.2, 1.7, 1.7), 0xFFFFFF, 0.85);
    } else {
        // 月亮：先画满月，再挖掉偏右的一块，剩下的就是月牙
        LKSVerticalGradient(ctx, circle, 0xF6F9FF, 0xBAC7E8);
        LKSGlow(ctx, 9, 8, 10, 0xFFFFFF, 0.55);
        CGContextSaveGState(ctx);
        CGContextSetBlendMode(ctx, kCGBlendModeDestinationOut);
        LKSOval(ctx, CGRectMake(12 - 1.2, 12 - 8.6, 12.4, 12.4), 0x000000, 1.0);
        CGContextRestoreGState(ctx);
        // 月牙内侧的一圈冷光
        LKSStrokeOval(ctx, CGRectMake(12 - 6.2, 12 - 6.2, 12.4, 12.4), 0xDCE7FF, 0.40, 0.45);
        LKSOval(ctx, CGRectMake(7.2, 8.0, 1.3, 1.3), 0xFFFFFF, 0.70);
    }
}

static void LKSDrawStripeKnob(CGContextRef ctx, CGRect circle, BOOL on) {
    LKSVerticalGradient(ctx, circle, 0xFFFFFF, on ? 0xDCE8FF : 0xE9ECF2);
    LKSGlow(ctx, 8, 5, 10, 0xFFFFFF, 0.90);
    LKSGlow(ctx, 16, 19, 10, on ? 0x7FAEFF : 0xC3C8D2, 0.34);
    LKSStrokeOval(ctx, CGRectInset(circle, 1.1, 1.1),
                  on ? 0x9FC4FF : 0xD2D7E0, 0.85, 0.55);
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

static UIImage *LKSMakeTrack(LKSTheme theme, BOOL on, BOOL rtl) {
    if (theme < 0 || theme >= LKSThemeCount) return nil;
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

        switch (theme) {
            case LKSThemeSharingan: LKSDrawSharinganTrack(ctx, rect, on); break;
            case LKSThemeCelestial: LKSDrawCelestialTrack(ctx, rect, on); break;
            case LKSThemeStripes:   LKSDrawStripeTrack(ctx, rect, on);    break;
            default: break;
        }

        CGContextRestoreGState(ctx);
    });
}

static UIImage *LKSMakeKnob(LKSTheme theme, BOOL on) {
    if (theme < 0 || theme >= LKSThemeCount) return nil;
    return LKSRenderImage(kLKSKnobSize, NO, kLKSScale, ^(CGContextRef ctx) {
        CGRect circle = CGRectMake(1, 1, 22, 22);

        // 投影烘焙进纹理，运行时就不需要给每个滑块开 shadow（那是一笔真实的
        // 离屏合成开销，一屏十几个开关会明显拖慢滚动）。
        // 写轮眼是浅灰盘，投影要比暗色主题更轻，否则边缘一圈发脏。
        CGContextSaveGState(ctx);
        if (theme == LKSThemeSharingan) {
            CGContextSetShadowWithColor(ctx, CGSizeMake(0, 0.7), 1.6, LKSColor(0x000000, 0.26).CGColor);
        } else {
            CGContextSetShadowWithColor(ctx, CGSizeMake(0, 0.9), 1.9, LKSColor(0x000000, 0.34).CGColor);
        }
        CGContextSetFillColorWithColor(ctx, [UIColor whiteColor].CGColor);
        CGContextFillEllipseInRect(ctx, circle);
        CGContextRestoreGState(ctx);

        CGContextSaveGState(ctx);
        UIBezierPath *clip = [UIBezierPath bezierPathWithOvalInRect:circle];
        [clip addClip];
        switch (theme) {
            case LKSThemeSharingan: LKSDrawSharinganKnob(ctx, circle, on); break;
            case LKSThemeCelestial: LKSDrawCelestialKnob(ctx, circle, on); break;
            case LKSThemeStripes:   LKSDrawStripeKnob(ctx, circle, on);    break;
            default: break;
        }
        CGContextRestoreGState(ctx);

        // 玻璃质感的细边
        LKSStrokeOval(ctx, CGRectInset(circle, 0.45, 0.45),
                      theme == LKSThemeSharingan ? (on ? 0xEAF3FA : 0xFFFFFF) : 0xFFFFFF,
                      theme == LKSThemeSharingan ? (on ? 0.42 : 0.30)
                                                 : (theme == LKSThemeStripes ? 0.55 : 0.34),
                      0.6);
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
    return path;
}

#pragma mark - 对外接口

@implementation LKSThemeRenderer

+ (NSUInteger)themeCount { return LKSThemeCount; }

+ (NSString *)nameForTheme:(LKSTheme)theme {
    switch (theme) {
        case LKSThemeSharingan: return @"写轮眼";
        case LKSThemeCelestial: return @"日月星辰";
        case LKSThemeStripes:   return @"清晰条纹";
        default:                return @"未选择";
    }
}

+ (NSString *)detailForTheme:(LKSTheme)theme {
    switch (theme) {
        case LKSThemeSharingan: return @"灰底三勾玉，八瓣花槽与月牙";
        case LKSThemeCelestial: return @"夜空弯月与白昼小太阳";
        case LKSThemeStripes:   return @"45 度斜纹，干净利落";
        default:                return @"尚未选择主题";
    }
}

+ (UIColor *)accentColorForTheme:(LKSTheme)theme {
    switch (theme) {
        case LKSThemeSharingan: return LKSColor(0x8FA8BD, 1.0);
        case LKSThemeCelestial: return LKSColor(0x4C93FF, 1.0);
        case LKSThemeStripes:   return LKSColor(0x3E86F7, 1.0);
        default:                return [UIColor systemGrayColor];
    }
}

+ (UIImage *)trackImageForTheme:(LKSTheme)theme on:(BOOL)on rtl:(BOOL)rtl {
    if (theme < 0 || theme >= LKSThemeCount) return nil;
    NSUInteger o = on ? 1 : 0, r = rtl ? 1 : 0;

    os_unfair_lock_lock(&gLKSCacheLock);
    UIImage *image = gLKSTrack[theme][o][r];
    os_unfair_lock_unlock(&gLKSCacheLock);
    if (image) return image;

    image = LKSMakeTrack(theme, on, rtl);
    if (!image) return nil;

    os_unfair_lock_lock(&gLKSCacheLock);
    if (!gLKSTrack[theme][o][r]) gLKSTrack[theme][o][r] = image;
    else image = gLKSTrack[theme][o][r];
    os_unfair_lock_unlock(&gLKSCacheLock);
    return image;
}

+ (UIImage *)knobImageForTheme:(LKSTheme)theme on:(BOOL)on {
    if (theme < 0 || theme >= LKSThemeCount) return nil;
    NSUInteger o = on ? 1 : 0;

    os_unfair_lock_lock(&gLKSCacheLock);
    UIImage *image = gLKSKnob[theme][o];
    os_unfair_lock_unlock(&gLKSCacheLock);
    if (image) return image;

    image = LKSMakeKnob(theme, on);
    if (!image) return nil;

    os_unfair_lock_lock(&gLKSCacheLock);
    if (!gLKSKnob[theme][o]) gLKSKnob[theme][o] = image;
    else image = gLKSKnob[theme][o];
    os_unfair_lock_unlock(&gLKSCacheLock);
    return image;
}

+ (void)prewarmTheme:(LKSTheme)theme {
    if (theme < 0 || theme >= LKSThemeCount) return;
    for (NSUInteger on = 0; on < 2; on++) {
        for (NSUInteger rtl = 0; rtl < 2; rtl++) {
            [self trackImageForTheme:theme on:(on != 0) rtl:(rtl != 0)];
        }
        [self knobImageForTheme:theme on:(on != 0)];
    }
}

+ (UIBezierPath *)tomoePath {
    return LKSTomoePath24();
}

#pragma mark - 写轮眼旋转动效（2.2.0）

// 慢转一整圈的秒数。8 秒比常见 GIF 慢很多，静止盯着看只是「微微在走」，
// 不会在列表里一屏十几个开关时抢注意力。
static NSString *const kLKSIdleSpinKey  = @"lksIdleSpin";
static NSString *const kLKSAccelSpinKey = @"lksAccelSpin";
static NSString *const kLKSKickRotateKey = @"lksKickRotate";
static NSString *const kLKSKickPulseKey  = @"lksKickPulse";
static const NSTimeInterval kLKSIdleSpinPeriod  = 8.0;
static const NSTimeInterval kLKSAccelSpinPeriod = 1.60;  // 2.4.0：一圈 1.6 秒
// 关闭时反向转回去的时长，比开启略短、用 ease-in-out，
// 手感像「被拨回去」，而不是又加速冲一圈。
static const NSTimeInterval kLKSKickBackPeriod = 1.60;  // 2.4.0：关也转满一圈，同样 1.6 秒
static char kLKSSpinWantsIdleKey;

+ (void)startIdleSpinOnLayer:(CALayer *)layer {
    if (!layer) return;
    if ([layer animationForKey:kLKSIdleSpinKey]) return;
    // 正在做「拨动加速」时不接管：等它 0.52s 后自己接回慢转，
    // 两个动画同时作用在 transform.rotation.z 上会互相覆盖。
    if ([layer animationForKey:kLKSAccelSpinKey]) return;

    CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
    spin.fromValue = @(0.0);
    spin.toValue   = @(M_PI * 2.0);
    spin.duration  = kLKSIdleSpinPeriod;
    spin.repeatCount = HUGE_VALF;      // 无限循环，由渲染服务器驱动
    spin.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
    spin.removedOnCompletion = NO;
    [layer addAnimation:spin forKey:kLKSIdleSpinKey];
}

+ (void)stopIdleSpinOnLayer:(CALayer *)layer {
    if (!layer) return;
    [layer removeAnimationForKey:kLKSIdleSpinKey];
}

+ (void)playKickSpinOnLayer:(CALayer *)layer reverse:(BOOL)reverse resumeIdle:(BOOL)resumeIdle {
    if (!layer) return;

    // 先卸掉常驻慢转，再补一整圈：
    //   开启 → 0 转满 +2π，结束相位与慢转起点重合，接回慢转无跳变；
    //   关闭 → 0 转到 -2π，视觉上同样是整圈，但方向相反，看完就停住。
    // 两种情况结束时角度都等价于 0（模 2π），所以模型层不需要改，
    // 动画被移除的瞬间不会跳帧。
    [layer removeAnimationForKey:kLKSIdleSpinKey];
    [layer removeAnimationForKey:kLKSAccelSpinKey];

    CGFloat turn = reverse ? -M_PI * 2.0 : M_PI * 2.0;
    NSTimeInterval duration = reverse ? kLKSKickBackPeriod : kLKSAccelSpinPeriod;
    CAMediaTimingFunctionName curve = kCAMediaTimingFunctionEaseInEaseOut;

    CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
    spin.fromValue = @(0.0);
    spin.toValue   = @(turn);
    spin.duration  = duration;
    spin.timingFunction = [CAMediaTimingFunction functionWithName:curve];
    spin.removedOnCompletion = YES;
    [layer addAnimation:spin forKey:kLKSAccelSpinKey];

    // 记下这次拨动结束后该不该继续慢转。快速连拨时，先前排队的那个
    // dispatch 块会读到最新值，不会把「已经关掉」的开关又转起来。
    objc_setAssociatedObject(layer, &kLKSSpinWantsIdleKey, @(resumeIdle),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    // 关闭态不接慢转：转回去之后应当静下来，而不是继续慢慢转。
    if (!resumeIdle) return;

    __weak CALayer *weakLayer = layer;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)((duration + 0.02) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        CALayer *strong = weakLayer;
        if (!strong || !strong.superlayer) return;   // 已离屏，不再挂动画
        NSNumber *wantsIdle = objc_getAssociatedObject(strong, &kLKSSpinWantsIdleKey);
        if (!wantsIdle.boolValue) return;            // 期间又被关掉了
        [LKSThemeRenderer startIdleSpinOnLayer:strong];
    });
}

/// 2.4.0：三套主题的拨动动效。写轮眼交给 playKickSpinOnLayer（1.6s 整圈），
/// 另外两套是「自转 + 缩放脉冲」：转动给图案方向感，脉冲补上落位的重量感。
+ (void)playKickEffectOnLayer:(CALayer *)layer theme:(LKSTheme)theme turningOn:(BOOL)on {
    if (!layer) return;

    switch (theme) {
        case LKSThemeSharingan:
            [self playKickSpinOnLayer:layer reverse:!on resumeIdle:NO];
            break;

        case LKSThemeCelestial:
            // 太阳 / 月亮：像天体一样转半圈，同时涨一下再落回原大小
            [self playKickRotateOnLayer:layer angle:(on ? M_PI : -M_PI) duration:0.62];
            [self playKickPulseOnLayer:layer peak:1.08 duration:0.62];
            break;

        case LKSThemeStripes:
            // 斜纹盘：转四分之一圈，配合滑块滑动，像「卡」到位
            [self playKickRotateOnLayer:layer angle:(on ? M_PI_2 : -M_PI_2) duration:0.52];
            [self playKickPulseOnLayer:layer peak:1.06 duration:0.52];
            break;

        default:
            break;
    }
}

/// 一次性自转：0 → angle，结束后移除，模型值不变。
+ (void)playKickRotateOnLayer:(CALayer *)layer angle:(CGFloat)angle duration:(NSTimeInterval)d {
    if (!layer) return;
    [layer removeAnimationForKey:kLKSKickRotateKey];
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
    a.fromValue = @(0.0);
    a.toValue   = @(angle);
    a.duration  = d;
    a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    a.removedOnCompletion = YES;
    [layer addAnimation:a forKey:kLKSKickRotateKey];
}

/// 一次性缩放脉冲：1 → peak → 1。用关键帧而不是 spring，
/// 保证首尾都在 1.0，动画摘掉时不会留下尺寸差。
+ (void)playKickPulseOnLayer:(CALayer *)layer peak:(CGFloat)peak duration:(NSTimeInterval)d {
    if (!layer) return;
    [layer removeAnimationForKey:kLKSKickPulseKey];
    CAKeyframeAnimation *p = [CAKeyframeAnimation animationWithKeyPath:@"transform.scale"];
    p.values    = @[@1.0, @(peak), @1.0];
    p.keyTimes  = @[@0.0, @0.42, @1.0];
    p.duration  = d;
    p.removedOnCompletion = YES;
    [layer addAnimation:p forKey:kLKSKickPulseKey];
}

+ (void)playAcceleratedSpinOnLayer:(CALayer *)layer {
    [self playKickSpinOnLayer:layer reverse:NO resumeIdle:NO];
}

+ (UIImage *)previewImageForTheme:(LKSTheme)theme {
    if (theme < 0 || theme >= LKSThemeCount) return nil;
    if (gLKSPreview[theme]) return gLKSPreview[theme];

    UIImage *track = [self trackImageForTheme:theme on:YES rtl:NO];
    UIImage *knob  = [self knobImageForTheme:theme on:YES];
    if (!track || !knob) return nil;

    UIGraphicsBeginImageContextWithOptions(kLKSTrackSize, NO, kLKSScale);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return nil;
    }
    UIBezierPath *capsule = [UIBezierPath bezierPathWithRoundedRect:
        CGRectMake(0, 0, kLKSTrackSize.width, kLKSTrackSize.height) cornerRadius:15.5];
    [capsule addClip];
    [track drawInRect:CGRectMake(0, 0, kLKSTrackSize.width, kLKSTrackSize.height)];

    CGFloat side = kLKSTrackSize.height * 0.82;   // 与注入层一致
    CGFloat centerX = kLKSTrackSize.width - kLKSTrackSize.height / 2;
    [knob drawInRect:CGRectMake(centerX - side / 2,
                                (kLKSTrackSize.height - side) / 2, side, side)];

    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    gLKSPreview[theme] = image;
    return image;
}

+ (void)clearCache {
    for (int t = 0; t < LKSThemeCount; t++) {
        for (int o = 0; o < 2; o++) {
            for (int r = 0; r < 2; r++) gLKSTrack[t][o][r] = nil;
            gLKSKnob[t][o] = nil;
        }
        gLKSPreview[t] = nil;
    }
}

@end
