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
const Counter = struct { value: u32 = 0 };
const Log = struct { total: u32 = 0 };
const Seen = struct { value: u32 = 0 };
const Snapshot = struct { a: u8 = 0, b: u64 = 0, c: u16 = 0 };

fn bumpLocal(counter: sp.Local(Counter), log: sp.ResMut(Log)) void {
    counter.get().value += 1;
    log.get().total += counter.get().value;
}

fn observeCounter(counter: sp.Local(Counter), seen: sp.ResMut(Seen)) void {
    counter.get().value += 1;
    seen.get().value = counter.get().value;
}

fn sampleLocals(a: sp.Local(u8), b: sp.Local(u64), c: sp.Local(u16), snapshot: sp.ResMut(Snapshot)) void {
    a.get().* +%= 1;
    b.get().* += 10;
    c.get().* += 100;
    snapshot.get().* = .{ .a = a.get().*, .b = b.get().*, .c = c.get().* };
}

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

test "local state is owned per registration, not per function" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Log, .{});
    try app.addTypedSystem(.{ .name = "local.a" }, bumpLocal);
    try app.addTypedSystem(.{ .name = "local.b" }, bumpLocal);

    // Shared storage would give 1 + 2 + 3 + 4 = 10. Independent counters give (1 + 2) * 2 = 6.
    try app.tick(1.0 / 60.0);
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 6), app.resources.getConst(Log).?.total);
}

test "several local parameters get non-overlapping aligned storage" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Snapshot, .{});
    try app.addTypedSystem(.{ .name = "local.layout" }, sampleLocals);

    try app.tick(1.0 / 60.0);
    try app.tick(1.0 / 60.0);
    const snapshot = app.resources.getConst(Snapshot).?.*;
    try testing.expectEqual(@as(u8, 2), snapshot.a);
    try testing.expectEqual(@as(u64, 20), snapshot.b);
    try testing.expectEqual(@as(u16, 200), snapshot.c);

    // u8 at 0, u64 aligned to 8, u16 after it: 18 bytes in total.
    const desc = sp.descriptor(sampleLocals, .{ .name = "local.layout" });
    try testing.expectEqual(@as(?usize, 18), desc.local_state_size);
}

test "scheduler rollback restores local state" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Seen, .{});
    try app.addTypedSystem(.{ .name = "local.observe" }, observeCounter);

    try app.tick(1.0 / 60.0);
    var checkpoint = try app.scheduler.checkpoint();
    defer checkpoint.deinit();
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), app.resources.getConst(Seen).?.value);

    app.scheduler.rollbackTo(&checkpoint);
    // The restored counter is 1, so the next run observes 2 again.
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), app.resources.getConst(Seen).?.value);
}

test "local parameter fails when the system was registered without state" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Seen, .{});
    // A raw runner carries no state block, so the adapter cannot find its `Local` storage.
    try app.addSystem(.{ .name = "local.raw", .run = sp.runner(observeCounter) });

    try testing.expectError(error.MissingLocalState, app.tick(1.0 / 60.0));
}

const Stamp = struct { value: u32 = 0 };

fn stampLocal(counter: sp.Local(Counter), commands: sp.Commands) !void {
    counter.get().value += 1;
    const entity = try commands.spawn();
    try commands.set(entity, Stamp, .{ .value = counter.get().value });
}

fn addStampers(app: *engine.App) !void {
    for ([_][]const u8{ "stamp.a", "stamp.b", "stamp.c" }) |name| {
        try app.addTypedSystem(.{ .name = name, .thread_affinity = .worker }, stampLocal);
    }
}

fn countStamps(app: *engine.App, value: u32) !usize {
    var query = try app.world.query(.{ .read = .{Stamp} });
    defer query.deinit();
    var count: usize = 0;
    while (query.next()) |row| {
        if (row.read(Stamp).value == value) count += 1;
    }
    return count;
}

test "local state matches between serial and parallel execution" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
    defer threaded.deinit();

    var serial = engine.App.init(testing.allocator, .{});
    defer serial.deinit();
    try addStampers(&serial);
    var parallel = engine.App.init(testing.allocator, .{});
    defer parallel.deinit();
    try addStampers(&parallel);
    parallel.scheduler.setParallel(threaded.io());

    for (0..5) |_| {
        try serial.tick(1.0 / 60.0);
        try parallel.tick(1.0 / 60.0);
    }
    try testing.expectEqual(@as(usize, 15), serial.world.entity_count);
    try testing.expectEqual(@as(usize, 15), parallel.world.entity_count);
    // Three instances of one function each count 1..5 on their own, so every value appears three
    // times. Shared storage would instead produce the values 1..15 once each.
    for (1..6) |value| {
        const v: u32 = @intCast(value);
        try testing.expectEqual(@as(usize, 3), try countStamps(&serial, v));
        try testing.expectEqual(@as(usize, 3), try countStamps(&parallel, v));
    }
}

const Health = struct { hp: u32 = 0 };
const Hits = struct { total: u32 = 0 };
const Missing = struct { value: u32 = 0 };

