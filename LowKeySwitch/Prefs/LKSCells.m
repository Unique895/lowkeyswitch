//
//  LKSCells.m
//  低调开关 - 设置页自定义单元格
//

#import "LKSCells.h"

/// 这个 tag 让插件跳过设置页自己的开关（不加主题、不被覆盖）
static const NSInteger kLKSPrefsSwitchTag = 0x4C4B53;

#pragma mark - 开关行

@implementation LKSSwitchCell {
    UIImageView *_previewView;
    UILabel     *_titleLabel;
    UILabel     *_subtitleLabel;
    BOOL         _rowEnabled;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;

    self.selectionStyle = UITableViewCellSelectionStyleNone;
    _rowEnabled = YES;

    _previewView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _previewView.contentMode = UIViewContentModeScaleAspectFit;
    _previewView.tintColor = [UIColor systemBlueColor];   // 模板图标（如电源符号）用主题蓝
    [self.contentView addSubview:_previewView];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = [UIFont systemFontOfSize:17.0];
    _titleLabel.textColor = [UIColor labelColor];
    [self.contentView addSubview:_titleLabel];

    _subtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _subtitleLabel.font = [UIFont systemFontOfSize:12.5];
    _subtitleLabel.textColor = [UIColor secondaryLabelColor];
    [self.contentView addSubview:_subtitleLabel];

    _toggle = [[UISwitch alloc] initWithFrame:CGRectMake(0, 0, 51, 31)];
    _toggle.tag = kLKSPrefsSwitchTag;
    [_toggle addTarget:self
                action:@selector(handleToggle)
      forControlEvents:UIControlEventValueChanged];
    self.accessoryView = _toggle;

    return self;
}

- (void)configureTitle:(NSString *)title
              subtitle:(NSString *)subtitle
               preview:(UIImage *)preview {
    _titleLabel.text = title;
    _subtitleLabel.text = subtitle;
    _previewView.image = preview;
    _previewView.hidden = (preview == nil);
    [self setNeedsLayout];
}

- (void)setOn:(BOOL)on animated:(BOOL)animated {
    if (_toggle.isOn == on) return;
    [_toggle setOn:on animated:animated];
}

- (void)setRowEnabled:(BOOL)enabled {
    if (_rowEnabled == enabled) return;
    _rowEnabled = enabled;
    _toggle.enabled = enabled;
    CGFloat alpha = enabled ? 1.0 : 0.35;
    _previewView.alpha = alpha;
    _titleLabel.textColor = enabled ? [UIColor labelColor] : [UIColor secondaryLabelColor];
}

- (void)handleToggle {
    if (self.onToggle) self.onToggle(_toggle.isOn);
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGRect bounds = self.contentView.bounds;
    CGFloat h = CGRectGetHeight(bounds);
    CGFloat pad = 16.0;

    if (_previewView.hidden) {
        _previewView.frame = CGRectZero;
    } else {
        _previewView.frame = CGRectMake(pad, (h - 31.0) / 2.0, 51.0, 31.0);
    }

    CGFloat textX = _previewView.hidden ? pad : CGRectGetMaxX(_previewView.frame) + 13.0;
    CGFloat textW = CGRectGetWidth(bounds) - textX - 6.0;

    BOOL hasSubtitle = (_subtitleLabel.text.length > 0);
    CGFloat titleH = 22.0;
    CGFloat subH = 16.0;
    if (hasSubtitle) {
        CGFloat total = titleH + 2.0 + subH;
        CGFloat y = (h - total) / 2.0;
        _titleLabel.frame = CGRectMake(textX, y, textW, titleH);
        _subtitleLabel.frame = CGRectMake(textX, y + titleH + 2.0, textW, subH);
    } else {
        _titleLabel.frame = CGRectMake(textX, (h - titleH) / 2.0, textW, titleH);
        _subtitleLabel.frame = CGRectZero;
    }
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.onToggle = nil;
    [self setRowEnabled:YES];
}

@end

#pragma mark - 按钮行

@implementation LKSActionCell {
    UILabel *_label;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;

    _label = [[UILabel alloc] initWithFrame:CGRectZero];
    _label.font = [UIFont systemFontOfSize:17.0];
    _label.textAlignment = NSTextAlignmentCenter;
    [self.contentView addSubview:_label];

    return self;
}

- (void)configureTitle:(NSString *)title accent:(UIColor *)accent {
    _label.text = title;
    _label.textColor = accent ?: [UIColor systemBlueColor];
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _label.frame = CGRectInset(self.contentView.bounds, 16.0, 0);
}

- (void)setHighlighted:(BOOL)highlighted animated:(BOOL)animated {
    [super setHighlighted:highlighted animated:animated];
    self.contentView.backgroundColor = highlighted
        ? [UIColor tertiarySystemFillColor]
        : [UIColor clearColor];
}

@end

#pragma mark - 信息行

@implementation LKSValueCell {
    UILabel *_titleLabel;
    UILabel *_valueLabel;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;

    self.selectionStyle = UITableViewCellSelectionStyleNone;

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = [UIFont systemFontOfSize:17.0];
    [self.contentView addSubview:_titleLabel];

    _valueLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _valueLabel.font = [UIFont systemFontOfSize:17.0];
    _valueLabel.textColor = [UIColor secondaryLabelColor];
    _valueLabel.textAlignment = NSTextAlignmentRight;
    [self.contentView addSubview:_valueLabel];

    return self;
}

- (void)configureTitle:(NSString *)title value:(NSString *)value {
    _titleLabel.text = title;
    _valueLabel.text = value;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.contentView.bounds;
    CGFloat w = CGRectGetWidth(bounds);
    _titleLabel.frame = CGRectMake(16.0, 0, w * 0.5, CGRectGetHeight(bounds));
    _valueLabel.frame = CGRectMake(w * 0.5, 0, w * 0.5 - 16.0, CGRectGetHeight(bounds));
}

@end

#pragma mark - 详情行（可跳转到功能界面）

@implementation LKSDetailCell {
    UILabel *_titleLabel;
    UILabel *_valueLabel;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;

    self.accessoryType = UITableViewCellAccessoryDisclosureIndicator;

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = [UIFont systemFontOfSize:17.0];
    _titleLabel.textColor = [UIColor labelColor];
    [self.contentView addSubview:_titleLabel];

    _valueLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _valueLabel.font = [UIFont systemFontOfSize:17.0];
    _valueLabel.textColor = [UIColor secondaryLabelColor];
    _valueLabel.textAlignment = NSTextAlignmentRight;
    [self.contentView addSubview:_valueLabel];

    return self;
}

- (void)configureTitle:(NSString *)title value:(NSString *)value {
    _titleLabel.text = title;
    _valueLabel.text = value;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.contentView.bounds;
    CGFloat w = CGRectGetWidth(bounds);
    _titleLabel.frame = CGRectMake(16.0, 0, w * 0.38, CGRectGetHeight(bounds));
    _valueLabel.frame = CGRectMake(w * 0.38, 0, w * 0.62 - 16.0, CGRectGetHeight(bounds));
}

@end
