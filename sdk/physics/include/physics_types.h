/**
 * @file physics_types.h
 * @brief Self-contained C11 value types, descriptors, and status codes for zengy physics ABI v6.
 *
 * All struct layouts match `src/physics/backend/cabi.zig` (ABI v6) and
 * `src/physics/capabilities.zig` bit-for-bit.
 */

#ifndef ZENGY_PHYSICS_TYPES_H
#define ZENGY_PHYSICS_TYPES_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/** Current major ABI version for `engine.physics.backend`. */
#define ZENGY_PHYSICS_BACKEND_ABI_VERSION 6u
/** Current major ABI version for `engine.physics.c_api`. */
#define ZENGY_PHYSICS_C_API_ABI_VERSION 2u

/** Capability identifier for the physics backend slot (`engine.physics.backend/6`). */
#define ZENGY_PHYSICS_BACKEND_CAPABILITY "engine.physics.backend"
/** Capability identifier for the C consumer API (`engine.physics.c_api/2`). */
#define ZENGY_PHYSICS_C_API_CAPABILITY "engine.physics.c_api"

/** Explicit status codes returned by physics C-ABI callbacks (`int32_t`). */
typedef int32_t ZengyPhysicsStatus;
enum {
    ZENGY_PHYSICS_OK = 0,
    ZENGY_PHYSICS_FAILED = 1,
    ZENGY_PHYSICS_UNSUPPORTED = 2,
    ZENGY_PHYSICS_INVALID_HANDLE = 3,
    ZENGY_PHYSICS_ALREADY_ATTACHED = 4,
    ZENGY_PHYSICS_INVALID_OWNER = 5,
    ZENGY_PHYSICS_INCOMPLETE_VTABLE = 6
};

/** Capability bit flags matching `BackendCapabilities` (`packed struct(u64)`). */
enum {
    ZENGY_PHYSICS_CAP_RIGID_BODIES               = (UINT64_C(1) << 0),
    ZENGY_PHYSICS_CAP_MULTIPLE_COLLIDERS         = (UINT64_C(1) << 1),
    ZENGY_PHYSICS_CAP_SENSORS                    = (UINT64_C(1) << 2),
    ZENGY_PHYSICS_CAP_SLEEPING                   = (UINT64_C(1) << 3),
    ZENGY_PHYSICS_CAP_CCD                        = (UINT64_C(1) << 4),
    ZENGY_PHYSICS_CAP_RAYCAST                    = (UINT64_C(1) << 5),
    ZENGY_PHYSICS_CAP_RAYCAST_ALL                = (UINT64_C(1) << 6),
    ZENGY_PHYSICS_CAP_SHAPE_CAST                 = (UINT64_C(1) << 7),
    ZENGY_PHYSICS_CAP_SHAPE_CAST_ALL             = (UINT64_C(1) << 8),
    ZENGY_PHYSICS_CAP_OVERLAP                    = (UINT64_C(1) << 9),
    ZENGY_PHYSICS_CAP_CLOSEST_POINT              = (UINT64_C(1) << 10),
    ZENGY_PHYSICS_CAP_INTERSECTS                 = (UINT64_C(1) << 11),
    ZENGY_PHYSICS_CAP_COLLISION_EVENTS           = (UINT64_C(1) << 12),
    ZENGY_PHYSICS_CAP_SENSOR_EVENTS              = (UINT64_C(1) << 13),
    ZENGY_PHYSICS_CAP_CONTACT_FORCE_EVENTS       = (UINT64_C(1) << 14),
    ZENGY_PHYSICS_CAP_CONTACT_HOOKS              = (UINT64_C(1) << 15),
    ZENGY_PHYSICS_CAP_CONTACT_MODIFICATION       = (UINT64_C(1) << 16),
    ZENGY_PHYSICS_CAP_CONTACT_MOD_FRICTION       = (UINT64_C(1) << 17),
    ZENGY_PHYSICS_CAP_CONTACT_MOD_RESTITUTION    = (UINT64_C(1) << 18),
    ZENGY_PHYSICS_CAP_CONTACT_MOD_SURFACE_VEL    = (UINT64_C(1) << 19),
    ZENGY_PHYSICS_CAP_CONTACT_MOD_MASS_SCALE     = (UINT64_C(1) << 20),
    ZENGY_PHYSICS_CAP_CONTACT_MOD_SENSOR_OVR     = (UINT64_C(1) << 21),
    ZENGY_PHYSICS_CAP_JOINTS                     = (UINT64_C(1) << 22),
    ZENGY_PHYSICS_CAP_SHAPE_ASSETS               = (UINT64_C(1) << 23),
    ZENGY_PHYSICS_CAP_POINT_FORCES               = (UINT64_C(1) << 24),
    ZENGY_PHYSICS_CAP_BODY_BOUNDS                = (UINT64_C(1) << 25),
    ZENGY_PHYSICS_CAP_CHARACTER_CONTROLLER       = (UINT64_C(1) << 26),
    ZENGY_PHYSICS_CAP_VEHICLES                   = (UINT64_C(1) << 27),
    ZENGY_PHYSICS_CAP_SOFT_BODIES                = (UINT64_C(1) << 28),
    ZENGY_PHYSICS_CAP_IS_2D                      = (UINT64_C(1) << 29),
    ZENGY_PHYSICS_CAP_DEBUG_DRAW                 = (UINT64_C(1) << 30)
};

