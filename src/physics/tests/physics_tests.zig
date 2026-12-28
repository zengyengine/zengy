const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const physics = @import("physics");
const mock_backend = @import("mock_backend.zig");

const MockBackend = mock_backend.MockBackend;

fn validCabiBackend() physics.cabi.Backend {
    const Dummy = struct {
        fn caps(_: *anyopaque) callconv(.c) u64 {
            return @bitCast(physics.BackendCapabilities{ .rigid_bodies = true });
        }
        fn createBody(_: *anyopaque, _: *const physics.cabi.BodyDesc, out_id: *u64) callconv(.c) i32 {
            out_id.* = 1;
            return physics.cabi.OK;
        }
        fn destroyBody(_: *anyopaque, _: u64) callconv(.c) void {}
        fn setPose(_: *anyopaque, _: u64, _: *const physics.cabi.Transform) callconv(.c) void {}
        fn getPose(_: *anyopaque, _: u64, out: *physics.cabi.Transform) callconv(.c) bool {
            out.* = .{ .pos = .{ 0, 0, 0 }, .rot = .{ 0, 0, 0, 1 } };
            return true;
        }
        fn step(_: *anyopaque, _: f32, _: *const [3]f32) callconv(.c) i32 {
            return physics.cabi.OK;
        }
    };
    return .{
        .get_capabilities = Dummy.caps,
        .create_body = Dummy.createBody,
        .destroy_body = Dummy.destroyBody,
        .set_pose = Dummy.setPose,
        .get_pose = Dummy.getPose,
        .step = Dummy.step,
    };
}

test "PhysicsService works in headless no-op mode and returns MissingPhysicsBackend for queries" {
    var svc = physics.PhysicsService.init(std.testing.allocator);
    defer svc.deinit();

    try std.testing.expect(!svc.hasBackend());
    try svc.step(1.0 / 60.0);
    try std.testing.expectEqual(@as(u64, 1), svc.step_count);
    try std.testing.expectEqual(@as(u64, 0), svc.active_step_count);

    try std.testing.expectError(
        error.MissingPhysicsBackend,
        svc.raycast(.{
            .origin = .{ 0, 0, 0 },
            .direction = .{ 0, -1, 0 },
            .max_distance = 10.0,
        }),
    );

    var overlap_buf: [8]physics.OverlapHit = undefined;
    try std.testing.expectError(
        error.MissingPhysicsBackend,
        svc.overlapSphere(.{ 0, 0, 0 }, 5.0, .{}, &overlap_buf),
    );
}

test "P0-01/P0-02/P0-04: Exclusive ownership, C-ABI vtable validation, and dynamic unload invalidation" {
    var m1 = MockBackend.init(std.testing.allocator);
    defer m1.deinit();
    var m2 = MockBackend.init(std.testing.allocator);
    defer m2.deinit();

    var svc = physics.PhysicsService.init(std.testing.allocator);
    defer svc.deinit();
    svc.bindSlot();

    try svc.registerBackend(100, MockBackend.vtable(), &m1);
    try std.testing.expectEqual(@as(u64, 100), svc.activeOwnerId());

    // Second backend rejected.
    try std.testing.expectError(
        error.BackendAlreadyRegistered,
        svc.registerBackend(200, MockBackend.vtable(), &m2),
    );

    // Owner-validated replaceBackend rejects wrong expected owner, succeeds for right owner.
    try std.testing.expectError(
        error.InvalidBackendOwner,
        svc.replaceBackend(999, 200, MockBackend.vtable(), &m2),
    );
    try svc.replaceBackend(100, 200, MockBackend.vtable(), &m2);
    try std.testing.expectEqual(@as(u64, 200), svc.activeOwnerId());
    try svc.unregisterBackend(200);

    // P0-04: Incomplete C-ABI vtable is rejected before attachment.
    const incomplete_c = physics.cabi.Backend{};
    try std.testing.expectError(
        error.IncompleteBackendVTable,
        physics.cabi.attachPlugin(&svc.slot, 300, &incomplete_c, &m2),
    );

    // P0-01: Dynamic attach + body creation + detachPlugin notifies host, destroys bodies, and bumps epoch.
    m2.caps.contact_hooks = false;
    const c_vt = physics.cabi.vtableFor(MockBackend);
    try physics.cabi.attachPlugin(&svc.slot, 300, c_vt, &m2);
    try std.testing.expect(svc.hasPluginBackend());

    const e = engine.EntityHandle{ .index = 1, .generation = 1 };
    const bh = try svc.createBody(.{ .entity = e });
    const old_handle = svc.bodyHandleFor(e).?;
    try std.testing.expectEqual(bh.id, old_handle.id);
    try std.testing.expectEqual(@as(usize, 1), m2.liveBodyCount());

    const prev_epoch = svc.backend_epoch;
    try std.testing.expect(!physics.cabi.detachPlugin(&svc.slot, 400));
    try std.testing.expect(physics.cabi.detachPlugin(&svc.slot, 300));
    try std.testing.expect(!svc.hasPluginBackend());
    try std.testing.expectEqual(@as(usize, 0), m2.liveBodyCount());
    try std.testing.expectEqual(@as(usize, 0), svc.entity_to_body.count());
    try std.testing.expectEqual(prev_epoch +% 1, svc.backend_epoch);

    // P1-11: Old generational handle is rejected after backend change/detach.
    const valid_c = validCabiBackend();
    try physics.cabi.attachPlugin(&svc.slot, 301, &valid_c, &m2);
    try std.testing.expectError(error.InvalidBodyHandle, svc.setPoseHandle(old_handle, .{}));
    try std.testing.expect(physics.cabi.detachPlugin(&svc.slot, 301));
}

test "P0-03: Quaternion <-> Euler round-trip preserves X, Y, Z, combined rotations, and 90 deg pitch" {
    const cases = [_][3]f32{
        .{ 0.6, 0.0, 0.0 }, // pure X
        .{ 0.0, 0.7, 0.0 }, // pure Y (previously swapped with Z!)
        .{ 0.0, 0.0, 0.8 }, // pure Z
        .{ 0.35, -0.55, 0.25 }, // combined
        .{ 0.0, std.math.pi * 0.49, 0.0 }, // near 90 deg Y
    };
    for (cases) |euler| {
        const q = physics.eulerToQuat(euler);
        const back = physics.quatToEuler(q);
        const q_back = physics.eulerToQuat(back);
        // Quaternions q and -q represent the same 3D orientation.
        const dot = @abs(q[0] * q_back[0] + q[1] * q_back[1] + q[2] * q_back[2] + q[3] * q_back[3]);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), dot, 0.001);
        if (@abs(euler[1]) < 1.4) {
            try std.testing.expectApproxEqAbs(euler[0], back[0], 0.001);
            try std.testing.expectApproxEqAbs(euler[1], back[1], 0.001);
            try std.testing.expectApproxEqAbs(euler[2], back[2], 0.001);
        }
    }
}

test "P1-10/P1-12/P1-13: Descriptor validation, duplicate body rejection, and explicit UnsupportedPhysicsCapability" {
    const MinimalBackend = struct {
        fn caps(_: *anyopaque) physics.BackendCapabilities {
            return .{ .rigid_bodies = true };
        }
        fn createBody(_: *anyopaque, _: physics.BodyDesc) anyerror!u64 {
            return 1;
        }
        fn destroyBody(_: *anyopaque, _: u64) void {}
        fn setPose(_: *anyopaque, _: u64, _: physics.BodyPose) void {}
        fn getPose(_: *anyopaque, _: u64) ?physics.BodyPose {
            return .{};
        }
        fn step(_: *anyopaque, _: f32, _: [3]f32) anyerror!void {}
        const vt = physics.PhysicsBackendVTable{
            .capabilities = caps,
            .create_body = createBody,
            .destroy_body = destroyBody,
            .set_pose = setPose,
            .get_pose = getPose,
            .step = step,
        };
    };

    var dummy: u8 = 0;
    var svc = physics.PhysicsService.init(std.testing.allocator);
    defer svc.deinit();
    try svc.registerBackend(10, &MinimalBackend.vt, &dummy);

    const e = engine.EntityHandle{ .index = 5, .generation = 1 };

    // P1-13: Invalid descriptors rejected centrally.
    try std.testing.expectError(
        error.InvalidDescriptor,
        svc.createBody(.{ .entity = e, .mass_properties = .{ .mass = -1.0 } }),
    );
    try std.testing.expectError(
        error.InvalidDescriptor,
        svc.createBody(.{ .entity = e, .pose = .{ .pos = .{ std.math.nan(f32), 0, 0 } } }),
    );
    try std.testing.expectError(
        error.InvalidDescriptor,
        svc.createBody(.{
            .entity = e,
            .initial_collider = .{ .shape = .{ .sphere = .{ .radius = 0.0 } } },
        }),
    );
    try std.testing.expectError(
        error.InvalidDescriptor,
        svc.raycast(.{ .origin = .{ 0, 0, 0 }, .direction = .{ 0, 0, 0 }, .max_distance = 10.0 }),
    );

    // P1-12: Duplicate body creation rejected.
    const bh = try svc.createBody(.{ .entity = e });
    try std.testing.expectError(error.BodyAlreadyExists, svc.createBody(.{ .entity = e }));

    // P1-10: Missing optional callbacks return UnsupportedPhysicsCapability instead of silent success.
    try std.testing.expectError(error.UnsupportedPhysicsCapability, svc.applyEntityForce(e, .{ 1, 0, 0 }));
    try std.testing.expectError(error.UnsupportedPhysicsCapability, svc.applyEntityImpulse(e, .{ 1, 0, 0 }));
    try std.testing.expectError(error.UnsupportedPhysicsCapability, svc.setVelocityHandle(bh, .{ .linear = .{ 1, 0, 0 } }));
}

test "P1-01/P1-02/P1-03: Runtime Velocity edits, static body moves, type transitions, and collider updates" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(42, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(42) catch {};

    // Static wall that moves and later transitions to dynamic.
    const wall = try app.world.spawn();
    try app.world.set(wall, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(wall, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(wall, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 1, .half_y = 1, .half_z = 1 } } });
    try app.world.set(wall, physics.PhysicsMaterial, .{ .friction = 0.5 });

    // Dynamic crate whose Velocity is edited at runtime.
    const crate = try app.world.spawn();
    try app.world.set(crate, LocalTransform3D, .{ .translation = .{ 0, 10, 0 } });
    try app.world.set(crate, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(crate, physics.GravityScale, .{ .scale = 0.0 });
    try app.world.set(crate, physics.Velocity, .{});

    try app.tickFixed();

    // P1-02: Move static body -> backend pose updates.
    try app.world.set(wall, LocalTransform3D, .{ .translation = .{ 5, 0, 0 } });
    try app.tickFixed();
    const wall_bh = svc.bodyHandleFor(wall).?;
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), (try svc.getPoseHandle(wall_bh)).?.pos[0], 0.001);

    // P1-03: Update collider material/shape at runtime -> reflected in backend.
    try app.world.set(wall, physics.PhysicsMaterial, .{ .friction = 0.9, .restitution = 0.8 });
    try app.world.set(wall, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = 2.0 } } });
    try app.tickFixed();
    const wall_cid = svc.colliderIdFor(wall).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), mock.colliders.get(wall_cid).?.desc.material.restitution, 0.001);
    try std.testing.expect(mock.colliders.get(wall_cid).?.desc.shape == .sphere);

    // P1-02: Transition static -> dynamic -> wall now falls under gravity!
    try app.world.set(wall, physics.RigidBody, .{ .body_type = .dynamic });
    try app.tickFixed();
    try std.testing.expect(app.world.getConst(wall, LocalTransform3D).?.translation[1] < 0.0);

    // P1-01: Runtime Velocity edit on existing dynamic body takes effect!
    try app.world.set(crate, physics.Velocity, .{ .linear = .{ 12.0, 0.0, 0.0 } });
    try app.tickFixed();
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), app.world.getConst(crate, physics.Velocity).?.linear[0], 0.01);
    try std.testing.expect(app.world.getConst(crate, LocalTransform3D).?.translation[0] > 0.15);
}

test "P1-04/P1-05: Multi-collider ColliderOf lifecycle and Parent/scale rejection" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(42, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(42) catch {};

    const player = try app.world.spawn();
    try app.world.set(player, LocalTransform3D, .{ .translation = .{ 0, 2, 0 } });
    try app.world.set(player, physics.RigidBody, .{ .body_type = .kinematic });
    try app.world.set(player, physics.Collider, .{ .shape = .{ .capsule = .{ .radius = 0.4, .half_height = 0.8 } } });

    const head_hitbox = try app.world.spawn();
    try app.world.set(head_hitbox, physics.ColliderOf, .{ .body_entity = player });
    try app.world.set(head_hitbox, physics.Collider, .{
        .shape = .{ .sphere = .{ .radius = 0.3 } },
        .local_translation = .{ 0, 1.1, 0 },
    });

    // P1-05: Non-unit scale entity is rejected instead of misaligned.
    const scaled = try app.world.spawn();
    try app.world.set(scaled, LocalTransform3D, .{ .scale = .{ 2, 2, 2 } });
    try app.world.set(scaled, physics.RigidBody, .{});

    try app.tickFixed();
    try std.testing.expectEqual(@as(usize, 1), mock.liveBodyCount());
    try std.testing.expectEqual(@as(usize, 2), mock.liveColliderCount());
    try std.testing.expect(svc.bodyIdFor(scaled) == null);

    // Despawn player -> reaps body AND both primary + ColliderOf colliders.
    _ = try app.world.despawn(player);
    try app.tickFixed();
    try std.testing.expectEqual(@as(usize, 0), mock.liveBodyCount());
    try std.testing.expectEqual(@as(usize, 0), mock.liveColliderCount());
}

