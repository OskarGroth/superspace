#include "mach_iosurface.h"
#include <mach/mach.h>
#include <servers/bootstrap.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#define SUPERSPACE_IOSURFACE_MSG_ID 0x5353494F // 'SSIO'

#pragma pack(push, 4)
typedef struct {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t surface_port;
    uint8_t token[16];
    uint32_t width;
    uint32_t height;
    uint64_t generation;
    mach_msg_trailer_t trailer;
} SuperspaceIOSurfaceRecvMsg;
#pragma pack(pop)

struct SuperspaceMachReceiver {
    _Atomic mach_port_t port;
    uint8_t token[16];
};

static bool ct_equal_16(const uint8_t a[16], const uint8_t b[16]) {
    uint8_t diff = 0;
    for (int i = 0; i < 16; i++) {
        diff |= (a[i] ^ b[i]);
    }
    return diff == 0;
}

SuperspaceMachReceiver *superspace_mach_receiver_create(
    const char *service_name,
    const uint8_t *auth_token_16
) {
    if (!service_name || !auth_token_16) return NULL;

    mach_port_t recv_port = MACH_PORT_NULL;
    kern_return_t kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &recv_port);
    if (kr != KERN_SUCCESS) return NULL;

    kr = mach_port_insert_right(mach_task_self(), recv_port, recv_port, MACH_MSG_TYPE_MAKE_SEND);
    if (kr != KERN_SUCCESS) {
        mach_port_destruct(mach_task_self(), recv_port, 0, 0);
        return NULL;
    }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    kr = bootstrap_register(bootstrap_port, (char *)service_name, recv_port);
#pragma clang diagnostic pop
    if (kr != KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), recv_port);
        mach_port_destruct(mach_task_self(), recv_port, 0, 0);
        return NULL;
    }

    SuperspaceMachReceiver *r = (SuperspaceMachReceiver *)calloc(1, sizeof(SuperspaceMachReceiver));
    if (!r) {
        mach_port_deallocate(mach_task_self(), recv_port);
        mach_port_destruct(mach_task_self(), recv_port, 0, 0);
        return NULL;
    }
    atomic_init(&r->port, recv_port);
    memcpy(r->token, auth_token_16, 16);
    return r;
}

int superspace_mach_receiver_recv(
    SuperspaceMachReceiver *receiver,
    uint32_t timeout_ms,
    SuperspaceReceivedSurface *out_surface
) {
    if (!receiver || !out_surface) return -1;
    mach_port_t port = atomic_load(&receiver->port);
    if (port == MACH_PORT_NULL) return -1;

    SuperspaceIOSurfaceRecvMsg msg;
    memset(&msg, 0, sizeof(msg));

    mach_msg_option_t opts = MACH_RCV_MSG | MACH_RCV_INTERRUPT;
    if (timeout_ms > 0) {
        opts |= MACH_RCV_TIMEOUT;
    }

    kern_return_t kr = mach_msg(
        &msg.header,
        opts,
        0,
        (mach_msg_size_t)sizeof(msg),
        port,
        timeout_ms,
        MACH_PORT_NULL
    );

    if (kr == MACH_RCV_TIMED_OUT || kr == MACH_RCV_INTERRUPTED) {
        return 0;
    }
    if (kr != KERN_SUCCESS) {
        return -1;
    }

    bool valid_size = msg.header.msgh_size >= offsetof(SuperspaceIOSurfaceRecvMsg, trailer);
    bool has_valid_port = valid_size &&
                          (msg.header.msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0 &&
                          msg.body.msgh_descriptor_count == 1 &&
                          msg.surface_port.type == MACH_MSG_PORT_DESCRIPTOR &&
                          msg.surface_port.disposition == MACH_MSG_TYPE_PORT_SEND &&
                          msg.surface_port.name != MACH_PORT_NULL;

    if (!has_valid_port ||
        msg.header.msgh_id != SUPERSPACE_IOSURFACE_MSG_ID ||
        !ct_equal_16(msg.token, receiver->token)) {
        mach_msg_destroy(&msg.header);
        return 0;
    }

    if (msg.header.msgh_remote_port != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), msg.header.msgh_remote_port);
        msg.header.msgh_remote_port = MACH_PORT_NULL;
    }

    mach_port_t surf_port = msg.surface_port.name;
    IOSurfaceRef surface = IOSurfaceLookupFromMachPort(surf_port);
    mach_port_deallocate(mach_task_self(), surf_port);

    if (!surface) {
        return 0;
    }

    out_surface->surface = surface;
    out_surface->width = msg.width;
    out_surface->height = msg.height;
    out_surface->generation = msg.generation;
    return 1;
}

