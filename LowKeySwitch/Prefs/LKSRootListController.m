#import "LKSRootListController.h"
#import "LKSThemeRenderer.h"
#import "LKSPrefs.h"
#import <UIKit/UIKit.h>

// 主题行右侧开关的 tag 基址（0x4C4B53 已被「全局开关」占用，避开）
static const NSInteger kLKSThemeSwitchTagBase = 0x4C4B60;

// 行高与左右边距。集中定义，保证分区头、正文、分隔线三者严格对齐。
static const CGFloat kLKSRowHeight = 52.0;
static const CGFloat kLKSSideInset = 16.0;

// 3.7.9：页面必须有不透明底色。
// 3.7.0 起为了去掉系统分组卡片，把 table 和 cell 全设成了 clearColor，
// 整个页面就没有任何一层挡在导航容器的底层内容之上：
//   · 静止时透过页面看到的是被过渡压暗的上一层视图，整页发灰；
//   · 返回手势时上一页内容从底下滑进来，会和本页文字叠在一起。
// 这里用显式动态颜色给容器铺一层不透明底（浅色 #F2F2F7 / 深色纯黑），
// 与系统分组背景一致，同时不依赖系统色在玻璃/材质上下文里的解析结果。
static UIColor *LKSOpaquePageBackground(void) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        if (tc.userInterfaceStyle == UIUserInterfaceStyleDark) {
            return [UIColor colorWithRed:0.0 green:0.0 blue:0.0 alpha:1.0];
        }
        return [UIColor colorWithRed:242.0 / 255.0
                               green:242.0 / 255.0
                                blue:247.0 / 255.0
                               alpha:1.0];
    }];
}

@interface LKSRootListController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, assign) BOOL masterOn;
@property (nonatomic, assign) NSInteger theme;
@property (nonatomic, assign) BOOL diagnosticOn;
@end

// 3.9.3：诊断报告日志文件（设置页负责打开时清空、关闭时删除）。
static NSString * const kLKSDiagLogGlobal = @"/var/mobile/Library/Logs/LowKeySwitch-diag.log";

@implementation LKSRootListController

- (void)loadState {
    LKSPrefsMigrateIfNeeded();
    _masterOn = LKSPrefsEnabled();
    _diagnosticOn = LKSPrefsDiagnostic();
    NSInteger theme = LKSPrefsTheme();
    // 主题被删掉时，原来存下的编号会失效 —— 回退到表里的第一个，不会崩。
    _theme = [LKSThemeRenderer isValidTheme:theme]
                 ? theme : (NSInteger)[LKSThemeRenderer themeAtIndex:0];
}

- (void)loadView {
    // 3.7.9：self.view 改成不透明容器，表格（保持透明）铺在上面。
    // 原来直接把 table 当 self.view 且背景透明，页面没有底色，
    // 返回时上一页会透过来，静止时整页发灰。
    UIView *root = [[UIView alloc] initWithFrame:CGRectZero];
    root.backgroundColor = LKSOpaquePageBackground();
    root.opaque = YES;
    root.clipsToBounds = YES;
    self.view = root;

    UITableView *table = [[UITableView alloc] initWithFrame:root.bounds style:UITableViewStylePlain];
    table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    table.dataSource = self;
    table.delegate = self;
    // 2.7.0：回到「一行一个名字」。
    // 2.6.9 在每行左侧画了一条 38×22 的主题色胶囊，右边又跟一颗真开关，
    // 一颗真开关能把主题讲清楚，左边那排彩色胶囊纯属重复，还把文字挤到
    // 56pt 之外；再配上一句副标题，行高被撑到 68pt，一屏只装得下五行。
    // 现在每行只有「主题名 + 该主题的真实开关」。
    table.rowHeight = kLKSRowHeight;
    table.backgroundColor = [UIColor clearColor];
    table.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
    // separatorColor 会随深浅色自动适配；写死某个灰度在另一种模式下就消失。
    table.separatorColor = [UIColor separatorColor];
    table.separatorInset = UIEdgeInsetsMake(0, kLKSSideInset, 0, 0);
    table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    // 2.7.1：分组标题去掉了，上下间距改由 header 高度精确给出，
    // 系统那层额外的 topPadding 必须归零，否则两处叠加会飘。
    table.sectionHeaderTopPadding = 0.0;
    table.tableFooterView = [self lks_makeTableFooter];
    [root addSubview:table];
    _table = table;
}

