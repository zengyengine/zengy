//! Core Engine Unit & Integration Tests (`src/core/tests/core_tests.zig`).
//!
//! Validates:
//! - Phase 1: Headless `App` lifecycle, 1000-entity ECS simulation, generational handles,
//!   `Scheduler` topological ordering & cycle detection, `CommandBuffer`, and `EventBus`.
//! - Phase 2: `ServiceRegistry` capability/version/exclusivity resolution and `ModuleRegistry`
//!   topological ordering, rollback on init failure, and reverse teardown.
//! - Phase 4: `TypeRegistry` dynamic `ComponentSchema` registration and field reflection.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");

const Position = struct { x: f32 = 0, y: f32 = 0 };
const Velocity = struct { x: f32 = 0, y: f32 = 0 };
var shutdown_hook_count: std.atomic.Value(u32) = .init(0);
var app_callback_target: ?*engine.App = null;
var callback_shutdown_result: anyerror!void = {};
var callback_tick_result: anyerror!void = {};
const ShutdownHookComponent = struct {
    pub fn onDespawn(_: *engine.world.ComponentHookContext) void {
        _ = shutdown_hook_count.fetchAdd(1, .acq_rel);
    }
};

fn attemptAppTeardownFromSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    callback_shutdown_result = app_callback_target.?.tryShutdown();
    app_callback_target.?.shutdown();
    app_callback_target.?.deinit();
}

fn attemptNestedTickFromSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    callback_tick_result = app_callback_target.?.tick(0.0);
}

test "App refuses shutdown and deinit while a callback is executing" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    app_callback_target = &app;
    defer app_callback_target = null;
    const entity = try app.world.spawn();
    try app.addSystem(.{ .name = "test.teardown_during_update", .stage = .update, .run = attemptAppTeardownFromSystem });
    callback_shutdown_result = {};

    try app.tick(1.0 / 60.0);

    try testing.expectError(error.AppExecutionInProgress, callback_shutdown_result);
    try testing.expectEqual(engine.AppState.running, app.state);
    try testing.expect(app.world.isAlive(entity));
    try app.tryShutdown();
    try testing.expectEqual(engine.AppState.stopped, app.state);
}

fn attemptTeardownFromFrameEvent(_: ?*anyopaque, _: engine.EventEnvelope) void {
    callback_tick_result = app_callback_target.?.tick(0.0);
    callback_shutdown_result = app_callback_target.?.tryShutdown();
}

test "App execution boundary covers event dispatch after scheduler lanes finish" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    app_callback_target = &app;
    defer app_callback_target = null;
    try app.initialize();
    try app.tick(1.0 / 60.0);
    _ = try app.events.subscribe(1, "frame.end", attemptTeardownFromFrameEvent, null);
    try app.events.post(.{ .name = "frame.end", .payload = "" });
    try app.tick(1.0 / 60.0);
    try testing.expectError(error.AppExecutionInProgress, callback_tick_result);
    try testing.expectError(error.AppExecutionInProgress, callback_shutdown_result);
    try testing.expectEqual(engine.AppState.running, app.state);
    try app.tryShutdown();
}

test "App initialization boundary covers event dispatch after startup systems finish" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    app_callback_target = &app;
    defer app_callback_target = null;
    _ = try app.events.subscribe(1, "startup.end", attemptTeardownFromFrameEvent, null);
    try app.events.post(.{ .name = "startup.end", .payload = "" });
    try app.initialize();
    try testing.expectError(error.InvalidAppState, callback_tick_result);
    try testing.expectError(error.AppExecutionInProgress, callback_shutdown_result);
    try testing.expectEqual(engine.AppState.initialized, app.state);
    try app.tryShutdown();
}

test "App rejects invalid, unrepresentable, and nested ticks before changing clocks" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(engine.Time, .{});
    const time = app.resources.get(engine.Time).?;
    try testing.expectError(error.InvalidDeltaTime, app.tick(-1.0));
    try testing.expectError(error.InvalidDeltaTime, app.tick(std.math.nan(f64)));
    try testing.expectError(error.InvalidDeltaTime, app.tick(std.math.inf(f64)));
    try testing.expectError(error.InvalidDeltaTime, app.tick(18_446_744_073.0));
    try testing.expectEqual(engine.AppState.created, app.state);
    try testing.expectEqual(@as(u64, 0), time.frame_count);

    app_callback_target = &app;
    defer app_callback_target = null;
    try app.addSystem(.{ .name = "test.nested_tick", .stage = .update, .run = attemptNestedTickFromSystem });
    callback_tick_result = {};
    try app.tick(1.0 / 60.0);
    try testing.expectError(error.ReentrantScheduleRun, callback_tick_result);
    try testing.expectEqual(@as(u64, 1), time.frame_count);
}

test "destroyEntities removes pool rows and invalidates old handles" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();

    const old = try world.spawn();
    try world.set(old, Position, .{ .x = 3 });
    world.destroyEntities();
    try testing.expect(!world.isAlive(old));

    var query = try world.query(.{ .read = .{Position} });
    defer query.deinit();
    try testing.expect(query.next() == null);
    query.deinit();

    const replacement = try world.spawn();
    try testing.expect(replacement.index == old.index);
    try testing.expect(replacement.generation != old.generation);
    try world.set(replacement, Position, .{ .x = 7 });
    var replacement_query = try world.query(.{ .read = .{Position} });
    defer replacement_query.deinit();
    const row = replacement_query.next() orelse return error.TestExpectedEqual;
    try testing.expectEqual(replacement, row.entity);
    try testing.expect(replacement_query.next() == null);
}

test "World rebuilds reusable entity slots after allocation-free destruction fallback" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var world = engine.World.init(failing.allocator(), .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const original = try world.spawn();
    try world.set(original, Position, .{ .x = 4 });

    failing.fail_index = failing.alloc_index;
    world.destroyEntities();
    try testing.expect(!world.isAlive(original));

    failing.fail_index = std.math.maxInt(usize);
    const reused = try world.spawn();
    try testing.expectEqual(original.index, reused.index);
    try testing.expect(reused.generation != original.generation);
}

test "App.run and App.shutdown execute component hooks before stopping" {
    shutdown_hook_count.store(0, .release);
    var ran = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer ran.deinit();
    const run_entity = try ran.world.spawn();
    try ran.world.set(run_entity, ShutdownHookComponent, .{});
    try ran.run();
    try testing.expectEqual(@as(u32, 1), shutdown_hook_count.load(.acquire));
    try testing.expect(!ran.world.isAlive(run_entity));

    var stopped = engine.App.init(testing.allocator, .{});
    defer stopped.deinit();
    try stopped.initialize();
    const shutdown_entity = try stopped.world.spawn();
    try stopped.world.set(shutdown_entity, ShutdownHookComponent, .{});
    stopped.shutdown();
    try testing.expectEqual(@as(u32, 2), shutdown_hook_count.load(.acquire));
    try testing.expect(!stopped.world.isAlive(shutdown_entity));
}

fn moveSystem(ctx: *engine.SystemContext) !void {
    const dt = ctx.fixedDeltaSeconds();
    var q = try ctx.query(.{ .write = .{Position}, .read = .{Velocity} });
    defer q.deinit();

    while (q.next()) |row| {
        const p = row.write(Position);
        const v = row.read(Velocity);
        p.x += v.x * dt;
        p.y += v.y * dt;
    }
}

fn pluginOverrideOriginal(_: *engine.SystemContext) !void {}
fn pluginOverrideReplacement(_: *engine.SystemContext) !void {}
fn pluginOverrideFramework(_: *engine.SystemContext) !void {}
var disabled_system_run_count: std.atomic.Value(u32) = .init(0);
var dependent_system_run_count: std.atomic.Value(u32) = .init(0);

fn countDisabledSystem(_: *engine.SystemContext) !void {
    _ = disabled_system_run_count.fetchAdd(1, .acq_rel);
}

fn countDependentSystem(_: *engine.SystemContext) !void {
    _ = dependent_system_run_count.fetchAdd(1, .acq_rel);
}

test "callback overrides queued before initialization apply after plugin builds" {
    const SystemPlugin = struct {
        pub const id = "tests.queued_system_plugin";
        pub fn build(app: *engine.App) !void {
            try app.addSystem(.{ .name = "queued.system", .run = pluginOverrideOriginal, .writes = &.{"kept"} });
            try app.replaceSystemCallback("queued.system", pluginOverrideFramework);
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(SystemPlugin);
    try app.replaceSystemCallback("queued.system", pluginOverrideReplacement);
    try app.initialize();
    const stored = app.scheduler.stages[@backingInt(engine.Stage.update)].items[0];
    try testing.expect(stored.run == pluginOverrideReplacement);
    try testing.expectEqualStrings("kept", stored.writes[0]);
}

test "full system descriptors can be replaced before initialization" {
    const SystemPlugin = struct {
        pub const id = "tests.full_descriptor_replacement_plugin";
        pub fn build(app: *engine.App) !void {
            try app.addSystem(.{
                .name = "descriptor.system",
                .run = pluginOverrideOriginal,
                .writes = &.{"original"},
            });
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(SystemPlugin);
    try app.replaceSystem(.{
        .name = "descriptor.system",
        .run = pluginOverrideReplacement,
        .writes = &.{"replacement"},
        .thread_affinity = .worker,
    });
    try app.initialize();
    const stage = &app.scheduler.stages[@backingInt(engine.Stage.update)];
    try testing.expectEqual(@as(usize, 1), stage.items.len);
    try testing.expect(stage.items[0].run == pluginOverrideReplacement);
    try testing.expectEqualStrings("replacement", stage.items[0].writes[0]);
    try testing.expectEqual(@as(@TypeOf(stage.items[0].thread_affinity), .worker), stage.items[0].thread_affinity);
}

var invalid_override_stop_count: u32 = 0;

test "invalid pending override stops every module built before the error" {
    const Provider = struct {
        pub const id = "tests.invalid_override_teardown_provider";
        pub fn build(app: *engine.App) !void {
            try app.addSystem(.{ .name = "valid.system", .run = pluginOverrideOriginal });
        }
        pub fn stop(_: *engine.App) void {
            invalid_override_stop_count += 1;
        }
    };

    invalid_override_stop_count = 0;
    {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try app.addPlugin(Provider);
        try app.replaceSystemCallback("misspelled.system", pluginOverrideReplacement);
        try testing.expectError(error.UnknownSystem, app.initialize());
        try testing.expectEqual(@as(u32, 1), invalid_override_stop_count);
        try testing.expectEqual(engine.AppState.stopped, app.state);
    }
    try testing.expectEqual(@as(u32, 1), invalid_override_stop_count);
}

test "initialization rejects reentrant initialize and tick calls from build hooks" {
    const ReentrantPlugin = struct {
        pub const id = "tests.reentrant_initialization_plugin";
        pub fn build(app: *engine.App) !void {
            try testing.expectError(error.InitializationInProgress, app.initialize());
            try testing.expectError(error.InvalidAppState, app.tick(1.0 / 60.0));
            try app.addSystem(.{ .name = "registered.during.build", .run = pluginOverrideOriginal });
        }
    };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(ReentrantPlugin);
    try app.initialize();
    try testing.expect(app.scheduler.hasSystem("registered.during.build"));
}

test "systems registered during plugin start are rejected" {
    const InvalidStartPlugin = struct {
        pub const id = "tests.system_registration_during_start";
        pub fn build(_: *engine.App) !void {}
        pub fn start(app: *engine.App) !void {
            try app.addSystem(.{ .name = "too.late", .run = pluginOverrideOriginal });
        }
    };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(InvalidStartPlugin);
    try testing.expectError(error.SystemRegistrationClosed, app.initialize());
    try testing.expect(!app.scheduler.hasSystem("too.late"));
}

test "system overrides requested during plugin start are rejected" {
    const OverrideAtStartPlugin = struct {
        pub const id = "tests.system_override_during_start";
        pub fn build(app: *engine.App) !void {
            try app.addSystem(.{ .name = "already.built", .run = pluginOverrideOriginal });
        }
        pub fn start(app: *engine.App) !void {
            try testing.expectError(
                error.SystemRegistrationClosed,
                app.replaceSystemCallback("already.built", pluginOverrideReplacement),
            );
        }
    };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(OverrideAtStartPlugin);
    try app.initialize();
    const stage = &app.scheduler.stages[@backingInt(engine.Stage.update)];
    try testing.expect(stage.items[0].run == pluginOverrideOriginal);
}

test "plugin frameworks conflict on a shared system and game overrides take precedence" {
    const Provider = struct {
        pub const id = "tests.override_conflict_provider";
        pub fn build(app: *engine.App) !void {
            try app.addSystem(.{ .name = "shared.framework.system", .run = pluginOverrideOriginal });
        }
    };
    const FrameworkA = struct {
        pub const id = "tests.override_conflict_framework_a";
        pub const dependencies = .{Provider};
        pub fn build(app: *engine.App) !void {
            try app.replaceSystem(.{
                .name = "shared.framework.system",
                .run = pluginOverrideFramework,
                .exclusive = true,
            });
        }
    };
    const FrameworkB = struct {
        pub const id = "tests.override_conflict_framework_b";
        pub const dependencies = .{Provider};
        pub fn build(app: *engine.App) !void {
            try app.replaceSystem(.{
                .name = "shared.framework.system",
                .run = pluginOverrideReplacement,
                .exclusive = false,
            });
        }
    };

    var conflicted = engine.App.init(testing.allocator, .{});
    defer conflicted.deinit();
    try conflicted.addPlugin(FrameworkA);
    try conflicted.addPlugin(FrameworkB);
    try testing.expectError(error.SystemOverrideConflict, conflicted.initialize());

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(FrameworkA);
    try app.replaceSystemCallback("shared.framework.system", pluginOverrideReplacement);
    try app.initialize();
    const stage = &app.scheduler.stages[@backingInt(engine.Stage.update)];
    try testing.expect(stage.items[0].run == pluginOverrideReplacement);
}

var cleanup_registration_rejected = false;

fn cleanupNoop(_: *anyopaque, _: u64) void {}

fn registerCleanupDuringCleanup(context: *anyopaque, _: u64) void {
    const app: *engine.App = @ptrCast(@alignCast(context));
    app.registerPluginCleanup(context, cleanupNoop) catch |err| {
        cleanup_registration_rejected = err == error.PluginRegistrationClosed;
    };
}

test {
    _ = @import("app_lifecycle_audit_tests.zig");
}

test "cleanup callbacks cannot append new cleanup work during teardown" {
    const CleanupPlugin = struct {
        pub const id = "tests.cleanup_registration_closed_plugin";
        pub fn build(app: *engine.App) !void {
            try app.registerPluginCleanup(@ptrCast(app), registerCleanupDuringCleanup);
        }
    };
    cleanup_registration_rejected = false;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(CleanupPlugin);
    try app.initialize();
    app.shutdown();
    try testing.expect(cleanup_registration_rejected);
    try testing.expectEqual(@as(usize, 0), app.plugin_cleanups.items.len);
}

test "systems can be disabled before their plugin builds them" {
    const DisablePlugin = struct {
        pub const id = "tests.pending_system_disable_plugin";
        pub fn build(app: *engine.App) !void {
            try app.addSystem(.{ .name = "disabled.later", .stage = .fixed_update, .run = countDisabledSystem });
            try app.addSystem(.{ .name = "runs.after.disabled", .stage = .fixed_update, .run = countDependentSystem, .after = &.{"disabled.later"} });
        }
    };
    disabled_system_run_count.store(0, .release);
    dependent_system_run_count.store(0, .release);
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(DisablePlugin);
    try testing.expect(try app.disableSystem("disabled.later"));
    try app.initialize();
    try testing.expect(app.scheduler.hasSystem("disabled.later"));
    try testing.expectEqual(@as(?bool, false), app.scheduler.isSystemEnabled("disabled.later"));
    try app.tickFixed();
    try testing.expectEqual(@as(u32, 0), disabled_system_run_count.load(.acquire));
    try testing.expectEqual(@as(u32, 1), dependent_system_run_count.load(.acquire));
}

test "removing a system deletes its scheduling node and exposes broken dependencies" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addSystem(.{ .name = "removed.anchor", .run = pluginOverrideOriginal });
    try app.addSystem(.{ .name = "removed.dependent", .run = pluginOverrideReplacement, .after = &.{"removed.anchor"} });
    try testing.expect(try app.removeSystem("removed.anchor"));
    try testing.expectError(error.UnknownSystemDependency, app.initialize());
}

test "failed initialization restores the enabled state of overridden systems" {
    const StartFailurePlugin = struct {
        pub const id = "tests.enabled_system_rollback_plugin";
        pub fn build(_: *engine.App) !void {}
        pub fn start(_: *engine.App) !void {
            return error.StartFailure;
        }
    };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addSystem(.{ .name = "rollback.enabled.system", .run = pluginOverrideOriginal });
    try app.addPlugin(StartFailurePlugin);
    try testing.expect(try app.disableSystem("rollback.enabled.system"));
    try testing.expectError(error.StartFailure, app.initialize());
    try testing.expectEqual(@as(?bool, true), app.scheduler.isSystemEnabled("rollback.enabled.system"));
}

test "Phase 1: Headless App with 1000 entities and movement system" {
    var app = engine.App.init(testing.allocator, .{
        .fixed_dt = 1.0 / 60.0,
        .max_frames = 5,
    });
    defer app.deinit();

    _ = try app.registerComponent(Position);
    _ = try app.registerComponent(Velocity);
    try app.addSystem(.{ .name = "move", .stage = .fixed_update, .run = moveSystem });

    var entities: [1000]engine.EntityHandle = undefined;
    for (0..1000) |i| {
        const e = try app.world.spawn();
        entities[i] = e;
        try app.world.set(e, Position, .{ .x = 0, .y = 0 });
        try app.world.set(e, Velocity, .{ .x = 60.0, .y = 120.0 });
    }

    for (0..5) |_| try app.tick(1.0 / 60.0);

    try testing.expectEqual(engine.AppState.running, app.state);
    try testing.expectEqual(@as(u64, 5), app.diagnostics.frame_count);

    const p0 = app.world.getConst(entities[0], Position).?;
    try testing.expectApproxEqAbs(@as(f32, 5.0), p0.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 10.0), p0.y, 0.01);
    app.shutdown();
    try testing.expectEqual(@as(usize, 0), app.world.entity_count);
    try testing.expectEqual(engine.AppState.stopped, app.state);
}

test "Phase 1: EntityHandle generational invalidation" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();

    const e1 = try world.spawn();
    try world.set(e1, Position, .{ .x = 42, .y = 99 });
    try testing.expect(world.isAlive(e1));

    try testing.expect(try world.despawn(e1));
    try testing.expect(!world.isAlive(e1));
    try testing.expect(world.get(e1, Position) == null);

    const e2 = try world.spawn();
    try testing.expectEqual(e1.index, e2.index);
    try testing.expect(e1.generation != e2.generation);
    try testing.expect(world.isAlive(e2));
    try testing.expect(!world.isAlive(e1));
}

test "Phase 1: Scheduler topological ordering and cycle detection" {
    const Tracker = struct {
        var order: [3]u8 = .{ 0, 0, 0 };
        var idx: usize = 0;

        fn sysA(_: *engine.SystemContext) !void {
            order[idx] = 'A';
            idx += 1;
        }
        fn sysB(_: *engine.SystemContext) !void {
            order[idx] = 'B';
            idx += 1;
        }
        fn sysC(_: *engine.SystemContext) !void {
            order[idx] = 'C';
            idx += 1;
        }
    };
    Tracker.idx = 0;

    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();

    // Insert in reverse order, enforce A -> B -> C via before/after
    try app.addSystem(.{ .name = "C", .stage = .update, .run = Tracker.sysC, .after = &.{"B"} });
    try app.addSystem(.{ .name = "B", .stage = .update, .run = Tracker.sysB, .after = &.{"A"} });
    try app.addSystem(.{ .name = "A", .stage = .update, .run = Tracker.sysA });

    try app.run();
    try testing.expectEqualStrings("ABC", &Tracker.order);

    // Cycle detection
    var sched = engine.scheduler.Scheduler.init(testing.allocator);
    defer sched.deinit();
    try sched.addSystem(.{ .name = "X", .stage = .update, .run = Tracker.sysA, .after = &.{"Y"} });
    try sched.addSystem(.{ .name = "Y", .stage = .update, .run = Tracker.sysB, .after = &.{"X"} });
    try testing.expectError(error.DependencyCycle, sched.buildStageSchedule(.update));
}

test "Phase 1: CommandBuffer deferred barrier and EventBus bounded queue + owner unsubscribe" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var events = engine.EventBus.init(testing.allocator, 2, .drop_oldest);
    defer events.deinit();
    var cmds = engine.CommandBuffer.init(testing.allocator);
    defer cmds.deinit();

    const Counter = struct {
        count: usize = 0,
        fn onEvent(raw: ?*anyopaque, _: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.count += 1;
        }
    };
    var c1 = Counter{};
    var c2 = Counter{};

    _ = try events.subscribe(101, "ping", Counter.onEvent, &c1);
    _ = try events.subscribe(202, "ping", Counter.onEvent, &c2);

    const e = try world.spawn();
    try cmds.set(e, Position, .{ .x = 7, .y = 8 });
    try cmds.emit(.{ .name = "ping", .payload = "1" });
    try cmds.emit(.{ .name = "ping", .payload = "2" });
    try cmds.emit(.{ .name = "ping", .payload = "3" }); // overflows cap=2, drops oldest

    try testing.expect(!world.has(e, Position));
    try cmds.apply(&world, &events);
    try testing.expect(world.has(e, Position));
    try testing.expectEqual(@as(u64, 1), events.dropped_events);

    _ = events.drain();
    try testing.expectEqual(@as(usize, 2), c1.count);
    try testing.expectEqual(@as(usize, 2), c2.count);

    // Owner 101 unloads: only c2 receives future events
    try testing.expectEqual(@as(usize, 1), events.unsubscribeByOwner(101));
    try events.post(.{ .name = "ping", .payload = "4" });
    _ = events.drain();
    try testing.expectEqual(@as(usize, 2), c1.count);
    try testing.expectEqual(@as(usize, 3), c2.count);
}

