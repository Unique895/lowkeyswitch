//
//  LKSStylePreviewController.m
//  低调开关 - 功能界面（样式预览 / 选择）
//
//  照搬参考插件 LKSStylePreviewController 的交互：
//    · 每行一个真实可点击的开关预览，能看到开 / 关两种状态；
//    · 点击行选中样式，写进偏好并广播，立即生效；
//    · 选中态用蓝色对勾标记。
//  不同点：样式只有我们自己的三套（写轮眼 / 日月星辰 / 清晰条纹），
//  纹理直接复用 LKSThemeRenderer，不引入参考的 14 套 UIView 主题。
//

#import "LKSStylePreviewController.h"
#import "LKSThemeRenderer.h"
#import "LKSPrefs.h"
#import <UIKit/UIKit.h>

#pragma mark - 可交互的开关预览

/// 用注入层同一套 track / knob 纹理拼出的开关，点击可切换开 / 关。
/// 它是 UIControl 而不是 UISwitch，所以不会被插件自己的 hook 碰到。
@interface LKSStylePreviewSwitch : UIControl
@property (nonatomic) LKSTheme theme;
@property (nonatomic, getter=isOn) BOOL on;
- (instancetype)initWithTheme:(LKSTheme)theme;
- (void)setOn:(BOOL)on animated:(BOOL)animated;
@end

@implementation LKSStylePreviewSwitch {
    UIImageView *_trackView;
    UIImageView *_dayView;
    UIImageView *_knobView;
}

- (instancetype)initWithTheme:(LKSTheme)theme {
    self = [super initWithFrame:CGRectMake(0, 0, 51.0, 31.0)];
    if (!self) return nil;

    _theme = theme;
    _on = NO;
    self.backgroundColor = UIColor.clearColor;
    self.clipsToBounds = NO;

    _trackView = [[UIImageView alloc] initWithFrame:self.bounds];
    _trackView.contentMode = UIViewContentModeScaleToFill;
    [self addSubview:_trackView];

    _dayView = [[UIImageView alloc] initWithFrame:self.bounds];
    _dayView.contentMode = UIViewContentModeScaleToFill;
    _dayView.alpha = 0.0;
    [self addSubview:_dayView];

    // 与注入层一致：滑块直径 0.82 * 31 ≈ 25.4pt。
    _knobView = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, 25.4, 25.4)];
    _knobView.contentMode = UIViewContentModeScaleToFill;
    _knobView.center = CGPointMake(15.5, 15.5);
    [self addSubview:_knobView];

    CAShapeLayer *mask = [CAShapeLayer layer];
    mask.path = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:15.5].CGPath;
    mask.fillColor = UIColor.whiteColor.CGColor;
    self.layer.mask = mask;

    [self reloadArtwork];
    [self addTarget:self action:@selector(didTap) forControlEvents:UIControlEventTouchUpInside];
    return self;
}

- (void)setTheme:(LKSTheme)theme {
    if (_theme == theme) return;
    _theme = theme;
    [self reloadArtwork];
}

- (void)reloadArtwork {
    _trackView.image = [LKSThemeRenderer trackImageForTheme:_theme on:NO  rtl:NO];
    _dayView.image   = [LKSThemeRenderer trackImageForTheme:_theme on:YES rtl:NO];
    _knobView.image  = [LKSThemeRenderer knobImageForTheme:_theme on:_on];
}

- (void)setOn:(BOOL)on animated:(BOOL)animated {
    _on = on;
    CGFloat endX = on ? (51.0 - 15.5) : 15.5;
    UIImage *knobArt = [LKSThemeRenderer knobImageForTheme:_theme on:on];

    void (^apply)(void) = ^{
        _knobView.image = knobArt;
        _knobView.center = CGPointMake(endX, 15.5);
        _dayView.alpha = on ? 1.0 : 0.0;
    };

    if (animated) {
        [UIView animateWithDuration:0.25 delay:0
                            options:UIViewAnimationOptionCurveEaseInOut
                         animations:apply completion:nil];
    } else {
        apply();
    }
}

- (void)didTap {
    [self setOn:!_on animated:YES];
    [self sendActionsForControlEvents:UIControlEventValueChanged];
}

