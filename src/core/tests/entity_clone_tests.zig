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
/// One entity handle, cloned by a custom callback that maps the handle through `CustomCloneContext.mapEntity`.
const Beacon = struct { target: EntityHandle };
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

fn mapBeacon(ctx: *engine.entity_clone.CustomCloneContext) anyerror!void {
    const source = std.mem.bytesToValue(Beacon, ctx.source);
    const next = Beacon{ .target = try ctx.mapEntity(source.target) };
    @memcpy(ctx.dest, std.mem.asBytes(&next));
}

/// Checks that a stored target is a live entity or the no-reference value. A dangling handle fails this check.
fn expectNoDanglingTarget(world: *const engine.World, target: EntityHandle) !void {
    if (target.isValid()) try testing.expect(world.isAlive(target));
}

/// Two `Aim` holders: `live_holder` points at an entity that stays alive, `stale_holder` at one that was despawned.
const LiveAndStale = struct {
    live_holder: EntityHandle,
    stale_holder: EntityHandle,
    live_target: EntityHandle,
    stale_target: EntityHandle,

    fn build(app: *engine.App) !LiveAndStale {
        const live_target = try app.world.spawn();
        const stale_target = try app.world.spawn();
        const live_holder = try app.world.spawn();
        const stale_holder = try app.world.spawn();
        try app.world.set(live_holder, Aim, .{ .target = live_target, .weight = 1 });
        try app.world.set(stale_holder, Aim, .{ .target = stale_target, .weight = 2 });
        try testing.expect(try app.world.despawn(stale_target));
        return .{
            .live_holder = live_holder,
            .stale_holder = stale_holder,
            .live_target = live_target,
            .stale_target = stale_target,
        };
    }
};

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
        _ = try app.world.relations.connect(ChildOf, root, outside);
        _ = try app.world.relations.connect(ChildOf, child, root);
        _ = try app.world.relations.connect(ChildOf, grandchild, child);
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

test "clone rejects relationship and hierarchy registries from another World before spawning" {
    var source_app = engine.App.init(testing.allocator, .{});
    defer source_app.deinit();
    var destination_app = engine.App.init(testing.allocator, .{});
    defer destination_app.deinit();

    try source_app.registerRelationship(ChildOf);
    const source_root = try destination_app.world.spawn();
    const before = destination_app.world.entity_count;
    const rules = [_]ComponentRule{};

    try testing.expectError(error.RelationshipWorldMismatch, destination_app.world.cloneEntities(testing.allocator, .{
        .roots = &.{source_root},
        .external_refs = .clear,
        .components = &rules,
        .relations = &source_app.world.relations,
    }));
    try testing.expectEqual(before, destination_app.world.entity_count);

    try testing.expectError(error.HierarchyWorldMismatch, destination_app.world.cloneEntities(testing.allocator, .{
        .roots = &.{source_root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &source_app.world.relations),
        .external_refs = .clear,
        .components = &rules,
    }));
    try testing.expectEqual(before, destination_app.world.entity_count);
}

test "subtree clone remaps internal references and keeps outside targets under keep_external" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const tree = try Tree.build(&app);
    const edges_before = try app.world.relations.count(ChildOf);

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{tree.root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.world.relations),
        .external_refs = .keep_external,
        .components = &aim_rules,
        .relations = &app.world.relations,
    });
    defer result.deinit(testing.allocator);

    const root_c = result.remap.get(tree.root).?;
    const child_c = result.remap.get(tree.child).?;
    const grand_c = result.remap.get(tree.grandchild).?;
    try testing.expectEqual(@as(usize, 3), result.remap.count());
    try testing.expect(try app.world.relations.contains(ChildOf, root_c, tree.outside));
    try testing.expect(try app.world.relations.contains(ChildOf, child_c, root_c));
    try testing.expect(try app.world.relations.contains(ChildOf, grand_c, child_c));
    try testing.expectEqual(edges_before + 3, try app.world.relations.count(ChildOf));

    try testing.expectEqual(grand_c.toU64(), app.world.getConst(child_c, Aim).?.target.toU64());
    try testing.expectEqual(tree.outside.toU64(), app.world.getConst(grand_c, Aim).?.target.toU64());
    try testing.expectEqual(@as(u32, 2), app.world.getConst(grand_c, Aim).?.weight);

    // The source subtree is untouched: its edges and references still point at its own entities.
    try testing.expect(try app.world.relations.contains(ChildOf, tree.root, tree.outside));
    try testing.expect(try app.world.relations.contains(ChildOf, tree.child, tree.root));
    try testing.expectEqual(tree.grandchild.toU64(), app.world.getConst(tree.child, Aim).?.target.toU64());
    try testing.expectEqual(tree.outside.toU64(), app.world.getConst(tree.grandchild, Aim).?.target.toU64());
}