test "Phase 2: ServiceRegistry resolution, version mismatch, and ambiguous exclusive provider" {
    var reg = engine.ServiceRegistry.init(testing.allocator);
    defer reg.deinit();

    var dummy_a: u32 = 1;
    var dummy_b: u32 = 2;

    try testing.expectError(error.ProviderNotFound, reg.getService("engine.graphics.device", 1));

    try reg.register(.{
        .capability = "engine.graphics.device",
        .major_version = 1,
        .provider_id = "provider.a",
        .exclusive = true,
        .api_ptr = &dummy_a,
        .api_size = @sizeOf(u32),
    });

    try testing.expectError(error.VersionMismatch, reg.getService("engine.graphics.device", 2));

    const resolved = try reg.getService("engine.graphics.device", 1);
    try testing.expectEqualStrings("provider.a", resolved.provider_id);

    // Second exclusive provider causes AmbiguousProvider until explicitly selected
    try reg.register(.{
        .capability = "engine.graphics.device",
        .major_version = 1,
        .provider_id = "provider.b",
        .exclusive = true,
        .api_ptr = &dummy_b,
        .api_size = @sizeOf(u32),
    });
    try testing.expectError(error.AmbiguousProvider, reg.getService("engine.graphics.device", 1));

    try reg.selectProvider("engine.graphics.device", 1, "provider.b");
    const picked = try reg.getService("engine.graphics.device", 1);
    try testing.expectEqualStrings("provider.b", picked.provider_id);
}

test "Phase 2: ModuleRegistry topological order, rollback, and reverse teardown" {
    const Trace = struct {
        var events: [16]u8 = undefined;
        var len: usize = 0;

        fn push(ch: u8) void {
            events[len] = ch;
            len += 1;
        }
        fn slice() []const u8 {
            return events[0..len];
        }
    };

    const ModA = struct {
        fn build(_: *anyopaque) !void {
            Trace.push('A');
        }
        fn stop(_: *anyopaque) void {
            Trace.push('a');
        }
    };
    const ModB = struct {
        fn build(_: *anyopaque) !void {
            Trace.push('B');
        }
        fn stop(_: *anyopaque) void {
            Trace.push('b');
        }
    };
    const ModFail = struct {
        const PartialResource = struct {
            pub fn deinit(_: *@This()) void {
                Trace.push('D');
            }
        };

        fn build(raw_app: *anyopaque) !void {
            const app: *engine.App = @ptrCast(@alignCast(raw_app));
            try app.resources.insert(PartialResource, .{});
            try app.addSystem(.{ .name = "failing.partial", .stage = .update, .run = noopSystem });
            Trace.push('F');
            return error.SimulatedInitFailure;
        }

        fn rollback(raw_app: *anyopaque) void {
            const app: *engine.App = @ptrCast(@alignCast(raw_app));
            _ = app.resources.remove(PartialResource);
            Trace.push('f');
        }
    };

    // Topological order independent of insertion order + reverse teardown
    Trace.len = 0;
    {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();

        try app.registerModule(.{
            .descriptor = .{
                .id = "consumer.b",
                .version = "0.1.0",
                .required_capabilities = &.{"cap.a"},
            },
            .build = ModB.build,
            .stop = ModB.stop,
        });
        try app.registerModule(.{
            .descriptor = .{
                .id = "provider.a",
                .version = "0.1.0",
                .provides_capabilities = &.{"cap.a"},
            },
            .build = ModA.build,
            .stop = ModA.stop,
        });

        try app.initialize();
        try testing.expectEqualStrings("AB", Trace.slice());
        app.shutdown();
        try testing.expectEqualStrings("ABba", Trace.slice());
    }

    // Rollback on build failure
    Trace.len = 0;
    {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();

        try app.registerModule(.{
            .descriptor = .{
                .id = "provider.a",
                .version = "0.1.0",
                .provides_capabilities = &.{"cap.a"},
            },
            .build = ModA.build,
            .stop = ModA.stop,
        });
        try app.registerModule(.{
            .descriptor = .{
                .id = "failing.mod",
                .version = "0.1.0",
                .required_capabilities = &.{"cap.a"},
            },
            .build = ModFail.build,
            .rollback = ModFail.rollback,
        });

        try testing.expectError(error.SimulatedInitFailure, app.initialize());
        try testing.expectEqualStrings("AFDfa", Trace.slice());
        try testing.expect(!app.resources.contains(ModFail.PartialResource));
        try testing.expectEqual(@as(usize, 0), app.scheduler.stages[@backingInt(engine.Stage.update)].items.len);
        try testing.expectEqual(engine.module_registry.ModuleLifecycleState.stopped, app.modules.getState("provider.a").?);
        try testing.expectEqual(engine.module_registry.ModuleLifecycleState.failed, app.modules.getState("failing.mod").?);
    }

    // A failed first build is also stopped even though there are no earlier modules to roll back.
    Trace.len = 0;
    {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try app.registerModule(.{
            .descriptor = .{ .id = "failing.first", .version = "0.1.0" },
            .build = ModFail.build,
            .rollback = ModFail.rollback,
        });
        try testing.expectError(error.SimulatedInitFailure, app.initialize());
        try testing.expectEqualStrings("FDf", Trace.slice());
        try testing.expect(!app.resources.contains(ModFail.PartialResource));
    }
}

test "App destroys entities before module rollback and startup-failure teardown" {
    const Trace = struct {
        var hook_count: u32 = 0;
        events: [8]u8 = undefined,
        len: usize = 0,
        fn push(self: *@This(), event: u8) void {
            self.events[self.len] = event;
            self.len += 1;
        }
        fn expect(self: *@This(), expected: []const u8) !void {
            try testing.expectEqualSlices(u8, expected, self.events[0..self.len]);
        }
    };
    const Component = struct {
        pub fn onDespawn(_: *engine.world.ComponentHookContext) void {
            Trace.hook_count += 1;
        }
    };
    const seedEntity = struct {
        fn run(app: *engine.App) !void {
            const entity = try app.world.spawn();
            try app.world.set(entity, Component, .{});
        }
    }.run;
    const StartupFailure = struct {
        fn run(_: *engine.SystemContext) !void {
            return error.StartupFailed;
        }
    };

    // A build failure invokes the failing module's rollback only after entity hooks.
    {
        Trace.hook_count = 0;
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try app.resources.insert(Trace, .{});
        const FailingBuild = struct {
            fn build(raw: *anyopaque) !void {
                const app_ptr: *engine.App = @ptrCast(@alignCast(raw));
                try seedEntity(app_ptr);
                return error.BuildFailed;
            }
            fn rollback(raw: *anyopaque) void {
                const app_ptr: *engine.App = @ptrCast(@alignCast(raw));
                const trace_ptr = app_ptr.resources.get(Trace).?;
                trace_ptr.push(if (Trace.hook_count > 0) 'H' else '!');
                trace_ptr.push('R');
            }
        };
        try app.registerModule(.{ .descriptor = .{ .id = "failing.build", .version = "1" }, .build = FailingBuild.build, .rollback = FailingBuild.rollback });
        try testing.expectError(error.BuildFailed, app.initialize());
        try app.resources.get(Trace).?.expect("HR");
    }

    // A start failure invokes module stop only after entity hooks.
    {
        Trace.hook_count = 0;
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try app.resources.insert(Trace, .{});
        const FailingStart = struct {
            fn build(raw: *anyopaque) !void {
                const app_ptr: *engine.App = @ptrCast(@alignCast(raw));
                try seedEntity(app_ptr);
            }
            fn start(_: *anyopaque) !void {
                return error.StartFailed;
            }
            fn stop(raw: *anyopaque) void {
                const app_ptr: *engine.App = @ptrCast(@alignCast(raw));
                const trace_ptr = app_ptr.resources.get(Trace).?;
                trace_ptr.push(if (Trace.hook_count > 0) 'H' else '!');
                trace_ptr.push('S');
            }
        };
        try app.registerModule(.{ .descriptor = .{ .id = "failing.start", .version = "1" }, .build = FailingStart.build, .start = FailingStart.start, .stop = FailingStart.stop });
        try testing.expectError(error.StartFailed, app.initialize());
        try app.resources.get(Trace).?.expect("HS");
    }

    // A startup stage failure runs App's errdefers before stopping started modules.
    {
        Trace.hook_count = 0;
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try app.resources.insert(Trace, .{});
        const Started = struct {
            fn build(raw: *anyopaque) !void {
                const app_ptr: *engine.App = @ptrCast(@alignCast(raw));
                try seedEntity(app_ptr);
            }
            fn stop(raw: *anyopaque) void {
                const app_ptr: *engine.App = @ptrCast(@alignCast(raw));
                const trace_ptr = app_ptr.resources.get(Trace).?;
                trace_ptr.push(if (Trace.hook_count > 0) 'H' else '!');
                trace_ptr.push('S');
            }
        };
        try app.registerModule(.{ .descriptor = .{ .id = "started", .version = "1" }, .build = Started.build, .stop = Started.stop });
        try app.addSystem(.{ .name = "fail.startup", .stage = .startup, .run = StartupFailure.run });
        try testing.expectError(error.StartupFailed, app.initialize());
        try app.resources.get(Trace).?.expect("HS");
    }
}

test "static plugins use stable IDs, typed config, idempotent registration, and ModuleRegistry lifecycle" {
    const DifferentTypeSameId = struct {
        pub const id = "tests.configured_plugin";
        pub fn build(_: *engine.App) !void {}
    };
    const ConfiguredPlugin = struct {
        pub const id = "tests.configured_plugin";
        pub const Config = struct {
            value: u32 = 0,
            pub fn eql(a: @This(), b: @This()) bool {
                return a.value == b.value;
            }
        };
        var built_value: u32 = 0;

        pub fn build(_: *engine.App, config: Config) !void {
            built_value = config.value;
        }
        pub fn stop(_: *engine.App) void {
            built_value = 0;
        }
    };

    ConfiguredPlugin.built_value = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPluginWithConfig(ConfiguredPlugin, ConfiguredPlugin.Config{ .value = 17 });
    try app.addPluginWithConfig(ConfiguredPlugin, ConfiguredPlugin.Config{ .value = 17 });
    try testing.expect(app.hasPlugin(ConfiguredPlugin));
    try testing.expect(!app.hasPlugin(DifferentTypeSameId));
    try testing.expect(!app.isPluginActive(ConfiguredPlugin));
    try testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.pluginState(ConfiguredPlugin.id).?);
    try testing.expectError(error.PluginConfigurationConflict, app.addPluginWithConfig(ConfiguredPlugin, ConfiguredPlugin.Config{ .value = 18 }));

    try app.initialize();
    try testing.expectEqual(@as(u32, 17), ConfiguredPlugin.built_value);
    try testing.expectEqual(engine.module_registry.ModuleLifecycleState.started, app.pluginState(ConfiguredPlugin.id).?);
    try testing.expect(app.isPluginActive(ConfiguredPlugin));
    app.shutdown();
    try testing.expectEqual(@as(u32, 0), ConfiguredPlugin.built_value);
    try testing.expect(app.hasPlugin(ConfiguredPlugin));
    try testing.expect(!app.isPluginActive(ConfiguredPlugin));
    try testing.expect(!app.resources.contains(ConfiguredPlugin.Config));
}

test "declared plugin capabilities participate in module resolution" {
    const Consumer = struct {
        pub const id = "tests.plugin_declared_capability_consumer";
        pub const required_capabilities = &.{"custom.render.pipeline/2"};
        pub fn build(_: *engine.App) !void {}
    };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(Consumer);
    try testing.expectError(error.MissingRequiredCapability, app.initialize());
}

var capability_lifecycle_order: [4]u8 = undefined;
var capability_lifecycle_count: usize = 0;

fn recordCapabilityLifecycle(tag: u8) void {
    capability_lifecycle_order[capability_lifecycle_count] = tag;
    capability_lifecycle_count += 1;
}

fn graphicsProviderBuild(_: *anyopaque) anyerror!void {
    recordCapabilityLifecycle('P');
}

fn graphicsProviderStop(_: *anyopaque) void {
    recordCapabilityLifecycle('p');
}

test "plugin capability orders provider build and reverse shutdown" {
    const GraphicsConsumer = struct {
        pub const id = "tests.graphics_capability_consumer";
        pub const required_capabilities = &.{"engine.test.graphics/1"};
        pub fn build(_: *engine.App) !void {
            recordCapabilityLifecycle('C');
        }
        pub fn stop(_: *engine.App) void {
            recordCapabilityLifecycle('c');
        }
    };

    capability_lifecycle_count = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(GraphicsConsumer);
    try app.registerModule(.{
        .descriptor = .{
            .id = "tests.graphics_capability_provider",
            .version = "1.0.0",
            .provides_capabilities = &.{"engine.test.graphics/1"},
        },
        .build = graphicsProviderBuild,
        .stop = graphicsProviderStop,
    });
    try app.initialize();
    try testing.expectEqual(@as(usize, 2), capability_lifecycle_count);
    try testing.expectEqualSlices(u8, "PC", capability_lifecycle_order[0..2]);

    app.shutdown();
    try testing.expectEqual(@as(usize, 4), capability_lifecycle_count);
    try testing.expectEqualSlices(u8, "PCcp", capability_lifecycle_order[0..4]);
}

test "plugin cannot require a capability it provides itself" {
    const SelfDependent = struct {
        pub const id = "tests.self_dependent_plugin";
        pub const required_capabilities = &.{"zengy.plugin/tests.self_dependent_plugin"};
        pub fn build(_: *engine.App) !void {}
    };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(SelfDependent);
    try testing.expectError(error.SelfDependency, app.initialize());
}

