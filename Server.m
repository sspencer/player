#import "Player.h"
#import <arpa/inet.h>
#import <fcntl.h>
#import <unistd.h>

static const unsigned char page[] = {
#embed "index.html"
};

static const unsigned char manifest[] = {
#embed "web/manifest.webmanifest"
};
static const unsigned char worker[] = {
#embed "web/sw.js"
};
static const unsigned char smallIcon[] = {
#embed "web/icon-192.png"
};
static const unsigned char largeIcon[] = {
#embed "web/icon-512.png"
};

static_assert(sizeof(PLAYER_BUILD_ID) == 65, "Missing build fingerprint");
static NSString *const uiVersion = @PLAYER_BUILD_ID;

// The public shell must load before the user can enter a bearer token.
static NSDictionary *publicAssets(void) {
    static NSDictionary *assets;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *html = [[NSString alloc] initWithBytes:page length:sizeof page encoding:NSUTF8StringEncoding];
        html = [html stringByReplacingOccurrencesOfString:@"__UI_VERSION__" withString:uiVersion];
        assets = @{
            @"/": @[@"text/html; charset=utf-8", [html dataUsingEncoding:NSUTF8StringEncoding]],
            @"/manifest.webmanifest": @[@"application/manifest+json", [NSData dataWithBytes:manifest length:sizeof manifest]],
            @"/sw.js": @[@"text/javascript", [NSData dataWithBytes:worker length:sizeof worker]],
            @"/icon-192.png": @[@"image/png", [NSData dataWithBytes:smallIcon length:sizeof smallIcon]],
            @"/icon-512.png": @[@"image/png", [NSData dataWithBytes:largeIcon length:sizeof largeIcon]],
        };
    });
    return assets;
}

static NSData *utf8(NSString *s) {
    return [s dataUsingEncoding:NSUTF8StringEncoding];
}

static NSString *timestamp(NSDate *date) {
    static NSISO8601DateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ formatter = [NSISO8601DateFormatter new]; });
    return [formatter stringFromDate:date];
}

static BOOL sendAll(int fd, NSData *data) {
    const uint8_t *bytes = data.bytes;
    NSUInteger left = data.length;
    while (left) {
        ssize_t n = write(fd, bytes, left);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        left -= n;
        bytes += n;
    }
    return YES;
}

static int respond(int fd, int status, NSString *type, NSData *body) {
    NSDictionary *reasons = @{@200:@"OK", @400:@"Bad Request", @401:@"Unauthorized",
        @403:@"Forbidden", @404:@"Not Found", @405:@"Method Not Allowed",
        @500:@"Internal Server Error", @503:@"Service Unavailable"};
    NSString *header = [NSString stringWithFormat:
        @"HTTP/1.1 %d %@\r\n%@Content-Type: %@\r\nContent-Length: %lu\r\n"
         "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
         "X-Frame-Options: DENY\r\nConnection: close\r\n\r\n",
        status, reasons[@(status)], status == 401 ? @"WWW-Authenticate: Bearer\r\n" : @"",
        type, (unsigned long)body.length];
    if (sendAll(fd, utf8(header))) sendAll(fd, body);
    return status;
}

static int fail(int fd, int status, NSString *message) {
    return respond(fd, status, @"text/plain", utf8([message stringByAppendingString:@"\n"]));
}

static NSData *json(NSDictionary *object) {
    NSMutableData *data = [[NSJSONSerialization dataWithJSONObject:object options:0 error:nil] mutableCopy];
    [data appendBytes:"\n" length:1];
    return data;
}

static BOOL bearer(NSString *value, NSString *token) {
    if (![value.lowercaseString hasPrefix:@"bearer "]) return NO;
    NSString *key = [[value substringFromIndex:7] stringByTrimmingCharactersInSet:
                     [NSCharacterSet characterSetWithCharactersInString:@" "]];
    return key.length == token.length && timingsafe_bcmp(key.UTF8String, token.UTF8String, token.length) == 0;
}

static NSInteger number(NSString *value, NSUInteger digits) {
    if (!value.length || value.length > digits) return -1;
    if (strspn(value.UTF8String, "0123456789") != value.length) return -1;
    return value.integerValue;
}

