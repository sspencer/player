#import "Player.h"
#import <ImageIO/ImageIO.h>
#import <Network/Network.h>
#import <Security/Security.h>
#import <assert.h>
#import <netinet/in.h>
#import <signal.h>
#import <sys/socket.h>
#import <unistd.h>

static NSData *bytes(NSString *s) {
    return [s dataUsingEncoding:NSUTF8StringEncoding];
}

@interface FakeMusic : Music
@property(nonatomic, readonly) NSUInteger calls;
@property(nonatomic, copy) NSDictionary *playback;
@property(nonatomic, copy) NSString *cover;
@property(nonatomic, copy) NSData *thumb;
@property(nonatomic) BOOL fail;
@property(nonatomic) dispatch_semaphore_t entered, hang;
@end

@implementation FakeMusic {
    _Atomic NSUInteger _count;
}

- (NSUInteger)calls {
    return _count;
}

- (NSData *)run:(NSString *)action value:(NSInteger)value {
    _count++;
    if (_fail) return nil;
    if (_hang) {
        dispatch_semaphore_signal(_entered);
        dispatch_semaphore_wait(_hang, DISPATCH_TIME_FOREVER);
    }
    if ([action isEqual:@"events"] && _playback)
        return [NSJSONSerialization dataWithJSONObject:_playback options:0 error:nil];
    if ([action isEqual:@"playlist/play"] && value == 99)
        return bytes(@"{\"error\":\"Playlist is empty\",\"code\":\"playlist_empty\"}");
    if ([action isEqual:@"library"]) {
        NSArray *tracks = @[
            @{@"id":@41, @"name":@"Dawn", @"artist":@"Guest", @"album":@"Café & Tea", @"albumArtist":@"Band"},
            @{@"id":@42, @"name":@"Night", @"artist":@"Band", @"album":@"Café & Tea", @"albumArtist":@"Band"},
            @{@"id":@43, @"name":@"Noon", @"artist":@"Solo", @"album":@"Café & Tea", @"albumArtist":@"Solo"}
        ];
        NSArray *playlists = @[
            @{@"id":@70, @"name":@"Late Night Tea", @"smart":@NO, @"duration":@1800}
        ];
        return [NSJSONSerialization dataWithJSONObject:@{@"tracks":tracks, @"playlists":playlists} options:0 error:nil];
    }
    if ([action isEqual:@"thumbnail"]) {
        if (_thumb) usleep(50000);
        return _thumb;
    }
    if ([action isEqual:@"artwork"]) return bytes(_cover);
    return [NSJSONSerialization dataWithJSONObject:@{@"action":action, @"value":@(value)}
                                           options:0 error:nil];
}
@end

static Settings *parse(NSArray *args, NSDictionary *env) {
    NSString *error = nil;
    Settings *settings = [Settings parse:args environment:env error:&error];
    assert((settings != nil) != (error != nil));
    return settings;
}

