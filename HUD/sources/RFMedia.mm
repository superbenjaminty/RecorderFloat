#import "RFMedia.h"
#import "RFIPC.h"
#import <dlfcn.h>

// MediaRemote 私有命令号：kMRPlay = 0, kMRPause = 1
static const int kRFPauseCommand = 1;
static const int kRFPlayCommand = 0;

static void *gMediaRemote = NULL;
static int (*gSendCommand)(int, CFDictionaryRef) = NULL;
static void (*gGetIsPlaying)(dispatch_queue_t, void (^)(Boolean)) = NULL;

static BOOL gLoaded = NO;
static BOOL gSuspendedByUs = NO;

static void RFMediaLoad(void)
{
    if (gLoaded) return;
    gLoaded = YES;

    gMediaRemote = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
    if (!gMediaRemote) {
        RFHudLog(@"媒体控制 dlopen 失败，录音不暂停媒体");
        return;
    }
    *(void **)(&gSendCommand) = dlsym(gMediaRemote, "MRMediaRemoteSendCommand");
    *(void **)(&gGetIsPlaying) = dlsym(gMediaRemote, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
    RFHudLog([NSString stringWithFormat:@"媒体控制就绪 send=%d query=%d",
              gSendCommand != NULL, gGetIsPlaying != NULL]);
}

void RFMediaPause(void)
{
    RFMediaLoad();
    if (!gSendCommand) return;
    gSendCommand(kRFPauseCommand, NULL);
}

void RFMediaPlay(void)
{
    RFMediaLoad();
    if (!gSendCommand) return;
    gSendCommand(kRFPlayCommand, NULL);
}

BOOL RFMediaIsPlaying(void)
{
    RFMediaLoad();
    if (!gGetIsPlaying) return NO;

    __block Boolean playing = 0;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    gGetIsPlaying(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(Boolean p) {
        playing = p;
        dispatch_semaphore_signal(sem);
    });
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(400 * NSEC_PER_MSEC)));
    return playing ? YES : NO;
}

void RFMediaSuspendIfPlaying(void)
{
    RFMediaLoad();
    if (!gSendCommand) return;

    BOOL playing = RFMediaIsPlaying();
    if (!playing) {
        RFHudLog(@"媒体暂停：当前没有媒体在播，不动它");
        gSuspendedByUs = NO;
        return;
    }
    RFMediaPause();
    gSuspendedByUs = YES;
    RFHudLog(@"媒体暂停：已暂停其它 App 的播放");
}

void RFMediaResumeIfSuspended(void)
{
    if (!gSuspendedByUs) return;
    gSuspendedByUs = NO;
    RFMediaPlay();
    RFHudLog(@"媒体暂停：录音结束，已恢复播放");
}