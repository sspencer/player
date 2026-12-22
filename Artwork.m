#import "Player.h"
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

// Music keeps the picture embedded in a file, often 300 pixels or less. Covers
// this wide already fill a display.
static const size_t largeCover = 1000;
static const NSUInteger maxDownload = 12 * 1024 * 1024;
enum { grid = 16 };

static CGImageRef decode(NSData *data) CF_RETURNS_RETAINED {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
    if (source) CFRelease(source);
    return image;
}

static size_t coverWidth(NSData *data) {
    CGImageRef image = decode(data);
    size_t width = image ? CGImageGetWidth(image) : 0;
    CGImageRelease(image);
    return width;
}

// Reduce a cover to a small gray grid with zero mean and unit length, so the
// product of two grids ignores differences in brightness, contrast, and tint.
static BOOL sketch(NSData *data, double *out) {
    CGImageRef image = decode(data);
    if (!image) return NO;
    uint8_t pixels[grid*grid] = {0};
    CGColorSpaceRef gray = CGColorSpaceCreateWithName(kCGColorSpaceGenericGrayGamma2_2);
    CGContextRef context = CGBitmapContextCreate(pixels, grid, grid, 8, grid, gray, (CGBitmapInfo)kCGImageAlphaNone);
    CGColorSpaceRelease(gray);
    if (context) {
        CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
        CGContextDrawImage(context, CGRectMake(0, 0, grid, grid), image);
        CGContextRelease(context);
    }
    CGImageRelease(image);
    double mean = 0, length = 0;
    for (int i=0; i<grid*grid; i++) mean += pixels[i] / (double)(grid*grid);
    for (int i=0; i<grid*grid; i++) { out[i] = pixels[i] - mean; length += out[i]*out[i]; }
    if (length < 1) return NO;
    for (int i=0; i<grid*grid; i++) out[i] /= sqrt(length);
    return YES;
}

static NSString *without(NSString *text, NSString *pattern) {
    return [text stringByReplacingOccurrencesOfString:pattern withString:@" "
        options:NSRegularExpressionSearch|NSCaseInsensitiveSearch range:NSMakeRange(0, text.length)];
}

// Drop edition notes such as "(Remastered)", which vary between releases.
static NSString *title(NSString *album) {
    return without(album, @"\\s*[(\\[].*?[)\\]]");
}

static BOOL sameTitle(NSString *a, NSString *b) {
    NSString *(^plain)(NSString *) = ^(NSString *text) {
        text = [title(text) stringByFoldingWithOptions:NSCaseInsensitiveSearch|NSDiacriticInsensitiveSearch locale:nil];
        return [without(text, @"[^\\p{L}\\p{N}]+") stringByReplacingOccurrencesOfString:@" " withString:@""];
    };
    a = plain(a);
    b = plain(b);
    return a.length && b.length && ([a hasPrefix:b] || [b hasPrefix:a]);
}

NSArray<NSDictionary *> *catalogEntries(id reply) {
    if (reply == NSNull.null) return nil;
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:reply options:0 error:nil];
    if (![json isKindOfClass:NSDictionary.class] || ![json[@"results"] isKindOfClass:NSArray.class]) return nil;
    NSMutableArray *entries = [NSMutableArray array];
    for (id entry in json[@"results"])
        if ([entry isKindOfClass:NSDictionary.class]) [entries addObject:entry];
    return entries;
}

NSURL *coverURL(id link) {
    NSURL *url = [link isKindOfClass:NSString.class] ? [NSURL URLWithString:link] : nil;
    return [url.scheme isEqual:@"https"] && [url.host hasSuffix:@".mzstatic.com"] ? url : nil;
}

@implementation CoverFinder {
    NSURLSession *_session;
    NSCache *_found;
    NSTimeInterval _retry;
}

- (instancetype)init {
    if ((self = [super init])) {
        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.URLCache = nil;
        config.HTTPMaximumConnectionsPerHost = 10;
        _session = [NSURLSession sessionWithConfiguration:config];
        _found = [NSCache new];
        _found.totalCostLimit = 16 * 1024 * 1024;
        _found.countLimit = 1000;
    }
    return self;
}

