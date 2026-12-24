// SMSStore.m
#import "SMSStore.h"
#import "Common.h"

@implementation SMSStore

- (BOOL)openPath:(NSString *)path error:(NSString **)errMsg {
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(path.fileSystemRepresentation, &db,
                             SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, NULL);
    if (rc != SQLITE_OK || db == NULL) {
        // Some WAL setups refuse a read-only handle; retry read-write with query_only enforced below.
        if (db) { sqlite3_close(db); db = NULL; }
        rc = sqlite3_open_v2(path.fileSystemRepresentation, &db,
                             SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, NULL);
    }
    if (rc != SQLITE_OK || db == NULL) {
        if (errMsg) *errMsg = [NSString stringWithFormat:@"打开 sms.db 失败 (%d): %s", rc, db ? sqlite3_errmsg(db) : "no handle"];
        if (db) sqlite3_close(db);
        return NO;
    }
    _db = db;
    sqlite3_busy_timeout(_db, 1500);
    sqlite3_exec(_db, "PRAGMA query_only=ON;", NULL, NULL, NULL);

    NSMutableArray<NSString *> *cols = [NSMutableArray array];
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(_db, "PRAGMA table_info(message);", -1, &st, NULL) == SQLITE_OK) {
        while (sqlite3_step(st) == SQLITE_ROW) {
            NSString *name = StringFromColumn(st, 1);
            if (name.length) [cols addObject:name];
        }
        sqlite3_finalize(st);
    } else {
        if (errMsg) *errMsg = [NSString stringWithFormat:@"解析表结构失败: %s", sqlite3_errmsg(_db)];
        sqlite3_close(_db); _db = NULL;
        return NO;
    }
    if (cols.count == 0) {
        if (errMsg) *errMsg = @"数据库中没有 message 表，可能不是有效 sms.db";
        sqlite3_close(_db); _db = NULL;
        return NO;
    }
    if (![cols containsObject:@"is_from_me"] || ![cols containsObject:@"date"]) {
        if (errMsg) *errMsg = @"message 表缺少必要字段";
        sqlite3_close(_db); _db = NULL;
        return NO;
    }
    _cols = cols;

    NSString *senderExpr = @"''";
    if ([cols containsObject:@"address"]) senderExpr = @"m.address";
    else if ([cols containsObject:@"handle_id"]) senderExpr = @"(SELECT h.id FROM handle h WHERE h.ROWID = m.handle_id)";

    NSString *textExpr = [cols containsObject:@"text"] ? @"m.text" : @"NULL";
    NSString *subjectExpr = [cols containsObject:@"subject"] ? @"m.subject" : @"NULL";
    NSString *serviceExpr = [cols containsObject:@"service"] ? @"m.service" : @"NULL";
    NSString *attrExpr = [cols containsObject:@"attributedBody"] ? @"m.attributedBody" : @"NULL";

    _selectSQL = [NSString stringWithFormat:
        @"SELECT m.ROWID, m.date, m.is_from_me, %@, %@, %@, %@, %@ FROM message m "
         "WHERE m.ROWID > ? AND m.is_from_me = 0 ORDER BY m.ROWID ASC LIMIT ?;",
        senderExpr, textExpr, subjectExpr, serviceExpr, attrExpr];
    return YES;
}

- (long long)maxRowId {
    if (!_db) return 0;
    sqlite3_stmt *st = NULL;
    long long v = 0;
    if (sqlite3_prepare_v2(_db, "SELECT COALESCE(MAX(ROWID),0) FROM message;", -1, &st, NULL) == SQLITE_OK) {
        if (sqlite3_step(st) == SQLITE_ROW) v = sqlite3_column_int64(st, 0);
        sqlite3_finalize(st);
    }
    return v;
}

- (long long)countMessages {
    if (!_db) return 0;
    sqlite3_stmt *st = NULL;
    long long v = 0;
    if (sqlite3_prepare_v2(_db, "SELECT COUNT(*) FROM message;", -1, &st, NULL) == SQLITE_OK) {
        if (sqlite3_step(st) == SQLITE_ROW) v = sqlite3_column_int64(st, 0);
        sqlite3_finalize(st);
    }
    return v;
}

- (NSArray<NSDictionary *> *)messagesAfter:(long long)rowid limit:(int)limit error:(NSString **)errMsg {
    if (!_db) return @[];
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(_db, _selectSQL.UTF8String, -1, &st, NULL) != SQLITE_OK) {
        if (errMsg) *errMsg = [NSString stringWithFormat:@"查询失败: %s", sqlite3_errmsg(_db)];
        return @[];
    }
    sqlite3_bind_int64(st, 1, rowid);
    sqlite3_bind_int(st, 2, limit);

    NSMutableArray *out = [NSMutableArray array];
    while (sqlite3_step(st) == SQLITE_ROW) {
        long long rid = sqlite3_column_int64(st, 0);
        double date = sqlite3_column_double(st, 1);
        NSString *sender = StringFromColumn(st, 3) ?: @"未知号码";
        NSString *text = StringFromColumn(st, 4);
        NSString *subject = StringFromColumn(st, 5);
        NSString *service = StringFromColumn(st, 6);
        const void *blob = sqlite3_column_blob(st, 7);
        int blobLen = sqlite3_column_bytes(st, 7);

        NSString *body = text;
        if (body.length == 0 && blob && blobLen > 0) {
            body = ExtractFromAttributedBody([NSData dataWithBytes:blob length:(NSUInteger)blobLen]);
        }
        if (body.length == 0 && subject.length > 0) body = subject;
        if (!body) body = @"";

        [out addObject:@{
            @"rowid": @(rid),
            @"date": @(date),
            @"sender": sender,
            @"body": body,
            @"service": service ?: @"",
        }];
    }
    sqlite3_finalize(st);
    return out;
}

- (void)close {
    if (_db) { sqlite3_close(_db); _db = NULL; }
}

- (void)dealloc { [self close]; }

@end
