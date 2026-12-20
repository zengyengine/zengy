//! Prism A07.1 schedule tests (`src/renderer/prism/tests/render_extract_schedule_tests.zig`): render extraction on the
//! named `render.extract` schedule. Everything here runs headless, without a window or GPU.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const prism = @import("prism");

const extract = prism.extract;
const schedule = prism.extract_schedule;
const ExtractState = schedule.ExtractState;
const ExtractDescriptor = extract.ExtractDescriptor;
const Res = engine.system_params.Res;
const ResMut = engine.system_params.ResMut;
const SystemContext = engine.SystemContext;

const dt: f64 = 1.0 / 60.0;

const WindSettings = struct { direction: f32, strength: f32 };
const WindUniform = struct { direction: f32, strength: f32 };

fn extractWind(source: *const WindSettings) WindUniform {
    return .{ .direction = source.direction, .strength = source.strength };
}

const Wind = extract.ComponentExtractor(WindSettings, WindUniform, extractWind, .{});

/// Shared state between the test body and the user systems below. Stored as an App resource.
const Probe = struct {
    entity: engine.EntityHandle = undefined,
    epoch_seen: u64 = 0,
    rows_seen: usize = 0,
};

/// User system that advances the wind source of the probe entity by one unit.
fn predict(ctx: *SystemContext, probe: ResMut(Probe)) anyerror!void {
    const source = ctx.get(probe.get().entity, WindSettings) orelse return error.MissingWindSource;
    source.direction += 1;
}

/// User system that records the epoch and the row count of the published wind lane at its position in the schedule.
fn observe(state: Res(ExtractState), probe: ResMut(Probe)) anyerror!void {
    const registry = &state.get().registry;
    probe.get().epoch_seen = registry.published_epoch;
    probe.get().rows_seen = registry.lane("weather.wind").?.count();
}

/// Extractor state for the failure tests: `fail` makes the callback return an error.
const Flaky = struct { fail: bool = false };

fn flakyExtract(ctx: ?*anyopaque, context: *extract.ExtractionContext) anyerror!void {
    const flaky: *const Flaky = @ptrCast(@alignCast(ctx.?));
    if (flaky.fail) return error.InjectedFailure;
    try context.emit(u32, 1, 10);
}

fn flakyDescriptor(name: []const u8, failure: extract.ExtractFailurePolicy, flaky: *Flaky) ExtractDescriptor {
    return .{ .name = name, .failure = failure, .lane = extract.laneOps(u32), .ctx = flaky, .run = flakyExtract };
}

fn spawnWind(app: *engine.App, direction: f32) !engine.EntityHandle {
    const entity = try app.world.spawn();
    try app.world.set(entity, WindSettings, .{ .direction = direction, .strength = 1 });
    return entity;
}

/// Returns the published rows of `name` as `T`. The App must have run the extractor at least once.
fn publishedRows(comptime T: type, app: *const engine.App, name: []const u8) []const extract.Row(T) {
    return app.resources.getConst(ExtractState).?.registry.lane(name).?.rows(T).?;
}

/// Returns the epoch of the last published frame.
fn publishedEpoch(app: *const engine.App) u64 {
    return app.resources.getConst(ExtractState).?.registry.published_epoch;
}

/// Returns whether a retained diagnostic of `subsystem` at `level_name` has a message that contains `needle`.
fn diagnosticLogged(app: *const engine.App, subsystem: []const u8, level_name: []const u8, needle: []const u8) bool {
    var index: usize = 0;
    while (app.diagnostics.get(index)) |record| : (index += 1) {
        if (std.mem.eql(u8, record.subsystem, subsystem) and
            std.mem.eql(u8, @tagName(record.level), level_name) and
            std.mem.indexOf(u8, record.message, needle) != null) return true;
    }
    return false;
}

test "install places render.extract after update and publishes once per automatic frame" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const id = try schedule.install(&app, .{});
    try app.tick(dt);
    try app.tick(dt);
    try app.tick(dt);
    try testing.expectEqual(@as(u64, 3), publishedEpoch(&app));

    const plan = try app.scheduler.framePlan();
    var extract_index: ?usize = null;
    var update_index: ?usize = null;
    for (plan.entries, 0..) |entry, index| {
        if (entry.eql(id)) extract_index = index;
        if (entry.eql(engine.scheduler.stageId(.update))) update_index = index;
    }
    try testing.expect(extract_index != null and update_index != null);
    try testing.expect(extract_index.? > update_index.?);
    // The stage enum keeps its seven values and the default pipeline is unchanged.
    try testing.expectEqual(@as(usize, 7), engine.Stage.count);
    try testing.expectEqual(@as(usize, 5), @backingInt(engine.Stage.render_extract));
}

