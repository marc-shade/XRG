/*
 * XRG (X Resource Graph):  A system resource grapher for Mac OS X.
 * Copyright (C) 2002-2022 Gaucho Software, LLC.
 * You can view the complete license in the LICENSE file in the root
 * of the source tree.
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * as published by the Free Software Foundation; either version 2
 * of the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 59 Temple Place - Suite 330, Boston, MA  02111-1307, USA.
 *
 */

//
//  XRGAITokenMiner.m
//  Universal AI Token monitoring implementation
//

#import "XRGAITokenMiner.h"
#import "XRGAITokensObserver.h"
#import "definitions.h"
#import <sqlite3.h>
#import <CoreServices/CoreServices.h>
#import <sys/stat.h>

// ============================================================================
// MODEL PRICING DATABASE (per 1M tokens, USD)
// Updated: January 2026 - Dynamic per-model pricing
// Prices from official provider pricing pages
// ============================================================================

// Helper function to get model pricing
typedef struct {
    double inputPrice;   // $/MTok input
    double outputPrice;  // $/MTok output
} XRGModelPricing;

// Get pricing for a Claude model by name
static XRGModelPricing getClaudeModelPricing(NSString *modelName) {
    XRGModelPricing pricing = {3.0, 15.0}; // Default to Sonnet 4 pricing

    if (!modelName) return pricing;

    // Normalize model name to lowercase for matching
    NSString *model = [modelName lowercaseString];

    // Claude Opus 4.5 (claude-opus-4-5-*, claude-4.5-opus)
    if ([model containsString:@"opus-4-5"] || [model containsString:@"4-5-opus"] ||
        [model containsString:@"opus-4.5"] || [model containsString:@"4.5-opus"]) {
        pricing.inputPrice = 15.0;  pricing.outputPrice = 75.0;
    }
    // Claude Opus 4 (claude-opus-4-*, claude-4-opus)
    else if ([model containsString:@"opus-4"] || [model containsString:@"-4-opus"]) {
        pricing.inputPrice = 15.0;  pricing.outputPrice = 75.0;
    }
    // Claude Opus 3 (claude-3-opus)
    else if ([model containsString:@"3-opus"] || [model containsString:@"opus-3"]) {
        pricing.inputPrice = 15.0;  pricing.outputPrice = 75.0;
    }
    // Claude Sonnet 4 (claude-sonnet-4-*, claude-4-sonnet) - Current default
    else if ([model containsString:@"sonnet-4"] || [model containsString:@"-4-sonnet"]) {
        pricing.inputPrice = 3.0;   pricing.outputPrice = 15.0;
    }
    // Claude Sonnet 3.5 v2 (claude-3-5-sonnet-20241022)
    else if ([model containsString:@"3-5-sonnet"] || [model containsString:@"sonnet-3-5"] ||
             [model containsString:@"3.5-sonnet"] || [model containsString:@"sonnet-3.5"]) {
        pricing.inputPrice = 3.0;   pricing.outputPrice = 15.0;
    }
    // Claude Haiku 4.5 (claude-haiku-4-5-*)
    else if ([model containsString:@"haiku-4-5"] || [model containsString:@"4-5-haiku"] ||
             [model containsString:@"haiku-4.5"] || [model containsString:@"4.5-haiku"]) {
        pricing.inputPrice = 1.00;  pricing.outputPrice = 5.0;  // Haiku 4.5 pricing
    }
    // Claude Haiku 3.5 (claude-3-5-haiku)
    else if ([model containsString:@"3-5-haiku"] || [model containsString:@"haiku-3-5"] ||
             [model containsString:@"3.5-haiku"] || [model containsString:@"haiku-3.5"]) {
        pricing.inputPrice = 0.80;  pricing.outputPrice = 4.0;
    }
    // Claude Haiku 3 (claude-3-haiku)
    else if ([model containsString:@"3-haiku"] || [model containsString:@"haiku-3"]) {
        pricing.inputPrice = 0.25;  pricing.outputPrice = 1.25;
    }
    // Generic fallback by tier
    else if ([model containsString:@"opus"]) {
        pricing.inputPrice = 15.0;  pricing.outputPrice = 75.0;
    }
    else if ([model containsString:@"haiku"]) {
        pricing.inputPrice = 0.80;  pricing.outputPrice = 4.0;
    }
    // Default: Sonnet pricing (most common for Claude Code)

    return pricing;
}

// Get pricing for an OpenAI/Codex model by name.
// Not yet wired: the Codex path uses kCodexDefaultInputPrice/OutputPrice today
// (see the "model name parsing TODO" at the Codex/Gemini cost site). Kept and
// marked unused rather than deleted, so per-model Codex pricing is a lookup
// swap away when session records start carrying the model name.
__attribute__((unused))
static XRGModelPricing getCodexModelPricing(NSString *modelName) {
    XRGModelPricing pricing = {2.50, 10.0}; // Default to GPT-4o pricing

    if (!modelName) return pricing;

    NSString *model = [modelName lowercaseString];

    // o1 (reasoning model - premium)
    if ([model containsString:@"o1-preview"] || [model isEqualToString:@"o1"]) {
        pricing.inputPrice = 15.0;  pricing.outputPrice = 60.0;
    }
    // o1-mini (smaller reasoning)
    else if ([model containsString:@"o1-mini"]) {
        pricing.inputPrice = 3.0;   pricing.outputPrice = 12.0;
    }
    // o3-mini (newest reasoning)
    else if ([model containsString:@"o3-mini"]) {
        pricing.inputPrice = 1.10;  pricing.outputPrice = 4.40;
    }
    // GPT-4o (standard)
    else if ([model containsString:@"gpt-4o"] && ![model containsString:@"mini"]) {
        pricing.inputPrice = 2.50;  pricing.outputPrice = 10.0;
    }
    // GPT-4o-mini
    else if ([model containsString:@"gpt-4o-mini"]) {
        pricing.inputPrice = 0.15;  pricing.outputPrice = 0.60;
    }
    // GPT-4 Turbo
    else if ([model containsString:@"gpt-4-turbo"] || [model containsString:@"gpt-4-1106"]) {
        pricing.inputPrice = 10.0;  pricing.outputPrice = 30.0;
    }
    // GPT-4 (standard)
    else if ([model containsString:@"gpt-4"] && ![model containsString:@"turbo"]) {
        pricing.inputPrice = 30.0;  pricing.outputPrice = 60.0;
    }
    // GPT-3.5 Turbo
    else if ([model containsString:@"gpt-3.5"]) {
        pricing.inputPrice = 0.50;  pricing.outputPrice = 1.50;
    }
    // Codex specific models
    else if ([model containsString:@"codex"]) {
        pricing.inputPrice = 2.50;  pricing.outputPrice = 10.0;
    }

    return pricing;
}

// Get pricing for a Gemini model by name
static XRGModelPricing getGeminiModelPricing(NSString *modelName) {
    XRGModelPricing pricing = {0.10, 0.40}; // Default to Gemini 2.0 Flash pricing

    if (!modelName) return pricing;

    NSString *model = [modelName lowercaseString];

    // Gemini 2.0 Flash (current CLI default)
    if ([model containsString:@"2.0-flash"] || [model containsString:@"gemini-2.0"]) {
        pricing.inputPrice = 0.10;  pricing.outputPrice = 0.40;
    }
    // Gemini 1.5 Pro
    else if ([model containsString:@"1.5-pro"] || [model containsString:@"gemini-pro"]) {
        pricing.inputPrice = 1.25;  pricing.outputPrice = 5.0;
    }
    // Gemini 1.5 Flash
    else if ([model containsString:@"1.5-flash"]) {
        pricing.inputPrice = 0.075; pricing.outputPrice = 0.30;
    }
    // Gemini 1.0 Pro
    else if ([model containsString:@"1.0-pro"]) {
        pricing.inputPrice = 0.50;  pricing.outputPrice = 1.50;
    }
    // Gemini Ultra
    else if ([model containsString:@"ultra"]) {
        pricing.inputPrice = 10.0;  pricing.outputPrice = 30.0;
    }

    return pricing;
}

// Fallback constants (used when model name unknown or for estimation)
static const double kClaudeDefaultInputPrice = 3.0;   // Sonnet 4 (most common)
static const double kClaudeDefaultOutputPrice = 15.0;
static const double kCodexDefaultInputPrice = 2.50;   // GPT-4o (default)
static const double kCodexDefaultOutputPrice = 10.0;
static const double kGeminiDefaultInputPrice = 0.10;  // 2.0 Flash (default)
static const double kGeminiDefaultOutputPrice = 0.40;

// Cursor positions always end at a newline. A writer may append half a JSON object.
@interface XRGUsageCursor : NSObject
@property (nonatomic) ino_t inode;
@property (nonatomic) dev_t device;
@property (nonatomic) off_t offset;
@property (nonatomic) UInt64 cumulative;
@end
@implementation XRGUsageCursor
@end

