// ForwardEngine.m - database polling / event watching, multi-channel dispatch and daemon state.
#import "ForwardEngine.h"
#import "Common.h"

static BOOL IsHTTPURLString(NSString *s) {
    return [s hasPrefix:@"http://"] || [s hasPrefix:@"https://"];
}

static NSDictionary *JSONDictionaryFromData(NSData *data) {
    if (data.length == 0) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
}

static NSString *ResponseText(NSData *data) {
    if (data.length == 0) return @"";
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!s) s = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    return s ?: @"";
}

@interface ForwardEngine ()
- (NSInteger)smtpPortNumber;
- (NSArray<NSString *> *)mailRecipients;
- (BOOL)sendMailSubject:(NSString *)subject body:(NSString *)bodyText error:(NSString **)errOut;
- (BOOL)isOTP:(NSString *)text;
- (NSString *)enabledChannelNames;
- (NSString *)channelNamesFor:(NSArray<NSNumber *> *)chs;
- (BOOL)sendToChannel:(NSInteger)ch title:(NSString *)title body:(NSString *)body text:(NSString *)text
               sender:(NSString *)sender time:(NSString *)timeStr service:(NSString *)svc error:(NSString **)errOut;
- (BOOL)performOnceChannel:(NSInteger)ch title:(NSString *)title body:(NSString *)body text:(NSString *)text
                    sender:(NSString *)sender time:(NSString *)timeStr service:(NSString *)svc
                    status:(NSInteger *)statusOut serverMsg:(NSString **)serverMsgOut error:(NSError **)errOut;
- (BOOL)postJSON:(NSDictionary *)payload toURL:(NSString *)urlStr
    responseData:(NSData **)dataOut status:(NSInteger *)statusOut error:(NSError **)errOut;
- (void)startTimerOnQueue;
- (void)cancelWatchersOnQueue;
- (void)startHeartbeatOnQueue;
- (void)writeDaemonStatus;
- (void)scheduleDebouncedPollOnQueue;
- (void)reopenWatcherOnQueue;
- (void)reopenWatcherAfter:(double)delay;
- (void)kqueueReadableOnQueue;
- (BOOL)startEventWatcherOnQueue;
- (BOOL)attachWatcherOnQueue;
- (void)persistRowid:(long long)rid;
- (void)poll;
- (void)handleMessage:(NSDictionary *)m;
@end

@implementation ForwardEngine

+ (instancetype)shared {
    static ForwardEngine *obj = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ obj = [[ForwardEngine alloc] init]; });
    return obj;
}

- (instancetype)init {
    if (self = [super init]) {
        _queue = dispatch_queue_create("com.local.smsforward.queue", DISPATCH_QUEUE_SERIAL);
        _kq = -1;
        _vnodeFd = -1;
        _logs = [NSMutableArray array];
        _config = [NSMutableDictionary dictionary];

        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        NSDictionary *defaults = @{
            kKeySmtpPort: @"465",
            kKeyOnlyOTP: @NO, kKeyOnlySMS: @YES,
            kKeyEnBark: @NO, kKeyEnPushPlus: @NO, kKeyEnEmail: @NO, kKeyEnWebhook: @NO,
            kKeyEnFeishu: @NO, kKeyEnWeCom: @NO, kKeyEnDingTalk: @NO, kKeyEnTelegram: @NO,
        };
        [d registerDefaults:defaults];

        BOOL hasV2 = [d boolForKey:@"v2Config"];
        for (NSString *key in AllConfigKeys()) {
            if (IsBoolConfigKey(key)) {
                _config[key] = @([d boolForKey:key]);
            } else {
                id v = [d objectForKey:key];
                if (v == nil) v = defaults[key];
                if ([v isKindOfClass:[NSNumber class]]) v = [v stringValue];
                _config[key] = ([v isKindOfClass:[NSString class]] ? v : @"");
            }
        }

        _running = NO; // runtime state only; timer/db are created by -start
        _savedRunning = [d boolForKey:@"running"];
        id savedRowid = [d objectForKey:@"lastRowid"];
        _lastRowid = savedRowid ? [savedRowid longLongValue] : -1;
        long long fileRowid = ReadLastRowidFile();
        if (fileRowid > _lastRowid) _lastRowid = fileRowid;
        _dbStatus = @"数据库：未检查";

        if (!hasV2) {
            // One-time migration from the old single-channel config (mode + url).
            NSInteger oldMode = [d objectForKey:@"mode"] ? [d integerForKey:@"mode"] : -1;
            NSString *oldUrl = Trim([d stringForKey:@"url"] ?: @"");
            if (oldMode == 0 && oldUrl.length) {           // legacy Bark
                _config[kKeyBarkUrl] = oldUrl;
                _config[kKeyEnBark] = @YES;
            } else if (oldMode == 4 && oldUrl.length) {    // legacy PushPlus
                _config[kKeyPushPlusToken] = oldUrl;
                _config[kKeyEnPushPlus] = @YES;
            } else if (oldMode == 5) {                     // legacy Email
                _config[kKeyEnEmail] = @YES;
            } else if ((oldMode == 1 || oldMode == 2 || oldMode == 3) && oldUrl.length) { // legacy generic
                _config[kKeyWebhookUrl] = oldUrl;
                _config[kKeyEnWebhook] = @YES;
            }
        }

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 12;
        cfg.timeoutIntervalForResource = 20;
        cfg.HTTPMaximumConnectionsPerHost = 2;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        _session = [NSURLSession sessionWithConfiguration:cfg];

        if (!hasV2) [self saveConfig];
    }
    return self;
}

#pragma mark - Config storage

- (NSString *)configStringForKey:(NSString *)key {
    if (key.length == 0) return @"";
    id v = _config[key];
    if ([v isKindOfClass:[NSString class]]) return v;
    if (v) return [v stringValue];
    return @"";
}

- (BOOL)configBoolForKey:(NSString *)key {
    if (key.length == 0) return NO;
    return [_config[key] boolValue];
}

- (void)setConfigString:(NSString *)value forKey:(NSString *)key {
    if (key.length == 0) return;
    _config[key] = value ?: @"";
}

- (void)setConfigBool:(BOOL)value forKey:(NSString *)key {
    if (key.length == 0) return;
    _config[key] = @(value);
}

