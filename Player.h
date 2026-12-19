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

@interface Music : NSObject
- (NSData *)run:(NSString *)action value:(NSInteger)value;
- (NSDictionary *)query:(NSString *)action value:(NSInteger)value;
- (NSArray *)search:(NSString *)text album:(NSInteger)album;
- (NSData *)thumbnail:(NSInteger)track;
- (NSData *)artwork:(NSString *)query contentType:(NSString **)mime;
@end

@interface Server : NSObject
- (instancetype)initWithSettings:(Settings *)settings music:(Music *)music;
- (int)serve;
- (void)handle:(int)fd peer:(NSString *)peer;
- (void)publish;
@end

// A socket borrowed for one request or a Network.framework TLS connection.
@interface Connection : NSObject
- (instancetype)initWithSocket:(int)socket;
- (ssize_t)read:(void *)buffer length:(size_t)length;
- (void)respond:(NSData *)headers body:(NSData *)body;
- (BOOL)stream:(NSData *)data;
+ (int)listenTLS:(Settings *)settings handler:(void (^)(Connection *, NSString *))handler;
@end
