/**
 * @file physics_api.h
 * @brief C11 gameplay consumer API (`engine.physics.c_api/2`).
 *
 * External C/C++/Rust gameplay plugins resolve `engine.physics.c_api` (major version 2)
 * via `AEHostApi.get_service` to issue spatial queries, apply impulses/forces, and
 * read/write body poses, velocities, and sleep state without panicking across the ABI.
 */

#ifndef ZENGY_PHYSICS_API_H
#define ZENGY_PHYSICS_API_H

#include "physics_types.h"

#ifdef __cplusplus
extern "C" {
#endif

/**
 * C-ABI consumer API exposed as `engine.physics.c_api/2`.
 */
typedef struct ZengyPhysicsApi {
    uint32_t abi_version;
    uint32_t struct_size;
    void *context;
    int32_t (*raycast)(void *ctx, const ZengyPhysicsRaycastDesc *desc, ZengyPhysicsRaycastHit *out);
    int32_t (*raycast_all)(
        void *ctx,
        const ZengyPhysicsRaycastDesc *desc,
        ZengyPhysicsRaycastHit *out_hits,
        size_t out_cap,
        size_t *out_count,
        bool *out_truncated
    );
    int32_t (*shape_cast)(void *ctx, const ZengyPhysicsShapeCastDesc *desc, ZengyPhysicsShapeCastHit *out);
    int32_t (*overlap_sphere)(
        void *ctx,
        const float center[3],
        float radius,
        const ZengyPhysicsOverlapFilter *filter,
        ZengyPhysicsOverlapHit *out_hits,
        size_t out_cap,
        size_t *out_count,
        bool *out_truncated
    );
    int32_t (*apply_impulse)(
        void *ctx,
        uint64_t entity,
        const float impulse[3],
        const float angular_impulse[3]
    );
    int32_t (*apply_impulse_at_point)(
        void *ctx,
        uint64_t entity,
        const float impulse[3],
        const float point[3]
    );
    int32_t (*apply_force)(
        void *ctx,
        uint64_t entity,
        const float force[3],
        const float torque[3]
    );
    int32_t (*apply_force_at_point)(
        void *ctx,
        uint64_t entity,
        const float force[3],
        const float point[3]
    );
    bool (*get_pose)(void *ctx, uint64_t entity, ZengyPhysicsTransform *out);
    int32_t (*set_pose)(void *ctx, uint64_t entity, const ZengyPhysicsTransform *xf);
    int32_t (*set_velocity)(void *ctx, uint64_t entity, const ZengyPhysicsVelocity *vel);
    bool (*get_velocity)(void *ctx, uint64_t entity, ZengyPhysicsVelocity *out);
    int32_t (*is_sleeping)(void *ctx, uint64_t entity, bool *out_sleeping);
    int32_t (*wake_up)(void *ctx, uint64_t entity);
    int32_t (*sleep)(void *ctx, uint64_t entity);
} ZengyPhysicsApi;

#ifdef __cplusplus
}
#endif

#endif /* ZENGY_PHYSICS_API_H */
