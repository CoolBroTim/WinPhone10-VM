/* SPDX-License-Identifier: GPL-2.0-or-later */
#import "winios_bridge.h"

#include "hvsparse.h"
#include "share.h"
#include "winios_jit.h"
#include "winvm.h"

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <sys/stat.h>

static WinIOSBridge *s_shared_bridge = nil;

@interface WinIOSBridge () {
    BOOL _vmRunning;
    BOOL _unpacking;
    double _unpackProgress;
    NSString *_vmStatus;
    dispatch_queue_t _diagQueue;
    dispatch_source_t _diagTimer;
    CFAbsoluteTime _bootStartTime;
    uint64_t _configuredRamMB;
    int _configuredCPUs;
    uint64_t _preferredRamMB;
    int _preferredCPUs;
    int _displayRotationQuarters;
    BOOL _aspectFillMode;
    CAMetalLayer *__weak _pendingLayer;
    uint64_t _diagTickCount;
    uint64_t _lastMachTicks;
    uint64_t _lastWfiTicks;
    double _lastWfiIdlePct;

    os_unfair_lock _metricsLock;
    CGSize _screenSizePts;
    CGFloat _screenScale;
}
- (void)handleVMExitWithReason:(NSString *)reason;
- (void)updateUnpackProgress:(double)frac;
- (void)startDiagTimer;
- (void)stopDiagTimer;
@end

static void vm_exit_trampoline(int reason) {
    NSString *r = [NSString stringWithUTF8String:hv_winvm_reason_name(reason)];
    dispatch_async(dispatch_get_main_queue(), ^{
        [s_shared_bridge handleVMExitWithReason:r];
    });
}

typedef struct UnpackCtx {
    __unsafe_unretained WinIOSBridge *bridge;
    CFAbsoluteTime lastUpdate;
} UnpackCtx;

static void unpack_progress_cb(uint64_t done, uint64_t total, void *opaque) {
    UnpackCtx *ctx = (UnpackCtx *)opaque;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (done < total && now - ctx->lastUpdate < 0.2) return;
    ctx->lastUpdate = now;
    double frac = total ? (double)done / (double)total : 0.0;
    WinIOSBridge *b = ctx->bridge;
    dispatch_async(dispatch_get_main_queue(), ^{
        [b updateUnpackProgress:frac];
    });
}

@implementation WinIOSBridge

+ (WinIOSBridge *)shared {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_shared_bridge = [[WinIOSBridge alloc] init];
    });
    return s_shared_bridge;
}

- (instancetype)init {
    if ((self = [super init])) {
        _vmStatus = @"Ready";
        _metricsLock = OS_UNFAIR_LOCK_INIT;
        _screenSizePts = CGSizeZero;
        _screenScale = 3.0;

        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        BOOL safariDefault = ([ud objectForKey:@"winphone.safariOAuth"] == nil) ? YES : [ud boolForKey:@"winphone.safariOAuth"];
        hv_share_set_url_handler_enabled(safariDefault ? 1 : 0);

        uint64_t savedRam = (uint64_t)[ud integerForKey:@"winphone.ramMB"];
        _preferredRamMB = (savedRam >= 1536 && savedRam <= 4608) ? savedRam : winios_jit_recommended_ram_mb();
        winios_jit_set_preferred_ram_mb(_preferredRamMB);

        NSInteger savedCpus = [ud integerForKey:@"winphone.cpus"];
        _preferredCPUs = (savedCpus == 2 || savedCpus == 4) ? (int)savedCpus : 4;

        _displayRotationQuarters = ((int)[ud integerForKey:@"winphone.rotation"] % 4 + 4) % 4;
        _aspectFillMode = [ud boolForKey:@"winphone.aspectFill"];
        hv_winvm_set_display_rotation(_displayRotationQuarters);
        hv_winvm_set_display_fill_mode(_aspectFillMode ? 1 : 0);

        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _diagQueue = dispatch_queue_create("com.winphone.vm10.diag", attr);
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(onAppBackgroundOrTerminate:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [nc addObserver:self selector:@selector(onAppBackgroundOrTerminate:) name:UIApplicationWillTerminateNotification object:nil];
        [nc addObserver:self selector:@selector(onAudioInterruption:) name:AVAudioSessionInterruptionNotification object:nil];
    }
    return self;
}

- (void)configureAudioSessionAndMicPermission {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    AVAudioSessionCategoryOptions opts = AVAudioSessionCategoryOptionDefaultToSpeaker |
                                         AVAudioSessionCategoryOptionAllowBluetooth |
                                         AVAudioSessionCategoryOptionAllowBluetoothA2DP |
                                         AVAudioSessionCategoryOptionMixWithOthers;
    NSError *err = nil;
    if (![session setCategory:AVAudioSessionCategoryPlayAndRecord mode:AVAudioSessionModeDefault options:opts error:&err]) {
        [session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
    }
    [session setPreferredSampleRate:48000.0 error:nil];
    [session setPreferredIOBufferDuration:0.010 error:nil];
    [session setActive:YES error:nil];

    if (@available(iOS 17.0, *)) {
        [AVAudioApplication requestRecordPermissionWithCompletionHandler:^(BOOL granted) {
            if (granted) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    AVAudioSession *s = [AVAudioSession sharedInstance];
                    [s setCategory:AVAudioSessionCategoryPlayAndRecord mode:AVAudioSessionModeDefault options:opts error:nil];
                    [s setActive:YES error:nil];
                });
            }
        }];
    }
}

