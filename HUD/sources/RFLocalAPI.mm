//
//  RFLocalAPI.mm
//  极简 HTTP：每个连接独立线程处理，/wait 挂住时不影响 /start
//

#import "RFLocalAPI.h"
#import "RFIPC.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import "RFInjector.h"
#import "RFClipTest.h"

@implementation RFLocalAPI {
    int _listenFD;
    BOOL _running;
    NSLock *_lock;
    NSString *_phase;
    NSString *_reply;
    NSString *_deliveredTo;   // "" / "clip" / "kbd"：本次结果交给谁了
}

+ (instancetype)shared
{
    static RFLocalAPI *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [RFLocalAPI new]; });
    return s;
}

- (instancetype)init
{
    if (self = [super init]) {
        _listenFD = -1;
        _lock = [NSLock new];
        _phase = @"idle";
        _reply = @"";
        _deliveredTo = @"";
    }
    return self;
}

- (void)setPhase:(NSString *)phase reply:(NSString *)reply
{
    [_lock lock];
    if (phase) _phase = [phase copy];
    if (reply != nil) _reply = [reply copy];
    [_lock unlock];
}

- (NSString *)currentPhase
{
    [_lock lock];
    NSString *v = [_phase copy];
    [_lock unlock];
    return v ?: @"idle";
}

- (NSString *)currentReply
{
    [_lock lock];
    NSString *v = [_reply copy];
    [_lock unlock];
    return v ?: @"";
}

- (BOOL)startOnPort:(uint16_t)port
{
    if (_running) return YES;

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = inet_addr("127.0.0.1");
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 16) != 0) {
        close(fd);
        return NO;
    }
    _listenFD = fd;
    _running = YES;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while (self->_running) {
            int client = accept(self->_listenFD, NULL, NULL);
            if (client < 0) continue;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                [self serve:client];
            });
        }
    });
    return YES;
}

- (void)serve:(int)client
{
    char buf[2048];
    memset(buf, 0, sizeof(buf));
    ssize_t n = recv(client, buf, sizeof(buf) - 1, 0);
    if (n <= 0) {
        close(client);
        return;
    }
    NSString *head = [NSString stringWithUTF8String:buf];
    NSString *path = @"/";
    NSArray *parts = [head componentsSeparatedByString:@" "];
    if (parts.count > 1) path = parts[1];

    NSString *body = [self route:path];

    NSString *resp = [NSString stringWithFormat:
        @"HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n"
         "Content-Length: %lu\r\nConnection: close\r\n\r\n%@",
        (unsigned long)[body dataUsingEncoding:NSUTF8StringEncoding].length, body];
    NSData *out = [resp dataUsingEncoding:NSUTF8StringEncoding];
    const uint8_t *p = (const uint8_t *)out.bytes;
    NSUInteger off = 0;
    while (off < out.length) {
        ssize_t w = send(client, p + off, out.length - off, 0);
        if (w <= 0) break;
        off += w;
    }
    close(client);
}