test "static plugin config is released when build fails without a custom rollback hook" {
    const FailingConfiguredPlugin = struct {
        pub const id = "tests.failing_configured_plugin";
        pub const Config = struct {
            value: u32 = 1,
            pub fn eql(a: @This(), b: @This()) bool {
                return a.value == b.value;
            }
        };
        pub fn build(_: *engine.App, _: Config) !void {
            return error.PluginBuildFailed;
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPluginWithConfig(FailingConfiguredPlugin, .{ .value = 42 });
    try testing.expectEqual(@as(usize, 2), app.resources.entries.count());
    try testing.expectError(error.PluginBuildFailed, app.initialize());
    try testing.expectEqual(@as(usize, 1), app.resources.entries.count());
    try testing.expect(app.hasPlugin(FailingConfiguredPlugin));
    try testing.expect(!app.resources.contains(FailingConfiguredPlugin.Config));
}

test "static plugin dependencies are composed and ordered through ModuleRegistry" {
    const Dependency = struct {
        pub const id = "tests.plugin_dependency";
        pub fn build(_: *engine.App) !void {}
    };
    const Framework = struct {
        pub const id = "tests.plugin_framework";
        pub const dependencies = .{Dependency};
        pub fn build(_: *engine.App) !void {}
    };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(Framework);
    try testing.expect(app.hasPlugin(Dependency));
    try app.initialize();
    try testing.expectEqual(engine.module_registry.ModuleLifecycleState.started, app.pluginState(Dependency.id).?);
    try testing.expectEqual(engine.module_registry.ModuleLifecycleState.started, app.pluginState(Framework.id).?);
}

test "static plugin dependencies report a missing required provider" {
    const Dependency = struct {
        pub const id = "tests.plugin_missing_dependency";
        pub fn build(_: *engine.App) !void {}
    };
    const Consumer = struct {
        pub const id = "tests.plugin_missing_dependency_consumer";
        pub const dependencies = .{Dependency};
        pub fn build(_: *engine.App) !void {}
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(Consumer);
    try testing.expect(app.hasPlugin(Dependency));

    // Simulate a corrupted/preflight-edited composition to assert the typed edge is required.
    try testing.expect(app.modules.unregisterDiscovered(Dependency.id));
    try testing.expectError(error.MissingRequiredCapability, app.initialize());
}

test "static plugin dependency cycles are rejected by ModuleRegistry" {
    const PluginB = struct {
        pub const id = "tests.plugin_cycle_b";
        pub fn build(_: *engine.App) !void {}
    };
    const PluginA = struct {
        pub const id = "tests.plugin_cycle_a";
        pub const dependencies = .{PluginB};
        pub fn build(_: *engine.App) !void {}
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(PluginA);
    try testing.expect(app.hasPlugin(PluginB));

    // Replace the auto-composed provider with a module that depends back on PluginA,
    // creating a cycle through PluginA's typed dependency capability.
    try testing.expect(app.modules.unregisterDiscovered(PluginB.id));
    try app.registerModule(.{
        .descriptor = .{
            .id = "tests.plugin_cycle_bridge",
            .version = "0.1.0",
            .provides_capabilities = &.{"zengy.plugin/" ++ PluginB.id},
            .required_capabilities = &.{"zengy.plugin/" ++ PluginA.id},
        },
        .build = struct {
            fn run(_: *anyopaque) anyerror!void {}
        }.run,
    });
    try testing.expectError(error.DependencyCycle, app.initialize());
}

test "plugin frameworks share configured dependencies without overwriting configuration" {
    const SharedDependency = struct {
        pub const id = "tests.shared_configured_dependency";
        pub const Config = struct {
            value: u32 = 5,
            pub fn eql(a: @This(), b: @This()) bool {
                return a.value == b.value;
            }
        };
        var built_value: u32 = 0;
        pub fn build(_: *engine.App, config: Config) !void {
            built_value = config.value;
        }
    };
    const FrameworkA = struct {
        pub const id = "tests.framework_a";
        pub const dependencies = .{SharedDependency};
        pub fn build(_: *engine.App) !void {}
    };
    const FrameworkB = struct {
        pub const id = "tests.framework_b";
        pub const dependencies = .{SharedDependency};
        pub fn build(_: *engine.App) !void {}
    };

    SharedDependency.built_value = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPluginWithConfig(SharedDependency, .{ .value = 73 });
    try app.addPlugin(FrameworkA);
    try app.addPlugin(FrameworkB);
    try testing.expectEqual(@as(usize, 3), app.modules.modules.items.len);
    try app.initialize();
    try testing.expectEqual(@as(u32, 73), SharedDependency.built_value);
}

test "failed plugin dependency composition removes the parent registration" {
    const EarlierDependency = struct {
        pub const id = "tests.successful_before_dependency_conflict";
        pub fn build(_: *engine.App) !void {}
    };
    const ExpectedDependency = struct {
        pub const id = "tests.dependency_identity_collision";
        pub fn build(_: *engine.App) !void {}
    };
    const DifferentPlugin = struct {
        pub const id = "tests.dependency_identity_collision";
        pub fn build(_: *engine.App) !void {}
    };
    const ParentPlugin = struct {
        pub const id = "tests.parent_registration_rollback";
        pub const dependencies = .{ EarlierDependency, ExpectedDependency };
        pub fn build(_: *engine.App) !void {}
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(DifferentPlugin);
    try testing.expectError(error.PluginIdentityConflict, app.addPlugin(ParentPlugin));
    try testing.expect(!app.hasPlugin(ParentPlugin));
    try testing.expect(!app.hasPlugin(EarlierDependency));
    try testing.expect(app.hasPlugin(DifferentPlugin));
    try testing.expectEqual(@as(usize, 1), app.modules.modules.items.len);
    try testing.expectEqual(@as(usize, 2), app.resources.entries.count());
}

test "plugin systems inherit owner ID and are removed during plugin shutdown" {
    const OwnedSystemPlugin = struct {
        pub const id = "tests.owned_system_plugin";
        fn system(_: *engine.SystemContext) !void {}
        pub fn build(app: *engine.App) !void {
            try testing.expect(app.currentPluginOwnerId() != null);
            try app.addSystem(.{ .name = "tests.owned_system", .run = system });
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(OwnedSystemPlugin);
    try app.initialize();
    try testing.expect(app.scheduler.hasSystem("tests.owned_system"));
    app.shutdown();
    try testing.expect(!app.scheduler.hasSystem("tests.owned_system"));
}

test "plugin owner cleanup revokes event subscriptions and reflection schemas" {
    const OwnedRegistrationPlugin = struct {
        pub const id = "tests.owned_registration_plugin";
        fn onEvent(_: ?*anyopaque, _: engine.EventEnvelope) void {}
        fn upgrade(allocator: std.mem.Allocator, old_bytes: []const u8) ![]u8 {
            return allocator.dupe(u8, old_bytes);
        }
        pub fn build(app: *engine.App) !void {
            const owner_id = app.currentPluginOwnerId().?;
            _ = try app.events.subscribe(owner_id, "tests.event", onEvent, null);
            _ = try app.registerPluginSchema("tests.owned_registration_plugin", "Owned", 1, .blittable, &.{});
            _ = try app.registerPluginSchema("tests.owned_registration_plugin", "Owned", 2, .blittable, &.{});
            try app.registerPluginMigration("tests.owned_registration_plugin", "Owned", 1, upgrade);
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(OwnedRegistrationPlugin);
    try app.initialize();
    try testing.expectEqual(@as(usize, 1), app.events.subscriptionCount());
    try testing.expectEqual(@as(usize, 2), app.types.schemas.count());
    try testing.expectEqual(@as(usize, 1), app.types.migrations.count());

    const old_schema = app.types.getVersion(
        engine.reflection.TypeRegistry.computeStableId("tests.owned_registration_plugin", "Owned"),
        1,
    ).?;
    var blob: std.ArrayList(u8) = .empty;
    defer blob.deinit(testing.allocator);
    try engine.reflection.TypeRegistry.encodeComponent(testing.allocator, old_schema, &.{}, &blob);
    const upgraded = try app.types.decodeComponent(testing.allocator, blob.items);
    defer testing.allocator.free(upgraded.bytes);
    try testing.expectEqual(@as(u32, 2), upgraded.schema.version);

    app.shutdown();
    try testing.expectEqual(@as(usize, 0), app.events.subscriptionCount());
    try testing.expectEqual(@as(usize, 0), app.types.schemas.count());
    try testing.expectEqual(@as(usize, 0), app.types.migrations.count());
    try testing.expectError(error.UnknownSchema, app.types.decodeComponent(testing.allocator, blob.items));
}

test "Phase 2: typed Zig plugins use the module lifecycle adapter" {
    const Trace = struct {
        var events: [8]u8 = undefined;
        var len: usize = 0;

        fn push(value: u8) void {
            events[len] = value;
            len += 1;
        }

        fn view() []const u8 {
            return events[0..len];
        }
    };
    const GoodPlugin = struct {
        pub const id = "tests.good_plugin";
        pub fn build(_: *engine.App) !void {
            Trace.push('b');
        }

        pub fn start(_: *engine.App) !void {
            Trace.push('s');
        }

        pub fn stop(_: *engine.App) void {
            Trace.push('x');
        }
    };
    const FailingPlugin = struct {
        pub const id = "tests.failing_plugin";
        const Partial = struct {
            pub fn deinit(_: *@This()) void {
                Trace.push('D');
            }
        };

        pub fn build(app: *engine.App) !void {
            try app.resources.insert(Partial, .{});
            Trace.push('f');
            return error.PluginBuildFailed;
        }

        pub fn rollback(app: *engine.App) void {
            _ = app.resources.remove(Partial);
            Trace.push('r');
        }
    };

    Trace.len = 0;
    {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try app.addPlugin(GoodPlugin);
        try app.addPlugin(GoodPlugin);
        try app.initialize();
        try testing.expectEqualStrings("bs", Trace.view());
        app.shutdown();
        try testing.expectEqualStrings("bsx", Trace.view());
    }

    Trace.len = 0;
    {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try app.addPlugin(FailingPlugin);
        try testing.expectError(error.PluginBuildFailed, app.initialize());
        try testing.expectEqualStrings("fDr", Trace.view());
        try testing.expect(!app.resources.contains(FailingPlugin.Partial));
    }
}

test "static plugin start failure stops plugin and revokes owned registrations" {
    const FailingStartPlugin = struct {
        pub const id = "tests.failing_start_cleanup_plugin";
        const OwnedComponent = struct { value: u32 = 1 };
        const OwnedResource = struct { value: u32 = 2 };
        var stop_calls: usize = 0;

        fn onEvent(_: ?*anyopaque, _: engine.EventEnvelope) void {}
        fn system(_: *engine.SystemContext) !void {}

        pub fn build(app: *engine.App) !void {
            try app.addSystem(.{ .name = "tests.failing_start_owned_system", .run = system });
            const owner = app.currentPluginOwnerId().?;
            _ = try app.events.subscribe(owner, "tests.failing_start_event", onEvent, null);
            _ = try app.registerPluginSchema("tests.failing_start", "OwnedComponent", 1, .blittable, &.{});
            try app.resources.insert(OwnedResource, .{});
        }

        pub fn start(_: *engine.App) !void {
            return error.PluginStartFailed;
        }

        pub fn stop(app: *engine.App) void {
            stop_calls += 1;
            _ = app.resources.remove(OwnedResource);
        }
    };

    FailingStartPlugin.stop_calls = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(FailingStartPlugin);
    try testing.expectError(error.PluginStartFailed, app.initialize());

    try testing.expectEqual(@as(usize, 1), FailingStartPlugin.stop_calls);
    try testing.expect(!app.scheduler.hasSystem("tests.failing_start_owned_system"));
    try testing.expectEqual(@as(usize, 0), app.events.subscriptionCount());
    try testing.expectEqual(@as(usize, 0), app.types.schemas.count());
    try testing.expect(!app.resources.contains(FailingStartPlugin.OwnedResource));
    try testing.expectEqual(
        engine.module_registry.ModuleLifecycleState.failed,
        app.pluginState(FailingStartPlugin.id).?,
    );
}

test "failed plugin build makes App initialization terminal" {
    const FailingBuildPlugin = struct {
        pub const id = "tests.failing_build_terminal_plugin";

        pub fn build(_: *engine.App) !void {
            return error.PluginBuildFailed;
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(FailingBuildPlugin);
    try testing.expectError(error.PluginBuildFailed, app.initialize());
    try testing.expectEqual(engine.AppState.stopped, app.state);
    try testing.expectError(error.InvalidAppState, app.initialize());
}

test "plugin composition is closed before module build callbacks run" {
    const ChildPlugin = struct {
        pub const id = "tests.composition_closed_child";
        pub fn build(_: *engine.App) !void {}
    };
    const LatePlugin = struct {
        pub const id = "tests.composition_closed_parent";
        pub fn build(app: *engine.App) !void {
            try app.addPlugin(ChildPlugin);
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(LatePlugin);
    try testing.expectError(error.PluginCompositionClosed, app.initialize());
    try testing.expect(!app.hasPlugin(ChildPlugin));
    try testing.expectEqual(engine.AppState.stopped, app.state);
}

test "Phase 4: TypeRegistry dynamic ComponentSchema and field reflection" {
    var reg = engine.TypeRegistry.init(testing.allocator);
    defer reg.deinit();

    const schema = try reg.registerSchema("sample.gameplay", "Health", 1, .blittable, &.{
        .{ .name = "current", .field_type = .f32_t },
        .{ .name = "maximum", .field_type = .f32_t },
    });

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();

    const tid = try world.registerDynamicComponent("sample.gameplay.Health", schema.byte_size);
    try testing.expectEqual(schema.component_type_id, tid);

    const e = try world.spawn();
    const initial = try testing.allocator.alloc(u8, schema.byte_size);
    defer testing.allocator.free(initial);
    @memset(initial, 0);

    try engine.TypeRegistry.setField(schema, initial, "current", .{ .f32_t = 75.5 });
    try engine.TypeRegistry.setField(schema, initial, "maximum", .{ .f32_t = 100.0 });
    try world.setRaw(e, tid, initial);

    const stored = world.getRaw(e, tid).?;
    const cur = try engine.TypeRegistry.getField(schema, stored, "current");
    const max = try engine.TypeRegistry.getField(schema, stored, "maximum");
    try testing.expectApproxEqAbs(@as(f32, 75.5), cur.f32_t, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 100.0), max.f32_t, 0.001);
}

test "ZE-002: EventBus reentrant unsubscribe, unsubscribeByOwner, and subscribe during drain()" {
    var bus = engine.EventBus.init(testing.allocator, 16, .drop_newest);
    defer bus.deinit();

    const State = struct {
        bus: *engine.EventBus,
        self_id: engine.events.SubscriptionId = 0,
        calls: usize = 0,

        fn onSelfUnsub(raw: ?*anyopaque, _: engine.EventEnvelope) void {
            const st: *@This() = @ptrCast(@alignCast(raw.?));
            st.calls += 1;
            _ = st.bus.unsubscribe(st.self_id);
        }

        fn onCount(raw: ?*anyopaque, _: engine.EventEnvelope) void {
            const st: *@This() = @ptrCast(@alignCast(raw.?));
            st.calls += 1;
        }
    };

    var s1 = State{ .bus = &bus };
    var s2 = State{ .bus = &bus };
    s1.self_id = try bus.subscribe(1, "tick", State.onSelfUnsub, &s1);
    _ = try bus.subscribe(2, "tick", State.onCount, &s2);

    try bus.post(.{ .name = "tick", .payload = "1" });
    try bus.post(.{ .name = "tick", .payload = "2" });
    _ = bus.drain();

    // s1 unsubscribed itself on the first event, so it only ran once; s2 ran twice.
    try testing.expectEqual(@as(usize, 1), s1.calls);
    try testing.expectEqual(@as(usize, 2), s2.calls);
    try testing.expectEqual(@as(usize, 1), bus.subscriptionCount());
}

test "ZE-003 & ZE-007: TypeRegistry and World.spawn remain consistent under OOM" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2 });
    var reg = engine.TypeRegistry.init(failing.allocator());
    defer reg.deinit();

    const res = reg.registerSchema("ns", "Comp", 1, .blittable, &.{
        .{ .name = "x", .field_type = .f32_t },
    });
    try testing.expectError(error.OutOfMemory, res);

    var fail_world = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    var world = engine.World.init(fail_world.allocator(), .{ .index = 0, .generation = 1 });
    defer world.deinit();

    try testing.expectError(error.OutOfMemory, world.spawn());
    try testing.expectEqual(@as(usize, 0), world.entity_count);
    try testing.expectEqual(world.generations.items.len, world.alive_flags.items.len);
    try testing.expectEqual(world.generations.items.len, world.guids.items.len);
}

test "ZE-006: ComponentPool preserves align(64) across reallocations" {
    const Aligned64 = struct {
        value: u64 align(64),
    };

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();

    for (0..64) |i| {
        const e = try world.spawn();
        try world.set(e, Aligned64, .{ .value = i });
        const ptr = world.getConst(e, Aligned64).?;
        try testing.expectEqual(@as(usize, 0), @intFromPtr(ptr) % 64);
        try testing.expectEqual(@as(u64, i), ptr.value);
    }
}

test "EventBus O(1) ring buffer drop_oldest preserves newest events across wrap-around" {
    var bus = engine.EventBus.init(testing.allocator, 3, .drop_oldest);
    defer bus.deinit();

    const Recorder = struct {
        sum: usize = 0,
        fn onEv(raw: ?*anyopaque, ev: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.sum += ev.entity_handle;
        }
    };
    var rec = Recorder{};
    _ = try bus.subscribe(1, "num", Recorder.onEv, &rec);

    // Post 5 events into a capacity-3 ring: 1 and 2 are evicted; 3, 4, 5 remain.
    for (1..6) |i| {
        try bus.post(.{ .name = "num", .payload = "", .entity_handle = i });
    }
    try testing.expectEqual(@as(u64, 2), bus.dropped_events);
    try testing.expectEqual(@as(usize, 3), bus.pendingCount());

    _ = bus.drain();
    try testing.expectEqual(@as(usize, 3 + 4 + 5), rec.sum);
}

test "World.registerDynamicComponent rolls back cleanly on OOM" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2 });
    var world = engine.World.init(failing.allocator(), .{ .index = 0, .generation = 1 });
    defer world.deinit();

    try testing.expectError(error.OutOfMemory, world.registerDynamicComponent("test.FailComp", 16));
    try testing.expectEqual(@as(usize, 0), world.pools.count());
}

test "event_subscribe_during_drain: subscribing during callback is safe and runs on next drain" {
    var bus = engine.EventBus.init(testing.allocator, 16, .drop_newest);
    defer bus.deinit();

    const State = struct {
        bus: *engine.EventBus,
        second_calls: usize = 0,

        fn onSecond(raw: ?*anyopaque, _: engine.EventEnvelope) void {
            const st: *@This() = @ptrCast(@alignCast(raw.?));
            st.second_calls += 1;
        }

        fn onFirst(raw: ?*anyopaque, _: engine.EventEnvelope) void {
            const st: *@This() = @ptrCast(@alignCast(raw.?));
            _ = st.bus.subscribe(2, "ping", onSecond, st) catch {};
        }
    };

    var st = State{ .bus = &bus };
    _ = try bus.subscribe(1, "ping", State.onFirst, &st);

    try bus.post(.{ .name = "ping", .payload = "a" });
    _ = bus.drain();
    // Newly subscribed handler did not run on the current event mid-loop.
    try testing.expectEqual(@as(usize, 0), st.second_calls);

    try bus.post(.{ .name = "ping", .payload = "b" });
    _ = bus.drain();
    try testing.expectEqual(@as(usize, 1), st.second_calls);
}

test "Audit 3.1: Scheduler.stepFrame sets fixed_dt in fixed_update and restores frame_dt in update" {
    const DtSpy = struct {
        var fixed_dts: [4]f32 = undefined;
        var fixed_count: usize = 0;
        var update_dt: f32 = 0;

        fn onFixed(ctx: *engine.SystemContext) !void {
            fixed_dts[fixed_count] = ctx.deltaSeconds();
            fixed_count += 1;
        }
        fn onUpdate(ctx: *engine.SystemContext) !void {
            update_dt = ctx.deltaSeconds();
        }
    };
    DtSpy.fixed_count = 0;
    DtSpy.update_dt = 0;

    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.addSystem(.{ .name = "spy_fixed", .stage = .fixed_update, .run = DtSpy.onFixed });
    try app.addSystem(.{ .name = "spy_update", .stage = .update, .run = DtSpy.onUpdate });

    // 50ms frame should run 3 fixed ticks (~16.67ms each) and 1 update (~50ms).
    try app.tick(0.050);
    try testing.expectEqual(@as(usize, 3), DtSpy.fixed_count);
    for (0..3) |i| {
        try testing.expectApproxEqAbs(@as(f32, 1.0 / 60.0), DtSpy.fixed_dts[i], 0.0001);
    }
    try testing.expectApproxEqAbs(@as(f32, 0.050), DtSpy.update_dt, 0.0001);
}

test "Audit 3.2-3.6: World registration guard, layout validation, deferred spawn & align(64)" {
    const Aligned64 = struct { value: u64 align(64) };

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var events = engine.EventBus.init(testing.allocator, 8, .drop_newest);
    defer events.deinit();
    var cmds = engine.CommandBuffer.init(testing.allocator);
    defer cmds.deinit();

    // Deferred spawn + set with align(64) before component registration
    const pending_e = try cmds.spawn();
    try testing.expect(!world.isAlive(pending_e));
    try cmds.set(pending_e, Aligned64, .{ .value = 99 });
    try cmds.apply(&world, &events);
    try testing.expectEqual(@as(usize, 1), world.entity_count);

    // Querying keeps active_queries > 0 and blocks registering new components + CommandBuffer.apply
    var q = try world.query(.{ .read = .{Aligned64} });
    defer q.deinit();
    const row = q.next().?;
    try testing.expectEqual(@as(usize, 0), @intFromPtr(row.read(Aligned64)) % 64);
    try testing.expectEqual(@as(u64, 99), row.read(Aligned64).value);

    try testing.expectError(error.MutationDuringActiveQuery, world.registerComponent(Position));
    try cmds.set(row.entity, Position, .{ .x = 1, .y = 2 });
    try testing.expectError(error.MutationDuringActiveQuery, cmds.apply(&world, &events));
    cmds.clear();
    q.deinit();

    // Layout mismatch rejected on duplicate component name with different size/align
    _ = try world.registerComponentDesc(.{ .name = "custom.Item", .size = 8, .alignment = 8, .schema_version = 1 });
    try testing.expectError(error.ComponentLayoutMismatch, world.registerComponentDesc(.{ .name = "custom.Item", .size = 16, .alignment = 8, .schema_version = 1 }));
}

test "Audit 3.7, 3.9, 3.11 & 7.1: Scheduler errors, App terminal stopped, AmbiguousProvider, ResourceRegistry deinit" {
    const Dummy = struct {
        fn run(_: *engine.SystemContext) !void {}
    };

    var sched = engine.scheduler.Scheduler.init(testing.allocator);
    defer sched.deinit();
    try sched.addSystem(.{ .name = "A", .stage = .update, .run = Dummy.run });
    try testing.expectError(error.DuplicateSystem, sched.addSystem(.{ .name = "A", .stage = .update, .run = Dummy.run }));

    try sched.addSystem(.{ .name = "B", .stage = .update, .run = Dummy.run, .after = &.{"missing"} });
    try testing.expectError(error.UnknownSystemDependency, sched.buildStageSchedule(.update));

    var sched_cross = engine.scheduler.Scheduler.init(testing.allocator);
    defer sched_cross.deinit();
    try sched_cross.addSystem(.{ .name = "FixedSys", .stage = .fixed_update, .run = Dummy.run });
    try sched_cross.addSystem(.{ .name = "UpdateSys", .stage = .update, .run = Dummy.run, .after = &.{"FixedSys"} });
    try testing.expectError(error.InvalidCrossStageDependency, sched_cross.buildStageSchedule(.update));

    var sched_self = engine.scheduler.Scheduler.init(testing.allocator);
    defer sched_self.deinit();
    try sched_self.addSystem(.{ .name = "SelfSys", .stage = .update, .run = Dummy.run, .before = &.{"SelfSys"} });
    try testing.expectError(error.InvalidSelfDependency, sched_self.buildStageSchedule(.update));

    // App stopped state is terminal
    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();
    try app.run();
    try testing.expectError(error.InvalidAppState, app.initialize());

    // ModuleRegistry rejects ambiguous providers
    const ModStub = struct {
        fn build(_: *anyopaque) !void {}
    };
    var mreg = engine.ModuleRegistry.init(testing.allocator);
    defer mreg.deinit();
    try mreg.register(.{ .descriptor = .{ .id = "p1", .version = "1", .provides_capabilities = &.{"cap.dup"} }, .build = ModStub.build });
    try mreg.register(.{ .descriptor = .{ .id = "p2", .version = "1", .provides_capabilities = &.{"cap.dup"} }, .build = ModStub.build });
    try mreg.register(.{ .descriptor = .{ .id = "c", .version = "1", .required_capabilities = &.{"cap.dup"} }, .build = ModStub.build });
    try testing.expectError(error.AmbiguousProvider, mreg.resolve());

    // ResourceRegistry calls deinit() on overwrite and remove
    const TrackedRes = struct {
        buf: []u8,
        pub fn deinit(self: *@This()) void {
            testing.allocator.free(self.buf);
        }
    };
    var rreg = engine.ResourceRegistry.init(testing.allocator);
    defer rreg.deinit();
    try rreg.insert(TrackedRes, .{ .buf = try testing.allocator.alloc(u8, 16) });
    try rreg.insert(TrackedRes, .{ .buf = try testing.allocator.alloc(u8, 32) });
    try testing.expect(rreg.remove(TrackedRes));
}

test "World rejects invalid component alignment and size overflow" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    try testing.expectError(error.InvalidComponentAlignment, world.registerComponentDesc(.{ .name = "bad.Align12", .size = 12, .alignment = 12 }));
    try testing.expectError(error.UnsupportedComponentAlignment, world.registerComponentDesc(.{ .name = "bad.Align128", .size = 128, .alignment = 128 }));
    try testing.expectError(error.ComponentSizeOverflow, world.registerComponentDesc(.{ .name = "bad.Huge", .size = std.math.maxInt(usize) - 2, .alignment = 16 }));
    try testing.expectEqual(@as(usize, 0), world.pools.count());
}

test "World membership index: despawn clears every pool across >64 registered types" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();

    // Entities spawned before the registry grows past one membership word must survive the re-layout.
    const early = try world.spawn();
    var ids: [130]engine.ComponentTypeId = undefined;
    var buf: [24]u8 = undefined;
    for (&ids, 0..) |*id, i| {
        id.* = try world.registerDynamicComponent(try std.fmt.bufPrint(&buf, "member.T{d}", .{i}), 8);
    }
    const late = try world.spawn();
    const payload: [8]u8 = @splat(7);
    for ([_]usize{ 0, 63, 64, 129 }) |i| {
        try world.setRaw(early, ids[i], &payload);
        try world.setRaw(late, ids[i], &payload);
    }
    try testing.expect(try world.removeRaw(early, ids[64]));
    try testing.expect(!(try world.removeRaw(early, ids[64])));

    try testing.expect(try world.despawn(early));
    for (ids) |id| try testing.expect(world.getRaw(early, id) == null);
    for ([_]usize{ 0, 63, 64, 129 }) |i| try testing.expect(world.getRaw(late, ids[i]) != null);

    // Reused slot must not inherit stale membership.
    const reused = try world.spawn();
    try testing.expectEqual(early.index, reused.index);
    try testing.expect(world.getRaw(reused, ids[0]) == null);
    try world.setRaw(reused, ids[129], &payload);
    try testing.expect(try world.despawn(reused));
    try testing.expect(try world.despawn(late));
    for (world.pool_list.items) |pool| try testing.expectEqual(@as(usize, 0), pool.dense_entities.items.len);
}

const Frozen = struct { tag: u8 = 0 };

test "Query .without excludes entities holding the listed component" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    _ = try world.registerComponent(Position);
    _ = try world.registerComponent(Frozen);

    var frozen: engine.EntityHandle = undefined;
    for (0..5) |i| {
        const e = try world.spawn();
        try world.set(e, Position, .{ .x = @floatFromInt(i) });
        if (i == 2) {
            try world.set(e, Frozen, .{});
            frozen = e;
        }
    }
    {
        var q = try world.query(.{ .read = .{Position}, .without = .{Frozen} });
        defer q.deinit();
        var n: usize = 0;
        while (q.next()) |row| : (n += 1) try testing.expect(!std.meta.eql(row.entity, frozen));
        try testing.expectEqual(@as(usize, 4), n);
    }
    // Unregistered excluded type excludes nothing.
    const Unregistered = struct { a: u8 };
    var q2 = try world.query(.{ .read = .{Position}, .without = .{Unregistered} });
    defer q2.deinit();
    var n2: usize = 0;
    while (q2.next()) |_| n2 += 1;
    try testing.expectEqual(@as(usize, 5), n2);
}

test "CommandBuffer pending handles are never all-zero and zero handle is not pending" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var events = engine.EventBus.init(testing.allocator, 8, .drop_newest);
    defer events.deinit();
    var cmds = engine.CommandBuffer.init(testing.allocator);
    defer cmds.deinit();

    const first = try cmds.spawn();
    try testing.expect(first.toU64() != 0);
    try testing.expect(engine.CommandBuffer.isPending(first));
    try testing.expect(!engine.CommandBuffer.isPending(engine.EntityHandle.fromU64(0)));
    try testing.expect(!engine.CommandBuffer.isPending(engine.EntityHandle.invalid));

    // A zero-initialized handle must not resolve to the first spawn.
    const second = try cmds.spawn();
    try cmds.set(first, Position, .{ .x = 1 });
    try cmds.set(second, Position, .{ .x = 2 });
    try cmds.set(engine.EntityHandle.fromU64(0), Position, .{ .x = 99 });
    try cmds.apply(&world, &events);
    var q = try world.query(.{ .read = .{Position} });
    defer q.deinit();
    var sum: f32 = 0;
    while (q.next()) |row| sum += row.read(Position).x;
    try testing.expectEqual(@as(f32, 3), sum);
}

test "CommandBuffer.apply rejects conflicting layouts before mutating the world" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var events = engine.EventBus.init(testing.allocator, 8, .drop_newest);
    defer events.deinit();
    var cmds = engine.CommandBuffer.init(testing.allocator);
    defer cmds.deinit();

    const e = try world.spawn();
    try cmds.set(e, Position, .{ .x = 1 });
    // Same type id, different layout, queued in the same buffer.
    try cmds.commands.append(testing.allocator, .{ .set_raw = .{
        .entity = e,
        .type_id = engine.World.comptimeTypeId(Position),
        .descriptor = engine.World.componentDescriptor(Position),
        .bytes = &.{ 1, 2, 3 },
        .only_if_missing = false,
    } });
    try testing.expectError(error.ComponentLayoutMismatch, cmds.apply(&world, &events));
    try testing.expect(!world.has(e, Position));
}

test "Scheduler rejects invalid fixed timesteps and clamps excess accumulator" {
    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();
    var ctx = app.makeSystemContext(0.016);
    const sched = &app.scheduler;

    for ([_]f64{ 0.0, -1.0, std.math.nan(f64), std.math.inf(f64) }) |bad| {
        sched.fixed_dt = bad;
        try testing.expectError(error.InvalidFixedTimestep, sched.stepFrame(0.016, &ctx));
        try testing.expectError(error.InvalidFixedTimestep, sched.stepFixedTick(&ctx));
    }

    sched.fixed_dt = 0.5;
    sched.max_fixed_steps = 2;
    try testing.expectEqual(@as(u32, 2), try sched.stepFrame(100.0, &ctx));
    try testing.expectEqual(@as(f64, 0.0), sched.accumulator);
}

fn failingSystem(_: *engine.SystemContext) !void {
    return error.SystemFailed;
}

test "App.runRealtime paces frames to min_frame_ns and failed frames still shut down" {
    const io = testing.io;
    {
        var app = engine.App.init(testing.allocator, .{ .max_frames = 4, .min_frame_ns = 5_000_000 });
        defer app.deinit();
        const t0 = std.Io.Clock.now(.awake, io);
        try app.runRealtime(io);
        const elapsed = t0.durationTo(std.Io.Clock.now(.awake, io)).nanoseconds;
        try testing.expect(elapsed >= 15_000_000); // 4 frames, first frame included in budget
    }
    {
        var app = engine.App.init(testing.allocator, .{ .max_frames = 4 });
        defer app.deinit();
        try app.addSystem(.{ .name = "boom", .stage = .update, .run = failingSystem });
        try testing.expectError(error.SystemFailed, app.run());
        try testing.expectEqual(engine.AppState.stopped, app.state);
    }
}

var lifecycle_stops: u32 = 0;
fn noopSystem(_: *engine.SystemContext) !void {}
fn lcBuildOk(_: *anyopaque) anyerror!void {}
fn lcStop(_: *anyopaque) void {
    lifecycle_stops += 1;
}
fn lcBuildAddsSystem(raw: *anyopaque) anyerror!void {
    const app: *engine.App = @ptrCast(@alignCast(raw));
    try app.addSystem(.{ .name = "lc.leaked", .stage = .update, .run = noopSystem });
}
fn lcStartFails(_: *anyopaque) anyerror!void {
    return error.StartFailed;
}

test "App.initialize rolls back systems and stops every built module when start fails" {
    lifecycle_stops = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(.{ .descriptor = .{ .id = "lc.a", .version = "1.0.0", .provides_capabilities = &.{"lc.cap/1"} }, .build = lcBuildOk, .stop = lcStop });
    try app.registerModule(.{
        .descriptor = .{ .id = "lc.b", .version = "1.0.0", .required_capabilities = &.{"lc.cap/1"} },
        .build = lcBuildAddsSystem,
        .start = lcStartFails,
        .stop = lcStop,
    });
    try testing.expectError(error.StartFailed, app.initialize());
    try testing.expectEqual(@as(u32, 2), lifecycle_stops); // both A and the failed-start B
    for (app.scheduler.stages) |stage| try testing.expectEqual(@as(usize, 0), stage.items.len);
}

const Health = struct { hp: i32 = 10 };
const Shield = struct { v: i32 = 1 };
var seen_added: u32 = 0;
var seen_changed: u32 = 0;
var seen_shield_sum: i32 = 0;

fn observeAdded(ctx: *engine.SystemContext) !void {
    var q = try ctx.query(.{ .read = .{Health}, .added = .{Health} });
    defer q.deinit();
    while (q.next()) |_| seen_added += 1;
}
fn observeChanged(ctx: *engine.SystemContext) !void {
    var q = try ctx.query(.{ .read = .{Health}, .changed = .{Health}, .optional = .{Shield} });
    defer q.deinit();
    while (q.next()) |row| {
        seen_changed += 1;
        if (row.optional(Shield)) |sh| seen_shield_sum += sh.v;
    }
}

test "Query .added/.changed/.optional with per-system change ticks" {
    seen_added = 0;
    seen_changed = 0;
    seen_shield_sum = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.world.enableChangeTracking(Health);
    _ = try app.registerComponent(Shield);
    try app.addSystem(.{ .name = "obs.added", .stage = .update, .run = observeAdded });
    try app.addSystem(.{ .name = "obs.changed", .stage = .update, .run = observeChanged });

    const a = try app.world.spawn();
    const b = try app.world.spawn();
    try app.world.set(a, Health, .{});
    try app.world.set(b, Health, .{});
    try app.world.set(a, Shield, .{ .v = 5 });

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), seen_added);
    try testing.expectEqual(@as(u32, 2), seen_changed); // adds count as changes
    try testing.expectEqual(@as(i32, 5), seen_shield_sum);

    // Nothing touched: neither filter fires.
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), seen_added);
    try testing.expectEqual(@as(u32, 2), seen_changed);

    // Mutable access marks only that entity changed; reads via getConst do not.
    _ = app.world.getConst(b, Health);
    app.world.get(a, Health).?.hp = 3;
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), seen_added);
    try testing.expectEqual(@as(u32, 3), seen_changed);

    // Overwriting through set() counts; removal + re-add counts as added.
    try app.world.set(b, Health, .{ .hp = 1 });
    try testing.expect(try app.world.remove(a, Health));
    try app.world.set(a, Health, .{});
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 3), seen_added);
    try testing.expectEqual(@as(u32, 5), seen_changed);
}

