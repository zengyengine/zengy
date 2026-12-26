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

/// Plain component, used to observe which entities an ECS query returns.
const Marker = struct { value: u32 };

test "one-to-many: a source keeps one target while a target keeps many sources" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(OwnedBy);

    const player = try app.world.spawn();
    const other = try app.world.spawn();
    const sword = try app.world.spawn();
    const shield = try app.world.spawn();
    try testing.expect(try app.world.relations.connect(OwnedBy, sword, player));
    try testing.expect(try app.world.relations.connect(OwnedBy, shield, player));
    try testing.expectEqual(@as(usize, 2), try app.world.relations.count(OwnedBy));

    var owned = app.world.relations.relatedFrom(OwnedBy, player);
    var owned_count: usize = 0;
    while (owned.next()) |_| owned_count += 1;
    try testing.expectEqual(@as(usize, 2), owned_count);

    // Giving the sword to another player replaces its owner, so `player` keeps only the shield.
    try testing.expect(try app.world.relations.connect(OwnedBy, sword, other));
    try testing.expectEqual(@as(usize, 2), try app.world.relations.count(OwnedBy));
    var remaining = app.world.relations.relatedFrom(OwnedBy, player);
    try testing.expectEqual(shield.toU64(), remaining.next().?.toU64());
    try testing.expect(remaining.next() == null);
    var sword_owner = app.world.relations.relatedTo(OwnedBy, sword);
    try testing.expectEqual(other.toU64(), sword_owner.next().?.toU64());
}

test "many-to-many: duplicate edges report false and each direction is its own edge" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);

    const a = try app.world.spawn();
    const b = try app.world.spawn();
    try testing.expect(try app.world.relations.connect(Likes, a, b));
    try testing.expect(!(try app.world.relations.connect(Likes, a, b)));
    try testing.expect(try app.world.relations.connect(Likes, b, a));
    try testing.expect(try app.world.relations.connect(Likes, a, a));
    try testing.expectEqual(@as(usize, 3), try app.world.relations.count(Likes));
    try testing.expect(try app.world.relations.contains(Likes, a, b));
    try testing.expect(try app.world.relations.contains(Likes, b, a));
    try testing.expect(try app.world.relations.disconnect(Likes, a, a));
    try testing.expect(!(try app.world.relations.disconnect(Likes, a, a)));
}

test "cycles are rejected where forbidden, and the rejected edge leaves the graph unchanged" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(ChildOf);

    const root = try app.world.spawn();
    const mid = try app.world.spawn();
    const leaf = try app.world.spawn();
    try testing.expect(try app.world.relations.connect(ChildOf, mid, root));
    try testing.expect(try app.world.relations.connect(ChildOf, leaf, mid));
    try testing.expectError(error.RelationshipCycle, app.world.relations.connect(ChildOf, root, leaf));
    try testing.expectError(error.RelationshipCycle, app.world.relations.connect(ChildOf, root, root));
    try testing.expectEqual(@as(usize, 2), try app.world.relations.count(ChildOf));
    try testing.expect(!(try app.world.relations.contains(ChildOf, root, leaf)));
}

test "target despawn detaches the relationship's edges on both ends" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);

    const a = try app.world.spawn();
    const b = try app.world.spawn();
    const c = try app.world.spawn();
    _ = try app.world.relations.connect(Likes, a, b);
    _ = try app.world.relations.connect(Likes, b, c);
    _ = try app.world.relations.connect(Likes, c, a);
    try testing.expect(try app.world.despawn(b));
    try testing.expectEqual(@as(usize, 1), try app.world.relations.count(Likes));
    try testing.expect(try app.world.relations.contains(Likes, c, a));
    var from_b = app.world.relations.relatedFrom(Likes, c);
    try testing.expect(from_b.next() == null);
}

