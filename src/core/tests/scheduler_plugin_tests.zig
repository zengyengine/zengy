//! Scheduler tests for plugin-owned system mutation and invalidation.

const std = @import("std");
const engine = @import("engine");
const testing = std.testing;

fn noop(_: *engine.SystemContext) !void {}
fn replacement(_: *engine.SystemContext) !void {}

fn parallelEventProducerA(ctx: *engine.SystemContext) !void {
    const name: [70]u8 = @splat('n');
    const payload: [160]u8 = @splat('A');
    for (0..16) |_| try ctx.events.post(.{ .name = &name, .payload = &payload });
}

fn parallelEventProducerB(ctx: *engine.SystemContext) !void {
    const name: [70]u8 = @splat('n');
    const payload: [160]u8 = @splat('B');
    for (0..16) |_| try ctx.events.post(.{ .name = &name, .payload = &payload });
}

const ParallelEventCapture = struct {
    events: [32]u8 = undefined,
    count: usize = 0,
};

fn captureParallelEvent(raw: ?*anyopaque, event: engine.events.EventEnvelope) void {
    const capture: *ParallelEventCapture = @ptrCast(@alignCast(raw.?));
    capture.events[capture.count] = event.payload[0];
    capture.count += 1;
}

test "parallel systems buffer and merge events in scheduler order" {
    var app = engine.App.init(testing.allocator, .{ .enable_parallel = true, .parallel_threads = 3 });
    defer app.deinit();
    var capture = ParallelEventCapture{};
    _ = try app.events.subscribe(0, "*", captureParallelEvent, &capture);
    try app.addSystem(.{
        .name = "parallel.event.producer.a",
        .run = parallelEventProducerA,
        .reads = &.{"parallel.event.source.a"},
        .thread_affinity = .worker,
    });
    try app.addSystem(.{
        .name = "parallel.event.producer.b",
        .run = parallelEventProducerB,
        .reads = &.{"parallel.event.source.b"},
        .thread_affinity = .worker,
    });

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(usize, 32), capture.count);
    for (capture.events[0..16]) |tag| try testing.expectEqual(@as(u8, 'A'), tag);
    for (capture.events[16..32]) |tag| try testing.expectEqual(@as(u8, 'B'), tag);
}

test "owner removal deletes only owned systems and invalidates compiled state" {
    var scheduler = engine.scheduler.Scheduler.init(testing.allocator);
    defer scheduler.deinit();

    try scheduler.addSystem(.{ .name = "plugin.a", .owner_id = 41, .run = noop });
    try scheduler.addSystem(.{ .name = "plugin.b", .owner_id = 41, .stage = .post_update, .run = noop });
    try scheduler.addSystem(.{ .name = "game.system", .run = noop });
    try scheduler.buildStageSchedule(.update);
    try scheduler.buildStageSchedule(.post_update);
    scheduler.batch_plans[@intFromEnum(engine.Stage.update)] = try scheduler.parallelBatches(.update);

    try testing.expectEqual(@as(usize, 2), scheduler.removeSystemsByOwner(41));
    try testing.expect(!scheduler.hasSystem("plugin.a"));
    try testing.expect(!scheduler.hasSystem("plugin.b"));
    try testing.expect(scheduler.hasSystem("game.system"));
    try testing.expect(scheduler.dirty[@intFromEnum(engine.Stage.update)]);
    try testing.expect(scheduler.batch_plans[@intFromEnum(engine.Stage.update)] == null);
    try testing.expectEqual(@as(usize, 0), scheduler.removeSystemsByOwner(0));
    try testing.expectEqual(@as(usize, 0), scheduler.removeSystemsByOwner(41));
}

test "replacement preserves ID and stage, swaps behavior, and resets system state" {
    var scheduler = engine.scheduler.Scheduler.init(testing.allocator);
    defer scheduler.deinit();

    try scheduler.addSystem(.{ .name = "plugin.tick", .owner_id = 1, .run = noop, .writes = &.{"old"} });
    scheduler.stages[@intFromEnum(engine.Stage.update)].items[0].last_run_tick = 99;
    scheduler.dirty[@intFromEnum(engine.Stage.update)] = false;

    try scheduler.replaceSystem(.{ .name = "plugin.tick", .owner_id = 2, .run = replacement, .writes = &.{"new"} });
    const stored = scheduler.stages[@intFromEnum(engine.Stage.update)].items[0];
    try testing.expectEqualStrings("plugin.tick", stored.name);
    try testing.expectEqual(@as(u64, 2), stored.owner_id);
    try testing.expect(stored.run == replacement);
    try testing.expectEqual(@as(u64, 0), stored.last_run_tick);
    try testing.expectEqualStrings("new", stored.writes[0]);
    try testing.expect(scheduler.dirty[@intFromEnum(engine.Stage.update)]);
    try testing.expectError(error.SystemStageMismatch, scheduler.replaceSystem(.{ .name = "plugin.tick", .stage = .fixed_update, .run = noop }));
    try testing.expectError(error.UnknownSystem, scheduler.replaceSystem(.{ .name = "missing", .run = noop }));
}

