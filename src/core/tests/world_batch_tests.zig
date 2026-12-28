//! Tests of the pool-level change summary, batch despawn and mutually exclusive components.
const std = @import("std");
const engine = @import("engine");
const testing = std.testing;

const World = engine.World;
const EntityHandle = engine.EntityHandle;
const CommandBuffer = engine.CommandBuffer;

const Health = struct { value: u32 = 0 };
const Tag = struct {};

const Movement = struct {};
const Idle = struct {
    pub const exclusive_group = Movement;
};
const Walking = struct {
    speed: f32 = 1,
    pub const exclusive_group = Movement;
};
const Running = struct {
    speed: f32 = 4,
    pub const exclusive_group = Movement;

    var removed: u32 = 0;
    var removed_while_walking: bool = false;
    pub fn onRemove(ctx: *engine.world.ComponentHookContext) void {
        removed += 1;
        removed_while_walking = ctx.world.has(ctx.entity, Walking);
    }
};
/// Brings `Idle` along unless the entity already moves.
const Actor = struct {
    pub const required_components = .{Idle};
};

const ChildOf = struct {
    pub const relationship = .{ .on_target_despawn = .cascade };
};

fn testWorld() World {
    return World.init(testing.allocator, .{ .index = 1, .generation = 1 });
}

fn countChanged(world: *World, since: u64) !usize {
    var query = try engine.world.Query(.{ .read = .{Health}, .changed = .{Health} }).initWith(world, since, world.tick);
    defer query.deinit();
    var count: usize = 0;
    while (query.next()) |_| count += 1;
    return count;
}

fn countAdded(world: *World, since: u64) !usize {
    var query = try engine.world.Query(.{ .read = .{Health}, .added = .{Health} }).initWith(world, since, world.tick);
    defer query.deinit();
    var count: usize = 0;
    while (query.next()) |_| count += 1;
    return count;
}

test "every write path reaches the change summary of its pool" {
    var world = testWorld();
    defer world.deinit();
    try world.enableChangeTracking(Health);
    const first = try world.spawnBundle(.{Health{}});
    const second = try world.spawnBundle(.{Health{}});
    try testing.expectEqual(@as(usize, 2), try countAdded(&world, 0));

    var seen = world.tick;
    try testing.expectEqual(@as(usize, 0), try countChanged(&world, seen));
    try testing.expectEqual(@as(usize, 0), try countAdded(&world, seen));

    world.advanceTick();
    try world.set(first, Health, .{ .value = 1 });
    try testing.expectEqual(@as(usize, 1), try countChanged(&world, seen));
    try testing.expectEqual(@as(usize, 0), try countAdded(&world, seen));

    seen = world.tick;
    world.advanceTick();
    world.get(second, Health).?.value = 2;
    try testing.expectEqual(@as(usize, 1), try countChanged(&world, seen));

    seen = world.tick;
    world.advanceTick();
    world.markChanged(first, Health);
    try testing.expectEqual(@as(usize, 1), try countChanged(&world, seen));

    seen = world.tick;
    world.advanceTick();
    {
        var query = try world.query(.{ .write = .{Health} });
        defer query.deinit();
        while (query.next()) |row| row.write(Health).value += 1;
    }
    try testing.expectEqual(@as(usize, 2), try countChanged(&world, seen));

    seen = world.tick;
    try testing.expectEqual(@as(usize, 0), try countChanged(&world, seen));
}

test "a change recorded at an older tick does not lower the summary" {
    var world = testWorld();
    defer world.deinit();
    try world.enableChangeTracking(Health);
    const a = try world.spawnBundle(.{Health{}});
    const b = try world.spawnBundle(.{Health{}});
    world.tick = 10;
    // Systems of one parallel batch hold consecutive ticks and may write in any order.
    world.markChangedAtTick(a, Health, 10);
    world.markChangedAtTick(b, Health, 9);
    try testing.expectEqual(@as(usize, 1), try countChanged(&world, 9));
    try testing.expectEqual(@as(usize, 2), try countChanged(&world, 8));
}

test "a restored snapshot still reports the changes it holds" {
    var world = testWorld();
    defer world.deinit();
    try world.enableChangeTracking(Health);
    world.tick = 5;
    _ = try world.spawnBundle(.{Health{}});
    var snapshot = World.Snapshot.init(testing.allocator);
    defer snapshot.deinit();
    try snapshot.capture(&world);
    try testing.expectEqual(@as(usize, 1), try world.despawnAll(.{ .read = .{Health} }));
    snapshot.restore(&world);
    try testing.expectEqual(@as(usize, 1), try countChanged(&world, 4));
    try testing.expectEqual(@as(usize, 1), try countAdded(&world, 4));
}

test "despawnAll removes exactly the entities its query matches" {
    var world = testWorld();
    defer world.deinit();
    for (0..100) |i| {
        const entity = try world.spawnBundle(.{Health{ .value = @intCast(i) }});
        if (i % 4 == 0) try world.set(entity, Tag, .{});
    }
    try testing.expectEqual(@as(usize, 25), try world.despawnAll(.{ .read = .{ Health, Tag } }));
    try testing.expectEqual(@as(usize, 75), world.entity_count);
    try testing.expectEqual(@as(usize, 0), try world.despawnAll(.{ .read = .{Tag} }));
    try testing.expectEqual(@as(usize, 75), try world.despawnAll(.{ .read = .{Health} }));
    try testing.expectEqual(@as(usize, 0), world.entity_count);
}