- (void)saveConfig {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    for (NSString *key in AllConfigKeys()) {
        id v = _config[key];
        if (IsBoolConfigKey(key)) {
            [d setBool:[v boolValue] forKey:key];
        } else {
            [d setObject:([v isKindOfClass:[NSString class]] ? v : @"") forKey:key];
        }
    }
    [d setBool:YES forKey:@"v2Config"];
    [d setBool:(self.running || self.savedRunning) forKey:@"running"];

    long long latestRowid = self.lastRowid;
    long long fileRowid = ReadLastRowidFile();
    if (fileRowid > latestRowid) latestRowid = fileRowid;
    if (latestRowid >= 0) {
        self.lastRowid = latestRowid;
        [d setObject:@(latestRowid) forKey:@"lastRowid"];
        [[NSString stringWithFormat:@"%lld", latestRowid] writeToFile:LastRowidPath() atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
    [d synchronize];

    NSMutableDictionary *cfg = [NSMutableDictionary dictionary];
    for (NSString *key in AllConfigKeys()) {
        id v = _config[key];
        if (!v) v = IsBoolConfigKey(key) ? @NO : @"";
        cfg[key] = v;
    }
    cfg[@"running"] = @(self.running || self.savedRunning);
    cfg[@"lastRowid"] = @(latestRowid);
    [cfg writeToFile:SharedConfigPath() atomically:YES];
}

- (void)loadSharedConfigIfPresent {
    NSDictionary *c = [NSDictionary dictionaryWithContentsOfFile:SharedConfigPath()];
    if (!c) return;
    for (NSString *key in AllConfigKeys()) {
        id v = c[key];
        if (!v) continue;
        if (IsBoolConfigKey(key)) {
            _config[key] = @([v boolValue]);
        } else {
            _config[key] = ([v isKindOfClass:[NSString class]] ? v : [NSString stringWithFormat:@"%@", v]);
        }
    }
    long long r = [c[@"lastRowid"] longLongValue];
    if (r > self.lastRowid) self.lastRowid = r;
}

#pragma mark - Channel selection & validation

- (NSArray<NSNumber *> *)enabledChannels {
    NSMutableArray<NSNumber *> *out = [NSMutableArray array];
    for (NSNumber *n in AllChannels()) {
        if ([self configBoolForKey:EnabledKeyForChannel(n.integerValue)]) [out addObject:n];
    }
    return out;
}

- (NSArray<NSNumber *> *)targetChannelsForSender:(NSString *)sender body:(NSString *)body {
    NSMutableArray<NSNumber *> *out = [NSMutableArray array];
    NSString *hay = [[NSString stringWithFormat:@"%@\n%@", sender ?: @"", body ?: @""] lowercaseString];
    for (NSNumber *n in [self enabledChannels]) {
        NSInteger ch = n.integerValue;
        NSArray<NSString *> *kws = KeywordList([self configStringForKey:KeywordKeyForChannel(ch)]);
        if (kws.count == 0) {
            [out addObject:n];
            continue;
        }
        BOOL matched = NO;
        for (NSString *kw in kws) {
            NSString *low = kw.lowercaseString;
            if (low.length > 0 && [hay rangeOfString:low].location != NSNotFound) {
                matched = YES;
                break;
            }
        }
        if (matched) [out addObject:n];
    }
    return out;
}

- (NSString *)enabledChannelNames {
    return [self channelNamesFor:[self enabledChannels]];
}

- (NSString *)channelNamesFor:(NSArray<NSNumber *> *)chs {
    if (chs.count == 0) return @"无";
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSNumber *n in chs) [names addObject:ChannelName(n.integerValue)];
    return [names componentsJoinedByString:@"、"];
}

- (NSInteger)smtpPortNumber {
    NSString *s = Trim([self configStringForKey:kKeySmtpPort]);
    NSInteger p = s.length ? s.integerValue : 465;
    return (p > 0 && p <= 65535) ? p : 465;
}

- (NSString *)channelConfigError:(NSInteger)ch {
    switch (ch) {
        case kChBark: {
            NSString *u = Trim([self configStringForKey:kKeyBarkUrl]);
            if (u.length == 0) return @"Bark：请填写推送地址（如 https://api.day.app/你的BarkKey）";
            if (!IsHTTPURLString(u)) return @"Bark：地址需以 http:// 或 https:// 开头";
            return nil;
        }
        case kChPushPlus: {
            NSString *u = Trim([self configStringForKey:kKeyPushPlusToken]);
            if (u.length == 0) return @"PushPlus：请填写 token，或完整的推送地址";
            if (IsHTTPURLString(u)) return nil;
            NSCharacterSet *valid = [NSCharacterSet characterSetWithCharactersInString:
                @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"];
            if (u.length >= 8 && u.length <= 128 && [u rangeOfCharacterFromSet:[valid invertedSet]].location == NSNotFound) return nil;
            return @"PushPlus：token 格式不对：应为字母数字组成的 token（通常 32 位），或完整的 https 推送地址";
        }
        case kChEmail: {
            NSString *host = Trim([self configStringForKey:kKeySmtpHost]);
            if (host.length == 0) return @"邮箱：请填写 SMTP 服务器地址（如 smtp.qq.com）";
            NSString *portStr = Trim([self configStringForKey:kKeySmtpPort]);
            NSInteger port = portStr.length ? portStr.integerValue : 465;
            if (port < 1 || port > 65535) return @"邮箱：SMTP 端口不正确（通常填 465）";
            NSString *user = Trim([self configStringForKey:kKeySmtpUser]);
            if (user.length == 0 || [user rangeOfString:@"@"].location == NSNotFound) return @"邮箱：请填写发件邮箱（完整邮箱地址）";
            if ([self configStringForKey:kKeySmtpPass].length == 0) return @"邮箱：请填写邮箱授权码或应用专用密码";
            if ([self mailRecipients].count == 0) return @"邮箱：请填写收件邮箱（多个用逗号分隔）";
            return nil;
        }
        case kChWebhook: {
            NSString *u = Trim([self configStringForKey:kKeyWebhookUrl]);
            if (u.length == 0) return @"通用 Webhook：请先填写推送地址";
            if (!IsHTTPURLString(u)) return @"通用 Webhook：推送地址需以 http:// 或 https:// 开头";
            return nil;
        }
        case kChFeishu: {
            NSString *u = Trim([self configStringForKey:kKeyFeishuWebhook]);
            if (u.length == 0) return @"飞书：请填写群机器人 Webhook 地址";
            if (!IsHTTPURLString(u)) return @"飞书：地址需以 http:// 或 https:// 开头";
            return nil;
        }
        case kChWeCom: {
            NSString *u = Trim([self configStringForKey:kKeyWecomWebhook]);
            if (u.length == 0) return @"企业微信：请填写群机器人 Webhook 地址";
            if (!IsHTTPURLString(u)) return @"企业微信：地址需以 http:// 或 https:// 开头";
            return nil;
        }
        case kChDingTalk: {
            NSString *u = Trim([self configStringForKey:kKeyDingtalkWebhook]);
            if (u.length == 0) return @"钉钉：请填写群机器人 Webhook 地址";
            if (!IsHTTPURLString(u)) return @"钉钉：地址需以 http:// 或 https:// 开头";
            return nil;
        }
        case kChTelegram: {
            NSString *token = Trim([self configStringForKey:kKeyTgToken]);
            if (token.length == 0) return @"Telegram：请填写 Bot Token";
            if ([token rangeOfString:@":"].location == NSNotFound) return @"Telegram：Bot Token 格式应为 123456:ABC…";
            NSString *chat = Trim([self configStringForKey:kKeyTgChatId]);
            if (chat.length == 0) return @"Telegram：请填写 Chat ID（个人/群/频道，群组为负数）";
            return nil;
        }
        default:
            return nil;
    }
}

- (NSString *)channelsConfigError {
    NSArray<NSNumber *> *en = [self enabledChannels];
    if (en.count == 0) return @"请至少启用一个推送渠道";
    for (NSNumber *n in en) {
        NSString *e = [self channelConfigError:n.integerValue];
        if (e.length) return e;
    }
    return nil;
}

#pragma mark - Logs & notifications

- (void)writeDaemonStatus {
    if (!self.isDaemon) return;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (_daemonStartTime <= 0) _daemonStartTime = now;
    NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"";
    NSDictionary *d = @{
        @"running": @(self.running),
        @"pid": @(getpid()),
        @"sent": @(self.sentCount),
        @"fail": @(self.failCount),
        @"rowid": @(self.lastRowid),
        @"db": self.dbStatus ?: @"",
        @"error": self.lastError ?: @"",
        @"ver": ver,
        @"channels": [self enabledChannelNames] ?: @"",
        @"time": @(now),
        @"started": @(_daemonStartTime),
    };
    [d writeToFile:HelperStatusPath() atomically:YES];
}

- (void)notify {
    if (self.isDaemon) {
        [self writeDaemonStatus];
        return;
    }
    // callers may be on any thread; hop to main
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.onUpdate) self.onUpdate();
    });
}

