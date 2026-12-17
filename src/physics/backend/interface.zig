//! Backend-neutral vtable contract and data descriptors (`PhysicsBackendVTable`).
//!
//! Backends implement the required rigid-body lifecycle + pose + step operations
//! and declare optional capabilities (`raycast`, `overlap`, `collision_events`, etc.)
//! via `BackendCapabilities`.

const std = @import("std");
const engine = @import("engine");
const capabilities = @import("../capabilities.zig");
const components = @import("../components.zig");
const events = @import("../collision/events.zig");
const queries = @import("../queries/queries.zig");

/// World-space 3D pose with translation and unit quaternion `(x, y, z, w)`.
pub const BodyPose = struct {
    pos: [3]f32 = .{ 0, 0, 0 },
    rot: [4]f32 = .{ 0, 0, 0, 1 },
};

/// Child shape entry inside a `ShapeAssetDesc.compound` descriptor.
pub const CompoundChildDesc = struct {
    shape: components.ColliderShape,
    local_translation: [3]f32 = .{ 0, 0, 0 },
    local_rotation: [4]f32 = .{ 0, 0, 0, 1 },
};

/// Descriptor for creating reusable baked or complex shape assets via `create_shape`.
pub const ShapeAssetDesc = union(enum) {
    convex_hull: struct {
        points: []const [3]f32,
    },
    triangle_mesh: struct {
        vertices: []const [3]f32,
        indices: []const u32,
    },
    heightfield: struct {
        rows: u32,
        cols: u32,
        heights: []const f32,
        scale: [3]f32 = .{ 1, 1, 1 },
    },
    compound: struct {
        children: []const CompoundChildDesc,
    },
    custom: struct {
        type_tag: u32 = 0,
        data: []const u8,
    },
};

/// World-space axis-aligned bounding box.
pub const Aabb = struct {
    min: [3]f32 = .{ 0, 0, 0 },
    max: [3]f32 = .{ 0, 0, 0 },
};

/// Snapshot of a rigid body's pose, velocity, sleep, and enabled state.
pub const BodyState = struct {
    pose: BodyPose = .{},
    velocity: components.Velocity = .{},
    is_sleeping: bool = false,
    is_enabled: bool = true,
};

/// Debug wireframe line segment emitted by `debug_draw`.
pub const DebugLine = struct {
    start: [3]f32,
    end: [3]f32,
    color: [4]f32 = .{ 1, 1, 1, 1 },
};

/// Descriptor passed to `create_collider` or optionally embedded in `BodyDesc`
/// for legacy single-shape backends.
pub const ColliderDesc = struct {
    entity: engine.EntityHandle = engine.EntityHandle.invalid,
    shape: components.ColliderShape,
    local_translation: [3]f32 = .{ 0, 0, 0 },
    local_rotation: [4]f32 = .{ 0, 0, 0, 1 },
    material: components.PhysicsMaterial = .{},
    layers: components.CollisionLayers = .{},
    is_sensor: bool = false,
};

/// Partial update applied to an existing collider via `update_collider`.
pub const ColliderUpdate = struct {
    shape: ?components.ColliderShape = null,
    local_translation: [3]f32 = .{ 0, 0, 0 },
    local_rotation: [4]f32 = .{ 0, 0, 0, 1 },
    material: components.PhysicsMaterial = .{},
    layers: components.CollisionLayers = .{},
    is_sensor: bool = false,
};

/// Descriptor passed to `create_body`.
pub const BodyDesc = struct {
    entity: engine.EntityHandle,
    pose: BodyPose = .{},
    body: components.RigidBody = .{},
    mass_properties: components.MassProperties = .{},
    gravity_scale: components.GravityScale = .{},
    locked_axes: components.LockedAxes = .{},
    ccd: bool = false,
    /// Provided only when the backend does not support separate `create_collider`.
    initial_collider: ?ColliderDesc = null,
};

/// Mutable body parameters synchronized when ECS components change.
pub const BodyUpdate = struct {
    body_type: components.RigidBodyType,
    linear_damping: f32,
    angular_damping: f32,
    mass_properties: components.MassProperties,
    gravity_scale: f32,
    locked_axes: components.LockedAxes,
    can_sleep: bool,
    ccd: bool,
};

