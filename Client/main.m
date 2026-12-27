// RemoteMonitorClient (Objective-C, so it runs on macOS 10.13 without the Swift runtime)
//
// Runs on the iMac. Finds the server on the Mac mini (Bonjour), receives the H.264 or H.265 stream
// and shows it full screen, without menu bar or Dock. Keyboard and mouse stay attached to the
// Mac mini; after pairing they can also be used on the desktop of the iMac.
//
// Usage: RemoteMonitorClient [--host IPV4] [--port N]
// Quit with Command+Q.

#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <SystemConfiguration/SystemConfiguration.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <unistd.h>
#include <sys/resource.h>
#include <mach/mach.h>
#include <pthread.h>
#include <emmintrin.h>
#include <CommonCrypto/CommonCrypto.h>
#include <CommonCrypto/CommonKeyDerivation.h>

// Wire protocol (same as the server): 1 byte type, 4 bytes big-endian length, payload.
enum { MsgHello = 1, MsgParams = 2, MsgFrame = 3, MsgRequestKey = 4, MsgStats = 5, MsgConfig = 7,
       MsgParamsHEVC = 8, MsgPairRequest = 9, MsgPairSalt = 10, MsgControlOpen = 11, MsgControlAccept = 12,
       MsgControlInput = 13, MsgControlRefused = 14, MsgPairEnd = 15 };
enum { CapHEVC = 1, CapControl = 2, CapHEVC10 = 4 };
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

static BOOL sendMessage(int fd, uint8_t type, const void *payload, uint32_t len) {
    NSMutableData *d = [NSMutableData dataWithLength:5 + len];
    uint8_t *p = d.mutableBytes;
    p[0] = type;
    writeBE32(p + 1, len);
    if (len) memcpy(p + 5, payload, len);
    return writeAll(fd, p, d.length);
}

// MARK: - Control of this iMac: encryption

static NSData *hmacParts(NSData *key, NSArray<NSData *> *parts) {
    NSMutableData *m = [NSMutableData data];
    for (NSData *p in parts) [m appendData:p];
    uint8_t out[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, key.bytes, key.length, m.bytes, m.length, out);
    return [NSData dataWithBytes:out length:sizeof(out)];
}

static NSData *label(const char *s) { return [NSData dataWithBytes:s length:strlen(s)]; }

static NSData *randomBytes(size_t n) {
    NSMutableData *d = [NSMutableData dataWithLength:n];
    arc4random_buf(d.mutableBytes, n);
    return d;
}

// Comparison whose duration does not depend on the content.
static BOOL sameBytes(const uint8_t *a, const uint8_t *b, size_t n) {
    volatile uint8_t diff = 0;
    for (size_t i = 0; i < n; i++) diff |= a[i] ^ b[i];
    return diff == 0;
}

// The pairing key is a file readable only by this user.
static NSString *pairingPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/RemoteMonitor/pairing.key"];
}

static NSData *loadPairingKey(void) {
    NSData *d = [NSData dataWithContentsOfFile:pairingPath()];
    return d.length == 32 ? d : nil;
}

static void savePairingKey(NSData *key) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *path = pairingPath();
    [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES
                   attributes:@{ NSFilePosixPermissions: @0700 } error:nil];
    [fm removeItemAtPath:path error:nil];
    if (![fm createFileAtPath:path contents:key attributes:@{ NSFilePosixPermissions: @0600 }]) NSLog(@"pairing key not saved");
}

// MARK: - Network path