test "Query change filters require enableChangeTracking; pre-existing components are not new" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const e = try world.spawn();
    try world.set(e, Health, .{});
    try testing.expectError(error.ChangeTrackingNotEnabled, world.query(.{ .read = .{Health}, .changed = .{Health} }));
    try testing.expectEqual(@as(u32, 0), world.active_queries);

    try world.enableChangeTracking(Health);
    world.advanceTick();
    world.query_since = world.tick - 1;
    var q = try world.query(.{ .read = .{Health}, .added = .{Health} });
    defer q.deinit();
    try testing.expect(q.next() == null);
}

test "World query borrows release once even after repeated deinit" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    _ = try world.registerComponent(Position);
    const entity = try world.spawn();
    try world.set(entity, Position, .{});

    var first = try world.query(.{ .read = .{Position} });
    defer first.deinit();
    var second = try world.query(.{ .read = .{Position} });
    defer second.deinit();
    try testing.expectEqual(@as(u32, 2), world.active_queries);

    first.deinit();
    first.deinit();
    try testing.expectEqual(@as(u32, 1), world.active_queries);
    try testing.expect(first.next() == null);
    try testing.expectError(error.MutationDuringActiveQuery, world.spawn());

    second.deinit();
    try testing.expectEqual(@as(u32, 0), world.active_queries);
    _ = try world.spawn();
}

test "Query any_of, single, and getMany preserve query semantics" {
    const Required = struct { value: u8 };
    const TagA = struct {};
    const TagB = struct {};
    const NeverRegistered = struct {};

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    _ = try world.registerComponent(Required);
    _ = try world.registerComponent(TagA);
    _ = try world.registerComponent(TagB);

    const both = try world.spawn();
    const only_b = try world.spawn();
    const neither = try world.spawn();
    try world.set(both, Required, .{ .value = 1 });
    try world.set(both, TagA, .{});
    try world.set(both, TagB, .{});
    try world.set(only_b, Required, .{ .value = 2 });
    try world.set(only_b, TagB, .{});
    try world.set(neither, Required, .{ .value = 3 });

    var query = try world.query(.{ .read = .{Required}, .any_of = .{ TagA, TagB } });
    defer query.deinit();
    const Row = @TypeOf(try query.single());
    var rows: [2]Row = undefined;
    try query.getMany(&.{ only_b, both }, &rows);
    try testing.expectEqual(@as(u8, 2), rows[0].read(Required).value);
    try testing.expectEqual(@as(u8, 1), rows[1].read(Required).value);
    // Explicit lookups do not consume the query iterator.
    try testing.expectEqual(both, query.next().?.entity);
    try testing.expectError(error.DuplicateEntity, query.getMany(&.{ both, both }, &rows));
    try testing.expectError(error.EntityDoesNotMatch, query.getMany(&.{ neither, only_b }, &rows));
    try testing.expectError(error.InvalidOutputLength, query.getMany(&.{both}, &rows));

    var any_of_only = try world.query(.{ .any_of = .{ TagA, TagB } });
    defer any_of_only.deinit();
    var union_count: usize = 0;
    while (any_of_only.next()) |row| : (union_count += 1) {
        try testing.expect(row.entity == both or row.entity == only_b);
    }
    try testing.expectEqual(@as(usize, 2), union_count); // `both` appears only once in the union.

    var empty_filter = try world.query(.{ .read = .{Required}, .any_of = .{} });
    defer empty_filter.deinit();
    var empty_filter_count: usize = 0;
    while (empty_filter.next()) |_| empty_filter_count += 1;
    try testing.expectEqual(@as(usize, 3), empty_filter_count);

    var missing_filter = try world.query(.{ .read = .{Required}, .any_of = .{NeverRegistered} });
    defer missing_filter.deinit();
    try testing.expect(missing_filter.next() == null);
    var missing_only = try world.query(.{ .any_of = .{NeverRegistered} });
    defer missing_only.deinit();
    try testing.expect(missing_only.next() == null);

    var one = try world.query(.{ .read = .{Required}, .without = .{ TagA, TagB } });
    defer one.deinit();
    try testing.expectEqual(neither, (try one.single()).entity);

    var none = try world.query(.{ .read = .{Required}, .without = .{Required} });
    defer none.deinit();
    try testing.expectError(error.NoEntities, none.single());

    var multiple = try world.query(.{ .read = .{Required}, .any_of = .{ TagA, TagB } });
    defer multiple.deinit();
    try testing.expectError(error.MultipleEntities, multiple.single());
}

