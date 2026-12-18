//
//  LKSThemeFX.m
//  低调开关 —— 三主题新造型的贴图精灵动效运行时（见 LKSThemeFX.h）
//

#import "LKSThemeFX.h"
#import <os/lock.h>
#import <string.h>
#import <stdlib.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static os_unfair_lock gLKSFXLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, UIImage *> *gLKSFXImages = nil;
static NSMutableDictionary<NSString *, UIImage *> *gLKSFXFlipped = nil;
static NSData *gLKSFXBlobData = nil;

#pragma mark - 贴图读取

UIImage *LKSFXImage(const char *name) {
    if (!name) return nil;
    NSString *key = [NSString stringWithUTF8String:name];
    if (!key) return nil;

    os_unfair_lock_lock(&gLKSFXLock);
    UIImage *cached = gLKSFXImages[key];
    os_unfair_lock_unlock(&gLKSFXLock);
    if (cached) return cached;

    int off = -1, len = 0;
    for (int i = 0; i < kLKSFXAssetCount; i++) {
        if (kLKSFXAssets[i].name && strcmp(kLKSFXAssets[i].name, name) == 0) {
            off = kLKSFXAssets[i].off;
            len = kLKSFXAssets[i].len;
            break;
        }
    }
    if (off < 0 || len <= 0) return nil;

    os_unfair_lock_lock(&gLKSFXLock);
    if (!gLKSFXBlobData) {
        // 贴图总表以 base64 存在二进制里，首次用到时一次性解码（~300KB，1ms 级）。
        NSString *b64 = [NSString stringWithUTF8String:kLKSFXBlobB64];
        if (b64.length) {
            gLKSFXBlobData = [[NSData alloc] initWithBase64EncodedString:b64
                                                                  options:0];
        }
    }
    NSData *blob = gLKSFXBlobData;
    os_unfair_lock_unlock(&gLKSFXLock);
    if (!blob) return nil;
    if ((unsigned long)off + (unsigned long)len > blob.length) return nil;

    NSData *slice = [blob subdataWithRange:NSMakeRange((NSUInteger)off, (NSUInteger)len)];
    // 全部贴图都按 4x 生成（base 204x124、knob 96x96、精灵按 pt*4），
    // scale 写 4 后，UIImage.size 直接就是 pt 尺寸。
    UIImage *img = [UIImage imageWithData:slice scale:4.0];

    os_unfair_lock_lock(&gLKSFXLock);
    if (!gLKSFXImages) gLKSFXImages = [NSMutableDictionary dictionary];
    UIImage *again = gLKSFXImages[key];
    if (!again && img) gLKSFXImages[key] = img;
    else if (again) img = again;
    os_unfair_lock_unlock(&gLKSFXLock);
    return img;
}

#pragma mark - 主题 <-> 场景

BOOL LKSFXThemeUsesAssets(NSInteger theme) {
    return (theme == 1 || theme == 3 || theme == 7);
}

int LKSFXSceneIndex(NSInteger theme, BOOL on) {
    switch (theme) {
        case 1: return on ? 1 : 0;   // 日月星辰
        case 3: return on ? 3 : 2;   // 鲸鱼
        case 7: return on ? 5 : 4;   // 星海鲸歌
        default: return -1;
    }
}

/// 6 幕底图名（顺序与 LKSFXSceneIndex 一致：c1o c1n c2o c2n c3o c3n）。
static const char *const kLKSFXBaseNames[6] = {
    "c1o_track", "c1n_track", "c2o_track",
    "c2n_track", "c3o_track", "c3n_track"
};
static const char *const kLKSFXKnobNames[6] = {
    "c1o_knob", "c1n_knob", "c2o_knob",
    "c2n_knob", "c3o_knob", "c3n_knob"
};

