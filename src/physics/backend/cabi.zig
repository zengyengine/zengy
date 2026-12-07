//! Stable C ABI (v6) between the engine and dynamically loaded physics backend plugins,
//! plus the `ZengyPhysicsApi` C consumer struct (`engine.physics.c_api/2`).
//!
//! Everything crossing a shared-library boundary uses `extern` types and explicit status codes.
//! Handshake: the host registers `engine.physics.backend` v6 whose API is a `Slot` carrying the
//! host's `Config` and host-controlled attach/detach callbacks.

const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine");
const capabilities = @import("../capabilities.zig");
const components = @import("../components.zig");
const config_mod = @import("../config.zig");
const events = @import("../collision/events.zig");
const queries = @import("../queries/queries.zig");
const interface = @import("interface.zig");

/// Bump when any extern type below changes layout or semantics.
pub const ABI_VERSION: u32 = 6;

/// ABI version for the `ZengyPhysicsApi` C consumer struct (`engine.physics.c_api/2`).
pub const C_API_ABI_VERSION: u32 = 2;

/// Capability the host registers (major version 6) and backend plugins request.
pub const CAPABILITY = "engine.physics.backend";

/// Capability the host registers (major version 2) for C-ABI gameplay consumers.
pub const C_API_CAPABILITY = "engine.physics.c_api";

/// Explicit status codes returned by C-ABI backend callbacks and attachment helpers.
pub const Status = enum(i32) {
    ok = 0,
    failed = 1,
    unsupported = 2,
    invalid_handle = 3,
    already_attached = 4,
    invalid_owner = 5,
    incomplete_vtable = 6,
    _,
};

/// C-ABI `i32` status code constant for `Status.ok`.
pub const OK: i32 = @intFromEnum(Status.ok);
/// C-ABI `i32` status code constant for `Status.failed`.
pub const FAILED: i32 = @intFromEnum(Status.failed);
/// C-ABI `i32` status code constant for `Status.unsupported`.
pub const UNSUPPORTED: i32 = @intFromEnum(Status.unsupported);
/// C-ABI `i32` status code constant for `Status.invalid_handle`.
pub const INVALID_HANDLE: i32 = @intFromEnum(Status.invalid_handle);
/// C-ABI `i32` status code constant for `Status.already_attached`.
pub const ALREADY_ATTACHED: i32 = @intFromEnum(Status.already_attached);
/// C-ABI `i32` status code constant for `Status.invalid_owner`.
pub const INVALID_OWNER: i32 = @intFromEnum(Status.invalid_owner);
/// C-ABI `i32` status code constant for `Status.incomplete_vtable`.
pub const INCOMPLETE_VTABLE: i32 = @intFromEnum(Status.incomplete_vtable);

/// Return code for `ZengyPhysicsApi.raycast` / `shape_cast` when no hit occurred (`0` = hit, `1` = miss, `< 0` = error).
pub const QUERY_MISS: i32 = 1;

/// C-ABI `extern struct` physics world configuration passed via `Slot` during backend handshake.
pub const Config = extern struct {
    gravity: [3]f32 = .{ 0.0, -9.81, 0.0 },
    max_bodies: u32 = 16_384,
    max_body_pairs: u32 = 65_536,
    max_contact_constraints: u32 = 16_384,
    simulation_substeps: u32 = 1,
    worker_threads: u32 = 0,
    temporary_memory_bytes: usize = 16 * 1024 * 1024,
    interpolation: u8 = 1,
    sleeping: u8 = 1,
    reserved: [6]u8 = .{ 0, 0, 0, 0, 0, 0 },

    /// Converts a Zig `PhysicsConfig` into its C-ABI `Config` layout (`worker_threads == null` maps to `0`).
    pub fn fromPhysicsConfig(cfg: config_mod.PhysicsConfig) Config {
        return .{
            .gravity = cfg.gravity,
            .max_bodies = cfg.max_bodies,
            .max_body_pairs = cfg.max_body_pairs,
            .max_contact_constraints = cfg.max_contact_constraints,
            .simulation_substeps = cfg.simulation_substeps,
            .worker_threads = cfg.worker_threads orelse 0,
            .temporary_memory_bytes = cfg.temporary_memory_bytes,
            .interpolation = @intFromBool(cfg.interpolation),
            .sleeping = @intFromBool(cfg.sleeping),
        };
    }

    /// Converts a C-ABI `Config` into a Zig `PhysicsConfig` (`worker_threads == 0` maps to `null`).
    pub fn toPhysicsConfig(self: Config) config_mod.PhysicsConfig {
        return .{
            .gravity = self.gravity,
            .max_bodies = self.max_bodies,
            .max_body_pairs = self.max_body_pairs,
            .max_contact_constraints = self.max_contact_constraints,
            .simulation_substeps = self.simulation_substeps,
            .worker_threads = if (self.worker_threads == 0) null else self.worker_threads,
            .temporary_memory_bytes = self.temporary_memory_bytes,
            .interpolation = self.interpolation != 0,
            .sleeping = self.sleeping != 0,
        };
    }
};

/// C-ABI `extern struct` world-space rigid-body pose with position and unit quaternion rotation.
pub const Transform = extern struct {
    pos: [3]f32,
    /// Unit quaternion `(x, y, z, w)`.
    rot: [4]f32,
};

/// C-ABI `extern struct` world-space axis-aligned bounding box defined by `min` and `max` corners.
pub const Aabb = extern struct {
    min: [3]f32,
    max: [3]f32,
};

/// C-ABI `extern struct` world-space linear (`m/s`) and angular (`rad/s`) velocity pair.
pub const Velocity = extern struct {
    linear: [3]f32,
    angular: [3]f32,
};

/// C-ABI `extern struct` snapshot of a body's pose, velocity, sleep state, and enabled state (`0` or `1`).
pub const BodyState = extern struct {
    pose: Transform,
    velocity: Velocity,
    is_sleeping: u8,
    is_enabled: u8,
    reserved: [6]u8 = .{ 0, 0, 0, 0, 0, 0 },
};

/// C-ABI `extern struct` world-space debug wireframe line segment with RGBA color.
pub const DebugLine = extern struct {
    start: [3]f32,
    end: [3]f32,
    color: [4]f32,
};

/// C-ABI `extern struct` primitive or shape-asset geometry descriptor (`shape_kind` 0..4).
pub const ShapeDesc = extern struct {
    /// 0 = box, 1 = sphere, 2 = capsule, 3 = cylinder, 4 = asset.
    shape_kind: u8,
    reserved: [7]u8 = .{ 0, 0, 0, 0, 0, 0, 0 },
    /// box: half extents; sphere: [radius]; capsule/cylinder: [radius, half_height].
    dims: [3]f32 = .{ 0, 0, 0 },
    shape_asset_id: u64 = 0,
};

/// C-ABI `extern struct` child shape and body-local transform `(x, y, z)` / `(x, y, z, w)` for compound shapes.
pub const CompoundChildDesc = extern struct {
    shape: ShapeDesc,
    local_translation: [3]f32,
    local_rotation: [4]f32,
};

/// C-ABI `extern struct` shape asset descriptor (`kind` 0..4) borrowing caller-owned geometry/child buffers.
pub const ShapeAssetDesc = extern struct {
    /// 0 = convex_hull, 1 = triangle_mesh, 2 = heightfield, 3 = compound, 4 = custom.
    kind: u8,
    reserved: [3]u8 = .{ 0, 0, 0 },
    type_tag: u32 = 0,
    points_or_vertices: ?[*]const [3]f32 = null,
    point_or_vertex_count: usize = 0,
    indices: ?[*]const u32 = null,
    index_count: usize = 0,
    rows: u32 = 0,
    cols: u32 = 0,
    heights: ?[*]const f32 = null,
    scale: [3]f32 = .{ 1, 1, 1 },
    children: ?[*]const CompoundChildDesc = null,
    child_count: usize = 0,
    custom_data: ?[*]const u8 = null,
    custom_data_len: usize = 0,
};

/// C-ABI `extern struct` collider creation descriptor with shape, local pose, material, and layer bitmasks.
pub const ColliderDesc = extern struct {
    entity: u64 = @bitCast(engine.EntityHandle.invalid),
    /// 0 = box, 1 = sphere, 2 = capsule, 3 = cylinder, 4 = asset.
    shape_kind: u8,
    is_sensor: u8,
    reserved: [2]u8 = .{ 0, 0 },
    /// box: half extents; sphere: [radius]; capsule/cylinder: [radius, half_height].
    dims: [3]f32,
    shape_asset_id: u64 = 0,
    local_translation: [3]f32,
    local_rotation: [4]f32,
    friction: f32,
    restitution: f32,
    layer_memberships: u32,
    layer_filters: u32,
};

/// C-ABI `extern struct` collider update payload; `has_shape != 0` supplies an updated shape descriptor.
pub const ColliderUpdate = extern struct {
    has_shape: u8,
    /// 0 = box, 1 = sphere, 2 = capsule, 3 = cylinder, 4 = asset.
    shape_kind: u8,
    is_sensor: u8,
    reserved: u8 = 0,
    dims: [3]f32,
    shape_asset_id: u64 = 0,
    local_translation: [3]f32,
    local_rotation: [4]f32,
    friction: f32,
    restitution: f32,
    layer_memberships: u32,
    layer_filters: u32,
};

/// C-ABI `extern struct` body mass, local center of mass, and optional diagonal inertia (`has_inertia_diagonal != 0`).
pub const MassProperties = extern struct {
    mass: f32,
    has_inertia_diagonal: u8 = 0,
    reserved: [3]u8 = .{ 0, 0, 0 },
    center_of_mass: [3]f32,
    inertia_diagonal: [3]f32 = .{ 0, 0, 0 },
};

/// C-ABI `extern struct` rigid-body creation descriptor including entity handle, pose, dynamics, and optional initial collider.
pub const BodyDesc = extern struct {
    entity: u64,
    pose: Transform,
    /// 0 = dynamic, 1 = static, 2 = kinematic.
    body_type: u8,
    lock_rotation: u8,
    can_sleep: u8,
    start_asleep: u8,
    ccd: u8,
    has_initial_collider: u8,
    lock_axes_mask: u8,
    has_inertia_diagonal: u8 = 0,
    mass: f32,
    center_of_mass: [3]f32,
    inertia_diagonal: [3]f32 = .{ 0, 0, 0 },
    linear_damping: f32,
    angular_damping: f32,
    gravity_scale: f32,
    initial_collider: ColliderDesc,
};

/// C-ABI `extern struct` rigid-body dynamics, mass, damping, and axis-lock update payload.
pub const BodyUpdate = extern struct {
    /// 0 = dynamic, 1 = static, 2 = kinematic.
    body_type: u8,
    can_sleep: u8,
    ccd: u8,
    lock_axes_mask: u8,
    has_inertia_diagonal: u8 = 0,
    reserved: [3]u8 = .{ 0, 0, 0 },
    mass: f32,
    center_of_mass: [3]f32,
    inertia_diagonal: [3]f32 = .{ 0, 0, 0 },
    linear_damping: f32,
    angular_damping: f32,
    gravity_scale: f32,
};

/// C-ABI `extern struct` spatial query filter with exclusions, body-type flags, layer bitmask, and optional C predicate.
pub const QueryFilter = extern struct {
    exclude_entity: u64 = 0,
    exclude_collider: u64 = 0,
    has_exclude: u8 = 0,
    has_exclude_collider: u8 = 0,
    include_sensors: u8 = 0,
    include_dynamic: u8 = 1,
    include_static: u8 = 1,
    include_kinematic: u8 = 1,
    reserved: [2]u8 = .{ 0, 0 },
    layers: u32 = 0xFFFF_FFFF,
    predicate: ?*const fn (?*anyopaque, engine.EntityHandle, engine.EntityHandle) callconv(.c) bool = null,
    predicate_ctx: ?*anyopaque = null,
};

/// C-ABI `extern struct` raycast query parameters (`origin`, unit `direction`, `max_distance`) and inline filter flags.
pub const RaycastDesc = extern struct {
    origin: [3]f32,
    direction: [3]f32,
    max_distance: f32,
    exclude_entity: u64,
    exclude_collider: u64 = 0,
    has_exclude: u8,
    has_exclude_collider: u8 = 0,
    include_sensors: u8,
    include_dynamic: u8 = 1,
    include_static: u8 = 1,
    include_kinematic: u8 = 1,
    reserved: [2]u8 = .{ 0, 0 },
    layers: u32,
};

/// C-ABI `extern struct` raycast hit result containing hit entity/collider handles, distance, world point, and surface normal.
pub const RaycastHit = extern struct {
    entity: u64,
    collider_entity: u64 = 0,
    distance: f32,
    point: [3]f32,
    normal: [3]f32,
};

/// C-ABI `extern struct` swept-shape cast descriptor with shape, start pose, sweep direction, max distance, and filter.
pub const ShapeCastDesc = extern struct {
    shape: ShapeDesc,
    origin: [3]f32,
    rotation: [4]f32,
    direction: [3]f32,
    max_distance: f32,
    filter: QueryFilter,
};

/// C-ABI `extern struct` shape-cast hit result containing hit entity/collider handles, sweep distance, point, and normal.
pub const ShapeCastHit = extern struct {
    entity: u64,
    collider_entity: u64 = 0,
    distance: f32,
    point: [3]f32,
    normal: [3]f32,
};

/// C-ABI `extern struct` overlap and proximity query filter without a callback predicate.
pub const OverlapFilter = extern struct {
    exclude_entity: u64,
    exclude_collider: u64 = 0,
    has_exclude: u8,
    has_exclude_collider: u8 = 0,
    include_sensors: u8,
    include_dynamic: u8 = 1,
    include_static: u8 = 1,
    include_kinematic: u8 = 1,
    reserved: [2]u8 = .{ 0, 0 },
    layers: u32,
};

/// C-ABI `extern struct` overlap query hit identifying the overlapping body `entity` and `collider_entity`.
pub const OverlapHit = extern struct {
    entity: u64,
    collider_entity: u64 = 0,
};

/// C-ABI `extern struct` posed shape-overlap query descriptor (`position` and unit quaternion `rotation`).
pub const OverlapShapeDesc = extern struct {
    shape: ShapeDesc,
    position: [3]f32,
    rotation: [4]f32,
    filter: QueryFilter,
};

/// C-ABI `extern struct` closest-point query result with hit handles, world-space surface point/normal, distance, and containment flag.
pub const ClosestPointResult = extern struct {
    entity: u64,
    collider_entity: u64 = 0,
    point: [3]f32,
    normal: [3]f32,
    distance: f32,
    is_inside: u8 = 0,
    reserved: [3]u8 = .{ 0, 0, 0 },
};

/// C-ABI `extern struct` angular or linear joint limit range `[min, max]` with optional spring stiffness and damping.
pub const JointLimit = extern struct {
    has_limit: u8 = 0,
    reserved: [3]u8 = .{ 0, 0, 0 },
    min: f32 = 0,
    max: f32 = 0,
    stiffness: f32 = 0,
    damping: f32 = 0,
};

