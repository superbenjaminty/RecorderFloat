//
//  HUDApp.mm
//  悬浮录音 · HUD 进程入口
//  基于 Lessica/TrollSpeed (MIT) 的 HUD 实现改造：
//  TrollStore 下用 root persona 跑同一个二进制，靠 accessibility-window-hosting
//  权限把窗口挂到 SpringBoard 上，于是球能浮在别的 App 之上并真正收到触摸。
//

#import <notify.h>
#import <mach-o/dyld.h>
#import <sys/utsname.h>
#import <objc/runtime.h>
#import <UIKit/UIKit.h>
#import <string.h>
#import <signal.h>
#import <unistd.h>

#import "IOKit+SPI.h"
#import "TSEventFetcher.h"
#import "BackboardServices.h"
#import "AXEventRepresentation.h"
#import "UIApplication+Private.h"
#import "RFIPC.h"

extern "C" void RFStartAppMain(void);

static NSString *mDeviceModel(void) {
    struct utsname systemInfo;
    uname(&systemInfo);
    return [NSString stringWithCString:systemInfo.machine encoding:NSUTF8StringEncoding];
}

static void _HUDEventCallback(void *target, void *refcon, IOHIDServiceRef service, IOHIDEventRef event)
{
    static UIApplication *app = [UIApplication sharedApplication];

    if (@available(iOS 15.1, *)) {}
    else {
        [app _enqueueHIDEvent:event];
    }

    BOOL shouldUseAXEvent = YES;

    BOOL isExactly15 = NO;
    static NSOperatingSystemVersion version = [[NSProcessInfo processInfo] operatingSystemVersion];
    if (version.majorVersion == 15 && version.minorVersion == 0 && version.patchVersion == 0) {
        NSString *deviceModel = mDeviceModel();
        if (![deviceModel hasPrefix:@"iPhone13,"] && ![deviceModel hasPrefix:@"iPhone14,"]) {
            isExactly15 = YES;
        }
    }

    if (@available(iOS 15.0, *)) {
        shouldUseAXEvent = !isExactly15;
    } else {
        shouldUseAXEvent = NO;
    }

    if (shouldUseAXEvent)
    {
        static Class AXEventRepresentationCls = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            [[NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/AccessibilityUtilities.framework"] load];
            AXEventRepresentationCls = objc_getClass("AXEventRepresentation");
        });

        AXEventRepresentation *rep = [AXEventRepresentationCls representationWithHIDEvent:event hidStreamIdentifier:@"UIApplicationEvents"];

        dispatch_async(dispatch_get_main_queue(), ^(void) {
            static UIWindow *keyWindow = nil;
            static dispatch_once_t onceToken2;
            dispatch_once(&onceToken2, ^{
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                keyWindow = [[app windows] firstObject];
#pragma clang diagnostic pop
            });

            UIView *keyView = [keyWindow hitTest:[rep location] withEvent:nil];

            UITouchPhase phase = UITouchPhaseEnded;
            if ([rep isTouchDown])
                phase = UITouchPhaseBegan;
            else if ([rep isMove])
                phase = UITouchPhaseMoved;
            else if ([rep isCancel])
                phase = UITouchPhaseCancelled;
            else if ([rep isLift] || [rep isInRange] || [rep isInRangeLift])
                phase = UITouchPhaseEnded;

            NSInteger pointerId = [[[[rep handInfo] paths] firstObject] pathIdentity];
            if (pointerId > 0)
                [TSEventFetcher receiveAXEventID:MIN(MAX(pointerId, 1), 98)
                              atGlobalCoordinate:[rep location]
                                  withTouchPhase:phase
                                        inWindow:keyWindow
                                          onView:keyView];
        });
    }
}


// root 权限能清理同类僵尸实例：老 App 死锁后会一直占着 8765，新 App 绑不上端口。
// 只杀"可执行文件路径与本进程相同、且不是当前父进程"的进程。
extern "C" {
int proc_listallpids(void *buffer, int buffersize);
int proc_pidpath(int pid, void *buffer, uint32_t buffersize);
}

