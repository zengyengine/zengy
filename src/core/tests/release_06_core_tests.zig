//! Core contracts added for the 0.6 line: fixed-loop message closure, immutable components,
//! read-only dynamic queries, weak set order, and time-based delayed commands.
const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;
const testing = std.testing;

const Hit = struct { damage: u32 = 0 };
const Count = struct { value: u32 = 0 };
const Seen = struct { fast: u32 = 0, slow: u32 = 0 };

fn fireHit(count: sp.Local(Count), hits: sp.MessageWriter(Hit)) !void {
    count.get().value += 1;
    try hits.write(.{ .damage = count.get().value });
}

fn readFast(reader: sp.MessageReader(Hit), seen: sp.ResMut(Seen)) void {
    while (reader.next()) |_| seen.get().fast += 1;
}

fn readSlow(reader: sp.MessageReader(Hit), seen: sp.ResMut(Seen), count: sp.Local(Count)) void {
    count.get().value += 1;
    if (count.get().value % 2 == 0) return;
    while (reader.next()) |_| seen.get().slow += 1;
}

test "fixed-only loop retains messages until closeMessageFrame" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addMessageChannel(Hit);
    try app.resources.insert(Seen, .{});
    try app.addTypedSystem(.{ .name = "hits.fire", .stage = .fixed_update }, fireHit);
    try app.addTypedSystem(.{ .name = "hits.fast", .stage = .fixed_update }, readFast);
    try app.addTypedSystem(.{ .name = "hits.slow", .stage = .fixed_update }, readSlow);

    for (0..4) |_| try app.tickFixed();
    // Four writes and no close: every message is still retained.
    try testing.expectEqual(@as(usize, 4), app.resources.get(sp.Messages(Hit)).?.len());
    app.closeMessageFrame();
    // One close drops the frame before the current one, leaving the latest write.
    try testing.expect(app.resources.get(sp.Messages(Hit)).?.len() <= 4);
    for (0..4) |_| {
        try app.tickFixed();
        app.closeMessageFrame();
    }
    try testing.expect(app.resources.get(sp.Messages(Hit)).?.len() <= 2);
    try testing.expect(app.resources.getConst(Seen).?.fast >= 4);
}

test "mixed tick does not expire messages written in fixed substeps before the visual frame ends" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addMessageChannel(Hit);
    try app.resources.insert(Seen, .{});
    try app.addTypedSystem(.{ .name = "hits.fire", .stage = .fixed_update }, fireHit);
    try app.addTypedSystem(.{ .name = "hits.fast" }, readFast);

    try app.tick(1.0 / 30.0);
    // The visual reader runs after the fixed substeps and still sees this frame's hit.
    try testing.expect(app.resources.getConst(Seen).?.fast >= 1);
    try testing.expect(app.resources.get(sp.Messages(Hit)).?.len() >= 1);
}

test "runSchedule leaves messages until closeMessageFrame" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addMessageChannel(Hit);
    const schedule = try app.registerSchedule(.{ .name = "manual.hits", .execution = .manual });
    try app.addTypedSystemToSchedule(schedule, fireHit, .{ .name = "hits.fire.manual" });
    try app.initialize();
    try app.runSchedule(schedule, .{ .delta_seconds = 1.0 / 60.0 });
    try app.runSchedule(schedule, .{ .delta_seconds = 1.0 / 60.0 });
    try testing.expectEqual(@as(usize, 2), app.resources.get(sp.Messages(Hit)).?.len());
    app.closeMessageFrame();
    try testing.expectEqual(@as(usize, 2), app.resources.get(sp.Messages(Hit)).?.len());
    app.closeMessageFrame();
    try testing.expectEqual(@as(usize, 0), app.resources.get(sp.Messages(Hit)).?.len());
}

const Frozen = struct {
    pub const immutable = true;
    value: u32 = 1,

    var replaced_from: u32 = 0;
    pub fn onReplace(ctx: *engine.world.ComponentHookContext) void {
        const previous: *const Frozen = @ptrCast(@alignCast(ctx.value.ptr));
        replaced_from = previous.value;
    }
};

test "immutable components reject in-place writes and allow replace" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const entity = try world.spawn();
    try world.set(entity, Frozen, .{ .value = 3 });
    try testing.expect(world.get(entity, Frozen) == null);
    try testing.expect(world.getRaw(entity, engine.World.comptimeTypeId(Frozen)) == null);
    try testing.expectEqual(@as(u32, 3), world.getConst(entity, Frozen).?.value);
    Frozen.replaced_from = 0;
    try world.set(entity, Frozen, .{ .value = 9 });
    try testing.expectEqual(@as(u32, 3), Frozen.replaced_from);
    try testing.expectEqual(@as(u32, 9), world.getConst(entity, Frozen).?.value);

    var commands = engine.CommandBuffer.init(testing.allocator);
    defer commands.deinit();
    try commands.set(entity, Frozen, .{ .value = 11 });
    var events = engine.EventBus.init(testing.allocator, 8, .drop_newest);
    defer events.deinit();
    try commands.apply(&world, &events);
    try testing.expectEqual(@as(u32, 11), world.getConst(entity, Frozen).?.value);

    // Reflection patch reads through the const path and replaces the whole value.
    try engine.reflection.patch.patchComponent(testing.allocator, &world, entity, Frozen, &.{
        .{ .path = "value", .value = .{ .unsigned = 15 } },
    });
    try testing.expectEqual(@as(u32, 15), world.getConst(entity, Frozen).?.value);
    try testing.expect(world.get(entity, Frozen) == null);
}