/** Primitive / asset shape kinds (`ShapeDesc.shape_kind` / `ColliderDesc.shape_kind`). */
enum {
    ZENGY_PHYSICS_SHAPE_BOX = 0,
    ZENGY_PHYSICS_SHAPE_SPHERE = 1,
    ZENGY_PHYSICS_SHAPE_CAPSULE = 2,
    ZENGY_PHYSICS_SHAPE_CYLINDER = 3,
    ZENGY_PHYSICS_SHAPE_ASSET = 4
};

/** Baked or complex shape asset kinds (`ShapeAssetDesc.kind`). */
enum {
    ZENGY_PHYSICS_SHAPE_ASSET_CONVEX_HULL = 0,
    ZENGY_PHYSICS_SHAPE_ASSET_TRIANGLE_MESH = 1,
    ZENGY_PHYSICS_SHAPE_ASSET_HEIGHTFIELD = 2,
    ZENGY_PHYSICS_SHAPE_ASSET_COMPOUND = 3,
    ZENGY_PHYSICS_SHAPE_ASSET_CUSTOM = 4
};

/** Rigid body simulation modes (`BodyDesc.body_type`). */
enum {
    ZENGY_PHYSICS_BODY_DYNAMIC = 0,
    ZENGY_PHYSICS_BODY_STATIC = 1,
    ZENGY_PHYSICS_BODY_KINEMATIC = 2
};

/** Mechanical joint kinds (`JointDesc.kind`). */
enum {
    ZENGY_PHYSICS_JOINT_FIXED = 0,
    ZENGY_PHYSICS_JOINT_HINGE = 1,
    ZENGY_PHYSICS_JOINT_SLIDER = 2,
    ZENGY_PHYSICS_JOINT_BALL = 3,
    ZENGY_PHYSICS_JOINT_DISTANCE = 4
};

/** Collision / sensor lifecycle phases (`CollisionEvent.phase`). */
enum {
    ZENGY_PHYSICS_PHASE_STARTED = 0,
    ZENGY_PHYSICS_PHASE_ENDED = 1
};

/** Physics event discriminators (`CollisionEvent.kind`). */
enum {
    ZENGY_PHYSICS_EVENT_CONTACT = 0,
    ZENGY_PHYSICS_EVENT_SLEEP = 1,
    ZENGY_PHYSICS_EVENT_WAKE = 2,
    ZENGY_PHYSICS_EVENT_JOINT_BROKEN = 3
};

/** Per-axis lock bits (`BodyDesc.lock_axes_mask` / `BodyUpdate.lock_axes_mask`). */
enum {
    ZENGY_PHYSICS_LOCK_TRANSLATION_X = (1u << 0),
    ZENGY_PHYSICS_LOCK_TRANSLATION_Y = (1u << 1),
    ZENGY_PHYSICS_LOCK_TRANSLATION_Z = (1u << 2),
    ZENGY_PHYSICS_LOCK_ROTATION_X    = (1u << 3),
    ZENGY_PHYSICS_LOCK_ROTATION_Y    = (1u << 4),
    ZENGY_PHYSICS_LOCK_ROTATION_Z    = (1u << 5)
};