static void testSettings(void) {
    Settings *defaults = parse(@[], @{});
    assert(defaults.port == 8888 && !defaults.token && [defaults.bind isEqual:@"0.0.0.0"]);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *home = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString *folder = [home stringByAppendingPathComponent:@".config/player"];
    assert([fm createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil]);
    NSString *path = [folder stringByAppendingPathComponent:@"config.ini"];
    NSString *ini = @"# comment\n[server]\ntls = /tmp/server.p12\nPort=9123 ; comment\n Token = File-Key== # comment\nbind=127.0.0.1\n";
    assert([ini writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    NSDictionary *env = @{@"HOME":home, @"PLAYER_PORT":@"", @"PLAYER_TOKEN":@"env"};
    Settings *s = parse(@[], env);
    assert(s.port == 9123 && [s.token isEqual:@"env"] && [s.bind isEqual:@"127.0.0.1"]);
    assert([s.tls isEqual:@"/tmp/server.p12"] && [s.tlsPassword isEqual:@"changeit"]);
    s = parse(@[@"--tls", @"empty.p12"], @{@"PLAYER_TLS_PASSWORD":@""});
    assert([s.tlsPassword isEqual:@""]);
    NSDictionary *tlsEnv = @{@"HOME":home, @"PLAYER_TLS":@"env.p12", @"PLAYER_TLS_PASSWORD":@"secret"};
    s = parse(@[], tlsEnv);
    assert([s.tls isEqual:@"env.p12"] && [s.tlsPassword isEqual:@"secret"]);
    assert([parse(@[@"--tls=cli.p12"], tlsEnv).tls isEqual:@"cli.p12"]);
    assert(!parse(@[@"--tls="], tlsEnv));
    assert(!parse(@[@"--tls"], @{}));
    assert(!parse(@[], @{@"PLAYER_TLS":@""}));
    assert(!parse(@[], @{}).tls);
    s = parse(@[@"9400"], @{@"HOME":home});
    assert(s.port == 9400 && [s.token isEqual:@"File-Key=="]);
    s = parse(@[@"-b",@"192.0.2.1",@"--port=2",@"--token=-override=="], env);
    assert(s.port == 2 && [s.token isEqual:@"-override=="] && [s.bind isEqual:@"192.0.2.1"]);
    for (NSString *bad in @[@"token: bad", @"token=bad#key", @"token=", @"token=words here"]) {
        assert([bad writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        assert(!parse(@[], @{@"HOME":home}));
        assert(parse(@[], env));
    }
    assert([fm removeItemAtPath:home error:nil]);
    for (NSString *bad in @[@"0",@"65536",@"+1",@"-1",@"80a"])
        assert(!parse(@[], @{@"PLAYER_PORT":bad}));
    for (NSString *bad in @[@"",@"=",@"a=b",@"two words",@"token\n",
        [@"x" stringByPaddingToLength:1025 withString:@"x" startingAtIndex:0]])
        assert(!parse(@[], @{@"PLAYER_TOKEN":bad}));
    assert(!parse(@[@"-t"], @{}));
    assert(!parse(@[@"--bind=300.0.0.1"], @{}));
}

static int connectPeer(Server *server, NSString *request, NSString *peer) {
    int sockets[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
    // The synchronous test server writes the entire page before we read it.
    int capacity = 128 * 1024;
    assert(setsockopt(sockets[1], SOL_SOCKET, SO_SNDBUF, &capacity, sizeof capacity) == 0);
    assert(setsockopt(sockets[0], SOL_SOCKET, SO_RCVBUF, &capacity, sizeof capacity) == 0);
    NSData *data = bytes(request);
    assert(write(sockets[0], data.bytes, data.length) == (ssize_t)data.length);
    shutdown(sockets[0], SHUT_WR);
    [server handle:sockets[1] peer:peer];
    close(sockets[1]);
    return sockets[0];
}

static int connectTo(Server *server, NSString *request) {
    return connectPeer(server, request, nil);
}

static NSString *receive(int fd) {
    NSMutableData *data = [NSMutableData data];
    char buffer[4096];
    ssize_t n;
    while ((n = recv(fd, buffer, sizeof buffer, MSG_DONTWAIT)) > 0)
        [data appendBytes:buffer length:n];
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static NSString *exchange(Server *server, NSString *request) {
    int fd = connectTo(server, request);
    NSString *result = receive(fd);
    close(fd);
    return result;
}

static NSString *get(Server *server, NSString *target) {
    return exchange(server, [NSString stringWithFormat:@"GET %@ HTTP/1.1\r\n\r\n", target]);
}

static NSDictionary *body(NSString *response) {
    NSString *text = [response componentsSeparatedByString:@"\r\n\r\n"].lastObject;
    return [NSJSONSerialization JSONObjectWithData:bytes(text) options:0 error:nil];
}

static void testAuth(void) {
    FakeMusic *music = [FakeMusic new];
    Server *s = [[Server alloc] initWithSettings:parse(@[@"-t",@"Secret"], @{}) music:music];
    NSString *html = get(s, @"/");
    assert([html containsString:@"data-ui-version="] && ![html containsString:@"__UI_VERSION__"]);
    NSString *desktop = get(s, @"/client");
    assert([desktop hasPrefix:@"HTTP/1.1 200 OK"] && [desktop containsString:@"Content-Type: text/html"]);
    assert([desktop containsString:@"Cache-Control: no-store"]);
    assert([desktop containsString:@"data-ui-version=\"" PLAYER_BUILD_ID "\""]);
    assert(![desktop containsString:@"__UI_VERSION__"]);
    for (NSString *path in @[@"web/artwork.css", @"web/client.js", @"web/cover.js"]) {
        NSString *asset = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        assert(asset.length && [desktop containsString:asset] && ![html containsString:asset]);
    }
    assert([exchange(s, @"POST /client HTTP/1.1\r\n\r\n") containsString:@"401 Unauthorized"]);
    assert([get(s, @"/client?token=Secret") containsString:@"401 Unauthorized"]);
    assert([body(get(s, @"/manifest.webmanifest"))[@"display"] isEqual:@"standalone"]);
    assert([get(s, @"/sw.js") containsString:@"text/javascript"]);
    assert([exchange(s, @"POST /sw.js HTTP/1.1\r\n\r\n") containsString:@"401 Unauthorized"]);
    // Health checks skip authentication on GET and never query Music.
    NSDictionary *health = body(get(s, @"/health"));
    assert([health[@"status"] isEqual:@"ok"] && [health[@"version"] isEqual:PLAYER_VERSION]);
    assert([health[@"build"] isEqual:@PLAYER_BUILD_ID] && [health[@"uptime_seconds"] integerValue] >= 0);
    assert([exchange(s, @"POST /health HTTP/1.1\r\n\r\n") containsString:@"401 Unauthorized"]);
    assert([get(s, @"/health?verbose=1") containsString:@"401 Unauthorized"]);
    NSString *denied = get(s, @"/now");
    assert([denied containsString:@"application/json"] && [body(denied)[@"code"] isEqual:@"unauthorized"]);
    for (NSString *headers in @[@"", @"Authorization: Bearer secret\r\n", @"Authorization: Basic Secret\r\n",
        @"X-Authorization: Bearer Secret\r\n", @"\r\nAuthorization: Bearer Secret\r\n",
        @"Authorization: Bearer Secret\r\nAuthorization: Bearer Secret\r\n"]) {
        NSString *req = [NSString stringWithFormat:@"POST /play HTTP/1.1\r\n%@\r\n", headers];
        NSString *response = exchange(s, req);
        assert([response containsString:@"401 Unauthorized"] && [response containsString:@"WWW-Authenticate: Bearer"]);
        assert(![response containsString:@"Secret"]);
    }
    for (NSString *target in @[@"/events", @"/events?once=1", @"/search?q=abc", @"/catalog/search?q=abc",
        @"/catalog/open?kind=song&id=1", @"/thumbnail?id=1", @"/track/play?id=1", @"/album", @"/playlists",
        @"/playlist/play?id=42", @"/artwork", @"/?token=Secret", @"/info", @"/seek?position=5", @"/lyrics", @"/album/play?id=1"])
        assert([get(s, target) containsString:@"401 Unauthorized"]);
    assert([exchange(s, @"GET /play HTTP/1.1\r\nAuthorization: Bearer Secret\r\n") containsString:@"400 Bad Request"]);
    NSString *forbidden = exchange(s, @"GET /play HTTP/1.1\r\nSec-Fetch-Site: same-site\r\n\r\n");
    assert([forbidden containsString:@"403 Forbidden"] && [body(forbidden)[@"code"] isEqual:@"forbidden"]);
    assert([exchange(s, @"POST /play HTTP/1.1\r\nSec-Fetch-Site: cross-site\r\n\r\n") containsString:@"403 Forbidden"]);
    assert([exchange(s, @"GET /health HTTP/1.1\r\nAuthorization: Bearer wrong\r\n\r\n") containsString:@"200 OK"]);
    assert([exchange(s, @"GET / HTTP/1.1\r\nAuthorization: Bearer wrong\r\n\r\n") containsString:@"200 OK"]);
    assert([exchange(s, @"GET /now HTTP/1.1\r\nAuthorization: Bearer wrong\r\n\r\n") containsString:@"401 Unauthorized"]);
    assert([body(get(s, @"/\033play"))[@"code"] isEqual:@"bad_request"]);
    assert(music.calls == 0);
    NSString *response = exchange(s, @"POST /play HTTP/1.1\r\nauthorization:\tbearer Secret \r\nSec-Fetch-Site: same-origin\r\n\r\n");
    assert([body(response)[@"action"] isEqual:@"play"]);
}

static void testCommands(void) {
    FakeMusic *music = [FakeMusic new];
    Server *s = [[Server alloc] initWithSettings:parse(@[], @{}) music:music];
    NSDictionary *info = body(get(s, @"/info"))[@"server"];
    assert([info[@"version"] isEqual:PLAYER_VERSION] && [info[@"endpoints"] count] == 29);
    for (NSString *path in info[@"endpoints"]) {
        if ([path isEqual:@"/events"] || [path isEqual:@"/artwork"] || [path isEqual:@"/health"] ||
            [path isEqual:@"/search"] || [path isEqual:@"/catalog/search"] || [path isEqual:@"/catalog/open"] ||
            [path isEqual:@"/thumbnail"]) continue;
        NSString *query = ([path isEqual:@"/playlist/play"] || [path isEqual:@"/track/play"] || [path isEqual:@"/album/play"]) ? @"?id=42" :
                          [path isEqual:@"/seek"] ? @"?position=42" :
                          [path isEqual:@"/volume/set"] ? @"?amount=42" : @"";
        NSDictionary *result = body(get(s, [path stringByAppendingString:query]));
        assert([result[@"action"] isEqual:[path substringFromIndex:1]]);
        if (query.length) assert([result[@"value"] integerValue] == 42);
        else if ([path hasPrefix:@"/volume/"]) assert([result[@"value"] integerValue] == 5);
    }
    assert([body(get(s, @"/volume/set?amount=0"))[@"value"] isEqual:@0]);
    assert([body(get(s, @"/volume/up?x=y&amount=100"))[@"value"] isEqual:@100]);
    NSDictionary *start = body(exchange(s, @"POST /playlist/play?id=51305 HTTP/1.1\r\n\r\n"));
    assert([start[@"action"] isEqual:@"playlist/play"] && [start[@"value"] isEqual:@51305]);
    NSString *empty = get(s, @"/playlist/play?id=99");
    assert([empty containsString:@"400 Bad Request"] && [body(empty)[@"code"] isEqual:@"playlist_empty"]);
    NSDictionary *song = body(exchange(s, @"POST /track/play?id=42 HTTP/1.1\r\n\r\n"));
    assert([song[@"action"] isEqual:@"track/play"] && [song[@"value"] isEqual:@42]);
    assert([body(get(s, @"/thumbnail?id=42"))[@"code"] isEqual:@"no_artwork"]);
    NSUInteger calls = music.calls;
    assert([body(get(s, @"/search?q=cafe+%26+tea"))[@"tracks"] count] == 3);
    assert([body(get(s, @"/search?q=cafe+tea"))[@"tracks"] count] == 3);
    assert([body(get(s, @"/search?q=BAND"))[@"tracks"] count] == 2);
    assert([body(get(s, @"/search?q=band+night"))[@"tracks"] count] == 1);
    assert([body(get(s, @"/search?q=guest+cafe"))[@"tracks"][0][@"id"] isEqual:@41]);
    assert([body(get(s, @"/search?q=band+solo"))[@"tracks"] count] == 0);
    assert([body(get(s, @"/search?q=guest"))[@"tracks"] count] == 1);
    NSDictionary *night = body(get(s, @"/search?q=night"));
    assert([night[@"tracks"][0][@"id"] isEqual:@42] && [night[@"playlists"] count] == 1);
    assert([night[@"playlists"][0][@"id"] isEqual:@70]);
    assert([body(get(s, @"/search?q=night+tea"))[@"playlists"] count] == 1);
    assert([body(get(s, @"/search?album=42"))[@"tracks"] count] == 2);
    assert([body(get(s, @"/search?album=99"))[@"tracks"] count] == 0);
    calls++;
    assert(music.calls == calls);
    NSDictionary *opened = body(exchange(s, @"POST /catalog/open?kind=song&id=1441164430 HTTP/1.1\r\n\r\n"));
    assert([opened[@"action"] isEqual:@"catalog/song"] && [opened[@"value"] integerValue] == 1441164430);
    calls++;
    assert(music.calls == calls);
    for (NSString *bad in @[@"/volume/set", @"/volume/up?amount=0", @"/volume/down?amount=101",
        @"/volume/set?amount=1&amount=2", @"/volume/up?amount=", @"/volume/set?amount=1.2",
        @"/playlist/play", @"/playlist/play?id=0", @"/playlist/play?id=-1", @"/playlist/play?id=1&id=2",
        @"/playlist/play?id=2147483648", @"/playlist/play?id=song",
        @"/search", @"/search?q=%20", @"/search?q=a&q=b", @"/search?q=%ZZ", @"/search?album=0",
        @"/catalog/search", @"/catalog/search?q=%20", @"/catalog/search?album=0",
        @"/catalog/open", @"/catalog/open?kind=podcast&id=1", @"/catalog/open?kind=song&id=0",
        @"/catalog/open?kind=song&id=1&extra=2",
        @"/track/play?id=-1", @"/thumbnail?id=1&id=2", @"/album/play", @"/album/play?id=x",
        @"/seek", @"/seek?position=-1", @"/seek?position=123456789"]) {
        NSString *response = get(s, bad);
        assert([response containsString:@"400 Bad Request"] && [response containsString:@"application/json"]);
        assert([body(response)[@"code"] hasPrefix:@"invalid_"] || [body(response)[@"code"] isEqual:@"missing_id"]);
    }
    NSDictionary *codes = @{@"/volume/set":@"invalid_amount", @"/playlist/play":@"missing_id",
        @"/playlist/play?id=0":@"invalid_id", @"/search?q=a&q=b":@"invalid_query",
        @"/search?q=%20":@"invalid_search", @"/search?album=0":@"invalid_album", @"/seek":@"invalid_position"};
    for (NSString *target in codes) {
        NSDictionary *error = body(get(s, target));
        assert([error[@"code"] isEqual:codes[target]] && [error[@"error"] length]);
    }
    assert([body(get(s, @"/missing"))[@"code"] isEqual:@"not_found"]);
    NSString *method = exchange(s, @"DELETE /now HTTP/1.1\r\n\r\n");
    assert([method containsString:@"405 Method Not Allowed"] && [body(method)[@"code"] isEqual:@"method_not_allowed"]);
    assert(music.calls == calls);
    music.fail = YES;
    for (NSString *path in @[@"/now", @"/info", @"/volume/up"]) {
        NSString *response = get(s, path);
        assert([response containsString:@"500 Internal Server Error"]);
        assert(body(response)[@"error"] || body(response)[@"music"][@"error"]);
    }
}

static void testCovers(void) {
    FakeMusic *music = [FakeMusic new];
    Server *s = [[Server alloc] initWithSettings:parse(@[], @{}) music:music];
    music.cover = @"1\na\n[]\nGIF89a123456";
    assert([get(s, @"/artwork?id=2") containsString:@"404 Not Found"]);
    assert([get(s, @"/artwork?id=1") hasSuffix:@"GIF89a123456"]);
    assert([get(s, @"/artwork") containsString:@"image/gif"]);
    music.cover = @"2\nb\n[]\nGIF89a123456";
    for (int i=0; i<2; i++) assert([get(s, @"/artwork") containsString:@"404 Not Found"]);
    music.cover = @"2\n\n[]\nGIF89a123456";
    assert([get(s, @"/artwork") containsString:@"image/gif"]);
    music.cover = @"2\nb\n[]\nRIFF0000WEBP";
    assert([get(s, @"/artwork") containsString:@"image/webp"]);
    music.cover = @"2\nb\n[]\n<html></html>";
    assert([get(s, @"/artwork") containsString:@"404 Not Found"]);
    // Requests for the same thumbnail at once share one load.
    unsigned char jpeg[16] = {0xff, 0xd8, 0xff};
    music.thumb = [NSData dataWithBytes:jpeg length:sizeof jpeg];
    NSUInteger calls = music.calls;
    dispatch_apply(6, DISPATCH_APPLY_AUTO, ^(size_t i) {
        (void)i;
        assert([[music thumbnail:7] isEqual:music.thumb]);
    });
    assert(music.calls == calls+1);
}

// Stand in for Apple: one search result whose picture and title the test sets.
@interface FakeFinder : CoverFinder
@property(nonatomic) NSUInteger calls;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSData *small, *large;
@end

@implementation FakeFinder
- (NSArray *)download:(NSArray<NSURL *> *)urls until:(NSTimeInterval)deadline {
    (void)deadline;
    _calls++;
    NSString *url = urls[0].absoluteString;
    if ([url hasPrefix:@"https://itunes.apple.com/search?"]) {
        if (!_title) return @[NSNull.null];
        assert([url containsString:@"term=Band%20Caf%C3%A9%20Tea%20"]);
        NSArray *results = @[@{@"collectionName":_title, @"artworkUrl100":@"https://is1.mzstatic.com/a.jpg/100x100bb.jpg"},
            @{@"collectionName":_title, @"artworkUrl100":@"https://example.com/100x100bb.jpg"}, @"unexpected"];
        NSData *found = [NSJSONSerialization dataWithJSONObject:@{@"results":results} options:0 error:nil];
        if (urls.count == 1) return @[found];
        // Only the lookup by ID finds this album.
        assert([urls[1].absoluteString isEqual:@"https://itunes.apple.com/lookup?id=7,8"]);
        return @[bytes(@"{\"results\":[]}"), found];
    }
    assert(urls.count == 1 && [url hasPrefix:@"https://is1.mzstatic.com/a.jpg/"]);
    return @[[url hasSuffix:@"/1200x1200bb.jpg"] ? _large : _small];
}
@end

// Draw a square on a background, both in shades of gray.
static NSData *picture(size_t size, double back, double front, CGRect square) {
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGContextRef context = CGBitmapContextCreate(NULL, size, size, 8, 0, gray, (CGBitmapInfo)kCGImageAlphaNone);
    CGColorSpaceRelease(gray);
    CGContextScaleCTM(context, size, size);
    CGContextSetGrayFillColor(context, back, 1);
    CGContextFillRect(context, CGRectMake(0, 0, 1, 1));
    CGContextSetGrayFillColor(context, front, 1);
    CGContextFillRect(context, square);
    CGImageRef image = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef out = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(out, image, NULL);
    assert(CGImageDestinationFinalize(out));
    CFRelease(out);
    CGImageRelease(image);
    return data;
}

static void testLargerCovers(void) {
    CGRect here = CGRectMake(0, 0, .5, .5), nearby = CGRectMake(.0625, 0, .5, .5), away = CGRectMake(.5, .5, .5, .5);
    NSData *cover = picture(300, 0, 1, here);
    NSData *(^find)(FakeFinder *, NSData *, uint64_t) = ^(FakeFinder *f, NSData *image, uint64_t key) {
        return [f larger:image key:key artist:@"Band feat. Guest" album:@"Café & Tea (Live)" ids:key == 10 ? @"7,8" : @""];
    };
    // The same picture in other shades is a match. A repeat uses the saved copy.
    FakeFinder *f = [FakeFinder new];
    f.title = @"Other";
    f.small = picture(100, .2, .7, here);
    f.large = picture(1200, .2, .7, here);
    assert(find(f, cover, 1) == f.large && find(f, cover, 1) == f.large && f.calls == 3);
    // Covers that are already large, or can't be read, need no search.
    assert(!find(f, picture(1000, 0, 1, here), 2) && !find(f, bytes(@"GIF89a123456"), 3) && f.calls == 3);
    // Apple's copy must be larger than the one in Music.
    f.large = cover;
    assert(!find(f, cover, 4));
    // Another picture never matches, and a near match needs the same title.
    f.large = picture(1200, 0, 1, here);
    f.small = picture(100, 0, 1, nearby);
    assert(!find(f, cover, 5));
    f.title = @"CAFE & TEA [Remastered]";
    assert(find(f, cover, 6) == f.large);
    f.small = picture(100, 0, 1, away);
    assert(!find(f, cover, 7));
    f.small = cover;
    assert(find(f, cover, 10) == f.large);
    // After a failed connection, songs go without a search for a while.
    f.title = nil;
    NSUInteger calls = f.calls;
    assert(!find(f, cover, 8) && !find(f, cover, 9) && f.calls == calls+1);
}

// When Music stops answering, the page and health checks must still respond.
static void testHungMusic(void) {
    FakeMusic *music = [FakeMusic new];
    music.entered = dispatch_semaphore_create(0);
    music.hang = dispatch_semaphore_create(0);
    Server *s = [[Server alloc] initWithSettings:parse(@[], @{}) music:music];
    dispatch_group_t group = dispatch_group_create();
    for (int i=0; i<24; i++) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            assert([get(s, @"/now") containsString:@"200 OK"]);
        });
    }
    for (int i=0; i<24; i++) dispatch_semaphore_wait(music.entered, DISPATCH_TIME_FOREVER);
    NSString *busy = get(s, @"/now");
    assert([busy containsString:@"503 Service Unavailable"] && [body(busy)[@"code"] isEqual:@"busy"]);
    assert([get(s, @"/health") containsString:@"200 OK"] && [get(s, @"/") containsString:@"200 OK"]);
    for (int i=0; i<24; i++) dispatch_semaphore_signal(music.hang);
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    music.hang = nil;
    assert([get(s, @"/now") containsString:@"200 OK"]);
    // The Mac's volume responds while a slow Music command holds the controls.
    music.hang = dispatch_semaphore_create(0);
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [music query:@"album/play" value:1];
    });
    dispatch_semaphore_wait(music.entered, DISPATCH_TIME_FOREVER);
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [music query:@"volume/up" value:5];
    });
    assert(!dispatch_semaphore_wait(music.entered, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)));
    for (int i=0; i<2; i++) dispatch_semaphore_signal(music.hang);
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
}