// YES when this address is on the subnet of an active local interface that is not Wi-Fi (the cable).
static BOOL isReachedByCable(struct in_addr dest) {
    NSMutableSet *wifi = [NSMutableSet set];
    CFArrayRef all = SCNetworkInterfaceCopyAll();
    if (all) {
        for (CFIndex i = 0; i < CFArrayGetCount(all); i++) {
            SCNetworkInterfaceRef itf = (SCNetworkInterfaceRef)CFArrayGetValueAtIndex(all, i);
            CFStringRef type = SCNetworkInterfaceGetInterfaceType(itf);
            CFStringRef name = SCNetworkInterfaceGetBSDName(itf);
            if (type && name && CFEqual(type, CFSTR("IEEE80211"))) [wifi addObject:(__bridge NSString *)name];
        }
        CFRelease(all);
    }
    BOOL found = NO;
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return NO;
    for (struct ifaddrs *a = list; a && !found; a = a->ifa_next) {
        if (!a->ifa_addr || !a->ifa_netmask || a->ifa_addr->sa_family != AF_INET) continue;
        if (!(a->ifa_flags & IFF_RUNNING) || (a->ifa_flags & (IFF_LOOPBACK | IFF_POINTOPOINT))) continue;
        if ([wifi containsObject:@(a->ifa_name)]) continue;
        uint32_t local = ((struct sockaddr_in *)a->ifa_addr)->sin_addr.s_addr;
        uint32_t mask = ((struct sockaddr_in *)a->ifa_netmask)->sin_addr.s_addr;
        found = (local & mask) == (dest.s_addr & mask);
    }
    freeifaddrs(list);
    return found;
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
@property (nonatomic, strong) NSData *fallbackAddr;     // server address not on the cable (main thread only)
@property (nonatomic) BOOL busy;                      // a connection thread is running (main thread only)
@property (nonatomic, strong) id activity;            // keeps the iMac awake while connected
@property (nonatomic, strong) id standbyActivity;     // keeps the iMac itself awake (screen may sleep)
@property (atomic) BOOL direct10;                    // show 10-bit pictures without dithering
@property (atomic) BOOL connected;                   // a stream is currently being received
@property (nonatomic) BOOL noSleep;                   // never put the iMac to sleep when the server is away
@property (nonatomic) CFAbsoluteTime idleSince;       // last moment the link was up (main thread only)
@property (nonatomic, copy) void (^onControl)(BOOL);       // YES: show the desktop of the iMac (main thread)
@property (nonatomic, strong) NSWindow *codeWindow;        // pairing code (main thread only)
// State used by the receiving thread only.
@property (nonatomic, strong) NSData *pendingKey;          // key of the code on the screen, not yet confirmed
@property (nonatomic) CFAbsoluteTime pendingSince;
@property (nonatomic) BOOL usingPending;
@property (nonatomic, strong) NSData *encKey;
@property (nonatomic, strong) NSData *macKey;
@property (nonatomic) uint64_t inputSeq;
@property (nonatomic) BOOL controlling;
@property (nonatomic) CGPoint pointer;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *heldKeys;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *heldButtons;
@property (nonatomic) CGEventSourceRef inputSource;
@property (nonatomic) CMVideoFormatDescriptionRef format;
@property (nonatomic, strong) NSData *lastParams;   // parameter sets in use
@property (nonatomic) BOOL lastHEVC;
@property (nonatomic) BOOL tenBit;                 // H.265 Main10
@property (nonatomic) BOOL needKey;
@property (nonatomic) VTDecompressionSessionRef session;   // H.264 or H.265 decoder
@end

// Decoder output measurements, written by the decoder callback and read by the stats code.
typedef struct { double lastOut, maxGap, maxLatency; uint32_t frames; } DecStats;
static DecStats gDec;
static int gDecHW = 0;   // 0 unknown, 1 software decoder, 2 hardware decoder
static pthread_mutex_t gDecLock = PTHREAD_MUTEX_INITIALIZER;

// MARK: - 10-bit pictures

// macOS 10.13 does not show 10-bit pictures on this layer. Unless the server asks otherwise, they are reduced to 8 bits with ordered
// dithering: a fixed, very fine pattern that hides the steps between the shades.

// Samples hold 10 bits in the upper part of 16, so the lower byte is what 8 bits cannot express.
// step = 1 for the luma plane, 2 for the plane with interleaved Cb and Cr (both get the same threshold).
static void ditherPlane(const uint8_t *src, size_t srcRow, uint8_t *dst, size_t dstRow, size_t samples, size_t rows, int step) {
    static const uint8_t bayer[8][8] = {
        {  0, 32,  8, 40,  2, 34, 10, 42 }, { 48, 16, 56, 24, 50, 18, 58, 26 },
        { 12, 44,  4, 36, 14, 46,  6, 38 }, { 60, 28, 52, 20, 62, 30, 54, 22 },
        {  3, 35, 11, 43,  1, 33,  9, 41 }, { 51, 19, 59, 27, 49, 17, 57, 25 },
        { 15, 47,  7, 39, 13, 45,  5, 37 }, { 63, 31, 55, 23, 61, 29, 53, 21 } };
    for (size_t y = 0; y < rows; y++) {
        const uint16_t *s = (const uint16_t *)(src + y * srcRow);
        uint8_t *d = dst + y * dstRow;
        uint16_t t[16];
        for (int i = 0; i < 16; i++) t[i] = (uint16_t)(bayer[y & 7][(i / step) & 7] * 4 + 2);
        __m128i t0 = _mm_loadu_si128((const __m128i *)t), t1 = _mm_loadu_si128((const __m128i *)(t + 8));
        size_t x = 0;
        for (; x + 16 <= samples; x += 16) {
            __m128i a = _mm_srli_epi16(_mm_adds_epu16(_mm_loadu_si128((const __m128i *)(s + x)), t0), 8);
            __m128i b = _mm_srli_epi16(_mm_adds_epu16(_mm_loadu_si128((const __m128i *)(s + x + 8)), t1), 8);
            _mm_storeu_si128((__m128i *)(d + x), _mm_packus_epi16(a, b));
        }
        for (; x < samples; x++) {
            uint32_t v = (uint32_t)s[x] + t[x & 15];
            d[x] = (uint8_t)((v > 65535 ? 65535 : v) >> 8);
        }
    }
}

// Returns a new 8-bit picture, or NULL. Called by the decoder callback only.
static CVPixelBufferRef copyDithered(CVPixelBufferRef src) {
    static CVPixelBufferPoolRef pool = NULL;
    static size_t poolW = 0, poolH = 0;
    size_t w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src);
    if (!pool || w != poolW || h != poolH) {
        if (pool) CVPixelBufferPoolRelease(pool);
        pool = NULL;
        NSDictionary *attrs = @{ (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
                                 (__bridge NSString *)kCVPixelBufferWidthKey: @(w),
                                 (__bridge NSString *)kCVPixelBufferHeightKey: @(h),
                                 (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{} };
        if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs, &pool) != kCVReturnSuccess) return NULL;
        poolW = w;
        poolH = h;
    }
    CVPixelBufferRef dst = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dst) != kCVReturnSuccess || !dst) return NULL;
    CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(dst, 0);
    for (size_t p = 0; p < 2; p++) {
        ditherPlane(CVPixelBufferGetBaseAddressOfPlane(src, p), CVPixelBufferGetBytesPerRowOfPlane(src, p),
                    CVPixelBufferGetBaseAddressOfPlane(dst, p), CVPixelBufferGetBytesPerRowOfPlane(dst, p),
                    CVPixelBufferGetWidthOfPlane(src, p) * (p + 1), CVPixelBufferGetHeightOfPlane(src, p), (int)p + 1);
    }
    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVBufferPropagateAttachments(src, dst);   // colors of the picture
    return dst;
}

