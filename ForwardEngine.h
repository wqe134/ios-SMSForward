// ForwardEngine.h - configuration, forwarding state and the push engine shared by UI and daemon.
#import "Common.h"
#import "SMSStore.h"
#import "SMTPClient.h"

@interface ForwardEngine : NSObject {
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    dispatch_source_t _fallbackTimer;
    dispatch_source_t _kqSource;
    dispatch_source_t _heartbeatTimer;
    int _kq;
    int _vnodeFd;
    BOOL _eventDriven;
    uint64_t _debounceGen;
    uint64_t _reopenGen;
    NSString *_watchedPath;
    NSURLSession *_session;
    NSMutableDictionary<NSString *, id> *_config;
    NSTimeInterval _daemonStartTime;
}
@property (nonatomic, strong) SMSStore *store;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL savedRunning; // persisted intent; survives relaunch
@property (nonatomic, assign) long long lastRowid;
@property (nonatomic, assign) NSInteger sentCount; // successful channel deliveries
@property (nonatomic, assign) NSInteger failCount; // failed channel deliveries
@property (nonatomic, copy) NSString *dbStatus;
@property (nonatomic, copy) NSString *lastError;
@property (nonatomic, strong) NSMutableArray<NSString *> *logs;
@property (nonatomic, assign) BOOL isDaemon;
@property (nonatomic, copy) NSString *lastHelperError;
@property (nonatomic, copy) void (^onUpdate)(void);

+ (instancetype)shared;
- (void)saveConfig;
- (void)addLog:(NSString *)line;
- (void)notify;
- (void)loadSharedConfigIfPresent;

// Multi-channel config (stored as flat keys in allConfigKeys).
- (NSString *)configStringForKey:(NSString *)key;
- (BOOL)configBoolForKey:(NSString *)key;
- (void)setConfigString:(NSString *)value forKey:(NSString *)key;
- (void)setConfigBool:(BOOL)value forKey:(NSString *)key;
- (NSArray<NSNumber *> *)enabledChannels;
- (NSArray<NSNumber *> *)targetChannelsForSender:(NSString *)sender body:(NSString *)body;
- (NSString *)channelConfigError:(NSInteger)ch;
- (NSString *)channelsConfigError;

- (NSString *)checkDatabase;
- (NSString *)start;
- (void)stop;
- (void)sendTestWithCompletion:(void (^)(BOOL ok, NSString *msg))completion;
- (NSString *)statusText;
- (NSString *)logText;
- (BOOL)isHelperRunning;
- (BOOL)startHelperWithError:(NSString **)errOut;
- (void)stopHelper;
- (void)restartHelper;
@end

/// Entry point for the detached background process started with `--daemon`.
int SMSForwardRunDaemon(void);