test "a target .one relationship replaces the previous source" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Pilots);

    const first = try app.world.spawn();
    const second = try app.world.spawn();
    const ship = try app.world.spawn();
    _ = try app.world.relations.connect(Pilots, first, ship);
    _ = try app.world.relations.connect(Pilots, second, ship);
    try testing.expectEqual(@as(usize, 1), try app.world.relations.count(Pilots));
    var pilots = app.world.relations.relatedFrom(Pilots, ship);
    try testing.expectEqual(second.toU64(), pilots.next().?.toU64());
}

test "stale handles and unregistered relationships are reported as errors" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);

    const a = try app.world.spawn();
    const gone = try app.world.spawn();
    try testing.expect(try app.world.despawn(gone));
    try testing.expectError(error.InvalidEntity, app.world.relations.connect(Likes, a, gone));
    try testing.expectEqual(@as(usize, 0), try app.world.relations.count(Likes));

    try testing.expect(!app.world.relations.isRegistered(Pilots));
    try testing.expectError(error.RelationshipNotRegistered, app.world.relations.connect(Pilots, a, a));
}

test "registering a relationship twice keeps one set" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);
    try app.registerRelationship(Likes);

    const a = try app.world.spawn();
    _ = try app.world.relations.connect(Likes, a, a);
    try testing.expectEqual(@as(usize, 1), try app.world.relations.count(Likes));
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
    _ = try app.world.relations.connect(Likes, a, b);
    _ = try app.world.relations.connect(Likes, a, c);

    var map: engine.EntityRemap = .{};
    defer map.deinit(testing.allocator);
    try map.put(testing.allocator, a, a2);
    try map.put(testing.allocator, b, b2);
    try map.put(testing.allocator, c, c2);

    var planned: std.ArrayList(engine.relationships.PlannedEdge) = .empty;
    defer planned.deinit(testing.allocator);
    try app.world.relations.planRemap(testing.allocator, &map, .keep_external, &planned);
    try testing.expectEqual(@as(usize, 2), planned.items.len);
    try testing.expectEqual(@as(usize, 2), try app.world.relations.count(Likes));

    // a2 -> c2 already exists, so the second planned edge is a duplicate and the first must be removed again.
    _ = try app.world.relations.connect(Likes, a2, c2);
    try testing.expectError(error.RelationshipDuplicate, engine.relationships.connectPlanned(planned.items));
    try testing.expect(!(try app.world.relations.contains(Likes, a2, b2)));
    try testing.expectEqual(@as(usize, 3), try app.world.relations.count(Likes));
}

test "stale and invalid endpoints are InvalidEntity, also for a self edge of an acyclic relation" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(ChildOf);

    const alive = try app.world.spawn();
    const gone = try app.world.spawn();
    try testing.expect(try app.world.despawn(gone));

    try testing.expectError(error.InvalidEntity, app.world.relations.connect(ChildOf, gone, alive));
    try testing.expectError(error.InvalidEntity, app.world.relations.connect(ChildOf, alive, gone));
    try testing.expectError(error.InvalidEntity, app.world.relations.connect(ChildOf, gone, gone));
    try testing.expectError(error.InvalidEntity, app.world.relations.connect(ChildOf, engine.EntityHandle.invalid, engine.EntityHandle.invalid));
    try testing.expectEqual(@as(usize, 0), try app.world.relations.count(ChildOf));
}

test "many-to-many: each end of a complete graph with self loops keeps every edge in both directions" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);

    var nodes: [3]engine.EntityHandle = undefined;
    for (&nodes) |*node| node.* = try app.world.spawn();
    for (nodes) |from| {
        for (nodes) |to| try testing.expect(try app.world.relations.connect(Likes, from, to));
    }
    try testing.expectEqual(@as(usize, 9), try app.world.relations.count(Likes));
    for (nodes) |node| {
        var outgoing = app.world.relations.relatedTo(Likes, node);
        var incoming = app.world.relations.relatedFrom(Likes, node);
        var out_count: usize = 0;
        var in_count: usize = 0;
        while (outgoing.next()) |_| out_count += 1;
        while (incoming.next()) |_| in_count += 1;
        try testing.expectEqual(@as(usize, 3), out_count);
        try testing.expectEqual(@as(usize, 3), in_count);
    }
}

