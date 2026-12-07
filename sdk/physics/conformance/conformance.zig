//! Reusable conformance test suite for any `physics.PhysicsBackendVTable`.
//!
//! Validates capability flag consistency, required rigid-body lifecycle, spatial
//! queries, multiple colliders & sensors, events, point forces, sleep/wake,
//! joints, contact modification hooks, and debug draw.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const physics = @import("physics");

fn makeEntity(id: u32) engine.EntityHandle {
    return .{ .index = id, .generation = 1 };
}

/// Runs the full capability-gated conformance suite against `(vtable, ctx)`.
pub fn run(
    allocator: std.mem.Allocator,
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    try validateCapabilityConsistency(vtable, ctx);
    try testRigidBodyLifecycle(vtable, ctx);
    try testSpatialQueries(vtable, ctx);
    try testMultipleCollidersAndSensors(vtable, ctx);
    try testEvents(vtable, ctx);
    try testPointForces(vtable, ctx);
    try testSleepWake(vtable, ctx);
    try testJoints(vtable, ctx);
    try testContactModification(vtable, ctx);
    try testDebugDraw(vtable, ctx);
    try testShapeAssetsAndStaleHandles(allocator, vtable, ctx);
    try testPointForceSubstepConsistency(allocator, vtable, ctx);
    try testExtensionOwnershipAndVersioning(allocator, vtable, ctx);
}

/// Verifies that every advertised capability bit has matching non-null vtable callbacks.
pub fn validateCapabilityConsistency(
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    const caps = vtable.capabilities(ctx);
    try testing.expect(caps.rigid_bodies);
    if (caps.multiple_colliders) {
        try testing.expect(vtable.create_collider != null and vtable.destroy_collider != null);
    }
    if (caps.raycast) try testing.expect(vtable.raycast != null);
    if (caps.raycast_all) try testing.expect(vtable.raycast_all != null);
    if (caps.shape_cast) try testing.expect(vtable.shape_cast != null);
    if (caps.shape_cast_all) try testing.expect(vtable.shape_cast_all != null);
    if (caps.overlap) try testing.expect(vtable.overlap_sphere != null);
    if (caps.closest_point) try testing.expect(vtable.closest_point != null);
    if (caps.intersects) try testing.expect(vtable.intersects != null);
    if (caps.joints) {
        try testing.expect(vtable.create_joint != null and vtable.destroy_joint != null);
    }
    if (caps.shape_assets) {
        try testing.expect(vtable.create_shape != null and vtable.destroy_shape != null);
    }
    if (caps.body_bounds) try testing.expect(vtable.get_body_bounds != null);
    if (caps.debug_draw) try testing.expect(vtable.debug_draw != null);
    if (caps.point_forces) {
        try testing.expect(vtable.apply_force_at_point != null and vtable.apply_impulse_at_point != null);
    }
    if (caps.sleeping) {
        try testing.expect(vtable.sleep != null and vtable.wake_up != null and vtable.is_sleeping != null);
    }
    if (caps.collision_events or caps.sensor_events) {
        try testing.expect(vtable.drain_events != null);
    }
    if (caps.contact_hooks or caps.contact_modification) {
        try testing.expect(vtable.set_hooks != null);
    }
}