const CombatParams = sp.Group(struct {
    clock: sp.Res(Step),
    health: sp.Query(.{ .write = .{Health} }),
    hits: sp.ResMut(Hits),
});

fn applyDamage(group: *CombatParams) void {
    const amount: u32 = @intFromFloat(group.members.clock.get().dt);
    while (group.members.health.next()) |row| row.write(Health).hp += amount;
    group.members.hits.get().total += 1;
}

test "group members are bound by name and access is the union of the members" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Step, .{ .dt = 2.0 });
    try app.resources.insert(Hits, .{});
    for (0..3) |i| {
        const e = try app.world.spawn();
        try app.world.set(e, Health, .{ .hp = @intCast(i) });
    }
    try app.addTypedSystem(.{ .name = "group.damage" }, applyDamage);
    try app.tick(1.0 / 60.0);

    var query = try app.world.query(.{ .read = .{Health} });
    defer query.deinit();
    var sum: u32 = 0;
    while (query.next()) |row| sum += row.read(Health).hp;
    try testing.expectEqual(@as(u32, 3 + 6), sum);
    try testing.expectEqual(@as(u32, 1), app.resources.getConst(Hits).?.total);

    // One shared read (Step) and two writes (Health, Hits), gathered from the three members.
    const desc = sp.descriptor(applyDamage, .{ .name = "group.damage" });
    try testing.expectEqual(@as(usize, 1), desc.reads.len);
    try testing.expectEqual(@as(usize, 2), desc.writes.len);
}

const CountingParams = sp.Group(struct {
    counter: sp.Local(Counter),
    seen: sp.ResMut(Seen),
});

fn groupCount(bias: sp.Local(u8), group: *CountingParams) void {
    group.members.counter.get().value += 1;
    group.members.seen.get().value = group.members.counter.get().value;
    bias.get().* +%= 1;
}

test "group local state is one block per registration, laid out after top-level locals" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Seen, .{});
    try app.addTypedSystem(.{ .name = "group.count.a" }, groupCount);
    try app.addTypedSystem(.{ .name = "group.count.b" }, groupCount);

    // The u8 local takes byte 0; the group's u32 counter is aligned to byte 4, so the block is 8 bytes.
    const desc = sp.descriptor(groupCount, .{ .name = "group.count.a" });
    try testing.expectEqual(@as(?usize, 8), desc.local_state_size);

    // Each registration keeps its own counter. A shared counter would advance twice per tick and
    // leave `seen` at 6 instead of 3.
    for (0..3) |_| try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 3), app.resources.getConst(Seen).?.value);
}

const Probe = struct {
    pub const system_access: sp.Access = .{};

    pub fn fetch(ctx: *engine.SystemContext) sp.ParamError!Probe {
        _ = ctx;
        probe_live += 1;
        return .{};
    }

    pub fn release(self: *Probe) void {
        _ = self;
        probe_live -= 1;
    }
};
var probe_live: u32 = 0;

const PartialParams = sp.Group(struct {
    probe: Probe,
    missing: sp.Res(Missing),
});

fn needsPartial(group: *PartialParams) void {
    _ = group;
}

test "a group whose member fails to fetch releases the members fetched before it" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "group.partial" }, needsPartial);
    try testing.expectError(error.MissingSystemResource, app.tick(1.0 / 60.0));
    try testing.expectEqual(@as(u32, 0), probe_live);
}

fn touchPosition(query: *sp.Query(.{ .write = .{Position} })) void {
    _ = query.next();
}

fn touchVelocity(query: *sp.Query(.{ .write = .{Velocity} })) void {
    _ = query.next();
}

test "scheduler stats count serial and concurrent runs" {
    var serial = engine.App.init(testing.allocator, .{});
    defer serial.deinit();
    try serial.addTypedSystem(.{ .name = "stats.position" }, touchPosition);
    try serial.addTypedSystem(.{ .name = "stats.velocity" }, touchVelocity);
    try serial.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u64, 2), serial.scheduler.stats.serial_systems);
    try testing.expectEqual(@as(u64, 0), serial.scheduler.stats.parallel_runs);

    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
    defer threaded.deinit();
    var parallel = engine.App.init(testing.allocator, .{});
    defer parallel.deinit();
    try parallel.addTypedSystem(.{ .name = "stats.position", .thread_affinity = .worker }, touchPosition);
    try parallel.addTypedSystem(.{ .name = "stats.velocity", .thread_affinity = .worker }, touchVelocity);
    parallel.scheduler.setParallel(threaded.io());
    try parallel.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u64, 1), parallel.scheduler.stats.parallel_runs);
    try testing.expectEqual(@as(u64, 2), parallel.scheduler.stats.parallel_systems);
    try testing.expectEqual(@as(u64, 0), parallel.scheduler.stats.serial_systems);

    parallel.scheduler.resetStats();
    try testing.expectEqual(@as(u64, 0), parallel.scheduler.stats.parallel_runs);
}