test "World component reservation detects size multiplication overflow" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const huge = try world.registerComponentDesc(.{
        .name = "tests.ReservationOverflow",
        .size = std.math.maxInt(usize) / 2 + 1,
        .alignment = 1,
    });
    try testing.expectError(error.ComponentSizeOverflow, world.reserveComponentSlots(huge, 2, 0));
}

test "removing an absent tracked component does not allocate" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var world = engine.World.init(failing.allocator(), .{ .index = 0, .generation = 1 });
    defer world.deinit();
    try world.enableChangeTracking(Health);
    const entity = try world.spawn();

    failing.fail_index = failing.alloc_index;
    try testing.expect(!(try world.remove(entity, Health)));
    try testing.expect(!(try world.removeRaw(entity, engine.World.comptimeTypeId(Health))));
}

test "CommandBuffer.apply is atomic with respect to allocation failure" {
    var fail_index: usize = 0;
    var saw_failure = false;
    var saw_success = false;
    while (fail_index < 200) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
        var world = engine.World.init(failing.allocator(), .{ .index = 0, .generation = 1 });
        defer world.deinit();
        var events = engine.EventBus.init(testing.allocator, 8, .drop_newest);
        defer events.deinit();
        var cmds = engine.CommandBuffer.init(testing.allocator);
        defer cmds.deinit();

        const keep = try world.spawn();
        try world.set(keep, Health, .{ .hp = 7 });
        const victim = try world.spawn();
        try world.set(victim, Health, .{ .hp = 9 });
        const entities_before = world.entity_count;

        const p1 = try cmds.spawn();
        const p2 = try cmds.spawn();
        try cmds.set(p1, Health, .{ .hp = 1 });
        try cmds.set(p2, Shield, .{ .v = 2 });
        try cmds.set(keep, Shield, .{ .v = 3 });
        try cmds.despawn(victim);

        failing.fail_index = failing.alloc_index + fail_index;
        if (cmds.apply(&world, &events)) |_| {
            saw_success = true;
            try testing.expectEqual(entities_before + 2 - 1, world.entity_count);
            try testing.expect(!world.isAlive(victim));
            try testing.expectEqual(@as(i32, 3), world.getConst(keep, Shield).?.v);
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            saw_failure = true;
            // Nothing visible happened: same entities, no new components, victim intact.
            try testing.expectEqual(entities_before, world.entity_count);
            try testing.expect(world.isAlive(victim));
            try testing.expectEqual(@as(i32, 9), world.getConst(victim, Health).?.hp);
            try testing.expect(!world.has(keep, Shield));
        }
    }
    try testing.expect(saw_failure and saw_success);
}

test "CommandBuffer preflights tracked component removals before writing sets" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var world = engine.World.init(failing.allocator(), .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const entity = try world.spawn();
    try world.set(entity, Position, .{ .x = 2 });
    try world.set(entity, Velocity, .{ .x = 7 });
    try world.enableChangeTracking(Velocity);
    try world.reserveComponentSlots(engine.world.World.comptimeTypeId(Position), 2, entity.index);

    var commands = engine.CommandBuffer.init(testing.allocator);
    defer commands.deinit();
    var events = engine.EventBus.init(testing.allocator, 8, .drop_oldest);
    defer events.deinit();
    try commands.set(entity, Position, .{ .x = 99 });
    try commands.remove(entity, Velocity);

    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, commands.apply(&world, &events));
    try testing.expectEqual(@as(f32, 2), world.getConst(entity, Position).?.x);
    try testing.expect(world.has(entity, Velocity));
}

test "CommandBuffer prepares heap-backed events before mutating the World" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const entity = try world.spawn();
    try world.set(entity, Position, .{ .x = 3 });

    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var events = engine.EventBus.init(failing.allocator(), 8, .drop_oldest);
    defer events.deinit();
    var commands = engine.CommandBuffer.init(testing.allocator);
    defer commands.deinit();
    var long_name: [70]u8 = undefined;
    var long_payload: [140]u8 = undefined;
    @memset(&long_name, 'n');
    @memset(&long_payload, 'p');
    try commands.set(entity, Position, .{ .x = 44 });
    try commands.emit(.{ .name = &long_name, .payload = &long_payload });

    // The prepared event list and name copy succeed; its payload allocation fails.
    failing.fail_index = failing.alloc_index + 2;
    try testing.expectError(error.OutOfMemory, commands.apply(&world, &events));
    try testing.expectEqual(@as(f32, 3), world.getConst(entity, Position).?.x);
    try testing.expectEqual(@as(usize, 0), events.queue_len);
}

var res_destroy_log: [4]u8 = undefined;
var res_destroy_len: usize = 0;
const ResA = struct {
    v: u8 = 0,
    pub fn deinit(self: *ResA) void {
        res_destroy_log[res_destroy_len] = 'A' + self.v;
        res_destroy_len += 1;
    }
};
const ResB = struct {
    v: u8 = 0,
    pub fn deinit(self: *ResB) void {
        res_destroy_log[res_destroy_len] = 'a' + self.v;
        res_destroy_len += 1;
    }
};

test "ResourceRegistry destroys in reverse insertion order, overwrite runs deinit, remove keeps order consistent" {
    res_destroy_len = 0;
    {
        var reg = engine.ResourceRegistry.init(testing.allocator);
        defer reg.deinit();
        try reg.insert(ResA, .{ .v = 0 });
        try reg.insert(ResB, .{ .v = 0 });
        try reg.insert(ResA, .{ .v = 1 }); // overwrite: old A deinit runs immediately
        try testing.expectEqual(@as(usize, 1), res_destroy_len);
        try testing.expectEqual(@as(u8, 1), reg.get(ResA).?.v);
        try testing.expectEqual(@as(usize, 2), reg.order.items.len);
    }
    // deinit: B (inserted last) before A.
    try testing.expectEqual(@as(usize, 3), res_destroy_len);
    try testing.expectEqual(@as(u8, 'A'), res_destroy_log[0]);
    try testing.expectEqual(@as(u8, 'a'), res_destroy_log[1]);
    try testing.expectEqual(@as(u8, 'B'), res_destroy_log[2]);
}

/// Reads a positive integer from the environment (`ZENGY_FUZZ_STEPS`, `ZENGY_FUZZ_SEED`, ...), so
/// nightly CI can run the property tests at much larger scale than the default local run.
fn fuzzEnv(key: []const u8, default: u64) u64 {
    const raw = std.testing.environ.getAlloc(testing.allocator, key) catch return default;
    defer testing.allocator.free(raw);
    return std.fmt.parseInt(u64, raw, 10) catch default;
}

const PropA = struct { v: u32 = 0 };
const PropB = struct { v: u32 = 0, w: u32 = 0 };
const PropTag = struct {};

test "property: World matches a reference model under random structural operations" {
    var prng = std.Random.DefaultPrng.init(fuzzEnv("ZENGY_FUZZ_SEED", 0xC0FFEE));
    const rng = prng.random();
    const total_steps = fuzzEnv("ZENGY_FUZZ_STEPS", 20_000);

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    try world.enableChangeTracking(PropA);
    _ = try world.registerComponent(PropB);
    _ = try world.registerComponent(PropTag);

    const Model = struct { handle: engine.EntityHandle, a: ?u32 = null, b: ?u32 = null, tag: bool = false };
    var model: std.ArrayList(Model) = .empty;
    defer model.deinit(testing.allocator);
    var dead: std.ArrayList(engine.EntityHandle) = .empty;
    defer dead.deinit(testing.allocator);

    for (0..total_steps) |step| {
        switch (rng.uintLessThan(u8, 7)) {
            0, 1 => try model.append(testing.allocator, .{ .handle = try world.spawn() }),
            2 => if (model.items.len > 0) {
                const i = rng.uintLessThan(usize, model.items.len);
                try testing.expect(try world.despawn(model.items[i].handle));
                try dead.append(testing.allocator, model.items[i].handle);
                _ = model.swapRemove(i);
            },
            3 => if (model.items.len > 0) {
                const m = &model.items[rng.uintLessThan(usize, model.items.len)];
                const v = rng.int(u32);
                try world.set(m.handle, PropA, .{ .v = v });
                m.a = v;
            },
            4 => if (model.items.len > 0) {
                const m = &model.items[rng.uintLessThan(usize, model.items.len)];
                const v = rng.int(u32);
                try world.set(m.handle, PropB, .{ .v = v, .w = ~v });
                m.b = v;
            },
            5 => if (model.items.len > 0) {
                const m = &model.items[rng.uintLessThan(usize, model.items.len)];
                if (rng.boolean()) {
                    try world.set(m.handle, PropTag, .{});
                    m.tag = true;
                } else {
                    try testing.expectEqual(m.tag, try world.remove(m.handle, PropTag));
                    m.tag = false;
                }
            },
            else => if (model.items.len > 0) {
                const m = &model.items[rng.uintLessThan(usize, model.items.len)];
                if (rng.boolean()) {
                    try testing.expectEqual(m.a != null, try world.remove(m.handle, PropA));
                    m.a = null;
                } else {
                    try testing.expectEqual(m.b != null, try world.remove(m.handle, PropB));
                    m.b = null;
                }
            },
        }

        if (step % 500 != 0) continue;
        try testing.expectEqual(model.items.len, world.entity_count);
        for (model.items) |m| {
            try testing.expect(world.isAlive(m.handle));
            try testing.expectEqual(m.a, if (world.getConst(m.handle, PropA)) |c| c.v else null);
            try testing.expectEqual(m.b, if (world.getConst(m.handle, PropB)) |c| c.v else null);
            try testing.expectEqual(m.tag, world.has(m.handle, PropTag));
        }
        for (dead.items) |h| {
            try testing.expect(!world.isAlive(h));
            try testing.expect(world.getConst(h, PropA) == null);
        }
        // Query results must equal the model's view of "has A and B", without .without(Tag) hits.
        var expected: usize = 0;
        for (model.items) |m| {
            if (m.a != null and m.b != null and !m.tag) expected += 1;
        }
        var q = try world.query(.{ .read = .{ PropA, PropB }, .without = .{PropTag} });
        defer q.deinit();
        var got: usize = 0;
        while (q.next()) |row| {
            got += 1;
            try testing.expectEqual(row.read(PropB).v, ~row.read(PropB).w);
        }
        try testing.expectEqual(expected, got);
    }

    // Every pool's dense arrays stay parallel (tracked arrays included).
    for (world.pool_list.items) |pool| {
        if (pool.tracked) {
            try testing.expectEqual(pool.dense_entities.items.len, pool.added_ticks.items.len);
            try testing.expectEqual(pool.dense_entities.items.len, pool.changed_ticks.items.len);
        }
    }
}

fn migrateStatsV1ToV2(allocator: std.mem.Allocator, old: []const u8) anyerror![]u8 {
    // v1 { hp: i32 } -> v2 { hp: i32, armor: f32 = 0.5 }
    const out = try allocator.alloc(u8, 8);
    @memcpy(out[0..4], old[0..4]);
    const armor: f32 = 0.5;
    @memcpy(out[4..8], std.mem.asBytes(&armor));
    return out;
}

test "Schema v2: stable ids, portable encoding, and migration chain" {
    var reg = engine.TypeRegistry.init(testing.allocator);
    defer reg.deinit();

    const v1 = try reg.registerSchema("game", "Stats", 1, .blittable, &.{.{ .name = "hp", .field_type = .i32_t }});
    var old_bytes: [4]u8 = undefined;
    try engine.TypeRegistry.setField(v1, &old_bytes, "hp", .{ .i32_t = 77 });

    // Persist with only v1 known.
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(testing.allocator);
    try engine.TypeRegistry.encodeComponent(testing.allocator, v1, &old_bytes, &file);
    try testing.expectEqual(@as(usize, 24 + 4), file.items.len);

    // The stable id does not depend on version, and the encoding has no host padding.
    const v2 = try reg.registerSchema("game", "Stats", 2, .blittable, &.{
        .{ .name = "hp", .field_type = .i32_t },
        .{ .name = "armor", .field_type = .f32_t },
    });
    try testing.expectEqual(v1.stable_id, v2.stable_id);
    try testing.expect(v1.schema_id != v2.schema_id);

    // Without a migration, old data cannot be loaded.
    try testing.expectError(error.MissingMigration, reg.decodeComponent(testing.allocator, file.items));
    try reg.registerMigration("game", "Stats", 1, migrateStatsV1ToV2);

    const dec = try reg.decodeComponent(testing.allocator, file.items);
    defer testing.allocator.free(dec.bytes);
    try testing.expectEqual(@as(u32, 2), dec.schema.version);
    try testing.expectEqual(@as(i32, 77), (try engine.TypeRegistry.getField(dec.schema, dec.bytes, "hp")).i32_t);
    try testing.expectEqual(@as(f32, 0.5), (try engine.TypeRegistry.getField(dec.schema, dec.bytes, "armor")).f32_t);
    try testing.expectEqual(file.items.len, dec.consumed);

    // Current-version roundtrip with vec fields and padding between fields.
    const t = try reg.registerSchema("game", "Pose", 1, .blittable, &.{
        .{ .name = "alive", .field_type = .bool_t },
        .{ .name = "id", .field_type = .u64_t },
        .{ .name = "pos", .field_type = .vec3_t },
    });
    const pose = try testing.allocator.alloc(u8, t.byte_size);
    defer testing.allocator.free(pose);
    @memset(pose, 0);
    try engine.TypeRegistry.setField(t, pose, "alive", .{ .bool_t = true });
    try engine.TypeRegistry.setField(t, pose, "id", .{ .u64_t = 0xDEADBEEF });
    try engine.TypeRegistry.setField(t, pose, "pos", .{ .vec3_t = .{ 1, 2, 3 } });
    var f2: std.ArrayList(u8) = .empty;
    defer f2.deinit(testing.allocator);
    try engine.TypeRegistry.encodeComponent(testing.allocator, t, pose, &f2);
    try testing.expectEqual(@as(usize, 24 + 1 + 8 + 12), f2.items.len);
    const d2 = try reg.decodeComponent(testing.allocator, f2.items);
    defer testing.allocator.free(d2.bytes);
    try testing.expectEqual(@as(u64, 0xDEADBEEF), (try engine.TypeRegistry.getField(d2.schema, d2.bytes, "id")).u64_t);
    try testing.expectEqual([3]f32{ 1, 2, 3 }, (try engine.TypeRegistry.getField(d2.schema, d2.bytes, "pos")).vec3_t);

    // Truncated / unknown / too-new inputs are rejected, never misread.
    try testing.expectError(error.PayloadTruncated, reg.decodeComponent(testing.allocator, f2.items[0 .. f2.items.len - 1]));
    var bad = try testing.allocator.dupe(u8, f2.items);
    defer testing.allocator.free(bad);
    std.mem.writeInt(u32, bad[16..20], 9, .little);
    try testing.expectError(error.SchemaTooNew, reg.decodeComponent(testing.allocator, bad));
    std.mem.writeInt(u128, bad[0..16], 12345, .little);
    try testing.expectError(error.UnknownSchema, reg.decodeComponent(testing.allocator, bad));
}

test "Scheduler.parallelBatches groups only conflict-free, unordered systems" {
    var sched = engine.scheduler.Scheduler.init(testing.allocator);
    defer sched.deinit();
    const noop = struct {
        fn run(_: *engine.SystemContext) !void {}
    }.run;
    try sched.addSystem(.{ .name = "physics", .run = noop, .writes = &.{"Transform"} });
    try sched.addSystem(.{ .name = "ai", .run = noop, .writes = &.{"Brain"}, .reads = &.{"Config"} });
    try sched.addSystem(.{ .name = "audio", .run = noop, .reads = &.{"Config"} });
    try sched.addSystem(.{ .name = "render_prep", .run = noop, .reads = &.{"Transform"} }); // reads what physics writes
    try sched.addSystem(.{ .name = "cleanup", .run = noop, .exclusive = true });
    try sched.addSystem(.{ .name = "ui", .run = noop, .after = &.{"cleanup"}, .reads = &.{"Ui"} });

    var plan = try sched.parallelBatches(.update);
    defer plan.deinit();
    // [physics, ai, audio] are independent; render_prep conflicts with physics; cleanup is exclusive;
    // ui is ordered after cleanup.
    try testing.expectEqual(@as(usize, 4), plan.batchCount());
    try testing.expectEqual(@as(usize, 3), plan.batch(0).len);
    try testing.expectEqual(@as(usize, 1), plan.batch(1).len);
    try testing.expectEqual(@as(usize, 1), plan.batch(2).len);
    try testing.expectEqual(@as(usize, 1), plan.batch(3).len);
    // Flattening the batches reproduces the serial order exactly.
    var flat: usize = 0;
    for (0..plan.batchCount()) |b| {
        for (plan.batch(b)) |idx| {
            try testing.expectEqual(plan.order[flat], idx);
            flat += 1;
        }
    }
    try testing.expectEqual(@as(usize, 6), flat);
}

test "Scheduler isolates observer-triggering systems from worker batches" {
    var sched = engine.scheduler.Scheduler.init(testing.allocator);
    defer sched.deinit();
    const noop = struct {
        fn run(_: *engine.SystemContext) !void {}
    }.run;
    try sched.addSystem(.{ .name = "trigger", .run = noop, .thread_affinity = .worker, .triggers_observers = true });
    try sched.addSystem(.{ .name = "neighbor", .run = noop, .thread_affinity = .worker });
    var plan = try sched.parallelBatches(.update);
    defer plan.deinit();
    try testing.expectEqual(@as(usize, 2), plan.batchCount());
    try testing.expectEqual(@as(usize, 1), plan.batch(0).len);
    try testing.expectEqual(@as(usize, 1), plan.batch(1).len);
}

test "World.setGuidNamespace partitions GUIDs and is rejected once entities exist" {
    var a = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer a.deinit();
    var b = engine.World.init(testing.allocator, .{ .index = 1, .generation = 1 });
    defer b.deinit();
    try a.setGuidNamespace(0xA);
    try b.setGuidNamespace(0xB);
    const ea = try a.spawn();
    const eb = try b.spawn();
    const ga = a.getGuid(ea).?;
    const gb = b.getGuid(eb).?;
    try testing.expect(ga != gb);
    try testing.expectEqual(@as(u64, 0xA), @as(u64, @truncate(ga >> 64)));
    try testing.expectEqual(@as(u64, 0xB), @as(u64, @truncate(gb >> 64)));
    try testing.expectError(error.WorldNotEmpty, a.setGuidNamespace(0xC));
}