test "re-connecting an existing edge under one-cardinality ends reports false and replaces nothing" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Pilots);
    try app.registerRelationship(OwnedBy);

    const pilot = try app.world.spawn();
    const ship = try app.world.spawn();
    const player = try app.world.spawn();
    const sword = try app.world.spawn();
    try testing.expect(try app.world.relations.connect(Pilots, pilot, ship));
    try testing.expect(!(try app.world.relations.connect(Pilots, pilot, ship)));
    try testing.expectEqual(@as(usize, 1), try app.world.relations.count(Pilots));
    try testing.expect(try app.world.relations.contains(Pilots, pilot, ship));

    try testing.expect(try app.world.relations.connect(OwnedBy, sword, player));
    try testing.expect(!(try app.world.relations.connect(OwnedBy, sword, player)));
    try testing.expectEqual(@as(usize, 1), try app.world.relations.count(OwnedBy));
}

test "despawning a one-target relation's target detaches the edge, and a reused slot does not inherit it" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Pilots);

    const ship = try app.world.spawn();
    const pilot = try app.world.spawn();
    try testing.expect(try app.world.relations.connect(Pilots, pilot, ship));
    try testing.expect(try app.world.despawn(ship));
    try testing.expectEqual(@as(usize, 0), try app.world.relations.count(Pilots));
    try testing.expect(!(try app.world.relations.contains(Pilots, pilot, ship)));

    const reused = try app.world.spawn();
    try testing.expectEqual(ship.index, reused.index);
    try testing.expect(reused.generation != ship.generation);
    var pilots = app.world.relations.relatedFrom(Pilots, reused);
    try testing.expect(pilots.next() == null);
    try testing.expectError(error.InvalidEntity, app.world.relations.connect(Pilots, pilot, ship));
    try testing.expectEqual(@as(usize, 0), try app.world.relations.count(Pilots));
}

test "despawning a middle entity detaches both of its edges, so a previously rejected cycle becomes valid" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(ChildOf);

    const top = try app.world.spawn();
    const middle = try app.world.spawn();
    const bottom = try app.world.spawn();
    try testing.expect(try app.world.relations.connect(ChildOf, bottom, middle));
    try testing.expect(try app.world.relations.connect(ChildOf, middle, top));
    try testing.expectError(error.RelationshipCycle, app.world.relations.connect(ChildOf, top, bottom));

    try testing.expect(try app.world.despawn(middle));
    try testing.expectEqual(@as(usize, 0), try app.world.relations.count(ChildOf));
    try testing.expect(try app.world.relations.connect(ChildOf, top, bottom));
    try testing.expectEqual(@as(usize, 1), try app.world.relations.count(ChildOf));
}

test "connect ignores the visibility gate: a hidden entity keeps its edges, because the gate only filters queries" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);

    var gate = engine.VisibilityGate{};
    const hidden = try app.world.spawnGated(&gate);
    const other = try app.world.spawn();
    try app.world.set(hidden, Marker, .{ .value = 1 });
    try app.world.set(other, Marker, .{ .value = 2 });
    try testing.expect(!app.world.isVisible(hidden));

    // Edge storage, lookup and traversal in both directions treat the hidden entity like any other.
    try testing.expect(try app.world.relations.connect(Likes, hidden, other));
    try testing.expect(try app.world.relations.contains(Likes, hidden, other));
    try testing.expectEqual(@as(usize, 1), try app.world.relations.count(Likes));
    var targets = app.world.relations.relatedTo(Likes, hidden);
    try testing.expectEqual(other.toU64(), targets.next().?.toU64());
    try testing.expect(targets.next() == null);
    var sources = app.world.relations.relatedFrom(Likes, other);
    try testing.expectEqual(hidden.toU64(), sources.next().?.toU64());
    try testing.expect(sources.next() == null);

    // The gate filters ECS queries only: the hidden entity's component is skipped until the gate opens.
    {
        var rows = try app.world.query(.{ .read = .{Marker} });
        defer rows.deinit();
        var seen: usize = 0;
        while (rows.next()) |_| seen += 1;
        try testing.expectEqual(@as(usize, 1), seen);
    }
    gate.setActive(true);
    {
        var rows = try app.world.query(.{ .read = .{Marker} });
        defer rows.deinit();
        var seen: usize = 0;
        while (rows.next()) |_| seen += 1;
        try testing.expectEqual(@as(usize, 2), seen);
    }
}

