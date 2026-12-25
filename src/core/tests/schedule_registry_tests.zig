const std = @import("std");
const engine = @import("engine");
const testing = std.testing;
const params = engine.system_params;
const OwnedByAccess = struct {};
const LikesAccess = struct {};

// Counters are file-level so each system can record what it saw. Every test resets the ones it uses.
var manual_runs: u32 = 0;
var manual_delta: f32 = 0.0;
var late_runs: u32 = 0;
var substep_runs: u32 = 0;
var fixed_runs: u32 = 0;
var typed_runs: u32 = 0;
var order_trace: [4]u8 = undefined;
var order_len: usize = 0;
var gated_runs: u32 = 0;
var reentry_error: ?anyerror = null;
var mutation_error: ?anyerror = null;
var parallel_a: u32 = 0;
var parallel_b: u32 = 0;
var app_handle: ?*engine.App = null;
var inner_id: engine.ScheduleId = engine.ScheduleId.invalid;
var run_schedule_event_target: ?*engine.App = null;
var run_schedule_event_id: engine.ScheduleId = engine.ScheduleId.invalid;
var run_schedule_event_shutdown_error: ?anyerror = null;
var run_schedule_event_nested_error: ?anyerror = null;

fn runScheduleEventTeardown(_: ?*anyopaque, _: engine.EventEnvelope) void {
    run_schedule_event_target.?.tryShutdown() catch |err| {
        run_schedule_event_shutdown_error = err;
    };
    run_schedule_event_target.?.runSchedule(run_schedule_event_id, .{}) catch |err| {
        run_schedule_event_nested_error = err;
    };
}

const ReplayA = struct { value: u64 = 0xA11CE };
const ReplayB = struct { value: u64 = 0xB0B };
const ReplayCombined = struct { value: u64 = 0xC0FFEE };
var replay_entity: engine.EntityHandle = undefined;

fn manualSystem(ctx: *engine.SystemContext) !void {
    manual_runs += 1;
    manual_delta = ctx.deltaSeconds();
}

fn lateSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    late_runs += 1;
}

fn substepSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    substep_runs += 1;
}

fn fixedSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    fixed_runs += 1;
}

fn typedSystem(time: params.Res(engine.Time)) !void {
    _ = time;
    typed_runs += 1;
}

fn traceA(ctx: *engine.SystemContext) !void {
    _ = ctx;
    order_trace[order_len] = 'a';
    order_len += 1;
}

fn traceB(ctx: *engine.SystemContext) !void {
    _ = ctx;
    order_trace[order_len] = 'b';
    order_len += 1;
}

fn neverRuns(ctx: *const engine.SystemContext) bool {
    _ = ctx;
    return false;
}

fn gatedSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    gated_runs += 1;
}

/// Tries to start another schedule from inside a running system and records the error.
fn reentrantSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    const app = app_handle.?;
    app.runSchedule(inner_id, .{}) catch |err| {
        reentry_error = err;
        return;
    };
}

/// Tries to tick the app from inside a running system and records the error.
fn tickFromSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    const app = app_handle.?;
    app.tick(0.01) catch |err| {
        reentry_error = err;
    };
}

/// Tries to register a schedule from inside a running system and records the error.
fn mutateFromSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    const app = app_handle.?;
    _ = app.registerSchedule(.{ .name = "during.run" }) catch |err| {
        mutation_error = err;
    };
}

fn parallelA(ctx: *engine.SystemContext) !void {
    _ = ctx;
    parallel_a += 1;
}

fn parallelB(ctx: *engine.SystemContext) !void {
    _ = ctx;
    parallel_b += 1;
}

fn replaySystemA(ctx: *engine.SystemContext) !void {
    const state = ctx.world.get(replay_entity, ReplayA) orelse return error.ReplayStateMissing;
    const dt: u64 = @intFromFloat(ctx.deltaSeconds() * 1_000_000);
    state.value = state.value *% 6_364_136_223_846_793_005 +% dt +% 1;
}