/// Optional solver-level hooks for filtering or modifying contacts and observing body lifecycle.
pub const PhysicsHooks = struct {
    filter_contact: ?*const fn (ctx: *anyopaque, entity_a: engine.EntityHandle, entity_b: engine.EntityHandle) bool = null,
    modify_contact: ?*const fn (ctx: *anyopaque, entity_a: engine.EntityHandle, entity_b: engine.EntityHandle, normal: *[3]f32) void = null,
    modify_contact_settings: ?*const fn (ctx: *anyopaque, info: *const events.ContactModInfo, settings: *events.ContactSettings) void = null,
    on_body_created: ?*const fn (ctx: *anyopaque, entity: engine.EntityHandle, body_id: u64) void = null,
    on_body_destroyed: ?*const fn (ctx: *anyopaque, entity: engine.EntityHandle, body_id: u64) void = null,
    context: ?*anyopaque = null,
};

/// Multi-owner contact hook registered with `PhysicsService.registerContactHook`.
pub const ContactHook = struct {
    filter_contact: ?*const fn (ctx: *anyopaque, entity_a: engine.EntityHandle, entity_b: engine.EntityHandle) bool = null,
    modify_contact: ?*const fn (ctx: *anyopaque, entity_a: engine.EntityHandle, entity_b: engine.EntityHandle, normal: *[3]f32) void = null,
    modify_contact_settings: ?*const fn (ctx: *anyopaque, info: *const events.ContactModInfo, settings: *events.ContactSettings) void = null,
    context: ?*anyopaque = null,
};

/// Generational handle identifying a registered contact hook.
pub const ContactHookHandle = struct {
    id: u64,
    owner_id: u64,
};