test "cycle checks follow hidden edges: a hidden middle entity still closes a cycle" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(ChildOf);

    const top = try app.world.spawn();
    var gate = engine.VisibilityGate{};
    const middle = try app.world.spawnGated(&gate);
    const bottom = try app.world.spawn();
    try testing.expect(!app.world.isVisible(middle));
    try testing.expect(try app.world.relations.connect(ChildOf, top, middle));
    try testing.expect(try app.world.relations.connect(ChildOf, middle, bottom));
    // bottom -> top would close top -> middle -> bottom -> top. The reachability walk must pass the hidden middle.
    try testing.expectError(error.RelationshipCycle, app.world.relations.connect(ChildOf, bottom, top));
    try testing.expectEqual(@as(usize, 2), try app.world.relations.count(ChildOf));
}

test "a chain of 2500 entities connects, traverses both ways and rejects the closing cycle" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(ChildOf);

    const length: usize = 2500;
    const nodes = try testing.allocator.alloc(engine.EntityHandle, length);
    defer testing.allocator.free(nodes);
    for (nodes) |*node| node.* = try app.world.spawn();
    // nodes[i] is a child of nodes[i + 1]. Each new parent has no edges yet, so every cycle check is cheap.
    for (nodes[0 .. length - 1], nodes[1..]) |child, parent| {
        try testing.expect(try app.world.relations.connect(ChildOf, child, parent));
    }
    try testing.expectEqual(length - 1, try app.world.relations.count(ChildOf));

    // Upwards: every entity has exactly one parent until the root.
    var current = nodes[0];
    var steps: usize = 0;
    while (true) {
        var parents = app.world.relations.relatedTo(ChildOf, current);
        const parent = parents.next() orelse break;
        try testing.expect(parents.next() == null);
        current = parent;
        steps += 1;
    }
    try testing.expectEqual(length - 1, steps);
    try testing.expectEqual(nodes[length - 1], current);

    // Downwards: the root's only child is the entity just below it.
    var children = app.world.relations.relatedFrom(ChildOf, nodes[length - 1]);
    try testing.expectEqual(nodes[length - 2], children.next().?);
    try testing.expect(children.next() == null);

    // The root already reaches the leaf through the whole chain, so closing the loop is a cycle.
    try testing.expectError(error.RelationshipCycle, app.world.relations.connect(ChildOf, nodes[length - 1], nodes[0]));
    try testing.expectEqual(length - 1, try app.world.relations.count(ChildOf));
}

/// Relation counts and entity count, compared before and after a failed operation.
const Counts = struct {
    entities: usize,
    child_of: usize,
    likes: usize,
    pilots: usize,
};

fn countsOf(app: *engine.App) !Counts {
    return .{
        .entities = app.world.entity_count,
        .child_of = try app.world.relations.count(ChildOf),
        .likes = try app.world.relations.count(Likes),
        .pilots = try app.world.relations.count(Pilots),
    };
}

/// Connects `source -> target` for relation `T` with allocation failures injected at every allocation point of the
/// call, in order, until it succeeds. Each failed attempt must leave every count and the edge itself unchanged.
/// Returns how many attempts failed, so callers can check that failures were really exercised.
fn connectUntilSuccess(
    failing: *testing.FailingAllocator,
    app: *engine.App,
    comptime T: type,
    source: engine.EntityHandle,
    target: engine.EntityHandle,
) !usize {
    const before = try countsOf(app);
    var failures: usize = 0;
    while (true) {
        failing.fail_index = failing.alloc_index + failures;
        if (app.world.relations.connect(T, source, target)) |_| {
            failing.fail_index = std.math.maxInt(usize);
            return failures;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(before, try countsOf(app));
            try testing.expect(!(try app.world.relations.contains(T, source, target)));
            failures += 1;
            if (failures > 10_000) return error.TestUnexpectedResult;
        }
    }
}

