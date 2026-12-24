// SMTPClient.m
#import "SMTPClient.h"
#import "Common.h"

@implementation SMTPClient

- (instancetype)init {
    if (self = [super init]) { _readBuf = [NSMutableData data]; }
    return self;
}

- (void)stream:(NSStream *)aStream handleEvent:(NSStreamEvent)eventCode {}

- (void)applyTLSSettings {
    NSDictionary *settings = @{
        (__bridge NSString *)kCFStreamSSLLevel: (__bridge NSString *)kCFStreamSocketSecurityLevelNegotiatedSSL,
        (__bridge NSString *)kCFStreamSSLPeerName: self.host ?: @"",
    };
    [self.input setProperty:settings forKey:(__bridge NSString *)kCFStreamPropertySSLSettings];
    [self.output setProperty:settings forKey:(__bridge NSString *)kCFStreamPropertySSLSettings];
}

- (BOOL)openHost:(NSString *)host port:(NSInteger)port implicitTLS:(BOOL)tls error:(NSString **)errOut {
    self.host = host;
    CFReadStreamRef rs = NULL;
    CFWriteStreamRef ws = NULL;
    CFStreamCreatePairWithSocketToHost(kCFAllocatorDefault, (__bridge CFStringRef)host, (UInt32)port, &rs, &ws);
    if (!rs || !ws) {
        if (errOut) *errOut = [NSString stringWithFormat:@"无法创建到 %@:%ld 的连接", host, (long)port];
        return NO;
    }
    self.input = (__bridge_transfer NSInputStream *)rs;
    self.output = (__bridge_transfer NSOutputStream *)ws;
    self.input.delegate = self;
    self.output.delegate = self;
    [self.input scheduleInRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
    [self.output scheduleInRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
    if (tls) [self applyTLSSettings];
    [self.input open];
    [self.output open];

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15];
    while (self.output.streamStatus != NSStreamStatusOpen) {
        if (self.output.streamStatus == NSStreamStatusError || self.input.streamStatus == NSStreamStatusError) {
            NSError *e = self.output.streamError ?: self.input.streamError;
            NSString *reason = e.localizedDescription ?: @"连接失败";
            if (errOut) *errOut = [NSString stringWithFormat:@"连接 %@:%ld 失败：%@", host, (long)port, reason];
            return NO;
        }
        if ([deadline timeIntervalSinceNow] <= 0) {
            if (errOut) *errOut = [NSString stringWithFormat:@"连接 %@:%ld 超时", host, (long)port];
            return NO;
        }
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
    return YES;
}

- (void)disconnect {
    if (self.input) {
        [self.input close];
        [self.input removeFromRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
        self.input.delegate = nil;
        self.input = nil;
    }
    if (self.output) {
        [self.output close];
        [self.output removeFromRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
        self.output.delegate = nil;
        self.output = nil;
    }
    [self.readBuf setLength:0];
}

- (NSString *)takeLine {
    const uint8_t *b = (const uint8_t *)self.readBuf.bytes;
    NSUInteger n = self.readBuf.length;
    for (NSUInteger i = 0; i < n; i++) {
        if (b[i] == '\n') {
            NSUInteger len = i;
            if (len > 0 && b[len - 1] == '\r') len--;
            NSString *line = [[NSString alloc] initWithBytes:b length:len encoding:NSISOLatin1StringEncoding];
            [self.readBuf replaceBytesInRange:NSMakeRange(0, i + 1) withBytes:NULL length:0];
            return line ?: @"";
        }
    }
    return nil;
}

- (NSString *)readResponseWithTimeout:(NSTimeInterval)timeout error:(NSString **)errOut {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSString *firstCode = nil;
    while (YES) {
        NSString *line = nil;
        while ((line = [self takeLine]) != nil) {
            [lines addObject:line];
            if (firstCode == nil) firstCode = (line.length >= 3) ? [line substringToIndex:3] : @"";
            BOOL isFinal = NO;
            if (line.length == 3 && [line isEqualToString:firstCode]) {
                isFinal = YES;
            } else if (line.length >= 4 && firstCode.length == 3 &&
                       [[line substringToIndex:3] isEqualToString:firstCode] && [line characterAtIndex:3] == ' ') {
                isFinal = YES;
            }
            if (isFinal && firstCode.length == 3) {
                return [lines componentsJoinedByString:@"\n"];
            }
        }
        if (self.input.streamStatus == NSStreamStatusError) {
            NSError *e = self.input.streamError;
            if (errOut) *errOut = [NSString stringWithFormat:@"连接错误：%@", e.localizedDescription ?: @"未知"];
            return nil;
        }
        if (self.input.streamStatus == NSStreamStatusAtEnd || self.input.streamStatus == NSStreamStatusClosed) {
            if (errOut) *errOut = @"服务器关闭了连接";
            return nil;
        }
        if ([deadline timeIntervalSinceNow] <= 0) {
            if (errOut) *errOut = @"等待服务器响应超时";
            return nil;
        }
        if (self.input.hasBytesAvailable) {
            uint8_t buf[4096];
            NSInteger n = [self.input read:buf maxLength:sizeof(buf)];
            if (n > 0) { [self.readBuf appendBytes:buf length:(NSUInteger)n]; continue; }
            if (n < 0) {
                NSError *e = self.input.streamError;
                if (errOut) *errOut = [NSString stringWithFormat:@"读取失败：%@", e.localizedDescription ?: @"未知"];
                return nil;
            }
        }
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.03]];
    }
}

- (BOOL)writeData:(NSData *)data error:(NSString **)errOut {
    const uint8_t *p = (const uint8_t *)data.bytes;
    NSUInteger remaining = data.length;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:20];
    while (remaining > 0) {
        if (self.output.streamStatus == NSStreamStatusError) {
            NSError *e = self.output.streamError;
            if (errOut) *errOut = [NSString stringWithFormat:@"发送失败：%@", e.localizedDescription ?: @"未知"];
            return NO;
        }
        if (self.output.hasSpaceAvailable) {
            NSInteger n = [self.output write:p maxLength:(NSInteger)MIN(remaining, (NSUInteger)4096)];
            if (n > 0) { p += n; remaining -= (NSUInteger)n; continue; }
            if (n < 0) {
                NSError *e = self.output.streamError;
                if (errOut) *errOut = [NSString stringWithFormat:@"发送失败：%@", e.localizedDescription ?: @"未知"];
                return NO;
            }
        }
        if ([deadline timeIntervalSinceNow] <= 0) {
            if (errOut) *errOut = @"发送超时";
            return NO;
        }
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.03]];
    }
    return YES;
}