static NSDictionary *XRGDictionary(id value) {
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static UInt64 XRGCount(id value) {
    return [value isKindOfClass:NSNumber.class] && [value longLongValue] > 0 ? [value unsignedLongLongValue] : 0;
}

// Each index is accessed only by its serial I/O queue. Remember Claude response
// IDs across files because forks and tool blocks can repeat the same response.
@interface XRGUsageIndex : NSObject {
    NSMutableDictionary<NSString *, XRGUsageCursor *> *cursors;
    NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *responses;
    NSISO8601DateFormatter *fractionalDate, *wholeDate;
}
@property (nonatomic, readonly) UInt64 input, output, total, live;
@property (nonatomic) BOOL tracking;
@property (nonatomic, readonly) double cost;
- (void)readPath:(NSString *)path claude:(BOOL)claude;
@end

@implementation XRGUsageIndex
- (instancetype)init {
    if ((self = [super init])) {
        cursors = [NSMutableDictionary dictionary];
        responses = [NSMutableDictionary dictionary];
        wholeDate = [NSISO8601DateFormatter new];
        fractionalDate = [NSISO8601DateFormatter new];
        fractionalDate.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    }
    return self;
}

- (BOOL)isLiveRecord:(NSDictionary *)row {
    if (!_tracking || ![row[@"timestamp"] isKindOfClass:NSString.class]) return NO;
    NSDate *date = [fractionalDate dateFromString:row[@"timestamp"]] ?: [wholeDate dateFromString:row[@"timestamp"]];
    if (!date) return NO;
    NSTimeInterval age = -date.timeIntervalSinceNow;
    return age >= -1.0 && age < 10.0;
}

- (void)addClaudeRecord:(NSDictionary *)row path:(NSString *)path at:(off_t)position continuing:(BOOL)continuing {
    if (![row[@"type"] isEqual:@"assistant"]) return;
    NSDictionary *message = XRGDictionary(row[@"message"]);
    NSDictionary *usage = XRGDictionary(message[@"usage"]);
    if (!usage) return;
    NSString *key = [message[@"id"] isKindOfClass:NSString.class] ? message[@"id"] : nil;
    if (key.length && [row[@"requestId"] isKindOfClass:NSString.class])
        key = [NSString stringWithFormat:@"%@/%@", row[@"requestId"], key];
    if (!key.length && [row[@"uuid"] isKindOfClass:NSString.class]) key = row[@"uuid"];
    if (!key.length) key = [NSString stringWithFormat:@"%@:%lld", path, position];
    UInt64 input = XRGCount(usage[@"input_tokens"]) + XRGCount(usage[@"cache_read_input_tokens"]) +
                   XRGCount(usage[@"cache_creation_input_tokens"]);
    UInt64 output = XRGCount(usage[@"output_tokens"]);
    NSArray *old = responses[key];
    UInt64 previousInput = [old.firstObject unsignedLongLongValue];
    UInt64 previousOutput = [old.lastObject unsignedLongLongValue];
    // A later block may contain a more complete cumulative usage report.
    UInt64 addedInput = MAX(previousInput, input) - previousInput;
    UInt64 addedOutput = MAX(previousOutput, output) - previousOutput;
    if (!addedInput && !addedOutput) return;
    responses[key] = @[@(previousInput + addedInput), @(previousOutput + addedOutput)];
    _input += addedInput;
    _output += addedOutput;
    _total += addedInput + addedOutput;
    if (_tracking && (continuing || [self isLiveRecord:row])) _live += addedInput + addedOutput;
    XRGModelPricing pricing = getClaudeModelPricing([message[@"model"] isKindOfClass:NSString.class] ? message[@"model"] : nil);
    _cost += (addedInput * pricing.inputPrice + addedOutput * pricing.outputPrice) / 1e6;
}

- (void)readPath:(NSString *)path claude:(BOOL)claude {
    struct stat st;
    const char *filePath = path.fileSystemRepresentation;
    if (lstat(filePath, &st) != 0 || !S_ISREG(st.st_mode)) return;
    XRGUsageCursor *cursor = cursors[path];
    if (cursor && cursor.inode == st.st_ino && cursor.device == st.st_dev && cursor.offset == st.st_size) return;
    FILE *file = fopen(filePath, "r");
    if (!file) return;
    if (fstat(fileno(file), &st) != 0 || !S_ISREG(st.st_mode)) { fclose(file); return; }
    BOOL continuing = cursor && cursor.inode == st.st_ino && cursor.device == st.st_dev && st.st_size >= cursor.offset;
    if (!continuing) {
        if (!claude && cursor) _total -= cursor.cumulative;
        cursor = [XRGUsageCursor new];
        cursor.device = st.st_dev;
        cursor.inode = st.st_ino;
        cursors[path] = cursor;
    }
    if (fseeko(file, cursor.offset, SEEK_SET) == 0) {
        char *line = NULL;
        size_t cap = 0;
        ssize_t n;
        while ((n = getline(&line, &cap, file)) > 0) {
            if (line[n - 1] != '\n') break;
            off_t start = cursor.offset;
            cursor.offset += n;
            if (claude ? !memmem(line, n, "\"usage\"", 7)
                       : !memmem(line, n, "\"total_token_usage\"", 19) && !memmem(line, n, "\"thread_token_usage\"", 20)) continue;
            @autoreleasepool {
                NSData *data = [NSData dataWithBytesNoCopy:line length:n freeWhenDone:NO];
                NSDictionary *row = XRGDictionary([NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]);
                if (claude) {
                    [self addClaudeRecord:row path:path at:start continuing:continuing];
                } else {
                    NSDictionary *payload = XRGDictionary(row[@"payload"]);
                    NSDictionary *usage = nil;
                    if ([row[@"type"] isEqual:@"token_usage_record"])
                        usage = XRGDictionary(payload[@"thread_token_usage"]);
                    else if ([row[@"type"] isEqual:@"event_msg"] && [payload[@"type"] isEqual:@"token_count"])
                        usage = XRGDictionary(XRGDictionary(payload[@"info"])[@"total_token_usage"]);
                    if (!usage) continue;
                    UInt64 count = XRGCount(usage[@"total_tokens"]);
                    if (!count) count = XRGCount(usage[@"input_tokens"]) + XRGCount(usage[@"output_tokens"]);
                    if (count > cursor.cumulative) {
                        UInt64 added = count - cursor.cumulative;
                        _total += added;
                        if (_tracking && (continuing || [self isLiveRecord:row])) {
                            NSDictionary *turn = XRGDictionary(payload[@"usage"]) ?: XRGDictionary(XRGDictionary(payload[@"info"])[@"last_token_usage"]);
                            _live += cursor.cumulative ? added : MIN(added, XRGCount(turn[@"total_tokens"]));
                        }
                        cursor.cumulative = count;
                    }
                }
            }
        }
        free(line);
    }
    fclose(file);
}
@end

// SQLite can see a short-lived thread for the first time after its first request.
// An ordinary new thread starts at zero. Forks can copy older usage rows, so
// count only response receipts attributed to the new thread itself.
static NSNumber *XRGFirstCodexUsage(NSString *path, NSString *thread, UInt64 limit, BOOL *readOK) {
    FILE *f = fopen(path.fileSystemRepresentation, "r");
    if (!f) return nil;
    char *line = NULL;
    size_t cap = 0;
    ssize_t n;
    UInt64 owned = 0;
    NSMutableSet *seen = [NSMutableSet set];
    while ((n = getline(&line, &cap, f)) > 0 && owned < limit) {
        if (line[n-1] != '\n') break;
        if (!memmem(line, n, "\"session_meta\"", 14) && !memmem(line, n, "\"token_usage_record\"", 20)) continue;
        @autoreleasepool {
            NSDictionary *r = XRGDictionary([NSJSONSerialization JSONObjectWithData:
                [NSData dataWithBytesNoCopy:line length:n freeWhenDone:NO] options:0 error:NULL]);
            NSDictionary *p = XRGDictionary(r[@"payload"]);
            if ([r[@"type"] isEqual:@"session_meta"] && [p[@"id"] isEqual:thread] &&
                ![p[@"forked_from_id"] isKindOfClass:NSString.class] &&
                ![p[@"parent_thread_id"] isKindOfClass:NSString.class]) {
                owned = limit; break;
            }
            if (![r[@"type"] isEqual:@"token_usage_record"] || ![p[@"thread_id"] isEqual:thread]) continue;
            // A delayed file can already include the next SQL-accounted turn.
            if (XRGCount(XRGDictionary(p[@"thread_token_usage"])[@"total_tokens"]) > limit) continue;
            NSString *response = p[@"response_id"];
            if (![response isKindOfClass:NSString.class] || [seen containsObject:response]) continue;
            [seen addObject:response];
            owned += XRGCount(XRGDictionary(p[@"usage"])[@"total_tokens"]);
        }
    }
    *readOK = !ferror(f);
    free(line);
    fclose(f);
    return *readOK && owned ? @(MIN(owned, limit)) : nil;
}

// FSEvents and directory enumeration can spell the same rollout differently
// (for example /var and /private/var). Resolve its parent when a writer has
// announced a path but has not created the rollout file yet.
static NSString *XRGCanonicalCodexPath(NSString *path) {
    if (!path.isAbsolutePath) return nil;
    NSString *normalized = path.stringByStandardizingPath;
    NSString *ancestor = normalized;
    char resolved[PATH_MAX];
    while (!realpath(ancestor.fileSystemRepresentation, resolved)) {
        if ([ancestor isEqual:@"/"]) return normalized;
        ancestor = ancestor.stringByDeletingLastPathComponent;
    }
    NSString *physical = [NSFileManager.defaultManager stringWithFileSystemRepresentation:resolved length:strlen(resolved)];
    return [physical stringByAppendingPathComponent:[normalized substringFromIndex:ancestor.length]];
}

static NSArray<NSNumber *> *XRGDatabaseIdentity(NSString *path) {
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode)) return nil;
    return @[@(st.st_dev), @(st.st_ino)];
}

typedef void (^XRGJournalEvents)(NSArray<NSString *> *, BOOL);
static void XRGJournalChanged(ConstFSEventStreamRef stream, void *context, size_t count,
                              void *paths, const FSEventStreamEventFlags flags[], const FSEventStreamEventId ids[]) {
    BOOL rescan = NO;
    for (size_t i = 0; i < count; ++i)
        if (flags[i] & (kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)) rescan = YES;
    ((__bridge XRGJournalEvents)context)((__bridge NSArray *)paths, rescan);
}


@interface XRGAITokenMiner ()
- (NSData *)xrg_syncDataForRequest:(NSURLRequest *)request returningResponse:(NSHTTPURLResponse * _Nullable __autoreleasing *)response error:(NSError * _Nullable __autoreleasing *)error;
@end

@implementation XRGAITokenMiner {
    XRGUsageIndex *claudeIndex, *codexIndex;
    NSString *codexStatePath, *herdrUsagePath;
    ino_t herdrUsageInode;
    NSDictionary<NSString *, NSNumber *> *codexThreadCounts;
    UInt64 codexLiveCount, codexBirthCount, cachedLiveClaude, cachedLiveLegacyCodex, liveClaude, liveLegacyCodex;
    NSTimeInterval lastCodexSnapshot, lastCodexDiscovery, codexDirectoryModified, lastCodexBirthCheck;
    NSArray<NSNumber *> *codexIdentity;
    NSMutableDictionary *codexPendingBirths, *codexBirthFileStamps;
    NSUInteger codexGeneration, journalCodexGeneration, publishedCodexGeneration;
    BOOL codexBirthScanPending, indexCodexJournals;
    dispatch_queue_t journalQueue;
    FSEventStreamRef journalStream;
    BOOL journalScanPending, claudeJournalReady, codexJournalReady, geminiJournalReady;
    NSTimeInterval lastJournalScan, lastSampleMoment;
    NSUInteger rateBaselines;
    NSMutableArray<NSArray<NSNumber *> *> *rateSamples;
}

@synthesize totalClaudeTokens = _totalClaudeTokens;
@synthesize totalCodexTokens = _totalCodexTokens;
@synthesize totalGeminiTokens = _totalGeminiTokens;
@synthesize totalOllamaTokens = _totalOllamaTokens;
@synthesize totalHermesTokens = _totalHermesTokens;
@synthesize totalCostUSD = _totalCostUSD;
@synthesize activeStrategy;
@synthesize ollamaAvailable = _ollamaAvailable;
@synthesize ollamaRunningModels = _ollamaRunningModels;

- (instancetype)init {
    return [self initWithMonitoringEnabled:YES];
}

