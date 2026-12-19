#import <Foundation/Foundation.h>

#define PLAYER_VERSION @"1.0.0"

@interface Settings : NSObject
@property(nonatomic, readonly) NSString *bind;
@property(nonatomic, readonly) uint16_t port;
@property(nonatomic, readonly) NSString *token;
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