// 页面底部的署名与标语。
// 用 tableFooterView 而不是某个分组的 footer：它固定在表格内容末尾，
// 分组怎么增删都不会把这两行挤到尴尬的位置。
- (UIView *)lks_makeTableFooter {
    CGFloat w = [UIScreen mainScreen].bounds.size.width;
    UIView *footer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 96)];
    footer.backgroundColor = [UIColor clearColor];

    UILabel *author = [[UILabel alloc] initWithFrame:CGRectMake(0, 24, w, 18)];
    author.text = @"作者:低调";
    author.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    author.textAlignment = NSTextAlignmentCenter;
    author.textColor = [UIColor secondaryLabelColor];
    author.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [footer addSubview:author];

    UILabel *slogan = [[UILabel alloc] initWithFrame:CGRectMake(0, 46, w, 18)];
    slogan.text = @"不要为了越狱放弃升级的快乐";
    slogan.font = [UIFont systemFontOfSize:12.0];
    slogan.textAlignment = NSTextAlignmentCenter;
    slogan.textColor = [UIColor tertiaryLabelColor];
    slogan.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [footer addSubview:slogan];

    // 2.6.3：把版本号直接显示出来。装没装上、是不是新包，一眼就能看见，
    // 不用再去翻日志里的 ctor 行反推。
    NSString *ver = [[NSBundle bundleForClass:[self class]]
                     objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
    UILabel *version = [[UILabel alloc] initWithFrame:CGRectMake(0, 68, w, 16)];
    version.text = [NSString stringWithFormat:@"版本 %@", ver];
    version.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightRegular];
    version.textAlignment = NSTextAlignmentCenter;
    version.textColor = [UIColor quaternaryLabelColor];
    version.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [footer addSubview:version];

    return footer;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self loadState];
    LKSPrefsPublishState(_masterOn, _theme);
    self.title = @"低调开关";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // tableFooterView 不会自动跟随表格宽度，这里按实际宽度补一次，
    // 免得在分屏 / 横屏下两行文字偏到一边。
    UIView *footer = self.table.tableFooterView;
    if (footer) {
        CGRect f = footer.frame;
        f.size.width = self.table.bounds.size.width;
        footer.frame = f;
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 3.7.9：系统偶尔会把推入页面的底色改回透明，每次出现时重新压一次不透明底，
    // 保证返回 / 再次进入时页面始终是实心背景，不会再透出底层页面。
    [self lks_applyOpaqueBackground];
    [self loadState];
    [self.table reloadData];
}

- (void)lks_applyOpaqueBackground {
    self.view.backgroundColor = LKSOpaquePageBackground();
    self.view.opaque = YES;
    self.view.alpha = 1.0;
    if (self.table.superview != self.view) {
        [self.view addSubview:self.table];
    }
    self.table.frame = self.view.bounds;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    // 3.9.4：第一段三行 —— 全局开关 + 诊断报告 + 一键复制诊断报告。
    return section == 1 ? (NSInteger)[LKSThemeRenderer themeCount] : 3;
}

// 2.7.1：分组标题整块删除 —— 那四个字在说一件用户已经知道的事，
// 还独占一行 36pt。现在只留一块透明占位撑出组间距：
// 页面顶部 14pt 起步，总开关与七款主题之间 28pt，靠留白分组，不靠文字。
- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    UIView *gap = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tableView.bounds.size.width, 1.0)];
    gap.backgroundColor = [UIColor clearColor];
    return gap;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return section == 1 ? 28.0 : 14.0;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section { return nil; }

