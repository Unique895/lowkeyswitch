//
//  LKSRootListController.m
//  低调开关 - 主控制板面（2.3.0 · 纯列表）
//
//  2.2.0：去掉顶部大图、砍掉二级预览页，主题直接列在首页。
//  2.3.0：再去掉所有说明脚注、版本行与诊断报告入口。
//         整页只剩三块 —— 启用开关、三套主题（带真实缩略图）、注销。
//         没有任何一行是「点开也没用」的装饰。
//

#import "LKSRootListController.h"
#import "LKSCells.h"
#import "LKSThemeRenderer.h"
#import "LKSPrefs.h"

#import <UIKit/UIKit.h>
#import <spawn.h>
#include <stdlib.h>

#define LKS_VERSION @"2.3.0"

extern char **environ;

typedef NS_ENUM(NSInteger, LKSSection) {
    LKSSectionMaster = 0,   // 启用
    LKSSectionTheme,        // 主题
    LKSSectionApply,        // 应用更改
    LKSSectionCount
};

@interface LKSRootListController () <UITableViewDataSource, UITableViewDelegate>
@end

@implementation LKSRootListController {
    UITableView *_table;
    BOOL         _masterOn;
    NSInteger    _theme;        // -1 表示尚未选择
}

#pragma mark - 状态

- (void)loadState {
    LKSPrefsMigrateIfNeeded();
    _masterOn = LKSPrefsEnabled();
    NSInteger theme = LKSPrefsTheme();
    NSInteger count = (NSInteger)[LKSThemeRenderer themeCount];
    if (theme < 0 || theme >= count) theme = -1;
    _theme = theme;
}

#pragma mark - 视图

- (void)loadView {
    UITableView *table = [[UITableView alloc] initWithFrame:CGRectZero
                                                      style:UITableViewStyleInsetGrouped];
    table.dataSource = self;
    table.delegate = self;
    table.backgroundColor = [UIColor systemGroupedBackgroundColor];
    table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    table.sectionHeaderTopPadding = 24.0;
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
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self loadState];
    [_table reloadData];
}

#pragma mark - 数据源

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return LKSSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == LKSSectionTheme) return (NSInteger)[LKSThemeRenderer themeCount];
    return 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case LKSSectionMaster: return @"启用";
        case LKSSectionTheme:  return @"主题";
        case LKSSectionApply:  return @"应用更改";
        default:               return nil;
    }
}

// 2.3.0：不再有任何脚注文案，整页保持干净。

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    switch (indexPath.section) {
        case LKSSectionMaster: return 60.0;
        case LKSSectionTheme:  return 58.0;
        case LKSSectionApply:  return 48.0;
        default:               return 44.0;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    switch (indexPath.section) {
        case LKSSectionMaster: {
            LKSSwitchCell *cell = (LKSSwitchCell *)[self reusableCellOfClass:[LKSSwitchCell class]
                                                                  identifier:@"master"];
            [cell configureTitle:@"启用主题" subtitle:nil preview:nil];
            [cell setRowEnabled:YES];
            [cell setOn:_masterOn animated:NO];
            __weak typeof(self) weakSelf = self;
            cell.onToggle = ^(BOOL on) { [weakSelf handleMasterChanged:on]; };
            return cell;
        }
        case LKSSectionTheme: {
            NSInteger theme = indexPath.row;
            LKSThemeCell *cell = (LKSThemeCell *)[self reusableCellOfClass:[LKSThemeCell class]
                                                                identifier:@"theme"];
            [cell configureTitle:[LKSThemeRenderer nameForTheme:(LKSTheme)theme]
                        subtitle:nil
                         preview:[LKSThemeRenderer previewImageForTheme:(LKSTheme)theme]
                        selected:(theme == _theme)];
            return cell;
        }
        case LKSSectionApply: {
            LKSActionCell *cell = (LKSActionCell *)[self reusableCellOfClass:[LKSActionCell class]
                                                                  identifier:@"action"];
            [cell configureTitle:@"注销桌面" accent:[UIColor systemRedColor]];
            return cell;
        }
        default: {
            LKSActionCell *cell = (LKSActionCell *)[self reusableCellOfClass:[LKSActionCell class]
                                                                  identifier:@"action"];
            [cell configureTitle:@"注销桌面" accent:[UIColor systemRedColor]];
            return cell;
        }
    }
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

    if (indexPath.section == LKSSectionTheme) {
        [self selectTheme:indexPath.row];
        return;
    }
    if (indexPath.section == LKSSectionApply) {
        [self respring];
        return;
    }
}

- (void)selectTheme:(NSInteger)theme {
    if (theme == _theme) return;
    _theme = theme;
    LKSPrefsSetTheme(theme);
    LKSPrefsPublishState(_masterOn, _theme);
    [self reloadThemeRows];
}

- (void)reloadThemeRows {
    NSInteger count = (NSInteger)[LKSThemeRenderer themeCount];
    NSMutableArray<NSIndexPath *> *paths = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
    for (NSInteger i = 0; i < count; i++) {
        [paths addObject:[NSIndexPath indexPathForRow:i inSection:LKSSectionTheme]];
    }
    [_table reloadRowsAtIndexPaths:paths withRowAnimation:UITableViewRowAnimationNone];
}

- (void)handleMasterChanged:(BOOL)on {
    _masterOn = on;

    // 打开总开关时如果还没选过主题，自动选中第一个，避免「开着却没效果」。
    if (on && _theme < 0) {
        _theme = 0;
        LKSPrefsSetTheme(_theme);
        [self reloadThemeRows];
    }
    LKSPrefsSetEnabled(on);
    LKSPrefsPublishState(_masterOn, _theme);

    // 只改这一行，不整表 reload —— 否则开关会闪一下再回弹。
    LKSSwitchCell *cell = (LKSSwitchCell *)[_table cellForRowAtIndexPath:
                                                [NSIndexPath indexPathForRow:0 inSection:LKSSectionMaster]];
    if (cell) {
        [cell setOn:_masterOn animated:YES];
        [cell configureTitle:@"启用主题" subtitle:nil preview:nil];
    }
}

#pragma mark - 兼容

// 某些 PreferenceLoader 版本会对推入的控制器发 reloadSpecifiers。
- (void)reloadSpecifiers {
    [self loadState];
    [_table reloadData];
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
