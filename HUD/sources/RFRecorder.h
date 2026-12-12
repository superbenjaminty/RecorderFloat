//
//  RFRecorder.h
//  悬浮录音 · 在 root 的 HUD 进程里录音
//  普通 App 进程在后台开麦会被 iOS 16 拒绝（-!int / -!rec），
//  HUD 是 root + platform-application，没有 App 前后台生命周期，才是能录的那一侧。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface RFRecorder : NSObject

+ (instancetype)shared;

- (BOOL)isRecording;
- (NSTimeInterval)elapsed;

/// 起录；失败时 errorText 带回原因
- (BOOL)start:(NSString * _Nullable * _Nullable)errorText;
/// 停止并返回 wav 路径（16k/单声道/16bit）
- (nullable NSString *)stop;

@end

NS_ASSUME_NONNULL_END