test "clear policy drops outside edges and nulls stored references to outside entities" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const tree = try Tree.build(&app);
    const edges_before = try app.world.relations.count(ChildOf);

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{tree.root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.world.relations),
        .external_refs = .clear,
        .components = &aim_rules,
        .relations = &app.world.relations,
    });
    defer result.deinit(testing.allocator);

    const root_c = result.remap.get(tree.root).?;
    const child_c = result.remap.get(tree.child).?;
    const grand_c = result.remap.get(tree.grandchild).?;
    var parents = app.world.relations.relatedTo(ChildOf, root_c);
    try testing.expect(parents.next() == null);
    try testing.expect(try app.world.relations.contains(ChildOf, child_c, root_c));
    try testing.expect(try app.world.relations.contains(ChildOf, grand_c, child_c));
    try testing.expectEqual(edges_before + 2, try app.world.relations.count(ChildOf));
    try testing.expectEqual(grand_c.toU64(), app.world.getConst(child_c, Aim).?.target.toU64());
    try testing.expect(!app.world.getConst(grand_c, Aim).?.target.isValid());
}

test "error policy rejects a component reference to an outside entity and leaves nothing behind" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const tree = try Tree.build(&app);
    const entities_before = app.world.entity_count;
    const edges_before = try app.world.relations.count(ChildOf);

    try testing.expectError(error.ExternalReference, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{tree.root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.world.relations),
        .external_refs = .@"error",
        .components = &aim_rules,
        .relations = &app.world.relations,
    }));
    try testing.expectEqual(entities_before, app.world.entity_count);
    try testing.expectEqual(edges_before, try app.world.relations.count(ChildOf));
    try testing.expectEqual(tree.outside.toU64(), app.world.getConst(tree.grandchild, Aim).?.target.toU64());
}

test "error policy rejects a relationship edge to an outside entity and rolls the clones back" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(ChildOf);
    const outside = try app.world.spawn();
    const root = try app.world.spawn();
    const child = try app.world.spawn();
    _ = try app.world.relations.connect(ChildOf, root, outside);
    _ = try app.world.relations.connect(ChildOf, child, root);
    const entities_before = app.world.entity_count;
    const edges_before = try app.world.relations.count(ChildOf);

    // No component is involved, so the only external reference is the edge root -> outside. The clones
    // of root and child are spawned before the edge is planned, and they must be despawned again.
    try testing.expectError(error.ExternalReference, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{ root, child },
        .external_refs = .@"error",
        .relations = &app.world.relations,
    }));
    try testing.expectEqual(entities_before, app.world.entity_count);
    try testing.expectEqual(edges_before, try app.world.relations.count(ChildOf));
}