/// Validates mandatory rigid body lifecycle: create, pose get/set, step, and destroy.
pub fn testRigidBodyLifecycle(
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    const dyn_id = try vtable.create_body(ctx, .{
        .entity = makeEntity(1001),
        .pose = .{ .pos = .{ 0, 10, 0 } },
        .body = .{ .body_type = .dynamic },
        .initial_collider = .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } },
    });
    defer vtable.destroy_body(ctx, dyn_id);

    const static_id = try vtable.create_body(ctx, .{
        .entity = makeEntity(1002),
        .pose = .{ .pos = .{ 10, 0, 0 } },
        .body = .{ .body_type = .static },
        .initial_collider = .{ .shape = .{ .box = .{ .half_x = 1.0, .half_y = 0.5, .half_z = 1.0 } } },
    });
    defer vtable.destroy_body(ctx, static_id);

    const p0 = vtable.get_pose(ctx, dyn_id) orelse return error.TestUnexpectedResult;
    try testing.expectApproxEqAbs(@as(f32, 10.0), p0.pos[1], 1e-4);

    vtable.set_pose(ctx, dyn_id, .{ .pos = .{ 0, 12, 0 } });
    const p1 = vtable.get_pose(ctx, dyn_id) orelse return error.TestUnexpectedResult;
    try testing.expectApproxEqAbs(@as(f32, 12.0), p1.pos[1], 1e-4);

    var step_i: usize = 0;
    while (step_i < 10) : (step_i += 1) {
        try vtable.step(ctx, 1.0 / 60.0, .{ 0, -9.81, 0 });
    }

    const p2 = vtable.get_pose(ctx, dyn_id) orelse return error.TestUnexpectedResult;
    try testing.expect(p2.pos[1] < 12.0);

    const ps = vtable.get_pose(ctx, static_id) orelse return error.TestUnexpectedResult;
    try testing.expectApproxEqAbs(@as(f32, 10.0), ps.pos[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.0), ps.pos[1], 1e-4);

    if (vtable.set_velocity) |set_vel| {
        if (vtable.get_velocity) |get_vel| {
            set_vel(ctx, dyn_id, .{ .linear = .{ 3.0, 0, 0 } });
            const v = get_vel(ctx, dyn_id) orelse return error.TestUnexpectedResult;
            try testing.expectApproxEqAbs(@as(f32, 3.0), v.linear[0], 1e-4);
        }
    }

    const temp_id = try vtable.create_body(ctx, .{
        .entity = makeEntity(1003),
        .pose = .{ .pos = .{ 20, 0, 0 } },
        .body = .{ .body_type = .static },
        .initial_collider = .{ .shape = .{ .sphere = .{ .radius = 0.5 } } },
    });
    vtable.destroy_body(ctx, temp_id);
    try testing.expect(vtable.get_pose(ctx, temp_id) == null);
}

