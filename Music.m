#import "Player.h"
#import <poll.h>

static const unsigned char workerScript[] = {
#embed "scripts/worker.js"
};
static const unsigned char musicScript[] = {
#embed "scripts/music.js"
};
static const unsigned char volumeScript[] = {
#embed "scripts/volume.js"
};
static const unsigned char artworkScript[] = {
#embed "scripts/artwork.js"
};

static const unsigned char thumbnailScript[] = {
#embed "scripts/thumbnail.js"
};

static NSString *imageType(NSData *image) {
    if (image.length < 12) return nil;
    const unsigned char *p = image.bytes;
    if (!memcmp(p, "\xff\xd8\xff", 3)) return @"image/jpeg";
    if (!memcmp(p, "\x89PNG\r\n\x1a\n", 8)) return @"image/png";
    if (!memcmp(p, "GIF8", 4)) return @"image/gif";
    if (!memcmp(p, "RIFF", 4) && !memcmp(p+8, "WEBP", 4)) return @"image/webp";
    return nil;
}

static NSString *text(const unsigned char *bytes, NSUInteger size) {
    return [[NSString alloc] initWithBytes:bytes length:size encoding:NSUTF8StringEncoding];
}

// One osascript process that answers requests over pipes until it is retired.
@interface Worker : NSObject
@property(nonatomic, readonly) BOOL alive;
@property(nonatomic, readonly) NSUInteger uses;
@property(nonatomic) NSTimeInterval idleSince;
@end

@implementation Worker {
    NSTask *_task;
    NSFileHandle *_input, *_output;
    NSMutableData *_buffer;
    BOOL _alive;
}

- (instancetype)initWithScript:(NSString *)script environment:(NSDictionary *)environment {
    if (!(self = [super init])) return nil;
    _task = [NSTask new];
    _task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
    _task.arguments = @[@"-l", @"JavaScript", @"-e", script];
    _task.environment = environment;
    NSPipe *input = [NSPipe pipe], *output = [NSPipe pipe];
    _task.standardInput = input;
    _task.standardOutput = output;
    NSError *error = nil;
    if (![_task launchAndReturnError:&error]) {
        NSLog(@"osascript: %@", error.localizedDescription);
        return nil;
    }
    _input = input.fileHandleForWriting;
    _output = output.fileHandleForReading;
    _buffer = [NSMutableData data];
    _alive = YES;
    return self;
}

- (void)dealloc {
    [self stop];
}

- (BOOL)alive {
    return _alive && _task.running;
}

// Closing the input lets the script exit. Terminate it too in case it is stuck.
- (void)stop {
    if (!_alive) return;
    _alive = NO;
    [_input closeAndReturnError:nil];
    if (_task.running) [_task terminate];
}

- (BOOL)fill:(NSDate *)deadline {
    int ms = (int)(deadline.timeIntervalSinceNow * 1000);
    if (ms <= 0) return NO;
    struct pollfd ready = {.fd = _output.fileDescriptor, .events = POLLIN};
    int n = poll(&ready, 1, ms);
    if (n < 0 && errno == EINTR) return YES;
    if (n <= 0) return NO;
    NSUInteger used = _buffer.length;
    _buffer.length = used + 65536;
    ssize_t got = read(_output.fileDescriptor, (char *)_buffer.mutableBytes + used, 65536);
    _buffer.length = used + (got > 0 ? got : 0);
    return got > 0 || (got < 0 && errno == EINTR);
}

- (NSData *)fail {
    [self stop];
    return nil;
}

// Returns nil when the script throws. A broken or slow worker is stopped.
- (NSData *)call:(NSString *)request limit:(NSUInteger)limit {
    if (!self.alive) return [self fail];
    _uses++;
    NSData *line = [request dataUsingEncoding:NSUTF8StringEncoding];
    const char *bytes = line.bytes;
    for (NSUInteger left = line.length; left;) {
        ssize_t n = write(_input.fileDescriptor, bytes + line.length - left, left);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return [self fail];
        left -= n;
    }
    // Apple Events to a busy Music time out after two minutes.
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:150];
    NSData *newline = [@"\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange end;
    while ((end = [_buffer rangeOfData:newline options:0 range:NSMakeRange(0, _buffer.length)]).location == NSNotFound)
        if (_buffer.length > 32 || ![self fill:deadline]) return [self fail];
    NSString *header = [[NSString alloc] initWithBytes:_buffer.bytes length:end.location
                                              encoding:NSASCIIStringEncoding];
    if ([header isEqual:@"error 0"]) {
        _buffer = [NSMutableData data];
        return nil;
    }
    if (![header hasPrefix:@"ok "]) return [self fail];
    NSString *digits = [header substringFromIndex:3];
    if (!digits.length || digits.length > 10 ||
        strspn(digits.UTF8String, "0123456789") != digits.length) return [self fail];
    NSUInteger length = (NSUInteger)digits.longLongValue;
    if (length > limit) return [self fail];
    while (_buffer.length < NSMaxRange(end) + length)
        if (![self fill:deadline]) return [self fail];
    NSData *reply = [_buffer subdataWithRange:NSMakeRange(NSMaxRange(end), length)];
    // Start a new buffer. Emptying this one would keep its capacity after a large reply.
    _buffer = [NSMutableData data];
    return reply;
}
@end