// Shows one decoded picture and releases it.
static void showPicture(Link *link, CVPixelBufferRef image, CMTime pts) {
    CMVideoFormatDescriptionRef fd = NULL;
    CMSampleBufferRef sb = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, image, &fd) == noErr && fd) {
        CMSampleTimingInfo timing;
        timing.duration = kCMTimeInvalid;
        timing.presentationTimeStamp = pts;
        timing.decodeTimeStamp = kCMTimeInvalid;
        if (CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, image, true, NULL, NULL, fd, &timing, &sb) != noErr) sb = NULL;
        CFRelease(fd);
    }
    CVPixelBufferRelease(image);
    if (!sb) return;
    // Literal key string (same value as the CoreMedia constant).
    CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, true);
    if (att && CFArrayGetCount(att) > 0) {
        CFMutableDictionaryRef d = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(att, 0);
        CFDictionarySetValue(d, CFSTR("DisplayImmediately"), kCFBooleanTrue);
    }
    AVSampleBufferDisplayLayer *layer = link.view.videoLayer;
    if (layer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        [layer flush];
        link.needKey = YES;
    } else {
        [layer enqueueSampleBuffer:sb];
    }
    CFRelease(sb);
}

// Called by VideoToolbox for every decoded picture: shows it at once.
static void decodeOutput(void *refCon, void *sourceFrameRefCon, OSStatus status, VTDecodeInfoFlags infoFlags,
                         CVImageBufferRef image, CMTime pts, CMTime duration) {
    if (status != noErr || !image) return;
    Link *link = (__bridge Link *)refCon;
    BOOL dither = !link.direct10 && CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    CVPixelBufferRef picture = dither
        ? copyDithered(image) : CVPixelBufferRetain(image);
    if (!picture) return;
    double now = CFAbsoluteTimeGetCurrent() * 1000.0;
    double submitted = 0;
    uintptr_t raw = (uintptr_t)sourceFrameRefCon;
    memcpy(&submitted, &raw, sizeof(submitted));
    pthread_mutex_lock(&gDecLock);
    if (gDec.lastOut > 0 && now - gDec.lastOut > gDec.maxGap) gDec.maxGap = now - gDec.lastOut;
    gDec.lastOut = now;
    if (submitted > 0 && now - submitted > gDec.maxLatency) gDec.maxLatency = now - submitted;
    gDec.frames++;
    pthread_mutex_unlock(&gDecLock);

    showPicture(link, picture, pts);
}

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
        if (sin.sin_family != AF_INET) continue;
        if (isReachedByCable(sin.sin_addr)) {
            [self connectTo:sin];
            return;
        }
        if (self.fallbackAddr) continue;
        // Not on the cable (Wi-Fi): use it only if no cable address shows up within 2 seconds.
        self.fallbackAddr = [NSData dataWithBytes:&sin length:sizeof(sin)];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSData *addr = self.fallbackAddr;
            self.fallbackAddr = nil;
            if (self.busy || !addr) return;
            struct sockaddr_in other;
            memcpy(&other, addr.bytes, sizeof(other));
            [self connectTo:other];
        });
    }
}

