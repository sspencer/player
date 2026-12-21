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
        // Music announces track and playback changes with a distributed
        // notification, which only arrives on the main run loop. Receiving
        // it needs no Automation permission. Serve on another thread.
        [server observe:@"com.apple.Music.playerInfo"];
        [server observeAudioOutput];
        [NSThread detachNewThreadWithBlock:^{ exit([server serve]); }];
        [NSRunLoop.mainRunLoop addPort:NSMachPort.port forMode:NSDefaultRunLoopMode];
        [NSRunLoop.mainRunLoop run];
        return 1;
    }
}