test "P1-06/P1-07: Interpolation uses accumulator fixed_alpha and preserves authoritative LocalTransform3D" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(42, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(42) catch {};

    const e = try app.world.spawn();
    try app.world.set(e, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(e, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(e, physics.GravityScale, .{ .scale = 0.0 });
    try app.world.set(e, physics.Velocity, .{ .linear = .{ 60.0, 0.0, 0.0 } });
    try app.world.set(e, physics.PhysicsInterpolation, .{});

    // Step 1: 1 full tick -> x = 1.0
    try app.tick(1.0 / 60.0);
    // Step 2: 1.5 * fixed_dt -> 1 fixed step (x goes from 1.0 to 2.0) and remainder 0.5 -> fixed_alpha = 0.5!
    try app.tick(1.5 / 60.0);

    const auth_x = app.world.getConst(e, LocalTransform3D).?.translation[0];
    const interp = app.world.getConst(e, physics.PhysicsInterpolation).?;
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), auth_x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), interp.interpolated_pos[0], 0.05);
}

test "P1-08: Continuous ExternalForce yields identical velocity across 1 vs 4 substeps" {
    var mock1 = MockBackend.init(std.testing.allocator);
    defer mock1.deinit();
    var mock4 = MockBackend.init(std.testing.allocator);
    defer mock4.deinit();

    var app1 = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app1.deinit();
    try app1.resources.insert(physics.PhysicsConfig, .{ .gravity = .{ 0, 0, 0 }, .simulation_substeps = 1 });
    try app1.registerModule(physics.module());
    try app1.initialize();
    try app1.resources.get(physics.PhysicsService).?.registerBackend(1, MockBackend.vtable(), &mock1);
    defer app1.resources.get(physics.PhysicsService).?.unregisterBackend(1) catch {};

    var app4 = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app4.deinit();
    try app4.resources.insert(physics.PhysicsConfig, .{ .gravity = .{ 0, 0, 0 }, .simulation_substeps = 4 });
    try app4.registerModule(physics.module());
    try app4.initialize();
    try app4.resources.get(physics.PhysicsService).?.registerBackend(2, MockBackend.vtable(), &mock4);
    defer app4.resources.get(physics.PhysicsService).?.unregisterBackend(2) catch {};

    const e1 = try app1.world.spawn();
    try app1.world.set(e1, LocalTransform3D, .{});
    try app1.world.set(e1, physics.RigidBody, .{});
    try app1.world.set(e1, physics.Velocity, .{});
    try app1.world.set(e1, physics.ExternalForce, .{ .force = .{ 60, 0, 0 } });

    const e4 = try app4.world.spawn();
    try app4.world.set(e4, LocalTransform3D, .{});
    try app4.world.set(e4, physics.RigidBody, .{});
    try app4.world.set(e4, physics.Velocity, .{});
    try app4.world.set(e4, physics.ExternalForce, .{ .force = .{ 60, 0, 0 } });

    try app1.tickFixed();
    try app4.tickFixed();

    const v1 = app1.world.getConst(e1, physics.Velocity).?.linear[0];
    const v4 = app4.world.getConst(e4, physics.Velocity).?.linear[0];
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), v1, 0.001);
    try std.testing.expectApproxEqAbs(v1, v4, 0.001);
}

test "P1-14/P1-18/P1-19/P1-20/P1-21: Contact hooks ownership, CollisionEventsEnabled, sensor exit identity, and tickEvents in after_step" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();

    const Shared = struct {
        after_step_events: usize = 0,
        block_all: bool = true,
        fn filterContact(ctx: *anyopaque, _: engine.EntityHandle, _: engine.EntityHandle) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return !self.block_all;
        }
        fn afterStep(ctx: *engine.SystemContext) !void {
            const svc = ctx.resources.get(physics.PhysicsService) orelse return;
            const shared = ctx.resources.get(@This()) orelse return;
            shared.after_step_events += svc.tickEvents().len;
        }
    };

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.resources.insert(Shared, .{});
    try app.registerModule(physics.module());
    try app.addSystem(.{
        .name = "test.after_step_events",
        .stage = .fixed_update,
        .after_sets = &.{physics.SetEvents.name},
        .before_sets = &.{physics.SetAfterStep.name},
        .run = Shared.afterStep,
    });
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    const shared = app.resources.get(Shared).?;
    try svc.registerBackend(42, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(42) catch {};

    const hook = try svc.registerContactHook(777, .{
        .filter_contact = Shared.filterContact,
        .context = shared,
    });

    // Spawn box FIRST (lower id), sensor SECOND (higher id) to test P1-19 pair ordering on SensorExited!
    const mover = try app.world.spawn();
    try app.world.set(mover, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(mover, physics.RigidBody, .{ .body_type = .kinematic });
    try app.world.set(mover, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });

    const sensor_ent = try app.world.spawn();
    try app.world.set(sensor_ent, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(sensor_ent, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(sensor_ent, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 1, .half_y = 1, .half_z = 1 } } });
    try app.world.set(sensor_ent, physics.Sensor, .{});

    // Hook blocks contact -> 0 events.
    try app.tickFixed();
    try std.testing.expectEqual(@as(usize, 0), shared.after_step_events);

    // Wrong owner cannot remove hook; right owner removes it -> SensorStarted fires and is visible in after_step!
    try std.testing.expectError(error.InvalidBackendOwner, svc.unregisterContactHook(.{ .id = hook.id, .owner_id = 888 }));
    try svc.unregisterContactHook(hook);

    try app.tickFixed();
    try std.testing.expectEqual(@as(usize, 1), shared.after_step_events);
    try std.testing.expectEqual(sensor_ent, svc.tickEvents()[0].entity_a);

    // Move out -> SensorExited fires with entity_a == sensor_ent (P1-19).
    try app.world.set(mover, LocalTransform3D, .{ .translation = .{ 10, 0, 0 } });
    try app.tickFixed();
    try std.testing.expectEqual(@as(usize, 1), svc.tickEvents().len);
    try std.testing.expectEqual(physics.CollisionPhase.ended, svc.tickEvents()[0].phase);
    try std.testing.expectEqual(sensor_ent, svc.tickEvents()[0].entity_a);

    // P1-20: CollisionEventsEnabled{ .enabled = false } suppresses event emission.
    try app.world.set(mover, physics.CollisionEventsEnabled, .{ .enabled = false });
    try app.world.set(mover, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.tickFixed();
    try std.testing.expectEqual(@as(usize, 0), svc.tickEvents().len);
}

test "PhysicsService rejects stale generational handles on ID reuse and duplicate backend IDs" {
    const ReusingBackend = struct {
        next_id: u64 = 1,
        reuse_id: ?u64 = null,
        dup_mode: bool = false,

        fn caps(_: *anyopaque) physics.BackendCapabilities {
            return .{ .rigid_bodies = true };
        }
        fn createBody(ctx: *anyopaque, _: physics.BodyDesc) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.dup_mode) return 1;
            if (self.reuse_id) |rid| {
                self.reuse_id = null;
                return rid;
            }
            const id = self.next_id;
            self.next_id += 1;
            return id;
        }
        fn destroyBody(ctx: *anyopaque, id: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.reuse_id = id;
        }
        fn setPose(_: *anyopaque, _: u64, _: physics.BodyPose) void {}
        fn getPose(_: *anyopaque, _: u64) ?physics.BodyPose {
            return .{};
        }
        fn step(_: *anyopaque, _: f32, _: [3]f32) anyerror!void {}

        const vt = physics.PhysicsBackendVTable{
            .capabilities = caps,
            .create_body = createBody,
            .destroy_body = destroyBody,
            .set_pose = setPose,
            .get_pose = getPose,
            .step = step,
        };
    };

    var rb = ReusingBackend{};
    var svc = physics.PhysicsService.init(std.testing.allocator);
    defer svc.deinit();
    try svc.registerBackend(901, &ReusingBackend.vt, &rb);

    const e1 = engine.EntityHandle{ .index = 1, .generation = 1 };
    const h1 = try svc.createBody(.{ .entity = e1 });
    try svc.destroyBodyHandle(h1);
    try std.testing.expectError(error.InvalidBodyHandle, svc.destroyBodyHandle(h1));

    const e2 = engine.EntityHandle{ .index = 2, .generation = 1 };
    const h2 = try svc.createBody(.{ .entity = e2 });
    try std.testing.expectEqual(h1.id, h2.id);
    try std.testing.expect(h1.generation != h2.generation);
    try std.testing.expectError(error.InvalidBodyHandle, svc.setPoseHandle(h1, .{}));

    rb.dup_mode = true;
    const e3 = engine.EntityHandle{ .index = 3, .generation = 1 };
    try std.testing.expectError(error.BackendFailed, svc.createBody(.{ .entity = e3 }));
}

test "Physics optional component removal, ColliderOf reassignment, multi-collider, teleport, and runtime hierarchy check" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());

    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();

    try app.initialize();
    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(902, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(902) catch {};

    // Dynamic body with GravityScale = 0 -> removing GravityScale restores default 1.0!
    const e = try app.world.spawn();
    try app.world.set(e, LocalTransform3D, .{ .translation = .{ 0, 10, 0 } });
    try app.world.set(e, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(e, physics.GravityScale, .{ .scale = 0.0 });
    try app.world.set(e, physics.Velocity, .{});
    try app.world.set(e, physics.PhysicsInterpolation, .{});
    try app.tickFixed();
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), app.world.getConst(e, LocalTransform3D).?.translation[1], 0.001);

    _ = try app.world.remove(e, physics.GravityScale);
    try app.tickFixed();
    try std.testing.expect(app.world.getConst(e, LocalTransform3D).?.translation[1] < 10.0);

    // Atomic teleport + setEntityVelocity.
    try svc.teleport(&app.world, e, .{ .pos = .{ 3, 20, 0 }, .rot = .{ 0, 0, 0, 1 } });
    try svc.setEntityVelocity(&app.world, e, .{ .linear = .{ 0, 0, 0 }, .angular = .{ 0, 0, 0 } });
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), app.world.getConst(e, LocalTransform3D).?.translation[1], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), (try svc.getPoseHandle(svc.bodyHandleFor(e).?)).?.pos[1], 0.001);

    // Multi-collider + ColliderOf reassignment.
    const b1 = try app.world.spawn();
    try app.world.set(b1, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(b1, physics.RigidBody, .{ .body_type = .static });

    const b2 = try app.world.spawn();
    try app.world.set(b2, LocalTransform3D, .{ .translation = .{ 20, 0, 0 } });
    try app.world.set(b2, physics.RigidBody, .{ .body_type = .static });

    const child_col = try app.world.spawn();
    try app.world.set(child_col, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 1, .half_y = 1, .half_z = 1 } } });
    try app.world.set(child_col, physics.ColliderOf, .{ .body_entity = b1 });
    try app.tickFixed();

    // Raycast at b1 hits b1 via child_col!
    const hit1 = try svc.raycast(.{ .origin = .{ 0, 5, 0 }, .direction = .{ 0, -1, 0 }, .max_distance = 10.0 });
    try std.testing.expect(hit1 != null);
    try std.testing.expectEqual(b1, hit1.?.entity);

    // Reassign child_col to b2 -> raycast at b1 misses, raycast at b2 hits b2!
    try app.world.set(child_col, physics.ColliderOf, .{ .body_entity = b2 });
    try app.tickFixed();
    const miss1 = try svc.raycast(.{ .origin = .{ 0, 5, 0 }, .direction = .{ 0, -1, 0 }, .max_distance = 10.0 });
    try std.testing.expect(miss1 == null);
    const hit2 = try svc.raycast(.{ .origin = .{ 20, 5, 0 }, .direction = .{ 0, -1, 0 }, .max_distance = 10.0 });
    try std.testing.expect(hit2 != null);
    try std.testing.expectEqual(b2, hit2.?.entity);

    // Runtime Parent addition destroys backend body and marks failed_entities.
    try scene.graph.reparent(&app.world, e, b1, .{});
    try app.tickFixed();
    try std.testing.expect(svc.bodyHandleFor(e) == null);
    try std.testing.expect(svc.failed_entities.contains(e));
}

