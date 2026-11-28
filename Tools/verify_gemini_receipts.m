// Run via verify_ai_token_meter.sh, which supplies a fresh, isolated Foundation home.
#import "XRGAITokenMiner.h"
#import "XRGAITokensObserver.h"
#import <sqlite3.h>
#import <math.h>

@interface XRGAITokenMiner (ReceiptVerification)
- (UInt64)parseGeminiSessionFile:(NSString *)path inputTokens:(UInt64 *)input
                    outputTokens:(UInt64 *)output cost:(double *)cost;
@end

static NSData *JSON(id object) {
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:&error];
    if (!data) [NSException raise:@"TestJSON" format:@"%@", error];
    return data;
}

static void writeRows(NSString *path, NSArray *rows) {
    NSMutableData *lines = [NSMutableData data];
    for (NSDictionary *row in rows) {
        if (lines.length) [lines appendBytes:"\n" length:1];
        [lines appendData:JSON(row)];
    }
    if (![lines writeToFile:path atomically:YES]) [NSException raise:@"TestFile" format:@"Cannot write %@", path];
}

static NSDictionary *receipt(NSString *ID, NSUInteger output) {
    return @{@"id": ID, @"model": @"gemini-2.0-flash",
             @"tokens": @{@"input": @11, @"output": @(output), @"total": @(11 + output)}};
}

