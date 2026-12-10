/* T3 Code Native macOS Desktop Shell (scriptc core.host.lib.a + Cocoa + WKWebView).
 *
 * Replaces Electron with a lightweight native macOS binary while supervising the
 * untouched real T3 Code server (`apps/server/dist/bin.mjs --bootstrap-fd 0`) and
 * rendering the real `apps/web` UI inside WKWebView with native child WKWebView
 * browser previews and native macOS menus/dialogs. */

#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#import <WebKit/WebKit.h>
#import <arpa/inet.h>
#import <netinet/in.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/socket.h>
#import <unistd.h>

#import "core_abi.h"

static void on_core_panic(void *ctx, const uint8_t *msg, size_t len, uint64_t addr) {
  (void)ctx;
  (void)addr;
  fprintf(stderr, "[t3code desktop core panic] %.*s\n", (int)len, (const char *)msg);
  exit(1);
}

static NSString *copyCoreString(const uint8_t *ptr, size_t len) {
  NSString *str = [[NSString alloc] initWithBytes:ptr length:len encoding:NSUTF8StringEncoding];
  core_reset_results();
  return str ?: @"";
}

static NSString *generateHexToken(size_t numBytes) {
  uint8_t buf[64];
  size_t count = numBytes > sizeof(buf) ? sizeof(buf) : numBytes;
  if (SecRandomCopyBytes(kSecRandomDefault, count, buf) != errSecSuccess) {
    arc4random_buf(buf, count);
  }
  NSMutableString *hex = [NSMutableString stringWithCapacity:count * 2];
  for (size_t i = 0; i < count; i++) {
    [hex appendFormat:@"%02x", buf[i]];
  }
  return hex;
}

static uint16_t pickFreeLoopbackPort(void) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return 3773;
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = 0;
  uint16_t port = 3773;
  if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
    socklen_t len = sizeof(addr);
    if (getsockname(fd, (struct sockaddr *)&addr, &len) == 0) {
      port = ntohs(addr.sin_port);
    }
  }
  close(fd);
  return port;
}

