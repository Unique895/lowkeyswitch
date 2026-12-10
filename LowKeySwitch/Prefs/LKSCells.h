//
//  LKSCells.h
//  低调开关 - 设置页自定义单元格
//
//  为什么不用 PSSwitchCell：
//  PSSwitchCell 依赖 PSListController 的 specifier / defaults 链路，
//  在 rootless iOS 16 上出现过「开关点了不动」的问题。这里用真实的
//  UISwitch + target/action，状态由控制器自己维护，点击必定有反馈。
//

#import <UIKit/UIKit.h>

typedef void (^LKSToggleHandler)(BOOL on);

@interface LKSSwitchCell : UITableViewCell

@property (nonatomic, strong, readonly) UISwitch *toggle;
@property (nonatomic, copy) LKSToggleHandler onToggle;

- (void)configureTitle:(NSString *)title
              subtitle:(NSString *)subtitle
               preview:(UIImage *)preview;

- (void)setOn:(BOOL)on animated:(BOOL)animated;
- (void)setRowEnabled:(BOOL)enabled;

@end

@interface LKSActionCell : UITableViewCell

- (void)configureTitle:(NSString *)title accent:(UIColor *)accent;

@end

@interface LKSValueCell : UITableViewCell

- (void)configureTitle:(NSString *)title value:(NSString *)value;

@end

/// 参考插件 PSLinkListCell「当前样式」那一行的等价实现：
/// 左标题 + 右当前值 + 右侧箭头，点击进入样式预览子页。
@interface LKSDetailCell : UITableViewCell

- (void)configureTitle:(NSString *)title value:(NSString *)value;

@end

/// 主题行：左标题 + 副标题，右侧是圆形主题图标（38 x 38），
/// 最右一个选中勾。点一下即切换，不再进二级页面 —— 极简白的第一步
/// 就是把层级砍掉。
@interface LKSThemeCell : UITableViewCell

- (void)configureTitle:(NSString *)title
              subtitle:(NSString *)subtitle
               preview:(UIImage *)preview
              selected:(BOOL)selected;

@end