test "C ABI capability consistency, >256 query hits, and contact hook plugin cleanup" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();
    const svc = app.resources.get(physics.PhysicsService).?;

    // Reject C ABI backend advertising contact_hooks = true when set_hooks is null.
    var bad_mock = MockBackend.init(std.testing.allocator);
    defer bad_mock.deinit();
    const c_vt = physics.cabi.vtableFor(MockBackend);
    var missing_hooks_vt = c_vt.*;
    missing_hooks_vt.set_hooks = null;
    try std.testing.expectError(
        error.IncompleteBackendVTable,
        physics.cabi.attachPlugin(&svc.slot, 910, &missing_hooks_vt, &bad_mock),
    );

    // Attach valid C ABI backend with contact_hooks + set_hooks, test >256 hits in overlapSphere/raycastAll.
    try physics.cabi.attachPlugin(&svc.slot, 910, c_vt, &bad_mock);
    defer _ = physics.cabi.detachPlugin(&svc.slot, 910);

    var idx: u32 = 1;
    while (idx <= 270) : (idx += 1) {
        _ = try svc.createBody(.{
            .entity = .{ .index = idx, .generation = 1 },
            .pose = .{ .pos = .{ 0, 0, 0 } },
            .body = .{ .body_type = .static },
            .initial_collider = .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } },
        });
    }

    var hits_buf: [270]physics.OverlapHit = undefined;
    const ores = try svc.overlapSphere(.{ 0, 0, 0 }, 5.0, .{}, &hits_buf);
    try std.testing.expectEqual(@as(usize, 270), ores.count);
    try std.testing.expect(!ores.truncated);

    // Switch to native Zig MockBackend with contact_hooks = true and test registerContactHookForApp inside a real plugin.
    _ = physics.cabi.detachPlugin(&svc.slot, 910);

    var app2 = engine.App.init(std.testing.allocator, .{});
    defer app2.deinit();
    try app2.registerModule(physics.module());

    const HookPlugin = struct {
        pub const id = "test.contact_hook_plugin";

        var mock_inst: MockBackend = undefined;
        var dummy_ctx: u8 = 0;

        pub fn build(a: *engine.App) !void {
            const s = a.resources.get(physics.PhysicsService).?;
            mock_inst = MockBackend.init(a.allocator);
            try s.registerBackend(912, MockBackend.vtable(), &mock_inst);
            _ = try s.registerContactHookForApp(a, .{
                .context = &dummy_ctx,
                .filter_contact = struct {
                    fn f(_: *anyopaque, _: engine.EntityHandle, _: engine.EntityHandle) bool {
                        return true;
                    }
                }.f,
            });
        }
        pub fn stop(a: *engine.App) void {
            if (a.resources.get(physics.PhysicsService)) |s| {
                s.unregisterBackend(912) catch {};
            }
            mock_inst.deinit();
        }
    };

    try app2.addPlugin(HookPlugin);
    try app2.initialize();
    const svc2 = app2.resources.get(physics.PhysicsService).?;
    try std.testing.expectEqual(@as(usize, 1), svc2.contact_hooks.items.len);
    try std.testing.expectEqual(@as(usize, 1), app2.plugin_cleanups.items.len);
    app2.shutdown();
    try std.testing.expectEqual(@as(usize, 0), app2.plugin_cleanups.items.len);
}

test "Third audit regressions: bounded events, inseparable caps, replaceBackend, raycast >128 & norm, child event, PresentationTransform3D" {
    // 1. P1-07 & P1-09: Inseparable collider/velocity groups rejected and replaceBackend preserves old backend on failure.
    const IncompleteColBackend = struct {
        fn caps(_: *anyopaque) physics.BackendCapabilities {
            return .{ .rigid_bodies = true };
        }
        fn createBody(_: *anyopaque, _: physics.BodyDesc) anyerror!u64 {
            return 1;
        }
        fn destroyBody(_: *anyopaque, _: u64) void {}
        fn setPose(_: *anyopaque, _: u64, _: physics.BodyPose) void {}
        fn getPose(_: *anyopaque, _: u64) ?physics.BodyPose {
            return .{};
        }
        fn step(_: *anyopaque, _: f32, _: [3]f32) anyerror!void {}
        fn createCol(_: *anyopaque, _: u64, _: physics.ColliderDesc) anyerror!u64 {
            return 1;
        }

        const vt_no_destroy_col = physics.PhysicsBackendVTable{
            .capabilities = caps,
            .create_body = createBody,
            .destroy_body = destroyBody,
            .create_collider = createCol,
            .set_pose = setPose,
            .get_pose = getPose,
            .step = step,
        };
    };

    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    var dummy: u8 = 0;

    var svc = physics.PhysicsService.init(std.testing.allocator);
    defer svc.deinit();
    try std.testing.expectError(
        error.IncompleteBackendVTable,
        svc.registerBackend(100, &IncompleteColBackend.vt_no_destroy_col, &dummy),
    );

    try svc.registerBackend(100, MockBackend.vtable(), &mock);
    _ = try svc.createBody(.{ .entity = .{ .index = 1, .generation = 1 } });
    try std.testing.expectError(
        error.IncompleteBackendVTable,
        svc.replaceBackend(100, 101, &IncompleteColBackend.vt_no_destroy_col, &dummy),
    );
    // Original backend and its body were preserved!
    try std.testing.expectEqual(@as(u64, 100), svc.activeOwnerId());
    try std.testing.expectEqual(@as(usize, 1), mock.liveBodyCount());

    // P2-03: step(-1) clears pending_forces even when validation fails.
    try svc.applyEntityForce(.{ .index = 1, .generation = 1 }, .{ 10, 0, 0 });
    try std.testing.expectEqual(@as(usize, 1), svc.pending_forces.count());
    try std.testing.expectError(error.InvalidDescriptor, svc.step(-1.0));
    try std.testing.expectEqual(@as(usize, 0), svc.pending_forces.count());

    // 2. P1-11 & P1-12: Closest-hit raycast with >128 hits + non-normalized direction.
    var i: u32 = 2;
    while (i <= 145) : (i += 1) {
        _ = try svc.createBody(.{
            .entity = .{ .index = i, .generation = 1 },
            .pose = .{ .pos = .{ 0, 0, -@as(f32, @floatFromInt(i)) * 2.0 } },
            .body = .{ .body_type = .static },
            .initial_collider = .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } },
        });
    }
    // Spawn closest hit LAST at z = -1.5!
    const closest_ent = engine.EntityHandle{ .index = 999, .generation = 1 };
    _ = try svc.createBody(.{
        .entity = closest_ent,
        .pose = .{ .pos = .{ 0, 0, -1.5 } },
        .body = .{ .body_type = .static },
        .initial_collider = .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } },
    });
    const rhit = (try svc.raycast(.{
        .origin = .{ 0, 0, 0 },
        .direction = .{ 0, 0, -5.0 },
        .max_distance = 500.0,
    })).?;
    try std.testing.expectEqual(closest_ent, rhit.entity);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), rhit.distance, 0.01);

    // 3. P0-01: Endless event stream terminates via capped discard without hanging.
    const EndlessEventsBackend = struct {
        fn caps(_: *anyopaque) physics.BackendCapabilities {
            return .{ .rigid_bodies = true, .collision_events = true };
        }
        fn createBody(_: *anyopaque, _: physics.BodyDesc) anyerror!u64 {
            return 1;
        }
        fn destroyBody(_: *anyopaque, _: u64) void {}
        fn setPose(_: *anyopaque, _: u64, _: physics.BodyPose) void {}
        fn getPose(_: *anyopaque, _: u64) ?physics.BodyPose {
            return .{};
        }
        fn step(_: *anyopaque, _: f32, _: [3]f32) anyerror!void {}
        fn drainEvents(_: *anyopaque, out: []physics.CollisionEvent) usize {
            for (out) |*ev| {
                ev.* = .{
                    .entity_a = .{ .index = 1, .generation = 1 },
                    .entity_b = .{ .index = 2, .generation = 1 },
                    .phase = .started,
                };
            }
            return out.len;
        }

        const vt = physics.PhysicsBackendVTable{
            .capabilities = caps,
            .create_body = createBody,
            .destroy_body = destroyBody,
            .set_pose = setPose,
            .get_pose = getPose,
            .step = step,
            .drain_events = drainEvents,
        };
    };

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();
    const app_svc = app.resources.get(physics.PhysicsService).?;
    try app_svc.registerBackend(200, &EndlessEventsBackend.vt, &dummy);
    defer app_svc.unregisterBackend(200) catch {};
    try app.tickFixed();
    try std.testing.expect(app_svc.tick_events_overflowed);
    try std.testing.expect(app_svc.dropped_tick_events > 0);
}

test "Third audit regressions: child collider event identity, Collider recovery, and PresentationTransform3D" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());

    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    try app.initialize();
    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(300, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(300) catch {};

    // P1-10: Child sensor collider identity preserved in CollisionEvent.
    const player = try app.world.spawn();
    try app.world.set(player, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(player, physics.RigidBody, .{ .body_type = .kinematic });
    try app.world.set(player, scene.incremental.PresentationTransform3D, .{});

    const child_sensor = try app.world.spawn();
    try app.world.set(child_sensor, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 1, .half_y = 1, .half_z = 1 } } });
    try app.world.set(child_sensor, physics.ColliderOf, .{ .body_entity = player });
    try app.world.set(child_sensor, physics.Sensor, .{});

    const crate = try app.world.spawn();
    try app.world.set(crate, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(crate, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(crate, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app.world.set(crate, physics.PhysicsInterpolation, .{});
    try app.world.set(crate, scene.incremental.PresentationTransform3D, .{});

    try app.tickFixed();
    try std.testing.expectEqual(@as(usize, 1), svc.tickEvents().len);
    const ev = svc.tickEvents()[0];
    try std.testing.expectEqual(player, ev.entity_a);
    try std.testing.expectEqual(child_sensor, ev.collider_entity_a);
    try std.testing.expectEqual(child_sensor, ev.participantA().collider_entity);

    // P1-13: physics.interpolate updates PresentationTransform3D!
    try app.tick(0.008);
    const pt = app.world.getConst(crate, scene.incremental.PresentationTransform3D).?;
    const interp = app.world.getConst(crate, physics.PhysicsInterpolation).?;
    try std.testing.expectApproxEqAbs(interp.interpolated_pos[1], pt.m[13], 1e-4);

    // P1-01 & P1-02: Single-collider backend (no separate_colliders) preserves body on failed rebuild and recovers after Collider re-add.
    mock.caps.sensors = false;
    var app2 = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app2.deinit();
    try app2.registerModule(physics.module());
    try app2.initialize();
    const svc2 = app2.resources.get(physics.PhysicsService).?;

    const SingleColBackend = struct {
        fail_next: bool = false,
        next_id: u64 = 1,
        fn caps(_: *anyopaque) physics.BackendCapabilities {
            return .{ .rigid_bodies = true };
        }
        fn createBody(ctx: *anyopaque, desc: physics.BodyDesc) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (desc.initial_collider == null) return error.UnsupportedPhysicsCapability;
            if (self.fail_next) {
                self.fail_next = false;
                return error.BackendFailed;
            }
            const id = self.next_id;
            self.next_id += 1;
            return id;
        }
        fn destroyBody(_: *anyopaque, _: u64) void {}
        fn setPose(_: *anyopaque, _: u64, _: physics.BodyPose) void {}
        fn getPose(_: *anyopaque, _: u64) ?physics.BodyPose {
            return .{};
        }
        fn step(_: *anyopaque, _: f32, _: [3]f32) anyerror!void {}
        const vt = physics.PhysicsBackendVTable{
            .capabilities = caps,
            .create_body = createBody,
            .destroy_body = destroyBody,
            .set_pose = setPose,
            .get_pose = getPose,
            .step = step,
        };
    };
    var sb = SingleColBackend{};
    try svc2.registerBackend(301, &SingleColBackend.vt, &sb);
    defer svc2.unregisterBackend(301) catch {};

    const ent = try app2.world.spawn();
    try app2.world.set(ent, LocalTransform3D, .{});
    try app2.world.set(ent, physics.RigidBody, .{ .body_type = .dynamic });
    try app2.world.set(ent, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app2.tickFixed();
    const orig_id = svc2.bodyIdFor(ent).?;

    // Failed rebuild preserves orig_id AND queues retry so next tick succeeds automatically!
    sb.fail_next = true;
    try app2.world.set(ent, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = 1.0 } } });
    try app2.tickFixed();
    try std.testing.expectEqual(orig_id, svc2.bodyIdFor(ent).?);
    try app2.tickFixed();
    try std.testing.expect(svc2.bodyIdFor(ent).? != orig_id);

    // Removing Collider -> waiting_for_collider; re-adding Collider -> recovers automatically!
    _ = try app2.world.remove(ent, physics.Collider);
    try app2.tickFixed();
    try std.testing.expect(svc2.bodyIdFor(ent) == null);
    try app2.world.set(ent, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app2.tickFixed();
    try std.testing.expect(svc2.bodyIdFor(ent) != null);
}

