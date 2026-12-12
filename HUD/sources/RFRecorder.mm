//
//  RFRecorder.mm
//  root 进程侧录音：AVAudioEngine 采集 → 转 16k/单声道/16bit → 手写 wav
//

#import "RFRecorder.h"
#import "RFMedia.h"
#import "RFIPC.h"
#import <AVFoundation/AVFoundation.h>
#import <sys/stat.h>

@implementation RFRecorder {
    AVAudioEngine *_engine;
    AVAudioConverter *_conv;
    AVAudioFormat *_tgt;
    NSFileHandle *_fh;
    NSUInteger _bytes;
    NSDate *_startedAt;
    NSString *_path;
    BOOL _rec;
    BOOL _loggedFirst;
}

+ (instancetype)shared
{
    static RFRecorder *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [RFRecorder new]; });
    return s;
}

- (BOOL)isRecording { return _rec; }

- (NSTimeInterval)elapsed { return _startedAt ? -_startedAt.timeIntervalSinceNow : 0; }

- (BOOL)start:(NSString **)errorText
{
    if (_rec) return YES;

    NSError *e = nil;
    // v6.4：录音前把别的 App 的媒体暂停，否则外放的音乐会被麦克风收进去
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        RFMediaSuspendIfPlaying();
    });
    RFHudLog(@"录音1 准备 setCategory");
    AVAudioSession *s = [AVAudioSession sharedInstance];
    [s setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
    if (![s setCategory:AVAudioSessionCategoryPlayAndRecord
                   mode:AVAudioSessionModeDefault
                options:(AVAudioSessionCategoryOptionMixWithOthers |
                         AVAudioSessionCategoryOptionDefaultToSpeaker)
                  error:&e]) {
        RFHudLog([NSString stringWithFormat:@"HUD 录音 setCategory 失败 %ld", (long)e.code]);
        if (errorText) *errorText = [NSString stringWithFormat:@"setCategory %ld", (long)e.code];
        return NO;
    }
    RFHudLog(@"录音2 setCategory 完成，准备 setActive");
    if (![s setActive:YES error:&e]) {
        RFHudLog([NSString stringWithFormat:@"HUD 录音 setActive 失败 %ld", (long)e.code]);
        if (errorText) *errorText = [NSString stringWithFormat:@"setActive %ld", (long)e.code];
        return NO;
    }

    RFHudLog(@"录音3 setActive 完成，建 engine");
    AVAudioEngine *engine = [AVAudioEngine new];
    AVAudioInputNode *input = engine.inputNode;
    AVAudioFormat *inFmt = [input inputFormatForBus:0];
    if (inFmt.sampleRate <= 0 || inFmt.channelCount == 0) {
        RFHudLog(@"HUD 录音失败：没有输入格式");
        if (errorText) *errorText = @"没有输入格式";
        return NO;
    }
    AVAudioFormat *tgt = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16
                                                          sampleRate:16000
                                                            channels:1
                                                         interleaved:YES];
    AVAudioConverter *conv = [[AVAudioConverter alloc] initFromFormat:inFmt toFormat:tgt];
    if (!conv) {
        RFHudLog(@"HUD 录音失败：转换器建不起来");
        if (errorText) *errorText = @"转换器建不起来";
        return NO;
    }

    NSString *dir = @"/var/mobile/Library/Caches/rec";
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"hud-%@.wav", NSUUID.UUID.UUIDString]];
    [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
    chmod(path.fileSystemRepresentation, 0666);
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        RFHudLog([NSString stringWithFormat:@"HUD 录音失败：建不了文件 %@", path]);
        if (errorText) *errorText = @"建不了文件";
        return NO;
    }

    _tgt = tgt;
    _conv = conv;
    _fh = fh;
    _path = path;
    _bytes = 0;
    _loggedFirst = NO;
    [fh writeData:[self wavHeader:0]];

    __weak RFRecorder *weakSelf = self;
    RFHudLog(@"录音4 装 tap");
    [input installTapOnBus:0 bufferSize:2048 format:inFmt block:^(AVAudioPCMBuffer *buf, AVAudioTime *when) {
        RFRecorder *sf = weakSelf;
        if (!sf) return;
        @autoreleasepool { [sf consume:buf]; }
    }];

    [engine prepare];
    RFHudLog(@"录音5 准备 engine.start");
    if (![engine startAndReturnError:&e]) {
        [input removeTapOnBus:0];
        [fh closeFile];
        RFHudLog([NSString stringWithFormat:@"HUD 录音 engine.start 失败 %ld", (long)e.code]);
        if (errorText) *errorText = [NSString stringWithFormat:@"engine.start %ld", (long)e.code];
        _fh = nil; _conv = nil; _path = nil;
        return NO;
    }

    _engine = engine;
    _rec = YES;
    RFHudLog(@"录音6 engine 已启动，录音进行中");
    _startedAt = [NSDate date];
    RFHudLog([NSString stringWithFormat:@"HUD 录音开始 %@ %.0fHz/%uch",
              path.lastPathComponent, inFmt.sampleRate, inFmt.channelCount]);
    return YES;
}

