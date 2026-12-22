#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <WebKit/WebKit.h>
#import <IOKit/pwr_mgt/IOPMLib.h>

static BOOL parseSize(NSString *text, NSSize *size) {
    int width, height;
    char rest;
    if (sscanf(text.UTF8String, "%5dx%5d%c", &width, &height, &rest) != 2 || width < 320 || height < 300) return NO;
    *size = NSMakeSize(width, height);
    return YES;
}

static NSString *serverAddress(NSArray<NSString *> *args, BOOL *print, NSSize *size, NSString **error) {
    NSString *address = nil;
    for (NSUInteger i = 1; i < args.count; i++) {
        NSString *arg = args[i];
        if ([arg isEqual:@"--help"] || [arg isEqual:@"-h"]) {
            puts("Usage: player-client [--print-url] [--size WIDTHxHEIGHT] [-u URL | --url URL | URL]\n"
                 "Priority: --url or positional URL, PLAYER_URL, "
                 "$XDG_CONFIG_HOME/player/client.ini, http://127.0.0.1:8888");
            return nil;
        }
        if ([arg isEqual:@"--print-url"]) {
            *print = YES;
            continue;
        }
        if ([arg isEqual:@"--size"] || [arg hasPrefix:@"--size="]) {
            NSString *value = [arg hasPrefix:@"--size="] ? [arg substringFromIndex:7] : ++i < args.count ? args[i] : @"";
            if (!parseSize(value, size)) {
                *error = @"Expected a window size such as 1920x720, at least 320x300.";
                return nil;
            }
            continue;
        }
        if (address) { *error = @"Specify just one URL. See --help."; return nil; }
        if ([arg isEqual:@"--url"] || [arg isEqual:@"-u"]) {
            if (++i == args.count) { *error = @"Missing server URL."; return nil; }
            address = args[i];
        } else if ([arg hasPrefix:@"--url="]) address = [arg substringFromIndex:6];
        else address = arg;
    }
    NSDictionary *env = NSProcessInfo.processInfo.environment;
    if (!address && [env[@"PLAYER_URL"] length]) address = env[@"PLAYER_URL"];
    if (!address) {
        NSString *dir = env[@"XDG_CONFIG_HOME"];
        if (!dir.length) dir = [NSHomeDirectory() stringByAppendingPathComponent:@".config"];
        NSString *path = [dir stringByAppendingPathComponent:@"player/client.ini"];
        NSError *failure = nil;
        NSFileManager *files = NSFileManager.defaultManager;
        if (![files fileExistsAtPath:path]) {
            NSString *old = [dir stringByAppendingPathComponent:@"player/client.cfg"];
            BOOL directory = NO;
            if ([files fileExistsAtPath:old isDirectory:&directory] && !directory &&
                ![files moveItemAtPath:old toPath:path error:&failure]) {
                *error = failure.localizedDescription;
                return nil;
            }
        }
        NSString *saved = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&failure];
        if (saved) address = [saved stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        else if (failure.code == NSFileReadNoSuchFileError) address = @"http://127.0.0.1:8888";
        else { *error = failure.localizedDescription; return nil; }
    }
    NSURLComponents *url = [NSURLComponents componentsWithString:address encodingInvalidCharacters:NO];
    if (!url.URL || !url.host.length || url.user || url.password || url.query || url.fragment ||
        (url.port && url.port.integerValue > 65535) || (url.path.length && ![url.path isEqual:@"/"]) ||
        ![@[@"http", @"https"] containsObject:url.scheme.lowercaseString]) {
        *error = @"Expected an HTTP or HTTPS server URL such as https://mini.local:8888";
        return nil;
    }
    return address;
}

// WebKit can omit an explicitly configured default port during navigation.
static NSInteger effectivePort(NSURL *url) {
    if (url.port) return url.port.integerValue;
    return [url.scheme.lowercaseString isEqual:@"https"] ? 443 : 80;
}

@interface PlayerWindow : NSWindow
@property(nonatomic) BOOL exactSize;
@end

@implementation PlayerWindow
// AppKit shrinks new windows to clear the Dock and menu bar.
- (NSRect)constrainFrameRect:(NSRect)frame toScreen:(NSScreen *)screen {
    return _exactSize ? frame : [super constrainFrameRect:frame toScreen:screen];
}

