//! Headless relationships example (milestone A03.4).
//!
//! The example declares its own relations and registers them with `App.registerRelationship`; the core
//! knows nothing about them:
//! - `Equipped` is one-to-many: an item has at most one holder (`source = .one`) and a holder carries many
//!   items. Equipping an item to a new holder replaces its previous holder. The relation options have no
//!   "required" flag, so an item without a holder is also valid.
//! - `Faction` is many-to-many: an entity can join several factions and a faction has many members.
//! - `ChildOf` (`source = .one`, `allow_cycles = false`) forms the squad tree. `World.cloneEntities` walks it
//!   through `entity_clone.childrenOf`.
//!
//! All relations keep the default `.detach` despawn policy, the only one implemented: despawning a target
//! removes the edges that point at it, and a stale handle is rejected. The file is a test root: `zig build test`
//! runs its assertions with the core suite. It needs no window or GPU.

const std = @import("std");
const engine = @import("engine");
const testing = std.testing;

/// Equipment: each item has at most one holder, and a holder may carry many items.
const Equipped = struct {
    /// Options read by `App.registerRelationship`: at most one target per source.
    pub const relationship = .{ .source = .one };
};

/// Faction membership: many-to-many, so an entity may join several factions and a faction has many members.
const Faction = struct {
    /// Options read by `App.registerRelationship`: the defaults, so both ends are many.
    pub const relationship = .{};
};

/// Squad tree: each child has one parent, and the relation must stay acyclic.
const ChildOf = struct {
    /// Options read by `App.registerRelationship`: one parent per child, and no cycles.
    pub const relationship = .{ .source = .one, .allow_cycles = false };
};

/// Plain data on every squad entity. It holds no handles, so its clone rule copies the bytes unchanged.
const Label = struct { level: u32 = 0 };

/// Handles of the entities the scenario spawns. Each test builds its own copy of the scenario.
const Cast = struct {
    squad: engine.EntityHandle,
    ana: engine.EntityHandle,
    bo: engine.EntityHandle,
    sword: engine.EntityHandle,
    shield: engine.EntityHandle,
    spare_bow: engine.EntityHandle,
    /// Outside the squad: an external holder of `spare_bow`.
    camp: engine.EntityHandle,
    /// Outside the squad: an external faction.
    guild: engine.EntityHandle,
    /// Outside the squad: a second faction, despawned in one test.
    rebels: engine.EntityHandle,
};

/// Registers the relations, spawns the cast and builds the squad tree. Relations between items and factions are added by each test.
fn buildCast(app: *engine.App) !Cast {
    try app.registerRelationship(Equipped);
    try app.registerRelationship(Faction);
    try app.registerRelationship(ChildOf);

    const cast: Cast = .{
        .squad = try app.world.spawn(),
        .ana = try app.world.spawn(),
        .bo = try app.world.spawn(),
        .sword = try app.world.spawn(),
        .shield = try app.world.spawn(),
        .spare_bow = try app.world.spawn(),
        .camp = try app.world.spawn(),
        .guild = try app.world.spawn(),
        .rebels = try app.world.spawn(),
    };

    // Every squad entity holds a `Label`, so cloning the subtree needs a rule for it.
    for ([_]engine.EntityHandle{ cast.squad, cast.ana, cast.bo, cast.sword, cast.shield, cast.spare_bow }) |entity| {
        try app.world.set(entity, Label, .{ .level = 1 });
    }
    // Each member is a child of the squad. ChildOf keeps one parent per child.
    for ([_]engine.EntityHandle{ cast.ana, cast.bo, cast.sword, cast.shield, cast.spare_bow }) |child| {
        try testing.expect(try app.world.relations.connect(ChildOf, child, cast.squad));
    }
    return cast;
}

