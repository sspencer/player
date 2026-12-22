#import "Player.h"
#import <arpa/inet.h>
#import <fcntl.h>
#import <ifaddrs.h>
#import <unistd.h>

static const unsigned char page[] = {
#embed "index.html"
};

static const unsigned char desktopStyle[] = {
#embed "web/artwork.css"
};
static const unsigned char desktopScript[] = {
#embed "web/client.js"
};
static const unsigned char coverScript[] = {
#embed "web/cover.js"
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
static const unsigned char titleFont[] = {
#embed "web/figtree.woff2"
};

static_assert(sizeof(PLAYER_BUILD_ID) == 65, "Missing build fingerprint");
static NSString *const uiVersion = @PLAYER_BUILD_ID;

static NSString *source(const unsigned char *bytes, size_t length) {
    return [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
}

// The public shell must load before the user can enter a bearer token.
static NSDictionary *publicAssets(void) {
    static NSDictionary *assets;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *html = [source(page, sizeof page) stringByReplacingOccurrencesOfString:@"__UI_VERSION__" withString:uiVersion];
        // Keep both pages self-contained under the same inline-only CSP.
        NSString *style = [NSString stringWithFormat:@"<style>\n%@</style>\n</head>",
            source(desktopStyle, sizeof desktopStyle)];
        NSString *scripts = [NSString stringWithFormat:@"<script>\n%@\n%@</script>\n</body>",
            source(coverScript, sizeof coverScript), source(desktopScript, sizeof desktopScript)];
        NSString *desktop = [html stringByReplacingOccurrencesOfString:@"</head>" withString:style];
        desktop = [desktop stringByReplacingOccurrencesOfString:@"</body>" withString:scripts];
        assets = @{
            @"/": @[@"text/html; charset=utf-8", [html dataUsingEncoding:NSUTF8StringEncoding]],
            @"/client": @[@"text/html; charset=utf-8", [desktop dataUsingEncoding:NSUTF8StringEncoding]],
            @"/manifest.webmanifest": @[@"application/manifest+json", [NSData dataWithBytes:manifest length:sizeof manifest]],
            @"/sw.js": @[@"text/javascript", [NSData dataWithBytes:worker length:sizeof worker]],
            @"/icon-192.png": @[@"image/png", [NSData dataWithBytes:smallIcon length:sizeof smallIcon]],
            @"/icon-512.png": @[@"image/png", [NSData dataWithBytes:largeIcon length:sizeof largeIcon]],
            @"/figtree.woff2": @[@"font/woff2", [NSData dataWithBytes:titleFont length:sizeof titleFont]],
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

static int respond(Connection *client, int status, NSString *type, NSData *body) {
    NSDictionary *reasons = @{@200:@"OK", @400:@"Bad Request", @401:@"Unauthorized",
        @403:@"Forbidden", @404:@"Not Found", @405:@"Method Not Allowed",
        @500:@"Internal Server Error", @503:@"Service Unavailable"};
    NSString *header = [NSString stringWithFormat:
        @"HTTP/1.1 %d %@\r\n%@Content-Type: %@\r\nContent-Length: %lu\r\n"
         "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
         "X-Frame-Options: DENY\r\nConnection: close\r\n\r\n",
        status, reasons[@(status)], status == 401 ? @"WWW-Authenticate: Bearer\r\n" : @"",
        type, (unsigned long)body.length];
    [client respond:utf8(header) body:body];
    return status;
}

static NSData *json(NSDictionary *object) {
    NSMutableData *data = [[NSJSONSerialization dataWithJSONObject:object options:0 error:nil] mutableCopy];
    [data appendBytes:"\n" length:1];
    return data;
}

// Every error is JSON. `code` is stable for clients; `error` is for people.
static int fail(Connection *client, int status, NSString *code, NSString *message) {
    return respond(client, status, @"application/json", json(@{@"error":message, @"code":code}));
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

// Use the connection peer, not the Host header. The Mac can open its own
// LAN address or .local name just like an iPad can.
static BOOL remotePeer(NSString *peer) {
    if (!peer.length) return NO;
    struct in_addr address;
    struct in6_addr v6;
    const char *ip = [peer componentsSeparatedByString:@"%"].firstObject.UTF8String;
    BOOL ipv6 = inet_pton(AF_INET6, ip, &v6) == 1;
    if (ipv6) {
        if (IN6_IS_ADDR_LOOPBACK(&v6)) return NO;
        if (IN6_IS_ADDR_V4MAPPED(&v6)) {
            memcpy(&address, &v6.s6_addr[12], sizeof address);
            ipv6 = NO;
        }
    } else {
        if (inet_pton(AF_INET, ip, &address) != 1) return NO;
    }
    if (!ipv6 && (ntohl(address.s_addr) >> 24) == 127) return NO;
    struct ifaddrs *interfaces;
    if (getifaddrs(&interfaces)) return NO;
    BOOL remote = YES;
    for (struct ifaddrs *i = interfaces; i; i = i->ifa_next) {
        struct sockaddr *a = i->ifa_addr;
        if (!a) continue;
        if (ipv6 && a->sa_family == AF_INET6 &&
            IN6_ARE_ADDR_EQUAL(&v6, &((struct sockaddr_in6 *)a)->sin6_addr)) remote = NO;
        if (!ipv6 && a->sa_family == AF_INET &&
            address.s_addr == ((struct sockaddr_in *)a)->sin_addr.s_addr) remote = NO;
    }
    freeifaddrs(interfaces);
    return remote;
}

@interface Request : NSObject
@property(nonatomic, copy) NSString *method;
@property(nonatomic, copy) NSString *path;
@property(nonatomic, copy) NSString *query;
- (int)readFrom:(Connection *)client token:(NSString *)token;
@end

@implementation Request
- (int)readFrom:(Connection *)client token:(NSString *)token {
    char buf[8192];
    size_t start = 0, used = 0;
    BOOL authorized = NO, forbidden = NO, publicPage = NO;
    // Each read has its own timeout. Bound the whole request too, so a client
    // sending a byte at a time cannot hold a slot.
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 5;
    while (used < sizeof buf) {
        if (NSProcessInfo.processInfo.systemUptime >= deadline) return 400;
        ssize_t n = [client read:buf+used length:sizeof buf-used];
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
                publicPage = [_method isEqual:@"GET"] &&
                    (publicAssets()[target] != nil || [target isEqual:@"/health"]);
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
                if (!publicPage && token && [name isEqual:@"authorization"]) {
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
    NSMutableArray<Connection *> *_streams;
    AudioOutput *_output;
    dispatch_source_t _timer, _heartbeat;
    dispatch_semaphore_t _musicSlots;
    BOOL _refreshPending;
}

- (instancetype)initWithSettings:(Settings *)settings music:(Music *)music {
    if ((self = [super init])) {
        _settings = settings;
        _music = music;
        _streams = [NSMutableArray array];
        _musicSlots = dispatch_semaphore_create(24);
        _started = NSProcessInfo.processInfo.systemUptime;
        _info = @{@"version":PLAYER_VERSION, @"bind":settings.bind, @"port":@(settings.port),
                  @"pid":@(getpid()), @"hostname":NSProcessInfo.processInfo.hostName,
                  @"started_at":timestamp(NSDate.date),
                  @"endpoints":@[@"/health", @"/info", @"/now", @"/events", @"/artwork", @"/album",
                      @"/lyrics", @"/search", @"/catalog/search", @"/catalog/open", @"/thumbnail",
                      @"/track/play", @"/album/play", @"/playlists", @"/playlist/play", @"/play", @"/pause",
                      @"/resume", @"/toggle", @"/next", @"/previous", @"/seek", @"/shuffle",
                      @"/repeat", @"/volume", @"/volume/up", @"/volume/down", @"/volume/set", @"/mute"]};
    }
    return self;
}

- (void)dealloc {
    if (_timer) dispatch_source_cancel(_timer);
    if (_heartbeat) dispatch_source_cancel(_heartbeat);
}

// The periodic snapshot catches missed notifications and changes like
// manual seeks and shuffle in Music. Clients advance the clock locally.
- (void)refreshAfter:(int64_t)delay {
    @synchronized (_streams) {
        if (!_streams.count || !_timer || (delay && _refreshPending)) return;
        _refreshPending = YES;
        dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, delay),
                                  15*NSEC_PER_SEC, 50*NSEC_PER_MSEC);
    }
}

- (void)refresh {
    [self refreshAfter:0];
}

// Batch bursts without postponing the first update during a long volume drag.
- (void)musicChanged {
    [self refreshAfter:150*NSEC_PER_MSEC];
}

- (void)observeAudioOutput {
    __weak Server *weakSelf = self;
    _output = [[AudioOutput alloc] initWithChangeHandler:^{ [weakSelf musicChanged]; }];
}

- (void)observe:(NSString *)name {
    __weak Server *weakSelf = self;
    [NSDistributedNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil
        usingBlock:^(NSNotification *note) { (void)note; [weakSelf musicChanged]; }];
}

- (int)subscribe:(Connection *)client peer:(NSString *)peer {
    @synchronized (_streams) {
        if (_streams.count >= 16) return fail(client, 503, @"stream_unavailable", @"stream unavailable");
        NSData *head = utf8([NSString stringWithFormat:@"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
            "Cache-Control: no-cache, no-store\r\nX-Accel-Buffering: no\r\n"
            "X-Player-Version: %@\r\nX-Player-Remote: %@\r\nConnection: close\r\n\r\n: connected\n\n",
            uiVersion, remotePeer(peer) ? @"yes" : @"no"]);
        if (![client stream:head]) return 503;
        [_streams addObject:client];
        if (_heartbeat && _streams.count == 1)
            dispatch_source_set_timer(_heartbeat, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC),
                                      2*NSEC_PER_SEC, 100*NSEC_PER_MSEC);
    }
    [self refresh];
    return 200;
}

- (NSDictionary *)snapshot {
    NSMutableDictionary *snapshot = [[_music query:@"events" value:0] mutableCopy];
    if (!snapshot) snapshot = [@{@"error":@"Music unavailable", @"code":@"music_unavailable"} mutableCopy];
    snapshot[@"uiVersion"] = uiVersion;
    return snapshot;
}

- (void)publish {
    @synchronized (_streams) {
        _refreshPending = NO;
        if (!_streams.count) return;
    }
    NSDictionary *snapshot = [self snapshot];
    NSMutableData *frame = [utf8(@"data: ") mutableCopy];
    [frame appendData:json(snapshot)];
    [frame appendBytes:"\n" length:1];
    [self broadcast:frame];
}

- (void)heartbeat {
    [self broadcast:utf8(@": heartbeat\n\n")];
}

- (void)broadcast:(NSData *)frame {
    @synchronized (_streams) {
        for (Connection *client in _streams.copy)
            if (![client stream:frame]) [_streams removeObject:client];
        if (_timer && !_streams.count) {
            dispatch_source_set_timer(_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
            dispatch_source_set_timer(_heartbeat, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
            _refreshPending = NO;
        }
    }
}

- (int)route:(Request *)request client:(Connection *)client peer:(NSString *)peer {
    NSString *path = request.path;
    BOOL get = [request.method isEqual:@"GET"];
    if (!get && ![request.method isEqual:@"POST"]) return fail(client, 405, @"method_not_allowed", @"method not allowed");
    NSArray *asset = get ? publicAssets()[path] : nil;
    if (asset) return respond(client, 200, asset[0], asset[1]);
    if (![_info[@"endpoints"] containsObject:path]) return fail(client, 404, @"not_found", @"not found");
    if ([path isEqual:@"/health"]) {
        // Answer without Music so monitors and launchers can check the server cheaply.
        return respond(client, 200, @"application/json", json(@{@"status":@"ok",
            @"version":PLAYER_VERSION, @"build":uiVersion, @"started_at":_info[@"started_at"],
            @"uptime_seconds":@((NSInteger)(NSProcessInfo.processInfo.systemUptime-_started))}));
    }
    BOOL once = [request.query isEqual:@"once=1"];
    if ([path isEqual:@"/events"] && !once) return [self subscribe:client peer:peer];
    // A hung Music holds each request for minutes. Leave slots for the page,
    // health checks, and streams.
    if (dispatch_semaphore_wait(_musicSlots, DISPATCH_TIME_NOW))
        return fail(client, 503, @"busy", @"Music is not responding");
    int status = [self queryMusic:request client:client];
    dispatch_semaphore_signal(_musicSlots);
    return status;
}

- (int)queryMusic:(Request *)request client:(Connection *)client {
    NSString *path = request.path;
    // A bounded response for clients whose network buffers the stream.
    if ([path isEqual:@"/events"]) return respond(client, 200, @"application/json", json([self snapshot]));
    if ([path isEqual:@"/artwork"]) {
        NSString *type = nil;
        NSData *image = [_music artwork:request.query contentType:&type];
        return image ? respond(client, 200, type, image) : fail(client, 404, @"no_artwork", @"no artwork");
    }
    if ([path isEqual:@"/search"] || [path isEqual:@"/catalog/search"]) {
        BOOL catalog = [path isEqual:@"/catalog/search"];
        NSString *query = request.query, *text = nil;
        NSInteger album = 0;
        if ([query hasPrefix:@"album="]) {
            album = number([query substringFromIndex:6], catalog ? 12 : 10);
            if (album <= 0 || (!catalog && album > INT32_MAX))
                return fail(client, 400, @"invalid_album", @"invalid album track id");
        } else {
            if (![query hasPrefix:@"q="] || [query containsString:@"&"]) return fail(client, 400, @"invalid_query", @"invalid query");
            text = [[[query substringFromIndex:2] stringByReplacingOccurrencesOfString:@"+" withString:@" "]
                    stringByRemovingPercentEncoding];
            text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (!text.length || text.length > 200) return fail(client, 400, @"invalid_search", @"invalid search text");
        }
        NSDictionary *result = catalog ? [_music catalogSearch:text album:album] : [_music search:text album:album];
        if (!result) return catalog ? fail(client, 503, @"catalog_unavailable", @"Apple Music catalog unavailable")
                                    : fail(client, 500, @"library_unavailable", @"library unavailable");
        return respond(client, 200, @"application/json", json(result));
    }
    if ([path isEqual:@"/catalog/open"]) {
        NSString *kind = nil;
        NSInteger itemId = -1;
        for (NSString *part in [request.query componentsSeparatedByString:@"&"]) {
            if ([part hasPrefix:@"kind="] && !kind) kind = [part substringFromIndex:5];
            else if ([part hasPrefix:@"id="] && itemId < 0) itemId = number([part substringFromIndex:3], 12);
            else return fail(client, 400, @"invalid_query", @"invalid query");
        }
        if (![@[@"song", @"album", @"artist"] containsObject:kind])
            return fail(client, 400, @"invalid_kind", @"invalid catalog kind");
        if (itemId <= 0) return fail(client, 400, @"invalid_id", @"invalid id");
        NSDictionary *body = [_music query:[@"catalog/" stringByAppendingString:kind] value:itemId];
        int status = !body ? 500 : body[@"error"] ? 400 : 200;
        return body ? respond(client, status, @"application/json", json(body))
                    : fail(client, 500, @"music_unavailable", @"Music unavailable");
    }
    NSInteger value = 0;
    if ([@[@"/playlist/play", @"/track/play", @"/album/play", @"/thumbnail"] containsObject:path]) {
        if (![request.query hasPrefix:@"id="]) return fail(client, 400, @"missing_id", @"missing id");
        value = number([request.query substringFromIndex:3], 10);
        if (value <= 0 || value > INT32_MAX) return fail(client, 400, @"invalid_id", @"invalid id");
        if ([path isEqual:@"/thumbnail"]) {
            NSData *image = [_music thumbnail:value];
            return image ? respond(client, 200, @"image/jpeg", image) : fail(client, 404, @"no_artwork", @"no artwork");
        }
    } else if ([path hasPrefix:@"/volume/"]) {
        value = volumeAmount(request.query, [path isEqual:@"/volume/set"]);
        if (value < 0) return fail(client, 400, @"invalid_amount", @"invalid volume amount");
    } else if ([path isEqual:@"/seek"]) {
        if (![request.query hasPrefix:@"position="]) return fail(client, 400, @"invalid_position", @"invalid position");
        value = number([request.query substringFromIndex:9], 8);
        if (value < 0) return fail(client, 400, @"invalid_position", @"invalid position");
    }
    NSString *action = [path substringFromIndex:1];
    NSDictionary *body = [_music query:action value:value];
    int status = body ? 200 : 500;
    if ([action hasSuffix:@"/play"] && body[@"error"]) {
        status = 400;
        if (!body[@"code"]) {
            NSMutableDictionary *coded = body.mutableCopy;
            coded[@"code"] = @"play_failed";
            body = coded;
        }
    }
    if ([action isEqual:@"info"]) {
        NSMutableDictionary *info = _info.mutableCopy;
        info[@"uptime_seconds"] = @((NSInteger)(NSProcessInfo.processInfo.systemUptime-_started));
        NSMutableDictionary *result = body.mutableCopy ?: [@{@"track":NSNull.null,
            @"music":@{@"running":@NO, @"error":@"failed to query Music app"},
            @"error":@"failed to query Music app", @"code":@"music_failed"} mutableCopy];
        result[@"server"] = info;
        body = result;
    } else {
        if (!body) body = [action hasPrefix:@"volume"] || [action isEqual:@"mute"]
            ? @{@"error":@"volume command failed", @"code":@"volume_failed"}
            : @{@"error":@"Music command failed", @"code":@"music_failed", @"track":NSNull.null};
        if (![@[@"playlists", @"album", @"lyrics", @"now", @"volume"] containsObject:action]) [self refresh];
    }
    return respond(client, status, @"application/json", json(body));
}

- (void)handle:(int)fd peer:(NSString *)peer {
    struct timeval timeout = {.tv_sec = 5};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
    [self handleConnection:[[Connection alloc] initWithSocket:fd] peer:peer];
}

- (void)handleConnection:(Connection *)client peer:(NSString *)peer {
    Request *request = [Request new];
    int status = [request readFrom:client token:_settings.token];
    if (!status) return;
    if (status == 200) status = [self route:request client:client peer:peer];
    else {
        NSString *code = status == 401 ? @"unauthorized" : status == 403 ? @"forbidden" : @"bad_request";
        fail(client, status, code, [code stringByReplacingOccurrencesOfString:@"_" withString:@" "]);
        request = nil;
    }
    if (peer) fprintf(stderr, "%s %s %s %s %d\n", timestamp(NSDate.date).UTF8String,
        peer.UTF8String, request.method.UTF8String ?: "-", request.path.UTF8String ?: "-", status);
}

- (int)serve {
    dispatch_queue_t workers = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_semaphore_t slots = dispatch_semaphore_create(requestSlots);
    // Serialize heartbeats with snapshots so a stuck Music query cannot
    // masquerade as a healthy stream.
    dispatch_queue_t events = dispatch_queue_create("player.events", DISPATCH_QUEUE_SERIAL);
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, events);
    _heartbeat = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, events);
    __weak Server *weakSelf = self;
    dispatch_source_set_event_handler(_timer, ^{ @autoreleasepool { [weakSelf publish]; } });
    dispatch_source_set_event_handler(_heartbeat, ^{ @autoreleasepool { [weakSelf heartbeat]; } });
    dispatch_activate(_timer);
    dispatch_activate(_heartbeat);
    if (_settings.tls) {
        return [Connection listenTLS:_settings handler:^(Connection *client, NSString *peer) {
            [self handleConnection:client peer:peer];
        }];
    }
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
            if (err == EINTR || err == ECONNABORTED) continue;
            perror("accept");
            // Wait for descriptors or buffers to free up instead of exiting.
            if (err == EMFILE || err == ENFILE || err == ENOBUFS || err == ENOMEM) { sleep(1); continue; }
            close(listener); return 1;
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