/// C-ABI `extern struct` joint motor drive configuration (`target_velocity`, `target_position`, `max_force`, `stiffness`, `damping`).
pub const JointMotor = extern struct {
    has_motor: u8 = 0,
    enabled: u8 = 0,
    reserved: [2]u8 = .{ 0, 0 },
    target_velocity: f32 = 0,
    target_position: f32 = 0,
    max_force: f32 = 0,
    stiffness: f32 = 0,
    damping: f32 = 0,
};

/// C-ABI `extern struct` constraint joint descriptor (`kind` 0..4) connecting native body IDs `body_a` and `body_b`.
pub const JointDesc = extern struct {
    body_a: u64,
    body_b: u64,
    /// 0 = fixed, 1 = hinge, 2 = slider, 3 = ball, 4 = distance.
    kind: u8,
    collide_connected: u8 = 0,
    has_break_force: u8 = 0,
    has_break_torque: u8 = 0,
    has_cone_limit: u8 = 0,
    reserved: [3]u8 = .{ 0, 0, 0 },
    break_force: f32 = 0,
    break_torque: f32 = 0,
    anchor_a: [3]f32 = .{ 0, 0, 0 },
    anchor_b: [3]f32 = .{ 0, 0, 0 },
    rot_a: [4]f32 = .{ 0, 0, 0, 1 },
    rot_b: [4]f32 = .{ 0, 0, 0, 1 },
    axis_a: [3]f32 = .{ 0, 1, 0 },
    axis_b: [3]f32 = .{ 0, 1, 0 },
    limit: JointLimit = .{},
    motor: JointMotor = .{},
    cone_limit_angle: f32 = 0,
    min_distance: f32 = 0,
    max_distance: f32 = 0,
    stiffness: f32 = 0,
    damping: f32 = 0,
};

/// C-ABI `extern struct` physics event record (`kind` 0..3: contact, sleep, wake, or joint_broken) with optional contact/impulse data.
pub const CollisionEvent = extern struct {
    entity_a: u64,
    entity_b: u64,
    collider_entity_a: u64 = 0,
    collider_entity_b: u64 = 0,
    /// 0 = started, 1 = ended.
    phase: u8,
    is_sensor: u8,
    has_impulse: u8 = 0,
    /// 0 = contact, 1 = sleep, 2 = wake, 3 = joint_broken.
    kind: u8 = 0,
    normal: [3]f32,
    point: [3]f32 = .{ 0, 0, 0 },
    penetration_depth: f32 = 0,
    relative_velocity: [3]f32 = .{ 0, 0, 0 },
    impulse: f32,
};

/// Mutable solver contact settings exposed to `modify_contact_settings` hooks across the C ABI.
pub const ContactSettings = extern struct {
    friction: f32 = 0.5,
    restitution: f32 = 0.0,
    surface_velocity: [3]f32 = .{ 0, 0, 0 },
    mass_scale_a: f32 = 1.0,
    mass_scale_b: f32 = 1.0,
    is_sensor: u8 = 0,
    enabled: u8 = 1,
    reserved: [2]u8 = .{ 0, 0 },
};

/// Read-only contact metadata passed to `modify_contact_settings` hooks across the C ABI.
pub const ContactModInfo = extern struct {
    entity_a: u64,
    entity_b: u64,
    collider_entity_a: u64 = 0,
    collider_entity_b: u64 = 0,
    point: [3]f32 = .{ 0, 0, 0 },
    normal: [3]f32 = .{ 0, 0, 0 },
    penetration_depth: f32 = 0.0,
    is_sensor: u8 = 0,
    reserved: [3]u8 = .{ 0, 0, 0 },
};

/// C-ABI solver hooks for contact filtering/modification and body lifecycle observation.
pub const Hooks = extern struct {
    filter_contact: ?*const fn (ctx: ?*anyopaque, entity_a: u64, entity_b: u64) callconv(.c) bool = null,
    modify_contact: ?*const fn (ctx: ?*anyopaque, entity_a: u64, entity_b: u64, normal: *[3]f32) callconv(.c) void = null,
    modify_contact_settings: ?*const fn (ctx: ?*anyopaque, info: *const ContactModInfo, settings: *ContactSettings) callconv(.c) void = null,
    on_body_created: ?*const fn (ctx: ?*anyopaque, entity: u64, body_id: u64) callconv(.c) void = null,
    on_body_destroyed: ?*const fn (ctx: ?*anyopaque, entity: u64, body_id: u64) callconv(.c) void = null,
    context: ?*anyopaque = null,
};

/// Backend vtable implemented by a dynamic plugin.
/// `create_body`, `destroy_body`, `set_pose`, `get_pose`, and `step` are mandatory.
pub const Backend = extern struct {
    abi_version: u32 = ABI_VERSION,
    struct_size: u32 = @sizeOf(Backend),
    get_capabilities: ?*const fn (ctx: *anyopaque) callconv(.c) u64 = null,
    create_body: ?*const fn (ctx: *anyopaque, desc: *const BodyDesc, out_id: *u64) callconv(.c) i32 = null,
    destroy_body: ?*const fn (ctx: *anyopaque, body_id: u64) callconv(.c) void = null,
    update_body: ?*const fn (ctx: *anyopaque, body_id: u64, update: *const BodyUpdate) callconv(.c) void = null,
    create_collider: ?*const fn (ctx: *anyopaque, body_id: u64, desc: *const ColliderDesc, out_id: *u64) callconv(.c) i32 = null,
    destroy_collider: ?*const fn (ctx: *anyopaque, collider_id: u64) callconv(.c) void = null,
    update_collider: ?*const fn (ctx: *anyopaque, collider_id: u64, update: *const ColliderUpdate) callconv(.c) i32 = null,
    create_shape: ?*const fn (ctx: *anyopaque, desc: *const ShapeAssetDesc, out_id: *u64) callconv(.c) i32 = null,
    destroy_shape: ?*const fn (ctx: *anyopaque, shape_id: u64) callconv(.c) void = null,
    set_pose: ?*const fn (ctx: *anyopaque, body_id: u64, xf: *const Transform) callconv(.c) void = null,
    set_kinematic_target: ?*const fn (ctx: *anyopaque, body_id: u64, xf: *const Transform, dt: f32) callconv(.c) void = null,
    get_pose: ?*const fn (ctx: *anyopaque, body_id: u64, out: *Transform) callconv(.c) bool = null,
    set_velocity: ?*const fn (ctx: *anyopaque, body_id: u64, vel: *const Velocity) callconv(.c) void = null,
    get_velocity: ?*const fn (ctx: *anyopaque, body_id: u64, out: *Velocity) callconv(.c) bool = null,
    apply_force: ?*const fn (ctx: *anyopaque, body_id: u64, force: *const [3]f32, torque: *const [3]f32) callconv(.c) void = null,
    apply_impulse: ?*const fn (ctx: *anyopaque, body_id: u64, impulse: *const [3]f32, angular_impulse: *const [3]f32) callconv(.c) void = null,
    apply_force_at_point: ?*const fn (ctx: *anyopaque, body_id: u64, force: *const [3]f32, point: *const [3]f32) callconv(.c) void = null,
    apply_impulse_at_point: ?*const fn (ctx: *anyopaque, body_id: u64, impulse: *const [3]f32, point: *const [3]f32) callconv(.c) void = null,
    apply_torque: ?*const fn (ctx: *anyopaque, body_id: u64, torque: *const [3]f32) callconv(.c) void = null,
    get_point_velocity: ?*const fn (ctx: *anyopaque, body_id: u64, point: *const [3]f32, out_vel: *[3]f32) callconv(.c) bool = null,
    set_mass_properties: ?*const fn (ctx: *anyopaque, body_id: u64, mass_props: *const MassProperties) callconv(.c) void = null,
    sleep: ?*const fn (ctx: *anyopaque, body_id: u64) callconv(.c) void = null,
    wake_up: ?*const fn (ctx: *anyopaque, body_id: u64) callconv(.c) void = null,
    is_sleeping: ?*const fn (ctx: *anyopaque, body_id: u64, out_sleeping: *bool) callconv(.c) bool = null,
    get_body_bounds: ?*const fn (ctx: *anyopaque, body_id: u64, out_aabb: *Aabb) callconv(.c) bool = null,
    set_body_enabled: ?*const fn (ctx: *anyopaque, body_id: u64, enabled: bool) callconv(.c) void = null,
    get_body_state: ?*const fn (ctx: *anyopaque, body_id: u64, out_state: *BodyState) callconv(.c) bool = null,
    step: ?*const fn (ctx: *anyopaque, dt: f32, gravity: *const [3]f32) callconv(.c) i32 = null,
    raycast: ?*const fn (ctx: *anyopaque, desc: *const RaycastDesc, out: *RaycastHit) callconv(.c) bool = null,
    raycast_all: ?*const fn (
        ctx: *anyopaque,
        desc: *const RaycastDesc,
        out_hits: [*]RaycastHit,
        out_cap: usize,
        out_count: *usize,
        out_truncated: *bool,
    ) callconv(.c) i32 = null,
    shape_cast: ?*const fn (ctx: *anyopaque, desc: *const ShapeCastDesc, out: *ShapeCastHit) callconv(.c) bool = null,
    shape_cast_all: ?*const fn (
        ctx: *anyopaque,
        desc: *const ShapeCastDesc,
        out_hits: [*]ShapeCastHit,
        out_cap: usize,
        out_count: *usize,
        out_truncated: *bool,
    ) callconv(.c) i32 = null,
    overlap_sphere: ?*const fn (
        ctx: *anyopaque,
        center: *const [3]f32,
        radius: f32,
        filter: *const OverlapFilter,
        out_hits: [*]OverlapHit,
        out_cap: usize,
        out_count: *usize,
        out_truncated: *bool,
    ) callconv(.c) i32 = null,
    overlap_box: ?*const fn (
        ctx: *anyopaque,
        center: *const [3]f32,
        half_extents: *const [3]f32,
        rotation: *const [4]f32,
        filter: *const OverlapFilter,
        out_hits: [*]OverlapHit,
        out_cap: usize,
        out_count: *usize,
        out_truncated: *bool,
    ) callconv(.c) i32 = null,
    overlap_capsule: ?*const fn (
        ctx: *anyopaque,
        center: *const [3]f32,
        radius: f32,
        half_height: f32,
        rotation: *const [4]f32,
        filter: *const OverlapFilter,
        out_hits: [*]OverlapHit,
        out_cap: usize,
        out_count: *usize,
        out_truncated: *bool,
    ) callconv(.c) i32 = null,
    overlap_shape: ?*const fn (
        ctx: *anyopaque,
        desc: *const OverlapShapeDesc,
        out_hits: [*]OverlapHit,
        out_cap: usize,
        out_count: *usize,
        out_truncated: *bool,
    ) callconv(.c) i32 = null,
    closest_point: ?*const fn (
        ctx: *anyopaque,
        point: *const [3]f32,
        max_distance: f32,
        filter: *const OverlapFilter,
        out: *ClosestPointResult,
    ) callconv(.c) bool = null,
    intersects: ?*const fn (
        ctx: *anyopaque,
        shape: *const ShapeDesc,
        transform: *const Transform,
        filter: *const OverlapFilter,
    ) callconv(.c) bool = null,
    create_joint: ?*const fn (ctx: *anyopaque, body_a_id: u64, body_b_id: u64, desc: *const JointDesc, out_id: *u64) callconv(.c) i32 = null,
    destroy_joint: ?*const fn (ctx: *anyopaque, joint_id: u64) callconv(.c) void = null,
    update_joint: ?*const fn (ctx: *anyopaque, joint_id: u64, desc: *const JointDesc) callconv(.c) i32 = null,
    is_joint_broken: ?*const fn (ctx: *anyopaque, joint_id: u64, out_broken: *bool) callconv(.c) bool = null,
    drain_events: ?*const fn (ctx: *anyopaque, out_events: [*]CollisionEvent, out_cap: usize) callconv(.c) usize = null,
    clear_events: ?*const fn (ctx: *anyopaque) callconv(.c) usize = null,
    debug_draw: ?*const fn (ctx: *anyopaque, out_lines: [*]DebugLine, out_cap: usize) callconv(.c) usize = null,
    set_hooks: ?*const fn (ctx: *anyopaque, hooks: *const Hooks) callconv(.c) void = null,
};

/// C-ABI consumer API exposed as `engine.physics.c_api/2` for C/C++/Rust gameplay plugins.
pub const ZengyPhysicsApi = extern struct {
    abi_version: u32 = C_API_ABI_VERSION,
    struct_size: u32 = @sizeOf(ZengyPhysicsApi),
    context: ?*anyopaque = null,
    /// Returns `0` on hit, `1` (`QUERY_MISS`) on miss, or `< 0` on error/unsupported.
    raycast: ?*const fn (ctx: ?*anyopaque, desc: *const RaycastDesc, out: *RaycastHit) callconv(.c) i32 = null,
    raycast_all: ?*const fn (
        ctx: ?*anyopaque,
        desc: *const RaycastDesc,
        out_hits: [*]RaycastHit,
        out_cap: usize,
        out_count: *usize,
        out_truncated: *bool,
    ) callconv(.c) i32 = null,
    /// Returns `0` on hit, `1` (`QUERY_MISS`) on miss, or `< 0` on error/unsupported.
    shape_cast: ?*const fn (ctx: ?*anyopaque, desc: *const ShapeCastDesc, out: *ShapeCastHit) callconv(.c) i32 = null,
    overlap_sphere: ?*const fn (
        ctx: ?*anyopaque,
        center: *const [3]f32,
        radius: f32,
        filter: *const OverlapFilter,
        out_hits: [*]OverlapHit,
        out_cap: usize,
        out_count: *usize,
        out_truncated: *bool,
    ) callconv(.c) i32 = null,
    apply_impulse: ?*const fn (ctx: ?*anyopaque, entity: u64, impulse: *const [3]f32, angular_impulse: *const [3]f32) callconv(.c) i32 = null,
    apply_impulse_at_point: ?*const fn (ctx: ?*anyopaque, entity: u64, impulse: *const [3]f32, point: *const [3]f32) callconv(.c) i32 = null,
    apply_force: ?*const fn (ctx: ?*anyopaque, entity: u64, force: *const [3]f32, torque: *const [3]f32) callconv(.c) i32 = null,
    apply_force_at_point: ?*const fn (ctx: ?*anyopaque, entity: u64, force: *const [3]f32, point: *const [3]f32) callconv(.c) i32 = null,
    get_pose: ?*const fn (ctx: ?*anyopaque, entity: u64, out: *Transform) callconv(.c) bool = null,
    set_pose: ?*const fn (ctx: ?*anyopaque, entity: u64, xf: *const Transform) callconv(.c) i32 = null,
    set_velocity: ?*const fn (ctx: ?*anyopaque, entity: u64, vel: *const Velocity) callconv(.c) i32 = null,
    get_velocity: ?*const fn (ctx: ?*anyopaque, entity: u64, out: *Velocity) callconv(.c) bool = null,
    is_sleeping: ?*const fn (ctx: ?*anyopaque, entity: u64, out_sleeping: *bool) callconv(.c) i32 = null,
    wake_up: ?*const fn (ctx: ?*anyopaque, entity: u64) callconv(.c) i32 = null,
    sleep: ?*const fn (ctx: ?*anyopaque, entity: u64) callconv(.c) i32 = null,
};