test "self and cross references between cloned entities point at the clones" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);
    const a = try app.world.spawn();
    const b = try app.world.spawn();
    _ = try app.world.relations.connect(Likes, a, a);
    _ = try app.world.relations.connect(Likes, a, b);
    _ = try app.world.relations.connect(Likes, b, a);
    try app.world.set(a, Aim, .{ .target = a, .weight = 0 });
    try app.world.set(b, Aim, .{ .target = a, .weight = 0 });

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{ a, b },
        .external_refs = .@"error",
        .components = &aim_rules,
        .relations = &app.world.relations,
    });
    defer result.deinit(testing.allocator);

    const a2 = result.remap.get(a).?;
    const b2 = result.remap.get(b).?;
    try testing.expect(try app.world.relations.contains(Likes, a2, a2));
    try testing.expect(try app.world.relations.contains(Likes, a2, b2));
    try testing.expect(try app.world.relations.contains(Likes, b2, a2));
    try testing.expectEqual(@as(usize, 6), try app.world.relations.count(Likes));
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
    _ = try app.world.relations.connect(Pilots, pilot, ship);
    const entities_before = app.world.entity_count;

    try testing.expectError(error.RelationshipCardinalityConflict, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{pilot},
        .external_refs = .keep_external,
        .relations = &app.world.relations,
    }));
    try testing.expectEqual(entities_before, app.world.entity_count);
    try testing.expectEqual(@as(usize, 1), try app.world.relations.count(Pilots));

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{pilot},
        .external_refs = .clear,
        .relations = &app.world.relations,
    });
    defer result.deinit(testing.allocator);
    const copy = result.remap.get(pilot).?;
    try testing.expectEqual(@as(usize, 1), try app.world.relations.count(Pilots));
    var pilots = app.world.relations.relatedTo(Pilots, copy);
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
        _ = try app.world.relations.connect(ChildOf, next, previous);
        previous = next;
    }
    const leaf = previous;
    try testing.expectEqual(chain_length - 1, try app.world.relations.count(ChildOf));

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.world.relations),
        .external_refs = .clear,
        .relations = &app.world.relations,
    });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(chain_length, result.remap.count());
    try testing.expectEqual(2 * (chain_length - 1), try app.world.relations.count(ChildOf));
    var leaf_parents = app.world.relations.relatedTo(ChildOf, leaf);
    const leaf_parent = leaf_parents.next().?;
    const leaf_copy = result.remap.get(leaf).?;
    const parent_copy = result.remap.get(leaf_parent).?;
    try testing.expect(try app.world.relations.contains(ChildOf, leaf_copy, parent_copy));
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
    const edges_before = try app.world.relations.count(ChildOf);
    const plan: engine.EntityClonePlan = .{
        .roots = &.{tree.root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.world.relations),
        .external_refs = .keep_external,
        .components = &full_rules,
        .relations = &app.world.relations,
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
            try testing.expectEqual(edges_before, try app.world.relations.count(ChildOf));
            failures += 1;
            if (failures > 10_000) return error.TestUnexpectedResult;
        }
    }
    failing.fail_index = std.math.maxInt(usize);
    defer result.deinit(failing.allocator());

    try testing.expect(failures > 10);
    try testing.expectEqual(entities_before + 3, app.world.entity_count);
    try testing.expectEqual(edges_before + 3, try app.world.relations.count(ChildOf));
    const child_copy = result.remap.get(tree.child).?;
    try testing.expectEqual(@as(u32, 3), app.world.getConst(child_copy, Health).?.current);
    try testing.expectEqual(result.remap.get(tree.grandchild).?.toU64(), app.world.getConst(child_copy, Aim).?.target.toU64());
}

/// Hook calls seen for the watched source entity, or for any other entity (a clone).
const HookTally = struct {
    add: usize = 0,
    insert: usize = 0,
    replace: usize = 0,
    remove: usize = 0,
    despawn: usize = 0,
};
var source_tally: HookTally = .{};
var clone_tally: HookTally = .{};
var watched_index: u32 = std.math.maxInt(u32);

fn tally(ctx: *engine.world.ComponentHookContext, kind: engine.world.ComponentHookKind) void {
    const counts = if (ctx.entity.index == watched_index) &source_tally else &clone_tally;
    switch (kind) {
        .add => counts.add += 1,
        .insert => counts.insert += 1,
        .replace => counts.replace += 1,
        .remove => counts.remove += 1,
        .despawn => counts.despawn += 1,
    }
}

/// Plain data with a hook for every lifecycle event.
const Hooked = struct {
    value: u32,

    pub fn onAdd(ctx: *engine.world.ComponentHookContext) void {
        tally(ctx, .add);
    }
    pub fn onInsert(ctx: *engine.world.ComponentHookContext) void {
        tally(ctx, .insert);
    }
    pub fn onReplace(ctx: *engine.world.ComponentHookContext) void {
        tally(ctx, .replace);
    }
    pub fn onRemove(ctx: *engine.world.ComponentHookContext) void {
        tally(ctx, .remove);
    }
    pub fn onDespawn(ctx: *engine.world.ComponentHookContext) void {
        tally(ctx, .despawn);
    }
};

