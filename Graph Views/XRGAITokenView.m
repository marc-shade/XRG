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
//  XRGAITokenView.m
//

#import "XRGAITokenView.h"
#import "XRGGraphWindow.h"
#import "XRGCommon.h"
#import "XRGAITokensObserver.h"
#import "XRGSettings.h"
#import "XRGDataSet.h"

// Format a token count compactly (1500000 -> "1.5M", 2500 -> "2.5K").
static NSString *XRGFormatTokenCount(double n) {
    if (n >= 1000000000) return [NSString stringWithFormat:@"%.1fB", n / 1000000000.0];
    if (n >= 1000000) return [NSString stringWithFormat:@"%.1fM", n / 1000000.0];
    if (n >= 1000)    return [NSString stringWithFormat:@"%.1fK", n / 1000.0];
    if (n > 0 && n < 10 && n != round(n)) return [NSString stringWithFormat:@"%.1f", n];
    return [NSString stringWithFormat:@"%.0f", n];
}

@implementation XRGAITokenView

- (void)awakeFromNib {
    [super awakeFromNib];

    if (!tokenMiner) tokenMiner = [XRGAITokenMiner new];

    parentWindow = (XRGGraphWindow *)[self window];
    if (!parentWindow) {
#ifdef XRG_DEBUG
        NSLog(@"[XRGAITokenView] Warning: parentWindow is nil during awakeFromNib");
#endif
        return;
    }

    [parentWindow setAiTokenView:self];
    [parentWindow initTimers];
    appSettings = [parentWindow appSettings];
    moduleManager = [parentWindow moduleManager];

    if (!appSettings || !moduleManager) {
#ifdef XRG_DEBUG
        NSLog(@"[XRGAITokenView] Warning: appSettings or moduleManager is nil");
#endif
        return;
    }

    textRectHeight = [appSettings textRectHeight];
    self.toolTip = @"Tokens per second over 10 seconds, or one update when the graph refreshes more slowly. The meter and graph share a scale.";

    NSUserDefaults *defs = [NSUserDefaults standardUserDefaults];
    m = [[XRGModule alloc] initWithName:@"AI Tokens" andReference:self];
    m.doesFastUpdate = NO;
    m.doesGraphUpdate = YES;
    m.doesMin5Update = NO;
    m.doesMin30Update = NO;
    m.displayOrder = 9;  // Display after Stock (8)
    [self updateMinSize];
    [m setIsDisplayed:(bool)[defs boolForKey:XRG_showAITokenGraph]];

    [moduleManager addModule:m];
    [self setGraphSize:[m currentSize]];
}

- (void)setGraphSize:(NSSize)newSize {
    NSSize tmpSize;
    tmpSize.width = newSize.width;
    tmpSize.height = newSize.height;
    if (tmpSize.width < 23) tmpSize.width = 23;
    if (tmpSize.width > 20000) tmpSize.width = 20000;
    [self setWidth:tmpSize.width];
    graphSize = tmpSize;
}

- (void)setWidth:(int)newWidth {
    int newNumSamples = newWidth - 19;
    if (newNumSamples < 0) return;

    numSamples = newNumSamples;
    [tokenMiner setDataSize:newNumSamples];
}

- (void)updateMinSize {
    [m setMinWidth:[@"AI Tokens  999.9M tok/s" sizeWithAttributes:[appSettings alignLeftAttributes]].width + 19 + 6];
    [m setMinHeight:[appSettings textRectHeight]];
}

- (void)graphUpdate:(NSTimer *)aTimer {
    if (!tokenMiner) return;  // Prevent crash if miner not initialized
    [tokenMiner getLatestTokenInfo];
    [self setNeedsDisplay:YES];
}

- (NSString *)rateLabel {
    if (![appSettings aiTokensShowRate]) return @"AI Tokens";
    return [NSString stringWithFormat:@"AI Tokens  %@ tok/s", XRGFormatTokenCount([tokenMiner totalTokenRate])];
}

- (NSArray<NSColor *> *)providerColors {
    NSColor *claude = [appSettings graphFG1Color] ?: NSColor.clearColor;
    NSColor *codex = [appSettings graphFG2Color] ?: NSColor.clearColor;
    NSColor *gemini = [appSettings graphFG3Color] ?: NSColor.clearColor;
    NSColor *ollama = [gemini blendedColorWithFraction:0.5 ofColor:claude] ?: gemini;
    NSColor *hermes = [codex blendedColorWithFraction:0.5 ofColor:gemini] ?: codex;
    return @[claude, codex, gemini, ollama, hermes];
}

- (NSRect)rateMeterRectForGraph:(NSRect)graphRect {
    return NSMakeRect(NSMaxX(graphRect) + 2, NSMinY(graphRect), 8, NSHeight(graphRect));
}