// 一个 cell 的「选中 / 未选中」外观，cellForRow 和 syncThemeSwitches 共用，
// 避免两处各写一套后慢慢跑偏。
// 2.7.0：只用字重区分。文字统一 labelColor，只有当前那一行加粗 ——
// 用灰色把六行压暗，会让人以为它们是禁用项。
- (void)lks_styleCell:(UITableViewCell *)cell
                 theme:(LKSTheme)theme
              selected:(BOOL)selected {
    (void)theme;
    cell.textLabel.font = [UIFont systemFontOfSize:17.0
                                            weight:(selected ? UIFontWeightSemibold
                                                             : UIFontWeightRegular)];
    cell.textLabel.textColor = [UIColor labelColor];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    // 两个分组现在结构完全一致（单行标题 + 右侧开关），共用一个复用池。
    static NSString * const identifier = @"lks-row";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:identifier];
        cell.backgroundColor = [UIColor clearColor];
        cell.contentView.backgroundColor = [UIColor clearColor];
        cell.selectedBackgroundView = [[UIView alloc] init];
        cell.selectedBackgroundView.backgroundColor = [UIColor clearColor];
    }
    // 复用时可能带着上一行的图 / 右箭头（外部改过就清掉），这里保险归零。
    cell.imageView.image = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;

    if (indexPath.section == 0 && indexPath.row == 0) {
        cell.textLabel.text = @"全局开关";
        cell.textLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
        cell.textLabel.textColor = [UIColor labelColor];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;

        UISwitch *toggle = (UISwitch *)cell.accessoryView;
        if (![toggle isKindOfClass:[UISwitch class]]) {
            toggle = [self lks_makeSwitch];
            cell.accessoryView = toggle;
        }
        toggle.tag = 0x4C4B53;
        // 清除标识：这一颗要按全局当前主题渲染。
        toggle.accessibilityIdentifier = nil;
        toggle.on = _masterOn;
        [toggle removeTarget:self action:NULL forControlEvents:UIControlEventAllEvents];
        [toggle addTarget:self action:@selector(masterChanged:) forControlEvents:UIControlEventValueChanged];
    } else if (indexPath.section == 0 && indexPath.row == 1) {
        // 3.9.3：诊断报告开关。打开→开始记录动画时序；关闭→删除报告。
        cell.textLabel.text = @"诊断报告";
        cell.textLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightRegular];
        cell.textLabel.textColor = [UIColor labelColor];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;

        UISwitch *toggle = (UISwitch *)cell.accessoryView;
        if (![toggle isKindOfClass:[UISwitch class]]) {
            toggle = [self lks_makeSwitch];
            cell.accessoryView = toggle;
        }
        toggle.tag = 0x4C4B54;
        // 不给 preview 标识：这一颗按全局主题渲染即可。
        toggle.accessibilityIdentifier = nil;
        toggle.on = _diagnosticOn;
        [toggle removeTarget:self action:NULL forControlEvents:UIControlEventAllEvents];
        [toggle addTarget:self action:@selector(diagnosticChanged:) forControlEvents:UIControlEventValueChanged];
    } else if (indexPath.section == 0 && indexPath.row == 2) {
        // 3.9.4：一键复制诊断报告。可点击行，不用开关。
        cell.textLabel.text = @"复制诊断报告";
        cell.textLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightRegular];
        cell.textLabel.textColor = [UIColor systemBlueColor];
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        // 复用池里这一行可能带着上一行的开关，清掉 accessoryView。
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        // 行号只表示「表里第几个」，主题编号从注册表取 —— 中间删掉一个主题，
        // 后面的行会自动往前补，不会错位。
        LKSTheme themeAtRow = [LKSThemeRenderer themeAtIndex:(NSUInteger)indexPath.row];
        BOOL selected = (_theme == (NSInteger)themeAtRow);

        cell.textLabel.text = [LKSThemeRenderer nameForTheme:themeAtRow];
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;

        [self lks_styleCell:cell theme:themeAtRow selected:selected];

        UISwitch *toggle = (UISwitch *)cell.accessoryView;
        if (![toggle isKindOfClass:[UISwitch class]]) {
            toggle = [self lks_makeSwitch];
            cell.accessoryView = toggle;
        }
        toggle.tag = kLKSThemeSwitchTagBase + indexPath.row;
        // 2.6.9 的核心：告诉注入层「这一颗用第几个主题渲染」。
        // 注入层解析 accessibilityIdentifier 里的编号，两个二进制因此能对上话，
        // 不必共享任何符号（也不怕类名混淆）。
        toggle.accessibilityIdentifier =
            [NSString stringWithFormat:@"lks.preview.%ld", (long)themeAtRow];
        toggle.on = selected;
        [toggle removeTarget:self action:NULL forControlEvents:UIControlEventAllEvents];
        [toggle addTarget:self action:@selector(themeSwitchChanged:)
         forControlEvents:UIControlEventValueChanged];
    }
    // 创建时就透明,避免首帧闪出白底
    cell.backgroundColor = [UIColor clearColor];
    cell.contentView.backgroundColor = [UIColor clearColor];
    cell.backgroundView = nil;
    cell.selectedBackgroundView = [[UIView alloc] init];
    cell.selectedBackgroundView.backgroundColor = [UIColor clearColor];
    return cell;
}

