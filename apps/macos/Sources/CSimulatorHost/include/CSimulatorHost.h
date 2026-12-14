#ifndef CSIMULATOR_HOST_H
#define CSIMULATOR_HOST_H

#include <stdint.h>
#include <stdbool.h>
#include <IOSurface/IOSurfaceRef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SSSimHandle SSSimHandle;
typedef void (*SSSimFrameDirtyCallback)(void * _Nullable ctx);

/// Dynamically loads `CoreSimulator.framework` and `SimulatorKit.framework`, locates the simulator
/// matching `udid` (booting it headlessly if shutdown), attaches to its primary display IOSurface
/// (`displayClass == 0`), and opens an IndigoHID client for direct touch/scroll/key/button input.
/// On failure, writes a human-readable error message into `errBuf` and sets `*shouldFallbackScreenCapture`
/// if private framework symbols were unavailable on this Xcode version.
SSSimHandle * _Nullable ss_sim_open(
    const char * _Nonnull udid,
    const char * _Nonnull developerDir,
    SSSimFrameDirtyCallback _Nullable dirtyCallback,
    void * _Nullable dirtyContext,
    char * _Nonnull errBuf,
    size_t errBufSize,
    bool * _Nonnull shouldFallbackScreenCapture
);

/// Extended open supporting attach-only mode (`allowBoot == false` fails closed if the simulator is not already booted).
SSSimHandle * _Nullable ss_sim_open_with_options(
    const char * _Nonnull udid,
    const char * _Nonnull developerDir,
    bool allowBoot,
    SSSimFrameDirtyCallback _Nullable dirtyCallback,
    void * _Nullable dirtyContext,
    char * _Nonnull errBuf,
    size_t errBufSize,
    bool * _Nonnull shouldFallbackScreenCapture
);

/// Returns a retained `IOSurfaceRef` for the simulator's current primary display framebuffer
/// (preferring `maskedFramebufferSurface` for native iPhone corners & Dynamic Island, falling back
/// to `framebufferSurface`). Caller must release with `CFRelease`.
IOSurfaceRef _Nullable ss_sim_copy_current_surface(SSSimHandle * _Nonnull handle);

/// Sends a normalized touch event (`normX`, `normY` in `0.0...1.0`, top-left origin) via IndigoHID.
/// `eventKind`: 1 = leftMouseDown, 2 = leftMouseUp, 6 = leftMouseDragged.
bool ss_sim_send_touch(SSSimHandle * _Nonnull handle, double normX, double normY, uint32_t nsEventType);

/// Sends a scroll event via IndigoHID.
bool ss_sim_send_scroll(SSSimHandle * _Nonnull handle, double dx, double dy);

/// Sends a keyboard key press + release via IndigoHID (`IndigoHIDMessageForKeyboardNSEvent`).
bool ss_sim_send_key(SSSimHandle * _Nonnull handle, const char * _Nonnull chars, uint16_t keyCode, uint64_t modifiers);

/// Sends a hardware button press (`"home"`, `"lock"`, `"volumeUp"`, `"volumeDown"`) via IndigoHID.
bool ss_sim_send_button(SSSimHandle * _Nonnull handle, const char * _Nonnull buttonName);

/// Updates simulator UI appearance (`isLight == true` -> Light, `false` -> Dark) directly via CoreSimulator XPC.
bool ss_sim_set_appearance(SSSimHandle * _Nonnull handle, bool isLight);

/// Queries logical screen dimensions in points and scale factor for the attached simulator.
/// Falls back to the current IOSurface dimensions when deviceType metrics are unavailable.
bool ss_sim_get_screen_metrics(
    SSSimHandle * _Nonnull handle,
    double * _Nonnull widthPt,
    double * _Nonnull heightPt,
    double * _Nonnull scale
);

/// Copies the CoreSimulator device name (e.g. "iPhone 16 Pro") into `buf` (NUL-terminated).
bool ss_sim_copy_device_name(SSSimHandle * _Nonnull handle, char * _Nonnull buf, size_t bufSize);

/// Returns the PID of a running Simulator.app / DeviceHub.app process, or 0 if running purely headless.
int32_t ss_sim_find_simulator_app_pid(void);

/// Unregisters display callbacks and releases all CoreSimulator / SimulatorKit handles cleanly.
void ss_sim_close(SSSimHandle * _Nullable handle);

#ifdef __cplusplus
}
#endif

#endif