- (NSString *)route:(NSString *)rawPath
{
    NSString *path = rawPath;
    NSRange q = [path rangeOfString:@"?"];
    if (q.location != NSNotFound) path = [path substringToIndex:q.location];

    if ([path isEqualToString:@"/start"]) {
        RFHudLog(@"HUD 接口 /start");
        [_lock lock]; _deliveredTo = @""; [_lock unlock];
        if (self.onStartRequest) dispatch_sync(dispatch_get_main_queue(), self.onStartRequest);
        return @"start";
    }
    if ([path isEqualToString:@"/stop"]) {
        RFHudLog(@"HUD 接口 /stop");
        if (self.onStopRequest) dispatch_async(dispatch_get_main_queue(), self.onStopRequest);
        return @"stop";
    }
    if ([path isEqualToString:@"/status"]) {
        return [self currentPhase];
    }
    if ([path isEqualToString:@"/last"]) {
        return [self currentReply];
    }
    if ([path isEqualToString:@"/quit"]) {
        RFHudLog(@"HUD 接口 /quit");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            unlink("/var/mobile/Library/Caches/com.recorderfloat.hud.pid");
            exit(0);
        });
        return @"bye";
    }
    if ([path isEqualToString:@"/ping"]) {
        return @"recorderfloat";
    }
    if ([path isEqualToString:@"/cliptest"]) {
        NSString *text = [NSString stringWithFormat:@"cliptest-%ld", (long)[[NSDate date] timeIntervalSince1970]];
        if ([NSThread isMainThread]) {
            RFClipProbeWrite(text);
        } else {
            dispatch_sync(dispatch_get_main_queue(), ^{ RFClipProbeWrite(text); });
        }
        return @"logged";
    }
    if ([path isEqualToString:@"/inject"]) {
        // 快捷指令把文字拷进剪贴板后调这个：HUD 直接按一次 ⌘V 帮它粘进输入框
        NSString *expect = [self currentReply];

        // v6.9：直写实验已证伪（A/B/C 全部一致=0、PBPasteboard 不存在），
        // 这一步会反复改写剪贴板，改成只在 /cliptest 里手动跑，常规流程不再碰它。
        NSString *clip = nil;
        @try { clip = UIPasteboard.generalPasteboard.string; } @catch (NSException *ex) { clip = nil; }

        if (clip.length && expect.length && ![clip isEqualToString:expect]) {
            RFHudLog(@"注入：剪贴板内容与本次转写不一致，跳过（防止粘错）");
            return @"skip";
        }
        if (!clip.length) RFHudLog(@"注入：读不到剪贴板内容，无法校验，仍尝试插入");

        // v7.2：AX 跨 App 写入已被证实走不通（-25216 / createApp 符号都不存在），
        // 每次白等 3 秒，直接删掉。改为按开关决定要不要自动粘贴。
        NSString *mode = RFReadInjectMode();   // auto / clip
        if ([mode isEqualToString:@"clip"]) {
            RFHudLog(@"注入：当前为「只放剪贴板」模式，不自动粘贴（手动长按粘贴不会弹权限）");
            return @"clip";
        }

        BOOL ok = RFInjectPaste();
        if (ok) RFPostHUDCommand(@"pasted");
        return ok ? @"ok" : @"fail";
    }
    if ([path isEqualToString:@"/wait"]) {
        // 挂住这条连接等结果，取到就通知界面"可以粘贴了"
        NSTimeInterval deadline = [[NSDate date] timeIntervalSince1970] + 25.0;
        while ([[NSDate date] timeIntervalSince1970] < deadline) {
            [_lock lock];
            NSString *owner = [_deliveredTo copy];
            [_lock unlock];
            if ([owner isEqualToString:@"kbd"]) {
                RFHudLog(@"/wait 本次已被语音键盘取走");
                return @"";
            }
            NSString *ph = [self currentPhase];
            if ([ph isEqualToString:@"done"]) {
                [_lock lock]; _deliveredTo = @"clip"; [_lock unlock];
                NSString *text = [self currentReply];
                RFHudLog([NSString stringWithFormat:@"/wait 交付 %lu 字", (unsigned long)text.length]);
                if (self.onTextDelivered) dispatch_async(dispatch_get_main_queue(), self.onTextDelivered);
                return text;
            }
            if ([ph hasPrefix:@"err"]) {
                RFHudLog(@"/wait 遇到错误状态");
                return @"";
            }
            usleep(250 * 1000);
        }
        RFHudLog(@"/wait 超时");
        return @"";
    }
    if ([path isEqualToString:@"/kb/wait"]) {
        // 键盘专用等待：同一次录音如果已经被快捷指令取走，这里立刻返回空，
        // 绝不重复交付，也不让键盘白挂 25 秒。
        NSTimeInterval deadline = [[NSDate date] timeIntervalSince1970] + 25.0;
        while ([[NSDate date] timeIntervalSince1970] < deadline) {
            [_lock lock];
            NSString *owner = [_deliveredTo copy];
            [_lock unlock];
            if ([owner isEqualToString:@"clip"]) {
                RFHudLog(@"/kb/wait 本次已被快捷指令取走");
                return @"";
            }
            NSString *ph = [self currentPhase];
            if ([ph isEqualToString:@"done"]) {
                [_lock lock];
                _deliveredTo = @"kbd";
                [_lock unlock];
                NSString *text = [self currentReply];
                RFHudLog([NSString stringWithFormat:@"/kb/wait 交付 %lu 字", (unsigned long)text.length]);
                return text;
            }
            if ([ph hasPrefix:@"err"]) {
                RFHudLog(@"/kb/wait 遇到错误状态");
                return @"";
            }
            usleep(250 * 1000);
        }
        RFHudLog(@"/kb/wait 超时");
        return @"";
    }
    return @"recorderfloat ok";
}

@end