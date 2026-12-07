/**
 * @file dynamic_backend.c
 * @brief Minimal C11 dynamic physics backend template (`ae_plugin_entry` + `engine.physics.backend/6`).
 *
 * Demonstrates how an external shared library (.so, .dylib, .dll) attaches a
 * custom physics solver to `PhysicsService` via `ZengyPhysicsSlot` and `ZengyPhysicsBackend`.
 */

#include "engine_extension.h"
#include "zengy_physics.h"

#include <stdlib.h>
#include <string.h>

#define TEMPLATE_BACKEND_OWNER_ID UINT64_C(0x5A50485953544D50)
#define TEMPLATE_MAX_BODIES 256

typedef struct TemplateBody {
    uint8_t active;
    uint8_t body_type;
    float mass;
    float gravity_scale;
    ZengyPhysicsTransform pose;
    ZengyPhysicsVelocity velocity;
} TemplateBody;

typedef struct DynamicBackendState {
    const AEHostApi *host;
    const ZengyPhysicsSlot *slot;
    uint64_t next_id;
    TemplateBody bodies[TEMPLATE_MAX_BODIES];
    uint8_t attached;
} DynamicBackendState;

static uint64_t backend_get_capabilities(void *ctx) {
    (void)ctx;
    return ZENGY_PHYSICS_CAP_RIGID_BODIES;
}

static int32_t backend_create_body(void *ctx, const ZengyPhysicsBodyDesc *desc, uint64_t *out_id) {
    DynamicBackendState *state = (DynamicBackendState *)ctx;
    if (!state || !desc || !out_id) {
        return ZENGY_PHYSICS_FAILED;
    }
    for (size_t i = 0; i < TEMPLATE_MAX_BODIES; ++i) {
        if (!state->bodies[i].active) {
            state->bodies[i].active = 1;
            state->bodies[i].body_type = desc->body_type;
            state->bodies[i].mass = (desc->mass > 0.0f) ? desc->mass : 1.0f;
            state->bodies[i].gravity_scale = desc->gravity_scale;
            state->bodies[i].pose = desc->pose;
            memset(&state->bodies[i].velocity, 0, sizeof(ZengyPhysicsVelocity));
            *out_id = (uint64_t)(i + 1);
            return ZENGY_PHYSICS_OK;
        }
    }
    return ZENGY_PHYSICS_FAILED;
}

static void backend_destroy_body(void *ctx, uint64_t body_id) {
    DynamicBackendState *state = (DynamicBackendState *)ctx;
    if (!state || body_id == 0 || body_id > TEMPLATE_MAX_BODIES) {
        return;
    }
    state->bodies[body_id - 1].active = 0;
}

static void backend_set_pose(void *ctx, uint64_t body_id, const ZengyPhysicsTransform *xf) {
    DynamicBackendState *state = (DynamicBackendState *)ctx;
    if (!state || !xf || body_id == 0 || body_id > TEMPLATE_MAX_BODIES) {
        return;
    }
    if (state->bodies[body_id - 1].active) {
        state->bodies[body_id - 1].pose = *xf;
    }
}

static bool backend_get_pose(void *ctx, uint64_t body_id, ZengyPhysicsTransform *out) {
    DynamicBackendState *state = (DynamicBackendState *)ctx;
    if (!state || !out || body_id == 0 || body_id > TEMPLATE_MAX_BODIES) {
        return false;
    }
    if (!state->bodies[body_id - 1].active) {
        return false;
    }
    *out = state->bodies[body_id - 1].pose;
    return true;
}

static void backend_set_velocity(void *ctx, uint64_t body_id, const ZengyPhysicsVelocity *vel) {
    DynamicBackendState *state = (DynamicBackendState *)ctx;
    if (!state || !vel || body_id == 0 || body_id > TEMPLATE_MAX_BODIES) {
        return;
    }
    if (state->bodies[body_id - 1].active) {
        state->bodies[body_id - 1].velocity = *vel;
    }
}

static bool backend_get_velocity(void *ctx, uint64_t body_id, ZengyPhysicsVelocity *out) {
    DynamicBackendState *state = (DynamicBackendState *)ctx;
    if (!state || !out || body_id == 0 || body_id > TEMPLATE_MAX_BODIES) {
        return false;
    }
    if (!state->bodies[body_id - 1].active) {
        return false;
    }
    *out = state->bodies[body_id - 1].velocity;
    return true;
}

