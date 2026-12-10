//
//  LKSRootListController.m
//  低调开关 - 主控制板面
//
//  1.3.0：界面结构照搬参考插件的 Root.plist：
//    运行设置（总开关） / 样式外观（当前样式 → 功能界面） /
//    应用更改（注销桌面） / 低调开关（版本）
//  真正的样式列表 + 实时预览放在 LKSStylePreviewController 子页面，
//  不再把三套主题平铺在主页上。
//
//  交互仍然用自绘 UITableView + 真实 UISwitch：1.0.4 的 PSSwitchCell
//  在 rootless iOS 16 上出现过「点了没反应」，那条链路不碰。
//

#import "LKSRootListController.h"
#import "LKSCells.h"
#import "LKSSettingsHeaderView.h"
#import "LKSStylePreviewController.h"
#import "LKSDiagnosticController.h"
#import "LKSThemeRenderer.h"
#import "LKSPrefs.h"

#import <UIKit/UIKit.h>
#import <spawn.h>
#include <stdlib.h>
#include <math.h>

#define LKS_VERSION @"2.1.0"

extern char **environ;

typedef NS_ENUM(NSInteger, LKSSection) {
    LKSSectionMaster = 0,   // 运行设置
    LKSSectionStyle,        // 样式外观 → 功能界面
    LKSSectionApply,        // 应用更改
    LKSSectionAbout,        // 低调开关
    LKSSectionCount
};

@interface LKSRootListController () <UITableViewDataSource, UITableViewDelegate>
@end

@implementation LKSRootListController {
    UITableView            *_table;
    LKSSettingsHeaderView  *_headerView;
    BOOL                    _masterOn;
    NSInteger               _theme;          // -1 表示尚未选择
}

#pragma mark - 状态

- (void)loadState {
    LKSPrefsMigrateIfNeeded();
    _masterOn = LKSPrefsEnabled();
    NSInteger theme = LKSPrefsTheme();
    if (theme < 0 || theme >= (NSInteger)[LKSThemeRenderer themeCount]) theme = -1;
    _theme = theme;
}

#pragma mark - 视图

- (void)loadView {
    UITableView *table = [[UITableView alloc] initWithFrame:CGRectZero
                                                      style:UITableViewStyleInsetGrouped];
    table.dataSource = self;
    table.delegate = self;
    table.rowHeight = 60.0;
    table.backgroundColor = [UIColor systemGroupedBackgroundColor];
    table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.view = table;
    _table = table;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    [self loadState];

    // 设置页一打开就把状态发布成 notify，注入层与这里读到的永远是同一份。
    LKSPrefsPublishState(_masterOn, _theme);

    self.title = @"低调开关";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;

    _headerView = [[LKSSettingsHeaderView alloc] initWithFrame:CGRectMake(0, 0, 320, 164)];
    _headerView.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    _table.tableHeaderView = _headerView;

    [self updateHeader];
    _table.sectionHeaderTopPadding = 12.0;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 从功能界面返回时把新选的主题同步回来。
    [self loadState];
    [_table reloadData];
    [self updateHeader];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (!_headerView) return;
    // 只有宽度真的变了才重新挂 header，否则会触发「布局 → 再布局」死循环。
    CGFloat width = CGRectGetWidth(_table.bounds);
    if (fabs(width - CGRectGetWidth(_headerView.frame)) < 0.5) return;
    CGRect frame = _headerView.frame;
    frame.size.width = width;
    _headerView.frame = frame;
    _table.tableHeaderView = _headerView;
}

- (NSString *)currentStyleName {
    if (_theme >= 0 && _theme < (NSInteger)[LKSThemeRenderer themeCount]) {
        return [LKSThemeRenderer nameForTheme:(LKSTheme)_theme];
    }
    return @"未选择";
}