// MARK: connection

- (void)connectTo:(struct sockaddr_in)sin {
    if (self.busy) return;
    self.busy = YES;
    self.fallbackAddr = nil;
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
        // Writing to a closed connection returns an error instead of killing the app.
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        int rcvbuf = 4 << 20;
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));
        NSLog(@"connected to server");

        // Detect a dead server quickly even if the TCP connection is not closed cleanly.
        int keep = 1, idle = 5, intvl = 2, cnt = 3;
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &keep, sizeof(keep));
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, sizeof(idle));
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, sizeof(intvl));
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof(cnt));

        // Reset the decoding state for the new connection.
        [self destroySession];
        if (self.format) { CFRelease(self.format); self.format = NULL; }
        self.lastParams = nil;
        self.needKey = YES;
        self.pendingKey = nil;
        self.encKey = nil;
        self.macKey = nil;
        [self.view.videoLayer flushAndRemoveImage];

        uint8_t hello[17];
        hello[0] = MsgHello;
        writeBE32(hello + 1, 12);
        writeBE32(hello + 5, w);
        writeBE32(hello + 9, h);
        writeBE32(hello + 13, CapHEVC | CapControl | CapHEVC10);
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

                // A refused connection closes without any message and leaves the screen off.
                if (!self.connected) [self streamStarted];

                if (hdr[0] == MsgParams) {
                    [self handleParams:payload hevc:NO];
                } else if (hdr[0] == MsgParamsHEVC) {
                    [self handleParams:payload hevc:YES];
                } else if (hdr[0] == MsgPairRequest) {
                    [self showPairingCode:fd];
                } else if (hdr[0] == MsgPairEnd) {
                    self.pendingKey = nil;
                    [self hidePairingCode];
                } else if (hdr[0] == MsgControlOpen) {
                    [self openControl:payload socket:fd];
                } else if (hdr[0] == MsgControlInput) {
                    // A message that was not made with the pairing key closes the connection.
                    if (![self handleInput:payload]) { NSLog(@"invalid control message"); alive = NO; break; }
                } else if (hdr[0] == MsgConfig) {
                    // Seconds without a server after which the screen turns off (set from the Mac mini menu).
                    if (payload.length >= 4) {
                        uint32_t v = readBE32(payload.bytes);
                        [[NSUserDefaults standardUserDefaults] setInteger:v forKey:@"sleepAfter"];
                    }
                    // Options: bit 0 = show 10-bit pictures as they are.
                    BOOL direct = payload.length >= 8 && (readBE32((const uint8_t *)payload.bytes + 4) & 1);
                    if (direct != self.direct10) {
                        self.direct10 = direct;
                        if (self.tenBit) { self.needKey = YES; [self rebuildSession]; }
                    }
                } else if (hdr[0] == MsgFrame) {
                    double t0 = CFAbsoluteTimeGetCurrent() * 1000.0;
                    if (lastArrival > 0 && t0 - lastArrival > maxGap) maxGap = t0 - lastArrival;
                    lastArrival = t0;
                    BOOL ok = [self handleFrame:payload];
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
                        DecStats ds;
                        pthread_mutex_lock(&gDecLock);
                        ds = gDec;
                        gDec.frames = 0; gDec.maxGap = 0; gDec.maxLatency = 0;
                        pthread_mutex_unlock(&gDecLock);
                        uint8_t msg[5 + 48];
                        msg[0] = MsgStats;
                        writeBE32(msg + 1, 48);
                        writeBE32(msg + 5, frames);
                        writeBE32(msg + 9, (uint32_t)maxGap);
                        writeBE32(msg + 13, (uint32_t)(procPct * 10));
                        writeBE32(msg + 17, frames ? (uint32_t)(handleMs / frames * 100) : 0);
                        writeBE32(msg + 21, (uint32_t)(sysPct * 10));
                        writeBE32(msg + 25, failed);
                        writeBE32(msg + 29, (uint32_t)(load[0] * 100));
                        writeBE32(msg + 33, (uint32_t)(maxHandle * 10));
                        writeBE32(msg + 37, ds.frames);
                        writeBE32(msg + 41, (uint32_t)ds.maxGap);
                        writeBE32(msg + 45, (uint32_t)(ds.maxLatency * 10));
                        writeBE32(msg + 49, (uint32_t)gDecHW);
                        if (!writeAll(fd, msg, sizeof(msg))) { alive = NO; break; }
                        windowStart = t1;
                        maxGap = 0; handleMs = 0; maxHandle = 0; frames = 0; failed = 0;
                        cpu0 = cpu1; sysBusy0 = sb; sysTotal0 = st;
                    }
                }
            }
        }
        close(fd);
        [self stopControl];
        self.pendingKey = nil;
        [self hidePairingCode];
        [self destroySession];
        NSLog(@"disconnected");
        [self finish];
    }
}

