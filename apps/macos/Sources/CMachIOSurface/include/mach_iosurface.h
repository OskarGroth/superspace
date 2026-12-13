#ifndef SUPERSPACE_MACH_IOSURFACE_H
#define SUPERSPACE_MACH_IOSURFACE_H

#include <stdint.h>
#include <stdbool.h>
#include <IOSurface/IOSurfaceRef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SuperspaceMachReceiver SuperspaceMachReceiver;

typedef struct {
    IOSurfaceRef _Nullable surface; // Retained CF object; caller must CFRelease when done (or bridge via takeRetainedValue)
    uint32_t width;
    uint32_t height;
    uint64_t generation;
} SuperspaceReceivedSurface;

/// Creates a Mach receive port and registers it under `service_name` with a required 16-byte `auth_token`.
SuperspaceMachReceiver * _Nullable superspace_mach_receiver_create(
    const char * _Nonnull service_name,
    const uint8_t * _Nonnull auth_token_16
);

/// Blocks up to `timeout_ms` waiting for a zero-copy IOSurface Mach port message.
/// Returns 1 if a valid surface was received, 0 on timeout, -1 on error/closed.
int superspace_mach_receiver_recv(
    SuperspaceMachReceiver * _Nonnull receiver,
    uint32_t timeout_ms,
    SuperspaceReceivedSurface * _Nonnull out_surface
);

/// Closes the receive port (immediately unblocking any `mach_msg` call) WITHOUT freeing `receiver`.
void superspace_mach_receiver_close(SuperspaceMachReceiver * _Nullable receiver);

/// Closes the receive port (if still open) and frees receiver state.
void superspace_mach_receiver_destroy(SuperspaceMachReceiver * _Nullable receiver);

/// Sends a zero-copy IOSurface Mach port to a named `SuperspaceMachReceiver` with a 16-byte `auth_token`.
/// Returns 0 on success, negative errno/kern_return on failure.
int superspace_mach_sender_send(
    const char * _Nonnull service_name,
    const uint8_t * _Nonnull auth_token_16,
    IOSurfaceRef _Nonnull surface,
    uint32_t width,
    uint32_t height,
    uint64_t generation
);

#ifdef __cplusplus
}
#endif

#endif