test "a manual render.extract runs only through runSchedule, after the App is initialized" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const id = try schedule.install(&app, .{ .execution = .manual });
    try testing.expectError(error.InvalidAppState, app.runSchedule(id, .{}));

    try app.initialize();
    try app.tick(dt);
    try app.tick(dt);
    try testing.expectEqual(@as(u64, 0), publishedEpoch(&app));
    const plan = try app.scheduler.framePlan();
    for (plan.entries) |entry| try testing.expect(!entry.eql(id));

    try app.runSchedule(id, .{ .delta_seconds = dt });
    try testing.expectEqual(@as(u64, 1), publishedEpoch(&app));
    try app.tick(dt);
    try testing.expectEqual(@as(u64, 1), publishedEpoch(&app));
}

test "the automatic schedule does not run before the App starts or after shutdown" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const id = try schedule.install(&app, .{});
    try testing.expectError(error.InvalidAppState, app.runSchedule(id, .{}));
    try app.initialize();
    try testing.expectEqual(@as(u64, 0), publishedEpoch(&app));
    try app.tick(dt);
    try testing.expectEqual(@as(u64, 1), publishedEpoch(&app));
    app.shutdown();
    try testing.expectError(error.InvalidAppState, app.tick(dt));
    try testing.expectEqual(@as(u64, 1), publishedEpoch(&app));
}

test "an extractor with an after-edge sees the write of its user system in the same frame" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const id = try schedule.install(&app, .{});
    const entity = try spawnWind(&app, 0);
    try app.resources.insert(Probe, .{ .entity = entity });
    try app.addTypedSystemToSchedule(id, predict, .{ .name = "game.predict" });
    try schedule.registerExtractor(&app, Wind.descriptor("weather.wind", 0), &.{"game.predict"});

    try app.tick(dt);
    try testing.expectEqual(@as(f32, 1), publishedRows(WindUniform, &app, "weather.wind")[0].value.direction);
    try app.tick(dt);
    try testing.expectEqual(@as(f32, 2), publishedRows(WindUniform, &app, "weather.wind")[0].value.direction);
}

test "without an after-edge the extractor runs before the user system of the same frame" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const id = try schedule.install(&app, .{});
    const entity = try spawnWind(&app, 0);
    try app.resources.insert(Probe, .{ .entity = entity });
    try app.addTypedSystemToSchedule(id, predict, .{ .name = "game.predict" });
    try schedule.registerExtractor(&app, Wind.descriptor("weather.wind", 0), &.{});

    try app.tick(dt);
    try testing.expectEqual(@as(f32, 0), publishedRows(WindUniform, &app, "weather.wind")[0].value.direction);
    try app.tick(dt);
    try testing.expectEqual(@as(f32, 1), publishedRows(WindUniform, &app, "weather.wind")[0].value.direction);
}

test "a user system ordered after the publish system sees the lanes of its own frame" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const id = try schedule.install(&app, .{});
    _ = try spawnWind(&app, 1);
    try app.resources.insert(Probe, .{});
    try app.addTypedSystemToSchedule(id, observe, .{ .name = "game.observe", .after = &.{schedule.publish_system_name} });
    try schedule.registerExtractor(&app, Wind.descriptor("weather.wind", 0), &.{});

    try app.tick(dt);
    try app.tick(dt);
    const probe = app.resources.getConst(Probe).?;
    try testing.expectEqual(@as(u64, 2), probe.epoch_seen);
    try testing.expectEqual(@as(usize, 1), probe.rows_seen);
}

test "a user system ordered before the publish system sees the previous frame" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const id = try schedule.install(&app, .{});
    _ = try spawnWind(&app, 1);
    try app.resources.insert(Probe, .{});
    try app.addTypedSystemToSchedule(id, observe, .{ .name = "game.observe", .before = &.{schedule.publish_system_name} });
    try schedule.registerExtractor(&app, Wind.descriptor("weather.wind", 0), &.{});

    try app.tick(dt);
    try testing.expectEqual(@as(u64, 0), app.resources.getConst(Probe).?.epoch_seen);
    try app.tick(dt);
    const probe = app.resources.getConst(Probe).?;
    try testing.expectEqual(@as(u64, 1), probe.epoch_seen);
    try testing.expectEqual(@as(usize, 1), probe.rows_seen);
}