@implementation ScriptPool {
    NSString *_script;
    NSDictionary *_environment;
    NSUInteger _size, _uses, _count;
    NSTimeInterval _idleLimit;
    NSMutableArray<Worker *> *_idle;
}

- (instancetype)initWithHandlers:(NSDictionary<NSString *, NSString *> *)handlers
                     environment:(NSDictionary *)environment size:(NSUInteger)size uses:(NSUInteger)uses
                            idle:(NSTimeInterval)idle {
    if ((self = [super init])) {
        // Each handler keeps its own scope, so every script can define run().
        NSMutableString *script = [@"var handlers = {};\n" mutableCopy];
        for (NSString *name in handlers)
            [script appendFormat:@"handlers[\"%@\"] = (function () {\n%@\nreturn run;\n})();\n", name, handlers[name]];
        [script appendString:text(workerScript, sizeof workerScript)];
        _script = script;
        _environment = environment;
        _size = size;
        _uses = uses;
        _idleLimit = idle;
        _idle = [NSMutableArray array];
    }
    return self;
}

// Reuse an idle worker or start one. When all pooled workers are busy, a
// temporary worker answers this request alone, so a slow album lookup never
// holds up a skip.
- (NSData *)call:(NSString *)handler action:(NSString *)action value:(NSInteger)value limit:(NSUInteger)limit {
    Worker *worker = nil;
    BOOL pooled = NO;
    @synchronized (self) {
        while ((worker = _idle.lastObject)) {
            [_idle removeLastObject];
            // Replace a worker that died between requests.
            if (worker.alive) break;
            _count--;
        }
        if (worker || _count < _size) pooled = YES;
        if (pooled && !worker) _count++;
    }
    if (!worker) worker = [[Worker alloc] initWithScript:_script environment:_environment];
    NSString *request = [NSString stringWithFormat:@"%@\t%@\t%ld\n", handler, action, (long)value];
    NSData *reply = [worker call:request limit:limit];
    @synchronized (self) {
        // Retire workers periodically. JavaScriptCore memory grows slowly.
        if (pooled && worker.alive && worker.uses < _uses) {
            worker.idleSince = NSProcessInfo.processInfo.systemUptime;
            [_idle addObject:worker];
            // The newest worker is reused first, so extras from a burst age at the front.
            while (worker.idleSince - _idle.firstObject.idleSince > _idleLimit) {
                [_idle.firstObject stop];
                [_idle removeObjectAtIndex:0];
                _count--;
            }
        } else {
            if (pooled) _count--;
            [worker stop];
        }
    }
    return reply;
}
@end

// The Mac's output volume, not Music's own.
static BOOL systemVolume(NSString *action) {
    return [action hasPrefix:@"volume"] || [action isEqual:@"mute"];
}

static uint64_t fingerprint(NSData *data) {
    const uint8_t *bytes = data.bytes;
    uint64_t hash = UINT64_C(14695981039346656037);
    for (NSUInteger i = 0; i < data.length; i++)
        hash = (hash ^ bytes[i]) * UINT64_C(1099511628211);
    return hash;
}

@implementation Music {
    uint64_t _lastImage;
    NSData *_lastAlbum;
    NSObject *_controls, *_volumeControls, *_libraryLock;
    NSArray *_tracks, *_playlists;
    NSTimeInterval _expires;
    NSCache *_thumbnails;
    ScriptPool *_scripts;
}

