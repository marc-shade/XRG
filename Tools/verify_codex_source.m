// Use the isolated Foundation home provided by Tools/verify_ai_token_meter.sh.
#import "XRGAITokenMiner.h"
#import <sqlite3.h>
#import <math.h>

static void require(BOOL value, NSString *reason) {
    if (!value) { fprintf(stderr, "%s\n", reason.UTF8String); exit(1); }
}
static sqlite3 *database(NSString *file) {
    sqlite3 *db = NULL;
    require(sqlite3_open(file.fileSystemRepresentation, &db) == SQLITE_OK, @"Cannot open fixture database");
    return db;
}
static void sql(sqlite3 *db, const char *query) {
    require(sqlite3_exec(db, query, NULL, NULL, NULL) == SQLITE_OK, @(sqlite3_errmsg(db)));
}
static void seed(NSString *path, int count) {
    sqlite3 *db = database(path);
    sql(db, "CREATE TABLE threads(id TEXT PRIMARY KEY, tokens_used INTEGER, created_at INTEGER,rollout_path TEXT,cwd TEXT)");
    sqlite3_stmt *s = NULL;
    require(sqlite3_prepare_v2(db, "INSERT INTO threads VALUES('active',?,1,NULL,'/personal')", -1, &s, NULL) == SQLITE_OK, @"Cannot prepare baseline");
    sqlite3_bind_int(s, 1, count);
    require(sqlite3_step(s) == SQLITE_DONE, @"Cannot create baseline");
    sqlite3_finalize(s);
    sqlite3_close(db);
}
static void append(NSString *path, NSDictionary *row) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:row options:0 error:NULL];
    NSFileHandle *f = [NSFileHandle fileHandleForWritingAtPath:path];
    require(f != nil, @"Cannot open rollout");
    [f seekToEndOfFile]; [f writeData:json]; [f writeData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]]; [f closeFile];
}
static NSDictionary *rolloutCount(int count) {
    return @{@"type":@"event_msg", @"payload":@{@"type":@"token_count",@"info":@{@"total_token_usage":@{@"total_tokens":@(count)}}}};
}
static void observe(XRGAITokenMiner *m, UInt64 total, double ceiling, NSString *description) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8.0];
    do {
        [m getLatestTokenInfo];
        require(m.codexTokenRate <= ceiling + 1e-5, [NSString stringWithFormat:@"%@: false rate %f",description,m.codexTokenRate]);
        if (m.totalCodexTokens == total) return;
        [NSThread sleepForTimeInterval:.1];
    } while (deadline.timeIntervalSinceNow > 0);
    require(NO, [NSString stringWithFormat:@"%@: observed %llu, expected %llu",description,m.totalCodexTokens,total]);
}
static void checkHermesReplacement(XRGAITokenMiner *miner, NSString *root) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [root stringByAppendingPathComponent:@".hermes"];
    require([fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL], @"Cannot create Hermes directory");
    NSString *path = [dir stringByAppendingPathComponent:@"state.db"];
    NSString *next = [dir stringByAppendingPathComponent:@"next.db"];
    const char *schema = "CREATE TABLE sessions(model TEXT,input_tokens INTEGER,output_tokens INTEGER,actual_cost_usd REAL,estimated_cost_usd REAL)";
    sqlite3 *db = database(path);
    sql(db, schema);
    sql(db, "INSERT INTO sessions VALUES('local',8,2,0,0)");
    [miner getLatestTokenInfo];
    require(miner.totalHermesTokens == 10 && miner.hermesTokenRate == 0, @"Hermes baseline");
    sql(db, "UPDATE sessions SET output_tokens=5");
    [miner getLatestTokenInfo];
    require(miner.totalHermesTokens == 13 && fabs(miner.hermesTokenRate - .3) < 1e-5, @"Hermes live usage");
    sqlite3_close(db);
    db = database(next);
    sql(db,schema);
    sql(db,"INSERT INTO sessions VALUES('local',80000,20000,0,0)");
    sqlite3_close(db);
    require(rename(next.fileSystemRepresentation,path.fileSystemRepresentation) == 0, @"Cannot rotate Hermes store");
    [miner getLatestTokenInfo];
    require(miner.totalHermesTokens == 100000 && fabs(miner.hermesTokenRate - .3) < 1e-5, @"Hermes replacement imported history as live usage");
    db = database(path);
    sql(db, "UPDATE sessions SET output_tokens=output_tokens+4");
    sqlite3_close(db);
    [miner getLatestTokenInfo];
    require(miner.totalHermesTokens == 100004 && fabs(miner.hermesTokenRate - .7) < 1e-5, @"Hermes live usage after replacement");
}
int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2 || ![NSHomeDirectory().stringByResolvingSymlinksInPath isEqualToString:[@(argv[1]) stringByResolvingSymlinksInPath]]) return 2;
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *root = [NSHomeDirectory() stringByAppendingPathComponent:@".codex"];
        require(![fm fileExistsAtPath:root], @"Test home must be empty");
        NSString *sessions = [root stringByAppendingPathComponent:@"sessions"];
        require([fm createDirectoryAtPath:sessions withIntermediateDirectories:YES attributes:nil error:NULL], @"Cannot create session directory");
        NSString *journal = [sessions stringByAppendingPathComponent:@"rollout-historical.jsonl"];
        [fm createFileAtPath:journal contents:nil attributes:nil];
        append(journal, rolloutCount(30));
        NSString *old = [root stringByAppendingPathComponent:@"state_5.sqlite"];
        NSString *newer = [root stringByAppendingPathComponent:@"state_6.sqlite"];
        seed(old, 100);
        XRGAITokenMiner *miner = [XRGAITokenMiner new]; [miner setDataSize:20];
        observe(miner, 100, 0, @"initial SQLite baseline");
        seed(newer, 800);
        observe(miner, 800, 0, @"newer compatible SQLite baseline");
        require([fm moveItemAtPath:newer toPath:[newer stringByAppendingString:@".retired"] error:NULL], @"Cannot rotate database");
        observe(miner, 100, 0, @"previous compatible version");
        require([fm moveItemAtPath:old toPath:[old stringByAppendingString:@".retired"] error:NULL], @"Cannot retire database");
        observe(miner, 30, 0, @"rollout fallback baseline");
        append(journal, rolloutCount(35));
        observe(miner, 35, .5, @"incremental rollout");
        require(fabs(miner.codexTokenRate - .5) < 1e-5, @"Appended rollout failed to move rate");
        seed(newer, 900);
        observe(miner, 900, .5, @"adopt newly created database");
        // Replace a database in-place at the same path with the same thread ID.
        NSString *replacement = [root stringByAppendingPathComponent:@"replacement.tmp"];
        seed(replacement, 10000);
        require(rename(replacement.fileSystemRepresentation,newer.fileSystemRepresentation)==0, @"Cannot swap database");
        observe(miner, 10000, .5, @"same-name database replacement");

        sqlite3 *writer = database(newer);
        sql(writer, "BEGIN EXCLUSIVE");
        observe(miner, 10000, .5, @"locked database retained");
        sql(writer, "UPDATE threads SET tokens_used=tokens_used+4 WHERE id='active';COMMIT");
        observe(miner, 10004, .9, @"increment after locked read");
        require(miner.codexTokenRate >= .4 - 1e-5, @"Lost increment following lock");
        NSString *late = [sessions stringByAppendingPathComponent:@"rollout-late.jsonl"];
        sqlite3_stmt *birth = NULL;
        require(sqlite3_prepare_v2(writer,"INSERT INTO threads VALUES('late',11,strftime('%s','now'),?,'/personal')",-1,&birth,NULL)==SQLITE_OK,@"Prepare new thread");
        sqlite3_bind_text(birth,1,late.fileSystemRepresentation,-1,SQLITE_TRANSIENT);
        require(sqlite3_step(birth)==SQLITE_DONE, @"Insert new thread"); sqlite3_finalize(birth);
        observe(miner,10015,.9,@"first rollout not yet readable");
        [NSThread sleepForTimeInterval:.3]; [miner getLatestTokenInfo];
        [fm createFileAtPath:late contents:nil attributes:nil];
        append(late,@{@"type":@"session_meta",@"payload":@{@"id":@"late"}});
        NSDate *end=[NSDate dateWithTimeIntervalSinceNow:5.0];
        while (miner.codexTokenRate < 1.5-1e-5 && end.timeIntervalSinceNow>0) { [NSThread sleepForTimeInterval:.1]; [miner getLatestTokenInfo]; }
        require(miner.codexTokenRate >= 1.5 - 1e-5 && miner.codexTokenRate <= 2.0 + 1e-5, @"Unreadable first-turn rollout was lost or replayed");
        // A fork's first SQL total can include inherited history. Its delayed
        // file can already include a second receipt counted by a subsequent SQL delta.
        NSString *fork = [sessions stringByAppendingPathComponent:@"rollout-fork.jsonl"];
        require(sqlite3_prepare_v2(writer,"INSERT INTO threads VALUES('fork',400,strftime('%s','now'),?,'/personal')",-1,&birth,NULL)==SQLITE_OK,@"Prepare fork");
        sqlite3_bind_text(birth,1,fork.fileSystemRepresentation,-1,SQLITE_TRANSIENT);
        require(sqlite3_step(birth)==SQLITE_DONE,@"Insert fork"); sqlite3_finalize(birth);
        observe(miner,10415,2.0,@"unreadable fork");
        double prior = miner.codexTokenRate;
        sql(writer,"UPDATE threads SET tokens_used=450 WHERE id='fork'");
        [fm createFileAtPath:fork contents:nil attributes:nil];
        append(fork,@{@"type":@"session_meta",@"payload":@{@"id":@"fork",@"forked_from_id":@"parent"}});
        for (NSArray *receipt in @[@[@"first",@4,@400], @[@"later",@50,@450]]) {
            append(fork,@{@"type":@"token_usage_record",@"payload":@{@"thread_id":@"fork",@"response_id":receipt[0],
                @"usage":@{@"total_tokens":receipt[1]},@"thread_token_usage":@{@"total_tokens":receipt[2]}}});
        }
        observe(miner,10465,prior+5.4,@"fork after second receipt");
        end = [NSDate dateWithTimeIntervalSinceNow:3];
        while (miner.codexTokenRate < prior+5.4-1e-5 && end.timeIntervalSinceNow>0) { [NSThread sleepForTimeInterval:.1]; [miner getLatestTokenInfo]; }
        require(fabs(miner.codexTokenRate-prior-5.4)<1e-5,@"Expected exactly 54 owned fork tokens across both snapshots");
        sqlite3_close(writer);
        checkHermesReplacement(miner, NSHomeDirectory());
        printf("Codex source: promotion, retirement, journal fallback, same-name replacement, lock recovery and delayed first receipt passed. Hermes same-path replacement also passed.\n");
    }
    return 0;
}
