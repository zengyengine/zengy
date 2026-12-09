const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;
const testing = std.testing;

const Position = struct { x: f32 = 0, y: f32 = 0 };
const Velocity = struct { x: f32 = 0, y: f32 = 0 };
const Marker = struct { tag: u8 = 0 };
const Step = struct { dt: f32 = 0 };
const Score = struct { points: u32 = 0 };
const Bonus = struct { value: u32 = 0 };

var observed_dt: f32 = 0;

fn awardScore(score: sp.ResMut(Score), step: sp.Res(Step)) void {
    if (step.get().dt > 0.0) score.get().points += 1;
}

fn integrate(step: sp.Res(Step), query: *sp.Query(.{ .read = .{Velocity}, .write = .{Position} })) !void {
    while (query.next()) |row| {
        const velocity = row.read(Velocity);
        const position = row.write(Position);
        position.x += velocity.x * step.get().dt;
        position.y += velocity.y * step.get().dt;
    }
}

fn spawnMarker(commands: sp.Commands) !void {
    const entity = try commands.spawn();
    try commands.set(entity, Marker, .{ .tag = 9 });
}

fn needsScore(score: sp.Res(Score)) void {
    _ = score;
}

fn bonusOrOne(bonus: sp.OptionalRes(Bonus), score: sp.ResMut(Score)) void {
    score.get().points += if (bonus.get()) |b| b.value else 1;
}

fn recordDelta(ctx: *engine.scheduler.SystemContext) void {
    observed_dt = ctx.deltaSeconds();
}

fn containsKey(keys: []const []const u8, key: []const u8) bool {
    for (keys) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
}

test "resource parameters read and write shared state" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Score, .{});
    try app.resources.insert(Step, .{ .dt = 0.5 });
    try app.addTypedSystem(.{ .name = "score.award" }, awardScore);

    try app.tick(1.0 / 60.0);
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), app.resources.getConst(Score).?.points);
}

test "query parameters iterate matched rows and release their borrow" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Step, .{ .dt = 0.5 });
    const mover = try app.world.spawn();
    try app.world.set(mover, Position, .{});
    try app.world.set(mover, Velocity, .{ .x = 2, .y = 4 });
    const still = try app.world.spawn();
    try app.world.set(still, Position, .{ .x = 7 });
    try app.addTypedSystem(.{ .name = "physics.integrate" }, integrate);

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(f32, 1), app.world.getConst(mover, Position).?.x);
    try testing.expectEqual(@as(f32, 2), app.world.getConst(mover, Position).?.y);
    // Without Velocity the entity does not match the query and is untouched.
    try testing.expectEqual(@as(f32, 7), app.world.getConst(still, Position).?.x);
    try testing.expectEqual(@as(u32, 0), app.world.active_queries);
}

test "commands parameter applies queued spawns at the stage barrier" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "markers.spawn" }, spawnMarker);

    try app.tick(1.0 / 60.0);

    var query = try app.world.query(.{ .read = .{Marker} });
    defer query.deinit();
    var count: usize = 0;
    while (query.next()) |row| {
        try testing.expectEqual(@as(u8, 9), row.read(Marker).tag);
        count += 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "missing required resource fails the frame with a typed error" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "needs.score" }, needsScore);

    try testing.expectError(error.MissingSystemResource, app.tick(1.0 / 60.0));
}

test "optional resource parameter tolerates absence" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Score, .{});
    try app.addTypedSystem(.{ .name = "bonus.score" }, bonusOrOne);

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), app.resources.getConst(Score).?.points);

    try app.resources.insert(Bonus, .{ .value = 5 });
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 6), app.resources.getConst(Score).?.points);
}

test "raw context parameter receives the frame delta and declares no access" {
    observed_dt = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "raw.delta" }, recordDelta);

    try app.tick(0.25);
    try testing.expectApproxEqAbs(@as(f32, 0.25), observed_dt, 1e-6);

    const desc = sp.descriptor(recordDelta, .{ .name = "raw.delta" });
    try testing.expectEqual(@as(usize, 0), desc.reads.len);
    try testing.expectEqual(@as(usize, 0), desc.writes.len);
}

test "declared access is derived from the signature" {
    const desc = sp.descriptor(integrate, .{ .name = "physics.integrate", .stage = .fixed_update });

    try testing.expectEqual(.fixed_update, desc.stage);
    try testing.expectEqual(@as(usize, 1), desc.writes.len);
    try testing.expectEqualStrings(engine.access.components(.{Position})[0], desc.writes[0]);
    try testing.expectEqual(@as(usize, 2), desc.reads.len);
    try testing.expect(containsKey(desc.reads, engine.access.components(.{Velocity})[0]));
    try testing.expect(containsKey(desc.reads, engine.access.resources(.{Step})[0]));
}