test "Fourth audit regressions: C ABI v4 layout, ColliderDesc round-trip, multi-sensor PairKey, index-0 EntityHandle, velocity_based kinematic, PresentationTransform3D invalidation, initWithBackend" {
    // 1. P0-01: Plugin with older ABI or mismatched struct_size is rejected.
    var svc = physics.PhysicsService.init(std.testing.allocator);
    defer svc.deinit();
    svc.bindSlot();
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    mock.caps.contact_hooks = false;

    var old_vt = physics.cabi.vtableFor(MockBackend).*;
    old_vt.abi_version = 3;
    try std.testing.expectError(error.BackendFailed, physics.cabi.attachPlugin(&svc.slot, 400, &old_vt, &mock));

    var wrong_size_vt = physics.cabi.vtableFor(MockBackend).*;
    wrong_size_vt.struct_size = @sizeOf(physics.cabi.Backend) - 8;
    try std.testing.expectError(error.BackendFailed, physics.cabi.attachPlugin(&svc.slot, 400, &wrong_size_vt, &mock));

    // 2. P1-02 & P1-04: ColliderDesc preserves EntityHandle (even index = 0) across C ABI.
    const zero_idx_ent = engine.EntityHandle{ .index = 0, .generation = 1 };
    const c_col = physics.cabi.colliderDescToC(.{
        .entity = zero_idx_ent,
        .shape = .{ .sphere = .{ .radius = 0.75 } },
    });
    const rt_col = physics.cabi.colliderDescFromC(c_col);
    try std.testing.expectEqual(zero_idx_ent, rt_col.entity);

    const zero_ev = physics.CollisionEvent{
        .entity_a = .{ .index = 5, .generation = 1 },
        .entity_b = .{ .index = 6, .generation = 1 },
        .collider_entity_a = zero_idx_ent,
        .phase = .started,
    };
    try std.testing.expectEqual(zero_idx_ent, zero_ev.participantA().collider_entity);

    // 3. P1-08: initWithBackend rejects inconsistent vtables.
    const BadInitBackend = struct {
        fn caps(_: *anyopaque) physics.BackendCapabilities {
            return .{ .rigid_bodies = true, .sensors = true };
        }
        fn createBody(_: *anyopaque, _: physics.BodyDesc) anyerror!u64 {
            return 1;
        }
        fn destroyBody(_: *anyopaque, _: u64) void {}
        fn setPose(_: *anyopaque, _: u64, _: physics.BodyPose) void {}
        fn getPose(_: *anyopaque, _: u64) ?physics.BodyPose {
            return .{};
        }
        fn step(_: *anyopaque, _: f32, _: [3]f32) anyerror!void {}
        const vt = physics.PhysicsBackendVTable{
            .capabilities = caps,
            .create_body = createBody,
            .destroy_body = destroyBody,
            .set_pose = setPose,
            .get_pose = getPose,
            .step = step,
        };
    };
    var dummy: u8 = 0;
    try std.testing.expectError(
        error.IncompleteBackendVTable,
        physics.PhysicsService.initWithBackend(std.testing.allocator, &BadInitBackend.vt, &dummy),
    );

    // 4. P1-03, P1-05, P1-06: Multi-sensor per body, velocity_based kinematic writeback, PresentationTransform3D invalidation.
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();
    const app_svc = app.resources.get(physics.PhysicsService).?;
    var m2 = MockBackend.init(std.testing.allocator);
    defer m2.deinit();
    try app_svc.registerBackend(401, MockBackend.vtable(), &m2);
    defer app_svc.unregisterBackend(401) catch {};

    // Body with TWO sensors (attack_sensor at x=0, detect_sensor at x=0..3).
    const host_body = try app.world.spawn();
    try app.world.set(host_body, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(host_body, physics.RigidBody, .{ .body_type = .static });

    const sensor_a = try app.world.spawn();
    try app.world.set(sensor_a, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 1, .half_y = 1, .half_z = 1 } } });
    try app.world.set(sensor_a, physics.ColliderOf, .{ .body_entity = host_body });
    try app.world.set(sensor_a, physics.Sensor, .{});

    const sensor_b = try app.world.spawn();
    try app.world.set(sensor_b, physics.Collider, .{
        .shape = .{ .box = .{ .half_x = 4, .half_y = 1, .half_z = 1 } },
        .local_translation = .{ 2, 0, 0 },
    });
    try app.world.set(sensor_b, physics.ColliderOf, .{ .body_entity = host_body });
    try app.world.set(sensor_b, physics.Sensor, .{});

    // Velocity-based kinematic body moves from x=0 to x=3 (inside both, then exits sensor_a while staying in sensor_b).
    const mover = try app.world.spawn();
    try app.world.set(mover, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(mover, physics.RigidBody, .{ .body_type = .kinematic, .kinematic_mode = .velocity_based });
    try app.world.set(mover, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app.world.set(mover, physics.Velocity, .{ .linear = .{ 60.0, 0, 0 } });

    try app.tickFixed();
    // Entered BOTH sensors independently -> 2 started events!
    try std.testing.expectEqual(@as(usize, 2), app_svc.tickEvents().len);
    // P1-05: velocity_based kinematic synced LocalTransform3D forward!
    try std.testing.expect(app.world.getConst(mover, LocalTransform3D).?.translation[0] > 0.5);

    // Step 1 more tick so mover reaches x=2.0 (outside sensor_a [-1..1], still inside sensor_b [-2..6]) -> ended event for sensor_a!
    try app.tickFixed();
    var exited_a = false;
    for (app_svc.tickEvents()) |ev| {
        if (ev.phase == .ended and std.meta.eql(ev.collider_entity_a, sensor_a)) exited_a = true;
    }
    try std.testing.expect(exited_a);

    // P1-06: Disabling interpolation or removing RigidBody deactivates PresentationTransform3D.
    const dyn = try app.world.spawn();
    try app.world.set(dyn, LocalTransform3D, .{ .translation = .{ 0, 10, 0 } });
    try app.world.set(dyn, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(dyn, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app.world.set(dyn, physics.PhysicsInterpolation, .{});
    try app.world.set(dyn, scene.incremental.PresentationTransform3D, .{ .active = false, .owner_id = physics.MODULE_OWNER_ID });
    try app.tickFixed();
    try app.tick(0.008);
    try std.testing.expect(app.world.getConst(dyn, scene.incremental.PresentationTransform3D).?.active);

    try app.world.set(dyn, physics.PhysicsInterpolation, .{ .enabled = false });
    try app.tick(0.008);
    try std.testing.expect(!app.world.getConst(dyn, scene.incremental.PresentationTransform3D).?.active);

    try app.world.set(dyn, physics.PhysicsInterpolation, .{ .enabled = true });
    try app.tick(0.008);
    try std.testing.expect(app.world.getConst(dyn, scene.incremental.PresentationTransform3D).?.active);

    _ = try app.world.remove(dyn, physics.RigidBody);
    try app.tickFixed();
    try std.testing.expect(!app.world.getConst(dyn, scene.incremental.PresentationTransform3D).?.active);
}

test "Fifth audit regressions: PhysicsInterpolation removal in update, PresentationTransform3D ownership, and scheduler access" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();
    const svc = app.resources.get(physics.PhysicsService).?;
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    try svc.registerBackend(501, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(501) catch {};

    // P1-01: Removing PhysicsInterpolation deactivates PresentationTransform3D in .update even without a fixed tick.
    const dyn = try app.world.spawn();
    try app.world.set(dyn, LocalTransform3D, .{ .translation = .{ 0, 5, 0 } });
    try app.world.set(dyn, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(dyn, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app.world.set(dyn, physics.PhysicsInterpolation, .{});
    try app.world.set(dyn, scene.incremental.PresentationTransform3D, .{});

    try app.tickFixed();
    try app.tick(0.004);
    try std.testing.expect(app.world.getConst(dyn, scene.incremental.PresentationTransform3D).?.active);
    try std.testing.expectEqual(physics.MODULE_OWNER_ID, app.world.getConst(dyn, scene.incremental.PresentationTransform3D).?.owner_id);

    _ = try app.world.remove(dyn, physics.PhysicsInterpolation);
    // Advance only .update (dt < fixed_dt so no fixed tick runs).
    try app.tick(0.004);
    try std.testing.expect(!app.world.getConst(dyn, scene.incremental.PresentationTransform3D).?.active);

    // P1-02: PresentationTransform3D owned by another non-zero system is never overwritten or stolen.
    const foreign_owner: u64 = 9999;
    const foreign = try app.world.spawn();
    try app.world.set(foreign, LocalTransform3D, .{ .translation = .{ 1, 2, 3 } });
    try app.world.set(foreign, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(foreign, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app.world.set(foreign, physics.PhysicsInterpolation, .{});
    const sentinel = scene.incremental.PresentationTransform3D{
        .m = .{ 42, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 },
        .active = true,
        .owner_id = foreign_owner,
    };
    try app.world.set(foreign, scene.incremental.PresentationTransform3D, sentinel);

    try app.tickFixed();
    try app.tick(0.004);
    const foreign_pt = app.world.getConst(foreign, scene.incremental.PresentationTransform3D).?;
    try std.testing.expectEqual(foreign_owner, foreign_pt.owner_id);
    try std.testing.expectEqual(@as(f32, 42), foreign_pt.m[0]);
}

test "Phase 1-3: Capability requirements, shape assets, cylinder validation, and backend extensions" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    mock.caps.shape_assets = true;
    mock.caps.joints = true;
    mock.caps.sleeping = true;
    mock.caps.body_bounds = true;
    mock.caps.debug_draw = true;

    var svc = physics.PhysicsService.init(std.testing.allocator);
    defer svc.deinit();
    svc.bindSlot();

    try std.testing.expectError(error.MissingPhysicsBackend, svc.requireCapabilities(.{
        .required = .{ .rigid_bodies = true },
    }));

    try svc.registerBackend(700, MockBackend.vtable(), &mock);

    // Capability requirements pass when satisfied and fail when missing.
    try svc.requireCapabilities(.{
        .required = .{ .rigid_bodies = true, .shape_assets = true, .joints = true },
        .optional = .{ .soft_bodies = true },
    });
    try std.testing.expectError(error.UnsupportedPhysicsCapability, svc.requireCapabilities(.{
        .required = .{ .soft_bodies = true },
    }));

    // Shape asset creation, validation, and destruction.
    const hull_pts = [_][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
    const sh = try svc.createShape(.{ .convex_hull = .{ .points = &hull_pts } });
    try std.testing.expect(sh.id != 0);

    const e = engine.EntityHandle{ .index = 10, .generation = 1 };
    const bh = try svc.createBody(.{ .entity = e });
    const ch = try svc.createCollider(e, bh, .{ .shape = .{ .asset = sh } });
    try std.testing.expect(ch.id != 0);

    // Cylinder shape validation.
    try std.testing.expectError(error.InvalidDescriptor, physics.validation.validateShape(.{
        .cylinder = .{ .radius = -1.0, .half_height = 1.0 },
    }));
    try physics.validation.validateShape(.{ .cylinder = .{ .radius = 0.5, .half_height = 1.0 } });

    // Destroy shape fails while referenced, then succeeds once body/collider is destroyed.
    try std.testing.expectError(error.ShapeInUse, svc.destroyShape(sh));
    try svc.destroyBodyHandle(bh);
    try svc.destroyShape(sh);
    try std.testing.expectError(error.InvalidShapeHandle, svc.validateShapeHandle(sh));

    // Backend Extension Services + automatic cleanup on unregisterBackend.
    const DummyExt = struct { value: u32 = 123 };
    var ext = DummyExt{};
    try svc.registerExtension(700, "mock.custom", 1, &ext, @sizeOf(DummyExt), null);
    try std.testing.expectError(error.ExtensionAlreadyRegistered, svc.registerExtension(700, "mock.custom", 1, &ext, @sizeOf(DummyExt), null));
    const got = svc.getExtension(DummyExt, "mock.custom", 1).?;
    try std.testing.expectEqual(@as(u32, 123), got.value);

    try svc.unregisterBackend(700);
    try std.testing.expect(svc.getExtension(DummyExt, "mock.custom", 1) == null);
}

test "Phase 1-3: Joint sync, Sleeping/BodyEnabled sync, debug lines, and EventBus events" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    mock.caps.sleeping = true;
    mock.caps.joints = true;
    mock.caps.body_bounds = true;
    mock.caps.debug_draw = true;
    mock.caps.contact_force_events = true;

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(701, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(701) catch {};

    const a = try app.world.spawn();
    try app.world.set(a, LocalTransform3D, .{ .translation = .{ 0, 2, 0 } });
    try app.world.set(a, physics.RigidBody, .{ .body_type = .dynamic, .start_asleep = true });
    try app.world.set(a, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app.world.set(a, physics.Sleeping, .{ .sleeping = false });
    try app.world.set(a, physics.BodyEnabled, .{ .enabled = true });

    const b = try app.world.spawn();
    try app.world.set(b, LocalTransform3D, .{ .translation = .{ 2, 2, 0 } });
    try app.world.set(b, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(b, physics.Collider, .{ .shape = .{ .cylinder = .{ .radius = 0.5, .half_height = 0.5 } } });

    const j_ent = try app.world.spawn();
    try app.world.set(j_ent, physics.Joint, .{
        .body_a = a,
        .body_b = b,
        .kind = .{ .hinge = .{ .axis_a = .{ 0, 1, 0 }, .axis_b = .{ 0, 1, 0 } } },
    });

    try app.tickFixed();

    // start_asleep -> backend body is sleeping and Sleeping component synced out.
    try std.testing.expectEqual(true, (try svc.isEntitySleeping(a)).?);
    try std.testing.expect(app.world.getConst(a, physics.Sleeping).?.sleeping);

    // Joint created and handle stored on j_ent.
    try std.testing.expect(svc.jointHandleFor(j_ent) != null);
    try std.testing.expect(app.world.has(j_ent, physics.PhysicsJointHandle));

    // BodyEnabled toggle + getBodyState + getBodyBounds + collectDebugLines.
    try app.world.set(a, physics.BodyEnabled, .{ .enabled = false });
    try app.tickFixed();
    const st = (try svc.getBodyState(a)).?;
    try std.testing.expect(!st.is_enabled);
    const bounds = (try svc.getBodyBounds(b)).?;
    try std.testing.expect(bounds.max[1] > bounds.min[1]);

    var lines: [8]physics.DebugLine = undefined;
    const line_count = try svc.collectDebugLines(&lines);
    try std.testing.expectEqual(@as(usize, 2), line_count);

    // Destroying body `b` reaps the joint.
    try std.testing.expect(try app.world.despawn(b));
    try app.tickFixed();
    try std.testing.expect(svc.jointHandleFor(j_ent) == null);

    // EventBus emission for sleep, wake, contact_force, and joint_broken.
    const Counts = struct {
        sleep: usize = 0,
        wake: usize = 0,
        force: usize = 0,
        joint: usize = 0,
        fn onSleep(ctx: ?*anyopaque, _: engine.events.EventEnvelope) void {
            const c: *@This() = @ptrCast(@alignCast(ctx.?));
            c.sleep += 1;
        }
        fn onWake(ctx: ?*anyopaque, _: engine.events.EventEnvelope) void {
            const c: *@This() = @ptrCast(@alignCast(ctx.?));
            c.wake += 1;
        }
        fn onForce(ctx: ?*anyopaque, _: engine.events.EventEnvelope) void {
            const c: *@This() = @ptrCast(@alignCast(ctx.?));
            c.force += 1;
        }
        fn onJoint(ctx: ?*anyopaque, _: engine.events.EventEnvelope) void {
            const c: *@This() = @ptrCast(@alignCast(ctx.?));
            c.joint += 1;
        }
    };
    var counts = Counts{};
    _ = try app.events.subscribe(701, "physics.body_sleeping", Counts.onSleep, &counts);
    _ = try app.events.subscribe(701, "physics.body_woke_up", Counts.onWake, &counts);
    _ = try app.events.subscribe(701, "physics.contact_force", Counts.onForce, &counts);
    _ = try app.events.subscribe(701, "physics.joint_broken", Counts.onJoint, &counts);

    try mock.pending_events.append(mock.allocator, .{
        .entity_a = a,
        .entity_b = engine.EntityHandle.invalid,
        .phase = .started,
        .kind = .sleep,
    });
    try mock.pending_events.append(mock.allocator, .{
        .entity_a = a,
        .entity_b = engine.EntityHandle.invalid,
        .phase = .started,
        .kind = .wake,
    });
    try mock.pending_events.append(mock.allocator, .{
        .entity_a = a,
        .entity_b = b,
        .phase = .started,
        .impulse = 42.0,
        .has_impulse = true,
        .kind = .contact,
    });
    try mock.pending_events.append(mock.allocator, .{
        .entity_a = j_ent,
        .entity_b = engine.EntityHandle.invalid,
        .collider_entity_a = a,
        .collider_entity_b = b,
        .phase = .started,
        .kind = .joint_broken,
    });

    try app.tickFixed();
    try std.testing.expectEqual(@as(usize, 1), counts.sleep);
    try std.testing.expectEqual(@as(usize, 1), counts.wake);
    try std.testing.expectEqual(@as(usize, 1), counts.force);
    try std.testing.expectEqual(@as(usize, 1), counts.joint);
}

test "Phase 1-3: ZengyPhysicsApi C consumer API (engine.physics.c_api/2)" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    mock.caps.sleeping = true;

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(702, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(702) catch {};

    const c_api = try app.services.getTyped(physics.cabi.ZengyPhysicsApi, physics.cabi.C_API_CAPABILITY, physics.cabi.C_API_ABI_VERSION);
    try std.testing.expectEqual(@as(u32, physics.cabi.C_API_ABI_VERSION), c_api.abi_version);
    try std.testing.expectEqual(@as(u32, @sizeOf(physics.cabi.ZengyPhysicsApi)), c_api.struct_size);

    const e = try app.world.spawn();
    try app.world.set(e, LocalTransform3D, .{ .translation = .{ 0, 5, 0 } });
    try app.world.set(e, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(e, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = 0.5 } } });
    try app.tickFixed();

    const ent_bits: u64 = @bitCast(e);
    var xf: physics.cabi.Transform = undefined;
    try std.testing.expect(c_api.get_pose.?(c_api.context, ent_bits, &xf));

    const imp = [3]f32{ 3.0, 0.0, 0.0 };
    const ang_imp = [3]f32{ 0.0, 0.0, 0.0 };
    try std.testing.expectEqual(physics.cabi.OK, c_api.apply_impulse.?(c_api.context, ent_bits, &imp, &ang_imp));

    var vel: physics.cabi.Velocity = undefined;
    try std.testing.expect(c_api.get_velocity.?(c_api.context, ent_bits, &vel));
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), vel.linear[0], 0.001);

    try std.testing.expectEqual(physics.cabi.OK, c_api.sleep.?(c_api.context, ent_bits));
    var is_slp = false;
    try std.testing.expectEqual(physics.cabi.OK, c_api.is_sleeping.?(c_api.context, ent_bits, &is_slp));
    try std.testing.expect(is_slp);
    try std.testing.expectEqual(physics.cabi.OK, c_api.wake_up.?(c_api.context, ent_bits));
    try std.testing.expectEqual(physics.cabi.OK, c_api.is_sleeping.?(c_api.context, ent_bits, &is_slp));
    try std.testing.expect(!is_slp);

    var overlap_hits: [8]physics.cabi.OverlapHit = undefined;
    var count: usize = 0;
    var truncated = false;
    const filter = physics.cabi.OverlapFilter{
        .exclude_entity = 0,
        .has_exclude = 0,
        .include_sensors = 0,
        .layers = 0xFFFF_FFFF,
    };
    try std.testing.expectEqual(
        physics.cabi.OK,
        c_api.overlap_sphere.?(c_api.context, &xf.pos, 2.0, &filter, &overlap_hits, overlap_hits.len, &count, &truncated),
    );
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(ent_bits, overlap_hits[0].entity);
}

test "P0-01: C-ABI contact_hooks capability compatibility and marshaling" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();

    var svc = physics.PhysicsService.init(std.testing.allocator);
    defer svc.deinit();
    svc.bindSlot();

    const vt = physics.cabi.vtableFor(MockBackend);
    try std.testing.expect(physics.cabi.hasRequiredOps(vt, &mock));
    try physics.cabi.attachPlugin(&svc.slot, 710, vt, &mock);
    try std.testing.expect(svc.getCapabilities().contact_hooks);

    const HookCtx = struct {
        called: bool = false,
        fn filter(raw: *anyopaque, _: engine.EntityHandle, _: engine.EntityHandle) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.called = true;
            return false;
        }
    };
    var hook_ctx = HookCtx{};
    const hh = try svc.registerContactHook(800, .{
        .filter_contact = HookCtx.filter,
        .context = &hook_ctx,
    });
    defer svc.unregisterContactHook(hh) catch {};

    try std.testing.expect(mock.hooks.filter_contact != null);
    try std.testing.expect(mock.hooks.context != null);
    try std.testing.expect(!mock.hooks.filter_contact.?(mock.hooks.context.?, .{ .index = 1, .generation = 0 }, .{ .index = 2, .generation = 0 }));
    try std.testing.expect(hook_ctx.called);
}

test "P1-04: applyForceAtPoint and applyTorque multi-substep consistency" {
    const ForceProbeBackend = struct {
        force_at_point_calls: u32 = 0,
        torque_calls: u32 = 0,
        impulse_at_point_calls: u32 = 0,

        fn cbCaps(_: *anyopaque) physics.BackendCapabilities {
            return .{ .rigid_bodies = true, .point_forces = true };
        }
        fn cbCreateBody(_: *anyopaque, _: physics.BodyDesc) anyerror!u64 {
            return 1;
        }
        fn cbDestroyBody(_: *anyopaque, _: u64) void {}
        fn cbSetPose(_: *anyopaque, _: u64, _: physics.BodyPose) void {}
        fn cbGetPose(_: *anyopaque, _: u64) ?physics.BodyPose {
            return .{};
        }
        fn cbStep(_: *anyopaque, _: f32, _: [3]f32) anyerror!void {}
        fn cbApplyForceAtPoint(ctx: *anyopaque, _: u64, _: [3]f32, _: [3]f32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.force_at_point_calls += 1;
        }
        fn cbApplyImpulseAtPoint(ctx: *anyopaque, _: u64, _: [3]f32, _: [3]f32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.impulse_at_point_calls += 1;
        }
        fn cbApplyTorque(ctx: *anyopaque, _: u64, _: [3]f32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.torque_calls += 1;
        }
        fn cbGetPointVelocity(_: *anyopaque, _: u64, _: [3]f32) ?[3]f32 {
            return .{ 0, 0, 0 };
        }

        const vtable_impl = physics.PhysicsBackendVTable{
            .capabilities = cbCaps,
            .create_body = cbCreateBody,
            .destroy_body = cbDestroyBody,
            .set_pose = cbSetPose,
            .get_pose = cbGetPose,
            .step = cbStep,
            .apply_force_at_point = cbApplyForceAtPoint,
            .apply_impulse_at_point = cbApplyImpulseAtPoint,
            .apply_torque = cbApplyTorque,
            .get_point_velocity = cbGetPointVelocity,
        };
    };

    var probe = ForceProbeBackend{};
    var svc = physics.PhysicsService.initWithConfig(std.testing.allocator, .{ .simulation_substeps = 4 });
    defer svc.deinit();
    try svc.registerBackend(711, &ForceProbeBackend.vtable_impl, &probe);

    const bh = try svc.createBody(.{ .entity = .{ .index = 1, .generation = 0 } });
    try svc.applyForceAtPointHandle(bh, .{ 10, 0, 0 }, .{ 0, 1, 0 });
    try svc.applyTorqueHandle(bh, .{ 0, 5, 0 });
    try svc.applyImpulseAtPointHandle(bh, .{ 2, 0, 0 }, .{ 0, 1, 0 });

    try std.testing.expectEqual(@as(u32, 0), probe.force_at_point_calls);
    try std.testing.expectEqual(@as(u32, 0), probe.torque_calls);
    try std.testing.expectEqual(@as(u32, 1), probe.impulse_at_point_calls);

    try svc.step(1.0 / 60.0);
    try std.testing.expectEqual(@as(u32, 4), probe.force_at_point_calls);
    try std.testing.expectEqual(@as(u32, 4), probe.torque_calls);
    try std.testing.expectEqual(@as(u32, 1), probe.impulse_at_point_calls);

    // Cleared after step.
    try svc.step(1.0 / 60.0);
    try std.testing.expectEqual(@as(u32, 4), probe.force_at_point_calls);
    try std.testing.expectEqual(@as(u32, 4), probe.torque_calls);
}

test "P1-05 & P1-06: ShapeInUse ref-counting and stale shape handle rejection in spatial queries" {
    const QueryShapeBackend = struct {
        next_shape_id: u64 = 1,
        next_body_id: u64 = 1,
        next_col_id: u64 = 1,

        fn cbCaps(_: *anyopaque) physics.BackendCapabilities {
            return .{
                .rigid_bodies = true,
                .multiple_colliders = true,
                .shape_assets = true,
                .shape_cast = true,
                .shape_cast_all = true,
                .overlap = true,
                .intersects = true,
            };
        }
        fn cbCreateBody(ctx: *anyopaque, _: physics.BodyDesc) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const id = self.next_body_id;
            self.next_body_id += 1;
            return id;
        }
        fn cbDestroyBody(_: *anyopaque, _: u64) void {}
        fn cbCreateCollider(ctx: *anyopaque, _: u64, _: physics.ColliderDesc) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const id = self.next_col_id;
            self.next_col_id += 1;
            return id;
        }
        fn cbDestroyCollider(_: *anyopaque, _: u64) void {}
        fn cbUpdateCollider(_: *anyopaque, _: u64, _: physics.ColliderUpdate) anyerror!void {}
        fn cbCreateShape(ctx: *anyopaque, _: physics.ShapeAssetDesc) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const id = self.next_shape_id;
            self.next_shape_id += 1;
            return id;
        }
        fn cbDestroyShape(_: *anyopaque, _: u64) void {}
        fn cbSetPose(_: *anyopaque, _: u64, _: physics.BodyPose) void {}
        fn cbGetPose(_: *anyopaque, _: u64) ?physics.BodyPose {
            return .{};
        }
        fn cbStep(_: *anyopaque, _: f32, _: [3]f32) anyerror!void {}
        fn cbShapeCast(_: *anyopaque, _: physics.ShapeCastDesc) ?physics.ShapeCastHit {
            return null;
        }
        fn cbShapeCastAll(_: *anyopaque, _: physics.ShapeCastDesc, _: []physics.ShapeCastHit) physics.ShapeCastAllResult {
            return .{ .count = 0, .truncated = false };
        }
        fn cbOverlapSphere(_: *anyopaque, _: [3]f32, _: f32, _: physics.QueryFilter, _: []physics.OverlapHit) physics.OverlapResult {
            return .{ .count = 0, .truncated = false };
        }
        fn cbOverlapShape(_: *anyopaque, _: physics.OverlapShapeDesc, _: []physics.OverlapHit) physics.OverlapResult {
            return .{ .count = 0, .truncated = false };
        }
        fn cbIntersects(_: *anyopaque, _: physics.ColliderShape, _: physics.ShapeTransform, _: physics.QueryFilter) bool {
            return false;
        }

        const vtable_impl = physics.PhysicsBackendVTable{
            .capabilities = cbCaps,
            .create_body = cbCreateBody,
            .destroy_body = cbDestroyBody,
            .create_collider = cbCreateCollider,
            .destroy_collider = cbDestroyCollider,
            .update_collider = cbUpdateCollider,
            .create_shape = cbCreateShape,
            .destroy_shape = cbDestroyShape,
            .set_pose = cbSetPose,
            .get_pose = cbGetPose,
            .step = cbStep,
            .shape_cast = cbShapeCast,
            .shape_cast_all = cbShapeCastAll,
            .overlap_sphere = cbOverlapSphere,
            .overlap_shape = cbOverlapShape,
            .intersects = cbIntersects,
        };
    };

    var backend = QueryShapeBackend{};
    var svc = physics.PhysicsService.init(std.testing.allocator);
    defer svc.deinit();
    try svc.registerBackend(712, &QueryShapeBackend.vtable_impl, &backend);

    const sh = try svc.createShape(.{ .convex_hull = .{ .points = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } } } });
    const ent = engine.EntityHandle{ .index = 10, .generation = 0 };
    const bh = try svc.createBody(.{ .entity = ent });
    const ch = try svc.createCollider(ent, bh, .{ .shape = .{ .asset = sh } });

    try std.testing.expectError(error.ShapeInUse, svc.destroyShape(sh));

    // Replacing collider shape with a primitive releases the shape reference.
    try svc.updateColliderHandle(ch, .{ .shape = .{ .sphere = .{ .radius = 0.5 } } });
    try svc.destroyShape(sh);

    // Stale handle must be rejected by spatial queries.
    try std.testing.expectError(error.InvalidShapeHandle, svc.shapeCast(.{
        .shape = .{ .asset = sh },
        .origin = .{ 0, 0, 0 },
        .direction = .{ 0, -1, 0 },
        .max_distance = 10.0,
    }));
    var cast_hits: [4]physics.ShapeCastHit = undefined;
    try std.testing.expectError(error.InvalidShapeHandle, svc.shapeCastAll(.{
        .shape = .{ .asset = sh },
        .origin = .{ 0, 0, 0 },
        .direction = .{ 0, -1, 0 },
        .max_distance = 10.0,
    }, &cast_hits));
    var ov_hits: [4]physics.OverlapHit = undefined;
    try std.testing.expectError(error.InvalidShapeHandle, svc.overlapShape(.{
        .shape = .{ .asset = sh },
        .position = .{ 0, 0, 0 },
    }, &ov_hits));
    try std.testing.expectError(error.InvalidShapeHandle, svc.intersects(.{ .asset = sh }, .{}, .{}));
}

