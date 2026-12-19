#import "Player.h"
#import <arpa/inet.h>

static NSString *trim(NSString *s) {
    return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// Only fill missing keys. Invalid settings in a lower-priority source
// cannot override a value already supplied by the caller.
static NSString *readConfig(NSString *home, NSMutableDictionary *values) {
    if (!home.length || values.count == 4) return nil;
    NSString *path = [home stringByAppendingPathComponent:@".config/player/config.ini"];
    NSError *error = nil;
    NSString *file = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&error];
    if (!file) return error.code == NSFileReadNoSuchFileError ? nil : error.localizedDescription;

    NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@" \t=:"];
    NSCharacterSet *comments = [NSCharacterSet characterSetWithCharactersInString:@"#;"];
    for (NSString *raw in [file componentsSeparatedByString:@"\n"]) {
        if (values.count == 4) break;
        if ([raw containsString:@"\0"]) return @"invalid config file";
        NSString *line = trim(raw);
        NSUInteger end = [line rangeOfCharacterFromSet:separators].location;
        if (end == NSNotFound) end = line.length;
        NSString *key = [line substringToIndex:end].lowercaseString;
        if (![@[@"port", @"bind", @"token", @"tls"] containsObject:key] || values[key]) continue;
        NSString *rest = trim([line substringFromIndex:end]);
        if (![rest hasPrefix:@"="]) return [NSString stringWithFormat:@"expected %@ = VALUE", key];
        NSString *value = [rest substringFromIndex:1];
        NSUInteger pos = [value rangeOfCharacterFromSet:comments].location;
        // Don't truncate a token containing an invalid character.
        if (pos != NSNotFound && (![key isEqual:@"token"] || !pos ||
            [NSCharacterSet.whitespaceCharacterSet characterIsMember:[value characterAtIndex:pos-1]]))
            value = [value substringToIndex:pos];
        values[key] = trim(value);
    }
    return nil;
}

@implementation Settings
+ (instancetype)parse:(NSArray<NSString *> *)args environment:(NSDictionary *)env
                error:(NSString **)error {
    NSDictionary *keys = @{@"-p":@"port", @"--port":@"port", @"-t":@"token",
                           @"--token":@"token", @"-b":@"bind", @"--bind":@"bind", @"--tls":@"tls"};
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < args.count; i++) {
        NSString *arg = args[i];
        if ([arg isEqual:@"--version"] || [arg isEqual:@"--help"] || [arg isEqual:@"-h"]) {
            puts([arg isEqual:@"--version"] ? [@"player " stringByAppendingString:PLAYER_VERSION].UTF8String :
                 "Usage: player [-p PORT | --port PORT | PORT] [-t TOKEN | --token TOKEN] [-b IP | --bind IP] [--tls FILE.p12]\n"
                 "       player [--help | --version]\n"
                 "Long options accept --name=value. Use --token=VALUE for a leading dash.\n"
                 "Options override PLAYER_PORT, PLAYER_TOKEN, PLAYER_BIND and PLAYER_TLS, then ~/.config/player/config.ini.\n"
                 "PLAYER_TLS_PASSWORD overrides the default PKCS#12 password (changeit).\n"
                 "Defaults to 0.0.0.0:8888 with authentication off.");
            *error = nil;
            return nil;
        }
        if (![arg hasPrefix:@"-"] && !values[@"port"]) {
            values[@"port"] = arg;
            continue;
        }
        NSRange eq = [arg rangeOfString:@"="];
        BOOL inlineValue = [arg hasPrefix:@"--"] && eq.location != NSNotFound;
        NSString *key = keys[inlineValue ? [arg substringToIndex:eq.location] : arg];
        if (!key) { *error = @"unexpected argument"; return nil; }
        if (inlineValue) {
            values[key] = [arg substringFromIndex:NSMaxRange(eq)];
        } else {
            if (++i == args.count || [args[i] hasPrefix:@"-"]) {
                *error = [NSString stringWithFormat:@"%@ requires a value", arg];
                return nil;
            }
            values[key] = args[i];
        }
    }
    for (NSString *key in @[@"bind", @"port", @"token", @"tls"]) {
        NSString *value = env[[@"PLAYER_" stringByAppendingString:key.uppercaseString]];
        if (!values[key] && value && (value.length || ![key isEqual:@"port"])) values[key] = value;
    }
    *error = readConfig(env[@"HOME"], values);
    if (*error) return nil;

    Settings *settings = [Settings new];
    settings->_bind = values[@"bind"] ?: @"0.0.0.0";
    struct in_addr ip;
    if (inet_pton(AF_INET, settings.bind.UTF8String, &ip) != 1) {
        *error = @"invalid IPv4 bind address"; return nil;
    }
    NSString *port = values[@"port"] ?: @"8888";
    if ([port rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet].location != NSNotFound ||
        port.integerValue < 1 || port.integerValue > UINT16_MAX) {
        *error = @"invalid port (expected 1-65535)"; return nil;
    }
    settings->_port = (uint16_t)port.integerValue;
    if (values[@"tls"]) {
        if (![values[@"tls"] length]) { *error = @"missing TLS identity path"; return nil; }
        settings->_tls = [values[@"tls"] stringByExpandingTildeInPath];
        settings->_tlsPassword = env[@"PLAYER_TLS_PASSWORD"] ?: @"changeit";
    }
    NSString *token = values[@"token"];
    if (token) {
        NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
            @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~+/"];
        NSUInteger base = [token rangeOfCharacterFromSet:allowed.invertedSet].location;
        if (!token.length || token.length > 1024 || base == 0 ||
            (base != NSNotFound && [[token substringFromIndex:base]
                stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"="]].length)) {
            *error = @"invalid bearer token"; return nil;
        }
        settings->_token = token;
    }
    return settings;
}
@end