test "relation connect under allocation failure leaves every relation unchanged at each failure point" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var app = engine.App.init(failing.allocator(), .{});
    defer app.deinit();
    try app.registerRelationship(ChildOf);
    try app.registerRelationship(Likes);
    try app.registerRelationship(Pilots);

    // Replacing a ship's pilot allocates the new edge and must not lose the old pilot on failure.
    const ship = try app.world.spawn();
    const pilot_a = try app.world.spawn();
    const pilot_b = try app.world.spawn();
    try testing.expect(try app.world.relations.connect(Pilots, pilot_a, ship));
    // Fill the buckets that the first allocation made, so the new pilot needs a larger index.
    for (0..5) |_| _ = try app.world.relations.connect(Pilots, try app.world.spawn(), try app.world.spawn());
    const replace_failures = try connectUntilSuccess(&failing, &app, Pilots, pilot_b, ship);
    try testing.expect(replace_failures > 0);
    try testing.expectEqual(@as(usize, 6), try app.world.relations.count(Pilots));
    try testing.expect(try app.world.relations.contains(Pilots, pilot_b, ship));
    try testing.expect(!(try app.world.relations.contains(Pilots, pilot_a, ship)));

    // An acyclic connect walks the target's ancestors, which allocates its traversal state.
    const a = try app.world.spawn();
    const b = try app.world.spawn();
    const c = try app.world.spawn();
    const fresh = try app.world.spawn();
    try testing.expect(try app.world.relations.connect(ChildOf, a, b));
    try testing.expect(try app.world.relations.connect(ChildOf, b, c));
    const traversal_failures = try connectUntilSuccess(&failing, &app, ChildOf, fresh, a);
    try testing.expect(traversal_failures > 0);
    try testing.expectEqual(@as(usize, 3), try app.world.relations.count(ChildOf));
    try testing.expect(try app.world.relations.contains(ChildOf, fresh, a));
    failing.fail_index = std.math.maxInt(usize);
}

/// Both ends at most one edge: a replacing connect may remove one edge at each end.
const Seat = struct {
    pub const relationship = .{ .source = .one, .target = .one };
};

test "connectReplacing reports both replaced edges, and restoring them in reverse order brings the graph back" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Seat);

    const a = try app.world.spawn();
    const x = try app.world.spawn();
    const y = try app.world.spawn();
    const b = try app.world.spawn();
    _ = try app.world.relations.connect(Seat, a, x);
    _ = try app.world.relations.connect(Seat, y, b);

    var replaced: engine.relationships.Replaced = .{};
    try testing.expect(try app.world.relations.connectReplacing(Seat, a, b, &replaced));
    try testing.expectEqual(a.toU64(), replaced.source_end.?.source.toU64());
    try testing.expectEqual(x.toU64(), replaced.source_end.?.target.toU64());
    try testing.expectEqual(y.toU64(), replaced.target_end.?.source.toU64());
    try testing.expectEqual(b.toU64(), replaced.target_end.?.target.toU64());
    try testing.expectEqual(@as(usize, 1), try app.world.relations.count(Seat));
    try testing.expect(try app.world.relations.contains(Seat, a, b));

    // Undo runs in reverse journal order: the target end, then the source end, then the new edge.
    try testing.expect(try app.world.relations.restoreEdge(Seat, replaced.target_end.?.source, replaced.target_end.?.target));
    try testing.expect(try app.world.relations.restoreEdge(Seat, replaced.source_end.?.source, replaced.source_end.?.target));
    try testing.expect(try app.world.relations.disconnect(Seat, a, b));
    try testing.expectEqual(@as(usize, 2), try app.world.relations.count(Seat));
    try testing.expect(try app.world.relations.contains(Seat, a, x));
    try testing.expect(try app.world.relations.contains(Seat, y, b));
    try testing.expect(!(try app.world.relations.contains(Seat, a, b)));
}