- (void)onAudioInterruption:(NSNotification *)note {
    NSNumber *typeNum = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (typeNum && typeNum.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded) {
        [[AVAudioSession sharedInstance] setActive:YES error:nil];
    }
}

- (void)onAppBackgroundOrTerminate:(NSNotification *)note {
    (void)note;
    if (_vmRunning) {
        dispatch_async(_diagQueue, ^{
            hv_winvm_flush_disks();
        });
    }
}

- (void)notifyChanged {
    if ([NSThread isMainThread]) {
        if (self.onStateChanged) self.onStateChanged();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.onStateChanged) self.onStateChanged();
        });
    }
}

- (void)updateScreenSize:(CGSize)size scale:(CGFloat)scale {
    os_unfair_lock_lock(&_metricsLock);
    _screenSizePts = size;
    if (scale > 0.0) _screenScale = scale;
    os_unfair_lock_unlock(&_metricsLock);
}

- (void)installTrapGuard {
    winios_jit_install_trap_handler();
    [[UIApplication sharedApplication] setIdleTimerDisabled:YES];
    [self configureAudioSessionAndMicPermission];
    UIScreen *mainScreen = [UIScreen mainScreen];
    [self updateScreenSize:mainScreen.bounds.size scale:mainScreen.scale];
    [self notifyChanged];
}

- (BOOL)tryAcquireJIT:(BOOL)detachAfter {
    winios_jit_set_preferred_ram_mb(_preferredRamMB);
    BOOL ok = winios_jit_acquire(WINIOS_JIT_DEFAULT_BYTES, detachAfter);
    dispatch_async(_diagQueue, ^{
        [self writeDiagnosticsSnapshot];
    });
    [self notifyChanged];
    return ok;
}

- (BOOL)isJITLive { return winios_jit_is_live(); }
- (BOOL)isDebuggerAttached { return winios_jit_is_debugger_attached(); }
- (BOOL)isRunningInLiveContainer { return winios_is_livecontainer(); }
- (BOOL)isVMRunning { return _vmRunning; }
- (BOOL)isUnpacking { return _unpacking; }
- (double)unpackProgress { return _unpackProgress; }
- (NSString *)jitStatusText { return [NSString stringWithUTF8String:winios_jit_status_text()]; }
- (NSString *)vmStatusText { return _vmStatus; }
- (uint64_t)physicalMemoryMB { return winios_physical_memory_mb(); }
- (uint64_t)recommendedRamMB { return winios_jit_recommended_ram_mb(); }

- (uint64_t)preferredRamMB { return _preferredRamMB; }
- (void)setPreferredRamMB:(uint64_t)preferredRamMB {
    if (preferredRamMB < 1536) preferredRamMB = 1536;
    if (preferredRamMB > 4608) preferredRamMB = 4608;
    _preferredRamMB = preferredRamMB;
    winios_jit_set_preferred_ram_mb(preferredRamMB);
    [[NSUserDefaults standardUserDefaults] setInteger:(NSInteger)preferredRamMB forKey:@"winphone.ramMB"];
    [self notifyChanged];
}

- (int)preferredCPUs { return _preferredCPUs; }
- (void)setPreferredCPUs:(int)preferredCPUs {
    _preferredCPUs = (preferredCPUs <= 2) ? 2 : 4;
    [[NSUserDefaults standardUserDefaults] setInteger:_preferredCPUs forKey:@"winphone.cpus"];
    [self notifyChanged];
}