/// Host-controlled attachment point with exclusive ownership, config, and lifecycle callbacks.
pub const Slot = extern struct {
    abi_version: u32 = ABI_VERSION,
    struct_size: u32 = @sizeOf(Slot),
    owner_id: u64 = 0,
    vtable: ?*const Backend = null,
    ctx: ?*anyopaque = null,
    host_ctx: ?*anyopaque = null,
    attach_fn: ?*const fn (host_ctx: *anyopaque, owner_id: u64, vt: *const Backend, ctx: *anyopaque) callconv(.c) i32 = null,
    detach_fn: ?*const fn (host_ctx: *anyopaque, owner_id: u64) callconv(.c) i32 = null,
    config: Config = .{},
};

/// True when `vt` was built against a compatible ABI and exact struct layout.
pub fn isCompatible(vt: *const Backend) bool {
    return vt.abi_version == ABI_VERSION and vt.struct_size == @sizeOf(Backend);
}

/// True when `vt` implements every mandatory rigid-body lifecycle, pose, and step callback,
/// and all advertised capabilities have matching non-null callbacks.
pub fn hasRequiredOps(vt: *const Backend, ctx: ?*anyopaque) bool {
    const core_ok = vt.create_body != null and
        vt.destroy_body != null and
        vt.set_pose != null and
        vt.get_pose != null and
        vt.step != null;
    if (!core_ok) return false;

    // Inseparable lifecycle and velocity groups.
    if ((vt.create_collider != null) != (vt.destroy_collider != null)) return false;
    if (vt.update_collider != null and vt.create_collider == null) return false;
    if ((vt.create_shape != null) != (vt.destroy_shape != null)) return false;
    if ((vt.create_joint != null) != (vt.destroy_joint != null)) return false;
    if (vt.update_joint != null and vt.create_joint == null) return false;
    if ((vt.set_velocity != null) != (vt.get_velocity != null)) return false;

    if (vt.get_capabilities) |cap_fn| {
        if (ctx) |c| {
            const caps: capabilities.BackendCapabilities = @bitCast(cap_fn(c));
            if (caps.raycast and vt.raycast == null) return false;
            if (caps.raycast_all and vt.raycast_all == null) return false;
            if (caps.shape_cast and vt.shape_cast == null) return false;
            if (caps.shape_cast_all and vt.shape_cast_all == null) return false;
            if (caps.overlap and vt.overlap_sphere == null) return false;
            if (caps.closest_point and vt.closest_point == null) return false;
            if (caps.intersects and vt.intersects == null) return false;
            if (caps.shape_assets and (vt.create_shape == null or vt.destroy_shape == null)) return false;
            if (caps.joints and (vt.create_joint == null or vt.destroy_joint == null or vt.update_joint == null)) return false;
            if (caps.point_forces and (vt.apply_force_at_point == null or
                vt.apply_impulse_at_point == null or
                vt.apply_torque == null or
                vt.get_point_velocity == null)) return false;
            if (caps.body_bounds and vt.get_body_bounds == null) return false;
            if ((caps.collision_events or caps.sensors or caps.sensor_events) and vt.drain_events == null) return false;
            if ((caps.contact_hooks or caps.contact_modification) and vt.set_hooks == null) return false;
            if (caps.debug_draw and vt.debug_draw == null) return false;
        }
    }
    return true;
}

/// Plugin-side check of the slot handed out by the host.
pub fn slotIsCompatible(slot: *const Slot) bool {
    return slot.abi_version == ABI_VERSION and slot.struct_size == @sizeOf(Slot);
}

fn statusToError(rc: i32) capabilities.PhysicsError {
    return switch (rc) {
        ALREADY_ATTACHED => error.BackendAlreadyRegistered,
        INVALID_OWNER => error.InvalidBackendOwner,
        INCOMPLETE_VTABLE => error.IncompleteBackendVTable,
        UNSUPPORTED => error.UnsupportedPhysicsCapability,
        else => error.BackendFailed,
    };
}

/// Exclusively attaches a C-ABI plugin backend to `slot`.
/// Validates ABI compatibility, mandatory vtable callbacks, capability consistency, and ownership.
pub fn attachPlugin(slot: *Slot, owner_id: u64, vt: *const Backend, ctx: *anyopaque) capabilities.PhysicsError!void {
    if (owner_id == 0) return error.InvalidBackendOwner;
    if (!slotIsCompatible(slot) or !isCompatible(vt)) return error.BackendFailed;
    if (!hasRequiredOps(vt, ctx)) return error.IncompleteBackendVTable;
    if (slot.attach_fn) |fn_attach| {
        const hctx = slot.host_ctx orelse return error.BackendFailed;
        const rc = fn_attach(hctx, owner_id, vt, ctx);
        if (rc != OK) return statusToError(rc);
        return;
    }
    if (slot.owner_id != 0 or slot.vtable != null or slot.ctx != null) {
        return error.BackendAlreadyRegistered;
    }
    slot.owner_id = owner_id;
    slot.vtable = vt;
    slot.ctx = ctx;
}

/// Detaches a C-ABI plugin backend only if `owner_id` matches the active owner.
pub fn detachPlugin(slot: *Slot, owner_id: u64) bool {
    if (owner_id == 0 or slot.owner_id != owner_id) return false;
    if (slot.detach_fn) |fn_detach| {
        const hctx = slot.host_ctx orelse return false;
        return fn_detach(hctx, owner_id) == OK;
    }
    if (slot.vtable) |vt| {
        if (slot.ctx) |ctx| {
            if (vt.set_hooks) |set_hooks_fn| {
                const empty_hooks: Hooks = .{};
                set_hooks_fn(ctx, &empty_hooks);
            }
            clearHooksForContext(ctx);
        }
    }
    slot.vtable = null;
    slot.ctx = null;
    slot.owner_id = 0;
    return true;
}

// ---------------------------------------------------------------------------------------------
// Conversions between Zig contract types and C-ABI extern types.
// ---------------------------------------------------------------------------------------------

/// Converts a Zig `ColliderShape` into a C-ABI `ShapeDesc`.
pub fn shapeToC(s: components.ColliderShape) ShapeDesc {
    return switch (s) {
        .box => |b| .{ .shape_kind = 0, .dims = .{ b.half_x, b.half_y, b.half_z } },
        .sphere => |sp| .{ .shape_kind = 1, .dims = .{ sp.radius, 0, 0 } },
        .capsule => |cap| .{ .shape_kind = 2, .dims = .{ cap.radius, cap.half_height, 0 } },
        .cylinder => |cyl| .{ .shape_kind = 3, .dims = .{ cyl.radius, cyl.half_height, 0 } },
        .asset => |h| .{ .shape_kind = 4, .shape_asset_id = h.id },
    };
}

/// Converts a C-ABI `ShapeDesc` into a Zig `ColliderShape`.
pub fn shapeFromC(d: ShapeDesc) components.ColliderShape {
    return switch (d.shape_kind) {
        0 => .{ .box = .{ .half_x = d.dims[0], .half_y = d.dims[1], .half_z = d.dims[2] } },
        1 => .{ .sphere = .{ .radius = d.dims[0] } },
        2 => .{ .capsule = .{ .radius = d.dims[0], .half_height = d.dims[1] } },
        3 => .{ .cylinder = .{ .radius = d.dims[0], .half_height = d.dims[1] } },
        else => .{ .asset = .{ .id = d.shape_asset_id } },
    };
}

/// Converts a Zig `interface.ColliderDesc` into a C-ABI `ColliderDesc`.
pub fn colliderDescToC(c: interface.ColliderDesc) ColliderDesc {
    const cs = shapeToC(c.shape);
    return .{
        .entity = @bitCast(c.entity),
        .shape_kind = cs.shape_kind,
        .is_sensor = @intFromBool(c.is_sensor),
        .dims = cs.dims,
        .shape_asset_id = cs.shape_asset_id,
        .local_translation = c.local_translation,
        .local_rotation = c.local_rotation,
        .friction = c.material.friction,
        .restitution = c.material.restitution,
        .layer_memberships = c.layers.memberships,
        .layer_filters = c.layers.filters,
    };
}

/// Converts a C-ABI `ColliderDesc` into a Zig `interface.ColliderDesc`.
pub fn colliderDescFromC(d: ColliderDesc) interface.ColliderDesc {
    return .{
        .entity = @bitCast(d.entity),
        .shape = shapeFromC(.{
            .shape_kind = d.shape_kind,
            .dims = d.dims,
            .shape_asset_id = d.shape_asset_id,
        }),
        .local_translation = d.local_translation,
        .local_rotation = d.local_rotation,
        .material = .{ .friction = d.friction, .restitution = d.restitution },
        .layers = .{ .memberships = d.layer_memberships, .filters = d.layer_filters },
        .is_sensor = d.is_sensor != 0,
    };
}

/// Converts a Zig `interface.ColliderUpdate` into a C-ABI `ColliderUpdate`.
pub fn colliderUpdateToC(u: interface.ColliderUpdate) ColliderUpdate {
    var out: ColliderUpdate = .{
        .has_shape = @intFromBool(u.shape != null),
        .shape_kind = 0,
        .is_sensor = @intFromBool(u.is_sensor),
        .dims = .{ 0, 0, 0 },
        .local_translation = u.local_translation,
        .local_rotation = u.local_rotation,
        .friction = u.material.friction,
        .restitution = u.material.restitution,
        .layer_memberships = u.layers.memberships,
        .layer_filters = u.layers.filters,
    };
    if (u.shape) |s| {
        const cs = shapeToC(s);
        out.shape_kind = cs.shape_kind;
        out.dims = cs.dims;
        out.shape_asset_id = cs.shape_asset_id;
    }
    return out;
}

/// Converts a C-ABI `ColliderUpdate` into a Zig `interface.ColliderUpdate`.
pub fn colliderUpdateFromC(u: ColliderUpdate) interface.ColliderUpdate {
    return .{
        .shape = if (u.has_shape != 0) shapeFromC(.{
            .shape_kind = u.shape_kind,
            .dims = u.dims,
            .shape_asset_id = u.shape_asset_id,
        }) else null,
        .local_translation = u.local_translation,
        .local_rotation = u.local_rotation,
        .material = .{ .friction = u.friction, .restitution = u.restitution },
        .layers = .{ .memberships = u.layer_memberships, .filters = u.layer_filters },
        .is_sensor = u.is_sensor != 0,
    };
}

fn lockAxesMask(a: components.LockedAxes) u8 {
    var m: u8 = 0;
    if (a.lock_translation_x) m |= 1 << 0;
    if (a.lock_translation_y) m |= 1 << 1;
    if (a.lock_translation_z) m |= 1 << 2;
    if (a.lock_rotation_x) m |= 1 << 3;
    if (a.lock_rotation_y) m |= 1 << 4;
    if (a.lock_rotation_z) m |= 1 << 5;
    return m;
}

fn lockAxesFromMask(m: u8) components.LockedAxes {
    return .{
        .lock_translation_x = (m & (1 << 0)) != 0,
        .lock_translation_y = (m & (1 << 1)) != 0,
        .lock_translation_z = (m & (1 << 2)) != 0,
        .lock_rotation_x = (m & (1 << 3)) != 0,
        .lock_rotation_y = (m & (1 << 4)) != 0,
        .lock_rotation_z = (m & (1 << 5)) != 0,
    };
}

/// Converts a Zig `interface.BodyDesc` into a C-ABI `BodyDesc`, populating a default collider when `initial_collider` is null.
pub fn bodyDescToC(desc: interface.BodyDesc) BodyDesc {
    const empty_col: ColliderDesc = .{
        .shape_kind = 0,
        .is_sensor = 0,
        .dims = .{ 0.5, 0.5, 0.5 },
        .local_translation = .{ 0, 0, 0 },
        .local_rotation = .{ 0, 0, 0, 1 },
        .friction = 0.5,
        .restitution = 0.0,
        .layer_memberships = 0xFFFF_FFFF,
        .layer_filters = 0xFFFF_FFFF,
    };
    return .{
        .entity = @bitCast(desc.entity),
        .pose = .{ .pos = desc.pose.pos, .rot = desc.pose.rot },
        .body_type = switch (desc.body.body_type) {
            .dynamic => 0,
            .static => 1,
            .kinematic => 2,
        },
        .lock_rotation = @intFromBool(desc.body.lock_rotation),
        .can_sleep = @intFromBool(desc.body.can_sleep),
        .start_asleep = @intFromBool(desc.body.start_asleep),
        .ccd = @intFromBool(desc.ccd),
        .has_initial_collider = @intFromBool(desc.initial_collider != null),
        .lock_axes_mask = lockAxesMask(desc.locked_axes),
        .has_inertia_diagonal = @intFromBool(desc.mass_properties.inertia_diagonal != null),
        .mass = desc.mass_properties.mass,
        .center_of_mass = desc.mass_properties.center_of_mass,
        .inertia_diagonal = desc.mass_properties.inertia_diagonal orelse .{ 0, 0, 0 },
        .linear_damping = desc.body.linear_damping,
        .angular_damping = desc.body.angular_damping,
        .gravity_scale = desc.gravity_scale.scale,
        .initial_collider = if (desc.initial_collider) |ic| colliderDescToC(ic) else empty_col,
    };
}

/// Converts a C-ABI `BodyDesc` into a Zig `interface.BodyDesc`.
pub fn bodyDescFromC(d: BodyDesc) interface.BodyDesc {
    return .{
        .entity = @bitCast(d.entity),
        .pose = .{ .pos = d.pose.pos, .rot = d.pose.rot },
        .body = .{
            .body_type = switch (d.body_type) {
                0 => .dynamic,
                1 => .static,
                else => .kinematic,
            },
            .linear_damping = d.linear_damping,
            .angular_damping = d.angular_damping,
            .can_sleep = d.can_sleep != 0,
            .start_asleep = d.start_asleep != 0,
            .lock_rotation = d.lock_rotation != 0,
        },
        .mass_properties = .{
            .mass = d.mass,
            .center_of_mass = d.center_of_mass,
            .inertia_diagonal = if (d.has_inertia_diagonal != 0) d.inertia_diagonal else null,
        },
        .gravity_scale = .{ .scale = d.gravity_scale },
        .locked_axes = lockAxesFromMask(d.lock_axes_mask),
        .ccd = d.ccd != 0,
        .initial_collider = if (d.has_initial_collider != 0) colliderDescFromC(d.initial_collider) else null,
    };
}

