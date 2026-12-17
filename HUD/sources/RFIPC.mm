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
NSString *const RFHudCmdNotify = @"com.recorderfloat.hudcmd";

static NSString *const RFPIDFile = @"/var/mobile/Library/Caches/com.recorderfloat.hud.pid";
static NSString *const RFCmdFile = @"/var/mobile/Library/Caches/com.recorderfloat.cmd";
static NSString *const RFStatusFile = @"/var/mobile/Library/Caches/com.recorderfloat.status";
static NSString *const RFClipFile = @"/var/mobile/Library/Caches/com.recorderfloat.clip";
static NSString *const RFHudCmdFile = @"/var/mobile/Library/Caches/com.recorderfloat.hudcmd";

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

static const off_t kRFLogMax  = 256 * 1024;
static const off_t kRFLogKeep = 96 * 1024;

/// 日志超过 256KB 就截断，只留最近 96KB。
/// 不这么做的话，心跳那一条条"存活"会把文件慢慢撑到几十兆，翻日志时根本没法看。
static void RFTrimLogIfNeeded(const char *path)
{
    struct stat st;
    if (stat(path, &st) != 0 || st.st_size <= kRFLogMax) return;

    FILE *r = fopen(path, "r");
    if (!r) return;
    if (fseeko(r, st.st_size - kRFLogKeep, SEEK_SET) != 0) { fclose(r); return; }
    NSMutableData *tail = [NSMutableData dataWithCapacity:(NSUInteger)kRFLogKeep];
    char buf[8192];
    size_t n;
    while ((n = fread(buf, 1, sizeof(buf), r)) > 0) [tail appendBytes:buf length:n];
    fclose(r);

    // 起始位置可能正好切在一行中间，从第一个换行之后开始留
    const char *bytes = (const char *)tail.bytes;
    NSUInteger off = 0;
    while (off < tail.length && bytes[off] != '\n') off++;
    if (off < tail.length) off++;
    if (off >= tail.length) return;

    NSMutableData *out = [NSMutableData data];
    [out appendData:[@"------ 日志超过 256KB 已裁剪，只保留最近一段 ------\n" dataUsingEncoding:NSUTF8StringEncoding]];
    [out appendBytes:bytes + off length:tail.length - off];
    [out writeToFile:[NSString stringWithUTF8String:path] atomically:YES];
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
    RFTrimLogIfNeeded(path.fileSystemRepresentation);   // 先裁剪，再追加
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

void RFPostHUDCommand(NSString *cmd)
{
    RFWriteFile(RFHudCmdFile, cmd ?: @"");
    chmod(RFHudCmdFile.fileSystemRepresentation, 0666);
    notify_post(RFHudCmdNotify.UTF8String);
}

NSString *RFReadHUDCommand(void)
{
    NSString *s = RFReadFile(RFHudCmdFile);
    return s.length ? s : nil;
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

// pid 文件内容："pid 时间戳"，HUD 每 5 秒刷新一次。
// 只看 pid 不行：进程没了以后 pid 会被别的进程复用，误判成"球还在跑"。
BOOL RFHUDIsRunning(void)
{
    NSString *raw = RFReadFile(RFPIDFile);
    if (!raw.length) return NO;
    NSArray *parts = [raw componentsSeparatedByString:@" "];
    if (!parts.count) return NO;
    pid_t pid = (pid_t)[parts[0] intValue];
    if (pid <= 0) return NO;
    double ts = parts.count > 1 ? [parts[1] doubleValue] : 0;
    double age = [[NSDate date] timeIntervalSince1970] - ts;
    // 不查 kill(pid,0)：App 是普通用户，对 root 的 HUD 恒返回 EPERM，会误判成"已死"，
    // 结果是每次 /start 都多 spawn 一个球。只用心跳年龄判断。
    (void)pid;
    BOOL alive = (ts > 0 && age < 30);
    RFHudLog([NSString stringWithFormat:@"HUD 存活判断 alive=%d age=%.0fs", alive, age]);
    return alive;
}

void RFPostHUDHeartbeat(void)
{
    NSString *content = [NSString stringWithFormat:@"%d %.0f", getpid(), [[NSDate date] timeIntervalSince1970]];
    RFWriteFile(RFPIDFile, content);
    chmod(RFPIDFile.fileSystemRepresentation, 0666);
}

BOOL RFKillHUDBySelf(void)
{
    NSString *exe = RFExecutablePath();
    const char *path = exe.fileSystemRepresentation;
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
#if !TARGET_OS_SIMULATOR
    posix_spawnattr_set_persona_np(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
    posix_spawnattr_set_persona_uid_np(&attr, 0);
    posix_spawnattr_set_persona_gid_np(&attr, 0);
#endif
    pid_t pid = 0;
    const char *args[] = { path, "-exit", NULL };
    int rc = posix_spawn(&pid, path, NULL, &attr, (char **)args, environ);
    posix_spawnattr_destroy(&attr);
    RFHudLog([NSString stringWithFormat:@"执行 -exit 强杀球 rc=%d pid=%d", rc, pid]);
    return rc == 0;
}

static BOOL RFSpawnHUDBinary(void)
{
    NSString *exe = RFExecutablePath();
    unlink(RFPIDFile.fileSystemRepresentation);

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

BOOL RFStartHUD(void)
{
    if (RFHUDIsRunning()) {
        RFHudLog(@"HUD 已在运行（心跳有效），不重复启动");
        return YES;
    }
    return RFSpawnHUDBinary();
}

BOOL RFRestartHUD(void)
{
    RFHudLog(@"HUD 强制重启：清掉旧 pid 文件后重新 spawn");
    return RFSpawnHUDBinary();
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

NSString *RFInjectModeFilePath(void)
{
    return RFCachePath(@"com.recorderfloat.injectmode");
}

NSString *RFReadInjectMode(void)
{
    NSString *raw = RFReadFile(RFInjectModeFilePath());
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return raw.length ? raw : @"auto";
}
