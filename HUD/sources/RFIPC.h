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
void RFHudLog(NSString *msg);

/// 插入模式：auto（转写完自动 ⌘V）/ clip（只放剪贴板，由用户手动粘贴）
NSString *RFReadInjectMode(void);
NSString *RFInjectModeFilePath(void);            // HUD 进程写主日志，便于排查

// App -> HUD 的命令（快捷指令走本地接口触发开始/停止）
extern NSString *const RFHudCmdNotify;
void RFPostHUDCommand(NSString *cmd);
NSString * _Nullable RFReadHUDCommand(void);

// 剪贴板：主 App 后台写不进系统剪贴板（changeCount 被重置），改由 root 的 HUD 写
extern NSString *const RFClipNotify;
void RFPostClipText(NSString *text);     // 主 App 调用：把文本交给 HUD
NSString * _Nullable RFReadClipText(void); // HUD 调用：取出文本

// 主 App 侧
NSString * _Nullable RFReadPendingCommand(void);    // 读一次并清掉（旧接口）
NSArray<NSString *> *RFReadPendingCommands(void);    // 读出全部待处理命令（每行 "cmd 时间戳"）
void RFPostStatus(NSString *status);     // 写状态并通知 HUD

// HUD 进程管理（主 App 调用）
BOOL RFHUDIsRunning(void);
void RFPostHUDHeartbeat(void);          // HUD 每 5 秒续一次心跳
BOOL RFStartHUD(void);
/// 不看心跳，直接把旧 pid 文件清掉重新 spawn（用于"心跳还新鲜但端口没人听"的假活情况）
BOOL RFRestartHUD(void);

/// 用 root 身份运行一次 -exit，强杀当前悬浮球（普通 App 身份杀不动 root 进程）
BOOL RFKillHUDBySelf(void);                   // posix_spawn 自己，root persona，带 -hud
void RFStopHUD(void);

#if defined(__cplusplus)
}
#endif

NS_ASSUME_NONNULL_END