// 分组圆角卡片彻底透明:
// cell 本身、contentView、系统给的圆角 backgroundView、选中背景全部清掉。
// 用 willDisplayCell 兜底 —— cell 是复用的,只在 cellForRow 里设一次,
// 复用时系统可能把圆角白底重新挂回来,这里在「即将显示」时再压一次透明。
- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell
forRowAtIndexPath:(NSIndexPath *)indexPath {
    cell.backgroundColor = [UIColor clearColor];
    cell.contentView.backgroundColor = [UIColor clearColor];
    cell.backgroundView = nil;
    cell.selectedBackgroundView = [[UIView alloc] init];
    cell.selectedBackgroundView.backgroundColor = [UIColor clearColor];
    for (UIView *sub in cell.contentView.subviews) sub.backgroundColor = [UIColor clearColor];
}

#pragma mark - 主题行

// 全局开关与主题行开关必须完全一致：同一个原生尺寸（51×31）、同一个开启色、
// 不做任何缩放。统一由这里创建，避免两处参数各写一遍后慢慢跑偏。
// CGAffineTransformIdentity 是给复用 cell 兜底的：若某个 cell 曾被外部改过
// transform，重新取用时会恢复原尺寸。
- (UISwitch *)lks_makeSwitch {
    UISwitch *toggle = [[UISwitch alloc] initWithFrame:CGRectMake(0, 0, 51, 31)];
    toggle.transform = CGAffineTransformIdentity;
    toggle.onTintColor = [UIColor systemBlueColor];
    return toggle;
}

- (void)masterChanged:(UISwitch *)toggle {
    _masterOn = toggle.on;
    LKSPrefsSetEnabled(_masterOn);
    LKSPrefsPublishState(_masterOn, _theme);
}

// 3.9.3：诊断报告开关。
//   打开 → 清空旧报告、写偏好、发广播（各进程据此开始记录动画时序）；
//   关闭 → 写偏好、发广播（各进程据此停止并记录下降沿删日志），
//          设置页自己再删一次全局日志，确保「关闭即删除报告」。
- (void)diagnosticChanged:(UISwitch *)toggle {
    _diagnosticOn = toggle.on;
    LKSPrefsSetDiagnostic(_diagnosticOn);

    NSFileManager *fm = [NSFileManager defaultManager];
    if (_diagnosticOn) {
        // 每次打开都是一份全新报告：清掉上一次的内容。
        [fm createFileAtPath:kLKSDiagLogGlobal contents:[NSData data] attributes:nil];
    } else {
        // 关闭即删除报告。
        if ([fm fileExistsAtPath:kLKSDiagLogGlobal]) {
            [fm removeItemAtPath:kLKSDiagLogGlobal error:NULL];
        }
    }
    // publish 会把诊断位塞进 notify state + post 广播，沙盒里的时钟 App
    // 靠这条通道同步开关诊断日志（它读不到设置页进程的偏好）。
    LKSPrefsPublishState(_masterOn, _theme);
}

#pragma mark - 3.9.4 一键复制诊断报告

// 把一行按首尾空白裁掉；诊断行都带 [时间戳 prog] 前缀，去重时整行比对即可。
// SpringBoard 的 harvest 会把沙盒日志重复并进全局文件，所以必须按行去重，
// 否则同一帧会在报告里出现两三次，反而看不清时序。
- (NSString *)lks_collectDiagnosticReport {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];

    // 主文件：非沙盒进程 + SpringBoard harvest 汇总后的全局报告。
    [paths addObject:kLKSDiagLogGlobal];
    // 少数进程能写这里，harvest 也会并一份到主文件，这里再读一遍兜底。
    [paths addObject:@"/var/mobile/Documents/LowKeySwitch-diag.log"];

    // 沙盒 App（时钟）写不进全局目录，日志留在各自容器的 Documents 里，
    // 靠 SpringBoard 的 harvest 合并。复制时若 harvest 还没轮到（5 秒节流），
    // 直接再扫一遍容器，保证刚复现的操作也在报告里。
    NSString *containers = @"/var/mobile/Containers/Data/Application";
    NSArray<NSString *> *uuids = [fm contentsOfDirectoryAtPath:containers error:NULL];
    for (NSString *uuid in uuids ?: @[]) {
        NSString *p = [[containers stringByAppendingPathComponent:uuid]
                       stringByAppendingPathComponent:@"Documents/LowKeySwitch-diag.log"];
        [paths addObject:p];
    }

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *path in paths) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data || data.length == 0) continue;
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!text) continue;
        [text enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
            NSString *clean = [line stringByTrimmingCharactersInSet:
                               [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (clean.length == 0 || [seen containsObject:clean]) return;
            [seen addObject:clean];
            [lines addObject:clean];
        }];
    }
    if (lines.count == 0) return @"";

    // 顶部加一行说明，方便你一眼看到版本、设备名和行数。
    NSString *device = [[UIDevice currentDevice] name] ?: @"iPhone";
    NSString *header = [NSString stringWithFormat:
                        @"=== 低调开关 诊断报告 | %@ | %lu 行 ===",
                        device, (unsigned long)lines.count];
    NSMutableArray *out = [NSMutableArray arrayWithObject:header];
    [out addObjectsFromArray:lines];
    return [out componentsJoinedByString:@"\n"];
}

