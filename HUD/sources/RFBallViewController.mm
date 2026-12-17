//
//  RFBallViewController.mm
//  悬浮录音 · 球：单击开始、长按停止、可拖动
//

#import "RFBallViewController.h"
#import "RFIPC.h"
#import "RFRecorder.h"
#import "RFLocalAPI.h"
#import "RFUploader.h"
#import <notify.h>
#import <dlfcn.h>
#import <sys/stat.h>
#import <QuartzCore/QuartzCore.h>

static const CGFloat kBallSize = 62.0;

/// 只有球本身接收触摸，其余区域让给下面的 App
@interface RFPassThroughView : UIView
@property (nonatomic, weak) UIView *hitTarget;
@end

@implementation RFPassThroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event
{
    if (self.hitTarget) {
        CGPoint p = [self convertPoint:point toView:self.hitTarget];
        if ([self.hitTarget pointInside:p withEvent:event]) {
            return [super hitTest:point withEvent:event];
        }
    }
    return nil;
}
@end

@interface RFBallView : UIView
@property (nonatomic, strong) UIView *circle;
@property (nonatomic, strong) UIImageView *icon;
@property (nonatomic, strong) UILabel *caption;
@end

@implementation RFBallView

- (instancetype)initWithFrame:(CGRect)frame
{
    if (self = [super initWithFrame:frame]) {
        self.backgroundColor = [UIColor clearColor];

        _circle = [[UIView alloc] initWithFrame:self.bounds];
        _circle.layer.cornerRadius = kBallSize / 2;
        _circle.layer.masksToBounds = YES;
        _circle.userInteractionEnabled = NO;
        [self addSubview:_circle];

        _icon = [[UIImageView alloc] initWithFrame:CGRectMake(0, 8, kBallSize, 26)];
        _icon.contentMode = UIViewContentModeScaleAspectFit;
        _icon.userInteractionEnabled = NO;
        [self addSubview:_icon];

        _caption = [[UILabel alloc] initWithFrame:CGRectMake(0, 34, kBallSize, 16)];
        _caption.textAlignment = NSTextAlignmentCenter;
        _caption.font = [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightMedium];
        _caption.textColor = [UIColor whiteColor];
        _caption.userInteractionEnabled = NO;
        [self addSubview:_caption];
    }
    return self;
}

@end

@interface RFBallViewController ()
- (void)refreshFromStatus:(BOOL)force;
- (void)setBallVisible:(BOOL)visible;
- (void)uploadRecording:(NSString *)path;
- (void)flashReady;
- (void)applyState:(NSString *)state;
- (void)flashHint:(NSString *)text keep:(NSTimeInterval)sec;
- (void)tick;
@end