test "World.findByGuid is indexed, world-local, and tracks restore, rollback, despawn and teardown" {
    var a = engine.World.init(testing.allocator, .{ .index = 10, .generation = 1 });
    defer a.deinit();
    var b = engine.World.init(testing.allocator, .{ .index = 11, .generation = 1 });
    defer b.deinit();
    try a.setGuidNamespace(0xA);
    try b.setGuidNamespace(0xB);

    const first = try a.spawn();
    const second = try a.spawn();
    const first_guid = a.getGuid(first).?;
    const second_guid = a.getGuid(second).?;
    try testing.expectEqual(first, a.findByGuid(first_guid).?);
    try testing.expect(a.findByGuid(second_guid).? == second);
    try testing.expect(b.findByGuid(first_guid) == null);
    try testing.expect(a.findByGuid(b.getGuid(try b.spawn()).?) == null);

    // Reject a GUID that duplicates an unchanged live entity without modifying the index.
    const duplicate_restore = [_]engine.World.GuidRestoreRecord{.{ .entity = first, .guid = second_guid }};
    try testing.expectError(error.DuplicateEntityGuid, a.restoreGuids(&duplicate_restore, null));
    try testing.expectEqual(first, a.findByGuid(first_guid).?);
    try testing.expectEqual(second, a.findByGuid(second_guid).?);

    const restored_guid: engine.EntityGuid = (@as(u128, 0xC) << 64) | 77;
    try a.restoreGuids(&.{.{ .entity = first, .guid = restored_guid }}, null);
    try testing.expect(a.findByGuid(first_guid) == null);
    try testing.expectEqual(first, a.findByGuid(restored_guid).?);

    var snapshot = engine.World.Snapshot.init(testing.allocator);
    defer snapshot.deinit();
    try snapshot.capture(&a);
    try testing.expect(try a.despawn(first));
    try testing.expect(a.findByGuid(restored_guid) == null);
    snapshot.restore(&a);
    try testing.expectEqual(first, a.findByGuid(restored_guid).?);

    a.destroyEntities();
    try testing.expect(a.findByGuid(restored_guid) == null);
    try testing.expect(a.findByGuid(second_guid) == null);
}

test "World GUID-index allocation failure leaves spawn unchanged" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var world = engine.World.init(failing.allocator(), .{ .index = 12, .generation = 1 });
    defer world.deinit();

    try testing.expectError(error.OutOfMemory, world.spawn());
    try testing.expectEqual(@as(usize, 0), world.entity_count);
    try testing.expectEqual(@as(usize, 0), world.guid_to_entity.count());
    try testing.expect(world.findByGuid(1) == null);
}

test "handles from another World are rejected and generations keep the world tag" {
    var a = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer a.deinit();
    var b = engine.World.init(testing.allocator, .{ .index = 7, .generation = 1 });
    defer b.deinit();
    _ = try a.registerComponent(Health);
    _ = try b.registerComponent(Health);

    const ea = try a.spawn();
    const eb = try b.spawn();
    try a.set(ea, Health, .{ .hp = 1 });
    try b.set(eb, Health, .{ .hp = 2 });
    // Same slot index in both worlds, yet neither accepts the other's handle.
    try testing.expectEqual(ea.index, eb.index);
    try testing.expect(a.isAlive(ea) and b.isAlive(eb));
    try testing.expect(!a.isAlive(eb));
    try testing.expect(!b.isAlive(ea));
    try testing.expect(a.getConst(eb, Health) == null);
    try testing.expectError(error.InvalidEntity, b.set(ea, Health, .{}));

    // Recycling bumps only the low 24 bits; the tag survives and stale handles stay dead.
    _ = try b.despawn(eb);
    const eb2 = try b.spawn();
    try testing.expectEqual(eb.index, eb2.index);
    try testing.expectEqual(eb.generation >> 24, eb2.generation >> 24);
    try testing.expect(eb.generation != eb2.generation);
    try testing.expect(!b.isAlive(eb));
    try testing.expect(b.isAlive(eb2));
    try testing.expectEqual(@as(u32, 7), eb2.generation >> 24);
    // World 0 keeps untagged handles (binary compatible with existing data).
    try testing.expectEqual(@as(u32, 0), ea.generation >> 24);
}

var removed_seen: u32 = 0;
fn observeRemoved(ctx: *engine.SystemContext) !void {
    var it = ctx.removedSince(Health);
    while (it.next()) |_| removed_seen += 1;
}

test "removed-component events: remove, despawn, per-system visibility, and pruning" {
    removed_seen = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.world.enableChangeTracking(Health);
    try app.addSystem(.{ .name = "obs.removed", .stage = .update, .run = observeRemoved });

    const a = try app.world.spawn();
    const b = try app.world.spawn();
    const c = try app.world.spawn();
    for ([_]engine.EntityHandle{ a, b, c }) |e| try app.world.set(e, Health, .{});

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 0), removed_seen);

    try testing.expect(try app.world.remove(a, Health)); // explicit removal
    _ = try app.world.despawn(b); // despawn also reports
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), removed_seen);

    // Already observed: not reported again, and the log gets pruned.
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), removed_seen);
    const pool = app.world.pools.get(engine.World.comptimeTypeId(Health)).?;
    try testing.expectEqual(@as(usize, 0), pool.removed_log.items.len);

    // Removing something that was never there logs nothing.
    try testing.expect(!(try app.world.remove(a, Health)));
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), removed_seen);
}

test "disabled and gated systems advance removal cursors so logs stay pruned" {
    removed_seen = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(RemovalCursorGate, .{});
    try app.world.enableChangeTracking(Health);
    try app.addSystem(.{ .name = "removed.gated", .stage = .update, .run = observeRemoved, .run_if = removalCursorGateOpen });
    try app.addSystem(.{ .name = "removed.disabled", .stage = .update, .run = observeRemoved });
    try app.addSystem(.{ .name = "removed.render_extract", .stage = .render_extract, .run = observeRemoved });
    try app.scheduler.setSystemEnabled("removed.disabled", false);
    const entity = try app.world.spawn();
    try app.world.set(entity, Health, .{});

    for (0..20) |_| {
        _ = try app.world.remove(entity, Health);
        try app.world.set(entity, Health, .{});
        try app.tick(1.0 / 60.0);
        const pool = app.world.pools.get(engine.World.comptimeTypeId(Health)).?;
        try testing.expect(pool.removed_log.items.len <= 1);
    }
    app.resources.get(RemovalCursorGate).?.open = true;
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 0), removed_seen);
}

var parallel_removed_a: std.atomic.Value(u32) = .init(0);
var parallel_removed_b: std.atomic.Value(u32) = .init(0);

fn observeRemovedParallelA(ctx: *engine.SystemContext) !void {
    var it = ctx.removedSince(Health);
    while (it.next()) |_| _ = parallel_removed_a.fetchAdd(1, .acq_rel);
}

fn observeRemovedParallelB(ctx: *engine.SystemContext) !void {
    var it = ctx.removedSince(Health);
    while (it.next()) |_| _ = parallel_removed_b.fetchAdd(1, .acq_rel);
}

test "parallel systems use individual cursors for removed-component queries" {
    parallel_removed_a.store(0, .release);
    parallel_removed_b.store(0, .release);
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
    defer threaded.deinit();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.world.enableChangeTracking(Health);
    try app.addSystem(.{
        .name = "removed.parallel.a",
        .stage = .pre_update,
        .run = observeRemovedParallelA,
        .thread_affinity = .worker,
        .reads = &.{"removed.a"},
    });
    try app.addSystem(.{
        .name = "removed.parallel.b",
        .stage = .pre_update,
        .run = observeRemovedParallelB,
        .thread_affinity = .worker,
        .reads = &.{"removed.b"},
    });
    app.scheduler.setParallel(threaded.io());
    try app.initialize();
    const entity = try app.world.spawn();
    try app.world.set(entity, Health, .{});
    _ = try app.world.remove(entity, Health);
    app.world.query_since = app.world.tick;
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), parallel_removed_a.load(.acquire));
    try testing.expectEqual(@as(u32, 1), parallel_removed_b.load(.acquire));
}

test "fixed-only stepping prunes logs without startup, update, or shutdown consumers pinning them" {
    removed_seen = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.world.enableChangeTracking(Health);
    try app.addSystem(.{ .name = "removed.startup", .stage = .startup, .run = parallelNoop });
    try app.addSystem(.{ .name = "removed.update", .stage = .update, .run = observeRemoved });
    try app.addSystem(.{ .name = "removed.shutdown", .stage = .shutdown, .run = parallelNoop });
    const entity = try app.world.spawn();
    try app.world.set(entity, Health, .{});
    try app.initialize();

    for (0..1000) |_| {
        _ = try app.world.remove(entity, Health);
        try app.world.set(entity, Health, .{});
        try app.tickFixed();
        const pool = app.world.pools.get(engine.World.comptimeTypeId(Health)).?;
        try testing.expect(pool.removed_log.items.len <= 1);
    }
    try testing.expectEqual(@as(u32, 0), removed_seen);
}

const RemovalCursorGate = struct { open: bool = false };
fn removalCursorGateOpen(ctx: *const engine.SystemContext) bool {
    return ctx.resources.get(RemovalCursorGate).?.open;
}

fn burstEventsA(ctx: *engine.SystemContext) !void {
    for (1..4) |id| try ctx.events.post(.{ .name = "parallel.burst", .payload = "", .entity_handle = id });
}

fn burstEventsB(ctx: *engine.SystemContext) !void {
    for (4..7) |id| try ctx.events.post(.{ .name = "parallel.burst", .payload = "", .entity_handle = id });
}

fn parallelNoop(_: *engine.SystemContext) !void {}

test "parallel event view allocation failure cleans initialized worker buffers" {
    // The parallel-run buffers are retained by the scheduler and grow on the first parallel run, so fail each
    // allocation of that run in turn (the plan is compiled by a serial warm-up). Every failure must surface as
    // `OutOfMemory` without leaking worker buffers, and the sweep ends with a run that needs no failing allocation.
    // The systems do not allocate: `FailingAllocator` is not thread-safe, so worker allocations through it race.
    var fail_offset: usize = 0;
    while (fail_offset < 256) : (fail_offset += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
        defer threaded.deinit();
        var app = engine.App.init(failing.allocator(), .{});
        defer app.deinit();
        try app.addSystem(.{
            .name = "parallel.oom.a",
            .stage = .fixed_update,
            .run = parallelNoop,
            .thread_affinity = .worker,
            .reads = &.{"oom.a"},
        });
        try app.addSystem(.{
            .name = "parallel.oom.b",
            .stage = .fixed_update,
            .run = parallelNoop,
            .thread_affinity = .worker,
            .reads = &.{"oom.b"},
        });
        try app.initialize();
        try app.tick(1.0 / 60.0); // Serial warm-up: compiles and caches the stage plan.
        app.scheduler.setParallel(threaded.io());
        failing.fail_index = failing.alloc_index + fail_offset;
        if (app.tick(1.0 / 60.0)) |_| {
            // A run may absorb an allocation failure (a dropped worker event); only a clean run ends the sweep.
            if (!failing.has_induced_failure) break;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    } else return error.TestUnexpectedResult;
    try testing.expect(fail_offset > 0);
}

test "parallel event buffers preserve serial overflow semantics per policy" {
    const Recorder = struct {
        ids: [3]u64 = undefined,
        len: usize = 0,
        fn onEvent(raw: ?*anyopaque, event: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.ids[self.len] = event.entity_handle;
            self.len += 1;
        }
    };
    const cases = .{
        .{ .policy = engine.events.OverflowPolicy.drop_newest, .expected = [_]u64{ 1, 2, 3 } },
        .{ .policy = engine.events.OverflowPolicy.drop_oldest, .expected = [_]u64{ 4, 5, 6 } },
    };
    inline for (cases) |case| {
        var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
        defer threaded.deinit();
        var app = engine.App.init(testing.allocator, .{
            .event_queue_capacity = 3,
            .event_overflow_policy = case.policy,
        });
        defer app.deinit();
        var recorder = Recorder{};
        _ = try app.events.subscribe(1, "parallel.burst", Recorder.onEvent, &recorder);
        try app.addSystem(.{
            .name = "parallel.burst.a",
            .stage = .fixed_update,
            .run = burstEventsA,
            .thread_affinity = .worker,
            .reads = &.{"burst.a"},
        });
        try app.addSystem(.{
            .name = "parallel.burst.b",
            .stage = .fixed_update,
            .run = burstEventsB,
            .thread_affinity = .worker,
            .reads = &.{"burst.b"},
        });
        app.scheduler.setParallel(threaded.io());
        try app.tick(1.0 / 60.0);
        try testing.expectEqual(@as(usize, 3), recorder.len);
        try testing.expectEqual(case.expected, recorder.ids);
        try testing.expectEqual(@as(u64, 6), app.events.total_posted);
        try testing.expectEqual(@as(u64, 3), app.events.dropped_events);
    }
}

fn unevenBurstA(ctx: *engine.SystemContext) !void {
    for (0..80) |id| try ctx.events.post(.{ .name = "parallel.uneven", .payload = "", .entity_handle = id });
}

fn unevenBurstB(ctx: *engine.SystemContext) !void {
    for (1000..1010) |id| try ctx.events.post(.{ .name = "parallel.uneven", .payload = "", .entity_handle = id });
}

test "parallel event buffers borrow unused capacity from lower-volume systems" {
    const Recorder = struct {
        ids: [100]u64 = undefined,
        len: usize = 0,
        fn onEvent(raw: ?*anyopaque, event: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.ids[self.len] = event.entity_handle;
            self.len += 1;
        }
    };
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
    defer threaded.deinit();
    var app = engine.App.init(testing.allocator, .{ .event_queue_capacity = 100 });
    defer app.deinit();
    var recorder = Recorder{};
    _ = try app.events.subscribe(1, "parallel.uneven", Recorder.onEvent, &recorder);
    try app.addSystem(.{
        .name = "parallel.uneven.a",
        .stage = .fixed_update,
        .run = unevenBurstA,
        .thread_affinity = .worker,
        .reads = &.{"uneven.a"},
    });
    try app.addSystem(.{
        .name = "parallel.uneven.b",
        .stage = .fixed_update,
        .run = unevenBurstB,
        .thread_affinity = .worker,
        .reads = &.{"uneven.b"},
    });
    app.scheduler.setParallel(threaded.io());
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(usize, 90), recorder.len);
    for (0..80) |id| try testing.expectEqual(@as(u64, id), recorder.ids[id]);
    for (0..10) |i| try testing.expectEqual(@as(u64, 1000 + i), recorder.ids[80 + i]);
    try testing.expectEqual(@as(u64, 90), app.events.total_posted);
    try testing.expectEqual(@as(u64, 0), app.events.dropped_events);
}

test "parallel event posts match serial order when capacity is sufficient" {
    const Recorder = struct {
        ids: [6]u64 = undefined,
        len: usize = 0,
        fn onEvent(raw: ?*anyopaque, event: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.ids[self.len] = event.entity_handle;
            self.len += 1;
        }
    };
    inline for (.{
        .{ .parallel = false, .fallback = false },
        .{ .parallel = true, .fallback = false },
        .{ .parallel = true, .fallback = true },
    }) |case| {
        var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
        defer threaded.deinit();
        var app = engine.App.init(testing.allocator, .{
            .event_queue_capacity = 8,
            .parallel_event_buffer_budget_bytes = if (case.fallback) 0 else engine.scheduler.Scheduler.default_parallel_event_buffer_budget_bytes,
        });
        defer app.deinit();
        var recorder = Recorder{};
        _ = try app.events.subscribe(1, "parallel.burst", Recorder.onEvent, &recorder);
        try app.addSystem(.{
            .name = "parallel.burst.a",
            .stage = .fixed_update,
            .run = burstEventsA,
            .thread_affinity = .worker,
            .reads = &.{"burst.a"},
        });
        try app.addSystem(.{
            .name = "parallel.burst.b",
            .stage = .fixed_update,
            .run = burstEventsB,
            .thread_affinity = .worker,
            .reads = &.{"burst.b"},
        });
        if (case.parallel) app.scheduler.setParallel(threaded.io());
        try app.tick(1.0 / 60.0);
        try testing.expectEqual(@as(usize, 6), recorder.len);
        try testing.expectEqual([_]u64{ 1, 2, 3, 4, 5, 6 }, recorder.ids);
        try testing.expectEqual(@as(u64, 6), app.events.total_posted);
        try testing.expectEqual(@as(u64, 0), app.events.dropped_events);
    }
}

const PC1 = struct { v: u64 = 0 };
const PC2 = struct { v: u64 = 0 };
const PC3 = struct { v: u64 = 0 };
const PC4 = struct { v: u64 = 0 };

fn addSystem(comptime C: type, comptime delta: u64) engine.scheduler.SystemFn {
    return struct {
        fn run(ctx: *engine.SystemContext) !void {
            var q = try ctx.query(.{ .write = .{C} });
            defer q.deinit();
            while (q.next()) |row| row.write(C).v += delta;
        }
    }.run;
}

fn spawnerSystem(ctx: *engine.SystemContext) !void {
    for (0..5) |i| {
        const e = try ctx.commands.spawn();
        try ctx.commands.set(e, PC1, .{ .v = 1000 + i });
    }
}

fn spawnerSystem2(ctx: *engine.SystemContext) !void {
    for (0..3) |i| {
        const e = try ctx.commands.spawn();
        try ctx.commands.set(e, PC2, .{ .v = 2000 + i });
    }
}

fn buildParallelWorld(app: *engine.App, parallel: bool) !void {
    for (0..2000) |_| {
        const e = try app.world.spawn();
        try app.world.set(e, PC1, .{});
        try app.world.set(e, PC2, .{});
        try app.world.set(e, PC3, .{});
        try app.world.set(e, PC4, .{});
    }
    const aff: engine.scheduler.ThreadAffinity = if (parallel) .worker else .main;
    try app.addSystem(.{ .name = "p1", .run = addSystem(PC1, 1), .writes = &.{"PC1"}, .thread_affinity = aff });
    try app.addSystem(.{ .name = "p2", .run = addSystem(PC2, 2), .writes = &.{"PC2"}, .thread_affinity = aff });
    try app.addSystem(.{ .name = "p3", .run = addSystem(PC3, 3), .writes = &.{"PC3"}, .thread_affinity = aff });
    try app.addSystem(.{ .name = "p4", .run = addSystem(PC4, 4), .writes = &.{"PC4"}, .thread_affinity = aff });
    try app.addSystem(.{ .name = "spawn1", .run = spawnerSystem, .thread_affinity = aff, .reads = &.{"X1"} });
    try app.addSystem(.{ .name = "spawn2", .run = spawnerSystem2, .thread_affinity = aff, .reads = &.{"X2"} });
}

fn sumOf(world: *engine.World, comptime C: type) !u64 {
    var q = try world.query(.{ .read = .{C} });
    defer q.deinit();
    var total: u64 = 0;
    while (q.next()) |row| total += row.read(C).v;
    return total;
}

