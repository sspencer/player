#import "Player.h"

static const unsigned char musicScript[] = {
#embed "scripts/music.js"
};
static const unsigned char volumeScript[] = {
#embed "scripts/volume.applescript"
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
    }
    return self;
}

- (NSData *)run:(NSString *)action value:(NSInteger)value {
    BOOL volume = [action hasPrefix:@"volume"] || [action isEqual:@"mute"];
    BOOL artwork = [action isEqual:@"artwork"];
    const void *bytes = artwork ? artworkScript : volume ? volumeScript : musicScript;
    NSUInteger size = artwork ? sizeof artworkScript : volume ? sizeof volumeScript : sizeof musicScript;
    if ([action isEqual:@"thumbnail"]) {
        bytes = thumbnailScript;
        size = sizeof thumbnailScript;
    }
    NSString *script = [[NSString alloc] initWithBytes:bytes length:size encoding:NSUTF8StringEncoding];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
    task.arguments = @[@"-l", volume ? @"AppleScript" : @"JavaScript", @"-e", script,
                       @"--", action, @(value).stringValue];
    task.environment = _environment;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        NSLog(@"osascript: %@", error.localizedDescription);
        return nil;
    }

    // Drain the pipe before waiting. A cover can be larger than the pipe buffer.
    NSUInteger limit = artwork ? 12 * 1024 * 1024 : 256 * 1024;
    if ([action isEqual:@"library"]) limit = 64 * 1024 * 1024;
    NSMutableData *output = [NSMutableData data];
    NSFileHandle *reader = pipe.fileHandleForReading;
    while (output.length <= limit) {
        @autoreleasepool {
            NSData *chunk = [reader readDataUpToLength:65536 error:&error];
            if (!chunk.length) break;
            [output appendData:chunk];
        }
    }
    [reader closeAndReturnError:nil];
    [task waitUntilExit];
    return (!error && !task.terminationStatus && output.length <= limit) ? output : nil;
}

- (NSDictionary *)query:(NSString *)action value:(NSInteger)value {
    NSData *data;
    if ([@[@"events", @"album", @"playlists", @"info", @"now", @"volume"] containsObject:action]) {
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
        // Now Playing covers have an empty album line because title and artist
        // already matched. Only library covers need the stale-image check.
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
