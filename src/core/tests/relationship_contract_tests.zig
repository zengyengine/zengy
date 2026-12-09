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
