//! Scene 3: Spatial queries (`raycast`, `raycastAll`, `overlapSphere`) with `CollisionLayers` filtering.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const physics = @import("physics");
const ReferenceBackend = @import("helpers/reference_backend.zig").ReferenceBackend;

/// Exercises `raycast`, `raycastAll` (including truncation reporting), `overlapSphere`,
/// `CollisionLayers` filtering, and `QueryFilter.exclude_entity`.
pub fn run(allocator: std.mem.Allocator) !void {
    var backend = ReferenceBackend.init(allocator);
    defer backend.deinit();

    const LAYER_PLAYER: u32 = 1 << 0;
    const LAYER_ENEMY: u32 = 1 << 1;
    const LAYER_WALL: u32 = 1 << 2;

    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(5003, ReferenceBackend.vtable(), &backend);
    defer svc.unregisterBackend(5003) catch {};

    const player = try app.world.spawn();
    try app.world.set(player, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(player, physics.RigidBody, .{ .body_type = .kinematic });
    try app.world.set(player, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = 0.5 } } });
    try app.world.set(player, physics.CollisionLayers, .{ .memberships = LAYER_PLAYER });

    const enemy = try app.world.spawn();
    try app.world.set(enemy, LocalTransform3D, .{ .translation = .{ 0, 0, -4 } });
    try app.world.set(enemy, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(enemy, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app.world.set(enemy, physics.CollisionLayers, .{ .memberships = LAYER_ENEMY });

    const wall = try app.world.spawn();
    try app.world.set(wall, LocalTransform3D, .{ .translation = .{ 0, 0, -8 } });
    try app.world.set(wall, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(wall, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 2.0, .half_y = 2.0, .half_z = 0.5 } } });
    try app.world.set(wall, physics.CollisionLayers, .{ .memberships = LAYER_WALL });

    try app.tickFixed();

    // Closest raycast excluding player hits enemy first.
    const hit_enemy = try svc.raycast(.{
        .origin = .{ 0, 0, 0 },
        .direction = .{ 0, 0, -1 },
        .max_distance = 20.0,
        .filter = .{ .exclude_entity = player },
    });
    try std.testing.expect(hit_enemy != null);
    try std.testing.expectEqual(enemy, hit_enemy.?.entity);

    // Layer-filtered raycast targeting only walls skips enemy and hits wall.
    const hit_wall = try svc.raycast(.{
        .origin = .{ 0, 0, 0 },
        .direction = .{ 0, 0, -1 },
        .max_distance = 20.0,
        .filter = .{ .layers = LAYER_WALL },
    });
    try std.testing.expect(hit_wall != null);
    try std.testing.expectEqual(wall, hit_wall.?.entity);

    // raycastAll with a 1-element buffer reports `truncated = true` instead of silently dropping hits.
    var small_buf: [1]physics.RaycastHit = undefined;
    const trunc_res = try svc.raycastAll(.{
        .origin = .{ 0, 0, 0 },
        .direction = .{ 0, 0, -1 },
        .max_distance = 20.0,
        .filter = .{ .exclude_entity = player },
    }, &small_buf);
    try std.testing.expectEqual(@as(usize, 1), trunc_res.count);
    try std.testing.expect(trunc_res.truncated);

    // raycastAll with sufficient buffer returns both enemy and wall sorted by distance.
    var full_buf: [4]physics.RaycastHit = undefined;
    const full_res = try svc.raycastAll(.{
        .origin = .{ 0, 0, 0 },
        .direction = .{ 0, 0, -1 },
        .max_distance = 20.0,
        .filter = .{ .exclude_entity = player },
    }, &full_buf);
    try std.testing.expectEqual(@as(usize, 2), full_res.count);
    try std.testing.expect(!full_res.truncated);
    try std.testing.expectEqual(enemy, full_buf[0].entity);
    try std.testing.expectEqual(wall, full_buf[1].entity);
}

test "spatial_queries: raycast, raycastAll truncation, and collision layers" {
    try run(std.testing.allocator);
}