static BOOL observerMatches(NSUInteger expected) {
    XRGAITokensObserver *observer = XRGAITokensObserver.shared;
    dispatch_queue_t queue = [observer valueForKey:@"serialQueue"];
    dispatch_sync(queue, ^{});
    if (observer.sessionTotalTokens == expected && observer.dailyTotalTokens == expected) return YES;
    fprintf(stderr, "Expected session and daily budgets %lu, read %lu and %lu\n",
            (unsigned long)expected, (unsigned long)observer.sessionTotalTokens,
            (unsigned long)observer.dailyTotalTokens);
    return NO;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2 || ![NSHomeDirectory().stringByResolvingSymlinksInPath
                           isEqualToString:[@(argv[1]) stringByResolvingSymlinksInPath]]) {
            fprintf(stderr, "Gemini test requires an isolated Foundation home.\n");
            return 2;
        }
        [[NSUserDefaults standardUserDefaults] setVolatileDomain:@{@"aiTokensTrackingEnabled": @YES}
                                                        forName:NSArgumentDomain];
        // The standalone test executable has its own CFPreferences domain;
        // macOS can retain its daily counters between otherwise isolated runs.
        [XRGAITokensObserver.shared resetDaily];
        if (!observerMatches(0)) return 2;
        NSString *root = [NSHomeDirectory() stringByAppendingPathComponent:@".gemini/tmp"];
        if ([NSFileManager.defaultManager fileExistsAtPath:root]) return 2;
        for (NSString *dir in @[@"old/chats", @"new/chats", @"another/chats"]) {
            if (![NSFileManager.defaultManager createDirectoryAtPath:[root stringByAppendingPathComponent:dir]
                                          withIntermediateDirectories:YES attributes:nil error:nil]) return 2;
        }
        NSString *archive = [root stringByAppendingPathComponent:@"old/chats/session-original.json"];
        NSDictionary *original = receipt(@"message", 2);
        if (![JSON(@{@"sessionId": @"same-session", @"messages": @[original, original]})
                                         writeToFile:archive atomically:YES]) return 2;
        NSString *live = [root stringByAppendingPathComponent:@"new/chats/session-live.jsonl"];
        NSDictionary *header = @{@"kind": @"session", @"sessionId": @"same-session"};
        writeRows(live, @[header, original, original]);
        NSString *other = [root stringByAppendingPathComponent:@"another/chats/session-other.jsonl"];
        writeRows(other, @[@{@"sessionId": @"separate-session"}, original]);

        XRGAITokenMiner *miner = [XRGAITokenMiner new];
        [miner setDataSize:60];
        // Wait for the production background reader to establish its baseline.
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8];
        while (![miner fetchFromGeminiCLI] && [deadline timeIntervalSinceNow] > 0)
            [NSThread sleepForTimeInterval:0.05];
        [miner getLatestTokenInfo];
        if (miner.totalGeminiTokens != 26 || miner.geminiTokenRate != 0) return 1;

        // Exercise the production refresh on its owning serial queue without a 30 s wait.
        dispatch_queue_t queue = [miner valueForKey:@"jsonlParsingQueue"];
        void (^refresh)(void) = ^{
            dispatch_sync(queue, ^{ [miner updateGeminiCacheInBackground]; });
            [miner getLatestTokenInfo];
        };
        writeRows(live, @[header, original, receipt(@"message", 5), receipt(@"message", 5)]);
        refresh();
        if (miner.totalGeminiTokens != 29 || fabs(miner.geminiTokenRate - 0.3) > 1e-6) return 1;
        if (fabs(miner.geminiCostUSD - (22 * 0.10 + 7 * 0.40) / 1e6) > 1e-10) return 1;

        NSDictionary *unidentified = @{@"tokens": @{@"input": @1, @"output": @1}};
        writeRows(live, @[header, receipt(@"message", 5), original, unidentified, unidentified]);
        refresh();
        if (miner.totalGeminiTokens != 33 || fabs(miner.geminiTokenRate - 0.7) > 1e-6) return 1;
        if (!observerMatches(7)) return 1;
        // Account a response after two minutes without showing a new rate spike.
        [miner setValue:@(NSProcessInfo.processInfo.systemUptime - 120) forKey:@"lastSampleMoment"];
        writeRows(live, @[header, receipt(@"message", 10), original, unidentified, unidentified]);
        double beforeCost = miner.geminiCostUSD;
        dispatch_sync(queue, ^{ [miner updateGeminiCacheInBackground]; });
        if (miner.geminiCostUSD != beforeCost) {
            fprintf(stderr, "Unpublished Gemini cost escaped the cached snapshot\n");
            return 1;
        }
        [miner getLatestTokenInfo];
        [miner getLatestTokenInfo];
        if (!observerMatches(12) || miner.geminiTokenRate != 0) return 1;

        NSDictionary *bare = @{@"id": @"priced", @"tokens": @{@"input": @100, @"output": @20}};
        NSMutableDictionary *named = [bare mutableCopy];
        named[@"model"] = @"gemini-1.5-pro";
        NSString *pricing = [NSHomeDirectory() stringByAppendingPathComponent:@"model.jsonl"];
        for (NSArray *copies in @[@[bare, named], @[named, bare]]) {
            writeRows(pricing, copies);
            double cost = 0;
            if ([miner parseGeminiSessionFile:pricing inputTokens:NULL outputTokens:NULL cost:&cost] != 120 ||
                fabs(cost - (100 * 1.25 + 20 * 5.0) / 1e6) > 1e-10) return 1;
        }

        // An absent root gives a zero baseline. A first completion should be visible,
        // even when another source publishes an expensive historical total that tick.
        NSString *newRoot = [NSHomeDirectory() stringByAppendingPathComponent:@"fresh-gemini"];
        XRGAITokenMiner *first = [[XRGAITokenMiner alloc] initWithMonitoringEnabled:NO];
        [first setValue:newRoot forKey:@"geminiTmpPath"];
        [first setValue:[NSDate date] forKey:@"lastGeminiScanTime"];
        [first updateGeminiCacheInBackground];
        [first getLatestTokenInfo];
        if (first.geminiCostUSD != 0 || !observerMatches(12)) return 1;
        NSString *chats = [newRoot stringByAppendingPathComponent:@"project/chats"];
        if (![NSFileManager.defaultManager createDirectoryAtPath:chats withIntermediateDirectories:YES
                                                      attributes:nil error:nil]) return 2;
        NSString *hermes = [NSHomeDirectory() stringByAppendingPathComponent:@"hermes-test.db"];
        [first setValue:hermes forKey:@"hermesDbPath"];
        sqlite3 *db = NULL;
        if (sqlite3_open(hermes.fileSystemRepresentation, &db) != SQLITE_OK) return 2;
        int rc = sqlite3_exec(db, "CREATE TABLE sessions(model TEXT,input_tokens INT,output_tokens INT,"
                              "actual_cost_usd REAL,estimated_cost_usd REAL);"
                              "INSERT INTO sessions VALUES('other',9000,1000,800,NULL);", NULL,NULL,NULL);
        sqlite3_close(db);
        if (rc != SQLITE_OK) return 2;
        writeRows([chats stringByAppendingPathComponent:@"session-first.jsonl"], @[header, named]);
        [first updateGeminiCacheInBackground];
        [first setValue:@(NSProcessInfo.processInfo.systemUptime - 2) forKey:@"lastSampleMoment"];
        [first getLatestTokenInfo];
        double expectedHourly = (100 * 1.25 + 20 * 5.0) / 1e6 * 3600 / 2;
        if (fabs(first.costPerHour - expectedHourly) > expectedHourly * 0.05 ||
            fabs(first.geminiTokenRate - 12) > 1e-6 || !observerMatches(132)) {
            fprintf(stderr, "First completion rate %.3f, hourly cost %.6f, expected %.6f\n",
                    first.geminiTokenRate, first.costPerHour, expectedHourly);
            return 1;
        }
        NSString *newClaude = [NSHomeDirectory() stringByAppendingPathComponent:@".claude/projects"];
        if (![NSFileManager.defaultManager createDirectoryAtPath:newClaude withIntermediateDirectories:YES
                                                      attributes:nil error:nil]) return 2;
        [first getLatestTokenInfo];
        if (first.activeStrategy != XRGAIDataStrategyJSONL) return 1;
        printf("Gemini: receipt identity, coherent pricing, first usage, paused budgets and per-provider burn passed.\n");
    }
    return 0;
}