/** Host physics simulation configuration passed via `ZengyPhysicsSlot.config`. */
typedef struct ZengyPhysicsConfig {
    float gravity[3];
    uint32_t max_bodies;
    uint32_t max_body_pairs;
    uint32_t max_contact_constraints;
    uint32_t simulation_substeps;
    uint32_t worker_threads;
    size_t temporary_memory_bytes;
    uint8_t interpolation;
    uint8_t sleeping;
    uint8_t reserved[6];
} ZengyPhysicsConfig;

/** World-space 3D pose with translation and unit quaternion `(x, y, z, w)`. */
typedef struct ZengyPhysicsTransform {
    float pos[3];
    float rot[4];
} ZengyPhysicsTransform;

/** World-space axis-aligned bounding box. */
typedef struct ZengyPhysicsAabb {
    float min[3];
    float max[3];
} ZengyPhysicsAabb;

/** Linear (m/s) and angular (rad/s) velocity vectors. */
typedef struct ZengyPhysicsVelocity {
    float linear[3];
    float angular[3];
} ZengyPhysicsVelocity;

/** Snapshot of a rigid body's pose, velocity, sleep, and enabled state. */
typedef struct ZengyPhysicsBodyState {
    ZengyPhysicsTransform pose;
    ZengyPhysicsVelocity velocity;
    uint8_t is_sleeping;
    uint8_t is_enabled;
    uint8_t reserved[6];
} ZengyPhysicsBodyState;

/** Debug wireframe line segment emitted by `debug_draw`. */
typedef struct ZengyPhysicsDebugLine {
    float start[3];
    float end[3];
    float color[4];
} ZengyPhysicsDebugLine;

/** Primitive or asset-backed shape descriptor. */
typedef struct ZengyPhysicsShapeDesc {
    uint8_t shape_kind;
    uint8_t reserved[7];
    float dims[3];
    uint64_t shape_asset_id;
} ZengyPhysicsShapeDesc;

/** Child entry inside a compound `ZengyPhysicsShapeAssetDesc`. */
typedef struct ZengyPhysicsCompoundChildDesc {
    ZengyPhysicsShapeDesc shape;
    float local_translation[3];
    float local_rotation[4];
} ZengyPhysicsCompoundChildDesc;

/** Descriptor for creating reusable baked or complex shape assets. */
typedef struct ZengyPhysicsShapeAssetDesc {
    uint8_t kind;
    uint8_t reserved[3];
    uint32_t type_tag;
    const float (*points_or_vertices)[3];
    size_t point_or_vertex_count;
    const uint32_t *indices;
    size_t index_count;
    uint32_t rows;
    uint32_t cols;
    const float *heights;
    float scale[3];
    const ZengyPhysicsCompoundChildDesc *children;
    size_t child_count;
    const uint8_t *custom_data;
    size_t custom_data_len;
} ZengyPhysicsShapeAssetDesc;

/** Descriptor for attaching a collider to a rigid body. */
typedef struct ZengyPhysicsColliderDesc {
    uint64_t entity;
    uint8_t shape_kind;
    uint8_t is_sensor;
    uint8_t reserved[2];
    float dims[3];
    uint64_t shape_asset_id;
    float local_translation[3];
    float local_rotation[4];
    float friction;
    float restitution;
    uint32_t layer_memberships;
    uint32_t layer_filters;
} ZengyPhysicsColliderDesc;

/** Partial update applied to an existing collider. */
typedef struct ZengyPhysicsColliderUpdate {
    uint8_t has_shape;
    uint8_t shape_kind;
    uint8_t is_sensor;
    uint8_t reserved;
    float dims[3];
    uint64_t shape_asset_id;
    float local_translation[3];
    float local_rotation[4];
    float friction;
    float restitution;
    uint32_t layer_memberships;
    uint32_t layer_filters;
} ZengyPhysicsColliderUpdate;

