// RemoteMonitorClient (Objective-C, so it runs on macOS 10.13 without the Swift runtime)
//
// Runs on the iMac. Finds the server on the Mac mini (Bonjour), receives the H.264 stream
// and shows it full screen, without menu bar or Dock. It only displays the picture:
// keyboard and mouse stay attached to the Mac mini.
//
// Usage: RemoteMonitorClient [--host IPV4] [--port N]
// Quit with Command+Q.

#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <sys/resource.h>
#include <mach/mach.h>

// Wire protocol (same as the server): 1 byte type, 4 bytes big-endian length, payload.
enum { MsgHello = 1, MsgParams = 2, MsgFrame = 3, MsgRequestKey = 4, MsgStats = 5, MsgStill = 6, MsgConfig = 7 };
static NSString *const kBrowseType = @"_imacmonitor._tcp.";
static const uint16_t kDefaultPort = 54321;

// MARK: - Socket helpers

static BOOL readExact(int fd, void *buf, size_t n) {
    size_t got = 0;
    while (got < n) {
        ssize_t r = recv(fd, (uint8_t *)buf + got, n - got, 0);
        if (r <= 0) return NO;
        got += (size_t)r;
    }
    return YES;
}

static BOOL writeAll(int fd, const void *buf, size_t n) {
    size_t sent = 0;
    while (sent < n) {
        ssize_t r = send(fd, (const uint8_t *)buf + sent, n - sent, 0);
        if (r <= 0) return NO;
        sent += (size_t)r;
    }
    return YES;
}

static uint32_t readBE32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static void writeBE32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

// MARK: - Measurements

static double processCPUSeconds(void) {
    struct rusage ru;
    getrusage(RUSAGE_SELF, &ru);
    return ru.ru_utime.tv_sec + ru.ru_utime.tv_usec / 1e6 + ru.ru_stime.tv_sec + ru.ru_stime.tv_usec / 1e6;
}

// Busy and total CPU ticks of the whole machine.
static void systemCPUTicks(uint64_t *busy, uint64_t *total) {
    host_cpu_load_info_data_t info;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    if (host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, (host_info_t)&info, &count) != KERN_SUCCESS) {
        *busy = 0; *total = 1; return;
    }
    uint64_t b = (uint64_t)info.cpu_ticks[CPU_STATE_USER] + info.cpu_ticks[CPU_STATE_SYSTEM] + info.cpu_ticks[CPU_STATE_NICE];
    *busy = b;
    *total = b + info.cpu_ticks[CPU_STATE_IDLE];
}

// MARK: - Video view

@interface VideoView : NSView
@property (nonatomic, strong) AVSampleBufferDisplayLayer *videoLayer;
@property (nonatomic, strong) CALayer *stillLayer;   // lossless picture shown while the screen is still
@end

@implementation VideoView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _videoLayer = [AVSampleBufferDisplayLayer layer];
        _videoLayer.videoGravity = AVLayerVideoGravityResize;
        _videoLayer.backgroundColor = [NSColor blackColor].CGColor;
        self.layer = _videoLayer;
        self.wantsLayer = YES;
        _stillLayer = [CALayer layer];
        _stillLayer.frame = CGRectMake(0, 0, frame.size.width, frame.size.height);
        _stillLayer.contentsGravity = kCAGravityResize;
        _stillLayer.hidden = YES;
        [_videoLayer addSublayer:_stillLayer];
    }
    return self;
}

// The pointer of the iMac is fully transparent over the video, whatever app is active.
- (void)resetCursorRects {
    static NSCursor *invisible;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(16, 16)];
        invisible = [[NSCursor alloc] initWithImage:img hotSpot:NSZeroPoint];
    });
    [self addCursorRect:self.bounds cursor:invisible];
}
@end

// MARK: - Kiosk window

@interface KioskWindow : NSWindow
@end

@implementation KioskWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
@end

// MARK: - Link to the server

@interface Link : NSObject <NSNetServiceBrowserDelegate, NSNetServiceDelegate>
@property (nonatomic, strong) VideoView *view;
@property (nonatomic, copy) NSString *fixedHost;
@property (nonatomic) uint16_t fixedPort;
@property (nonatomic, strong) NSNetServiceBrowser *browser;
@property (nonatomic, strong) NSNetService *resolving;
@property (nonatomic) BOOL busy;                      // a connection thread is running (main thread only)
@property (nonatomic, strong) id activity;            // keeps the iMac awake while connected
@property (nonatomic, strong) id standbyActivity;     // keeps the iMac itself awake (screen may sleep)
@property (atomic) BOOL stillShown;                  // the lossless picture is on screen
@property (atomic) BOOL connected;                   // a stream is currently being received
@property (nonatomic) BOOL noSleep;                   // never put the iMac to sleep when the server is away
@property (nonatomic) CFAbsoluteTime idleSince;       // last moment the link was up (main thread only)
// State used by the receiving thread only.
@property (nonatomic) CMVideoFormatDescriptionRef format;
@property (nonatomic, strong) NSData *lastSPS;
@property (nonatomic, strong) NSData *lastPPS;
@property (nonatomic) BOOL needKey;
@end