test "P1-08: Joint endpoint change rebuilds joint and updates handle" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    mock.caps.joints = true;

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(713, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(713) catch {};

    const a = try app.world.spawn();
    try app.world.set(a, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(a, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(a, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = 0.5 } } });

    const b = try app.world.spawn();
    try app.world.set(b, LocalTransform3D, .{ .translation = .{ 2, 0, 0 } });
    try app.world.set(b, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(b, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = 0.5 } } });

    const c = try app.world.spawn();
    try app.world.set(c, LocalTransform3D, .{ .translation = .{ 4, 0, 0 } });
    try app.world.set(c, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(c, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = 0.5 } } });

    const je = try app.world.spawn();
    try app.world.set(je, physics.Joint, .{
        .body_a = a,
        .body_b = b,
        .kind = .{ .fixed = .{} },
    });
    try app.tickFixed();

    const old_jh = app.world.getConst(je, physics.PhysicsJointHandle).?.*;
    try std.testing.expectEqual(@as(usize, 1), mock.joints.count());
    const c_body_id = svc.bodyIdFor(c).?;

    // Reassign endpoint body_b from b to c.
    app.world.get(je, physics.Joint).?.body_b = c;
    try app.tickFixed();

    const new_jh = app.world.getConst(je, physics.PhysicsJointHandle).?.*;
    try std.testing.expect(new_jh.id != old_jh.id);
    try std.testing.expectError(error.InvalidJointHandle, svc.validateJointHandle(old_jh));
    try std.testing.expectEqual(@as(usize, 1), mock.joints.count());
    try std.testing.expectEqual(c_body_id, svc.joint_bodies.get(new_jh.id).?.body_b);
}

