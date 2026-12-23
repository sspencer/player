#import "Player.h"
#import <Network/Network.h>
#import <Security/Security.h>
#import <fcntl.h>
#import <unistd.h>

static sec_identity_t loadIdentity(Settings *settings) {
    if (@available(macOS 15.0, *)) {
        NSError *error = nil;
        NSData *data = [NSData dataWithContentsOfFile:settings.tls options:0 error:&error];
        if (!data) {
            fprintf(stderr, "TLS: %s\n", error.localizedDescription.UTF8String);
            return nil;
        }
        NSDictionary *options = @{(__bridge id)kSecImportExportPassphrase:settings.tlsPassword,
                                  (__bridge id)kSecImportToMemoryOnly:@YES};
        CFArrayRef items = NULL;
        OSStatus status = SecPKCS12Import((__bridge CFDataRef)data, (__bridge CFDictionaryRef)options, &items);
        __attribute__((objc_precise_lifetime)) NSArray *entries = CFBridgingRelease(items);
        NSDictionary *entry = entries.firstObject;
        SecIdentityRef identity = (__bridge SecIdentityRef)entry[(__bridge id)kSecImportItemIdentity];
        if (status || !identity) {
            fprintf(stderr, "TLS: check the PKCS#12 identity and PLAYER_TLS_PASSWORD (status %d)\n", (int)status);
            return nil;
        }
        NSArray *chain = entry[(__bridge id)kSecImportItemCertChain];
        return chain.count > 1 ? sec_identity_create_with_certificates(identity,
            (__bridge CFArrayRef)[chain subarrayWithRange:NSMakeRange(1, chain.count-1)]) : sec_identity_create(identity);
    }
    fprintf(stderr, "TLS requires macOS 15 or later for in-memory certificate import\n");
    return nil;
}

@implementation Connection {
    int _socket;
    BOOL _ownsSocket;
    nw_connection_t _tls;
    NSUInteger _pending;
    BOOL _failed;
}

- (instancetype)initWithSocket:(int)socket {
    if ((self = [super init])) _socket = socket;
    return self;
}

- (void)dealloc {
    if (_ownsSocket) close(_socket);
    if (_tls) nw_connection_cancel(_tls);
}

// Network callbacks run independently of the bounded request workers.
// Never capture a caller's stack buffer in a callback that may outlive a timeout.
- (ssize_t)read:(void *)buffer length:(size_t)length {
    if (!_tls) return read(_socket, buffer, length);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSData *received;
    nw_connection_receive(_tls, 1, (uint32_t)length,
        ^(dispatch_data_t data, nw_content_context_t context, bool complete, nw_error_t error) {
            (void)context; (void)complete; (void)error;
            received = (NSData *)data;
            dispatch_semaphore_signal(done);
        });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC))) return 0;
    [received getBytes:buffer length:received.length];
    return received.length;
}

static dispatch_data_t payload(NSData *data) {
    return dispatch_data_create(data.bytes, data.length, NULL, ^{ (void)data; });
}

// A large cover can take a slow network many seconds. Bound the whole reply so
// that a client reading a byte at a time cannot hold a slot. Plain sockets also
// fail after five seconds without progress.
- (void)respond:(NSData *)headers body:(NSData *)body {
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, 60*NSEC_PER_SEC);
    if (_tls) {
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block BOOL ok = NO;
        nw_connection_send(_tls, dispatch_data_create_concat(payload(headers), payload(body)),
            NW_CONNECTION_FINAL_MESSAGE_CONTEXT, true, ^(nw_error_t error) {
                ok = !error;
                dispatch_semaphore_signal(done);
            });
        if (dispatch_semaphore_wait(done, deadline) || !ok) return;
        // nw_connection_send completes once bytes are queued, not when the peer
        // has read them. Wait for the peer to close after receiving the reply
        // so dealloc's nw_connection_cancel cannot truncate large covers.
        NSTimeInterval end = NSProcessInfo.processInfo.systemUptime + 10;
        for (int i = 0; i < 16; i++) {
            NSTimeInterval left = end - NSProcessInfo.processInfo.systemUptime;
            if (left <= 0) break;
            dispatch_semaphore_t drained = dispatch_semaphore_create(0);
            __block BOOL closed = YES;
            nw_connection_receive(_tls, 1, 1024,
                ^(dispatch_data_t data, nw_content_context_t context, bool complete, nw_error_t error) {
                    (void)data; (void)context;
                    closed = complete || error != nil;
                    dispatch_semaphore_signal(drained);
                });
            if (dispatch_semaphore_wait(drained, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(left*NSEC_PER_SEC))) || closed) break;
        }
        return;
    }
    for (NSData *data in @[headers, body]) {
        const uint8_t *bytes = data.bytes;
        NSUInteger left = data.length;
        while (left && dispatch_time(DISPATCH_TIME_NOW, 0) < deadline) {
            ssize_t n = write(_socket, bytes, MIN(left, 64 * 1024));
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return;
            left -= n;
            bytes += n;
        }
    }
}