test "a planned connect refuses to replace a one-end edge and leaves the graph unchanged" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(OwnedBy);

    const s = try app.world.spawn();
    const s2 = try app.world.spawn();
    const item = try app.world.spawn();
    const other = try app.world.spawn();
    _ = try app.world.relations.connect(OwnedBy, s, item);
    _ = try app.world.relations.connect(OwnedBy, s2, other);

    // Mapping `s` onto `s2` plans `s2 -> item`, which would replace `s2 -> other` if it were connected.
    var map: engine.entity_clone.EntityRemap = .{};
    defer map.deinit(testing.allocator);
    try map.put(testing.allocator, s, s2);
    var planned: std.ArrayList(engine.relationships.PlannedEdge) = .empty;
    defer planned.deinit(testing.allocator);
    try app.world.relations.planRemap(testing.allocator, &map, .keep_external, &planned);
    try testing.expectEqual(@as(usize, 1), planned.items.len);

    try testing.expectError(error.RelationshipCardinalityConflict, engine.relationships.connectPlanned(planned.items));
    try testing.expectEqual(@as(usize, 2), try app.world.relations.count(OwnedBy));
    try testing.expect(try app.world.relations.contains(OwnedBy, s2, other));
    try testing.expect(!(try app.world.relations.contains(OwnedBy, s2, item)));
}

/// Relation whose owner cannot be unloaded while another owner shares an endpoint with one of its edges.
const Guards = struct {
    pub const relationship = .{ .on_owner_unload = .reject };
};

/// Relation registered by a plugin whose build fails after it.
const PluginLink = struct {
    pub const relationship = .{};
};

/// Relation registered by a plugin that is shut down.
const ShutdownLink = struct {
    pub const relationship = .{};
};

const plugin_a: u64 = 1001;
const plugin_b: u64 = 1002;

/// Collects the handles that `it` yields, in order, into `out`, and returns the filled prefix.
fn collectHandles(it: anytype, out: []engine.EntityHandle) ![]engine.EntityHandle {
    var iterator = it;
    var count: usize = 0;
    while (iterator.next()) |next_handle| {
        if (count == out.len) return error.TooManyHandles;
        out[count] = next_handle;
        count += 1;
    }
    return out[0..count];
}

test "relatedTo and relatedFrom yield handles in attach order, also after a removal in the middle" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);
    const relations = &app.world.relations;

    const source = try app.world.spawn();
    const t1 = try app.world.spawn();
    const t2 = try app.world.spawn();
    const t3 = try app.world.spawn();
    const t4 = try app.world.spawn();
    for ([_]engine.EntityHandle{ t1, t2, t3, t4 }) |target| {
        try testing.expect(try relations.connect(Likes, source, target));
    }
    var buffer: [8]engine.EntityHandle = undefined;
    try testing.expectEqualSlices(engine.EntityHandle, &.{ t1, t2, t3, t4 }, try collectHandles(relations.relatedTo(Likes, source), &buffer));

    // Removing a middle edge keeps the order of the others; reconnecting it appends it at the end.
    try testing.expect(try relations.disconnect(Likes, source, t2));
    try testing.expectEqualSlices(engine.EntityHandle, &.{ t1, t3, t4 }, try collectHandles(relations.relatedTo(Likes, source), &buffer));
    try testing.expect(try relations.connect(Likes, source, t2));
    try testing.expectEqualSlices(engine.EntityHandle, &.{ t1, t3, t4, t2 }, try collectHandles(relations.relatedTo(Likes, source), &buffer));

    // Incoming edges of t4 follow the same rule.
    const other_a = try app.world.spawn();
    const other_b = try app.world.spawn();
    const other_c = try app.world.spawn();
    try testing.expect(try relations.connect(Likes, other_a, t4));
    try testing.expect(try relations.connect(Likes, other_b, t4));
    try testing.expect(try relations.connect(Likes, other_c, t4));
    try testing.expectEqualSlices(engine.EntityHandle, &.{ source, other_a, other_b, other_c }, try collectHandles(relations.relatedFrom(Likes, t4), &buffer));
    try testing.expect(try relations.disconnect(Likes, other_b, t4));
    try testing.expectEqualSlices(engine.EntityHandle, &.{ source, other_a, other_c }, try collectHandles(relations.relatedFrom(Likes, t4), &buffer));
}

