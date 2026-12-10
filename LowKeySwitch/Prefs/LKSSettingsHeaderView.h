//
//  LKSSettingsHeaderView.h
//  低调开关 - 设置页顶部卡片（图标 + 标题 + 副标题 + 状态角标）
//

#import <UIKit/UIKit.h>

@interface LKSSettingsHeaderView : UIView

@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, copy) NSString *badge;

- (void)setPreviewImage:(UIImage *)image;

@end