/// Clone rules for the components used by the multi-relation sweep.
const sweep_rules = [_]ComponentRule{
    rule(Health, .{ .copy = &.{} }),
    rule(Aim, .{ .copy = &.{@offsetOf(Aim, "target")} }),
    rule(Hooked, .{ .copy = &.{} }),
};

/// Hierarchy from explicit (parent, child) pairs, so a test can give a child two parents or list one twice.
const PairHierarchy = struct {
    pairs: []const [2]engine.EntityHandle,

    fn children(context: ?*const anyopaque, parent: engine.EntityHandle, allocator: std.mem.Allocator, out: *std.ArrayList(engine.EntityHandle)) std.mem.Allocator.Error!void {
        const self: *const PairHierarchy = @ptrCast(@alignCast(context.?));
        for (self.pairs) |pair| {
            if (pair[0].toU64() == parent.toU64()) try out.append(allocator, pair[1]);
        }
    }

    /// Returns the value for `EntityClonePlan.hierarchy`. It points at `self`, which must outlive the clone.
    fn hierarchy(self: *const PairHierarchy) engine.entity_clone.Hierarchy {
        return .{ .context = self, .children = children };
    }
};

/// Entity and relation counts, compared before and after a clone.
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

test "a stale child in the hierarchy fails the clone before anything is spawned" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const root = try app.world.spawn();
    const gone = try app.world.spawn();
    try testing.expect(try app.world.despawn(gone));
    const pairs = [_][2]engine.EntityHandle{.{ root, gone }};
    const hierarchy: PairHierarchy = .{ .pairs = &pairs };
    const entities_before = app.world.entity_count;

    try testing.expectError(error.InvalidEntity, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{root},
        .include_descendants = true,
        .hierarchy = hierarchy.hierarchy(),
        .external_refs = .clear,
    }));
    try testing.expectEqual(entities_before, app.world.entity_count);
}

test "a child reached from two parents, or listed twice by one parent, is cloned once" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const root = try app.world.spawn();
    const a = try app.world.spawn();
    const b = try app.world.spawn();
    const shared = try app.world.spawn();
    const pairs = [_][2]engine.EntityHandle{
        .{ root, a }, .{ root, b }, .{ root, a }, .{ a, shared }, .{ b, shared },
    };
    const hierarchy: PairHierarchy = .{ .pairs = &pairs };
    const entities_before = app.world.entity_count;

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{root},
        .include_descendants = true,
        .hierarchy = hierarchy.hierarchy(),
        .external_refs = .clear,
    });
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 4), result.remap.count());
    try testing.expectEqual(entities_before + 4, app.world.entity_count);
    try testing.expect(result.remap.contains(shared));
}

test "a stale component reference is never copied: keep_external and clear write the no-reference value" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const holder = try app.world.spawn();
    const target = try app.world.spawn();
    try app.world.set(holder, Aim, .{ .target = target, .weight = 5 });
    try testing.expect(try app.world.despawn(target));
    try testing.expect(!app.world.isAlive(target));
    const entities_before = app.world.entity_count;

    // The dangling handle names no live entity, so it is not an external reference. Both policies write the
    // no-reference value instead of copying it, and the clone never holds a dangling handle.
    var kept = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{holder},
        .external_refs = .keep_external,
        .components = &aim_rules,
    });
    defer kept.deinit(testing.allocator);
    const kept_target = app.world.getConst(kept.remap.get(holder).?, Aim).?.target;
    try testing.expectEqual(EntityHandle.invalid.toU64(), kept_target.toU64());
    try expectNoDanglingTarget(&app.world, kept_target);

    var cleared = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{holder},
        .external_refs = .clear,
        .components = &aim_rules,
    });
    defer cleared.deinit(testing.allocator);
    try testing.expectEqual(EntityHandle.invalid.toU64(), app.world.getConst(cleared.remap.get(holder).?, Aim).?.target.toU64());
    try testing.expectEqual(@as(u32, 5), app.world.getConst(cleared.remap.get(holder).?, Aim).?.weight);

    // The source is only read: it still holds the dangling handle it held before.
    try testing.expectEqual(target.toU64(), app.world.getConst(holder, Aim).?.target.toU64());

    try testing.expectError(error.StaleExternalReference, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{holder},
        .external_refs = .@"error",
        .components = &aim_rules,
    }));
    try testing.expectEqual(entities_before + 2, app.world.entity_count);
}

