const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const world_mod = engine;
const relationships = engine;

const OwnedBy = struct {};
const Following = struct {};

fn entity(index: u32, generation: u32) world_mod.EntityHandle {
    return .{ .index = index, .generation = generation };
}

test "typed relationship sets maintain forward and reverse indexes" {
    var owned_by = relationships.RelationshipSet(OwnedBy).init(testing.allocator);
    defer owned_by.deinit();
    var following = relationships.RelationshipSet(Following).init(testing.allocator);
    defer following.deinit();

    const a = entity(0, 1);
    const b = entity(1, 1);
    const c = entity(2, 1);
    try testing.expect(try owned_by.connect(a, b));
    try testing.expect(try owned_by.connect(a, c));
    try testing.expect(try owned_by.connect(b, a));
    try testing.expect(!(try owned_by.connect(a, b)));
    try testing.expect(try following.connect(a, b));
    try testing.expectEqual(@as(usize, 3), owned_by.count());
    try testing.expectEqual(@as(usize, 1), following.count());
    try testing.expect(owned_by.contains(a, b));

    var outgoing = owned_by.relatedTo(a);
    try testing.expectEqual(b, outgoing.next().?);
    try testing.expectEqual(c, outgoing.next().?);
    try testing.expect(outgoing.next() == null);

    var incoming = owned_by.relatedFrom(a);
    try testing.expectEqual(b, incoming.next().?);
    try testing.expect(incoming.next() == null);
}

test "relationship removal repairs indexes and entity cleanup handles self edges" {
    var set = relationships.RelationshipSet(OwnedBy).init(testing.allocator);
    defer set.deinit();

    const a = entity(0, 1);
    const b = entity(1, 1);
    const c = entity(2, 1);
    try testing.expect(try set.connect(a, b));
    try testing.expect(try set.connect(a, c));
    try testing.expect(try set.connect(c, b));
    try testing.expect(try set.connect(b, b));

    try testing.expect(set.disconnect(a, b));
    try testing.expect(!set.disconnect(a, b));
    try testing.expect(set.contains(a, c));
    var incoming = set.relatedFrom(b);
    var saw_c = false;
    var saw_b = false;
    while (incoming.next()) |source| {
        if (std.meta.eql(source, c)) saw_c = true;
        if (std.meta.eql(source, b)) saw_b = true;
    }
    try testing.expect(saw_c and saw_b);
    try testing.expect(incoming.next() == null);

    try testing.expectEqual(@as(usize, 2), set.removeEntity(b));
    try testing.expectEqual(@as(usize, 1), set.count());
    try testing.expect(set.contains(a, c));
    try testing.expectEqual(@as(usize, 1), set.removeEntity(a));
    try testing.expectEqual(@as(usize, 0), set.count());
    try testing.expectEqual(@as(usize, 0), set.removeEntity(c));
}

test "relationship insertion failures leave the logical set unchanged" {
    var fail_offset: usize = 0;
    while (fail_offset < 8) : (fail_offset += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var set = relationships.RelationshipSet(OwnedBy).init(failing.allocator());
        defer set.deinit();
        const a = entity(10, 2);
        const b = entity(11, 2);
        failing.fail_index = failing.alloc_index + fail_offset;

        const connected = set.connect(a, b) catch |err| {
            try testing.expect(err == error.OutOfMemory);
            try testing.expectEqual(@as(usize, 0), set.count());
            try testing.expect(!set.contains(a, b));
            var out = set.relatedTo(a);
            try testing.expect(out.next() == null);
            continue;
        };
        try testing.expect(connected);
        try testing.expectEqual(@as(usize, 1), set.count());
        try testing.expect(set.contains(a, b));
    }
}

test "invalid relationship handles are rejected" {
    var set = relationships.RelationshipSet(OwnedBy).init(testing.allocator);
    defer set.deinit();
    try testing.expectError(error.InvalidEntity, set.connect(.invalid, entity(1, 1)));
    try testing.expectEqual(@as(usize, 0), set.count());
}

test "World despawn automatically removes incoming, outgoing, and self relationships" {
    var world = world_mod.World.init(testing.allocator, .{ .index = 3, .generation = 1 });
    defer world.deinit();
    var set = relationships.RelationshipSet(OwnedBy).init(testing.allocator);
    defer set.deinit();
    try set.attach(&world);

    const a = try world.spawn();
    const b = try world.spawn();
    const c = try world.spawn();
    try testing.expect(try set.connect(a, b));
    try testing.expect(try set.connect(b, a));
    try testing.expect(try set.connect(a, a));
    try testing.expect(try set.connect(c, a));
    try testing.expect(try set.connect(b, c));

    try testing.expect(try world.despawn(a));
    try testing.expectEqual(@as(usize, 1), set.count());
    try testing.expect(set.contains(b, c));
    try testing.expect(!set.contains(a, b));
    try testing.expect(!set.contains(b, a));
    try testing.expect(!set.contains(a, a));
    try testing.expect(!set.contains(c, a));

    set.detach();
    try testing.expect(try world.despawn(b));
    try testing.expectEqual(@as(usize, 1), set.count());
}