fn replaySystemB(ctx: *engine.SystemContext) !void {
    const state = ctx.world.get(replay_entity, ReplayB) orelse return error.ReplayStateMissing;
    const dt: u64 = @intFromFloat(ctx.deltaSeconds() * 1_000_000);
    state.value = state.value *% 2_862_933_555_777_941_757 +% (dt ^ 0x9E37);
}

fn replaySystemCombine(ctx: *engine.SystemContext) !void {
    const a = ctx.world.get(replay_entity, ReplayA) orelse return error.ReplayStateMissing;
    const b = ctx.world.get(replay_entity, ReplayB) orelse return error.ReplayStateMissing;
    const combined = ctx.world.get(replay_entity, ReplayCombined) orelse return error.ReplayStateMissing;
    combined.value = combined.value *% 0x100_0000_01B3 ^ (a.value +% std.math.rotl(u64, b.value, 17));
}

const ReplayResult = struct { a: u64, b: u64, combined: u64 };

fn runReplay(parallel: bool) !ReplayResult {
    var app = engine.App.init(testing.allocator, .{
        .enable_parallel = parallel,
        .parallel_threads = if (parallel) 2 else null,
    });
    defer app.deinit();

    replay_entity = try app.world.spawn();
    try app.world.set(replay_entity, ReplayA, .{});
    try app.world.set(replay_entity, ReplayB, .{});
    try app.world.set(replay_entity, ReplayCombined, .{});

    const schedule = try app.registerSchedule(.{ .name = "replay.deterministic", .execution = .manual });
    try app.addSystemToSchedule(schedule, .{
        .name = "replay.a",
        .run = replaySystemA,
        .writes = &.{"ReplayA"},
        .thread_affinity = .worker,
    });
    try app.addSystemToSchedule(schedule, .{
        .name = "replay.b",
        .run = replaySystemB,
        .writes = &.{"ReplayB"},
        .thread_affinity = .worker,
    });
    try app.addSystemToSchedule(schedule, .{
        .name = "replay.combine",
        .run = replaySystemCombine,
        .reads = &.{ "ReplayA", "ReplayB" },
        .writes = &.{"ReplayCombined"},
        .after = &.{ "replay.a", "replay.b" },
    });
    try app.initialize();

    for (0..32) |frame| {
        const dt = @as(f64, @floatFromInt(frame + 1)) / 120.0;
        try app.runSchedule(schedule, .{ .delta_seconds = dt });
    }
    if (parallel) try testing.expect(app.scheduler.stats.parallel_runs > 0);

    return .{
        .a = app.world.get(replay_entity, ReplayA).?.value,
        .b = app.world.get(replay_entity, ReplayB).?.value,
        .combined = app.world.get(replay_entity, ReplayCombined).?.value,
    };
}

/// A package outside core: it owns a manual schedule and one system, with no edit to the core enum.
const Package = struct {
    pub const id = "test.schedule.package";
    pub const version = "0.1.0";
    pub var schedule: engine.ScheduleId = engine.ScheduleId.invalid;

    pub fn build(app: *engine.App) !void {
        schedule = try app.registerSchedule(.{ .name = "package.prediction", .execution = .manual });
        try app.addSystemToSchedule(schedule, .{ .name = "package.predict", .run = manualSystem });
    }
};

/// A plugin whose build fails after `Package` has registered its schedule. It depends on `Package`, so
/// `Package` is built first and the failure rolls it back.
const FailingPlugin = struct {
    pub const id = "test.schedule.failing";
    pub const dependencies = .{Package};

    pub fn build(app: *engine.App) !void {
        _ = app;
        return error.PluginBuildFailed;
    }
};