- (NSArray *)download:(NSArray<NSURL *> *)urls until:(NSTimeInterval)deadline {
    NSMutableArray *replies = [NSMutableArray array];
    for (NSUInteger i=0; i<urls.count; i++) [replies addObject:NSNull.null];
    NSMutableArray *tasks = [NSMutableArray array];
    dispatch_group_t group = dispatch_group_create();
    for (NSUInteger i=0; i<urls.count; i++) {
        dispatch_group_enter(group);
        NSURLSessionTask *task = [_session dataTaskWithURL:urls[i]
            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (!error && ((NSHTTPURLResponse *)response).statusCode == 200 && data.length <= maxDownload)
                @synchronized (replies) { replies[i] = data; }
            dispatch_group_leave(group);
        }];
        [tasks addObject:task];
        [task resume];
    }
    NSTimeInterval left = MAX(0, deadline - NSProcessInfo.processInfo.systemUptime);
    if (dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(left*NSEC_PER_SEC))))
        [tasks makeObjectsPerformSelector:@selector(cancel)];
    @synchronized (replies) { return [replies copy]; }
}

- (NSData *)larger:(NSData *)image key:(uint64_t)key artist:(NSString *)artist album:(NSString *)album
              ids:(NSString *)ids {
    id known = [_found objectForKey:@(key)];
    if (known) return known == NSNull.null ? nil : known;
    size_t width = coverWidth(image);
    double original[grid*grid];
    if (!width || width >= largeCover || !sketch(image, original)) return nil;
    // The page gives up on a cover after four seconds. Without a connection,
    // don't hold up every song.
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime, deadline = now + 3;
    if (now < _retry) return nil;
    _retry = now + 60;

    NSString *term = [NSString stringWithFormat:@"%@ %@",
        without(artist, @"\\s+(feat|ft|featuring)\\b.*$"), title(album)];
    NSURLComponents *search = [NSURLComponents componentsWithString:@"https://itunes.apple.com/search"];
    search.queryItems = @[[NSURLQueryItem queryItemWithName:@"term" value:without(term, @"[^\\p{L}\\p{M}\\p{N}'’]+")],
        [NSURLQueryItem queryItemWithName:@"entity" value:@"album"],
        [NSURLQueryItem queryItemWithName:@"limit" value:@"10"]];
    NSMutableArray *queries = [NSMutableArray arrayWithObject:search.URL];
    if (ids.length) [queries addObject:[NSURL URLWithString:[@"https://itunes.apple.com/lookup?id=" stringByAppendingString:ids]]];
    NSMutableArray *results = [NSMutableArray array];
    for (id reply in [self download:queries until:deadline]) {
        NSArray *entries = catalogEntries(reply);
        if (!entries) return nil;
        [results addObjectsFromArray:entries];
    }
    NSMutableArray *urls = [NSMutableArray array], *names = [NSMutableArray array];
    for (NSDictionary *result in results) {
        NSURL *url = coverURL(result[@"artworkUrl100"]);
        NSString *name = result[@"collectionName"];
        if (!url || ![name isKindOfClass:NSString.class]) continue;
        [urls addObject:url];
        [names addObject:name];
    }

    // A search can return other albums, so accept only the same picture. Small
    // differences are allowed between scans when the title agrees too.
    NSArray *small = [self download:urls until:deadline];
    double best = 0;
    NSURL *match = nil;
    for (NSUInteger i=0; i<small.count; i++) {
        double candidate[grid*grid], score = 0;
        if (small[i] == NSNull.null) return nil;
        if (!sketch(small[i], candidate)) continue;
        for (int j=0; j<grid*grid; j++) score += original[j]*candidate[j];
        if (score > best && score >= (sameTitle(album, names[i]) ? 0.7 : 0.9)) {
            best = score;
            match = urls[i];
        }
    }
    NSData *large = nil;
    if (match) {
        NSString *link = [match.absoluteString stringByReplacingOccurrencesOfString:@"/100x100bb." withString:@"/1200x1200bb."];
        large = [self download:@[[NSURL URLWithString:link]] until:deadline][0];
        if ((id)large == NSNull.null) return nil;
        if (coverWidth(large) <= width) large = nil;
    }
    _retry = 0;
    [_found setObject:large ?: (id)NSNull.null forKey:@(key) cost:large.length];
    return large;
}
@end
