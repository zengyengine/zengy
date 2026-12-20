const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;
const testing = std.testing;
const SystemContext = engine.scheduler.SystemContext;

const Hit = struct { damage: u32 = 0 };
const Count = struct { value: u32 = 0 };
const SumA = struct { sum: u32 = 0, seen: u32 = 0 };
const SumB = struct { sum: u32 = 0, seen: u32 = 0 };
const Gate = struct { open: bool = true };
const Echo = struct { damage: u32 = 0 };

/// Writes one hit per frame. Its damage is the frame number, so every message is distinct.
fn fireHit(count: sp.Local(Count), hits: sp.MessageWriter(Hit)) !void {
    count.get().value += 1;
    try hits.write(.{ .damage = count.get().value });
}

fn collectA(reader: sp.MessageReader(Hit), totals: sp.ResMut(SumA)) void {
    while (reader.next()) |hit| {
        totals.get().sum += hit.damage;
        totals.get().seen += 1;
    }
}

fn collectB(reader: sp.MessageReader(Hit), totals: sp.ResMut(SumB)) void {
    while (reader.next()) |hit| {
        totals.get().sum += hit.damage;
        totals.get().seen += 1;
    }
}

fn gateOpen(ctx: *const SystemContext) bool {
    const gate = ctx.resources.getConst(Gate) orelse return true;
    return gate.open;
}

/// Spawns one entity per message, so a parallel run can be compared with a serial one.
fn echoHits(reader: sp.MessageReader(Hit), commands: sp.Commands) !void {
    while (reader.next()) |hit| {
        const entity = try commands.spawn();
        try commands.set(entity, Echo, .{ .damage = hit.damage });
    }
}

fn buildEchoApp(app: *engine.App) !void {
    try app.addMessageChannel(Hit);
    try app.addTypedSystem(.{ .name = "hits.fire", .stage = .pre_update }, fireHit);
    for ([_][]const u8{ "echo.a", "echo.b", "echo.c" }) |name| {
        try app.addTypedSystem(.{ .name = name, .thread_affinity = .worker }, echoHits);
    }
}

fn countEchoes(app: *engine.App, damage: u32) !usize {
    var query = try app.world.query(.{ .read = .{Echo} });
    defer query.deinit();
    var count: usize = 0;
    while (query.next()) |row| {
        if (row.read(Echo).damage == damage) count += 1;
    }
    return count;
}

test "each reader receives every message once, independently of the others" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addMessageChannel(Hit);
    try app.resources.insert(SumA, .{});
    try app.resources.insert(SumB, .{});
    try app.addTypedSystem(.{ .name = "hits.fire", .stage = .pre_update }, fireHit);
    try app.addTypedSystem(.{ .name = "hits.collect.a" }, collectA);
    try app.addTypedSystem(.{ .name = "hits.collect.b" }, collectB);

    for (0..3) |_| try app.tick(1.0 / 60.0);

    // Hits with damage 1, 2 and 3. A shared cursor would split them between the readers.
    try testing.expectEqual(@as(u32, 3), app.resources.getConst(SumA).?.seen);
    try testing.expectEqual(@as(u32, 6), app.resources.getConst(SumA).?.sum);
    try testing.expectEqual(@as(u32, 3), app.resources.getConst(SumB).?.seen);
    try testing.expectEqual(@as(u32, 6), app.resources.getConst(SumB).?.sum);
}

test "a gated reader misses messages that expired before it read" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addMessageChannel(Hit);
    try app.resources.insert(Gate, .{ .open = false });
    try app.resources.insert(SumA, .{});
    try app.addTypedSystem(.{ .name = "hits.fire", .stage = .pre_update }, fireHit);
    try app.addTypedSystem(.{ .name = "hits.collect.a", .run_if = gateOpen }, collectA);

    // The reader is off for frames 1-3. Hit 1 expires after frame 2 and hit 2 after frame 3.
    for (0..3) |_| try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 0), app.resources.getConst(SumA).?.seen);

    app.resources.get(Gate).?.open = true;
    try app.tick(1.0 / 60.0);
    // Frame 4 still holds hit 3 (written in the previous frame) and hit 4 (written in this one).
    try testing.expectEqual(@as(u32, 2), app.resources.getConst(SumA).?.seen);
    try testing.expectEqual(@as(u32, 7), app.resources.getConst(SumA).?.sum);
}

test "registering a channel twice advances it once per tick and frees it with the app" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addMessageChannel(Hit);
    try app.addMessageChannel(Hit);
    try app.addTypedSystem(.{ .name = "hits.fire", .stage = .pre_update }, fireHit);

    try app.tick(1.0 / 60.0);
    try app.tick(1.0 / 60.0);
    // Hit 1 expired at the end of frame 2. Advancing twice per tick would also have dropped hit 2.
    try testing.expectEqual(@as(usize, 1), app.resources.get(sp.Messages(Hit)).?.len());
}

test "message parameters fail with a typed error when the channel is not registered" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "hits.fire", .stage = .pre_update }, fireHit);

    try testing.expectError(error.MissingSystemResource, app.tick(1.0 / 60.0));
}

test "readers on worker threads match serial execution exactly" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
    defer threaded.deinit();

    var serial = engine.App.init(testing.allocator, .{});
    defer serial.deinit();
    try buildEchoApp(&serial);
    var parallel = engine.App.init(testing.allocator, .{});
    defer parallel.deinit();
    try buildEchoApp(&parallel);
    parallel.scheduler.setParallel(threaded.io());

    for (0..5) |_| {
        try serial.tick(1.0 / 60.0);
        try parallel.tick(1.0 / 60.0);
    }
    try testing.expectEqual(@as(usize, 15), serial.world.entity_count);
    try testing.expectEqual(@as(usize, 15), parallel.world.entity_count);
    // Three readers each receive hits 1..5 once, so every damage value appears three times.
    for (1..6) |value| {
        const damage: u32 = @intCast(value);
        try testing.expectEqual(@as(usize, 3), try countEchoes(&serial, damage));
        try testing.expectEqual(@as(usize, 3), try countEchoes(&parallel, damage));
    }
}

test "scheduler rollback restores reader cursors but not channel contents" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addMessageChannel(Hit);
    try app.resources.insert(SumA, .{});
    try app.addTypedSystem(.{ .name = "hits.fire", .stage = .pre_update }, fireHit);
    try app.addTypedSystem(.{ .name = "hits.collect.a" }, collectA);

    try app.tick(1.0 / 60.0);
    var checkpoint = try app.scheduler.checkpoint();
    defer checkpoint.deinit();
    try app.tick(1.0 / 60.0);
    app.scheduler.rollbackTo(&checkpoint);
    try app.tick(1.0 / 60.0);

    // The cursor went back to hit 1, and hit 2 is still in the channel, so the reader sees hit 2
    // again next to the hit written by the replayed frame. Totals: 1, then 2, then 2 more.
    try testing.expectEqual(@as(u32, 4), app.resources.getConst(SumA).?.seen);
}
