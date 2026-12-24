// main.m - app entry point and background daemon entry point.
#import "Common.h"
#import "ForwardEngine.h"
#import "UI.h"

#pragma mark - Background helper entry

int SMSForwardRunDaemon(void) {
    @autoreleasepool {
        NSString *pidPath = HelperPidPath();
        NSFileManager *fm = [NSFileManager defaultManager];
        pid_t old = ReadPidFile(pidPath);
        if (old > 0 && old != getpid() && kill(old, 0) == 0) return 0; // already running
        [fm removeItemAtPath:pidPath error:NULL];
        NSString *pidStr = [NSString stringWithFormat:@"%d", getpid()];
        if (![pidStr writeToFile:pidPath atomically:YES encoding:NSUTF8StringEncoding error:NULL]) return 1;

        signal(SIGTERM, daemonSignalHandler);
        signal(SIGINT, daemonSignalHandler);
        signal(SIGHUP, SIG_IGN);
        signal(SIGPIPE, SIG_IGN);

        [[NSUserDefaults standardUserDefaults] synchronize];
        ForwardEngine *e = [ForwardEngine shared];
        e.isDaemon = YES;
        e.onUpdate = nil;
        [e loadSharedConfigIfPresent];
        long long fr = ReadLastRowidFile();
        if (fr > e.lastRowid) e.lastRowid = fr;

        NSString *err = [e start];
        if (err) {
            e.lastError = err;
            [e addLog:[NSString stringWithFormat:@"后台守护启动失败：%@", err]];
            [e notify];
            [fm removeItemAtPath:pidPath error:NULL];
            return 1;
        }
        [e addLog:[NSString stringWithFormat:@"后台守护运行中（PID %d）", getpid()]];
        [e notify];
        dispatch_main();
    }
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        if (argc > 1 && strcmp(argv[1], "--daemon") == 0) {
            return SMSForwardRunDaemon();
        }
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
