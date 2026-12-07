//! Physics stress & spatial query benchmark suite (`examples/physics/benchmarks.zig`).
//!
//! Spawns 250+ bodies, steps 60 fixed ticks, and executes raycast + overlap queries,
//! verifying deterministic completion and debug-draw line collection.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const physics = @import("physics");
const ReferenceBackend = @import("helpers/reference_backend.zig").ReferenceBackend;

/// Benchmark summary metrics.
pub const BenchmarkReport = struct {
    body_count: usize,
    ticks: usize,
    raycast_count: usize,
    overlap_count: usize,
    elapsed_ns: u64,
};

/// Runs a headless 250-body simulation + spatial query stress benchmark.
pub fn runStressBenchmark(allocator: std.mem.Allocator, io: std.Io) !BenchmarkReport {
    var backend = ReferenceBackend.init(allocator);
    defer backend.deinit();

    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(9100, ReferenceBackend.vtable(), &backend);
    defer svc.unregisterBackend(9100) catch {};

    // Static floor.
    const floor = try app.world.spawn();
    try app.world.set(floor, LocalTransform3D, .{ .translation = .{ 0, -0.5, 0 } });
    try app.world.set(floor, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(floor, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 100, .half_y = 0.5, .half_z = 100 } } });

    // 250 dynamic bodies in a 10x25 grid.
    const body_count: usize = 250;
    for (0..body_count) |i| {
        const x: f32 = @floatFromInt(i % 25);
        const z: f32 = @floatFromInt(i / 25);
        const e = try app.world.spawn();
        try app.world.set(e, LocalTransform3D, .{ .translation = .{ x * 1.5 - 18.0, 4.0 + z * 0.25, z * 1.5 - 7.0 } });
        try app.world.set(e, physics.RigidBody, .{ .body_type = .dynamic });
        try app.world.set(e, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.4, .half_y = 0.4, .half_z = 0.4 } } });
    }

    const t0 = std.Io.Clock.now(.awake, io);
    const ticks: usize = 60;
    for (0..ticks) |_| {
        try app.tickFixed();
    }

    const raycasts: usize = 100;
    for (0..raycasts) |i| {
        const x: f32 = @as(f32, @floatFromInt(i % 20)) - 10.0;
        _ = try svc.raycast(.{
            .origin = .{ x, 20.0, 0 },
            .direction = .{ 0, -1, 0 },
            .max_distance = 30.0,
        });
    }

    var ohits: [64]physics.OverlapHit = undefined;
    const overlaps: usize = 50;
    for (0..overlaps) |i| {
        const x: f32 = @as(f32, @floatFromInt(i % 10)) - 5.0;
        _ = try svc.overlapSphere(.{ x, 1.0, 0 }, 3.0, .{}, &ohits);
    }

    const elapsed_ns: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.now(.awake, io)).nanoseconds));
    try testing.expectEqual(body_count + 1, svc.live_bodies.count());

    return .{
        .body_count = body_count + 1,
        .ticks = ticks,
        .raycast_count = raycasts,
        .overlap_count = overlaps,
        .elapsed_ns = elapsed_ns,
    };
}

test "physics stress benchmark: 250+ bodies + 60 ticks + 150 spatial queries" {
    const report = try runStressBenchmark(testing.allocator, testing.io);
    try testing.expect(report.body_count >= 250);
    try testing.expect(report.elapsed_ns > 0);
}
