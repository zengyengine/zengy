const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;
const testing = std.testing;
const World = engine.World;
const Disabled = engine.Disabled;

const Pos = struct { x: f32 = 0 };
const Tag = struct {};
const Prototype = struct {};
const Seen = struct { n: u32 = 0 };

fn countMatches(world: *World, comptime spec: anytype) !usize {
    var q = try world.query(spec);
    defer q.deinit();
    var n: usize = 0;
    while (q.next()) |_| n += 1;
    return n;
}

fn spawnPos(world: *World) !engine.EntityHandle {
    const e = try world.spawn();
    try world.set(e, Pos, .{});
    return e;
}

test "default queries skip entities that hold Disabled" {
    var world = World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();

    const a = try spawnPos(&world);
    const b = try spawnPos(&world);
    _ = a;
    try testing.expectEqual(@as(usize, 2), try countMatches(&world, .{ .read = .{Pos} }));

    try world.set(b, Disabled, .{});
    try testing.expect(world.isDisabled(b));
    try testing.expect(!world.isQueryable(b));
    try testing.expectEqual(@as(usize, 1), try countMatches(&world, .{ .read = .{Pos} }));
    try testing.expectEqual(@as(usize, 1), try countMatches(&world, .{ .write = .{Pos} }));

    // Direct access ignores the filter: the entity is alive and keeps its data.
    try testing.expect(world.isAlive(b));
    try testing.expect(world.getConst(b, Pos) != null);
    try testing.expect(world.has(b, Pos));

    _ = try world.remove(b, Disabled);
    try testing.expect(!world.isDisabled(b));
    try testing.expectEqual(@as(usize, 2), try countMatches(&world, .{ .read = .{Pos} }));
}

test "naming Disabled in a term or in allow lifts its filter" {
    var world = World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();

    _ = try spawnPos(&world);
    const off = try spawnPos(&world);
    try world.set(off, Disabled, .{});

    try testing.expectEqual(@as(usize, 2), try countMatches(&world, .{ .read = .{Pos}, .allow = .{Disabled} }));
    try testing.expectEqual(@as(usize, 2), try countMatches(&world, .{ .read = .{Pos}, .optional = .{Disabled} }));
    // Only the disabled ones.
    try testing.expectEqual(@as(usize, 1), try countMatches(&world, .{ .read = .{ Pos, Disabled } }));
    // Explicitly enabled ones: same result as the default, written out.
    try testing.expectEqual(@as(usize, 1), try countMatches(&world, .{ .read = .{Pos}, .without = .{Disabled} }));
    // any_of-only queries use the same filter.
    try testing.expectEqual(@as(usize, 1), try countMatches(&world, .{ .any_of = .{ Pos, Tag } }));
    try testing.expectEqual(@as(usize, 2), try countMatches(&world, .{ .any_of = .{ Pos, Tag }, .allow = .{Disabled} }));
}

test "single and getMany honor the default filter" {
    var world = World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();

    const on = try spawnPos(&world);
    const off = try spawnPos(&world);
    try world.set(off, Disabled, .{});

    {
        var q = try world.query(.{ .read = .{Pos} });
        defer q.deinit();
        const row = try q.single();
        try testing.expectEqual(on, row.entity);
    }
    {
        var q = try world.query(.{ .read = .{Pos} });
        defer q.deinit();
        var rows: [1]@TypeOf(q).Row = undefined;
        try testing.expectError(error.EntityDoesNotMatch, q.getMany(&.{off}, &rows));
        try q.getMany(&.{on}, &rows);
    }
    {
        var q = try world.query(.{ .read = .{Pos}, .allow = .{Disabled} });
        defer q.deinit();
        var rows: [2]@TypeOf(q).Row = undefined;
        try q.getMany(&.{ on, off }, &rows);
    }
}

test "custom disabling components filter like Disabled" {
    var world = World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();

    const proto = try spawnPos(&world);
    try world.set(proto, Prototype, .{});
    _ = try spawnPos(&world);

    // Not registered yet: an ordinary marker.
    try testing.expectEqual(@as(usize, 2), try countMatches(&world, .{ .read = .{Pos} }));

    try world.registerDisablingComponent(Prototype);
    try world.registerDisablingComponent(Prototype);
    try testing.expectEqual(@as(usize, 2), world.disablingComponents().len);
    try testing.expect(world.isDisabled(proto));
    try testing.expectEqual(@as(usize, 1), try countMatches(&world, .{ .read = .{Pos} }));
    try testing.expectEqual(@as(usize, 2), try countMatches(&world, .{ .read = .{Pos}, .allow = .{Prototype} }));

    // Allowing one disabling component does not allow the others.
    try world.set(proto, Disabled, .{});
    try testing.expectEqual(@as(usize, 1), try countMatches(&world, .{ .read = .{Pos}, .allow = .{Prototype} }));
    try testing.expectEqual(@as(usize, 2), try countMatches(&world, .{ .read = .{Pos}, .allow = .{ Prototype, Disabled } }));
}