@implementation Link

- (void)start {
    // Never let the iMac itself go to sleep: it must be ready to show the picture at any time.
    self.standbyActivity = [[NSProcessInfo processInfo]
        beginActivityWithOptions:(NSActivityUserInitiated | NSActivityIdleSystemSleepDisabled)
                          reason:@"Waiting for the server"];
    // Every few seconds, if there is no connection, try again.
    self.idleSince = CFAbsoluteTimeGetCurrent();
    [NSTimer scheduledTimerWithTimeInterval:3 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    // After waking up, give the server time to reconnect before sleeping again.
    [[[NSWorkspace sharedWorkspace] notificationCenter]
        addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *n) { self.idleSince = CFAbsoluteTimeGetCurrent(); }];
    [self tick];
}

// Like a real monitor: when the Mac mini is off, the iMac turns its screen off.
// The Mac itself stays awake (Wake-on-LAN is not reliable on this model), and the
// screen is turned on again as soon as the server connects.
static const double kSleepAfterSeconds = 30;

- (void)wakeDisplay {
    // Declare local user activity: this is the supported way to turn the display on.
    IOPMAssertionID aid = 0;
    IOPMAssertionDeclareUserActivity(CFSTR("Remote monitor connected"), kIOPMUserActiveLocal, &aid);
    // Also nudge the pointer by one pixel, which wakes the display on older systems.
    CGEventRef ev = CGEventCreate(NULL);
    CGPoint p = CGEventGetLocation(ev);
    CFRelease(ev);
    CGEventRef mv = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, CGPointMake(p.x + 1, p.y), kCGMouseButtonLeft);
    CGEventPost(kCGHIDEventTap, mv);
    CFRelease(mv);
    [self runTool:@"/usr/bin/caffeinate" arguments:@[@"-u", @"-t", @"2"]];
}

- (void)runTool:(NSString *)path arguments:(NSArray *)args {
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = path;
    task.arguments = args;
    @try { [task launch]; } @catch (NSException *e) { NSLog(@"%@ failed: %@", path, e); }
}

- (void)checkSleep {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (self.connected) { self.idleSince = now; return; }
    double limit = (double)[[NSUserDefaults standardUserDefaults] integerForKey:@"sleepAfter"];
    if (limit < 5) limit = kSleepAfterSeconds;
    if (self.noSleep || now - self.idleSince < limit) return;
    self.idleSince = now;
    NSLog(@"server away, turning the screen off");
    [self runTool:@"/usr/bin/pmset" arguments:@[@"displaysleepnow"]];
}

- (void)tick {
    [self checkSleep];
    if (self.busy) return;
    if (self.fixedHost.length > 0) {
        struct sockaddr_in sin;
        memset(&sin, 0, sizeof(sin));
        sin.sin_len = sizeof(sin);
        sin.sin_family = AF_INET;
        sin.sin_port = htons(self.fixedPort);
        if (inet_pton(AF_INET, self.fixedHost.UTF8String, &sin.sin_addr) == 1) {
            [self connectTo:sin];
        }
        return;
    }
    [self.browser stop];
    [self.resolving stop];
    self.browser = [[NSNetServiceBrowser alloc] init];
    self.browser.delegate = self;
    [self.browser searchForServicesOfType:kBrowseType inDomain:@"local."];
}

// MARK: Bonjour

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didFindService:(NSNetService *)service moreComing:(BOOL)moreComing {
    if (self.busy) return;
    self.resolving = service;
    service.delegate = self;
    [service resolveWithTimeout:5];
}

- (void)netServiceDidResolveAddress:(NSNetService *)sender {
    if (self.busy) return;
    for (NSData *a in sender.addresses) {
        if (a.length < sizeof(struct sockaddr_in)) continue;
        struct sockaddr_in sin;
        memcpy(&sin, a.bytes, sizeof(sin));
        if (sin.sin_family == AF_INET) {
            [self connectTo:sin];
            return;
        }
    }
}

// MARK: connection