- (int)displayRotationQuarters { return _displayRotationQuarters; }
- (void)setDisplayRotationQuarters:(int)displayRotationQuarters {
    _displayRotationQuarters = ((displayRotationQuarters % 4) + 4) % 4;
    [[NSUserDefaults standardUserDefaults] setInteger:_displayRotationQuarters forKey:@"winphone.rotation"];
    hv_winvm_set_display_rotation(_displayRotationQuarters);
    [self notifyChanged];
}

- (BOOL)aspectFillMode { return _aspectFillMode; }
- (void)setAspectFillMode:(BOOL)aspectFillMode {
    _aspectFillMode = aspectFillMode;
    [[NSUserDefaults standardUserDefaults] setBool:aspectFillMode forKey:@"winphone.aspectFill"];
    hv_winvm_set_display_fill_mode(aspectFillMode ? 1 : 0);
    [self notifyChanged];
}

- (uint32_t)framebufferWidth {
    uint32_t w = 0, h = 0;
    if (_vmRunning && hv_winvm_display_size(&w, &h) == 0) return w;
    return 0;
}

- (uint32_t)framebufferHeight {
    uint32_t w = 0, h = 0;
    if (_vmRunning && hv_winvm_display_size(&w, &h) == 0) return h;
    return 0;
}

- (uint64_t)presentedFrames { return _vmRunning ? hv_winvm_display_frames() : 0; }
- (uint64_t)availableMemoryMB { return (uint64_t)(winios_available_memory_bytes() >> 20); }

- (BOOL)usbKeyboardReady {
    if (!_vmRunning) return NO;
    int kr = 0;
    hv_winvm_usb_stats(&kr, NULL, NULL);
    return kr != 0;
}

- (BOOL)usbTabletReady {
    if (!_vmRunning) return NO;
    int tr = 0;
    hv_winvm_usb_stats(NULL, &tr, NULL);
    return tr != 0;
}

- (BOOL)usbTouchReady {
    if (!_vmRunning) return NO;
    return hv_winvm_touch_ready() != 0;
}

- (uint64_t)usbEventsDelivered {
    if (!_vmRunning) return 0;
    uint64_t d = 0;
    hv_winvm_usb_stats(NULL, NULL, &d);
    return d;
}

- (NSString *)documentsPath {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
}

- (NSString *)machineDirectory {
    NSString *docs = [self documentsPath];
    NSString *w10mDir = [docs stringByAppendingPathComponent:@"Machines/Win10Mobile"];
    NSString *win11Dir = [docs stringByAppendingPathComponent:@"Machines/Win11"];
    NSFileManager *fm = [NSFileManager defaultManager];

    if ([fm fileExistsAtPath:[w10mDir stringByAppendingPathComponent:@"code.fd"]]) return w10mDir;
    if ([fm fileExistsAtPath:[win11Dir stringByAppendingPathComponent:@"code.fd"]]) return win11Dir;
    if ([fm fileExistsAtPath:[docs stringByAppendingPathComponent:@"code.fd"]]) return docs;

    [fm createDirectoryAtPath:w10mDir withIntermediateDirectories:YES attributes:nil error:nil];
    return w10mDir;
}

- (NSString *)machineDirectoryPath {
    return [self machineDirectory];
}

- (NSArray<NSString *> *)findSparseDiskPartsIn:(NSString *)dir {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[];

    /* 1. Multi-part split archives: *.hvspz.part1, *.hvspz.part2, ... or *.hvsparse.part1 ... */
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *item in items) {
        NSString *lower = item.lowercaseString;
        if ([lower containsString:@".hvspz.part"] || [lower containsString:@".hvsparse.part"]) {
            [parts addObject:[dir stringByAppendingPathComponent:item]];
        }
    }
    if (parts.count > 0) {
        [parts sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            NSRange ra = [a.lowercaseString rangeOfString:@".part" options:NSBackwardsSearch];
            NSRange rb = [b.lowercaseString rangeOfString:@".part" options:NSBackwardsSearch];
            NSInteger na = (ra.location != NSNotFound) ? [[a substringFromIndex:NSMaxRange(ra)] integerValue] : 0;
            NSInteger nb = (rb.location != NSNotFound) ? [[b substringFromIndex:NSMaxRange(rb)] integerValue] : 0;
            if (na != nb) return na < nb ? NSOrderedAscending : NSOrderedDescending;
            return [a compare:b options:NSNumericSearch];
        }];
        return parts;
    }

    /* 2. Single-file compressed (.hvspz) or uncompressed (.hvsparse) */
    for (NSString *name in @[@"windows10m.hvspz", @"windows10m.hvsparse", @"windows10.hvspz", @"windows10.hvsparse", @"windows11.hvspz", @"windows11.hvsparse"]) {
        NSString *p = [dir stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:p]) return @[p];
    }
    for (NSString *item in items) {
        NSString *ext = item.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"hvspz"] || [ext isEqualToString:@"hvsparse"]) {
            return @[[dir stringByAppendingPathComponent:item]];
        }
    }
    return @[];
}