- (instancetype)init {
    if ((self = [super init])) {
        _controls = [NSObject new];
        _volumeControls = [NSObject new];
        _libraryLock = [NSObject new];
        _covers = [CoverFinder new];
        _thumbnails = [NSCache new];
        _thumbnails.totalCostLimit = 8 * 1024 * 1024;
        NSMutableDictionary *env = NSProcessInfo.processInfo.environment.mutableCopy;
        [env removeObjectsForKeys:@[@"PLAYER_TOKEN", @"PLAYER_TLS_PASSWORD"]];
        _scripts = [[ScriptPool alloc] initWithHandlers:@{
            @"music":text(musicScript, sizeof musicScript),
            @"volume":text(volumeScript, sizeof volumeScript),
            @"artwork":text(artworkScript, sizeof artworkScript),
            @"thumbnail":text(thumbnailScript, sizeof thumbnailScript)}
            environment:env size:4 uses:200 idle:60];
    }
    return self;
}

- (NSData *)run:(NSString *)action value:(NSInteger)value {
    BOOL cover = [@[@"artwork", @"thumbnail"] containsObject:action];
    NSString *handler = cover ? action : systemVolume(action) ? @"volume" : @"music";
    NSUInteger limit = [action isEqual:@"library"] ? 64 * 1024 * 1024 :
                       [action isEqual:@"artwork"] ? 12 * 1024 * 1024 : 256 * 1024;
    return [_scripts call:handler action:action value:value limit:limit];
}

- (NSDictionary *)query:(NSString *)action value:(NSInteger)value {
    NSData *data;
    if ([@[@"events", @"album", @"lyrics", @"playlists", @"info", @"now", @"volume"] containsObject:action]) {
        data = [self run:action value:value];
    } else {
        // Keep read-modify-write operations like volume changes in order. The Mac's
        // volume has its own lock so it responds while Music builds an album queue.
        @synchronized (systemVolume(action) ? _volumeControls : _controls) { data = [self run:action value:value]; }
    }
    id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    return [json isKindOfClass:NSDictionary.class] ? json : nil;
}

// Cache only on the Mac. Reuse one library read across successive keystrokes.
- (BOOL)loadLibraryTracks:(NSArray **)tracks playlists:(NSArray **)playlists {
    @synchronized (_libraryLock) {
        if (!_tracks || NSProcessInfo.processInfo.systemUptime >= _expires) {
            NSData *raw = [self run:@"library" value:0];
            NSDictionary *index = raw ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
            _tracks = index[@"tracks"];
            _playlists = [index[@"playlists"] isKindOfClass:NSArray.class] ? index[@"playlists"] : @[];
            _expires = NSProcessInfo.processInfo.systemUptime + 60;
            __weak Music *weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 61*NSEC_PER_SEC),
                dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ [weakSelf releaseLibrary]; });
        }
        if (!_tracks) return NO;
        *tracks = _tracks;
        *playlists = _playlists ?: @[];
        return YES;
    }
}

// A large library takes megabytes, so keep it only while searches can use it.
- (void)releaseLibrary {
    @synchronized (_libraryLock) {
        if (NSProcessInfo.processInfo.systemUptime >= _expires) { _tracks = nil; _playlists = nil; }
    }
}

static NSArray<NSString *> *searchWords(NSString *text) {
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    for (NSString *part in [text componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet])
        if (part.length) [words addObject:part];
    return words;
}

static BOOL matchesWords(NSArray<NSString *> *words, NSArray *fields) {
    NSStringCompareOptions opts = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch;
    for (NSString *word in words) {
        BOOL found = NO;
        for (id value in fields) {
            if ([value isKindOfClass:NSString.class] && [value rangeOfString:word options:opts].location != NSNotFound) {
                found = YES;
                break;
            }
        }
        if (!found) return NO;
    }
    return YES;
}

static NSString *safeArtwork(id value) {
    if (![value isKindOfClass:NSString.class]) return @"";
    NSURL *url = [NSURL URLWithString:value];
    return [url.scheme isEqual:@"https"] && [url.host hasSuffix:@".mzstatic.com"] ? value : @"";
}