test "a cycle between an extractor and a user system fails initialization with the schedule diagnostic" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const id = try schedule.install(&app, .{});
    try app.resources.insert(Probe, .{});
    try app.addTypedSystemToSchedule(id, observe, .{ .name = "game.observe", .after = &.{schedule.publish_system_name} });
    // The extractor must run after `game.observe`, which itself runs after the publish system: a loop.
    try schedule.registerExtractor(&app, Wind.descriptor("weather.wind", 0), &.{"game.observe"});

    try testing.expectError(error.DependencyCycle, app.initialize());
    try testing.expect(diagnosticLogged(&app, "schedule", "err", "render.extract"));
    try testing.expect(diagnosticLogged(&app, "schedule", "err", "DependencyCycle"));
}

test "an after-edge to an unknown system fails initialization" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    _ = try schedule.install(&app, .{});
    try schedule.registerExtractor(&app, Wind.descriptor("weather.wind", 0), &.{"game.missing"});
    try testing.expectError(error.UnknownSystemDependency, app.initialize());
}

test "registration requires an installed schedule, rejects duplicates and leaves no gate behind" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try testing.expectError(error.ExtractScheduleNotInstalled, schedule.registerExtractor(&app, Wind.descriptor("weather.wind", 0), &.{}));
    _ = try schedule.install(&app, .{});
    try testing.expectError(error.ExtractScheduleAlreadyInstalled, schedule.install(&app, .{}));
    try schedule.registerExtractor(&app, Wind.descriptor("weather.wind", 0), &.{});
    // The duplicate is refused before its gate is added, so the unknown edge never reaches the scheduler.
    try testing.expectError(error.DuplicateExtractor, schedule.registerExtractor(&app, Wind.descriptor("weather.wind", 0), &.{"game.missing"}));
    try app.initialize();
}

const WindPlugin = struct {
    pub const id = "tests.render_extract_wind";
    pub fn build(app: *engine.App) !void {
        try schedule.registerExtractor(app, Wind.descriptor("weather.plugin", 0), &.{});
    }
};

test "an extractor registered by a plugin is unregistered when the App shuts down" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    _ = try schedule.install(&app, .{});
    try app.addPlugin(WindPlugin);
    _ = try spawnWind(&app, 1);
    try app.tick(dt);
    try testing.expectEqual(@as(usize, 1), publishedRows(WindUniform, &app, "weather.plugin").len);

    app.shutdown();
    try testing.expect(app.resources.getConst(ExtractState).?.registry.lane("weather.plugin") == null);
}

test "keep_previous publishes the frame with the stale lane and logs a warning" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    _ = try schedule.install(&app, .{});
    var flaky = Flaky{};
    try schedule.registerExtractor(&app, flakyDescriptor("weather.flaky", .keep_previous, &flaky), &.{});

    try app.tick(dt);
    try testing.expectEqual(@as(u32, 10), publishedRows(u32, &app, "weather.flaky")[0].value);
    flaky.fail = true;
    try app.tick(dt);
    try testing.expectEqual(@as(u64, 2), publishedEpoch(&app));
    try testing.expectEqual(@as(u32, 10), publishedRows(u32, &app, "weather.flaky")[0].value);
    try testing.expect(diagnosticLogged(&app, schedule.diagnostics_subsystem, "warn", "1 stale lane(s)"));
}

test "fail_frame aborts the tick, keeps the previous frame and logs the failing extractor" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    _ = try schedule.install(&app, .{});
    var strict = Flaky{};
    try schedule.registerExtractor(&app, flakyDescriptor("weather.strict", .fail_frame, &strict), &.{});

    try app.tick(dt);
    try testing.expectEqual(@as(u64, 1), publishedEpoch(&app));
    strict.fail = true;
    try testing.expectError(error.InjectedFailure, app.tick(dt));
    try testing.expectEqual(@as(u64, 1), publishedEpoch(&app));
    try testing.expectEqual(@as(u32, 10), publishedRows(u32, &app, "weather.strict")[0].value);
    try testing.expect(diagnosticLogged(&app, schedule.diagnostics_subsystem, "err", "extractor 'weather.strict' failed"));

    strict.fail = false;
    try app.tick(dt);
    try testing.expectEqual(@as(u64, 2), publishedEpoch(&app));
}