/// 水平镜像（RTL）：把 CGImage 逐像素翻过来，layer.contents 不认 UIImage 的
/// orientation，必须真的生成一张镜像位图。按名字缓存在 gLKSFXFlipped。
static UIImage *LKSFXFlipImage(UIImage *src, NSString *key) {
    if (!src || !src.CGImage) return nil;
    os_unfair_lock_lock(&gLKSFXLock);
    UIImage *cached = gLKSFXFlipped[key];
    os_unfair_lock_unlock(&gLKSFXLock);
    if (cached) return cached;

    CGImageRef cg = src.CGImage;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (w == 0 || h == 0) return src;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, cs,
                                             kCGImageAlphaPremultipliedLast |
                                             kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return src;
    CGContextTranslateCTM(ctx, (CGFloat)w, 0);
    CGContextScaleCTM(ctx, -1, 1);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!out) return src;
    UIImage *img = [UIImage imageWithCGImage:out scale:src.scale
                                 orientation:UIImageOrientationUp];
    CGImageRelease(out);

    os_unfair_lock_lock(&gLKSFXLock);
    if (!gLKSFXFlipped) gLKSFXFlipped = [NSMutableDictionary dictionary];
    if (img && !gLKSFXFlipped[key]) gLKSFXFlipped[key] = img;
    else if (gLKSFXFlipped[key]) img = gLKSFXFlipped[key];
    os_unfair_lock_unlock(&gLKSFXLock);
    return img;
}

UIImage *LKSFXSceneBaseImage(NSInteger theme, BOOL on, BOOL rtl) {
    int idx = LKSFXSceneIndex(theme, on);
    if (idx < 0 || idx >= 6) return nil;
    UIImage *img = LKSFXImage(kLKSFXBaseNames[idx]);
    if (!img || !rtl) return img;
    return LKSFXFlipImage(img, [NSString stringWithUTF8String:kLKSFXBaseNames[idx]]);
}

UIImage *LKSFXKnobImage(NSInteger theme, BOOL on) {
    int idx = LKSFXSceneIndex(theme, on);
    if (idx < 0 || idx >= 6) return nil;
    return LKSFXImage(kLKSFXKnobNames[idx]);
}

void LKSFXPreheat(NSInteger theme) {
    if (!LKSFXThemeUsesAssets(theme)) return;
    for (int on = 0; on <= 1; on++) {
        int idx = LKSFXSceneIndex(theme, on != 0);
        if (idx < 0 || idx >= 6) continue;
        LKSFXImage(kLKSFXBaseNames[idx]);
        LKSFXImage(kLKSFXKnobNames[idx]);
        const LKSFXScene *sc = &kLKSFXScenes[idx];
        for (int i = 0; i < sc->nsprites; i++) {
            if (sc->sprites[i].img) LKSFXImage(sc->sprites[i].img);
        }
    }
}

#pragma mark - 动画拼装