test "parallel scheduler matches serial execution exactly (components, commands, entity count)" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
    defer threaded.deinit();

    var serial = engine.App.init(testing.allocator, .{});
    defer serial.deinit();
    try buildParallelWorld(&serial, false);
    var par = engine.App.init(testing.allocator, .{});
    defer par.deinit();
    try buildParallelWorld(&par, true);
    par.scheduler.setParallel(threaded.io());

    for (0..20) |_| {
        try serial.tick(1.0 / 60.0);
        try par.tick(1.0 / 60.0);
    }
    try testing.expectEqual(serial.world.entity_count, par.world.entity_count);
    try testing.expectEqual(@as(usize, 2000 + 20 * 8), par.world.entity_count);
    inline for (.{ PC1, PC2, PC3, PC4 }) |C| {
        try testing.expectEqual(try sumOf(&serial.world, C), try sumOf(&par.world, C));
    }
    // Absolute check so "both wrong the same way" is impossible. PC1 over 20 ticks:
    // 2000 original entities * 20 increments, plus 5 spawned per tick (values 1000..1004, sum 5010)
    // that then receive one increment per remaining tick: 5 * (0 + 1 + ... + 19).
    const expected_pc1: u64 = 2000 * 20 + 20 * 5010 + 5 * 190;
    try testing.expectEqual(expected_pc1, try sumOf(&par.world, PC1));
}

var barrier_arrived: std.atomic.Value(u32) = .init(0);
var barrier_all_met: std.atomic.Value(u32) = .init(0);

fn barrierSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    _ = barrier_arrived.fetchAdd(1, .acq_rel);
    var spins: u32 = 0;
    // Only returns early when all three systems are inside at the same time.
    while (barrier_arrived.load(.acquire) < 3 and spins < 200_000_000) : (spins += 1) std.atomic.spinLoopHint();
    if (barrier_arrived.load(.acquire) >= 3) _ = barrier_all_met.fetchAdd(1, .acq_rel);
}

test "parallel scheduler really runs eligible systems concurrently" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
    defer threaded.deinit();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    barrier_arrived.store(0, .release);
    barrier_all_met.store(0, .release);
    try app.addSystem(.{ .name = "b1", .run = barrierSystem, .thread_affinity = .worker, .reads = &.{"r1"} });
    try app.addSystem(.{ .name = "b2", .run = barrierSystem, .thread_affinity = .any, .reads = &.{"r2"} });
    try app.addSystem(.{ .name = "b3", .run = barrierSystem, .thread_affinity = .worker, .reads = &.{"r3"} });
    app.scheduler.setParallel(threaded.io());
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 3), barrier_all_met.load(.acquire));
}

const ParallelRunGate = struct { enabled: bool = true };
var parallel_skipped_count: std.atomic.Value(u32) = .init(0);
var parallel_active_a_count: std.atomic.Value(u32) = .init(0);
var parallel_active_b_count: std.atomic.Value(u32) = .init(0);

fn neverRunInParallel(_: *const engine.SystemContext) bool {
    return false;
}

fn gateRunInParallel(ctx: *const engine.SystemContext) bool {
    return ctx.resources.get(ParallelRunGate).?.enabled;
}

fn parallelSkippedSystem(_: *engine.SystemContext) !void {
    _ = parallel_skipped_count.fetchAdd(1, .acq_rel);
}

fn parallelActiveSystemA(_: *engine.SystemContext) !void {
    _ = parallel_active_a_count.fetchAdd(1, .acq_rel);
}

fn parallelActiveSystemB(_: *engine.SystemContext) !void {
    _ = parallel_active_b_count.fetchAdd(1, .acq_rel);
}

test "parallel run_if skips and reactivates indexed command buffers safely" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
    defer threaded.deinit();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(ParallelRunGate, .{});
    parallel_skipped_count.store(0, .release);
    parallel_active_a_count.store(0, .release);
    parallel_active_b_count.store(0, .release);
    try app.addSystem(.{
        .name = "parallel.skipped",
        .run = parallelSkippedSystem,
        .run_if = neverRunInParallel,
        .thread_affinity = .worker,
        .reads = &.{"gate.0"},
    });
    try app.addSystem(.{
        .name = "parallel.active.a",
        .run = parallelActiveSystemA,
        .run_if = gateRunInParallel,
        .thread_affinity = .worker,
        .reads = &.{"gate.1"},
    });
    try app.addSystem(.{
        .name = "parallel.active.b",
        .run = parallelActiveSystemB,
        .run_if = gateRunInParallel,
        .thread_affinity = .worker,
        .reads = &.{"gate.2"},
    });
    app.scheduler.setParallel(threaded.io());

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 0), parallel_skipped_count.load(.acquire));
    try testing.expectEqual(@as(u32, 1), parallel_active_a_count.load(.acquire));
    try testing.expectEqual(@as(u32, 1), parallel_active_b_count.load(.acquire));

    app.resources.get(ParallelRunGate).?.enabled = false;
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), parallel_active_a_count.load(.acquire));
    try testing.expectEqual(@as(u32, 1), parallel_active_b_count.load(.acquire));

    app.resources.get(ParallelRunGate).?.enabled = true;
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), parallel_active_a_count.load(.acquire));
    try testing.expectEqual(@as(u32, 2), parallel_active_b_count.load(.acquire));
}

fn badStructuralSystem(ctx: *engine.SystemContext) !void {
    _ = try ctx.world.spawn(); // forbidden while systems run concurrently
}

fn okSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
}

test "parallel phase rejects direct structural mutation and reports it deterministically" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
    defer threaded.deinit();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addSystem(.{ .name = "ok1", .run = okSystem, .thread_affinity = .worker, .reads = &.{"a"} });
    try app.addSystem(.{ .name = "bad", .run = badStructuralSystem, .thread_affinity = .worker, .reads = &.{"b"} });
    try app.addSystem(.{ .name = "ok2", .run = okSystem, .thread_affinity = .worker, .reads = &.{"c"} });
    app.scheduler.setParallel(threaded.io());
    try testing.expectError(error.MutationDuringParallelPhase, app.tick(1.0 / 60.0));
    // The phase flag is always cleared, so the main thread can mutate again afterwards.
    try testing.expect(!app.world.parallel_phase);
    _ = try app.world.spawn();

    // The same system on the main thread (serial) is allowed to spawn.
    var serial = engine.App.init(testing.allocator, .{});
    defer serial.deinit();
    try serial.addSystem(.{ .name = "bad", .run = badStructuralSystem, .thread_affinity = .main });
    try serial.tick(1.0 / 60.0);
    try testing.expectEqual(@as(usize, 1), serial.world.entity_count);
}

test "property: parallel scheduler equals serial for random system sets" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
    defer threaded.deinit();
    const iterations = fuzzEnv("ZENGY_FUZZ_ITER", 6);
    var prng = std.Random.DefaultPrng.init(fuzzEnv("ZENGY_FUZZ_SEED", 0xBADC0DE));
    const rng = prng.random();

    for (0..iterations) |_| {
        const deltas = [4]u64{ rng.intRangeAtMost(u64, 1, 9), rng.intRangeAtMost(u64, 1, 9), rng.intRangeAtMost(u64, 1, 9), rng.intRangeAtMost(u64, 1, 9) };
        const entities = rng.intRangeAtMost(usize, 1, 400);
        const ticks = rng.intRangeAtMost(usize, 1, 6);
        const spawns = rng.intRangeAtMost(usize, 0, 4);
        var sums: [2][4]u64 = undefined;
        var counts: [2]usize = undefined;
        for (0..2) |mode| {
            var app = engine.App.init(testing.allocator, .{});
            defer app.deinit();
            for (0..entities) |_| {
                const e = try app.world.spawn();
                try app.world.set(e, PC1, .{});
                try app.world.set(e, PC2, .{});
                try app.world.set(e, PC3, .{});
                try app.world.set(e, PC4, .{});
            }
            const aff: engine.scheduler.ThreadAffinity = if (mode == 1) .worker else .main;
            // Systems are comptime functions, so the random deltas pick from a fixed set.
            try app.addSystem(.{ .name = "a", .run = addSystem(PC1, 1), .writes = &.{"PC1"}, .thread_affinity = aff });
            try app.addSystem(.{ .name = "b", .run = addSystem(PC2, 2), .writes = &.{"PC2"}, .thread_affinity = aff });
            try app.addSystem(.{ .name = "c", .run = addSystem(PC3, 3), .writes = &.{"PC3"}, .thread_affinity = aff });
            try app.addSystem(.{ .name = "d", .run = addSystem(PC4, 4), .writes = &.{"PC4"}, .thread_affinity = aff });
            if (spawns > 0) try app.addSystem(.{ .name = "s", .run = spawnerSystem, .thread_affinity = aff, .reads = &.{"X"} });
            if (mode == 1) app.scheduler.setParallel(threaded.io());
            for (0..ticks) |_| try app.tick(1.0 / 60.0);
            counts[mode] = app.world.entity_count;
            sums[mode] = .{ try sumOf(&app.world, PC1), try sumOf(&app.world, PC2), try sumOf(&app.world, PC3), try sumOf(&app.world, PC4) };
        }
        _ = deltas;
        try testing.expectEqual(counts[0], counts[1]);
        try testing.expectEqualSlices(u64, &sums[0], &sums[1]);
    }
}

fn churnSystem(ctx: *engine.SystemContext) !void {
    // Despawn the oldest few entities and spawn replacements every frame.
    var victims: [4]engine.EntityHandle = undefined;
    var n: usize = 0;
    {
        var q = try ctx.query(.{ .read = .{Health} });
        defer q.deinit();
        while (q.next()) |row| {
            if (n == victims.len) break;
            victims[n] = row.entity;
            n += 1;
        }
    }
    for (victims[0..n]) |v| try ctx.commands.despawn(v);
    for (0..4) |i| {
        const e = try ctx.commands.spawn();
        try ctx.commands.set(e, Health, .{ .hp = @intCast(i) });
        try ctx.commands.set(e, Shield, .{});
    }
}

var soak_removed_seen: u64 = 0;
fn soakObserver(ctx: *engine.SystemContext) !void {
    var it = ctx.removedSince(Health);
    while (it.next()) |_| soak_removed_seen += 1;
}

test "soak: long churn keeps entity slots, pools, and logs bounded (and leaks nothing)" {
    soak_removed_seen = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.world.enableChangeTracking(Health);
    _ = try app.registerComponent(Shield);
    try app.addSystem(.{ .name = "churn", .run = churnSystem });
    try app.addSystem(.{ .name = "observe", .run = soakObserver, .after = &.{"churn"} });
    for (0..64) |i| {
        const e = try app.world.spawn();
        try app.world.set(e, Health, .{ .hp = @intCast(i) });
        try app.world.set(e, Shield, .{});
    }

    const frames = 20_000;
    var max_slots: usize = 0;
    var max_log: usize = 0;
    for (0..frames) |_| {
        try app.tick(1.0 / 60.0);
        max_slots = @max(max_slots, app.world.generations.items.len);
        const pool = app.world.pools.get(engine.World.comptimeTypeId(Health)).?;
        max_log = @max(max_log, pool.removed_log.items.len);
    }
    try testing.expectEqual(@as(usize, 64), app.world.entity_count);
    // Slots are recycled through the free list instead of growing for 80k spawns.
    try testing.expect(max_slots <= 64 + 16);
    // The removal log is pruned every frame, so it never accumulates.
    try testing.expect(max_log <= 16);
    // Every despawn was observed exactly once by the system that tracks removals.
    try testing.expectEqual(@as(u64, frames) * 4 - 4, soak_removed_seen); // last frame's removals land after the final observe
    // Dense storage matches the live entity count (no orphaned components).
    inline for (.{ Health, Shield }) |C| {
        const pool = app.world.pools.get(engine.World.comptimeTypeId(C)).?;
        try testing.expectEqual(@as(usize, 64), pool.dense_entities.items.len);
    }
}

test "TypeRegistry serializeWorld and deserializeWorld remap EntityRef and preserve enum/asset/fixed_str64" {
    var reg = engine.reflection.TypeRegistry.init(testing.allocator);
    defer reg.deinit();

    const schema = try reg.registerSchema("game", "NodeMeta", 1, .blittable, &.{
        .{ .name = "kind", .field_type = .enum_u32_t },
        .{ .name = "target", .field_type = .entity_ref_t },
        .{ .name = "asset_id", .field_type = .asset_ref_t },
        .{ .name = "label", .field_type = .fixed_str64_t },
    });

    var src_world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer src_world.deinit();
    try src_world.setGuidNamespace(2);
    _ = try src_world.registerDynamicComponent("game.NodeMeta", schema.byte_size);

    const dummy = try src_world.spawn();
    const target_e = try src_world.spawn();
    const owner_e = try src_world.spawn();
    const target_guid = src_world.getGuid(target_e).?;
    const owner_guid = src_world.getGuid(owner_e).?;
    const source_next_guid = src_world.guidHighWatermark();
    _ = try src_world.despawn(dummy); // shift indices so dst_world spawns at different indices

    const owner_bytes = try testing.allocator.alloc(u8, schema.byte_size);
    defer testing.allocator.free(owner_bytes);
    @memset(owner_bytes, 0);
    var lbl: [64]u8 = @splat(0);
    @memcpy(lbl[0..6], "Player");
    try engine.reflection.TypeRegistry.setField(schema, owner_bytes, "kind", .{ .enum_u32_t = 2 });
    try engine.reflection.TypeRegistry.setField(schema, owner_bytes, "target", .{ .entity_ref_t = target_e });
    try engine.reflection.TypeRegistry.setField(schema, owner_bytes, "asset_id", .{ .asset_ref_t = 0xDEADBEEF_CAFEBABE });
    try engine.reflection.TypeRegistry.setField(schema, owner_bytes, "label", .{ .fixed_str64_t = lbl });
    try src_world.setRaw(owner_e, schema.component_type_id, owner_bytes);

    const target_bytes = try testing.allocator.alloc(u8, schema.byte_size);
    defer testing.allocator.free(target_bytes);
    @memset(target_bytes, 0);
    try engine.reflection.TypeRegistry.setField(schema, target_bytes, "kind", .{ .enum_u32_t = 1 });
    try engine.reflection.TypeRegistry.setField(schema, target_bytes, "target", .{ .entity_ref_t = engine.EntityHandle.invalid });
    try engine.reflection.TypeRegistry.setField(schema, target_bytes, "asset_id", .{ .asset_ref_t = 42 });
    try src_world.setRaw(target_e, schema.component_type_id, target_bytes);

    var blob: std.ArrayList(u8) = .empty;
    defer blob.deinit(testing.allocator);
    try reg.serializeWorld(testing.allocator, &src_world, &blob);

    var dst_world = engine.World.init(testing.allocator, .{ .index = 2, .generation = 1 });
    defer dst_world.deinit();
    try dst_world.setGuidNamespace(1);
    _ = try dst_world.registerDynamicComponent("game.NodeMeta", schema.byte_size);

    const spawned = try reg.deserializeWorld(testing.allocator, &dst_world, blob.items, .{});
    try testing.expectEqual(@as(usize, 2), spawned);
    try testing.expectEqual(source_next_guid, dst_world.guidHighWatermark());

    var found_owner = false;
    for (dst_world.generations.items, 0..) |gen, idx| {
        const h = engine.EntityHandle{ .index = @intCast(idx), .generation = gen };
        if (!dst_world.isAlive(h)) continue;
        const raw = dst_world.getRaw(h, schema.component_type_id) orelse continue;
        const kind = (try engine.reflection.TypeRegistry.getField(schema, raw, "kind")).enum_u32_t;
        if (kind == 2) {
            found_owner = true;
            try testing.expectEqual(owner_guid, dst_world.getGuid(h).?);
            const asset_id = (try engine.reflection.TypeRegistry.getField(schema, raw, "asset_id")).asset_ref_t;
            const label = (try engine.reflection.TypeRegistry.getField(schema, raw, "label")).fixed_str64_t;
            const remapped_target = (try engine.reflection.TypeRegistry.getField(schema, raw, "target")).entity_ref_t;
            try testing.expectEqual(@as(u64, 0xDEADBEEF_CAFEBABE), asset_id);
            try testing.expectEqualStrings("Player", label[0..6]);
            try testing.expect(dst_world.isAlive(remapped_target));
            try testing.expectEqual(target_guid, dst_world.getGuid(remapped_target).?);
            const tgt_raw = dst_world.getRaw(remapped_target, schema.component_type_id).?;
            try testing.expectEqual(@as(u32, 1), (try engine.reflection.TypeRegistry.getField(schema, tgt_raw, "kind")).enum_u32_t);
        }
    }
    try testing.expect(found_owner);
    const following_entity = try dst_world.spawn();
    try testing.expectEqual(source_next_guid, dst_world.getGuid(following_entity).?);
}

test "world snapshots reject older formats instead of applying compatibility fallbacks" {
    var registry = engine.reflection.TypeRegistry.init(testing.allocator);
    defer registry.deinit();

    var source = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer source.deinit();
    var snapshot: std.ArrayList(u8) = .empty;
    defer snapshot.deinit(testing.allocator);
    try registry.serializeWorld(testing.allocator, &source, &snapshot);
    std.mem.writeInt(u32, snapshot.items[8..12], 2, .little);

    var restored = engine.World.init(testing.allocator, .{ .index = 3, .generation = 1 });
    defer restored.deinit();
    try testing.expectError(error.UnsupportedWorldVersion, registry.deserializeWorld(testing.allocator, &restored, snapshot.items, .{}));
    try testing.expectEqual(@as(usize, 0), restored.generations.items.len);
}

test "world snapshots retain unresolved GUID references until another region is restored" {
    var registry = engine.reflection.TypeRegistry.init(testing.allocator);
    defer registry.deinit();
    const schema = try registry.registerSchema("game", "PortalLink", 1, .blittable, &.{
        .{ .name = "destination", .field_type = .entity_ref_t },
    });

    var source = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer source.deinit();
    _ = try source.registerDynamicComponent("game.PortalLink", schema.byte_size);
    const target = try source.spawn();
    const owner = try source.spawn();
    const target_guid = source.getGuid(target).?;
    const owner_guid = source.getGuid(owner).?;
    var component: [@sizeOf(engine.EntityHandle)]u8 = undefined;
    @memcpy(&component, std.mem.asBytes(&target));
    try source.setRaw(owner, schema.component_type_id, &component);

    var owner_region: std.ArrayList(u8) = .empty;
    defer owner_region.deinit(testing.allocator);
    try registry.serializeWorldFiltered(testing.allocator, &source, &owner_region, .{ .entities = &.{owner} });

    var target_region: std.ArrayList(u8) = .empty;
    defer target_region.deinit(testing.allocator);
    try registry.serializeWorldFiltered(testing.allocator, &source, &target_region, .{ .entities = &.{target} });

    var restored = engine.World.init(testing.allocator, .{ .index = 5, .generation = 1 });
    defer restored.deinit();
    _ = try restored.registerDynamicComponent("game.PortalLink", schema.byte_size);
    try testing.expectEqual(@as(usize, 1), try registry.deserializeWorld(testing.allocator, &restored, owner_region.items, .{}));
    try testing.expectEqual(@as(usize, 0), try restored.resolvePendingEntityReferences());

    var unresolved_copy: std.ArrayList(u8) = .empty;
    defer unresolved_copy.deinit(testing.allocator);
    const restored_owner = engine.EntityHandle{ .index = 0, .generation = restored.generations.items[0] };
    try registry.serializeWorldFiltered(testing.allocator, &restored, &unresolved_copy, .{ .entities = &.{restored_owner} });

    try testing.expectEqual(@as(usize, 1), try registry.deserializeWorld(testing.allocator, &restored, target_region.items, .{}));
    try testing.expectEqual(@as(usize, 1), try restored.resolvePendingEntityReferences());
    try testing.expectEqual(owner_guid, restored.getGuid(restored_owner).?);
    const restored_link = restored.getRaw(restored_owner, schema.component_type_id).?;
    const resolved_target = std.mem.bytesToValue(engine.EntityHandle, restored_link);
    try testing.expectEqual(target_guid, restored.getGuid(resolved_target).?);
}