test "keep_external keeps a live external target and writes the no-reference value for a stale one" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const fixture = try LiveAndStale.build(&app);
    const entities_before = app.world.entity_count;

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{ fixture.live_holder, fixture.stale_holder },
        .external_refs = .keep_external,
        .components = &aim_rules,
    });
    defer result.deinit(testing.allocator);
    const live_copy = result.remap.get(fixture.live_holder).?;
    const stale_copy = result.remap.get(fixture.stale_holder).?;
    try testing.expectEqual(entities_before + 2, app.world.entity_count);
    try testing.expectEqual(fixture.live_target.toU64(), app.world.getConst(live_copy, Aim).?.target.toU64());
    try testing.expectEqual(EntityHandle.invalid.toU64(), app.world.getConst(stale_copy, Aim).?.target.toU64());
    try testing.expectEqual(@as(u32, 2), app.world.getConst(stale_copy, Aim).?.weight);
    try expectNoDanglingTarget(&app.world, app.world.getConst(live_copy, Aim).?.target);
    try expectNoDanglingTarget(&app.world, app.world.getConst(stale_copy, Aim).?.target);

    // The sources are unchanged: the live one still points at its target, the stale one at its dangling handle.
    try testing.expectEqual(fixture.live_target.toU64(), app.world.getConst(fixture.live_holder, Aim).?.target.toU64());
    try testing.expectEqual(fixture.stale_target.toU64(), app.world.getConst(fixture.stale_holder, Aim).?.target.toU64());
}

test "clear writes the no-reference value for live and stale external targets alike" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const fixture = try LiveAndStale.build(&app);
    const entities_before = app.world.entity_count;

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{ fixture.live_holder, fixture.stale_holder },
        .external_refs = .clear,
        .components = &aim_rules,
    });
    defer result.deinit(testing.allocator);
    const live_copy = result.remap.get(fixture.live_holder).?;
    const stale_copy = result.remap.get(fixture.stale_holder).?;
    try testing.expectEqual(entities_before + 2, app.world.entity_count);
    try testing.expectEqual(EntityHandle.invalid.toU64(), app.world.getConst(live_copy, Aim).?.target.toU64());
    try testing.expectEqual(EntityHandle.invalid.toU64(), app.world.getConst(stale_copy, Aim).?.target.toU64());
    try testing.expectEqual(@as(u32, 1), app.world.getConst(live_copy, Aim).?.weight);
    try testing.expectEqual(fixture.live_target.toU64(), app.world.getConst(fixture.live_holder, Aim).?.target.toU64());
}

test "error policy fails on a stale target with StaleExternalReference and on a live one with ExternalReference, leaving nothing behind" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const fixture = try LiveAndStale.build(&app);
    const plain = try app.world.spawn();
    try app.world.set(plain, Health, .{ .current = 4, .max = 4 });
    const entities_before = app.world.entity_count;

    // `plain` comes first, so its clone is spawned before the reference fails the clone. The rollback must remove it.
    try testing.expectError(error.StaleExternalReference, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{ plain, fixture.stale_holder },
        .external_refs = .@"error",
        .components = &full_rules,
    }));
    try testing.expectEqual(entities_before, app.world.entity_count);

    try testing.expectError(error.ExternalReference, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{ plain, fixture.live_holder },
        .external_refs = .@"error",
        .components = &full_rules,
    }));
    try testing.expectEqual(entities_before, app.world.entity_count);
    try testing.expectEqual(@as(u32, 4), app.world.getConst(plain, Health).?.current);
    try testing.expectEqual(fixture.stale_target.toU64(), app.world.getConst(fixture.stale_holder, Aim).?.target.toU64());
}

test "a custom callback maps a stale target through the same rule as copied references" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const stale = try app.world.spawn();
    const holder = try app.world.spawn();
    try app.world.set(holder, Beacon, .{ .target = stale });
    try testing.expect(try app.world.despawn(stale));
    const beacon_rules = [_]ComponentRule{rule(Beacon, .{ .custom = mapBeacon })};

    var kept = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{holder},
        .external_refs = .keep_external,
        .components = &beacon_rules,
    });
    defer kept.deinit(testing.allocator);
    try testing.expectEqual(EntityHandle.invalid.toU64(), app.world.getConst(kept.remap.get(holder).?, Beacon).?.target.toU64());

    try testing.expectError(error.StaleExternalReference, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{holder},
        .external_refs = .@"error",
        .components = &beacon_rules,
    }));
}

