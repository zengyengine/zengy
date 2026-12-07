/**
 * @file physics_backend.h
 * @brief C11 backend vtable and attachment slot (`engine.physics.backend/6`).
 *
 * Dynamic physics backend plugins resolve `engine.physics.backend` (major version 6),
 * validate `ZengyPhysicsSlot`, and attach a `ZengyPhysicsBackend` vtable via `attach_fn`.
 */

#ifndef ZENGY_PHYSICS_BACKEND_H
#define ZENGY_PHYSICS_BACKEND_H

#include "physics_types.h"

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Backend vtable implemented by a dynamic physics plugin (ABI v5).
 * `create_body`, `destroy_body`, `set_pose`, `get_pose`, and `step` are mandatory.
 */
typedef struct ZengyPhysicsBackend {
    uint32_t abi_version;
    uint32_t struct_size;
    uint64_t (*get_capabilities)(void *ctx);
    int32_t (*create_body)(void *ctx, const ZengyPhysicsBodyDesc *desc, uint64_t *out_id);
    void (*destroy_body)(void *ctx, uint64_t body_id);
    void (*update_body)(void *ctx, uint64_t body_id, const ZengyPhysicsBodyUpdate *update);
    int32_t (*create_collider)(void *ctx, uint64_t body_id, const ZengyPhysicsColliderDesc *desc, uint64_t *out_id);
    void (*destroy_collider)(void *ctx, uint64_t collider_id);
    int32_t (*update_collider)(void *ctx, uint64_t collider_id, const ZengyPhysicsColliderUpdate *update);
    int32_t (*create_shape)(void *ctx, const ZengyPhysicsShapeAssetDesc *desc, uint64_t *out_id);
    void (*destroy_shape)(void *ctx, uint64_t shape_id);
    void (*set_pose)(void *ctx, uint64_t body_id, const ZengyPhysicsTransform *xf);
    void (*set_kinematic_target)(void *ctx, uint64_t body_id, const ZengyPhysicsTransform *xf, float dt);
    bool (*get_pose)(void *ctx, uint64_t body_id, ZengyPhysicsTransform *out);
    void (*set_velocity)(void *ctx, uint64_t body_id, const ZengyPhysicsVelocity *vel);
    bool (*get_velocity)(void *ctx, uint64_t body_id, ZengyPhysicsVelocity *out);
    void (*apply_force)(void *ctx, uint64_t body_id, const float force[3], const float torque[3]);
    void (*apply_impulse)(void *ctx, uint64_t body_id, const float impulse[3], const float angular_impulse[3]);
    void (*apply_force_at_point)(void *ctx, uint64_t body_id, const float force[3], const float point[3]);
    void (*apply_impulse_at_point)(void *ctx, uint64_t body_id, const float impulse[3], const float point[3]);
    void (*apply_torque)(void *ctx, uint64_t body_id, const float torque[3]);
    bool (*get_point_velocity)(void *ctx, uint64_t body_id, const float point[3], float out_vel[3]);
    void (*set_mass_properties)(void *ctx, uint64_t body_id, const ZengyPhysicsMassProperties *mass_props);
    void (*sleep)(void *ctx, uint64_t body_id);
    void (*wake_up)(void *ctx, uint64_t body_id);
    bool (*is_sleeping)(void *ctx, uint64_t body_id, bool *out_sleeping);
    bool (*get_body_bounds)(void *ctx, uint64_t body_id, ZengyPhysicsAabb *out_aabb);
    void (*set_body_enabled)(void *ctx, uint64_t body_id, bool enabled);
    bool (*get_body_state)(void *ctx, uint64_t body_id, ZengyPhysicsBodyState *out_state);
    int32_t (*step)(void *ctx, float dt, const float gravity[3]);
    bool (*raycast)(void *ctx, const ZengyPhysicsRaycastDesc *desc, ZengyPhysicsRaycastHit *out);
    int32_t (*raycast_all)(
        void *ctx,
        const ZengyPhysicsRaycastDesc *desc,
        ZengyPhysicsRaycastHit *out_hits,
        size_t out_cap,
        size_t *out_count,
        bool *out_truncated
    );
    bool (*shape_cast)(void *ctx, const ZengyPhysicsShapeCastDesc *desc, ZengyPhysicsShapeCastHit *out);
    int32_t (*shape_cast_all)(
        void *ctx,
        const ZengyPhysicsShapeCastDesc *desc,
        ZengyPhysicsShapeCastHit *out_hits,
        size_t out_cap,
        size_t *out_count,
        bool *out_truncated
    );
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
    int32_t (*overlap_box)(
        void *ctx,
        const float center[3],
        const float half_extents[3],
        const float rotation[4],
        const ZengyPhysicsOverlapFilter *filter,
        ZengyPhysicsOverlapHit *out_hits,
        size_t out_cap,
        size_t *out_count,
        bool *out_truncated
    );
    int32_t (*overlap_capsule)(
        void *ctx,
        const float center[3],
        float radius,
        float half_height,
        const float rotation[4],
        const ZengyPhysicsOverlapFilter *filter,
        ZengyPhysicsOverlapHit *out_hits,
        size_t out_cap,
        size_t *out_count,
        bool *out_truncated
    );
    int32_t (*overlap_shape)(
        void *ctx,
        const ZengyPhysicsOverlapShapeDesc *desc,
        ZengyPhysicsOverlapHit *out_hits,
        size_t out_cap,
        size_t *out_count,
        bool *out_truncated
    );
    bool (*closest_point)(
        void *ctx,
        const float point[3],
        float max_distance,
        const ZengyPhysicsOverlapFilter *filter,
        ZengyPhysicsClosestPointResult *out
    );
    bool (*intersects)(
        void *ctx,
        const ZengyPhysicsShapeDesc *shape,
        const ZengyPhysicsTransform *transform,
        const ZengyPhysicsOverlapFilter *filter
    );
    int32_t (*create_joint)(
        void *ctx,
        uint64_t body_a_id,
        uint64_t body_b_id,
        const ZengyPhysicsJointDesc *desc,
        uint64_t *out_id
    );
    void (*destroy_joint)(void *ctx, uint64_t joint_id);
    int32_t (*update_joint)(void *ctx, uint64_t joint_id, const ZengyPhysicsJointDesc *desc);
    bool (*is_joint_broken)(void *ctx, uint64_t joint_id, bool *out_broken);
    size_t (*drain_events)(void *ctx, ZengyPhysicsCollisionEvent *out_events, size_t out_cap);
    size_t (*clear_events)(void *ctx);
    size_t (*debug_draw)(void *ctx, ZengyPhysicsDebugLine *out_lines, size_t out_cap);
    void (*set_hooks)(void *ctx, const ZengyPhysicsHooks *hooks);
} ZengyPhysicsBackend;

/**
 * Host-controlled attachment point registered under `engine.physics.backend/6`.
 */
typedef struct ZengyPhysicsSlot {
    uint32_t abi_version;
    uint32_t struct_size;
    uint64_t owner_id;
    const ZengyPhysicsBackend *vtable;
    void *ctx;
    void *host_ctx;
    int32_t (*attach_fn)(void *host_ctx, uint64_t owner_id, const ZengyPhysicsBackend *vt, void *ctx);
    int32_t (*detach_fn)(void *host_ctx, uint64_t owner_id);
    ZengyPhysicsConfig config;
} ZengyPhysicsSlot;

#ifdef __cplusplus
}
#endif

#endif /* ZENGY_PHYSICS_BACKEND_H */