- (void)addLog:(NSString *)line {
    NSString *entry = [NSString stringWithFormat:@"[%@] %@", NowString(), line];
    @synchronized(self) {
        [self.logs addObject:entry];
        if (self.logs.count > 150) [self.logs removeObjectsInRange:NSMakeRange(0, self.logs.count - 150)];
    }
    AppendLogLine(entry);
}

- (NSString *)logText {
    NSString *all = [NSString stringWithContentsOfFile:SharedLogPath() encoding:NSUTF8StringEncoding error:NULL];
    if (all.length == 0) return [self.logs componentsJoinedByString:@"\n"];
    NSArray<NSString *> *lines = [all componentsSeparatedByString:@"\n"];
    if (lines.count > 150) {
        lines = [lines subarrayWithRange:NSMakeRange(lines.count - 150, 150)];
    }
    return [lines componentsJoinedByString:@"\n"];
}

- (BOOL)isHelperRunning {
    return HelperProcessRunning(NULL);
}

- (NSString *)statusText {
    NSMutableString *s = [NSMutableString string];
    pid_t pid = 0;
    BOOL helper = HelperProcessRunning(&pid);
    NSDictionary *st = helper ? [NSDictionary dictionaryWithContentsOfFile:HelperStatusPath()] : nil;

    BOOL active = helper || self.running;
    NSInteger sent = helper && st ? [st[@"sent"] integerValue] : self.sentCount;
    NSInteger fail = helper && st ? [st[@"fail"] integerValue] : self.failCount;
    NSString *err = helper && st ? (st[@"error"] ?: @"") : (self.lastError ?: @"");
    NSString *db = helper && st && [st[@"db"] length] ? st[@"db"] : (self.dbStatus ?: @"数据库：未检查");

    [s appendFormat:@"状态：%@   已推送成功 %ld 次 · 失败 %ld 次\n",
        active ? @"监听中" : @"未启动", (long)sent, (long)fail];
    [s appendString:db];
    if (helper) {
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        NSTimeInterval hb = st ? [st[@"time"] doubleValue] : 0;
        NSTimeInterval started = st ? [st[@"started"] doubleValue] : 0;
        if (!st) {
            [s appendFormat:@"   ·  后台守护运行中（PID %d，状态文件缺失）", (int)pid];
        } else if (hb > 0 && (now - hb) <= 30) {
            [s appendFormat:@"   ·  后台守护运行中（PID %d · 心跳 %.0f 秒前", (int)pid, now - hb];
            if (started > 0 && now >= started) [s appendFormat:@" · 已运行 %@", FormatDuration(now - started)];
            [s appendString:@"）"];
        } else {
            [s appendFormat:@"   ·  ⚠ 守护进程在但心跳已停 %@（PID %d，可能卡死）",
                hb > 0 ? FormatDuration(now - hb) : @"未知时长", (int)pid];
        }
    } else if (self.running) {
        [s appendString:@"   ·  前台监听中（App 退到后台会暂停）"];
    } else if (self.savedRunning) {
        [s appendString:@"   ·  ⚠ 后台守护未运行（配置已保存，点「开始监听」恢复）"];
        NSDictionary *last = [NSDictionary dictionaryWithContentsOfFile:HelperStatusPath()];
        NSTimeInterval t = [last[@"time"] doubleValue];
        if (t > 0) {
            NSTimeInterval age = [[NSDate date] timeIntervalSince1970] - t;
            [s appendFormat:@"\n上次守护心跳：%@前（PID %@）", FormatDuration(age > 0 ? age : 0), last[@"pid"] ?: @"?"];
        }
    }
    if (self.lastHelperError.length) {
        [s appendFormat:@"\n后台守护启动失败：%@", self.lastHelperError];
    }
    if (err.length) [s appendFormat:@"\n最近错误：%@", err];
    return s;
}

- (NSString *)checkDatabase {
    SMSStore *st = [[SMSStore alloc] init];
    NSString *err = nil;
    if (![st openPath:kDBPath error:&err]) {
        self.dbStatus = [NSString stringWithFormat:@"数据库：无法读取（%@）", err ?: @"未知错误"];
    } else {
        self.dbStatus = [NSString stringWithFormat:@"数据库：可读 · 共 %lld 条记录", [st countMessages]];
    }
    [st close];
    return self.dbStatus;
}

#pragma mark - Helper process control