test "a clone of a gated source shares its gate: hidden until the gate opens, and ungated sources stay visible" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    var gate = engine.VisibilityGate{};
    const hidden = try app.world.spawnGated(&gate);
    const open = try app.world.spawn();
    try app.world.set(hidden, Health, .{ .current = 1, .max = 1 });
    try app.world.set(open, Health, .{ .current = 2, .max = 2 });
    const health_rules = [_]ComponentRule{rule(Health, .{ .copy = &.{} })};

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{ hidden, open },
        .external_refs = .clear,
        .components = &health_rules,
    });
    defer result.deinit(testing.allocator);
    const hidden_copy = result.remap.get(hidden).?;
    const open_copy = result.remap.get(open).?;
    try testing.expect(app.world.visibilityGateOf(hidden_copy) == &gate);
    try testing.expect(app.world.visibilityGateOf(open_copy) == null);
    try testing.expect(!app.world.isVisible(hidden_copy));
    try testing.expect(app.world.isVisible(open_copy));

    // Queries skip hidden entities, so only the two visible ones match.
    {
        var rows = try app.world.query(.{ .read = .{Health} });
        defer rows.deinit();
        var seen: usize = 0;
        while (rows.next()) |_| seen += 1;
        try testing.expectEqual(@as(usize, 2), seen);
    }
    gate.setActive(true);
    try testing.expect(app.world.isVisible(hidden_copy));
    try testing.expectEqual(@as(u32, 1), app.world.getConst(hidden_copy, Health).?.current);
}

test "descendants are found through hidden edges: a hidden child is cloned with its edges and stays hidden" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(ChildOf);
    const root = try app.world.spawn();
    var gate = engine.VisibilityGate{};
    const hidden_child = try app.world.spawnGated(&gate);
    const leaf = try app.world.spawn();
    _ = try app.world.relations.connect(ChildOf, hidden_child, root);
    _ = try app.world.relations.connect(ChildOf, leaf, hidden_child);
    try app.world.set(hidden_child, Health, .{ .current = 3, .max = 3 });
    const edges_before = try app.world.relations.count(ChildOf);

    // The hierarchy walk (`childrenOf`) does not filter by visibility, so the hidden child and its leaf are cloned.
    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.world.relations),
        .external_refs = .clear,
        .components = &full_rules,
        .relations = &app.world.relations,
    });
    defer result.deinit(testing.allocator);

    const root_c = result.remap.get(root).?;
    const hidden_copy = result.remap.get(hidden_child).?;
    const leaf_c = result.remap.get(leaf).?;
    try testing.expectEqual(@as(usize, 3), result.remap.count());
    try testing.expectEqual(edges_before + 2, try app.world.relations.count(ChildOf));
    try testing.expect(try app.world.relations.contains(ChildOf, hidden_copy, root_c));
    try testing.expect(try app.world.relations.contains(ChildOf, leaf_c, hidden_copy));
    try testing.expect(app.world.visibilityGateOf(hidden_copy) == &gate);
    try testing.expect(!app.world.isVisible(hidden_copy));
    try testing.expect(app.world.isVisible(root_c));
    try testing.expectEqual(@as(u32, 3), app.world.getConst(hidden_copy, Health).?.current);
}

test "component hooks fire for clone writes and never for the source" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const source = try app.world.spawn();
    try app.world.set(source, Hooked, .{ .value = 8 });
    watched_index = source.index;
    defer watched_index = std.math.maxInt(u32);
    source_tally = .{};
    clone_tally = .{};

    const hooked_rules = [_]ComponentRule{rule(Hooked, .{ .copy = &.{} })};
    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{source},
        .external_refs = .clear,
        .components = &hooked_rules,
    });
    defer result.deinit(testing.allocator);
    try testing.expectEqual(HookTally{ .add = 1, .insert = 1 }, clone_tally);
    try testing.expectEqual(HookTally{}, source_tally);
    try testing.expectEqual(@as(u32, 8), app.world.getConst(result.remap.get(source).?, Hooked).?.value);
}

