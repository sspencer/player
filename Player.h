#import <Foundation/Foundation.h>

#define PLAYER_VERSION @"1.0.0"

@interface Settings : NSObject
@property(nonatomic, readonly) NSString *bind;
@property(nonatomic, readonly) uint16_t port;
@property(nonatomic, readonly) NSString *token;
@property(nonatomic, readonly) NSString *tls;
@property(nonatomic, readonly) NSString *tlsPassword;
+ (instancetype)parse:(NSArray<NSString *> *)args environment:(NSDictionary *)env
                error:(NSString **)error;
@end

// Long-lived osascript processes. Each handler's source defines run(argv).
// Workers retire after `uses` requests, or once others have done all the work
// for `idle` seconds. Requests beyond `size` concurrent calls get a temporary
// worker.
@interface ScriptPool : NSObject
- (instancetype)initWithHandlers:(NSDictionary<NSString *, NSString *> *)handlers
                     environment:(NSDictionary *)environment size:(NSUInteger)size uses:(NSUInteger)uses
                            idle:(NSTimeInterval)idle;
- (NSData *)call:(NSString *)handler action:(NSString *)action value:(NSInteger)value limit:(NSUInteger)limit;
@end

// Find a larger copy of a cover in Apple's catalog, by name and by any catalog
// IDs, separated by commas. Calls must not overlap.
@interface CoverFinder : NSObject
// Return each reply's data, or NSNull if it failed or missed the deadline.
- (NSArray *)download:(NSArray<NSURL *> *)urls until:(NSTimeInterval)deadline;
- (NSData *)larger:(NSData *)image key:(uint64_t)key artist:(NSString *)artist album:(NSString *)album
              ids:(NSString *)ids;
@end

// The entries in an iTunes API reply from download:, or nil if it failed.
NSArray<NSDictionary *> *catalogEntries(id reply);
// A cover link from such an entry, or nil unless it is HTTPS on Apple's image host.
NSURL *coverURL(id link);

@interface Music : NSObject
@property(nonatomic) CoverFinder *covers;
- (NSData *)run:(NSString *)action value:(NSInteger)value;
- (NSDictionary *)query:(NSString *)action value:(NSInteger)value;
- (NSDictionary *)search:(NSString *)text album:(NSInteger)album;
- (NSDictionary *)catalogSearch:(NSString *)text album:(NSInteger)album;
- (NSData *)thumbnail:(NSInteger)track;
- (NSData *)artwork:(NSString *)query contentType:(NSString **)mime;
@end

// Follow the Mac's default output device on the main queue.
@interface AudioOutput : NSObject
- (instancetype)initWithChangeHandler:(dispatch_block_t)changed;
@end

@interface Server : NSObject
- (instancetype)initWithSettings:(Settings *)settings music:(Music *)music;
- (int)serve;
- (void)handle:(int)fd peer:(NSString *)peer;
- (void)publish;
- (void)heartbeat;
// Install both observers on the main thread and run its run loop.
- (void)observe:(NSString *)name;
- (void)observeAudioOutput;
- (void)musicChanged;
@end

// Requests handled at once. Event streams leave their slot after subscribing.
static const long requestSlots = 32;

// A socket borrowed for one request or a Network.framework TLS connection.
@interface Connection : NSObject
- (instancetype)initWithSocket:(int)socket;
- (ssize_t)read:(void *)buffer length:(size_t)length;
- (void)respond:(NSData *)headers body:(NSData *)body;
- (BOOL)stream:(NSData *)data;
+ (int)listenTLS:(Settings *)settings handler:(void (^)(Connection *, NSString *))handler;
@end