- (BOOL)startHelperWithError:(NSString **)errOut {
    // If a helper from an older build is still alive, restart it with the new binary.
    pid_t existing = 0;
    if (HelperProcessRunning(&existing) && existing != getpid()) {
        NSString *curVer = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"";
        NSDictionary *st = [NSDictionary dictionaryWithContentsOfFile:HelperStatusPath()];
        NSString *oldVer = st[@"ver"];
        if (oldVer.length > 0 && ![oldVer isEqualToString:curVer]) {
            KillHelperProcess();
        } else {
            self.savedRunning = YES;
            self.lastHelperError = nil;
            [self saveConfig];
            return YES;
        }
    }
    [[NSUserDefaults standardUserDefaults] synchronize];
    NSString *spawnErr = nil;
    BOOL ok = SpawnHelperProcess(&spawnErr);
    if (ok) {
        self.savedRunning = YES;
        self.lastHelperError = nil;
        [self saveConfig];
        [self addLog:@"后台守护进程已启动"];
        [self notify];
        return YES;
    }
    self.lastHelperError = spawnErr ?: @"后台守护进程启动失败";
    [self addLog:[NSString stringWithFormat:@"后台守护启动失败：%@", self.lastHelperError]];
    // Fallback: keep polling in-process while the app stays in foreground.
    if (!self.running) {
        [self addLog:@"已降级为前台监听（App 退到后台会暂停转发）"];
        [self start];
    }
    [self notify];
    if (errOut) *errOut = spawnErr;
    return NO;
}

- (void)stopHelper {
    BOOL killed = KillHelperProcess();
    if (self.running) {
        [self stop];
    } else {
        self.savedRunning = NO;
        self.lastHelperError = nil;
        [self saveConfig];
        [self addLog:killed ? @"监听已停止（后台守护已结束）" : @"监听已停止"];
        [self notify];
    }
}

- (void)restartHelper {
    if (!HelperProcessRunning(NULL)) return;
    NSString *verr = [self channelsConfigError];
    if (verr) {
        [self addLog:[NSString stringWithFormat:@"配置不完整（%@），后台守护暂按旧配置继续运行", verr]];
        return;
    }
    KillHelperProcess();
    [self addLog:@"配置已变更，重启后台守护"];
    [self startHelperWithError:NULL];
}

#pragma mark - Start / stop / poll

- (NSString *)start {
    if (self.running) return nil;
    NSString *verr = [self channelsConfigError];
    if (verr) {
        self.lastError = verr;
        [self addLog:[NSString stringWithFormat:@"启动失败：%@", verr]];
        [self notify];
        return verr;
    }

    SMSStore *st = [[SMSStore alloc] init];
    NSString *err = nil;
    if (![st openPath:kDBPath error:&err]) {
        self.lastError = err;
        self.dbStatus = [NSString stringWithFormat:@"数据库：无法读取（%@）", err ?: @"未知错误"];
        [self addLog:[NSString stringWithFormat:@"启动失败：%@", err ?: @"无法打开短信数据库"]];
        [self notify];
        return err ?: @"无法打开短信数据库";
    }
    if (self.store) [self.store close];
    self.store = st;
    long long maxId = [st maxRowId];
    self.dbStatus = [NSString stringWithFormat:@"数据库：可读 · 共 %lld 条记录", [st countMessages]];

    if (self.lastRowid < 0) {
        self.lastRowid = maxId;
        [self addLog:[NSString stringWithFormat:@"首次启动：从最新位置开始监听（跳过历史 %lld 条）", maxId]];
    } else {
        if (self.lastRowid > maxId) self.lastRowid = maxId;
        long long backlog = maxId - self.lastRowid;
        if (backlog > 0) [self addLog:[NSString stringWithFormat:@"恢复监听：将补发停机期间的 %lld 条短信", backlog]];
    }
    self.lastError = nil;
    self.running = YES;
    self.savedRunning = YES;
    if (self.isDaemon && _daemonStartTime <= 0) _daemonStartTime = [[NSDate date] timeIntervalSince1970];
    [self saveConfig];

    __weak typeof(self) weakSelf = self;
    dispatch_async(_queue, ^{
        [weakSelf startTimerOnQueue];
    });
    [self addLog:[NSString stringWithFormat:@"监听已启动（渠道：%@）", [self enabledChannelNames]]];
    [self notify];
    dispatch_async(_queue, ^{ [weakSelf poll]; });
    return nil;
}

- (void)cancelWatchersOnQueue {
    _debounceGen++;
    _reopenGen++;
    if (_timer) { dispatch_source_cancel(_timer); _timer = nil; }
    if (_fallbackTimer) { dispatch_source_cancel(_fallbackTimer); _fallbackTimer = nil; }
    if (_kqSource) { dispatch_source_cancel(_kqSource); _kqSource = nil; }
    if (_heartbeatTimer) { dispatch_source_cancel(_heartbeatTimer); _heartbeatTimer = nil; }
    if (_vnodeFd >= 0) { close(_vnodeFd); _vnodeFd = -1; }
    if (_kq >= 0) { close(_kq); _kq = -1; }
    _eventDriven = NO;
    _watchedPath = nil;
}

- (void)startHeartbeatOnQueue {
    if (_heartbeatTimer) return;
    [self writeDaemonStatus];
    _heartbeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_timer(_heartbeatTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                              (uint64_t)(3 * NSEC_PER_SEC), (uint64_t)(200 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(_heartbeatTimer, ^{
        [weakSelf writeDaemonStatus];
    });
    dispatch_resume(_heartbeatTimer);
}

// Open the SMS WAL (preferred: new messages are appended there first) or the
// main database if WAL does not exist, and register a vnode event filter.
- (BOOL)attachWatcherOnQueue {
    if (_kq < 0) return NO;
    if (_vnodeFd >= 0) { close(_vnodeFd); _vnodeFd = -1; }
    NSString *wal = [kDBPath stringByAppendingString:@"-wal"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *path = [fm fileExistsAtPath:wal] ? wal : kDBPath;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        [self addLog:[NSString stringWithFormat:@"变更监听无法打开 %@（%s）", path.lastPathComponent, strerror(errno)]];
        return NO;
    }
    struct kevent ev;
    EV_SET(&ev, (uintptr_t)fd, EVFILT_VNODE, EV_ADD | EV_CLEAR,
           NOTE_WRITE | NOTE_EXTEND | NOTE_ATTRIB | NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE,
           0, NULL);
    if (kevent(_kq, &ev, 1, NULL, 0, NULL) < 0) {
        [self addLog:[NSString stringWithFormat:@"变更监听注册失败（%s）", strerror(errno)]];
        close(fd);
        return NO;
    }
    _vnodeFd = fd;
    if (![_watchedPath isEqualToString:path]) {
        _watchedPath = path;
        [self addLog:[NSString stringWithFormat:@"正在监听数据库变更：%@", path.lastPathComponent]];
    }
    return YES;
}

- (void)scheduleDebouncedPollOnQueue {
    _debounceGen++;
    uint64_t gen = _debounceGen;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_MSEC)), _queue, ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || !s.running) return;
        if (gen != s->_debounceGen) return;
        [s poll];
    });
}

// Re-arm after the WAL is checkpointed/truncated/recreated: the old fd may
// point to a removed inode, so close it and attach again shortly after.
- (void)reopenWatcherOnQueue {
    [self reopenWatcherAfter:0.25];
}