test "a self reference of a one-target relation clones to a self reference of the copy" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Pilots);
    const pilot = try app.world.spawn();
    try testing.expect(try app.world.relations.connect(Pilots, pilot, pilot));

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{pilot},
        .external_refs = .@"error",
        .relations = &app.world.relations,
    });
    defer result.deinit(testing.allocator);
    const copy = result.remap.get(pilot).?;
    try testing.expect(try app.world.relations.contains(Pilots, copy, copy));
    try testing.expectEqual(@as(usize, 2), try app.world.relations.count(Pilots));
}

test "one-to-many: a parent with several children clones every child under the copy of the parent" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(ChildOf);
    const root = try app.world.spawn();
    var kids: [3]engine.EntityHandle = undefined;
    for (&kids) |*kid| {
        kid.* = try app.world.spawn();
        try testing.expect(try app.world.relations.connect(ChildOf, kid.*, root));
    }

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.world.relations),
        .external_refs = .clear,
        .relations = &app.world.relations,
    });
    defer result.deinit(testing.allocator);
    const root_copy = result.remap.get(root).?;
    try testing.expectEqual(@as(usize, 4), result.remap.count());
    try testing.expectEqual(@as(usize, 6), try app.world.relations.count(ChildOf));
    for (kids) |kid| {
        try testing.expect(try app.world.relations.contains(ChildOf, result.remap.get(kid).?, root_copy));
    }
    var copies = app.world.relations.relatedFrom(ChildOf, root_copy);
    var found: usize = 0;
    while (copies.next()) |_| found += 1;
    try testing.expectEqual(@as(usize, 3), found);
}

test "many-to-many: a complete graph with self loops clones to a complete copy" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Likes);
    var nodes: [3]engine.EntityHandle = undefined;
    for (&nodes) |*node| node.* = try app.world.spawn();
    for (nodes) |from| {
        for (nodes) |to| try testing.expect(try app.world.relations.connect(Likes, from, to));
    }

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &nodes,
        .external_refs = .@"error",
        .relations = &app.world.relations,
    });
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 18), try app.world.relations.count(Likes));
    for (nodes) |from| {
        for (nodes) |to| {
            try testing.expect(try app.world.relations.contains(Likes, result.remap.get(from).?, result.remap.get(to).?));
        }
    }
}

test "deep subtree: a chain of 2500 entities clones and keeps every edge" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(ChildOf);

    const length: usize = 2500;
    const nodes = try testing.allocator.alloc(engine.EntityHandle, length);
    defer testing.allocator.free(nodes);
    for (nodes) |*node| node.* = try app.world.spawn();
    for (nodes[0 .. length - 1], nodes[1..]) |child, parent| {
        _ = try app.world.relations.connect(ChildOf, child, parent);
    }
    // The bottom entity refers to the top one, so the copy must remap a stored handle across the whole chain.
    try app.world.set(nodes[0], Aim, .{ .target = nodes[length - 1], .weight = 7 });

    var result = try app.world.cloneEntities(testing.allocator, .{
        .roots = &.{nodes[length - 1]},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.world.relations),
        .external_refs = .clear,
        .components = &aim_rules,
        .relations = &app.world.relations,
    });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(length, result.remap.count());
    try testing.expectEqual(2 * (length - 1), try app.world.relations.count(ChildOf));
    for (nodes[0 .. length - 1], nodes[1..]) |child, parent| {
        try testing.expect(try app.world.relations.contains(ChildOf, result.remap.get(child).?, result.remap.get(parent).?));
    }
    const bottom_copy = result.remap.get(nodes[0]).?;
    try testing.expectEqual(result.remap.get(nodes[length - 1]).?.toU64(), app.world.getConst(bottom_copy, Aim).?.target.toU64());
    try testing.expectEqual(@as(u32, 7), app.world.getConst(bottom_copy, Aim).?.weight);
}