- (void)drawRateMeter:(NSRect)meter peak:(CGFloat)peak colors:(NSArray<NSColor *> *)colors {
    [[[appSettings textColor] colorWithAlphaComponent:0.25] setFill];
    NSRectFillUsingOperation(meter, NSCompositingOperationSourceOver);

    CGFloat rates[] = {[tokenMiner claudeTokenRate], [tokenMiner codexTokenRate], [tokenMiner geminiTokenRate],
                      [tokenMiner ollamaTokenRate], [tokenMiner hermesTokenRate]};
    CGFloat total = [tokenMiner totalTokenRate];
    if (total <= 0 || NSHeight(meter) <= 0) return;
    // Keep a nonzero sample visible below one point on the shared history scale.
    CGFloat height = MIN(NSHeight(meter), MAX(1, NSHeight(meter) * total / MAX(peak, total)));
    CGFloat y = NSMinY(meter);
    CGFloat cumulative = 0;
    for (NSUInteger i = 0; i < sizeof(rates) / sizeof(rates[0]); i++) {
        cumulative += rates[i];
        CGFloat nextY = NSMinY(meter) + height * cumulative / total;
        [colors[i] setFill];
        NSRectFillUsingOperation(NSMakeRect(NSMinX(meter), y, NSWidth(meter), nextY - y), NSCompositingOperationSourceOver);
        y = nextY;
    }
}

- (NSRect)textRectBesideMeter:(NSRect)meter {
    NSRect rect = [self paddedTextRect];
    rect.size.width = MAX(0, NSMinX(meter) - 2 - NSMinX(rect));
    return rect;
}

