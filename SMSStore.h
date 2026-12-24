// SMSStore.h - read-only sms.db reader (schema-adaptive).
#import "Common.h"

@interface SMSStore : NSObject {
    sqlite3 *_db;
    NSArray<NSString *> *_cols;
    NSString *_selectSQL;
}
- (BOOL)openPath:(NSString *)path error:(NSString **)errMsg;
- (long long)maxRowId;
- (long long)countMessages;
- (NSArray<NSDictionary *> *)messagesAfter:(long long)rowid limit:(int)limit error:(NSString **)errMsg;
- (void)close;
@end