test "P1-11: registerExtension owner, version, deinit_fn, and epoch enforcement" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();

    var svc = physics.PhysicsService.init(std.testing.allocator);
    defer svc.deinit();

    const Ext = struct {
        val: u32 = 42,
        deinit_called: *bool,
        fn deinitCb(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.deinit_called.* = true;
        }
    };
    var deinit_called = false;
    var ext = Ext{ .deinit_called = &deinit_called };

    // Must have an active backend with matching owner_id.
    try std.testing.expectError(error.InvalidBackendOwner, svc.registerExtension(714, "ext.test", 1, &ext, @sizeOf(Ext), Ext.deinitCb));

    try svc.registerBackend(714, MockBackend.vtable(), &mock);
    try std.testing.expectError(error.InvalidBackendOwner, svc.registerExtension(999, "ext.test", 1, &ext, @sizeOf(Ext), Ext.deinitCb));

    const epoch_before = svc.extension_epoch;
    try svc.registerExtension(714, "ext.test", 2, &ext, @sizeOf(Ext), Ext.deinitCb);
    try std.testing.expectEqual(epoch_before + 1, svc.extension_epoch);

    // Version mismatch returns null; matching version returns pointer.
    try std.testing.expect(svc.getExtension(Ext, "ext.test", 1) == null);
    try std.testing.expectEqual(@as(u32, 42), svc.getExtension(Ext, "ext.test", 2).?.val);

    try svc.unregisterBackend(714);
    try std.testing.expect(deinit_called);
    try std.testing.expectEqual(epoch_before + 2, svc.extension_epoch);
    try std.testing.expect(svc.getExtension(Ext, "ext.test", 2) == null);
}

test "P1-12 & P2: cApiSetPose / cApiSetVelocity ECS sync and tristate raycast" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    mock.caps.raycast = true;

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(715, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(715) catch {};

    const c_api = try app.services.getTyped(physics.cabi.ZengyPhysicsApi, physics.cabi.C_API_CAPABILITY, physics.cabi.C_API_ABI_VERSION);

    const e = try app.world.spawn();
    try app.world.set(e, LocalTransform3D, .{ .translation = .{ 0, 5, 0 } });
    try app.world.set(e, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(e, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = 0.5 } } });
    try app.world.set(e, physics.Velocity, .{ .linear = .{ 0, 0, 0 } });
    try app.world.set(e, physics.PhysicsInterpolation, .{});
    try app.tickFixed();

    const ent_bits: u64 = @bitCast(e);
    const new_pose = physics.cabi.Transform{ .pos = .{ 10, 20, 30 }, .rot = .{ 0, 0, 0, 1 } };
    const new_vel = physics.cabi.Velocity{ .linear = .{ 7, 0, 0 }, .angular = .{ 0, 0, 0 } };
    try std.testing.expectEqual(physics.cabi.OK, c_api.set_pose.?(c_api.context, ent_bits, &new_pose));
    try std.testing.expectEqual(physics.cabi.OK, c_api.set_velocity.?(c_api.context, ent_bits, &new_vel));

    // ECS components are immediately synchronized, so sync_in on the next tick preserves C-API values.
    try app.tickFixed();
    var out_vel: physics.cabi.Velocity = undefined;
    try std.testing.expect(c_api.get_velocity.?(c_api.context, ent_bits, &out_vel));
    try std.testing.expectApproxEqAbs(@as(f32, 7.0), out_vel.linear[0], 0.01);
    const lxf = app.world.getConst(e, LocalTransform3D).?;
    try std.testing.expect(lxf.translation[0] > 10.0);

    // Tristate raycast: 0 = hit, 1 = miss, < 0 = error.
    var hit: physics.cabi.RaycastHit = undefined;
    const miss_ray = physics.cabi.RaycastDesc{
        .origin = .{ -100, 100, -100 },
        .direction = .{ 0, 1, 0 },
        .max_distance = 10.0,
        .exclude_entity = 0,
        .has_exclude = 0,
        .include_sensors = 0,
        .layers = 0xFFFF_FFFF,
    };
    try std.testing.expectEqual(physics.cabi.QUERY_MISS, c_api.raycast.?(c_api.context, &miss_ray, &hit));

    const bad_ray = physics.cabi.RaycastDesc{
        .origin = .{ 0, 0, 0 },
        .direction = .{ 0, 0, 0 },
        .max_distance = 10.0,
        .exclude_entity = 0,
        .has_exclude = 0,
        .include_sensors = 0,
        .layers = 0xFFFF_FFFF,
    };
    try std.testing.expect(c_api.raycast.?(c_api.context, &bad_ray, &hit) < 0);
}

test "P0-01: reject old ABI v5 (engine.physics.backend/5) and old Consumer API v1 (engine.physics.c_api/1)" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    try std.testing.expectError(
        error.VersionMismatch,
        app.services.getTyped(physics.cabi.Slot, physics.cabi.CAPABILITY, 5),
    );
    try std.testing.expectError(
        error.VersionMismatch,
        app.services.getTyped(physics.cabi.ZengyPhysicsApi, physics.cabi.C_API_CAPABILITY, 1),
    );

    _ = try app.services.getTyped(physics.cabi.Slot, physics.cabi.CAPABILITY, physics.cabi.ABI_VERSION);
    _ = try app.services.getTyped(physics.cabi.ZengyPhysicsApi, physics.cabi.C_API_CAPABILITY, physics.cabi.C_API_ABI_VERSION);

    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    const svc = app.resources.get(physics.PhysicsService).?;
    var old_vt = physics.cabi.vtableFor(MockBackend).*;
    old_vt.abi_version = 5;
    try std.testing.expectError(error.BackendFailed, physics.cabi.attachPlugin(&svc.slot, 9001, &old_vt, &mock));
}

test "P0-04 & P1-07: >32 C-ABI hook registrations without collision and detachPlugin cleanup" {
    const HookTest = struct {
        fn filterA(_: ?*anyopaque, _: u64, _: u64) callconv(.c) bool {
            return true;
        }
    };

    const vt = physics.cabi.vtableFor(MockBackend);
    var mocks: [40]MockBackend = undefined;
    for (&mocks) |*m| {
        m.* = MockBackend.init(std.testing.allocator);
    }
    defer for (&mocks) |*m| {
        physics.cabi.clearHooksForContext(m);
        m.deinit();
    };

    for (&mocks) |*m| {
        const hooks = physics.cabi.Hooks{
            .filter_contact = HookTest.filterA,
            .context = m,
        };
        vt.set_hooks.?(m, &hooks);
        try std.testing.expect(physics.cabi.hasHooksForContext(m));
    }

    // Verify each backend received its own distinct hook context without overwriting earlier slots.
    for (0..mocks.len) |i| {
        try std.testing.expect(mocks[i].hooks.context != null);
        for (i + 1..mocks.len) |j| {
            try std.testing.expect(mocks[i].hooks.context.? != mocks[j].hooks.context.?);
        }
    }

    // Verify detachPlugin clears active hooks on the backend and frees the dynamic hook slot.
    var svc = physics.PhysicsService.init(std.testing.allocator);
    defer svc.deinit();
    svc.bindSlot();
    try physics.cabi.attachPlugin(&svc.slot, 777, vt, &mocks[0]);
    const active_hooks = physics.cabi.Hooks{
        .filter_contact = HookTest.filterA,
        .context = &mocks[0],
    };
    physics.cabi.hostSetHooks(&svc.slot, active_hooks);
    try std.testing.expect(mocks[0].hooks.filter_contact != null);
    try std.testing.expect(physics.cabi.hasHooksForContext(&mocks[0]));

    try std.testing.expect(physics.cabi.detachPlugin(&svc.slot, 777));
    try std.testing.expect(!physics.cabi.hasHooksForContext(&mocks[0]));
    try std.testing.expect(mocks[0].hooks.filter_contact == null);
}

