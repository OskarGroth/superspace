#import "CSimulatorHost.h"
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <IOSurface/IOSurface.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <stdatomic.h>
#import <dlfcn.h>
#import <stdio.h>
#import <string.h>

typedef void *(*SSIndigoMouseFn)(const CGPoint *p0, const CGPoint *p1, uint32_t target, uint32_t evType, uint32_t edge, CGSize size);
typedef void *(*SSIndigoScrollFn)(uint32_t target, double dx, double dy, double dz, uint32_t flags);
typedef void *(*SSIndigoButtonFn)(uint32_t source, uint32_t direction, uint32_t target);
typedef void *(*SSIndigoKeyboardFn)(NSEvent *ev);

@protocol SSSimLegacyHIDClientProtocol <NSObject>
- (nullable instancetype)initWithDevice:(id)device error:(NSError **)error;
@end

@interface SSSimBox : NSObject {
@public
    id _device;
    id _displayDesc;
    id _hidClient;
    NSUUID *_surfaceCbUUID;
    NSUUID *_damageCbUUID;
    CFTypeRef _currentSurfaceRef; // protected by _surfaceLockQueue
    dispatch_queue_t _surfaceLockQueue;
    dispatch_queue_t _hidQueue;
    SSIndigoMouseFn _mouseFn;
    SSIndigoScrollFn _scrollFn;
    SSIndigoButtonFn _buttonFn;
    SSIndigoKeyboardFn _keyboardFn;
    uint32_t _hidTarget;
    SSSimFrameDirtyCallback _dirtyCallback;
    void *_dirtyContext;
    _Atomic bool _closed;
}
@end

@implementation SSSimBox
- (void)dealloc {
    if (_currentSurfaceRef) {
        CFRelease(_currentSurfaceRef);
        _currentSurfaceRef = NULL;
    }
}
@end

static void writeErr(char *buf, size_t size, NSString *msg) {
    if (!buf || size == 0) return;
    const char *utf8 = msg ? [msg UTF8String] : "Unknown CoreSimulator error";
    snprintf(buf, size, "%s", utf8 ? utf8 : "Unknown CoreSimulator error");
}

static void updateSurface(SSSimBox *box, id fb, id masked) {
    if (!box || atomic_load(&box->_closed)) return;
    id chosen = masked ?: fb;
    if (!chosen) return;
    CFRetain((__bridge CFTypeRef)chosen);
    dispatch_sync(box->_surfaceLockQueue, ^{
        if (atomic_load(&box->_closed)) {
            CFRelease((__bridge CFTypeRef)chosen);
            return;
        }
        if (box->_currentSurfaceRef) {
            CFRelease(box->_currentSurfaceRef);
        }
        box->_currentSurfaceRef = (__bridge CFTypeRef)chosen;
    });
    if (!atomic_load(&box->_closed) && box->_dirtyCallback) {
        box->_dirtyCallback(box->_dirtyContext);
    }
}

SSSimHandle *ss_sim_open(
    const char *udidCStr,
    const char *developerDirCStr,
    SSSimFrameDirtyCallback dirtyCallback,
    void *dirtyContext,
    char *errBuf,
    size_t errBufSize,
    bool *shouldFallbackScreenCapture
) {
    return ss_sim_open_with_options(
        udidCStr,
        developerDirCStr,
        true,
        dirtyCallback,
        dirtyContext,
        errBuf,
        errBufSize,
        shouldFallbackScreenCapture
    );
}