test "system IDs are unique across stages and callback replacement preserves metadata" {
    var scheduler = engine.scheduler.Scheduler.init(testing.allocator);
    defer scheduler.deinit();

    try scheduler.addSystem(.{
        .name = "shared.id",
        .stage = .pre_update,
        .owner_id = 77,
        .sets = &.{"input"},
        .after = &.{"input.begin"},
        .run = noop,
    });
    try testing.expectError(error.DuplicateSystem, scheduler.addSystem(.{ .name = "shared.id", .stage = .update, .run = noop }));
    try scheduler.replaceSystemCallback("shared.id", replacement);
    const stored = scheduler.stages[@intFromEnum(engine.Stage.pre_update)].items[0];
    try testing.expectEqual(@as(u64, 77), stored.owner_id);
    try testing.expectEqual(engine.Stage.pre_update, stored.stage);
    try testing.expectEqualStrings("input", stored.sets[0]);
    try testing.expectEqualStrings("input.begin", stored.after[0]);
    try testing.expect(stored.run == replacement);
}

test "scheduler rollback restores removals and descriptor replacements" {
    var scheduler = engine.scheduler.Scheduler.init(testing.allocator);
    defer scheduler.deinit();

    try scheduler.addSystem(.{ .name = "preserve", .owner_id = 4, .writes = &.{"original"}, .run = noop });
    try scheduler.addSystem(.{ .name = "remove", .stage = .post_update, .run = noop });
    scheduler.stages[@intFromEnum(engine.Stage.update)].items[0].last_run_tick = 29;
    var checkpoint = try scheduler.checkpoint();
    defer checkpoint.deinit();

    try scheduler.replaceSystem(.{ .name = "preserve", .owner_id = 99, .writes = &.{"changed"}, .run = replacement });
    try testing.expect(scheduler.removeSystem("remove"));
    try scheduler.addSystem(.{ .name = "new", .run = replacement });
    scheduler.rollbackTo(&checkpoint);

    try testing.expect(scheduler.hasSystem("preserve"));
    try testing.expect(scheduler.hasSystem("remove"));
    try testing.expect(!scheduler.hasSystem("new"));
    const stored = scheduler.stages[@intFromEnum(engine.Stage.update)].items[0];
    try testing.expectEqual(@as(u64, 4), stored.owner_id);
    try testing.expectEqualStrings("original", stored.writes[0]);
    try testing.expect(stored.run == noop);
    try testing.expectEqual(@as(u64, 29), stored.last_run_tick);
}

test "removing one system frees it and retains the others" {
    var scheduler = engine.scheduler.Scheduler.init(testing.allocator);
    defer scheduler.deinit();

    try scheduler.addSystem(.{ .name = "a", .run = noop });
    try scheduler.addSystem(.{ .name = "b", .run = noop, .after = &.{"a"} });
    try scheduler.buildStageSchedule(.update);
    try testing.expect(scheduler.removeSystem("a"));
    try testing.expect(!scheduler.removeSystem("a"));
    try testing.expect(scheduler.hasSystem("b"));
    try testing.expectError(error.UnknownSystemDependency, scheduler.buildStageSchedule(.update));
}

test "named system sets order systems through the existing stage graph" {
    const InputSet = engine.scheduler.SystemSet("input");
    var scheduler = engine.scheduler.Scheduler.init(testing.allocator);
    defer scheduler.deinit();

    try scheduler.addSystem(.{ .name = "late.one", .run = noop, .after_sets = &.{InputSet.name} });
    try scheduler.addSystem(.{ .name = "input.one", .run = noop, .sets = &.{InputSet.name} });
    try scheduler.addSystem(.{ .name = "input.two", .run = noop, .sets = &.{InputSet.name} });
    try scheduler.buildStageSchedule(.update);

    try testing.expect(scheduler.hasSystemInSet(.update, InputSet.name, "input.one"));
    try testing.expect(scheduler.hasSystemInSet(.update, InputSet.name, "input.two"));
    try testing.expect(!scheduler.hasSystemInSet(.update, InputSet.name, "late.one"));
    const order = scheduler.execution_order[@intFromEnum(engine.Stage.update)].items;
    try testing.expectEqualStrings("input.one", scheduler.stages[@intFromEnum(engine.Stage.update)].items[order[0]].name);
    try testing.expectEqualStrings("input.two", scheduler.stages[@intFromEnum(engine.Stage.update)].items[order[1]].name);
    try testing.expectEqualStrings("late.one", scheduler.stages[@intFromEnum(engine.Stage.update)].items[order[2]].name);
}

test "system set ordering rejects unknown and cross-stage sets" {
    var scheduler = engine.scheduler.Scheduler.init(testing.allocator);
    defer scheduler.deinit();

    try scheduler.addSystem(.{ .name = "late", .run = noop, .after_sets = &.{"missing"} });
    try testing.expectError(error.UnknownSystemSet, scheduler.buildStageSchedule(.update));
    try testing.expect(scheduler.removeSystem("late"));

    try scheduler.addSystem(.{ .name = "input", .stage = .pre_update, .run = noop, .sets = &.{"input"} });
    try scheduler.addSystem(.{ .name = "late", .stage = .update, .run = noop, .after_sets = &.{"input"} });
    try testing.expectError(error.InvalidCrossStageDependency, scheduler.buildStageSchedule(.update));
}