- (void)reopenWatcherAfter:(double)delay {
    if (_vnodeFd >= 0) { close(_vnodeFd); _vnodeFd = -1; }
    _reopenGen++;
    uint64_t gen = _reopenGen;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), _queue, ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || !s.running || !s->_eventDriven) return;
        if (gen != s->_reopenGen) return;
        if ([s attachWatcherOnQueue]) {
            [s scheduleDebouncedPollOnQueue];
        } else {
            [s reopenWatcherAfter:1.0];
        }
    });
}

- (void)kqueueReadableOnQueue {
    if (_kq < 0) return;
    BOOL needReopen = NO;
    BOOL gotEvent = NO;
    for (;;) {
        struct kevent evs[8];
        struct timespec zero = { 0, 0 };
        int n = kevent(_kq, NULL, 0, evs, 8, &zero);
        if (n <= 0) break;
        for (int i = 0; i < n; i++) {
            if (evs[i].filter != EVFILT_VNODE) continue;
            gotEvent = YES;
            if (evs[i].flags & EV_EOF) needReopen = YES;
            if (evs[i].fflags & (NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE)) needReopen = YES;
        }
    }
    if (gotEvent) [self scheduleDebouncedPollOnQueue];
    if (needReopen) [self reopenWatcherOnQueue];
}

// Event-driven mode for the daemon: kqueue on sms.db-wal with a 300 ms
// debounce, plus a low-frequency fallback poll in case an event is missed.
- (BOOL)startEventWatcherOnQueue {
    _kq = kqueue();
    if (_kq < 0) {
        [self addLog:[NSString stringWithFormat:@"kqueue 创建失败（%s），改用轮询", strerror(errno)]];
        return NO;
    }
    if (![self attachWatcherOnQueue]) {
        close(_kq);
        _kq = -1;
        return NO;
    }
    _kqSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)_kq, 0, _queue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_kqSource, ^{
        [weakSelf kqueueReadableOnQueue];
    });
    dispatch_resume(_kqSource);
    _eventDriven = YES;

    _fallbackTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    dispatch_source_set_timer(_fallbackTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                              (uint64_t)(10 * NSEC_PER_SEC), (uint64_t)(2 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(_fallbackTimer, ^{
        [weakSelf poll];
    });
    dispatch_resume(_fallbackTimer);
    return YES;
}

- (void)startTimerOnQueue {
    [self cancelWatchersOnQueue];
    __weak typeof(self) weakSelf = self;
    if (self.isDaemon) {
        [self startHeartbeatOnQueue];
        if ([self startEventWatcherOnQueue]) {
            [self addLog:@"已启用短信数据库变更监听（kqueue，300ms 合并），兜底轮询 10 秒"];
            return;
        }
    }
    // Foreground monitoring, or fallback when kqueue is unavailable: poll every 1.5 s.
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                              (uint64_t)(1.5 * NSEC_PER_SEC), (uint64_t)(200 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(_timer, ^{
        [weakSelf poll];
    });
    dispatch_resume(_timer);
}

- (void)stop {
    if (!self.running) return;
    self.running = NO;
    self.savedRunning = NO;
    [self saveConfig];
    __weak typeof(self) weakSelf = self;
    dispatch_async(_queue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf cancelWatchersOnQueue];
    });
    [self addLog:@"监听已停止"];
    [self notify];
}

- (void)persistRowid:(long long)rid {
    [[NSUserDefaults standardUserDefaults] setObject:@(rid) forKey:@"lastRowid"];
    [[NSString stringWithFormat:@"%lld", rid] writeToFile:LastRowidPath() atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

- (BOOL)isOTP:(NSString *)text {
    NSString *low = text.lowercaseString;
    NSArray<NSString *> *keys = @[ @"验证码", @"校验码", @"动态码", @"动态密码", @"登录码", @"登陆码", @"安全码",
                                   @"确认码", @"认证码", @"注册码", @"verification code", @"verify code",
                                   @"verification", @"passcode", @"one-time", @"otp" ];
    for (NSString *k in keys) {
        if ([low containsString:k]) return YES;
    }
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"\\b(code|pin)\\b" options:NSRegularExpressionCaseInsensitive error:nil];
    if ([re firstMatchInString:low options:0 range:NSMakeRange(0, low.length)]) return YES;
    return NO;
}

- (void)poll {
    if (!self.running || !self.store) return;
    if (self.isDaemon) {
        NSString *bundle = [[NSBundle mainBundle] bundlePath];
        if (bundle.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:bundle]) {
            _exit(0); // app was uninstalled; do not keep running as an orphan
        }
    }
    @autoreleasepool {
        NSString *err = nil;
        NSArray<NSDictionary *> *msgs = [self.store messagesAfter:self.lastRowid limit:50 error:&err];
        if (err) {
            self.lastError = err;
            [self addLog:[NSString stringWithFormat:@"读取新短信出错：%@", err]];
            [self notify];
            return;
        }
        if (msgs.count == 0) {
            if (self.isDaemon) [self writeDaemonStatus];
            return;
        }
        for (NSDictionary *m in msgs) {
            long long rid = [m[@"rowid"] longLongValue];
            self.lastRowid = rid;
            [self persistRowid:rid];
            [self handleMessage:m];
        }
        [self notify];
        if (msgs.count >= 50) {
            __weak typeof(self) weakSelf = self;
            dispatch_async(_queue, ^{ [weakSelf poll]; });
        }
    }
}

- (void)handleMessage:(NSDictionary *)m {
    NSString *service = m[@"service"] ?: @"";
    NSString *body = m[@"body"] ?: @"";
    NSString *sender = m[@"sender"] ?: @"未知号码";
    NSString *timeStr = FormatCocoaDate([m[@"date"] doubleValue]);

    if ([self configBoolForKey:kKeyOnlySMS] && service.length > 0 && ![service isEqualToString:@"SMS"]) {
        return; // iMessage / RCS skipped
    }
    if (body.length == 0) return;
    if ([self configBoolForKey:kKeyOnlyOTP] && ![self isOTP:body]) return;

    NSArray<NSNumber *> *targets = [self targetChannelsForSender:sender body:body];
    if (targets.count == 0) {
        [self addLog:[NSString stringWithFormat:@"新短信 %@：%@（未命中任何渠道关键词，已跳过）", sender, Shorten(body, 30)]];
        return;
    }

    NSString *title = [NSString stringWithFormat:@"短信 · %@", sender];
    NSString *text = [NSString stringWithFormat:@"%@\n%@\n时间：%@ · %@", title, body, timeStr, service.length ? service : @"SMS"];
    [self addLog:[NSString stringWithFormat:@"新短信 %@：%@（渠道：%@）", sender, Shorten(body, 36), [self channelNamesFor:targets]]];

    NSInteger okCount = 0, badCount = 0;
    NSString *lastErr = nil;
    for (NSNumber *num in targets) {
        NSInteger ch = num.integerValue;
        NSString *sendErr = nil;
        if ([self sendToChannel:ch title:title body:body text:text sender:sender time:timeStr service:service error:&sendErr]) {
            self.sentCount++;
            okCount++;
            [self addLog:[NSString stringWithFormat:@"已推送到 %@", ChannelName(ch)]];
        } else {
            self.failCount++;
            badCount++;
            lastErr = sendErr ?: @"未知错误";
            [self addLog:[NSString stringWithFormat:@"推送 %@ 失败：%@", ChannelName(ch), lastErr]];
        }
    }
    self.lastError = badCount > 0 ? lastErr : nil;
    if (targets.count > 1) {
        [self addLog:[NSString stringWithFormat:@"多渠道推送完成：成功 %ld / 失败 %ld", (long)okCount, (long)badCount]];
    }
}