// 点「复制诊断报告」：收集 → 写入系统剪贴板 → 弹结果提示。
- (void)copyDiagnosticReport {
    NSString *report = [self lks_collectDiagnosticReport];
    UIAlertController *alert;
    if (report.length == 0) {
        alert = [UIAlertController alertControllerWithTitle:@"报告还是空的"
                        message:@"请先打开「诊断报告」开关，再去时钟 App 切换几下开关复现问题，回来点这里即可复制。"
                        preferredStyle:UIAlertControllerStyleAlert];
    } else {
        [UIPasteboard generalPasteboard].string = report;
        NSUInteger lines = [[report componentsSeparatedByString:@"\n"] count] - 1;
        alert = [UIAlertController alertControllerWithTitle:@"已复制诊断报告"
                        message:[NSString stringWithFormat:@"共 %lu 行已复制到剪贴板，直接粘贴发给我就行。",
                                 (unsigned long)lines]
                        preferredStyle:UIAlertControllerStyleAlert];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                             style:UIAlertActionStyleDefault
                                           handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// 切换主题：写 prefs → 通知 SpringBoard → 同步所有可见行的开关。
// 开关是单选语义，打开一个就要把其它的关掉。
- (void)applyThemeAtIndex:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)[LKSThemeRenderer themeCount]) return;
    LKSTheme theme = [LKSThemeRenderer themeAtIndex:(NSUInteger)row];
    if (![LKSThemeRenderer isValidTheme:theme]) return;
    if ((NSInteger)theme != _theme) {
        _theme = (NSInteger)theme;
        LKSPrefsSetTheme(_theme);
        LKSPrefsPublishState(_masterOn, _theme);
    }
    [self syncThemeSwitches];
}

// 2.7.0：除开关的 on/off，还要同步「字重」——
// 否则点了行只看到右侧球位移，文字仍停在旧的那一行，看着像没切过去。
- (void)syncThemeSwitches {
    for (UITableViewCell *cell in self.table.visibleCells) {
        NSIndexPath *ip = [self.table indexPathForCell:cell];
        if (ip.section != 1) continue;
        LKSTheme themeAtRow = [LKSThemeRenderer themeAtIndex:(NSUInteger)ip.row];
        BOOL shouldOn = ((NSInteger)themeAtRow == _theme);
        [self lks_styleCell:cell theme:themeAtRow selected:shouldOn];
        if (![cell.accessoryView isKindOfClass:[UISwitch class]]) continue;
        UISwitch *sw = (UISwitch *)cell.accessoryView;
        if (sw.on != shouldOn) [sw setOn:shouldOn animated:YES];
    }
}

- (void)themeSwitchChanged:(UISwitch *)toggle {
    NSInteger row = toggle.tag - kLKSThemeSwitchTagBase;
    if (row < 0 || row >= (NSInteger)[LKSThemeRenderer themeCount]) return;
    LKSTheme themeAtRow = [LKSThemeRenderer themeAtIndex:(NSUInteger)row];

    if (!toggle.on) {
        // 关掉开关等于「取消选中」，但开关必须有一个是开的：
        // 当前主题那一行恢复成开，其它行本来就不该是开。
        [toggle setOn:((NSInteger)themeAtRow == _theme) animated:YES];
        return;
    }
    [self applyThemeAtIndex:row];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0 && indexPath.row == 2) {
        [self copyDiagnosticReport];
    } else if (indexPath.section == 1) {
        [self applyThemeAtIndex:indexPath.row];
    }
}

- (void)reloadSpecifiers {
    [self loadState];
    [self.table reloadData];
}

- (void)reloadSpecifier:(id)specifier { [self reloadSpecifiers]; }

@end
