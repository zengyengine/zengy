const std = @import("std");
const engine = @import("engine");
const conditions = engine.conditions;
const sp = engine.system_params;
const testing = std.testing;
const SystemContext = engine.SystemContext;

const Hits = struct { n: u32 = 0 };
const Probe = struct { evaluated: u32 = 0 };
const Flags = struct { a: bool = false, b: bool = false };
const Mode = enum { menu, playing };
const Settings = struct { mode: Mode = .menu, level: u32 = 0 };
const Enemy = struct { hp: u32 = 1 };
const Ping = struct { id: u32 = 0 };

fn flagA(ctx: *const SystemContext) bool {
    return ctx.resources.getConst(Flags).?.a;
}

fn flagB(ctx: *const SystemContext) bool {
    return ctx.resources.getConst(Flags).?.b;
}

/// Records that it was evaluated, then returns true. Used to observe short-circuiting.
fn probeTrue(ctx: *const SystemContext) bool {
    ctx.resources.get(Probe).?.evaluated += 1;
    return true;
}

fn probeFalse(ctx: *const SystemContext) bool {
    ctx.resources.get(Probe).?.evaluated += 1;
    return false;
}

fn hit(ctx: *SystemContext) !void {
    ctx.resources.get(Hits).?.n += 1;
}

fn hits(app: *engine.App) u32 {
    return app.resources.getConst(Hits).?.n;
}

/// Ticks once and reports whether the gated system ran.
fn ranOnTick(app: *engine.App) !bool {
    const before = hits(app);
    try app.tick(1.0 / 60.0);
    return hits(app) != before;
}

fn setFlags(app: *engine.App, a: bool, b: bool) void {
    app.resources.get(Flags).?.* = .{ .a = a, .b = b };
}

fn gatedApp(app: *engine.App, comptime cond: engine.RunConditionFn) !void {
    try app.resources.insert(Hits, .{});
    try app.resources.insert(Flags, .{});
    try app.resources.insert(Probe, .{});
    try app.addSystem(.{ .name = "gated", .run = hit, .run_if = cond });
}

test "all, any, not and xor follow their truth tables" {
    const Case = struct { a: bool, b: bool };
    const cases = [_]Case{ .{ .a = false, .b = false }, .{ .a = true, .b = false }, .{ .a = false, .b = true }, .{ .a = true, .b = true } };

    inline for (.{ "all", "any", "xor", "not_a" }) |kind| {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        const cond = comptime if (std.mem.eql(u8, kind, "all"))
            conditions.all(.{ flagA, flagB })
        else if (std.mem.eql(u8, kind, "any"))
            conditions.any(.{ flagA, flagB })
        else if (std.mem.eql(u8, kind, "xor"))
            conditions.xor(flagA, flagB)
        else
            conditions.not(flagA);
        try gatedApp(&app, cond);
        for (cases) |c| {
            setFlags(&app, c.a, c.b);
            const expected = if (comptime std.mem.eql(u8, kind, "all"))
                c.a and c.b
            else if (comptime std.mem.eql(u8, kind, "any"))
                c.a or c.b
            else if (comptime std.mem.eql(u8, kind, "xor"))
                c.a != c.b
            else
                !c.a;
            try testing.expectEqual(expected, try ranOnTick(&app));
        }
    }
}

test "all and any stop at the first operand that decides the result" {
    {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try gatedApp(&app, conditions.all(.{ probeFalse, probeTrue, probeTrue }));
        try testing.expect(!try ranOnTick(&app));
        try testing.expectEqual(@as(u32, 1), app.resources.getConst(Probe).?.evaluated);
    }
    {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try gatedApp(&app, conditions.any(.{ probeFalse, probeTrue, probeTrue }));
        try testing.expect(try ranOnTick(&app));
        try testing.expectEqual(@as(u32, 2), app.resources.getConst(Probe).?.evaluated);
    }
}