#pragma mark - Sending

- (BOOL)sendToChannel:(NSInteger)ch title:(NSString *)title body:(NSString *)body text:(NSString *)text
               sender:(NSString *)sender time:(NSString *)timeStr service:(NSString *)svc error:(NSString **)errOut {
    NSString *lastErr = nil;
    int maxAttempts = (ch == kChEmail) ? 1 : 3; // never retry SMTP auth failures
    for (int attempt = 1; attempt <= maxAttempts; attempt++) {
        NSError *e = nil;
        NSInteger status = 0;
        NSString *serverMsg = nil;
        BOOL ok = [self performOnceChannel:ch title:title body:body text:text sender:sender time:timeStr service:svc
                                    status:&status serverMsg:&serverMsg error:&e];
        if (ok) return YES;
        if (e) lastErr = e.localizedDescription;
        else if (serverMsg.length) lastErr = [NSString stringWithFormat:@"HTTP %ld：%@", (long)status, serverMsg];
        else lastErr = [NSString stringWithFormat:@"HTTP %ld", (long)status];
        if (attempt < maxAttempts) [NSThread sleepForTimeInterval:1.5];
    }
    if (errOut) *errOut = lastErr ?: @"未知错误";
    return NO;
}

- (BOOL)postJSON:(NSDictionary *)payload toURL:(NSString *)urlStr
    responseData:(NSData **)dataOut status:(NSInteger *)statusOut error:(NSError **)errOut {
    NSString *u = Trim(urlStr);
    NSURL *url = [NSURL URLWithString:u];
    if (url == nil || url.scheme.length == 0 || url.host.length == 0) {
        if (errOut) *errOut = [NSError errorWithDomain:@"SMSForward" code:1 userInfo:@{ NSLocalizedDescriptionKey: @"无效的推送地址" }];
        return NO;
    }
    NSData *postData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
    if (!postData) {
        if (errOut) *errOut = [NSError errorWithDomain:@"SMSForward" code:1 userInfo:@{ NSLocalizedDescriptionKey: @"无法序列化推送内容" }];
        return NO;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 12;
    [req setValue:@"SMSForward/2.0 (iOS)" forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"application/json; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = postData;

    __block NSInteger status = 0;
    __block NSData *respData = nil;
    __block NSError *err = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        status = [(NSHTTPURLResponse *)response statusCode];
        err = error;
        respData = data;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    long waitRes = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(22 * NSEC_PER_SEC)));
    if (waitRes != 0) {
        [task cancel];
        if (errOut) *errOut = [NSError errorWithDomain:@"SMSForward" code:2 userInfo:@{ NSLocalizedDescriptionKey: @"请求超时" }];
        return NO;
    }
    if (statusOut) *statusOut = status;
    if (dataOut) *dataOut = respData;
    if (err) {
        if (errOut) *errOut = err;
        return NO;
    }
    return YES;
}

