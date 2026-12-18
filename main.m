#import "Player.h"
#import <signal.h>

int main(void) {
    @autoreleasepool {
        NSProcessInfo *process = NSProcessInfo.processInfo;
        NSArray *args = process.arguments;
        NSString *error = nil;
        Settings *settings = [Settings parse:[args subarrayWithRange:NSMakeRange(1, args.count-1)]
                                environment:process.environment error:&error];
        if (!settings) {
            if (error) fprintf(stderr, "error: %s\n", error.UTF8String);
            return error ? 1 : 0;
        }
        signal(SIGPIPE, SIG_IGN);
        Server *server = [[Server alloc] initWithSettings:settings music:[Music new]];
        return [server serve];
    }
}
