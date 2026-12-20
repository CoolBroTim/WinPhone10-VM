/* SPDX-License-Identifier: GPL-2.0-or-later */
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^WinIOSStateCallback)(void);

@interface WinIOSBridge : NSObject

@property (class, nonatomic, readonly) WinIOSBridge *shared;

@property (nonatomic, readonly) BOOL isJITLive;
@property (nonatomic, readonly) BOOL isDebuggerAttached;
@property (nonatomic, readonly) BOOL isRunningInLiveContainer;
@property (nonatomic, readonly) BOOL isVMRunning;
@property (nonatomic, readonly) BOOL isUnpacking;
@property (nonatomic, readonly) double unpackProgress;
@property (nonatomic, readonly) NSString *jitStatusText;
@property (nonatomic, readonly) NSString *vmStatusText;
@property (nonatomic, readonly) uint32_t framebufferWidth;
@property (nonatomic, readonly) uint32_t framebufferHeight;
@property (nonatomic, readonly) uint64_t presentedFrames;
@property (nonatomic, readonly) uint64_t availableMemoryMB;
@property (nonatomic, readonly) uint64_t physicalMemoryMB;
@property (nonatomic, readonly) uint64_t recommendedRamMB;
@property (nonatomic, readonly) BOOL usbKeyboardReady;
@property (nonatomic, readonly) BOOL usbTabletReady;
@property (nonatomic, readonly) BOOL usbTouchReady;
@property (nonatomic, readonly) uint64_t usbEventsDelivered;
@property (nonatomic, assign) BOOL useSafariForGuestLinks;

/* User-tunable VM & Phone Display settings */
@property (nonatomic, assign) uint64_t preferredRamMB;
@property (nonatomic, assign) int preferredCPUs;
@property (nonatomic, assign) int displayRotationQuarters; /* 0=0°, 1=90° CW, 2=180°, 3=270° CW */
@property (nonatomic, assign) BOOL aspectFillMode;

/* Machine asset inspection & Files-app importing */
@property (nonatomic, readonly) NSString *machineDirectoryPath;
@property (nonatomic, readonly) BOOL hasCodeFD;
@property (nonatomic, readonly) BOOL hasVarsFD;
@property (nonatomic, readonly) BOOL hasDiskImage;
@property (nonatomic, readonly) NSString *detectedDiskFilename;

@property (nonatomic, copy, nullable) WinIOSStateCallback onStateChanged;

- (nullable NSString *)takeGuestOpenURL;
- (BOOL)takeGuestOAuthDone;

- (void)installTrapGuard;
- (BOOL)tryAcquireJIT:(BOOL)detachAfter;

- (BOOL)hasProvisionedMachine;
- (BOOL)needsSparseUnpack;
- (BOOL)importFileAtURL:(NSURL *)sourceURL forSlot:(NSString *)slot error:(NSError * _Nullable * _Nullable)error NS_SWIFT_NAME(importFile(at:forSlot:));
- (void)prepareAndStartWithLayer:(nullable CAMetalLayer *)layer;
- (void)bindMetalLayer:(nullable CAMetalLayer *)layer;

- (void)updateScreenSize:(CGSize)size scale:(CGFloat)scale;

- (void)sendTabletNormalizedX:(double)x y:(double)y buttons:(uint8_t)buttons wheel:(int8_t)wheel;
- (void)sendTouchContactIDs:(const uint8_t *)ids
                       tips:(const uint8_t *)tips
                         xs:(const double *)xs
                         ys:(const double *)ys
                      count:(NSInteger)count;
- (void)sendKeyHid:(uint8_t)usage down:(BOOL)down;
- (void)tapKeyHid:(uint8_t)usage;
- (void)sendKeyComboWithModifiers:(NSArray<NSNumber *> *)modifiers key:(uint8_t)usage;
- (void)sendWindowsKey;
- (void)sendBackKey;
- (void)sendSearchKey;
- (void)sendActionCenterKey;
- (void)sendTaskViewKey;
- (void)sendSettingsKey;
- (void)sendTouchKeyboardKey;
- (void)sendCtrlAltDel;
- (void)sendAltTab;
- (void)sendEscape;
- (void)pressPowerButton;
- (void)flushDisks;
- (void)stopVM;

@end

NS_ASSUME_NONNULL_END
