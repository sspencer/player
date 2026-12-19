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
@end

@implementation Worker {
    NSTask *_task;
    NSFileHandle *_input, *_output;
    NSMutableData *_buffer;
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
    if (!_alive) return nil;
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
        [_buffer replaceBytesInRange:NSMakeRange(0, NSMaxRange(end)) withBytes:NULL length:0];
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
    [_buffer replaceBytesInRange:NSMakeRange(0, NSMaxRange(end) + length) withBytes:NULL length:0];
    return reply;
}
@end

@implementation ScriptPool {
    NSString *_script;
    NSDictionary *_environment;
    NSUInteger _size, _uses, _count;
    NSMutableArray<Worker *> *_idle;
}

- (instancetype)initWithHandlers:(NSDictionary<NSString *, NSString *> *)handlers
                     environment:(NSDictionary *)environment size:(NSUInteger)size uses:(NSUInteger)uses {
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
        worker = _idle.lastObject;
        if (worker) [_idle removeLastObject];
        if (worker || _count < _size) pooled = YES;
        if (pooled && !worker) _count++;
    }
    if (!worker) worker = [[Worker alloc] initWithScript:_script environment:_environment];
    NSString *request = [NSString stringWithFormat:@"%@\t%@\t%ld\n", handler, action, (long)value];
    NSData *reply = [worker call:request limit:limit];
    @synchronized (self) {
        // Retire workers periodically. JavaScriptCore memory grows slowly.
        if (pooled && worker.alive && worker.uses < _uses) {
            [_idle addObject:worker];
        } else {
            if (pooled) _count--;
            [worker stop];
        }
    }
    return reply;
}
@end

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
    NSObject *_controls, *_libraryLock;
    NSArray *_tracks;
    NSTimeInterval _expires;
    NSCache *_thumbnails;
    NSDictionary *_environment;
    ScriptPool *_scripts;
}

- (instancetype)init {
    if ((self = [super init])) {
        _controls = [NSObject new];
        _libraryLock = [NSObject new];
        _thumbnails = [NSCache new];
        _thumbnails.totalCostLimit = 8 * 1024 * 1024;
        NSMutableDictionary *env = NSProcessInfo.processInfo.environment.mutableCopy;
        [env removeObjectsForKeys:@[@"PLAYER_TOKEN", @"PLAYER_TLS_PASSWORD"]];
        _environment = env.copy;
        _scripts = [[ScriptPool alloc] initWithHandlers:@{
            @"music":text(musicScript, sizeof musicScript),
            @"volume":text(volumeScript, sizeof volumeScript)}
            environment:_environment size:4 uses:200];
    }
    return self;
}

- (NSData *)run:(NSString *)action value:(NSInteger)value {
    BOOL artwork = [action isEqual:@"artwork"];
    if (!artwork && ![action isEqual:@"thumbnail"]) {
        BOOL volume = [action hasPrefix:@"volume"] || [action isEqual:@"mute"];
        NSUInteger limit = [action isEqual:@"library"] ? 64 * 1024 * 1024 : 256 * 1024;
        return [_scripts call:volume ? @"volume" : @"music" action:action value:value limit:limit];
    }
    // Covers are binary, so each one runs in its own process.
    NSString *script = artwork ? text(artworkScript, sizeof artworkScript)
                               : text(thumbnailScript, sizeof thumbnailScript);
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
    task.arguments = @[@"-l", @"JavaScript", @"-e", script, @"--", action, @(value).stringValue];
    task.environment = _environment;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        NSLog(@"osascript: %@", error.localizedDescription);
        return nil;
    }

    // Drain the pipe before waiting. A cover can be larger than the pipe buffer.
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:20];
    NSUInteger limit = artwork ? 12 * 1024 * 1024 : 256 * 1024;
    NSMutableData *output = [NSMutableData data];
    NSFileHandle *reader = pipe.fileHandleForReading;
    int fd = reader.fileDescriptor;
    BOOL failed = NO;
    while (output.length <= limit) {
        int ms = (int)(deadline.timeIntervalSinceNow * 1000);
        if (ms <= 0) { failed = YES; break; }
        struct pollfd ready = {.fd = fd, .events = POLLIN};
        int n = poll(&ready, 1, ms);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { failed = YES; break; }
        NSUInteger used = output.length;
        output.length = used + 65536;
        ssize_t got = read(fd, (char *)output.mutableBytes + used, 65536);
        output.length = used + (got > 0 ? got : 0);
        if (got < 0 && errno == EINTR) continue;
        if (got < 0) { failed = YES; break; }
        if (!got) break;
    }
    [reader closeAndReturnError:nil];
    if ((failed || output.length > limit) && task.running) [task terminate];
    [task waitUntilExit];
    return (!failed && !task.terminationStatus && output.length <= limit) ? output : nil;
}