- (nullable NSString *)findRawDiskIn:(NSString *)dir {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in @[@"windows10m.img", @"windows10.img", @"windows11.img"]) {
        NSString *p = [dir stringByAppendingPathComponent:name];
        NSDictionary *attrs = [fm attributesOfItemAtPath:p error:nil];
        if (attrs && [attrs fileSize] >= (64ull << 20)) return p;
    }
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dir error:nil];
    for (NSString *item in items) {
        NSString *ext = [item.pathExtension lowercaseString];
        if ([ext isEqualToString:@"img"] || [ext isEqualToString:@"raw"]) {
            NSString *p = [dir stringByAppendingPathComponent:item];
            NSDictionary *attrs = [fm attributesOfItemAtPath:p error:nil];
            if (attrs && [attrs fileSize] >= (64ull << 20)) return p;
        }
    }
    return nil;
}

- (BOOL)hasCodeFD {
    return [[NSFileManager defaultManager] fileExistsAtPath:[[self machineDirectory] stringByAppendingPathComponent:@"code.fd"]];
}

- (BOOL)hasVarsFD {
    return [[NSFileManager defaultManager] fileExistsAtPath:[[self machineDirectory] stringByAppendingPathComponent:@"vars.fd"]];
}

- (BOOL)hasDiskImage {
    NSString *dir = [self machineDirectory];
    return [self findRawDiskIn:dir] != nil || [self findSparseDiskPartsIn:dir].count > 0;
}

- (NSString *)detectedDiskFilename {
    NSString *dir = [self machineDirectory];
    NSString *raw = [self findRawDiskIn:dir];
    if (raw) return raw.lastPathComponent;
    NSArray<NSString *> *parts = [self findSparseDiskPartsIn:dir];
    if (parts.count > 1) {
        return [NSString stringWithFormat:@"%@ (%lu parts)", parts.firstObject.lastPathComponent, (unsigned long)parts.count];
    }
    if (parts.count == 1) return parts.firstObject.lastPathComponent;
    return @"None";
}

- (BOOL)needsSparseUnpack {
    NSString *dir = [self machineDirectory];
    return [self findSparseDiskPartsIn:dir].count > 0;
}

- (BOOL)hasProvisionedMachine {
    return self.hasCodeFD && self.hasVarsFD && self.hasDiskImage;
}

- (BOOL)importFileAtURL:(NSURL *)sourceURL forSlot:(NSString *)slot error:(NSError * _Nullable * _Nullable)error {
    BOOL scoped = [sourceURL startAccessingSecurityScopedResource];
    @try {
        NSString *dir = [self machineDirectory];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];

        NSString *destName = nil;
        if ([slot isEqualToString:@"code"]) {
            destName = @"code.fd";
        } else if ([slot isEqualToString:@"vars"]) {
            destName = @"vars.fd";
        } else {
            NSString *orig = sourceURL.lastPathComponent;
            NSString *lower = orig.lowercaseString;
            if ([lower containsString:@".hvspz.part"] || [lower containsString:@".hvsparse.part"]) {
                destName = orig;
            } else if ([lower hasSuffix:@".hvspz"]) {
                destName = @"windows10m.hvspz";
            } else if ([lower hasSuffix:@".hvsparse"]) {
                destName = @"windows10m.hvsparse";
            } else {
                destName = @"windows10m.img";
            }
        }
        NSString *dstPath = [dir stringByAppendingPathComponent:destName];
        NSURL *dstURL = [NSURL fileURLWithPath:dstPath];
        if ([fm fileExistsAtPath:dstPath]) {
            [fm removeItemAtURL:dstURL error:nil];
        }
        BOOL ok = [fm copyItemAtURL:sourceURL toURL:dstURL error:error];
        if (ok) {
            _vmStatus = [NSString stringWithFormat:@"Imported %@", destName];
            [self notifyChanged];
        }
        return ok;
    } @finally {
        if (scoped) [sourceURL stopAccessingSecurityScopedResource];
    }
}

