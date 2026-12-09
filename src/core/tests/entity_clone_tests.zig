const std = @import("std");
const engine = @import("engine");
const testing = std.testing;

const EntityHandle = engine.EntityHandle;
const ComponentRule = engine.ComponentRule;
const rule = engine.entity_clone.rule;

/// Plain data, copied verbatim.
const Health = struct { current: u32, max: u32 };
/// Has no clone rule in `full_rules` other than `skip`, so clones never receive it.
const Ammo = struct { count: u32 };
/// Cloned by a custom callback that increments the seed.
const Stamp = struct { seed: u32 };
/// One entity handle at offset 0, remapped on clone; the weight is plain data.
const Aim = struct { target: EntityHandle, weight: u32 };
/// Counts insert hooks, to observe that clones fire them like ordinary inserts.
const Tracked = struct {
    value: u32,

    pub fn onInsert(ctx: *engine.world.ComponentHookContext) void {
        _ = ctx;
        insert_hook_calls += 1;
    }
};
var insert_hook_calls: usize = 0;

/// Parent edges: a child has one parent. Cycles are rejected, as for any tree.
const ChildOf = struct {
    pub const relationship = .{ .source = .one, .allow_cycles = false };
};
/// Unrestricted edges, so self and mutual references are allowed.
const Likes = struct {
    pub const relationship = .{};
};
/// Each ship has at most one pilot.
const Pilots = struct {
    pub const relationship = .{ .target = .one };
};

fn bumpStamp(ctx: *engine.entity_clone.CustomCloneContext) anyerror!void {
    const source = std.mem.bytesToValue(Stamp, ctx.source);
    const next = Stamp{ .seed = source.seed + 1 };
    @memcpy(ctx.dest, std.mem.asBytes(&next));
}

fn rejectStamp(ctx: *engine.entity_clone.CustomCloneContext) anyerror!void {
    _ = ctx;
    return error.StampRejected;
}

const aim_rules = [_]ComponentRule{
    rule(Aim, .{ .copy = &.{@offsetOf(Aim, "target")} }),
};

const full_rules = [_]ComponentRule{
    rule(Health, .{ .copy = &.{} }),
    rule(Ammo, .skip),
    rule(Stamp, .{ .custom = bumpStamp }),
    rule(Aim, .{ .copy = &.{@offsetOf(Aim, "target")} }),
    rule(Tracked, .{ .copy = &.{} }),
};

/// Builds `outside <- root <- child <- grandchild` (ChildOf edges) with an Aim on `child` pointing at
/// `grandchild` (internal) and an Aim on `grandchild` pointing at `outside` (external).
const Tree = struct {
    outside: EntityHandle,
    root: EntityHandle,
    child: EntityHandle,
    grandchild: EntityHandle,

    fn build(app: *engine.App) !Tree {
        try app.registerRelationship(ChildOf);
        const outside = try app.world.spawn();
        const root = try app.world.spawn();
        const child = try app.world.spawn();
        const grandchild = try app.world.spawn();
        _ = try app.relationships.connect(ChildOf, root, outside);
        _ = try app.relationships.connect(ChildOf, child, root);
        _ = try app.relationships.connect(ChildOf, grandchild, child);
        try app.world.set(child, Aim, .{ .target = grandchild, .weight = 1 });
        try app.world.set(grandchild, Aim, .{ .target = outside, .weight = 2 });
        return .{ .outside = outside, .root = root, .child = child, .grandchild = grandchild };
    }
};

test "cloning one entity copies its selected components and leaves the source unchanged" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const source = try app.world.spawn();
    try app.world.set(source, Health, .{ .current = 7, .max = 10 });
    try app.world.set(source, Ammo, .{ .count = 3 });
    try app.world.set(source, Stamp, .{ .seed = 41 });
    const before = app.world.entity_count;

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{source},
        .external_refs = .clear,
        .components = &full_rules,
    });
    defer result.deinit(testing.allocator);

    const copy = result.remap.get(source).?;
    try testing.expect(copy.toU64() != source.toU64());
    try testing.expect(app.world.isAlive(copy));
    try testing.expect(app.world.getGuid(copy).? != app.world.getGuid(source).?);
    try testing.expectEqual(before + 1, app.world.entity_count);
    try testing.expectEqual(@as(u32, 7), app.world.getConst(copy, Health).?.current);
    try testing.expectEqual(@as(u32, 10), app.world.getConst(copy, Health).?.max);
    try testing.expect(!app.world.has(copy, Ammo));
    try testing.expectEqual(@as(u32, 42), app.world.getConst(copy, Stamp).?.seed);

    try testing.expect(app.world.isAlive(source));
    try testing.expectEqual(@as(u32, 3), app.world.getConst(source, Ammo).?.count);
    try testing.expectEqual(@as(u32, 41), app.world.getConst(source, Stamp).?.seed);
    try testing.expectEqual(@as(u32, 7), app.world.getConst(source, Health).?.current);
}