test "P1-02 & P1-03: pending_collider_retries and pending_joint_retries recover after transient failure" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    mock.caps.multiple_colliders = true;
    mock.caps.joints = true;

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(716, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(716) catch {};

    const e1 = try app.world.spawn();
    try app.world.set(e1, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(e1, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(e1, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = 1.0 } } });

    const e2 = try app.world.spawn();
    try app.world.set(e2, LocalTransform3D, .{ .translation = .{ 2, 0, 0 } });
    try app.world.set(e2, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(e2, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = 1.0 } } });

    const je = try app.world.spawn();
    try app.world.set(je, physics.Joint, .{
        .body_a = e1,
        .body_b = e2,
        .collide_connected = false,
        .kind = .{ .distance = .{ .min_distance = 1.0, .max_distance = 3.0 } },
    });

    try app.tickFixed();

    // Inject transient collider update failure.
    mock.fail_next_update_collider = true;
    try app.world.set(e1, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = 2.5 } } });
    try app.tickFixed();
    try std.testing.expect(svc.pending_collider_retries.contains(e1));
    const cid = svc.colliderIdFor(e1).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), mock.colliders.get(cid).?.desc.shape.sphere.radius, 0.001);

    // Next tick retries without needing another ECS write.
    try app.tickFixed();
    try std.testing.expect(!svc.pending_collider_retries.contains(e1));
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), mock.colliders.get(cid).?.desc.shape.sphere.radius, 0.001);

    // Inject transient joint update failure.
    mock.fail_next_update_joint = true;
    try app.world.set(je, physics.Joint, .{
        .body_a = e1,
        .body_b = e2,
        .collide_connected = true,
        .kind = .{ .distance = .{ .min_distance = 1.0, .max_distance = 4.0 } },
    });
    try app.tickFixed();
    try std.testing.expect(svc.pending_joint_retries.contains(je));
    const jid = svc.jointIdFor(je).?;
    try std.testing.expect(!mock.joints.get(jid).?.joint.collide_connected);

    // Next tick retries without needing another ECS write.
    try app.tickFixed();
    try std.testing.expect(!svc.pending_joint_retries.contains(je));
    try std.testing.expect(mock.joints.get(jid).?.joint.collide_connected);
}

test "dynamic sync-out preserves pending sleep and initial velocity" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    mock.caps.multiple_colliders = true;
    mock.caps.sleeping = true;

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();
    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(717, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(717) catch {};

    const entity = try app.world.spawn();
    try app.world.set(entity, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(entity, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(entity, physics.Sleeping, .{ .sleeping = true });
    try app.world.set(entity, physics.Velocity, .{ .linear = .{ 5, 0, 0 } });
    mock.fail_next_velocity = true;
    mock.fail_next_sleep = true;
    try app.tickFixed();
    try std.testing.expect(app.world.getConst(entity, physics.Sleeping).?.sleeping);
    try std.testing.expectEqual(@as(f32, 5), app.world.getConst(entity, physics.Velocity).?.linear[0]);
    try std.testing.expect(svc.pending_velocity.contains(entity));
    try app.tickFixed();
    const body = mock.bodies.get(svc.bodyHandleFor(entity).?.id).?;
    try std.testing.expect(body.is_sleeping);
    try std.testing.expect(body.velocity.linear[0] > 0);
    try std.testing.expect(!svc.pending_velocity.contains(entity));
    try std.testing.expect(!svc.pending_body_retries.contains(entity));
}

test "transient body synchronization failures retry persistent ECS edits" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    mock.caps.multiple_colliders = true;
    mock.caps.sleeping = true;

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();
    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(716, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(716) catch {};

    const entity = try app.world.spawn();
    try app.world.set(entity, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(entity, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(entity, physics.Sleeping, .{ .sleeping = false });
    try app.world.set(entity, physics.BodyEnabled, .{ .enabled = true });
    try app.tickFixed();
    const body_id = svc.bodyHandleFor(entity).?.id;

    mock.fail_next_update_body = true;
    mock.fail_next_set_pose = true;
    mock.fail_next_sleep = true;
    mock.fail_next_set_body_enabled = true;
    try app.world.set(entity, physics.RigidBody, .{ .body_type = .static, .linear_damping = 0.25 });
    try app.world.set(entity, LocalTransform3D, .{ .translation = .{ 5, 0, 0 } });
    try app.world.set(entity, physics.Sleeping, .{ .sleeping = true });
    try app.world.set(entity, physics.BodyEnabled, .{ .enabled = false });
    try app.tickFixed();

    const before_retry = mock.bodies.get(body_id).?;
    try std.testing.expectEqual(@as(f32, 0), before_retry.linear_damping);
    try std.testing.expectEqual(@as(f32, 0), before_retry.pose.pos[0]);
    try std.testing.expect(!before_retry.is_sleeping);
    try std.testing.expect(before_retry.is_enabled);
    try std.testing.expect(svc.pending_body_retries.contains(entity));

    try app.tickFixed();
    const after_retry = mock.bodies.get(body_id).?;
    try std.testing.expectEqual(@as(f32, 0.25), after_retry.linear_damping);
    try std.testing.expectEqual(@as(f32, 5), after_retry.pose.pos[0]);
    try std.testing.expect(after_retry.is_sleeping);
    try std.testing.expect(!after_retry.is_enabled);
    try std.testing.expect(!svc.pending_body_retries.contains(entity));
}

test "P1-01 & P1-06: updateJoint propagates errors and returns updated PhysicsJointHandle" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    mock.caps.joints = true;

    var svc = physics.PhysicsService.init(std.testing.allocator);
    defer svc.deinit();
    try svc.registerBackend(717, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(717) catch {};

    const e1 = engine.EntityHandle{ .index = 1, .generation = 1 };
    const e2 = engine.EntityHandle{ .index = 2, .generation = 1 };
    const e3 = engine.EntityHandle{ .index = 3, .generation = 1 };
    const je = engine.EntityHandle{ .index = 4, .generation = 1 };

    _ = try svc.createBody(.{ .entity = e1, .body = .{ .body_type = .dynamic } });
    _ = try svc.createBody(.{ .entity = e2, .body = .{ .body_type = .dynamic } });
    _ = try svc.createBody(.{ .entity = e3, .body = .{ .body_type = .dynamic } });

    const jh = try svc.createJoint(je, .{
        .body_a = e1,
        .body_b = e2,
        .kind = .{ .fixed = .{} },
    });

    mock.fail_next_update_joint = true;
    try std.testing.expectError(error.BackendFailed, svc.updateJoint(jh, .{
        .body_a = e1,
        .body_b = e2,
        .collide_connected = true,
        .kind = .{ .fixed = .{} },
    }));

    // Changing body_b replaces the joint and returns the updated PhysicsJointHandle.
    const new_jh = try svc.updateJoint(jh, .{
        .body_a = e1,
        .body_b = e3,
        .kind = .{ .fixed = .{} },
    });
    try std.testing.expect(new_jh.id != jh.id);
    try std.testing.expectError(error.InvalidJointHandle, svc.isJointBroken(jh));
    _ = try svc.isJointBroken(new_jh);
}

test "P0-02 & P1-05: ValidityToken reference counting and invalidation" {
    const tok = try physics.ValidityToken.createWithAllocator(std.testing.allocator);
    try std.testing.expect(tok.isAlive());
    tok.retain();
    tok.invalidate();
    try std.testing.expect(!tok.isAlive());
    tok.release();
    try std.testing.expect(!tok.isAlive());
    tok.release();
}

test "P1-02: unregisterBackend, replaceBackend, and deinit all clear active backend hooks" {
    const HookCb = struct {
        fn filter(_: *anyopaque, _: engine.EntityHandle, _: engine.EntityHandle) bool {
            return true;
        }
        fn cFilter(_: ?*anyopaque, _: u64, _: u64) callconv(.c) bool {
            return true;
        }
    };
    var dummy: u8 = 0;

    // 1. unregisterBackend clears hooks on Zig backend and resets contact_hooks.
    {
        var mock1 = MockBackend.init(std.testing.allocator);
        defer mock1.deinit();
        var svc = physics.PhysicsService.init(std.testing.allocator);
        defer svc.deinit();
        try svc.registerBackend(10, MockBackend.vtable(), &mock1);
        _ = try svc.registerContactHook(100, .{ .filter_contact = HookCb.filter, .context = &dummy });
        try std.testing.expect(mock1.hooks.filter_contact != null);
        try std.testing.expectEqual(@as(usize, 1), svc.contact_hooks.items.len);

        try svc.unregisterBackend(10);
        try std.testing.expect(mock1.hooks.filter_contact == null);
        try std.testing.expect(mock1.hooks.context == null);
        try std.testing.expectEqual(@as(usize, 0), svc.contact_hooks.items.len);
    }

    // 2. replaceBackend clears hooks on old backend before attaching new backend.
    {
        var mock1 = MockBackend.init(std.testing.allocator);
        defer mock1.deinit();
        var mock2 = MockBackend.init(std.testing.allocator);
        defer mock2.deinit();
        var svc = physics.PhysicsService.init(std.testing.allocator);
        defer svc.deinit();
        try svc.registerBackend(10, MockBackend.vtable(), &mock1);
        _ = try svc.registerContactHook(100, .{ .filter_contact = HookCb.filter, .context = &dummy });
        try std.testing.expect(mock1.hooks.filter_contact != null);

        try svc.replaceBackend(10, 20, MockBackend.vtable(), &mock2);
        try std.testing.expect(mock1.hooks.filter_contact == null);
        try std.testing.expect(mock1.hooks.context == null);
        try std.testing.expect(mock2.hooks.filter_contact == null);
        try std.testing.expectEqual(@as(usize, 0), svc.contact_hooks.items.len);
    }

    // 3. deinit clears hooks on active Zig backend.
    {
        var mock1 = MockBackend.init(std.testing.allocator);
        defer mock1.deinit();
        var svc = physics.PhysicsService.init(std.testing.allocator);
        try svc.registerBackend(10, MockBackend.vtable(), &mock1);
        _ = try svc.registerContactHook(100, .{ .filter_contact = HookCb.filter, .context = &dummy });
        try std.testing.expect(mock1.hooks.filter_contact != null);

        svc.deinit();
        try std.testing.expect(mock1.hooks.filter_contact == null);
        try std.testing.expect(mock1.hooks.context == null);
    }

    // 4. deinit and unregisterBackend clear hooks and C-ABI hook slots on active C-ABI backend.
    {
        var mock_c = MockBackend.init(std.testing.allocator);
        defer mock_c.deinit();
        const vt = physics.cabi.vtableFor(MockBackend);
        var svc = physics.PhysicsService.init(std.testing.allocator);
        svc.bindSlot();
        try physics.cabi.attachPlugin(&svc.slot, 30, vt, &mock_c);
        physics.cabi.hostSetHooks(&svc.slot, .{ .filter_contact = HookCb.cFilter, .context = &dummy });
        try std.testing.expect(mock_c.hooks.filter_contact != null);
        try std.testing.expect(physics.cabi.hasHooksForContext(&mock_c));

        svc.deinit();
        try std.testing.expect(mock_c.hooks.filter_contact == null);
        try std.testing.expect(!physics.cabi.hasHooksForContext(&mock_c));
    }
}

test "P2: permanent InvalidDescriptor errors do not queue pending_collider_retries or pending_joint_retries" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    mock.caps.multiple_colliders = true;
    mock.caps.joints = true;

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(718, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(718) catch {};

    const e1 = try app.world.spawn();
    try app.world.set(e1, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(e1, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(e1, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = 1.0 } } });

    const e2 = try app.world.spawn();
    try app.world.set(e2, LocalTransform3D, .{ .translation = .{ 2, 0, 0 } });
    try app.world.set(e2, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(e2, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = 1.0 } } });

    const je = try app.world.spawn();
    try app.world.set(je, physics.Joint, .{
        .body_a = e1,
        .body_b = e2,
        .kind = .{ .distance = .{ .min_distance = 1.0, .max_distance = 3.0 } },
    });

    try app.tickFixed();

    // Invalid collider radius triggers error.InvalidDescriptor -> must not queue retry.
    try app.world.set(e1, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = -1.0 } } });
    // Invalid joint min_distance > max_distance triggers error.InvalidDescriptor -> must not queue retry.
    try app.world.set(je, physics.Joint, .{
        .body_a = e1,
        .body_b = e2,
        .kind = .{ .distance = .{ .min_distance = 5.0, .max_distance = 1.0 } },
    });
    try app.tickFixed();

    try std.testing.expect(!svc.pending_collider_retries.contains(e1));
    try std.testing.expect(!svc.pending_joint_retries.contains(je));
}