- (void)updateUnpackProgress:(double)frac {
    _unpackProgress = frac;
    _vmStatus = [NSString stringWithFormat:@"Unpacking Windows 10 Mobile NVMe image (%.0f%%)...", frac * 100.0];
    dispatch_async(_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
    [self notifyChanged];
}

- (void)bindMetalLayer:(nullable CAMetalLayer *)layer {
    _pendingLayer = layer;
    hv_winvm_set_display_rotation(_displayRotationQuarters);
    hv_winvm_set_display_fill_mode(_aspectFillMode ? 1 : 0);
    if (_vmRunning) {
        hv_winvm_set_display_layer((__bridge void *)layer);
    }
}

- (void)prepareAndStartWithLayer:(nullable CAMetalLayer *)layer {
    if (layer) _pendingLayer = layer;
    if (_vmRunning || _unpacking) return;

    if (!self.isJITLive) {
        [self tryAcquireJIT:YES];
        if (!self.isJITLive) {
            _vmStatus = @"Waiting for JIT — launch via BariStore/LiveContainer JIT or tap Enable JIT (StikDebug)";
            dispatch_async(_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
            [self notifyChanged];
            return;
        }
    }

    if (![self hasProvisionedMachine]) {
        _vmStatus = @"Import code.fd, vars.fd, and windows10m.hvspz.part1/part2 (or .img)";
        dispatch_async(_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
        [self notifyChanged];
        return;
    }

    NSString *dir = [self machineDirectory];
    NSArray<NSString *> *sparseParts = [self findSparseDiskPartsIn:dir];
    if (sparseParts.count > 0) {
        _unpacking = YES;
        _unpackProgress = 0.0;
        _vmStatus = [NSString stringWithFormat:@"Unpacking Windows 10 Mobile NVMe (%lu part%@)...",
                     (unsigned long)sparseParts.count, sparseParts.count == 1 ? @"" : @"s"];
        dispatch_async(_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
        [self notifyChanged];

        NSString *dst = [dir stringByAppendingPathComponent:@"windows10m.img"];
        NSString *tmpDst = [dst stringByAppendingString:@".unpacking"];
        NSArray<NSString *> *partsCopy = [sparseParts copy];

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            unlink(tmpDst.fileSystemRepresentation);
            unlink(dst.fileSystemRepresentation);
            size_t n = partsCopy.count;
            const char **cparts = calloc(n, sizeof(char *));
            for (size_t i = 0; i < n; i++) cparts[i] = partsCopy[i].fileSystemRepresentation;
            UnpackCtx ctx = {.bridge = self, .lastUpdate = 0};
            int rc = hv_sparse_unpack_parts(cparts, n, tmpDst.fileSystemRepresentation, unpack_progress_cb, &ctx);
            free(cparts);
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_unpacking = NO;
                if (rc == 0) {
                    unlink(dst.fileSystemRepresentation);
                    rename(tmpDst.fileSystemRepresentation, dst.fileSystemRepresentation);
                    for (NSString *p in partsCopy) unlink(p.fileSystemRepresentation);
                    self->_unpackProgress = 1.0;
                    [self startConfiguredVMInDirectory:dir diskPath:dst];
                } else {
                    unlink(tmpDst.fileSystemRepresentation);
                    self->_vmStatus = @"Error: failed to unpack disk image (make sure all .part files are imported!)";
                    dispatch_async(self->_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
                    [self notifyChanged];
                }
            });
        });
        return;
    }

    NSString *rawPath = [self findRawDiskIn:dir];
    if (!rawPath) {
        _vmStatus = @"No valid disk image found";
        [self notifyChanged];
        return;
    }
    [self startConfiguredVMInDirectory:dir diskPath:rawPath];
}

- (void)startConfiguredVMInDirectory:(NSString *)dir diskPath:(NSString *)diskPath {
    if (_vmRunning) return;
    [self configureAudioSessionAndMicPermission];

    WinIosDualMapping jit = winios_jit_mapping();
    if (!jit.rx_addr || !jit.rw_addr) {
        _vmStatus = @"Error: JIT region missing";
        [self notifyChanged];
        return;
    }

    NSString *ramBacking = [NSTemporaryDirectory() stringByAppendingPathComponent:@"win10m_guest_ram.bin"];
    setenv("HV_RAM_FILE", ramBacking.fileSystemRepresentation, 1);

    uint64_t preallocBytes = 0;
    void *preallocRam = winios_jit_guest_ram(&preallocBytes);
    uint64_t ramMB = _preferredRamMB ?: winios_jit_recommended_ram_mb();
    if (preallocRam && preallocBytes >= (1024ull << 20)) {
        ramMB = preallocBytes >> 20;
    } else {
        uint64_t availMB = [self availableMemoryMB];
        if (availMB > 1800 && ramMB > availMB - 512) {
            ramMB = (availMB - 512) & ~127ull;
        }
        if (ramMB < 1536) ramMB = 1536;
    }

    NSString *sharedDir = [[self documentsPath] stringByAppendingPathComponent:@"Shared"];
    [[NSFileManager defaultManager] createDirectoryAtPath:sharedDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *rawTmp = [NSTemporaryDirectory() stringByReplacingOccurrencesOfString:@"/private/var/" withString:@"/var/"];
    NSString *shareSock = [rawTmp stringByAppendingPathComponent:@"s"];
    if (strlen(shareSock.fileSystemRepresentation) >= 100) {
        const char *lcHome = getenv("LC_HOME_PATH");
        if (lcHome && *lcHome) {
            NSString *lcTmp = [[NSString stringWithUTF8String:lcHome] stringByReplacingOccurrencesOfString:@"/private/var/" withString:@"/var/"];
            shareSock = [[lcTmp stringByAppendingPathComponent:@"tmp"] stringByAppendingPathComponent:@"s"];
        }
    }
    const char *shareSockC = NULL;
    if (strlen(shareSock.fileSystemRepresentation) < 100) {
        unlink(shareSock.fileSystemRepresentation);
        shareSockC = shareSock.fileSystemRepresentation;
    }

    NSString *codePath = [dir stringByAppendingPathComponent:@"code.fd"];
    NSString *varsPath = [dir stringByAppendingPathComponent:@"vars.fd"];

    _configuredRamMB = ramMB;
    _configuredCPUs = _preferredCPUs ?: 4;

    HvWinVmConfig cfg = {
        .code_fd = codePath.fileSystemRepresentation,
        .vars_fd = varsPath.fileSystemRepresentation,
        .disk0 = diskPath.fileSystemRepresentation,
        .disk1 = NULL,
        .share_dir = shareSockC ? sharedDir.fileSystemRepresentation : NULL,
        .share_sock = shareSockC,
        .ncpus = _configuredCPUs,
        .ram_mb = _configuredRamMB,
        .jit_bytes = jit.size,
        .jit_rx = jit.rx_addr,
        .jit_rw = jit.rw_addr,
        .prealloc_ram = preallocRam,
        .no_net = 0,
        .enable_sound = 1,
        .log = 0,
        .stats_interval = 0,
    };

    char err[256] = {0};
    if (hv_winvm_create(&cfg, err, sizeof err) != 0) {
        _vmStatus = [NSString stringWithFormat:@"VM create failed: %s", err];
        dispatch_async(_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
        [self notifyChanged];
        return;
    }

    hv_winvm_set_display_rotation(_displayRotationQuarters);
    hv_winvm_set_display_fill_mode(_aspectFillMode ? 1 : 0);
    CAMetalLayer *layer = _pendingLayer;
    if (layer) {
        hv_winvm_set_display_layer((__bridge void *)layer);
    }

    _vmRunning = YES;
    _bootStartTime = CFAbsoluteTimeGetCurrent();
    _diagTickCount = 0;
    _lastMachTicks = mach_absolute_time();
    _lastWfiTicks = 0;
    _lastWfiIdlePct = 0.0;
    _vmStatus = [NSString stringWithFormat:@"Running Windows 10 Mobile ARM64 (%d vCPUs, %llu MB RAM)", _configuredCPUs, _configuredRamMB];
    [[UIApplication sharedApplication] setIdleTimerDisabled:YES];

    hv_winvm_start(1, vm_exit_trampoline);

    [self startDiagTimer];
    dispatch_async(_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
    [self notifyChanged];
}

- (void)startDiagTimer {
    [self stopDiagTimer];
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _diagQueue);
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                              8ull * NSEC_PER_SEC,
                              1ull * NSEC_PER_SEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf onDiagTickBackground];
    });
    _diagTimer = timer;
    dispatch_resume(timer);
}