test "empty lists, nesting and slices compose like boolean expressions" {
    const empty = [_]engine.RunConditionFn{};
    {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try gatedApp(&app, conditions.all(.{}));
        try testing.expect(try ranOnTick(&app));
    }
    {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try gatedApp(&app, conditions.any(&empty));
        try testing.expect(!try ranOnTick(&app));
    }
    {
        // a and not (b or never)
        const slice = [_]engine.RunConditionFn{ flagB, conditions.never };
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try gatedApp(&app, conditions.all(.{ flagA, conditions.not(conditions.any(&slice)) }));
        setFlags(&app, true, false);
        try testing.expect(try ranOnTick(&app));
        setFlags(&app, true, true);
        try testing.expect(!try ranOnTick(&app));
        setFlags(&app, false, false);
        try testing.expect(!try ranOnTick(&app));
    }
    {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try gatedApp(&app, conditions.always);
        try testing.expect(try ranOnTick(&app));
    }
}

test "resource conditions check presence, equality and a predicate" {
    const isLate = struct {
        fn check(s: *const Settings) bool {
            return s.level >= 3;
        }
    }.check;

    inline for (.{ "exists", "equals", "matches" }) |kind| {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        const cond = comptime if (std.mem.eql(u8, kind, "exists"))
            conditions.resourceExists(Settings)
        else if (std.mem.eql(u8, kind, "equals"))
            conditions.resourceEquals(Settings, .{ .mode = .playing, .level = 1 })
        else
            conditions.resourceMatches(Settings, isLate);
        try gatedApp(&app, cond);

        // Missing resource: every resource condition is false.
        try testing.expect(!try ranOnTick(&app));

        try app.resources.insert(Settings, .{ .mode = .playing, .level = 1 });
        const with_level_1 = try ranOnTick(&app);
        app.resources.get(Settings).?.level = 3;
        const with_level_3 = try ranOnTick(&app);

        if (comptime std.mem.eql(u8, kind, "exists")) {
            try testing.expect(with_level_1 and with_level_3);
        } else if (comptime std.mem.eql(u8, kind, "equals")) {
            try testing.expect(with_level_1 and !with_level_3);
        } else {
            try testing.expect(!with_level_1 and with_level_3);
        }
    }
}

test "anyWith ignores entities behind an inactive visibility gate" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try gatedApp(&app, conditions.anyWith(Enemy));

    try testing.expect(!try ranOnTick(&app));

    var gate: engine.VisibilityGate = .{};
    const hidden = try app.world.spawnGated(&gate);
    try app.world.set(hidden, Enemy, .{});
    try testing.expect(!try ranOnTick(&app));

    gate.setActive(true);
    try testing.expect(try ranOnTick(&app));

    _ = try app.world.despawn(hidden);
    try testing.expect(!try ranOnTick(&app));
}

const ChangedHits = struct { n: u32 = 0 };

fn countChanged(ctx: *SystemContext) !void {
    ctx.resources.get(ChangedHits).?.n += 1;
}

fn changedHits(app: *engine.App) u32 {
    return app.resources.getConst(ChangedHits).?.n;
}

test "anyAdded uses the system's change window and needs change tracking" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try gatedApp(&app, conditions.anyAdded(Enemy));

    // Untracked: the condition is false even though an Enemy was just added.
    const first = try app.world.spawn();
    try app.world.set(first, Enemy, .{});
    try testing.expect(!try ranOnTick(&app));

    try app.world.enableChangeTracking(Enemy);
    const second = try app.world.spawn();
    try app.world.set(second, Enemy, .{});
    try testing.expect(try ranOnTick(&app));
    // Seen once: the next evaluation starts after the run that saw it.
    try testing.expect(!try ranOnTick(&app));
}

