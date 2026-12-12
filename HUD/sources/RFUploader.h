//
//  RFUploader.h
//  HUD（root）侧自己上传：摆脱 App 生命周期，App 被杀也不影响转写
//

#import <Foundation/Foundation.h>

@interface RFUploader : NSObject

/// 同步上传一个 wav，成功返回文字，失败返回 nil 并把原因写进 errorText
+ (NSString *)transcribeFile:(NSString *)path error:(NSString **)errorText;

@end