@implementation RFBallViewController {
    RFPassThroughView *_root;
    RFBallView *_ball;
    NSTimer *_ticker;
    NSDate *_recordStart;
    NSString *_state;      // idle / rec / busy / err
    NSString *_lastRaw;    // 上次读到的状态文件内容
    NSTimeInterval _stateSince;
    BOOL _unconfirmed;     // 刚发过 start，还没等到 App 回报 rec
    BOOL _hudRecording;    // 由 HUD 这个 root 进程自己在录
    BOOL _ballVisible;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    _root = [[RFPassThroughView alloc] initWithFrame:self.view.bounds];
    _root.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _root.backgroundColor = [UIColor clearColor];
    [self.view addSubview:_root];

    CGRect screen = [UIScreen mainScreen].bounds;
    _ball = [[RFBallView alloc] initWithFrame:CGRectMake(screen.size.width - kBallSize - 10,
                                                         screen.size.height * 0.45,
                                                         kBallSize, kBallSize)];
    [_root addSubview:_ball];
    _root.hitTarget = nil;
    _ball.hidden = YES;
    _ballVisible = NO;

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap)];
    [_ball addGestureRecognizer:tap];

    UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPress:)];
    press.minimumPressDuration = 0.55;
    [_ball addGestureRecognizer:press];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [_ball addGestureRecognizer:pan];

    _state = @"";
    [self refreshFromStatus:YES];
    RFHudLog(@"球已就位");

    __weak RFBallViewController *weakSelf = self;
    int token = 0;
    notify_register_dispatch(RFStatusNotify.UTF8String, &token, dispatch_get_main_queue(), ^(int t) {
        [weakSelf refreshFromStatus:NO];
    });

    // 心跳：让 App 能判断"球还活着"，同时不再用 proc_pidpath（普通用户查不了 root 进程）
    // 心跳本身不能停（App 靠它判断球还在），但"存活"日志别刷屏：
    // 状态一变立刻记一条，其余每 10 分钟报一次平安。旧版是固定 30 秒一条，
    // 挂一天就多出近三千行废话，翻日志时真正有用的那几行被埋掉。
    static int beat = 0;
    __block NSString *loggedState = @"";
    __block NSTimeInterval lastAliveLog = 0;
    NSTimeInterval startedAt = [[NSDate date] timeIntervalSince1970];
    RFPostHUDHeartbeat();
    [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
        RFPostHUDHeartbeat();
        beat++;
        RFBallViewController *me = weakSelf;
        NSString *st = me->_state ?: @"";
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        BOOL changed = ![st isEqualToString:loggedState];
        BOOL due = (now - lastAliveLog) >= 600;
        if (changed || due) {
            RFHudLog([NSString stringWithFormat:@"HUD 存活 pid=%d 状态=%@ 已运行 %.0f 分钟",
                      getpid(), st, (now - startedAt) / 60.0]);
            loggedState = st;
            lastAliveLog = now;
        }
    }];

    // 快捷指令（经本地接口）发来的 start / stop
    int hudCmdToken = 0;
    notify_register_dispatch(RFHudCmdNotify.UTF8String, &hudCmdToken, dispatch_get_main_queue(), ^(int t) {
        NSString *cmd = RFReadHUDCommand();
        if (!cmd.length) return;
        RFHudLog([NSString stringWithFormat:@"本地接口命令 %@", cmd]);
        if ([cmd isEqualToString:@"start"]) {
            // 上次 stop 可能没送到，状态卡在 rec；实际没在录就先复位
            if ([_state isEqualToString:@"rec"] && !_hudRecording && ![[RFRecorder shared] isRecording]) {
                RFHudLog(@"命令 start：状态卡在 rec 但实际没在录，复位为 idle");
                [self applyState:@"idle"];
            }
            RFHudLog(@"命令 start：开始调用 onTap");
            [self onTap];
            RFHudLog(@"命令 start：onTap 已返回");
        } else if ([cmd isEqualToString:@"stop"]) {
            [self onLongPress:nil];
        } else if ([cmd isEqualToString:@"pasted"]) {
            // 注入成功：文字已经在输入框里，不必再提示"可粘贴"
            [self setBallVisible:YES];
            [self flashHint:@"已插入" keep:1.2];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (![self->_state isEqualToString:@"rec"]) [self setBallVisible:NO];
            });
        } else if ([cmd isEqualToString:@"show"]) {
            [self setBallVisible:YES];
        } else if ([cmd isEqualToString:@"hide"]) {
            [self applyState:@"idle"];
        } else if ([cmd isEqualToString:@"quit"]) {
            RFHudLog(@"收到 quit，悬浮球退出");
            unlink("/var/mobile/Library/Caches/com.recorderfloat.hud.pid");
            exit(0);
        }
    });

    int clipToken = 0;
    notify_register_dispatch(RFClipNotify.UTF8String, &clipToken, dispatch_get_main_queue(), ^(int t) {
        NSString *text = RFReadClipText();
        if (!text.length) return;
        UIPasteboard *pb = [UIPasteboard generalPasteboard];
        NSInteger before = pb.changeCount;
        pb.string = text;
        NSString *back = pb.string;
        RFHudLog([NSString stringWithFormat:@"HUD 写剪贴板 changeCount %ld->%ld 回读 %lu 字（原文 %lu 字）",
                  (long)before, (long)pb.changeCount,
                  (unsigned long)back.length, (unsigned long)text.length]);
        if (![back isEqualToString:text]) {
            RFHudLog(@"HUD 剪贴板回读不一致");
        }
    });

    // root 进程自己监听接口：App 被系统回收也不影响这条链路
    RFLocalAPI *api = [RFLocalAPI shared];
    api.onStartRequest = ^{ [weakSelf onTap]; };
    api.onStopRequest = ^{ [weakSelf onLongPress:nil]; };
    api.onTextDelivered = ^{ [weakSelf flashReady]; };
    [api setPhase:@"idle" reply:@""];
    BOOL apiOK = [api startOnPort:8765];
    RFHudLog(apiOK ? @"HUD 本地接口就绪 http://127.0.0.1:8765" : @"HUD 本地接口监听失败 8765");
    if (!apiOK) {
        // 端口多半被上一轮还没退干净的 HUD 占着：等它走，抢到就继续，抢不到就自己让位，
        // 免得留下一个"有球但没接口"的僵尸（快捷指令会报无法连接服务器）
        [self retryBindCount:1];
    }

    // 自尽哨兵：App 被卸载后本进程的可执行文件会被删掉，
    // 这时候留着球没有意义（也没人能指挥它），自己退出
    [NSTimer scheduledTimerWithTimeInterval:20.0 repeats:YES block:^(NSTimer *t) {
        NSString *exe = NSProcessInfo.processInfo.arguments.firstObject;
        if (exe.length && ![[NSFileManager defaultManager] fileExistsAtPath:exe]) {
            RFHudLog(@"自己的可执行文件已消失（App 已卸载），悬浮球退出");
            unlink("/var/mobile/Library/Caches/com.recorderfloat.hud.pid");
            exit(0);
        }
    }];

    // notify 跨用户可能丢，所以再自带一个轮询兜底：状态文件变了就一定跟得上
    _ticker = [NSTimer scheduledTimerWithTimeInterval:0.3 repeats:YES block:^(NSTimer *timer) {
        [weakSelf tick];
    }];
}

