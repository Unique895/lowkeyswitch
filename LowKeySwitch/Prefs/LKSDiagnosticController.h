//
//  LKSDiagnosticController.h
//  低调开关 - 诊断报告页
//
//  1.9.6：把诊断信息做进设置面板，用户在 App 内直接看状态 + 日志正文，
//  一键复制粘贴即可发回，彻底绕开 Filza 导出日志时只能拿到「路径引用卡片」
//  （ft=7 的 plist 快捷方式）的问题。
//

#import <Preferences/PSViewController.h>

@interface LKSDiagnosticController : PSViewController
@end