// The server accepted this client: turn the screen on and keep it on.
- (void)streamStarted {
    self.connected = YES;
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
}

- (void)finish {
    self.connected = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        // No signal: show a black screen instead of the last frame.
        [self.view.videoLayer flushAndRemoveImage];
        self.view.videoLayer.hidden = YES;
        if (self.activity) {
            [[NSProcessInfo processInfo] endActivity:self.activity];
            self.activity = nil;
        }
        self.busy = NO;
    });
}

// MARK: pairing (receiving thread)

// Shows a random code; the user types it on the server, which proves that it is really this user.
- (void)showPairingCode:(int)fd {
    static const char alphabet[] = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";   // 32 characters, no I O 0 1
    NSData *rnd = randomBytes(12);
    char code[13] = { 0 };
    for (int i = 0; i < 12; i++) code[i] = alphabet[((const uint8_t *)rnd.bytes)[i] & 31];
    NSData *salt = randomBytes(16);
    NSMutableData *key = [NSMutableData dataWithLength:32];
    if (CCKeyDerivationPBKDF(kCCPBKDF2, code, 12, salt.bytes, salt.length, kCCPRFHmacAlgSHA256, 100000,
                             key.mutableBytes, key.length) != kCCSuccess) return;
    self.pendingKey = key;
    self.pendingSince = CFAbsoluteTimeGetCurrent();
    NSString *text = [NSString stringWithFormat:@"%.4s-%.4s-%.4s", code, code + 4, code + 8];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.codeWindow orderOut:nil];
        NSRect scr = [NSScreen mainScreen].frame;
        NSRect r = NSMakeRect(NSMidX(scr) - 260, NSMaxY(scr) - 170, 520, 110);
        NSWindow *win = [[NSWindow alloc] initWithContentRect:r styleMask:NSWindowStyleMaskBorderless
                                                      backing:NSBackingStoreBuffered defer:NO];
        win.releasedWhenClosed = NO;
        win.level = CGShieldingWindowLevel() + 1;
        win.backgroundColor = [NSColor colorWithCalibratedWhite:0.1 alpha:1];
        win.ignoresMouseEvents = YES;
        NSTextField *title = [NSTextField labelWithString:@"Pairing code: type it on the other Mac"];
        title.textColor = [NSColor lightGrayColor];
        title.alignment = NSTextAlignmentCenter;
        title.frame = NSMakeRect(0, 76, 520, 20);
        NSTextField *big = [NSTextField labelWithString:text];
        big.font = [NSFont userFixedPitchFontOfSize:40];
        big.textColor = [NSColor whiteColor];
        big.alignment = NSTextAlignmentCenter;
        big.frame = NSMakeRect(0, 16, 520, 54);
        [win.contentView addSubview:title];
        [win.contentView addSubview:big];
        [win orderFrontRegardless];
        self.codeWindow = win;
        // The code expires after 5 minutes.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [win orderOut:nil];
        });
    });
    sendMessage(fd, MsgPairSalt, salt.bytes, (uint32_t)salt.length);
}

- (void)hidePairingCode {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.codeWindow orderOut:nil];
        self.codeWindow = nil;
    });
}

// MARK: control with the mouse and keyboard of the server (receiving thread)

- (void)openControl:(NSData *)serverNonce socket:(int)fd {
    [self stopControl];
    self.encKey = nil;
    self.macKey = nil;
    if (self.pendingKey && CFAbsoluteTimeGetCurrent() - self.pendingSince > 300) self.pendingKey = nil;
    NSData *key = self.pendingKey ?: loadPairingKey();
    if (serverNonce.length != 16 || !key) {
        sendMessage(fd, MsgControlRefused, NULL, 0);
        return;
    }
    self.usingPending = self.pendingKey != nil;
    NSData *nonce = randomBytes(16);
    NSMutableData *answer = [nonce mutableCopy];
    [answer appendData:hmacParts(key, @[label("client"), serverNonce, nonce])];
    self.encKey = hmacParts(key, @[label("enc"), serverNonce, nonce]);
    self.macKey = hmacParts(key, @[label("mac"), serverNonce, nonce]);
    self.inputSeq = 0;
    sendMessage(fd, MsgControlAccept, answer.bytes, (uint32_t)answer.length);
}