/** Mass, center-of-mass, and optional diagonal inertia tensor override. */
typedef struct ZengyPhysicsMassProperties {
    float mass;
    uint8_t has_inertia_diagonal;
    uint8_t reserved[3];
    float center_of_mass[3];
    float inertia_diagonal[3];
} ZengyPhysicsMassProperties;

/** Descriptor passed to `create_body`. */
typedef struct ZengyPhysicsBodyDesc {
    uint64_t entity;
    ZengyPhysicsTransform pose;
    uint8_t body_type;
    uint8_t lock_rotation;
    uint8_t can_sleep;
    uint8_t start_asleep;
    uint8_t ccd;
    uint8_t has_initial_collider;
    uint8_t lock_axes_mask;
    uint8_t has_inertia_diagonal;
    float mass;
    float center_of_mass[3];
    float inertia_diagonal[3];
    float linear_damping;
    float angular_damping;
    float gravity_scale;
    ZengyPhysicsColliderDesc initial_collider;
} ZengyPhysicsBodyDesc;

/** Mutable body parameters synchronized when ECS components change. */
typedef struct ZengyPhysicsBodyUpdate {
    uint8_t body_type;
    uint8_t can_sleep;
    uint8_t ccd;
    uint8_t lock_axes_mask;
    uint8_t has_inertia_diagonal;
    uint8_t reserved[3];
    float mass;
    float center_of_mass[3];
    float inertia_diagonal[3];
    float linear_damping;
    float angular_damping;
    float gravity_scale;
} ZengyPhysicsBodyUpdate;

/** Spatial query filter with optional entity/collider exclusion, layer mask, and predicate. */
typedef struct ZengyPhysicsQueryFilter {
    uint64_t exclude_entity;
    uint64_t exclude_collider;
    uint8_t has_exclude;
    uint8_t has_exclude_collider;
    uint8_t include_sensors;
    uint8_t include_dynamic;
    uint8_t include_static;
    uint8_t include_kinematic;
    uint8_t reserved[2];
    uint32_t layers;
    bool (*predicate)(void *ctx, uint64_t body_entity, uint64_t collider_entity);
    void *predicate_ctx;
} ZengyPhysicsQueryFilter;

/** Raycast query parameters. */
typedef struct ZengyPhysicsRaycastDesc {
    float origin[3];
    float direction[3];
    float max_distance;
    uint64_t exclude_entity;
    uint64_t exclude_collider;
    uint8_t has_exclude;
    uint8_t has_exclude_collider;
    uint8_t include_sensors;
    uint8_t include_dynamic;
    uint8_t include_static;
    uint8_t include_kinematic;
    uint8_t reserved[2];
    uint32_t layers;
} ZengyPhysicsRaycastDesc;

/** Closest or multi-hit raycast intersection result. */
typedef struct ZengyPhysicsRaycastHit {
    uint64_t entity;
    uint64_t collider_entity;
    float distance;
    float point[3];
    float normal[3];
} ZengyPhysicsRaycastHit;

/** Swept shape-cast query parameters. */
typedef struct ZengyPhysicsShapeCastDesc {
    ZengyPhysicsShapeDesc shape;
    float origin[3];
    float rotation[4];
    float direction[3];
    float max_distance;
    ZengyPhysicsQueryFilter filter;
} ZengyPhysicsShapeCastDesc;

/** Swept shape-cast intersection result. */
typedef struct ZengyPhysicsShapeCastHit {
    uint64_t entity;
    uint64_t collider_entity;
    float distance;
    float point[3];
    float normal[3];
} ZengyPhysicsShapeCastHit;

/** Volumetric overlap query filter. */
typedef struct ZengyPhysicsOverlapFilter {
    uint64_t exclude_entity;
    uint64_t exclude_collider;
    uint8_t has_exclude;
    uint8_t has_exclude_collider;
    uint8_t include_sensors;
    uint8_t include_dynamic;
    uint8_t include_static;
    uint8_t include_kinematic;
    uint8_t reserved[2];
    uint32_t layers;
} ZengyPhysicsOverlapFilter;

/** Volumetric overlap hit record. */
typedef struct ZengyPhysicsOverlapHit {
    uint64_t entity;
    uint64_t collider_entity;
} ZengyPhysicsOverlapHit;