- (void)updateHeader {
    NSInteger count = (NSInteger)[LKSThemeRenderer themeCount];
    if (_theme >= 0 && _theme < count) {
        NSString *name = [LKSThemeRenderer nameForTheme:(LKSTheme)_theme];
        _headerView.subtitle = [LKSThemeRenderer detailForTheme:(LKSTheme)_theme];
        _headerView.badge = [NSString stringWithFormat:@"v%@ · %@", LKS_VERSION,
                             _masterOn ? [NSString stringWithFormat:@"已生效 · %@", name]
                                       : [NSString stringWithFormat:@"未启动 · 已选 %@", name]];
        [_headerView setPreviewImage:[LKSThemeRenderer previewImageForTheme:(LKSTheme)_theme]];
    } else {
        _headerView.subtitle = @"三套手工绘制的开关主题";
        _headerView.badge = [NSString stringWithFormat:@"v%@ · %@", LKS_VERSION,
                             _masterOn ? @"已开启 · 尚未选择主题" : @"未启动"];
        [_headerView setPreviewImage:[LKSThemeRenderer previewImageForTheme:LKSThemeSharingan]];
    }
}

#pragma mark - 数据源

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return LKSSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    // 「低调开关」分组两行：版本 + 诊断报告。
    if (section == LKSSectionAbout) return 2;
    return 1;   // 其余分组各一行，与参考 Root.plist 一致
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case LKSSectionMaster: return @"运行设置";
        case LKSSectionStyle:  return @"样式外观";
        case LKSSectionApply:  return @"应用更改";
        case LKSSectionAbout:  return @"低调开关";
        default:               return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch (section) {
        case LKSSectionMaster:
            return @"默认关闭，需要手动打开。开启后主题会应用到系统 App 与第三方 App 内的开关；桌面、控制中心与锁屏保持系统原生外观。";
        case LKSSectionStyle:
            return @"点进「当前样式」可以逐套实时预览开关效果，选中后立即生效，通常不需要注销。";
        case LKSSectionApply:
            return @"主题已经即时生效。只有个别 App 仍在显示旧样式时，才需要注销一次让它重新加载。";
        case LKSSectionAbout:
            return @"支持 iOS 16.0 - 17.0 · rootless / rootful · 三套自绘主题";
        default:
            return nil;
    }
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == LKSSectionAbout ? 44.0 : 60.0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    switch (indexPath.section) {
        case LKSSectionMaster: {
            LKSSwitchCell *cell = (LKSSwitchCell *)[self reusableCellOfClass:[LKSSwitchCell class]
                                                                  identifier:@"master"];
            [cell configureTitle:@"启用全局动态开关"
                        subtitle:_masterOn ? @"已开启，主题将应用到全部开关" : @"已关闭，使用系统原生开关"
                         preview:[self powerIcon]];
            [cell setRowEnabled:YES];
            [cell setOn:_masterOn animated:NO];
            __weak typeof(self) weakSelf = self;
            cell.onToggle = ^(BOOL on) { [weakSelf handleMasterChanged:on]; };
            return cell;
        }
        case LKSSectionStyle: {
            LKSDetailCell *cell = (LKSDetailCell *)[self reusableCellOfClass:[LKSDetailCell class]
                                                                  identifier:@"style"];
            [cell configureTitle:@"当前样式" value:[self currentStyleName]];
            return cell;
        }
        case LKSSectionApply: {
            LKSActionCell *cell = (LKSActionCell *)[self reusableCellOfClass:[LKSActionCell class]
                                                                  identifier:@"action"];
            // 参考 PSButtonCell 的 isDestructive 语义：红色警示按钮。
            [cell configureTitle:@"注销桌面并应用" accent:[UIColor systemRedColor]];
            return cell;
        }
        case LKSSectionAbout: {
            if (indexPath.row == 0) {
                LKSValueCell *cell = (LKSValueCell *)[self reusableCellOfClass:[LKSValueCell class]
                                                                    identifier:@"value"];
                [cell configureTitle:@"版本" value:LKS_VERSION];
                return cell;
            }
            // 第二行：诊断报告入口（用带箭头的 detail cell）。
            LKSDetailCell *cell = (LKSDetailCell *)[self reusableCellOfClass:[LKSDetailCell class]
                                                                  identifier:@"diag"];
            [cell configureTitle:@"诊断报告" value:@"查看状态与日志"];
            return cell;
        }
        default: {
            LKSValueCell *cell = (LKSValueCell *)[self reusableCellOfClass:[LKSValueCell class]
                                                                identifier:@"value"];
            [cell configureTitle:@"版本" value:LKS_VERSION];
            return cell;
        }
    }
}