- (void)connectTo:(struct sockaddr_in)sin {
    if (self.busy) return;
    self.busy = YES;
    [self.browser stop];
    self.browser = nil;
    [self.resolving stop];
    self.resolving = nil;

    // Screen size in points, rounded down to even numbers.
    NSSize size = [NSScreen mainScreen].frame.size;
    uint32_t w = ((uint32_t)size.width) & ~1u;
    uint32_t h = ((uint32_t)size.height) & ~1u;

    NSData *addr = [NSData dataWithBytes:&sin length:sizeof(sin)];
    NSThread *t = [[NSThread alloc] initWithTarget:self selector:@selector(runThread:)
                                            object:@{@"addr": addr, @"w": @(w), @"h": @(h)}];
    t.stackSize = 1 << 20;
    [t start];
}

- (void)runThread:(NSDictionary *)args {
    @autoreleasepool {
        struct sockaddr_in sin;
        memcpy(&sin, [args[@"addr"] bytes], sizeof(sin));
        uint32_t w = [args[@"w"] unsignedIntValue];
        uint32_t h = [args[@"h"] unsignedIntValue];

        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) { [self finish]; return; }
        if (connect(fd, (struct sockaddr *)&sin, sizeof(sin)) != 0) { close(fd); [self finish]; return; }

        int one = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        int rcvbuf = 4 << 20;
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));
        NSLog(@"connected to server");
        self.connected = YES;

        // Detect a dead server quickly even if the TCP connection is not closed cleanly.
        int keep = 1, idle = 5, intvl = 2, cnt = 3;
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &keep, sizeof(keep));
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, sizeof(idle));
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, sizeof(intvl));
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof(cnt));

        dispatch_async(dispatch_get_main_queue(), ^{
            self.view.videoLayer.hidden = NO;
            // Turn the screen on (declares user activity for 2 seconds).
            [self wakeDisplay];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [self wakeDisplay]; });
            self.activity = [[NSProcessInfo processInfo]
                beginActivityWithOptions:(NSActivityUserInitiated | NSActivityIdleDisplaySleepDisabled | NSActivityIdleSystemSleepDisabled)
                                  reason:@"Showing the remote monitor"];
        });

        // Reset the decoding state for the new connection.
        if (self.format) { CFRelease(self.format); self.format = NULL; }
        self.lastSPS = nil;
        self.lastPPS = nil;
        self.needKey = YES;
        [self.view.videoLayer flushAndRemoveImage];

        uint8_t hello[13];
        hello[0] = MsgHello;
        writeBE32(hello + 1, 8);
        writeBE32(hello + 5, w);
        writeBE32(hello + 9, h);
        if (!writeAll(fd, hello, sizeof(hello))) { close(fd); [self finish]; return; }

        // Measurements sent to the server every 5 seconds (it writes them to its log).
        double windowStart = CFAbsoluteTimeGetCurrent() * 1000.0;
        double lastArrival = 0, maxGap = 0, handleMs = 0, maxHandle = 0;
        uint32_t frames = 0, failed = 0;
        double cpu0 = processCPUSeconds();
        uint64_t sysBusy0, sysTotal0;
        systemCPUTicks(&sysBusy0, &sysTotal0);

        BOOL alive = YES;
        while (alive) {
            @autoreleasepool {
                uint8_t hdr[5];
                if (!readExact(fd, hdr, 5)) { alive = NO; break; }
                uint32_t len = readBE32(hdr + 1);
                if (len > 64000000) { alive = NO; break; }
                NSMutableData *payload = [NSMutableData dataWithLength:len];
                if (len > 0 && !readExact(fd, payload.mutableBytes, len)) { alive = NO; break; }

                if (hdr[0] == MsgParams) {
                    [self handleParams:payload];
                } else if (hdr[0] == MsgConfig) {
                    // Seconds without a server after which the screen turns off (set from the Mac mini menu).
                    if (payload.length >= 4) {
                        uint32_t v = readBE32(payload.bytes);
                        [[NSUserDefaults standardUserDefaults] setInteger:v forKey:@"sleepAfter"];
                    }
                } else if (hdr[0] == MsgStill) {
                    [self showStill:payload];
                } else if (hdr[0] == MsgFrame) {
                    double t0 = CFAbsoluteTimeGetCurrent() * 1000.0;
                    if (lastArrival > 0 && t0 - lastArrival > maxGap) maxGap = t0 - lastArrival;
                    lastArrival = t0;
                    BOOL ok = [self handleFrame:payload];
                    if (self.stillShown) [self hideStill];
                    double t1 = CFAbsoluteTimeGetCurrent() * 1000.0;
                    handleMs += t1 - t0;
                    if (t1 - t0 > maxHandle) maxHandle = t1 - t0;
                    frames++;
                    if (!ok) {
                        failed++;
                        uint8_t req[5] = { MsgRequestKey, 0, 0, 0, 0 };
                        writeAll(fd, req, sizeof(req));
                    }
                    if (t1 - windowStart >= 5000) {
                        double wall = (t1 - windowStart) / 1000.0;
                        double cpu1 = processCPUSeconds();
                        uint64_t sb, st;
                        systemCPUTicks(&sb, &st);
                        double procPct = (cpu1 - cpu0) / wall * 100.0;
                        double sysPct = st > sysTotal0 ? (double)(sb - sysBusy0) / (double)(st - sysTotal0) * 100.0 : 0;
                        double load[1] = { 0 };
                        getloadavg(load, 1);
                        uint8_t msg[5 + 32];
                        msg[0] = MsgStats;
                        writeBE32(msg + 1, 32);
                        writeBE32(msg + 5, frames);
                        writeBE32(msg + 9, (uint32_t)maxGap);
                        writeBE32(msg + 13, (uint32_t)(procPct * 10));
                        writeBE32(msg + 17, frames ? (uint32_t)(handleMs / frames * 100) : 0);
                        writeBE32(msg + 21, (uint32_t)(sysPct * 10));
                        writeBE32(msg + 25, failed);
                        writeBE32(msg + 29, (uint32_t)(load[0] * 100));
                        writeBE32(msg + 33, (uint32_t)(maxHandle * 10));
                        if (!writeAll(fd, msg, sizeof(msg))) { alive = NO; break; }
                        windowStart = t1;
                        maxGap = 0; handleMs = 0; maxHandle = 0; frames = 0; failed = 0;
                        cpu0 = cpu1; sysBusy0 = sb; sysTotal0 = st;
                    }
                }
            }
        }
        close(fd);
        NSLog(@"disconnected");
        [self finish];
    }
}