- (instancetype)initWithMonitoringEnabled:(BOOL)enabled {
    self = [super init];
    if (self) {
        // Initialize data sets
        claudeCodeTokens = [[XRGDataSet alloc] init];
        codexTokens = [[XRGDataSet alloc] init];
        geminiTokens = [[XRGDataSet alloc] init];
        ollamaTokens = [[XRGDataSet alloc] init];
        hermesTokens = [[XRGDataSet alloc] init];
        costPerSecond = [[XRGDataSet alloc] init];

        // Initialize counters
        _totalClaudeTokens = 0;
        _totalCodexTokens = 0;
        _totalGeminiTokens = 0;
        _totalOllamaTokens = 0;
        _totalHermesTokens = 0;
        _totalCostUSD = 0.0;
        lastClaudeCount = 0;
        lastCodexCount = 0;
        lastGeminiCount = 0;
        lastGeminiInputCount = 0;
        lastGeminiOutputCount = 0;
        lastOllamaCount = 0;
        lastHermesCount = 0;

        // Initialize input/output token counters for cost calculation
        claudeInputTokens = 0;
        claudeOutputTokens = 0;
        codexInputTokens = 0;
        codexOutputTokens = 0;
        geminiInputTokens = 0;
        geminiOutputTokens = 0;
        ollamaInputTokens = 0;
        ollamaOutputTokens = 0;
        hermesInputTokens = 0;
        hermesOutputTokens = 0;
        hermesCostUSD = 0.0;

        // Initialize current rates
        currentClaudeRate = 0;
        currentCodexRate = 0;
        currentGeminiRate = 0;
        currentOllamaRate = 0;
        currentHermesRate = 0;
        currentCostRate = 0.0;

        // Initialize Ollama API tracking
        ollamaApiEndpoint = @"http://localhost:11434";
        _ollamaAvailable = NO;
        ollamaAvailableModels = @[];
        _ollamaRunningModels = @[];
        lastOllamaScanTime = nil;

        // Initialize paths
        NSString *homeDir = NSHomeDirectory();
        jsonlProjectsPath = [homeDir stringByAppendingPathComponent:@".claude/projects"];
        codexSessionsPath = XRGCanonicalCodexPath([homeDir stringByAppendingPathComponent:@".codex/sessions"]);
        geminiTmpPath = [homeDir stringByAppendingPathComponent:@".gemini/tmp"];
        dbPath = [homeDir stringByAppendingPathComponent:@".claude/monitoring/claude_usage.db"];
        otelEndpoint = @"http://localhost:8889/metrics";
        hermesDbPath = [homeDir stringByAppendingPathComponent:@".hermes/state.db"];

        // Initialize caches for performance
        claudeIndex = [XRGUsageIndex new];
        codexIndex = [XRGUsageIndex new];
        rateSamples = [NSMutableArray array];
        journalQueue = dispatch_queue_create("com.xrg.token-transcripts", DISPATCH_QUEUE_SERIAL);
        codexPendingBirths = [NSMutableDictionary dictionary];
        codexBirthFileStamps = [NSMutableDictionary dictionary];
        if (enabled) codexStatePath = [self findCodexState];
        codexIdentity = codexStatePath ? XRGDatabaseIdentity(codexStatePath) : nil;
        indexCodexJournals = !codexStatePath;
        herdrUsagePath = [[NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject]
            stringByAppendingPathComponent:@"herdr-control/local-model-usage.sqlite3"];
        geminiFileCache = [[NSMutableDictionary alloc] init];
        cachedJSONLTokens = 0;
        cachedCodexTokens = 0;
        cachedGeminiTokens = 0;

        // Initialize cached input/output tokens
        cachedClaudeInputTokens = 0;
        cachedClaudeOutputTokens = 0;
        cachedCodexInputTokens = 0;
        cachedCodexOutputTokens = 0;
        cachedGeminiInputTokens = 0;
        cachedGeminiOutputTokens = 0;

        // Initialize per-model cost tracking
        claudeModelCosts = [[NSMutableDictionary alloc] init];
        cachedClaudeCost = 0.0;
        geminiModelCosts = [[NSMutableDictionary alloc] init];
        cachedGeminiCost = 0.0;

        // Hermes per-model tracking
        hermesModelTokens = [[NSMutableDictionary alloc] init];
        hermesTopModel = nil;

        lastGeminiScanTime = nil;

        // Create background queue for non-blocking file operations
        jsonlParsingQueue = dispatch_queue_create("com.xrg.jsonl.parsing", DISPATCH_QUEUE_SERIAL);
        cacheSemaphore = dispatch_semaphore_create(1);

        if (!enabled) return self;

        // Detect best data collection strategy (for Claude)
        [self detectBestStrategy];

        // DON'T call getLatestTokenInfo during init - it could block!
        // Instead, start with zeros and let the first graphUpdate call handle it

        // Trigger immediate background cache build for all providers.
        // self-> is explicit: this one-shot startup block accesses an ivar and
        // the miner outlives the block, so the retain is intended, not a cycle.
        [self startJournalTracking];
        [self scheduleJournalScan];
        dispatch_async(jsonlParsingQueue, ^{
            [self updateGeminiCacheInBackground];
            [self updateOllamaStatusInBackground];
        });

#ifdef XRG_DEBUG
        NSLog(@"[XRGAITokenMiner] Initialized with strategy: %@", [self strategyName]);
#endif
    }

    return self;
}

- (void)setDataSize:(int)newNumSamples {
    if (newNumSamples < 0) return;

    if (claudeCodeTokens && codexTokens && geminiTokens && ollamaTokens && hermesTokens && costPerSecond) {
        [claudeCodeTokens resize:(size_t)newNumSamples];
        [codexTokens resize:(size_t)newNumSamples];
        [geminiTokens resize:(size_t)newNumSamples];
        [ollamaTokens resize:(size_t)newNumSamples];
        [hermesTokens resize:(size_t)newNumSamples];
        [costPerSecond resize:(size_t)newNumSamples];
    }
    else {
        claudeCodeTokens = [[XRGDataSet alloc] init];
        codexTokens = [[XRGDataSet alloc] init];
        geminiTokens = [[XRGDataSet alloc] init];
        ollamaTokens = [[XRGDataSet alloc] init];
        hermesTokens = [[XRGDataSet alloc] init];
        costPerSecond = [[XRGDataSet alloc] init];

        [claudeCodeTokens resize:(size_t)newNumSamples];
        [codexTokens resize:(size_t)newNumSamples];
        [geminiTokens resize:(size_t)newNumSamples];
        [ollamaTokens resize:(size_t)newNumSamples];
        [hermesTokens resize:(size_t)newNumSamples];
        [costPerSecond resize:(size_t)newNumSamples];
    }

    numSamples = newNumSamples;
}

- (void)reset {
    rateBaselines = 0;
    lastSampleMoment = 0;
    [rateSamples removeAllObjects];
    [claudeCodeTokens reset];
    [codexTokens reset];
    [geminiTokens reset];
    [ollamaTokens reset];
    [hermesTokens reset];
    [costPerSecond reset];

    _totalClaudeTokens = 0;
    _totalCodexTokens = 0;
    _totalGeminiTokens = 0;
    _totalOllamaTokens = 0;
    _totalHermesTokens = 0;
    _totalCostUSD = 0.0;
    lastClaudeCount = 0;
    lastCodexCount = 0;
    lastGeminiCount = 0;
    lastGeminiInputCount = 0;
    lastGeminiOutputCount = 0;
    lastOllamaCount = 0;
    lastHermesCount = 0;
    hasGeminiAccountingBaseline = NO;
    sampledGeminiCost = 0.0;
    memset(lastProviderCosts, 0, sizeof(lastProviderCosts));

    // Reset input/output token counters
    claudeInputTokens = 0;
    claudeOutputTokens = 0;
    codexInputTokens = 0;
    codexOutputTokens = 0;
    geminiInputTokens = 0;
    geminiOutputTokens = 0;
    ollamaInputTokens = 0;
    ollamaOutputTokens = 0;
    hermesInputTokens = 0;
    hermesOutputTokens = 0;
    hermesCostUSD = 0.0;

    currentClaudeRate = 0;
    currentCodexRate = 0;
    currentGeminiRate = 0;
    currentOllamaRate = 0;
    currentHermesRate = 0;
    currentCostRate = 0.0;

    // Reset model costs
    [claudeModelCosts removeAllObjects];
    cachedClaudeCost = 0.0;
    [geminiModelCosts removeAllObjects];
    cachedGeminiCost = 0.0;

    // Reset Hermes per-model tracking
    [hermesModelTokens removeAllObjects];
    hermesTopModel = nil;

    // Reset Ollama state
    _ollamaAvailable = NO;
    _ollamaRunningModels = @[];
}

- (void)detectBestStrategy {
    // Try strategies in priority order until one works
    // NOTE: This method should be fast and non-blocking!

    // Strategy 1: JSONL transcripts (universal - works for EVERYONE with default Claude Code)
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:jsonlProjectsPath]) {
        activeStrategy = XRGAIDataStrategyJSONL;
#ifdef XRG_DEBUG
        NSLog(@"[XRGAITokenMiner] Using JSONL strategy: %@", jsonlProjectsPath);
#endif
        return;
    }

    // Strategy 2: SQLite database (advanced - custom monitoring setup)
    if ([fm fileExistsAtPath:dbPath]) {
        activeStrategy = XRGAIDataStrategySQLite;
#ifdef XRG_DEBUG
        NSLog(@"[XRGAITokenMiner] Using SQLite strategy: %@", dbPath);
#endif
        return;
    }

    // Strategy 3: OpenTelemetry endpoint (advanced - OTel configured)
    // SKIP network check during initialization - too slow!
    // Will be attempted on first getLatestTokenInfo() call if needed
    
    // No file-based strategy available - default to None
    // (OTel will be tried later if needed)
    activeStrategy = XRGAIDataStrategyNone;
#ifdef XRG_DEBUG
    NSLog(@"[XRGAITokenMiner] No file-based strategy found, will try OTel on first update");
#endif
}

- (NSString *)strategyName {
    switch (activeStrategy) {
        case XRGAIDataStrategyJSONL:
            return @"JSONL Transcripts (Universal - Default Claude Code)";
        case XRGAIDataStrategySQLite:
            return @"SQLite Database (Advanced - Custom Monitoring)";
        case XRGAIDataStrategyOTel:
            return @"OpenTelemetry Endpoint (Advanced - OTel Configured)";
        default:
            return @"None (No data available)";
    }
}