- (BOOL)performOnceChannel:(NSInteger)ch title:(NSString *)title body:(NSString *)body text:(NSString *)text
                    sender:(NSString *)sender time:(NSString *)timeStr service:(NSString *)svc
                    status:(NSInteger *)statusOut serverMsg:(NSString **)serverMsgOut error:(NSError **)errOut {
    if (ch == kChEmail) {
        NSString *mailErr = nil;
        if ([self sendMailSubject:title body:text error:&mailErr]) {
            if (statusOut) *statusOut = 200;
            return YES;
        }
        if (errOut) *errOut = [NSError errorWithDomain:@"SMSForward" code:3
            userInfo:@{ NSLocalizedDescriptionKey: mailErr ?: @"邮件发送失败" }];
        return NO;
    }

    NSDictionary *payload = nil;
    NSString *targetURL = nil;

    switch (ch) {
        case kChBark: {
            NSString *u = Trim([self configStringForKey:kKeyBarkUrl]);
            while ([u hasSuffix:@"/"]) u = [u substringToIndex:u.length - 1];
            targetURL = u;
            payload = @{ @"title": title ?: @"短信", @"body": body ?: @"", @"group": @"短信", @"isArchive": @"1" };
        } break;
        case kChPushPlus: {
            NSString *raw = Trim([self configStringForKey:kKeyPushPlusToken]);
            NSString *token = nil;
            NSString *endpoint = @"https://www.pushplus.plus/send";
            if (IsHTTPURLString(raw)) {
                endpoint = raw;
                if ([raw rangeOfString:@"token="].location == NSNotFound) {
                    NSString *last = [NSURL URLWithString:raw].lastPathComponent;
                    if (last.length > 0 && ![last isEqualToString:@"send"] && ![last isEqualToString:@"push"]) token = last;
                }
            } else {
                token = raw;
            }
            NSMutableDictionary *p = [NSMutableDictionary dictionary];
            p[@"title"] = title ?: @"短信";
            p[@"content"] = TruncateUTF8(text ?: body ?: @"", 8000);
            p[@"template"] = @"txt";
            // Optional override: "clawbot" (微信ClawBot) / "cmcc" (新消息ClawBot) / empty (default 公众号).
            NSString *ppChannel = Trim([self configStringForKey:kKeyPushPlusChannel]);
            if (ppChannel.length > 0) p[@"channel"] = ppChannel;
            if (token.length > 0) p[@"token"] = token;
            targetURL = endpoint;
            payload = p;
        } break;
        case kChWebhook: {
            targetURL = Trim([self configStringForKey:kKeyWebhookUrl]);
            payload = @{
                @"title": title ?: @"短信", @"body": body ?: @"", @"text": text ?: @"",
                @"from": sender ?: @"", @"service": svc.length ? svc : @"SMS", @"time": timeStr ?: @"",
            };
        } break;
        case kChFeishu: {
            targetURL = Trim([self configStringForKey:kKeyFeishuWebhook]);
            NSString *secret = Trim([self configStringForKey:kKeyFeishuSecret]);
            NSMutableDictionary *p = [NSMutableDictionary dictionary];
            p[@"msg_type"] = @"text";
            p[@"content"] = @{ @"text": TruncateUTF8(text ?: body ?: @"", 8000) };
            if (secret.length > 0) {
                NSString *ts = [NSString stringWithFormat:@"%lld", (long long)[[NSDate date] timeIntervalSince1970]];
                p[@"timestamp"] = ts;
                p[@"sign"] = HMACSHA256Base64([NSString stringWithFormat:@"%@\n%@", ts, secret], @"");
            }
            payload = p;
        } break;
        case kChWeCom: {
            targetURL = Trim([self configStringForKey:kKeyWecomWebhook]);
            payload = @{ @"msgtype": @"text", @"text": @{ @"content": TruncateUTF8(text ?: body ?: @"", 1800) } };
        } break;
        case kChDingTalk: {
            NSString *u = Trim([self configStringForKey:kKeyDingtalkWebhook]);
            NSString *secret = Trim([self configStringForKey:kKeyDingtalkSecret]);
            if (secret.length > 0) {
                NSString *ts = [NSString stringWithFormat:@"%lld", (long long)([[NSDate date] timeIntervalSince1970] * 1000.0)];
                NSString *sign = URLEncodeRFC3986(HMACSHA256Base64(secret, [NSString stringWithFormat:@"%@\n%@", ts, secret]));
                NSString *sep = ([u rangeOfString:@"?"].location == NSNotFound) ? @"?" : @"&";
                u = [u stringByAppendingFormat:@"%@timestamp=%@&sign=%@", sep, ts, sign];
            }
            targetURL = u;
            payload = @{ @"msgtype": @"text", @"text": @{ @"content": TruncateUTF8(text ?: body ?: @"", 8000) } };
        } break;
        case kChTelegram: {
            NSString *token = Trim([self configStringForKey:kKeyTgToken]);
            if ([token hasPrefix:@"bot"]) token = [token substringFromIndex:3];
            NSString *chat = Trim([self configStringForKey:kKeyTgChatId]);
            targetURL = [NSString stringWithFormat:@"https://api.telegram.org/bot%@/sendMessage", token];
            payload = @{
                @"chat_id": chat,
                @"text": TruncateUTF8(text ?: body ?: @"", 3800),
                @"disable_web_page_preview": @YES,
            };
        } break;
        default:
            if (errOut) *errOut = [NSError errorWithDomain:@"SMSForward" code:4 userInfo:@{ NSLocalizedDescriptionKey: @"未知渠道" }];
            return NO;
    }

    NSData *resp = nil;
    NSError *e = nil;
    NSInteger status = 0;
    if (![self postJSON:payload toURL:targetURL responseData:&resp status:&status error:&e]) {
        if (errOut) *errOut = e;
        return NO;
    }
    NSDictionary *json = JSONDictionaryFromData(resp);
    NSString *respText = ResponseText(resp);
    NSString *serverMsg = nil;

    switch (ch) {
        case kChBark: {
            if (json) {
                id code = json[@"code"];
                if ([code respondsToSelector:@selector(integerValue)] && [code integerValue] != 200) {
                    serverMsg = [NSString stringWithFormat:@"%@", json[@"message"] ?: respText];
                }
            }
        } break;
        case kChPushPlus: {
            if (json) {
                id code = json[@"code"];
                if (![code respondsToSelector:@selector(integerValue)] || [code integerValue] != 200) {
                    serverMsg = [NSString stringWithFormat:@"%@", json[@"msg"] ?: respText ?: @"PushPlus 返回异常"];
                }
            }
        } break;
        case kChFeishu: {
            if (json) {
                id sc = json[@"StatusCode"];
                if (sc != nil && [sc respondsToSelector:@selector(integerValue)] && [sc integerValue] != 0) {
                    serverMsg = [NSString stringWithFormat:@"%@", json[@"StatusMessage"] ?: respText];
                }
                id code = json[@"code"];
                if (serverMsg == nil && code != nil && [code respondsToSelector:@selector(integerValue)] && [code integerValue] != 0) {
                    serverMsg = [NSString stringWithFormat:@"%@", json[@"msg"] ?: respText];
                }
            }
        } break;
        case kChWeCom:
        case kChDingTalk: {
            if (json) {
                id code = json[@"errcode"];
                if (code != nil && [code respondsToSelector:@selector(integerValue)] && [code integerValue] != 0) {
                    serverMsg = [NSString stringWithFormat:@"%@", json[@"errmsg"] ?: respText];
                }
            }
        } break;
        case kChTelegram: {
            BOOL tgOK = json != nil && [json[@"ok"] boolValue];
            if (!tgOK) {
                serverMsg = json ? [NSString stringWithFormat:@"%@", json[@"description"] ?: respText] : (respText.length ? respText : @"Telegram 返回异常");
            }
        } break;
        default:
            break;
    }

    if (status < 200 || status >= 300) {
        if (serverMsgOut) *serverMsgOut = Shorten(serverMsg.length ? serverMsg : respText, 120);
        if (statusOut) *statusOut = status;
        return NO;
    }
    if (serverMsg.length > 0) {
        if (serverMsgOut) *serverMsgOut = Shorten(serverMsg, 120);
        if (statusOut) *statusOut = 200;
        return NO;
    }
    if (statusOut) *statusOut = status;
    return YES;
}

- (void)sendTestWithCompletion:(void (^)(BOOL, NSString *))completion {
    dispatch_async(_queue, ^{
        NSString *cfgErr = [self channelsConfigError];
        if (cfgErr) {
            [self addLog:[NSString stringWithFormat:@"测试推送失败：%@", cfgErr]];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self notify];
                if (completion) completion(NO, cfgErr);
            });
            return;
        }
        NSString *timeStr = NowString();
        NSString *title = @"短信 · 测试";
        NSString *body = @"这是一条测试消息，收到说明推送配置成功。";
        NSString *text = [NSString stringWithFormat:@"%@\n%@\n时间：%@ · TEST", title, body, timeStr];
        NSArray<NSNumber *> *chs = [self enabledChannels];
        NSMutableArray<NSString *> *okNames = [NSMutableArray array];
        NSMutableArray<NSString *> *failLines = [NSMutableArray array];
        for (NSNumber *num in chs) {
            NSInteger ch = num.integerValue;
            NSString *sendErr = nil;
            if ([self sendToChannel:ch title:title body:body text:text sender:@"SMSForward" time:timeStr service:@"TEST" error:&sendErr]) {
                [okNames addObject:ChannelName(ch)];
            } else {
                [failLines addObject:[NSString stringWithFormat:@"%@：%@", ChannelName(ch), sendErr ?: @"未知错误"]];
            }
        }
        BOOL ok = failLines.count == 0;
        NSString *summary;
        if (ok) {
            summary = [NSString stringWithFormat:@"已发送到：%@", [okNames componentsJoinedByString:@"、"]];
        } else {
            NSMutableString *ms = [NSMutableString string];
            if (okNames.count) [ms appendFormat:@"成功：%@\n", [okNames componentsJoinedByString:@"、"]];
            [ms appendFormat:@"失败：\n%@", [failLines componentsJoinedByString:@"\n"]];
            summary = ms;
        }
        [self addLog:[NSString stringWithFormat:@"测试推送完成（成功 %ld，失败 %ld）", (long)okNames.count, (long)failLines.count]];
        if (!ok) self.lastError = failLines.firstObject;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self notify];
            if (completion) completion(ok, summary);
        });
    });
}