static void RFKillStaleInstances(void)
{
    const char *selfPath = NSProcessInfo.processInfo.arguments.firstObject.UTF8String;
    if (!selfPath) return;
    pid_t selfPid = getpid();
    pid_t parent = getppid();
    int n = proc_listallpids(NULL, 0);
    if (n <= 0) return;
    pid_t *pids = (pid_t *)calloc((size_t)n + 32, sizeof(pid_t));
    if (!pids) return;
    n = proc_listallpids(pids, (int)(((size_t)n + 32) * sizeof(pid_t)));
    NSMutableString *killed = [NSMutableString string];
    for (int i = 0; i < n; i++) {
        pid_t p = pids[i];
        if (p <= 0 || p == selfPid || p == parent) continue;
        char buf[4096];
        buf[0] = 0;
        if (proc_pidpath(p, buf, sizeof(buf)) <= 0) continue;
        if (strcmp(buf, selfPath) != 0) continue;
        if (kill(p, SIGKILL) == 0) [killed appendFormat:@"%d ", p];
    }
    free(pids);
    if (killed.length) {
        RFHudLog([NSString stringWithFormat:@"清理旧实例 pid=%@", killed]);
    }
}

static NSString *RFHUDPidPath(void)
{
    return RFCachePath(@"com.recorderfloat.hud.pid");
}

int main(int argc, char *argv[])
{
    @autoreleasepool
    {
        if (argc <= 1 || strcmp(argv[1], "-hud") != 0)
        {
            if (argc > 1 && strcmp(argv[1], "-check") == 0)
            {
                NSString *pidString = RFReadFile(RFHUDPidPath());
                if (!pidString.length) return EXIT_SUCCESS;
                pid_t pid = (pid_t)[pidString intValue];
                return (kill(pid, 0) == 0 ? EXIT_FAILURE : EXIT_SUCCESS);
            }
            if (argc > 1 && strcmp(argv[1], "-exit") == 0)
            {
                NSString *pidString = RFReadFile(RFHUDPidPath());
                if (pidString.length) {
                    kill((pid_t)[pidString intValue], SIGKILL);
                    unlink(RFHUDPidPath().fileSystemRepresentation);
                }
                return EXIT_SUCCESS;
            }

            // 普通启动：交给 SwiftUI
            RFStartAppMain();
            return EXIT_SUCCESS;
        }

        // ===== HUD 模式 =====
        pid_t pid = getpid();
        // 脱离 App 的进程组：App 被系统回收时不要连带把球带走
        setsid();
        RFHudLog([NSString stringWithFormat:@"HUD 模式启动 pid=%d uid=%d ppid=%d", pid, getuid(), getppid()]);
        RFKillStaleInstances();
        RFWriteFile(RFHUDPidPath(), [NSString stringWithFormat:@"%d", pid]);

        [UIScreen initialize];
        CFRunLoopGetCurrent();

        GSInitialize();
        BKSDisplayServicesStart();
        UIApplicationInitialize();

        UIApplicationInstantiateSingleton(objc_getClass("HUDMainApplication"));
        static id<UIApplicationDelegate> appDelegate = [[objc_getClass("HUDMainApplicationDelegate") alloc] init];
        [UIApplication.sharedApplication setDelegate:appDelegate];
        [UIApplication.sharedApplication _accessibilityInit];

        [NSRunLoop currentRunLoop];
        BKSHIDEventRegisterEventCallback(_HUDEventCallback);

        if (@available(iOS 15.0, *)) {
            GSEventInitialize(0);
            GSEventPushRunLoopMode(kCFRunLoopDefaultMode);
        }

        [UIApplication.sharedApplication __completeAndRunAsPlugin];

        // SpringBoard 重启后旧 HUD 会被顶掉，主动退出让 App 下次重新拉起
        static int _sbBootToken;
        notify_register_dispatch("SBSpringBoardDidLaunchNotification", &_sbBootToken, dispatch_get_main_queue(), ^(int token) {
            notify_cancel(token);
            kill(pid, SIGKILL);
        });

        CFRunLoopRun();
        return EXIT_SUCCESS;
    }
}