- (void)getLatestTokenInfo {
    BOOL success = NO;

    // A CLI may create its transcript directory after XRG starts.
    if (activeStrategy == XRGAIDataStrategyNone) [self detectBestStrategy];

    // === Fetch Claude Code tokens ===
    switch (activeStrategy) {
        case XRGAIDataStrategyJSONL:
            success = [self fetchFromJSONLTranscripts];
            break;
        case XRGAIDataStrategySQLite:
            success = [self fetchFromSQLiteDatabase];
            break;
        case XRGAIDataStrategyOTel: {
            success = [self fetchFromOTelEndpoint];
            break;
        }
        default:
            break;
    }

    // If active strategy failed, try to detect a new strategy
    if (!success && activeStrategy != XRGAIDataStrategyNone) {
#ifdef XRG_DEBUG
        NSLog(@"[XRGAITokenMiner] Active strategy failed, re-detecting...");
#endif
        [self detectBestStrategy];
    }

    // === Fetch Codex CLI tokens ===
    BOOL codexReady = [self fetchFromCodexCLI];

    // === Fetch Gemini CLI tokens ===
    BOOL geminiReady = [self fetchFromGeminiCLI];

    // === Fetch Ollama local inference status ===
    BOOL ollamaReady = [self fetchFromOllamaAPI];

    // === Fetch Hermes agent tokens (SQLite ~/.hermes/state.db) ===
    BOOL hermesReady = [self fetchFromHermesDatabase];

    // Native clients publish bursts after a model response. Graph the measured
    // tokens in the trailing ten seconds rather than model residency or context size.
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    NSTimeInterval elapsed = now - lastSampleMoment;
    NSTimeInterval refresh = [[NSUserDefaults standardUserDefaults] doubleForKey:XRG_graphRefresh];
    NSTimeInterval maximumGap = MAX(10.0, MIN(60.0, refresh) * 1.5 + 1.0);
    BOOL contiguous = lastSampleMoment > 0 && elapsed > 0 && elapsed <= maximumGap;
    NSTimeInterval rateWindow = contiguous ? MAX(10.0, elapsed) : 10.0;
    UInt64 codexCounter = codexStatePath ? codexLiveCount : liveLegacyCodex;
    UInt64 claudeCounter = activeStrategy == XRGAIDataStrategyJSONL ? liveClaude : _totalClaudeTokens;
    UInt64 counters[] = {claudeCounter, codexCounter, _totalGeminiTokens, _totalOllamaTokens, _totalHermesTokens};
    UInt64 previous[] = {lastClaudeCount, lastCodexCount, lastGeminiCount, lastOllamaCount, lastHermesCount};
    BOOL ready[] = {success, codexReady, geminiReady, ollamaReady, hermesReady};
    UInt64 delta[5] = {};
    BOOL received = NO;
    for (NSUInteger i = 0; i < 5; ++i) {
        NSUInteger mask = 1u << i;
        if (contiguous && ready[i] && (rateBaselines & mask) && counters[i] > previous[i]) {
            delta[i] = counters[i] - previous[i];
            received = YES;
        }
        if (ready[i]) rateBaselines |= mask;
        else rateBaselines &= ~mask;
    }
    if (!contiguous) [rateSamples removeAllObjects];
    if (received) [rateSamples addObject:@[@(now), @(delta[0]), @(delta[1]), @(delta[2]), @(delta[3]), @(delta[4])]];
    while (rateSamples.count && now - rateSamples.firstObject.firstObject.doubleValue >= rateWindow)
        [rateSamples removeObjectAtIndex:0];
    UInt64 window[5] = {};
    for (NSArray<NSNumber *> *sample in rateSamples)
        for (NSUInteger i = 0; i < 5; ++i) window[i] += sample[i+1].unsignedLongLongValue;
    double *rates[] = {&currentClaudeRate, &currentCodexRate, &currentGeminiRate, &currentOllamaRate, &currentHermesRate};
    for (NSUInteger i = 0; i < 5; ++i)
        *rates[i] = window[i]/rateWindow;
    lastSampleMoment = now;

    // Budgets count each published input/output increase once, including usage
    // during a gap that the live graph cannot assign to a sampling interval.
    if (geminiReady) {
        UInt64 inputDelta = geminiInputTokens - MIN(geminiInputTokens, lastGeminiInputCount);
        UInt64 outputDelta = geminiOutputTokens - MIN(geminiOutputTokens, lastGeminiOutputCount);
        if (hasGeminiAccountingBaseline && (inputDelta || outputDelta)) {
            [[XRGAITokensObserver shared] recordEventWithPromptTokens:(NSUInteger)inputDelta
                                                     completionTokens:(NSUInteger)outputDelta
                                                                model:@"Gemini" provider:@"Google"];
        }
        hasGeminiAccountingBaseline = YES;
        lastGeminiInputCount = geminiInputTokens;
        lastGeminiOutputCount = geminiOutputTokens;
    }

    lastClaudeCount = claudeCounter;
    lastCodexCount = codexCounter;
    lastGeminiCount = _totalGeminiTokens;
    lastOllamaCount = _totalOllamaTokens;
    lastHermesCount = _totalHermesTokens;

    // Store rates in data sets
    if (claudeCodeTokens) [claudeCodeTokens setNextValue:currentClaudeRate];
    if (codexTokens) [codexTokens setNextValue:currentCodexRate];
    if (geminiTokens) [geminiTokens setNextValue:currentGeminiRate];
    if (ollamaTokens) [ollamaTokens setNextValue:currentOllamaRate];
    if (hermesTokens) [hermesTokens setNextValue:currentHermesRate];

    double costs[] = {self.claudeCostUSD, self.codexCostUSD, self.geminiCostUSD, 0, hermesCostUSD};
    _totalCostUSD = 0;
    currentCostRate = 0;
    for (NSUInteger i = 0; i < 5; i++) {
        _totalCostUSD += costs[i];
        // Only a provider with new measured tokens can contribute to the burn rate.
        // Its first cumulative cost may include years of historical usage.
        if (delta[i]) currentCostRate += MAX(0.0, costs[i] - lastProviderCosts[i]) / elapsed;
        if (ready[i]) lastProviderCosts[i] = costs[i];
    }

    // Store cost rate in data set (scaled by 1000 for visibility in graph)
    if (costPerSecond) [costPerSecond setNextValue:(CGFloat)(currentCostRate * 1000.0)];
}

#pragma mark - Strategy 1: SQLite Database (Universal)

- (BOOL)fetchFromSQLiteDatabase {
    sqlite3 *db = NULL;
    int rc = sqlite3_open([dbPath UTF8String], &db);

    if (rc != SQLITE_OK) {
#ifdef XRG_DEBUG
        NSLog(@"[XRGAITokenMiner] Failed to open database: %s", sqlite3_errmsg(db));
#endif
        sqlite3_close(db);
        return NO;
    }

    // Query for total tokens and cost
    const char *sql = "SELECT SUM(tokens_used) as total_tokens, SUM(estimated_cost) as total_cost FROM sessions WHERE tokens_used > 0";
    sqlite3_stmt *stmt = NULL;

    rc = sqlite3_prepare_v2(db, sql, -1, &stmt, NULL);
    if (rc != SQLITE_OK) {
#ifdef XRG_DEBUG
        NSLog(@"[XRGAITokenMiner] Failed to prepare statement: %s", sqlite3_errmsg(db));
#endif
        sqlite3_close(db);
        return NO;
    }

    if (sqlite3_step(stmt) == SQLITE_ROW) {
        _totalClaudeTokens = (UInt64)sqlite3_column_int64(stmt, 0);
        _totalCostUSD = sqlite3_column_double(stmt, 1);

#ifdef XRG_DEBUG
        NSLog(@"[XRGAITokenMiner] SQLite: tokens=%llu, cost=$%.4f", _totalClaudeTokens, _totalCostUSD);
#endif
    }

    sqlite3_finalize(stmt);
    sqlite3_close(db);

    return YES;
}

#pragma mark - Hermes agent

// SQLITE_OPEN_READONLY sees committed WAL frames. immutable=1 would silently
// read the last checkpoint while a running Hermes appends new usage to its WAL.
- (NSDictionary *)hermesUsageAtPath:(NSString *)path {
    NSArray *identity = XRGDatabaseIdentity(path);
    if (!identity) return nil;
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        return nil;
    }
    const char *sql =
        "SELECT model, SUM(COALESCE(input_tokens,0)), SUM(COALESCE(output_tokens,0)), "
        "SUM(COALESCE(actual_cost_usd,estimated_cost_usd,0)) "
        "FROM sessions WHERE model IS NOT NULL AND model != '' GROUP BY model";
    sqlite3_stmt *stmt = NULL;
    int status = sqlite3_prepare_v2(db, sql, -1, &stmt, NULL);
    NSMutableDictionary *models = [NSMutableDictionary dictionary];
    UInt64 total = 0;
    if (status == SQLITE_OK) {
        while ((status = sqlite3_step(stmt)) == SQLITE_ROW) {
            const unsigned char *name = sqlite3_column_text(stmt, 0);
            NSString *model = name ? [NSString stringWithUTF8String:(const char *)name] : nil;
            if (!model) continue;
            UInt64 input = (UInt64)MAX(0, sqlite3_column_int64(stmt, 1));
            UInt64 output = (UInt64)MAX(0, sqlite3_column_int64(stmt, 2));
            models[model] = @{@"input": @(input), @"output": @(output),
                              @"cost": @(sqlite3_column_double(stmt, 3))};
            total += input + output;
        }
    }
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    if (status != SQLITE_DONE || ![XRGDatabaseIdentity(path) isEqual:identity]) return nil;
    return @{@"models": models, @"total": @(total), @"identity": identity};
}