- (void)finish {
    self.connected = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        // No signal: show a black screen instead of the last frame.
        [self.view.videoLayer flushAndRemoveImage];
        self.view.videoLayer.hidden = YES;
        self.view.stillLayer.hidden = YES;
        self.stillShown = NO;
        if (self.activity) {
            [[NSProcessInfo processInfo] endActivity:self.activity];
            self.activity = nil;
        }
        self.busy = NO;
    });
}

// MARK: still picture

- (void)showStill:(NSData *)png {
    NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:png];
    CGImageRef cg = rep.CGImage;
    if (!cg) return;
    CGImageRetain(cg);
    self.stillShown = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.view.stillLayer.contents = (__bridge id)cg;
        self.view.stillLayer.hidden = NO;
        [CATransaction commit];
        CGImageRelease(cg);
    });
}

- (void)hideStill {
    self.stillShown = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.view.stillLayer.hidden = YES;
        self.view.stillLayer.contents = nil;
        [CATransaction commit];
    });
}

// MARK: decoding

- (void)handleParams:(NSData *)p {
    if (p.length < 8) return;
    const uint8_t *b = p.bytes;
    uint32_t spsLen = readBE32(b);
    if (p.length < 8 + (size_t)spsLen) return;
    NSData *sps = [NSData dataWithBytes:b + 4 length:spsLen];
    uint32_t ppsLen = readBE32(b + 4 + spsLen);
    if (p.length < 8 + (size_t)spsLen + ppsLen) return;
    NSData *pps = [NSData dataWithBytes:b + 8 + spsLen length:ppsLen];

    // The same parameter sets arrive with every keyframe; only rebuild when they change.
    if (self.format && [sps isEqualToData:self.lastSPS] && [pps isEqualToData:self.lastPPS]) return;

    const uint8_t *ptrs[2] = { sps.bytes, pps.bytes };
    size_t sizes[2] = { sps.length, pps.length };
    CMVideoFormatDescriptionRef fd = NULL;
    OSStatus st = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault, 2, ptrs, sizes, 4, &fd);
    if (st == noErr && fd) {
        if (self.format) CFRelease(self.format);
        self.format = fd;
        self.lastSPS = sps;
        self.lastPPS = pps;
    } else {
        NSLog(@"format description failed: %d", (int)st);
    }
}

