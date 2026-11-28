// Render controlled rate samples with the actual XRG module, graph and AppKit
// compositor. This is a renderer regression; it does not measure live usage.
// Run Tools/verify_ai_token_meter.sh with a native Release build's DerivedData path.

#import "XRGGraphWindow.h"
#import "XRGAITokenView.h"

static void setPreferences(BOOL showRate) {
    [[NSUserDefaults standardUserDefaults] setVolatileDomain:@{@"checkForUpdates": @NO,
        @"showAITokenGraph": @YES, @"aiTokensShowRate": @(showRate), @"aiTokensTrackingEnabled": @NO}
        forName:NSArgumentDomain];
}

static NSBitmapImageRep *frameForRate(XRGAITokenView *view, double rate) {
    XRGAITokenMiner *miner = [view valueForKey:@"tokenMiner"];
    // Set exactly the values that the sampling tick would publish. Do not
    // start the event loop, query any providers or read operators' transcripts.
    [miner setValue:@(rate) forKey:@"currentCodexRate"];
    [[miner codexTokenData] setNextValue:rate];
    NSBitmapImageRep *image = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:image];
    return image;
}

static double distance(NSColor *a, NSColor *b) {
    a = [a colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    b = [b colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    return MAX(fabs(a.redComponent - b.redComponent), MAX(fabs(a.greenComponent - b.greenComponent),
                                                          fabs(a.blueComponent - b.blueComponent)));
}

static NSInteger differentRows(NSBitmapImageRep *a, NSInteger ax, NSBitmapImageRep *b, NSInteger bx) {
    NSInteger rows = 0;
    for (NSInteger y = 0; y < a.pixelsHigh; y++) {
        if (distance([a colorAtX:ax y:y], [b colorAtX:bx y:y]) > 0.025) rows++;
    }
    return rows;
}

static BOOL checkLayout(XRGAITokenView *view, CGFloat height) {
    NSSize size = NSMakeSize(150, height);
    [view setFrameSize:size];
    [view setGraphSize:size];
    NSBitmapImageRep *idle = frameForRate(view, 0);
    if (![view.leftLabel.stringValue hasPrefix:@"AI Tokens  0 tok/s"]) return NO;
    NSBitmapImageRep *peak = frameForRate(view, 50000);
    if (![view.leftLabel.stringValue hasPrefix:@"AI Tokens  50.0K tok/s"]) return NO;
    NSBitmapImageRep *small = frameForRate(view, 0.1);
    if (![view.leftLabel.stringValue hasPrefix:@"AI Tokens  0.1 tok/s"]) return NO;
    NSBitmapImageRep *after = frameForRate(view, 0);

    CGFloat scale = idle.pixelsWide / size.width;
    NSInteger meterX = floor(136 * scale);
    NSInteger outsideX = floor(146 * scale);
    NSInteger trackRows = differentRows(idle, meterX, idle, outsideX);
    NSInteger peakRows = differentRows(idle, meterX, peak, meterX);
    NSInteger smallRows = differentRows(idle, meterX, small, meterX);
    NSInteger afterRows = differentRows(idle, meterX, after, meterX);
    printf("%.0f pt view: idle track %ld px, peak %ld px, small %ld px, idle again %ld px\n",
           height, (long)trackRows, (long)peakRows, (long)smallRows, (long)afterRows);
    return trackRows >= idle.pixelsHigh * 0.75 && peakRows == trackRows &&
           smallRows >= 1 && smallRows <= ceil(scale) && afterRows == 0;
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        setPreferences(YES);
        XRGGraphWindow *window = [[XRGGraphWindow alloc] initWithContentRect:NSMakeRect(0, 0, 150, 184)
            styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        XRGAITokenView *view = [[XRGAITokenView alloc] initWithFrame:NSMakeRect(0, 0, 150, 184)];
        [view setValue:[[XRGAITokenMiner alloc] initWithMonitoringEnabled:NO] forKey:@"tokenMiner"];
        [window.contentView addSubview:view];
        [view awakeFromNib];
        if (!checkLayout(view, 184) || !checkLayout(view, 18)) return 1;
        setPreferences(NO);
        frameForRate(view, 0);
        if (![view.leftLabel.stringValue isEqualToString:@"AI Tokens"]) return 1;
        return 0;
    }
}
