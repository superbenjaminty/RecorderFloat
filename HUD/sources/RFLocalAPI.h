//
//  RFLocalAPI.h
//  由 HUD（root）进程自己监听 127.0.0.1:8765。
//  这样 App 被系统回收也不影响主链路：录音、上传、取文字全在 root 侧完成。
//

#import <Foundation/Foundation.h>

@interface RFLocalAPI : NSObject

+ (instancetype)shared;

/// 快捷指令请求 /start：开始录音（主线程回调）
@property (nonatomic, copy) void (^onStartRequest)(void);
/// 快捷指令请求 /stop
@property (nonatomic, copy) void (^onStopRequest)(void);
/// /wait 把文字交给快捷指令的那一刻（= 文字马上要进剪贴板）
@property (nonatomic, copy) void (^onTextDelivered)(void);

- (BOOL)startOnPort:(uint16_t)port;

/// 线程安全地更新对外状态：idle / rec / busy / done / err
- (void)setPhase:(NSString *)phase reply:(NSString *)reply;
- (NSString *)currentPhase;
- (NSString *)currentReply;

@end