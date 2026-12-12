//
//  RFIPC.h
//  悬浮录音 · HUD 与主 App 之间的通信（文件 + Darwin notify，跨用户都能通）
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#if defined(__cplusplus)
extern "C" {
#endif

extern NSString *const RFCmdNotify;      // 主 App 监听
extern NSString *const RFStatusNotify;   // HUD 监听

NSString *RFCachePath(NSString *name);
void RFWriteFile(NSString *path, NSString *content);
NSString * _Nullable RFReadFile(NSString *path);

// HUD 侧
void RFSendCommand(NSString *cmd);       // start / stop / toggle
NSString *RFReadStatus(void);            // idle / rec <unixtime> / busy / err <text>
void RFHudLog(NSString *msg);            // HUD 进程写主日志，便于排查

// 主 App 侧
NSString * _Nullable RFReadPendingCommand(void);    // 读一次并清掉（旧接口）
NSArray<NSString *> *RFReadPendingCommands(void);    // 读出全部待处理命令（每行 "cmd 时间戳"）
void RFPostStatus(NSString *status);     // 写状态并通知 HUD

// HUD 进程管理（主 App 调用）
BOOL RFHUDIsRunning(void);
BOOL RFStartHUD(void);                   // posix_spawn 自己，root persona，带 -hud
void RFStopHUD(void);

#if defined(__cplusplus)
}
#endif

NS_ASSUME_NONNULL_END