- (void)consume:(AVAudioPCMBuffer *)buf
{
    if (!_rec || !_conv || !_fh || !_tgt) return;

    double ratio = 16000.0 / buf.format.sampleRate;
    AVAudioFrameCount cap = (AVAudioFrameCount)(buf.frameLength * ratio + 64);
    AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:_tgt frameCapacity:cap];
    if (!out) return;

    __block BOOL fed = NO;
    NSError *err = nil;
    AVAudioConverterOutputStatus st = [_conv convertToBuffer:out error:&err
        withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount n, AVAudioConverterInputStatus *status) {
            if (fed) { *status = AVAudioConverterInputStatus_NoDataNow; return nil; }
            fed = YES;
            *status = AVAudioConverterInputStatus_HaveData;
            return buf;
        }];
    if (err) {
        RFHudLog([NSString stringWithFormat:@"HUD 录音转换失败 %ld", (long)err.code]);
        return;
    }
    if (!_loggedFirst) {
        _loggedFirst = YES;
        RFHudLog([NSString stringWithFormat:@"HUD 首帧 out=%u in=%u status=%ld",
                  out.frameLength, buf.frameLength, (long)st]);
    }
    if (out.frameLength == 0 || !out.int16ChannelData) return;

    NSUInteger bytes = (NSUInteger)out.frameLength * 2;
    NSData *data = [NSData dataWithBytes:out.int16ChannelData[0] length:bytes];
    @try {
        [_fh writeData:data];
        _bytes += bytes;
    } @catch (NSException *ex) {
        RFHudLog([NSString stringWithFormat:@"HUD 录音写盘异常 %@", ex.reason]);
    }
}

- (NSString *)stop
{
    if (!_rec) return nil;
    _rec = NO;

    if (_engine) {
        [_engine.inputNode removeTapOnBus:0];
        [_engine stop];
        _engine = nil;
    }
    if (_fh) {
        @try {
            [_fh seekToFileOffset:0];
            [_fh writeData:[self wavHeader:_bytes]];
        } @catch (NSException *ex) {}
        [_fh closeFile];
        _fh = nil;
    }
    NSString *path = _path;
    _path = nil;
    _conv = nil;
    _tgt = nil;
    _startedAt = nil;
    RFHudLog([NSString stringWithFormat:@"HUD 录音结束 %@ %lu bytes",
              path.lastPathComponent, (unsigned long)_bytes]);
    // v6.3：录完立刻交还音频会话，让 App 的 playback 会话把声音送回蓝牙耳机
    [[AVAudioSession sharedInstance] setActive:NO
                                  withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                        error:nil];
    // v6.4：录完把刚才暂停的媒体恢复（不是咱暂停的就别动）
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        RFMediaResumeIfSuspended();
    });
    return path;
}

- (NSData *)wavHeader:(NSUInteger)dataBytes
{
    NSMutableData *d = [NSMutableData data];
    void (^le32)(uint32_t) = ^(uint32_t v) {
        uint32_t x = v;
        [d appendBytes:&x length:4];
    };
    void (^le16)(uint16_t) = ^(uint16_t v) {
        uint16_t x = v;
        [d appendBytes:&x length:2];
    };
    [d appendBytes:"RIFF" length:4]; le32((uint32_t)(36 + dataBytes));
    [d appendBytes:"WAVEfmt " length:8]; le32(16); le16(1); le16(1);
    le32(16000); le32(32000); le16(2); le16(16);
    [d appendBytes:"data" length:4]; le32((uint32_t)dataBytes);
    return d;
}

@end