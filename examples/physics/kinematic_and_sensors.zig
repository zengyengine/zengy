//! Scene 4 (Headless): Kinematic elevator platform lifting dynamic crates + Sensor trigger events.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const physics = @import("physics");
const ReferenceBackend = @import("helpers/reference_backend.zig").ReferenceBackend;

/// Verifies:
/// 1. A kinematic platform pushes a resting dynamic box upward when elevated.
/// 2. A dynamic body passes straight through a `Sensor` without collision impulse,
///    triggering both `physics.sensor_entered` and `physics.sensor_exited` events.
pub fn run(allocator: std.mem.Allocator) !void {
    var backend = ReferenceBackend.init(allocator);
    defer backend.deinit();

    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();

    try app.registerModule(physics.module());

    const SensorLog = struct {
        entered: u32 = 0,
        exited: u32 = 0,
        fn onEntered(ud: ?*anyopaque, _: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.entered += 1;
        }
        fn onExited(ud: ?*anyopaque, _: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.exited += 1;
        }
    };
    var log = SensorLog{};
    _ = try app.events.subscribe(0, "physics.sensor_entered", SensorLog.onEntered, &log);
    _ = try app.events.subscribe(0, "physics.sensor_exited", SensorLog.onExited, &log);

    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(5004, ReferenceBackend.vtable(), &backend);
    defer svc.unregisterBackend(5004) catch {};

    // Kinematic platform starting at y = 0.0 (top y = 0.25).
    const platform = try app.world.spawn();
    try app.world.set(platform, LocalTransform3D, .{ .translation = .{ -3, 0.0, 0 } });
    try app.world.set(platform, physics.RigidBody, .{ .body_type = .kinematic });
    try app.world.set(platform, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 1.5, .half_y = 0.25, .half_z = 1.5 } } });

    // Dynamic crate resting on top of the platform (y = 0.75).
    const rider = try app.world.spawn();
    try app.world.set(rider, LocalTransform3D, .{ .translation = .{ -3, 0.80, 0 } });
    try app.world.set(rider, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(rider, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });

    // Static sensor trigger zone at x = 3, y = 2.5 (no physical blocking).
    const sensor_zone = try app.world.spawn();
    try app.world.set(sensor_zone, LocalTransform3D, .{ .translation = .{ 3, 2.5, 0 } });
    try app.world.set(sensor_zone, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(sensor_zone, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 1.5, .half_y = 0.5, .half_z = 1.5 } } });
    try app.world.set(sensor_zone, physics.Sensor, .{ .enabled = true });

    // Dynamic dropper above sensor at x = 3, y = 5.0.
    const dropper = try app.world.spawn();
    try app.world.set(dropper, LocalTransform3D, .{ .translation = .{ 3, 5.0, 0 } });
    try app.world.set(dropper, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(dropper, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.4, .half_y = 0.4, .half_z = 0.4 } } });

    var tick: usize = 0;
    while (tick < 70) : (tick += 1) {
        // Elevate kinematic platform steadily to y = 2.1.
        if (app.world.get(platform, LocalTransform3D)) |pxf| {
            pxf.translation[1] += 0.03;
        }
        try app.tick(1.0 / 60.0);
    }

    const platform_y = app.world.getConst(platform, LocalTransform3D).?.translation[1];
    const rider_y = app.world.getConst(rider, LocalTransform3D).?.translation[1];
    const dropper_y = app.world.getConst(dropper, LocalTransform3D).?.translation[1];

    // Rider was lifted by the kinematic platform (top = platform_y + 0.25, rider center = top + 0.5).
    try std.testing.expect(rider_y > platform_y + 0.6);
    // Dropper fell cleanly through the sensor zone (sensor bottom = 2.0).
    try std.testing.expect(dropper_y < 0.0);
    // Both sensor entered and exited events fired.
    try std.testing.expect(log.entered >= 1);
    try std.testing.expect(log.exited >= 1);
}

test "kinematic_and_sensors: kinematic lift and non-blocking sensor events" {
    try run(std.testing.allocator);
}

test "kinematic_and_sensors: ReferenceBackend velocity-based kinematic integration" {
    var backend = ReferenceBackend.init(std.testing.allocator);
    defer backend.deinit();

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();

    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(5005, ReferenceBackend.vtable(), &backend);
    defer svc.unregisterBackend(5005) catch {};

    const mover = try app.world.spawn();
    try app.world.set(mover, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(mover, physics.RigidBody, .{ .body_type = .kinematic, .kinematic_mode = .velocity_based });
    try app.world.set(mover, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app.world.set(mover, physics.Velocity, .{ .linear = .{ 6.0, 0, 0 } });

    try app.tickFixed();
    const pos_x = app.world.getConst(mover, LocalTransform3D).?.translation[0];
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), pos_x, 1e-4);
}