/// Equips `shield` and `sword` to `ana`, moves `sword` to `bo`, and gives `spare_bow` to the external `camp`.
fn equipCast(app: *engine.App, cast: Cast) !void {
    try testing.expect(try app.world.relations.connect(Equipped, cast.shield, cast.ana));
    try testing.expect(try app.world.relations.connect(Equipped, cast.sword, cast.ana));
    try testing.expect(try app.world.relations.connect(Equipped, cast.sword, cast.bo));
    try testing.expect(try app.world.relations.connect(Equipped, cast.spare_bow, cast.camp));
}

/// Joins `ana` to `guild` and `rebels`, and `bo` to `guild`.
fn joinFactions(app: *engine.App, cast: Cast) !void {
    try testing.expect(try app.world.relations.connect(Faction, cast.ana, cast.guild));
    try testing.expect(try app.world.relations.connect(Faction, cast.ana, cast.rebels));
    try testing.expect(try app.world.relations.connect(Faction, cast.bo, cast.guild));
}

/// Clones the squad subtree with its relations. External targets are kept, so the copies still reach `camp` and `guild`.
/// The caller frees the mapping with `deinit`.
fn cloneSquad(app: *engine.App, cast: Cast) !engine.CloneResult {
    return app.world.cloneEntities(testing.allocator, .{
        .roots = &.{cast.squad},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.world.relations),
        .external_refs = .keep_external,
        .components = &.{engine.entity_clone.rule(Label, .{ .copy = &.{} })},
        .relations = &app.world.relations,
    });
}

/// Counts the edges an iterator yields. The iterator is copied, so the caller's value is not advanced.
fn countEdges(iterator: anytype) usize {
    var it = iterator;
    var count: usize = 0;
    while (it.next()) |_| count += 1;
    return count;
}

test "one-to-many: equipping an item to a new holder replaces its previous holder" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const cast = try buildCast(&app);

    try testing.expect(try app.world.relations.connect(Equipped, cast.shield, cast.ana));
    try testing.expect(try app.world.relations.connect(Equipped, cast.sword, cast.ana));
    try testing.expectEqual(@as(usize, 2), try app.world.relations.count(Equipped));
    try testing.expectEqual(@as(usize, 2), countEdges(app.world.relations.relatedFrom(Equipped, cast.ana)));

    // Moving `sword` to `bo` replaces its holder: the edge to `ana` goes, and the total stays at two.
    try testing.expect(try app.world.relations.connect(Equipped, cast.sword, cast.bo));
    try testing.expectEqual(@as(usize, 2), try app.world.relations.count(Equipped));
    try testing.expect(!(try app.world.relations.contains(Equipped, cast.sword, cast.ana)));
    try testing.expectEqual(@as(usize, 1), countEdges(app.world.relations.relatedFrom(Equipped, cast.ana)));

    var bo_items = app.world.relations.relatedFrom(Equipped, cast.bo);
    try testing.expectEqual(cast.sword.toU64(), bo_items.next().?.toU64());
    try testing.expect(bo_items.next() == null);
}

test "many-to-many: an entity joins several factions, and a duplicate join reports false" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const cast = try buildCast(&app);

    try joinFactions(&app, cast);
    try testing.expect(!(try app.world.relations.connect(Faction, cast.bo, cast.guild)));
    try testing.expectEqual(@as(usize, 3), try app.world.relations.count(Faction));

    // `guild` has two members; `ana` belongs to two factions.
    try testing.expectEqual(@as(usize, 2), countEdges(app.world.relations.relatedFrom(Faction, cast.guild)));
    try testing.expectEqual(@as(usize, 2), countEdges(app.world.relations.relatedTo(Faction, cast.ana)));
}