/// Converts a Zig `interface.BodyUpdate` into a C-ABI `BodyUpdate`.
pub fn bodyUpdateToC(u: interface.BodyUpdate) BodyUpdate {
    return .{
        .body_type = switch (u.body_type) {
            .dynamic => 0,
            .static => 1,
            .kinematic => 2,
        },
        .can_sleep = @intFromBool(u.can_sleep),
        .ccd = @intFromBool(u.ccd),
        .lock_axes_mask = lockAxesMask(u.locked_axes),
        .has_inertia_diagonal = @intFromBool(u.mass_properties.inertia_diagonal != null),
        .mass = u.mass_properties.mass,
        .center_of_mass = u.mass_properties.center_of_mass,
        .inertia_diagonal = u.mass_properties.inertia_diagonal orelse .{ 0, 0, 0 },
        .linear_damping = u.linear_damping,
        .angular_damping = u.angular_damping,
        .gravity_scale = u.gravity_scale,
    };
}

/// Converts a C-ABI `BodyUpdate` into a Zig `interface.BodyUpdate`.
pub fn bodyUpdateFromC(u: BodyUpdate) interface.BodyUpdate {
    return .{
        .body_type = switch (u.body_type) {
            0 => .dynamic,
            1 => .static,
            else => .kinematic,
        },
        .linear_damping = u.linear_damping,
        .angular_damping = u.angular_damping,
        .mass_properties = .{
            .mass = u.mass,
            .center_of_mass = u.center_of_mass,
            .inertia_diagonal = if (u.has_inertia_diagonal != 0) u.inertia_diagonal else null,
        },
        .gravity_scale = u.gravity_scale,
        .locked_axes = lockAxesFromMask(u.lock_axes_mask),
        .can_sleep = u.can_sleep != 0,
        .ccd = u.ccd != 0,
    };
}

fn velocityToC(v: components.Velocity) Velocity {
    return .{ .linear = v.linear, .angular = v.angular };
}

fn velocityFromC(v: Velocity) components.Velocity {
    return .{ .linear = v.linear, .angular = v.angular };
}

/// Converts a Zig `queries.QueryFilter` into a C-ABI `QueryFilter` (leaving `predicate` null across the ABI boundary).
pub fn queryFilterToC(f: queries.QueryFilter) QueryFilter {
    return .{
        .exclude_entity = if (f.exclude_entity) |e| @bitCast(e) else 0,
        .exclude_collider = if (f.exclude_collider) |e| @bitCast(e) else 0,
        .has_exclude = @intFromBool(f.exclude_entity != null),
        .has_exclude_collider = @intFromBool(f.exclude_collider != null),
        .include_sensors = @intFromBool(f.include_sensors),
        .include_dynamic = @intFromBool(f.include_dynamic),
        .include_static = @intFromBool(f.include_static),
        .include_kinematic = @intFromBool(f.include_kinematic),
        .layers = f.layers,
        .predicate = null,
        .predicate_ctx = f.predicate_ctx,
    };
}

/// Converts a C-ABI `QueryFilter` into a Zig `queries.QueryFilter` (leaving `predicate` null).
pub fn queryFilterFromC(f: QueryFilter) queries.QueryFilter {
    return .{
        .exclude_entity = if (f.has_exclude != 0) @bitCast(f.exclude_entity) else null,
        .exclude_collider = if (f.has_exclude_collider != 0) @bitCast(f.exclude_collider) else null,
        .layers = f.layers,
        .include_sensors = f.include_sensors != 0,
        .include_dynamic = f.include_dynamic != 0,
        .include_static = f.include_static != 0,
        .include_kinematic = f.include_kinematic != 0,
        .predicate = null,
        .predicate_ctx = f.predicate_ctx,
    };
}

/// Converts a Zig `queries.QueryFilter` into a C-ABI `OverlapFilter`.
pub fn overlapFilterToC(f: queries.QueryFilter) OverlapFilter {
    return .{
        .exclude_entity = if (f.exclude_entity) |e| @bitCast(e) else 0,
        .exclude_collider = if (f.exclude_collider) |e| @bitCast(e) else 0,
        .has_exclude = @intFromBool(f.exclude_entity != null),
        .has_exclude_collider = @intFromBool(f.exclude_collider != null),
        .include_sensors = @intFromBool(f.include_sensors),
        .include_dynamic = @intFromBool(f.include_dynamic),
        .include_static = @intFromBool(f.include_static),
        .include_kinematic = @intFromBool(f.include_kinematic),
        .layers = f.layers,
    };
}

/// Converts a C-ABI `OverlapFilter` into a Zig `queries.QueryFilter`.
pub fn overlapFilterFromC(f: OverlapFilter) queries.QueryFilter {
    return .{
        .exclude_entity = if (f.has_exclude != 0) @bitCast(f.exclude_entity) else null,
        .exclude_collider = if (f.has_exclude_collider != 0) @bitCast(f.exclude_collider) else null,
        .layers = f.layers,
        .include_sensors = f.include_sensors != 0,
        .include_dynamic = f.include_dynamic != 0,
        .include_static = f.include_static != 0,
        .include_kinematic = f.include_kinematic != 0,
    };
}

/// Converts a Zig `queries.RaycastDesc` into a C-ABI `RaycastDesc`.
pub fn raycastDescToC(desc: queries.RaycastDesc) RaycastDesc {
    return .{
        .origin = desc.origin,
        .direction = desc.direction,
        .max_distance = desc.max_distance,
        .exclude_entity = if (desc.filter.exclude_entity) |e| @bitCast(e) else 0,
        .exclude_collider = if (desc.filter.exclude_collider) |e| @bitCast(e) else 0,
        .has_exclude = @intFromBool(desc.filter.exclude_entity != null),
        .has_exclude_collider = @intFromBool(desc.filter.exclude_collider != null),
        .include_sensors = @intFromBool(desc.filter.include_sensors),
        .include_dynamic = @intFromBool(desc.filter.include_dynamic),
        .include_static = @intFromBool(desc.filter.include_static),
        .include_kinematic = @intFromBool(desc.filter.include_kinematic),
        .layers = desc.filter.layers,
    };
}

/// Converts a C-ABI `RaycastDesc` into a Zig `queries.RaycastDesc`.
pub fn raycastDescFromC(desc: RaycastDesc) queries.RaycastDesc {
    return .{
        .origin = desc.origin,
        .direction = desc.direction,
        .max_distance = desc.max_distance,
        .filter = .{
            .exclude_entity = if (desc.has_exclude != 0) @bitCast(desc.exclude_entity) else null,
            .exclude_collider = if (desc.has_exclude_collider != 0) @bitCast(desc.exclude_collider) else null,
            .layers = desc.layers,
            .include_sensors = desc.include_sensors != 0,
            .include_dynamic = desc.include_dynamic != 0,
            .include_static = desc.include_static != 0,
            .include_kinematic = desc.include_kinematic != 0,
        },
    };
}

/// Converts a Zig `components.Joint` and native body IDs into a C-ABI `JointDesc`.
pub fn jointToC(body_a_id: u64, body_b_id: u64, j: components.Joint) JointDesc {
    var out: JointDesc = .{
        .body_a = body_a_id,
        .body_b = body_b_id,
        .kind = 0,
        .collide_connected = @intFromBool(j.collide_connected),
        .has_break_force = @intFromBool(j.break_force != null),
        .has_break_torque = @intFromBool(j.break_torque != null),
        .break_force = j.break_force orelse 0,
        .break_torque = j.break_torque orelse 0,
    };
    switch (j.kind) {
        .fixed => |f| {
            out.kind = 0;
            out.anchor_a = f.anchor_a;
            out.anchor_b = f.anchor_b;
            out.rot_a = f.rot_a;
            out.rot_b = f.rot_b;
        },
        .hinge => |h| {
            out.kind = 1;
            out.anchor_a = h.anchor_a;
            out.anchor_b = h.anchor_b;
            out.axis_a = h.axis_a;
            out.axis_b = h.axis_b;
            if (h.limits) |l| {
                out.limit = .{ .has_limit = 1, .min = l.min, .max = l.max, .stiffness = l.stiffness, .damping = l.damping };
            }
            if (h.motor) |m| {
                out.motor = .{
                    .has_motor = 1,
                    .enabled = @intFromBool(m.enabled),
                    .target_velocity = m.target_velocity,
                    .target_position = m.target_position,
                    .max_force = m.max_force,
                    .stiffness = m.stiffness,
                    .damping = m.damping,
                };
            }
        },
        .slider => |s| {
            out.kind = 2;
            out.anchor_a = s.anchor_a;
            out.anchor_b = s.anchor_b;
            out.axis_a = s.axis_a;
            out.axis_b = s.axis_b;
            if (s.limits) |l| {
                out.limit = .{ .has_limit = 1, .min = l.min, .max = l.max, .stiffness = l.stiffness, .damping = l.damping };
            }
            if (s.motor) |m| {
                out.motor = .{
                    .has_motor = 1,
                    .enabled = @intFromBool(m.enabled),
                    .target_velocity = m.target_velocity,
                    .target_position = m.target_position,
                    .max_force = m.max_force,
                    .stiffness = m.stiffness,
                    .damping = m.damping,
                };
            }
        },
        .ball => |b| {
            out.kind = 3;
            out.anchor_a = b.anchor_a;
            out.anchor_b = b.anchor_b;
            out.has_cone_limit = @intFromBool(b.cone_limit_angle != null);
            out.cone_limit_angle = b.cone_limit_angle orelse 0;
        },
        .distance => |d| {
            out.kind = 4;
            out.anchor_a = d.anchor_a;
            out.anchor_b = d.anchor_b;
            out.min_distance = d.min_distance;
            out.max_distance = d.max_distance;
            out.stiffness = d.stiffness;
            out.damping = d.damping;
        },
    }
    return out;
}

/// Converts a C-ABI `JointDesc` into a Zig `components.Joint` with `EntityHandle.invalid` endpoints.
pub fn jointFromC(d: JointDesc) components.Joint {
    const lim: ?components.JointLimit = if (d.limit.has_limit != 0) .{
        .min = d.limit.min,
        .max = d.limit.max,
        .stiffness = d.limit.stiffness,
        .damping = d.limit.damping,
    } else null;
    const mot: ?components.JointMotor = if (d.motor.has_motor != 0) .{
        .target_velocity = d.motor.target_velocity,
        .target_position = d.motor.target_position,
        .max_force = d.motor.max_force,
        .stiffness = d.motor.stiffness,
        .damping = d.motor.damping,
        .enabled = d.motor.enabled != 0,
    } else null;
    const kind: components.JointKind = switch (d.kind) {
        0 => .{ .fixed = .{
            .anchor_a = d.anchor_a,
            .anchor_b = d.anchor_b,
            .rot_a = d.rot_a,
            .rot_b = d.rot_b,
        } },
        1 => .{ .hinge = .{
            .anchor_a = d.anchor_a,
            .anchor_b = d.anchor_b,
            .axis_a = d.axis_a,
            .axis_b = d.axis_b,
            .limits = lim,
            .motor = mot,
        } },
        2 => .{ .slider = .{
            .anchor_a = d.anchor_a,
            .anchor_b = d.anchor_b,
            .axis_a = d.axis_a,
            .axis_b = d.axis_b,
            .limits = lim,
            .motor = mot,
        } },
        3 => .{ .ball = .{
            .anchor_a = d.anchor_a,
            .anchor_b = d.anchor_b,
            .cone_limit_angle = if (d.has_cone_limit != 0) d.cone_limit_angle else null,
        } },
        else => .{ .distance = .{
            .anchor_a = d.anchor_a,
            .anchor_b = d.anchor_b,
            .min_distance = d.min_distance,
            .max_distance = d.max_distance,
            .stiffness = d.stiffness,
            .damping = d.damping,
        } },
    };
    return .{
        .body_a = engine.EntityHandle.invalid,
        .body_b = engine.EntityHandle.invalid,
        .collide_connected = d.collide_connected != 0,
        .break_force = if (d.has_break_force != 0) d.break_force else null,
        .break_torque = if (d.has_break_torque != 0) d.break_torque else null,
        .kind = kind,
    };
}

const HookSlot = struct {
    c_hooks: Hooks = .{},
};

var hook_slots_lock: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var hook_slots_map: std.AutoHashMapUnmanaged(usize, *HookSlot) = .empty;

fn hookAllocator() std.mem.Allocator {
    return if (builtin.link_libc) std.heap.c_allocator else std.heap.page_allocator;
}