static NSString *resolveT3HomeDir(void) {
  const char *envHome = getenv("T3CODE_HOME");
  NSString *dir = nil;
  if (envHome && envHome[0]) {
    dir = [[NSString stringWithUTF8String:envHome] stringByExpandingTildeInPath];
  } else {
    NSArray<NSString *> *dirs =
        NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *base = dirs.firstObject ?: NSTemporaryDirectory();
    dir = [base stringByAppendingPathComponent:@"T3Code-Native"];
  }
  [[NSFileManager defaultManager] createDirectoryAtPath:dir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
  return dir;
}

static NSDictionary *loadRuntimeHints(void) {
  NSString *resPath = [[NSBundle mainBundle] resourcePath];
  if (resPath.length == 0) return @{};
  NSString *hintsPath = [resPath stringByAppendingPathComponent:@"runtime-paths.json"];
  NSData *data = [NSData dataWithContentsOfFile:hintsPath];
  if (!data) return @{};
  id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : @{};
}

static NSString *resolveNodeBinary(NSDictionary *hints) {
  NSFileManager *fm = [NSFileManager defaultManager];
  const char *envNode = getenv("T3CODE_NODE_BIN");
  NSMutableArray<NSString *> *candidates = [NSMutableArray array];
  if (envNode && envNode[0]) [candidates addObject:[NSString stringWithUTF8String:envNode]];
  NSString *hintNode = hints[@"nodePath"];
  if ([hintNode isKindOfClass:[NSString class]] && hintNode.length > 0) {
    [candidates addObject:hintNode];
  }
  NSString *home = NSHomeDirectory();
  [candidates addObject:[home stringByAppendingPathComponent:@".local/share/vite-plus/bin/node"]];
  [candidates addObject:@"/opt/homebrew/bin/node"];
  [candidates addObject:@"/usr/local/bin/node"];
  [candidates addObject:@"/usr/bin/node"];

  for (NSString *c in candidates) {
    if (c.length > 0 && [fm isExecutableFileAtPath:c]) return c;
  }
  return @"/usr/bin/env";
}

static NSString *resolveServerEntry(NSDictionary *hints) {
  NSFileManager *fm = [NSFileManager defaultManager];
  const char *envEntry = getenv("T3CODE_SERVER_ENTRY");
  NSMutableArray<NSString *> *candidates = [NSMutableArray array];
  if (envEntry && envEntry[0]) [candidates addObject:[NSString stringWithUTF8String:envEntry]];
  NSString *resPath = [[NSBundle mainBundle] resourcePath];
  if (resPath.length > 0) {
    [candidates addObject:[resPath stringByAppendingPathComponent:@"server/bin.mjs"]];
  }
  NSString *hintEntry = hints[@"serverEntry"];
  if ([hintEntry isKindOfClass:[NSString class]] && hintEntry.length > 0) {
    [candidates addObject:hintEntry];
  }
  NSString *execDir = [[[NSBundle mainBundle] executablePath] stringByDeletingLastPathComponent];
  [candidates addObject:[[execDir stringByAppendingPathComponent:@"../../../../server/dist/bin.mjs"]
                            stringByStandardizingPath]];
  [candidates addObject:[[execDir stringByAppendingPathComponent:@"../../server/dist/bin.mjs"]
                            stringByStandardizingPath]];

  for (NSString *c in candidates) {
    if (c.length > 0 && [fm fileExistsAtPath:c]) return c;
  }
  return @"";
}

static NSString *augmentedPathForChild(NSString *nodeBin) {
  NSString *existing = [NSProcessInfo processInfo].environment[@"PATH"] ?: @"/usr/bin:/bin:/usr/sbin:/sbin";
  NSString *home = NSHomeDirectory();
  NSMutableArray<NSString *> *parts = [NSMutableArray array];
  if (nodeBin.length > 0 && ![nodeBin isEqualToString:@"/usr/bin/env"]) {
    [parts addObject:[nodeBin stringByDeletingLastPathComponent]];
  }
  [parts addObject:[home stringByAppendingPathComponent:@".local/share/vite-plus/bin"]];
  [parts addObject:[home stringByAppendingPathComponent:@".local/bin"]];
  [parts addObject:[home stringByAppendingPathComponent:@".cargo/bin"]];
  [parts addObject:@"/opt/homebrew/bin"];
  [parts addObject:@"/usr/local/bin"];
  [parts addObject:existing];
  return [parts componentsJoinedByString:@":"];
}

static NSString *loadPreviewGuestScript(NSDictionary *hints) {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSMutableArray<NSString *> *candidates = [NSMutableArray array];
  NSString *resPath = [[NSBundle mainBundle] resourcePath];
  if (resPath.length > 0) {
    [candidates addObject:[resPath stringByAppendingPathComponent:@"preview-guest.js"]];
  }
  NSString *repoRoot = hints[@"repoRoot"];
  if ([repoRoot isKindOfClass:[NSString class]] && repoRoot.length > 0) {
    [candidates addObject:[repoRoot stringByAppendingPathComponent:@"apps/desktop/dist/preview-guest.js"]];
  }
  NSString *execDir = [[[NSBundle mainBundle] executablePath] stringByDeletingLastPathComponent];
  [candidates addObject:[[execDir stringByAppendingPathComponent:@"preview-guest.js"] stringByStandardizingPath]];
  [candidates addObject:[[execDir stringByAppendingPathComponent:@"../../../preview-guest.js"] stringByStandardizingPath]];

  for (NSString *c in candidates) {
    if (c.length > 0 && [fm fileExistsAtPath:c]) {
      NSString *src = [NSString stringWithContentsOfFile:c encoding:NSUTF8StringEncoding error:nil];
      if (src.length > 0) return src;
    }
  }
  return nil;
}

static NSData *pngDataFlattenedOntoWhite(NSImage *image, NSUInteger *outW, NSUInteger *outH) {
  if (!image) return nil;
  CGImageRef cgImg = [image CGImageForProposedRect:NULL context:nil hints:nil];
  if (!cgImg) return nil;
  size_t w = CGImageGetWidth(cgImg);
  size_t h = CGImageGetHeight(cgImg);
  if (w == 0 || h == 0) return nil;

  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  CGContextRef ctx = CGBitmapContextCreate(
      NULL, w, h, 8, w * 4, cs,
      kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
  CGColorSpaceRelease(cs);
  if (!ctx) return nil;

  CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
  CGContextFillRect(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h));
  CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), cgImg);
  CGImageRef flat = CGBitmapContextCreateImage(ctx);
  CGContextRelease(ctx);
  if (!flat) return nil;

  NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:flat];
  CGImageRelease(flat);
  if (outW) *outW = (NSUInteger)w;
  if (outH) *outH = (NSUInteger)h;
  return [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

/* ── Child WKWebView Container Record ───────────────────────────────────── */

@interface ChildWebViewRecord : NSObject
@property (strong) NSView *container;
@property (strong) WKWebView *webView;
@property (assign) BOOL audioMuted;
@end

@implementation ChildWebViewRecord
@end

/* ── Main WebView Subclass (captures last mouseDown for native drag) ────── */

@interface T3WebView : WKWebView
@property (strong) NSEvent *lastMouseDownEvent;
@end

@implementation T3WebView
- (void)mouseDown:(NSEvent *)event {
  self.lastMouseDownEvent = event;
  [super mouseDown:event];
}
@end

/* ── Main App Delegate ──────────────────────────────────────────────────── */

@interface T3DesktopDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate>
@property (strong) NSWindow *window;
@property (strong) T3WebView *webView;
@property (strong) NSMutableDictionary<NSString *, ChildWebViewRecord *> *childWebViews;
@property (strong) NSMutableDictionary<NSString *, NSNumber *> *pendingPickReqIds;
@property (strong) NSMutableDictionary<NSString *, NSNumber *> *annotationSendEnabled;
@property (strong) NSMutableDictionary<NSString *, NSString *> *artifactPaths;
@property (strong) NSMutableDictionary<NSString *, NSNumber *> *findOrdinals;
@property (copy) NSDictionary *annotationTheme;
@property (copy) NSString *previewGuestScript;
@property (assign) NSInteger pointerSeq;
@property (strong) NSTask *serverTask;
@property (assign) uint16_t serverPort;
@property (assign) BOOL isFullscreen;
@property (copy) NSString *bootstrapToken;
@property (copy) NSString *bearerAccessToken;
@property (copy) NSString *t3HomeDir;
@end

@implementation T3DesktopDelegate

- (void)hostLog:(NSString *)msg {
  fprintf(stderr, "[t3-desktop] %s\n", msg.UTF8String);
  fflush(stderr);
  if (self.t3HomeDir.length == 0) return;
  NSString *logPath = [self.t3HomeDir stringByAppendingPathComponent:@"desktop-host.log"];
  NSString *line = [NSString stringWithFormat:@"%@\n", msg];
  if (![[NSFileManager defaultManager] fileExistsAtPath:logPath]) {
    [[NSFileManager defaultManager] createFileAtPath:logPath contents:nil attributes:nil];
  }
  NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
  [fh seekToEndOfFile];
  [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
  [fh closeFile];
}

- (void)setupMainMenu {
  NSMenu *mainMenu = [[NSMenu alloc] init];

  // App menu
  NSMenuItem *appMenuItem = [[NSMenuItem alloc] init];
  NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"N3 Code"];
  [appMenu addItemWithTitle:@"About N3 Code"
                     action:@selector(orderFrontStandardAboutPanel:)
              keyEquivalent:@""];
  [appMenu addItem:[NSMenuItem separatorItem]];
  [appMenu addItemWithTitle:@"Hide N3 Code" action:@selector(hide:) keyEquivalent:@"h"];
  NSMenuItem *hideOthers = [appMenu addItemWithTitle:@"Hide Others"
                                              action:@selector(hideOtherApplications:)
                                       keyEquivalent:@"h"];
  hideOthers.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagCommand;
  [appMenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
  [appMenu addItem:[NSMenuItem separatorItem]];
  [appMenu addItemWithTitle:@"Quit N3 Code" action:@selector(terminate:) keyEquivalent:@"q"];
  appMenuItem.submenu = appMenu;
  [mainMenu addItem:appMenuItem];

  // Edit menu (enables Cmd+C/V/X/A/Z inside WKWebView)
  NSMenuItem *editMenuItem = [[NSMenuItem alloc] init];
  NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
  [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
  NSMenuItem *redo = [editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"z"];
  redo.keyEquivalentModifierMask = NSEventModifierFlagShift | NSEventModifierFlagCommand;
  [editMenu addItem:[NSMenuItem separatorItem]];
  [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
  [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
  [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
  [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
  editMenuItem.submenu = editMenu;
  [mainMenu addItem:editMenuItem];

  // View menu
  NSMenuItem *viewMenuItem = [[NSMenuItem alloc] init];
  NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
  NSMenuItem *reloadItem = [viewMenu addItemWithTitle:@"Reload"
                                               action:@selector(reloadWebView:)
                                        keyEquivalent:@"r"];
  reloadItem.target = self;
  NSMenuItem *zoomInItem = [viewMenu addItemWithTitle:@"Zoom In"
                                               action:@selector(zoomInWebView:)
                                        keyEquivalent:@"+"];
  zoomInItem.target = self;
  NSMenuItem *zoomOutItem = [viewMenu addItemWithTitle:@"Zoom Out"
                                                action:@selector(zoomOutWebView:)
                                         keyEquivalent:@"-"];
  zoomOutItem.target = self;
  NSMenuItem *zoomResetItem = [viewMenu addItemWithTitle:@"Actual Size"
                                                  action:@selector(resetZoomWebView:)
                                           keyEquivalent:@"0"];
  zoomResetItem.target = self;
  [viewMenu addItem:[NSMenuItem separatorItem]];
  NSMenuItem *fullScreen = [viewMenu addItemWithTitle:@"Toggle Full Screen"
                                               action:@selector(toggleFullScreen:)
                                        keyEquivalent:@"f"];
  fullScreen.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagCommand;
  viewMenuItem.submenu = viewMenu;
  [mainMenu addItem:viewMenuItem];

  // Window menu
  NSMenuItem *winMenuItem = [[NSMenuItem alloc] init];
  NSMenu *winMenu = [[NSMenu alloc] initWithTitle:@"Window"];
  [winMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
  [winMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
  [winMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
  winMenuItem.submenu = winMenu;
  [mainMenu addItem:winMenuItem];

  [NSApp setMainMenu:mainMenu];
}

- (void)syncMacosWindowButtons {
  if (!self.window || self.isFullscreen) return;
  NSButton *closeBtn = [self.window standardWindowButton:NSWindowCloseButton];
  NSButton *miniBtn = [self.window standardWindowButton:NSWindowMiniaturizeButton];
  NSButton *zoomBtn = [self.window standardWindowButton:NSWindowZoomButton];
  if (!closeBtn || !miniBtn || !zoomBtn) return;

  NSView *titlebarView = closeBtn.superview;
  if (!titlebarView) return;

  // Match Electron DesktopWindow.ts: x=16, centered in --workspace-topbar-height (52px * zoom)
  CGFloat zoom = self.webView ? self.webView.pageZoom : 1.0;
  CGFloat topbarH = 52.0 * zoom;
  CGFloat btnH = closeBtn.frame.size.height;
  CGFloat btnW = closeBtn.frame.size.width;
  CGFloat gap = 6.0;
  CGFloat leftX = 16.0;
  CGFloat topY = round((topbarH - btnH) / 2.0);
  CGFloat superH = titlebarView.bounds.size.height;
  CGFloat originY = titlebarView.isFlipped ? topY : (superH - topY - btnH);

  [closeBtn setFrameOrigin:NSMakePoint(leftX, originY)];
  [miniBtn setFrameOrigin:NSMakePoint(leftX + (btnW + gap), originY)];
  [zoomBtn setFrameOrigin:NSMakePoint(leftX + 2.0 * (btnW + gap), originY)];
}

- (void)windowDidResize:(NSNotification *)notification {
  (void)notification;
  [self syncMacosWindowButtons];
}

- (void)windowDidEnterFullScreen:(NSNotification *)notification {
  (void)notification;
  self.isFullscreen = YES;
  [self emitEvent:@"window:fullscreen" data:@{ @"fullscreen": @YES }];
}

- (void)windowDidExitFullScreen:(NSNotification *)notification {
  (void)notification;
  self.isFullscreen = NO;
  [self syncMacosWindowButtons];
  [self emitEvent:@"window:fullscreen" data:@{ @"fullscreen": @NO }];
}

- (void)reloadWebView:(id)sender {
  (void)sender;
  [self.webView reload];
}

- (void)zoomInWebView:(id)sender {
  (void)sender;
  self.webView.pageZoom = MIN(3.0, self.webView.pageZoom + 0.1);
  [self syncMacosWindowButtons];
}

- (void)zoomOutWebView:(id)sender {
  (void)sender;
  self.webView.pageZoom = MAX(0.5, self.webView.pageZoom - 0.1);
  [self syncMacosWindowButtons];
}

- (void)resetZoomWebView:(id)sender {
  (void)sender;
  self.webView.pageZoom = 1.0;
  [self syncMacosWindowButtons];
}

- (BOOL)startRealServer {
  NSDictionary *hints = loadRuntimeHints();
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
  NSString *bundledNativeServer = [bundlePath stringByAppendingPathComponent:@"Contents/MacOS/n3-server"];
  NSString *bundledLibnode = [bundlePath stringByAppendingPathComponent:@"Contents/Frameworks/libnode.137.dylib"];
  NSString *bundledServerEntry = [bundlePath stringByAppendingPathComponent:@"Contents/Resources/server/bin.mjs"];
  const char *forceNodeEnv = getenv("T3CODE_USE_NODE_SERVER");
  BOOL forceNode = (forceNodeEnv && strcmp(forceNodeEnv, "1") == 0);
  BOOL useBundledNativeServer =
      !forceNode &&
      [fm isExecutableFileAtPath:bundledNativeServer] &&
      [fm fileExistsAtPath:bundledLibnode] &&
      [fm fileExistsAtPath:bundledServerEntry];

  NSString *serverEntry = useBundledNativeServer ? bundledServerEntry : resolveServerEntry(hints);
  if (serverEntry.length == 0) {
    fprintf(stderr, "[t3-desktop] could not locate apps/server/dist/bin.mjs\n");
    return NO;
  }
  NSString *nodeBin = useBundledNativeServer ? bundledNativeServer : resolveNodeBinary(hints);
  NSString *repoRoot = hints[@"repoRoot"];
  if (![repoRoot isKindOfClass:[NSString class]] || repoRoot.length == 0 || ![fm fileExistsAtPath:repoRoot]) {
    const char *envRoot = getenv("T3CODE_REPO_ROOT");
    repoRoot = (envRoot && envRoot[0]) ? [NSString stringWithUTF8String:envRoot] : self.t3HomeDir;
  }

  const char *envPort = getenv("T3CODE_PORT");
  long parsedPort = (envPort && envPort[0]) ? strtol(envPort, NULL, 10) : 0;
  self.serverPort = (parsedPort > 0 && parsedPort <= 65535)
                        ? (uint16_t)parsedPort
                        : pickFreeLoopbackPort();
  self.bootstrapToken = generateHexToken(32);

  // Build exact DesktopBackendBootstrap JSON via our 100% static scriptc core
  NSData *hostData = [@"127.0.0.1" dataUsingEncoding:NSUTF8StringEncoding];
  NSData *homeData = [self.t3HomeDir dataUsingEncoding:NSUTF8StringEncoding];
  NSData *tokData = [self.bootstrapToken dataUsingEncoding:NSUTF8StringEncoding];
  const uint8_t *outPtr = NULL;
  size_t outLen = 0;
  core_build_backend_bootstrap_json(
      (double)self.serverPort,
      (const uint8_t *)hostData.bytes, hostData.length,
      (const uint8_t *)homeData.bytes, homeData.length,
      (const uint8_t *)tokData.bytes, tokData.length,
      &outPtr, &outLen);
  NSString *bootstrapJson = copyCoreString(outPtr, outLen);

  // Record chosen port in static core state
  NSString *portAction = [NSString stringWithFormat:@"{\"kind\":\"server.set_port\",\"port\":%u}", self.serverPort];
  NSData *portActionData = [portAction dataUsingEncoding:NSUTF8StringEncoding];
  core_dispatch_json((const uint8_t *)portActionData.bytes, portActionData.length, &outPtr, &outLen);
  core_reset_results();

  NSTask *task = [[NSTask alloc] init];
  task.executableURL = [NSURL fileURLWithPath:nodeBin];
  if (useBundledNativeServer) {
    task.arguments = @[ @"--bootstrap-fd", @"0" ];
  } else if ([nodeBin isEqualToString:@"/usr/bin/env"]) {
    task.arguments = @[ @"node", serverEntry, @"--bootstrap-fd", @"0" ];
  } else {
    task.arguments = @[ serverEntry, @"--bootstrap-fd", @"0" ];
  }
  task.currentDirectoryURL = [NSURL fileURLWithPath:useBundledNativeServer ? self.t3HomeDir : repoRoot];

  NSMutableDictionary<NSString *, NSString *> *env =
      [[[NSProcessInfo processInfo] environment] mutableCopy];
  env[@"PATH"] = augmentedPathForChild(nodeBin);
  env[@"T3CODE_HOME"] = self.t3HomeDir;
  env[@"T3CODE_PORT"] = [NSString stringWithFormat:@"%u", self.serverPort];
  env[@"T3CODE_HOST"] = @"127.0.0.1";
  [env removeObjectForKey:@"PORT"];
  [env removeObjectForKey:@"ELECTRON_RUN_AS_NODE"];
  task.environment = env;

  NSPipe *stdinPipe = [NSPipe pipe];
  task.standardInput = stdinPipe;

  NSString *logPath = [self.t3HomeDir stringByAppendingPathComponent:@"desktop-server.log"];
  [[NSFileManager defaultManager] createFileAtPath:logPath contents:nil attributes:nil];
  NSFileHandle *logHandle = [NSFileHandle fileHandleForWritingAtPath:logPath];
  [logHandle seekToEndOfFile];
  task.standardOutput = logHandle;
  task.standardError = logHandle;

  NSError *err = nil;
  if (![task launchAndReturnError:&err]) {
    fprintf(stderr, "[t3-desktop] failed to launch real server: %s\n",
            err.localizedDescription.UTF8String);
    return NO;
  }
  self.serverTask = task;

  // Deliver one-time DesktopBackendBootstrap JSON envelope on fd 0 (stdin) and close EOF
  NSString *line = [bootstrapJson stringByAppendingString:@"\n"];
  NSData *lineData = [line dataUsingEncoding:NSUTF8StringEncoding];
  @try {
    [stdinPipe.fileHandleForWriting writeData:lineData];
    [stdinPipe.fileHandleForWriting closeFile];
  } @catch (NSException *ex) {
    fprintf(stderr, "[t3-desktop] bootstrap write error: %s\n", ex.reason.UTF8String);
  }

  // Wait for real apps/server readiness (/.well-known/t3/environment)
  NSURL *readyUrl = [NSURL URLWithString:
      [NSString stringWithFormat:@"http://127.0.0.1:%u/.well-known/t3/environment", self.serverPort]];
  [self hostLog:[NSString stringWithFormat:@"waiting for server %@ (pid=%d)",
                          readyUrl.absoluteString, task.processIdentifier]];
  NSError *lastProbeErr = nil;
  for (int i = 0; i < 200; i++) {
    if (!task.isRunning) {
      [self hostLog:[NSString stringWithFormat:@"server exited prematurely (code %d)", task.terminationStatus]];
      return NO;
    }
    NSError *probeErr = nil;
    NSData *probe = [NSData dataWithContentsOfURL:readyUrl options:NSDataReadingUncached error:&probeErr];
    if (probe != nil && probe.length > 0) {
      [self hostLog:[NSString stringWithFormat:@"server ready after %d polls (%lu bytes)",
                              i + 1, (unsigned long)probe.length]];
      [self ensureBearerAccessToken];
      return YES;
    }
    lastProbeErr = probeErr;
    usleep(100000);
  }
  [self hostLog:[NSString stringWithFormat:@"timed out waiting for server at %@ (lastErr=%@)",
                          readyUrl.absoluteString, lastProbeErr.localizedDescription ?: @"none"]];
  return NO;
}

- (NSString *)ensureBearerAccessToken {
  if (self.bearerAccessToken.length > 0) return self.bearerAccessToken;
  if (self.serverPort == 0 || self.bootstrapToken.length == 0) return @"";

  NSURL *tokenUrl = [NSURL URLWithString:
      [NSString stringWithFormat:@"http://127.0.0.1:%u/oauth/token", self.serverPort]];
  NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:tokenUrl];
  req.HTTPMethod = @"POST";
  [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
  NSString *body = [NSString stringWithFormat:
      @"grant_type=urn%%3Aietf%%3Aparams%%3Aoauth%%3Agrant-type%%3Atoken-exchange"
       "&subject_token=%@"
       "&subject_token_type=urn%%3At3%%3Aparams%%3Aoauth%%3Atoken-type%%3Aenvironment-bootstrap"
       "&requested_token_type=urn%%3Aietf%%3Aparams%%3Aoauth%%3Atoken-type%%3Aaccess_token"
       "&client_label=N3+Code+Desktop"
       "&client_device_type=desktop",
      self.bootstrapToken];
  req.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
  req.timeoutInterval = 10.0;

  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  __block NSData *respData = nil;
  __block NSInteger statusCode = 0;
  __block NSError *respErr = nil;

  NSURLSessionDataTask *dataTask = [[NSURLSession sharedSession]
      dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
          respData = data;
          respErr = error;
          if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            statusCode = ((NSHTTPURLResponse *)response).statusCode;
          }
          dispatch_semaphore_signal(sem);
        }];
  [dataTask resume];
  dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)));

  if (statusCode == 200 && respData.length > 0) {
    id json = [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil];
    if ([json isKindOfClass:[NSDictionary class]]) {
      NSString *tok = json[@"access_token"];
      if ([tok isKindOfClass:[NSString class]] && tok.length > 0) {
        self.bearerAccessToken = tok;
        [self hostLog:@"exchanged desktop bootstrap token for bearer access token"];
        return tok;
      }
    }
  }
  [self hostLog:[NSString stringWithFormat:@"bearer token exchange failed (status=%ld err=%@)",
                          (long)statusCode, respErr.localizedDescription ?: @"none"]];
  return @"";
}

- (NSString *)buildDesktopBridgeUserScript {
  NSString *localeId = [[NSLocale currentLocale] localeIdentifier] ?: @"en_US";
  localeId = [localeId stringByReplacingOccurrencesOfString:@"_" withString:@"-"];

  NSString *httpBase = [NSString stringWithFormat:@"http://127.0.0.1:%u", self.serverPort];
  NSString *wsBase = [NSString stringWithFormat:@"ws://127.0.0.1:%u", self.serverPort];
  NSString *tok = self.bootstrapToken ?: @"";

  return [NSString stringWithFormat:
    @"window.__SCRIPTC_PLATFORM__ = 'macOS native';\n"
    @"  window.__T3_NATIVE_HOST__ = true;\n"
    @"(function(){\n"
    @"  function postLog(level, msg) {\n"
    @"    try { window.webkit.messageHandlers.scriptc.postMessage(JSON.stringify({ id: 0, op: 'debug.log', payload: level + ': ' + String(msg) })); } catch (e) {}\n"
    @"  }\n"
    @"  window.addEventListener('error', function(e) {\n"
    @"    postLog('ERROR', (e && e.message ? e.message : String(e)) + ' @ ' + (e && e.filename ? e.filename + ':' + e.lineno + ':' + e.colno : '') + (e && e.error && e.error.stack ? '\\n' + e.error.stack : ''));\n"
    @"  });\n"
    @"  window.addEventListener('unhandledrejection', function(e) {\n"
    @"    var r = e && e.reason;\n"
    @"    postLog('REJECTION', (r && r.stack) ? r.stack : String(r));\n"
    @"  });\n"
    @"  var origErr = console.error;\n"
    @"  console.error = function() {\n"
    @"    try { postLog('CONSOLE.ERROR', Array.prototype.slice.call(arguments).map(function(a){ try { return typeof a === 'object' ? JSON.stringify(a) : String(a); } catch(_) { return String(a); } }).join(' ')); } catch(e) {}\n"
    @"    return origErr.apply(console, arguments);\n"
    @"  };\n"
    @"  var reqSeq = 1;\n"
    @"  var pending = new Map();\n"
    @"  var stateListeners = new Set();\n"
    @"  var pointerListeners = new Set();\n"
    @"  var openLinkListeners = new Set();\n"
    @"  var findResultListeners = new Set();\n"
    @"  var voiceListeners = new Set();\n"
    @"  var recordingInputListeners = new Set();\n"
    @"  var fullscreenListeners = new Set();\n"
    @"  var isWindowFullscreen = false;\n"
    @"  var tabStates = new Map();\n"
    @"  var noopUnsub = function(){ return function(){}; };\n"
    @"  var bootstrapList = [%@];\n"
    @"  var bootstrapToken = %@;\n"
    @"  function invokeNative(op, payload) {\n"
    @"    return new Promise(function(resolve){\n"
    @"      var id = reqSeq++;\n"
    @"      pending.set(id, resolve);\n"
    @"      try {\n"
    @"        window.webkit.messageHandlers.scriptc.postMessage(JSON.stringify({ id: id, op: op, payload: payload }));\n"
    @"      } catch (e) {\n"
    @"        pending.delete(id);\n"
    @"        resolve({ ok: false, error: String(e) });\n"
    @"      }\n"
    @"    });\n"
    @"  }\n"
    @"  window.__scriptcNativeReply = function(msg){\n"
    @"    if (!msg) return;\n"
    @"    var r = pending.get(msg.id);\n"
    @"    if (r) { pending.delete(msg.id); r(msg); }\n"
    @"  };\n"
    @"  function defaultTabState(tabId){\n"
    @"    var cur = tabStates.get(tabId);\n"
    @"    if (cur) return cur;\n"
    @"    cur = {\n"
    @"      tabId: tabId, webContentsId: 1,\n"
    @"      navStatus: { kind: 'Idle' },\n"
    @"      canGoBack: false, canGoForward: false,\n"
    @"      zoomFactor: 1, pictureInPicture: false,\n"
    @"      colorScheme: 'system', audioMuted: false, audible: false,\n"
    @"      controller: 'human', capturing: false, viewerSize: null,\n"
    @"      updatedAt: new Date().toISOString()\n"
    @"    };\n"
    @"    tabStates.set(tabId, cur);\n"
    @"    return cur;\n"
    @"  }\n"
    @"  function emitTabState(tabId, next){\n"
    @"    tabStates.set(tabId, next);\n"
    @"    stateListeners.forEach(function(fn){ try { fn(tabId, next); } catch(e){} });\n"
    @"  }\n"
    @"  window.__scriptcNativeEvent = function(evt){\n"
    @"    if (!evt) return;\n"
    @"    if (evt.type === 'window:fullscreen' && evt.data) {\n"
    @"      isWindowFullscreen = Boolean(evt.data.fullscreen);\n"
    @"      fullscreenListeners.forEach(function(fn){ try { fn(isWindowFullscreen); } catch(e){} });\n"
    @"      return;\n"
    @"    }\n"
    @"    if (evt.type === 'preview:pointer' && evt.data) {\n"
    @"      pointerListeners.forEach(function(fn){ try { fn(evt.data); } catch(e){} });\n"
    @"      return;\n"
    @"    }\n"
    @"    if (evt.type === 'preview:openLink' && evt.data) {\n"
    @"      openLinkListeners.forEach(function(fn){ try { fn(evt.data); } catch(e){} });\n"
    @"      return;\n"
    @"    }\n"
    @"    if (evt.type === 'preview:findResult' && evt.data) {\n"
    @"      findResultListeners.forEach(function(fn){ try { fn(evt.data); } catch(e){} });\n"
    @"      return;\n"
    @"    }\n"
    @"    if (evt.type === 'preview:voice' && evt.data) {\n"
    @"      voiceListeners.forEach(function(fn){ try { fn(evt.data.tabId, evt.data.event); } catch(e){} });\n"
    @"      return;\n"
    @"    }\n"
    @"    if (evt.type === 'preview:recordingInput' && evt.data) {\n"
    @"      recordingInputListeners.forEach(function(fn){ try { fn(evt.data); } catch(e){} });\n"
    @"      return;\n"
    @"    }\n"
    @"    if (evt.type !== 'webview:state' || !evt.data) return;\n"
    @"    var d = evt.data;\n"
    @"    var tabId = String(d.id || 'default');\n"
    @"    var prev = defaultTabState(tabId);\n"
    @"    var url = String(d.url || '');\n"
    @"    var title = String(d.title || url || 'Browser');\n"
    @"    var navStatus;\n"
    @"    if (d.error) {\n"
    @"      navStatus = { kind: 'LoadFailed', url: url || 'about:blank', title: title, code: Number(d.code || -1), description: String(d.error) };\n"
    @"    } else if (!url || url === 'about:blank') {\n"
    @"      navStatus = { kind: 'Idle' };\n"
    @"    } else if (d.loading) {\n"
    @"      navStatus = { kind: 'Loading', url: url, title: title };\n"
    @"    } else {\n"
    @"      navStatus = { kind: 'Success', url: url, title: title };\n"
    @"    }\n"
    @"    var next = Object.assign({}, prev, {\n"
    @"      navStatus: navStatus,\n"
    @"      canGoBack: Boolean(d.canGoBack),\n"
    @"      canGoForward: Boolean(d.canGoForward),\n"
    @"      updatedAt: new Date().toISOString()\n"
    @"    });\n"
    @"    if (d.favicon && d.favicon.dataUrl) next.favicon = d.favicon;\n"
    @"    emitTabState(tabId, next);\n"
    @"  };\n"
    @"  window.__t3NativeSyncPreviewRect = function(tabId, rect, initialUrl){\n"
    @"    var payload = { id: tabId, rect: rect };\n"
    @"    if (initialUrl && initialUrl !== 'about:blank') payload.url = initialUrl;\n"
    @"    return invokeNative('webview.open', JSON.stringify(payload));\n"
    @"  };\n"
    @"  window.__t3NativeEvalPreview = async function(tabId, script){\n"
    @"    var r = await invokeNative('webview.eval', JSON.stringify({ id: tabId, script: String(script || '') }));\n"
    @"    if (!r || !r.ok) throw new Error((r && r.error) || 'eval failed');\n"
    @"    return r.result || '';\n"
    @"  };\n"
    @"  function base64ToUint8Array(b64){\n"
    @"    var bin = atob(b64 || '');\n"
    @"    var out = new Uint8Array(bin.length);\n"
    @"    for (var i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);\n"
    @"    return out;\n"
    @"  }\n"
    @"  function uint8ArrayToBase64(bytes){\n"
    @"    var arr = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes || []);\n"
    @"    var chunks = [];\n"
    @"    for (var i = 0; i < arr.length; i += 8192) {\n"
    @"      chunks.push(String.fromCharCode.apply(null, Array.prototype.slice.call(arr, i, i + 8192)));\n"
    @"    }\n"
    @"    return btoa(chunks.join(''));\n"
    @"  }\n"
    @"  var preview = {\n"
    @"    setForwardedShortcuts: async function(){},\n"
    @"    createTab: async function(tabId){ emitTabState(tabId, defaultTabState(tabId)); },\n"
    @"    closeTab: async function(tabId){ tabStates.delete(tabId); await invokeNative('webview.close', String(tabId)); },\n"
    @"    registerWebview: async function(){},\n"
    @"    navigate: async function(tabId, url){\n"
    @"      var norm = await invokeNative('core.normalizeUrl', String(url || ''));\n"
    @"      var target = (norm && norm.ok && norm.result) ? String(norm.result) : String(url || 'about:blank');\n"
    @"      var prev = defaultTabState(tabId);\n"
    @"      emitTabState(tabId, Object.assign({}, prev, { navStatus: target === 'about:blank' ? { kind: 'Idle' } : { kind: 'Loading', url: target, title: target }, updatedAt: new Date().toISOString() }));\n"
    @"      await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'navigate', url: target }));\n"
    @"    },\n"
    @"    goBack: async function(tabId){ await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'back' })); },\n"
    @"    goForward: async function(tabId){ await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'forward' })); },\n"
    @"    refresh: async function(tabId){ await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'reload' })); },\n"
    @"    hardReload: async function(tabId){ await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'hardReload' })); },\n"
    @"    stopLoading: async function(tabId){ await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'stop' })); },\n"
    @"    zoomIn: async function(tabId){\n"
    @"      var prev = defaultTabState(tabId); var z = Math.min(3, Math.round((prev.zoomFactor + 0.1) * 100) / 100);\n"
    @"      await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'zoom', zoomFactor: z }));\n"
    @"      emitTabState(tabId, Object.assign({}, prev, { zoomFactor: z, updatedAt: new Date().toISOString() }));\n"
    @"    },\n"
    @"    zoomOut: async function(tabId){\n"
    @"      var prev = defaultTabState(tabId); var z = Math.max(0.25, Math.round((prev.zoomFactor - 0.1) * 100) / 100);\n"
    @"      await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'zoom', zoomFactor: z }));\n"
    @"      emitTabState(tabId, Object.assign({}, prev, { zoomFactor: z, updatedAt: new Date().toISOString() }));\n"
    @"    },\n"
    @"    resetZoom: async function(tabId){\n"
    @"      var prev = defaultTabState(tabId);\n"
    @"      await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'zoom', zoomFactor: 1 }));\n"
    @"      emitTabState(tabId, Object.assign({}, prev, { zoomFactor: 1, updatedAt: new Date().toISOString() }));\n"
    @"    },\n"
    @"    setZoomFactor: async function(tabId, z){\n"
    @"      var prev = defaultTabState(tabId); var n = Number(z || 1);\n"
    @"      await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'zoom', zoomFactor: n }));\n"
    @"      emitTabState(tabId, Object.assign({}, prev, { zoomFactor: n, updatedAt: new Date().toISOString() }));\n"
    @"    },\n"
    @"    setColorScheme: async function(tabId, cs){\n"
    @"      var prev = defaultTabState(tabId);\n"
    @"      await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'colorScheme', colorScheme: cs }));\n"
    @"      emitTabState(tabId, Object.assign({}, prev, { colorScheme: cs, updatedAt: new Date().toISOString() }));\n"
    @"    },\n"
    @"    setAudioMuted: async function(tabId, muted){\n"
    @"      var prev = defaultTabState(tabId);\n"
    @"      await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'audioMuted', muted: Boolean(muted) }));\n"
    @"      emitTabState(tabId, Object.assign({}, prev, { audioMuted: Boolean(muted), updatedAt: new Date().toISOString() }));\n"
    @"    },\n"
    @"    findInPage: async function(tabId, text, options){\n"
    @"      await invokeNative('preview.findInPage', JSON.stringify({ tabId: tabId, text: String(text || ''), options: options || { forward: true, newSession: true } }));\n"
    @"    },\n"
    @"    stopFindInPage: async function(tabId){\n"
    @"      await invokeNative('preview.stopFindInPage', String(tabId || ''));\n"
    @"    },\n"
    @"    setShown: async function(tabId, shown){ await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'shown', visible: Boolean(shown) })); },\n"
    @"    setCaptureDrawn: async function(){},\n"
    @"    openDevTools: async function(tabId){ await invokeNative('webview.control', JSON.stringify({ id: tabId, action: 'devtools' })); },\n"
    @"    clearCookies: async function(){ await invokeNative('preview.clearCookies', ''); },\n"
    @"    clearCache: async function(){ await invokeNative('preview.clearCache', ''); },\n"
    @"    getPreviewConfig: async function(){ return { partition: 'persist:t3-native', webPreferences: '', preloadUrl: 'wkwebview://t3-preview-guest' }; },\n"
    @"    onTunnelAccessRequest: noopUnsub,\n"
    @"    resolveTunnelAccess: async function(){},\n"
    @"    forwardPort: async function(envId, port){ return { environmentId: envId, remotePort: port, localPort: port, url: 'http://127.0.0.1:' + port }; },\n"
    @"    stopPortForward: async function(){},\n"
    @"    listPortForwards: async function(){ return []; },\n"
    @"    sharesLoopback: async function(){ return true; },\n"
    @"    onPortForwards: noopUnsub,\n"
    @"    listBrowserImportSources: async function(){ return []; },\n"
    @"    importBrowserCookies: async function(){ return { importedCount: 0, skippedCount: 0 }; },\n"
    @"    setAnnotationTheme: async function(theme){ await invokeNative('preview.setAnnotationTheme', JSON.stringify(theme || null)); },\n"
    @"    setAnnotationSendEnabled: async function(tabId, enabled){ await invokeNative('preview.setAnnotationSendEnabled', JSON.stringify({ tabId: tabId, enabled: Boolean(enabled) })); },\n"
    @"    annotationVoice: {\n"
    @"      onEvent: function(fn){ voiceListeners.add(fn); return function(){ voiceListeners.delete(fn); }; },\n"
    @"      update: async function(state){ await invokeNative('preview.updateAnnotationVoice', JSON.stringify(state || null)); }\n"
    @"    },\n"
    @"    pickElement: async function(tabId, voice){\n"
    @"      var r = await invokeNative('preview.pickElement', JSON.stringify({ tabId: tabId, voice: voice || null }));\n"
    @"      if (!r || !r.ok) throw new Error((r && r.error) || 'Element picker unavailable');\n"
    @"      return r.result || null;\n"
    @"    },\n"
    @"    cancelPickElement: async function(tabId){ await invokeNative('preview.cancelPickElement', String(tabId || '')); },\n"
    @"    captureScreenshot: async function(tabId){\n"
    @"      var r = await invokeNative('preview.captureScreenshot', String(tabId || ''));\n"
    @"      if (r && r.ok && r.result) return r.result;\n"
    @"      return { _tag: 'PreviewCaptureFailure', reason: 'capture-failed', message: (r && r.error) || 'Capture failed' };\n"
    @"    },\n"
    @"    revealArtifact: async function(path){ await invokeNative('preview.revealArtifact', String(path || '')); },\n"
    @"    copyArtifactToClipboard: async function(path){ await invokeNative('preview.copyArtifactToClipboard', String(path || '')); },\n"
    @"    readArtifact: async function(artifactId, maxBytes){\n"
    @"      var r = await invokeNative('preview.readArtifact', JSON.stringify({ artifactId: artifactId, maxBytes: Number(maxBytes || 26214400) }));\n"
    @"      if (!r || !r.ok) throw new Error((r && r.error) || 'Failed to read artifact');\n"
    @"      return base64ToUint8Array(r.result || '');\n"
    @"    },\n"
    @"    pictureInPicture: { open: async function(){}, close: async function(){} },\n"
    @"    recording: {\n"
    @"      onInput: function(fn){ recordingInputListeners.add(fn); return function(){ recordingInputListeners.delete(fn); }; },\n"
    @"      startScreencast: async function(){},\n"
    @"      stopScreencast: async function(){},\n"
    @"      save: async function(){ return { id: '', path: '', mimeType: 'video/webm', sizeBytes: 0 }; }\n"
    @"    },\n"
    @"    onStateChange: function(fn){\n"
    @"      stateListeners.add(fn);\n"
    @"      tabStates.forEach(function(st, tid){ try { fn(tid, st); } catch(e){} });\n"
    @"      return function(){ stateListeners.delete(fn); };\n"
    @"    },\n"
    @"    onPointerEvent: function(fn){ pointerListeners.add(fn); return function(){ pointerListeners.delete(fn); }; },\n"
    @"    onOpenLink: function(fn){ openLinkListeners.add(fn); return function(){ openLinkListeners.delete(fn); }; },\n"
    @"    onFindResult: function(fn){ findResultListeners.add(fn); return function(){ findResultListeners.delete(fn); }; }\n"
    @"  };\n"
    @"  var httpBaseUrl = %@;\n"
    @"  var defaultUpdateState = {\n"
    @"    enabled: false,\n"
    @"    status: 'disabled',\n"
    @"    channel: 'latest',\n"
    @"    currentVersion: '0.1.15',\n"
    @"    hostArch: 'arm64',\n"
    @"    appArch: 'arm64',\n"
    @"    runningUnderArm64Translation: false,\n"
    @"    availableVersion: null,\n"
    @"    downloadedVersion: null,\n"
    @"    releaseNotes: [],\n"
    @"    omittedReleaseCount: 0,\n"
    @"    downloadPercent: null,\n"
    @"    checkedAt: null,\n"
    @"    message: null,\n"
    @"    errorContext: null,\n"
    @"    canRetry: false\n"
    @"  };\n"
    @"  var defaultCliState = { supported: false, installedPath: null, onPath: false, launcherPath: null };\n"
    @"  var defaultExposureState = {\n"
    @"    mode: 'local-only',\n"
    @"    endpointUrl: httpBaseUrl,\n"
    @"    advertisedHost: '127.0.0.1',\n"
    @"    tailscaleServeEnabled: false,\n"
    @"    tailscaleServePort: 443\n"
    @"  };\n"
    @"  var defaultWslState = {\n"
    @"    enabled: false,\n"
    @"    distro: null,\n"
    @"    available: false,\n"
    @"    wslOnly: false,\n"
    @"    distros: [],\n"
    @"    preflightError: null\n"
    @"  };\n"
    @"  var defaultSnapShotState = {\n"
    @"    mode: 'unavailable',\n"
    @"    shortcut: 'CommandOrControl+Shift+2',\n"
    @"    shortcutRegistered: false,\n"
    @"    shortcutMessage: null,\n"
    @"    message: null\n"
    @"  };\n"
    @"  window.desktopBridge = {\n"
    @"    connectConfig: null,\n"
    @"    getAppBranding: function(){ return { baseName: 'N3 Code', stageLabel: 'Beta', displayName: 'N3 Code (Beta)' }; },\n"
    @"    getRelayTelemetryEnabled: function(){ return false; },\n"
    @"    getPathForFile: function(f){ return (f && f.path) ? String(f.path) : ''; },\n"
    @"    getClientPlatform: function(){ return 'darwin'; },\n"
    @"    setNotificationBadge: async function(){},\n"
    @"    onNotificationBadgeClear: noopUnsub,\n"
    @"    onTrackpadScrollBegin: noopUnsub,\n"
    @"    onTrackpadScrollEnd: noopUnsub,\n"
    @"    revealWindow: async function(){ await invokeNative('window.reveal', ''); },\n"
    @"    allowThreadPopout: async function(){},\n"
    @"    revealThreadPopout: async function(){},\n"
    @"    getSystemLocale: function(){ return '%@'; },\n"
    @"    getPreferredSystemLanguages: function(){ return ['%@']; },\n"
    @"    getLocalEnvironmentBootstraps: function(){ return bootstrapList; },\n"
    @"    getLocalEnvironmentEnabled: function(){ return true; },\n"
    @"    setLocalEnvironmentEnabled: async function(){},\n"
    @"    getLocalEnvironmentBearerToken: async function(){\n"
    @"      var r = await invokeNative('auth.getBearerToken', '');\n"
    @"      if (r && r.ok && r.result) return String(r.result);\n"
    @"      throw new Error((r && r.error) || 'Failed to obtain local bearer token');\n"
    @"    },\n"
    @"    getClientSettings: async function(){\n"
    @"      var r = await invokeNative('storage.read', 'client-settings.json');\n"
    @"      if (r && r.ok && r.result) { try { return JSON.parse(r.result); } catch(e){} }\n"
    @"      return null;\n"
    @"    },\n"
    @"    setClientSettings: async function(s){ await invokeNative('storage.write', JSON.stringify({ file: 'client-settings.json', content: JSON.stringify(s) })); },\n"
    @"    getConnectionCatalog: async function(){\n"
    @"      var r = await invokeNative('storage.read', 'connection-catalog.json');\n"
    @"      return (r && r.ok && r.result) ? String(r.result) : null;\n"
    @"    },\n"
    @"    setConnectionCatalog: async function(c){ var r = await invokeNative('storage.write', JSON.stringify({ file: 'connection-catalog.json', content: String(c) })); return Boolean(r && r.ok); },\n"
    @"    discoverSshHosts: async function(){ return []; },\n"
    @"    resolveSshHost: async function(a){ return { alias: a, hostname: a, username: null, port: null }; },\n"
    @"    requestSnapShotPermissions: async function(){},\n"
    @"    getSnapShotState: async function(){ return defaultSnapShotState; },\n"
    @"    setupSnapShot: async function(){},\n"
    @"    previewSnapShotConfig: async function(){ return null; },\n"
    @"    applySnapShotConfig: async function(){ return { backupPath: null, warning: null }; },\n"
    @"    checkSnapShotShortcut: async function(){ return { available: true, message: null }; },\n"
    @"    setSnapShotShortcutSuppressed: async function(){},\n"
    @"    listPendingSnapShots: async function(){ return []; },\n"
    @"    readSnapShot: async function(){ return null; },\n"
    @"    setSnapShotAnimationDestination: async function(){},\n"
    @"    dismissSnapShotAnimation: async function(){},\n"
    @"    acknowledgeSnapShot: async function(){},\n"
    @"    ensureSshEnvironment: async function(){ throw new Error('SSH not configured'); },\n"
    @"    releaseSshTunnelClaim: async function(){},\n"
    @"    disconnectSshEnvironment: async function(){},\n"
    @"    fetchSshEnvironmentDescriptor: async function(){ throw new Error('SSH not configured'); },\n"
    @"    bootstrapSshBearerSession: async function(){ throw new Error('SSH not configured'); },\n"
    @"    fetchSshSessionState: async function(){ throw new Error('SSH not configured'); },\n"
    @"    onSshPasswordPrompt: noopUnsub,\n"
    @"    onSshPasswordPromptSettled: noopUnsub,\n"
    @"    resolveSshPasswordPrompt: async function(){},\n"
    @"    getServerExposureState: async function(){ return defaultExposureState; },\n"
    @"    setServerExposureMode: async function(m){ return Object.assign({}, defaultExposureState, { mode: m }); },\n"
    @"    setTailscaleServeEnabled: async function(inp){ return Object.assign({}, defaultExposureState, { tailscaleServeEnabled: Boolean(inp && inp.enabled) }); },\n"
    @"    getAdvertisedEndpoints: async function(){ return []; },\n"
    @"    getWslState: async function(){ return defaultWslState; },\n"
    @"    setWslBackendEnabled: async function(){ return defaultWslState; },\n"
    @"    setWslDistro: async function(){ return defaultWslState; },\n"
    @"    setWslOnly: async function(){ return defaultWslState; },\n"
    @"    pickFolder: async function(opts){\n"
    @"      var r = await invokeNative('dialog.pickFolder', JSON.stringify(opts || {}));\n"
    @"      return (r && r.ok && r.result) ? String(r.result) : null;\n"
    @"    },\n"
    @"    toLocalBackendPath: async function(_b, p){ return p; },\n"
    @"    pickProjectFavicon: async function(){ return null; },\n"
    @"    pickThemeFiles: async function(){ return null; },\n"
    @"    setTheme: async function(){},\n"
    @"    showContextMenu: async function(){ return null; },\n"
    @"    receiveProviderAuthCallback: async function(){ throw new Error('OAuth callback unavailable'); },\n"
    @"    cancelProviderAuthCallback: async function(){},\n"
    @"    startFileDrag: async function(){ return false; },\n"
    @"    openExternal: async function(url){ var r = await invokeNative('shell.openExternal', String(url || '')); return Boolean(r && r.ok); },\n"
    @"    readMedia: async function(){ return null; },\n"
    @"    writeClipboardPng: async function(png){ await invokeNative('clipboard.writePng', uint8ArrayToBase64(png)); },\n"
    @"    openSystemSettings: async function(){ return false; },\n"
    @"    checkSystemPermission: async function(){ return true; },\n"
    @"    probeRemoteEditors: async function(){ return ['vscode', 'cursor', 'zed']; },\n"
    @"    pasteAsText: async function(){},\n"
    @"    onMenuAction: noopUnsub,\n"
    @"    onSnapShotEvent: noopUnsub,\n"
    @"    onQuitShortcut: noopUnsub,\n"
    @"    getWindowFullscreenState: function(){ return isWindowFullscreen; },\n"
    @"    onWindowFullscreenStateChange: function(fn){ fullscreenListeners.add(fn); return function(){ fullscreenListeners.delete(fn); }; },\n"
    @"    getWindowZoomFactor: function(){ return 1; },\n"
    @"    getUpdateState: async function(){ return defaultUpdateState; },\n"
    @"    setUpdateChannel: async function(c){ return Object.assign({}, defaultUpdateState, { channel: c || 'latest' }); },\n"
    @"    checkForUpdate: async function(){ return { checked: false, state: defaultUpdateState }; },\n"
    @"    downloadUpdate: async function(){ return { accepted: false, completed: false, state: defaultUpdateState }; },\n"
    @"    installUpdate: async function(){ return { accepted: false, completed: false, state: defaultUpdateState }; },\n"
    @"    onUpdateState: noopUnsub,\n"
    @"    cliCommand: { getState: async function(){ return defaultCliState; }, install: async function(){ return defaultCliState; }, uninstall: async function(){ return defaultCliState; }, addToPath: async function(){ return defaultCliState; } },\n"
    @"    webLinks: { setReady: async function(){}, onOpen: noopUnsub },\n"
    @"    appActivation: { setReady: async function(){}, complete: async function(){}, onRequest: noopUnsub },\n"
    @"    preview: preview\n"
    @"  };\n"
    @"  function isInDragRegion(target) {\n"
    @"    if (!target || target.nodeType !== 1) return false;\n"
    @"    if (target.closest('button, a, input, textarea, select, [role=\"button\"], [role=\"menuitem\"], [role=\"tab\"], [contenteditable], [data-drag-region-clipped-no-drag]')) return false;\n"
    @"    var el = target;\n"
    @"    while (el && el !== document.documentElement) {\n"
    @"      var ar = getComputedStyle(el).getPropertyValue('-webkit-app-region').trim();\n"
    @"      if (ar === 'no-drag') return false;\n"
    @"      if (ar === 'drag' || (el.classList && el.classList.contains('drag-region'))) return true;\n"
    @"      el = el.parentElement;\n"
    @"    }\n"
    @"    return false;\n"
    @"  }\n"
    @"  document.addEventListener('mousedown', function(e) {\n"
    @"    if (e.button !== 0 || e.detail > 1) return;\n"
    @"    if (isInDragRegion(e.target)) {\n"
    @"      invokeNative('window.startDrag', '');\n"
    @"    }\n"
    @"  }, true);\n"
    @"  document.addEventListener('dblclick', function(e) {\n"
    @"    if (e.button !== 0) return;\n"
    @"    if (isInDragRegion(e.target)) {\n"
    @"      invokeNative('window.doubleClickTitlebar', '');\n"
    @"    }\n"
    @"  }, true);\n"
    @"})();\n",
    self.serverPort > 0
      ? [NSString stringWithFormat:@"{ id: 'primary', label: 'Local', httpBaseUrl: '%@', wsBaseUrl: '%@', bootstrapToken: '%@' }", httpBase, wsBase, tok]
      : @"",
    [NSString stringWithFormat:@"'%@'", tok],
    [NSString stringWithFormat:@"'%@'", httpBase],
    localeId,
    localeId];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
  (void)notification;
  self.childWebViews = [NSMutableDictionary dictionary];
  self.pendingPickReqIds = [NSMutableDictionary dictionary];
  self.annotationSendEnabled = [NSMutableDictionary dictionary];
  self.artifactPaths = [NSMutableDictionary dictionary];
  self.findOrdinals = [NSMutableDictionary dictionary];
  self.t3HomeDir = resolveT3HomeDir();
  self.previewGuestScript = loadPreviewGuestScript(loadRuntimeHints());
  [self hostLog:[NSString stringWithFormat:@"preview-guest.js loaded (%lu bytes)",
                          (unsigned long)self.previewGuestScript.length]];
  [self setupMainMenu];

  const char *devUrlEnv = getenv("T3CODE_DEV_URL") ?: getenv("VITE_DEV_SERVER_URL");
  NSString *devUrl = (devUrlEnv && devUrlEnv[0]) ? [NSString stringWithUTF8String:devUrlEnv] : nil;

  // Always start the real untouched apps/server unless T3CODE_SKIP_SERVER=1
  const char *skipServer = getenv("T3CODE_SKIP_SERVER");
  if (!(skipServer && strcmp(skipServer, "1") == 0)) {
    [self startRealServer];
  }

  WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
  WKUserContentController *ucc = cfg.userContentController;
  [ucc addScriptMessageHandler:self name:@"scriptc"];

  WKUserScript *bridgeScript = [[WKUserScript alloc]
        initWithSource:[self buildDesktopBridgeUserScript]
         injectionTime:WKUserScriptInjectionTimeAtDocumentStart
      forMainFrameOnly:YES];
  [ucc addUserScript:bridgeScript];

  NSRect frame = NSMakeRect(0, 0, 1380, 880);
  NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable |
                            NSWindowStyleMaskFullSizeContentView;
  self.window = [[NSWindow alloc] initWithContentRect:frame
                                            styleMask:style
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
  self.window.title = @"N3 Code";
  self.window.titleVisibility = NSWindowTitleHidden;
  self.window.titlebarAppearsTransparent = YES;
  self.window.movableByWindowBackground = NO;
  self.window.backgroundColor = [NSColor blackColor];
  self.window.delegate = self;

  // Unified transparent toolbar expands the native titlebar container to 52pt so
  // inset traffic lights sit vertically centered inside --workspace-topbar-height without clipping.
  NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"T3CodeTitlebar"];
  self.window.toolbar = toolbar;
  if (@available(macOS 11.0, *)) {
    self.window.toolbarStyle = NSWindowToolbarStyleUnified;
  }

  [self.window center];
  self.window.contentView.wantsLayer = YES;

  self.webView = [[T3WebView alloc] initWithFrame:self.window.contentView.bounds configuration:cfg];
  if (@available(macOS 13.3, *)) {
    self.webView.inspectable = YES;
  }
  self.webView.navigationDelegate = self;
  self.webView.UIDelegate = self;
  self.webView.wantsLayer = YES;
  self.webView.layer.zPosition = 0;
  self.webView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  [self.window.contentView addSubview:self.webView];

  NSURL *targetUrl =
      devUrl != nil
          ? [NSURL URLWithString:devUrl]
          : [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%u/#/", self.serverPort]];
  [self hostLog:[NSString stringWithFormat:@"loading targetUrl=%@", targetUrl.absoluteString ?: @"(null)"]];
  if (targetUrl) {
    [self.webView loadRequest:[NSURLRequest requestWithURL:targetUrl]];
  }
  [self.window makeKeyAndOrderFront:nil];
  [self syncMacosWindowButtons];
  [NSApp activateIgnoringOtherApps:YES];

  if (getenv("T3CODE_DIAG") != NULL) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      [self.webView evaluateJavaScript:
        @"JSON.stringify({ href: location.href, title: document.title, rootLen: (document.getElementById('root') && document.getElementById('root').innerHTML.length) || 0, textLen: (document.body && document.body.innerText.trim().length) || 0, bg: getComputedStyle(document.body).backgroundColor, textSample: (document.body && document.body.innerText.trim().slice(0, 200)) || '' })"
                     completionHandler:^(id res, NSError *err) {
                       [self hostLog:[NSString stringWithFormat:@"dom@4s res=%@ err=%@",
                                               res ?: @"(null)",
                                               err.localizedDescription ?: @"(none)"]];
                     }];
    });
  }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
  (void)notification;
  if (self.serverTask != nil && self.serverTask.isRunning) {
    [self.serverTask terminate];
  }
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
  (void)sender;
  return YES;
}

/* ── Native Child WKWebView Browser Previews ────────────────────────────── */

- (void)emitEvent:(NSString *)type data:(NSDictionary *)data {
  NSDictionary *evt = @{ @"type": type, @"data": data ?: @{} };
  NSData *json = [NSJSONSerialization dataWithJSONObject:evt options:0 error:nil];
  if (!json) return;
  NSString *str = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
  NSString *js = [NSString stringWithFormat:@"window.__scriptcNativeEvent && window.__scriptcNativeEvent(%@);", str];
  dispatch_async(dispatch_get_main_queue(), ^{
    [self.webView evaluateJavaScript:js completionHandler:nil];
  });
}

- (NSRect)cocoaRectFromDom:(NSDictionary *)r {
  CGFloat viewW = self.webView.frame.size.width;
  CGFloat viewH = self.webView.frame.size.height;
  CGFloat vw = [r[@"vw"] doubleValue];
  CGFloat vh = [r[@"vh"] doubleValue];
  CGFloat sx = (vw > 0) ? (viewW / vw) : 1.0;
  CGFloat sy = (vh > 0) ? (viewH / vh) : 1.0;
  CGFloat x = [r[@"x"] doubleValue] * sx;
  CGFloat y = [r[@"y"] doubleValue] * sy;
  CGFloat w = [r[@"width"] doubleValue] * sx;
  CGFloat h = [r[@"height"] doubleValue] * sy;
  return NSMakeRect(x, viewH - y - h, w > 1 ? w : 1, h > 1 ? h : 1);
}

- (NSString *)idForChildWebView:(WKWebView *)wv {
  for (NSString *key in self.childWebViews) {
    if (self.childWebViews[key].webView == wv) return key;
  }
  return nil;
}

- (void)emitChildState:(WKWebView *)wv id:(NSString *)wvId loading:(BOOL)loading {
  [self emitEvent:@"webview:state"
             data:@{
               @"id": wvId ?: @"default",
               @"url": wv.URL.absoluteString ?: @"",
               @"title": wv.title ?: @"",
               @"canGoBack": @(wv.canGoBack),
               @"canGoForward": @(wv.canGoForward),
               @"loading": @(loading),
             }];
}

- (void)sendToChild:(NSString *)tabId channel:(NSString *)channel args:(NSArray *)args {
  ChildWebViewRecord *rec = self.childWebViews[tabId];
  if (!rec || !rec.webView) return;
  NSMutableArray *all = [NSMutableArray arrayWithObject:channel ?: @""];
  if (args) [all addObjectsFromArray:args];
  NSData *json = [NSJSONSerialization dataWithJSONObject:all options:0 error:nil];
  if (!json) return;
  NSString *str = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
  NSString *js = [NSString stringWithFormat:@"window.__t3GuestReceive && window.__t3GuestReceive.apply(null, %@);", str];
  dispatch_async(dispatch_get_main_queue(), ^{
    [rec.webView evaluateJavaScript:js completionHandler:nil];
  });
}

- (void)cancelPendingPickForTab:(NSString *)tabId sendCancel:(BOOL)sendCancel {
  NSNumber *reqId = self.pendingPickReqIds[tabId];
  if (reqId) {
    [self.pendingPickReqIds removeObjectForKey:tabId];
    [self sendReply:@{ @"id": reqId, @"ok": @YES, @"result": [NSNull null] }];
  }
  if (sendCancel) {
    [self sendToChild:tabId channel:@"preview:cancel-pick" args:@[]];
  }
}

- (WKWebView *)webView:(WKWebView *)webView
    createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
               forNavigationAction:(WKNavigationAction *)navigationAction
                    windowFeatures:(WKWindowFeatures *)windowFeatures {
  (void)configuration;
  (void)windowFeatures;
  NSString *wvId = [self idForChildWebView:webView];
  NSString *url = navigationAction.request.URL.absoluteString ?: @"";
  if (wvId && url.length > 0) {
    BOOL bg = (navigationAction.modifierFlags & NSEventModifierFlagCommand) != 0;
    [self emitEvent:@"preview:openLink" data:@{ @"tabId": wvId, @"url": url, @"background": @(bg) }];
  } else if (url.length > 0) {
    [[NSWorkspace sharedWorkspace] openURL:navigationAction.request.URL];
  }
  return nil;
}

- (void)webView:(WKWebView *)webView didStartProvisionalNavigation:(WKNavigation *)navigation {
  (void)navigation;
  NSString *wvId = [self idForChildWebView:webView];
  if (wvId) {
    [self cancelPendingPickForTab:wvId sendCancel:NO];
    [self emitChildState:webView id:wvId loading:YES];
  }
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
  (void)navigation;
  if (webView == self.webView) {
    [self hostLog:[NSString stringWithFormat:@"didFinishNavigation: %@", webView.URL.absoluteString ?: @"(null)"]];
    return;
  }
  NSString *wvId = [self idForChildWebView:webView];
  if (!wvId) return;
  [self emitChildState:webView id:wvId loading:NO];
  ChildWebViewRecord *rec = self.childWebViews[wvId];
  if (rec && rec.audioMuted) {
    [webView evaluateJavaScript:@"document.querySelectorAll('audio,video').forEach(function(m){m.muted=true;});"
              completionHandler:nil];
  }
  if (self.annotationTheme) {
    [self sendToChild:wvId channel:@"preview:annotation-theme" args:@[ self.annotationTheme ]];
  }
  NSNumber *sendEn = self.annotationSendEnabled[wvId];
  if (sendEn) {
    [self sendToChild:wvId channel:@"preview:annotation-send-enabled" args:@[ sendEn ]];
  }
}

- (void)webView:(WKWebView *)webView
    didFailNavigation:(WKNavigation *)navigation
            withError:(NSError *)error {
  (void)navigation;
  if (webView == self.webView) {
    [self hostLog:[NSString stringWithFormat:@"didFailNavigation: code=%ld %@ url=%@",
                            (long)error.code,
                            error.localizedDescription ?: @"",
                            webView.URL.absoluteString ?: @"(null)"]];
    return;
  }
  NSString *wvId = [self idForChildWebView:webView];
  if (!wvId || error.code == NSURLErrorCancelled) return;
  [self emitEvent:@"webview:state"
             data:@{
               @"id": wvId,
               @"url": webView.URL.absoluteString ?: @"",
               @"title": webView.title ?: @"Load failed",
               @"canGoBack": @(webView.canGoBack),
               @"canGoForward": @(webView.canGoForward),
               @"loading": @NO,
               @"code": @(error.code),
               @"error": error.localizedDescription ?: @"Navigation failed",
             }];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
  fprintf(stderr, "[t3-webview] webContentProcessDidTerminate (main=%d)\n",
          webView == self.webView ? 1 : 0);
  fflush(stderr);
}

- (void)webView:(WKWebView *)webView
    didFailProvisionalNavigation:(WKNavigation *)navigation
                       withError:(NSError *)error {
  [self webView:webView didFailNavigation:navigation withError:error];
}

- (void)openOrUpdateChildWebView:(NSDictionary *)params {
  NSString *wvId = params[@"id"] ?: @"default";
  NSString *urlStr = params[@"url"];
  NSDictionary *rectDict = params[@"rect"];
  BOOL visible = rectDict[@"visible"] != nil ? [rectDict[@"visible"] boolValue] : YES;
  NSRect nextFrame = [self cocoaRectFromDom:rectDict];

  ChildWebViewRecord *rec = self.childWebViews[wvId];
  if (!rec) {
    NSView *container = [[NSView alloc] initWithFrame:nextFrame];
    container.wantsLayer = YES;
    container.layer.zPosition = 100.0;
    container.layer.cornerRadius = 6.0;
    container.layer.masksToBounds = YES;
    container.autoresizingMask = NSViewNotSizable;

    WKWebViewConfiguration *childCfg = [[WKWebViewConfiguration alloc] init];
    childCfg.websiteDataStore = [WKWebsiteDataStore defaultDataStore];
    WKUserContentController *childUcc = childCfg.userContentController;
    [childUcc addScriptMessageHandler:self name:@"t3Guest"];
    if (self.previewGuestScript.length > 0) {
      WKUserScript *guestScript = [[WKUserScript alloc]
            initWithSource:self.previewGuestScript
             injectionTime:WKUserScriptInjectionTimeAtDocumentStart
          forMainFrameOnly:YES];
      [childUcc addUserScript:guestScript];
    }

    WKWebView *child = [[WKWebView alloc] initWithFrame:container.bounds configuration:childCfg];
    child.navigationDelegate = self;
    child.UIDelegate = self;
    if (@available(macOS 13.3, *)) {
      child.inspectable = YES;
    }
    child.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [container addSubview:child];
    [self.window.contentView addSubview:container positioned:NSWindowAbove relativeTo:self.webView];

    rec = [[ChildWebViewRecord alloc] init];
    rec.container = container;
    rec.webView = child;
    self.childWebViews[wvId] = rec;
  }

  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  rec.container.hidden = !visible;
  if (visible && !NSEqualRects(rec.container.frame, nextFrame)) {
    rec.container.frame = nextFrame;
    rec.webView.frame = rec.container.bounds;
  }
  [CATransaction commit];

  if (urlStr.length > 0) {
    NSURL *target = [NSURL URLWithString:urlStr];
    if (target) [rec.webView loadRequest:[NSURLRequest requestWithURL:target]];
  }
}

- (void)controlChildWebView:(NSDictionary *)params {
  NSString *wvId = params[@"id"] ?: @"default";
  NSString *action = params[@"action"] ?: @"";
  ChildWebViewRecord *rec = self.childWebViews[wvId];
  if (!rec && [action isEqualToString:@"navigate"]) {
    [self openOrUpdateChildWebView:@{
      @"id": wvId,
      @"url": params[@"url"] ?: @"",
      @"rect": @{ @"x": @0, @"y": @0, @"width": @1, @"height": @1, @"vw": @1, @"vh": @1, @"visible": @NO }
    }];
    return;
  }
  if (!rec) return;
  if ([action isEqualToString:@"back"] && rec.webView.canGoBack) [rec.webView goBack];
  else if ([action isEqualToString:@"forward"] && rec.webView.canGoForward) [rec.webView goForward];
  else if ([action isEqualToString:@"reload"]) [rec.webView reload];
  else if ([action isEqualToString:@"hardReload"]) [rec.webView reloadFromOrigin];
  else if ([action isEqualToString:@"stop"]) [rec.webView stopLoading];
  else if ([action isEqualToString:@"shown"]) {
    BOOL vis = [params[@"visible"] boolValue];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    rec.container.hidden = !vis;
    [CATransaction commit];
  } else if ([action isEqualToString:@"zoom"]) {
    double z = [params[@"zoomFactor"] doubleValue];
    if (z >= 0.25 && z <= 5.0) rec.webView.pageZoom = z;
  } else if ([action isEqualToString:@"colorScheme"]) {
    NSString *cs = params[@"colorScheme"] ?: @"system";
    if ([cs isEqualToString:@"dark"]) {
      rec.webView.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    } else if ([cs isEqualToString:@"light"]) {
      rec.webView.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    } else {
      rec.webView.appearance = nil;
    }
  } else if ([action isEqualToString:@"audioMuted"]) {
    BOOL muted = [params[@"muted"] boolValue];
    rec.audioMuted = muted;
    NSString *js = muted
        ? @"document.querySelectorAll('audio,video').forEach(function(m){m.muted=true;});"
        : @"document.querySelectorAll('audio,video').forEach(function(m){m.muted=false;});";
    [rec.webView evaluateJavaScript:js completionHandler:nil];
  } else if ([action isEqualToString:@"devtools"]) {
    if (@available(macOS 13.3, *)) {
      rec.webView.inspectable = YES;
    }
    [self emitChildState:rec.webView id:wvId loading:rec.webView.isLoading];
  } else if ([action isEqualToString:@"navigate"]) {
    NSString *urlStr = params[@"url"] ?: @"";
    NSURL *target = [NSURL URLWithString:urlStr];
    if (target) [rec.webView loadRequest:[NSURLRequest requestWithURL:target]];
  }
}

- (void)closeChildWebView:(NSString *)wvId {
  NSString *key = wvId ?: @"default";
  [self cancelPendingPickForTab:key sendCancel:NO];
  ChildWebViewRecord *rec = self.childWebViews[key];
  if (rec) {
    [rec.webView.configuration.userContentController removeScriptMessageHandlerForName:@"t3Guest"];
    [rec.container removeFromSuperview];
    [self.childWebViews removeObjectForKey:key];
  }
}

- (void)handleGuestMessage:(WKScriptMessage *)message {
  NSString *tabId = [self idForChildWebView:message.webView];
  if (!tabId || ![message.body isKindOfClass:[NSString class]]) return;
  NSData *raw = [(NSString *)message.body dataUsingEncoding:NSUTF8StringEncoding];
  NSDictionary *msg = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
  if (![msg isKindOfClass:[NSDictionary class]]) return;

  NSString *channel = msg[@"channel"] ?: @"";
  NSArray *args = [msg[@"args"] isKindOfClass:[NSArray class]] ? msg[@"args"] : @[];

  if ([channel isEqualToString:@"preview:pointer-down"]) {
    self.pointerSeq += 1;
    NSISO8601DateFormatter *iso = [[NSISO8601DateFormatter alloc] init];
    [self emitEvent:@"preview:pointer"
               data:@{
                 @"tabId": tabId,
                 @"phase": @"click",
                 @"x": @0,
                 @"y": @0,
                 @"sequence": @(self.pointerSeq),
                 @"createdAt": [iso stringFromDate:[NSDate date]],
               }];
  } else if ([channel isEqualToString:@"preview:human-input"]) {
    NSDictionary *info = (args.count > 0 && [args[0] isKindOfClass:[NSDictionary class]]) ? args[0] : nil;
    if (info && [info[@"kind"] isEqualToString:@"pointer"]) {
      self.pointerSeq += 1;
      NSISO8601DateFormatter *iso = [[NSISO8601DateFormatter alloc] init];
      [self emitEvent:@"preview:pointer"
                 data:@{
                   @"tabId": tabId,
                   @"phase": @"click",
                   @"x": info[@"x"] ?: @0,
                   @"y": info[@"y"] ?: @0,
                   @"sequence": @(self.pointerSeq),
                   @"createdAt": [iso stringFromDate:[NSDate date]],
                 }];
    }
  } else if ([channel isEqualToString:@"preview:thumb-press"]) {
    NSString *dir = (args.count > 0 && [args[0] isKindOfClass:[NSString class]]) ? args[0] : @"";
    if ([dir isEqualToString:@"back"] && message.webView.canGoBack) [message.webView goBack];
    else if ([dir isEqualToString:@"forward"] && message.webView.canGoForward) [message.webView goForward];
  } else if ([channel isEqualToString:@"preview:annotation-voice-event"]) {
    if (args.count > 0 && [args[0] isKindOfClass:[NSDictionary class]]) {
      [self emitEvent:@"preview:voice" data:@{ @"tabId": tabId, @"event": args[0] }];
    }
  } else if ([channel isEqualToString:@"preview:recording-input"]) {
    if (args.count > 0 && [args[0] isKindOfClass:[NSDictionary class]]) {
      [self emitEvent:@"preview:recordingInput" data:@{ @"tabId": tabId, @"input": args[0] }];
    }
  } else if ([channel isEqualToString:@"preview:element-picked"]) {
    NSNumber *reqId = self.pendingPickReqIds[tabId];
    if (!reqId) return;
    [self.pendingPickReqIds removeObjectForKey:tabId];

    id payloadObj = args.count > 0 ? args[0] : nil;
    if (![payloadObj isKindOfClass:[NSDictionary class]]) {
      [self sendReply:@{ @"id": reqId, @"ok": @YES, @"result": [NSNull null] }];
      return;
    }

    NSDictionary *payload = (NSDictionary *)payloadObj;
    NSDictionary *cropDict = (args.count > 1 && [args[1] isKindOfClass:[NSDictionary class]]) ? args[1] : nil;
    NSString *reqSub = (args.count > 2 && [args[2] isKindOfClass:[NSString class]]) ? args[2] : @"attach";
    BOOL sendEnabled = [self.annotationSendEnabled[tabId] boolValue];
    NSString *submission = ([reqSub isEqualToString:@"send"] && sendEnabled) ? @"send" : @"attach";

    WKWebView *child = message.webView;
    WKSnapshotConfiguration *snapCfg = [[WKSnapshotConfiguration alloc] init];
    CGRect bounds = child.bounds;
    CGRect cropRect = bounds;
    if (cropDict) {
      CGFloat cx = MAX(0.0, [cropDict[@"x"] doubleValue]);
      CGFloat cy = MAX(0.0, [cropDict[@"y"] doubleValue]);
      CGFloat cw = [cropDict[@"width"] doubleValue];
      CGFloat ch = [cropDict[@"height"] doubleValue];
      if (cw > 1.0 && ch > 1.0) {
        CGFloat clampedW = MIN(cw, MAX(1.0, bounds.size.width - cx));
        CGFloat clampedH = MIN(ch, MAX(1.0, bounds.size.height - cy));
        cropRect = CGRectMake(cx, cy, clampedW, clampedH);
        snapCfg.rect = cropRect;
      }
    }

    [child takeSnapshotWithConfiguration:snapCfg
                       completionHandler:^(NSImage *snapshotImage, NSError *error) {
                         [self sendToChild:tabId channel:@"preview:annotation-captured" args:@[]];
                         NSMutableDictionary *mutablePayload = [payload mutableCopy];
                         NSUInteger imgW = 0, imgH = 0;
                         NSData *png = (!error && snapshotImage)
                             ? pngDataFlattenedOntoWhite(snapshotImage, &imgW, &imgH)
                             : nil;
                         if (png.length > 0) {
                           NSString *dataUrl = [NSString stringWithFormat:@"data:image/png;base64,%@",
                                                [png base64EncodedStringWithOptions:0]];
                           mutablePayload[@"screenshot"] = @{
                             @"dataUrl": dataUrl,
                             @"width": @(imgW),
                             @"height": @(imgH),
                             @"cropRect": @{
                               @"x": @(cropRect.origin.x),
                               @"y": @(cropRect.origin.y),
                               @"width": @(cropRect.size.width),
                               @"height": @(cropRect.size.height),
                             },
                           };
                           [self sendReply:@{
                             @"id": reqId,
                             @"ok": @YES,
                             @"result": @{ @"annotation": mutablePayload, @"submission": submission },
                           }];
                         } else {
                           [self sendReply:@{
                             @"id": reqId,
                             @"ok": @YES,
                             @"result": @{
                               @"annotation": mutablePayload,
                               @"submission": submission,
                               @"screenshotFailed": @YES,
                             },
                           }];
                         }
                       }];
  }
}

/* ── IPC Message Handler ────────────────────────────────────────────────── */

- (void)sendReply:(NSDictionary *)reply {
  NSData *replyData = [NSJSONSerialization dataWithJSONObject:reply options:0 error:nil];
  if (!replyData) return;
  NSString *replyJson = [[NSString alloc] initWithData:replyData encoding:NSUTF8StringEncoding];
  NSString *js = [NSString stringWithFormat:@"window.__scriptcNativeReply(%@);", replyJson];
  [self.webView evaluateJavaScript:js completionHandler:nil];
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
  (void)userContentController;
  if ([message.name isEqualToString:@"t3Guest"]) {
    [self handleGuestMessage:message];
    return;
  }
  if (![message.body isKindOfClass:[NSString class]]) return;
  NSData *raw = [(NSString *)message.body dataUsingEncoding:NSUTF8StringEncoding];
  NSDictionary *req = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
  if (![req isKindOfClass:[NSDictionary class]]) return;

  NSNumber *reqId = req[@"id"] ?: @0;
  NSString *op = req[@"op"] ?: @"";
  NSMutableDictionary *reply = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                                        reqId, @"id", @YES, @"ok", nil];

  if ([op isEqualToString:@"debug.log"]) {
    NSString *msg = req[@"payload"] ?: @"";
    fprintf(stderr, "[t3-js] %s\n", msg.UTF8String);
    fflush(stderr);
    NSString *logPath = [self.t3HomeDir stringByAppendingPathComponent:@"webview.log"];
    NSString *line = [NSString stringWithFormat:@"%@\n", msg];
    if (![[NSFileManager defaultManager] fileExistsAtPath:logPath]) {
      [[NSFileManager defaultManager] createFileAtPath:logPath contents:nil attributes:nil];
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
    [fh seekToEndOfFile];
    [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
    return;
  } else if ([op isEqualToString:@"auth.getBearerToken"]) {
    NSString *tok = [self ensureBearerAccessToken];
    if (tok.length > 0) {
      reply[@"result"] = tok;
    } else {
      reply[@"ok"] = @NO;
      reply[@"error"] = @"Bearer token exchange failed";
    }
  } else if ([op isEqualToString:@"core.normalizeUrl"]) {
    NSString *u = req[@"payload"] ?: @"";
    NSData *d = [u dataUsingEncoding:NSUTF8StringEncoding];
    const uint8_t *outPtr = NULL;
    size_t outLen = 0;
    core_normalize_preview_url((const uint8_t *)d.bytes, d.length, &outPtr, &outLen);
    reply[@"result"] = copyCoreString(outPtr, outLen);
  } else if ([op isEqualToString:@"webview.open"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if ([p isKindOfClass:[NSDictionary class]]) [self openOrUpdateChildWebView:p];
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"webview.control"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if ([p isKindOfClass:[NSDictionary class]]) [self controlChildWebView:p];
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"webview.close"]) {
    [self closeChildWebView:req[@"payload"] ?: @"default"];
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"webview.eval"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSString *wvId = [p isKindOfClass:[NSDictionary class]] ? (p[@"id"] ?: @"default") : @"default";
    NSString *script = [p isKindOfClass:[NSDictionary class]] ? (p[@"script"] ?: @"") : @"";
    ChildWebViewRecord *rec = self.childWebViews[wvId];
    if (!rec || !rec.webView) {
      reply[@"ok"] = @NO;
      reply[@"error"] = @"child webview not found";
      [self sendReply:reply];
      return;
    }
    [rec.webView evaluateJavaScript:script
                  completionHandler:^(id result, NSError *error) {
                    if (error) {
                      reply[@"ok"] = @NO;
                      reply[@"error"] = error.localizedDescription ?: @"eval error";
                    } else {
                      reply[@"result"] = result ? [NSString stringWithFormat:@"%@", result] : @"";
                    }
                    [self sendReply:reply];
                  }];
    return;
  } else if ([op isEqualToString:@"preview.setAnnotationTheme"]) {
    NSString *payload = req[@"payload"] ?: @"";
    id parsed = payload.length > 0
        ? [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil]
        : nil;
    if ([parsed isKindOfClass:[NSDictionary class]]) {
      self.annotationTheme = (NSDictionary *)parsed;
      for (NSString *tabId in self.childWebViews) {
        [self sendToChild:tabId channel:@"preview:annotation-theme" args:@[ self.annotationTheme ]];
      }
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.setAnnotationSendEnabled"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSString *tabId = [p isKindOfClass:[NSDictionary class]] ? (p[@"tabId"] ?: @"") : @"";
    BOOL enabled = [p isKindOfClass:[NSDictionary class]] ? [p[@"enabled"] boolValue] : NO;
    if (tabId.length > 0) {
      self.annotationSendEnabled[tabId] = @(enabled);
      [self sendToChild:tabId channel:@"preview:annotation-send-enabled" args:@[ @(enabled) ]];
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.updateAnnotationVoice"]) {
    NSString *payload = req[@"payload"] ?: @"";
    NSDictionary *state = payload.length > 0
        ? [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil]
        : nil;
    if ([state isKindOfClass:[NSDictionary class]]) {
      NSString *tabId = state[@"tabId"] ?: @"";
      if (tabId.length > 0) {
        [self sendToChild:tabId channel:@"preview:annotation-voice-state" args:@[ state ]];
      }
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.pickElement"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSString *tabId = [p isKindOfClass:[NSDictionary class]] ? (p[@"tabId"] ?: @"") : @"";
    id voice = [p isKindOfClass:[NSDictionary class]] ? (p[@"voice"] ?: [NSNull null]) : [NSNull null];
    ChildWebViewRecord *rec = self.childWebViews[tabId];
    if (!rec || !rec.webView) {
      reply[@"ok"] = @NO;
      reply[@"error"] = @"Preview tab is not active";
      [self sendReply:reply];
      return;
    }
    [self cancelPendingPickForTab:tabId sendCancel:YES];
    self.pendingPickReqIds[tabId] = reqId;
    [self.window makeFirstResponder:rec.webView];
    BOOL sendEnabled = [self.annotationSendEnabled[tabId] boolValue];
    id themeArg = self.annotationTheme ?: [NSNull null];
    [self sendToChild:tabId channel:@"preview:start-pick" args:@[ themeArg, @(sendEnabled), voice ]];
    return;
  } else if ([op isEqualToString:@"preview.cancelPickElement"]) {
    NSString *tabId = req[@"payload"] ?: @"";
    if (tabId.length > 0) {
      [self cancelPendingPickForTab:tabId sendCancel:YES];
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.captureScreenshot"]) {
    NSString *tabId = req[@"payload"] ?: @"";
    ChildWebViewRecord *rec = self.childWebViews[tabId];
    if (!rec || !rec.webView) {
      reply[@"ok"] = @NO;
      reply[@"error"] = @"Preview tab not found";
      [self sendReply:reply];
      return;
    }
    [rec.webView takeSnapshotWithConfiguration:nil
                             completionHandler:^(NSImage *image, NSError *error) {
                               NSUInteger w = 0, h = 0;
                               NSData *png = (!error && image)
                                   ? pngDataFlattenedOntoWhite(image, &w, &h)
                                   : nil;
                               if (png.length == 0) {
                                 reply[@"ok"] = @NO;
                                 reply[@"error"] = error.localizedDescription ?: @"Snapshot failed";
                                 [self sendReply:reply];
                                 return;
                               }
                               NSString *artDir = [self.t3HomeDir stringByAppendingPathComponent:@"preview-artifacts"];
                               [[NSFileManager defaultManager] createDirectoryAtPath:artDir
                                                         withIntermediateDirectories:YES
                                                                          attributes:nil
                                                                               error:nil];
                               NSString *artId = [[NSUUID UUID] UUIDString].lowercaseString;
                               NSString *filePath = [artDir stringByAppendingPathComponent:
                                   [NSString stringWithFormat:@"%@.png", artId]];
                               [png writeToFile:filePath atomically:YES];
                               self.artifactPaths[artId] = filePath;
                               NSISO8601DateFormatter *iso = [[NSISO8601DateFormatter alloc] init];
                               reply[@"result"] = @{
                                 @"id": artId,
                                 @"tabId": tabId,
                                 @"path": filePath,
                                 @"mimeType": @"image/png",
                                 @"sizeBytes": @(png.length),
                                 @"createdAt": [iso stringFromDate:[NSDate date]],
                               };
                               [self sendReply:reply];
                             }];
    return;
  } else if ([op isEqualToString:@"preview.readArtifact"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSString *artId = [p isKindOfClass:[NSDictionary class]] ? (p[@"artifactId"] ?: @"") : @"";
    NSUInteger maxBytes = [p isKindOfClass:[NSDictionary class]] ? [p[@"maxBytes"] unsignedIntegerValue] : 26214400;
    NSString *filePath = self.artifactPaths[artId];
    if (filePath.length == 0 && artId.length > 0) {
      NSString *candidate = [[self.t3HomeDir stringByAppendingPathComponent:@"preview-artifacts"]
          stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.png", artId.lastPathComponent]];
      if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) filePath = candidate;
    }
    NSData *data = filePath.length > 0 ? [NSData dataWithContentsOfFile:filePath] : nil;
    if (!data || data.length > maxBytes) {
      reply[@"ok"] = @NO;
      reply[@"error"] = data ? @"Artifact exceeds maxBytes" : @"Artifact not found";
    } else {
      reply[@"result"] = [data base64EncodedStringWithOptions:0];
    }
  } else if ([op isEqualToString:@"preview.revealArtifact"]) {
    NSString *path = req[@"payload"] ?: @"";
    if (path.length > 0) {
      [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[ [NSURL fileURLWithPath:path] ]];
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.copyArtifactToClipboard"]) {
    NSString *path = req[@"payload"] ?: @"";
    NSData *png = path.length > 0 ? [NSData dataWithContentsOfFile:path] : nil;
    if (png.length > 0) {
      NSPasteboard *pb = [NSPasteboard generalPasteboard];
      [pb clearContents];
      [pb setData:png forType:NSPasteboardTypePNG];
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"clipboard.writePng"]) {
    NSString *b64 = req[@"payload"] ?: @"";
    NSData *png = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    if (png.length > 0) {
      NSPasteboard *pb = [NSPasteboard generalPasteboard];
      [pb clearContents];
      [pb setData:png forType:NSPasteboardTypePNG];
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.findInPage"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSString *tabId = [p isKindOfClass:[NSDictionary class]] ? (p[@"tabId"] ?: @"") : @"";
    NSString *text = [p isKindOfClass:[NSDictionary class]] ? (p[@"text"] ?: @"") : @"";
    NSDictionary *opts = [p isKindOfClass:[NSDictionary class]] && [p[@"options"] isKindOfClass:[NSDictionary class]] ? p[@"options"] : @{};
    BOOL forward = opts[@"forward"] != nil ? [opts[@"forward"] boolValue] : YES;
    BOOL newSession = opts[@"newSession"] != nil ? [opts[@"newSession"] boolValue] : YES;
    ChildWebViewRecord *rec = self.childWebViews[tabId];
    if (rec && rec.webView && text.length > 0) {
      if (@available(macOS 11.0, *)) {
        WKFindConfiguration *fc = [[WKFindConfiguration alloc] init];
        fc.backwards = !forward;
        fc.caseSensitive = NO;
        fc.wraps = YES;
        [rec.webView findString:text
              withConfiguration:fc
              completionHandler:^(WKFindResult *res) {
                NSData *qJson = [NSJSONSerialization dataWithJSONObject:@[ text ] options:0 error:nil];
                NSString *qArr = qJson ? [[NSString alloc] initWithData:qJson encoding:NSUTF8StringEncoding] : @"[\"\"]";
                NSString *countJs = [NSString stringWithFormat:
                    @"(function(){ var q = (%@)[0].toLowerCase(); if (!q) return 0; var t = (document.body && document.body.innerText || '').toLowerCase(); var c = 0, i = 0; while ((i = t.indexOf(q, i)) !== -1) { c++; i += q.length; } return c; })()",
                    qArr];
                [rec.webView evaluateJavaScript:countJs
                              completionHandler:^(id countRes, NSError *err) {
                                (void)err;
                                NSInteger total = [countRes respondsToSelector:@selector(integerValue)] ? [countRes integerValue] : (res.matchFound ? 1 : 0);
                                if (res.matchFound && total == 0) total = 1;
                                NSInteger cur = [self.findOrdinals[tabId] integerValue];
                                if (!res.matchFound || total == 0) {
                                  cur = 0;
                                } else if (newSession) {
                                  cur = 1;
                                } else {
                                  cur = forward ? ((cur % total) + 1) : (cur <= 1 ? total : cur - 1);
                                }
                                self.findOrdinals[tabId] = @(cur);
                                [self emitEvent:@"preview:findResult"
                                           data:@{
                                             @"tabId": tabId,
                                             @"activeMatchOrdinal": @(cur),
                                             @"matches": @(total),
                                           }];
                              }];
              }];
      }
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.stopFindInPage"]) {
    NSString *tabId = req[@"payload"] ?: @"";
    ChildWebViewRecord *rec = self.childWebViews[tabId];
    self.findOrdinals[tabId] = @0;
    if (rec && rec.webView) {
      [rec.webView evaluateJavaScript:@"window.getSelection && window.getSelection().removeAllRanges();"
                    completionHandler:nil];
    }
    [self emitEvent:@"preview:findResult"
               data:@{ @"tabId": tabId, @"activeMatchOrdinal": @0, @"matches": @0 }];
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"preview.clearCookies"]) {
    NSSet<NSString *> *types = [NSSet setWithObject:WKWebsiteDataTypeCookies];
    [[WKWebsiteDataStore defaultDataStore] removeDataOfTypes:types
                                               modifiedSince:[NSDate distantPast]
                                           completionHandler:^{
                                             [self sendReply:reply];
                                           }];
    return;
  } else if ([op isEqualToString:@"preview.clearCache"]) {
    NSSet<NSString *> *types = [NSSet setWithObjects:WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, nil];
    [[WKWebsiteDataStore defaultDataStore] removeDataOfTypes:types
                                               modifiedSince:[NSDate distantPast]
                                           completionHandler:^{
                                             [self sendReply:reply];
                                           }];
    return;
  } else if ([op isEqualToString:@"shell.openExternal"]) {
    NSString *urlStr = req[@"payload"] ?: @"";
    NSURL *u = [NSURL URLWithString:urlStr];
    BOOL opened = (u != nil) ? [[NSWorkspace sharedWorkspace] openURL:u] : NO;
    reply[@"ok"] = @(opened);
    reply[@"result"] = opened ? @"ok" : @"failed";
  } else if ([op isEqualToString:@"window.reveal"]) {
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"window.startDrag"]) {
    NSEvent *ev = self.webView.lastMouseDownEvent ?: NSApp.currentEvent;
    if (ev && self.window) {
      [self.window performWindowDragWithEvent:ev];
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"window.doubleClickTitlebar"]) {
    NSString *action = [[NSUserDefaults standardUserDefaults] stringForKey:@"AppleActionOnDoubleClick"];
    if ([action isEqualToString:@"Minimize"]) {
      [self.window performMiniaturize:nil];
    } else if (![action isEqualToString:@"None"]) {
      [self.window performZoom:nil];
    }
    reply[@"result"] = @"ok";
  } else if ([op isEqualToString:@"storage.read"]) {
    NSString *fname = [(req[@"payload"] ?: @"") lastPathComponent];
    NSString *full = [self.t3HomeDir stringByAppendingPathComponent:fname];
    NSString *content = [NSString stringWithContentsOfFile:full encoding:NSUTF8StringEncoding error:nil];
    reply[@"result"] = content ?: @"";
  } else if ([op isEqualToString:@"storage.write"]) {
    NSString *payload = req[@"payload"] ?: @"{}";
    NSDictionary *p = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSString *fname = [(p[@"file"] ?: @"") lastPathComponent];
    NSString *content = p[@"content"] ?: @"";
    if (fname.length > 0) {
      NSString *full = [self.t3HomeDir stringByAppendingPathComponent:fname];
      BOOL ok = [content writeToFile:full atomically:YES encoding:NSUTF8StringEncoding error:nil];
      reply[@"ok"] = @(ok);
      reply[@"result"] = ok ? @"ok" : @"write failed";
    } else {
      reply[@"ok"] = @NO;
    }
  } else if ([op isEqualToString:@"dialog.pickFolder"]) {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    [panel beginSheetModalForWindow:self.window
                  completionHandler:^(NSModalResponse resp) {
                    NSMutableDictionary *asyncReply = [NSMutableDictionary
                        dictionaryWithObjectsAndKeys:reqId, @"id", @YES, @"ok", nil];
                    if (resp == NSModalResponseOK && panel.URL != nil) {
                      asyncReply[@"result"] = panel.URL.path ?: @"";
                    } else {
                      asyncReply[@"result"] = @"";
                    }
                    [self sendReply:asyncReply];
                  }];
    return;
  } else {
    reply[@"ok"] = @NO;
    reply[@"error"] = @"unknown op";
  }

  [self sendReply:reply];
}

@end

static int runSelfTest(void) {
  const uint8_t *ptr = NULL;
  size_t len = 0;

  const char *act = "{\"kind\":\"server.set_port\",\"port\":4123}";
  core_dispatch_json((const uint8_t *)act, strlen(act), &ptr, &len);
  BOOL dispatchOk = (memmem(ptr, len, "\"serverPort\":4123", 17) != NULL);
  core_reset_results();

  // SC4013 poison-proof test
  const char *poison = "{bad json";
  core_dispatch_json((const uint8_t *)poison, strlen(poison), &ptr, &len);
  BOOL poisonSafe = (memmem(ptr, len, "\"serverPort\":4123", 17) != NULL);
  core_reset_results();

  // Bootstrap JSON test
  const char *h = "127.0.0.1";
  const char *home = "/tmp/t3-test";
  const char *tok = "abc123";
  core_build_backend_bootstrap_json(
      4123.0, (const uint8_t *)h, strlen(h), (const uint8_t *)home, strlen(home),
      (const uint8_t *)tok, strlen(tok), &ptr, &len);
  BOOL bootstrapOk = (memmem(ptr, len, "\"desktopBootstrapToken\":\"abc123\"", 32) != NULL);
  core_reset_results();

  // URL normalization test
  const char *rawUrl = "localhost:5173";
  core_normalize_preview_url((const uint8_t *)rawUrl, strlen(rawUrl), &ptr, &len);
  BOOL urlNormOk = (len == 21 && memcmp(ptr, "http://localhost:5173", 21) == 0);
  core_reset_results();

  BOOL ok = dispatchOk && poisonSafe && bootstrapOk && urlNormOk;
  printf("{\"ok\":%s,\"abiVersion\":%u,\"buildId\":\"%016llx\",\"dispatchOk\":%s,\"poisonSafe\":%s,\"bootstrapOk\":%s,\"urlNormOk\":%s}\n",
         ok ? "true" : "false",
         core_abi_version(),
         (unsigned long long)core_build_id(),
         dispatchOk ? "true" : "false",
         poisonSafe ? "true" : "false",
         bootstrapOk ? "true" : "false",
         urlNormOk ? "true" : "false");
  return ok ? 0 : 1;
}

int main(int argc, const char *argv[]) {
  core_set_panic_sink(on_core_panic, NULL);
  core_init();

  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--self-test") == 0) {
      return runSelfTest();
    }
  }

  @autoreleasepool {
    NSApplication *app = [NSApplication sharedApplication];
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    T3DesktopDelegate *delegate = [[T3DesktopDelegate alloc] init];
    [app setDelegate:delegate];
    [app run];
  }
  return 0;
}