// Checks, decrypts and applies one event. Returns NO when the message is not authentic.
- (BOOL)handleInput:(NSData *)p {
    if (p.length != 48 + 32 || !self.encKey || !self.macKey) return NO;
    const uint8_t *b = p.bytes;
    uint64_t seq = self.inputSeq;
    uint8_t number[8];
    writeBE32(number, (uint32_t)(seq >> 32));
    writeBE32(number + 4, (uint32_t)seq);
    NSData *mac = hmacParts(self.macKey, @[[NSData dataWithBytes:number length:8], [NSData dataWithBytes:b length:48]]);
    if (!sameBytes(mac.bytes, b + 48, 32)) return NO;
    self.inputSeq = seq + 1;

    uint8_t iv[16] = { 0 }, ev[48];
    memcpy(iv, number, 8);
    CCCryptorRef cr = NULL;
    if (CCCryptorCreateWithMode(kCCDecrypt, kCCModeCTR, kCCAlgorithmAES, ccNoPadding, iv, self.encKey.bytes, self.encKey.length,
                                NULL, 0, 0, kCCModeOptionCTR_BE, &cr) != kCCSuccess) return NO;
    size_t moved = 0;
    CCCryptorStatus st = CCCryptorUpdate(cr, b, 48, ev, sizeof(ev), &moved);
    CCCryptorRelease(cr);
    if (st != kCCSuccess || moved != 48) return NO;

    // The server proved that it knows the code: keep the key.
    if (self.usingPending) {
        savePairingKey(self.pendingKey);
        self.pendingKey = nil;
        self.usingPending = NO;
        [self hidePairingCode];
    }
    if (ev[0] == 8) [self startControl];
    else if (ev[0] == 9) [self stopControl];
    else if (self.controlling) [self postEvent:ev];
    return YES;
}

- (void)startControl {
    if (self.controlling) return;
    self.controlling = YES;
    self.heldKeys = [NSMutableSet set];
    self.heldButtons = [NSMutableSet set];
    if (!self.inputSource) self.inputSource = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventRef now = CGEventCreate(NULL);
    self.pointer = CGEventGetLocation(now);
    CFRelease(now);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.onControl) self.onControl(YES);
        // macOS shows its own request when the permission is missing.
        NSDictionary *opt = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES };
        if (!AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opt)) NSLog(@"Accessibility permission missing");
    });
}

- (void)stopControl {
    if (!self.controlling) return;
    // Nothing must stay pressed.
    for (NSNumber *k in self.heldKeys.allObjects) [self postKey:k.unsignedShortValue down:NO flags:0 repeat:NO];
    for (NSNumber *n in self.heldButtons.allObjects) [self postButton:n.unsignedCharValue down:NO click:1 flags:0];
    self.controlling = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ if (self.onControl) self.onControl(NO); });
}

- (void)postKey:(uint16_t)key down:(BOOL)down flags:(CGEventFlags)flags repeat:(BOOL)repeat {
    CGEventRef e = CGEventCreateKeyboardEvent(self.inputSource, key, down);
    if (!e) return;
    BOOL modifier = (key >= 54 && key <= 63);
    if (modifier) CGEventSetType(e, kCGEventFlagsChanged);
    CGEventSetFlags(e, flags);
    if (repeat) CGEventSetIntegerValueField(e, kCGKeyboardEventAutorepeat, 1);
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
    if (down && key != 57) [self.heldKeys addObject:@(key)];
    else [self.heldKeys removeObject:@(key)];
}

- (void)postButton:(uint8_t)button down:(BOOL)down click:(uint8_t)click flags:(CGEventFlags)flags {
    CGEventType type = button == 0 ? (down ? kCGEventLeftMouseDown : kCGEventLeftMouseUp)
                     : button == 1 ? (down ? kCGEventRightMouseDown : kCGEventRightMouseUp)
                     : (down ? kCGEventOtherMouseDown : kCGEventOtherMouseUp);
    CGEventRef e = CGEventCreateMouseEvent(self.inputSource, type, self.pointer, (CGMouseButton)button);
    if (!e) return;
    CGEventSetIntegerValueField(e, kCGMouseEventClickState, click);
    CGEventSetFlags(e, flags);
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
    if (down) [self.heldButtons addObject:@(button)];
    else [self.heldButtons removeObject:@(button)];
}