/// What the backend observed during one physics step, and the body pose after it.
const StepOutcome = struct { calls: u32, last_dt: f32, pos_x: f32 };

/// Runs one fixed step on a fresh app through the raw or the typed step system and reports the backend's view.
/// The first tick creates the body and steps it once, identically in both runs; the measured step follows it.
fn stepOnce(allocator: std.mem.Allocator, typed: bool) !StepOutcome {
    var mock = MockBackend.init(allocator);
    defer mock.deinit();

    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(42, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(42) catch {};

    const e = try app.world.spawn();
    try app.world.set(e, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(e, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(e, physics.GravityScale, .{ .scale = 0.0 });
    try app.world.set(e, physics.Velocity, .{ .linear = .{ 60.0, 0.0, 0.0 } });

    try app.tickFixed();

    const calls_before = mock.step_calls;
    var ctx = app.makeSystemContext(0);
    if (typed) {
        try engine.system_params.runner(physics.physicsStepTypedSystem)(&ctx);
    } else {
        try physics.physicsStepSystem(&ctx);
    }

    var keys = mock.bodies.keyIterator();
    const body_id = keys.next().?.*;
    return .{
        .calls = mock.step_calls - calls_before,
        .last_dt = mock.last_dt,
        .pos_x = mock.getPose(body_id).?.pos[0],
    };
}

test "A02: the typed physics step drives the backend exactly as the raw step does" {
    const raw = try stepOnce(std.testing.allocator, false);
    const typed = try stepOnce(std.testing.allocator, true);

    try std.testing.expectEqual(raw.calls, typed.calls);
    try std.testing.expectEqual(@as(u32, 1), typed.calls);
    try std.testing.expectEqual(raw.last_dt, typed.last_dt);
    try std.testing.expectEqual(raw.pos_x, typed.pos_x);
    // Known output: velocity 60 for one step of 1/60 s, after the first tick already moved the body to x = 1.
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 60.0), typed.last_dt, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), typed.pos_x, 0.01);
}

fn boxCollider(half_x: f32) physics.Collider {
    return .{ .shape = .{ .box = .{ .half_x = half_x, .half_y = 0.5, .half_z = 0.5 } } };
}

fn spawnBoxBody(world: *engine.World, x: f32) !engine.EntityHandle {
    const e = try world.spawn();
    try world.set(e, LocalTransform3D, .{ .translation = .{ x, 2, 0 } });
    try world.set(e, physics.RigidBody, .{ .body_type = .dynamic });
    try world.set(e, physics.Collider, boxCollider(0.5));
    return e;
}

test "collider rebuild keeps disabled and sleeping state, pending forces and joints" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    mock.caps.sleeping = true;
    mock.caps.joints = true;
    mock.caps.multiple_colliders = false;
    var vtable = MockBackend.vtable().*;
    vtable.create_collider = null;
    vtable.destroy_collider = null;
    vtable.update_collider = null;

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();
    const svc = app.resources.get(physics.PhysicsService).?;
    svc.config.gravity = .{ 0, 0, 0 };
    try svc.registerBackend(701, &vtable, &mock);
    defer svc.unregisterBackend(701) catch {};
    const world = &app.world;

    const disabled = try spawnBoxBody(world, 0);
    try world.set(disabled, physics.BodyEnabled, .{ .enabled = false });
    const asleep = try spawnBoxBody(world, 10);
    try world.set(asleep, physics.Sleeping, .{ .sleeping = true });
    const asleep_untracked = try spawnBoxBody(world, 20);
    const pushed = try spawnBoxBody(world, 30);
    const partner = try spawnBoxBody(world, 40);
    const joint = try world.spawn();
    try world.set(joint, physics.Joint, .{ .body_a = pushed, .body_b = partner, .kind = .{ .hinge = .{} } });
    const broken_joint = try world.spawn();
    try world.set(broken_joint, physics.Joint, .{ .body_a = partner, .body_b = pushed, .kind = .{ .hinge = .{} } });
    for (0..3) |_| try app.tickFixed();
    try svc.sleepEntity(asleep_untracked);
    mock.joints.getPtr(svc.jointIdFor(broken_joint).?).?.broken = true;
    try std.testing.expect(!(try svc.getBodyState(disabled)).?.is_enabled);
    try std.testing.expect((try svc.isEntitySleeping(asleep)).?);

    // Queued before the rebuild that happens later in the same tick.
    try svc.applyForceInternal(svc.entity_to_body.get(pushed).?, .{ 600, 0, 0 }, .{ 0, 0, 0 });
    const old_ids = [_]u64{ svc.entity_to_body.get(disabled).?, svc.entity_to_body.get(pushed).? };
    for ([_]engine.EntityHandle{ disabled, asleep, asleep_untracked, pushed }) |e| {
        try world.set(e, physics.Collider, boxCollider(1.0));
    }
    try app.tickFixed();

    // The bodies really were rebuilt.
    try std.testing.expect(svc.entity_to_body.get(disabled).? != old_ids[0]);
    try std.testing.expect(svc.entity_to_body.get(pushed).? != old_ids[1]);

    try std.testing.expect(!(try svc.getBodyState(disabled)).?.is_enabled);
    try std.testing.expect((try svc.isEntitySleeping(asleep)).?);
    try std.testing.expect(world.getConst(asleep, physics.Sleeping).?.sleeping);
    try std.testing.expect((try svc.isEntitySleeping(asleep_untracked)).?);
    try std.testing.expect((try svc.getBodyState(pushed)).?.velocity.linear[0] > 1.0);

    // The joint is attached to the new body and its component names the live handle.
    const joint_state = mock.joints.get(svc.jointIdFor(joint).?).?;
    try std.testing.expectEqual(svc.entity_to_body.get(pushed).?, joint_state.body_a);
    try std.testing.expectEqual(svc.entity_to_body.get(partner).?, joint_state.body_b);
    try std.testing.expect(!try svc.isJointBroken(world.getConst(joint, physics.PhysicsJointHandle).?.*));

    // A broken joint is not brought back by a collider edit, only by an edit of the joint itself.
    for (0..3) |_| try app.tickFixed();
    try std.testing.expect(svc.jointIdFor(broken_joint) == null);
    try std.testing.expectEqual(@as(usize, 1), mock.joints.count());
    world.get(broken_joint, physics.Joint).?.body_a = partner;
    try world.set(broken_joint, physics.Joint, world.getConst(broken_joint, physics.Joint).?.*);
    try app.tickFixed();
    try std.testing.expect(svc.jointIdFor(broken_joint) != null);

    // The state can still be changed after a rebuild.
    try world.set(disabled, physics.BodyEnabled, .{ .enabled = true });
    try world.set(asleep, physics.Sleeping, .{ .sleeping = false });
    try app.tickFixed();
    try std.testing.expect((try svc.getBodyState(disabled)).?.is_enabled);
    try std.testing.expect(!(try svc.isEntitySleeping(asleep)).?);
}

test "collider rebuild retries a refused disable or sleep" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    mock.caps.sleeping = true;
    mock.caps.multiple_colliders = false;
    var vtable = MockBackend.vtable().*;
    vtable.create_collider = null;
    vtable.destroy_collider = null;
    vtable.update_collider = null;
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();
    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(701, &vtable, &mock);
    defer svc.unregisterBackend(701) catch {};

    const e = try spawnBoxBody(&app.world, 0);
    try app.world.set(e, physics.BodyEnabled, .{ .enabled = false });
    try app.world.set(e, physics.Sleeping, .{ .sleeping = true });
    for (0..3) |_| try app.tickFixed();

    mock.fail_next_set_body_enabled = true;
    mock.fail_next_sleep = true;
    try app.world.set(e, physics.Collider, boxCollider(1.0));
    for (0..2) |_| try app.tickFixed();
    try std.testing.expect(!mock.fail_next_set_body_enabled and !mock.fail_next_sleep);
    try std.testing.expect(!(try svc.getBodyState(e)).?.is_enabled);
    try std.testing.expect((try svc.isEntitySleeping(e)).?);
}

/// Floods the backend with contacts every fixed step and counts what consumers receive.
const EventFlood = struct {
    mock: *MockBackend,
    a: engine.EntityHandle,
    b: engine.EntityHandle,
    contacts_per_step: usize,
    tick_contacts: usize = 0,
    collisions: usize = 0,
    started: usize = 0,
    forces: usize = 0,
    game_events: usize = 0,

    fn beforeStep(ctx: *engine.SystemContext) !void {
        const self = ctx.resources.get(EventFlood).?;
        for (0..self.contacts_per_step) |_| {
            try self.mock.pending_events.append(self.mock.allocator, .{
                .entity_a = self.a,
                .entity_b = self.b,
                .phase = .started,
                .impulse = 1,
                .has_impulse = true,
            });
        }
    }

    fn afterStep(ctx: *engine.SystemContext) !void {
        ctx.resources.get(EventFlood).?.tick_contacts += ctx.resources.get(physics.PhysicsService).?.tickEvents().len;
    }

    fn postGameEvents(ctx: *engine.SystemContext) !void {
        for (0..100) |_| try ctx.events.post(.{ .name = "game.event", .payload = "" });
    }

    fn count(comptime field: []const u8) fn (?*anyopaque, engine.EventEnvelope) void {
        return struct {
            fn on(user_data: ?*anyopaque, _: engine.EventEnvelope) void {
                const self: *EventFlood = @ptrCast(@alignCast(user_data.?));
                @field(self, field) += 1;
            }
        }.on;
    }
};

test "a contact flood leaves room on the event bus and stays complete in tickEvents" {
    var mock = MockBackend.init(std.testing.allocator);
    defer mock.deinit();
    const fixed_dt = 1.0 / 64.0;
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = fixed_dt });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.addSystem(.{ .name = "test.flood", .stage = .fixed_update, .before_sets = &.{physics.SetPrepare.name}, .run = EventFlood.beforeStep });
    try app.addSystem(.{ .name = "test.read", .stage = .fixed_update, .sets = &.{physics.SetAfterStep.name}, .run = EventFlood.afterStep });
    try app.addSystem(.{ .name = "test.game", .stage = .update, .run = EventFlood.postGameEvents });
    try app.initialize();
    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(701, MockBackend.vtable(), &mock);
    defer svc.unregisterBackend(701) catch {};

    try app.resources.insert(EventFlood, .{
        .mock = &mock,
        .a = try app.world.spawn(),
        .b = try app.world.spawn(),
        .contacts_per_step = 300,
    });
    const flood = app.resources.get(EventFlood).?;
    _ = try app.events.subscribe(1, "physics.collision", EventFlood.count("collisions"), flood);
    _ = try app.events.subscribe(1, "physics.collision_started", EventFlood.count("started"), flood);
    _ = try app.events.subscribe(1, "physics.contact_force", EventFlood.count("forces"), flood);
    _ = try app.events.subscribe(1, "game.event", EventFlood.count("game_events"), flood);

    // Three fixed steps share one bus drain.
    try app.tick(3 * fixed_dt);
    try std.testing.expectEqual(@as(usize, 100), flood.game_events);
    try std.testing.expectEqual(@as(u64, 0), app.events.dropped_events);
    // Consumers that need every contact read the per-step buffer.
    try std.testing.expectEqual(@as(usize, 900), flood.tick_contacts);
    // Physics used half of the 1024 slots; each contact posts its three events or none, and the rest is counted.
    try std.testing.expectEqual(@as(usize, 512 / 3), flood.collisions);
    try std.testing.expectEqual(flood.collisions, flood.started);
    try std.testing.expectEqual(flood.collisions, flood.forces);
    try std.testing.expectEqual(@as(u64, 3 * (900 - 512 / 3)), svc.dropped_bus_events);

    // A sustained flood is logged once, and each frame gets its own budget.
    const logs = app.diagnostics.total_logs;
    try app.tick(fixed_dt);
    try std.testing.expectEqual(@as(usize, 2 * (512 / 3)), flood.collisions);
    try std.testing.expectEqual(logs, app.diagnostics.total_logs);

    // Below the budget nothing is dropped.
    const dropped = svc.dropped_bus_events;
    flood.contacts_per_step = 50;
    flood.collisions = 0;
    try app.tick(3 * fixed_dt);
    try std.testing.expectEqual(@as(usize, 150), flood.collisions);
    try std.testing.expectEqual(dropped, svc.dropped_bus_events);

    // The budget is configurable, and zero turns the bus events off.
    svc.config.max_bus_events = 30;
    flood.collisions = 0;
    try app.tick(fixed_dt);
    try std.testing.expectEqual(@as(usize, 10), flood.collisions);
    svc.config.max_bus_events = 0;
    try app.tick(fixed_dt);
    try std.testing.expectEqual(@as(usize, 10), flood.collisions);
    try std.testing.expectEqual(@as(usize, 50), svc.tickEvents().len);
}