/** Generic shape overlap query descriptor. */
typedef struct ZengyPhysicsOverlapShapeDesc {
    ZengyPhysicsShapeDesc shape;
    float position[3];
    float rotation[4];
    ZengyPhysicsQueryFilter filter;
} ZengyPhysicsOverlapShapeDesc;

/** Closest-point-on-collider query result. */
typedef struct ZengyPhysicsClosestPointResult {
    uint64_t entity;
    uint64_t collider_entity;
    float point[3];
    float normal[3];
    float distance;
    uint8_t is_inside;
    uint8_t reserved[3];
} ZengyPhysicsClosestPointResult;

/** Angular or linear joint limits. */
typedef struct ZengyPhysicsJointLimit {
    uint8_t has_limit;
    uint8_t reserved[3];
    float min;
    float max;
    float stiffness;
    float damping;
} ZengyPhysicsJointLimit;

/** Velocity/position joint motor parameters. */
typedef struct ZengyPhysicsJointMotor {
    uint8_t has_motor;
    uint8_t enabled;
    uint8_t reserved[2];
    float target_velocity;
    float target_position;
    float max_force;
    float stiffness;
    float damping;
} ZengyPhysicsJointMotor;

/** Mechanical joint descriptor. */
typedef struct ZengyPhysicsJointDesc {
    uint64_t body_a;
    uint64_t body_b;
    uint8_t kind;
    uint8_t collide_connected;
    uint8_t has_break_force;
    uint8_t has_break_torque;
    uint8_t has_cone_limit;
    uint8_t reserved[3];
    float break_force;
    float break_torque;
    float anchor_a[3];
    float anchor_b[3];
    float rot_a[4];
    float rot_b[4];
    float axis_a[3];
    float axis_b[3];
    ZengyPhysicsJointLimit limit;
    ZengyPhysicsJointMotor motor;
    float cone_limit_angle;
    float min_distance;
    float max_distance;
    float stiffness;
    float damping;
} ZengyPhysicsJointDesc;

/** Physics event drained from a backend (contact, sensor, sleep/wake, or joint break). */
typedef struct ZengyPhysicsCollisionEvent {
    uint64_t entity_a;
    uint64_t entity_b;
    uint64_t collider_entity_a;
    uint64_t collider_entity_b;
    uint8_t phase;
    uint8_t is_sensor;
    uint8_t has_impulse;
    uint8_t kind;
    float normal[3];
    float point[3];
    float penetration_depth;
    float relative_velocity[3];
    float impulse;
} ZengyPhysicsCollisionEvent;

/** Mutable solver contact settings exposed to `modify_contact_settings` hooks. */
typedef struct ZengyPhysicsContactSettings {
    float friction;
    float restitution;
    float surface_velocity[3];
    float mass_scale_a;
    float mass_scale_b;
    uint8_t is_sensor;
    uint8_t enabled;
    uint8_t reserved[2];
} ZengyPhysicsContactSettings;

/** Read-only contact metadata passed to `modify_contact_settings` hooks. */
typedef struct ZengyPhysicsContactModInfo {
    uint64_t entity_a;
    uint64_t entity_b;
    uint64_t collider_entity_a;
    uint64_t collider_entity_b;
    float point[3];
    float normal[3];
    float penetration_depth;
    uint8_t is_sensor;
    uint8_t reserved[3];
} ZengyPhysicsContactModInfo;

/** C-ABI solver hooks for contact filtering/modification and body lifecycle observation. */
typedef struct ZengyPhysicsHooks {
    bool (*filter_contact)(void *ctx, uint64_t entity_a, uint64_t entity_b);
    void (*modify_contact)(void *ctx, uint64_t entity_a, uint64_t entity_b, float normal[3]);
    void (*modify_contact_settings)(
        void *ctx,
        const ZengyPhysicsContactModInfo *info,
        ZengyPhysicsContactSettings *settings
    );
    void (*on_body_created)(void *ctx, uint64_t entity, uint64_t body_id);
    void (*on_body_destroyed)(void *ctx, uint64_t entity, uint64_t body_id);
    void *context;
} ZengyPhysicsHooks;

#ifdef __cplusplus
}
#endif

#endif /* ZENGY_PHYSICS_TYPES_H */
