// Common.m - helpers shared by the app UI, the forwarding engine and the daemon.
#import "Common.h"
#import <CommonCrypto/CommonCrypto.h>

NSString *const kDBPath = @"/var/mobile/Library/SMS/sms.db";

NSArray<NSNumber *> *AllChannels(void) {
    static NSArray<NSNumber *> *a; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *m = [NSMutableArray array];
        for (NSInteger i = 0; i < kChCount; i++) [m addObject:@(i)];
        a = [m copy];
    });
    return a;
}

NSString *ChannelName(NSInteger ch) {
    switch (ch) {
        case kChBark: return @"Bark";
        case kChPushPlus: return @"PushPlus";
        case kChEmail: return @"邮箱";
        case kChWebhook: return @"通用 Webhook";
        case kChFeishu: return @"飞书";
        case kChWeCom: return @"企业微信";
        case kChDingTalk: return @"钉钉";
        case kChTelegram: return @"Telegram";
        default: return @"未知渠道";
    }
}

NSString *EnabledKeyForChannel(NSInteger ch) {
    switch (ch) {
        case kChBark: return kKeyEnBark;
        case kChPushPlus: return kKeyEnPushPlus;
        case kChEmail: return kKeyEnEmail;
        case kChWebhook: return kKeyEnWebhook;
        case kChFeishu: return kKeyEnFeishu;
        case kChWeCom: return kKeyEnWeCom;
        case kChDingTalk: return kKeyEnDingTalk;
        case kChTelegram: return kKeyEnTelegram;
        default: return @"";
    }
}

NSString *KeywordKeyForChannel(NSInteger ch) {
    switch (ch) {
        case kChBark: return kKeyKwBark;
        case kChPushPlus: return kKeyKwPushPlus;
        case kChEmail: return kKeyKwEmail;
        case kChWebhook: return kKeyKwWebhook;
        case kChFeishu: return kKeyKwFeishu;
        case kChWeCom: return kKeyKwWeCom;
        case kChDingTalk: return kKeyKwDingTalk;
        case kChTelegram: return kKeyKwTelegram;
        default: return @"";
    }
}

NSArray<NSString *> *AllConfigKeys(void) {
    static NSArray<NSString *> *a; static dispatch_once_t once;
    dispatch_once(&once, ^{
        a = @[
            kKeyBarkUrl, kKeyPushPlusToken, kKeyPushPlusChannel,
            kKeySmtpHost, kKeySmtpPort, kKeySmtpUser, kKeySmtpPass, kKeyMailTo,
            kKeyWebhookUrl,
            kKeyFeishuWebhook, kKeyFeishuSecret,
            kKeyWecomWebhook,
            kKeyDingtalkWebhook, kKeyDingtalkSecret,
            kKeyTgToken, kKeyTgChatId,
            kKeyOnlyOTP, kKeyOnlySMS,
            kKeyEnBark, kKeyEnPushPlus, kKeyEnEmail, kKeyEnWebhook,
            kKeyEnFeishu, kKeyEnWeCom, kKeyEnDingTalk, kKeyEnTelegram,
            kKeyKwBark, kKeyKwPushPlus, kKeyKwEmail, kKeyKwWebhook,
            kKeyKwFeishu, kKeyKwWeCom, kKeyKwDingTalk, kKeyKwTelegram,
        ];
    });
    return a;
}

BOOL IsBoolConfigKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]] || key.length == 0) return NO;
    if ([key isEqualToString:kKeyOnlyOTP] || [key isEqualToString:kKeyOnlySMS]) return YES;
    return [key hasPrefix:@"en"] && key.length > 2;
}

NSArray<NSString *> *KeywordList(NSString *raw) {
    if (raw.length == 0) return @[];
    NSCharacterSet *seps = [NSCharacterSet characterSetWithCharactersInString:@",，;；\n\r"];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *part in [raw componentsSeparatedByCharactersInSet:seps]) {
        NSString *t = Trim(part);
        if (t.length > 0) [out addObject:t];
    }
    return out;
}

