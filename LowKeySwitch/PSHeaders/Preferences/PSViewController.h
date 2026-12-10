//
//  PSViewController.h —— 本地桩头文件（仅用于编译）
// ---------------------------------------------------------------------
//  iOS SDK 里不含 Preferences 私有框架的头文件，Xcode 16.4 / iOS 18.5 SDK
//  编译设置面板 bundle 时会报：
//      'Preferences/PSViewController.h' file not found
//
//  我们只在头文件里把 PSViewController 当作基类使用，界面全部用 UIKit 绘制，
//  没有调用 Preferences 的任何私有方法。所以这里声明一个「同名、同父类」的
//  桩类即可：编译期满足类型检查，运行期真正的实现由设置 App 自己加载的
//  Preferences 框架提供（链接时用 -undefined dynamic_lookup）。
//

#import <UIKit/UIKit.h>

@interface PSViewController : UIViewController
@end