test "a component without a rule fails the clone before any entity is spawned" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const source = try app.world.spawn();
    try app.world.set(source, Health, .{ .current = 1, .max = 1 });
    try app.world.set(source, Ammo, .{ .count = 9 });
    const before = app.world.entity_count;

    const health_only = [_]ComponentRule{rule(Health, .{ .copy = &.{} })};
    try testing.expectError(error.UnclonableComponent, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{source},
        .external_refs = .clear,
        .components = &health_only,
    }));
    try testing.expectEqual(before, app.world.entity_count);
}

test "stale roots, duplicate rules and a missing hierarchy are rejected; duplicate roots clone once" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const source = try app.world.spawn();
    try app.world.set(source, Health, .{ .current = 2, .max = 2 });
    const gone = try app.world.spawn();
    try testing.expect(try app.world.despawn(gone));
    const before = app.world.entity_count;

    try testing.expectError(error.InvalidEntity, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{ source, gone },
        .external_refs = .clear,
        .components = &full_rules,
    }));
    try testing.expectEqual(before, app.world.entity_count);

    try testing.expectError(error.HierarchyRequired, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{source},
        .include_descendants = true,
        .external_refs = .clear,
        .components = &full_rules,
    }));
    try testing.expectEqual(before, app.world.entity_count);

    const duplicate_rules = [_]ComponentRule{ rule(Health, .{ .copy = &.{} }), rule(Health, .skip) };
    try testing.expectError(error.DuplicateComponentRule, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{source},
        .external_refs = .clear,
        .components = &duplicate_rules,
    }));
    try testing.expectEqual(before, app.world.entity_count);

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{ source, source },
        .external_refs = .clear,
        .components = &full_rules,
    });
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), result.remap.count());
    try testing.expectEqual(before + 1, app.world.entity_count);
}

test "subtree clone remaps internal references and keeps outside targets under keep_external" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const tree = try Tree.build(&app);
    const edges_before = try app.relationships.count(ChildOf);

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{tree.root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.relationships),
        .external_refs = .keep_external,
        .components = &aim_rules,
        .relations = &app.relationships,
    });
    defer result.deinit(testing.allocator);

    const root_c = result.remap.get(tree.root).?;
    const child_c = result.remap.get(tree.child).?;
    const grand_c = result.remap.get(tree.grandchild).?;
    try testing.expectEqual(@as(usize, 3), result.remap.count());
    try testing.expect(try app.relationships.contains(ChildOf, root_c, tree.outside));
    try testing.expect(try app.relationships.contains(ChildOf, child_c, root_c));
    try testing.expect(try app.relationships.contains(ChildOf, grand_c, child_c));
    try testing.expectEqual(edges_before + 3, try app.relationships.count(ChildOf));

    try testing.expectEqual(grand_c.toU64(), app.world.getConst(child_c, Aim).?.target.toU64());
    try testing.expectEqual(tree.outside.toU64(), app.world.getConst(grand_c, Aim).?.target.toU64());
    try testing.expectEqual(@as(u32, 2), app.world.getConst(grand_c, Aim).?.weight);

    // The source subtree is untouched: its edges and references still point at its own entities.
    try testing.expect(try app.relationships.contains(ChildOf, tree.root, tree.outside));
    try testing.expect(try app.relationships.contains(ChildOf, tree.child, tree.root));
    try testing.expectEqual(tree.grandchild.toU64(), app.world.getConst(tree.child, Aim).?.target.toU64());
    try testing.expectEqual(tree.outside.toU64(), app.world.getConst(tree.grandchild, Aim).?.target.toU64());
}

