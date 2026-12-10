const std = @import("std");
const engine = @import("engine");
const testing = std.testing;

fn noop(ctx: *engine.SystemContext) !void {
    _ = ctx;
}

/// Expects batch `index` of `snap` to hold the named systems, in serial order.
fn expectBatch(snap: *const engine.ScheduleSnapshot, index: usize, expected: []const []const u8) !void {
    const members = snap.batch(index);
    try testing.expectEqual(expected.len, members.len);
    for (expected, members) |name, member| {
        try testing.expectEqualStrings(name, snap.systems[member].name);
    }
}

test "snapshot shows batches, declared access and edges for a chain plus an independent system" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addSystem(.{ .name = "chain.a", .run = noop, .owner_id = 7, .writes = &.{"Position"}, .thread_affinity = .worker });
    try app.addSystem(.{ .name = "chain.b", .run = noop, .after = &.{"chain.a"}, .reads = &.{"Position"} });
    try app.addSystem(.{ .name = "chain.c", .run = noop, .after = &.{"chain.b"}, .writes = &.{"Velocity"} });
    try app.addSystem(.{ .name = "free.d", .run = noop, .reads = &.{"Config"}, .thread_affinity = .worker });

    var snap = try app.scheduleSnapshot(testing.allocator, .update);
    defer snap.deinit();

    // Serial order is registration order here: a, b, c, d.
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3 }, snap.order);
    // b reads what a writes, and c must follow b. d only reads Config, so it joins c's batch.
    try testing.expectEqual(@as(usize, 3), snap.batchCount());
    try expectBatch(&snap, 0, &.{"chain.a"});
    try expectBatch(&snap, 1, &.{"chain.b"});
    try expectBatch(&snap, 2, &.{ "chain.c", "free.d" });
    try testing.expectEqualSlices(engine.schedule_inspect.Edge, &.{ .{ .from = 0, .to = 1 }, .{ .from = 1, .to = 2 } }, snap.edges);

    try testing.expectEqual(@as(u64, 7), snap.systems[0].owner_id);
    try testing.expectEqual(engine.scheduler.ThreadAffinity.worker, snap.systems[0].thread_affinity);
    try testing.expectEqualStrings("Position", snap.systems[0].writes[0]);
    try testing.expectEqualStrings("chain.a", snap.systems[1].after[0]);
    try testing.expectEqualStrings("Config", snap.systems[3].reads[0]);
    try testing.expect(snap.systems[3].enabled);
}

test "schedule snapshots retain owner-scoped metadata and omit unloaded owners" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addSystem(.{ .name = "owner.alpha", .run = noop, .owner_id = 17, .writes = &.{"Alpha"} });
    try app.addSystem(.{ .name = "owner.beta", .run = noop, .owner_id = 23, .reads = &.{"Beta"} });
    try app.addSystem(.{ .name = "owner.app", .run = noop, .reads = &.{"App"} });

    var before = try app.scheduleSnapshot(testing.allocator, .update);
    defer before.deinit();
    try testing.expectEqual(@as(u64, 17), before.systems[0].owner_id);
    try testing.expectEqual(@as(u64, 23), before.systems[1].owner_id);
    try testing.expectEqual(@as(u64, 0), before.systems[2].owner_id);

    try testing.expectEqual(@as(usize, 1), app.scheduler.removeSystemsByOwner(17));
    var after = try app.scheduleSnapshot(testing.allocator, .update);
    defer after.deinit();
    try testing.expectEqual(@as(usize, 2), after.systems.len);
    try testing.expectEqualStrings("owner.beta", after.systems[0].name);
    try testing.expectEqual(@as(u64, 23), after.systems[0].owner_id);
    try testing.expectEqualStrings("owner.app", after.systems[1].name);
    try testing.expectEqual(@as(u64, 0), after.systems[1].owner_id);
}