static NSInteger volumeAmount(NSString *query, BOOL absolute) {
    NSInteger amount = -1;
    for (NSString *part in [query componentsSeparatedByString:@"&"]) {
        if ([part isEqual:@"amount"]) return -1;
        if (![part hasPrefix:@"amount="]) continue;
        if (amount != -1) return -1;
        amount = number([part substringFromIndex:7], 3);
        if (amount < (absolute ? 0 : 1) || amount > 100) return -1;
    }
    return amount < 0 && !absolute ? 5 : amount;
}

@interface Request : NSObject
@property(nonatomic, copy) NSString *method;
@property(nonatomic, copy) NSString *path;
@property(nonatomic, copy) NSString *query;
- (int)readFrom:(int)fd token:(NSString *)token;
@end

@implementation Request
- (int)readFrom:(int)fd token:(NSString *)token {
    char buf[8192];
    size_t start = 0, used = 0;
    BOOL authorized = NO, forbidden = NO, publicPage = NO;
    while (used < sizeof buf) {
        ssize_t n = read(fd, buf+used, sizeof buf-used);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return used ? 400 : 0;
        size_t end = used + n;
        for (; used < end; used++) {
            if (!buf[used]) return 400;
            if (buf[used] != '\n') continue;
            size_t len = used-start;
            if (len && buf[used-1] == '\r') len--;
            NSString *line = [[NSString alloc] initWithBytes:buf+start length:len
                                                  encoding:NSASCIIStringEncoding];
            if (!line || [line containsString:@"\r"]) return 400;
            if (start == 0) {
                if ([line rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound)
                    return 400;
                NSArray<NSString *> *words = [line componentsSeparatedByString:@" "];
                if (words.count != 3 || !words[0].length || words[1].length > 2048 ||
                    ![words[2] hasPrefix:@"HTTP/1."]) return 400;
                self.method = words[0];
                NSString *target = words[1];
                publicPage = [_method isEqual:@"GET"] && publicAssets()[target] != nil;
                NSRange split = [target rangeOfString:@"?"];
                self.path = split.location == NSNotFound ? target : [target substringToIndex:split.location];
                if (split.location != NSNotFound) self.query = [target substringFromIndex:NSMaxRange(split)];
            } else if (!len) {
                if (!publicPage && forbidden) return 403;
                if (!publicPage && token && !authorized) return 401;
                return 200;
            } else {
                NSRange colon = [line rangeOfString:@":"];
                if (colon.location == NSNotFound || !colon.location) return 400;
                NSString *name = [line substringToIndex:colon.location].lowercaseString;
                if ([name rangeOfCharacterFromSet:NSCharacterSet.whitespaceCharacterSet].location != NSNotFound)
                    return 400;
                NSString *value = [[line substringFromIndex:NSMaxRange(colon)]
                    stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                if (token && [name isEqual:@"authorization"]) {
                    if (authorized || !bearer(value, token)) return 401;
                    authorized = YES;
                }
                if ([name isEqual:@"sec-fetch-site"] &&
                    ![@[@"same-origin", @"none"] containsObject:value.lowercaseString]) forbidden = YES;
            }
            start = used+1;
        }
    }
    return 400;
}
@end

@implementation Server {
    Settings *_settings;
    Music *_music;
    NSDictionary *_info;
    NSTimeInterval _started;
    NSMutableArray<NSNumber *> *_streams;
    dispatch_source_t _timer;
}

- (instancetype)initWithSettings:(Settings *)settings music:(Music *)music {
    if ((self = [super init])) {
        _settings = settings;
        _music = music;
        _streams = [NSMutableArray array];
        _started = NSProcessInfo.processInfo.systemUptime;
        _info = @{@"version":PLAYER_VERSION, @"bind":settings.bind, @"port":@(settings.port),
                  @"pid":@(getpid()), @"hostname":NSProcessInfo.processInfo.hostName,
                  @"started_at":timestamp(NSDate.date),
                  @"endpoints":@[@"/info", @"/now", @"/events", @"/artwork", @"/album",
                      @"/search", @"/thumbnail", @"/track/play",
                      @"/playlists", @"/playlist/play", @"/play", @"/pause",
                      @"/resume", @"/toggle", @"/next", @"/previous", @"/seek", @"/shuffle",
                      @"/repeat", @"/volume", @"/volume/up", @"/volume/down", @"/volume/set", @"/mute"]};
    }
    return self;
}

- (void)dealloc {
    if (_timer) dispatch_source_cancel(_timer);
    for (NSNumber *fd in _streams) close(fd.intValue);
}

- (void)refresh {
    @synchronized (_streams) {
        if (_timer && _streams.count)
            dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, 2*NSEC_PER_SEC, 50*NSEC_PER_MSEC);
    }
}

- (int)subscribe:(int)fd {
    @synchronized (_streams) {
        int stream = _streams.count < 16 ? fcntl(fd, F_DUPFD_CLOEXEC, 0) : -1;
        if (stream < 0) return fail(fd, 503, @"stream unavailable");
        NSData *head = utf8([NSString stringWithFormat:@"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
            "Cache-Control: no-cache, no-store\r\nX-Accel-Buffering: no\r\n"
            "X-Player-Version: %@\r\nConnection: close\r\n\r\n: connected\n\n", uiVersion]);
        if (send(stream, head.bytes, head.length, MSG_DONTWAIT) != (ssize_t)head.length) {
            close(stream);
            return 503;
        }
        [_streams addObject:@(stream)];
    }
    [self refresh];
    return 200;
}

- (void)publish {
    @synchronized (_streams) { if (!_streams.count) return; }
    NSMutableDictionary *snapshot = [[_music query:@"events" value:0] mutableCopy];
    if (!snapshot) snapshot = [@{@"error":@"Music unavailable"} mutableCopy];
    snapshot[@"uiVersion"] = uiVersion;
    NSMutableData *frame = [utf8(@"data: ") mutableCopy];
    [frame appendData:json(snapshot)];
    [frame appendBytes:"\n" length:1];
    @synchronized (_streams) {
        for (NSNumber *client in _streams.copy) {
            int fd = client.intValue;
            if (send(fd, frame.bytes, frame.length, MSG_DONTWAIT) != (ssize_t)frame.length) {
                close(fd);
                [_streams removeObject:client];
            }
        }
        if (_timer && !_streams.count)
            dispatch_source_set_timer(_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    }
}

- (int)route:(Request *)request fd:(int)fd {
    NSString *path = request.path;
    BOOL get = [request.method isEqual:@"GET"];
    if (!get && ![request.method isEqual:@"POST"]) return fail(fd, 405, @"method not allowed");
    NSArray *asset = get ? publicAssets()[path] : nil;
    if (asset) return respond(fd, 200, asset[0], asset[1]);
    if (![_info[@"endpoints"] containsObject:path]) return fail(fd, 404, @"not found");
    if ([path isEqual:@"/events"]) return [self subscribe:fd];
    if ([path isEqual:@"/artwork"]) {
        NSString *type = nil;
        NSData *image = [_music artwork:request.query contentType:&type];
        return image ? respond(fd, 200, type, image) : fail(fd, 404, @"no artwork");
    }
    if ([path isEqual:@"/search"]) {
        NSString *query = request.query, *text = nil;
        NSInteger album = 0;
        if ([query hasPrefix:@"album="]) {
            album = number([query substringFromIndex:6], 10);
            if (album <= 0 || album > INT32_MAX) return fail(fd, 400, @"invalid album track id");
        } else {
            if (![query hasPrefix:@"q="] || [query containsString:@"&"]) return fail(fd, 400, @"invalid query");
            text = [[[query substringFromIndex:2] stringByReplacingOccurrencesOfString:@"+" withString:@" "]
                    stringByRemovingPercentEncoding];
            text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (!text.length || text.length > 200) return fail(fd, 400, @"invalid search text");
        }
        NSArray *tracks = [_music search:text album:album];
        if (!tracks) return fail(fd, 500, @"library unavailable");
        return respond(fd, 200, @"application/json", json(@{@"tracks":tracks}));
    }
    NSInteger value = 0;
    if ([@[@"/playlist/play", @"/track/play", @"/thumbnail"] containsObject:path]) {
        if (![request.query hasPrefix:@"id="]) return fail(fd, 400, @"missing id");
        value = number([request.query substringFromIndex:3], 10);
        if (value <= 0 || value > INT32_MAX) return fail(fd, 400, @"invalid id");
        if ([path isEqual:@"/thumbnail"]) {
            NSData *image = [_music thumbnail:value];
            return image ? respond(fd, 200, @"image/jpeg", image) : fail(fd, 404, @"no artwork");
        }
    } else if ([path hasPrefix:@"/volume/"]) {
        value = volumeAmount(request.query, [path isEqual:@"/volume/set"]);
        if (value < 0) return fail(fd, 400, @"invalid volume amount");
    } else if ([path isEqual:@"/seek"]) {
        if (![request.query hasPrefix:@"position="]) return fail(fd, 400, @"invalid position");
        value = number([request.query substringFromIndex:9], 8);
        if (value < 0) return fail(fd, 400, @"invalid position");
    }
    NSString *action = [path substringFromIndex:1];
    NSDictionary *body = [_music query:action value:value];
    int status = body ? 200 : 500;
    if ([action hasSuffix:@"/play"] && body[@"error"]) status = 400;
    if ([action isEqual:@"info"]) {
        NSMutableDictionary *info = _info.mutableCopy;
        info[@"uptime_seconds"] = @((NSInteger)(NSProcessInfo.processInfo.systemUptime-_started));
        NSMutableDictionary *result = body.mutableCopy ?: [@{@"track":NSNull.null,
            @"music":@{@"running":@NO, @"error":@"failed to query Music app"}} mutableCopy];
        result[@"server"] = info;
        body = result;
    } else {
        if (!body) body = [action hasPrefix:@"volume"] || [action isEqual:@"mute"]
            ? @{@"error":@"volume command failed"} : @{@"error":@"Music command failed", @"track":NSNull.null};
        if (![@[@"playlists", @"album", @"now", @"volume"] containsObject:action]) [self refresh];
    }
    return respond(fd, status, @"application/json", json(body));
}

- (void)handle:(int)fd peer:(NSString *)peer {
    struct timeval timeout = {.tv_sec = 5};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
    Request *request = [Request new];
    int status = [request readFrom:fd token:_settings.token];
    if (!status) return;
    if (status == 200) status = [self route:request fd:fd];
    else {
        NSString *message = status == 401 ? @"unauthorized" : status == 403 ? @"forbidden" : @"bad request";
        fail(fd, status, message);
        request = nil;
    }
    if (peer) fprintf(stderr, "%s %s %s %s %d\n", timestamp(NSDate.date).UTF8String,
        peer.UTF8String, request.method.UTF8String ?: "-", request.path.UTF8String ?: "-", status);
}

- (int)serve {
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    if (listener < 0) { perror("socket"); return 1; }
    fcntl(listener, F_SETFD, FD_CLOEXEC);
    int yes = 1;
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof yes);
    struct sockaddr_in addr = {.sin_len=sizeof addr, .sin_family=AF_INET, .sin_port=htons(_settings.port)};
    inet_pton(AF_INET, _settings.bind.UTF8String, &addr.sin_addr);
    if (bind(listener, (struct sockaddr *)&addr, sizeof addr) || listen(listener, 16)) {
        perror("listen"); close(listener); return 1;
    }

    dispatch_queue_t workers = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_semaphore_t slots = dispatch_semaphore_create(16);
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, workers);
    __weak Server *weakSelf = self;
    dispatch_source_set_event_handler(_timer, ^{ @autoreleasepool { [weakSelf publish]; } });
    dispatch_activate(_timer);
    printf("Listening on %s:%u auth=%s\n", _settings.bind.UTF8String, _settings.port,
           _settings.token ? "bearer" : "off");
    fflush(stdout);
    while (YES) {
        dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
        struct sockaddr_in peer;
        socklen_t len = sizeof peer;
        int fd = accept(listener, (struct sockaddr *)&peer, &len);
        if (fd < 0) {
            int err = errno;
            dispatch_semaphore_signal(slots);
            if (err == EINTR) continue;
            perror("accept"); close(listener); return 1;
        }
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        dispatch_async(workers, ^{
            @autoreleasepool {
                char ip[INET_ADDRSTRLEN];
                inet_ntop(AF_INET, &peer.sin_addr, ip, sizeof ip);
                [self handle:fd peer:@(ip)];
                close(fd);
                dispatch_semaphore_signal(slots);
            }
        });
    }
}
@end