@end

#pragma mark - 样式行

@interface LKSStylePreviewCell : UITableViewCell
@property (nonatomic, strong, readonly) LKSStylePreviewSwitch *previewSwitch;
- (void)configureTheme:(LKSTheme)theme selected:(BOOL)selected;
@end

@implementation LKSStylePreviewCell {
    UIImageView *_checkView;
    UILabel     *_titleLabel;
    UILabel     *_subtitleLabel;
    LKSStylePreviewSwitch *_previewSwitch;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;

    UIView *selectedBG = [[UIView alloc] init];
    selectedBG.backgroundColor = [UIColor tertiarySystemFillColor];
    self.selectedBackgroundView = selectedBG;

    _checkView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _checkView.contentMode = UIViewContentModeScaleAspectFit;
    _checkView.tintColor = [UIColor systemBlueColor];
    [self.contentView addSubview:_checkView];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = [UIFont systemFontOfSize:17.0];
    _titleLabel.textColor = [UIColor labelColor];
    [self.contentView addSubview:_titleLabel];

    _subtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _subtitleLabel.font = [UIFont systemFontOfSize:12.5];
    _subtitleLabel.textColor = [UIColor secondaryLabelColor];
    _subtitleLabel.numberOfLines = 2;
    [self.contentView addSubview:_subtitleLabel];

    _previewSwitch = [[LKSStylePreviewSwitch alloc] initWithTheme:LKSThemeSharingan];
    [self.contentView addSubview:_previewSwitch];

    return self;
}

- (void)configureTheme:(LKSTheme)theme selected:(BOOL)selected {
    [_previewSwitch setTheme:theme];
    _titleLabel.text = [LKSThemeRenderer nameForTheme:theme];
    _subtitleLabel.text = [LKSThemeRenderer detailForTheme:theme];

    UIImage *check = [UIImage systemImageNamed:selected ? @"checkmark.circle.fill" : @"circle"];
    _checkView.image = [check imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    _checkView.tintColor = selected ? [UIColor systemBlueColor] : [UIColor tertiaryLabelColor];

    _titleLabel.font = selected ? [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold]
                                : [UIFont systemFontOfSize:17.0 weight:UIFontWeightRegular];
    _titleLabel.textColor = selected ? [UIColor systemBlueColor] : [UIColor labelColor];
    self.accessibilityTraits = selected
        ? (UIAccessibilityTraitButton | UIAccessibilityTraitSelected)
        : UIAccessibilityTraitButton;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGRect bounds = self.contentView.bounds;
    CGFloat h = CGRectGetHeight(bounds);
    CGFloat w = CGRectGetWidth(bounds);

    _checkView.frame = CGRectMake(16.0, (h - 22.0) / 2.0, 22.0, 22.0);

    _previewSwitch.frame = CGRectMake(w - 16.0 - 51.0, (h - 31.0) / 2.0, 51.0, 31.0);

    CGFloat textX = CGRectGetMaxX(_checkView.frame) + 12.0;
    CGFloat textW = CGRectGetMinX(_previewSwitch.frame) - textX - 12.0;
    CGFloat total = 22.0 + 2.0 + 34.0;
    CGFloat y = (h - total) / 2.0;
    _titleLabel.frame    = CGRectMake(textX, y, textW, 22.0);
    _subtitleLabel.frame = CGRectMake(textX, y + 24.0, textW, 34.0);
}

@end

#pragma mark - 功能界面控制器

@interface LKSStylePreviewController () <UITableViewDataSource, UITableViewDelegate>
@end

@implementation LKSStylePreviewController {
    UITableView *_table;
    NSInteger    _selected;          // -1 = 尚未选择
    UIView      *_heroCard;
    LKSStylePreviewSwitch *_heroSwitch;
    UILabel     *_heroName;
}

- (void)loadView {
    UITableView *table = [[UITableView alloc] initWithFrame:CGRectZero
                                                      style:UITableViewStyleInsetGrouped];
    table.dataSource = self;
    table.delegate = self;
    table.rowHeight = 76.0;
    table.backgroundColor = [UIColor systemGroupedBackgroundColor];
    table.sectionHeaderTopPadding = 12.0;
    self.view = table;
    _table = table;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"当前样式";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    [self loadState];
    [self buildHero];
    [self updateHero];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self loadState];
    [_table reloadData];
    [self updateHero];
}