test "clear policy drops outside edges and nulls stored references to outside entities" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const tree = try Tree.build(&app);
    const edges_before = try app.relationships.count(ChildOf);

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{tree.root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.relationships),
        .external_refs = .clear,
        .components = &aim_rules,
        .relations = &app.relationships,
    });
    defer result.deinit(testing.allocator);

    const root_c = result.remap.get(tree.root).?;
    const child_c = result.remap.get(tree.child).?;
    const grand_c = result.remap.get(tree.grandchild).?;
    var parents = app.relationships.relatedTo(ChildOf, root_c);
    try testing.expect(parents.next() == null);
    try testing.expect(try app.relationships.contains(ChildOf, child_c, root_c));
    try testing.expect(try app.relationships.contains(ChildOf, grand_c, child_c));
    try testing.expectEqual(edges_before + 2, try app.relationships.count(ChildOf));
    try testing.expectEqual(grand_c.toU64(), app.world.getConst(child_c, Aim).?.target.toU64());
    try testing.expect(!app.world.getConst(grand_c, Aim).?.target.isValid());
}

test "error policy rejects a component reference to an outside entity and leaves nothing behind" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const tree = try Tree.build(&app);
    const entities_before = app.world.entity_count;
    const edges_before = try app.relationships.count(ChildOf);

    try testing.expectError(error.ExternalReference, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{tree.root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.relationships),
        .external_refs = .@"error",
        .components = &aim_rules,
        .relations = &app.relationships,
    }));
    try testing.expectEqual(entities_before, app.world.entity_count);
    try testing.expectEqual(edges_before, try app.relationships.count(ChildOf));
    try testing.expectEqual(tree.outside.toU64(), app.world.getConst(tree.grandchild, Aim).?.target.toU64());
}

test "error policy rejects a relationship edge to an outside entity and rolls the clones back" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(ChildOf);
    const outside = try app.world.spawn();
    const root = try app.world.spawn();
    const child = try app.world.spawn();
    _ = try app.relationships.connect(ChildOf, root, outside);
    _ = try app.relationships.connect(ChildOf, child, root);
    const entities_before = app.world.entity_count;
    const edges_before = try app.relationships.count(ChildOf);

    // No component is involved, so the only external reference is the edge root -> outside. The clones
    // of root and child are spawned before the edge is planned, and they must be despawned again.
    try testing.expectError(error.ExternalReference, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{ root, child },
        .external_refs = .@"error",
        .relations = &app.relationships,
    }));
    try testing.expectEqual(entities_before, app.world.entity_count);
    try testing.expectEqual(edges_before, try app.relationships.count(ChildOf));
}

test "self and cross references between cloned entities point at the clones" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);
    const a = try app.world.spawn();
    const b = try app.world.spawn();
    _ = try app.relationships.connect(Likes, a, a);
    _ = try app.relationships.connect(Likes, a, b);
    _ = try app.relationships.connect(Likes, b, a);
    try app.world.set(a, Aim, .{ .target = a, .weight = 0 });
    try app.world.set(b, Aim, .{ .target = a, .weight = 0 });

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{ a, b },
        .external_refs = .@"error",
        .components = &aim_rules,
        .relations = &app.relationships,
    });
    defer result.deinit(testing.allocator);

    const a2 = result.remap.get(a).?;
    const b2 = result.remap.get(b).?;
    try testing.expect(try app.relationships.contains(Likes, a2, a2));
    try testing.expect(try app.relationships.contains(Likes, a2, b2));
    try testing.expect(try app.relationships.contains(Likes, b2, a2));
    try testing.expectEqual(@as(usize, 6), try app.relationships.count(Likes));
    try testing.expectEqual(a2.toU64(), app.world.getConst(a2, Aim).?.target.toU64());
    try testing.expectEqual(a2.toU64(), app.world.getConst(b2, Aim).?.target.toU64());
    try testing.expectEqual(a.toU64(), app.world.getConst(a, Aim).?.target.toU64());
}

test "keeping an outside target of a one-target relation is a conflict; clearing it clones the pilot alone" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Pilots);
    const pilot = try app.world.spawn();
    const ship = try app.world.spawn();
    _ = try app.relationships.connect(Pilots, pilot, ship);
    const entities_before = app.world.entity_count;

    try testing.expectError(error.RelationshipCardinalityConflict, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{pilot},
        .external_refs = .keep_external,
        .relations = &app.relationships,
    }));
    try testing.expectEqual(entities_before, app.world.entity_count);
    try testing.expectEqual(@as(usize, 1), try app.relationships.count(Pilots));

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{pilot},
        .external_refs = .clear,
        .relations = &app.relationships,
    });
    defer result.deinit(testing.allocator);
    const copy = result.remap.get(pilot).?;
    try testing.expectEqual(@as(usize, 1), try app.relationships.count(Pilots));
    var pilots = app.relationships.relatedTo(Pilots, copy);
    try testing.expect(pilots.next() == null);
}