static int32_t backend_step(void *ctx, float dt, const float gravity[3]) {
    DynamicBackendState *state = (DynamicBackendState *)ctx;
    if (!state || !gravity) {
        return ZENGY_PHYSICS_FAILED;
    }
    for (size_t i = 0; i < TEMPLATE_MAX_BODIES; ++i) {
        TemplateBody *b = &state->bodies[i];
        if (!b->active || b->body_type != ZENGY_PHYSICS_BODY_DYNAMIC) {
            continue;
        }
        b->velocity.linear[0] += gravity[0] * b->gravity_scale * dt;
        b->velocity.linear[1] += gravity[1] * b->gravity_scale * dt;
        b->velocity.linear[2] += gravity[2] * b->gravity_scale * dt;
        b->pose.pos[0] += b->velocity.linear[0] * dt;
        b->pose.pos[1] += b->velocity.linear[1] * dt;
        b->pose.pos[2] += b->velocity.linear[2] * dt;
    }
    return ZENGY_PHYSICS_OK;
}

static const ZengyPhysicsBackend g_backend_vtable = {
    .abi_version = ZENGY_PHYSICS_BACKEND_ABI_VERSION,
    .struct_size = (uint32_t)sizeof(ZengyPhysicsBackend),
    .get_capabilities = backend_get_capabilities,
    .create_body = backend_create_body,
    .destroy_body = backend_destroy_body,
    .set_pose = backend_set_pose,
    .get_pose = backend_get_pose,
    .set_velocity = backend_set_velocity,
    .get_velocity = backend_get_velocity,
    .step = backend_step
};

static AEStatus plugin_load(const AEHostApi *host, void **out_state) {
    if (!host || !out_state) {
        return AE_ERROR;
    }
    if (host->struct_size < sizeof(AEHostApi) || host->abi_major != AE_ABI_MAJOR) {
        return AE_UNSUPPORTED_ABI;
    }
    DynamicBackendState *state = (DynamicBackendState *)calloc(1, sizeof(DynamicBackendState));
    if (!state) {
        return AE_ERROR;
    }
    state->host = host;
    state->next_id = 1;
    *out_state = state;
    return AE_OK;
}

static AEStatus plugin_start(void *raw_state) {
    DynamicBackendState *state = (DynamicBackendState *)raw_state;
    if (!state || !state->host || !state->host->get_service) {
        return AE_ERROR;
    }

    const void *svc_api = NULL;
    uint32_t svc_size = 0;
    AEStringView cap = { ZENGY_PHYSICS_BACKEND_CAPABILITY, 22 };
    AEStatus st = state->host->get_service(
        state->host->host_context,
        cap,
        ZENGY_PHYSICS_BACKEND_ABI_VERSION,
        &svc_api,
        &svc_size
    );
    if (st != AE_OK || !svc_api || svc_size < sizeof(ZengyPhysicsSlot)) {
        return AE_MISSING_SERVICE;
    }

    const ZengyPhysicsSlot *slot = (const ZengyPhysicsSlot *)svc_api;
    if (slot->abi_version != ZENGY_PHYSICS_BACKEND_ABI_VERSION ||
        slot->struct_size != sizeof(ZengyPhysicsSlot) ||
        !slot->attach_fn ||
        !slot->host_ctx) {
        return AE_UNSUPPORTED_ABI;
    }

    int32_t rc = slot->attach_fn(
        slot->host_ctx,
        TEMPLATE_BACKEND_OWNER_ID,
        &g_backend_vtable,
        state
    );
    if (rc != ZENGY_PHYSICS_OK) {
        return AE_ERROR;
    }
    state->slot = slot;
    state->attached = 1;
    return AE_OK;
}

static void plugin_stop(void *raw_state) {
    DynamicBackendState *state = (DynamicBackendState *)raw_state;
    if (!state || !state->attached || !state->slot || !state->slot->detach_fn || !state->slot->host_ctx) {
        return;
    }
    state->slot->detach_fn(state->slot->host_ctx, TEMPLATE_BACKEND_OWNER_ID);
    state->attached = 0;
}

static void plugin_unload(void *raw_state) {
    free(raw_state);
}

static const AEPluginApi g_plugin_api = {
    sizeof(AEPluginApi),
    AE_ABI_MAJOR,
    AE_ABI_MINOR,
    { "community.template.dynamic_physics_backend", 42 },
    plugin_load,
    plugin_start,
    plugin_stop,
    plugin_unload
};

const AEPluginApi *ae_plugin_entry(void) {
    return &g_plugin_api;
}