- (void)loadState {
    NSInteger theme = LKSPrefsTheme();
    _selected = (theme >= 0 && theme < (NSInteger)[LKSThemeRenderer themeCount]) ? theme : -1;
}

- (LKSTheme)previewTheme {
    return _selected >= 0 ? (LKSTheme)_selected : LKSThemeSharingan;
}

#pragma mark - 顶部大预览

- (void)buildHero {
    // 全部用 autoresizingMask 自适应宽度，绝不在 viewDidLayoutSubviews 里
    // 手动改 tableHeaderView 的 frame —— 那会触发「布局 → 再布局」死循环。
    CGFloat width = CGRectGetWidth(_table.bounds);
    if (width < 1.0) width = CGRectGetWidth([UIScreen mainScreen].bounds);

    UIView *wrapper = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, 188)];
    wrapper.backgroundColor = UIColor.clearColor;
    wrapper.autoresizingMask = UIViewAutoresizingFlexibleWidth;

    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(16.0, 8.0, width - 32.0, 172.0)];
    card.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    card.layer.cornerRadius = 18.0;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [wrapper addSubview:card];
    _heroCard = card;

    CGFloat cardW = CGRectGetWidth(card.bounds);

    _heroSwitch = [[LKSStylePreviewSwitch alloc] initWithTheme:[self previewTheme]];
    _heroSwitch.transform = CGAffineTransformMakeScale(1.7, 1.7);
    _heroSwitch.center = CGPointMake(cardW / 2.0, 60.0);
    _heroSwitch.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
                                   UIViewAutoresizingFlexibleRightMargin;
    [card addSubview:_heroSwitch];

    _heroName = [[UILabel alloc] initWithFrame:CGRectMake(12.0, 108.0, cardW - 24.0, 20.0)];
    _heroName.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    _heroName.textColor = [UIColor labelColor];
    _heroName.textAlignment = NSTextAlignmentCenter;
    _heroName.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [card addSubview:_heroName];

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(12.0, 132.0, cardW - 24.0, 18.0)];
    hint.font = [UIFont systemFontOfSize:12.0];
    hint.textColor = [UIColor secondaryLabelColor];
    hint.textAlignment = NSTextAlignmentCenter;
    hint.text = @"点击开关预览开 / 关两种状态";
    hint.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [card addSubview:hint];

    _table.tableHeaderView = wrapper;
}

- (void)updateHero {
    LKSTheme theme = [self previewTheme];
    [_heroSwitch setTheme:theme];
    _heroName.text = _selected >= 0
        ? [NSString stringWithFormat:@"当前：%@", [LKSThemeRenderer nameForTheme:theme]]
        : [NSString stringWithFormat:@"预览：%@", [LKSThemeRenderer nameForTheme:theme]];
}

#pragma mark - 数据源

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)[LKSThemeRenderer themeCount];
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @"样式外观";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"选择一个样式后立即生效。右侧开关只是预览，可以点开看动态效果，不会改变选择。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    LKSStylePreviewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"style"];
    if (!cell) {
        cell = [[LKSStylePreviewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                         reuseIdentifier:@"style"];
    }
    LKSTheme theme = (LKSTheme)indexPath.row;
    [cell configureTheme:theme selected:(_selected == indexPath.row)];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    NSInteger index = indexPath.row;
    if (_selected == index) return;

    _selected = index;
    // 照搬参考的 dns_selectStyleValue：写偏好 + 广播，注入层即时换肤。
    LKSPrefsSetTheme(index);
    LKSPrefsPublishState(LKSPrefsEnabled(), _selected);

    [tableView reloadData];
    [self updateHero];
}

#pragma mark - 兼容

// PreferenceLoader 某些版本会对推入的控制器发 reloadSpecifiers。
- (void)reloadSpecifiers {
    [self loadState];
    [_table reloadData];
    [self updateHero];
}

- (void)reloadSpecifier:(id)specifier {
    [self reloadSpecifiers];
}

@end