/// Validates spatial queries gated by advertised capability flags.
pub fn testSpatialQueries(
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    const caps = vtable.capabilities(ctx);
    if (!caps.raycast and !caps.raycast_all and !caps.shape_cast and !caps.overlap and !caps.closest_point and !caps.intersects) {
        return;
    }

    const e_near = makeEntity(2001);
    const e_far = makeEntity(2002);
    const b_near = try vtable.create_body(ctx, .{
        .entity = e_near,
        .pose = .{ .pos = .{ 0, 0, -5 } },
        .body = .{ .body_type = .static },
        .initial_collider = .{
            .shape = .{ .box = .{ .half_x = 1, .half_y = 1, .half_z = 1 } },
            .layers = .{ .memberships = 1 << 0, .filters = 0xFFFF_FFFF },
        },
    });
    defer vtable.destroy_body(ctx, b_near);

    const b_far = try vtable.create_body(ctx, .{
        .entity = e_far,
        .pose = .{ .pos = .{ 0, 0, -10 } },
        .body = .{ .body_type = .static },
        .initial_collider = .{
            .shape = .{ .box = .{ .half_x = 1, .half_y = 1, .half_z = 1 } },
            .layers = .{ .memberships = 1 << 1, .filters = 0xFFFF_FFFF },
        },
    });
    defer vtable.destroy_body(ctx, b_far);

    // Ensure spatial broadphase structures are updated.
    try vtable.step(ctx, 1.0 / 60.0, .{ 0, 0, 0 });

    if (caps.raycast) {
        const ray_fn = vtable.raycast.?;
        const hit = ray_fn(ctx, .{
            .origin = .{ 0, 0, 0 },
            .direction = .{ 0, 0, -1 },
            .max_distance = 20.0,
        }) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(e_near, hit.entity);
        try testing.expectApproxEqAbs(@as(f32, 4.0), hit.distance, 0.05);

        // Opposite direction should miss.
        const miss = ray_fn(ctx, .{
            .origin = .{ 0, 0, 0 },
            .direction = .{ 0, 0, 1 },
            .max_distance = 20.0,
        });
        try testing.expect(miss == null);

        // Exclude near entity should hit far entity.
        const hit_far = ray_fn(ctx, .{
            .origin = .{ 0, 0, 0 },
            .direction = .{ 0, 0, -1 },
            .max_distance = 20.0,
            .filter = .{ .exclude_entity = e_near },
        }) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(e_far, hit_far.entity);

        // Layer mask filtering.
        const hit_layer2 = ray_fn(ctx, .{
            .origin = .{ 0, 0, 0 },
            .direction = .{ 0, 0, -1 },
            .max_distance = 20.0,
            .filter = .{ .layers = 1 << 1 },
        }) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(e_far, hit_layer2.entity);
    }

    if (caps.raycast_all or vtable.raycast_all != null) {
        if (vtable.raycast_all) |ray_all| {
            var hits: [8]physics.RaycastHit = undefined;
            const res = ray_all(ctx, .{
                .origin = .{ 0, 0, 0 },
                .direction = .{ 0, 0, -1 },
                .max_distance = 25.0,
            }, &hits);
            try testing.expectEqual(@as(usize, 2), res.count);
            try testing.expect(!res.truncated);
            try testing.expectEqual(e_near, hits[0].entity);
            try testing.expectEqual(e_far, hits[1].entity);

            var one_hit: [1]physics.RaycastHit = undefined;
            const trunc = ray_all(ctx, .{
                .origin = .{ 0, 0, 0 },
                .direction = .{ 0, 0, -1 },
                .max_distance = 25.0,
            }, &one_hit);
            try testing.expectEqual(@as(usize, 1), trunc.count);
            try testing.expect(trunc.truncated);
        }
    }

    if (caps.shape_cast) {
        const sc_fn = vtable.shape_cast.?;
        const sc_hit = sc_fn(ctx, .{
            .shape = .{ .sphere = .{ .radius = 0.5 } },
            .origin = .{ 0, 0, 0 },
            .direction = .{ 0, 0, -1 },
            .max_distance = 20.0,
        }) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(e_near, sc_hit.entity);
        try testing.expect(sc_hit.distance < 4.0);
    }

    if (caps.overlap) {
        var ohits: [8]physics.OverlapHit = undefined;
        const ov_sphere = vtable.overlap_sphere.?(ctx, .{ 0, 0, -5 }, 1.5, .{}, &ohits);
        try testing.expect(ov_sphere.count >= 1);
        var found_near = false;
        for (ohits[0..ov_sphere.count]) |h| {
            if (std.meta.eql(h.entity, e_near)) found_near = true;
        }
        try testing.expect(found_near);

        const ov_empty = vtable.overlap_sphere.?(ctx, .{ 100, 100, 100 }, 1.0, .{}, &ohits);
        try testing.expectEqual(@as(usize, 0), ov_empty.count);

        if (vtable.overlap_box) |ov_box| {
            const res = ov_box(ctx, .{ 0, 0, -5 }, .{ 1, 1, 1 }, .{ 0, 0, 0, 1 }, .{}, &ohits);
            try testing.expect(res.count >= 1);
        }
        if (vtable.overlap_capsule) |ov_cap| {
            const res = ov_cap(ctx, .{ 0, 0, -5 }, 0.5, 0.5, .{ 0, 0, 0, 1 }, .{}, &ohits);
            try testing.expect(res.count >= 1);
        }
    }

    if (caps.closest_point) {
        const cp = vtable.closest_point.?(ctx, .{ 0, 0, -2 }, 10.0, .{}) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(e_near, cp.entity);
    }

    if (caps.intersects) {
        try testing.expect(vtable.intersects.?(
            ctx,
            .{ .sphere = .{ .radius = 1.0 } },
            .{ .position = .{ 0, 0, -5 } },
            .{},
        ));
        try testing.expect(!vtable.intersects.?(
            ctx,
            .{ .sphere = .{ .radius = 0.5 } },
            .{ .position = .{ 50, 50, 50 } },
            .{},
        ));
    }
}