static CAMediaTimingFunction *LKSFXTiming(unsigned char t) {
    switch (t) {
        case 0:
            return [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        case 2:
            return [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        case 3:
            // 预览页 celBandIn / celBirdIn / celMoonKick 的 cubic-bezier(.25,.75,.3,1)
            return [CAMediaTimingFunction functionWithControlPoints:0.25 :0.75 :0.30 :1.0];
        case 4:
            return [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
        default:
            return [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    }
}

/// 把一条动画表项挂到图层上。
/// loop=YES  → 无限循环（往返由 autoRev 控制），动画起点 baseTime + delay；
/// loop=NO   → 一次性入场，delay 之前用 fillMode=backwards 钉住首帧（隐形/起点）。
static void LKSFXAddAnim(CALayer *layer, const LKSFXAnim *an,
                         CFTimeInterval baseTime, BOOL loop, int slot) {
    if (!layer || !an || an->nkeys < 2 || !an->keys) return;
    BOOL isTransform = (an->key == 0);

    CAKeyframeAnimation *anim =
        [CAKeyframeAnimation animationWithKeyPath:isTransform ? @"transform" : @"opacity"];
    NSMutableArray *vals = [NSMutableArray arrayWithCapacity:an->nkeys];
    NSMutableArray *times = [NSMutableArray arrayWithCapacity:an->nkeys];
    for (int i = 0; i < an->nkeys; i++) {
        const LKSFXKey *k = &an->keys[i];
        [times addObject:@(k->t)];
        if (isTransform) {
            // 与 CSS transform: translate(tx,ty) rotate(rot) scale(sx,sy) 同序：T * R * S
            CATransform3D t = CATransform3DIdentity;
            t = CATransform3DScale(t, k->sx, k->sy, 1.0);
            t = CATransform3DRotate(t, (CGFloat)k->rot * (CGFloat)M_PI / 180.0, 0.0, 0.0, 1.0);
            t = CATransform3DTranslate(t, k->tx, k->ty, 0.0);
            [vals addObject:[NSValue valueWithCATransform3D:t]];
        } else {
            [vals addObject:@(k->op)];
        }
    }
    anim.values = vals;
    anim.keyTimes = times;
    anim.duration = an->dur > 0.01f ? an->dur : 0.01f;
    anim.beginTime = baseTime + an->delay;
    CAMediaTimingFunction *tf = LKSFXTiming(an->timing);
    anim.timingFunction = tf;
    if (an->nkeys > 2) {
        NSMutableArray *tfs = [NSMutableArray array];
        for (int i = 0; i < an->nkeys - 1; i++) [tfs addObject:tf];
        anim.timingFunctions = tfs;
    }
    if (loop) {
        anim.repeatCount = HUGE_VALF;
        anim.autoreverses = an->autoRev ? YES : NO;
        anim.fillMode = kCAFillModeBackwards;
        anim.removedOnCompletion = NO;
        [layer addAnimation:anim forKey:[NSString stringWithFormat:@"lksfx.%d", slot]];
    } else {
        anim.fillMode = kCAFillModeBackwards;
        [layer addAnimation:anim forKey:[NSString stringWithFormat:@"lksfx.e%d", slot]];
    }
}

/// mode: 0 = 常驻循环, 1 = 入场（只播放一次）, 2 = 静止
static void LKSFXBuildScene(CALayer *root, const LKSFXScene *sc,
                            int mode, CFTimeInterval baseTime) {
    if (!root || !sc || sc->nsprites <= 0 || !sc->sprites) return;
    const int n = sc->nsprites;
    // ARC 下裸 C 数组必须显式标注 __unsafe_unretained：层树由 root/superlayer 持有，
    // 这里只借出指针查父子下标，生命周期覆盖整个构建过程。
    __unsafe_unretained CALayer **layers =
        (__unsafe_unretained CALayer **)calloc((size_t)n, sizeof(CALayer *));
    if (!layers) return;

    for (int i = 0; i < n; i++) {
        const LKSFXSprite *sp = &sc->sprites[i];
        UIImage *img = nil;
        if (sp->img) {
            img = LKSFXImage(sp->img);
            if (!img || !img.CGImage) { layers[i] = nil; continue; }
        }
        CALayer *l = [CALayer layer];
        l.name = [NSString stringWithFormat:@"lksfx.%d", i];
        l.actions = @{ @"contents": NSNull.null, @"bounds": NSNull.null,
                       @"position": NSNull.null, @"opacity": NSNull.null,
                       @"transform": NSNull.null, @"anchorPoint": NSNull.null };
        l.opacity = 1.0f;

        if (!sp->img) {
            // 容器：占满 51x31 画布，锚点按画布归一（用于整组旋转/缩放/漂移）
            l.bounds = CGRectMake(0, 0, 51.0, 31.0);
            l.anchorPoint = CGPointMake(sp->ax, sp->ay);
            l.position = CGPointMake(sp->ax * 51.0, sp->ay * 31.0);
            l.masksToBounds = NO;
            if (sp->parent >= 0 && sp->parent < i && layers[sp->parent])
                [layers[sp->parent] addSublayer:l];
            else
                [root addSublayer:l];
        } else {
            l.bounds = CGRectMake(0, 0, sp->w, sp->h);
            l.anchorPoint = CGPointMake(sp->ax, sp->ay);
            l.contents = (__bridge id)img.CGImage;
            l.contentsGravity = kCAGravityResize;
            CGPoint canvasPos = CGPointMake(sp->x + sp->ax * sp->w,
                                            sp->y + sp->ay * sp->h);
            if (sp->parent >= 0 && sp->parent < i && layers[sp->parent]) {
                CALayer *p = layers[sp->parent];
                l.position = CGPointMake(canvasPos.x - p.bounds.origin.x,
                                         canvasPos.y - p.bounds.origin.y);
                [p addSublayer:l];
            } else {
                l.position = canvasPos;
                [root addSublayer:l];
            }
        }
        layers[i] = l;
    }

    if (mode == 0 || mode == 1) {
        for (int i = 0; i < n; i++) {
            CALayer *l = layers[i];
            if (!l) continue;
            const LKSFXSprite *sp = &sc->sprites[i];
            if (mode == 0) {
                for (short a = 0; a < sp->nLoop; a++) {
                    if (sp->loop && sp->loop[a]) LKSFXAddAnim(l, sp->loop[a], baseTime, YES, a);
                }
            } else {
                for (short a = 0; a < sp->nEnter; a++) {
                    if (sp->enter && sp->enter[a]) LKSFXAddAnim(l, sp->enter[a], baseTime, NO, a);
                }
            }
        }
    }
    free(layers);
}

static CALayer *LKSFXMakeRoot(CGFloat w, CGFloat h, NSString *name, BOOL rtl) {
    CALayer *root = [CALayer layer];
    root.name = name;
    root.bounds = CGRectMake(0, 0, 51.0, 31.0);
    root.anchorPoint = CGPointZero;
    root.position = CGPointZero;
    CGFloat sx = (w > 0.5) ? (w / 51.0) : 1.0;
    CGFloat sy = (h > 0.5) ? (h / 31.0) : 1.0;
    if (rtl) {
        // 整幅场景水平镜像：x' = w - x*sx（RTL 下球在左、图案反向）
        root.transform = CATransform3DConcat(
            CATransform3DMakeTranslation((w > 0.5) ? w : 51.0, 0.0, 0.0),
            CATransform3DMakeScale(-sx, sy, 1.0));
    } else {
        root.transform = CATransform3DMakeScale(sx, sy, 1.0);
    }
    root.actions = @{ @"contents": NSNull.null, @"bounds": NSNull.null,
                      @"position": NSNull.null, @"opacity": NSNull.null,
                      @"transform": NSNull.null };
    return root;
}

#pragma mark - 对外接口

void LKSFXClear(CALayer *container) {
    if (!container || !container.sublayers) return;
    for (CALayer *l in container.sublayers.copy) {
        if (l.name.length && [l.name hasPrefix:@"lksfx."]) [l removeFromSuperlayer];
    }
}

void LKSFXInstallIdle(CALayer *container, NSInteger theme, BOOL on,
                      CGFloat w, CGFloat h, CFTimeInterval delay, BOOL rtl) {
    if (!container) return;
    int idx = LKSFXSceneIndex(theme, on);
    if (idx < 0 || idx >= 6) return;
    LKSFXClear(container);
    CALayer *root = LKSFXMakeRoot(w, h, @"lksfx.root", rtl);
    [container addSublayer:root];
    CFTimeInterval base = CACurrentMediaTime() + (delay > 0.0 ? delay : 0.0);
    LKSFXBuildScene(root, &kLKSFXScenes[idx], 0, base);
}

void LKSFXInstallGhost(CALayer *container, NSInteger theme,
                       BOOL fromOn, BOOL toOn, CGFloat w, CGFloat h,
                       CFTimeInterval fadeDur, BOOL rtl) {
    if (!container) return;
    LKSFXClear(container);
    CFTimeInterval now = CACurrentMediaTime();
    int iOld = LKSFXSceneIndex(theme, fromOn);
    int iNew = LKSFXSceneIndex(theme, toOn);

    if (iOld >= 0 && iOld < 6) {
        CALayer *old = LKSFXMakeRoot(w, h, @"lksfx.old", rtl);
        old.opacity = 1.0f;
        [container addSublayer:old];
        LKSFXBuildScene(old, &kLKSFXScenes[iOld], 2, now);
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @1.0f;
        fade.toValue = @0.0f;
        fade.duration = fadeDur > 0.05 ? fadeDur : 0.05;
        fade.timingFunction =
            [CAMediaTimingFunction functionWithControlPoints:0.42 :0.02 :0.28 :1.0];
        fade.fillMode = kCAFillModeForwards;
        fade.removedOnCompletion = NO;
        [old addAnimation:fade forKey:@"lksfx.oldfade"];
    }
    if (iNew >= 0 && iNew < 6) {
        CALayer *nw = LKSFXMakeRoot(w, h, @"lksfx.new", rtl);
        [container addSublayer:nw];
        LKSFXBuildScene(nw, &kLKSFXScenes[iNew], 1, now);
    }
}