test "relatedTo and relatedFrom iterate without allocating once the edges exist" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var app = engine.App.init(failing.allocator(), .{});
    defer app.deinit();
    try app.registerRelationship(Likes);
    const relations = &app.world.relations;

    const hub = try app.world.spawn();
    const a = try app.world.spawn();
    const b = try app.world.spawn();
    const c = try app.world.spawn();
    try testing.expect(try relations.connect(Likes, hub, a));
    try testing.expect(try relations.connect(Likes, hub, b));
    try testing.expect(try relations.connect(Likes, hub, c));
    try testing.expect(try relations.connect(Likes, a, hub));
    try testing.expect(try relations.connect(Likes, b, hub));

    var buffer: [8]engine.EntityHandle = undefined;
    // Every allocation from here on fails. The iterators take no allocator, so they still deliver every edge.
    failing.fail_index = failing.alloc_index;
    try testing.expectEqualSlices(engine.EntityHandle, &.{ a, b, c }, try collectHandles(relations.relatedTo(Likes, hub), &buffer));
    try testing.expectEqualSlices(engine.EntityHandle, &.{ a, b }, try collectHandles(relations.relatedFrom(Likes, hub), &buffer));

    // With allocations allowed, a full walk in both directions must not move the allocation counter.
    failing.fail_index = std.math.maxInt(usize);
    const before = failing.alloc_index;
    var outgoing = relations.relatedTo(Likes, hub);
    while (outgoing.next()) |_| {}
    var incoming = relations.relatedFrom(Likes, hub);
    while (incoming.next()) |_| {}
    try testing.expectEqual(before, failing.alloc_index);
}

test "unloading an owner removes its edges and its type, and later despawns do not reach the removed set" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const relations = &app.world.relations;
    try relations.registerOwned(Likes, &app.world, plugin_a);

    const a = try app.world.spawn();
    const b = try app.world.spawn();
    const c = try app.world.spawn();
    try testing.expect(try relations.connect(Likes, a, b));
    try testing.expect(try relations.connect(Likes, b, c));
    try testing.expect(try relations.connect(Likes, a, c));

    try testing.expectEqual(@as(usize, 3), try relations.unloadOwner(plugin_a));
    try testing.expect(!relations.isRegistered(Likes));
    try testing.expectError(error.RelationshipNotRegistered, relations.count(Likes));
    try testing.expectEqual(@as(usize, 0), try relations.unloadOwner(plugin_a));

    // The type comes back empty: the removed edges are gone.
    try relations.register(Likes, &app.world);
    try testing.expectEqual(@as(usize, 0), try relations.count(Likes));
    try testing.expect(!(try relations.contains(Likes, a, b)));

    // The removed set's despawn observer is detached, so despawning its former endpoints is safe.
    try testing.expect(try app.world.despawn(a));
    try testing.expect(try app.world.despawn(b));
    try testing.expect(try app.world.despawn(c));
    try testing.expectEqual(@as(usize, 0), try relations.count(Likes));
}