/// Validates multiple colliders per body and non-solid sensor triggers.
pub fn testMultipleCollidersAndSensors(
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    const caps = vtable.capabilities(ctx);
    if (caps.multiple_colliders) {
        const body_id = try vtable.create_body(ctx, .{
            .entity = makeEntity(3001),
            .pose = .{ .pos = .{ 0, 0, 0 } },
            .body = .{ .body_type = .static },
        });
        defer vtable.destroy_body(ctx, body_id);

        const c1 = try vtable.create_collider.?(ctx, body_id, .{
            .entity = makeEntity(3002),
            .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } },
            .local_translation = .{ -2, 0, 0 },
        });
        const c2 = try vtable.create_collider.?(ctx, body_id, .{
            .entity = makeEntity(3003),
            .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } },
            .local_translation = .{ 2, 0, 0 },
            .is_sensor = caps.sensors,
        });
        vtable.destroy_collider.?(ctx, c2);
        vtable.destroy_collider.?(ctx, c1);
    }

    if (caps.sensors) {
        const sensor_id = try vtable.create_body(ctx, .{
            .entity = makeEntity(3010),
            .pose = .{ .pos = .{ 0, 0, 0 } },
            .body = .{ .body_type = .static },
            .initial_collider = .{
                .shape = .{ .box = .{ .half_x = 2, .half_y = 2, .half_z = 2 } },
                .is_sensor = true,
            },
        });
        defer vtable.destroy_body(ctx, sensor_id);

        const probe_id = try vtable.create_body(ctx, .{
            .entity = makeEntity(3011),
            .pose = .{ .pos = .{ 0, 1, 0 } },
            .body = .{ .body_type = .dynamic },
            .initial_collider = .{
                .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } },
            },
        });
        defer vtable.destroy_body(ctx, probe_id);

        try vtable.step(ctx, 1.0 / 60.0, .{ 0, -9.81, 0 });
        // Sensor must not push the dynamic body upward out of the trigger volume.
        const pose = vtable.get_pose(ctx, probe_id) orelse return error.TestUnexpectedResult;
        try testing.expect(pose.pos[1] <= 1.01);

        if (vtable.drain_events) |drain| {
            var evs: [16]physics.CollisionEvent = undefined;
            _ = drain(ctx, &evs);
        }
    }
}

/// Validates contact started/ended event draining.
pub fn testEvents(
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    const caps = vtable.capabilities(ctx);
    if (!caps.collision_events) return;
    const drain = vtable.drain_events.?;

    if (vtable.clear_events) |clr| _ = clr(ctx);
    var scratch: [32]physics.CollisionEvent = undefined;
    _ = drain(ctx, &scratch);

    const b1 = try vtable.create_body(ctx, .{
        .entity = makeEntity(4001),
        .pose = .{ .pos = .{ 0, 0, 0 } },
        .body = .{ .body_type = .static },
        .initial_collider = .{ .shape = .{ .box = .{ .half_x = 2, .half_y = 0.5, .half_z = 2 } } },
    });
    defer vtable.destroy_body(ctx, b1);

    const b2 = try vtable.create_body(ctx, .{
        .entity = makeEntity(4002),
        .pose = .{ .pos = .{ 0, 0.8, 0 } },
        .body = .{ .body_type = .dynamic },
        .initial_collider = .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } },
    });
    defer vtable.destroy_body(ctx, b2);

    try vtable.step(ctx, 1.0 / 60.0, .{ 0, -9.81, 0 });
    var evs: [16]physics.CollisionEvent = undefined;
    const n1 = drain(ctx, &evs);
    var saw_started = false;
    for (evs[0..n1]) |ev| {
        if (ev.phase == .started and !ev.is_sensor) saw_started = true;
    }
    try testing.expect(saw_started);

    // Move bodies apart and verify .ended event.
    vtable.set_pose(ctx, b2, .{ .pos = .{ 0, 10, 0 } });
    try vtable.step(ctx, 1.0 / 60.0, .{ 0, 0, 0 });
    const n2 = drain(ctx, &evs);
    var saw_ended = false;
    for (evs[0..n2]) |ev| {
        if (ev.phase == .ended and !ev.is_sensor) saw_ended = true;
    }
    try testing.expect(saw_ended);
}

/// Validates point force and point impulse application.
pub fn testPointForces(
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    const caps = vtable.capabilities(ctx);
    if (!caps.point_forces) return;

    const id = try vtable.create_body(ctx, .{
        .entity = makeEntity(5001),
        .pose = .{ .pos = .{ 0, 0, 0 } },
        .body = .{ .body_type = .dynamic },
        .initial_collider = .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } },
    });
    defer vtable.destroy_body(ctx, id);

    vtable.apply_impulse_at_point.?(ctx, id, .{ 0, 5.0, 0 }, .{ 0.5, 0, 0 });
    try vtable.step(ctx, 1.0 / 60.0, .{ 0, 0, 0 });
    const pose = vtable.get_pose(ctx, id) orelse return error.TestUnexpectedResult;
    try testing.expect(pose.pos[1] > 0.0);

    vtable.apply_force_at_point.?(ctx, id, .{ 10.0, 0, 0 }, .{ 0, 0.5, 0 });
    try vtable.step(ctx, 1.0 / 60.0, .{ 0, 0, 0 });
    if (vtable.get_point_velocity) |gpv| {
        const pv = gpv(ctx, id, .{ 0, 0, 0 }) orelse return error.TestUnexpectedResult;
        try testing.expect(pv[0] > 0.0);
    }
}