NSString *Trim(NSString *s) {
    return [(s ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}
NSString *OneLine(NSString *s) {
    return [[s stringByReplacingOccurrencesOfString:@"\n" withString:@" "] stringByReplacingOccurrencesOfString:@"\r" withString:@""];
}
NSString *B64(NSData *d) {
    return [d base64EncodedStringWithOptions:0] ?: @"";
}
NSString *Base64Wrapped(NSData *d) {
    NSString *b64 = B64(d);
    NSMutableString *out = [NSMutableString string];
    NSUInteger i = 0;
    while (i < b64.length) {
        NSUInteger n = MIN((NSUInteger)76, b64.length - i);
        [out appendString:[b64 substringWithRange:NSMakeRange(i, n)]];
        [out appendString:@"\r\n"];
        i += n;
    }
    return out;
}

NSString *Shorten(NSString *s, NSUInteger maxLen) {
    s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    if (s.length <= maxLen) return s;
    return [[s substringToIndex:maxLen] stringByAppendingString:@"…"];
}

NSString *TruncateUTF8(NSString *s, NSUInteger maxBytes) {
    if (s.length == 0) return @"";
    if ([s lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= maxBytes) return s;
    if (maxBytes <= 3) return @"";
    NSUInteger limit = maxBytes - 3;
    NSUInteger lo = 0, hi = s.length;
    while (lo < hi) {
        NSUInteger mid = (lo + hi + 1) / 2;
        NSUInteger bytes = [[s substringToIndex:mid] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (bytes <= limit) lo = mid; else hi = mid - 1;
    }
    NSString *prefix = lo > 0 ? [s substringToIndex:lo] : @"";
    return [prefix stringByAppendingString:@"…"];
}

NSString *HMACSHA256Base64(NSString *key, NSString *message) {
    NSData *keyData = [(key ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
    NSData *msgData = [(message ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    memset(digest, 0, sizeof(digest));
    CCHmac(kCCHmacAlgSHA256, keyData.bytes, keyData.length, msgData.bytes, msgData.length, digest);
    NSData *out = [NSData dataWithBytes:digest length:sizeof(digest)];
    return [out base64EncodedStringWithOptions:0] ?: @"";
}

NSString *URLEncodeRFC3986(NSString *s) {
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    return [s stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

NSString *NowString(void) {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"MM-dd HH:mm:ss";
    return [f stringFromDate:[NSDate date]];
}

NSString *FormatCocoaDate(double cocoaSeconds) {
    // message.date = nanoseconds since 2001-01-01
    if (cocoaSeconds <= 0) return @"未知";
    NSTimeInterval unix = cocoaSeconds / 1000000000.0 + 978307200.0;
    NSDate *d = [NSDate dateWithTimeIntervalSince1970:unix];
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"MM-dd HH:mm";
    return [f stringFromDate:d];
}

NSString *FormatDuration(NSTimeInterval seconds) {
    if (seconds < 0) seconds = 0;
    long s = (long)seconds;
    if (s < 60) return [NSString stringWithFormat:@"%ld 秒", s];
    if (s < 3600) return [NSString stringWithFormat:@"%ld 分 %ld 秒", s / 60, s % 60];
    return [NSString stringWithFormat:@"%ld 时 %ld 分", s / 3600, (s % 3600) / 60];
}

NSString *SharedStateDir(void) {
    static NSString *dir = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString *> *candidates = @[
            @"/tmp/smsforward",
            [(NSTemporaryDirectory() ?: @"/tmp") stringByAppendingPathComponent:@"smsforward"],
            @"/var/mobile/Library/Caches/smsforward",
        ];
        for (NSString *c in candidates) {
            if (c.length == 0) continue;
            if ([fm createDirectoryAtPath:c withIntermediateDirectories:YES attributes:nil error:NULL]) {
                dir = c;
                break;
            }
        }
        if (!dir) dir = @"/tmp/smsforward";
    });
    return dir;
}
NSString *HelperPidPath(void) { return [SharedStateDir() stringByAppendingPathComponent:@"helper.pid"]; }
NSString *HelperStatusPath(void) { return [SharedStateDir() stringByAppendingPathComponent:@"helper.status"]; }
NSString *LastRowidPath(void) { return [SharedStateDir() stringByAppendingPathComponent:@"lastrowid"]; }
NSString *SharedLogPath(void) { return [SharedStateDir() stringByAppendingPathComponent:@"smsforward.log"]; }
NSString *SharedConfigPath(void) { return [SharedStateDir() stringByAppendingPathComponent:@"config.plist"]; }

long long ReadLastRowidFile(void) {
    NSString *s = [NSString stringWithContentsOfFile:LastRowidPath() encoding:NSUTF8StringEncoding error:NULL];
    return s.length ? s.longLongValue : -1;
}

void AppendLogLine(NSString *entry) {
    NSString *path = SharedLogPath();
    NSData *data = [[entry stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    const uint8_t *p = data.bytes;
    NSUInteger rem = data.length;
    while (rem > 0) {
        ssize_t w = write(fd, p, rem);
        if (w <= 0) break;
        p += w;
        rem -= (NSUInteger)w;
    }
    close(fd);
}

pid_t ReadPidFile(NSString *path) {
    NSString *s = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    return s.length ? (pid_t)s.integerValue : 0;
}

BOOL ProcessIsAlive(pid_t pid) {
    if (pid <= 0) return NO;
    int status = 0;
    pid_t w = waitpid(pid, &status, WNOHANG);
    if (w == pid) return NO;      // reaped a zombie child
    if (w < 0 && errno == ECHILD) return kill(pid, 0) == 0; // not our child
    return kill(pid, 0) == 0;
}

BOOL HelperProcessRunning(pid_t *pidOut) {
    pid_t pid = ReadPidFile(HelperPidPath());
    if (pid > 0 && ProcessIsAlive(pid)) {
        if (pidOut) *pidOut = pid;
        return YES;
    }
    if (pid > 0) [[NSFileManager defaultManager] removeItemAtPath:HelperPidPath() error:NULL];
    return NO;
}

BOOL KillHelperProcess(void) {
    pid_t pid = 0;
    if (!HelperProcessRunning(&pid)) return NO;
    kill(pid, SIGTERM);
    for (int i = 0; i < 40; i++) {
        pid_t w = waitpid(pid, NULL, WNOHANG);
        if (w == pid || w < 0) break;
        if (kill(pid, 0) != 0) break;
        usleep(10000);
    }
    if (kill(pid, 0) == 0) {
        waitpid(pid, NULL, WNOHANG);
        kill(pid, SIGKILL);
        waitpid(pid, NULL, WNOHANG);
    }
    [[NSFileManager defaultManager] removeItemAtPath:HelperPidPath() error:NULL];
    return YES;
}

BOOL SpawnHelperProcess(NSString **errOut) {
    pid_t existing = 0;
    pid_t selfPid = getpid();
    if (HelperProcessRunning(&existing) && existing != selfPid) return YES;

    NSString *exe = [[NSBundle mainBundle] executablePath];
    if (exe.length == 0) {
        if (errOut) *errOut = @"找不到应用可执行文件路径";
        return NO;
    }
    [[NSFileManager defaultManager] removeItemAtPath:HelperPidPath() error:NULL];

    const char *path = exe.fileSystemRepresentation;
    char *argv[] = { (char *)path, (char *)"--daemon", NULL };
    extern char **environ;

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&fa, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
    posix_spawnattr_setpgroup(&attr, 0);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, path, &fa, &attr, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    if (rc != 0) {
        if (errOut) *errOut = [NSString stringWithFormat:@"posix_spawn 失败：%s（%d）", strerror(rc), rc];
        return NO;
    }

    // Wait until the helper writes its PID file (or exits early).
    int aliveTicks = 0;
    for (int i = 0; i < 60; i++) {
        int status = 0;
        pid_t w = waitpid(pid, &status, WNOHANG);
        if (w == pid) {
            if (errOut) {
                if (WIFEXITED(status)) *errOut = [NSString stringWithFormat:@"后台守护进程启动即退出（code %d）", WEXITSTATUS(status)];
                else *errOut = [NSString stringWithFormat:@"后台守护进程启动即退出（status %d）", status];
            }
            return NO;
        }
        pid_t hp = ReadPidFile(HelperPidPath());
        if (hp > 0 && hp == pid && kill(hp, 0) == 0) {
            aliveTicks++;
            if (aliveTicks >= 10) return YES; // stable for ~200ms
        }
        usleep(20000);
    }
    if (kill(pid, 0) == 0) {
        kill(pid, SIGKILL);
        waitpid(pid, NULL, WNOHANG);
    }
    if (errOut) *errOut = @"后台守护进程未能启动（未写入 PID 文件）";
    return NO;
}

void daemonSignalHandler(int sig) {
    (void)sig;
    _exit(0);
}

NSString *StringFromColumn(sqlite3_stmt *st, int idx) {
    const unsigned char *c = sqlite3_column_text(st, idx);
    if (!c) return nil;
    int len = sqlite3_column_bytes(st, idx);
    if (len <= 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:c length:(NSUInteger)len encoding:NSUTF8StringEncoding];
    if (!s) s = [[NSString alloc] initWithBytes:c length:(NSUInteger)len encoding:NSISOLatin1StringEncoding];
    return s ?: @"";
}

// Fallback extraction of plain text from iOS typedstream (attributedBody blob)
NSString *ExtractFromAttributedBody(NSData *data) {
    if (data.length < 8) return nil;
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSUInteger n = data.length;
    for (NSUInteger i = 0; i + 4 < n; i++) {
        if (b[i] == 0x84 && b[i + 1] == 0x01 && b[i + 2] == 0x2B) {
            NSUInteger j = i + 3;
            NSUInteger len = 0;
            if (j < n && b[j] == 0x81) {
                if (j + 3 > n) break;
                len = (NSUInteger)b[j + 1] | ((NSUInteger)b[j + 2] << 8);
                j += 3;
            } else if (j < n && b[j] == 0x82) {
                if (j + 5 > n) break;
                len = (NSUInteger)b[j + 1] | ((NSUInteger)b[j + 2] << 8) |
                      ((NSUInteger)b[j + 3] << 16) | ((NSUInteger)b[j + 4] << 24);
                j += 5;
            } else {
                if (j >= n) break;
                len = b[j];
                j += 1;
            }
            if (len > 0 && j + len <= n) {
                NSString *s = [[NSString alloc] initWithBytes:b + j length:len encoding:NSUTF8StringEncoding];
                if (s.length > 0) return s;
            }
        }
    }
    return nil;
}
