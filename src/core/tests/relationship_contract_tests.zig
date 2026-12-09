const std = @import("std");
const engine = @import("engine");
const testing = std.testing;

/// Each source has one owner, and a player may own many items.
const OwnedBy = struct {
    pub const relationship = .{ .source = .one, .target = .many };
};

/// Unrestricted: any number of edges, duplicates rejected, cycles and self edges allowed.
const Likes = struct {
    pub const relationship = .{};
};

/// A tree: cycles are rejected.
const ChildOf = struct {
    pub const relationship = .{ .allow_cycles = false };
};

/// Each ship has at most one pilot.
const Pilots = struct {
    pub const relationship = .{ .target = .one };
};

test "one-to-many: a source keeps one target while a target keeps many sources" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(OwnedBy);

    const player = try app.world.spawn();
    const other = try app.world.spawn();
    const sword = try app.world.spawn();
    const shield = try app.world.spawn();
    try testing.expect(try app.relationships.connect(OwnedBy, sword, player));
    try testing.expect(try app.relationships.connect(OwnedBy, shield, player));
    try testing.expectEqual(@as(usize, 2), try app.relationships.count(OwnedBy));

    var owned = app.relationships.relatedFrom(OwnedBy, player);
    var owned_count: usize = 0;
    while (owned.next()) |_| owned_count += 1;
    try testing.expectEqual(@as(usize, 2), owned_count);

    // Giving the sword to another player replaces its owner, so `player` keeps only the shield.
    try testing.expect(try app.relationships.connect(OwnedBy, sword, other));
    try testing.expectEqual(@as(usize, 2), try app.relationships.count(OwnedBy));
    var remaining = app.relationships.relatedFrom(OwnedBy, player);
    try testing.expectEqual(shield.toU64(), remaining.next().?.toU64());
    try testing.expect(remaining.next() == null);
    var sword_owner = app.relationships.relatedTo(OwnedBy, sword);
    try testing.expectEqual(other.toU64(), sword_owner.next().?.toU64());
}

test "many-to-many: duplicate edges report false and each direction is its own edge" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);

    const a = try app.world.spawn();
    const b = try app.world.spawn();
    try testing.expect(try app.relationships.connect(Likes, a, b));
    try testing.expect(!(try app.relationships.connect(Likes, a, b)));
    try testing.expect(try app.relationships.connect(Likes, b, a));
    try testing.expect(try app.relationships.connect(Likes, a, a));
    try testing.expectEqual(@as(usize, 3), try app.relationships.count(Likes));
    try testing.expect(try app.relationships.contains(Likes, a, b));
    try testing.expect(try app.relationships.contains(Likes, b, a));
    try testing.expect(try app.relationships.disconnect(Likes, a, a));
    try testing.expect(!(try app.relationships.disconnect(Likes, a, a)));
}

test "cycles are rejected where forbidden, and the rejected edge leaves the graph unchanged" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(ChildOf);

    const root = try app.world.spawn();
    const mid = try app.world.spawn();
    const leaf = try app.world.spawn();
    try testing.expect(try app.relationships.connect(ChildOf, mid, root));
    try testing.expect(try app.relationships.connect(ChildOf, leaf, mid));
    try testing.expectError(error.RelationshipCycle, app.relationships.connect(ChildOf, root, leaf));
    try testing.expectError(error.RelationshipCycle, app.relationships.connect(ChildOf, root, root));
    try testing.expectEqual(@as(usize, 2), try app.relationships.count(ChildOf));
    try testing.expect(!(try app.relationships.contains(ChildOf, root, leaf)));
}

test "target despawn detaches the relationship's edges on both ends" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);

    const a = try app.world.spawn();
    const b = try app.world.spawn();
    const c = try app.world.spawn();
    _ = try app.relationships.connect(Likes, a, b);
    _ = try app.relationships.connect(Likes, b, c);
    _ = try app.relationships.connect(Likes, c, a);
    try testing.expect(try app.world.despawn(b));
    try testing.expectEqual(@as(usize, 1), try app.relationships.count(Likes));
    try testing.expect(try app.relationships.contains(Likes, c, a));
    var from_b = app.relationships.relatedFrom(Likes, c);
    try testing.expect(from_b.next() == null);
}

