//
//  RFIPC.mm
//  悬浮录音 · HUD 与主 App 的通信与 HUD 进程拉起
//

#import "RFIPC.h"
#import <libproc.h>
#import <dlfcn.h>
#import <notify.h>
#import <spawn.h>
#import <signal.h>
#import <mach-o/dyld.h>
#import <sys/stat.h>
#import <os/log.h>

extern "C" char **environ;

#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
extern "C" int posix_spawnattr_set_persona_np(const posix_spawnattr_t * __restrict, uid_t, uint32_t);
extern "C" int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t * __restrict, uid_t);
extern "C" int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t * __restrict, uid_t);

NSString *const RFCmdNotify = @"com.recorderfloat.cmd";
NSString *const RFStatusNotify = @"com.recorderfloat.status";
NSString *const RFClipNotify = @"com.recorderfloat.clip";

static NSString *const RFPIDFile = @"/var/mobile/Library/Caches/com.recorderfloat.hud.pid";
static NSString *const RFCmdFile = @"/var/mobile/Library/Caches/com.recorderfloat.cmd";
static NSString *const RFStatusFile = @"/var/mobile/Library/Caches/com.recorderfloat.status";
static NSString *const RFClipFile = @"/var/mobile/Library/Caches/com.recorderfloat.clip";

NSString *RFCachePath(NSString *name)
{
    return [@"/var/mobile/Library/Caches" stringByAppendingPathComponent:name];
}

void RFWriteFile(NSString *path, NSString *content)
{
    [content writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    chmod([path fileSystemRepresentation], 0666);
}

NSString *RFReadFile(NSString *path)
{
    NSString *s = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

void RFSendCommand(NSString *cmd)
{
    // 追加而不是覆盖：快速点一下再长按，start 不会被 stop 顶掉
    NSString *line = [NSString stringWithFormat:@"%@ %.0f\n", cmd, [[NSDate date] timeIntervalSince1970]];
    FILE *f = fopen(RFCmdFile.fileSystemRepresentation, "a");
    if (f) {
        fputs(line.UTF8String, f);
        fclose(f);
        chmod(RFCmdFile.fileSystemRepresentation, 0666);
    } else {
        RFWriteFile(RFCmdFile, line);
    }
    notify_post(RFCmdNotify.UTF8String);
    os_log(OS_LOG_DEFAULT, "[RF] send cmd %{public}@", cmd);
}

NSArray<NSString *> *RFReadPendingCommands(void)
{
    NSString *raw = RFReadFile(RFCmdFile);
    RFWriteFile(RFCmdFile, @"");
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *line in [raw componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *t = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length) [out addObject:t];
    }
    return out;
}

NSString *RFReadStatus(void)
{
    NSString *s = RFReadFile(RFStatusFile);
    return s.length ? s : @"idle";
}

void RFHudLog(NSString *msg)
{
    static NSDateFormatter *df = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        df = [NSDateFormatter new];
        df.dateFormat = @"MM-dd HH:mm:ss";
    });
    NSString *body = [msg hasPrefix:@"HUD "] ? msg : [@"HUD " stringByAppendingString:msg];
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [df stringFromDate:[NSDate date]], body];
    NSString *path = @"/var/mobile/Library/Caches/com.recorderfloat.app.log";
    FILE *f = fopen(path.fileSystemRepresentation, "a");
    if (!f) return;
    fputs(line.UTF8String, f);
    fclose(f);
    chmod(path.fileSystemRepresentation, 0666);
    os_log(OS_LOG_DEFAULT, "[RF] HUD %{public}@", msg);
}

NSString *RFReadPendingCommand(void)
{
    NSString *s = RFReadFile(RFCmdFile);
    if (s.length) {
        RFWriteFile(RFCmdFile, @"");
    }
    return s.length ? s : nil;
}

void RFPostStatus(NSString *status)
{
    RFWriteFile(RFStatusFile, status);
    notify_post(RFStatusNotify.UTF8String);
}

void RFPostClipText(NSString *text)
{
    RFWriteFile(RFClipFile, text ?: @"");
    notify_post(RFClipNotify.UTF8String);
}

NSString *RFReadClipText(void)
{
    NSString *s = RFReadFile(RFClipFile);
    return s.length ? s : nil;
}

#pragma mark - HUD 进程

static NSString *RFExecutablePath(void)
{
    uint32_t size = 0;
    _NSGetExecutablePath(NULL, &size);
    char *buf = (char *)calloc(1, size);
    _NSGetExecutablePath(buf, &size);
    NSString *p = [NSString stringWithUTF8String:buf];
    free(buf);
    return p;
}

BOOL RFHUDIsRunning(void)
{
    NSString *pidString = RFReadFile(RFPIDFile);
    if (!pidString.length) return NO;
    pid_t pid = (pid_t)[pidString intValue];
    if (pid <= 0) return NO;
    return kill(pid, 0) == 0;
}

// pid 文件可能是上次安装/上次运行留下的，必须确认那个 pid 真的是我们的 HUD，
// 否则会误判"已经在跑"而永远不 spawn（表现就是悬浮球不出来）。
static BOOL RFPidMatchesExe(pid_t pid, NSString *exe)
{
    char buf[4096] = {0};
    int n = proc_pidpath(pid, buf, sizeof(buf));
    if (n <= 0) return NO;
    return [[NSString stringWithUTF8String:buf] isEqualToString:exe];
}

BOOL RFStartHUD(void)
{
    NSString *exe = RFExecutablePath();

    if (RFHUDIsRunning()) {
        NSString *pidString = RFReadFile(RFPIDFile);
        pid_t old = (pid_t)[pidString intValue];
        if (old > 0 && RFPidMatchesExe(old, exe)) {
            RFHudLog([NSString stringWithFormat:@"HUD 已在运行 pid=%d，不重复启动", old]);
            return YES;
        }
        RFHudLog([NSString stringWithFormat:@"pid 文件陈旧（pid=%d），清掉重开", old]);
        unlink(RFPIDFile.fileSystemRepresentation);
    }

    const char *path = exe.fileSystemRepresentation;

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
#if !TARGET_OS_SIMULATOR
    posix_spawnattr_set_persona_np(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
    posix_spawnattr_set_persona_uid_np(&attr, 0);
    posix_spawnattr_set_persona_gid_np(&attr, 0);
#endif

    pid_t pid = 0;
    const char *args[] = { path, "-hud", NULL };
    int rc = posix_spawn(&pid, path, NULL, &attr, (char **)args, environ);
    posix_spawnattr_destroy(&attr);

    RFHudLog([NSString stringWithFormat:@"spawn HUD rc=%d pid=%d exe=%@", rc, pid, exe]);
    if (rc != 0) return NO;
    return YES;
}

void RFStopHUD(void)
{
    NSString *pidString = RFReadFile(RFPIDFile);
    if (pidString.length) {
        pid_t pid = (pid_t)[pidString intValue];
        if (pid > 0) kill(pid, SIGKILL);
    }
    unlink(RFPIDFile.fileSystemRepresentation);
}