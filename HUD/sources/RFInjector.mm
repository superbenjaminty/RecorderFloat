#import "RFInjector.h"
#import "RFIPC.h"
#import <dlfcn.h>
#import <mach-o/dyld.h>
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

// ===== v6.9：辅助功能（AX）插入 =====
typedef CFTypeRef (*RFAXCreateSystemWideFn)(void);
typedef int32_t (*RFAXCopyAttrFn)(CFTypeRef, CFStringRef, CFTypeRef *);
typedef int32_t (*RFAXSetAttrFn)(CFTypeRef, CFStringRef, CFTypeRef);

static RFAXCreateSystemWideFn gAXSystemWide = NULL;
static RFAXCopyAttrFn gAXCopyAttr = NULL;
static RFAXSetAttrFn gAXSetAttr = NULL;
static BOOL gAXLoaded = NO;

// 符号可能在任何已加载的镜像里（UIKit 的辅助功能栈会带进来），也可能要显式 dlopen。
// 先扫进程内所有镜像，再按候选路径挨个开，找到哪个就记哪个。
static void *RFFindSymbol(const char *name, NSString **where)
{
    if (!where) {
        static NSString *discard;
        where = &discard;
    }
    void *sym = dlsym(RTLD_DEFAULT, name);
    if (sym) {
        *where = @"RTLD_DEFAULT";
        return sym;
    }

    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *img = _dyld_get_image_name(i);
        if (!img) continue;
        void *h = dlopen(img, RTLD_LAZY);
        if (!h) continue;
        sym = dlsym(h, name);
        if (sym) {
            *where = [NSString stringWithUTF8String:img];
            return sym;
        }
    }

    const char *paths[] = {
        "/usr/lib/libAccessibility.dylib",
        "/System/Library/PrivateFrameworks/Accessibility.framework/Accessibility",
        "/System/Library/PrivateFrameworks/AccessibilityUtilities.framework/AccessibilityUtilities",
        "/System/Library/PrivateFrameworks/AXRuntime.framework/AXRuntime",
        "/System/Library/PrivateFrameworks/AccessibilitySharedSupport.framework/AccessibilitySharedSupport",
        "/System/Library/PrivateFrameworks/AccessibilityUIUtilities.framework/AccessibilityUIUtilities",
        "/System/Library/PrivateFrameworks/AccessibilityPlatformTranslation.framework/AccessibilityPlatformTranslation",
        "/System/Library/PrivateFrameworks/AccessibilitySettingsLoader.framework/AccessibilitySettingsLoader",
    };
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
        void *h = dlopen(paths[i], RTLD_LAZY);
        if (!h) continue;
        sym = dlsym(h, name);
        if (sym) {
            *where = [NSString stringWithUTF8String:paths[i]];
            return sym;
        }
    }
    *where = nil;
    return NULL;
}

static void RFAXLoad(void)
{
    if (gAXLoaded) return;
    gAXLoaded = YES;

    NSString *where1 = nil, *where2 = nil, *where3 = nil;
    *(void **)(&gAXSystemWide) = RFFindSymbol("AXUIElementCreateSystemWide", &where1);
    *(void **)(&gAXCopyAttr) = RFFindSymbol("AXUIElementCopyAttributeValue", &where2);
    *(void **)(&gAXSetAttr) = RFFindSymbol("AXUIElementSetAttributeValue", &where3);
    RFHudLog([NSString stringWithFormat:@"AX 就绪 sys=%d copy=%d set=%d 来源=%@",
              gAXSystemWide != NULL, gAXCopyAttr != NULL, gAXSetAttr != NULL, where1 ?: @"(未找到)"]);
    (void)where2;
    (void)where3;
}

BOOL RFInjectSelectedText(NSString *text)
{
    RFAXLoad();
    if (!text.length || !gAXSystemWide || !gAXCopyAttr || !gAXSetAttr) return NO;

    CFTypeRef sys = gAXSystemWide();
    if (!sys) {
        RFHudLog(@"AX：拿不到系统级元素");
        return NO;
    }
    CFTypeRef focused = NULL;
    int32_t rc = gAXCopyAttr(sys, CFSTR("AXFocusedUIElement"), &focused);
    if (rc != 0 || !focused) {
        RFHudLog([NSString stringWithFormat:@"AX：没有焦点元素 rc=%d", rc]);
        CFRelease(sys);
        return NO;
    }

    int32_t wrc = gAXSetAttr(focused, CFSTR("AXSelectedText"), (__bridge CFTypeRef)text);
    RFHudLog([NSString stringWithFormat:@"AX：写入 AXSelectedText 返回 %d", wrc]);
    CFRelease(focused);
    CFRelease(sys);
    return wrc == 0;
}