SSSimHandle *ss_sim_open_with_options(
    const char *udidCStr,
    const char *developerDirCStr,
    bool allowBoot,
    SSSimFrameDirtyCallback dirtyCallback,
    void *dirtyContext,
    char *errBuf,
    size_t errBufSize,
    bool *shouldFallbackScreenCapture
) {
    @autoreleasepool {
        if (shouldFallbackScreenCapture) *shouldFallbackScreenCapture = false;
        if (!udidCStr || !developerDirCStr) {
            writeErr(errBuf, errBufSize, @"Missing UDID or developer directory");
            return NULL;
        }
        NSString *udidStr = [NSString stringWithUTF8String:udidCStr];
        NSString *devDir = [NSString stringWithUTF8String:developerDirCStr];
        NSUUID *targetUUID = [[NSUUID alloc] initWithUUIDString:udidStr];
        if (!targetUUID) {
            writeErr(errBuf, errBufSize, @"Invalid Simulator UDID");
            return NULL;
        }

        void *csHandle = dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW);
        NSString *xcodeContents = [devDir stringByDeletingLastPathComponent];
        NSString *skPath1 = [xcodeContents stringByAppendingPathComponent:@"SharedFrameworks/SimulatorKit.framework/SimulatorKit"];
        NSString *skPath2 = [devDir stringByAppendingPathComponent:@"Library/PrivateFrameworks/SimulatorKit.framework/SimulatorKit"];
        void *skHandle = dlopen([skPath1 UTF8String], RTLD_NOW);
        if (!skHandle) skHandle = dlopen([skPath2 UTF8String], RTLD_NOW);

        if (!csHandle || !skHandle) {
            if (shouldFallbackScreenCapture) *shouldFallbackScreenCapture = true;
            writeErr(errBuf, errBufSize, @"CoreSimulator or SimulatorKit framework unavailable");
            return NULL;
        }

        Class ctxCls = NSClassFromString(@"SimServiceContext");
        if (!ctxCls || ![ctxCls respondsToSelector:sel_registerName("sharedServiceContextForDeveloperDir:error:")]) {
            if (shouldFallbackScreenCapture) *shouldFallbackScreenCapture = true;
            writeErr(errBuf, errBufSize, @"SimServiceContext SPI changed");
            return NULL;
        }

        NSError *err = nil;
        id ctx = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
            ctxCls, sel_registerName("sharedServiceContextForDeveloperDir:error:"), devDir, &err
        );
        if (!ctx) {
            if (shouldFallbackScreenCapture) *shouldFallbackScreenCapture = true;
            writeErr(errBuf, errBufSize, err.localizedDescription ?: @"Could not connect to CoreSimulatorService");
            return NULL;
        }

        id devSet = ((id (*)(id, SEL, NSError **))objc_msgSend)(
            ctx, sel_registerName("defaultDeviceSetWithError:"), &err
        );
        if (!devSet) {
            if (shouldFallbackScreenCapture) *shouldFallbackScreenCapture = true;
            writeErr(errBuf, errBufSize, err.localizedDescription ?: @"Could not load Simulator device set");
            return NULL;
        }

        NSDictionary *byUDID = ((id (*)(id, SEL))objc_msgSend)(devSet, sel_registerName("devicesByUDID"));
        id dev = byUDID[targetUUID];
        if (!dev) {
            writeErr(errBuf, errBufSize, [NSString stringWithFormat:@"Simulator %@ not found", udidStr]);
            return NULL;
        }

        // Boot headlessly via CoreSimulator if shutdown ONLY when allowBoot is true (agent control helpers are strictly attach-only!)
        NSUInteger state = ((NSUInteger (*)(id, SEL))objc_msgSend)(dev, sel_registerName("state"));
        if (state != 3) { // 3 = Booted
            if (!allowBoot) {
                writeErr(errBuf, errBufSize, @"Simulator is not booted (attach-only mode refuses implicit boot)");
                return NULL;
            }
            err = nil;
            BOOL booted = ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(
                dev, sel_registerName("bootWithOptions:error:"), nil, &err
            );
            if (!booted) {
                NSUInteger recheck = ((NSUInteger (*)(id, SEL))objc_msgSend)(dev, sel_registerName("state"));
                if (recheck != 3) {
                    writeErr(errBuf, errBufSize, err.localizedDescription ?: @"Could not boot Simulator headlessly");
                    return NULL;
                }
            }
        }

        // Locate primary internal display framebuffer port (`com.apple.framebuffer.display`, `displayClass == 0`)
        id mainDesc = nil;
        for (int attempt = 0; attempt < 25 && !mainDesc; attempt++) {
            id io = ((id (*)(id, SEL))objc_msgSend)(dev, sel_registerName("io"));
            NSArray *ports = io ? ((id (*)(id, SEL))objc_msgSend)(io, sel_registerName("ioPorts")) : nil;
            for (id p in ports) {
                NSString *portId = ((id (*)(id, SEL))objc_msgSend)(p, sel_registerName("portIdentifier"));
                if (![portId isEqualToString:@"com.apple.framebuffer.display"]) continue;
                id desc = ((id (*)(id, SEL))objc_msgSend)(p, sel_registerName("descriptor"));
                if (!desc) continue;
                id st = [desc respondsToSelector:sel_registerName("state")]
                    ? ((id (*)(id, SEL))objc_msgSend)(desc, sel_registerName("state"))
                    : nil;
                unsigned short dc = (st && [st respondsToSelector:sel_registerName("displayClass")])
                    ? ((unsigned short (*)(id, SEL))objc_msgSend)(st, sel_registerName("displayClass"))
                    : 99;
                if (dc == 0) {
                    mainDesc = desc;
                    break;
                }
            }
            if (!mainDesc) {
                usleep(120000);
            }
        }

        if (!mainDesc) {
            if (shouldFallbackScreenCapture) *shouldFallbackScreenCapture = true;
            writeErr(errBuf, errBufSize, @"Primary simulator framebuffer port did not appear");
            return NULL;
        }

        // Open IndigoHID client using ARC-annotated protocol init so Clang honors initializer ownership on failure!
        id hidClient = nil;
        Class hidCls = NSClassFromString(@"_TtC12SimulatorKit24SimDeviceLegacyHIDClient");
        if (!hidCls) hidCls = NSClassFromString(@"SimDeviceLegacyHIDClient");
        if (hidCls && [hidCls instancesRespondToSelector:@selector(initWithDevice:error:)]) {
            NSError *hidErr = nil;
            id<SSSimLegacyHIDClientProtocol> allocObj = [hidCls alloc];
            hidClient = [allocObj initWithDevice:dev error:&hidErr];
        }

        SSSimBox *box = [[SSSimBox alloc] init];
        if (!box) {
            writeErr(errBuf, errBufSize, @"Out of memory");
            return NULL;
        }
        box->_device = dev;
        box->_displayDesc = mainDesc;
        box->_hidClient = hidClient;
        box->_surfaceLockQueue = dispatch_queue_create("dev.superspace.sim.surface", DISPATCH_QUEUE_SERIAL);
        box->_hidQueue = dispatch_queue_create("dev.superspace.sim.hid", DISPATCH_QUEUE_SERIAL);
        box->_mouseFn = (SSIndigoMouseFn)dlsym(skHandle, "IndigoHIDMessageForMouseNSEvent");
        box->_scrollFn = (SSIndigoScrollFn)dlsym(skHandle, "IndigoHIDMessageForScrollEvent");
        box->_buttonFn = (SSIndigoButtonFn)dlsym(skHandle, "IndigoHIDMessageForButton");
        box->_keyboardFn = (SSIndigoKeyboardFn)dlsym(skHandle, "IndigoHIDMessageForKeyboardNSEvent");
        box->_hidTarget = 0x33; // SimFeatureInternalDisplay (verified in SimulatorKit SimDeviceScreen.buttonTarget)
        box->_dirtyCallback = dirtyCallback;
        box->_dirtyContext = dirtyContext;
        atomic_init(&box->_closed, false);

        // Fetch initial surface immediately if already active
        id initMasked = [mainDesc respondsToSelector:sel_registerName("maskedFramebufferSurface")]
            ? ((id (*)(id, SEL))objc_msgSend)(mainDesc, sel_registerName("maskedFramebufferSurface"))
            : nil;
        id initFB = [mainDesc respondsToSelector:sel_registerName("framebufferSurface")]
            ? ((id (*)(id, SEL))objc_msgSend)(mainDesc, sel_registerName("framebufferSurface"))
            : nil;
        if (initMasked || initFB) {
            updateSurface(box, initFB, initMasked);
        }

        __weak SSSimBox *weakBox = box;

        // Register surface-change callback (fires on boot/rotation/resolution change)
        if ([mainDesc respondsToSelector:sel_registerName("registerCallbackWithUUID:ioSurfacesChangeCallback:")]) {
            NSUUID *surfUUID = [NSUUID UUID];
            box->_surfaceCbUUID = surfUUID;
            ((void (*)(id, SEL, id, void (^)(id, id)))objc_msgSend)(
                mainDesc,
                sel_registerName("registerCallbackWithUUID:ioSurfacesChangeCallback:"),
                surfUUID,
                ^(id fb, id masked) {
                    SSSimBox *strongBox = weakBox;
                    if (!strongBox || atomic_load(&strongBox->_closed)) return;
                    updateSurface(strongBox, fb, masked);
                }
            );
        }

        // Register damage-rectangles callback (fires on EVERY UI animation/frame update, 0Hz when static!)
        if ([mainDesc respondsToSelector:sel_registerName("registerCallbackWithUUID:damageRectanglesCallback:")]) {
            NSUUID *dmgUUID = [NSUUID UUID];
            box->_damageCbUUID = dmgUUID;
            ((void (*)(id, SEL, id, void (^)(NSArray *)))objc_msgSend)(
                mainDesc,
                sel_registerName("registerCallbackWithUUID:damageRectanglesCallback:"),
                dmgUUID,
                ^(NSArray *rects) {
                    (void)rects;
                    SSSimBox *strongBox = weakBox;
                    if (!strongBox || atomic_load(&strongBox->_closed)) return;
                    if (strongBox->_dirtyCallback) {
                        strongBox->_dirtyCallback(strongBox->_dirtyContext);
                    }
                }
            );
        }

        return (SSSimHandle *)CFBridgingRetain(box);
    }
}