// A client that sends its request a byte at a time loses its slot.
static void testSlowRequest(void) {
    Server *s = [[Server alloc] initWithSettings:parse(@[], @{}) music:[FakeMusic new]];
    int sockets[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
    int client = sockets[0], peer = sockets[1];
    [NSThread detachNewThreadWithBlock:^{ while (write(client, "x", 1) == 1) usleep(100000); }];
    NSTimeInterval start = NSProcessInfo.processInfo.systemUptime;
    [s handle:peer peer:nil];
    assert(NSProcessInfo.processInfo.systemUptime - start < 8);
    close(peer);
    assert([receive(client) containsString:@"400 Bad Request"]);
}

static void testEvents(void) {
    FakeMusic *music = [FakeMusic new];
    Server *s = [[Server alloc] initWithSettings:parse(@[], @{}) music:music];
    NSString *html = get(s, @"/");
    NSString *page = [NSString stringWithContentsOfFile:@"index.html" encoding:NSUTF8StringEncoding error:nil];
    NSArray *peers = @[@"127.0.0.1", @"::1", @"::ffff:127.0.0.1", @"-", @"192.0.2.10", @"2001:db8::2"];
    int streams[16];
    for (int i=0; i<16; i++) {
        streams[i] = connectPeer(s, @"GET /events HTTP/1.1\r\n\r\n", i < 6 ? peers[i] : nil);
        NSString *headers = receive(streams[i]);
        NSString *remote = i == 4 || i == 5 ? @"yes" : @"no";
        assert([headers containsString:[@"X-Player-Remote: " stringByAppendingString:remote]]);
        assert([headers containsString:@"text/event-stream"]);
        assert([headers containsString:@"X-Player-Version: " PLAYER_BUILD_ID]);
    }
    assert([get(s, @"/events") containsString:@"503 Service Unavailable"]);
    [s publish];
    assert(music.calls == 1);
    for (int i=0; i<16; i++) {
        NSString *frame = receive(streams[i]);
        assert([frame hasPrefix:@"data: {"] && [frame hasSuffix:@"\n\n"] && [frame containsString:@"events"]);
        NSData *payload = bytes([frame substringFromIndex:6]);
        NSDictionary *event = [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil];
        NSString *version = event[@"uiVersion"];
        assert(version.length && [html hasSuffix:[page stringByReplacingOccurrencesOfString:@"__UI_VERSION__" withString:version]]);
    }
    [s heartbeat];
    assert(music.calls == 1);
    for (int i=0; i<16; i++) assert([receive(streams[i]) isEqual:@": heartbeat\n\n"]);
    // Simulate a change in Music with no command from any remote.
    music.playback = @{@"state":@"paused", @"position":@32, @"volume":@23, @"muted":@YES,
                       @"musicVolume":@82, @"musicMuted":@NO, @"shuffle":@YES, @"repeat":@"one"};
    [s publish];
    assert(music.calls == 2);
    NSDictionary *expected = body(get(s, @"/events?once=1"));
    for (NSString *key in music.playback) assert([expected[key] isEqual:music.playback[key]]);
    for (int i=0; i<16; i++) {
        NSString *frame = receive(streams[i]);
        assert([frame hasPrefix:@"data: "]);
        NSData *payload = bytes([frame substringFromIndex:6]);
        assert([[NSJSONSerialization JSONObjectWithData:payload options:0 error:nil] isEqual:expected]);
        close(streams[i]);
    }
    music.playback = nil;
    // A heartbeat retires disconnected streams without another Music query.
    [s heartbeat];
    [s publish];
    assert(music.calls == 3);
    NSDictionary *once = body(get(s, @"/events?once=1"));
    assert([once[@"action"] isEqual:@"events"] && [once[@"uiVersion"] isEqual:@PLAYER_BUILD_ID]);
    assert(music.calls == 4);
}

// The handler counts calls in its own scope, which shows whether a request
// reused a worker. It never touches Music or the system volume.
static void testScripts(void) {
    NSString *echo = @"var calls = 0;\n"
        "function run(argv) {\n"
        "  calls++;\n"
        "  if (argv[0] === 'fail') throw Error('fail');\n"
        "  if (argv[0] === 'big') return 'x'.repeat(Number(argv[1]));\n"
        "  if (argv[0] === 'wait') delay(1);\n"
        "  if (argv[0] === 'pid') return String($.NSProcessInfo.processInfo.processIdentifier);\n"
        "  if (argv[0] === 'data') return $.NSData.alloc.initWithBase64EncodedStringOptions('/9gKAP8=', 0);\n"
        "  if (argv[0] === 'empty') return $.NSData.data;\n"
        "  return JSON.stringify({action: argv[0], value: Number(argv[1]), calls: calls, text: '♪'});\n"
        "}";
    ScriptPool *pool = [[ScriptPool alloc] initWithHandlers:@{@"echo":echo}
        environment:NSProcessInfo.processInfo.environment size:1 uses:4 idle:60];
    NSDictionary *(^call)(NSString *, NSInteger) = ^NSDictionary *(NSString *action, NSInteger value) {
        NSData *data = [pool call:@"echo" action:action value:value limit:1024];
        return data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    };
    NSDictionary *first = call(@"now", 7);
    assert([first[@"action"] isEqual:@"now"] && [first[@"value"] isEqual:@7] && [first[@"text"] isEqual:@"♪"]);
    assert([call(@"next", 0)[@"calls"] isEqual:@2]);
    assert(!call(@"fail", 0));
    assert(![pool call:@"missing" action:@"now" value:0 limit:1024]);
    // The fourth request retired the worker.
    assert([call(@"now", 0)[@"calls"] isEqual:@1]);
    // An oversized reply stops the worker instead of buffering it.
    assert(![pool call:@"echo" action:@"big" value:2048 limit:1024]);
    assert([call(@"now", 0)[@"calls"] isEqual:@1]);
    // A busy pool answers from a temporary worker.
    __block NSDictionary *slow = nil;
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ slow = call(@"wait", 0); });
    usleep(300000);
    assert([call(@"now", 0)[@"calls"] isEqual:@1]);
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    assert([slow[@"calls"] isEqual:@2]);
    // Covers arrive as raw bytes, including newlines and zeros.
    NSData *binary = [pool call:@"echo" action:@"data" value:0 limit:1024];
    assert([binary isEqual:[NSData dataWithBytes:"\xff\xd8\n\0\xff" length:5]]);
    assert(![pool call:@"echo" action:@"empty" value:0 limit:1024]);
    // A worker that dies between requests is replaced without failing the next one.
    pid_t (^worker)(ScriptPool *) = ^pid_t(ScriptPool *p) {
        NSData *pid = [p call:@"echo" action:@"pid" value:0 limit:1024];
        return [[NSString alloc] initWithData:pid encoding:NSUTF8StringEncoding].intValue;
    };
    pid_t first_pid = worker(pool);
    assert(first_pid > 0 && kill(first_pid, SIGKILL) == 0);
    usleep(300000);
    pid_t next = worker(pool);
    assert(next > 0 && next != first_pid);
    // A burst starts two workers. The one left idle stops when the other is used again.
    ScriptPool *pair = [[ScriptPool alloc] initWithHandlers:@{@"echo":echo}
        environment:NSProcessInfo.processInfo.environment size:2 uses:100 idle:0.5];
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [pair call:@"echo" action:@"wait" value:0 limit:1024];
    });
    usleep(300000);
    pid_t extra = worker(pair);
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    usleep(700000);
    pid_t kept = worker(pair);
    assert(extra > 0 && kept != extra);
    usleep(300000);
    assert(kill(extra, 0) != 0 && kill(kept, 0) == 0);
}