- (BOOL)fetchFromHermesDatabase {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *profiles = [[hermesDbPath stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"profiles"];
    NSMutableOrderedSet *paths = [NSMutableOrderedSet orderedSetWithObject:hermesDbPath.stringByResolvingSymlinksInPath];
    for (NSString *profile in [fm contentsOfDirectoryAtPath:profiles error:nil]) {
        if ([profile hasPrefix:@"."]) continue;
        NSString *path = [[profiles stringByAppendingPathComponent:profile] stringByAppendingPathComponent:@"state.db"];
        [paths addObject:path.stringByResolvingSymlinksInPath];
    }

    NSMutableDictionary *snapshots = [NSMutableDictionary dictionary];
    UInt64 reportedDelta = 0;
    BOOL readAny = NO;
    for (NSString *path in paths) {
        BOOL directory = NO;
        if (![fm fileExistsAtPath:path isDirectory:&directory] || directory) continue;
        NSDictionary *previous = hermesProfileSnapshots[path];
        NSDictionary *current = [self hermesUsageAtPath:path];
        if (current) {
            readAny = YES;
            UInt64 total = [current[@"total"] unsignedLongLongValue];
            UInt64 before = [previous[@"total"] unsignedLongLongValue];
            // Adding a profile or replacing its counters establishes a baseline.
            if ([previous[@"identity"] isEqual:current[@"identity"]] && total >= before) reportedDelta += total - before;
        }
        // Keep coherent totals if a writer temporarily holds a store lock.
        if (current || previous) snapshots[path] = current ?: previous;
    }
    if (!readAny) return NO;

    UInt64 totalInput = 0, totalOutput = 0, topTokens = 0;
    double totalCost = 0;
    NSString *topModel = nil;
    NSMutableDictionary *models = [NSMutableDictionary dictionary];
    for (NSDictionary *snapshot in snapshots.allValues) {
        NSDictionary *perModel = snapshot[@"models"];
        for (NSString *name in perModel) {
            NSDictionary *row = perModel[name];
            UInt64 input = [row[@"input"] unsignedLongLongValue];
            UInt64 output = [row[@"output"] unsignedLongLongValue];
            totalInput += input;
            totalOutput += output;
            totalCost += [row[@"cost"] doubleValue];
            input += [models[name][@"input"] unsignedLongLongValue];
            output += [models[name][@"output"] unsignedLongLongValue];
            models[name] = @{@"input": @(input), @"output": @(output)};
            if (input + output > topTokens) {
                topTokens = input + output;
                topModel = name;
            }
        }
    }
    hermesProfileSnapshots = snapshots;
    hermesInputTokens = totalInput;
    hermesOutputTokens = totalOutput;
    _totalHermesTokens = totalInput + totalOutput;
    lastHermesCount = _totalHermesTokens - reportedDelta;
    hermesCostUSD = totalCost;
    hermesModelTokens = models;
    hermesTopModel = topModel;
    return YES;
}

#pragma mark - Strategy 2: OpenTelemetry Endpoint (Advanced)

- (BOOL)fetchFromOTelEndpoint {
    NSURL *url = [NSURL URLWithString:otelEndpoint];
    if (!url) return NO;

    NSURLRequest *request = [NSURLRequest requestWithURL:url
                                             cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                         timeoutInterval:2.0];

    NSError *error = nil;
    NSHTTPURLResponse *response = nil;
    NSData *data = [self xrg_syncDataForRequest:request returningResponse:&response error:&error];

    if (error || !data || response.statusCode != 200) {
#ifdef XRG_DEBUG
        if (error) NSLog(@"[XRGAITokenMiner] OTel error: %@", error);
#endif
        return NO;
    }

    NSString *metricsText = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!metricsText) return NO;

    // Parse Prometheus format metrics
    [self parsePrometheusMetrics:metricsText];
    return YES;
}

- (void)parsePrometheusMetrics:(NSString *)metricsText {
    NSArray *lines = [metricsText componentsSeparatedByString:@"\n"];

    UInt64 inputTokens = 0;
    UInt64 outputTokens = 0;
    UInt64 cacheReadTokens = 0;
    UInt64 cacheCreateTokens = 0;
    double costUSD = 0.0;

    for (NSString *line in lines) {
        if ([line hasPrefix:@"#"] || [line length] == 0) continue;

        if ([line containsString:@"token_usage"] || [line containsString:@"tokens"]) {
            if ([line containsString:@"input"]) {
                inputTokens += [self extractValueFromMetricLine:line];
            }
            else if ([line containsString:@"output"]) {
                outputTokens += [self extractValueFromMetricLine:line];
            }
            else if ([line containsString:@"cache_read"]) {
                cacheReadTokens += [self extractValueFromMetricLine:line];
            }
            else if ([line containsString:@"cache_create"]) {
                cacheCreateTokens += [self extractValueFromMetricLine:line];
            }
        }
        else if ([line containsString:@"cost"]) {
            costUSD += [self extractDoubleValueFromMetricLine:line];
        }
    }

    _totalClaudeTokens = inputTokens + outputTokens + cacheReadTokens + cacheCreateTokens;
    _totalCostUSD = costUSD;
}

- (UInt64)extractValueFromMetricLine:(NSString *)line {
    NSArray *parts = [line componentsSeparatedByString:@" "];
    NSMutableArray *nonEmptyParts = [NSMutableArray array];
    for (NSString *part in parts) {
        if ([part length] > 0) [nonEmptyParts addObject:part];
    }

    if ([nonEmptyParts count] >= 2) {
        NSString *valueStr = nonEmptyParts[[nonEmptyParts count] - 2];
        return (UInt64)[valueStr longLongValue];
    }
    return 0;
}

- (double)extractDoubleValueFromMetricLine:(NSString *)line {
    NSArray *parts = [line componentsSeparatedByString:@" "];
    NSMutableArray *nonEmptyParts = [NSMutableArray array];
    for (NSString *part in parts) {
        if ([part length] > 0) [nonEmptyParts addObject:part];
    }

    if ([nonEmptyParts count] >= 2) {
        NSString *valueStr = nonEmptyParts[[nonEmptyParts count] - 2];
        return [valueStr doubleValue];
    }
    return 0.0;
}

#pragma mark - Strategy 1: JSONL Transcripts (Universal)

- (BOOL)isPersonalTranscript:(NSString *)path under:(NSString *)root {
    if (![path hasPrefix:[root stringByAppendingString:@"/"]] ||
        ![path.pathExtension isEqual:@"jsonl"] || [path.lowercaseString containsString:@"cfgi"]) return NO;
    if ([root isEqual:codexSessionsPath]) return [path.lastPathComponent hasPrefix:@"rollout-"];
    NSArray *parts = [[path substringFromIndex:root.length + 1] pathComponents];
    return parts.count == 2 || (parts.count >= 4 && [parts[2] isEqual:@"subagents"]);
}

- (void)readTranscriptTree:(NSString *)root index:(XRGUsageIndex *)index claude:(BOOL)claude {
    NSURL *base = [NSURL fileURLWithPath:root isDirectory:YES];
    NSDirectoryEnumerator *entries = [[NSFileManager defaultManager] enumeratorAtURL:base
        includingPropertiesForKeys:@[NSURLIsDirectoryKey] options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:nil];
    for (NSURL *url in entries) {
        @autoreleasepool {
            NSString *path = url.path;
            if ([path.lowercaseString containsString:@"cfgi"]) { [entries skipDescendants]; continue; }
            if ([self isPersonalTranscript:path under:root]) {
                [index readPath:path claude:claude];
            } else if (claude) {
                // Skip attachments, tool results, and snapshots. Agent transcripts
                // can also live below subagents/workflows/<id>/.
                NSArray *parts = [[path substringFromIndex:root.length + 1] pathComponents];
                if (parts.count == 3 && ![parts[2] isEqual:@"subagents"]) [entries skipDescendants];
            }
        }
    }
}

- (void)publishClaudeIndex {
    dispatch_semaphore_wait(cacheSemaphore, DISPATCH_TIME_FOREVER);
    cachedJSONLTokens = claudeIndex.total;
    cachedClaudeInputTokens = claudeIndex.input;
    cachedClaudeOutputTokens = claudeIndex.output;
    cachedClaudeCost = claudeIndex.cost;
    cachedLiveClaude = claudeIndex.live;
    claudeJournalReady = claudeIndex.tracking;
    dispatch_semaphore_signal(cacheSemaphore);
}

- (void)updateJSONLCacheInBackground {
    [self readTranscriptTree:jsonlProjectsPath index:claudeIndex claude:YES];
    claudeIndex.tracking = YES;
    [self publishClaudeIndex];
}

- (void)updateCodexCacheInBackground {
    [self readTranscriptTree:codexSessionsPath index:codexIndex claude:NO];
    dispatch_semaphore_wait(cacheSemaphore, DISPATCH_TIME_FOREVER);
    codexIndex.tracking = YES;
    cachedLiveLegacyCodex = codexIndex.live;
    cachedCodexTokens = codexIndex.total;
    publishedCodexGeneration = journalCodexGeneration;
    codexJournalReady = YES;
    dispatch_semaphore_signal(cacheSemaphore);
}

- (void)startJournalTracking {
    __weak XRGAITokenMiner *weakSelf = self;
    XRGJournalEvents changed = ^(NSArray<NSString *> *paths, BOOL rescan) {
        XRGAITokenMiner *miner = weakSelf;
        if (!miner) return;
        if (rescan) {
            [miner updateJSONLCacheInBackground];
            if (miner->indexCodexJournals) [miner updateCodexCacheInBackground];
            return;
        }
        BOOL claudeChanged = NO, codexChanged = NO;
        for (NSString *path in [NSSet setWithArray:paths]) {
            if ([miner isPersonalTranscript:path under:miner->jsonlProjectsPath]) {
                [miner->claudeIndex readPath:path claude:YES];
                claudeChanged = YES;
            } else if (miner->indexCodexJournals && [path.lastPathComponent hasPrefix:@"rollout-"]) {
                NSString *rollout = XRGCanonicalCodexPath(path);
                if ([miner isPersonalTranscript:rollout under:miner->codexSessionsPath]) {
                    [miner->codexIndex readPath:rollout claude:NO];
                    codexChanged = YES;
                }
            }
        }
        if (claudeChanged) [miner publishClaudeIndex];
        if (codexChanged) {
            dispatch_semaphore_wait(miner->cacheSemaphore, DISPATCH_TIME_FOREVER);
            miner->cachedCodexTokens = miner->codexIndex.total;
            miner->cachedLiveLegacyCodex = miner->codexIndex.live;
            dispatch_semaphore_signal(miner->cacheSemaphore);
        }
    };
    FSEventStreamContext context = {0, (__bridge void *)changed, CFRetain, CFRelease, NULL};
    NSArray *roots = @[jsonlProjectsPath, codexSessionsPath];
    journalStream = FSEventStreamCreate(NULL, XRGJournalChanged, &context, (__bridge CFArrayRef)roots,
                                        kFSEventStreamEventIdSinceNow, 0.25,
                                        kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents |
                                        kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot);
    if (journalStream) {
        FSEventStreamSetDispatchQueue(journalStream, journalQueue);
        if (!FSEventStreamStart(journalStream)) {
            FSEventStreamInvalidate(journalStream);
            FSEventStreamRelease(journalStream);
            journalStream = NULL;
        }
    }
}

- (void)dealloc {
    if (journalStream) {
        FSEventStreamStop(journalStream);
        FSEventStreamInvalidate(journalStream);
        FSEventStreamRelease(journalStream);
    }
}

- (void)scheduleJournalScan {
    // Recover from missed events and platforms without a usable event stream.
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    @synchronized (journalQueue) {
        if (journalScanPending || (lastJournalScan && now-lastJournalScan < (journalStream ? 60.0 : 2.0))) return;
        journalScanPending = YES;
        lastJournalScan = now;
    }
    dispatch_async(journalQueue, ^{
        if ([[NSFileManager defaultManager] fileExistsAtPath:self->jsonlProjectsPath]) [self updateJSONLCacheInBackground];
        if (self->indexCodexJournals) [self updateCodexCacheInBackground];
        @synchronized (self->journalQueue) { self->journalScanPending = NO; }
    });
}