/// Pluggable backend vtable for physics solvers (e.g., Jolt, Rapier, Box2D, or custom Zig solvers).
///
/// Core lifecycle, pose, and step functions are required. Optional capabilities (queries,
/// separate colliders, events, forces, velocities, joints, shape assets) must match `capabilities(ctx)`.
pub const PhysicsBackendVTable = struct {
    /// Returns the bitset of features supported by this backend instance.
    capabilities: *const fn (ctx: *anyopaque) capabilities.BackendCapabilities,

    /// Required rigid-body lifecycle & pose synchronization.
    create_body: *const fn (ctx: *anyopaque, desc: BodyDesc) anyerror!u64,
    destroy_body: *const fn (ctx: *anyopaque, body_id: u64) void,
    set_pose: *const fn (ctx: *anyopaque, body_id: u64, pose: BodyPose) void,
    get_pose: *const fn (ctx: *anyopaque, body_id: u64) ?BodyPose,
    step: *const fn (ctx: *anyopaque, dt: f32, gravity: [3]f32) anyerror!void,

    /// Optional kinematic sweep target (computes velocity over `dt` rather than teleporting).
    set_kinematic_target: ?*const fn (ctx: *anyopaque, body_id: u64, pose: BodyPose, dt: f32) void = null,

    /// Optional body property update after creation.
    update_body: ?*const fn (ctx: *anyopaque, body_id: u64, update: BodyUpdate) void = null,

    /// Optional separate collider lifecycle.
    create_collider: ?*const fn (ctx: *anyopaque, body_id: u64, desc: ColliderDesc) anyerror!u64 = null,
    destroy_collider: ?*const fn (ctx: *anyopaque, collider_id: u64) void = null,
    update_collider: ?*const fn (ctx: *anyopaque, collider_id: u64, update: ColliderUpdate) anyerror!void = null,

    /// Optional reusable shape asset lifecycle.
    create_shape: ?*const fn (ctx: *anyopaque, desc: ShapeAssetDesc) anyerror!u64 = null,
    destroy_shape: ?*const fn (ctx: *anyopaque, shape_id: u64) void = null,

    /// Optional dynamics, velocities, forces, and sleep control.
    set_velocity: ?*const fn (ctx: *anyopaque, body_id: u64, vel: components.Velocity) void = null,
    get_velocity: ?*const fn (ctx: *anyopaque, body_id: u64) ?components.Velocity = null,
    apply_force: ?*const fn (ctx: *anyopaque, body_id: u64, force: [3]f32, torque: [3]f32) void = null,
    apply_impulse: ?*const fn (ctx: *anyopaque, body_id: u64, impulse: [3]f32, angular_impulse: [3]f32) void = null,
    apply_force_at_point: ?*const fn (ctx: *anyopaque, body_id: u64, force: [3]f32, point: [3]f32) void = null,
    apply_impulse_at_point: ?*const fn (ctx: *anyopaque, body_id: u64, impulse: [3]f32, point: [3]f32) void = null,
    apply_torque: ?*const fn (ctx: *anyopaque, body_id: u64, torque: [3]f32) void = null,
    get_point_velocity: ?*const fn (ctx: *anyopaque, body_id: u64, point: [3]f32) ?[3]f32 = null,
    set_mass_properties: ?*const fn (ctx: *anyopaque, body_id: u64, mass_props: components.MassProperties) void = null,
    sleep: ?*const fn (ctx: *anyopaque, body_id: u64) void = null,
    wake_up: ?*const fn (ctx: *anyopaque, body_id: u64) void = null,
    is_sleeping: ?*const fn (ctx: *anyopaque, body_id: u64) ?bool = null,
    get_body_bounds: ?*const fn (ctx: *anyopaque, body_id: u64) ?Aabb = null,
    set_body_enabled: ?*const fn (ctx: *anyopaque, body_id: u64, enabled: bool) void = null,
    get_body_state: ?*const fn (ctx: *anyopaque, body_id: u64) ?BodyState = null,

    /// Optional spatial queries.
    raycast: ?*const fn (ctx: *anyopaque, desc: queries.RaycastDesc) ?queries.RaycastHit = null,
    raycast_all: ?*const fn (ctx: *anyopaque, desc: queries.RaycastDesc, out_hits: []queries.RaycastHit) queries.RaycastAllResult = null,
    shape_cast: ?*const fn (ctx: *anyopaque, desc: queries.ShapeCastDesc) ?queries.ShapeCastHit = null,
    shape_cast_all: ?*const fn (ctx: *anyopaque, desc: queries.ShapeCastDesc, out_hits: []queries.ShapeCastHit) queries.ShapeCastAllResult = null,
    overlap_sphere: ?*const fn (
        ctx: *anyopaque,
        center: [3]f32,
        radius: f32,
        filter: queries.QueryFilter,
        out_hits: []queries.OverlapHit,
    ) queries.OverlapResult = null,
    overlap_box: ?*const fn (
        ctx: *anyopaque,
        center: [3]f32,
        half_extents: [3]f32,
        rotation: [4]f32,
        filter: queries.QueryFilter,
        out_hits: []queries.OverlapHit,
    ) queries.OverlapResult = null,
    overlap_capsule: ?*const fn (
        ctx: *anyopaque,
        center: [3]f32,
        radius: f32,
        half_height: f32,
        rotation: [4]f32,
        filter: queries.QueryFilter,
        out_hits: []queries.OverlapHit,
    ) queries.OverlapResult = null,
    overlap_shape: ?*const fn (
        ctx: *anyopaque,
        desc: queries.OverlapShapeDesc,
        out_hits: []queries.OverlapHit,
    ) queries.OverlapResult = null,
    closest_point: ?*const fn (
        ctx: *anyopaque,
        point: [3]f32,
        max_distance: f32,
        filter: queries.QueryFilter,
    ) ?queries.ClosestPointResult = null,
    intersects: ?*const fn (
        ctx: *anyopaque,
        shape: components.ColliderShape,
        transform: queries.ShapeTransform,
        filter: queries.QueryFilter,
    ) bool = null,

    /// Optional joints / constraints lifecycle.
    create_joint: ?*const fn (ctx: *anyopaque, body_a_id: u64, body_b_id: u64, joint: components.Joint) anyerror!u64 = null,
    destroy_joint: ?*const fn (ctx: *anyopaque, joint_id: u64) void = null,
    update_joint: ?*const fn (ctx: *anyopaque, joint_id: u64, joint: components.Joint) anyerror!void = null,
    is_joint_broken: ?*const fn (ctx: *anyopaque, joint_id: u64) ?bool = null,

    /// Optional event draining into caller-supplied buffer.
    drain_events: ?*const fn (ctx: *anyopaque, out_events: []events.CollisionEvent) usize = null,
    /// Optional O(1) queue discard when event draining hits per-tick limits.
    clear_events: ?*const fn (ctx: *anyopaque) usize = null,

    /// Optional solver hooks registration.
    set_hooks: ?*const fn (ctx: *anyopaque, hooks: PhysicsHooks) void = null,

    /// Optional debug wireframe line extraction.
    debug_draw: ?*const fn (ctx: *anyopaque, out_lines: []DebugLine) usize = null,

    /// Optional fallible body synchronization callbacks. When present, the host prefers these over the legacy
    /// void callbacks above so transient failures can be retried without changing existing backend implementations.
    set_velocity_checked: ?*const fn (ctx: *anyopaque, body_id: u64, vel: components.Velocity) capabilities.PhysicsError!void = null,
    set_pose_checked: ?*const fn (ctx: *anyopaque, body_id: u64, pose: BodyPose) capabilities.PhysicsError!void = null,
    update_body_checked: ?*const fn (ctx: *anyopaque, body_id: u64, update: BodyUpdate) capabilities.PhysicsError!void = null,
    set_kinematic_target_checked: ?*const fn (ctx: *anyopaque, body_id: u64, pose: BodyPose, dt: f32) capabilities.PhysicsError!void = null,
    sleep_checked: ?*const fn (ctx: *anyopaque, body_id: u64) capabilities.PhysicsError!void = null,
    wake_up_checked: ?*const fn (ctx: *anyopaque, body_id: u64) capabilities.PhysicsError!void = null,
    set_body_enabled_checked: ?*const fn (ctx: *anyopaque, body_id: u64, enabled: bool) capabilities.PhysicsError!void = null,
};