void superspace_mach_receiver_close(SuperspaceMachReceiver *receiver) {
    if (!receiver) return;
    mach_port_t p = atomic_exchange(&receiver->port, MACH_PORT_NULL);
    if (p != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), p);
        mach_port_destruct(mach_task_self(), p, 0, 0);
    }
}

void superspace_mach_receiver_destroy(SuperspaceMachReceiver *receiver) {
    if (!receiver) return;
    superspace_mach_receiver_close(receiver);
    free(receiver);
}

#pragma pack(push, 4)
typedef struct {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t surface_port;
    uint8_t token[16];
    uint32_t width;
    uint32_t height;
    uint64_t generation;
} SuperspaceIOSurfaceSendMsg;
#pragma pack(pop)

int superspace_mach_sender_send(
    const char *service_name,
    const uint8_t *auth_token_16,
    IOSurfaceRef surface,
    uint32_t width,
    uint32_t height,
    uint64_t generation
) {
    if (!service_name || !auth_token_16 || !surface) return -1;

    mach_port_t remote_port = MACH_PORT_NULL;
    kern_return_t kr = bootstrap_look_up(bootstrap_port, (char *)service_name, &remote_port);
    if (kr != KERN_SUCCESS || remote_port == MACH_PORT_NULL) {
        return -2;
    }

    mach_port_t surf_port = IOSurfaceCreateMachPort(surface);
    if (surf_port == MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), remote_port);
        return -3;
    }

    SuperspaceIOSurfaceSendMsg msg;
    memset(&msg, 0, sizeof(msg));
    msg.header.msgh_bits = MACH_MSGH_BITS_COMPLEX | MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
    msg.header.msgh_size = (mach_msg_size_t)sizeof(msg);
    msg.header.msgh_remote_port = remote_port;
    msg.header.msgh_local_port = MACH_PORT_NULL;
    msg.header.msgh_id = SUPERSPACE_IOSURFACE_MSG_ID;

    msg.body.msgh_descriptor_count = 1;
    msg.surface_port.name = surf_port;
    msg.surface_port.disposition = MACH_MSG_TYPE_MOVE_SEND;
    msg.surface_port.type = MACH_MSG_PORT_DESCRIPTOR;

    memcpy(msg.token, auth_token_16, 16);
    msg.width = width;
    msg.height = height;
    msg.generation = generation;

    kr = mach_msg(
        &msg.header,
        MACH_SEND_MSG | MACH_SEND_TIMEOUT,
        (mach_msg_size_t)sizeof(msg),
        0,
        MACH_PORT_NULL,
        250,
        MACH_PORT_NULL
    );

    if (kr != KERN_SUCCESS) {
        // On recoverable send failures, XNU runs pseudo-copyout converting header/descriptor rights
        // into MACH_MSG_TYPE_PORT_SEND. Destroy the returned message to release those rights,
        // otherwise deallocate surf_port directly (pre-copyin failure).
        if (kr == MACH_SEND_TIMED_OUT ||
            kr == MACH_SEND_INTERRUPTED ||
            kr == MACH_SEND_INVALID_DEST ||
            kr == MACH_SEND_NO_BUFFER) {
            mach_msg_destroy(&msg.header);
        } else {
            mach_port_deallocate(mach_task_self(), surf_port);
        }
    }
    mach_port_deallocate(mach_task_self(), remote_port);
    return (kr == KERN_SUCCESS) ? 0 : -4;
}
