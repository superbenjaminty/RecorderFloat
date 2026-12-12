#import <Foundation/Foundation.h>

// v6.7 实验：让 root HUD 自己往系统通用剪贴板写字，看能不能绕开"只有前台 App 能写"的限制。
// 全部结果写进日志；成功的话以后可以彻底去掉快捷指令那一环。
void RFClipProbeWrite(NSString *text);