- (void)stopDiagTimer {
    if (_diagTimer) {
        dispatch_source_cancel(_diagTimer);
        _diagTimer = nil;
    }
}

- (void)onDiagTickBackground {
    _diagTickCount++;
    [self writeDiagnosticsSnapshot];
    if (_vmRunning && (_diagTickCount % 4u) == 0u) {
        hv_winvm_flush_disks();
    }
    [self notifyChanged];
}

- (void)writeDiagnosticsSnapshot {
    NSString *docs = [self documentsPath];
    NSString *statusFile = [docs stringByAppendingPathComponent:@"boot_status.txt"];
    BOOL running = _vmRunning;
    double uptime = running ? (CFAbsoluteTimeGetCurrent() - _bootStartTime) : 0.0;
    uint32_t w = [self framebufferWidth], h = [self framebufferHeight];
    uint64_t frames = [self presentedFrames];

    int kbdReady = 0, tabReady = 0, touchReady = 0;
    uint64_t usbDelivered = 0;
    uint64_t jitUsedBytes = 0, jitCapBytes = 0, jitFullFlushes = 0, wfiTicks = 0;
    double wfiIdlePct = _lastWfiIdlePct;
    if (running) {
        hv_winvm_usb_stats(&kbdReady, &tabReady, &usbDelivered);
        touchReady = hv_winvm_touch_ready();
        hv_winvm_engine_stats(&jitUsedBytes, &jitCapBytes, &jitFullFlushes, &wfiTicks);
        uint64_t nowMach = mach_absolute_time();
        if (_lastMachTicks > 0 && nowMach > _lastMachTicks && wfiTicks >= _lastWfiTicks && _configuredCPUs > 0) {
            double pct = 100.0 * (double)(wfiTicks - _lastWfiTicks) /
                         ((double)(nowMach - _lastMachTicks) * (double)_configuredCPUs);
            if (pct < 0.0) pct = 0.0;
            if (pct > 100.0) pct = 100.0;
            wfiIdlePct = pct;
            _lastWfiIdlePct = pct;
        }
        _lastMachTicks = nowMach;
        _lastWfiTicks = wfiTicks;
    }

    NSString *txt = [NSString stringWithFormat:
        @"vm_running: %@\n"
        @"livecontainer: %@\n"
        @"vm_status: %@\n"
        @"jit_live: %@\n"
        @"jit_status: %@\n"
        @"uptime_sec: %.1f\n"
        @"cpus: %d\n"
        @"ram_mb: %llu\n"
        @"phys_mem_mb: %llu\n"
        @"avail_mem_mb: %llu\n"
        @"jit_used_mb: %.1f\n"
        @"jit_cap_mb: %.0f\n"
        @"wfi_idle_pct: %.1f\n"
        @"fb_size: %ux%u (rot=%d)\n"
        @"frames_presented: %llu\n"
        @"usb_kbd_ready: %d\n"
        @"usb_tab_ready: %d\n"
        @"usb_touch_ready: %d\n"
        @"usb_delivered: %llu\n",
        running ? @"true" : @"false",
        self.isRunningInLiveContainer ? @"true" : @"false",
        _vmStatus ?: @"",
        self.isJITLive ? @"true" : @"false",
        self.jitStatusText ?: @"",
        uptime,
        _configuredCPUs,
        _configuredRamMB,
        self.physicalMemoryMB,
        self.availableMemoryMB,
        (double)jitUsedBytes / (1024.0 * 1024.0),
        (double)jitCapBytes / (1024.0 * 1024.0),
        wfiIdlePct,
        w, h, _displayRotationQuarters * 90,
        frames,
        kbdReady, tabReady, touchReady, usbDelivered];
    [txt writeToFile:statusFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)handleVMExitWithReason:(NSString *)reason {
    _vmRunning = NO;
    [self stopDiagTimer];
    [[UIApplication sharedApplication] setIdleTimerDisabled:NO];
    _vmStatus = [NSString stringWithFormat:@"Stopped (%@)", reason];
    dispatch_async(_diagQueue, ^{ [self writeDiagnosticsSnapshot]; });
    [self notifyChanged];
}

- (void)sendTabletNormalizedX:(double)x y:(double)y buttons:(uint8_t)buttons wheel:(int8_t)wheel {
    if (!_vmRunning) return;
    hv_winvm_tablet(x, y, buttons, wheel);
}

- (void)sendTouchContactIDs:(const uint8_t *)ids
                       tips:(const uint8_t *)tips
                         xs:(const double *)xs
                         ys:(const double *)ys
                      count:(NSInteger)count {
    if (!_vmRunning || count < 0) return;
    int n = (int)count;
    if (n > HV_XHCI_MAX_CONTACTS) n = HV_XHCI_MAX_CONTACTS;
    HvTouchContact contacts[HV_XHCI_MAX_CONTACTS];
    for (int i = 0; i < n; i++) {
        double nx = xs[i];
        double ny = ys[i];
        if (nx < 0.0) nx = 0.0;
        if (nx > 1.0) nx = 1.0;
        if (ny < 0.0) ny = 0.0;
        if (ny > 1.0) ny = 1.0;
        contacts[i].id = ids[i];
        contacts[i].tip = tips[i] ? 1 : 0;
        contacts[i].x = (uint16_t)(nx * 32767.0 + 0.5);
        contacts[i].y = (uint16_t)(ny * 32767.0 + 0.5);
    }
    hv_winvm_touch(contacts, n);
}

- (void)sendKeyHid:(uint8_t)usage down:(BOOL)down {
    if (!_vmRunning) return;
    hv_winvm_key_hid(usage, down ? 1 : 0);
}

- (void)tapKeyHid:(uint8_t)usage {
    if (!_vmRunning) return;
    hv_winvm_key_hid(usage, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        hv_winvm_key_hid(usage, 0);
    });
}

