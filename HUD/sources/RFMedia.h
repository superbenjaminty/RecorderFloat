#import <Foundation/Foundation.h>

// v6.4：录音期间把别的 App 的媒体音暂停掉，录完再恢复。
// 走 MediaRemote（root + no-sandbox 才能 dlopen），不用抢占音频会话，
// 因此不会打断 App 自己的保活静音，也不会把蓝牙 A2DP 弄掉。

BOOL RFMediaIsPlaying(void);   // 同步查询，最多等 400ms
void RFMediaPause(void);
void RFMediaPlay(void);

// 开始录音时调用：正在放就暂停，并记住"是咱暂停的"
void RFMediaSuspendIfPlaying(void);
// 录音结束时调用：只有确实是咱暂停的才恢复
void RFMediaResumeIfSuspended(void);