//! Scene 1: Free-fall, ground collision, per-entity `GravityScale`, and `CollisionStarted`.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const physics = @import("physics");
const ReferenceBackend = @import("helpers/reference_backend.zig").ReferenceBackend;

/// Spawns a static floor and dynamic boxes with distinct `GravityScale` values,
/// steps 60 fixed ticks, and verifies fall behavior, ground resting, and `CollisionStarted`.
pub fn run(allocator: std.mem.Allocator) !void {
    var backend = ReferenceBackend.init(allocator);
    defer backend.deinit();

    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();

    try app.registerModule(physics.module());

    const EventCounter = struct {
        started: u32 = 0,
        fn onCollision(user_data: ?*anyopaque, _: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(user_data.?));
            self.started += 1;
        }
    };
    var counter = EventCounter{};
    _ = try app.events.subscribe(0, "physics.collision_started", EventCounter.onCollision, &counter);

    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(5001, ReferenceBackend.vtable(), &backend);
    defer svc.unregisterBackend(5001) catch {};

    const floor = try app.world.spawn();
    try app.world.set(floor, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(floor, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(floor, physics.Collider, .{
        .shape = .{ .box = .{ .half_x = 20.0, .half_y = 0.5, .half_z = 20.0 } },
    });

    const box_full = try app.world.spawn();
    try app.world.set(box_full, LocalTransform3D, .{ .translation = .{ -2, 3, 0 } });
    try app.world.set(box_full, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(box_full, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app.world.set(box_full, physics.GravityScale, .{ .scale = 1.0 });

    const box_quarter = try app.world.spawn();
    try app.world.set(box_quarter, LocalTransform3D, .{ .translation = .{ 2, 10, 0 } });
    try app.world.set(box_quarter, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(box_quarter, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app.world.set(box_quarter, physics.GravityScale, .{ .scale = 0.25 });

    const box_zero = try app.world.spawn();
    try app.world.set(box_zero, LocalTransform3D, .{ .translation = .{ 5, 10, 0 } });
    try app.world.set(box_zero, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(box_zero, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app.world.set(box_zero, physics.GravityScale, .{ .scale = 0.0 });

    var tick: usize = 0;
    while (tick < 60) : (tick += 1) {
        try app.tick(1.0 / 60.0);
    }

    const full_y = app.world.getConst(box_full, LocalTransform3D).?.translation[1];
    const quarter_y = app.world.getConst(box_quarter, LocalTransform3D).?.translation[1];
    const zero_y = app.world.getConst(box_zero, LocalTransform3D).?.translation[1];

    // Full-gravity box landed on top of floor (floor top y=0.5 + box half_y=0.5 -> resting center y=1.0).
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), full_y, 0.05);
    // Quarter-gravity box fell slower than full-gravity and stays above floor.
    try std.testing.expect(quarter_y < 10.0 and quarter_y > 8.0);
    // Zero-gravity box did not move.
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), zero_y, 0.0001);
    // CollisionStarted event fired when box_full touched floor.
    try std.testing.expect(counter.started >= 1);
}

test "free_fall: gravity scale, floor collision, and collision events" {
    try run(std.testing.allocator);
}