test "default frame plan keeps the stage order and runs custom fixed schedules once per fixed tick" {
    fixed_runs = 0;
    substep_runs = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const substep = try app.registerSchedule(.{ .name = "frame.substep", .execution = .automatic, .domain = .fixed });
    try app.addSystemToSchedule(substep, .{ .name = "frame.substep.run", .run = substepSystem });
    try app.insertScheduleBefore(substep, engine.scheduler.stageId(.fixed_update));
    try app.addSystem(.{ .name = "frame.fixed", .stage = .fixed_update, .run = fixedSystem });
    try app.initialize();

    const plan = try app.scheduler.framePlan();
    try testing.expectEqual(@as(usize, 6), plan.entries.len);
    try testing.expect(plan.pre()[0].eql(engine.scheduler.stageId(.pre_update)));
    try testing.expectEqual(@as(usize, 2), plan.fixed().len);
    try testing.expect(plan.fixed()[0].eql(substep));
    try testing.expect(plan.fixed()[1].eql(engine.scheduler.stageId(.fixed_update)));
    try testing.expectEqual(@as(usize, 3), plan.post().len);

    try app.tick(0.11);
    // The custom fixed schedule and the stage fixed system run the same number of times: once per tick.
    try testing.expect(fixed_runs > 0);
    try testing.expectEqual(fixed_runs, substep_runs);
}

test "a manual schedule never runs from tick and runs once per runSchedule with its delta" {
    manual_runs = 0;
    manual_delta = 0.0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const prediction = try app.registerSchedule(.{ .name = "network.prediction", .execution = .manual });
    try app.addSystemToSchedule(prediction, .{ .name = "game.predict", .run = manualSystem });
    try app.initialize();
    for (0..3) |_| try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 0), manual_runs);

    try app.runSchedule(prediction, .{ .delta_seconds = 0.25 });
    try testing.expectEqual(@as(u32, 1), manual_runs);
    try testing.expectApproxEqAbs(@as(f32, 0.25), manual_delta, 1e-6);
    try app.runSchedule(prediction, .{ .delta_seconds = 0.5 });
    try testing.expectEqual(@as(u32, 2), manual_runs);
}

test "runSchedule execution boundary stays active while dispatching its events" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const schedule = try app.registerSchedule(.{ .name = "test.manual.events", .execution = .manual });
    try app.initialize();
    run_schedule_event_target = &app;
    run_schedule_event_id = schedule;
    run_schedule_event_shutdown_error = null;
    run_schedule_event_nested_error = null;
    defer run_schedule_event_target = null;
    _ = try app.events.subscribe(1, "schedule.done", runScheduleEventTeardown, null);
    try app.events.post(.{ .name = "schedule.done", .payload = "" });

    try app.runSchedule(schedule, .{});

    try testing.expectEqual(@as(?anyerror, error.AppExecutionInProgress), run_schedule_event_shutdown_error);
    try testing.expectEqual(@as(?anyerror, error.AppExecutionInProgress), run_schedule_event_nested_error);
    try testing.expectEqual(engine.AppState.initialized, app.state);

    run_schedule_event_shutdown_error = null;
    run_schedule_event_nested_error = null;
    try app.events.post(.{ .name = "schedule.done", .payload = "" });
    try testing.expectEqual(@as(usize, 1), app.drainEvents());
    try testing.expectEqual(@as(?anyerror, error.AppExecutionInProgress), run_schedule_event_shutdown_error);
    try testing.expectEqual(@as(?anyerror, error.AppExecutionInProgress), run_schedule_event_nested_error);
    run_schedule_event_shutdown_error = null;
    run_schedule_event_nested_error = null;
    try app.events.post(.{ .name = "schedule.done", .payload = "" });
    try testing.expectEqual(@as(usize, 1), app.events.drain());
    try testing.expectEqual(@as(?anyerror, error.AppExecutionInProgress), run_schedule_event_shutdown_error);
    try testing.expectEqual(@as(?anyerror, error.AppExecutionInProgress), run_schedule_event_nested_error);
    try testing.expectEqual(engine.AppState.initialized, app.state);
    try app.tryShutdown();
}