/// Validates sleep and wake state transitions.
pub fn testSleepWake(
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    const caps = vtable.capabilities(ctx);
    if (!caps.sleeping) return;

    const id = try vtable.create_body(ctx, .{
        .entity = makeEntity(6001),
        .pose = .{ .pos = .{ 0, 0, 0 } },
        .body = .{ .body_type = .dynamic, .can_sleep = true },
        .initial_collider = .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } },
    });
    defer vtable.destroy_body(ctx, id);

    vtable.sleep.?(ctx, id);
    try testing.expectEqual(true, vtable.is_sleeping.?(ctx, id) orelse return error.TestUnexpectedResult);

    vtable.wake_up.?(ctx, id);
    try testing.expectEqual(false, vtable.is_sleeping.?(ctx, id) orelse return error.TestUnexpectedResult);
}

/// Validates joint creation, state query, and destruction.
pub fn testJoints(
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    const caps = vtable.capabilities(ctx);
    if (!caps.joints) return;

    const ba = try vtable.create_body(ctx, .{
        .entity = makeEntity(7001),
        .pose = .{ .pos = .{ 0, 5, 0 } },
        .body = .{ .body_type = .static },
        .initial_collider = .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } },
    });
    defer vtable.destroy_body(ctx, ba);

    const bb = try vtable.create_body(ctx, .{
        .entity = makeEntity(7002),
        .pose = .{ .pos = .{ 1, 5, 0 } },
        .body = .{ .body_type = .dynamic },
        .initial_collider = .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } },
    });
    defer vtable.destroy_body(ctx, bb);

    const jid = try vtable.create_joint.?(ctx, ba, bb, .{
        .body_a = makeEntity(7001),
        .body_b = makeEntity(7002),
        .kind = .{ .hinge = .{
            .anchor_a = .{ 0.5, 0, 0 },
            .anchor_b = .{ -0.5, 0, 0 },
            .axis_a = .{ 0, 1, 0 },
            .axis_b = .{ 0, 1, 0 },
        } },
    });
    defer vtable.destroy_joint.?(ctx, jid);

    try vtable.step(ctx, 1.0 / 60.0, .{ 0, -9.81, 0 });
    if (vtable.is_joint_broken) |jb| {
        try testing.expectEqual(false, jb(ctx, jid) orelse return error.TestUnexpectedResult);
    }
}

/// Validates contact modification / filtering hooks when supported.
pub fn testContactModification(
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    const caps = vtable.capabilities(ctx);
    if (!caps.contact_modification and !caps.contact_hooks) return;

    const HookState = struct {
        called: bool = false,
        fn onMod(raw: *anyopaque, _: *const physics.ContactModInfo, settings: *physics.ContactSettings) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.called = true;
            settings.friction = 0.05;
        }
        fn onFilter(raw: *anyopaque, _: engine.EntityHandle, _: engine.EntityHandle) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.called = true;
            return true;
        }
    };
    var hs = HookState{};
    vtable.set_hooks.?(ctx, .{
        .filter_contact = HookState.onFilter,
        .modify_contact_settings = HookState.onMod,
        .context = &hs,
    });
    defer vtable.set_hooks.?(ctx, .{});

    const b1 = try vtable.create_body(ctx, .{
        .entity = makeEntity(8001),
        .pose = .{ .pos = .{ 0, 0, 0 } },
        .body = .{ .body_type = .static },
        .initial_collider = .{ .shape = .{ .box = .{ .half_x = 2, .half_y = 0.5, .half_z = 2 } } },
    });
    defer vtable.destroy_body(ctx, b1);

    const b2 = try vtable.create_body(ctx, .{
        .entity = makeEntity(8002),
        .pose = .{ .pos = .{ 0, 0.8, 0 } },
        .body = .{ .body_type = .dynamic },
        .initial_collider = .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } },
    });
    defer vtable.destroy_body(ctx, b2);

    try vtable.step(ctx, 1.0 / 60.0, .{ 0, -9.81, 0 });
    try testing.expect(hs.called);
}

