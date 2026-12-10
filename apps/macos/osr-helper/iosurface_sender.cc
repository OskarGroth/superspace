// Zero-copy N-API native addon for Electron OSR (`useSharedTexture: true`).
// Extracts Chromium's GPU IOSurfaceRef pointer from `textureInfo.handle.ioSurface`,
// wraps it in a capability-scoped Mach port via `IOSurfaceCreateMachPort`, and transmits
// it directly to Superspace Metal's Mach receive port with zero CPU pixel copies.

#include <node_api.h>
#include <IOSurface/IOSurfaceRef.h>
#include <mach/mach.h>
#include <servers/bootstrap.h>
#include <stdint.h>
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
} SuperspaceIOSurfaceSendMsg;
#pragma pack(pop)

static mach_port_t g_remote_port = MACH_PORT_NULL;
static uint8_t g_auth_token[16] = {0};

static bool parse_hex_16(const char *hex, uint8_t out[16]) {
    if (!hex || strlen(hex) < 32) return false;
    for (int i = 0; i < 16; i++) {
        char buf[3] = { hex[i * 2], hex[i * 2 + 1], 0 };
        char *end = nullptr;
        unsigned long v = strtoul(buf, &end, 16);
        if (!end || *end != '\0') return false;
        out[i] = (uint8_t)(v & 0xFF);
    }
    return true;
}

static napi_value Connect(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    napi_value result;
    if (argc < 2) {
        napi_get_boolean(env, false, &result);
        return result;
    }

    char service_name[256] = {0};
    size_t name_len = 0;
    napi_get_value_string_utf8(env, args[0], service_name, sizeof(service_name) - 1, &name_len);

    char token_hex[64] = {0};
    size_t tok_len = 0;
    napi_get_value_string_utf8(env, args[1], token_hex, sizeof(token_hex) - 1, &tok_len);

    if (!parse_hex_16(token_hex, g_auth_token)) {
        napi_get_boolean(env, false, &result);
        return result;
    }

    if (g_remote_port != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), g_remote_port);
        g_remote_port = MACH_PORT_NULL;
    }

    kern_return_t kr = bootstrap_look_up(bootstrap_port, service_name, &g_remote_port);
    napi_get_boolean(env, kr == KERN_SUCCESS && g_remote_port != MACH_PORT_NULL, &result);
    return result;
}

static napi_value SendSurface(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    napi_value result;
    if (argc < 4 || g_remote_port == MACH_PORT_NULL) {
        napi_get_boolean(env, false, &result);
        return result;
    }

    void *buf_data = nullptr;
    size_t buf_len = 0;
    if (napi_get_buffer_info(env, args[0], &buf_data, &buf_len) != napi_ok ||
        !buf_data || buf_len < sizeof(IOSurfaceRef)) {
        napi_get_boolean(env, false, &result);
        return result;
    }

    IOSurfaceRef surface = nullptr;
    memcpy(&surface, buf_data, sizeof(IOSurfaceRef));
    if (!surface) {
        napi_get_boolean(env, false, &result);
        return result;
    }

    uint32_t width = 0;
    uint32_t height = 0;
    double gen_d = 0;
    napi_get_value_uint32(env, args[1], &width);
    napi_get_value_uint32(env, args[2], &height);
    napi_get_value_double(env, args[3], &gen_d);

    mach_port_t surf_port = IOSurfaceCreateMachPort(surface);
    if (surf_port == MACH_PORT_NULL) {
        napi_get_boolean(env, false, &result);
        return result;
    }

    SuperspaceIOSurfaceSendMsg msg;
    memset(&msg, 0, sizeof(msg));
    msg.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0) | MACH_MSGH_BITS_COMPLEX;
    msg.header.msgh_size = (mach_msg_size_t)sizeof(msg);
    msg.header.msgh_remote_port = g_remote_port;
    msg.header.msgh_local_port = MACH_PORT_NULL;
    msg.header.msgh_id = SUPERSPACE_IOSURFACE_MSG_ID;

    msg.body.msgh_descriptor_count = 1;
    msg.surface_port.name = surf_port;
    msg.surface_port.disposition = MACH_MSG_TYPE_MOVE_SEND;
    msg.surface_port.type = MACH_MSG_PORT_DESCRIPTOR;

    memcpy(msg.token, g_auth_token, 16);
    msg.width = width;
    msg.height = height;
    msg.generation = (uint64_t)gen_d;

    kern_return_t kr = mach_msg(
        &msg.header,
        MACH_SEND_MSG | MACH_SEND_TIMEOUT,
        msg.header.msgh_size,
        0,
        MACH_PORT_NULL,
        100, // 100ms timeout prevents stalling Chromium's compositor
        MACH_PORT_NULL
    );

    if (kr != KERN_SUCCESS) {
        if (kr == MACH_SEND_TIMED_OUT || kr == MACH_SEND_INTERRUPTED) {
            // Kernel pseudo-received the message; release remote copy + surface send rights cleanly
            mach_msg_destroy(&msg.header);
        } else {
            // MOVE_SEND failed to consume surf_port -> release it cleanly
            mach_port_deallocate(mach_task_self(), surf_port);
        }
        napi_get_boolean(env, false, &result);
        return result;
    }

    napi_get_boolean(env, true, &result);
    return result;
}

static napi_value Init(napi_env env, napi_value exports) {
    napi_value fn_connect, fn_send;
    napi_create_function(env, "connect", NAPI_AUTO_LENGTH, Connect, nullptr, &fn_connect);
    napi_create_function(env, "sendSurface", NAPI_AUTO_LENGTH, SendSurface, nullptr, &fn_send);
    napi_set_named_property(env, exports, "connect", fn_connect);
    napi_set_named_property(env, exports, "sendSurface", fn_send);
    return exports;
}

NAPI_MODULE(NODE_GYP_MODULE_NAME, Init)