- (BOOL)checkResponse:(NSString *)resp expect:(NSString *)expect response:(NSString **)respOut error:(NSString **)errOut {
    if (!resp) return NO;
    if (respOut) *respOut = resp;
    if (expect.length > 0 && ![resp hasPrefix:expect]) {
        if (errOut) *errOut = [NSString stringWithFormat:@"SMTP 返回异常：%@", OneLine(resp)];
        return NO;
    }
    return YES;
}

- (BOOL)sendCommand:(NSString *)cmd expect:(NSString *)expect response:(NSString **)respOut error:(NSString **)errOut {
    NSString *line = [cmd stringByAppendingString:@"\r\n"];
    NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (![self writeData:d error:errOut]) return NO;
    NSString *resp = [self readResponseWithTimeout:25 error:errOut];
    return [self checkResponse:resp expect:expect response:respOut error:errOut];
}

- (BOOL)sendRawData:(NSData *)data expect:(NSString *)expect response:(NSString **)respOut error:(NSString **)errOut {
    if (![self writeData:data error:errOut]) return NO;
    NSString *resp = [self readResponseWithTimeout:25 error:errOut];
    return [self checkResponse:resp expect:expect response:respOut error:errOut];
}

- (BOOL)upgradeToTLS {
    [self.readBuf setLength:0];
    [self applyTLSSettings];
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
    return self.input.streamStatus != NSStreamStatusError && self.output.streamStatus != NSStreamStatusError;
}

@end