- (void)sendEvent:(NSEvent *)event {
    if (event.type == NSEventTypeKeyDown) {
        if (event.keyCode == kVK_F11) {
            if (!event.isARepeat) [self toggleFullScreen:nil];
            return;
        }
        if ((event.modifierFlags & NSEventModifierFlagControl) && [event.charactersIgnoringModifiers isEqual:@"q"]) {
            [NSApp terminate:nil];
            return;
        }
    }
    // Allow dragging even when the web view covers the entire title bar.
    if (event.type == NSEventTypeLeftMouseDown && (event.modifierFlags & NSEventModifierFlagOption)
        && !(self.styleMask & NSWindowStyleMaskFullScreen)) {
        [self performWindowDragWithEvent:event];
        return;
    }
    [super sendEvent:event];
}
@end

static NSMenu *submenu(NSMenu *bar, NSString *title) {
    NSMenuItem *item = [bar addItemWithTitle:title action:NULL keyEquivalent:@""];
    item.submenu = [[NSMenu alloc] initWithTitle:title];
    return item.submenu;
}

static void setupMenu(void) {
    NSMenu *bar = [NSMenu new];
    NSMenu *app = submenu(bar, @"Player Client");
    [app addItemWithTitle:@"Hide Player Client" action:@selector(hide:) keyEquivalent:@"h"];
    [app addItemWithTitle:@"Quit Player Client" action:@selector(terminate:) keyEquivalent:@"q"];
    NSMenu *edit = submenu(bar, @"Edit");
    [edit addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    NSMenu *window = submenu(bar, @"Window");
    [window addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    [window addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [window addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    NSMenuItem *full = [window addItemWithTitle:@"Enter Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
    full.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagControl;
    NSApp.windowsMenu = window;
    NSApp.mainMenu = bar;
}

@interface PlayerClient : NSObject <NSApplicationDelegate, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandler>
@property(nonatomic) NSURL *server;
@property(nonatomic) NSSize size;
@end

@implementation PlayerClient {
    PlayerWindow *_window;
    WKWebView *_view;
    NSTextField *_status;
    IOPMAssertionID _display;
    BOOL _retry;
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void)note;
    setupMenu();
    NSRect frame = NSMakeRect(0, 0, 1280, 720);
    NSRect visible = NSScreen.mainScreen.visibleFrame;
    frame.size.width = MIN(frame.size.width, visible.size.width);
    frame.size.height = MIN(frame.size.height, visible.size.height);
    BOOL sized = _size.width > 0;
    if (sized) frame.size = _size;
    _window = [[PlayerWindow alloc] initWithContentRect:frame
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskFullSizeContentView |
                  NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable
        backing:NSBackingStoreBuffered defer:NO];
    _window.exactSize = sized;
    _window.releasedWhenClosed = NO;
    _window.title = @"Player Client";
    _window.titleVisibility = NSWindowTitleHidden;
    _window.titlebarAppearsTransparent = YES;
    _window.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
    for (NSWindowButton button = NSWindowCloseButton; button <= NSWindowZoomButton; button++)
        [_window standardWindowButton:button].hidden = YES;
    _window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary | NSWindowCollectionBehaviorFullScreenAllowsTiling;
    _window.minSize = NSMakeSize(320, 300);
    _window.backgroundColor = [NSColor colorWithSRGBRed:0.063 green:0.059 blue:0.075 alpha:1];
    _window.delegate = self;
    // A requested size neither uses nor replaces the remembered window.
    if (sized) {
        NSRect screen = NSScreen.mainScreen.frame;
        [_window setFrameOrigin:NSMakePoint(NSMidX(screen) - _size.width / 2, NSMidY(screen) - _size.height / 2)];
    } else {
        [_window center];
        [_window setFrameAutosaveName:@"Player Client"];
    }

    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    WKUserContentController *content = config.userContentController;
    [content addScriptMessageHandler:self name:@"fullscreen"];
    [content addScriptMessageHandler:self name:@"playing"];

    NSView *root = _window.contentView;
    _view = [[WKWebView alloc] initWithFrame:root.bounds configuration:config];
    _view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _view.navigationDelegate = self;
    _view.underPageBackgroundColor = _window.backgroundColor;
    [root addSubview:_view];
    _status = [NSTextField wrappingLabelWithString:@"Connecting to Player…"];
    _status.alignment = NSTextAlignmentCenter;
    _status.textColor = NSColor.whiteColor;
    _status.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:_status];
    [NSLayoutConstraint activateConstraints:@[
        [_status.centerXAnchor constraintEqualToAnchor:root.centerXAnchor],
        [_status.centerYAnchor constraintEqualToAnchor:root.centerYAnchor],
        [_status.widthAnchor constraintEqualToAnchor:root.widthAnchor multiplier:0.9]
    ]];
    [_window makeKeyAndOrderFront:nil];
    [NSApp activate];
    [self connect];
}

- (void)connect {
    _retry = NO;
    _view.hidden = YES;
    [_view loadRequest:[NSURLRequest requestWithURL:[_server URLByAppendingPathComponent:@"client"]]];
}

- (void)setPlaying:(BOOL)playing {
    if (playing && !_display)
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep,
            kIOPMAssertionLevelOn, CFSTR("Player Client is showing playback"), &_display);
    else if (!playing && _display) {
        IOPMAssertionRelease(_display);
        _display = 0;
    }
}

- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    (void)controller;
    if (!message.frameInfo.isMainFrame) return;
    if ([message.name isEqual:@"fullscreen"]) [_window toggleFullScreen:nil];
    else if ([message.name isEqual:@"playing"]) [self setPlaying:[message.body isEqual:@YES]];
}

- (void)syncFullscreen {
    BOOL full = (_window.styleMask & NSWindowStyleMaskFullScreen) != 0;
    [_view evaluateJavaScript:full ? @"setPlayerFullscreen(true)" : @"setPlayerFullscreen(false)" completionHandler:nil];
}

- (void)windowDidEnterFullScreen:(NSNotification *)note { (void)note; [self syncFullscreen]; }
- (void)windowDidExitFullScreen:(NSNotification *)note { (void)note; [self syncFullscreen]; }

- (void)webView:(WKWebView *)view decidePolicyForNavigationAction:(WKNavigationAction *)action
        decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
    (void)view;
    // Only the configured server should be able to invoke the native controls.
    NSURL *url = action.request.URL;
    BOOL allowed = action.targetFrame.isMainFrame && [url.scheme.lowercaseString isEqual:_server.scheme.lowercaseString]
        && [url.host.lowercaseString isEqual:_server.host.lowercaseString] && effectivePort(url) == effectivePort(_server);
    decide(allowed ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}

- (void)webView:(WKWebView *)view decidePolicyForNavigationResponse:(WKNavigationResponse *)response
        decisionHandler:(void (^)(WKNavigationResponsePolicy))decide {
    (void)view;
    if (response.isForMainFrame && ![response.response.MIMEType isEqual:@"text/html"]) {
        decide(WKNavigationResponsePolicyCancel);
        [self retryWithReason:@"The server did not provide the /client page. Check the server version."];
        return;
    }
    decide(WKNavigationResponsePolicyAllow);
}

- (void)webView:(WKWebView *)view didFinishNavigation:(WKNavigation *)navigation {
    (void)navigation;
    _status.hidden = YES;
    view.hidden = NO;
    [_window makeFirstResponder:view];
    [self syncFullscreen];
}

- (void)retryWithReason:(NSString *)reason {
    // Cancelling an unsupported response also reports a generic navigation error.
    if (_retry) return;
    _retry = YES;
    [self setPlaying:NO];
    _view.hidden = YES;
    _status.stringValue = [NSString stringWithFormat:@"Cannot connect to %@\n%@\nRetrying…", _server, reason];
    _status.hidden = NO;
    [self performSelector:@selector(connect) withObject:nil afterDelay:4];
}

- (void)webView:(WKWebView *)view didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    (void)view; (void)navigation;
    [self retryWithReason:error.localizedDescription];
}

- (void)webView:(WKWebView *)view didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    (void)view; (void)navigation;
    [self retryWithReason:error.localizedDescription];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)view {
    (void)view;
    [self retryWithReason:@"The web view closed."];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { (void)app; return YES; }

- (void)applicationWillTerminate:(NSNotification *)note {
    (void)note;
    [self setPlaying:NO];
    [_view.configuration.userContentController removeAllScriptMessageHandlers];
}
@end

int main(void) {
    @autoreleasepool {
        BOOL print = NO;
        NSString *error = nil;
        NSSize size = NSZeroSize;
        NSString *address = serverAddress(NSProcessInfo.processInfo.arguments, &print, &size, &error);
        if (!address) {
            if (error) fprintf(stderr, "%s\n", error.UTF8String);
            return error ? 2 : 0;
        }
        if (print) { puts(address.UTF8String); return 0; }
        [NSApplication sharedApplication];
        PlayerClient * __attribute__((objc_precise_lifetime)) delegate = [PlayerClient new];
        delegate.server = [NSURL URLWithString:address];
        delegate.size = size;
        NSApp.delegate = delegate;
        [NSApp run];
    }
    return 0;
}