test "automatic custom schedules run once per frame after update and once per fixed tick when placed in the fixed block" {
    late_runs = 0;
    substep_runs = 0;
    fixed_runs = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const late = try app.registerSchedule(.{ .name = "frame.late", .execution = .automatic });
    try app.addSystemToSchedule(late, .{ .name = "frame.late.run", .run = lateSystem });
    try app.insertScheduleAfter(late, engine.scheduler.stageId(.update));
    const substep = try app.registerSchedule(.{ .name = "frame.substep2", .execution = .automatic, .domain = .fixed });
    try app.addSystemToSchedule(substep, .{ .name = "frame.substep2.run", .run = substepSystem });
    try app.insertScheduleBefore(substep, engine.scheduler.stageId(.fixed_update));
    try app.addSystem(.{ .name = "frame.fixed2", .stage = .fixed_update, .run = fixedSystem });
    try app.initialize();

    try app.tick(0.11);
    try testing.expectEqual(@as(u32, 1), late_runs);
    try testing.expectEqual(fixed_runs, substep_runs);
}

test "stale and unknown schedule ids are rejected after removal" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const first = try app.registerSchedule(.{ .name = "tmp.one", .execution = .manual });
    try app.initialize();
    try app.removeSchedule(first);
    try testing.expectError(error.UnknownSchedule, app.runSchedule(first, .{}));

    // Registering the same name again gives a new generation: the old id is stale, the new one works.
    const second = try app.registerSchedule(.{ .name = "tmp.one", .execution = .manual });
    try testing.expectError(error.StaleScheduleId, app.runSchedule(first, .{}));
    try testing.expectError(error.StaleScheduleId, app.removeSchedule(first));
    try app.runSchedule(second, .{});
    try testing.expectError(error.UnknownSchedule, app.runSchedule(engine.scheduler.stageId(.update), .{}));
}

test "reserved, duplicate, empty and fixed manual descriptors are refused" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try testing.expectError(error.ReservedScheduleName, app.registerSchedule(.{ .name = "update" }));
    try testing.expectError(error.InvalidScheduleName, app.registerSchedule(.{ .name = "" }));
    try testing.expectError(error.InvalidScheduleDescriptor, app.registerSchedule(.{ .name = "m", .domain = .fixed }));
    _ = try app.registerSchedule(.{ .name = "dup.name" });
    try testing.expectError(error.DuplicateSchedule, app.registerSchedule(.{ .name = "dup.name" }));
}

test "an edge that would close a cycle is refused with a diagnostic and leaves the schedules intact" {
    trace_reset();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const a = try app.registerSchedule(.{ .name = "cycle.a", .execution = .automatic });
    const b = try app.registerSchedule(.{ .name = "cycle.b", .execution = .automatic });
    try app.addSystemToSchedule(a, .{ .name = "cycle.a.run", .run = traceA });
    try app.addSystemToSchedule(b, .{ .name = "cycle.b.run", .run = traceB });
    try app.insertScheduleAfter(a, engine.scheduler.stageId(.update));
    try app.insertScheduleAfter(b, a);
    const diagnostics_before = app.diagnostics.count();

    // b before a would close a -> b -> a, so the edge is refused and nothing changes.
    try testing.expectError(error.ScheduleOrderCycle, app.insertScheduleBefore(b, a));
    try testing.expect(app.diagnostics.count() > diagnostics_before);
    try testing.expectEqual(@as(usize, 2), app.scheduler.schedules.edges.items.len);

    try app.initialize();
    try app.tick(0.01);
    try testing.expectEqualSlices(u8, "ab", order_trace[0..order_len]);
}

test "an automatic schedule without an edge fails initialization and the log names it" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    _ = try app.registerSchedule(.{ .name = "loose.schedule", .execution = .automatic });
    try testing.expectError(error.UnplacedSchedule, app.initialize());
    var found = false;
    var index: usize = 0;
    while (app.diagnostics.get(index)) |record| : (index += 1) {
        if (std.mem.indexOf(u8, record.message, "loose.schedule") != null) found = true;
    }
    try testing.expect(found);
}

test "a fixed-domain schedule placed after the frame stages fails initialization" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const late_fixed = try app.registerSchedule(.{ .name = "fixed.too.late", .execution = .automatic, .domain = .fixed });
    try app.insertScheduleAfter(late_fixed, engine.scheduler.stageId(.post_update));
    try testing.expectError(error.FixedDomainNotContiguous, app.initialize());
}

