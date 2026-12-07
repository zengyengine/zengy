//! Data-driven JSON scene loader for `examples/physics/scenes/*.json`.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const physics = @import("physics");

/// Embedded JSON scene definitions matching `examples/visual-prism/scene/`.
pub const SCENE_FILES = [_][]const u8{
    @embedFile("../scenes/01_gravity_and_bounce.json"),
    @embedFile("../scenes/02_kinematic_platform_stack.json"),
    @embedFile("../scenes/03_sensors_and_events.json"),
    @embedFile("../scenes/04_force_fields_and_mass.json"),
    @embedFile("../scenes/05_spatial_queries_and_layers.json"),
    @embedFile("../scenes/06_locked_axes_cannon.json"),
};

pub const SCENE_LABELS = [_][]const u8{
    "01 - Gravity Scale & Explosion",
    "02 - Kinematic Platform & Stack",
    "03 - Sensors & Collision Events",
    "04 - Force Fields & Mass",
    "05 - Spatial Queries & Layers",
    "06 - Locked Axes & Cannon",
};

pub const BodySpec = struct {
    tag: []const u8 = "body",
    body_type: []const u8 = "dynamic",
    pos: [3]f32 = .{ 0, 0, 0 },
    half_extents: [3]f32 = .{ 0.5, 0.5, 0.5 },
    color: [4]f32 = .{ 0.8, 0.8, 0.8, 1.0 },
    gravity_scale: f32 = 1.0,
    mass: f32 = 1.0,
    linear_damping: f32 = 0.0,
    restitution: f32 = 0.0,
    friction: f32 = 0.5,
    is_sensor: bool = false,
    layer: u32 = 0xFFFF_FFFF,
    lock_x: bool = false,
    lock_y: bool = false,
    lock_z: bool = false,
};

pub const SceneSpec = struct {
    name: []const u8,
    description: []const u8 = "",
    mode: []const u8 = "explosion",
    camera_pos: [3]f32 = .{ 0, 4.5, 11.5 },
    camera_target: [3]f32 = .{ 0, 1.5, 0.0 },
    bodies: []const BodySpec,
};

pub const SpawnedEntity = struct {
    entity: engine.EntityHandle,
    tag: [32]u8 = @splat(0),
    tag_len: usize = 0,
    base_color: [4]f32,
    start_pos: [3]f32,
    half_extents: [3]f32,
    layer: u32,
    is_sensor: bool,

    pub fn tagSlice(self: *const SpawnedEntity) []const u8 {
        return self.tag[0..self.tag_len];
    }
};

pub fn parseScene(allocator: std.mem.Allocator, index: usize) !std.json.Parsed(SceneSpec) {
    const raw = SCENE_FILES[index % SCENE_FILES.len];
    return std.json.parseFromSlice(SceneSpec, allocator, raw, .{ .ignore_unknown_fields = true });
}

fn parseBodyType(s: []const u8) physics.RigidBodyType {
    if (std.mem.eql(u8, s, "static")) return .static;
    if (std.mem.eql(u8, s, "kinematic")) return .kinematic;
    return .dynamic;
}

/// Spawns all physics bodies declared in `spec` into `world` and records them in `out_entities`.
pub fn spawnPhysicsBodies(
    allocator: std.mem.Allocator,
    world: *engine.World,
    spec: SceneSpec,
    out_entities: *std.ArrayList(SpawnedEntity),
) !void {
    for (spec.bodies) |b| {
        const e = try world.spawn();
        try world.set(e, LocalTransform3D, .{ .translation = b.pos });
        try world.set(e, physics.RigidBody, .{
            .body_type = parseBodyType(b.body_type),
            .linear_damping = b.linear_damping,
        });
        try world.set(e, physics.Collider, .{
            .shape = .{
                .box = .{
                    .half_x = b.half_extents[0],
                    .half_y = b.half_extents[1],
                    .half_z = b.half_extents[2],
                },
            },
        });
        try world.set(e, physics.GravityScale, .{ .scale = b.gravity_scale });
        try world.set(e, physics.MassProperties, .{ .mass = b.mass });
        try world.set(e, physics.PhysicsMaterial, .{
            .friction = b.friction,
            .restitution = b.restitution,
        });
        try world.set(e, physics.CollisionLayers, .{ .memberships = b.layer });
        if (b.is_sensor) {
            try world.set(e, physics.Sensor, .{ .enabled = true });
        }
        if (b.lock_x or b.lock_y or b.lock_z) {
            try world.set(e, physics.LockedAxes, .{
                .lock_translation_x = b.lock_x,
                .lock_translation_y = b.lock_y,
                .lock_translation_z = b.lock_z,
            });
        }
        try world.set(e, physics.Velocity, .{});
        if (parseBodyType(b.body_type) == .dynamic) {
            try world.set(e, physics.PhysicsInterpolation, .{});
            try world.set(e, scene.incremental.PresentationTransform3D, .{
                .active = false,
                .owner_id = physics.MODULE_OWNER_ID,
            });
        }

        var rec = SpawnedEntity{
            .entity = e,
            .base_color = b.color,
            .start_pos = b.pos,
            .half_extents = b.half_extents,
            .layer = b.layer,
            .is_sensor = b.is_sensor,
        };
        const len = @min(b.tag.len, rec.tag.len);
        @memcpy(rec.tag[0..len], b.tag[0..len]);
        rec.tag_len = len;
        try out_entities.append(allocator, rec);
    }
}

/// Despawns every entity in `entities` and clears the list.
pub fn despawnAll(world: *engine.World, entities: *std.ArrayList(SpawnedEntity)) void {
    for (entities.items) |item| {
        if (world.isAlive(item.entity)) {
            _ = world.despawn(item.entity) catch {};
        }
    }
    entities.clearRetainingCapacity();
}
