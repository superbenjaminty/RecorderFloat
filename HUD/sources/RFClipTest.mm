#import "RFClipTest.h"
#import "RFIPC.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/runtime.h>

static NSString *RFClipReadBack(void)
{
    @try {
        NSString *s = UIPasteboard.generalPasteboard.string;
        return s.length ? s : @"(空)";
    } @catch (NSException *ex) {
        return [NSString stringWithFormat:@"(读异常 %@)", ex.reason];
    }
}

static NSString *RFClipShort(NSString *s)
{
    if (!s) return @"(nil)";
    if (s.length <= 24) return s;
    return [[s substringToIndex:24] stringByAppendingString:@"…"];
}

// 把私有类的方法名全打出来，方便判断底层该怎么调
static void RFClipDumpMethods(Class cls)
{
    if (!cls) {
        RFHudLog(@"剪贴板直写 D：PBPasteboard 不存在");
        return;
    }
    unsigned int n = 0;
    Method *list = class_copyMethodList(object_getClass(cls), &n);
    NSMutableArray *names = [NSMutableArray array];
    for (unsigned int i = 0; i < n && i < 40; i++) {
        [names addObject:[NSString stringWithUTF8String:sel_getName(method_getName(list[i]))]];
    }
    free(list);
    RFHudLog([NSString stringWithFormat:@"剪贴板直写 D：PBPasteboard 类方法 %@", [names componentsJoinedByString:@","]]);

    n = 0;
    list = class_copyMethodList(cls, &n);
    [names removeAllObjects];
    for (unsigned int i = 0; i < n && i < 60; i++) {
        [names addObject:[NSString stringWithUTF8String:sel_getName(method_getName(list[i]))]];
    }
    free(list);
    RFHudLog([NSString stringWithFormat:@"剪贴板直写 D：PBPasteboard 实例方法 %@", [names componentsJoinedByString:@","]]);
}

void RFClipProbeWrite(NSString *text)
{
    if (!text.length) return;

    RFHudLog([NSString stringWithFormat:@"剪贴板直写：开始，待写 %lu 字，待写内容=%@",
              (unsigned long)text.length, RFClipShort(text)]);

    // A：最常规的门面 API
    @try {
        UIPasteboard.generalPasteboard.string = text;
        NSString *back = RFClipReadBack();
        RFHudLog([NSString stringWithFormat:@"剪贴板直写 A general.string 写入完成，读回=%@ 一致=%d",
                  RFClipShort(back), [back isEqualToString:text]]);
    } @catch (NSException *ex) {
        RFHudLog([NSString stringWithFormat:@"剪贴板直写 A 异常 %@", ex.reason]);
    }

    // B：用通用剪贴板的真实名字自己开一个
    @try {
        UIPasteboard *pb = [UIPasteboard pasteboardWithName:@"com.apple.UIKit.pboard.general" create:YES];
        if (pb) {
            pb.string = text;
            NSString *back = pb.string;
            RFHudLog([NSString stringWithFormat:@"剪贴板直写 B 命名剪贴板 写入完成，读回=%@ 一致=%d",
                      RFClipShort(back), [back isEqualToString:text]]);
        } else {
            RFHudLog(@"剪贴板直写 B 拿不到命名剪贴板");
        }
    } @catch (NSException *ex) {
        RFHudLog([NSString stringWithFormat:@"剪贴板直写 B 异常 %@", ex.reason]);
    }

    // C：走条目 + 选项，避开 string 那层封装
    @try {
        NSDictionary *item = @{ @"public.utf8-plain-text": text };
        [UIPasteboard.generalPasteboard setItems:@[item] options:@{}];
        NSString *back = RFClipReadBack();
        RFHudLog([NSString stringWithFormat:@"剪贴板直写 C setItems 写入完成，读回=%@ 一致=%d",
                  RFClipShort(back), [back isEqualToString:text]]);
    } @catch (NSException *ex) {
        RFHudLog([NSString stringWithFormat:@"剪贴板直写 C 异常 %@", ex.reason]);
    }

    // D：直接摸私有 Pasteboard.framework
    void *pbf = dlopen("/System/Library/PrivateFrameworks/Pasteboard.framework/Pasteboard", RTLD_LAZY);
    if (!pbf) {
        RFHudLog(@"剪贴板直写 D：Pasteboard.framework 打不开");
        return;
    }
    Class pbCls = NSClassFromString(@"PBPasteboard");
    RFClipDumpMethods(pbCls);
    if (pbCls && [pbCls respondsToSelector:NSSelectorFromString(@"pasteboardWithName:")]) {
        @try {
            id pb = [pbCls performSelector:NSSelectorFromString(@"pasteboardWithName:")
                                withObject:@"com.apple.UIKit.pboard.general"];
            if (pb) {
                RFHudLog([NSString stringWithFormat:@"剪贴板直写 D：拿到 PBPasteboard %@", pb]);
                SEL setItem = NSSelectorFromString(@"setItem:");
                SEL setItems = NSSelectorFromString(@"setItems:");
                if ([pb respondsToSelector:setItems]) {
                    NSDictionary *item = @{ @"public.utf8-plain-text": text };
                    [pb performSelector:setItems withObject:@[item]];
                    RFHudLog(@"剪贴板直写 D：PBPasteboard setItems 已调用");
                } else if ([pb respondsToSelector:setItem]) {
                    [pb performSelector:setItem withObject:@[@{ @"public.utf8-plain-text": text }]];
                    RFHudLog(@"剪贴板直写 D：PBPasteboard setItem 已调用");
                } else {
                    RFHudLog(@"剪贴板直写 D：PBPasteboard 没有 setItem/setItems");
                }
                RFHudLog([NSString stringWithFormat:@"剪贴板直写 D 之后读回=%@", RFClipShort(RFClipReadBack())]);
            }
        } @catch (NSException *ex) {
            RFHudLog([NSString stringWithFormat:@"剪贴板直写 D 异常 %@", ex.reason]);
        }
    }
}