- (BOOL)fetchFromJSONLTranscripts {
    [self scheduleJournalScan];
    dispatch_semaphore_wait(cacheSemaphore, DISPATCH_TIME_FOREVER);
    _totalClaudeTokens = cachedJSONLTokens;
    liveClaude = cachedLiveClaude;
    claudeInputTokens = cachedClaudeInputTokens;
    claudeOutputTokens = cachedClaudeOutputTokens;
    double cost = cachedClaudeCost;
    BOOL ready = claudeJournalReady;
    dispatch_semaphore_signal(cacheSemaphore);
    claudeModelCosts[@"_total"] = @(cost);
    return ready;
}

- (UInt64)parseJSONLFile:(NSString *)filePath {
    XRGUsageIndex *index = [XRGUsageIndex new];
    [index readPath:filePath claude:YES];
    return index.total;
}

- (UInt64)parseCodexJSONLFile:(NSString *)filePath {
    XRGUsageIndex *index = [XRGUsageIndex new];
    [index readPath:filePath claude:NO];
    return index.total;
}

// The state file can be replaced at the same path, or a newer schema can be
// created while XRG is running. A locked current database is still the source.
- (NSString *)findCodexState {
    NSString *home = codexSessionsPath.stringByDeletingLastPathComponent;
    NSArray *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:home error:NULL];
    for (NSString *name in [files sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [b compare:a options:NSNumericSearch];
    }]) {
        if (![name hasPrefix:@"state_"] || ![name.pathExtension isEqual:@"sqlite"]) continue;
        NSString *version = [name.stringByDeletingPathExtension substringFromIndex:@"state_".length];
        if (!version.length || [version rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location != NSNotFound) continue;
        NSString *path = [home stringByAppendingPathComponent:name];
        sqlite3 *db = NULL;
        sqlite3_stmt *stmt = NULL;
        int rc = sqlite3_open_v2(path.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL);
        if (rc == SQLITE_OK)
            rc = sqlite3_prepare_v2(db, "SELECT id,tokens_used,created_at,rollout_path FROM threads WHERE cwd IS NOT NULL LIMIT 0", -1, &stmt, NULL);
        sqlite3_finalize(stmt);
        sqlite3_close(db);
        if (rc == SQLITE_OK || ((rc == SQLITE_BUSY || rc == SQLITE_LOCKED) && [path isEqual:codexStatePath])) return path;
    }
    return nil;
}

- (void)refreshCodexSource:(BOOL)force {
    NSString *home = codexSessionsPath.stringByDeletingLastPathComponent;
    struct stat directory;
    NSTimeInterval modified = stat(home.fileSystemRepresentation, &directory) == 0
        ? directory.st_mtimespec.tv_sec + directory.st_mtimespec.tv_nsec / 1e9 : 0;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    NSArray *identity = codexStatePath ? XRGDatabaseIdentity(codexStatePath) : nil;
    BOOL sameFile = [identity isEqual:codexIdentity] || (!identity && !codexIdentity);
    NSTimeInterval sinceDiscovery = now - lastCodexDiscovery;
    if (!force && sameFile && (sinceDiscovery < .25 || (modified == codexDirectoryModified && sinceDiscovery < 5))) return;
    lastCodexDiscovery = now;
    codexDirectoryModified = modified;
    NSString *next = [self findCodexState];
    if (![next isEqual:codexStatePath]) identity = next ? XRGDatabaseIdentity(next) : nil;
    if ((!next && !codexStatePath) || ([next isEqual:codexStatePath] && [identity isEqual:codexIdentity])) return;

    codexStatePath = next;
    codexIdentity = identity;
    codexThreadCounts = nil;
    lastCodexSnapshot = 0;
    codexLiveCount = 0;
    rateBaselines &= ~(1u << 1); // SQLite and rollout counters have independent baselines.
    NSUInteger generation;
    @synchronized (journalQueue) {
        generation = ++codexGeneration;
        codexBirthCount = 0;
        codexBirthScanPending = NO;
        [codexPendingBirths removeAllObjects];
        [codexBirthFileStamps removeAllObjects];
    }
    dispatch_async(journalQueue, ^{
        self->indexCodexJournals = !next;
        self->journalCodexGeneration = generation;
        if (!next) {
            // Do not treat activity imported while SQLite was authoritative as new.
            self->codexIndex = [XRGUsageIndex new];
            [self updateCodexCacheInBackground];
        }
    });
}

// A thread row can reach SQLite before its rollout is available. Keep its first
// counter until the file identifies its own usage. Only a changed file is parsed.
- (void)confirmCodexBirths:(NSDictionary *)births counts:(NSDictionary *)counts {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    @synchronized (journalQueue) {
        for (NSString *thread in codexPendingBirths.allKeys) {
            if (!counts[thread]) {
                [codexPendingBirths removeObjectForKey:thread];
                [codexBirthFileStamps removeObjectForKey:thread];
            }
        }
        [codexPendingBirths addEntriesFromDictionary:births];
        if (codexBirthScanPending || !codexPendingBirths.count || now - lastCodexBirthCheck < 0.25) return;
        NSDictionary *jobs = [codexPendingBirths copy];
        NSUInteger generation = codexGeneration;
        lastCodexBirthCheck = now;
        codexBirthScanPending = YES;
        dispatch_async(journalQueue, ^{
            for (NSString *thread in jobs) {
                NSArray *job = jobs[thread];
                NSString *path = job[0];
                struct stat st;
                if (!path.length || lstat(path.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode)) continue;
                NSArray *stamp = @[@(st.st_dev), @(st.st_ino), @(st.st_size), @(st.st_mtimespec.tv_sec), @(st.st_mtimespec.tv_nsec)];
                @synchronized (self->journalQueue) {
                    if (self->codexGeneration != generation) return;
                    if ([self->codexBirthFileStamps[thread] isEqual:stamp]) continue;
                }
                BOOL readOK = NO;
                NSNumber *owned = XRGFirstCodexUsage(path, thread, [job[1] unsignedLongLongValue], &readOK);
                @synchronized (self->journalQueue) {
                    if (self->codexGeneration != generation) return;
                    if (![self->codexPendingBirths[thread] isEqual:job]) continue;
                    if (owned) {
                        self->codexBirthCount += owned.unsignedLongLongValue;
                        [self->codexPendingBirths removeObjectForKey:thread];
                        [self->codexBirthFileStamps removeObjectForKey:thread];
                    } else if (readOK) {
                        self->codexBirthFileStamps[thread] = stamp;
                    }
                }
            }
            @synchronized (self->journalQueue) {
                if (self->codexGeneration == generation) self->codexBirthScanPending = NO;
            }
        });
    }
}

- (BOOL)fetchFromCodexCLI {
    [self refreshCodexSource:NO];
    if (!codexStatePath) {
        [self scheduleJournalScan];
        dispatch_semaphore_wait(cacheSemaphore, DISPATCH_TIME_FOREVER);
        BOOL ready = codexJournalReady && publishedCodexGeneration == codexGeneration;
        if (ready) {
            _totalCodexTokens = cachedCodexTokens;
            liveLegacyCodex = cachedLiveLegacyCodex;
        }
        dispatch_semaphore_signal(cacheSemaphore);
        return ready;
    }
    sqlite3 *db = NULL;
    sqlite3_stmt *stmt = NULL;
    NSMutableDictionary *counts = [NSMutableDictionary dictionary];
    UInt64 total = 0, increases = 0;
    NSTimeInterval observed = NSDate.date.timeIntervalSince1970;
    NSMutableDictionary<NSString *,NSArray *> *births = [NSMutableDictionary dictionary];
    NSMutableDictionary *missingBirthPaths = [NSMutableDictionary dictionary];
    @synchronized (journalQueue) {
        for (NSString *thread in codexPendingBirths) {
            NSArray *job = codexPendingBirths[thread];
            if (![job[0] length]) missingBirthPaths[thread] = job[1];
        }
    }
    const char *sql = "SELECT id,tokens_used,created_at,rollout_path FROM threads WHERE instr(lower(cwd),'cfgi')=0";
    int rc = sqlite3_open_v2(codexStatePath.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL);
    if (rc == SQLITE_OK) rc = sqlite3_prepare_v2(db, sql, -1, &stmt, NULL);
    if (rc == SQLITE_OK) {
        while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
            const char *raw = (const char *)sqlite3_column_text(stmt, 0);
            if (!raw) continue;
            NSString *key = [NSString stringWithUTF8String:raw];
            UInt64 value = MAX(0, sqlite3_column_int64(stmt, 1));
            if (!key) continue;
            NSNumber *previous = codexThreadCounts[key];
            if (previous && value > previous.unsignedLongLongValue) increases += value - previous.unsignedLongLongValue;
            BOOL newborn = !previous && codexThreadCounts && value && sqlite3_column_int64(stmt, 2) >= floor(lastCodexSnapshot);
            if (newborn || missingBirthPaths[key]) {
                const char *rawPath = (const char *)sqlite3_column_text(stmt, 3);
                NSString *path = rawPath && rawPath[0] ? [NSString stringWithUTF8String:rawPath] : nil;
                if (path) path = XRGCanonicalCodexPath(path) ?: path;
                if (!path || [self isPersonalTranscript:path under:codexSessionsPath])
                    births[key] = @[path ?: @"", missingBirthPaths[key] ?: @(value)];
            }
            counts[key] = @(value);
            total += value;
        }
    }
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    if (rc != SQLITE_DONE) {
        // A temporary lock leaves our last coherent counters intact.
        if (rc == SQLITE_BUSY || rc == SQLITE_LOCKED) return codexThreadCounts != nil;
        [self refreshCodexSource:YES];
        return NO;
    }
    if (![XRGDatabaseIdentity(codexStatePath) isEqual:codexIdentity]) {
        [self refreshCodexSource:YES];
        return NO;
    }
    [self confirmCodexBirths:births counts:counts];
    lastCodexSnapshot = observed;
    _totalCodexTokens = total;
    // New or imported threads can already contain inherited history. Deltas
    // are measured only after observing that thread's own counter baseline.
    codexThreadCounts = counts;
    @synchronized (journalQueue) {
        codexLiveCount += increases + codexBirthCount;
        codexBirthCount = 0;
    }
    return YES;
}

#pragma mark - Gemini CLI Methods