test "allocation failure at every point of a multi-relation clone rolls back entities, edges and hooks" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var app = engine.App.init(failing.allocator(), .{});
    defer app.deinit();
    try app.registerRelationship(ChildOf);
    try app.registerRelationship(Likes);
    try app.registerRelationship(Pilots);

    const outside = try app.world.spawn();
    const root = try app.world.spawn();
    const child = try app.world.spawn();
    const leaf = try app.world.spawn();
    _ = try app.world.relations.connect(ChildOf, root, outside);
    _ = try app.world.relations.connect(ChildOf, child, root);
    _ = try app.world.relations.connect(ChildOf, leaf, child);
    _ = try app.world.relations.connect(Likes, root, root);
    _ = try app.world.relations.connect(Likes, child, leaf);
    _ = try app.world.relations.connect(Likes, leaf, child);
    _ = try app.world.relations.connect(Pilots, child, leaf);
    try app.world.set(root, Health, .{ .current = 9, .max = 9 });
    try app.world.set(root, Aim, .{ .target = root, .weight = 1 });
    try app.world.set(child, Hooked, .{ .value = 4 });
    try app.world.set(leaf, Aim, .{ .target = outside, .weight = 2 });

    const before = try countsOf(&app);
    watched_index = child.index;
    defer watched_index = std.math.maxInt(u32);
    source_tally = .{};
    const plan: engine.EntityClonePlan = .{
        .roots = &.{root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.world.relations),
        .external_refs = .clear,
        .components = &sweep_rules,
        .relations = &app.world.relations,
    };

    // Attempt k fails the k-th allocation of that attempt, until an attempt succeeds, so every allocation point is hit.
    var failures: usize = 0;
    var result: engine.CloneResult = undefined;
    while (true) {
        failing.fail_index = failing.alloc_index + failures;
        clone_tally = .{};
        if (app.world.cloneEntities(failing.allocator(), plan)) |ok| {
            result = ok;
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(before, try countsOf(&app));
            try testing.expectEqual(HookTally{}, source_tally);
            // Each clone write fires add and insert; rollback fires remove and despawn once per write.
            try testing.expectEqual(clone_tally.add, clone_tally.insert);
            try testing.expectEqual(clone_tally.add, clone_tally.remove);
            try testing.expectEqual(clone_tally.add, clone_tally.despawn);
            failures += 1;
            if (failures > 10_000) return error.TestUnexpectedResult;
        }
    }
    failing.fail_index = std.math.maxInt(usize);
    defer result.deinit(failing.allocator());

    try testing.expect(failures > 10);
    try testing.expectEqual(HookTally{}, source_tally);
    try testing.expectEqual(HookTally{ .add = 1, .insert = 1 }, clone_tally);
    const after = try countsOf(&app);
    try testing.expectEqual(before.entities + 3, after.entities);
    try testing.expectEqual(before.child_of + 2, after.child_of);
    try testing.expectEqual(before.likes + 3, after.likes);
    try testing.expectEqual(before.pilots + 1, after.pilots);

    const root_copy = result.remap.get(root).?;
    const child_copy = result.remap.get(child).?;
    const leaf_copy = result.remap.get(leaf).?;
    try testing.expectEqual(root_copy.toU64(), app.world.getConst(root_copy, Aim).?.target.toU64());
    try testing.expectEqual(@as(u32, 9), app.world.getConst(root_copy, Health).?.current);
    try testing.expectEqual(@as(u32, 4), app.world.getConst(child_copy, Hooked).?.value);
    try testing.expect(!app.world.getConst(leaf_copy, Aim).?.target.isValid());
    try testing.expect(try app.world.relations.contains(ChildOf, child_copy, root_copy));
    try testing.expect(try app.world.relations.contains(Pilots, child_copy, leaf_copy));
}

test "defer_resolution is refused by clones and remaps before anything is created" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const source = try app.world.spawn();
    try app.world.set(source, Health, .{ .current = 1, .max = 1 });
    const before = app.world.entity_count;

    // Only a load owns a pending list for deferred references, so a clone fails with the policy's own error.
    try testing.expectError(error.DeferredResolutionUnsupported, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{source},
        .external_refs = .defer_resolution,
        .components = &full_rules,
    }));
    try testing.expectEqual(before, app.world.entity_count);

    // The same refusal applies to a single handle remap, even when the handle is mapped.
    var remap: engine.relationships.EntityRemap = .{};
    defer remap.deinit(testing.allocator);
    try remap.put(testing.allocator, source, source);
    try testing.expectError(error.DeferredResolutionUnsupported, engine.relationships.remapHandle(&remap, source, .defer_resolution));
}