test "system sets, edges, run_if and typed parameters work inside a custom schedule" {
    trace_reset();
    gated_runs = 0;
    typed_runs = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const sched = try app.registerSchedule(.{ .name = "sets.schedule", .execution = .manual });
    try app.addSystemToSchedule(sched, .{ .name = "sets.first", .sets = &.{"input"}, .run = traceA });
    try app.addSystemToSchedule(sched, .{ .name = "sets.second", .after_sets = &.{"input"}, .run = traceB });
    try app.addSystemToSchedule(sched, .{ .name = "sets.gated", .run = gatedSystem, .run_if = neverRuns });
    try app.addTypedSystemToSchedule(sched, typedSystem, .{ .name = "sets.typed" });
    try app.initialize();

    var snap = try app.customScheduleSnapshot(testing.allocator, sched);
    defer snap.deinit();
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3 }, snap.order);
    try testing.expectEqual(@as(usize, 1), snap.edges.len);
    try testing.expectEqual(@as(usize, 0), snap.edges[0].from);
    try testing.expectEqual(@as(usize, 1), snap.edges[0].to);
    try testing.expect(snap.stage == null);
    try testing.expect(snap.schedule.eql(sched));

    try app.runSchedule(sched, .{});
    try testing.expectEqualSlices(u8, "ab", order_trace[0..order_len]);
    try testing.expectEqual(@as(u32, 0), gated_runs);
    try testing.expectEqual(@as(u32, 1), typed_runs);
}

test "reentrant runSchedule and tick from a running system are rejected" {
    reentry_error = null;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    app_handle = &app;
    defer app_handle = null;
    inner_id = try app.registerSchedule(.{ .name = "reentry.inner", .execution = .manual });
    try app.addSystemToSchedule(inner_id, .{ .name = "reentry.inner.run", .run = manualSystem });
    const outer = try app.registerSchedule(.{ .name = "reentry.outer", .execution = .manual });
    try app.addSystemToSchedule(outer, .{ .name = "reentry.outer.run", .run = reentrantSystem });
    try app.initialize();

    try app.runSchedule(outer, .{});
    try testing.expectEqual(@as(?anyerror, error.ReentrantScheduleRun), reentry_error);

    reentry_error = null;
    const ticker = try app.registerSchedule(.{ .name = "reentry.ticker", .execution = .manual });
    try app.addSystemToSchedule(ticker, .{ .name = "reentry.ticker.run", .run = tickFromSystem });
    try app.runSchedule(ticker, .{});
    try testing.expectEqual(@as(?anyerror, error.ReentrantScheduleRun), reentry_error);
}

test "registering a schedule from a running system is refused" {
    mutation_error = null;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    app_handle = &app;
    defer app_handle = null;
    const sched = try app.registerSchedule(.{ .name = "mutation.host", .execution = .manual });
    try app.addSystemToSchedule(sched, .{ .name = "mutation.host.run", .run = mutateFromSystem });
    try app.initialize();
    try app.runSchedule(sched, .{});
    try testing.expectEqual(@as(?anyerror, error.ScheduleMutationDuringRun), mutation_error);
    try testing.expectEqual(@as(usize, 1), app.scheduler.schedules.records.items.len);
}

test "a package adds its own schedule without editing the core enum, and a failing init removes it" {
    manual_runs = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(Package);
    try app.initialize();
    try app.runSchedule(Package.schedule, .{ .delta_seconds = 0.1 });
    try testing.expectEqual(@as(u32, 1), manual_runs);
    try testing.expectEqual(@as(usize, 1), app.scheduler.schedules.records.items.len);

    var failing = engine.App.init(testing.allocator, .{});
    defer failing.deinit();
    try failing.addPlugin(FailingPlugin);
    try testing.expectError(error.PluginBuildFailed, failing.initialize());
    // The package's schedule and system were registered during build; the rollback revokes both.
    try testing.expectEqual(@as(usize, 0), failing.scheduler.schedules.records.items.len);
    try testing.expectEqual(@as(usize, 0), failing.scheduler.custom.items.len);
    try testing.expect(!failing.scheduler.hasSystem("package.predict"));
}

