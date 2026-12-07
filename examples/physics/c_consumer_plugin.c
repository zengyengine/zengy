/**
 * @file c_consumer_plugin.c
 * @brief C11 dynamic gameplay plugin consuming physics via `engine.physics.c_api/2`.
 *
 * Resolves `ZengyPhysicsApi` in `start()`, issues a downward raycast and a sphere
 * overlap query, applies an upward impulse to the raycast hit entity, and posts
 * an event via `engine.events/1` with the hit entity.
 */

#include "engine_extension.h"
#include "zengy_physics.h"

#include <stdlib.h>
#include <string.h>

typedef struct PhysicsConsumerState {
    const AEHostApi *host;
    const ZengyPhysicsApi *physics_api;
    const AEEventsApiV1 *events_api;
    uint64_t last_hit_entity;
    uint32_t overlap_count;
    uint32_t magic;
} PhysicsConsumerState;

static void log_msg(const AEHostApi *host, uint32_t level, const char *msg) {
    if (host && host->log) {
        AEStringView sv = { msg, strlen(msg) };
        host->log(host->host_context, level, sv);
    }
}

static AEStatus plugin_load(const AEHostApi *host, void **out_state) {
    if (!host || !out_state) {
        return AE_ERROR;
    }
    if (host->struct_size < sizeof(AEHostApi) || host->abi_major != AE_ABI_MAJOR) {
        return AE_UNSUPPORTED_ABI;
    }
    PhysicsConsumerState *state = (PhysicsConsumerState *)calloc(1, sizeof(PhysicsConsumerState));
    if (!state) {
        return AE_ERROR;
    }
    state->host = host;
    state->magic = 0x50434E53u; /* "PCNS" */
    *out_state = state;
    log_msg(host, 1, "c-physics-consumer: loaded");
    return AE_OK;
}

static AEStatus plugin_start(void *raw_state) {
    PhysicsConsumerState *state = (PhysicsConsumerState *)raw_state;
    if (!state || state->magic != 0x50434E53u) {
        return AE_INVALID_HANDLE;
    }
    if (!state->host || !state->host->get_service) {
        return AE_ERROR;
    }

    const void *svc_api = NULL;
    uint32_t svc_size = 0;

    AEStringView phys_id = { ZENGY_PHYSICS_C_API_CAPABILITY, 20 };
    if (state->host->get_service(
            state->host->host_context,
            phys_id,
            ZENGY_PHYSICS_C_API_ABI_VERSION,
            &svc_api,
            &svc_size) != AE_OK ||
        !svc_api ||
        svc_size < sizeof(ZengyPhysicsApi)) {
        return AE_MISSING_SERVICE;
    }

    const ZengyPhysicsApi *phys = (const ZengyPhysicsApi *)svc_api;
    if (phys->abi_version != ZENGY_PHYSICS_C_API_ABI_VERSION ||
        phys->struct_size < sizeof(ZengyPhysicsApi) ||
        !phys->raycast ||
        !phys->overlap_sphere ||
        !phys->apply_impulse) {
        return AE_UNSUPPORTED_ABI;
    }
    state->physics_api = phys;

    /* Issue a downward raycast from (0, 10, 0). */
    ZengyPhysicsRaycastDesc ray = {
        .origin = { 0.0f, 10.0f, 0.0f },
        .direction = { 0.0f, -1.0f, 0.0f },
        .max_distance = 20.0f,
        .exclude_entity = 0,
        .exclude_collider = 0,
        .has_exclude = 0,
        .has_exclude_collider = 0,
        .include_sensors = 0,
        .include_dynamic = 1,
        .include_static = 1,
        .include_kinematic = 1,
        .reserved = { 0, 0 },
        .layers = 0xFFFFFFFFu
    };
    ZengyPhysicsRaycastHit hit;
    memset(&hit, 0, sizeof(hit));
    if (phys->raycast(phys->context, &ray, &hit) == ZENGY_PHYSICS_OK) {
        state->last_hit_entity = hit.entity;
        ZengyPhysicsTransform xf;
        memset(&xf, 0, sizeof(xf));
        (void)phys->get_pose(phys->context, hit.entity, &xf);

        const float impulse[3] = { 0.0f, 12.0f, 0.0f };
        const float ang_impulse[3] = { 0.0f, 0.0f, 0.0f };
        (void)phys->apply_impulse(phys->context, hit.entity, impulse, ang_impulse);
    }

    /* Issue an overlap_sphere query around (0, 1, 0). */
    const float center[3] = { 0.0f, 1.0f, 0.0f };
    ZengyPhysicsOverlapFilter filter = {
        .exclude_entity = 0,
        .exclude_collider = 0,
        .has_exclude = 0,
        .has_exclude_collider = 0,
        .include_sensors = 0,
        .include_dynamic = 1,
        .include_static = 1,
        .include_kinematic = 1,
        .reserved = { 0, 0 },
        .layers = 0xFFFFFFFFu
    };
    ZengyPhysicsOverlapHit ov_hits[16];
    size_t ov_count = 0;
    bool ov_trunc = false;
    if (phys->overlap_sphere(phys->context, center, 5.0f, &filter, ov_hits, 16, &ov_count, &ov_trunc) == ZENGY_PHYSICS_OK) {
        state->overlap_count = (uint32_t)ov_count;
    }

    /* Notify Zig host via engine.events/1 if available. */
    AEStringView ev_id = { "engine.events", 13 };
    if (state->host->get_service(state->host->host_context, ev_id, 1, &svc_api, &svc_size) == AE_OK &&
        svc_api && svc_size >= sizeof(AEEventsApiV1)) {
        const AEEventsApiV1 *ev = (const AEEventsApiV1 *)svc_api;
        if (ev->abi_major == AE_ABI_MAJOR && ev->post) {
            state->events_api = ev;
            AEStringView name = { "c_physics_consumer.queried", 26 };
            AEStringView payload = { state->last_hit_entity != 0 ? "hit" : "miss", state->last_hit_entity != 0 ? 3 : 4 };
            (void)ev->post(ev->events_context, name, payload, state->last_hit_entity);
        }
    }

    log_msg(state->host, 1, "c-physics-consumer: started");
    return AE_OK;
}

static void plugin_stop(void *raw_state) {
    PhysicsConsumerState *state = (PhysicsConsumerState *)raw_state;
    if (!state || state->magic != 0x50434E53u) {
        return;
    }
    log_msg(state->host, 1, "c-physics-consumer: stopped");
}

static void plugin_unload(void *raw_state) {
    PhysicsConsumerState *state = (PhysicsConsumerState *)raw_state;
    if (!state || state->magic != 0x50434E53u) {
        return;
    }
    state->magic = 0;
    free(state);
}

static const AEPluginApi g_plugin_api = {
    sizeof(AEPluginApi),
    AE_ABI_MAJOR,
    AE_ABI_MINOR,
    { "community.example.c_physics_consumer", 36 },
    plugin_load,
    plugin_start,
    plugin_stop,
    plugin_unload
};

const AEPluginApi *ae_plugin_entry(void) {
    return &g_plugin_api;
}