IOSurfaceRef ss_sim_copy_current_surface(SSSimHandle *handle) {
    if (!handle) return NULL;
    SSSimBox *box = (__bridge SSSimBox *)handle;
    if (atomic_load(&box->_closed)) return NULL;
    __block IOSurfaceRef out = NULL;
    dispatch_sync(box->_surfaceLockQueue, ^{
        if (!atomic_load(&box->_closed) && box->_currentSurfaceRef) {
            out = (IOSurfaceRef)CFRetain(box->_currentSurfaceRef);
        }
    });
    if (!out && box->_displayDesc && !atomic_load(&box->_closed)) {
        @autoreleasepool {
            id mainDesc = box->_displayDesc;
            id masked = [mainDesc respondsToSelector:sel_registerName("maskedFramebufferSurface")]
                ? ((id (*)(id, SEL))objc_msgSend)(mainDesc, sel_registerName("maskedFramebufferSurface"))
                : nil;
            id fb = [mainDesc respondsToSelector:sel_registerName("framebufferSurface")]
                ? ((id (*)(id, SEL))objc_msgSend)(mainDesc, sel_registerName("framebufferSurface"))
                : nil;
            id chosen = masked ?: fb;
            if (chosen) {
                updateSurface(box, fb, masked);
                out = (IOSurfaceRef)CFRetain((__bridge CFTypeRef)chosen);
            }
        }
    }
    return out;
}