- (NSDictionary *)query:(NSString *)action value:(NSInteger)value {
    NSData *data;
    if ([@[@"events", @"album", @"lyrics", @"playlists", @"info", @"now", @"volume"] containsObject:action]) {
        data = [self run:action value:value];
    } else {
        // Keep read-modify-write operations like volume changes in order.
        @synchronized (_controls) { data = [self run:action value:value]; }
    }
    id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    return [json isKindOfClass:NSDictionary.class] ? json : nil;
}

// Cache only on the Mac. Reuse one library read across successive keystrokes.
- (NSArray *)libraryTracks {
    @synchronized (_libraryLock) {
        if (!_tracks || NSProcessInfo.processInfo.systemUptime >= _expires) {
            NSData *raw = [self run:@"library" value:0];
            NSDictionary *index = raw ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
            _tracks = index[@"tracks"];
            _expires = NSProcessInfo.processInfo.systemUptime + 60;
        }
        return _tracks;
    }
}

- (NSArray *)search:(NSString *)text album:(NSInteger)album {
    NSArray *tracks = [self libraryTracks];
    if (!tracks) return nil;
    NSDictionary *anchor = nil;
    if (album) {
        for (NSDictionary *t in tracks) {
            if ([t[@"id"] integerValue] == album) { anchor = t; break; }
        }
        if (![anchor[@"album"] length]) return @[];
    }
    NSArray *fields = @[@"name", @"artist", @"album", @"albumArtist"];
    NSMutableArray *matches = [NSMutableArray array];
    for (NSDictionary *t in tracks) {
        if (album) {
            if ([t[@"album"] isEqual:anchor[@"album"]] &&
                [t[@"albumArtist"] isEqual:anchor[@"albumArtist"]]) [matches addObject:t];
        } else {
            for (NSString *key in fields) {
                if ([t[key] rangeOfString:text options:NSCaseInsensitiveSearch|NSDiacriticInsensitiveSearch].location != NSNotFound) {
                    [matches addObject:t];
                    break;
                }
            }
        }
    }
    return matches;
}

- (NSData *)thumbnail:(NSInteger)track {
    NSData *image = [_thumbnails objectForKey:@(track)];
    if (!image) {
        image = [self run:@"thumbnail" value:track];
        if (![imageType(image) isEqual:@"image/jpeg"]) return nil;
        [_thumbnails setObject:image forKey:@(track) cost:image.length];
    }
    return image;
}

- (NSData *)artwork:(NSString *)query contentType:(NSString **)mime {
    @synchronized (self) {
        NSData *raw = [self run:@"artwork" value:0];
        if (!raw.length) return nil;
        // Two metadata lines followed by the original binary image.
        NSData *newline = [@"\n" dataUsingEncoding:NSUTF8StringEncoding];
        NSRange first = [raw rangeOfData:newline options:0 range:NSMakeRange(0, raw.length)];
        if (first.location == NSNotFound) return nil;
        NSUInteger start = NSMaxRange(first);
        NSRange second = [raw rangeOfData:newline options:0 range:NSMakeRange(start, raw.length-start)];
        if (second.location == NSNotFound) return nil;
        if (query) {
            NSString *track = [[NSString alloc] initWithBytes:raw.bytes length:first.location
                                                    encoding:NSUTF8StringEncoding];
            if (!track || ![query isEqual:[@"id=" stringByAppendingString:track]]) return nil;
        }
        NSUInteger offset = NSMaxRange(second);
        NSData *image = [raw subdataWithRange:NSMakeRange(offset, raw.length-offset)];
        *mime = imageType(image);
        if (!*mime) return nil;
        // Apple image URLs matched by Now Playing have an empty album line.
        // Check all artwork read directly from Music for stale images.
        if (second.location > start) {
            NSData *album = [raw subdataWithRange:NSMakeRange(start, second.location-start)];
            uint64_t hash = fingerprint(image);
            if (_lastAlbum && hash == _lastImage && ![_lastAlbum isEqual:album]) return nil;
            _lastImage = hash;
            _lastAlbum = album;
        }
        return image;
    }
}
@end