test "set membership and before declarations resolve into the same edge list" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addSystem(.{ .name = "set.input", .run = noop, .sets = &.{"input"} });
    try app.addSystem(.{ .name = "set.late", .run = noop, .after_sets = &.{"input"} });
    try app.addSystem(.{ .name = "set.first", .run = noop, .before = &.{"set.input"} });

    var snap = try app.scheduleSnapshot(testing.allocator, .update);
    defer snap.deinit();

    // set.first runs before set.input (explicit), and set.late runs after the input set (by set).
    try testing.expectEqualSlices(engine.schedule_inspect.Edge, &.{ .{ .from = 0, .to = 1 }, .{ .from = 2, .to = 0 } }, snap.edges);
    try testing.expectEqualSlices(usize, &.{ 2, 0, 1 }, snap.order);
    try testing.expectEqual(@as(usize, 3), snap.batchCount());
    try testing.expectEqualStrings("input", snap.systems[0].sets[0]);
    try testing.expectEqualStrings("input", snap.systems[1].after_sets[0]);
    try testing.expectEqualStrings("set.input", snap.systems[2].before[0]);
}

test "snapshot is read-only, works before the first build and matches the built schedule" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addSystem(.{ .name = "read.a", .run = noop, .writes = &.{"Position"} });
    try app.addSystem(.{ .name = "read.b", .run = noop, .after = &.{"read.a"}, .reads = &.{"Position"} });
    try app.addSystem(.{ .name = "read.c", .run = noop, .writes = &.{"Velocity"} });

    const stage_index = @backingInt(engine.Stage.update);
    var snap = try app.scheduleSnapshot(testing.allocator, .update);
    defer snap.deinit();
    // Taking the snapshot leaves the stage unbuilt and the cached order empty.
    try testing.expect(app.scheduler.dirty[stage_index]);
    try testing.expectEqual(@as(usize, 0), app.scheduler.execution_order[stage_index].items.len);

    try app.scheduler.buildAll();
    try testing.expectEqualSlices(usize, app.scheduler.execution_order[stage_index].items, snap.order);
    var plan = try app.scheduler.parallelBatches(.update);
    defer plan.deinit();
    try testing.expectEqualSlices(usize, plan.batch_ends, snap.batch_ends);
    try testing.expectEqualSlices(usize, plan.order, snap.order);
}

test "snapshot owns its data and outlives the App and the names it was built from" {
    var snap = blk: {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        const name = try testing.allocator.dupe(u8, "owned.system");
        defer testing.allocator.free(name);
        try app.addSystem(.{ .name = name, .run = noop, .sets = &.{"owned.set"}, .writes = &.{"Position"} });
        break :blk try app.scheduleSnapshot(testing.allocator, .update);
    };
    defer snap.deinit();

    try testing.expectEqualStrings("owned.system", snap.systems[0].name);
    try testing.expectEqualStrings("owned.set", snap.systems[0].sets[0]);
    try testing.expectEqualStrings("Position", snap.systems[0].writes[0]);
}

test "snapshot copies the execution counters and the parallel setting" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addSystem(.{ .name = "count.a", .run = noop, .thread_affinity = .worker });
    try app.addSystem(.{ .name = "count.b", .run = noop, .thread_affinity = .worker });

    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
    defer threaded.deinit();
    app.scheduler.setParallel(threaded.io());
    try app.tick(1.0 / 60.0);

    var snap = try app.scheduleSnapshot(testing.allocator, .update);
    defer snap.deinit();
    try testing.expect(snap.parallel);
    try testing.expectEqual(@as(u64, 1), snap.stats.parallel_runs);
    try testing.expectEqual(@as(u64, 2), snap.stats.parallel_systems);
    try testing.expectEqual(@as(u64, 0), snap.stats.serial_systems);
    try testing.expectEqual(app.scheduler.stats.parallel_runs, snap.stats.parallel_runs);

    // Counters in the snapshot are a copy: later frames do not change them.
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u64, 1), snap.stats.parallel_runs);
    try testing.expectEqual(@as(u64, 2), app.scheduler.stats.parallel_runs);
}

test "snapshot reports an invalid stage graph with the scheduler's error" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addSystem(.{ .name = "cycle.a", .run = noop, .after = &.{"cycle.b"} });
    try app.addSystem(.{ .name = "cycle.b", .run = noop, .after = &.{"cycle.a"} });

    try testing.expectError(error.DependencyCycle, app.scheduleSnapshot(testing.allocator, .update));
    try testing.expectError(error.DependencyCycle, app.scheduler.buildStageSchedule(.update));
}