test "anyChanged reports writes since the system last ran or was skipped" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(ChangedHits, .{});
    try app.addSystem(.{ .name = "changed", .run = countChanged, .run_if = conditions.anyChanged(Enemy) });
    try app.world.enableChangeTracking(Enemy);
    const e = try app.world.spawn();
    try app.world.set(e, Enemy, .{});

    // The insert counts as a change once.
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), changedHits(&app));
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), changedHits(&app));

    app.world.get(e, Enemy).?.hp = 9;
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), changedHits(&app));
}

test "anyRemoved reports removals since the system last ran or was skipped" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try gatedApp(&app, conditions.anyRemoved(Enemy));
    try app.world.enableChangeTracking(Enemy);

    const e = try app.world.spawn();
    try app.world.set(e, Enemy, .{});
    try testing.expect(!try ranOnTick(&app));

    _ = try app.world.remove(e, Enemy);
    try testing.expect(try ranOnTick(&app));
    try testing.expect(!try ranOnTick(&app));

    // Despawning an entity that holds the component counts as a removal too.
    const other = try app.world.spawn();
    try app.world.set(other, Enemy, .{});
    _ = try app.world.despawn(other);
    try testing.expect(try ranOnTick(&app));
}

test "anyRemoved is false for components without change tracking" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try gatedApp(&app, conditions.anyRemoved(Enemy));

    const e = try app.world.spawn();
    try app.world.set(e, Enemy, .{});
    _ = try app.world.remove(e, Enemy);
    try testing.expect(!try ranOnTick(&app));
}

test "messageWritten is false without a channel" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try gatedApp(&app, conditions.messageWritten(Ping));
    try testing.expect(!try ranOnTick(&app));
}

const PingWriter = struct { write_next: bool = false };

fn writePing(writer: sp.MessageWriter(Ping), state: sp.ResMut(PingWriter)) !void {
    if (!state.get().write_next) return;
    state.get().write_next = false;
    try writer.write(.{ .id = 1 });
}

test "messageWritten sees only messages written earlier in the current frame" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(PingWriter, .{});
    try app.addMessageChannel(Ping);
    try app.addTypedSystem(.{ .name = "ping.write", .stage = .pre_update }, writePing);
    try gatedApp(&app, conditions.messageWritten(Ping));

    try testing.expect(!try ranOnTick(&app));
    app.resources.get(PingWriter).?.write_next = true;
    try testing.expect(try ranOnTick(&app));
    // The message is still retained for readers next frame, but it was not written in that frame.
    try testing.expect(!try ranOnTick(&app));
}

test "timePaused follows the Time resource" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try gatedApp(&app, conditions.not(conditions.timePaused));

    try testing.expect(try ranOnTick(&app));
    app.resources.get(engine.Time).?.paused = true;
    try testing.expect(!try ranOnTick(&app));
    app.resources.get(engine.Time).?.paused = false;
    try testing.expect(try ranOnTick(&app));
}

test "combined conditions gate systems in parallel batches like serial ones" {
    var app = engine.App.init(testing.allocator, .{ .enable_parallel = true, .parallel_threads = 2 });
    defer app.deinit();
    try app.resources.insert(Flags, .{ .a = true, .b = false });

    const Counter = struct { n: u32 = 0 };
    const bump = struct {
        fn run(ctx: *SystemContext) !void {
            var q = try ctx.query(.{ .write = .{Counter} });
            defer q.deinit();
            while (q.next()) |row| row.write(Counter).n += 1;
        }
    }.run;
    const e = try app.world.spawn();
    try app.world.set(e, Counter, .{});

    try app.addSystem(.{
        .name = "bump.on",
        .thread_affinity = .any,
        .writes = &.{"Counter"},
        .run = bump,
        .run_if = conditions.all(.{ flagA, conditions.not(flagB) }),
    });
    try app.addSystem(.{
        .name = "bump.off",
        .thread_affinity = .any,
        .writes = &.{"Counter"},
        .run = bump,
        .run_if = conditions.any(.{ flagB, conditions.never }),
    });

    try app.initialize();
    try testing.expect(app.parallel_io != null);
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), app.world.getConst(e, Counter).?.n);
}