test "removing a schedule that an edge still names is refused until the edge is removed" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const placed = try app.registerSchedule(.{ .name = "placed.one", .execution = .automatic });
    try app.addSystemToSchedule(placed, .{ .name = "placed.one.run", .run = lateSystem });
    try app.insertScheduleAfter(placed, engine.scheduler.stageId(.update));
    try testing.expectError(error.ScheduleInUse, app.removeSchedule(placed));
    try app.removeScheduleEdge(engine.scheduler.stageId(.update), placed);
    try app.removeSchedule(placed);
    try testing.expectEqual(@as(usize, 0), app.scheduler.schedules.records.items.len);
    try testing.expect(!app.scheduler.hasSystem("placed.one.run"));
}

test "owner-scoped removal drops the foreign placement edge around an owned schedule and reports it" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const owned = try app.scheduler.registerSchedule(.{ .name = "owned.by.nine", .execution = .automatic }, 9);
    try app.scheduler.addSystemToSchedule(owned, .{ .name = "owned.by.nine.run", .run = lateSystem, .owner_id = 9 });
    // Another owner (the application) placed the schedule after update, so the edge is foreign to owner 9.
    try app.scheduler.addScheduleEdge(0, engine.scheduler.stageId(.update), owned);
    const removal = try app.scheduler.removeSchedulesByOwner(9);
    try testing.expectEqual(@as(usize, 1), removal.systems);
    try testing.expectEqual(@as(usize, 1), removal.schedules);
    try testing.expectEqual(@as(usize, 0), removal.edges);
    try testing.expectEqual(@as(usize, 1), removal.foreign_edges);
    try testing.expectEqual(@as(usize, 0), app.scheduler.schedules.records.items.len);
    try testing.expectEqual(@as(usize, 0), app.scheduler.schedules.edges.items.len);
    try testing.expectEqual(@as(usize, 0), app.scheduler.custom.items.len);
    // Owner 0 never removes anything through owner-scoped removal.
    try testing.expectEqual(@as(usize, 0), (try app.scheduler.removeSchedulesByOwner(0)).schedules);
}

test "the frame plan is reused until the schedule topology changes" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const first = try app.scheduler.framePlan();
    const second = try app.scheduler.framePlan();
    try testing.expect(first == second);
    try testing.expectEqual(@as(usize, 5), first.entries.len);

    const extra = try app.registerSchedule(.{ .name = "plan.extra", .execution = .automatic });
    try app.insertScheduleAfter(extra, engine.scheduler.stageId(.update));
    const rebuilt = try app.scheduler.framePlan();
    try testing.expectEqual(@as(usize, 6), rebuilt.entries.len);
}

test "parallel and serial runs of a manual schedule give equal results" {
    parallel_a = 0;
    parallel_b = 0;
    var app = engine.App.init(testing.allocator, .{ .enable_parallel = true, .parallel_threads = 2 });
    defer app.deinit();
    const sched = try app.registerSchedule(.{ .name = "parallel.manual", .execution = .manual });
    try app.addSystemToSchedule(sched, .{ .name = "parallel.a", .thread_affinity = .worker, .run = parallelA });
    try app.addSystemToSchedule(sched, .{ .name = "parallel.b", .thread_affinity = .worker, .run = parallelB });
    try app.initialize();
    for (0..5) |_| try app.runSchedule(sched, .{});
    try testing.expectEqual(@as(u32, 5), parallel_a);
    try testing.expectEqual(@as(u32, 5), parallel_b);
    try testing.expect(app.scheduler.stats.parallel_runs > 0);
}

