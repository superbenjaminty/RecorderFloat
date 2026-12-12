// 剪贴板子进程：由主 App 在后台 spawn，用"普通身份"（不带 platform-application / no-sandbox）写系统剪贴板。
// 用法：rfclip <要写入的文字>
// 输出写到父进程给它的 stdout（父进程已把 stdout 接到日志文件），所以这里不需要访问任何路径。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <unistd.h>

static void rfPrint(NSString *msg)
{
    NSString *line = [NSString stringWithFormat:@"rfclip(uid=%d) %@\n", getuid(), msg];
    NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
    write(STDOUT_FILENO, d.bytes, d.length);
}

int main(int argc, char *argv[])
{
    @autoreleasepool {
        rfPrint(@"进程已启动（exec 过关）");
        if (argc < 2) {
            rfPrint(@"没有收到文字");
            return 2;
        }
        NSString *text = [NSString stringWithUTF8String:argv[1]];
        if (text.length == 0) {
            rfPrint(@"文字为空");
            return 2;
        }

        UIPasteboard *pb = [UIPasteboard generalPasteboard];
        NSInteger before = pb.changeCount;
        pb.string = text;

        // 等一等，让 XPC 有机会回包
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
        while ([deadline timeIntervalSinceNow] > 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }

        NSInteger after = pb.changeCount;
        NSString *back = pb.string;
        rfPrint([NSString stringWithFormat:@"写入 changeCount %ld->%ld items=%ld 回读=%lu 字（原文 %lu 字）%@",
                 (long)before, (long)after, (long)pb.numberOfItems,
                 (unsigned long)back.length, (unsigned long)text.length,
                 (after != before && after != 0) ? @"落地" : @"没落地"]);
        return (after != before && after != 0) ? 0 : 3;
    }
}