- (void)sendKeyComboWithModifiers:(NSArray<NSNumber *> *)modifiers key:(uint8_t)usage {
    if (!_vmRunning) return;
    for (NSNumber *m in modifiers) {
        hv_winvm_key_hid((uint8_t)m.unsignedCharValue, 1);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(18 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        if (usage != 0) hv_winvm_key_hid(usage, 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(38 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            if (usage != 0) hv_winvm_key_hid(usage, 0);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                for (NSNumber *m in [modifiers reverseObjectEnumerator]) {
                    hv_winvm_key_hid((uint8_t)m.unsignedCharValue, 0);
                }
            });
        });
    });
}

- (void)sendWindowsKey {
    [self tapKeyHid:0xe3]; /* Left GUI / Start */
}

- (void)sendBackKey {
    /* Win+Backspace triggers UWP/Tablet Mode universal Back in Windows 10! */
    [self sendKeyComboWithModifiers:@[@(0xe3)] key:0x2a];
}

- (void)sendSearchKey {
    /* Win+S triggers Search / Cortana */
    [self sendKeyComboWithModifiers:@[@(0xe3)] key:0x16];
}

- (void)sendActionCenterKey {
    /* Win+A opens Windows 10 Action Center */
    [self sendKeyComboWithModifiers:@[@(0xe3)] key:0x04];
}