- (void)refreshFromStatus:(BOOL)force
{
    NSString *raw = RFReadStatus();
    if (!force && [raw isEqualToString:_lastRaw]) return;
    _lastRaw = raw;
    NSArray *parts = [raw componentsSeparatedByString:@" "];
    NSString *kind = parts.firstObject ?: @"idle";

    // v6.2：完成/可粘贴两态期间，别让状态文件里的 idle 把它们盖掉（上一版"绿球看不到"就是这原因）
    if (([_state isEqualToString:@"done"] || [_state isEqualToString:@"ready"])
        && ([kind isEqualToString:@"idle"] || [kind isEqualToString:@"done"])) {
        return;
    }

    if ([kind isEqualToString:@"rec"]) {
        double ts = parts.count > 1 ? [parts[1] doubleValue] : [[NSDate date] timeIntervalSince1970];
        _recordStart = [NSDate dateWithTimeIntervalSince1970:ts];
        _unconfirmed = NO;
        [self applyState:@"rec"];
    } else if ([kind isEqualToString:@"busy"]) {
        _recordStart = nil;
        [self applyState:@"busy"];
    } else if ([kind isEqualToString:@"err"]) {
        _recordStart = nil;
        NSString *msg = raw.length > 4 ? [raw substringFromIndex:4] : @"识别失败";
        [self applyState:@"err"];
        [self flashHint:msg keep:3.0];
    } else {
        _recordStart = nil;
        [self applyState:@"idle"];
    }
}

- (void)applyState:(NSString *)state
{
    _state = state;
    UIColor *color;
    NSString *glyph;
    NSString *caption = @"";

    if ([state isEqualToString:@"rec"]) {
        color = [UIColor colorWithRed:0.92 green:0.26 blue:0.21 alpha:0.96];
        glyph = @"stop.fill";
        caption = @"停止";
    } else if ([state isEqualToString:@"busy"]) {
        color = [UIColor colorWithRed:0.95 green:0.62 blue:0.13 alpha:0.96];
        glyph = @"arrow.up.circle.fill";
        caption = @"上传中";
    } else if ([state isEqualToString:@"done"]) {
        color = [UIColor colorWithRed:0.16 green:0.55 blue:0.90 alpha:0.96];
        glyph = @"checkmark.circle.fill";
        caption = @"完成";
    } else if ([state isEqualToString:@"ready"]) {
        color = [UIColor colorWithRed:0.13 green:0.70 blue:0.36 alpha:0.98];
        glyph = @"doc.on.clipboard.fill";
        caption = @"可粘贴";
    } else if ([state isEqualToString:@"err"]) {
        color = [UIColor colorWithRed:0.78 green:0.20 blue:0.16 alpha:0.96];
        glyph = @"exclamationmark.triangle.fill";
        caption = @"失败";
    } else {
        color = [UIColor colorWithWhite:0.15 alpha:0.94];
        glyph = @"mic.fill";
        caption = @"轻点说";
    }

    _ball.circle.backgroundColor = color;
    _ball.circle.layer.shadowColor = [UIColor blackColor].CGColor;
    _ball.circle.layer.shadowOpacity = 0.28;
    _ball.circle.layer.shadowRadius = 6;
    _ball.circle.layer.shadowOffset = CGSizeMake(0, 2);
    _ball.icon.image = [UIImage systemImageNamed:glyph];
    _ball.icon.tintColor = [UIColor whiteColor];
    _ball.caption.text = caption;
    _stateSince = [[NSDate date] timeIntervalSince1970];

    // 只在有事发生时露脸：录音/上传/失败可见，待机自动收起
    if ([state isEqualToString:@"idle"]) {
        [self setBallVisible:NO];
    } else {
        [self setBallVisible:YES];
    }
}