fn lockHookSlots() void {
    while (hook_slots_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn unlockHookSlots() void {
    hook_slots_lock.store(false, .release);
}

fn storeHooksForContext(ctx: *anyopaque, c_hooks: *const Hooks) ?*anyopaque {
    const key = @intFromPtr(ctx);
    const alloc = hookAllocator();
    lockHookSlots();
    defer unlockHookSlots();
    const target: *HookSlot = if (hook_slots_map.get(key)) |existing|
        existing
    else blk: {
        const created = alloc.create(HookSlot) catch return null;
        created.* = .{};
        hook_slots_map.put(alloc, key, created) catch {
            alloc.destroy(created);
            return null;
        };
        break :blk created;
    };
    target.c_hooks = c_hooks.*;
    return @ptrCast(&target.c_hooks);
}

/// Removes and frees any C-ABI hook slot associated with backend context `ctx`.
pub fn clearHooksForContext(ctx: *anyopaque) void {
    const key = @intFromPtr(ctx);
    lockHookSlots();
    defer unlockHookSlots();
    if (hook_slots_map.fetchRemove(key)) |kv| {
        hookAllocator().destroy(kv.value);
    }
}

/// Returns `true` if a C-ABI hook slot is currently registered for `ctx`.
pub fn hasHooksForContext(ctx: *anyopaque) bool {
    const key = @intFromPtr(ctx);
    lockHookSlots();
    defer unlockHookSlots();
    return hook_slots_map.contains(key);
}

/// Builds a static C vtable from a Zig backend type `B` (plugin side).
pub fn vtableFor(comptime B: type) *const Backend {
    const Impl = struct {
        fn self(ctx: *anyopaque) *B {
            return @ptrCast(@alignCast(ctx));
        }

        fn getCapabilities(ctx: *anyopaque) callconv(.c) u64 {
            if (@hasDecl(B, "capabilities")) {
                return @bitCast(self(ctx).capabilities());
            }
            return @bitCast(capabilities.BackendCapabilities{ .rigid_bodies = true });
        }

        fn createBody(ctx: *anyopaque, desc: *const BodyDesc, out_id: *u64) callconv(.c) i32 {
            out_id.* = self(ctx).createBody(bodyDescFromC(desc.*)) catch return FAILED;
            return OK;
        }

        fn destroyBody(ctx: *anyopaque, body_id: u64) callconv(.c) void {
            self(ctx).destroyBody(body_id);
        }

        fn updateBody(ctx: *anyopaque, body_id: u64, update: *const BodyUpdate) callconv(.c) void {
            self(ctx).updateBody(body_id, bodyUpdateFromC(update.*));
        }

        fn createCollider(ctx: *anyopaque, body_id: u64, desc: *const ColliderDesc, out_id: *u64) callconv(.c) i32 {
            out_id.* = self(ctx).createCollider(body_id, colliderDescFromC(desc.*)) catch return FAILED;
            return OK;
        }

        fn destroyCollider(ctx: *anyopaque, collider_id: u64) callconv(.c) void {
            self(ctx).destroyCollider(collider_id);
        }

        fn updateCollider(ctx: *anyopaque, collider_id: u64, update: *const ColliderUpdate) callconv(.c) i32 {
            const res = self(ctx).updateCollider(collider_id, colliderUpdateFromC(update.*));
            if (@typeInfo(@TypeOf(res)) == .error_union) {
                res catch return FAILED;
            }
            return OK;
        }

        fn createShape(ctx: *anyopaque, desc: *const ShapeAssetDesc, out_id: *u64) callconv(.c) i32 {
            var stack_children: [64]interface.CompoundChildDesc = undefined;
            var heap_children: ?[]interface.CompoundChildDesc = null;
            defer if (heap_children) |hc| std.heap.page_allocator.free(hc);

            const zig_desc: interface.ShapeAssetDesc = switch (desc.kind) {
                0 => .{ .convex_hull = .{
                    .points = if (desc.points_or_vertices) |p| p[0..desc.point_or_vertex_count] else &.{},
                } },
                1 => .{ .triangle_mesh = .{
                    .vertices = if (desc.points_or_vertices) |v| v[0..desc.point_or_vertex_count] else &.{},
                    .indices = if (desc.indices) |idx| idx[0..desc.index_count] else &.{},
                } },
                2 => .{ .heightfield = .{
                    .rows = desc.rows,
                    .cols = desc.cols,
                    .heights = if (desc.heights) |h| h[0 .. @as(usize, desc.rows) * @as(usize, desc.cols)] else &.{},
                    .scale = desc.scale,
                } },
                3 => blk: {
                    const count = desc.child_count;
                    const slice: []interface.CompoundChildDesc = if (count <= stack_children.len)
                        stack_children[0..count]
                    else sblk: {
                        heap_children = std.heap.page_allocator.alloc(interface.CompoundChildDesc, count) catch return FAILED;
                        break :sblk heap_children.?;
                    };
                    if (desc.children) |ch| {
                        for (0..count) |i| {
                            slice[i] = .{
                                .shape = shapeFromC(ch[i].shape),
                                .local_translation = ch[i].local_translation,
                                .local_rotation = ch[i].local_rotation,
                            };
                        }
                    }
                    break :blk .{ .compound = .{ .children = slice } };
                },
                else => .{ .custom = .{
                    .type_tag = desc.type_tag,
                    .data = if (desc.custom_data) |d| d[0..desc.custom_data_len] else &.{},
                } },
            };
            out_id.* = self(ctx).createShape(zig_desc) catch return FAILED;
            return OK;
        }

        fn destroyShape(ctx: *anyopaque, shape_id: u64) callconv(.c) void {
            self(ctx).destroyShape(shape_id);
        }

        fn setPose(ctx: *anyopaque, body_id: u64, xf: *const Transform) callconv(.c) void {
            self(ctx).setPose(body_id, .{ .pos = xf.pos, .rot = xf.rot });
        }

        fn setKinematicTarget(ctx: *anyopaque, body_id: u64, xf: *const Transform, dt: f32) callconv(.c) void {
            self(ctx).setKinematicTarget(body_id, .{ .pos = xf.pos, .rot = xf.rot }, dt);
        }

        fn getPose(ctx: *anyopaque, body_id: u64, out: *Transform) callconv(.c) bool {
            const t = self(ctx).getPose(body_id) orelse return false;
            out.* = .{ .pos = t.pos, .rot = t.rot };
            return true;
        }

        fn setVelocity(ctx: *anyopaque, body_id: u64, vel: *const Velocity) callconv(.c) void {
            self(ctx).setVelocity(body_id, velocityFromC(vel.*));
        }

        fn getVelocity(ctx: *anyopaque, body_id: u64, out: *Velocity) callconv(.c) bool {
            const v = self(ctx).getVelocity(body_id) orelse return false;
            out.* = velocityToC(v);
            return true;
        }

        fn applyForce(ctx: *anyopaque, body_id: u64, force: *const [3]f32, torque: *const [3]f32) callconv(.c) void {
            self(ctx).applyForce(body_id, force.*, torque.*);
        }

        fn applyImpulse(ctx: *anyopaque, body_id: u64, impulse: *const [3]f32, angular_impulse: *const [3]f32) callconv(.c) void {
            self(ctx).applyImpulse(body_id, impulse.*, angular_impulse.*);
        }

        fn applyForceAtPoint(ctx: *anyopaque, body_id: u64, force: *const [3]f32, point: *const [3]f32) callconv(.c) void {
            self(ctx).applyForceAtPoint(body_id, force.*, point.*);
        }

        fn applyImpulseAtPoint(ctx: *anyopaque, body_id: u64, impulse: *const [3]f32, point: *const [3]f32) callconv(.c) void {
            self(ctx).applyImpulseAtPoint(body_id, impulse.*, point.*);
        }

        fn applyTorque(ctx: *anyopaque, body_id: u64, torque: *const [3]f32) callconv(.c) void {
            self(ctx).applyTorque(body_id, torque.*);
        }

        fn getPointVelocity(ctx: *anyopaque, body_id: u64, point: *const [3]f32, out_vel: *[3]f32) callconv(.c) bool {
            const v = self(ctx).getPointVelocity(body_id, point.*) orelse return false;
            out_vel.* = v;
            return true;
        }

        fn setMassProperties(ctx: *anyopaque, body_id: u64, mp: *const MassProperties) callconv(.c) void {
            self(ctx).setMassProperties(body_id, .{
                .mass = mp.mass,
                .center_of_mass = mp.center_of_mass,
                .inertia_diagonal = if (mp.has_inertia_diagonal != 0) mp.inertia_diagonal else null,
            });
        }

        fn sleep(ctx: *anyopaque, body_id: u64) callconv(.c) void {
            self(ctx).sleep(body_id);
        }

        fn wakeUp(ctx: *anyopaque, body_id: u64) callconv(.c) void {
            self(ctx).wakeUp(body_id);
        }

        fn isSleeping(ctx: *anyopaque, body_id: u64, out_sleeping: *bool) callconv(.c) bool {
            const s = self(ctx).isSleeping(body_id) orelse return false;
            out_sleeping.* = s;
            return true;
        }

        fn getBodyBounds(ctx: *anyopaque, body_id: u64, out_aabb: *Aabb) callconv(.c) bool {
            const b = self(ctx).getBodyBounds(body_id) orelse return false;
            out_aabb.* = .{ .min = b.min, .max = b.max };
            return true;
        }

        fn setBodyEnabled(ctx: *anyopaque, body_id: u64, enabled: bool) callconv(.c) void {
            self(ctx).setBodyEnabled(body_id, enabled);
        }

        fn getBodyState(ctx: *anyopaque, body_id: u64, out_state: *BodyState) callconv(.c) bool {
            const st = self(ctx).getBodyState(body_id) orelse return false;
            out_state.* = .{
                .pose = .{ .pos = st.pose.pos, .rot = st.pose.rot },
                .velocity = velocityToC(st.velocity),
                .is_sleeping = @intFromBool(st.is_sleeping),
                .is_enabled = @intFromBool(st.is_enabled),
            };
            return true;
        }

        fn step(ctx: *anyopaque, dt: f32, gravity: *const [3]f32) callconv(.c) i32 {
            const res = self(ctx).step(dt, gravity.*);
            if (@typeInfo(@TypeOf(res)) == .error_union) {
                res catch return FAILED;
            }
            return OK;
        }

        fn raycast(ctx: *anyopaque, desc: *const RaycastDesc, out: *RaycastHit) callconv(.c) bool {
            const h = self(ctx).raycast(raycastDescFromC(desc.*)) orelse return false;
            out.* = .{
                .entity = @bitCast(h.entity),
                .collider_entity = @bitCast(h.collider_entity),
                .distance = h.distance,
                .point = h.point,
                .normal = h.normal,
            };
            return true;
        }

        fn raycastAll(
            ctx: *anyopaque,
            desc: *const RaycastDesc,
            out_hits: [*]RaycastHit,
            out_cap: usize,
            out_count: *usize,
            out_truncated: *bool,
        ) callconv(.c) i32 {
            var stack_buf: [256]queries.RaycastHit = undefined;
            var heap_buf: ?[]queries.RaycastHit = null;
            defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

            const target_slice: []queries.RaycastHit = if (out_cap <= stack_buf.len)
                stack_buf[0..out_cap]
            else blk: {
                heap_buf = std.heap.page_allocator.alloc(queries.RaycastHit, out_cap) catch return FAILED;
                break :blk heap_buf.?;
            };

            const res = self(ctx).raycastAll(raycastDescFromC(desc.*), target_slice);
            const written = @min(res.count, out_cap);
            for (0..written) |i| {
                out_hits[i] = .{
                    .entity = @bitCast(target_slice[i].entity),
                    .collider_entity = @bitCast(target_slice[i].collider_entity),
                    .distance = target_slice[i].distance,
                    .point = target_slice[i].point,
                    .normal = target_slice[i].normal,
                };
            }
            out_count.* = written;
            out_truncated.* = res.truncated;
            return OK;
        }

        fn shapeCast(ctx: *anyopaque, desc: *const ShapeCastDesc, out: *ShapeCastHit) callconv(.c) bool {
            const h = self(ctx).shapeCast(.{
                .shape = shapeFromC(desc.shape),
                .origin = desc.origin,
                .rotation = desc.rotation,
                .direction = desc.direction,
                .max_distance = desc.max_distance,
                .filter = queryFilterFromC(desc.filter),
            }) orelse return false;
            out.* = .{
                .entity = @bitCast(h.entity),
                .collider_entity = @bitCast(h.collider_entity),
                .distance = h.distance,
                .point = h.point,
                .normal = h.normal,
            };
            return true;
        }

        fn shapeCastAll(
            ctx: *anyopaque,
            desc: *const ShapeCastDesc,
            out_hits: [*]ShapeCastHit,
            out_cap: usize,
            out_count: *usize,
            out_truncated: *bool,
        ) callconv(.c) i32 {
            var stack_buf: [256]queries.ShapeCastHit = undefined;
            var heap_buf: ?[]queries.ShapeCastHit = null;
            defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

            const target_slice: []queries.ShapeCastHit = if (out_cap <= stack_buf.len)
                stack_buf[0..out_cap]
            else blk: {
                heap_buf = std.heap.page_allocator.alloc(queries.ShapeCastHit, out_cap) catch return FAILED;
                break :blk heap_buf.?;
            };

            const res = self(ctx).shapeCastAll(.{
                .shape = shapeFromC(desc.shape),
                .origin = desc.origin,
                .rotation = desc.rotation,
                .direction = desc.direction,
                .max_distance = desc.max_distance,
                .filter = queryFilterFromC(desc.filter),
            }, target_slice);
            const written = @min(res.count, out_cap);
            for (0..written) |i| {
                out_hits[i] = .{
                    .entity = @bitCast(target_slice[i].entity),
                    .collider_entity = @bitCast(target_slice[i].collider_entity),
                    .distance = target_slice[i].distance,
                    .point = target_slice[i].point,
                    .normal = target_slice[i].normal,
                };
            }
            out_count.* = written;
            out_truncated.* = res.truncated;
            return OK;
        }

        fn writeOverlapHits(res: queries.OverlapResult, target_slice: []const queries.OverlapHit, out_hits: [*]OverlapHit, out_cap: usize, out_count: *usize, out_truncated: *bool) void {
            const written = @min(res.count, out_cap);
            for (0..written) |i| {
                out_hits[i] = .{
                    .entity = @bitCast(target_slice[i].entity),
                    .collider_entity = @bitCast(target_slice[i].collider_entity),
                };
            }
            out_count.* = written;
            out_truncated.* = res.truncated;
        }

        fn overlapSphere(
            ctx: *anyopaque,
            center: *const [3]f32,
            radius: f32,
            filter: *const OverlapFilter,
            out_hits: [*]OverlapHit,
            out_cap: usize,
            out_count: *usize,
            out_truncated: *bool,
        ) callconv(.c) i32 {
            var stack_buf: [256]queries.OverlapHit = undefined;
            var heap_buf: ?[]queries.OverlapHit = null;
            defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

            const target_slice: []queries.OverlapHit = if (out_cap <= stack_buf.len)
                stack_buf[0..out_cap]
            else blk: {
                heap_buf = std.heap.page_allocator.alloc(queries.OverlapHit, out_cap) catch return FAILED;
                break :blk heap_buf.?;
            };

            const res = self(ctx).overlapSphere(center.*, radius, overlapFilterFromC(filter.*), target_slice);
            writeOverlapHits(res, target_slice, out_hits, out_cap, out_count, out_truncated);
            return OK;
        }

        fn overlapBox(
            ctx: *anyopaque,
            center: *const [3]f32,
            half_extents: *const [3]f32,
            rotation: *const [4]f32,
            filter: *const OverlapFilter,
            out_hits: [*]OverlapHit,
            out_cap: usize,
            out_count: *usize,
            out_truncated: *bool,
        ) callconv(.c) i32 {
            var stack_buf: [256]queries.OverlapHit = undefined;
            var heap_buf: ?[]queries.OverlapHit = null;
            defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

            const target_slice: []queries.OverlapHit = if (out_cap <= stack_buf.len)
                stack_buf[0..out_cap]
            else blk: {
                heap_buf = std.heap.page_allocator.alloc(queries.OverlapHit, out_cap) catch return FAILED;
                break :blk heap_buf.?;
            };

            const res = self(ctx).overlapBox(center.*, half_extents.*, rotation.*, overlapFilterFromC(filter.*), target_slice);
            writeOverlapHits(res, target_slice, out_hits, out_cap, out_count, out_truncated);
            return OK;
        }

        fn overlapCapsule(
            ctx: *anyopaque,
            center: *const [3]f32,
            radius: f32,
            half_height: f32,
            rotation: *const [4]f32,
            filter: *const OverlapFilter,
            out_hits: [*]OverlapHit,
            out_cap: usize,
            out_count: *usize,
            out_truncated: *bool,
        ) callconv(.c) i32 {
            var stack_buf: [256]queries.OverlapHit = undefined;
            var heap_buf: ?[]queries.OverlapHit = null;
            defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

            const target_slice: []queries.OverlapHit = if (out_cap <= stack_buf.len)
                stack_buf[0..out_cap]
            else blk: {
                heap_buf = std.heap.page_allocator.alloc(queries.OverlapHit, out_cap) catch return FAILED;
                break :blk heap_buf.?;
            };

            const res = self(ctx).overlapCapsule(center.*, radius, half_height, rotation.*, overlapFilterFromC(filter.*), target_slice);
            writeOverlapHits(res, target_slice, out_hits, out_cap, out_count, out_truncated);
            return OK;
        }

        fn overlapShape(
            ctx: *anyopaque,
            desc: *const OverlapShapeDesc,
            out_hits: [*]OverlapHit,
            out_cap: usize,
            out_count: *usize,
            out_truncated: *bool,
        ) callconv(.c) i32 {
            var stack_buf: [256]queries.OverlapHit = undefined;
            var heap_buf: ?[]queries.OverlapHit = null;
            defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

            const target_slice: []queries.OverlapHit = if (out_cap <= stack_buf.len)
                stack_buf[0..out_cap]
            else blk: {
                heap_buf = std.heap.page_allocator.alloc(queries.OverlapHit, out_cap) catch return FAILED;
                break :blk heap_buf.?;
            };

            const res = self(ctx).overlapShape(.{
                .shape = shapeFromC(desc.shape),
                .position = desc.position,
                .rotation = desc.rotation,
                .filter = queryFilterFromC(desc.filter),
            }, target_slice);
            writeOverlapHits(res, target_slice, out_hits, out_cap, out_count, out_truncated);
            return OK;
        }

        fn closestPoint(
            ctx: *anyopaque,
            point: *const [3]f32,
            max_distance: f32,
            filter: *const OverlapFilter,
            out: *ClosestPointResult,
        ) callconv(.c) bool {
            const res = self(ctx).closestPoint(point.*, max_distance, overlapFilterFromC(filter.*)) orelse return false;
            out.* = .{
                .entity = @bitCast(res.entity),
                .collider_entity = @bitCast(res.collider_entity),
                .point = res.point,
                .normal = res.normal,
                .distance = res.distance,
                .is_inside = @intFromBool(res.is_inside),
            };
            return true;
        }

        fn intersects(
            ctx: *anyopaque,
            shape: *const ShapeDesc,
            transform: *const Transform,
            filter: *const OverlapFilter,
        ) callconv(.c) bool {
            return self(ctx).intersects(
                shapeFromC(shape.*),
                .{ .position = transform.pos, .rotation = transform.rot },
                overlapFilterFromC(filter.*),
            );
        }

        fn createJoint(ctx: *anyopaque, body_a_id: u64, body_b_id: u64, desc: *const JointDesc, out_id: *u64) callconv(.c) i32 {
            out_id.* = self(ctx).createJoint(body_a_id, body_b_id, jointFromC(desc.*)) catch return FAILED;
            return OK;
        }

        fn destroyJoint(ctx: *anyopaque, joint_id: u64) callconv(.c) void {
            self(ctx).destroyJoint(joint_id);
        }

        fn updateJoint(ctx: *anyopaque, joint_id: u64, desc: *const JointDesc) callconv(.c) i32 {
            if (@typeInfo(@typeInfo(@TypeOf(B.updateJoint)).@"fn".return_type.?) == .error_union) {
                self(ctx).updateJoint(joint_id, jointFromC(desc.*)) catch return FAILED;
            } else {
                self(ctx).updateJoint(joint_id, jointFromC(desc.*));
            }
            return OK;
        }

        fn isJointBroken(ctx: *anyopaque, joint_id: u64, out_broken: *bool) callconv(.c) bool {
            const b = self(ctx).isJointBroken(joint_id) orelse return false;
            out_broken.* = b;
            return true;
        }

        fn drainEvents(ctx: *anyopaque, out_events: [*]CollisionEvent, out_cap: usize) callconv(.c) usize {
            var stack_buf: [256]events.CollisionEvent = undefined;
            var heap_buf: ?[]events.CollisionEvent = null;
            defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

            const target_slice: []events.CollisionEvent = if (out_cap <= stack_buf.len)
                stack_buf[0..out_cap]
            else blk: {
                heap_buf = std.heap.page_allocator.alloc(events.CollisionEvent, out_cap) catch return 0;
                break :blk heap_buf.?;
            };

            const n = @min(self(ctx).drainEvents(target_slice), out_cap);
            for (0..n) |i| {
                out_events[i] = .{
                    .entity_a = @bitCast(target_slice[i].entity_a),
                    .entity_b = @bitCast(target_slice[i].entity_b),
                    .collider_entity_a = @bitCast(target_slice[i].collider_entity_a),
                    .collider_entity_b = @bitCast(target_slice[i].collider_entity_b),
                    .phase = @intFromEnum(target_slice[i].phase),
                    .is_sensor = @intFromBool(target_slice[i].is_sensor),
                    .has_impulse = @intFromBool(target_slice[i].has_impulse),
                    .kind = @intFromEnum(target_slice[i].kind),
                    .normal = target_slice[i].normal,
                    .point = target_slice[i].point,
                    .penetration_depth = target_slice[i].penetration_depth,
                    .relative_velocity = target_slice[i].relative_velocity,
                    .impulse = target_slice[i].impulse,
                };
            }
            return n;
        }

        fn clearEvents(ctx: *anyopaque) callconv(.c) usize {
            return self(ctx).clearEvents();
        }

        fn debugDraw(ctx: *anyopaque, out_lines: [*]DebugLine, out_cap: usize) callconv(.c) usize {
            var stack_buf: [256]interface.DebugLine = undefined;
            var heap_buf: ?[]interface.DebugLine = null;
            defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

            const target_slice: []interface.DebugLine = if (out_cap <= stack_buf.len)
                stack_buf[0..out_cap]
            else blk: {
                heap_buf = std.heap.page_allocator.alloc(interface.DebugLine, out_cap) catch return 0;
                break :blk heap_buf.?;
            };

            const n = @min(self(ctx).debugDraw(target_slice), out_cap);
            for (0..n) |i| {
                out_lines[i] = .{
                    .start = target_slice[i].start,
                    .end = target_slice[i].end,
                    .color = target_slice[i].color,
                };
            }
            return n;
        }

        fn trampolineFilterContact(raw_ctx: *anyopaque, a: engine.EntityHandle, b: engine.EntityHandle) bool {
            const slot_hooks: *const Hooks = @ptrCast(@alignCast(raw_ctx));
            const f = slot_hooks.filter_contact orelse return true;
            return f(slot_hooks.context, @bitCast(a), @bitCast(b));
        }

        fn trampolineModifyContact(raw_ctx: *anyopaque, a: engine.EntityHandle, b: engine.EntityHandle, normal: *[3]f32) void {
            const slot_hooks: *const Hooks = @ptrCast(@alignCast(raw_ctx));
            const f = slot_hooks.modify_contact orelse return;
            f(slot_hooks.context, @bitCast(a), @bitCast(b), normal);
        }

        fn trampolineModifyContactSettings(raw_ctx: *anyopaque, info: *const events.ContactModInfo, settings: *events.ContactSettings) void {
            const slot_hooks: *const Hooks = @ptrCast(@alignCast(raw_ctx));
            const f = slot_hooks.modify_contact_settings orelse return;
            const c_info: ContactModInfo = .{
                .entity_a = @bitCast(info.entity_a),
                .entity_b = @bitCast(info.entity_b),
                .collider_entity_a = @bitCast(info.collider_entity_a),
                .collider_entity_b = @bitCast(info.collider_entity_b),
                .point = info.point,
                .normal = info.normal,
                .penetration_depth = info.penetration_depth,
                .is_sensor = @intFromBool(info.is_sensor),
            };
            var c_settings: ContactSettings = .{
                .friction = settings.friction,
                .restitution = settings.restitution,
                .surface_velocity = settings.surface_velocity,
                .mass_scale_a = settings.mass_scale_a,
                .mass_scale_b = settings.mass_scale_b,
                .is_sensor = @intFromBool(settings.is_sensor),
                .enabled = @intFromBool(settings.enabled),
            };
            f(slot_hooks.context, &c_info, &c_settings);
            settings.* = .{
                .friction = c_settings.friction,
                .restitution = c_settings.restitution,
                .surface_velocity = c_settings.surface_velocity,
                .mass_scale_a = c_settings.mass_scale_a,
                .mass_scale_b = c_settings.mass_scale_b,
                .is_sensor = c_settings.is_sensor != 0,
                .enabled = c_settings.enabled != 0,
            };
        }

        fn trampolineOnBodyCreated(raw_ctx: *anyopaque, entity: engine.EntityHandle, body_id: u64) void {
            const slot_hooks: *const Hooks = @ptrCast(@alignCast(raw_ctx));
            const f = slot_hooks.on_body_created orelse return;
            f(slot_hooks.context, @bitCast(entity), body_id);
        }

        fn trampolineOnBodyDestroyed(raw_ctx: *anyopaque, entity: engine.EntityHandle, body_id: u64) void {
            const slot_hooks: *const Hooks = @ptrCast(@alignCast(raw_ctx));
            const f = slot_hooks.on_body_destroyed orelse return;
            f(slot_hooks.context, @bitCast(entity), body_id);
        }

        fn setHooks(ctx: *anyopaque, c_hooks: *const Hooks) callconv(.c) void {
            const is_empty = c_hooks.filter_contact == null and
                c_hooks.modify_contact == null and
                c_hooks.modify_contact_settings == null and
                c_hooks.on_body_created == null and
                c_hooks.on_body_destroyed == null;
            if (is_empty) {
                self(ctx).setHooks(.{});
                clearHooksForContext(ctx);
                return;
            }

            const hooks_ptr = storeHooksForContext(ctx, c_hooks) orelse return;

            self(ctx).setHooks(.{
                .filter_contact = if (c_hooks.filter_contact != null) trampolineFilterContact else null,
                .modify_contact = if (c_hooks.modify_contact != null) trampolineModifyContact else null,
                .modify_contact_settings = if (c_hooks.modify_contact_settings != null) trampolineModifyContactSettings else null,
                .on_body_created = if (c_hooks.on_body_created != null) trampolineOnBodyCreated else null,
                .on_body_destroyed = if (c_hooks.on_body_destroyed != null) trampolineOnBodyDestroyed else null,
                .context = hooks_ptr,
            });
        }
    };

    return &.{
        .abi_version = ABI_VERSION,
        .struct_size = @sizeOf(Backend),
        .get_capabilities = Impl.getCapabilities,
        .create_body = if (@hasDecl(B, "createBody")) Impl.createBody else null,
        .destroy_body = if (@hasDecl(B, "destroyBody")) Impl.destroyBody else null,
        .update_body = if (@hasDecl(B, "updateBody")) Impl.updateBody else null,
        .create_collider = if (@hasDecl(B, "createCollider")) Impl.createCollider else null,
        .destroy_collider = if (@hasDecl(B, "destroyCollider")) Impl.destroyCollider else null,
        .update_collider = if (@hasDecl(B, "updateCollider")) Impl.updateCollider else null,
        .create_shape = if (@hasDecl(B, "createShape")) Impl.createShape else null,
        .destroy_shape = if (@hasDecl(B, "destroyShape")) Impl.destroyShape else null,
        .set_pose = if (@hasDecl(B, "setPose")) Impl.setPose else null,
        .set_kinematic_target = if (@hasDecl(B, "setKinematicTarget")) Impl.setKinematicTarget else null,
        .get_pose = if (@hasDecl(B, "getPose")) Impl.getPose else null,
        .set_velocity = if (@hasDecl(B, "setVelocity")) Impl.setVelocity else null,
        .get_velocity = if (@hasDecl(B, "getVelocity")) Impl.getVelocity else null,
        .apply_force = if (@hasDecl(B, "applyForce")) Impl.applyForce else null,
        .apply_impulse = if (@hasDecl(B, "applyImpulse")) Impl.applyImpulse else null,
        .apply_force_at_point = if (@hasDecl(B, "applyForceAtPoint")) Impl.applyForceAtPoint else null,
        .apply_impulse_at_point = if (@hasDecl(B, "applyImpulseAtPoint")) Impl.applyImpulseAtPoint else null,
        .apply_torque = if (@hasDecl(B, "applyTorque")) Impl.applyTorque else null,
        .get_point_velocity = if (@hasDecl(B, "getPointVelocity")) Impl.getPointVelocity else null,
        .set_mass_properties = if (@hasDecl(B, "setMassProperties")) Impl.setMassProperties else null,
        .sleep = if (@hasDecl(B, "sleep")) Impl.sleep else null,
        .wake_up = if (@hasDecl(B, "wakeUp")) Impl.wakeUp else null,
        .is_sleeping = if (@hasDecl(B, "isSleeping")) Impl.isSleeping else null,
        .get_body_bounds = if (@hasDecl(B, "getBodyBounds")) Impl.getBodyBounds else null,
        .set_body_enabled = if (@hasDecl(B, "setBodyEnabled")) Impl.setBodyEnabled else null,
        .get_body_state = if (@hasDecl(B, "getBodyState")) Impl.getBodyState else null,
        .step = if (@hasDecl(B, "step")) Impl.step else null,
        .raycast = if (@hasDecl(B, "raycast")) Impl.raycast else null,
        .raycast_all = if (@hasDecl(B, "raycastAll")) Impl.raycastAll else null,
        .shape_cast = if (@hasDecl(B, "shapeCast")) Impl.shapeCast else null,
        .shape_cast_all = if (@hasDecl(B, "shapeCastAll")) Impl.shapeCastAll else null,
        .overlap_sphere = if (@hasDecl(B, "overlapSphere")) Impl.overlapSphere else null,
        .overlap_box = if (@hasDecl(B, "overlapBox")) Impl.overlapBox else null,
        .overlap_capsule = if (@hasDecl(B, "overlapCapsule")) Impl.overlapCapsule else null,
        .overlap_shape = if (@hasDecl(B, "overlapShape")) Impl.overlapShape else null,
        .closest_point = if (@hasDecl(B, "closestPoint")) Impl.closestPoint else null,
        .intersects = if (@hasDecl(B, "intersects")) Impl.intersects else null,
        .create_joint = if (@hasDecl(B, "createJoint")) Impl.createJoint else null,
        .destroy_joint = if (@hasDecl(B, "destroyJoint")) Impl.destroyJoint else null,
        .update_joint = if (@hasDecl(B, "updateJoint")) Impl.updateJoint else null,
        .is_joint_broken = if (@hasDecl(B, "isJointBroken")) Impl.isJointBroken else null,
        .drain_events = if (@hasDecl(B, "drainEvents")) Impl.drainEvents else null,
        .clear_events = if (@hasDecl(B, "clearEvents")) Impl.clearEvents else null,
        .debug_draw = if (@hasDecl(B, "debugDraw")) Impl.debugDraw else null,
        .set_hooks = if (@hasDecl(B, "setHooks")) Impl.setHooks else null,
    };
}

// ---------------------------------------------------------------------------------------------
// Host-side dispatch helpers used by PhysicsService when `slot` is populated.
// ---------------------------------------------------------------------------------------------

fn checkedSlot(slot: *const Slot) ?struct { vt: *const Backend, ctx: *anyopaque } {
    const vt = slot.vtable orelse return null;
    const ctx = slot.ctx orelse return null;
    if (!isCompatible(vt)) return null;
    return .{ .vt = vt, .ctx = ctx };
}

/// Queries `BackendCapabilities` from the attached C-ABI `slot` (defaults to `.rigid_bodies = true` when `get_capabilities` is null).
pub fn hostCapabilities(slot: *const Slot) capabilities.BackendCapabilities {
    const s = checkedSlot(slot) orelse return .{};
    const f = s.vt.get_capabilities orelse return .{ .rigid_bodies = true };
    return @bitCast(f(s.ctx));
}

/// Dispatches `create_body` through `slot`, returning the native backend body ID or a `PhysicsError`.
pub fn hostCreateBody(slot: *const Slot, desc: interface.BodyDesc) capabilities.PhysicsError!u64 {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.create_body orelse return error.UnsupportedPhysicsCapability;
    const c_desc = bodyDescToC(desc);
    var id: u64 = 0;
    if (f(s.ctx, &c_desc, &id) != OK) return error.BackendFailed;
    return id;
}

/// Dispatches `destroy_body` for `body_id` through `slot` if compatible and bound.
pub fn hostDestroyBody(slot: *const Slot, body_id: u64) void {
    const s = checkedSlot(slot) orelse return;
    if (s.vt.destroy_body) |f| f(s.ctx, body_id);
}

/// Dispatches `update_body` for `body_id` through `slot`.
pub fn hostUpdateBody(slot: *const Slot, body_id: u64, update: interface.BodyUpdate) capabilities.PhysicsError!void {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.update_body orelse return error.UnsupportedPhysicsCapability;
    const c_up = bodyUpdateToC(update);
    f(s.ctx, body_id, &c_up);
}

/// Dispatches `create_collider` on `body_id` through `slot`, returning the native backend collider ID.
pub fn hostCreateCollider(slot: *const Slot, body_id: u64, desc: interface.ColliderDesc) capabilities.PhysicsError!u64 {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.create_collider orelse return error.UnsupportedPhysicsCapability;
    const c_desc = colliderDescToC(desc);
    var id: u64 = 0;
    if (f(s.ctx, body_id, &c_desc, &id) != OK) return error.BackendFailed;
    return id;
}

/// Dispatches `destroy_collider` for `collider_id` through `slot` if compatible and bound.
pub fn hostDestroyCollider(slot: *const Slot, collider_id: u64) void {
    const s = checkedSlot(slot) orelse return;
    if (s.vt.destroy_collider) |f| f(s.ctx, collider_id);
}

/// Dispatches `update_collider` for `collider_id` through `slot`.
pub fn hostUpdateCollider(slot: *const Slot, collider_id: u64, update: interface.ColliderUpdate) capabilities.PhysicsError!void {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.update_collider orelse return error.UnsupportedPhysicsCapability;
    const c_up = colliderUpdateToC(update);
    if (f(s.ctx, collider_id, &c_up) != OK) return error.BackendFailed;
}

/// Marshals `ShapeAssetDesc` and dispatches `create_shape` through `slot`, returning the native backend shape ID.
pub fn hostCreateShape(slot: *const Slot, desc: interface.ShapeAssetDesc) capabilities.PhysicsError!u64 {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.create_shape orelse return error.UnsupportedPhysicsCapability;
    var stack_children: [64]CompoundChildDesc = undefined;
    var heap_children: ?[]CompoundChildDesc = null;
    defer if (heap_children) |hc| std.heap.page_allocator.free(hc);

    const c_desc: ShapeAssetDesc = switch (desc) {
        .convex_hull => |ch| .{
            .kind = 0,
            .points_or_vertices = ch.points.ptr,
            .point_or_vertex_count = ch.points.len,
        },
        .triangle_mesh => |tm| .{
            .kind = 1,
            .points_or_vertices = tm.vertices.ptr,
            .point_or_vertex_count = tm.vertices.len,
            .indices = tm.indices.ptr,
            .index_count = tm.indices.len,
        },
        .heightfield => |hf| .{
            .kind = 2,
            .rows = hf.rows,
            .cols = hf.cols,
            .heights = hf.heights.ptr,
            .scale = hf.scale,
        },
        .compound => |comp| blk: {
            const slice: []CompoundChildDesc = if (comp.children.len <= stack_children.len)
                stack_children[0..comp.children.len]
            else sblk: {
                heap_children = std.heap.page_allocator.alloc(CompoundChildDesc, comp.children.len) catch return error.BackendFailed;
                break :sblk heap_children.?;
            };
            for (comp.children, 0..) |c, i| {
                slice[i] = .{
                    .shape = shapeToC(c.shape),
                    .local_translation = c.local_translation,
                    .local_rotation = c.local_rotation,
                };
            }
            break :blk .{
                .kind = 3,
                .children = slice.ptr,
                .child_count = slice.len,
            };
        },
        .custom => |c| .{
            .kind = 4,
            .type_tag = c.type_tag,
            .custom_data = c.data.ptr,
            .custom_data_len = c.data.len,
        },
    };
    var id: u64 = 0;
    if (f(s.ctx, &c_desc, &id) != OK) return error.BackendFailed;
    return id;
}

/// Dispatches `destroy_shape` for `shape_id` through `slot` if compatible and bound.
pub fn hostDestroyShape(slot: *const Slot, shape_id: u64) void {
    const s = checkedSlot(slot) orelse return;
    if (s.vt.destroy_shape) |f| f(s.ctx, shape_id);
}

/// Dispatches `set_pose` for `body_id` through `slot` if compatible and bound.
pub fn hostSetPose(slot: *const Slot, body_id: u64, pose: interface.BodyPose) void {
    const s = checkedSlot(slot) orelse return;
    if (s.vt.set_pose) |f| {
        const xf: Transform = .{ .pos = pose.pos, .rot = pose.rot };
        f(s.ctx, body_id, &xf);
    }
}

/// Dispatches `set_kinematic_target` through `slot`, falling back to `set_pose` when omitted.
pub fn hostSetKinematicTarget(slot: *const Slot, body_id: u64, pose: interface.BodyPose, dt: f32) void {
    const s = checkedSlot(slot) orelse return;
    const xf: Transform = .{ .pos = pose.pos, .rot = pose.rot };
    if (s.vt.set_kinematic_target) |f| {
        f(s.ctx, body_id, &xf, dt);
    } else if (s.vt.set_pose) |f| {
        f(s.ctx, body_id, &xf);
    }
}

/// Queries the world-space `BodyPose` for `body_id` through `slot`, returning `null` if unavailable or missing.
pub fn hostGetPose(slot: *const Slot, body_id: u64) ?interface.BodyPose {
    const s = checkedSlot(slot) orelse return null;
    const f = s.vt.get_pose orelse return null;
    var out: Transform = undefined;
    if (!f(s.ctx, body_id, &out)) return null;
    return .{ .pos = out.pos, .rot = out.rot };
}

/// Dispatches `set_velocity` for `body_id` through `slot`.
pub fn hostSetVelocity(slot: *const Slot, body_id: u64, vel: components.Velocity) capabilities.PhysicsError!void {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.set_velocity orelse return error.UnsupportedPhysicsCapability;
    const v = velocityToC(vel);
    f(s.ctx, body_id, &v);
}

/// Queries the linear and angular `Velocity` for `body_id` through `slot`, returning `null` if unavailable or missing.
pub fn hostGetVelocity(slot: *const Slot, body_id: u64) ?components.Velocity {
    const s = checkedSlot(slot) orelse return null;
    const f = s.vt.get_velocity orelse return null;
    var out: Velocity = undefined;
    if (!f(s.ctx, body_id, &out)) return null;
    return velocityFromC(out);
}

/// Dispatches `apply_force` (linear force and torque) to `body_id` through `slot`.
pub fn hostApplyForce(slot: *const Slot, body_id: u64, force: [3]f32, torque: [3]f32) capabilities.PhysicsError!void {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.apply_force orelse return error.UnsupportedPhysicsCapability;
    f(s.ctx, body_id, &force, &torque);
}

/// Dispatches `apply_impulse` (linear and angular impulse) to `body_id` through `slot`.
pub fn hostApplyImpulse(slot: *const Slot, body_id: u64, impulse: [3]f32, angular_impulse: [3]f32) capabilities.PhysicsError!void {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.apply_impulse orelse return error.UnsupportedPhysicsCapability;
    f(s.ctx, body_id, &impulse, &angular_impulse);
}

/// Dispatches `apply_force_at_point` with world-space `force` and `point` to `body_id` through `slot`.
pub fn hostApplyForceAtPoint(slot: *const Slot, body_id: u64, force: [3]f32, point: [3]f32) capabilities.PhysicsError!void {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.apply_force_at_point orelse return error.UnsupportedPhysicsCapability;
    f(s.ctx, body_id, &force, &point);
}

/// Dispatches `apply_impulse_at_point` with world-space `impulse` and `point` to `body_id` through `slot`.
pub fn hostApplyImpulseAtPoint(slot: *const Slot, body_id: u64, impulse: [3]f32, point: [3]f32) capabilities.PhysicsError!void {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.apply_impulse_at_point orelse return error.UnsupportedPhysicsCapability;
    f(s.ctx, body_id, &impulse, &point);
}

/// Dispatches `apply_torque` to `body_id` through `slot`.
pub fn hostApplyTorque(slot: *const Slot, body_id: u64, torque: [3]f32) capabilities.PhysicsError!void {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.apply_torque orelse return error.UnsupportedPhysicsCapability;
    f(s.ctx, body_id, &torque);
}

/// Queries the world-space velocity at `point` on `body_id` through `slot`.
pub fn hostGetPointVelocity(slot: *const Slot, body_id: u64, point: [3]f32) capabilities.PhysicsError!?[3]f32 {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.get_point_velocity orelse return error.UnsupportedPhysicsCapability;
    var out: [3]f32 = undefined;
    if (!f(s.ctx, body_id, &point, &out)) return null;
    return out;
}

/// Dispatches `set_mass_properties` for `body_id` through `slot`.
pub fn hostSetMassProperties(slot: *const Slot, body_id: u64, mp: components.MassProperties) capabilities.PhysicsError!void {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.set_mass_properties orelse return error.UnsupportedPhysicsCapability;
    const c_mp: MassProperties = .{
        .mass = mp.mass,
        .has_inertia_diagonal = @intFromBool(mp.inertia_diagonal != null),
        .center_of_mass = mp.center_of_mass,
        .inertia_diagonal = mp.inertia_diagonal orelse .{ 0, 0, 0 },
    };
    f(s.ctx, body_id, &c_mp);
}

/// Dispatches `sleep` for `body_id` through `slot`.
pub fn hostSleep(slot: *const Slot, body_id: u64) capabilities.PhysicsError!void {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.sleep orelse return error.UnsupportedPhysicsCapability;
    f(s.ctx, body_id);
}

/// Dispatches `wake_up` for `body_id` through `slot`.
pub fn hostWakeUp(slot: *const Slot, body_id: u64) capabilities.PhysicsError!void {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.wake_up orelse return error.UnsupportedPhysicsCapability;
    f(s.ctx, body_id);
}

/// Queries whether `body_id` is currently sleeping through `slot`.
pub fn hostIsSleeping(slot: *const Slot, body_id: u64) capabilities.PhysicsError!?bool {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.is_sleeping orelse return error.UnsupportedPhysicsCapability;
    var out: bool = false;
    if (!f(s.ctx, body_id, &out)) return null;
    return out;
}

/// Queries the world-space `Aabb` for `body_id` through `slot`.
pub fn hostGetBodyBounds(slot: *const Slot, body_id: u64) capabilities.PhysicsError!?interface.Aabb {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.get_body_bounds orelse return error.UnsupportedPhysicsCapability;
    var out: Aabb = undefined;
    if (!f(s.ctx, body_id, &out)) return null;
    return .{ .min = out.min, .max = out.max };
}

/// Dispatches `set_body_enabled` for `body_id` through `slot`.
pub fn hostSetBodyEnabled(slot: *const Slot, body_id: u64, enabled: bool) capabilities.PhysicsError!void {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.set_body_enabled orelse return error.UnsupportedPhysicsCapability;
    f(s.ctx, body_id, enabled);
}

/// Queries the combined `BodyState` (pose, velocity, sleep/enabled flags) for `body_id` through `slot`.
pub fn hostGetBodyState(slot: *const Slot, body_id: u64) capabilities.PhysicsError!?interface.BodyState {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.get_body_state orelse return error.UnsupportedPhysicsCapability;
    var out: BodyState = undefined;
    if (!f(s.ctx, body_id, &out)) return null;
    return .{
        .pose = .{ .pos = out.pose.pos, .rot = out.pose.rot },
        .velocity = velocityFromC(out.velocity),
        .is_sleeping = out.is_sleeping != 0,
        .is_enabled = out.is_enabled != 0,
    };
}

/// Steps the C-ABI backend simulation by `dt` seconds under `gravity`.
pub fn hostStep(slot: *const Slot, dt: f32, gravity: [3]f32) !void {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.step orelse return error.IncompleteBackendVTable;
    if (f(s.ctx, dt, &gravity) != OK) return error.BackendFailed;
}

/// Dispatches a single closest-hit `raycast` query through `slot`.
pub fn hostRaycast(slot: *const Slot, desc: queries.RaycastDesc) capabilities.PhysicsError!?queries.RaycastHit {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.raycast orelse return error.UnsupportedPhysicsCapability;
    const c_desc = raycastDescToC(desc);
    var out: RaycastHit = undefined;
    if (!f(s.ctx, &c_desc, &out)) return null;
    return .{
        .entity = @bitCast(out.entity),
        .collider_entity = @bitCast(out.collider_entity),
        .distance = out.distance,
        .point = out.point,
        .normal = out.normal,
    };
}

/// Dispatches a multi-hit `raycast_all` query through `slot` into `out_hits`.
pub fn hostRaycastAll(
    slot: *const Slot,
    desc: queries.RaycastDesc,
    out_hits: []queries.RaycastHit,
) capabilities.PhysicsError!queries.RaycastAllResult {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.raycast_all orelse return error.UnsupportedPhysicsCapability;
    const c_desc = raycastDescToC(desc);
    var stack_buf: [256]RaycastHit = undefined;
    var heap_buf: ?[]RaycastHit = null;
    defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

    const c_slice: []RaycastHit = if (out_hits.len <= stack_buf.len)
        stack_buf[0..out_hits.len]
    else blk: {
        heap_buf = std.heap.page_allocator.alloc(RaycastHit, out_hits.len) catch return error.BackendFailed;
        break :blk heap_buf.?;
    };

    var count: usize = 0;
    var truncated: bool = false;
    if (f(s.ctx, &c_desc, c_slice.ptr, c_slice.len, &count, &truncated) != OK) return error.BackendFailed;
    const safe_count = @min(count, out_hits.len);
    for (0..safe_count) |i| {
        out_hits[i] = .{
            .entity = @bitCast(c_slice[i].entity),
            .collider_entity = @bitCast(c_slice[i].collider_entity),
            .distance = c_slice[i].distance,
            .point = c_slice[i].point,
            .normal = c_slice[i].normal,
        };
    }
    return .{ .count = safe_count, .truncated = truncated };
}

/// Dispatches a single closest-hit `shape_cast` query through `slot`.
pub fn hostShapeCast(slot: *const Slot, desc: queries.ShapeCastDesc) capabilities.PhysicsError!?queries.ShapeCastHit {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.shape_cast orelse return error.UnsupportedPhysicsCapability;
    const c_desc: ShapeCastDesc = .{
        .shape = shapeToC(desc.shape),
        .origin = desc.origin,
        .rotation = desc.rotation,
        .direction = desc.direction,
        .max_distance = desc.max_distance,
        .filter = queryFilterToC(desc.filter),
    };
    var out: ShapeCastHit = undefined;
    if (!f(s.ctx, &c_desc, &out)) return null;
    return .{
        .entity = @bitCast(out.entity),
        .collider_entity = @bitCast(out.collider_entity),
        .distance = out.distance,
        .point = out.point,
        .normal = out.normal,
    };
}

/// Dispatches a multi-hit `shape_cast_all` query through `slot` into `out_hits`.
pub fn hostShapeCastAll(
    slot: *const Slot,
    desc: queries.ShapeCastDesc,
    out_hits: []queries.ShapeCastHit,
) capabilities.PhysicsError!queries.ShapeCastAllResult {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.shape_cast_all orelse return error.UnsupportedPhysicsCapability;
    const c_desc: ShapeCastDesc = .{
        .shape = shapeToC(desc.shape),
        .origin = desc.origin,
        .rotation = desc.rotation,
        .direction = desc.direction,
        .max_distance = desc.max_distance,
        .filter = queryFilterToC(desc.filter),
    };
    var stack_buf: [256]ShapeCastHit = undefined;
    var heap_buf: ?[]ShapeCastHit = null;
    defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

    const c_slice: []ShapeCastHit = if (out_hits.len <= stack_buf.len)
        stack_buf[0..out_hits.len]
    else blk: {
        heap_buf = std.heap.page_allocator.alloc(ShapeCastHit, out_hits.len) catch return error.BackendFailed;
        break :blk heap_buf.?;
    };

    var count: usize = 0;
    var truncated: bool = false;
    if (f(s.ctx, &c_desc, c_slice.ptr, c_slice.len, &count, &truncated) != OK) return error.BackendFailed;
    const safe_count = @min(count, out_hits.len);
    for (0..safe_count) |i| {
        out_hits[i] = .{
            .entity = @bitCast(c_slice[i].entity),
            .collider_entity = @bitCast(c_slice[i].collider_entity),
            .distance = c_slice[i].distance,
            .point = c_slice[i].point,
            .normal = c_slice[i].normal,
        };
    }
    return .{ .count = safe_count, .truncated = truncated };
}

fn readOverlapHits(c_slice: []const OverlapHit, out_hits: []queries.OverlapHit, count: usize, truncated: bool) queries.OverlapResult {
    const safe_count = @min(count, out_hits.len);
    for (0..safe_count) |i| {
        out_hits[i] = .{
            .entity = @bitCast(c_slice[i].entity),
            .collider_entity = @bitCast(c_slice[i].collider_entity),
        };
    }
    return .{ .count = safe_count, .truncated = truncated };
}

/// Dispatches a sphere `overlap_sphere` query through `slot` into `out_hits`.
pub fn hostOverlapSphere(
    slot: *const Slot,
    center: [3]f32,
    radius: f32,
    filter: queries.QueryFilter,
    out_hits: []queries.OverlapHit,
) capabilities.PhysicsError!queries.OverlapResult {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.overlap_sphere orelse return error.UnsupportedPhysicsCapability;
    const c_filter = overlapFilterToC(filter);
    var stack_buf: [256]OverlapHit = undefined;
    var heap_buf: ?[]OverlapHit = null;
    defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

    const c_slice: []OverlapHit = if (out_hits.len <= stack_buf.len)
        stack_buf[0..out_hits.len]
    else blk: {
        heap_buf = std.heap.page_allocator.alloc(OverlapHit, out_hits.len) catch return error.BackendFailed;
        break :blk heap_buf.?;
    };

    var count: usize = 0;
    var truncated: bool = false;
    if (f(s.ctx, &center, radius, &c_filter, c_slice.ptr, c_slice.len, &count, &truncated) != OK) return error.BackendFailed;
    return readOverlapHits(c_slice, out_hits, count, truncated);
}

/// Dispatches an oriented box `overlap_box` query through `slot` into `out_hits`.
pub fn hostOverlapBox(
    slot: *const Slot,
    center: [3]f32,
    half_extents: [3]f32,
    rotation: [4]f32,
    filter: queries.QueryFilter,
    out_hits: []queries.OverlapHit,
) capabilities.PhysicsError!queries.OverlapResult {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.overlap_box orelse return error.UnsupportedPhysicsCapability;
    const c_filter = overlapFilterToC(filter);
    var stack_buf: [256]OverlapHit = undefined;
    var heap_buf: ?[]OverlapHit = null;
    defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

    const c_slice: []OverlapHit = if (out_hits.len <= stack_buf.len)
        stack_buf[0..out_hits.len]
    else blk: {
        heap_buf = std.heap.page_allocator.alloc(OverlapHit, out_hits.len) catch return error.BackendFailed;
        break :blk heap_buf.?;
    };

    var count: usize = 0;
    var truncated: bool = false;
    if (f(s.ctx, &center, &half_extents, &rotation, &c_filter, c_slice.ptr, c_slice.len, &count, &truncated) != OK) return error.BackendFailed;
    return readOverlapHits(c_slice, out_hits, count, truncated);
}

/// Dispatches an oriented capsule `overlap_capsule` query through `slot` into `out_hits`.
pub fn hostOverlapCapsule(
    slot: *const Slot,
    center: [3]f32,
    radius: f32,
    half_height: f32,
    rotation: [4]f32,
    filter: queries.QueryFilter,
    out_hits: []queries.OverlapHit,
) capabilities.PhysicsError!queries.OverlapResult {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.overlap_capsule orelse return error.UnsupportedPhysicsCapability;
    const c_filter = overlapFilterToC(filter);
    var stack_buf: [256]OverlapHit = undefined;
    var heap_buf: ?[]OverlapHit = null;
    defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

    const c_slice: []OverlapHit = if (out_hits.len <= stack_buf.len)
        stack_buf[0..out_hits.len]
    else blk: {
        heap_buf = std.heap.page_allocator.alloc(OverlapHit, out_hits.len) catch return error.BackendFailed;
        break :blk heap_buf.?;
    };

    var count: usize = 0;
    var truncated: bool = false;
    if (f(s.ctx, &center, radius, half_height, &rotation, &c_filter, c_slice.ptr, c_slice.len, &count, &truncated) != OK) return error.BackendFailed;
    return readOverlapHits(c_slice, out_hits, count, truncated);
}

/// Dispatches a general shape `overlap_shape` query through `slot` into `out_hits`.
pub fn hostOverlapShape(
    slot: *const Slot,
    desc: queries.OverlapShapeDesc,
    out_hits: []queries.OverlapHit,
) capabilities.PhysicsError!queries.OverlapResult {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.overlap_shape orelse return error.UnsupportedPhysicsCapability;
    const c_desc: OverlapShapeDesc = .{
        .shape = shapeToC(desc.shape),
        .position = desc.position,
        .rotation = desc.rotation,
        .filter = queryFilterToC(desc.filter),
    };
    var stack_buf: [256]OverlapHit = undefined;
    var heap_buf: ?[]OverlapHit = null;
    defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

    const c_slice: []OverlapHit = if (out_hits.len <= stack_buf.len)
        stack_buf[0..out_hits.len]
    else blk: {
        heap_buf = std.heap.page_allocator.alloc(OverlapHit, out_hits.len) catch return error.BackendFailed;
        break :blk heap_buf.?;
    };

    var count: usize = 0;
    var truncated: bool = false;
    if (f(s.ctx, &c_desc, c_slice.ptr, c_slice.len, &count, &truncated) != OK) return error.BackendFailed;
    return readOverlapHits(c_slice, out_hits, count, truncated);
}

/// Dispatches a `closest_point` proximity query through `slot`.
pub fn hostClosestPoint(
    slot: *const Slot,
    point: [3]f32,
    max_distance: f32,
    filter: queries.QueryFilter,
) capabilities.PhysicsError!?queries.ClosestPointResult {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.closest_point orelse return error.UnsupportedPhysicsCapability;
    const c_filter = overlapFilterToC(filter);
    var out: ClosestPointResult = undefined;
    if (!f(s.ctx, &point, max_distance, &c_filter, &out)) return null;
    return .{
        .entity = @bitCast(out.entity),
        .collider_entity = @bitCast(out.collider_entity),
        .point = out.point,
        .normal = out.normal,
        .distance = out.distance,
        .is_inside = out.is_inside != 0,
    };
}

/// Dispatches a boolean `intersects` overlap test through `slot`.
pub fn hostIntersects(
    slot: *const Slot,
    shape: components.ColliderShape,
    transform: queries.ShapeTransform,
    filter: queries.QueryFilter,
) capabilities.PhysicsError!bool {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.intersects orelse return error.UnsupportedPhysicsCapability;
    const c_shape = shapeToC(shape);
    const c_xf: Transform = .{ .pos = transform.position, .rot = transform.rotation };
    const c_filter = overlapFilterToC(filter);
    return f(s.ctx, &c_shape, &c_xf, &c_filter);
}

/// Dispatches `create_joint` between `body_a_id` and `body_b_id` through `slot`, returning the native joint ID.
pub fn hostCreateJoint(slot: *const Slot, body_a_id: u64, body_b_id: u64, joint: components.Joint) capabilities.PhysicsError!u64 {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.create_joint orelse return error.UnsupportedPhysicsCapability;
    const c_desc = jointToC(body_a_id, body_b_id, joint);
    var id: u64 = 0;
    if (f(s.ctx, body_a_id, body_b_id, &c_desc, &id) != OK) return error.BackendFailed;
    return id;
}

/// Dispatches `destroy_joint` for `joint_id` through `slot` if compatible and bound.
pub fn hostDestroyJoint(slot: *const Slot, joint_id: u64) void {
    const s = checkedSlot(slot) orelse return;
    if (s.vt.destroy_joint) |f| f(s.ctx, joint_id);
}

/// Dispatches `update_joint` for `joint_id` through `slot`.
pub fn hostUpdateJoint(slot: *const Slot, joint_id: u64, body_a_id: u64, body_b_id: u64, joint: components.Joint) capabilities.PhysicsError!void {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.update_joint orelse return error.UnsupportedPhysicsCapability;
    const c_desc = jointToC(body_a_id, body_b_id, joint);
    if (f(s.ctx, joint_id, &c_desc) != OK) return error.BackendFailed;
}

/// Queries whether `joint_id` has broken through `slot`.
pub fn hostIsJointBroken(slot: *const Slot, joint_id: u64) capabilities.PhysicsError!?bool {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.is_joint_broken orelse return error.UnsupportedPhysicsCapability;
    var out: bool = false;
    if (!f(s.ctx, joint_id, &out)) return null;
    return out;
}

/// Drains pending `CollisionEvent` records from `slot` into `out_events`, returning the number written.
pub fn hostDrainEvents(slot: *const Slot, out_events: []events.CollisionEvent) usize {
    const s = checkedSlot(slot) orelse return 0;
    const f = s.vt.drain_events orelse return 0;
    var stack_buf: [256]CollisionEvent = undefined;
    var heap_buf: ?[]CollisionEvent = null;
    defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

    const c_slice: []CollisionEvent = if (out_events.len <= stack_buf.len)
        stack_buf[0..out_events.len]
    else blk: {
        heap_buf = std.heap.page_allocator.alloc(CollisionEvent, out_events.len) catch return 0;
        break :blk heap_buf.?;
    };

    const n = @min(f(s.ctx, c_slice.ptr, c_slice.len), out_events.len);
    for (0..n) |i| {
        out_events[i] = .{
            .entity_a = @bitCast(c_slice[i].entity_a),
            .entity_b = @bitCast(c_slice[i].entity_b),
            .collider_entity_a = @bitCast(c_slice[i].collider_entity_a),
            .collider_entity_b = @bitCast(c_slice[i].collider_entity_b),
            .phase = if (c_slice[i].phase == 0) .started else .ended,
            .normal = c_slice[i].normal,
            .point = c_slice[i].point,
            .penetration_depth = c_slice[i].penetration_depth,
            .relative_velocity = c_slice[i].relative_velocity,
            .impulse = c_slice[i].impulse,
            .has_impulse = c_slice[i].has_impulse != 0,
            .is_sensor = c_slice[i].is_sensor != 0,
            .kind = switch (c_slice[i].kind) {
                0 => .contact,
                1 => .sleep,
                2 => .wake,
                3 => .joint_broken,
                else => .contact,
            },
        };
    }
    return n;
}

/// Clears pending backend events via `slot`, returning the dropped count if supported.
pub fn hostClearEvents(slot: *const Slot) ?usize {
    const s = checkedSlot(slot) orelse return null;
    const f = s.vt.clear_events orelse return null;
    return f(s.ctx);
}

/// Collects debug wireframe `DebugLine` segments from `slot` into `out_lines`, returning the number written.
pub fn hostDebugDraw(slot: *const Slot, out_lines: []interface.DebugLine) capabilities.PhysicsError!usize {
    const s = checkedSlot(slot) orelse return error.MissingPhysicsBackend;
    const f = s.vt.debug_draw orelse return error.UnsupportedPhysicsCapability;
    var stack_buf: [256]DebugLine = undefined;
    var heap_buf: ?[]DebugLine = null;
    defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

    const c_slice: []DebugLine = if (out_lines.len <= stack_buf.len)
        stack_buf[0..out_lines.len]
    else blk: {
        heap_buf = std.heap.page_allocator.alloc(DebugLine, out_lines.len) catch return error.BackendFailed;
        break :blk heap_buf.?;
    };

    const n = @min(f(s.ctx, c_slice.ptr, c_slice.len), out_lines.len);
    for (0..n) |i| {
        out_lines[i] = .{
            .start = c_slice[i].start,
            .end = c_slice[i].end,
            .color = c_slice[i].color,
        };
    }
    return n;
}

/// Forwards solver hooks to a C-ABI plugin backend when `set_hooks` is provided.
pub fn hostSetHooks(slot: *const Slot, hooks: Hooks) void {
    const s = checkedSlot(slot) orelse return;
    if (s.vt.set_hooks) |f| {
        f(s.ctx, &hooks);
    }
}
