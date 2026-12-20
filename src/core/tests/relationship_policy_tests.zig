//! Relation ids, the snapshot's full edge copy, and the target despawn policies `.cascade` and `.reject`.
const std = @import("std");
const engine = @import("engine");
const testing = std.testing;

const SetCopy = engine.relationships.SetCopy;
const Copies = std.ArrayListUnmanaged(SetCopy);

/// Default id: the type name.
const Likes = struct {
    pub const relationship = .{};
};

/// Explicit id, used as the stable name in snapshots.
const Named = struct {
    pub const relationship = .{ .id = "zengy.test.named" };
};

/// Same explicit id as `Named`: registering both in one World must fail.
const Duplicate = struct {
    pub const relationship = .{ .id = "zengy.test.named" };
};

/// Despawning the target despawns its sources.
const Owns = struct {
    pub const relationship = .{ .on_target_despawn = .cascade };
};

/// Despawning a target that has a source is refused.
const Guards = struct {
    pub const relationship = .{ .on_target_despawn = .reject };
};

const step: f64 = 0.25; // a power of two, so the accumulator takes whole steps exactly

fn freeCopies(allocator: std.mem.Allocator, copies: *Copies) void {
    for (copies.items) |*copy| copy.deinit(allocator);
    copies.deinit(allocator);
}

fn findCopy(copies: []const SetCopy, id: []const u8) ?*const SetCopy {
    for (copies) |*copy| {
        if (std.mem.eql(u8, copy.id, id)) return copy;
    }
    return null;
}

fn expectSameCopy(want: *const SetCopy, got: *const SetCopy) !void {
    try testing.expectEqualStrings(want.id, got.id);
    try testing.expectEqualSlices(engine.relationships.EdgeEndpoints, want.edges.items, got.edges.items);
    try testing.expectEqualSlices(engine.EntityHandle, want.detached.items, got.detached.items);
    try testing.expectEqual(want.detached_count, got.detached_count);
    try testing.expectEqual(want.detached_cursor, got.detached_cursor);
}

test "a relation id defaults to its type name, and an explicit id replaces it" {
    try testing.expectEqualStrings(@typeName(Likes), engine.relationships.relationIdOf(Likes));
    try testing.expectEqualStrings("zengy.test.named", engine.relationships.relationIdOf(Named));
}

test "a second relation type with a registered id is refused, and the first stays registered" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Named);
    try testing.expectError(error.DuplicateRelationshipId, app.registerRelationship(Duplicate));
    try testing.expect(app.world.relations.isRegistered(Named));
    try testing.expect(!app.world.relations.isRegistered(Duplicate));
    try testing.expectError(error.RelationshipNotRegistered, app.world.relations.count(Duplicate));
}

test "an id is free again once the owner that registered it unloads" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const relations = &app.world.relations;
    try relations.registerOwned(Named, &app.world, 7);
    try testing.expectError(error.DuplicateRelationshipId, relations.registerOwned(Duplicate, &app.world, 0));
    _ = try relations.unloadOwner(7);
    try relations.registerOwned(Duplicate, &app.world, 0);
    try testing.expect(relations.isRegistered(Duplicate));
}