test "a target .one relationship replaces the previous source" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Pilots);

    const first = try app.world.spawn();
    const second = try app.world.spawn();
    const ship = try app.world.spawn();
    _ = try app.relationships.connect(Pilots, first, ship);
    _ = try app.relationships.connect(Pilots, second, ship);
    try testing.expectEqual(@as(usize, 1), try app.relationships.count(Pilots));
    var pilots = app.relationships.relatedFrom(Pilots, ship);
    try testing.expectEqual(second.toU64(), pilots.next().?.toU64());
}

test "stale handles and unregistered relationships are reported as errors" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);

    const a = try app.world.spawn();
    const gone = try app.world.spawn();
    try testing.expect(try app.world.despawn(gone));
    try testing.expectError(error.InvalidEntity, app.relationships.connect(Likes, a, gone));
    try testing.expectEqual(@as(usize, 0), try app.relationships.count(Likes));

    try testing.expect(!app.relationships.isRegistered(Pilots));
    try testing.expectError(error.RelationshipNotRegistered, app.relationships.connect(Pilots, a, a));
}

test "registering a relationship twice keeps one set" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);
    try app.registerRelationship(Likes);

    const a = try app.world.spawn();
    _ = try app.relationships.connect(Likes, a, a);
    try testing.expectEqual(@as(usize, 1), try app.relationships.count(Likes));
}

fn handle(index: u32) engine.EntityHandle {
    return .{ .index = index, .generation = 1 };
}

test "remapEdges copies mapped edges, follows the external policy, and leaves the set unchanged" {
    var set = engine.RelationshipSet(Likes).init(testing.allocator);
    defer set.deinit();
    const a = handle(0);
    const b = handle(1);
    const external = handle(2);
    const outsider = handle(3);
    try testing.expect(try set.connect(a, b));
    try testing.expect(try set.connect(a, external));
    try testing.expect(try set.connect(outsider, a));

    var map: engine.EntityRemap = .{};
    defer map.deinit(testing.allocator);
    try map.put(testing.allocator, a, handle(10));
    try map.put(testing.allocator, b, handle(11));

    var kept: std.ArrayList(engine.relationships.EdgeEndpoints) = .empty;
    defer kept.deinit(testing.allocator);
    try engine.relationships.remapEdges(Likes, testing.allocator, &set, &map, .keep_external, &kept);
    try testing.expectEqual(@as(usize, 2), kept.items.len);
    try testing.expectEqual(handle(10).toU64(), kept.items[0].source.toU64());
    try testing.expectEqual(handle(11).toU64(), kept.items[0].target.toU64());
    try testing.expectEqual(handle(10).toU64(), kept.items[1].source.toU64());
    try testing.expectEqual(external.toU64(), kept.items[1].target.toU64());

    var cleared: std.ArrayList(engine.relationships.EdgeEndpoints) = .empty;
    defer cleared.deinit(testing.allocator);
    try engine.relationships.remapEdges(Likes, testing.allocator, &set, &map, .clear, &cleared);
    try testing.expectEqual(@as(usize, 1), cleared.items.len);
    try testing.expectEqual(handle(11).toU64(), cleared.items[0].target.toU64());

    try testing.expectEqual(@as(usize, 3), set.count());
    try testing.expect(set.contains(a, external));
}

test "remapEdges with policy error fails without leaving partial output" {
    var set = engine.RelationshipSet(Likes).init(testing.allocator);
    defer set.deinit();
    const a = handle(0);
    try testing.expect(try set.connect(a, handle(1)));
    try testing.expect(try set.connect(a, handle(2)));

    var map: engine.EntityRemap = .{};
    defer map.deinit(testing.allocator);
    try map.put(testing.allocator, a, handle(10));
    try map.put(testing.allocator, handle(1), handle(11));

    var out: std.ArrayList(engine.relationships.EdgeEndpoints) = .empty;
    defer out.deinit(testing.allocator);
    try out.append(testing.allocator, .{ .source = handle(99), .target = handle(98) });
    // The first edge is mapped and would be appended before the external one fails the call.
    try testing.expectError(error.ExternalReference, engine.relationships.remapEdges(Likes, testing.allocator, &set, &map, .@"error", &out));
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expectEqual(handle(99).toU64(), out.items[0].source.toU64());
}