- (void)movePointerX:(double)dx y:(double)dy flags:(CGEventFlags)flags {
    CGPoint old = self.pointer, p = CGPointMake(old.x + dx, old.y + dy);
    CGDirectDisplayID d = 0;
    uint32_t n = 0;
    if (CGGetDisplaysWithPoint(p, 1, &d, &n) != kCGErrorSuccess || n == 0) {
        // Outside every screen: stop at the edge of the current one.
        if (CGGetDisplaysWithPoint(old, 1, &d, &n) != kCGErrorSuccess || n == 0) d = CGMainDisplayID();
        CGRect r = CGDisplayBounds(d);
        p.x = MIN(MAX(p.x, CGRectGetMinX(r)), CGRectGetMaxX(r) - 1);
        p.y = MIN(MAX(p.y, CGRectGetMinY(r)), CGRectGetMaxY(r) - 1);
    }
    self.pointer = p;
    CGEventType type = kCGEventMouseMoved;
    CGMouseButton button = kCGMouseButtonLeft;
    if ([self.heldButtons containsObject:@0]) type = kCGEventLeftMouseDragged;
    else if ([self.heldButtons containsObject:@1]) { type = kCGEventRightMouseDragged; button = kCGMouseButtonRight; }
    else if (self.heldButtons.count) { type = kCGEventOtherMouseDragged; button = (CGMouseButton)self.heldButtons.anyObject.intValue; }
    CGEventRef e = CGEventCreateMouseEvent(self.inputSource, type, p, button);
    if (!e) return;
    CGEventSetIntegerValueField(e, kCGMouseEventDeltaX, (int64_t)dx);
    CGEventSetIntegerValueField(e, kCGMouseEventDeltaY, (int64_t)dy);
    CGEventSetFlags(e, flags);
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}

// Layout: kind, button, clicks, bit, key(2), phase, momentum, flags(4), a, b, c, d (4 each, x100), padding.
- (void)postEvent:(const uint8_t *)ev {
    CGEventFlags flags = readBE32(ev + 8);
    double a = (int32_t)readBE32(ev + 12) / 100.0, b = (int32_t)readBE32(ev + 16) / 100.0;
    double c = (int32_t)readBE32(ev + 20) / 100.0, d = (int32_t)readBE32(ev + 24) / 100.0;
    uint16_t key = (uint16_t)((ev[4] << 8) | ev[5]);
    switch (ev[0]) {
        case 1: [self movePointerX:a y:b flags:flags]; break;
        case 2: [self postButton:ev[1] down:YES click:ev[2] flags:flags]; break;
        case 3: [self postButton:ev[1] down:NO click:ev[2] flags:flags]; break;
        case 4: {
            BOOL trackpad = ev[3] != 0;
            CGEventRef e = CGEventCreateScrollWheelEvent(self.inputSource, trackpad ? kCGScrollEventUnitPixel : kCGScrollEventUnitLine,
                                                         2, (int32_t)(trackpad ? a : c), (int32_t)(trackpad ? b : d));
            if (!e) break;
            if (trackpad) {
                CGEventSetIntegerValueField(e, kCGScrollWheelEventScrollPhase, ev[6]);
                CGEventSetIntegerValueField(e, kCGScrollWheelEventMomentumPhase, ev[7]);
            }
            CGEventSetFlags(e, flags);
            CGEventPost(kCGHIDEventTap, e);
            CFRelease(e);
            break;
        }
        case 5: [self postKey:key down:YES flags:flags repeat:ev[3] != 0]; break;
        case 6: [self postKey:key down:NO flags:flags repeat:NO]; break;
        case 7: [self postKey:key down:ev[3] != 0 flags:flags repeat:NO]; break;
        default: break;
    }
}

// MARK: decoding

- (void)destroySession {
    VTDecompressionSessionRef s = self.session;
    self.session = NULL;
    if (s) {
        VTDecompressionSessionWaitForAsynchronousFrames(s);
        VTDecompressionSessionInvalidate(s);
        CFRelease(s);
    }
}

