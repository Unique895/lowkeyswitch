//
//  LKSSettingsHeaderView.m
//  低调开关 - 设置页顶部头图
//
//  对齐参考插件的 settings_header.jpg 横幅：整块渐变头图 + 大图标 +
//  标题 / 副标题 / 状态角标，右侧显示当前样式的开关预览。
//  用代码画渐变，不引入外部图片资源，深浅色模式下观感一致。
//

#import "LKSSettingsHeaderView.h"

static CGFloat const kLKSCardHeight = 148.0;
static CGFloat const kLKSCardMargin = 16.0;

@implementation LKSSettingsHeaderView {
    UIView       *_card;
    CAGradientLayer *_gradient;
    UIView       *_iconTile;
    UIImageView  *_iconView;
    UIImageView  *_previewView;
    UILabel      *_titleLabel;
    UILabel      *_subtitleLabel;
    UILabel      *_badgeLabel;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];

    _card = [[UIView alloc] initWithFrame:CGRectZero];
    _card.layer.cornerRadius = 18.0;
    _card.layer.cornerCurve = kCACornerCurveContinuous;
    _card.clipsToBounds = YES;
    [self addSubview:_card];

    _gradient = [CAGradientLayer layer];
    _gradient.colors = @[
        (id)[UIColor colorWithRed:0.07 green:0.08 blue:0.17 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.34 green:0.11 blue:0.21 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.10 green:0.26 blue:0.47 alpha:1.0].CGColor,
    ];
    _gradient.startPoint = CGPointMake(0.0, 0.0);
    _gradient.endPoint   = CGPointMake(1.0, 1.0);
    [_card.layer addSublayer:_gradient];

    _iconTile = [[UIView alloc] initWithFrame:CGRectZero];
    _iconTile.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.16];
    _iconTile.layer.cornerRadius = 16.0;
    _iconTile.layer.cornerCurve = kCACornerCurveContinuous;
    _iconTile.clipsToBounds = YES;
    [_card addSubview:_iconTile];

    _iconView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    _iconView.tintColor = [UIColor whiteColor];
    UIImage *symbol = [UIImage systemImageNamed:@"switch.2"];
    _iconView.image = [symbol imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    [_iconTile addSubview:_iconView];

    _previewView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _previewView.contentMode = UIViewContentModeScaleAspectFit;
    _previewView.layer.cornerRadius = 8.0;
    _previewView.clipsToBounds = YES;
    [_card addSubview:_previewView];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = [UIFont systemFontOfSize:22.0 weight:UIFontWeightBold];
    _titleLabel.text = @"低调开关";
    _titleLabel.textColor = [UIColor whiteColor];
    [_card addSubview:_titleLabel];

    _subtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _subtitleLabel.font = [UIFont systemFontOfSize:13.0];
    _subtitleLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.78];
    _subtitleLabel.numberOfLines = 2;
    _subtitleLabel.text = @"三套手工绘制的开关主题";
    [_card addSubview:_subtitleLabel];

    _badgeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _badgeLabel.font = [UIFont systemFontOfSize:12.0];
    _badgeLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.62];
    [_card addSubview:_badgeLabel];

    return self;
}

- (void)setSubtitle:(NSString *)subtitle {
    _subtitle = [subtitle copy];
    _subtitleLabel.text = subtitle;
}

- (void)setBadge:(NSString *)badge {
    _badge = [badge copy];
    _badgeLabel.text = badge;
}

- (void)setPreviewImage:(UIImage *)image {
    _previewView.image = image;
    _previewView.hidden = (image == nil);
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat width = self.bounds.size.width;
    _card.frame = CGRectMake(kLKSCardMargin, 8.0, width - kLKSCardMargin * 2.0, kLKSCardHeight);
    _gradient.frame = _card.bounds;

    CGFloat tile = 72.0;
    _iconTile.frame = CGRectMake(16.0, (kLKSCardHeight - tile) / 2.0, tile, tile);
    _iconView.frame = CGRectInset(_iconTile.bounds, 16.0, 16.0);

    CGFloat cardW = CGRectGetWidth(_card.bounds);
    _previewView.frame = CGRectMake(cardW - 16.0 - 51.0, 22.0, 51.0, 31.0);

    CGFloat tx = CGRectGetMaxX(_iconTile.frame) + 16.0;
    CGFloat tw = cardW - tx - 16.0 - 51.0 - 12.0;
    if (tw < 80.0) tw = cardW - tx - 16.0;   // 窄屏时让预览图叠在右侧空白

    _titleLabel.frame    = CGRectMake(tx, 30.0, tw, 28.0);
    _subtitleLabel.frame = CGRectMake(tx, 60.0, tw, 38.0);
    _badgeLabel.frame    = CGRectMake(tx, CGRectGetHeight(_card.bounds) - 32.0,
                                      cardW - tx - 16.0, 18.0);
}

@end