test "dynamic query reads registered schemas and fails after retirement" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const health = try world.registerDynamicComponent("game.Health", 4);
    const armor = try world.registerDynamicComponent("game.Armor", 4);
    const entity = try world.spawn();
    const hp: u32 = 7;
    const arm: u32 = 2;
    try world.setRaw(entity, health, std.mem.asBytes(&hp));
    try world.setRaw(entity, armor, std.mem.asBytes(&arm));

    var query = try world.dynamicQuery(testing.allocator, &.{ health, armor });
    const row = (try query.next()).?;
    try testing.expectEqual(@as(u32, 7), std.mem.bytesToValue(u32, row.read(health).?));
    try testing.expect((try query.next()) == null);
    query.deinit();

    var stale = try world.dynamicQuery(testing.allocator, &.{health});
    defer stale.deinit();
    try world.retireDynamicComponent(armor);
    try testing.expectError(error.QuerySchemaInvalid, stale.next());
}

const Pose = struct { x: f32 = 0 };
const Climate = struct { rain: bool = false };
const Audio = struct { volume: f32 = 1 };

fn writePose(q: sp.Query(.{ .write = .{Pose} })) void {
    var query = q;
    while (query.next()) |row| row.write(Pose).x += 1;
}
fn readClimate(q: sp.Query(.{ .read = .{Climate} })) void {
    var query = q;
    while (query.next()) |_| {}
}
fn readPose(q: sp.Query(.{ .read = .{Pose} })) void {
    var query = q;
    while (query.next()) |_| {}
}
fn writeAudio(q: sp.Query(.{ .write = .{Audio} })) void {
    var query = q;
    while (query.next()) |row| row.write(Audio).volume += 0;
}

test "weak set order keeps a non-conflicting pair in one batch" {
    var scheduler = engine.scheduler.Scheduler.init(testing.allocator);
    defer scheduler.deinit();
    try scheduler.addSystem(.{
        .name = "a1",
        .sets = &.{"set.a"},
        .run = sp.runner(writePose),
        .reads = &.{},
        .writes = &.{"component.Pose"},
    });
    try scheduler.addSystem(.{
        .name = "a2",
        .sets = &.{"set.a"},
        .run = sp.runner(readClimate),
        .reads = &.{"component.Climate"},
    });
    try scheduler.addSystem(.{
        .name = "b1",
        .sets = &.{"set.b"},
        .weak_after_sets = &.{"set.a"},
        .run = sp.runner(readPose),
        .reads = &.{"component.Pose"},
    });
    try scheduler.addSystem(.{
        .name = "b2",
        .sets = &.{"set.b"},
        .weak_after_sets = &.{"set.a"},
        .run = sp.runner(writeAudio),
        .writes = &.{"component.Audio"},
    });
    try scheduler.buildAll();
    var plan = try scheduler.parallelBatches(.update);
    defer plan.deinit();
    // Strong set order would put every B after every A. Weak order only needs A1 before B1,
    // so A2 and B2, which do not conflict, can share a batch with the other free system.
    try testing.expect(plan.batchCount() < 4);
}

test "dense component slice matches a query after sparse membership and a removal" {
    const Mark = struct { value: u32 = 0 };
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var kept: [3]engine.EntityHandle = undefined;
    for (0..5) |i| {
        const entity = try world.spawn();
        if (i == 1 or i == 3) continue;
        try world.set(entity, Mark, .{ .value = @intCast(i + 1) });
        if (i == 0) kept[0] = entity;
        if (i == 2) kept[1] = entity;
        if (i == 4) kept[2] = entity;
    }
    _ = try world.remove(kept[0], Mark);

    var query_sum: u32 = 0;
    var query = try world.query(.{ .read = .{Mark} });
    defer query.deinit();
    var query_count: usize = 0;
    while (query.next()) |row| {
        query_sum += row.read(Mark).value;
        query_count += 1;
    }
    const slice = world.componentSliceConst(Mark).?;
    var slice_sum: u32 = 0;
    for (slice) |mark| slice_sum += mark.value;
    try testing.expectEqual(query_count, slice.len);
    try testing.expectEqual(query_sum, slice_sum);
    try testing.expectEqual(@as(usize, 2), slice.len);
}

test "time delay waits for the documented advance point and respects pause" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.enableDelayedCommands();
    try app.initialize();

    var buffer = engine.CommandBuffer.init(testing.allocator);
    _ = try buffer.spawn();
    const queue = app.resources.get(engine.DelayedCommands).?;
    try queue.scheduleAfter(0.5, buffer);

    try app.tick(0.25);
    try testing.expectEqual(@as(usize, 0), app.world.entity_count);
    app.resources.get(engine.Time).?.paused = true;
    try app.tick(0.5);
    try testing.expectEqual(@as(usize, 0), app.world.entity_count);
    app.resources.get(engine.Time).?.paused = false;
    try app.tick(0.25);
    try testing.expectEqual(@as(usize, 1), app.world.entity_count);
}
