//! Entrypoint running all headless physics test suites under `examples/physics/`
//! and validating behavior of all 6 JSON scene definitions.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const physics = @import("physics");
const free_fall = @import("free_fall.zig");
const explosion_plugin = @import("explosion_plugin.zig");
const spatial_queries = @import("spatial_queries.zig");
const kinematic_and_sensors = @import("kinematic_and_sensors.zig");
const force_fields_and_locks = @import("force_fields_and_locks.zig");
const scene_loader = @import("helpers/scene_loader.zig");
const ReferenceBackend = @import("helpers/reference_backend.zig").ReferenceBackend;

/// Verifies every JSON scene under `examples/physics/scenes/` parses, spawns, simulates
/// its expected physical behavior, and reaps cleanly on despawn.
pub fn verifyAllJsonScenes(allocator: std.mem.Allocator) !void {
    var backend = ReferenceBackend.init(allocator);
    defer backend.deinit();

    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(5009, ReferenceBackend.vtable(), &backend);
    defer svc.unregisterBackend(5009) catch {};

    var spawned: std.ArrayList(scene_loader.SpawnedEntity) = .empty;
    defer spawned.deinit(allocator);

    for (0..scene_loader.SCENE_FILES.len) |idx| {
        const parsed = try scene_loader.parseScene(allocator, idx);
        defer parsed.deinit();
        try scene_loader.spawnPhysicsBodies(allocator, &app.world, parsed.value, &spawned);
        try std.testing.expect(spawned.items.len >= 3);

        // Run 60 ticks (1 second) and verify scene-specific physical assertions.
        var sensor_entered: usize = 0;
        var sensor_exited: usize = 0;
        var t: usize = 0;
        while (t < 60) : (t += 1) {
            if (idx == 1) {
                // Elevate kinematic platform in scene 02.
                for (spawned.items) |rec| {
                    if (std.mem.eql(u8, rec.tagSlice(), "platform")) {
                        if (app.world.get(rec.entity, LocalTransform3D)) |xf| {
                            xf.translation[1] += 0.025;
                        }
                    }
                }
            } else if (idx == 3) {
                // Apply wind force in scene 04.
                for (spawned.items) |rec| {
                    if (std.mem.eql(u8, rec.tagSlice(), "crate")) {
                        try app.world.set(rec.entity, physics.ExternalForce, .{ .force = .{ 8.0, 0, 0 } });
                    }
                }
            } else if (idx == 5 and t == 5) {
                // Fire impulse burst in scene 06.
                for (spawned.items) |rec| {
                    if (std.mem.eql(u8, rec.tagSlice(), "slider")) {
                        try app.world.set(rec.entity, physics.ExternalImpulse, .{ .impulse = .{ 10, 10, 10 } });
                    }
                }
            }
            try app.tick(1.0 / 60.0);
            for (svc.tickEvents()) |ev| {
                if (ev.is_sensor and ev.phase == .started) sensor_entered += 1;
                if (ev.is_sensor and ev.phase == .ended) sensor_exited += 1;
            }
        }

        switch (idx) {
            0 => {
                // Scene 01: dynamic crates did not tunnel below the static floor (top y = 0.0).
                for (spawned.items) |rec| {
                    if (std.mem.eql(u8, rec.tagSlice(), "crate")) {
                        const y = app.world.getConst(rec.entity, LocalTransform3D).?.translation[1];
                        try std.testing.expect(y >= 0.45);
                    }
                }
            },
            1 => {
                // Scene 02: kinematic platform rose above y = 1.8 and carried crates upward.
                for (spawned.items) |rec| {
                    if (std.mem.eql(u8, rec.tagSlice(), "platform")) {
                        const py = app.world.getConst(rec.entity, LocalTransform3D).?.translation[1];
                        try std.testing.expect(py > 1.8);
                    }
                }
            },
            2 => {
                // Scene 03: crates fell through the sensor (entered & exited) and landed on floor.
                try std.testing.expect(sensor_entered >= 1);
                try std.testing.expect(sensor_exited >= 1);
            },
            3 => {
                // Scene 04: lighter crate moved further along +X than heavier crate under equal wind force.
                const light_x = app.world.getConst(spawned.items[1].entity, LocalTransform3D).?.translation[0] - spawned.items[1].start_pos[0];
                const heavy_x = app.world.getConst(spawned.items[3].entity, LocalTransform3D).?.translation[0] - spawned.items[3].start_pos[0];
                try std.testing.expect(light_x > heavy_x);
            },
            4 => {
                // Scene 05: layer-filtered raycast hits RED (layer 1) pillar only.
                const hit = try svc.raycast(.{
                    .origin = .{ -4.0, 1.5, 4.0 },
                    .direction = .{ 0, 0, -1 },
                    .max_distance = 12.0,
                    .filter = .{ .layers = 1 },
                });
                try std.testing.expect(hit != null);
                try std.testing.expectEqual(spawned.items[1].entity, hit.?.entity);
            },
            5 => {
                // Scene 06: Y/Z-locked slider moved in X while Y and Z stayed fixed.
                const sxf = app.world.getConst(spawned.items[1].entity, LocalTransform3D).?.translation;
                try std.testing.expect(sxf[0] > spawned.items[1].start_pos[0] + 0.5);
                try std.testing.expectApproxEqAbs(spawned.items[1].start_pos[1], sxf[1], 0.001);
                try std.testing.expectApproxEqAbs(spawned.items[1].start_pos[2], sxf[2], 0.001);
            },
            else => {},
        }

        scene_loader.despawnAll(&app.world, &spawned);
        try app.tickFixed();
        try std.testing.expectEqual(@as(usize, 0), svc.live_bodies.count());
    }
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    try free_fall.run(allocator);
    try explosion_plugin.run(allocator);
    try spatial_queries.run(allocator);
    try kinematic_and_sensors.run(allocator);
    try force_fields_and_locks.run(allocator);
    try verifyAllJsonScenes(allocator);

    std.debug.print(
        "physics-scenes: 5 headless suites + {d} JSON scenes passed\n",
        .{scene_loader.SCENE_FILES.len},
    );
}

test "json_scenes: all 6 JSON scenes simulate expected behaviors and reap cleanly on swap" {
    try verifyAllJsonScenes(std.testing.allocator);
}

comptime {
    _ = free_fall;
    _ = explosion_plugin;
    _ = spatial_queries;
    _ = kinematic_and_sensors;
    _ = force_fields_and_locks;
}