- (void)sendTaskViewKey {
    /* Win+Tab opens Windows 10 Task View / Multitasking Switcher */
    [self sendKeyComboWithModifiers:@[@(0xe3)] key:0x2b];
}

- (void)sendSettingsKey {
    /* Win+I opens Windows 10 Settings (Display orientation, Tablet Mode, Wi-Fi) */
    [self sendKeyComboWithModifiers:@[@(0xe3)] key:0x0c];
}

- (void)sendTouchKeyboardKey {
    /* Win+Ctrl+O toggles Windows 10 On-Screen Keyboard */
    [self sendKeyComboWithModifiers:@[@(0xe3), @(0xe0)] key:0x12];
}

- (void)sendEscape {
    [self tapKeyHid:0x29];
}

- (void)sendAltTab {
    [self sendKeyComboWithModifiers:@[@(0xe2)] key:0x2b];
}

- (void)sendCtrlAltDel {
    if (!_vmRunning) return;
    hv_winvm_send_ctrl_alt_del();
}

- (void)pressPowerButton {
    if (!_vmRunning) return;
    hv_winvm_power_button();
}

- (void)flushDisks {
    if (!_vmRunning) return;
    hv_winvm_flush_disks();
}

- (void)stopVM {
    if (!_vmRunning) return;
    hv_winvm_stop();
}

- (BOOL)useSafariForGuestLinks {
    return hv_share_url_handler_enabled() != 0;
}

- (void)setUseSafariForGuestLinks:(BOOL)useSafariForGuestLinks {
    hv_share_set_url_handler_enabled(useSafariForGuestLinks ? 1 : 0);
    [[NSUserDefaults standardUserDefaults] setBool:useSafariForGuestLinks forKey:@"winphone.safariOAuth"];
}

- (nullable NSString *)takeGuestOpenURL {
    char *raw = hv_share_take_open_url();
    if (!raw) return nil;
    NSString *s = [NSString stringWithUTF8String:raw];
    free(raw);
    return s;
}

- (BOOL)takeGuestOAuthDone {
    return hv_share_take_oauth_done() != 0;
}

@end