test "a reject relation shared with another owner refuses its unload and keeps its edges" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const relations = &app.world.relations;
    try relations.registerOwned(Guards, &app.world, plugin_a);
    try relations.registerOwned(Likes, &app.world, plugin_b);

    const a = try app.world.spawn();
    const b = try app.world.spawn();
    const c = try app.world.spawn();
    try testing.expect(try relations.connect(Guards, a, b));
    // Shares endpoint `a` with the Guards edge.
    try testing.expect(try relations.connect(Likes, a, c));

    try testing.expectError(error.RelationshipInUse, relations.unloadOwner(plugin_a));
    try testing.expect(relations.isRegistered(Guards));
    try testing.expect(try relations.contains(Guards, a, b));
    try testing.expect(try relations.contains(Likes, a, c));

    // The other owner's relation keeps the default .detach policy, so its unload removes the shared edge.
    try testing.expectEqual(@as(usize, 1), try relations.unloadOwner(plugin_b));
    try testing.expect(!relations.isRegistered(Likes));

    // Nothing is shared now, so the reject relation unloads.
    try testing.expectEqual(@as(usize, 1), try relations.unloadOwner(plugin_a));
    try testing.expect(!relations.isRegistered(Guards));
}

test "unloadOwnerUnchecked removes a reject relation that another owner shares" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const relations = &app.world.relations;
    try relations.registerOwned(Guards, &app.world, plugin_a);
    try relations.registerOwned(Likes, &app.world, plugin_b);

    const a = try app.world.spawn();
    const b = try app.world.spawn();
    const c = try app.world.spawn();
    try testing.expect(try relations.connect(Guards, a, b));
    try testing.expect(try relations.connect(Likes, a, c));

    try testing.expectEqual(@as(usize, 1), try relations.unloadOwnerUnchecked(plugin_a));
    try testing.expect(!relations.isRegistered(Guards));
    try testing.expect(try relations.contains(Likes, a, c));
}

test "two plugins cannot share one relation type, while core registrations keep the type alive" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const relations = &app.world.relations;

    // Two plugins: the first owns the type, a different plugin is refused, the same plugin is a no-op.
    try relations.registerOwned(Likes, &app.world, plugin_a);
    try relations.registerOwned(Likes, &app.world, plugin_a);
    try testing.expectError(error.RelationshipOwnerConflict, relations.registerOwned(Likes, &app.world, plugin_b));

    // A core registration makes the type core-owned, so unloading the plugin keeps it.
    try relations.register(Likes, &app.world);
    try testing.expectEqual(@as(usize, 0), try relations.unloadOwner(plugin_a));
    try testing.expect(relations.isRegistered(Likes));

    // The core registers first: a plugin registering the same type does nothing, and unloading it keeps the type.
    try relations.register(Pilots, &app.world);
    try relations.registerOwned(Pilots, &app.world, plugin_b);
    try testing.expectEqual(@as(usize, 0), try relations.unloadOwner(plugin_b));
    try testing.expect(relations.isRegistered(Pilots));
}

test "a plugin's relations are unregistered when a later plugin fails to build" {
    const LinkPlugin = struct {
        pub const id = "tests.a03.link";
        pub fn build(app: *engine.App) !void {
            try app.registerRelationship(PluginLink);
        }
    };
    const FailingPlugin = struct {
        pub const id = "tests.a03.failing";
        pub fn build(_: *engine.App) !void {
            return error.TestPluginBuildFailed;
        }
    };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(LinkPlugin);
    try app.addPlugin(FailingPlugin);
    try testing.expectError(error.TestPluginBuildFailed, app.initialize());
    try testing.expect(!app.world.relations.isRegistered(PluginLink));
}

test "a plugin's relations are unregistered by shutdown" {
    const Plugin = struct {
        pub const id = "tests.a03.shutdown";
        pub fn build(app: *engine.App) !void {
            try app.registerRelationship(ShutdownLink);
        }
    };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(Plugin);
    try app.initialize();
    const a = try app.world.spawn();
    const b = try app.world.spawn();
    try testing.expect(try app.world.relations.connect(ShutdownLink, a, b));
    try app.tryShutdown();
    try testing.expect(!app.world.relations.isRegistered(ShutdownLink));
}