- (void)rebuildSession {
    [self destroySession];
    if (!self.format) return;
    NSMutableDictionary *attrs = [@{ @"IOSurfaceProperties": @{} } mutableCopy];
    if (self.tenBit && !self.direct10) {
        attrs[(__bridge NSString *)kCVPixelBufferPixelFormatTypeKey] = @(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    }
    VTDecompressionOutputCallbackRecord cb;
    cb.decompressionOutputCallback = decodeOutput;
    cb.decompressionOutputRefCon = (__bridge void *)self;
    VTDecompressionSessionRef s = NULL;
    OSStatus st = VTDecompressionSessionCreate(kCFAllocatorDefault, self.format, NULL,
                                               (__bridge CFDictionaryRef)attrs, &cb, &s);
    if (st != noErr || !s) {
        NSLog(@"decoder creation failed: %d", (int)st);
        return;
    }
    VTSessionSetProperty(s, CFSTR("RealTime"), kCFBooleanTrue);
    CFTypeRef hw = NULL;
    OSStatus pst = VTSessionCopyProperty(s, CFSTR("UsingHardwareAcceleratedVideoDecoder"), kCFAllocatorDefault, &hw);
    int flag = 0;
    if (pst == noErr && hw && CFGetTypeID(hw) == CFBooleanGetTypeID()) flag = CFBooleanGetValue(hw) ? 2 : 1;
    if (hw) CFRelease(hw);
    gDecHW = flag;
    self.session = s;
}

// H.264: SPS and PPS. H.265: VPS, SPS and PPS. Each one is preceded by its length.
- (void)handleParams:(NSData *)p hevc:(BOOL)hevc {
    // The same parameter sets arrive with every keyframe; only rebuild when they change.
    if (self.format && self.lastHEVC == hevc && [p isEqualToData:self.lastParams]) return;

    size_t count = hevc ? 3 : 2, pos = 0;
    const uint8_t *b = p.bytes;
    const uint8_t *ptrs[3];
    size_t sizes[3];
    for (size_t i = 0; i < count; i++) {
        if (p.length - pos < 4) return;
        size_t len = readBE32(b + pos);
        pos += 4;
        if (len == 0 || p.length - pos < len) return;
        ptrs[i] = b + pos;
        sizes[i] = len;
        pos += len;
    }
    CMVideoFormatDescriptionRef fd = NULL;
    OSStatus st = hevc
        ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault, count, ptrs, sizes, 4, NULL, &fd)
        : CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault, count, ptrs, sizes, 4, &fd);
    if (st == noErr && fd) {
        if (self.format) CFRelease(self.format);
        self.format = fd;
        self.lastParams = p;
        self.lastHEVC = hevc;
        // Profile number in the SPS: after the 2-byte header and 1 byte of other fields.
        self.tenBit = hevc && sizes[1] > 3 && (ptrs[1][3] & 0x1f) == 2;
        [self rebuildSession];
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

    // Decode asynchronously; decodeOutput shows each picture as soon as it is ready.
    AVSampleBufferDisplayLayer *layer = self.view.videoLayer;
    if (layer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        [layer flush];
        self.needKey = YES;
        CFRelease(sample);
        return NO;
    }
    VTDecompressionSessionRef session = self.session;
    if (!session) { CFRelease(sample); return NO; }
    double submitted = CFAbsoluteTimeGetCurrent() * 1000.0;
    uintptr_t tag = 0;
    memcpy(&tag, &submitted, sizeof(tag));
    VTDecodeInfoFlags info = 0;
    OSStatus dst = VTDecompressionSessionDecodeFrame(session, sample, kVTDecodeFrame_EnableAsynchronousDecompression,
                                                     (void *)tag, &info);
    CFRelease(sample);
    if (dst != noErr) {
        NSLog(@"decode failed: %d", (int)dst);
        if (dst == kVTInvalidSessionErr) [self rebuildSession];
        return NO;
    }
    return YES;
}

@end

// MARK: - App

@interface AppDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) Link *link;
@property (nonatomic, copy) NSString *host;
@property (nonatomic) BOOL showsDesktop;     // the iMac is being controlled and shows its own desktop
@property (nonatomic) int hideCount;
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
        if (weakSelf.showsDesktop) return;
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
    self.link.onControl = ^(BOOL on) { [weakSelf showDesktop:on]; };
    [self.link start];
}

// Hide and show calls are counted by the system and must be balanced, so the count is kept small.
- (void)hidePointer {
    if (self.showsDesktop) return;
    if (self.hideCount >= 60) [self unhidePointer:50];
    [NSCursor hide];
    CGDisplayHideCursor(kCGDirectMainDisplay);
    self.hideCount++;
}

- (void)unhidePointer:(int)times {
    for (int i = 0; i < times; i++) {
        [NSCursor unhide];
        CGDisplayShowCursor(kCGDirectMainDisplay);
    }
    self.hideCount -= times;
}

// YES: the desktop of the iMac takes the place of the stream. NO: back to the stream.
- (void)showDesktop:(BOOL)on {
    if (on == self.showsDesktop) return;
    self.showsDesktop = on;
    if (on) {
        [self unhidePointer:self.hideCount];
        [NSApp setPresentationOptions:NSApplicationPresentationDefault];
        [self.window orderOut:nil];
        [NSApp hide:nil];
    } else {
        [NSApp unhide:nil];
        [NSApp setPresentationOptions:(NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar)];
        [self.window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        [self.window invalidateCursorRectsForView:self.window.contentView];
        [self hidePointer];
    }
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