@interface WatchedServer : Server
@property(nonatomic) NSUInteger changes;
@end

@implementation WatchedServer
- (void)musicChanged {
    self.changes++;
}
@end

// Use a private name so other listeners never see a fake Music change.
static void testNotifications(void) {
    WatchedServer *s = [[WatchedServer alloc] initWithSettings:parse(@[], @{}) music:[FakeMusic new]];
    NSString *name = [@"player.test." stringByAppendingString:NSUUID.UUID.UUIDString];
    [s observe:name];
    [NSDistributedNotificationCenter.defaultCenter postNotificationName:name object:nil
                                                               userInfo:nil deliverImmediately:YES];
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!s.changes && end.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    assert(s.changes == 1);
}

@interface FakeCatalog : CoverFinder
@property(nonatomic) BOOL fail;
@end

@implementation FakeCatalog
- (NSArray *)download:(NSArray<NSURL *> *)urls until:(NSTimeInterval)deadline {
    (void)deadline;
    // Apple limits requests per minute, so each catalog call may send only one.
    assert(urls.count == 1);
    NSMutableArray *out = [NSMutableArray array];
    for (NSURL *u in urls) {
        if (_fail) { [out addObject:NSNull.null]; continue; }
        NSString *s = u.absoluteString;
        NSArray *results = @[];
        if ([s containsString:@"lookup?id=1441164426&entity=song&limit=200"]) {
            results = @[
                @{@"wrapperType":@"collection", @"collectionId":@1441164426},
                @{@"kind":@"song", @"trackId":@2, @"trackName":@"Two", @"artistName":@"Band",
                  @"collectionName":@"Abbey", @"collectionId":@1441164426, @"trackTimeMillis":@180000,
                  @"discNumber":@1, @"trackNumber":@2, @"artworkUrl100":@"https://is1.mzstatic.com/a.jpg"},
                @{@"kind":@"song", @"trackId":@1, @"trackName":@"One", @"artistName":@"Band",
                  @"collectionName":@"Abbey", @"collectionId":@1441164426, @"trackTimeMillis":@120000,
                  @"discNumber":@1, @"trackNumber":@1, @"artworkUrl100":@"https://evil.example/a.jpg"}
            ];
        } else if ([s containsString:@"entity=song,album,musicArtist"]) {
            results = @[
                @{@"wrapperType":@"collection", @"collectionId":@1441164426, @"collectionName":@"Abbey Road",
                  @"artistName":@"The Beatles", @"trackCount":@17,
                  @"artworkUrl100":@"https://is1.mzstatic.com/al.jpg"},
                @{@"wrapperType":@"artist", @"artistId":@136975, @"artistName":@"The Beatles", @"primaryGenreName":@"Rock"},
                @{@"wrapperType":@"track", @"kind":@"song", @"trackId":@10, @"trackName":@"Come Together",
                  @"artistName":@"The Beatles", @"collectionName":@"Abbey Road", @"collectionId":@1441164426,
                  @"trackTimeMillis":@259000, @"artworkUrl100":@"https://is1.mzstatic.com/s.jpg"},
                @{@"wrapperType":@"track", @"kind":@"music-video", @"trackId":@11, @"trackName":@"Abbey Road (Documentary)"}
            ];
        }
        [out addObject:[NSJSONSerialization dataWithJSONObject:@{@"results":results} options:0 error:nil]];
    }
    return out;
}
@end