- (void)drawRect:(NSRect)rect {
    if ([self isHidden]) return;
    if (!appSettings) return;  // Prevent crash if not properly initialized
    if (!tokenMiner) return;   // Prevent crash if miner not initialized

    NSGraphicsContext *gc = [NSGraphicsContext currentContext];

    #ifdef XRG_DEBUG
        NSLog(@"In AI Token DrawRect.");
    #endif

    textRectHeight = [appSettings textRectHeight];

    [[appSettings graphBGColor] set];
    NSRectFill([self bounds]);

    if ([self shouldDrawMiniGraph]) {
        [self drawMiniGraph:self.bounds];
        return;
    }

    gc.shouldAntialias = [appSettings antiAliasing];

    // Draw the token usage graphs
    NSArray<NSColor *> *colors = [self providerColors];
    NSColor *claudeColor = colors[0];
    NSColor *codexColor = colors[1];
    NSColor *geminiColor = colors[2];
    NSColor *ollamaColor = colors[3];
    NSColor *hermesColor = colors[4];

    NSRect graphRect = NSMakeRect(0, 0, numSamples, graphSize.height - textRectHeight);
    NSInteger graphStyle = [appSettings graphStyle];

    // Draw pixel grid background (style 2)
    if (graphStyle == 2) {
        [self drawPixelGrid:graphRect withSpacing:4.0 color:[appSettings borderColor]];
    }

    // Create/update stacked graph data using cached datasets to avoid memory leaks
    XRGDataSet *claudeData = [tokenMiner claudeTokenData];
    XRGDataSet *codexData = [tokenMiner codexTokenData];
    XRGDataSet *geminiData = [tokenMiner geminiTokenData];
    XRGDataSet *ollamaData = [tokenMiner ollamaTokenData];
    XRGDataSet *hermesData = [tokenMiner hermesTokenData];

    // Defensive nil checks - skip graph drawing if data not ready
    if (!claudeData || claudeData.numValues == 0) {
        return;
    }

    // Lazily create or resize cached datasets
    if (!cachedTotalData || cachedTotalData.numValues != claudeData.numValues) {
        cachedTotalData = [[XRGDataSet alloc] initWithContentsOfOtherDataSet:claudeData];
        if (!cachedTotalData) return;  // Allocation failed
    } else {
        // Copy claude data into existing dataset
        if (claudeData.values && cachedTotalData.values && claudeData.numValues > 0) {
            memcpy(cachedTotalData.values, claudeData.values, claudeData.numValues * sizeof(CGFloat));
            cachedTotalData.min = claudeData.min;
            cachedTotalData.max = claudeData.max;
            cachedTotalData.sum = claudeData.sum;
            cachedTotalData.currentIndex = claudeData.currentIndex;
        }
    }
    if (codexData) [cachedTotalData addOtherDataSetValues:codexData];
    if (geminiData) [cachedTotalData addOtherDataSetValues:geminiData];
    if (ollamaData) [cachedTotalData addOtherDataSetValues:ollamaData];

    // Grand total = cachedTotalData + Hermes. Drawn first (bottom-most, largest
    // band) so the Hermes contribution shows above the other providers; the
    // ollama-inclusive layer below is then painted on top of it.
    XRGDataSet *grandTotalData = [[XRGDataSet alloc] initWithContentsOfOtherDataSet:cachedTotalData];
    if (grandTotalData && hermesData) [grandTotalData addOtherDataSetValues:hermesData];

    CGFloat maxValue = grandTotalData ? [grandTotalData max] : [cachedTotalData max];
    if (maxValue == 0) maxValue = 1000;  // Default scale

    // Draw stacked area graphs (bottom to top: Claude, Codex, Gemini, Ollama, Hermes)
    if (grandTotalData) {
        [self drawGraphWithDataFromDataSet:grandTotalData maxValue:maxValue inRect:graphRect flipped:NO filled:YES color:hermesColor];
    }
    [self drawGraphWithDataFromDataSet:cachedTotalData maxValue:maxValue inRect:graphRect flipped:NO filled:YES color:ollamaColor];

    // Create cached dataset for Claude+Codex+Gemini (without Ollama)
    XRGDataSet *claudeCodexGeminiData = [[XRGDataSet alloc] initWithContentsOfOtherDataSet:claudeData];
    if (claudeCodexGeminiData) {
        if (codexData) [claudeCodexGeminiData addOtherDataSetValues:codexData];
        if (geminiData) [claudeCodexGeminiData addOtherDataSetValues:geminiData];
        [self drawGraphWithDataFromDataSet:claudeCodexGeminiData maxValue:maxValue inRect:graphRect flipped:NO filled:YES color:geminiColor];
    }

    // Lazily create or resize cached claude+codex dataset
    if (!cachedClaudeCodexData || cachedClaudeCodexData.numValues != claudeData.numValues) {
        cachedClaudeCodexData = [[XRGDataSet alloc] initWithContentsOfOtherDataSet:claudeData];
        if (!cachedClaudeCodexData) return;  // Allocation failed
    } else {
        // Copy claude data into existing dataset
        if (claudeData.values && cachedClaudeCodexData.values && claudeData.numValues > 0) {
            memcpy(cachedClaudeCodexData.values, claudeData.values, claudeData.numValues * sizeof(CGFloat));
            cachedClaudeCodexData.min = claudeData.min;
            cachedClaudeCodexData.max = claudeData.max;
            cachedClaudeCodexData.sum = claudeData.sum;
            cachedClaudeCodexData.currentIndex = claudeData.currentIndex;
        }
    }
    if (codexData) [cachedClaudeCodexData addOtherDataSetValues:codexData];
    [self drawGraphWithDataFromDataSet:cachedClaudeCodexData maxValue:maxValue inRect:graphRect flipped:NO filled:YES color:codexColor];

    if (claudeData) [self drawGraphWithDataFromDataSet:claudeData maxValue:maxValue inRect:graphRect flipped:NO filled:YES color:claudeColor];

    // Apply selected graph style overlay
    switch (graphStyle) {
        case 1:  // Scanlines
            [self drawScanlines:graphRect];
            break;
        case 3:  // Retro Dots - data-aware version for AI Token view
            [self drawPixelDotsWithDataFromDataSet:cachedTotalData maxValue:maxValue inRect:graphRect color:geminiColor dotSize:2.0];
            [self drawPixelDotsWithDataFromDataSet:cachedClaudeCodexData maxValue:maxValue inRect:graphRect color:codexColor dotSize:2.0];
            [self drawPixelDotsWithDataFromDataSet:[tokenMiner claudeTokenData] maxValue:maxValue inRect:graphRect color:claudeColor dotSize:2.0];
            break;
        default:  // 0 = Normal, 2 = Pixel Grid (already drawn above)
            break;
    }

    NSRect meter = [self rateMeterRectForGraph:graphRect];
    [self drawRateMeter:meter peak:maxValue colors:colors];

    // Draw provider color legend at top-right of graph area
    NSDictionary *legendAttributes = @{
        NSFontAttributeName: [NSFont systemFontOfSize:9],
        NSForegroundColorAttributeName: [appSettings textColor]
    };

    CGFloat legendY = graphSize.height - textRectHeight - 12;
    CGFloat legendX = numSamples - 50;
    CGFloat legendBoxSize = 8;
    CGFloat legendSpacing = 11;

    // Only show legend if there's any data
    if ([tokenMiner totalClaudeTokens] > 0 || [tokenMiner totalCodexTokens] > 0 || [tokenMiner totalGeminiTokens] > 0 || [tokenMiner ollamaAvailable] || [tokenMiner totalHermesTokens] > 0) {
        // Claude legend entry (bottom, since stack is bottom-to-top)
        if ([tokenMiner totalClaudeTokens] > 0) {
            NSRect claudeBox = NSMakeRect(legendX, legendY, legendBoxSize, legendBoxSize);
            [claudeColor set];
            NSRectFill(claudeBox);
            [@"C" drawAtPoint:NSMakePoint(legendX + legendBoxSize + 2, legendY - 1) withAttributes:legendAttributes];
            legendY -= legendSpacing;
        }

        // Codex legend entry
        if ([tokenMiner totalCodexTokens] > 0) {
            NSRect codexBox = NSMakeRect(legendX, legendY, legendBoxSize, legendBoxSize);
            [codexColor set];
            NSRectFill(codexBox);
            [@"X" drawAtPoint:NSMakePoint(legendX + legendBoxSize + 2, legendY - 1) withAttributes:legendAttributes];
            legendY -= legendSpacing;
        }

        // Gemini legend entry
        if ([tokenMiner totalGeminiTokens] > 0) {
            NSRect geminiBox = NSMakeRect(legendX, legendY, legendBoxSize, legendBoxSize);
            [geminiColor set];
            NSRectFill(geminiBox);
            [@"G" drawAtPoint:NSMakePoint(legendX + legendBoxSize + 2, legendY - 1) withAttributes:legendAttributes];
            legendY -= legendSpacing;
        }

        // Ollama legend entry
        if (tokenMiner.ollamaAvailable || tokenMiner.totalOllamaTokens > 0) {
            NSRect ollamaBox = NSMakeRect(legendX, legendY, legendBoxSize, legendBoxSize);
            [ollamaColor set];
            NSRectFill(ollamaBox);
            [@"O" drawAtPoint:NSMakePoint(legendX + legendBoxSize + 2, legendY - 1) withAttributes:legendAttributes];
            legendY -= legendSpacing;
        }

        // Hermes legend entry (top)
        if ([tokenMiner totalHermesTokens] > 0) {
            NSRect hermesBox = NSMakeRect(legendX, legendY, legendBoxSize, legendBoxSize);
            [hermesColor set];
            NSRectFill(hermesBox);
            [@"H" drawAtPoint:NSMakePoint(legendX + legendBoxSize + 2, legendY - 1) withAttributes:legendAttributes];
        }
    }

    // Draw text labels
    NSMutableString *label = [[NSMutableString alloc] init];
    XRGSettings *settings = [XRGSettings sharedSettings];
    XRGAITokensObserver *observer = [XRGAITokensObserver shared];

    // Get user preferences
    BOOL showBreakdown = settings.aiTokensShowBreakdown;
    BOOL aggregateByModel = settings.aiTokensAggregateByModel;
    BOOL aggregateByProvider = settings.aiTokensAggregateByProvider;
    NSInteger dailyBudget = settings.aiTokensDailyBudget;

    [label appendString:[self rateLabel]];

    // Get Observer data
    NSUInteger sessionTotal = observer.sessionTotalTokens;
    NSUInteger dailyTotal = observer.dailyTotalTokens;

    // Get per-provider totals
    UInt64 claudeTotal = [tokenMiner totalClaudeTokens];
    UInt64 codexTotal = [tokenMiner totalCodexTokens];
    UInt64 geminiTotal = [tokenMiner totalGeminiTokens];
    UInt64 hermesTotal = [tokenMiner totalHermesTokens];
    BOOL ollamaAvailable = [tokenMiner ollamaAvailable];

    // Always show per-provider totals for visibility
    if (claudeTotal > 0 || codexTotal > 0 || geminiTotal > 0 || ollamaAvailable || hermesTotal > 0) {
        [label appendString:@"\n─ Providers ─"];

        // Claude (FG1 color = typically green/cyan)
        if (claudeTotal > 0) {
            if (claudeTotal >= 1000000) {
                [label appendFormat:@"\n● Claude: %lluM", claudeTotal / 1000000];
            } else if (claudeTotal >= 1000) {
                [label appendFormat:@"\n● Claude: %lluK", claudeTotal / 1000];
            } else {
                [label appendFormat:@"\n● Claude: %llu", claudeTotal];
            }
        }

        // Codex (FG2 color = typically blue)
        if (codexTotal > 0) {
            if (codexTotal >= 1000000) {
                [label appendFormat:@"\n● Codex: %lluM", codexTotal / 1000000];
            } else if (codexTotal >= 1000) {
                [label appendFormat:@"\n● Codex: %lluK", codexTotal / 1000];
            } else {
                [label appendFormat:@"\n● Codex: %llu", codexTotal];
            }
        }

        // Gemini (FG3 color = typically orange/red)
        if (geminiTotal > 0) {
            if (geminiTotal >= 1000000) {
                [label appendFormat:@"\n● Gemini: %lluM", geminiTotal / 1000000];
            } else if (geminiTotal >= 1000) {
                [label appendFormat:@"\n● Gemini: %lluK", geminiTotal / 1000];
            } else {
                [label appendFormat:@"\n● Gemini: %llu", geminiTotal];
            }
        }

        // Ollama (local inference)
        if (ollamaAvailable) {
            NSString *ollamaStatus = [tokenMiner ollamaStatusString];
            [label appendFormat:@"\n● %@", ollamaStatus];
        }

        // Hermes (agent) — show total, then every model that ran under Hermes.
        // Data comes from ~/.hermes/state.db via the miner (all models, no filter).
        if (hermesTotal > 0) {
            [label appendFormat:@"\n● Hermes: %@", XRGFormatTokenCount(hermesTotal)];

            NSDictionary *hermesModels = [tokenMiner hermesModelTokens];
            if (hermesModels.count > 0) {
                // Sort model names by (input+output) tokens, descending.
                NSArray *modelNames = [hermesModels keysSortedByValueUsingComparator:
                    ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                        UInt64 ta = [a[@"input"] unsignedLongLongValue] + [a[@"output"] unsignedLongLongValue];
                        UInt64 tb = [b[@"input"] unsignedLongLongValue] + [b[@"output"] unsignedLongLongValue];
                        if (ta > tb) return NSOrderedAscending;   // larger first
                        if (ta < tb) return NSOrderedDescending;
                        return NSOrderedSame;
                    }];
                for (NSString *modelName in modelNames) {
                    NSDictionary *counts = hermesModels[modelName];
                    UInt64 modelTotal = [counts[@"input"] unsignedLongLongValue] +
                                        [counts[@"output"] unsignedLongLongValue];
                    if (modelTotal == 0) continue;
                    [label appendFormat:@"\n    %@: %@", modelName, XRGFormatTokenCount(modelTotal)];
                }
            }
        }
    }

    // === TOKEN TOTALS SECTION ===
    UInt64 totalClaudeTokens = [tokenMiner totalClaudeTokens];
    UInt64 totalCodexTokens = [tokenMiner totalCodexTokens];
    UInt64 totalGeminiTokens = [tokenMiner totalGeminiTokens];
    UInt64 totalOllamaTokens = [tokenMiner totalOllamaTokens];
    UInt64 totalHermesTokens = [tokenMiner totalHermesTokens];
    UInt64 grandTotalTokens = totalClaudeTokens + totalCodexTokens + totalGeminiTokens + totalOllamaTokens + totalHermesTokens;

    if (grandTotalTokens > 0) {
        [label appendString:@"\n─ Tokens ─"];

        // Grand total with smart formatting
        if (grandTotalTokens >= 1000000000) {
            [label appendFormat:@"\nTotal: %.2fB", grandTotalTokens / 1000000000.0];
        } else if (grandTotalTokens >= 1000000) {
            [label appendFormat:@"\nTotal: %.2fM", grandTotalTokens / 1000000.0];
        } else if (grandTotalTokens >= 1000) {
            [label appendFormat:@"\nTotal: %.1fK", grandTotalTokens / 1000.0];
        } else {
            [label appendFormat:@"\nTotal: %llu", grandTotalTokens];
        }

        // Per-provider token breakdown
        if (totalClaudeTokens > 0) {
            if (totalClaudeTokens >= 1000000) {
                [label appendFormat:@"\n● C: %.2fM", totalClaudeTokens / 1000000.0];
            } else if (totalClaudeTokens >= 1000) {
                [label appendFormat:@"\n● C: %.1fK", totalClaudeTokens / 1000.0];
            } else {
                [label appendFormat:@"\n● C: %llu", totalClaudeTokens];
            }
        }
        if (totalCodexTokens > 0) {
            if (totalCodexTokens >= 1000000) {
                [label appendFormat:@"\n● X: %.2fM", totalCodexTokens / 1000000.0];
            } else if (totalCodexTokens >= 1000) {
                [label appendFormat:@"\n● X: %.1fK", totalCodexTokens / 1000.0];
            } else {
                [label appendFormat:@"\n● X: %llu", totalCodexTokens];
            }
        }
        if (totalGeminiTokens > 0) {
            if (totalGeminiTokens >= 1000000) {
                [label appendFormat:@"\n● G: %.2fM", totalGeminiTokens / 1000000.0];
            } else if (totalGeminiTokens >= 1000) {
                [label appendFormat:@"\n● G: %.1fK", totalGeminiTokens / 1000.0];
            } else {
                [label appendFormat:@"\n● G: %llu", totalGeminiTokens];
            }
        }
        if (totalOllamaTokens > 0) {
            if (totalOllamaTokens >= 1000000) {
                [label appendFormat:@"\n● O: %.2fM", totalOllamaTokens / 1000000.0];
            } else if (totalOllamaTokens >= 1000) {
                [label appendFormat:@"\n● O: %.1fK", totalOllamaTokens / 1000.0];
            } else {
                [label appendFormat:@"\n● O: %llu", totalOllamaTokens];
            }
        }
        if (totalHermesTokens > 0) {
            if (totalHermesTokens >= 1000000) {
                [label appendFormat:@"\n● H: %.2fM", totalHermesTokens / 1000000.0];
            } else if (totalHermesTokens >= 1000) {
                [label appendFormat:@"\n● H: %.1fK", totalHermesTokens / 1000.0];
            } else {
                [label appendFormat:@"\n● H: %llu", totalHermesTokens];
            }
        }
    }

    // (On-graph "API Cost" section removed per request. Cost data is still
    //  tracked by the miner and shown in the right-click "Cost Intelligence" menu.)

    // Show session totals
    if (sessionTotal >= 1000000) {
        [label appendFormat:@"\nSession: %luM", (unsigned long)(sessionTotal / 1000000)];
    } else if (sessionTotal >= 1000) {
        [label appendFormat:@"\nSession: %luK", (unsigned long)(sessionTotal / 1000)];
    } else {
        [label appendFormat:@"\nSession: %lu", (unsigned long)sessionTotal];
    }

    // Show daily totals with budget if configured
    if (dailyBudget > 0) {
        CGFloat progress = (CGFloat)dailyTotal / (CGFloat)dailyBudget * 100.0;
        if (dailyTotal >= 1000000) {
            [label appendFormat:@"\nDaily: %luM/", (unsigned long)(dailyTotal / 1000000)];
        } else if (dailyTotal >= 1000) {
            [label appendFormat:@"\nDaily: %luK/", (unsigned long)(dailyTotal / 1000)];
        } else {
            [label appendFormat:@"\nDaily: %lu/", (unsigned long)dailyTotal];
        }

        if (dailyBudget >= 1000000) {
            [label appendFormat:@"%ldM (%.0f%%)", (long)(dailyBudget / 1000000), progress];
        } else if (dailyBudget >= 1000) {
            [label appendFormat:@"%ldK (%.0f%%)", (long)(dailyBudget / 1000), progress];
        } else {
            [label appendFormat:@"%ld (%.0f%%)", (long)dailyBudget, progress];
        }
    } else {
        if (dailyTotal >= 1000000) {
            [label appendFormat:@"\nDaily: %luM", (unsigned long)(dailyTotal / 1000000)];
        } else if (dailyTotal >= 1000) {
            [label appendFormat:@"\nDaily: %luK", (unsigned long)(dailyTotal / 1000)];
        } else {
            [label appendFormat:@"\nDaily: %lu", (unsigned long)dailyTotal];
        }
    }

    // Show breakdown if enabled
    if (showBreakdown) {
        if (aggregateByModel) {
            NSDictionary *modelTotals = observer.dailyByModel;

            if (modelTotals.count > 0) {
                [label appendString:@"\n─ By Model ─"];
                for (NSString *model in [modelTotals.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
                    NSUInteger total = [modelTotals[model] unsignedIntegerValue];

                    if (total >= 1000000) {
                        [label appendFormat:@"\n%@: %luM", model, (unsigned long)(total / 1000000)];
                    } else if (total >= 1000) {
                        [label appendFormat:@"\n%@: %luK", model, (unsigned long)(total / 1000)];
                    } else {
                        [label appendFormat:@"\n%@: %lu", model, (unsigned long)total];
                    }
                }
            }
        }

        if (aggregateByProvider) {
            NSDictionary *providerTotals = observer.dailyByProvider;

            if (providerTotals.count > 0) {
                [label appendString:@"\n─ By Provider ─"];
                for (NSString *provider in [providerTotals.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
                    NSUInteger total = [providerTotals[provider] unsignedIntegerValue];

                    if (total >= 1000000) {
                        [label appendFormat:@"\n%@: %luM", provider, (unsigned long)(total / 1000000)];
                    } else if (total >= 1000) {
                        [label appendFormat:@"\n%@: %luK", provider, (unsigned long)(total / 1000)];
                    } else {
                        [label appendFormat:@"\n%@: %lu", provider, (unsigned long)total];
                    }
                }
            }
        }
    }

    [self drawLeftText:label centerText:nil rightText:nil inRect:[self textRectBesideMeter:meter]];
    gc.shouldAntialias = YES;
}

- (void)drawMiniGraph:(NSRect)rect {
    // Mini graph for when the view is very small
    NSGraphicsContext *gc = [NSGraphicsContext currentContext];
    gc.shouldAntialias = [appSettings antiAliasing];

    NSRect graphRect = NSMakeRect(0, 0, numSamples, rect.size.height);

    // Reuse cached dataset to avoid memory allocations
    XRGDataSet *claudeData = [tokenMiner claudeTokenData];
    XRGDataSet *codexData = [tokenMiner codexTokenData];
    XRGDataSet *geminiData = [tokenMiner geminiTokenData];
    XRGDataSet *ollamaData = [tokenMiner ollamaTokenData];
    XRGDataSet *hermesData = [tokenMiner hermesTokenData];

    if (!cachedTotalData || cachedTotalData.numValues != claudeData.numValues) {
        cachedTotalData = [[XRGDataSet alloc] initWithContentsOfOtherDataSet:claudeData];
    } else {
        if (claudeData.values && cachedTotalData.values) {
            memcpy(cachedTotalData.values, claudeData.values, claudeData.numValues * sizeof(CGFloat));
            cachedTotalData.min = claudeData.min;
            cachedTotalData.max = claudeData.max;
            cachedTotalData.sum = claudeData.sum;
            cachedTotalData.currentIndex = claudeData.currentIndex;
        }
    }
    [cachedTotalData addOtherDataSetValues:codexData];
    [cachedTotalData addOtherDataSetValues:geminiData];
    [cachedTotalData addOtherDataSetValues:ollamaData];
    if (hermesData) [cachedTotalData addOtherDataSetValues:hermesData];

    CGFloat maxValue = [cachedTotalData max];
    if (maxValue == 0) maxValue = 1000;

    NSArray<NSColor *> *colors = [self providerColors];
    [self drawGraphWithDataFromDataSet:cachedTotalData maxValue:maxValue inRect:graphRect flipped:NO filled:YES color:colors[0]];
    NSRect meter = [self rateMeterRectForGraph:graphRect];
    [self drawRateMeter:meter peak:maxValue colors:colors];
    [self drawLeftText:[self rateLabel] centerText:nil rightText:nil inRect:[self textRectBesideMeter:meter]];
}

#pragma mark - Context Menu

- (NSMenu *)menuForEvent:(NSEvent *)theEvent {
    NSMenu *myMenu = [[NSMenu alloc] initWithTitle:@"AI Token View"];
    NSMenuItem *tMI;

    XRGSettings *settings = [XRGSettings sharedSettings];
    XRGAITokensObserver *observer = [XRGAITokensObserver shared];

    // Session Statistics Section
    tMI = [[NSMenuItem alloc] initWithTitle:@"Session Statistics" action:@selector(emptyEvent:) keyEquivalent:@""];
    [tMI setEnabled:NO];
    [myMenu addItem:tMI];

    NSUInteger sessionPrompt = observer.sessionPromptTokens;
    NSUInteger sessionCompletion = observer.sessionCompletionTokens;
    NSUInteger sessionTotal = observer.sessionTotalTokens;

    tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"  Prompt: %@ tokens", [self formatNumber:sessionPrompt]] action:@selector(emptyEvent:) keyEquivalent:@""];
    [myMenu addItem:tMI];

    tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"  Completion: %@ tokens", [self formatNumber:sessionCompletion]] action:@selector(emptyEvent:) keyEquivalent:@""];
    [myMenu addItem:tMI];

    tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"  Total: %@ tokens", [self formatNumber:sessionTotal]] action:@selector(emptyEvent:) keyEquivalent:@""];
    [myMenu addItem:tMI];

    [myMenu addItem:[NSMenuItem separatorItem]];

    // Daily Statistics Section
    tMI = [[NSMenuItem alloc] initWithTitle:@"Daily Statistics" action:@selector(emptyEvent:) keyEquivalent:@""];
    [tMI setEnabled:NO];
    [myMenu addItem:tMI];

    NSUInteger dailyTotal = observer.dailyTotalTokens;
    tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"  Total: %@ tokens", [self formatNumber:dailyTotal]] action:@selector(emptyEvent:) keyEquivalent:@""];
    [myMenu addItem:tMI];

    NSInteger dailyBudget = settings.aiTokensDailyBudget;
    if (dailyBudget > 0) {
        CGFloat progress = (CGFloat)dailyTotal / (CGFloat)dailyBudget * 100.0;
        tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"  Budget: %@ / %@ (%1.1f%%)", [self formatNumber:dailyTotal], [self formatNumber:dailyBudget], progress] action:@selector(emptyEvent:) keyEquivalent:@""];
        [myMenu addItem:tMI];
    }

    // Cost Intelligence Section
    double totalCost = [tokenMiner totalCostUSD];
    if (totalCost > 0.001) {
        [myMenu addItem:[NSMenuItem separatorItem]];

        tMI = [[NSMenuItem alloc] initWithTitle:@"Cost Intelligence" action:@selector(emptyEvent:) keyEquivalent:@""];
        [tMI setEnabled:NO];
        [myMenu addItem:tMI];

        tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"  Total Cost: $%.4f", totalCost] action:@selector(emptyEvent:) keyEquivalent:@""];
        [myMenu addItem:tMI];

        double burnRate = [tokenMiner costPerHour];
        if (burnRate > 0.001) {
            tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"  Burn Rate: $%.4f/hr", burnRate] action:@selector(emptyEvent:) keyEquivalent:@""];
            [myMenu addItem:tMI];

            double projectedDaily = [tokenMiner projectedDailyCost];
            tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"  Projected 24hr: $%.4f", projectedDaily] action:@selector(emptyEvent:) keyEquivalent:@""];
            [myMenu addItem:tMI];
        }

        // Per-provider costs
        double claudeCost = [tokenMiner claudeCostUSD];
        double codexCost = [tokenMiner codexCostUSD];
        double geminiCost = [tokenMiner geminiCostUSD];

        if (claudeCost > 0.001) {
            tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"  Claude: $%.4f", claudeCost] action:@selector(emptyEvent:) keyEquivalent:@""];
            [myMenu addItem:tMI];
        }
        if (codexCost > 0.001) {
            tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"  Codex: $%.4f", codexCost] action:@selector(emptyEvent:) keyEquivalent:@""];
            [myMenu addItem:tMI];
        }
        if (geminiCost > 0.001) {
            tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"  Gemini: $%.4f", geminiCost] action:@selector(emptyEvent:) keyEquivalent:@""];
            [myMenu addItem:tMI];
        }
    }

    // Ollama Status Section
    if ([tokenMiner ollamaAvailable]) {
        [myMenu addItem:[NSMenuItem separatorItem]];

        tMI = [[NSMenuItem alloc] initWithTitle:@"Ollama Local Inference" action:@selector(emptyEvent:) keyEquivalent:@""];
        [tMI setEnabled:NO];
        [myMenu addItem:tMI];

        NSString *ollamaStatus = [tokenMiner ollamaStatusString];
        tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"  %@", ollamaStatus] action:@selector(emptyEvent:) keyEquivalent:@""];
        [myMenu addItem:tMI];

        // Show running models if any
        NSArray *runningModels = [tokenMiner ollamaRunningModels];
        if (runningModels.count > 0) {
            tMI = [[NSMenuItem alloc] initWithTitle:@"  Running Models:" action:@selector(emptyEvent:) keyEquivalent:@""];
            [tMI setEnabled:NO];
            [myMenu addItem:tMI];

            for (NSString *model in runningModels) {
                tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"    %@", model] action:@selector(emptyEvent:) keyEquivalent:@""];
                [myMenu addItem:tMI];
            }
        }
    }

    // Model Breakdown (if enabled)
    if (settings.aiTokensAggregateByModel) {
        NSDictionary *modelTotals = observer.dailyByModel;
        if (modelTotals.count > 0) {
            [myMenu addItem:[NSMenuItem separatorItem]];

            tMI = [[NSMenuItem alloc] initWithTitle:@"By Model" action:@selector(emptyEvent:) keyEquivalent:@""];
            [tMI setEnabled:NO];
            [myMenu addItem:tMI];

            for (NSString *model in [modelTotals.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
                NSUInteger total = [modelTotals[model] unsignedIntegerValue];
                tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"  %@: %@ tokens", model, [self formatNumber:total]] action:@selector(emptyEvent:) keyEquivalent:@""];
                [myMenu addItem:tMI];
            }
        }
    }

    // Provider Breakdown (if enabled)
    if (settings.aiTokensAggregateByProvider) {
        NSDictionary *providerTotals = observer.dailyByProvider;
        if (providerTotals.count > 0) {
            [myMenu addItem:[NSMenuItem separatorItem]];

            tMI = [[NSMenuItem alloc] initWithTitle:@"By Provider" action:@selector(emptyEvent:) keyEquivalent:@""];
            [tMI setEnabled:NO];
            [myMenu addItem:tMI];

            for (NSString *provider in [providerTotals.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
                NSUInteger total = [providerTotals[provider] unsignedIntegerValue];
                tMI = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"  %@: %@ tokens", provider, [self formatNumber:total]] action:@selector(emptyEvent:) keyEquivalent:@""];
                [myMenu addItem:tMI];
            }
        }
    }

    // Actions Section
    [myMenu addItem:[NSMenuItem separatorItem]];

    tMI = [[NSMenuItem alloc] initWithTitle:@"Reset Daily Counters" action:@selector(resetDailyCounters:) keyEquivalent:@""];
    [myMenu addItem:tMI];

    tMI = [[NSMenuItem alloc] initWithTitle:@"Open Database Location..." action:@selector(openDatabaseLocation:) keyEquivalent:@""];
    [myMenu addItem:tMI];

    return myMenu;
}

- (void)emptyEvent:(NSEvent *)theEvent {
    // Informational menu items - no action needed
}

- (void)resetDailyCounters:(NSEvent *)theEvent {
    XRGAITokensObserver *observer = [XRGAITokensObserver shared];
    [observer resetDaily];
}

- (void)openDatabaseLocation:(NSEvent *)theEvent {
    NSString *dbPath = [@"~/.claude/monitoring" stringByExpandingTildeInPath];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:dbPath]];
}

- (NSString *)formatNumber:(NSUInteger)number {
    if (number >= 1000000) {
        return [NSString stringWithFormat:@"%1.1fM", (float)number / 1000000.0f];
    } else if (number >= 1000) {
        return [NSString stringWithFormat:@"%1.1fK", (float)number / 1000.0f];
    } else {
        return [NSString stringWithFormat:@"%lu", (unsigned long)number];
    }
}

@end