/// Distinct marker types; component ids derive from type names, so each needs its own name.
fn Marker(comptime index: usize) type {
    return struct {
        const marker_index = index;
    };
}

test "the disabling component list is bounded" {
    var world = World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();

    inline for (1..engine.world.max_disabling_components) |i| {
        try world.registerDisablingComponent(Marker(i));
    }
    const Extra = struct {};
    try testing.expectError(error.TooManyDisablingComponents, world.registerDisablingComponent(Extra));
    // Already registered types still succeed.
    try world.registerDisablingComponent(Disabled);
}

test "registering a disabling component is rejected while a query is open" {
    var world = World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    _ = try spawnPos(&world);

    var q = try world.query(.{ .read = .{Pos} });
    defer q.deinit();
    try testing.expectError(error.MutationDuringActiveQuery, world.registerDisablingComponent(Prototype));
}

test "allowing VisibilityGate lets a query see entities behind inactive gates" {
    var world = World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();

    var gate: engine.VisibilityGate = .{};
    const staged = try world.spawnGated(&gate);
    try world.set(staged, Pos, .{});
    _ = try spawnPos(&world);

    try testing.expect(!world.isQueryable(staged));
    try testing.expect(!world.isDisabled(staged));
    try testing.expectEqual(@as(usize, 1), try countMatches(&world, .{ .read = .{Pos} }));
    try testing.expectEqual(@as(usize, 2), try countMatches(&world, .{ .read = .{Pos}, .allow = .{engine.VisibilityGate} }));

    // Gate and Disabled are separate filters, lifted separately.
    try world.set(staged, Disabled, .{});
    try testing.expectEqual(@as(usize, 1), try countMatches(&world, .{ .read = .{Pos}, .allow = .{engine.VisibilityGate} }));
    try testing.expectEqual(@as(usize, 2), try countMatches(&world, .{ .read = .{Pos}, .allow = .{ engine.VisibilityGate, Disabled } }));

    gate.setActive(true);
    try testing.expect(world.isVisible(staged));
    try testing.expect(!world.isQueryable(staged));
    _ = try world.remove(staged, Disabled);
    try testing.expect(world.isQueryable(staged));
    try testing.expectEqual(@as(usize, 2), try countMatches(&world, .{ .read = .{Pos} }));
}

fn disableAll(ctx: *engine.SystemContext) !void {
    var q = try ctx.query(.{ .read = .{Pos} });
    defer q.deinit();
    while (q.next()) |row| try ctx.commands.set(row.entity, Disabled, .{});
}

fn countTyped(query: *sp.Query(.{ .read = .{Pos} }), seen: sp.ResMut(Seen)) void {
    while (query.next()) |_| seen.get().n += 1;
}

test "systems disable entities through commands and typed queries skip them" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Seen, .{});
    _ = try spawnPos(&app.world);
    _ = try spawnPos(&app.world);

    const Switch = struct { on: bool = false };
    try app.resources.insert(Switch, .{});
    const switchOn = struct {
        fn check(ctx: *const engine.SystemContext) bool {
            return ctx.resources.getConst(Switch).?.on;
        }
    }.check;
    try app.addSystem(.{ .name = "disable", .stage = .pre_update, .run = disableAll, .run_if = switchOn });
    try app.addTypedSystem(.{ .name = "count" }, countTyped);

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), app.resources.getConst(Seen).?.n);

    app.resources.get(Switch).?.on = true;
    try app.tick(1.0 / 60.0);
    // Commands apply at the end of pre_update, so the counting system in update sees no entity.
    try testing.expectEqual(@as(u32, 2), app.resources.getConst(Seen).?.n);
}

test "a disabled entity despawns normally and its slot is reused enabled" {
    var world = World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();

    const e = try spawnPos(&world);
    try world.set(e, Disabled, .{});
    try testing.expect(try world.despawn(e));
    try testing.expect(!world.isDisabled(e));

    const reused = try spawnPos(&world);
    try testing.expectEqual(e.index, reused.index);
    try testing.expect(!world.isDisabled(reused));
    try testing.expectEqual(@as(usize, 1), try countMatches(&world, .{ .read = .{Pos} }));
}
