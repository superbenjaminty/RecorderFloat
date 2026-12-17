//
//  RFUploader.mm
//  与 App 侧 SpeechClient 保持同一套字段和回退顺序
//

#import "RFUploader.h"
#import "RFIPC.h"

static NSString *const RFCfgPath = @"/var/mobile/Library/Caches/com.recorderfloat.cfg.json";

static NSDictionary *RFLoadConfig(void)
{
    NSData *d = [NSData dataWithContentsOfFile:RFCfgPath];
    if (!d) return @{};
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [o isKindOfClass:[NSDictionary class]] ? (NSDictionary *)o : @{};
}


static NSString *RFHostOf(NSString *fullURL)
{
    NSURL *u = [NSURL URLWithString:fullURL ?: @""];
    if (!u.host) return fullURL ?: @"";
    return u.port ? [NSString stringWithFormat:@"%@:%@", u.host, u.port] : u.host;
}

/// 失败一律编码成 "码|给人看的话"，码给界面分档，话进日志和详情页
static NSString *RFNetErr(NSError *e, NSString *host)
{
    NSInteger c = e.code;
    switch (c) {
        case -1009: return [NSString stringWithFormat:@"offline|手机没网（%ld）", (long)c];
        case -1003: return [NSString stringWithFormat:@"dns|域名解析失败 %@（%ld）", host, (long)c];
        case -1004: return [NSString stringWithFormat:@"unreach|连不上 %@（%ld）", host, (long)c];
        case -1005: return [NSString stringWithFormat:@"unreach|连接中断 %@（%ld）", host, (long)c];
        case -1001: return [NSString stringWithFormat:@"timeout|请求超时 %@（%ld）", host, (long)c];
        case -1022: return [NSString stringWithFormat:@"ats|被 ATS 拦截 %@（%ld）", host, (long)c];
        default:
            return [NSString stringWithFormat:@"net|%@ %@（%ld）",
                    e.localizedDescription ?: @"网络错误", host, (long)c];
    }
}

static NSString *RFHTTPErr(NSInteger status, NSString *detail, NSString *host)
{
    NSString *token = @"http";
    if (status == 401 || status == 403) token = @"auth";
    else if (status == 404) token = @"notfound";
    else if (status == 413) token = @"toobig";
    else if (status == 422) token = @"badreq";
    else if (status >= 500) token = @"server";
    return [NSString stringWithFormat:@"%@|网关 %ld %@：%@", token, (long)status, host, detail];
}

@implementation RFUploader

+ (NSString *)post:(NSData *)audio
               url:(NSString *)fullURL
             token:(NSString *)token
          language:(NSString *)language
           timeout:(NSTimeInterval)timeout
             error:(NSString **)errorText
{
    NSURL *url = [NSURL URLWithString:fullURL];
    if (!url) {
        if (errorText) *errorText = @"local|网关地址不可用";
        return nil;
    }
    NSString *host = RFHostOf(fullURL);

    NSString *boundary = [NSString stringWithFormat:@"RF-%@", NSUUID.UUID.UUIDString];
    NSMutableData *body = [NSMutableData data];
    void (^field)(NSString *, NSString *) = ^(NSString *name, NSString *value) {
        [body appendData:[[NSString stringWithFormat:@"--%@\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];
        [body appendData:[[NSString stringWithFormat:@"Content-Disposition: form-data; name=\"%@\"\r\n\r\n", name] dataUsingEncoding:NSUTF8StringEncoding]];
        [body appendData:[[NSString stringWithFormat:@"%@\r\n", value] dataUsingEncoding:NSUTF8StringEncoding]];
    };
    if (language.length) field(@"language", language);
    field(@"response_format", @"json");

    [body appendData:[[NSString stringWithFormat:@"--%@\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];
    [body appendData:[@"Content-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\n"
                      dataUsingEncoding:NSUTF8StringEncoding]];
    [body appendData:[@"Content-Type: audio/wav\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding]];
    [body appendData:audio];
    [body appendData:[[NSString stringWithFormat:@"\r\n--%@--\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = timeout;
    [req setValue:[NSString stringWithFormat:@"multipart/form-data; boundary=%@", boundary]
        forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    if (token.length) [req setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
    req.HTTPBody = body;

    __block NSData *respData = nil;
    __block NSInteger status = 0;
    __block NSError *netErrorObj = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    NSURLSessionDataTask *task =
        [[NSURLSession sharedSession] dataTaskWithRequest:req
                                       completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        respData = data;
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            status = [(NSHTTPURLResponse *)response statusCode];
        }
        if (error) netErrorObj = error;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];

    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC))) != 0) {
        [task cancel];
        if (errorText) *errorText = [NSString stringWithFormat:@"timeout|上传超时 %@（25 秒）", host];
        return nil;
    }
    if (netErrorObj) {
        if (errorText) *errorText = RFNetErr(netErrorObj, host);
        return nil;
    }
    if (status < 200 || status >= 300) {
        NSString *raw = respData ? [[NSString alloc] initWithData:respData encoding:NSUTF8StringEncoding] : @"";
        if (errorText) {
            *errorText = RFHTTPErr(status, raw.length > 100 ? [raw substringToIndex:100] : raw, host);
        }
        return nil;
    }
    if (respData) {
        id obj = [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            for (NSString *key in @[@"text", @"transcript"]) {
                id v = ((NSDictionary *)obj)[key];
                if ([v isKindOfClass:[NSString class]] && [v length]) return v;
            }
        }
        NSString *raw = [[[NSString alloc] initWithData:respData encoding:NSUTF8StringEncoding]
                         stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (raw.length) return raw;
    }
    if (errorText) *errorText = [NSString stringWithFormat:@"empty|网关没返回文字 %@", host];
    return nil;
}

+ (NSString *)transcribeFile:(NSString *)path error:(NSString **)errorText
{
    NSData *audio = [NSData dataWithContentsOfFile:path];
    if (!audio.length) {
        if (errorText) *errorText = @"local|读不到录音文件";
        return nil;
    }
    NSDictionary *cfg = RFLoadConfig();
    NSString *base = cfg[@"baseURL"];
    if (![base isKindOfClass:[NSString class]] || !base.length) base = @"http://192.168.1.253:8080";
    NSString *token = [cfg[@"token"] isKindOfClass:[NSString class]] ? cfg[@"token"] : @"";
    NSString *language = [cfg[@"language"] isKindOfClass:[NSString class]] ? cfg[@"language"] : @"";

    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];

    NSArray *urls = @[[NSString stringWithFormat:@"%@/v1/audio/transcriptions", base],
                      [NSString stringWithFormat:@"%@/audio/transcriptions", base]];
    NSString *lastErr = @"未知错误";
    for (NSString *u in urls) {
        RFHudLog([NSString stringWithFormat:@"HUD 上传 %@ %lu bytes", u, (unsigned long)audio.length]);
        NSString *text = [self post:audio url:u token:token language:language timeout:25 error:&lastErr];
        if (text.length) return text;
        RFHudLog([NSString stringWithFormat:@"HUD 上传失败 %@：%@", u, lastErr]);
        // 只有"路由不存在 / 鉴权"才值得换另一个路径再试一次
        if (!([lastErr hasPrefix:@"notfound|"] || [lastErr hasPrefix:@"auth|"])) break;
    }
    if (errorText) *errorText = lastErr;
    return nil;
}

@end