test "despawning a target detaches its edges and leaves the other end alive" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const cast = try buildCast(&app);
    try equipCast(&app, cast);
    try joinFactions(&app, cast);

    // `rebels` is the target of one Faction edge. Despawning it removes that edge and nothing else.
    try testing.expect(try app.world.despawn(cast.rebels));
    try testing.expectEqual(@as(usize, 2), try app.world.relations.count(Faction));
    try testing.expectEqual(@as(usize, 1), countEdges(app.world.relations.relatedTo(Faction, cast.ana)));
    try testing.expect(app.world.isAlive(cast.ana));
    try testing.expectEqual(@as(usize, 3), try app.world.relations.count(Equipped));
}

test "cloning a subtree remaps its internal relations and keeps its external ones" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const cast = try buildCast(&app);
    try equipCast(&app, cast);
    try joinFactions(&app, cast);

    var clone = try cloneSquad(&app, cast);
    defer clone.deinit(testing.allocator);

    // The subtree is the squad and its five members. `camp` and the factions are outside it, so they are not copied.
    try testing.expectEqual(@as(usize, 6), clone.remap.count());
    try testing.expect(clone.remap.get(cast.camp) == null);
    try testing.expect(clone.remap.get(cast.guild) == null);
    const squad2 = clone.remap.get(cast.squad).?;
    const ana2 = clone.remap.get(cast.ana).?;
    const bo2 = clone.remap.get(cast.bo).?;
    const sword2 = clone.remap.get(cast.sword).?;
    const shield2 = clone.remap.get(cast.shield).?;
    const spare2 = clone.remap.get(cast.spare_bow).?;
    try testing.expect(app.world.has(squad2, Label));

    // Internal relations point at the copies, never back at the source subtree.
    try testing.expect(try app.world.relations.contains(ChildOf, ana2, squad2));
    try testing.expect(try app.world.relations.contains(Equipped, sword2, bo2));
    try testing.expect(try app.world.relations.contains(Equipped, shield2, ana2));
    try testing.expect(!(try app.world.relations.contains(Equipped, sword2, cast.bo)));

    // External targets are kept under `.keep_external`: the copies still reach `camp`, `guild` and `rebels`.
    try testing.expect(try app.world.relations.contains(Equipped, spare2, cast.camp));
    try testing.expect(try app.world.relations.contains(Faction, ana2, cast.guild));
    try testing.expect(try app.world.relations.contains(Faction, ana2, cast.rebels));
    try testing.expect(try app.world.relations.contains(Faction, bo2, cast.guild));

    // The source entities keep their own edges, and each relation gained exactly the copied edges:
    // Equipped 3 + 3, Faction (ana: guild, rebels; bo: guild) 3 + 3, ChildOf 5 + 5.
    try testing.expect(try app.world.relations.contains(Equipped, cast.sword, cast.bo));
    try testing.expectEqual(@as(usize, 6), try app.world.relations.count(Equipped));
    try testing.expectEqual(@as(usize, 6), try app.world.relations.count(Faction));
    try testing.expectEqual(@as(usize, 10), try app.world.relations.count(ChildOf));
}

test "a stale handle is rejected by connect and by clone, and despawning a target detaches the clone's edges too" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const cast = try buildCast(&app);
    try equipCast(&app, cast);
    try joinFactions(&app, cast);

    var clone = try cloneSquad(&app, cast);
    defer clone.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 6), try app.world.relations.count(Equipped));

    // Despawning `camp` detaches both edges that point at it: the source's and the copy's.
    try testing.expect(try app.world.despawn(cast.camp));
    try testing.expectEqual(@as(usize, 4), try app.world.relations.count(Equipped));
    try testing.expect(!app.world.isAlive(cast.camp));

    // The stale handle is rejected by connect, and the rejected call changes nothing.
    try testing.expectError(error.InvalidEntity, app.world.relations.connect(Equipped, cast.sword, cast.camp));
    try testing.expectEqual(@as(usize, 4), try app.world.relations.count(Equipped));

    // A clone cannot start from a stale root either.
    try testing.expectError(error.InvalidEntity, app.world.cloneEntities(testing.allocator, .{
        .roots = &.{cast.camp},
        .external_refs = .keep_external,
    }));
}