test "snapshot ids depend on the declarations, not on the registration order" {
    var forward = engine.App.init(testing.allocator, .{});
    defer forward.deinit();
    var backward = engine.App.init(testing.allocator, .{});
    defer backward.deinit();
    try forward.registerRelationship(Named);
    try forward.registerRelationship(Likes);
    try backward.registerRelationship(Likes);
    try backward.registerRelationship(Named);
    for ([_]*engine.App{ &forward, &backward }) |app| {
        const a = try app.world.spawn();
        const b = try app.world.spawn();
        _ = try app.world.relations.connect(Named, a, b);
        _ = try app.world.relations.connect(Likes, b, a);
    }

    var forward_copies: Copies = .empty;
    defer freeCopies(testing.allocator, &forward_copies);
    var backward_copies: Copies = .empty;
    defer freeCopies(testing.allocator, &backward_copies);
    try forward.world.relations.captureState(testing.allocator, &forward_copies);
    try backward.world.relations.captureState(testing.allocator, &backward_copies);
    try testing.expectEqual(@as(usize, 2), forward_copies.items.len);
    try testing.expectEqual(forward_copies.items.len, backward_copies.items.len);
    for (forward_copies.items) |*copy| {
        const other = findCopy(backward_copies.items, copy.id) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(copy.edges.items.len, other.edges.items.len);
        for (copy.edges.items, other.edges.items) |edge, same| {
            try testing.expectEqual(edge.source.index, same.source.index);
            try testing.expectEqual(edge.target.index, same.target.index);
        }
    }
    try testing.expect(findCopy(forward_copies.items, "zengy.test.named") != null);
    try testing.expect(findCopy(forward_copies.items, @typeName(Likes)) != null);
}

test "a snapshot round trip restores every edge and detach mark exactly, after a tick drained the marks" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);
    const world = &app.world;

    const a = try world.spawn();
    const b = try world.spawn();
    const c = try world.spawn();
    const d = try world.spawn();
    _ = try world.relations.connect(Likes, a, b);
    _ = try world.relations.connect(Likes, c, b);
    _ = try world.relations.connect(Likes, b, d);
    try testing.expect(try world.despawn(b)); // marks a and c, and removes b's edges
    _ = try world.relations.connect(Likes, a, d);
    _ = try world.relations.connect(Likes, d, c);

    var before: Copies = .empty;
    defer freeCopies(testing.allocator, &before);
    try world.relations.captureState(testing.allocator, &before);
    try testing.expectEqual(@as(usize, 2), before.items[0].detached_count);
    try testing.expectEqual(@as(usize, 2), before.items[0].edges.items.len);

    var snapshot = engine.World.Snapshot.init(testing.allocator);
    defer snapshot.deinit();
    try snapshot.capture(world);

    // A frozen tick adds an edge, drains both marks and tries to remove an edge. Only the removal is refused.
    world.relations.removals_frozen = true;
    defer world.relations.removals_frozen = false;
    _ = try world.relations.connect(Likes, c, a);
    try testing.expect(world.relations.takeDetached(Likes) != null);
    try testing.expect(world.relations.takeDetached(Likes) != null);
    try testing.expect(world.relations.takeDetached(Likes) == null);
    try testing.expectError(error.RelationRemovalRefused, world.despawn(d));
    try testing.expectError(error.RelationRemovalRefused, world.relations.disconnect(Likes, a, b));
    world.relations.removals_frozen = false;

    snapshot.restore(world);

    var after: Copies = .empty;
    defer freeCopies(testing.allocator, &after);
    try world.relations.captureState(testing.allocator, &after);
    try testing.expectEqual(before.items.len, after.items.len);
    try expectSameCopy(&before.items[0], &after.items[0]);
    try testing.expect(try world.relations.contains(Likes, a, d));
    try testing.expect(!(try world.relations.contains(Likes, c, a)));
}

test "a cascade despawn removes the sources of the target, nested ones included, with no dangling edge" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Owns);
    try app.registerRelationship(Likes);
    const world = &app.world;

    const root = try world.spawn();
    const child_a = try world.spawn();
    const child_b = try world.spawn();
    const grandchild = try world.spawn();
    const bystander = try world.spawn();
    _ = try world.relations.connect(Owns, child_a, root);
    _ = try world.relations.connect(Owns, child_b, root);
    _ = try world.relations.connect(Owns, grandchild, child_a);
    _ = try world.relations.connect(Likes, bystander, child_b); // a detach edge into a cascaded source
    _ = try world.relations.connect(Likes, root, bystander); // the target's own outgoing edge

    try testing.expect(try world.despawn(root));
    try testing.expect(!world.isAlive(root));
    try testing.expect(!world.isAlive(child_a));
    try testing.expect(!world.isAlive(child_b));
    try testing.expect(!world.isAlive(grandchild));
    try testing.expect(world.isAlive(bystander));
    try testing.expectEqual(@as(usize, 0), try world.relations.count(Owns));
    try testing.expectEqual(@as(usize, 0), try world.relations.count(Likes));
    // The bystander lost its edge to a despawned target, so it is marked once, as a detach does.
    try testing.expectEqual(bystander.index, world.relations.takeDetached(Likes).?.index);
    try testing.expect(world.relations.takeDetached(Likes) == null);
}