test "despawnMany skips dead and repeated handles and follows cascades" {
    var world = testWorld();
    defer world.deinit();
    try world.relations.register(ChildOf, &world);
    const parent = try world.spawn();
    const child = try world.spawn();
    const grandchild = try world.spawn();
    const other = try world.spawn();
    const dead = try world.spawn();
    _ = try world.relations.connect(ChildOf, child, parent);
    _ = try world.relations.connect(ChildOf, grandchild, child);
    _ = try world.despawn(dead);
    try testing.expectEqual(@as(usize, 3), try world.despawnMany(&.{ parent, dead, child, parent }));
    try testing.expect(world.isAlive(other));
    try testing.expectEqual(@as(usize, 1), world.entity_count);
}

test "despawnMany leaves the world unchanged when memory runs out" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var world = World.init(failing.allocator(), .{ .index = 1, .generation = 1 });
    defer world.deinit();
    try world.enableChangeTracking(Health);
    var handles: [300]EntityHandle = undefined;
    for (&handles) |*handle| handle.* = try world.spawnBundle(.{Health{}});
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try testing.expectError(error.OutOfMemory, world.despawnMany(&handles));
    try testing.expectEqual(@as(usize, handles.len), world.entity_count);
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try testing.expectEqual(@as(usize, handles.len), try world.despawnMany(&handles));
}

test "queued batch despawns resolve pending handles and survive a merge" {
    var world = testWorld();
    defer world.deinit();
    var events = engine.EventBus.init(testing.allocator, 16, .drop_newest);
    defer events.deinit();
    const live = try world.spawnBundle(.{Health{}});
    const kept = try world.spawn();

    var worker = CommandBuffer.init(testing.allocator);
    defer worker.deinit();
    const pending = try worker.spawn();
    try worker.despawnMany(&.{ live, pending, live });
    try worker.despawnAll(&world, .{ .read = .{Health} });

    var main = CommandBuffer.init(testing.allocator);
    defer main.deinit();
    const survivor = try main.spawn();
    try main.set(survivor, Tag, .{});
    try main.append(&worker);
    worker.clear();
    try main.apply(&world, &events);

    try testing.expect(!world.isAlive(live));
    try testing.expect(world.isAlive(kept));
    try testing.expectEqual(@as(usize, 2), world.entity_count);
    try testing.expectEqual(@as(usize, 1), try world.despawnAll(.{ .read = .{Tag} }));
}

test "writing one component of an exclusive group removes the other" {
    var world = testWorld();
    defer world.deinit();
    try world.enableChangeTracking(Running);
    const entity = try world.spawnBundle(.{ Health{}, Running{} });
    Running.removed = 0;
    try world.set(entity, Walking, .{ .speed = 2 });
    try testing.expect(world.has(entity, Walking) and !world.has(entity, Running));
    try testing.expect(world.has(entity, Health));
    try testing.expectEqual(@as(u32, 1), Running.removed);
    try testing.expect(!Running.removed_while_walking);
    var removals = world.removedSinceFrom(Running, 0);
    try testing.expectEqual(entity, removals.next().?);

    // A second write of the same component is a plain replacement.
    try world.set(entity, Walking, .{ .speed = 3 });
    try testing.expectEqual(@as(f32, 3), world.getConst(entity, Walking).?.speed);
    try world.setBundle(entity, .{ Running{}, Health{ .value = 1 } });
    try testing.expect(world.has(entity, Running) and !world.has(entity, Walking));
}

test "a bundle may not hold two components of one exclusive group" {
    var world = testWorld();
    defer world.deinit();
    try testing.expectError(error.ExclusiveComponentConflict, world.spawnBundle(.{ Walking{}, Running{} }));
    try testing.expectEqual(@as(usize, 0), world.entity_count);
}

test "a required default never replaces an exclusive component" {
    var world = testWorld();
    defer world.deinit();
    const idle = try world.spawnBundle(.{Actor{}});
    try testing.expect(world.has(idle, Idle));
    const spawned = try world.spawnBundle(.{ Actor{}, Walking{} });
    try testing.expect(world.has(spawned, Walking) and !world.has(spawned, Idle));
    const running = try world.spawnBundle(.{Running{}});
    try world.set(running, Actor, .{});
    try testing.expect(world.has(running, Running) and !world.has(running, Idle));

    var events = engine.EventBus.init(testing.allocator, 16, .drop_newest);
    defer events.deinit();
    var commands = CommandBuffer.init(testing.allocator);
    defer commands.deinit();
    const queued = try commands.spawn();
    try commands.set(queued, Running, .{});
    try commands.set(queued, Actor, .{});
    try commands.set(idle, Walking, .{});
    try commands.apply(&world, &events);
    try testing.expect(world.has(idle, Walking) and !world.has(idle, Idle));
    var running_count: usize = 0;
    var query = try world.query(.{ .read = .{ Running, Actor }, .without = .{Idle} });
    defer query.deinit();
    while (query.next()) |_| running_count += 1;
    try testing.expectEqual(@as(usize, 2), running_count);
}