static bool sendHIDMessage(SSSimBox *box, void *msg) {
    if (!box || atomic_load(&box->_closed) || !box->_hidClient || !msg) {
        if (msg) free(msg);
        return false;
    }
    id hid = box->_hidClient;
    ((void (*)(id, SEL, void *, BOOL, dispatch_queue_t, void (^)(NSError *)))objc_msgSend)(
        hid,
        sel_registerName("sendWithMessage:freeWhenDone:completionQueue:completion:"),
        msg,
        YES,
        box->_hidQueue,
        ^(NSError *err) { (void)err; }
    );
    return true;
}

bool ss_sim_send_touch(SSSimHandle *handle, double normX, double normY, uint32_t nsEventType) {
    if (!handle) return false;
    SSSimBox *box = (__bridge SSSimBox *)handle;
    if (atomic_load(&box->_closed) || !box->_mouseFn || !box->_hidClient) return false;
    double cx = fmax(0.0, fmin(1.0, normX));
    double cy = fmax(0.0, fmin(1.0, normY));
    CGPoint pt = CGPointMake(cx, cy);
    void *msg = box->_mouseFn(&pt, NULL, box->_hidTarget, nsEventType, 0, CGSizeMake(1.0, 1.0));
    return sendHIDMessage(box, msg);
}

bool ss_sim_send_scroll(SSSimHandle *handle, double dx, double dy) {
    if (!handle) return false;
    SSSimBox *box = (__bridge SSSimBox *)handle;
    if (atomic_load(&box->_closed) || !box->_scrollFn || !box->_hidClient) return false;
    void *msg = box->_scrollFn(box->_hidTarget, dx, dy, 0.0, 0);
    return sendHIDMessage(box, msg);
}