// Returns NO when a keyframe is needed and has not arrived yet.
- (BOOL)handleFrame:(NSData *)p {
    if (p.length <= 1 || !self.format) return NO;
    const uint8_t *b = p.bytes;
    BOOL isKey = (b[0] == 1);
    if (self.needKey && !isKey) return NO;
    if (isKey) self.needKey = NO;

    size_t dataLen = p.length - 1;
    CMBlockBufferRef block = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, dataLen, kCFAllocatorDefault,
                                           NULL, 0, dataLen, 0, &block) != kCMBlockBufferNoErr || !block) {
        return NO;
    }
    if (CMBlockBufferReplaceDataBytes(b + 1, block, 0, dataLen) != kCMBlockBufferNoErr) {
        CFRelease(block);
        return NO;
    }

    CMSampleBufferRef sample = NULL;
    size_t sampleSize = dataLen;
    CMSampleTimingInfo timing;
    timing.duration = kCMTimeInvalid;
    timing.presentationTimeStamp = CMClockGetTime(CMClockGetHostTimeClock());
    timing.decodeTimeStamp = kCMTimeInvalid;
    OSStatus st = CMSampleBufferCreateReady(kCFAllocatorDefault, block, self.format, 1, 1, &timing, 1, &sampleSize, &sample);
    CFRelease(block);
    if (st != noErr || !sample) return NO;

    // Show the frame as soon as it is decoded, and mark delta frames as non-sync.
    CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sample, true);
    if (att && CFArrayGetCount(att) > 0) {
        CFMutableDictionaryRef d = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(att, 0);
        // Literal key strings (same values as the CoreMedia constants): the constants
        // are not resolved correctly when linking with the new SDK for macOS 10.13.
        CFDictionarySetValue(d, CFSTR("DisplayImmediately"), kCFBooleanTrue);
        if (!isKey) CFDictionarySetValue(d, CFSTR("NotSync"), kCFBooleanTrue);
    }

    AVSampleBufferDisplayLayer *layer = self.view.videoLayer;
    if (layer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        [layer flush];
        self.needKey = YES;
        CFRelease(sample);
        return NO;
    }
    [layer enqueueSampleBuffer:sample];
    CFRelease(sample);
    return YES;
}

@end

// MARK: - App

@interface AppDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) Link *link;
@property (nonatomic, copy) NSString *host;
@property (nonatomic) uint16_t port;
@property (nonatomic) BOOL noSleep;
@end

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    // Full screen kiosk: no menu bar, no Dock.
    [NSApp setPresentationOptions:(NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar)];

    NSScreen *screen = [NSScreen mainScreen];
    VideoView *view = [[VideoView alloc] initWithFrame:NSMakeRect(0, 0, screen.frame.size.width, screen.frame.size.height)];

    self.window = [[KioskWindow alloc] initWithContentRect:screen.frame
                                              styleMask:NSWindowStyleMaskBorderless
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.level = CGShieldingWindowLevel();
    self.window.backgroundColor = [NSColor blackColor];
    self.window.opaque = YES;
    self.window.hasShadow = NO;
    self.window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    self.window.contentView = view;
    [self.window setFrame:screen.frame display:YES];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self.window invalidateCursorRectsForView:view];

    // Keep the pointer hidden: the hide state can be lost when the display sleeps and wakes.
    [self hidePointer];
    [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        [self hidePointer];
    }];

    // Take the focus back whenever another app steals it, so the pointer stays hidden.
    __weak AppDelegate *weakSelf = self;
    [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidResignActiveNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *n) {
        [NSApp activateIgnoringOtherApps:YES];
        [weakSelf.window makeKeyAndOrderFront:nil];
        [weakSelf.window invalidateCursorRectsForView:weakSelf.window.contentView];
    }];

    // Command+Q quits.
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event) {
        if ((event.modifierFlags & NSEventModifierFlagCommand) && [event.charactersIgnoringModifiers isEqualToString:@"q"]) {
            [NSApp terminate:nil];
            return nil;
        }
        return event;
    }];

    self.link = [[Link alloc] init];
    self.link.view = view;
    self.link.fixedHost = self.host;
    self.link.fixedPort = self.port;
    self.link.noSleep = self.noSleep;
    [self.link start];
}

- (void)hidePointer {
    [NSCursor hide];
    CGDisplayHideCursor(kCGDirectMainDisplay);
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    return NO;
}

@end

// MARK: - main

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *host = nil;
        uint16_t port = kDefaultPort;
        BOOL noSleep = NO;
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--no-sleep") == 0) noSleep = YES;
            if (strcmp(argv[i], "--host") == 0 && i + 1 < argc) host = [NSString stringWithUTF8String:argv[++i]];
            else if (strcmp(argv[i], "--port") == 0 && i + 1 < argc) port = (uint16_t)atoi(argv[++i]);
        }
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        AppDelegate *delegate = [[AppDelegate alloc] init];
        delegate.host = host;
        delegate.port = port;
        delegate.noSleep = noSleep;
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