/// Paired vtable, opaque context, and exclusive owner ID.
pub const BackendInstance = struct {
    owner_id: u64,
    vtable: *const PhysicsBackendVTable,
    context: *anyopaque,
};

/// Converts XYZ Euler angles (radians) into a unit quaternion `(x, y, z, w)`.
pub fn eulerToQuat(euler: [3]f32) [4]f32 {
    const hx = euler[0] * 0.5;
    const hy = euler[1] * 0.5;
    const hz = euler[2] * 0.5;
    const cx = @cos(hx);
    const sx = @sin(hx);
    const cy = @cos(hy);
    const sy = @sin(hy);
    const cz = @cos(hz);
    const sz = @sin(hz);
    return .{
        sx * cy * cz - cx * sy * sz,
        cx * sy * cz + sx * cy * sz,
        cx * cy * sz - sx * sy * cz,
        cx * cy * cz + sx * sy * sz,
    };
}

/// Converts a unit quaternion `(x, y, z, w)` into XYZ Euler angles (radians).
pub fn quatToEuler(q: [4]f32) [3]f32 {
    const x = q[0];
    const y = q[1];
    const z = q[2];
    const w = q[3];

    const sinr_cosp = 2.0 * (w * x + y * z);
    const cosr_cosp = 1.0 - 2.0 * (x * x + y * y);
    const roll = std.math.atan2(sinr_cosp, cosr_cosp);

    const sinp = 2.0 * (w * y - z * x);
    const pitch = if (@abs(sinp) >= 1.0)
        std.math.copysign(@as(f32, std.math.pi / 2.0), sinp)
    else
        std.math.asin(sinp);

    const siny_cosp = 2.0 * (w * z + x * y);
    const cosy_cosp = 1.0 - 2.0 * (y * y + z * z);
    const yaw = std.math.atan2(siny_cosp, cosy_cosp);
    // Intrinsic ZYX / extrinsic XYZ order: X = roll, Y = pitch, Z = yaw.
    return .{ roll, pitch, yaw };
}

/// Linearly interpolates positions and slerps unit quaternions.
pub fn interpolatePose(prev: BodyPose, curr: BodyPose, alpha: f32) BodyPose {
    const t = std.math.clamp(alpha, 0.0, 1.0);
    const pos = [3]f32{
        prev.pos[0] + (curr.pos[0] - prev.pos[0]) * t,
        prev.pos[1] + (curr.pos[1] - prev.pos[1]) * t,
        prev.pos[2] + (curr.pos[2] - prev.pos[2]) * t,
    };

    const ax = prev.rot[0];
    const ay = prev.rot[1];
    const az = prev.rot[2];
    const aw = prev.rot[3];
    var bx = curr.rot[0];
    var by = curr.rot[1];
    var bz = curr.rot[2];
    var bw = curr.rot[3];

    var dot = ax * bx + ay * by + az * bz + aw * bw;
    if (dot < 0.0) {
        dot = -dot;
        bx = -bx;
        by = -by;
        bz = -bz;
        bw = -bw;
    }

    var rx: f32 = undefined;
    var ry: f32 = undefined;
    var rz: f32 = undefined;
    var rw: f32 = undefined;

    if (dot > 0.9995) {
        rx = ax + (bx - ax) * t;
        ry = ay + (by - ay) * t;
        rz = az + (bz - az) * t;
        rw = aw + (bw - aw) * t;
    } else {
        const theta_0 = std.math.acos(std.math.clamp(dot, -1.0, 1.0));
        const theta = theta_0 * t;
        const sin_theta = @sin(theta);
        const sin_theta_0 = @sin(theta_0);
        const s0 = @cos(theta) - dot * sin_theta / sin_theta_0;
        const s1 = sin_theta / sin_theta_0;
        rx = s0 * ax + s1 * bx;
        ry = s0 * ay + s1 * by;
        rz = s0 * az + s1 * bz;
        rw = s0 * aw + s1 * bw;
    }

    const len = @sqrt(rx * rx + ry * ry + rz * rz + rw * rw);
    if (len > 1e-6) {
        return .{ .pos = pos, .rot = .{ rx / len, ry / len, rz / len, rw / len } };
    }
    return .{ .pos = pos, .rot = .{ 0, 0, 0, 1 } };
}