/// Validates debug wireframe line generation when supported.
pub fn testDebugDraw(
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    const caps = vtable.capabilities(ctx);
    if (!caps.debug_draw) return;

    const b = try vtable.create_body(ctx, .{
        .entity = makeEntity(9001),
        .pose = .{ .pos = .{ 0, 0, 0 } },
        .body = .{ .body_type = .static },
        .initial_collider = .{ .shape = .{ .box = .{ .half_x = 1, .half_y = 1, .half_z = 1 } } },
    });
    defer vtable.destroy_body(ctx, b);

    var lines: [64]physics.DebugLine = undefined;
    const count = vtable.debug_draw.?(ctx, &lines);
    try testing.expect(count > 0);
}

/// Validates `ShapeInUse` reference counting and stale `PhysicsShapeHandle` rejection in shape queries.
pub fn testShapeAssetsAndStaleHandles(
    allocator: std.mem.Allocator,
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    const caps = vtable.capabilities(ctx);
    if (!caps.shape_assets) return;

    var svc = physics.PhysicsService.init(allocator);
    defer svc.deinit();
    try svc.registerBackend(9101, vtable, ctx);
    defer svc.unregisterBackend(9101) catch {};

    const sh = try svc.createShape(.{
        .convex_hull = .{
            .points = &.{
                .{ 0, 0, 0 },
                .{ 1, 0, 0 },
                .{ 0, 1, 0 },
                .{ 0, 0, 1 },
            },
        },
    });

    const ent = makeEntity(9501);
    if (caps.multiple_colliders) {
        const bh = try svc.createBody(.{ .entity = ent });
        defer svc.destroyBodyHandle(bh) catch {};
        const ch = try svc.createCollider(ent, bh, .{ .shape = .{ .asset = sh } });
        try testing.expectError(error.ShapeInUse, svc.destroyShape(sh));

        if (vtable.update_collider != null) {
            try svc.updateColliderHandle(ch, .{ .shape = .{ .sphere = .{ .radius = 0.5 } } });
        } else {
            svc.destroyColliderForEntity(ent);
        }
        try svc.destroyShape(sh);
    } else {
        const bh = try svc.createBody(.{
            .entity = ent,
            .initial_collider = .{ .shape = .{ .asset = sh } },
        });
        try testing.expectError(error.ShapeInUse, svc.destroyShape(sh));
        try svc.destroyBodyHandle(bh);
        try svc.destroyShape(sh);
    }

    if (caps.shape_cast) {
        try testing.expectError(error.InvalidShapeHandle, svc.shapeCast(.{
            .shape = .{ .asset = sh },
            .origin = .{ 0, 0, 0 },
            .direction = .{ 0, -1, 0 },
            .max_distance = 10.0,
        }));
    }
    if (caps.shape_cast_all) {
        var cast_hits: [4]physics.ShapeCastHit = undefined;
        try testing.expectError(error.InvalidShapeHandle, svc.shapeCastAll(.{
            .shape = .{ .asset = sh },
            .origin = .{ 0, 0, 0 },
            .direction = .{ 0, -1, 0 },
            .max_distance = 10.0,
        }, &cast_hits));
    }
    if (caps.overlap and vtable.overlap_shape != null) {
        var ov_hits: [4]physics.OverlapHit = undefined;
        try testing.expectError(error.InvalidShapeHandle, svc.overlapShape(.{
            .shape = .{ .asset = sh },
            .position = .{ 0, 0, 0 },
        }, &ov_hits));
    }
    if (caps.intersects) {
        try testing.expectError(error.InvalidShapeHandle, svc.intersects(.{ .asset = sh }, .{}, .{}));
    }
}