- (BOOL)fetchFromGeminiCLI {
    // CRITICAL: Return immediately with cached value (non-blocking!)
    dispatch_semaphore_wait(cacheSemaphore, DISPATCH_TIME_FOREVER);
    BOOL ready = geminiJournalReady;
    _totalGeminiTokens = cachedGeminiTokens;
    geminiInputTokens = cachedGeminiInputTokens;
    geminiOutputTokens = cachedGeminiOutputTokens;
    sampledGeminiCost = cachedGeminiCost;
    dispatch_semaphore_signal(cacheSemaphore);

    // Check if we should trigger background update (throttled)
    NSDate *now = [NSDate date];
    BOOL shouldUpdate = NO;

    dispatch_semaphore_wait(cacheSemaphore, DISPATCH_TIME_FOREVER);
    // Throttle to every 30 seconds to avoid excessive file I/O
    if (!lastGeminiScanTime || [now timeIntervalSinceDate:lastGeminiScanTime] > 30.0) {
        shouldUpdate = YES;
        lastGeminiScanTime = now;
    }
    dispatch_semaphore_signal(cacheSemaphore);

    // Dispatch background update (non-blocking)
    if (shouldUpdate) {
        dispatch_async(jsonlParsingQueue, ^{
            [self updateGeminiCacheInBackground];
        });
    }

    return ready;
}

typedef struct {
    UInt64 input, output, total;
    double inputCost, outputCost;
    XRGModelPricing pricing;
    BOOL namedModel;
} XRGGeminiUsage;

static XRGGeminiUsage XRGUnboxGeminiUsage(NSValue *value) {
    XRGGeminiUsage usage = {0};
    [value getValue:&usage size:sizeof(usage)];
    return usage;
}

// Gemini can repeat a response when it attaches tool calls or copies a session.
// Later snapshots of the same response can also carry higher cumulative counts.
static void XRGMergeGeminiUsage(NSMutableDictionary *receipts, NSArray *key, XRGGeminiUsage next) {
    NSValue *existing = receipts[key];
    if (existing) {
        XRGGeminiUsage prior = XRGUnboxGeminiUsage(existing);
        next.input = MAX(prior.input, next.input);
        next.output = MAX(prior.output, next.output);
        next.total = MAX(prior.total, next.total);
        if (prior.namedModel && !next.namedModel) {
            next.pricing = prior.pricing;
            next.namedModel = YES;
        }
        next.inputCost = next.input * next.pricing.inputPrice / 1e6;
        next.outputCost = next.output * next.pricing.outputPrice / 1e6;
    }
    receipts[key] = [NSValue valueWithBytes:&next objCType:@encode(XRGGeminiUsage)];
}

static void XRGReadGeminiMessage(NSMutableDictionary *receipts, NSDictionary *msg, NSString *session,
                                 NSString *path, NSUInteger index, NSString *defaultModel) {
    if (![msg isKindOfClass:NSDictionary.class]) return;
    NSDictionary *tokens = msg[@"tokens"];
    if (![tokens isKindOfClass:NSDictionary.class]) return;
    UInt64 input = XRGCount(tokens[@"input"]), output = XRGCount(tokens[@"output"]);
    UInt64 total = XRGCount(tokens[@"total"]);
    if (!total) total = input + output;
    if (!total) return;
    NSString *model = [msg[@"model"] isKindOfClass:NSString.class] ? msg[@"model"] : defaultModel;
    XRGModelPricing price = getGeminiModelPricing(model);
    XRGGeminiUsage usage = { input, output, total, input * price.inputPrice / 1e6,
                             output * price.outputPrice / 1e6, price, model.length > 0 };
    NSString *messageID = msg[@"id"];
    NSArray *key = [messageID isKindOfClass:NSString.class] && messageID.length
        ? @[session ?: path, messageID] : @[path, @(index)];
    XRGMergeGeminiUsage(receipts, key, usage);
}

static NSDictionary *XRGReadGeminiReceipts(NSString *path) {
    NSMutableDictionary *receipts = [NSMutableDictionary dictionary];
    if ([path.pathExtension isEqualToString:@"jsonl"]) {
        FILE *file = fopen(path.fileSystemRepresentation, "r");
        if (!file) return nil;
        char *line = NULL;
        size_t capacity = 0;
        ssize_t size;
        NSString *session = nil;
        NSUInteger index = 0;
        while ((size = getline(&line, &capacity, file)) > 0) {
            ++index;
            if (!strstr(line, "\"tokens\"") && !strstr(line, "\"sessionId\"")) continue;
            @autoreleasepool {
                NSData *data = [NSData dataWithBytesNoCopy:line length:size freeWhenDone:NO];
                NSDictionary *row = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if (![row isKindOfClass:NSDictionary.class]) continue;
                if ([row[@"sessionId"] isKindOfClass:NSString.class]) session = row[@"sessionId"];
                XRGReadGeminiMessage(receipts, row, session, path, index, nil);
            }
        }
        BOOL readOK = !ferror(file);
        free(line);
        fclose(file);
        return readOK ? receipts : nil;
    }
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (!data) return nil;
    NSDictionary *doc = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![doc isKindOfClass:NSDictionary.class] || ![doc[@"messages"] isKindOfClass:NSArray.class]) return nil;
    NSString *session = [doc[@"sessionId"] isKindOfClass:NSString.class] ? doc[@"sessionId"] : nil;
    NSString *model = [doc[@"model"] isKindOfClass:NSString.class] ? doc[@"model"] : nil;
    NSUInteger index = 0;
    for (NSDictionary *msg in doc[@"messages"]) XRGReadGeminiMessage(receipts, msg, session, path, ++index, model);
    return receipts;
}

static XRGGeminiUsage XRGSumGeminiReceipts(NSDictionary *receipts) {
    XRGGeminiUsage sum = {0};
    for (NSValue *value in receipts.objectEnumerator) {
        XRGGeminiUsage u = XRGUnboxGeminiUsage(value);
        sum.input += u.input;
        sum.output += u.output;
        sum.total += u.total;
        sum.inputCost += u.inputCost;
        sum.outputCost += u.outputCost;
    }
    return sum;
}

- (void)updateGeminiCacheInBackground {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *error = nil;
    NSArray *projects = [fm contentsOfDirectoryAtPath:geminiTmpPath error:&error];
    if (!projects && !([error.domain isEqualToString:NSCocoaErrorDomain] &&
                       (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError))) return;
    BOOL changed = NO;
    for (NSString *project in projects) {
        if ([project.lowercaseString containsString:@"cfgi"]) continue;
        NSString *chats = [[geminiTmpPath stringByAppendingPathComponent:project] stringByAppendingPathComponent:@"chats"];
        for (NSString *filename in [fm contentsOfDirectoryAtPath:chats error:nil]) {
            if (![filename hasPrefix:@"session-"] ||
                !([filename.pathExtension isEqual:@"json"] || [filename.pathExtension isEqual:@"jsonl"])) continue;
            NSString *path = [chats stringByAppendingPathComponent:filename];
            @autoreleasepool {
                NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
                NSDate *date = attrs[NSFileModificationDate];
                NSNumber *size = attrs[NSFileSize];
                if (!date || !size) continue;
                NSDictionary *cached = geminiFileCache[path];
                if ([date isEqual:cached[@"date"]] && [size isEqual:cached[@"size"]]) continue;
                NSDictionary *receipts = XRGReadGeminiReceipts(path);
                if (!receipts) continue;
                geminiFileCache[path] = @{@"date":date, @"size":size, @"receipts":receipts};
                changed = YES;
            }
        }
    }
    XRGGeminiUsage usage = {0};
    if (changed) {
        NSMutableDictionary *unique = [NSMutableDictionary dictionary];
        for (NSDictionary *file in geminiFileCache.objectEnumerator) {
            NSDictionary *receipts = file[@"receipts"];
            for (NSArray *key in receipts) {
                if (!unique[key]) unique[key] = receipts[key];
                else XRGMergeGeminiUsage(unique, key, XRGUnboxGeminiUsage(receipts[key]));
            }
        }
        usage = XRGSumGeminiReceipts(unique);
    }
    dispatch_semaphore_wait(cacheSemaphore, DISPATCH_TIME_FOREVER);
    if (changed) {
        cachedGeminiTokens = usage.total;
        cachedGeminiInputTokens = usage.input;
        cachedGeminiOutputTokens = usage.output;
        cachedGeminiCost = usage.inputCost + usage.outputCost;
    }
    geminiJournalReady = YES;
    dispatch_semaphore_signal(cacheSemaphore);
}

- (UInt64)parseGeminiSessionFile:(NSString *)filePath inputTokens:(UInt64 *)outInput outputTokens:(UInt64 *)outOutput cost:(double *)outCost {
    XRGGeminiUsage usage = XRGSumGeminiReceipts(XRGReadGeminiReceipts(filePath));
    if (outInput) *outInput = usage.input;
    if (outOutput) *outOutput = usage.output;
    if (outCost) *outCost = usage.inputCost + usage.outputCost;
    return usage.total;
}

// Backward compatibility wrappers
- (UInt64)parseGeminiSessionFile:(NSString *)filePath inputTokens:(UInt64 *)outInput outputTokens:(UInt64 *)outOutput {
    return [self parseGeminiSessionFile:filePath inputTokens:outInput outputTokens:outOutput cost:NULL];
}

- (UInt64)parseGeminiSessionFile:(NSString *)filePath {
    return [self parseGeminiSessionFile:filePath inputTokens:NULL outputTokens:NULL cost:NULL];
}

#pragma mark - Accessor Methods

- (double)claudeTokenRate {
    return currentClaudeRate;
}

- (double)codexTokenRate {
    return currentCodexRate;
}

- (double)geminiTokenRate {
    return currentGeminiRate;
}

- (double)ollamaTokenRate {
    return currentOllamaRate;
}

- (double)hermesTokenRate {
    return currentHermesRate;
}

- (double)totalTokenRate {
    return currentClaudeRate + currentCodexRate + currentGeminiRate + currentOllamaRate + currentHermesRate;
}

- (XRGDataSet *)claudeTokenData {
    return claudeCodeTokens;
}

- (XRGDataSet *)codexTokenData {
    return codexTokens;
}

- (XRGDataSet *)geminiTokenData {
    return geminiTokens;
}

- (XRGDataSet *)ollamaTokenData {
    return ollamaTokens;
}

- (XRGDataSet *)hermesTokenData {
    return hermesTokens;
}

- (double)hermesCostUSD {
    return hermesCostUSD;
}

- (NSDictionary *)hermesModelTokens {
    return [hermesModelTokens copy];
}

- (NSString *)hermesTopModel {
    return hermesTopModel;
}

- (XRGDataSet *)costData {
    return costPerSecond;
}

#pragma mark - Cost Intelligence Methods

- (double)costPerHour {
    // Calculate $/hour based on current rate ($/second)
    // currentCostRate is $/second, so multiply by 3600
    return currentCostRate * 3600.0;
}

