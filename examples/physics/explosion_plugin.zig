//! Scene 2: Independent community `ExplosionPlugin` built purely on public physics APIs + system sets.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const physics = @import("physics");
const ReferenceBackend = @import("helpers/reference_backend.zig").ReferenceBackend;

/// Demonstrates a third-party gameplay plugin scheduled between `physics.sync_in` and `physics.step`,
/// querying nearby bodies via `overlapSphere` and imparting radial impulses through `PhysicsService`.
pub fn run(allocator: std.mem.Allocator) !void {
    var backend = ReferenceBackend.init(allocator);
    defer backend.deinit();
    const ExplosionEvent = struct {
        center: [3]f32,
        radius: f32,
        strength: f32,
        pending: bool = true,
    };

    const ExplosionPlugin = struct {
        fn processExplosions(ctx: *engine.SystemContext) !void {
            const svc = ctx.resources.get(physics.PhysicsService) orelse return;
            const exp = ctx.resources.get(ExplosionEvent) orelse return;
            if (!exp.pending) return;
            exp.pending = false;

            var hit_entities: [16]physics.OverlapHit = undefined;
            const res = try svc.overlapSphere(exp.center, exp.radius, .{}, &hit_entities);
            for (hit_entities[0..res.count]) |hit| {
                const target = hit.entity;
                const xf = ctx.getConst(target, LocalTransform3D) orelse continue;
                const dx = xf.translation[0] - exp.center[0];
                const dy = xf.translation[1] - exp.center[1];
                const dz = xf.translation[2] - exp.center[2];
                const len = @sqrt(dx * dx + dy * dy + dz * dz);
                const dir: [3]f32 = if (len > 1e-4)
                    .{ dx / len, dy / len, dz / len }
                else
                    .{ 0, 1, 0 };
                svc.applyEntityImpulse(target, .{
                    dir[0] * exp.strength,
                    dir[1] * exp.strength,
                    dir[2] * exp.strength,
                }) catch {};
            }
        }
    };

    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.resources.insert(ExplosionEvent, .{
        .center = .{ 0, 0, 0 },
        .radius = 5.0,
        .strength = 12.0,
    });
    try app.addSystem(.{
        .name = "community.explosion.process",
        .stage = .fixed_update,
        .after_sets = &.{physics.SetSyncIn.name},
        .before_sets = &.{physics.SetStep.name},
        .run = ExplosionPlugin.processExplosions,
    });
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(5002, ReferenceBackend.vtable(), &backend);
    defer svc.unregisterBackend(5002) catch {};

    const near_crate = try app.world.spawn();
    try app.world.set(near_crate, LocalTransform3D, .{ .translation = .{ 2, 0, 0 } });
    try app.world.set(near_crate, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(near_crate, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app.world.set(near_crate, physics.GravityScale, .{ .scale = 0.0 });
    try app.world.set(near_crate, physics.Velocity, .{});

    const far_crate = try app.world.spawn();
    try app.world.set(far_crate, LocalTransform3D, .{ .translation = .{ 12, 0, 0 } });
    try app.world.set(far_crate, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(far_crate, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app.world.set(far_crate, physics.GravityScale, .{ .scale = 0.0 });
    try app.world.set(far_crate, physics.Velocity, .{});

    try app.tickFixed();

    const near_vel = app.world.getConst(near_crate, physics.Velocity).?;
    const far_vel = app.world.getConst(far_crate, physics.Velocity).?;
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), near_vel.linear[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), far_vel.linear[0], 0.0001);
}

test "explosion_plugin: radial impulse via overlapSphere and public system sets" {
    try run(std.testing.allocator);
}