test "a cascade follows a cycle once, and a self edge goes with its entity" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Owns);
    const world = &app.world;

    const a = try world.spawn();
    const b = try world.spawn();
    const c = try world.spawn();
    const looped = try world.spawn();
    _ = try world.relations.connect(Owns, a, b);
    _ = try world.relations.connect(Owns, b, c);
    _ = try world.relations.connect(Owns, c, a);
    _ = try world.relations.connect(Owns, looped, looped);

    try testing.expect(try world.despawn(b));
    try testing.expect(!world.isAlive(a));
    try testing.expect(!world.isAlive(b));
    try testing.expect(!world.isAlive(c));
    try testing.expectEqual(@as(usize, 1), try world.relations.count(Owns));
    try testing.expect(try world.despawn(looped));
    try testing.expectEqual(@as(usize, 0), try world.relations.count(Owns));
}

/// Two cascades with explicit ids. The plan visits them by id, so the order does not depend on registration.
const ZetaOwns = struct {
    pub const relationship = .{ .id = "zengy.test.zeta", .on_target_despawn = .cascade };
};
const AlphaOwns = struct {
    pub const relationship = .{ .id = "zengy.test.alpha", .on_target_despawn = .cascade };
};

test "a cascade plan visits relations by stable id, whatever the registration order" {
    var zeta_first = engine.App.init(testing.allocator, .{});
    defer zeta_first.deinit();
    var alpha_first = engine.App.init(testing.allocator, .{});
    defer alpha_first.deinit();
    try zeta_first.registerRelationship(ZetaOwns);
    try zeta_first.registerRelationship(AlphaOwns);
    try alpha_first.registerRelationship(AlphaOwns);
    try alpha_first.registerRelationship(ZetaOwns);

    for ([_]*engine.App{ &zeta_first, &alpha_first }) |app| {
        const root = try app.world.spawn();
        const from_zeta = try app.world.spawn();
        const from_alpha = try app.world.spawn();
        _ = try app.world.relations.connect(ZetaOwns, from_zeta, root);
        _ = try app.world.relations.connect(AlphaOwns, from_alpha, root);
        var plan: std.ArrayList(engine.EntityHandle) = .empty;
        defer plan.deinit(testing.allocator);
        try app.world.relations.planTargetDespawn(testing.allocator, root, &plan);
        try testing.expectEqual(@as(usize, 3), plan.items.len);
        try testing.expectEqual(root.index, plan.items[0].index);
        try testing.expectEqual(from_alpha.index, plan.items[1].index);
        try testing.expectEqual(from_zeta.index, plan.items[2].index);
    }
}

test "a cascade through a chain of 300 sources removes every link without recursion" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Owns);
    const world = &app.world;

    var chain: [301]engine.EntityHandle = undefined;
    for (&chain) |*entity| entity.* = try world.spawn();
    for (0..300) |index| _ = try world.relations.connect(Owns, chain[index + 1], chain[index]);

    try testing.expect(try world.despawn(chain[0]));
    for (chain) |entity| try testing.expect(!world.isAlive(entity));
    try testing.expectEqual(@as(usize, 0), try world.relations.count(Owns));
}