test "invalid handles are null references and are never external" {
    var map: engine.EntityRemap = .{};
    defer map.deinit(testing.allocator);
    try map.put(testing.allocator, handle(5), handle(50));

    const invalid = engine.EntityHandle.invalid;
    try testing.expectEqual(invalid.toU64(), (try engine.relationships.remapHandle(&map, invalid, .@"error")).toU64());
    try testing.expectEqual(handle(50).toU64(), (try engine.relationships.remapHandle(&map, handle(5), .@"error")).toU64());
    try testing.expectError(error.ExternalReference, engine.relationships.remapHandle(&map, handle(6), .@"error"));
    try testing.expectEqual(invalid.toU64(), (try engine.relationships.remapHandle(&map, handle(6), .clear)).toU64());
    try testing.expectEqual(handle(6).toU64(), (try engine.relationships.remapHandle(&map, handle(6), .keep_external)).toU64());
}

test "a kept external target of a one-target relation is a cardinality conflict, mapped targets are not" {
    var set = engine.RelationshipSet(Pilots).init(testing.allocator);
    defer set.deinit();
    const pilot = handle(0);
    const ship = handle(1);
    try testing.expect(try set.connect(pilot, ship));

    var map: engine.EntityRemap = .{};
    defer map.deinit(testing.allocator);
    try map.put(testing.allocator, pilot, handle(10));

    var out: std.ArrayList(engine.relationships.EdgeEndpoints) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectError(error.RelationshipCardinalityConflict, engine.relationships.remapEdges(Pilots, testing.allocator, &set, &map, .keep_external, &out));
    try testing.expectEqual(@as(usize, 0), out.items.len);

    // Clearing the reference drops the edge instead of giving the ship a second pilot.
    try engine.relationships.remapEdges(Pilots, testing.allocator, &set, &map, .clear, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);

    try map.put(testing.allocator, ship, handle(11));
    try engine.relationships.remapEdges(Pilots, testing.allocator, &set, &map, .keep_external, &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expectEqual(handle(11).toU64(), out.items[0].target.toU64());
}

test "planned edges connect atomically: a duplicate rolls back the edges already connected" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);

    const a = try app.world.spawn();
    const b = try app.world.spawn();
    const c = try app.world.spawn();
    const a2 = try app.world.spawn();
    const b2 = try app.world.spawn();
    const c2 = try app.world.spawn();
    _ = try app.relationships.connect(Likes, a, b);
    _ = try app.relationships.connect(Likes, a, c);

    var map: engine.EntityRemap = .{};
    defer map.deinit(testing.allocator);
    try map.put(testing.allocator, a, a2);
    try map.put(testing.allocator, b, b2);
    try map.put(testing.allocator, c, c2);

    var planned: std.ArrayList(engine.relationships.PlannedEdge) = .empty;
    defer planned.deinit(testing.allocator);
    try app.relationships.planRemap(testing.allocator, &map, .keep_external, &planned);
    try testing.expectEqual(@as(usize, 2), planned.items.len);
    try testing.expectEqual(@as(usize, 2), try app.relationships.count(Likes));

    // a2 -> c2 already exists, so the second planned edge is a duplicate and the first must be removed again.
    _ = try app.relationships.connect(Likes, a2, c2);
    try testing.expectError(error.RelationshipDuplicate, engine.relationships.connectPlanned(planned.items));
    try testing.expect(!(try app.relationships.contains(Likes, a2, b2)));
    try testing.expectEqual(@as(usize, 3), try app.relationships.count(Likes));
}