static void testCatalogSearch(void) {
    FakeMusic *music = [FakeMusic new];
    FakeCatalog *catalog = [FakeCatalog new];
    music.covers = catalog;
    Server *s = [[Server alloc] initWithSettings:parse(@[], @{}) music:music];
    NSDictionary *found = body(get(s, @"/catalog/search?q=beatles+abbey"));
    assert([found[@"songs"] count] == 1 && [found[@"songs"][0][@"name"] isEqual:@"Come Together"]);
    assert([found[@"albums"] count] == 1 && [found[@"albums"][0][@"id"] integerValue] == 1441164426);
    assert([found[@"artists"] count] == 1 && [found[@"artists"][0][@"name"] isEqual:@"The Beatles"]);
    NSDictionary *album = body(get(s, @"/catalog/search?album=1441164426"));
    assert([album[@"songs"] count] == 2 && [album[@"songs"][0][@"id"] isEqual:@1]);
    assert([album[@"songs"][0][@"artwork"] isEqual:@""]);
    assert([album[@"songs"][1][@"artwork"] isEqual:@"https://is1.mzstatic.com/a.jpg"]);
    catalog.fail = YES;
    NSString *offline = get(s, @"/catalog/search?q=beatles");
    assert([offline containsString:@"503 Service Unavailable"] && [body(offline)[@"code"] isEqual:@"catalog_unavailable"]);
}

