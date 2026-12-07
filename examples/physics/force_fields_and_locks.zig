//! Scene 5 (Headless): Force fields (`ExternalForce`), `MassProperties` ($a = F/m$), and `LockedAxes`.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const physics = @import("physics");
const ReferenceBackend = @import("helpers/reference_backend.zig").ReferenceBackend;

/// Verifies:
/// 1. Persistent `ExternalForce` accelerates a 1kg body twice as fast as a 2kg body.
/// 2. `LockedAxes` prevents translation on locked axes even under gravity and impulses.
pub fn run(allocator: std.mem.Allocator) !void {
    var backend = ReferenceBackend.init(allocator);
    defer backend.deinit();

    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();

    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(5005, ReferenceBackend.vtable(), &backend);
    defer svc.unregisterBackend(5005) catch {};

    const light = try app.world.spawn();
    try app.world.set(light, LocalTransform3D, .{ .translation = .{ 0, 5, 0 } });
    try app.world.set(light, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(light, physics.GravityScale, .{ .scale = 0.0 });
    try app.world.set(light, physics.MassProperties, .{ .mass = 1.0 });
    try app.world.set(light, physics.ExternalForce, .{ .force = .{ 10, 0, 0 }, .persistent = true });
    try app.world.set(light, physics.Velocity, .{});

    const heavy = try app.world.spawn();
    try app.world.set(heavy, LocalTransform3D, .{ .translation = .{ 0, 7, 0 } });
    try app.world.set(heavy, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(heavy, physics.GravityScale, .{ .scale = 0.0 });
    try app.world.set(heavy, physics.MassProperties, .{ .mass = 2.0 });
    try app.world.set(heavy, physics.ExternalForce, .{ .force = .{ 10, 0, 0 }, .persistent = true });
    try app.world.set(heavy, physics.Velocity, .{});

    // Rail slider: locked Y and Z, free along X under gravity + X impulse.
    const slider = try app.world.spawn();
    try app.world.set(slider, LocalTransform3D, .{ .translation = .{ 0, 3, 2 } });
    try app.world.set(slider, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(slider, physics.LockedAxes, .{ .lock_translation_y = true, .lock_translation_z = true });
    try app.world.set(slider, physics.ExternalImpulse, .{ .impulse = .{ 6, 10, 10 } });
    try app.world.set(slider, physics.Velocity, .{});

    var tick: usize = 0;
    while (tick < 30) : (tick += 1) {
        try app.tick(1.0 / 60.0);
    }

    const light_vx = app.world.getConst(light, physics.Velocity).?.linear[0];
    const heavy_vx = app.world.getConst(heavy, physics.Velocity).?.linear[0];
    // Same force, 1kg vs 2kg -> light_vx ≈ 2 * heavy_vx.
    try std.testing.expectApproxEqAbs(light_vx, heavy_vx * 2.0, 0.05);

    const slider_pos = app.world.getConst(slider, LocalTransform3D).?.translation;
    try std.testing.expect(slider_pos[0] > 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), slider_pos[1], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), slider_pos[2], 0.0001);
}

test "force_fields_and_locks: persistent force, mass ratio, and locked axes" {
    try run(std.testing.allocator);
}