test "world snapshots exclude visibility-gated entities unless explicitly opted in" {
    var registry = engine.reflection.TypeRegistry.init(testing.allocator);
    defer registry.deinit();
    var source = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer source.deinit();
    var gate: engine.VisibilityGate = .{};
    const staged = try source.spawnGated(&gate);
    try testing.expect(source.isAlive(staged));
    try testing.expect(!source.isVisible(staged));

    var ordinary: std.ArrayList(u8) = .empty;
    defer ordinary.deinit(testing.allocator);
    try registry.serializeWorld(testing.allocator, &source, &ordinary);
    var ordinary_copy = engine.World.init(testing.allocator, .{ .index = 1, .generation = 1 });
    defer ordinary_copy.deinit();
    try testing.expectEqual(@as(usize, 0), try registry.deserializeWorld(testing.allocator, &ordinary_copy, ordinary.items, .{}));

    var rejected: std.ArrayList(u8) = .empty;
    defer rejected.deinit(testing.allocator);
    try testing.expectError(error.InvalidEntityHandle, registry.serializeWorldFiltered(testing.allocator, &source, &rejected, .{ .entities = &.{staged} }));
    try testing.expectEqual(@as(usize, 0), rejected.items.len);

    var included: std.ArrayList(u8) = .empty;
    defer included.deinit(testing.allocator);
    try registry.serializeWorldFiltered(testing.allocator, &source, &included, .{ .entities = &.{staged}, .include_hidden_entities = true });
    var included_copy = engine.World.init(testing.allocator, .{ .index = 2, .generation = 1 });
    defer included_copy.deinit();
    try testing.expectEqual(@as(usize, 1), try registry.deserializeWorld(testing.allocator, &included_copy, included.items, .{}));
}

test "pending GUID references resolve for staged entities before the visibility gate opens" {
    var registry = engine.reflection.TypeRegistry.init(testing.allocator);
    defer registry.deinit();
    const schema = try registry.registerSchema("game", "RegionLink", 1, .blittable, &.{
        .{ .name = "target", .field_type = .entity_ref_t },
    });
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var gate: engine.VisibilityGate = .{};
    const component_type = try world.registerDynamicComponent("game.RegionLink", schema.byte_size);
    const target = try world.spawnGated(&gate);
    const owner = try world.spawnGated(&gate);
    const target_guid = world.getGuid(target).?;
    const owner_guid = world.getGuid(owner).?;
    const zeroed: [@sizeOf(engine.EntityHandle)]u8 = @splat(0);
    try world.setRaw(owner, component_type, &zeroed);
    try world.appendPendingEntityReferences(&.{.{
        .owner_guid = owner_guid,
        .target_guid = target_guid,
        .component_type_id = component_type,
        .field_offset = 0,
    }});

    try testing.expectEqual(@as(usize, 1), try world.resolvePendingEntityReferencesForGate(&gate));
    const resolved = std.mem.bytesToValue(engine.EntityHandle, world.getRawConst(owner, component_type).?);
    try testing.expectEqual(target, resolved);
    try testing.expect(!world.isVisible(owner));
    try testing.expect(!world.isVisible(target));
    gate.setActive(true);
    try testing.expect(world.isVisible(owner));
    try testing.expect(world.isVisible(target));
}

test "world snapshots preserve 10k persistent references across restart" {
    const entity_count = 10_000;
    var registry = engine.reflection.TypeRegistry.init(testing.allocator);
    defer registry.deinit();
    const schema = try registry.registerSchema("stress", "Link", 1, .blittable, &.{
        .{ .name = "target", .field_type = .entity_ref_t },
    });

    var source = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer source.deinit();
    _ = try source.registerDynamicComponent("stress.Link", schema.byte_size);
    const entities = try testing.allocator.alloc(engine.EntityHandle, entity_count);
    defer testing.allocator.free(entities);
    for (entities) |*entity| entity.* = try source.spawn();

    for (entities, 0..) |entity, index| {
        var bytes: [@sizeOf(engine.EntityHandle)]u8 = undefined;
        const target = entities[if (index + 1 == entity_count) 0 else index + 1];
        @memcpy(&bytes, std.mem.asBytes(&target));
        try source.setRaw(entity, schema.component_type_id, &bytes);
    }

    var snapshot: std.ArrayList(u8) = .empty;
    defer snapshot.deinit(testing.allocator);
    try registry.serializeWorld(testing.allocator, &source, &snapshot);

    var restored = engine.World.init(testing.allocator, .{ .index = 7, .generation = 1 });
    defer restored.deinit();
    _ = try restored.registerDynamicComponent("stress.Link", schema.byte_size);
    try testing.expectEqual(@as(usize, entity_count), try registry.deserializeWorld(testing.allocator, &restored, snapshot.items, .{}));
    for ([_]usize{ 0, 127, 4096, 9999 }) |index| {
        const owner = engine.EntityHandle{ .index = @intCast(index), .generation = restored.generations.items[index] };
        const raw = restored.getRaw(owner, schema.component_type_id).?;
        const target = std.mem.bytesToValue(engine.EntityHandle, raw);
        const target_index = if (index + 1 == entity_count) 0 else index + 1;
        try testing.expectEqual(source.getGuid(entities[target_index]).?, restored.getGuid(target).?);
    }
}

test "AppConfig.enable_parallel configures and tears down parallel scheduler automatically" {
    var app = engine.App.init(testing.allocator, .{
        .enable_parallel = true,
        .parallel_threads = 2,
    });
    defer app.deinit();

    const Counter = struct { n: u32 = 0 };
    _ = try app.world.registerComponent(Counter);
    const e = try app.world.spawn();
    try app.world.set(e, Counter, .{ .n = 1 });

    const sys = struct {
        fn run(ctx: *engine.SystemContext) !void {
            var q = try ctx.query(.{ .write = .{Counter} });
            defer q.deinit();
            while (q.next()) |row| row.write(Counter).n += 1;
        }
    }.run;
    try app.addSystem(.{ .name = "inc", .thread_affinity = .any, .writes = &.{"Counter"}, .run = sys });

    try app.initialize();
    try testing.expect(app.parallel_io != null);
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), app.world.getConst(e, Counter).?.n);
}

test "Time, Stopwatch, Timer, and Scheduler run_if conditions" {
    var sw = engine.Stopwatch{};
    sw.tick(0.25);
    sw.paused = true;
    sw.tick(1.0);
    try testing.expectApproxEqAbs(@as(f32, 0.25), sw.elapsed_s, 1e-6);
    sw.reset();
    try testing.expectApproxEqAbs(@as(f32, 0.0), sw.elapsed_s, 1e-6);

    var once = engine.Timer.init(0.5, .once);
    once.tick(0.3);
    try testing.expect(!once.finished());
    try testing.expect(!once.justFinished());
    try testing.expectApproxEqAbs(@as(f32, 0.6), once.fraction(), 1e-5);
    once.tick(0.3);
    try testing.expect(once.finished());
    try testing.expect(once.justFinished());
    once.tick(0.1);
    try testing.expect(!once.justFinished());

    var rep = engine.Timer.init(0.25, .repeating);
    rep.tick(0.6);
    try testing.expect(rep.justFinished());
    try testing.expectEqual(@as(u32, 2), rep.timesFinishedThisTick());
    try testing.expectApproxEqAbs(@as(f32, 0.1), rep.elapsed_s, 1e-5);

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    const Gate = struct { allow: bool = false, hits: u32 = 0 };
    try app.resources.insert(Gate, .{});

    const cond = struct {
        fn check(ctx: *const engine.SystemContext) bool {
            const g = ctx.resources.getConst(Gate) orelse return false;
            return g.allow;
        }
    }.check;
    const sys = struct {
        fn run(ctx: *engine.SystemContext) !void {
            ctx.resources.get(Gate).?.hits += 1;
        }
    }.run;
    try app.addSystem(.{ .name = "gated", .run = sys, .run_if = cond });

    try app.tick(0.5);
    try testing.expectEqual(@as(u32, 0), app.resources.getConst(Gate).?.hits);
    try testing.expectApproxEqAbs(@as(f64, 0.5), app.resources.getConst(engine.Time).?.elapsed_s, 1e-5);

    app.resources.get(Gate).?.allow = true;
    app.resources.get(engine.Time).?.paused = true;
    try app.tick(0.25);
    try testing.expectEqual(@as(u32, 1), app.resources.getConst(Gate).?.hits);
    try testing.expectApproxEqAbs(@as(f32, 0.0), app.resources.getConst(engine.Time).?.delta_s, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 0.5), app.resources.getConst(engine.Time).?.elapsed_s, 1e-5);
}

test "time helpers keep extreme finite inputs and counters representable" {
    var clock = engine.Time{ .time_scale = std.math.floatMax(f32) };
    clock.advance(std.math.floatMax(f32), std.math.floatMax(f32));
    try testing.expect(std.math.isFinite(clock.delta_s));
    try testing.expectEqual(std.math.floatMax(f32), clock.delta_s);
    try testing.expect(std.math.isFinite(clock.elapsed_s));
    try testing.expect(std.math.isFinite(clock.real_elapsed_s));

    var stopwatch = engine.Stopwatch{ .elapsed_s = std.math.floatMax(f32) };
    stopwatch.tick(std.math.floatMax(f32));
    try testing.expectEqual(std.math.floatMax(f32), stopwatch.elapsed_s);

    var timer = engine.Timer.init(std.math.floatMin(f32), .repeating);
    timer.tick(std.math.floatMax(f32));
    try testing.expectEqual(std.math.maxInt(u32), timer.timesFinishedThisTick());
    try testing.expect(std.math.isFinite(timer.elapsed_s));
    try testing.expect(timer.elapsed_s < timer.duration_s);

    var scaled = engine.Clock{ .time_scale = std.math.floatMax(f32) };
    scaled.advance(std.math.floatMax(f32));
    try testing.expect(std.math.isFinite(scaled.delta_s));
    try testing.expect(std.math.isFinite(scaled.elapsed_s));
}

test "custom clock domains scale and pause independently" {
    var clocks = engine.ClockRegistry.init(testing.allocator);
    defer clocks.deinit();
    const gameplay = try clocks.getOrCreate("gameplay");
    gameplay.time_scale = 0.5;
    const ui_clock = try clocks.getOrCreate("ui");
    ui_clock.paused = true;
    clocks.advance(2);
    clocks.setFixedDelta(0.1);
    try testing.expectApproxEqAbs(@as(f32, 1), gameplay.delta_s, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 1), gameplay.elapsed_s, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 2), gameplay.real_elapsed_s, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), ui_clock.delta_s, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 2), ui_clock.real_elapsed_s, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.05), gameplay.fixed_delta_s, 1e-6);
    try testing.expect(clocks.remove("ui"));
    try testing.expect(clocks.get("ui") == null);
}

test "App advances registered clocks from frame and fixed deltas" {
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 0.01 });
    defer app.deinit();
    try app.tick(0.02);
    const clock = try app.resources.get(engine.ClockRegistry).?.getOrCreate("combat");
    clock.time_scale = 2;
    try app.tick(0.03);
    try testing.expectApproxEqAbs(@as(f64, 0.06), clock.elapsed_s, 1e-6);
    try app.tickFixed();
    try testing.expectApproxEqAbs(@as(f64, 0.08), clock.elapsed_s, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.02), clock.fixed_delta_s, 1e-6);
}

test "zero duration one-shot completes once until reset" {
    var timer = engine.Timer.init(0, .once);
    timer.tick(1);
    try testing.expect(timer.justFinished());
    timer.tick(1);
    try testing.expect(!timer.justFinished());
    timer.reset();
    timer.tick(1);
    try testing.expect(timer.justFinished());
}

/// Counts the free (never used, not tombstoned) slots of a std hash map.
fn freeHashMapSlots(map: anytype) usize {
    if (map.capacity() == 0) return 0;
    var free: usize = 0;
    for (map.metadata.?[0..map.capacity()]) |slot| {
        if (slot.isFree()) free += 1;
    }
    return free;
}

test "spawn/despawn churn keeps free slots in the GUID index" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var handles: [1000]engine.EntityHandle = undefined;
    for (&handles) |*handle| handle.* = try world.spawn();
    for (0..20) |_| {
        for (&handles) |*handle| {
            try testing.expect(try world.despawn(handle.*));
            handle.* = try world.spawn();
        }
    }
    for (handles) |handle| try testing.expectEqual(handle, world.findByGuid(world.getGuid(handle).?).?);
    // GUIDs are never reused: without purging, every slot without a live entry ends as a tombstone and each spawn
    // and each missed lookup probes the whole table.
    const map = &world.guid_to_entity;
    try testing.expect(freeHashMapSlots(map) * 2 >= map.capacity() - map.count());
}

test "setRaw accepts component bytes that live in the same pool" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const tid = try world.registerDynamicComponent("game.Aliased", 64);
    try world.enableChangeTrackingRaw(tid);
    const pattern: [64]u8 = @splat(7);
    const first = try world.spawn();
    try world.setRaw(first, tid, &pattern);

    // Enough inserts to move the dense storage several times while the source points into it.
    for (0..300) |_| {
        const copy = try world.spawn();
        try world.setRaw(copy, tid, world.getRawConst(first, tid).?);
        try testing.expectEqualSlices(u8, &pattern, world.getRawConst(copy, tid).?);
        const prepared = try world.spawn();
        try world.setRawPrepared(prepared, tid, world.getRawConst(copy, tid).?);
        try testing.expectEqualSlices(u8, &pattern, world.getRawConst(prepared, tid).?);
    }
    // Replacing a component with its own bytes is a no-op copy.
    try world.setRaw(first, tid, world.getRawConst(first, tid).?);
    try testing.expectEqualSlices(u8, &pattern, world.getRawConst(first, tid).?);
}

const PendingLink = struct { to: engine.EntityHandle = .{ .index = 0, .generation = 0 } };

fn pendingLinkRef(world: *const engine.World, owner: engine.EntityHandle, target: engine.EntityHandle, type_id: engine.ComponentTypeId, offset: usize) engine.World.PendingEntityReference {
    return .{ .owner_guid = world.getGuid(owner).?, .target_guid = world.getGuid(target).?, .component_type_id = type_id, .field_offset = offset };
}

test "an invalid pending reference is dropped and does not block the others" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const tid = try world.registerComponent(PendingLink);
    const bare = try world.spawn();
    const owner = try world.spawn();
    const target = try world.spawn();
    try world.set(owner, PendingLink, .{});
    try world.appendPendingEntityReferences(&.{
        pendingLinkRef(&world, bare, target, tid, 0),
        pendingLinkRef(&world, owner, target, tid, @sizeOf(PendingLink)),
        pendingLinkRef(&world, owner, target, tid, 0),
    });

    try testing.expectEqual(@as(usize, 1), try world.resolvePendingEntityReferences());
    try testing.expectEqual(target, world.getConst(owner, PendingLink).?.to);
    try testing.expectEqual(@as(usize, 0), world.pending_entity_references.items.len);
    try testing.expectEqual(@as(u64, 2), world.dropped_entity_references);
}

test "despawning a visible owner forgets its pending references and a hidden owner keeps them" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const tid = try world.registerComponent(PendingLink);
    var gate: engine.VisibilityGate = .{};
    const dead = try world.spawn();
    const streamed = try world.spawnGated(&gate);
    gate.setActive(true);
    const target = try world.spawn();
    const target_guid = world.getGuid(target).?;
    const streamed_guid = world.getGuid(streamed).?;
    try world.appendPendingEntityReferences(&.{
        pendingLinkRef(&world, dead, target, tid, 0),
        pendingLinkRef(&world, streamed, target, tid, 0),
    });

    _ = try world.despawn(dead);
    try testing.expectEqual(@as(usize, 1), world.pending_entity_references.items.len);
    // A region hides its entities before it unloads them, and they come back with the same GUID.
    gate.setActive(false);
    _ = try world.despawn(streamed);
    try testing.expectEqual(target_guid, world.pendingEntityReference(streamed_guid, tid, 0).?);

    const returned = try world.spawnGated(&gate);
    gate.setActive(true);
    try world.set(returned, PendingLink, .{});
    try world.restoreGuids(&.{.{ .entity = returned, .guid = streamed_guid }}, null);
    try testing.expectEqual(@as(usize, 1), try world.resolvePendingEntityReferences());
    try testing.expectEqual(target, world.getConst(returned, PendingLink).?.to);

    try world.appendPendingEntityReferences(&.{pendingLinkRef(&world, returned, target, tid, 0)});
    world.destroyEntities();
    try testing.expectEqual(@as(usize, 0), world.pending_entity_references.items.len);
}

test "DelayedCommands applies each buffer on its frame, in schedule order, and keeps the rest queued" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    var queue = engine.DelayedCommands.init(testing.allocator);
    defer queue.deinit();

    const target = try app.world.spawn();
    var late = engine.CommandBuffer.init(testing.allocator);
    try late.set(target, Position, .{ .x = 2 });
    try queue.schedule(2, late); // the queue owns `late` from here on
    var soon = engine.CommandBuffer.init(testing.allocator);
    try soon.set(target, Velocity, .{ .x = 1 });
    try queue.schedule(0, soon);
    try testing.expectEqual(@as(usize, 2), queue.pendingCount());

    // Zero delay applies on the next call; a delay of two applies on the second call.
    try queue.advance(&app.world, &app.events);
    try testing.expect(app.world.has(target, Velocity));
    try testing.expect(!app.world.has(target, Position));
    try testing.expectEqual(@as(usize, 1), queue.pendingCount());

    try queue.advance(&app.world, &app.events);
    try testing.expectEqual(@as(f32, 2), app.world.get(target, Position).?.x);
    try testing.expectEqual(@as(usize, 0), queue.pendingCount());
}

test "DelayedCommands with nothing queued is a no-op" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    var queue = engine.DelayedCommands.init(testing.allocator);
    defer queue.deinit();
    try queue.advance(&app.world, &app.events);
    try testing.expectEqual(@as(usize, 0), queue.pendingCount());
}
