// Run via verify_ai_token_meter.sh, which supplies a fresh, isolated Foundation home.
#import "XRGAITokenMiner.h"
#import <math.h>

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

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2 || ![NSHomeDirectory().stringByResolvingSymlinksInPath
                           isEqualToString:[@(argv[1]) stringByResolvingSymlinksInPath]]) {
            fprintf(stderr, "Gemini test requires an isolated Foundation home.\n");
            return 2;
        }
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
        printf("Gemini receipts: two formats, cross-project copies, revision, separate sessions, ID-less rows, cost and rate passed.\n");
    }
    return 0;
}