// ===== v7.1：系统级 AX 被拒（rc=-25216，3 秒后超时返回），
// 改为先问出前台 App 的 pid，再针对那个 App 建 AX 元素去取焦点控件。
typedef CFTypeRef (*RFAXCreateAppFn)(pid_t);
typedef int32_t (*RFAXSetTimeoutFn)(CFTypeRef, float);
typedef int32_t (*RFAXPerformFn)(CFTypeRef, CFStringRef);

static RFAXCreateAppFn gAXCreateApp = NULL;
static RFAXSetTimeoutFn gAXSetTimeout = NULL;
static RFAXPerformFn gAXPerform = NULL;
static BOOL gAXAppLoaded = NO;

static pid_t RFFrontAppPID(void)
{
    void *sbs = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_LAZY);
    if (!sbs) {
        RFHudLog(@"前端 App：SpringBoardServices 打不开");
        return 0;
    }
    typedef CFStringRef (*FrontFn)(void);
    typedef pid_t (*PidFn)(CFStringRef);
    FrontFn front = (FrontFn)dlsym(sbs, "SBFrontmostApplicationDisplayIdentifier");
    PidFn pidFor = (PidFn)dlsym(sbs, "SBSProcessIDForDisplayIdentifier");
    if (!front || !pidFor) {
        RFHudLog(@"前端 App：找不到 SpringBoardServices 符号");
        return 0;
    }
    CFStringRef bid = front();
    if (!bid) return 0;
    pid_t pid = pidFor(bid);
    RFHudLog([NSString stringWithFormat:@"前端 App：%@ pid=%d", bid, pid]);
    return pid;
}

static BOOL RFInjectIntoAppElement(CFTypeRef appEl, NSString *text)
{
    if (!appEl || !gAXCopyAttr || !gAXSetAttr) return NO;
    if (gAXSetTimeout) gAXSetTimeout(appEl, 3.0f);

    CFTypeRef focused = NULL;
    int32_t rc = gAXCopyAttr(appEl, CFSTR("AXFocusedUIElement"), &focused);
    RFHudLog([NSString stringWithFormat:@"AX(应用级)：取焦点元素 rc=%d", rc]);
    if (rc != 0 || !focused) return NO;

    int32_t wrc = gAXSetAttr(focused, CFSTR("AXSelectedText"), (__bridge CFTypeRef)text);
    RFHudLog([NSString stringWithFormat:@"AX(应用级)：写 AXSelectedText 返回 %d", wrc]);
    if (wrc != 0 && gAXPerform) {
        // 有的控件不认 AXSelectedText，退一步直接设 AXValue（会替换整段内容）
        int32_t prc = gAXPerform(focused, CFSTR("AXInsertText"));
        RFHudLog([NSString stringWithFormat:@"AX(应用级)：AXInsertText 动作返回 %d", prc]);
    }
    CFRelease(focused);
    return wrc == 0;
}

BOOL RFInjectSelectedTextViaApp(NSString *text)
{
    RFAXLoad();
    if (!text.length) return NO;
    if (!gAXAppLoaded) {
        gAXAppLoaded = YES;
        gAXCreateApp = (RFAXCreateAppFn)RFFindSymbol("AXUIElementCreateApplication", NULL);
        gAXSetTimeout = (RFAXSetTimeoutFn)RFFindSymbol("AXUIElementSetMessagingTimeout", NULL);
        gAXPerform = (RFAXPerformFn)RFFindSymbol("AXUIElementPerformAction", NULL);
        RFHudLog([NSString stringWithFormat:@"AX(应用级)就绪 createApp=%d timeout=%d perform=%d",
                  gAXCreateApp != NULL, gAXSetTimeout != NULL, gAXPerform != NULL]);
    }
    if (!gAXCreateApp) return NO;

    pid_t pid = RFFrontAppPID();
    if (pid <= 0) return NO;

    CFTypeRef appEl = gAXCreateApp(pid);
    if (!appEl) {
        RFHudLog(@"AX(应用级)：建不出 App 元素");
        return NO;
    }
    BOOL ok = RFInjectIntoAppElement(appEl, text);
    CFRelease(appEl);
    return ok;
}