test "deterministic schedule replay matches between fresh serial and parallel runs" {
    const serial_first = try runReplay(false);
    const serial_replay = try runReplay(false);
    const parallel_first = try runReplay(true);
    const parallel_replay = try runReplay(true);

    try testing.expectEqual(serial_first, serial_replay);
    try testing.expectEqual(parallel_first, parallel_replay);
    try testing.expectEqual(serial_first, parallel_first);
}

test "relationship access keys separate relation types and conflict across reads and writes" {
    var sched = engine.scheduler.Scheduler.init(testing.allocator);
    defer sched.deinit();
    const owned_access = engine.access.relationships(.{OwnedByAccess});
    const likes_access = engine.access.relationships(.{LikesAccess});
    try testing.expectEqualStrings(owned_access[0], engine.access.relationships(.{OwnedByAccess})[0]);
    try testing.expect(!std.mem.eql(u8, owned_access[0], likes_access[0]));
    try testing.expect(std.mem.startsWith(u8, owned_access[0], "relationship:"));

    const noop = struct {
        fn run(_: *engine.SystemContext) !void {}
    }.run;
    try sched.addSystem(.{
        .name = "relation.write",
        .run = noop,
        .writes = owned_access,
        .thread_affinity = .worker,
    });
    try sched.addSystem(.{
        .name = "other_relation.write",
        .run = noop,
        .writes = likes_access,
        .thread_affinity = .worker,
    });
    try sched.addSystem(.{
        .name = "relation.read_a",
        .run = noop,
        .reads = owned_access,
        .thread_affinity = .worker,
    });
    try sched.addSystem(.{
        .name = "relation.read_b",
        .run = noop,
        .reads = owned_access,
        .thread_affinity = .worker,
    });

    var plan = try sched.parallelBatches(.update);
    defer plan.deinit();
    try testing.expectEqual(@as(usize, 2), plan.batchCount());
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, plan.batch(0));
    // The write runs before both readers in serial fallback order; the readers can share a parallel batch.
    try testing.expectEqualSlices(usize, &.{ 2, 3 }, plan.batch(1));
}

fn trace_reset() void {
    order_len = 0;
}

test "a manual schedule system ordered after a missing name fails startup and the log names the schedule" {
    manual_runs = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const id = try app.registerSchedule(.{ .name = "constrained.manual", .execution = .manual });
    try app.addSystemToSchedule(id, .{ .name = "constrained.run", .run = manualSystem, .after = &.{"missing.system"} });
    // Custom lanes are built eagerly, so the unknown name fails startup before any frame or run.
    try testing.expectError(error.UnknownSystemDependency, app.initialize());
    try testing.expectEqual(@as(u32, 0), manual_runs);

    var found = false;
    var index: usize = 0;
    while (app.diagnostics.get(index)) |record| : (index += 1) {
        if (std.mem.indexOf(u8, record.message, "constrained.manual") != null) found = true;
    }
    try testing.expect(found);
}

test "systems of a custom schedule can be disabled and enabled by name" {
    trace_reset();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const sched = try app.registerSchedule(.{ .name = "toggle.schedule", .execution = .manual });
    try app.addSystemToSchedule(sched, .{ .name = "toggle.first", .run = traceA });
    try app.addSystemToSchedule(sched, .{ .name = "toggle.second", .run = traceB, .after = &.{"toggle.first"} });
    try testing.expect(try app.disableSystem("toggle.first"));
    try app.initialize();

    try testing.expectEqual(@as(?bool, false), app.scheduler.isSystemEnabled("toggle.first"));
    try app.runSchedule(sched, .{});
    try testing.expectEqualSlices(u8, "b", order_trace[0..order_len]);

    try app.scheduler.setSystemEnabled("toggle.first", true);
    try testing.expectEqual(@as(?bool, true), app.scheduler.isSystemEnabled("toggle.first"));
    try app.runSchedule(sched, .{});
    try testing.expectEqualSlices(u8, "bab", order_trace[0..order_len]);
    try testing.expectError(error.UnknownSystem, app.scheduler.setSystemEnabled("toggle.missing", true));
    try testing.expectEqual(@as(?bool, null), app.scheduler.isSystemEnabled("toggle.missing"));
}