- (NSDictionary *)search:(NSString *)text album:(NSInteger)album {
    NSArray *tracks = nil, *playlists = nil;
    if (![self loadLibraryTracks:&tracks playlists:&playlists]) return nil;
    NSDictionary *anchor = nil;
    if (album) {
        for (NSDictionary *t in tracks) {
            if ([t[@"id"] integerValue] == album) { anchor = t; break; }
        }
        if (![anchor[@"album"] length]) return @{@"tracks":@[]};
    }
    NSMutableArray *matches = [NSMutableArray array];
    if (album) {
        for (NSDictionary *t in tracks) {
            if ([t[@"album"] isEqual:anchor[@"album"]] &&
                [t[@"albumArtist"] isEqual:anchor[@"albumArtist"]]) [matches addObject:t];
        }
        return @{@"tracks":matches};
    }
    NSArray<NSString *> *words = searchWords(text);
    for (NSDictionary *t in tracks) {
        if (matchesWords(words, @[t[@"name"] ?: @"", t[@"artist"] ?: @"",
                                  t[@"album"] ?: @"", t[@"albumArtist"] ?: @""]))
            [matches addObject:t];
    }
    NSMutableArray *matchedLists = [NSMutableArray array];
    for (NSDictionary *p in playlists) {
        if (matchesWords(words, @[p[@"name"] ?: @""])) [matchedLists addObject:p];
    }
    return @{@"tracks":matches, @"playlists":matchedLists};
}

- (NSDictionary *)catalogSearch:(NSString *)text album:(NSInteger)album {
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 4;
    if (album) {
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://itunes.apple.com/lookup?id=%ld&entity=song&limit=200", (long)album]];
        id reply = [_covers download:@[url] until:deadline][0];
        if (reply == NSNull.null) return nil;
        NSDictionary *parsed = [NSJSONSerialization JSONObjectWithData:reply options:0 error:nil];
        if (![parsed isKindOfClass:NSDictionary.class] || ![parsed[@"results"] isKindOfClass:NSArray.class]) return nil;
        NSMutableArray *songs = [NSMutableArray array];
        for (NSDictionary *r in parsed[@"results"]) {
            if (![r isKindOfClass:NSDictionary.class] || ![r[@"kind"] isEqual:@"song"]) continue;
            if (![r[@"trackId"] isKindOfClass:NSNumber.class] || ![r[@"trackName"] isKindOfClass:NSString.class]) continue;
            [songs addObject:@{
                @"id":r[@"trackId"], @"name":r[@"trackName"],
                @"artist":[r[@"artistName"] isKindOfClass:NSString.class] ? r[@"artistName"] : @"",
                @"album":[r[@"collectionName"] isKindOfClass:NSString.class] ? r[@"collectionName"] : @"",
                @"albumId":[r[@"collectionId"] isKindOfClass:NSNumber.class] ? r[@"collectionId"] : @(album),
                @"duration":@([r[@"trackTimeMillis"] doubleValue] / 1000.0),
                @"disc":@([r[@"discNumber"] integerValue]), @"number":@([r[@"trackNumber"] integerValue]),
                @"artwork":safeArtwork(r[@"artworkUrl100"])}];
        }
        [songs sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSInteger d = [a[@"disc"] integerValue] - [b[@"disc"] integerValue];
            return d ? (d < 0 ? NSOrderedAscending : NSOrderedDescending)
                     : ([a[@"number"] integerValue] < [b[@"number"] integerValue] ? NSOrderedAscending :
                        [a[@"number"] integerValue] > [b[@"number"] integerValue] ? NSOrderedDescending : NSOrderedSame);
        }];
        return @{@"songs":songs};
    }
    NSArray *entities = @[@[@"song", @"15"], @[@"album", @"10"], @[@"musicArtist", @"6"]];
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (NSArray *spec in entities) {
        NSURLComponents *c = [NSURLComponents componentsWithString:@"https://itunes.apple.com/search"];
        c.queryItems = @[
            [NSURLQueryItem queryItemWithName:@"term" value:text],
            [NSURLQueryItem queryItemWithName:@"media" value:@"music"],
            [NSURLQueryItem queryItemWithName:@"entity" value:spec[0]],
            [NSURLQueryItem queryItemWithName:@"limit" value:spec[1]]];
        [urls addObject:c.URL];
    }
    NSArray *replies = [_covers download:urls until:deadline];
    NSMutableArray *songs = [NSMutableArray array], *albums = [NSMutableArray array], *artists = [NSMutableArray array];
    BOOL anyOk = NO;
    for (NSUInteger i = 0; i < replies.count; i++) {
        if (replies[i] == NSNull.null) continue;
        NSDictionary *parsed = [NSJSONSerialization JSONObjectWithData:replies[i] options:0 error:nil];
        if (![parsed isKindOfClass:NSDictionary.class] || ![parsed[@"results"] isKindOfClass:NSArray.class]) continue;
        anyOk = YES;
        for (NSDictionary *r in parsed[@"results"]) {
            if (![r isKindOfClass:NSDictionary.class]) continue;
            if (i == 0 && [r[@"trackId"] isKindOfClass:NSNumber.class] && [r[@"trackName"] isKindOfClass:NSString.class]) {
                [songs addObject:@{
                    @"id":r[@"trackId"], @"name":r[@"trackName"],
                    @"artist":[r[@"artistName"] isKindOfClass:NSString.class] ? r[@"artistName"] : @"",
                    @"album":[r[@"collectionName"] isKindOfClass:NSString.class] ? r[@"collectionName"] : @"",
                    @"albumId":[r[@"collectionId"] isKindOfClass:NSNumber.class] ? r[@"collectionId"] : @0,
                    @"duration":@([r[@"trackTimeMillis"] doubleValue] / 1000.0),
                    @"artwork":safeArtwork(r[@"artworkUrl100"])}];
            } else if (i == 1 && [r[@"collectionId"] isKindOfClass:NSNumber.class] && [r[@"collectionName"] isKindOfClass:NSString.class]) {
                [albums addObject:@{
                    @"id":r[@"collectionId"], @"name":r[@"collectionName"],
                    @"artist":[r[@"artistName"] isKindOfClass:NSString.class] ? r[@"artistName"] : @"",
                    @"count":@([r[@"trackCount"] integerValue]),
                    @"artwork":safeArtwork(r[@"artworkUrl100"])}];
            } else if (i == 2 && [r[@"artistId"] isKindOfClass:NSNumber.class] && [r[@"artistName"] isKindOfClass:NSString.class]) {
                [artists addObject:@{
                    @"id":r[@"artistId"], @"name":r[@"artistName"],
                    @"genre":[r[@"primaryGenreName"] isKindOfClass:NSString.class] ? r[@"primaryGenreName"] : @""}];
            }
        }
    }
    return anyOk ? @{@"songs":songs, @"albums":albums, @"artists":artists} : nil;
}

