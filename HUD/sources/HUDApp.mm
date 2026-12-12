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
        RFWriteFile(RFHUDPidPath(), [NSString stringWithFormat:@"%d", pid]);
        // v6.2：清掉上一轮遗留的状态（上次可能停在 busy/done），否则新球一出生就是"上传中"
        RFPostStatus(@"idle");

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