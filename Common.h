// Common.h - shared constants, channel helpers, config keys and daemon state utilities.
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <sqlite3.h>
#import <spawn.h>
#import <signal.h>
#import <sys/wait.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <string.h>
#import <sys/event.h>

/// Path of the system SMS database (read-only access).
extern NSString *const kDBPath;

/// Push channels. Any number of them can be enabled at the same time.
enum {
    kChBark = 0,
    kChPushPlus = 1,
    kChEmail = 2,
    kChWebhook = 3,
    kChFeishu = 4,
    kChWeCom = 5,
    kChDingTalk = 6,
    kChTelegram = 7,
    kChCount = 8,
};

// Per-channel config keys (stored in NSUserDefaults and the shared config.plist).
#define kKeyBarkUrl @"barkUrl"
#define kKeyPushPlusToken @"pushplusToken"
#define kKeyPushPlusChannel @"pushplusChannel"
#define kKeySmtpHost @"smtpHost"
#define kKeySmtpPort @"smtpPort"
#define kKeySmtpUser @"smtpUser"
#define kKeySmtpPass @"smtpPass"
#define kKeyMailTo @"mailTo"
#define kKeyWebhookUrl @"webhookUrl"
#define kKeyFeishuWebhook @"feishuWebhook"
#define kKeyFeishuSecret @"feishuSecret"
#define kKeyWecomWebhook @"wecomWebhook"
#define kKeyDingtalkWebhook @"dingtalkWebhook"
#define kKeyDingtalkSecret @"dingtalkSecret"
#define kKeyTgToken @"tgToken"
#define kKeyTgChatId @"tgChatId"

// Per-channel switches and keyword routing.
#define kKeyEnBark @"enBark"
#define kKeyEnPushPlus @"enPushPlus"
#define kKeyEnEmail @"enEmail"
#define kKeyEnWebhook @"enWebhook"
#define kKeyEnFeishu @"enFeishu"
#define kKeyEnWeCom @"enWeCom"
#define kKeyEnDingTalk @"enDingTalk"
#define kKeyEnTelegram @"enTelegram"

#define kKeyKwBark @"kwBark"
#define kKeyKwPushPlus @"kwPushPlus"
#define kKeyKwEmail @"kwEmail"
#define kKeyKwWebhook @"kwWebhook"
#define kKeyKwFeishu @"kwFeishu"
#define kKeyKwWeCom @"kwWeCom"
#define kKeyKwDingTalk @"kwDingTalk"
#define kKeyKwTelegram @"kwTelegram"

// Global switches.
#define kKeyOnlyOTP @"onlyOTP"
#define kKeyOnlySMS @"onlySMS"

NSString *ChannelName(NSInteger ch);
NSArray<NSNumber *> *AllChannels(void);
NSArray<NSString *> *AllConfigKeys(void);
BOOL IsBoolConfigKey(NSString *key);
NSString *EnabledKeyForChannel(NSInteger ch);
NSString *KeywordKeyForChannel(NSInteger ch);
NSArray<NSString *> *KeywordList(NSString *raw);

NSString *Trim(NSString *s);
NSString *OneLine(NSString *s);
NSString *B64(NSData *d);
NSString *Base64Wrapped(NSData *d);
NSString *Shorten(NSString *s, NSUInteger maxLen);
NSString *TruncateUTF8(NSString *s, NSUInteger maxBytes);
NSString *HMACSHA256Base64(NSString *key, NSString *message);
NSString *URLEncodeRFC3986(NSString *s);
NSString *NowString(void);
NSString *FormatCocoaDate(double cocoaSeconds);
NSString *FormatDuration(NSTimeInterval seconds);

NSString *SharedStateDir(void);
NSString *HelperPidPath(void);
NSString *HelperStatusPath(void);
NSString *LastRowidPath(void);
NSString *SharedLogPath(void);
NSString *SharedConfigPath(void);
long long ReadLastRowidFile(void);
void AppendLogLine(NSString *entry);
pid_t ReadPidFile(NSString *path);
BOOL ProcessIsAlive(pid_t pid);
BOOL HelperProcessRunning(pid_t *pidOut);
BOOL KillHelperProcess(void);
BOOL SpawnHelperProcess(NSString **errOut);
void daemonSignalHandler(int sig);
NSString *StringFromColumn(sqlite3_stmt *st, int idx);
NSString *ExtractFromAttributedBody(NSData *data);