test "steady-state frames allocate nothing once both lane buffers have grown" {
    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    var app = engine.App.init(counting.allocator(), .{});
    defer app.deinit();
    _ = try schedule.install(&app, .{});
    for (0..64) |i| {
        const entity = try app.world.spawn();
        try app.world.set(entity, WindSettings, .{ .direction = @floatFromInt(i), .strength = 1 });
    }
    try schedule.registerExtractor(&app, Wind.descriptor("weather.wind", 0), &.{});
    try app.initialize();

    // Two frames: the back buffer grows on the first, the buffer that becomes back on the second.
    try app.tick(dt);
    try app.tick(dt);
    const allocations_after_warmup = counting.allocations;
    for (0..8) |_| try app.tick(dt);
    try testing.expectEqual(allocations_after_warmup, counting.allocations);
    try testing.expectEqual(@as(usize, 64), publishedRows(WindUniform, &app, "weather.wind").len);
}

/// Owner id of `OrphanPlugin`, captured during its build because the App reports it only then.
var orphan_plugin_owner: u64 = 0;

/// Plugin that registers the extractor `weather.wind` through the schedule, as any plugin does.
const OrphanPlugin = struct {
    pub const id = "tests.render_extract_orphan";
    pub fn build(app: *engine.App) !void {
        orphan_plugin_owner = try app.requirePluginRegistrationOwner();
        try schedule.registerExtractor(app, Wind.descriptor("weather.wind", 0), &.{});
    }
};

/// Pass body of the cleanup tests. Nothing runs the passes there, so it does nothing.
fn noopPass(_: ?*anyopaque, _: *const extract.ExtractRegistry) anyerror!void {}

test "a plugin extractor that a kept pass still reads survives the extract_schedule cleanup, is orphaned, and warns" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    _ = try schedule.install(&app, .{});
    try app.addPlugin(OrphanPlugin);
    try app.initialize();
    _ = try spawnWind(&app, 2);
    try app.tick(dt);

    // The plugin's pass reads its lane and writes `weather.fog`, which owner 9 reads. Both are kept on unload.
    const state = app.resources.get(ExtractState).?;
    const graph = &state.graph;
    try graph.declareResource(.{ .name = "weather.fog", .owner_id = orphan_plugin_owner });
    try graph.registerPass(.{
        .name = "weather.fog_overlay",
        .owner_id = orphan_plugin_owner,
        .inputs = &.{"weather.wind"},
        .outputs = &.{"weather.fog"},
        .execute = noopPass,
    });
    try graph.declareResource(.{ .name = "post.out", .owner_id = 9 });
    try graph.registerPass(.{
        .name = "post.process",
        .owner_id = 9,
        .inputs = &.{"weather.fog"},
        .outputs = &.{"post.out"},
        .execute = noopPass,
    });

    app.shutdown();
    try testing.expect(state.registry.isOrphaned("weather.wind"));
    try testing.expect(state.registry.lane("weather.wind") != null);
    try testing.expectEqual(@as(usize, 1), state.registry.lane("weather.wind").?.count());
    try testing.expect(graph.isOrphanedPass("weather.fog_overlay"));
    try testing.expect(!graph.isOrphanedPass("post.process"));
    try testing.expect(diagnosticLogged(&app, prism.extensions.teardown_subsystem, "warn", "kept 2 orphaned pass or extractor(s)"));
}

test "a plugin extractor that no pass reads is removed by the extract_schedule cleanup, without a warning" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    _ = try schedule.install(&app, .{});
    try app.addPlugin(OrphanPlugin);
    try app.initialize();
    _ = try spawnWind(&app, 2);
    try app.tick(dt);

    const state = app.resources.get(ExtractState).?;
    try testing.expect(state.registry.lane("weather.wind") != null);
    try testing.expectEqual(@as(usize, 1), state.graph.compiled().len);

    app.shutdown();
    try testing.expect(state.registry.lane("weather.wind") == null);
    try testing.expectEqual(@as(usize, 0), state.graph.compiled().len);
    try testing.expect(!diagnosticLogged(&app, prism.extensions.teardown_subsystem, "warn", "kept"));
}