#pragma mark - E-mail (SMTP)

- (NSArray<NSString *> *)mailRecipients {
    NSString *raw = [self configStringForKey:kKeyMailTo] ?: @"";
    NSCharacterSet *seps = [NSCharacterSet characterSetWithCharactersInString:@",;，； \n\t"];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *p in [raw componentsSeparatedByCharactersInSet:seps]) {
        NSString *t = Trim(p);
        if (t.length > 0 && [t rangeOfString:@"@"].location != NSNotFound) [out addObject:t];
    }
    return out;
}

- (BOOL)sendMailSubject:(NSString *)subject body:(NSString *)bodyText error:(NSString **)errOut {
    NSString *cfgErr = [self channelConfigError:kChEmail];
    if (cfgErr) { if (errOut) *errOut = cfgErr; return NO; }

    NSString *host = Trim([self configStringForKey:kKeySmtpHost]);
    NSInteger port = [self smtpPortNumber];
    NSString *user = Trim([self configStringForKey:kKeySmtpUser]);
    NSString *pass = [self configStringForKey:kKeySmtpPass] ?: @"";
    NSArray<NSString *> *rcpts = [self mailRecipients];
    BOOL implicitTLS = (port == 465);

    SMTPClient *c = [[SMTPClient alloc] init];
    NSString *e = nil;
    if (![c openHost:host port:port implicitTLS:implicitTLS error:&e]) {
        if (errOut) *errOut = e;
        [c disconnect];
        return NO;
    }

    BOOL ok = NO;
    NSString *resp = nil;
    do {
        resp = [c readResponseWithTimeout:25 error:&e];
        if (!resp) break;
        if (![resp hasPrefix:@"220"]) {
            e = [NSString stringWithFormat:@"SMTP 服务未就绪：%@", OneLine(resp)];
            break;
        }
        if (![c sendCommand:@"EHLO smsforward.local" expect:@"250" response:&resp error:&e]) break;

        if (!implicitTLS) {
            if ([resp rangeOfString:@"STARTTLS"].location == NSNotFound) {
                e = @"服务器不支持 STARTTLS，请改用 465 端口（SSL）";
                break;
            }
            if (![c sendCommand:@"STARTTLS" expect:@"220" response:&resp error:&e]) break;
            if (![c upgradeToTLS]) { e = @"TLS 握手失败"; break; }
            if (![c sendCommand:@"EHLO smsforward.local" expect:@"250" response:&resp error:&e]) break;
        }

        BOOL supportsLogin = ([resp rangeOfString:@"LOGIN"].location != NSNotFound);
        BOOL supportsPlain = ([resp rangeOfString:@"PLAIN"].location != NSNotFound);
        if (supportsLogin || !supportsPlain) {
            if (![c sendCommand:@"AUTH LOGIN" expect:@"334" response:&resp error:&e]) break;
            if (![c sendCommand:B64([user dataUsingEncoding:NSUTF8StringEncoding]) expect:@"334" response:&resp error:&e]) break;
            if (![c sendCommand:B64([pass dataUsingEncoding:NSUTF8StringEncoding]) expect:@"235" response:&resp error:&e]) break;
        } else {
            NSMutableData *raw = [NSMutableData data];
            [raw appendBytes:"\0" length:1];
            [raw appendData:[user dataUsingEncoding:NSUTF8StringEncoding]];
            [raw appendBytes:"\0" length:1];
            [raw appendData:[pass dataUsingEncoding:NSUTF8StringEncoding]];
            if (![c sendCommand:[@"AUTH PLAIN " stringByAppendingString:B64(raw)] expect:@"235" response:&resp error:&e]) break;
        }

        if (![c sendCommand:[NSString stringWithFormat:@"MAIL FROM:<%@>", user] expect:@"250" response:&resp error:&e]) break;
        BOOL rcptOK = YES;
        for (NSString *rcpt in rcpts) {
            if (![c sendCommand:[NSString stringWithFormat:@"RCPT TO:<%@>", rcpt] expect:@"25" response:&resp error:&e]) {
                rcptOK = NO;
                break;
            }
        }
        if (!rcptOK) break;
        if (![c sendCommand:@"DATA" expect:@"354" response:&resp error:&e]) break;

        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        df.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"GMT"];
        df.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss Z";
        NSString *dateStr = [df stringFromDate:[NSDate date]];
        NSString *subjectEnc = [NSString stringWithFormat:@"=?UTF-8?B?%@?=", B64([(subject ?: @"短信") dataUsingEncoding:NSUTF8StringEncoding])];
        NSString *toHeader = [rcpts componentsJoinedByString:@", "];
        NSMutableString *msg = [NSMutableString stringWithFormat:
            @"From: <%@>\r\nTo: %@\r\nSubject: %@\r\nDate: %@\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n",
            user, toHeader, subjectEnc, dateStr];
        [msg appendString:Base64Wrapped([(bodyText ?: @"") dataUsingEncoding:NSUTF8StringEncoding])];
        [msg appendString:@"\r\n.\r\n"];
        if (![c sendRawData:[msg dataUsingEncoding:NSUTF8StringEncoding] expect:@"250" response:&resp error:&e]) break;

        ok = YES;
        [c sendCommand:@"QUIT" expect:@"221" response:NULL error:NULL]; // best effort
    } while (0);

    [c disconnect];
    if (!ok) {
        if (errOut) {
            if (e && [e rangeOfString:@"535"].location != NSNotFound) {
                *errOut = [NSString stringWithFormat:@"%@（请确认使用的是邮箱授权码/专用密码，且发件邮箱填写正确）", e];
            } else {
                *errOut = e ?: @"邮件发送失败";
            }
        }
        return NO;
    }
    return YES;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self cancelWatchersOnQueue];
}

@end
