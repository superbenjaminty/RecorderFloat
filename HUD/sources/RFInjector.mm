#import "RFInjector.h"
#import "RFIPC.h"
#import <dlfcn.h>
#import <UIKit/UIKit.h>

// USB HID 键盘用量号：V = 0x19，左 GUI(⌘) = 0xE3
static const uint32_t kRFUsagePageKeyboard = 0x07;
static const uint32_t kRFUsageV = 0x19;
static const uint32_t kRFUsageLeftGUI = 0xE3;

typedef CFTypeRef (*RFHIDCreateKeyboardFn)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, bool, uint32_t);
typedef void *(*RFHIDCreateClientFn)(CFAllocatorRef);
typedef void (*RFHIDDispatchFn)(void *, CFTypeRef);

static RFHIDCreateKeyboardFn gCreateKeyboard = NULL;
static RFHIDCreateClientFn gCreateClient = NULL;
static RFHIDDispatchFn gDispatch = NULL;
static void *gClient = NULL;
static BOOL gReady = NO;

static void RFInjectorLoad(void)
{
    if (gReady) return;
    gReady = YES;

    void *io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!io) io = dlopen("/System/Library/PrivateFrameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!io) {
        RFHudLog(@"注入：IOKit 打不开，无法合成键盘事件");
        return;
    }
    *(void **)(&gCreateKeyboard) = dlsym(io, "IOHIDEventCreateKeyboardEvent");
    *(void **)(&gCreateClient) = dlsym(io, "IOHIDEventSystemClientCreate");
    *(void **)(&gDispatch) = dlsym(io, "IOHIDEventSystemClientDispatchEvent");
    if (!gCreateKeyboard) {
        RFHudLog(@"注入：找不到 IOHIDEventCreateKeyboardEvent");
        return;
    }
    // 关键：事件必须投进系统 HID 流（由 SpringBoard 分发给前台 App），
    // 上一版用 _enqueueHIDEvent: 只投进了 HUD 自己这个进程，所以前台完全没反应。
    if (gCreateClient && gDispatch) {
        gClient = gCreateClient(kCFAllocatorDefault);
    }
    BOOL canEnqueue = [UIApplication.sharedApplication respondsToSelector:NSSelectorFromString(@"_enqueueHIDEvent:")];
    RFHudLog([NSString stringWithFormat:@"注入就绪 create=1 system=%d client=%p enqueue=%d",
              (gClient != NULL), gClient, canEnqueue]);
}

static void RFPostKey(uint32_t usage, bool down)
{
    if (!gCreateKeyboard) return;
    CFTypeRef event = gCreateKeyboard(kCFAllocatorDefault, 0, kRFUsagePageKeyboard, usage, down, 0);
    if (!event) return;

    if (gClient && gDispatch) {
        // 系统 HID 流：SpringBoard 收下后按"硬件键盘"分发给当前前台 App
        gDispatch(gClient, event);
    } else {
        id app = UIApplication.sharedApplication;
        SEL sel = NSSelectorFromString(@"_enqueueHIDEvent:");
        if ([app respondsToSelector:sel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [app performSelector:sel withObject:(__bridge id)event];
#pragma clang diagnostic pop
        }
    }
    CFRelease(event);
}

BOOL RFInjectPaste(void)
{
    RFInjectorLoad();
    if (!gCreateKeyboard) return NO;
    if (![UIApplication.sharedApplication respondsToSelector:NSSelectorFromString(@"_enqueueHIDEvent:")]) {
        RFHudLog(@"注入：系统不允许投递 HID 事件");
        return NO;
    }

    // ⌘ 按下 → V 按下 → V 抬起 → ⌘ 抬起，间隔几十毫秒更像真人
    dispatch_async(dispatch_get_main_queue(), ^{
        RFHudLog(@"注入：发送 ⌘V");
        RFPostKey(kRFUsageLeftGUI, true);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            RFPostKey(kRFUsageV, true);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(40 * NSEC_PER_MSEC)),
                           dispatch_get_main_queue(), ^{
                RFPostKey(kRFUsageV, false);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_MSEC)),
                               dispatch_get_main_queue(), ^{
                    RFPostKey(kRFUsageLeftGUI, false);
                    RFHudLog(@"注入：⌘V 已投递");
                });
            });
        });
    });
    return YES;
}