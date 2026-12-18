//
//  LKSThemeFX.h
//  低调开关 —— 三主题新造型（日月星辰 / 鲸鱼 / 星海鲸歌）贴图精灵与动效
//
//  5.1.0 起，这三个主题的轨道/滑块改用「离线渲染好的贴图 + 精灵层动画」：
//    · base 底图：整幅背景去掉所有会动的元素（204x124 @4x, 胶囊圆角已裁好）
//    · 精灵图：每个会动的 SVG 元素单独一张透明贴图（带精确坐标与锚点）
//    · 动画表：把预览页的 CSS keyframes 一比一译成 CAKeyframeAnimation
//  好处：造型和预览页逐像素一致（浏览器怎么画，手机上就怎么显示），
//  同时又能让鲸鱼、水波、星河、飞鸟真正在 CoreAnimation 里动起来。
//

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

typedef struct {
    float t;              // 0..1 关键帧时间
    float tx, ty;         // 位移（pt）
    float rot;            // 旋转（度，顺时针为正）
    float sx, sy;         // 缩放
    float op;             // 不透明度（仅 opacity 动画用）
} LKSFXKey;

typedef struct {
    unsigned char key;      // 0 = transform, 1 = opacity
    unsigned char autoRev;  // 循环往返（CSS alternate）
    unsigned char timing;   // 0 linear, 1 easeInOut, 2 easeOut, 3 弹入, 4 easeIn
    unsigned char nkeys;
    float dur;
    float delay;
    const LKSFXKey *keys;
} LKSFXAnim;

typedef struct {
    const char *img;        // 贴图资产名；NULL = 纯容器层（无图，用来叠加复合动画）
    float x, y, w, h;       // 在 51 x 31 画布上的矩形（pt）
    float ax, ay;           // anchorPoint（相对矩形归一化）
    short parent;           // 父精灵下标，-1 = 直接挂在根上
    const LKSFXAnim *const *enter;
    short nEnter;
    const LKSFXAnim *const *loop;
    short nLoop;
} LKSFXSprite;

typedef struct {
    const char *baseImg;    // 底图资产名（含未动的静态元素）
    const LKSFXSprite *sprites;
    int nsprites;
} LKSFXScene;

typedef struct {
    const char *name;
    int off;
    int len;
} LKSFXAsset;

extern const char kLKSFXBlobB64[];
extern const unsigned long kLKSFXBlobB64Len;
extern const LKSFXAsset kLKSFXAssets[];
extern const int kLKSFXAssetCount;
/// 6 幕：c1o, c1n, c2o, c2n, c3o, c3n（主题 1 / 3 / 7 的关、开）
extern const LKSFXScene kLKSFXScenes[6];

/// 取一张贴图（解码后按 4x 缓存；资产不存在返回 nil）。
UIImage *LKSFXImage(const char *name);

/// 三主题（1/3/7）的静态纹理：整条轨道底图（含底图里未动的静态元素）
/// 与 24pt 滑块贴图。rtl=YES 时返回水平镜像后的整幅底图。
UIImage *LKSFXSceneBaseImage(NSInteger theme, BOOL on, BOOL rtl);
UIImage *LKSFXKnobImage(NSInteger theme, BOOL on);

/// 预热某主题两态用到的全部贴图（后台线程调用；只读 blob 解码一次）。
void LKSFXPreheat(NSInteger theme);

/// 主题是否使用新贴图（1 日月星辰 / 3 鲸鱼 / 7 星海鲸歌）。
BOOL LKSFXThemeUsesAssets(NSInteger theme);

///  theatrical: 主题 + 状态对应的场景序号（0..5），其它主题返回 -1。
int LKSFXSceneIndex(NSInteger theme, BOOL on);

/// 清掉容器里所有 lksfx. 前缀的子层。
void LKSFXClear(CALayer *container);

/// 常驻（空闲）动效：父层按当前主题重建精灵并挂上循环动画。
/// delay 用于等浮层播完再起播，保证切换瞬间不打架、摘掉浮层后无缝衔接。
void LKSFXInstallIdle(CALayer *container, NSInteger theme, BOOL on,
                      CGFloat w, CGFloat h, CFTimeInterval delay, BOOL rtl);

/// 切换浮层动效：旧状态整体淡出（fadeDur），新状态精灵逐条入场（1→2→3）。
void LKSFXInstallGhost(CALayer *container, NSInteger theme,
                       BOOL fromOn, BOOL toOn, CGFloat w, CGFloat h,
                       CFTimeInterval fadeDur, BOOL rtl);