bool ss_sim_send_key(SSSimHandle *handle, const char *charsCStr, uint16_t keyCode, uint64_t modifiers) {
    if (!handle) return false;
    SSSimBox *box = (__bridge SSSimBox *)handle;
    if (atomic_load(&box->_closed) || !box->_keyboardFn || !box->_hidClient) return false;
    @autoreleasepool {
        NSString *chars = charsCStr ? [NSString stringWithUTF8String:charsCStr] : @"";
        NSTimeInterval ts = [[NSProcessInfo processInfo] systemUptime];
        NSEventModifierFlags mods = (NSEventModifierFlags)modifiers;
        NSEvent *downEv = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                           location:NSZeroPoint
                                      modifierFlags:mods
                                          timestamp:ts
                                       windowNumber:0
                                            context:nil
                                         characters:chars
                        charactersIgnoringModifiers:chars
                                          isARepeat:NO
                                            keyCode:keyCode];
        NSEvent *upEv = [NSEvent keyEventWithType:NSEventTypeKeyUp
                                         location:NSZeroPoint
                                    modifierFlags:mods
                                        timestamp:ts + 0.02
                                     windowNumber:0
                                          context:nil
                                       characters:chars
                      charactersIgnoringModifiers:chars
                                        isARepeat:NO
                                          keyCode:keyCode];
        if (!downEv) return false;
        void *downMsg = box->_keyboardFn(downEv);
        bool ok = sendHIDMessage(box, downMsg);
        if (upEv) {
            void *upMsg = box->_keyboardFn(upEv);
            if (upMsg) {
                __weak SSSimBox *weakBox = box;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25 * NSEC_PER_MSEC)), box->_hidQueue, ^{
                    SSSimBox *strongBox = weakBox;
                    if (!strongBox || atomic_load(&strongBox->_closed)) {
                        free(upMsg);
                        return;
                    }
                    sendHIDMessage(strongBox, upMsg);
                });
            }
        }
        return ok;
    }
}

bool ss_sim_send_button(SSSimHandle *handle, const char *buttonName) {
    if (!handle || !buttonName) return false;
    SSSimBox *box = (__bridge SSSimBox *)handle;
    if (atomic_load(&box->_closed) || !box->_buttonFn || !box->_hidClient) return false;
    uint32_t source = 0;
    if (strcmp(buttonName, "home") == 0) source = 1;
    else if (strcmp(buttonName, "lock") == 0) source = 2;
    else if (strcmp(buttonName, "volumeUp") == 0) source = 3;
    else if (strcmp(buttonName, "volumeDown") == 0) source = 4;
    else return false;

    void *downMsg = box->_buttonFn(source, 1 /* down */, box->_hidTarget);
    bool ok = sendHIDMessage(box, downMsg);
    void *upMsg = box->_buttonFn(source, 2 /* up */, box->_hidTarget);
    if (upMsg) {
        __weak SSSimBox *weakBox = box;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_MSEC)), box->_hidQueue, ^{
            SSSimBox *strongBox = weakBox;
            if (!strongBox || atomic_load(&strongBox->_closed)) {
                free(upMsg);
                return;
            }
            sendHIDMessage(strongBox, upMsg);
        });
    }
    return ok;
}

bool ss_sim_set_appearance(SSSimHandle *handle, bool isLight) {
    if (!handle) return false;
    SSSimBox *box = (__bridge SSSimBox *)handle;
    if (atomic_load(&box->_closed) || !box->_device) return false;
    @autoreleasepool {
        id dev = box->_device;
        if (![dev respondsToSelector:sel_registerName("setUIInterfaceStyle:error:")]) return false;
        NSError *err = nil;
        NSInteger style = isLight ? 1 : 2;
        return ((BOOL (*)(id, SEL, NSInteger, NSError **))objc_msgSend)(
            dev, sel_registerName("setUIInterfaceStyle:error:"), style, &err
        );
    }
}