- (double)projectedDailyCost {
    // Project 24-hour cost at current burn rate
    return [self costPerHour] * 24.0;
}

- (double)claudeCostUSD {
    // PRIORITY: Use per-model calculated cost (most accurate)
    NSNumber *perModelCost = claudeModelCosts[@"_total"];
    if (perModelCost && [perModelCost doubleValue] > 0) {
        return [perModelCost doubleValue];
    }

    // Fallback: Use default pricing with token counts
    if (claudeInputTokens > 0 || claudeOutputTokens > 0) {
        return (claudeInputTokens / 1000000.0) * kClaudeDefaultInputPrice +
               (claudeOutputTokens / 1000000.0) * kClaudeDefaultOutputPrice;
    } else if (_totalClaudeTokens > 0) {
        UInt64 estimatedInput = (UInt64)(_totalClaudeTokens * 0.70);
        UInt64 estimatedOutput = _totalClaudeTokens - estimatedInput;
        return (estimatedInput / 1000000.0) * kClaudeDefaultInputPrice +
               (estimatedOutput / 1000000.0) * kClaudeDefaultOutputPrice;
    }
    return 0.0;
}

- (double)codexCostUSD {
    if (codexInputTokens > 0 || codexOutputTokens > 0) {
        return (codexInputTokens / 1000000.0) * kCodexDefaultInputPrice +
               (codexOutputTokens / 1000000.0) * kCodexDefaultOutputPrice;
    } else if (_totalCodexTokens > 0) {
        UInt64 estimatedInput = (UInt64)(_totalCodexTokens * 0.70);
        UInt64 estimatedOutput = _totalCodexTokens - estimatedInput;
        return (estimatedInput / 1000000.0) * kCodexDefaultInputPrice +
               (estimatedOutput / 1000000.0) * kCodexDefaultOutputPrice;
    }
    return 0.0;
}

- (double)geminiCostUSD {
    if (sampledGeminiCost > 0.0) {
        return sampledGeminiCost;
    }
    
    if (geminiInputTokens > 0 || geminiOutputTokens > 0) {
        return (geminiInputTokens / 1000000.0) * kGeminiDefaultInputPrice +
               (geminiOutputTokens / 1000000.0) * kGeminiDefaultOutputPrice;
    } else if (_totalGeminiTokens > 0) {
        UInt64 estimatedInput = (UInt64)(_totalGeminiTokens * 0.70);
        UInt64 estimatedOutput = _totalGeminiTokens - estimatedInput;
        return (estimatedInput / 1000000.0) * kGeminiDefaultInputPrice +
               (estimatedOutput / 1000000.0) * kGeminiDefaultOutputPrice;
    }
    return 0.0;
}

#pragma mark - Private Networking Helper

- (NSData *)xrg_syncDataForRequest:(NSURLRequest *)request returningResponse:(NSHTTPURLResponse * _Nullable __autoreleasing *)response error:(NSError * _Nullable __autoreleasing *)error {
    __block NSData *resultData = nil;
    __block NSURLResponse *resultResponse = nil;
    __block NSError *resultError = nil;

    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.requestCachePolicy = request.cachePolicy;
    config.timeoutIntervalForRequest = request.timeoutInterval > 0 ? request.timeoutInterval : 2.0;
    config.timeoutIntervalForResource = config.timeoutIntervalForRequest + 1.0;

    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
    dispatch_semaphore_t sema = dispatch_semaphore_create(0);

    NSURLSessionDataTask *task = [session dataTaskWithRequest:request completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable resp, NSError * _Nullable err) {
        resultData = data;
        resultResponse = resp;
        resultError = err;
        dispatch_semaphore_signal(sema);
    }];
    [task resume];

    // Wait up to the timeout + small grace period
    NSTimeInterval waitSeconds = config.timeoutIntervalForRequest + 0.5;
    dispatch_time_t timeout = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitSeconds * NSEC_PER_SEC));
    if (dispatch_semaphore_wait(sema, timeout) != 0) {
        // Timed out
        [task cancel];
        resultError = resultError ?: [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil];
    }

    [session finishTasksAndInvalidate];

    if (response) {
        if ([resultResponse isKindOfClass:[NSHTTPURLResponse class]]) {
            *response = (NSHTTPURLResponse *)resultResponse;
        } else {
            *response = nil;
        }
    }
    if (error) {
        *error = resultError;
    }
    return resultData;
}

#pragma mark - Ollama Local Inference Methods

- (BOOL)fetchFromOllamaAPI {
    // Ollama's model catalog reports residency, not use. The local launcher
    // separately counts only its ephemeral requests, which Codex never journals.
    BOOL counterReady = NO;
    struct stat st;
    if (stat(herdrUsagePath.fileSystemRepresentation, &st) != 0) {
        counterReady = (errno == ENOENT && !herdrUsageInode);
    } else if (S_ISREG(st.st_mode)) {
        sqlite3 *db = NULL;
        sqlite3_stmt *stmt = NULL;
        const char *sql = "SELECT input_tokens,output_tokens FROM codex_usage WHERE id=1";
        if (sqlite3_open_v2(herdrUsagePath.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL) == SQLITE_OK &&
            sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW) {
            ollamaInputTokens = MAX(0, sqlite3_column_int64(stmt, 0));
            ollamaOutputTokens = MAX(0, sqlite3_column_int64(stmt, 1));
            _totalOllamaTokens = ollamaInputTokens + ollamaOutputTokens;
            if (herdrUsageInode && herdrUsageInode != st.st_ino) lastOllamaCount = _totalOllamaTokens;
            herdrUsageInode = st.st_ino;
            counterReady = YES;
        }
        sqlite3_finalize(stmt);
        sqlite3_close(db);
    }
    // Check if we should trigger background update (throttled)
    NSDate *now = [NSDate date];
    BOOL shouldUpdate = NO;

    dispatch_semaphore_wait(cacheSemaphore, DISPATCH_TIME_FOREVER);
    // Throttle to every 5 seconds for Ollama API (it's a network call)
    if (!lastOllamaScanTime || [now timeIntervalSinceDate:lastOllamaScanTime] > 5.0) {
        shouldUpdate = YES;
        lastOllamaScanTime = now;
    }
    dispatch_semaphore_signal(cacheSemaphore);

    // Dispatch background update (non-blocking)
    if (shouldUpdate) {
        dispatch_async(jsonlParsingQueue, ^{
            [self updateOllamaStatusInBackground];
        });
    }

    return counterReady;
}

- (void)updateOllamaStatusInBackground {
    // Check Ollama availability via /api/tags
    NSURL *tagsUrl = [NSURL URLWithString:[NSString stringWithFormat:@"%@/api/tags", ollamaApiEndpoint]];
    if (!tagsUrl) {
        dispatch_semaphore_wait(cacheSemaphore, DISPATCH_TIME_FOREVER);
        _ollamaAvailable = NO;
        dispatch_semaphore_signal(cacheSemaphore);
        return;
    }

    NSURLRequest *tagsRequest = [NSURLRequest requestWithURL:tagsUrl
                                                 cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                             timeoutInterval:2.0];

    NSError *error = nil;
    NSHTTPURLResponse *response = nil;
    NSData *tagsData = [self xrg_syncDataForRequest:tagsRequest returningResponse:&response error:&error];

    if (error || !tagsData || response.statusCode != 200) {
        // Ollama not available
        dispatch_semaphore_wait(cacheSemaphore, DISPATCH_TIME_FOREVER);
        _ollamaAvailable = NO;
        ollamaAvailableModels = @[];
        _ollamaRunningModels = @[];
        dispatch_semaphore_signal(cacheSemaphore);
#ifdef XRG_DEBUG
        NSLog(@"[XRGAITokenMiner] Ollama not available: %@", error ? error.localizedDescription : @"HTTP error");
#endif
        return;
    }

    // Parse available models
    NSDictionary *tagsJson = [NSJSONSerialization JSONObjectWithData:tagsData options:0 error:nil];
    NSArray *models = tagsJson[@"models"];
    NSMutableArray *modelNames = [NSMutableArray array];
    if (models && [models isKindOfClass:[NSArray class]]) {
        for (NSDictionary *model in models) {
            NSString *name = model[@"name"];
            if (name) [modelNames addObject:name];
        }
    }

    // Now check running models via /api/ps
    NSURL *psUrl = [NSURL URLWithString:[NSString stringWithFormat:@"%@/api/ps", ollamaApiEndpoint]];
    NSURLRequest *psRequest = [NSURLRequest requestWithURL:psUrl
                                               cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                           timeoutInterval:2.0];

    NSData *psData = [self xrg_syncDataForRequest:psRequest returningResponse:&response error:&error];

    NSMutableArray *runningNames = [NSMutableArray array];
    if (!error && psData && response.statusCode == 200) {
        NSDictionary *psJson = [NSJSONSerialization JSONObjectWithData:psData options:0 error:nil];
        NSArray *runningModels = psJson[@"models"];
        if (runningModels && [runningModels isKindOfClass:[NSArray class]]) {
            for (NSDictionary *model in runningModels) {
                NSString *name = model[@"name"];
                if (name) [runningNames addObject:name];
            }
        }
    }

    // Update state (thread-safe)
    dispatch_semaphore_wait(cacheSemaphore, DISPATCH_TIME_FOREVER);
    _ollamaAvailable = YES;
    ollamaAvailableModels = [modelNames copy];
    _ollamaRunningModels = [runningNames copy];
    dispatch_semaphore_signal(cacheSemaphore);

#ifdef XRG_DEBUG
    NSLog(@"[XRGAITokenMiner] Ollama: %lu models available, %lu running",
          (unsigned long)modelNames.count, (unsigned long)runningNames.count);
#endif
}

- (NSString *)ollamaStatusString {
    if (!_ollamaAvailable) {
        return @"Ollama: Not running";
    }

    NSUInteger availableCount = ollamaAvailableModels.count;
    NSUInteger runningCount = _ollamaRunningModels.count;

    if (runningCount > 0) {
        // Show first running model name
        NSString *firstModel = _ollamaRunningModels[0];
        // Shorten model name if too long
        if (firstModel.length > 15) {
            firstModel = [[firstModel substringToIndex:12] stringByAppendingString:@"..."];
        }
        if (runningCount == 1) {
            return [NSString stringWithFormat:@"Ollama: %@ (%lu avail)",
                    firstModel, (unsigned long)availableCount];
        } else {
            return [NSString stringWithFormat:@"Ollama: %@ +%lu (%lu avail)",
                    firstModel, (unsigned long)(runningCount - 1), (unsigned long)availableCount];
        }
    } else {
        return [NSString stringWithFormat:@"Ollama: Ready (%lu models)", (unsigned long)availableCount];
    }
}

@end