test "attaching validates existing endpoints and attached sets reject foreign handles" {
    var owner_world = world_mod.World.init(testing.allocator, .{ .index = 5, .generation = 1 });
    defer owner_world.deinit();
    var foreign_world = world_mod.World.init(testing.allocator, .{ .index = 6, .generation = 1 });
    defer foreign_world.deinit();
    const owner = try owner_world.spawn();
    const foreign = try foreign_world.spawn();

    var set = relationships.RelationshipSet(OwnedBy).init(testing.allocator);
    defer set.deinit();
    try testing.expect(try set.connect(owner, foreign));
    try testing.expectError(error.InvalidEntity, set.attach(&owner_world));
    _ = set.removeEntity(foreign);

    try set.attach(&owner_world);
    try testing.expectError(error.InvalidEntity, set.connect(owner, foreign));
    try testing.expectEqual(@as(usize, 0), set.count());
}

test "large relationship groups remove all edges and repair swapped indexes" {
    var relations = engine.RelationshipSet(OwnedBy).init(testing.allocator);
    defer relations.deinit();
    const source = engine.EntityHandle{ .index = 1, .generation = 1 };
    const count: u32 = 4096;
    for (0..count) |index| {
        const target = engine.EntityHandle{ .index = @intCast(index + 2), .generation = 1 };
        try testing.expect(try relations.connect(source, target));
    }
    try testing.expectEqual(@as(usize, count), relations.removeEntity(source));
    try testing.expectEqual(@as(usize, 0), relations.count());
    var incoming = relations.relatedTo(source);
    var outgoing = relations.relatedFrom(.{ .index = count + 1, .generation = 1 });
    try testing.expect(incoming.next() == null);
    try testing.expect(outgoing.next() == null);
}

test "detach marks name each source of an edge to a despawned target once, and a despawned source is never taken" {
    var world = world_mod.World.init(testing.allocator, .{ .index = 7, .generation = 1 });
    defer world.deinit();
    var set = relationships.RelationshipSet(OwnedBy).init(testing.allocator);
    defer set.deinit();
    try set.attach(&world);

    const a = try world.spawn();
    const b = try world.spawn();
    const c = try world.spawn();
    const d = try world.spawn();
    try testing.expect(try set.connect(a, b));
    try testing.expect(try set.connect(c, b));
    try testing.expect(try set.connect(d, a));

    // Despawning b detaches its two sources. d still points at a, so it is not marked.
    try testing.expect(try world.despawn(b));
    var taken_a: usize = 0;
    var taken_c: usize = 0;
    while (set.takeDetached()) |source| {
        if (source.toU64() == a.toU64()) {
            taken_a += 1;
        } else if (source.toU64() == c.toU64()) {
            taken_c += 1;
        } else {
            return error.UnexpectedDetach;
        }
    }
    try testing.expectEqual(@as(usize, 1), taken_a);
    try testing.expectEqual(@as(usize, 1), taken_c);
    try testing.expect(set.takeDetached() == null);

    // A source despawned while marked loses its mark, so it is never returned.
    const e = try world.spawn();
    const f = try world.spawn();
    const g = try world.spawn();
    try testing.expect(try set.connect(e, f));
    try testing.expect(try set.connect(g, f));
    try testing.expect(try world.despawn(f));
    try testing.expect(try world.despawn(e));
    const last = set.takeDetached() orelse return error.ExpectedDetach;
    try testing.expectEqual(g.toU64(), last.toU64());
    try testing.expect(set.takeDetached() == null);
}

test "edge churn keeps free slots in the relationship bucket indexes" {
    var owned_by = relationships.RelationshipSet(OwnedBy).init(testing.allocator);
    defer owned_by.deinit();
    const target = entity(0, 1);
    for (1..21) |generation| {
        for (1..1001) |index| {
            const source = entity(@intCast(index), @intCast(generation));
            try testing.expect(try owned_by.connect(source, target));
            try testing.expectEqual(@as(usize, 1), owned_by.removeEntity(source));
        }
    }
    try testing.expectEqual(@as(usize, 0), owned_by.count());
    // Bucket keys embed the generation, so churn never reuses one; tombstones must not take over the free slots
    // (they are purged before inserts, so at least about half of the slots without a bucket stay free).
    const map = &owned_by.outgoing.entries;
    var free: usize = 0;
    for (map.metadata.?[0..map.capacity()]) |slot| {
        if (slot.isFree()) free += 1;
    }
    try testing.expect(free * 4 >= map.capacity() - map.count());
}