test "despawning a source of a cascade relation removes only its own edge" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Owns);
    const world = &app.world;

    const root = try world.spawn();
    const child = try world.spawn();
    _ = try world.relations.connect(Owns, child, root);
    try testing.expect(try world.despawn(child));
    try testing.expect(world.isAlive(root));
    try testing.expectEqual(@as(usize, 0), try world.relations.count(Owns));
}

test "a reject relation refuses the despawn of a target that has a source, and changes nothing" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Guards);
    const world = &app.world;

    const guard = try world.spawn();
    const target = try world.spawn();
    _ = try world.relations.connect(Guards, guard, target);
    try testing.expectError(error.RelationshipTargetInUse, world.despawn(target));
    try testing.expect(world.isAlive(target));
    try testing.expect(world.isAlive(guard));
    try testing.expect(try world.relations.contains(Guards, guard, target));
    try testing.expectEqual(@as(usize, 1), try world.relations.count(Guards));

    // The policy guards the target end only: the source can go, and then the target can too.
    try testing.expect(try world.despawn(guard));
    try testing.expect(try world.despawn(target));
}

test "CommandBuffer preflights relationship policy failures before earlier component writes" {
    const Marker = struct { value: u32 };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Guards);
    const guard = try app.world.spawn();
    const target = try app.world.spawn();
    _ = try app.world.relations.connect(Guards, guard, target);

    var commands = engine.CommandBuffer.init(testing.allocator);
    defer commands.deinit();
    try commands.set(target, Marker, .{ .value = 7 });
    try commands.despawn(target);
    try testing.expectError(error.RelationshipTargetInUse, commands.apply(&app.world, &app.events));

    try testing.expect(app.world.isAlive(guard));
    try testing.expect(app.world.isAlive(target));
    try testing.expect(!app.world.has(target, Marker));
    try testing.expectEqual(@as(usize, 0), commands.commands.items.len);
}

test "CommandBuffer simulates earlier despawns when preflighting later reject policies" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Guards);
    const guard = try app.world.spawn();
    const target = try app.world.spawn();
    _ = try app.world.relations.connect(Guards, guard, target);

    var commands = engine.CommandBuffer.init(testing.allocator);
    defer commands.deinit();
    try commands.despawn(guard);
    try commands.despawn(target);
    try commands.apply(&app.world, &app.events);

    try testing.expect(!app.world.isAlive(guard));
    try testing.expect(!app.world.isAlive(target));
    try testing.expectEqual(@as(usize, 0), try app.world.relations.count(Guards));
}

test "a cascade that reaches a rejected entity refuses the whole despawn, and removes nothing" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Owns);
    try app.registerRelationship(Guards);
    const world = &app.world;

    const root = try world.spawn();
    const child = try world.spawn();
    const rejecter = try world.spawn();
    _ = try world.relations.connect(Owns, child, root);
    _ = try world.relations.connect(Guards, rejecter, child);

    try testing.expectError(error.RelationshipTargetInUse, world.despawn(root));
    try testing.expect(world.isAlive(root));
    try testing.expect(world.isAlive(child));
    try testing.expect(world.isAlive(rejecter));
    try testing.expectEqual(@as(usize, 1), try world.relations.count(Owns));
    try testing.expectEqual(@as(usize, 1), try world.relations.count(Guards));
    // The child itself is refused the same way, because its own source is rejected.
    try testing.expectError(error.RelationshipTargetInUse, world.despawn(child));
}

test "inside a frozen tick a cascade is refused as a removal, and a reject is reported as a reject" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Owns);
    try app.registerRelationship(Guards);
    const world = &app.world;

    const root = try world.spawn();
    const child = try world.spawn();
    _ = try world.relations.connect(Owns, child, root);
    const target = try world.spawn();
    const guard = try world.spawn();
    _ = try world.relations.connect(Guards, guard, target);

    world.relations.removals_frozen = true;
    defer world.relations.removals_frozen = false;
    try testing.expectError(error.RelationRemovalRefused, world.despawn(root));
    try testing.expectError(error.RelationshipTargetInUse, world.despawn(target));
    try testing.expect(world.isAlive(root));
    try testing.expect(world.isAlive(child));
    try testing.expect(world.isAlive(target));
    try testing.expectEqual(@as(usize, 1), try world.relations.count(Owns));
    try testing.expectEqual(@as(usize, 1), try world.relations.count(Guards));
}