test "deep hierarchies clone without recursion and keep every internal edge" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(ChildOf);
    const root = try app.world.spawn();
    var previous = root;
    const chain_length: usize = 300;
    for (1..chain_length) |_| {
        const next = try app.world.spawn();
        _ = try app.relationships.connect(ChildOf, next, previous);
        previous = next;
    }
    const leaf = previous;
    try testing.expectEqual(chain_length - 1, try app.relationships.count(ChildOf));

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.relationships),
        .external_refs = .clear,
        .relations = &app.relationships,
    });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(chain_length, result.remap.count());
    try testing.expectEqual(2 * (chain_length - 1), try app.relationships.count(ChildOf));
    var leaf_parents = app.relationships.relatedTo(ChildOf, leaf);
    const leaf_parent = leaf_parents.next().?;
    const leaf_copy = result.remap.get(leaf).?;
    const parent_copy = result.remap.get(leaf_parent).?;
    try testing.expect(try app.relationships.contains(ChildOf, leaf_copy, parent_copy));
}

test "clones fire insert hooks and inherit the source visibility gate" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    var gate = engine.VisibilityGate{};
    const source = try app.world.spawnGated(&gate);
    try app.world.set(source, Tracked, .{ .value = 5 });
    insert_hook_calls = 0;

    const tracked_rules = [_]ComponentRule{rule(Tracked, .{ .copy = &.{} })};
    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{source},
        .external_refs = .clear,
        .components = &tracked_rules,
    });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), insert_hook_calls);
    const copy = result.remap.get(source).?;
    try testing.expectEqual(@as(u32, 5), app.world.getConst(copy, Tracked).?.value);
    try testing.expect(!app.world.isVisible(copy));
    gate.setActive(true);
    try testing.expect(app.world.isVisible(copy));
}

test "a failing custom callback rolls the whole clone back" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const source = try app.world.spawn();
    const other = try app.world.spawn();
    try app.world.set(source, Stamp, .{ .seed = 1 });
    try app.world.set(other, Health, .{ .current = 4, .max = 4 });
    const entities_before = app.world.entity_count;

    const reject_rules = [_]ComponentRule{
        rule(Stamp, .{ .custom = rejectStamp }),
        rule(Health, .{ .copy = &.{} }),
    };
    try testing.expectError(error.StampRejected, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{ other, source },
        .external_refs = .clear,
        .components = &reject_rules,
    }));
    try testing.expectEqual(entities_before, app.world.entity_count);
}

test "allocation failure at any step leaves no partial clone" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var app = engine.App.init(failing.allocator(), .{});
    defer app.deinit();
    const tree = try Tree.build(&app);
    try app.world.set(tree.child, Health, .{ .current = 3, .max = 3 });

    const entities_before = app.world.entity_count;
    const edges_before = try app.relationships.count(ChildOf);
    const plan: engine.EntityClonePlan = .{
        .roots = &.{tree.root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.relationships),
        .external_refs = .keep_external,
        .components = &full_rules,
        .relations = &app.relationships,
    };

    // Attempt k fails the k-th allocation counted from the start of that attempt. The loop ends at the first
    // attempt with no failing allocation left, so every allocation point of the clone is exercised.
    var failures: usize = 0;
    var result: engine.CloneResult = undefined;
    while (true) {
        failing.fail_index = failing.alloc_index + failures;
        if (app.world.cloneEntities(failing.allocator(), plan)) |ok| {
            result = ok;
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(entities_before, app.world.entity_count);
            try testing.expectEqual(edges_before, try app.relationships.count(ChildOf));
            failures += 1;
            if (failures > 10_000) return error.TestUnexpectedResult;
        }
    }
    failing.fail_index = std.math.maxInt(usize);
    defer result.deinit(failing.allocator());

    try testing.expect(failures > 10);
    try testing.expectEqual(entities_before + 3, app.world.entity_count);
    try testing.expectEqual(edges_before + 3, try app.relationships.count(ChildOf));
    const child_copy = result.remap.get(tree.child).?;
    try testing.expectEqual(@as(u32, 3), app.world.getConst(child_copy, Health).?.current);
    try testing.expectEqual(result.remap.get(tree.grandchild).?.toU64(), app.world.getConst(child_copy, Aim).?.target.toU64());
}