static uint16_t freePort(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    assert(fd >= 0);
    struct sockaddr_in addr = {.sin_len=sizeof addr, .sin_family=AF_INET, .sin_addr.s_addr=htonl(INADDR_LOOPBACK)};
    assert(bind(fd, (struct sockaddr *)&addr, sizeof addr) == 0);
    socklen_t len = sizeof addr;
    assert(getsockname(fd, (struct sockaddr *)&addr, &len) == 0);
    close(fd);
    return ntohs(addr.sin_port);
}

static BOOL runTool(NSString *path, NSArray<NSString *> *args) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:path];
    task.arguments = args;
    task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return NO;
    [task waitUntilExit];
    return task.terminationStatus == 0;
}

// Large covers over TLS must drain completely instead of being cut off when
// Connection's dealloc cancels the nw_connection.
static void testLargeTLSResponse(void) {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
                     [@"player-tls-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    assert([NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                                    attributes:nil error:nil]);
    NSString *key = [dir stringByAppendingPathComponent:@"k.pem"];
    NSString *cert = [dir stringByAppendingPathComponent:@"c.pem"];
    NSString *p12 = [dir stringByAppendingPathComponent:@"t.p12"];
    assert(runTool(@"/usr/bin/openssl", @[@"req", @"-x509", @"-newkey", @"rsa:2048", @"-nodes",
        @"-keyout", key, @"-out", cert, @"-days", @"1", @"-subj", @"/CN=127.0.0.1"]));
    assert(runTool(@"/usr/bin/openssl", @[@"pkcs12", @"-export", @"-out", p12, @"-inkey", key,
        @"-in", cert, @"-passout", @"pass:changeit"]));

    uint16_t port = freePort();
    Settings *settings = parse(@[@"--bind", @"127.0.0.1", @"--port", @(port).stringValue, @"--tls", p12],
                               @{@"PLAYER_TLS_PASSWORD":@"changeit"});
    assert(settings);
    NSMutableData *large = [NSMutableData dataWithLength:2 * 1024 * 1024];
    uint8_t *p = large.mutableBytes;
    for (NSUInteger i = 0; i < large.length; i++) p[i] = (uint8_t)(i * 31 + 7);
    NSData *headers = bytes([NSString stringWithFormat:
        @"HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
        (unsigned long)large.length]);
    dispatch_semaphore_t handlerDone = dispatch_semaphore_create(0);
    __block NSTimeInterval respondedAt = 0;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [Connection listenTLS:settings handler:^(Connection *client, NSString *peer) {
            (void)peer;
            char req[1024];
            [client read:req length:sizeof req];
            [client respond:headers body:large];
            respondedAt = NSProcessInfo.processInfo.systemUptime;
            dispatch_semaphore_signal(handlerDone);
        }];
    });

    // Connect a TLS client that reads in small chunks with pauses, then closes.
    nw_parameters_t params = nw_parameters_create_secure_tcp(^(nw_protocol_options_t options) {
        sec_protocol_options_t tls = nw_tls_copy_sec_protocol_options(options);
        sec_protocol_options_set_verify_block(tls, ^(sec_protocol_metadata_t m, sec_trust_t t,
                                                     sec_protocol_verify_complete_t complete) {
            (void)m; (void)t; complete(true);
        }, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    }, NW_PARAMETERS_DEFAULT_CONFIGURATION);
    dispatch_queue_t q = dispatch_queue_create("player.tls.test", DISPATCH_QUEUE_SERIAL);
    nw_connection_t conn = nil;
    for (int attempt = 0; attempt < 40; attempt++) {
        nw_endpoint_t ep = nw_endpoint_create_host("127.0.0.1", @(port).stringValue.UTF8String);
        nw_connection_t c = nw_connection_create(ep, params);
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        __block BOOL ok = NO, settled = NO;
        nw_connection_set_queue(c, q);
        nw_connection_set_state_changed_handler(c, ^(nw_connection_state_t state, nw_error_t error) {
            (void)error;
            if (settled) return;
            if (state == nw_connection_state_ready) { ok = settled = YES; dispatch_semaphore_signal(ready); }
            else if (state == nw_connection_state_failed || state == nw_connection_state_waiting) {
                settled = YES;
                dispatch_semaphore_signal(ready);
            }
        });
        nw_connection_start(c);
        dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC));
        __block BOOL connected = NO;
        dispatch_sync(q, ^{ settled = YES; connected = ok; });
        if (connected) { conn = c; break; }
        nw_connection_cancel(c);
        usleep(50000);
    }
    assert(conn != nil);

    NSData *reqData = bytes(@"GET /artwork HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
    dispatch_semaphore_t sent = dispatch_semaphore_create(0);
    nw_connection_send(conn, dispatch_data_create(reqData.bytes, reqData.length, NULL, ^{ (void)reqData; }),
        NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^(nw_error_t error) {
            assert(!error);
            dispatch_semaphore_signal(sent);
        });
    assert(!dispatch_semaphore_wait(sent, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)));

    NSMutableData *received = [NSMutableData dataWithCapacity:headers.length + large.length];
    NSUInteger expected = headers.length + large.length;
    while (received.length < expected) {
        dispatch_semaphore_t got = dispatch_semaphore_create(0);
        __block BOOL failed = NO, eof = NO;
        nw_connection_receive(conn, 1, 16384,
            ^(dispatch_data_t data, nw_content_context_t context, bool complete, nw_error_t error) {
                (void)context;
                if (data) [received appendData:(NSData *)data];
                if (error) failed = YES;
                if (complete) eof = YES;
                dispatch_semaphore_signal(got);
            });
        assert(!dispatch_semaphore_wait(got, dispatch_time(DISPATCH_TIME_NOW, 10*NSEC_PER_SEC)));
        assert(!failed);
        if (eof) break;
        if (received.length % (256 * 1024) < 16384) usleep(10000);
    }
    assert(received.length == expected);
    assert([[received subdataWithRange:NSMakeRange(headers.length, large.length)] isEqual:large]);
    // Server must still be draining until we close our side.
    usleep(100000);
    NSTimeInterval closedAt = NSProcessInfo.processInfo.systemUptime;
    nw_connection_cancel(conn);
    assert(!dispatch_semaphore_wait(handlerDone, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)));
    assert(respondedAt >= closedAt - 0.02);
    [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
}

int main(void) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        testSettings();
        testAuth();
        testCommands();
        testCatalogSearch();
        testCovers();
        testLargerCovers();
        testEvents();
        // These mostly wait, so run them side by side.
        dispatch_apply(3, DISPATCH_APPLY_AUTO, ^(size_t i) {
            @autoreleasepool { i == 0 ? testScripts() : i == 1 ? testSlowRequest() : testHungMusic(); }
        });
        testNotifications();
        testLargeTLSResponse();
        puts("All twelve test groups passed.");
    }
    return 0;
}