- (UIImage *)powerIcon {
    UIImage *symbol = [UIImage systemImageNamed:@"power"];
    if (!symbol) return nil;
    return [symbol imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

- (UITableViewCell *)reusableCellOfClass:(Class)cls identifier:(NSString *)identifier {
    UITableViewCell *cell = [_table dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[cls alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:identifier];
    }
    return cell;
}

#pragma mark - 交互

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == LKSSectionStyle) {
        LKSStylePreviewController *preview = [[LKSStylePreviewController alloc] init];
        [self.navigationController pushViewController:preview animated:YES];
        return;
    }
    if (indexPath.section == LKSSectionApply) {
        [self respring];
        return;
    }
    if (indexPath.section == LKSSectionAbout && indexPath.row == 1) {
        // 每次进入诊断页都重新发布一次状态，保证 notify 通道一定有值可读。
        LKSPrefsPublishState(_masterOn, _theme);
        LKSDiagnosticController *diag = [[LKSDiagnosticController alloc] init];
        [self.navigationController pushViewController:diag animated:YES];
        return;
    }
}

- (void)handleMasterChanged:(BOOL)on {
    _masterOn = on;

    // 打开总开关时如果还没选过主题，自动选中第一个，避免「开着却没效果」。
    if (on && _theme < 0) {
        _theme = 0;
        LKSPrefsSetTheme(_theme);
    }
    LKSPrefsSetEnabled(on);
    LKSPrefsPublishState(_masterOn, _theme);

    [self applyStateAnimated:YES];
}

/// 把内存状态刷到界面上（不重建 cell，避免开关闪一下再回弹）。
- (void)applyStateAnimated:(BOOL)animated {
    LKSSwitchCell *masterCell = (LKSSwitchCell *)[_table cellForRowAtIndexPath:
                                                      [NSIndexPath indexPathForRow:0 inSection:LKSSectionMaster]];
    if (masterCell) {
        [masterCell setOn:_masterOn animated:animated];
        [masterCell configureTitle:@"启用全局动态开关"
                          subtitle:_masterOn ? @"已开启，主题将应用到全部开关" : @"已关闭，使用系统原生开关"
                           preview:[self powerIcon]];
    }

    LKSDetailCell *styleCell = (LKSDetailCell *)[_table cellForRowAtIndexPath:
                                                     [NSIndexPath indexPathForRow:0 inSection:LKSSectionStyle]];
    [styleCell configureTitle:@"当前样式" value:[self currentStyleName]];

    [self updateHeader];
}

#pragma mark - 兼容

// 某些 PreferenceLoader 版本会对推入的控制器发 reloadSpecifiers。
- (void)reloadSpecifiers {
    [self loadState];
    [_table reloadData];
    [self updateHeader];
}

- (void)reloadSpecifier:(id)specifier {
    [self reloadSpecifiers];
}

#pragma mark - 注销桌面

- (void)respring {
    NSArray<NSArray *> *attempts = @[
        @[@"/var/jb/usr/bin/sbreload", @[@"sbreload"]],
        @[@"/usr/bin/sbreload",        @[@"sbreload"]],
        @[@"/var/jb/usr/bin/killall",  @[@"killall", @"-9", @"SpringBoard"]],
        @[@"/usr/bin/killall",         @[@"killall", @"-9", @"SpringBoard"]]
    ];

    for (NSArray *attempt in attempts) {
        NSString *path = (NSString *)attempt[0];
        NSArray *args = (NSArray *)attempt[1];
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) continue;

        char **argv = calloc(args.count + 1, sizeof(char *));
        if (!argv) return;
        for (NSUInteger i = 0; i < args.count; i++) {
            argv[i] = (char *)[args[i] UTF8String];
        }
        argv[args.count] = NULL;

        pid_t pid = 0;
        int rc = posix_spawn(&pid, [path UTF8String], NULL, NULL, argv, environ);
        free(argv);
        if (rc == 0) return;
    }
}

@end