/// Validates `applyForceAtPoint` consistency across multiple simulation substeps.
pub fn testPointForceSubstepConsistency(
    allocator: std.mem.Allocator,
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    const caps = vtable.capabilities(ctx);
    if (!caps.point_forces or vtable.get_velocity == null) return;

    const dt: f32 = 1.0 / 60.0;
    const force = [3]f32{ 12.0, 0.0, 0.0 };
    const point = [3]f32{ 0.0, 0.5, 0.0 };

    // Single-substep baseline.
    var vx_single: f32 = 0.0;
    {
        var svc = physics.PhysicsService.initWithConfig(allocator, .{
            .simulation_substeps = 1,
            .gravity = .{ 0, 0, 0 },
        });
        defer svc.deinit();
        try svc.registerBackend(9102, vtable, ctx);
        defer svc.unregisterBackend(9102) catch {};

        const bh = try svc.createBody(.{
            .entity = makeEntity(9601),
            .pose = .{ .pos = .{ 0, 0, 0 } },
            .body = .{ .body_type = .dynamic, .linear_damping = 0.0, .angular_damping = 0.0 },
            .initial_collider = .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } },
        });
        defer svc.destroyBodyHandle(bh) catch {};

        try svc.applyForceAtPointHandle(bh, force, point);
        try svc.step(dt);
        const vel = (try svc.getVelocityHandle(bh)) orelse return error.TestUnexpectedResult;
        vx_single = vel.linear[0];
        try testing.expect(vx_single > 0.0);
    }

    // Multi-substep run must produce consistent total impulse and clear queued forces after step.
    {
        var svc = physics.PhysicsService.initWithConfig(allocator, .{
            .simulation_substeps = 4,
            .gravity = .{ 0, 0, 0 },
        });
        defer svc.deinit();
        try svc.registerBackend(9103, vtable, ctx);
        defer svc.unregisterBackend(9103) catch {};

        const bh = try svc.createBody(.{
            .entity = makeEntity(9602),
            .pose = .{ .pos = .{ 0, 0, 0 } },
            .body = .{ .body_type = .dynamic, .linear_damping = 0.0, .angular_damping = 0.0 },
            .initial_collider = .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } },
        });
        defer svc.destroyBodyHandle(bh) catch {};

        try svc.applyForceAtPointHandle(bh, force, point);
        try svc.step(dt);
        const vel1 = (try svc.getVelocityHandle(bh)) orelse return error.TestUnexpectedResult;
        try testing.expectApproxEqAbs(vx_single, vel1.linear[0], 0.02);

        // Second step without new force must not accelerate further.
        try svc.step(dt);
        const vel2 = (try svc.getVelocityHandle(bh)) orelse return error.TestUnexpectedResult;
        try testing.expect(vel2.linear[0] <= vel1.linear[0] + 1e-4);
    }
}

/// Validates `registerExtension` owner enforcement, version matching, and backend-detach cleanup.
pub fn testExtensionOwnershipAndVersioning(
    allocator: std.mem.Allocator,
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    const DummyExt = struct {
        value: u32 = 123,
        deinit_called: *bool,

        fn onDeinit(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.deinit_called.* = true;
        }
    };

    var deinit_called = false;
    var ext = DummyExt{ .deinit_called = &deinit_called };

    var svc = physics.PhysicsService.init(allocator);
    defer svc.deinit();

    // Registering without an active backend owner must fail.
    try testing.expectError(
        error.InvalidBackendOwner,
        svc.registerExtension(9104, "conformance.ext", 1, &ext, @sizeOf(DummyExt), DummyExt.onDeinit),
    );

    try svc.registerBackend(9104, vtable, ctx);
    errdefer svc.unregisterBackend(9104) catch {};

    // Mismatched owner must be rejected.
    try testing.expectError(
        error.InvalidBackendOwner,
        svc.registerExtension(9999, "conformance.ext", 1, &ext, @sizeOf(DummyExt), DummyExt.onDeinit),
    );

    try svc.registerExtension(9104, "conformance.ext", 2, &ext, @sizeOf(DummyExt), DummyExt.onDeinit);
    try testing.expectError(
        error.ExtensionAlreadyRegistered,
        svc.registerExtension(9104, "conformance.ext", 2, &ext, @sizeOf(DummyExt), DummyExt.onDeinit),
    );

    // Version mismatch returns null; matching version returns typed pointer.
    try testing.expect(svc.getExtension(DummyExt, "conformance.ext", 1) == null);
    const resolved = svc.getExtension(DummyExt, "conformance.ext", 2) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 123), resolved.value);

    // Detaching backend must invoke extension deinit and remove it.
    try svc.unregisterBackend(9104);
    try testing.expect(deinit_called);
    try testing.expect(svc.getExtension(DummyExt, "conformance.ext", 2) == null);
}