- (void)setBallVisible:(BOOL)visible
{
    if (_ballVisible == visible && _ball.hidden == !visible) return;
    _ballVisible = visible;
    _ball.hidden = !visible;
    _root.hitTarget = visible ? _ball : nil;
    RFHudLog(visible ? @"球已显示" : @"球已收起");
}


- (void)tick
{
    // 状态文件为准：HUD 单方面的乐观状态会被这里纠正
    [self refreshFromStatus:NO];

    NSTimeInterval since = [[NSDate date] timeIntervalSince1970] - _stateSince;

    if ([_state isEqualToString:@"rec"]) {
        if (_hudRecording && [[RFRecorder shared] elapsed] > 120) {
            RFHudLog(@"HUD 录音超过 120s，强制停止");
            [self onLongPress:nil];
            return;
        }
        if (_recordStart) {
            int total = (int)(-[_recordStart timeIntervalSinceNow]);
            _ball.caption.text = [NSString stringWithFormat:@"%d:%02d", total / 60, total % 60];
        }
        // 点了球但 App 四秒内没回报 rec：命令没被接住（App 被挂起或没在跑）
        if (_unconfirmed && since > 4.0) {
            _unconfirmed = NO;
            RFHudLog([NSString stringWithFormat:@"start 未被确认，状态仍为 %@", _lastRaw]);
            [self applyState:@"idle"];
            [self flashHint:@"App 没响应" keep:3.0];
        }
        return;
    }

    if ([_state isEqualToString:@"busy"] && since > 60.0) {
        RFHudLog(@"busy 超过 60s，判定超时");
        [self applyState:@"idle"];
        [self flashHint:@"上传超时" keep:3.0];
        return;
    }

    if ([_state isEqualToString:@"err"] && since > 4.0) {
        [self applyState:@"idle"];
    }
}

#pragma mark - 手势

- (void)onTap
{
    // 上一次 stop 没送到时状态会卡在 rec，实际没在录就先复位
    if ([_state isEqualToString:@"rec"] && !_hudRecording && ![[RFRecorder shared] isRecording]) {
        RFHudLog(@"状态卡在 rec 但实际没在录，复位 idle");
        [self applyState:@"idle"];
    }
    if ([_state isEqualToString:@"rec"]) {
        [self flashHint:@"长按停止"];
        return;
    }

    // 优先由 HUD（root）自己录：普通 App 进程在后台开麦会被系统拒绝
    NSString *err = nil;
    if ([[RFRecorder shared] start:&err]) {
        _hudRecording = YES;
        _unconfirmed = NO;
        RFHudLog(@"点击 -> HUD 开始录音");
        RFPostStatus([NSString stringWithFormat:@"rec %.0f", [[NSDate date] timeIntervalSince1970]]);
        [[RFLocalAPI shared] setPhase:@"rec" reply:@""];
        [self applyState:@"rec"];
        _recordStart = [NSDate date];
        _stateSince = [[NSDate date] timeIntervalSince1970];
        return;
    }

    RFHudLog([NSString stringWithFormat:@"HUD 开麦失败（%@），退回让 App 录", err ?: @"原因未知"]);
    _hudRecording = NO;
    RFSendCommand(@"start");
    // v7.4：兜底分支原来没写 phase，/status 一直停在 idle，键盘就以为没开录
    [[RFLocalAPI shared] setPhase:@"rec" reply:@""];
    [self applyState:@"rec"];
    _recordStart = [NSDate date];
    _stateSince = [[NSDate date] timeIntervalSince1970];
    _unconfirmed = YES;
}

- (void)onLongPress:(UILongPressGestureRecognizer *)g
{
    if (g && g.state != UIGestureRecognizerStateBegan) return;
    if (![_state isEqualToString:@"rec"]) {
        [self flashHint:@"没在录"];
        return;
    }
    if (_hudRecording) {
        NSString *path = [[RFRecorder shared] stop];
        _hudRecording = NO;
        _recordStart = nil;
        RFPostStatus(@"busy");
        [self applyState:@"busy"];
        if (path.length) {
            RFHudLog(@"长按 -> HUD 停止，自己上传");
            [self uploadRecording:path];
        } else {
            RFHudLog(@"长按 -> HUD 停止但没有文件");
            [[RFLocalAPI shared] setPhase:@"err local" reply:@"停止后没有拿到录音文件"];
            [self applyState:@"err"];
        }
        return;
    }

    RFSendCommand(@"stop");
    RFHudLog(@"长按 -> stop");
    [self applyState:@"busy"];
    _recordStart = nil;
}