// SSE clients outlive the request worker. Bound outstanding frames so that
// one stalled reader can neither block publication nor accumulate messages.
- (BOOL)stream:(NSData *)data {
    if (!_tls) {
        if (!_ownsSocket) {
            _socket = fcntl(_socket, F_DUPFD_CLOEXEC, 0);
            if (_socket < 0) return NO;
            _ownsSocket = YES;
        }
        return send(_socket, data.bytes, data.length, MSG_DONTWAIT) == (ssize_t)data.length;
    }
    @synchronized (self) {
        if (_failed || _pending >= 3) return NO;
        _pending++;
    }
    __weak Connection *weak = self;
    nw_connection_send(_tls, payload(data), NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^(nw_error_t error) {
        Connection *client = weak;
        if (!client) return;
        @synchronized (client) {
            client->_pending--;
            if (error) client->_failed = YES;
        }
    });
    return YES;
}

+ (int)listenTLS:(Settings *)settings handler:(void (^)(Connection *, NSString *))handler {
    sec_identity_t identity = loadIdentity(settings);
    if (!identity) return 1;
    nw_parameters_t params = nw_parameters_create_secure_tcp(^(nw_protocol_options_t options) {
        sec_protocol_options_t tls = nw_tls_copy_sec_protocol_options(options);
        sec_protocol_options_set_local_identity(tls, identity);
        sec_protocol_options_set_min_tls_protocol_version(tls, tls_protocol_version_TLSv12);
        sec_protocol_options_add_tls_application_protocol(tls, "http/1.1");
    }, NW_PARAMETERS_DEFAULT_CONFIGURATION);
    nw_endpoint_t local = nw_endpoint_create_host(settings.bind.UTF8String, @(settings.port).stringValue.UTF8String);
    nw_parameters_set_local_endpoint(params, local);
    dispatch_queue_t queue = dispatch_queue_create("player.tls", DISPATCH_QUEUE_SERIAL);
    dispatch_semaphore_t slots = dispatch_semaphore_create(requestSlots);
    __block BOOL ready = NO;
    // Fail at startup if the address is unavailable. Once it has worked, a
    // listener that stops is replaced so a network change cannot end the server.
    do {
        nw_listener_t listener = nw_listener_create(params);
        if (!listener) return 1;
        dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
        nw_listener_set_queue(listener, queue);
        nw_listener_set_state_changed_handler(listener, ^(nw_listener_state_t state, nw_error_t error) {
            if (state == nw_listener_state_ready) {
                ready = YES;
                printf("Listening on https://%s:%u auth=%s\n", settings.bind.UTF8String, settings.port,
                       settings.token ? "bearer" : "off");
                fflush(stdout);
            } else if (state == nw_listener_state_failed || state == nw_listener_state_waiting) {
                fprintf(stderr, "TLS listener stopped (error %d)\n", error ? nw_error_get_error_code(error) : 0);
                dispatch_semaphore_signal(stopped);
            }
        });
        nw_listener_set_new_connection_handler(listener, ^(nw_connection_t connection) {
            if (dispatch_semaphore_wait(slots, DISPATCH_TIME_NOW)) {
                nw_connection_cancel(connection);
                return;
            }
            nw_connection_set_queue(connection, queue);
            nw_connection_start(connection);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @autoreleasepool {
                    Connection *client = [Connection new];
                    client->_tls = connection;
                    nw_endpoint_t endpoint = nw_connection_copy_endpoint(connection);
                    handler(client, @(nw_endpoint_get_hostname(endpoint) ?: "-"));
                }
                dispatch_semaphore_signal(slots);
            });
        });
        nw_listener_start(listener);
        dispatch_semaphore_wait(stopped, DISPATCH_TIME_FOREVER);
        nw_listener_cancel(listener);
        if (ready) sleep(1);
    } while (ready);
    return 1;
}
@end