test "terminal cleanup removes entities that a reject relation still refers to" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Guards);
    try app.registerRelationship(Owns);
    const world = &app.world;

    const guard = try world.spawn();
    const target = try world.spawn();
    const root = try world.spawn();
    _ = try world.relations.connect(Guards, guard, target);
    _ = try world.relations.connect(Owns, target, root);
    world.destroyEntities();
    try testing.expect(!world.isAlive(guard));
    try testing.expect(!world.isAlive(target));
    try testing.expect(!world.isAlive(root));
    try testing.expectEqual(@as(usize, 0), try world.relations.count(Guards));
    try testing.expectEqual(@as(usize, 0), try world.relations.count(Owns));
}

test "a cascade despawn under allocation failure leaves the world unchanged at each failure point" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var app = engine.App.init(failing.allocator(), .{});
    defer app.deinit();
    try app.registerRelationship(Owns);
    const world = &app.world;

    const root = try world.spawn();
    const child = try world.spawn();
    const grandchild = try world.spawn();
    _ = try world.relations.connect(Owns, child, root);
    _ = try world.relations.connect(Owns, grandchild, child);

    // Each attempt fails one allocation later than the last, so every allocation point of the plan is tried.
    var failures: usize = 0;
    while (true) {
        failing.fail_index = failing.alloc_index + failures;
        if (world.despawn(root)) |removed| {
            try testing.expect(removed);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            failures += 1;
            try testing.expect(world.isAlive(root) and world.isAlive(child) and world.isAlive(grandchild));
            try testing.expectEqual(@as(usize, 2), try world.relations.count(Owns));
            try testing.expect(try world.relations.contains(Owns, child, root));
            try testing.expect(try world.relations.contains(Owns, grandchild, child));
        }
        try testing.expect(failures < 64);
    }
    failing.fail_index = std.math.maxInt(usize);
    try testing.expect(failures > 0);
    try testing.expect(!world.isAlive(root) and !world.isAlive(child) and !world.isAlive(grandchild));
    try testing.expectEqual(@as(usize, 0), try world.relations.count(Owns));
}

// Cascade probes for the transactional child below. The system runs inside the child's fixed step.
var cascade_root: engine.EntityHandle = .{ .index = 0, .generation = 0 };
var cascade_source: engine.EntityHandle = .{ .index = 0, .generation = 0 };

fn cascadeDespawnSystem(ctx: *engine.SystemContext) !void {
    _ = try ctx.world.despawn(cascade_root);
}

test "a transactional child refuses a cascade despawn, and keeps the target, its source and the edge" {
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = step });
    defer app.deinit();
    const id = try app.createSubApp(.{ .name = "cascade.frozen", .run_mode = .fixed_with_parent, .transactional = true });
    const child = app.subApp(id).?;
    try child.world.relations.register(Owns, &child.world);
    try child.addSystem(.{ .name = "cascade.despawn", .stage = .fixed_update, .run = cascadeDespawnSystem });
    cascade_root = try child.world.spawn();
    cascade_source = try child.world.spawn();
    _ = try child.world.relations.connect(Owns, cascade_source, cascade_root);

    try testing.expectError(error.RelationRemovalRefused, app.tick(step));
    try testing.expect(child.world.isAlive(cascade_root));
    try testing.expect(child.world.isAlive(cascade_source));
    try testing.expect(try child.world.relations.contains(Owns, cascade_source, cascade_root));
    try testing.expect(!child.world.relations.removals_frozen);
}