- (void)onPan:(UIPanGestureRecognizer *)g
{
    CGPoint t = [g translationInView:_root];
    CGPoint c = CGPointMake(_ball.center.x + t.x, _ball.center.y + t.y);
    [g setTranslation:CGPointZero inView:_root];

    CGRect bounds = _root.bounds;
    CGFloat half = kBallSize / 2;
    c.x = MAX(half + 2, MIN(bounds.size.width - half - 2, c.x));
    c.y = MAX(half + 30, MIN(bounds.size.height - half - 10, c.y));
    _ball.center = c;
}

- (void)uploadRecording:(NSString *)path
{
    [[RFLocalAPI shared] setPhase:@"busy" reply:@""];
    __weak RFBallViewController *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *err = nil;
        NSString *text = [RFUploader transcribeFile:path error:&err];
        dispatch_async(dispatch_get_main_queue(), ^{
            RFBallViewController *me = weakSelf;
            if (!me) return;
            if (text.length) {
                RFHudLog([NSString stringWithFormat:@"HUD 转写完成 %lu 字", (unsigned long)text.length]);
                [[RFLocalAPI shared] setPhase:@"done" reply:text];
                RFPostStatus(@"done");
                [me applyState:@"done"];
                // 8 秒内快捷指令还没来取，就自己收起，免得一直挂着
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if ([me->_state isEqualToString:@"done"]) {
                        RFPostStatus(@"idle");
                        [me applyState:@"idle"];
                    }
                });
            } else {
                // v7.6：失败原因不再拍平成"转写失败"。
                // 码（offline/unreach/timeout/auth/server/…）进 phase，键盘据此分档；
                // 原文进 reply 和状态文件，球的 caption 和键盘详情页都拿得到。
                NSString *raw = err.length ? err : @"unknown|未知错误";
                NSRange bar = [raw rangeOfString:@"|"];
                NSString *code = bar.location == NSNotFound ? @"unknown" : [raw substringToIndex:bar.location];
                NSString *human = bar.location == NSNotFound ? raw : [raw substringFromIndex:bar.location + 1];
                RFHudLog([NSString stringWithFormat:@"HUD 转写失败 %@：%@", code, human]);
                [[RFLocalAPI shared] setPhase:[NSString stringWithFormat:@"err %@", code] reply:human];
                RFPostStatus([NSString stringWithFormat:@"err %@", human]);
                [me applyState:@"err"];
                [me flashHint:human keep:3.0];
            }
        });
    });
}

/// 快捷指令已经把文字取走、马上写进剪贴板：给一个醒目的"可粘贴"提示
- (void)flashReady
{
    [self applyState:@"ready"];
    __weak RFBallViewController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        RFBallViewController *me = weakSelf;
        if (me && [me->_state isEqualToString:@"ready"]) [me applyState:@"idle"];
    });
}

- (void)flashHint:(NSString *)text
{
    [self flashHint:text keep:1.0];
}

- (void)flashHint:(NSString *)text keep:(NSTimeInterval)sec
{
    NSString *old = _ball.caption.text;
    _ball.caption.text = [text length] > 8 ? [[text substringToIndex:8] stringByAppendingString:@"…"] : text;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if ([self->_state isEqualToString:@"rec"]) {
            [self tick];
        } else if ([self->_state isEqualToString:@"idle"]) {
            self->_ball.caption.text = old;
            [self applyState:@"idle"];
        }
    });
}


- (void)retryBindCount:(int)n
{
    if (n > 5) {
        RFHudLog(@"HUD 本地接口连续 6 次抢不到 8765，本球退出（避免僵尸球）");
        unlink("/var/mobile/Library/Caches/com.recorderfloat.hud.pid");
        exit(0);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        BOOL ok = [[RFLocalAPI shared] startOnPort:8765];
        RFHudLog([NSString stringWithFormat:@"HUD 本地接口重试第 %d 次 %@", n, ok ? @"成功" : @"仍失败"]);
        if (!ok) [self retryBindCount:n + 1];
    });
}

@end