- (NSData *)thumbnail:(NSInteger)track {
    NSData *image = [_thumbnails objectForKey:@(track)];
    if (image) return image;
    // Load one at a time so a page of search results leaves workers for controls.
    @synchronized (_thumbnails) {
        image = [_thumbnails objectForKey:@(track)];
        if (image) return image;
        image = [self run:@"thumbnail" value:track];
        if (![imageType(image) isEqual:@"image/jpeg"]) return nil;
        [_thumbnails setObject:image forKey:@(track) cost:image.length];
        return image;
    }
}

- (NSData *)artwork:(NSString *)query contentType:(NSString **)mime {
    @synchronized (self) {
        NSData *raw = [self run:@"artwork" value:0];
        if (!raw.length) return nil;
        // Three metadata lines followed by the original binary image.
        NSData *newline = [@"\n" dataUsingEncoding:NSUTF8StringEncoding];
        NSRange first = [raw rangeOfData:newline options:0 range:NSMakeRange(0, raw.length)];
        if (first.location == NSNotFound) return nil;
        NSUInteger start = NSMaxRange(first);
        NSRange second = [raw rangeOfData:newline options:0 range:NSMakeRange(start, raw.length-start)];
        if (second.location == NSNotFound) return nil;
        NSUInteger next = NSMaxRange(second);
        NSRange third = [raw rangeOfData:newline options:0 range:NSMakeRange(next, raw.length-next)];
        if (third.location == NSNotFound) return nil;
        if (query) {
            NSString *track = [[NSString alloc] initWithBytes:raw.bytes length:first.location
                                                    encoding:NSUTF8StringEncoding];
            if (!track || ![query isEqual:[@"id=" stringByAppendingString:track]]) return nil;
        }
        NSUInteger offset = NSMaxRange(third);
        NSData *image = [raw subdataWithRange:NSMakeRange(offset, raw.length-offset)];
        *mime = imageType(image);
        if (!*mime) return nil;
        uint64_t hash = fingerprint(image);
        // Apple image URLs matched by Now Playing have an empty album line.
        // Check all artwork read directly from Music for stale images.
        if (second.location > start) {
            NSData *album = [raw subdataWithRange:NSMakeRange(start, second.location-start)];
            if (_lastAlbum && hash == _lastImage && ![_lastAlbum isEqual:album]) return nil;
            _lastImage = hash;
            _lastAlbum = album;
        }
        NSArray *names = [NSJSONSerialization JSONObjectWithData:
            [raw subdataWithRange:NSMakeRange(next, third.location-next)] options:0 error:nil];
        NSData *large = names.count != 3 ? nil :
            [_covers larger:image key:hash artist:names[0] album:names[1] ids:names[2]];
        if (imageType(large)) {
            *mime = imageType(large);
            return large;
        }
        return image;
    }
}
@end