bool ss_sim_get_screen_metrics(SSSimHandle *handle, double *widthPt, double *heightPt, double *scaleOut) {
    if (!handle || !widthPt || !heightPt || !scaleOut) return false;
    SSSimBox *box = (__bridge SSSimBox *)handle;
    if (atomic_load(&box->_closed)) return false;
    double scale = 0.0;
    double pxW = 0.0;
    double pxH = 0.0;
    @autoreleasepool {
        id dev = box->_device;
        if (dev && [dev respondsToSelector:sel_registerName("deviceType")]) {
            id devType = ((id (*)(id, SEL))objc_msgSend)(dev, sel_registerName("deviceType"));
            if (devType) {
                if ([devType respondsToSelector:sel_registerName("mainScreenScale")]) {
                    float s = ((float (*)(id, SEL))objc_msgSend)(devType, sel_registerName("mainScreenScale"));
                    if (s >= 1.0f && s <= 4.0f) scale = (double)s;
                }
                if ([devType respondsToSelector:sel_registerName("mainScreenSize")]) {
                    CGSize sz = ((CGSize (*)(id, SEL))objc_msgSend)(devType, sel_registerName("mainScreenSize"));
                    if (sz.width > 0 && sz.height > 0) {
                        pxW = (double)sz.width;
                        pxH = (double)sz.height;
                    }
                }
            }
        }
    }
    IOSurfaceRef surf = ss_sim_copy_current_surface(handle);
    if (surf) {
        size_t sw = IOSurfaceGetWidth(surf);
        size_t sh = IOSurfaceGetHeight(surf);
        CFRelease(surf);
        if (sw > 0 && sh > 0) {
            pxW = (double)sw;
            pxH = (double)sh;
        }
    }
    if (scale <= 0.0) {
        scale = (pxW >= 1000.0) ? 3.0 : 2.0;
    }
    if (pxW <= 0.0 || pxH <= 0.0) {
        *widthPt = 393.0;
        *heightPt = 852.0;
        *scaleOut = 3.0;
        return true;
    }
    *widthPt = round((pxW / scale) * 10.0) / 10.0;
    *heightPt = round((pxH / scale) * 10.0) / 10.0;
    *scaleOut = scale;
    return true;
}

bool ss_sim_copy_device_name(SSSimHandle *handle, char *buf, size_t bufSize) {
    if (!handle || !buf || bufSize == 0) return false;
    buf[0] = '\0';
    SSSimBox *box = (__bridge SSSimBox *)handle;
    if (atomic_load(&box->_closed) || !box->_device) return false;
    @autoreleasepool {
        id dev = box->_device;
        if (![dev respondsToSelector:sel_registerName("name")]) return false;
        NSString *name = ((id (*)(id, SEL))objc_msgSend)(dev, sel_registerName("name"));
        if (![name isKindOfClass:[NSString class]] || name.length == 0) return false;
        const char *utf8 = [name UTF8String];
        if (!utf8) return false;
        snprintf(buf, bufSize, "%s", utf8);
        return true;
    }
}

int32_t ss_sim_find_simulator_app_pid(void) {
    @autoreleasepool {
        NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
        for (NSRunningApplication *app in apps) {
            NSString *bid = app.bundleIdentifier;
            if (!bid) continue;
            if ([bid isEqualToString:@"com.apple.iphonesimulator"] ||
                [bid isEqualToString:@"com.apple.DeviceHub"]) {
                return (int32_t)app.processIdentifier;
            }
        }
        return 0;
    }
}

void ss_sim_close(SSSimHandle *handle) {
    if (!handle) return;
    SSSimBox *box = (SSSimBox *)CFBridgingRelease(handle);
    if (atomic_exchange(&box->_closed, true)) return;
    @autoreleasepool {
        if (box->_displayDesc) {
            id mainDesc = box->_displayDesc;
            if (box->_surfaceCbUUID &&
                [mainDesc respondsToSelector:sel_registerName("unregisterIOSurfacesChangeCallbackWithUUID:")]) {
                ((void (*)(id, SEL, id))objc_msgSend)(
                    mainDesc,
                    sel_registerName("unregisterIOSurfacesChangeCallbackWithUUID:"),
                    box->_surfaceCbUUID
                );
            }
            if (box->_damageCbUUID &&
                [mainDesc respondsToSelector:sel_registerName("unregisterDamageRectanglesCallbackWithUUID:")]) {
                ((void (*)(id, SEL, id))objc_msgSend)(
                    mainDesc,
                    sel_registerName("unregisterDamageRectanglesCallbackWithUUID:"),
                    box->_damageCbUUID
                );
            }
        }
        dispatch_sync(box->_surfaceLockQueue, ^{
            if (box->_currentSurfaceRef) {
                CFRelease(box->_currentSurfaceRef);
                box->_currentSurfaceRef = NULL;
            }
        });
        box->_surfaceCbUUID = nil;
        box->_damageCbUUID = nil;
        box->_hidClient = nil;
        box->_displayDesc = nil;
        box->_device = nil;
    }
}
