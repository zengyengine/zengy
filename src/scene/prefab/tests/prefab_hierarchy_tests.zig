//! Prefab hierarchy tests: instances link through the World's `ChildOf` relation, the scene hierarchy owner, and follow the
//! same cleanup, detach, clone and external-reference rules as a scene subtree.
//!
//! This root imports neither the TOML nor the JSON format, so it builds without the optional parser dependencies. The
//! authoring adapters only convert text into `Prefab`, and the link logic under test lives in `prefab.zig`.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const prefab = @import("prefab");
const scene = @import("scene");

const graph = scene.graph;
const EntityHandle = engine.EntityHandle;

const component_name = "game.Stats";
const no_handle_offsets: []const usize = &.{};

fn registerStats(types: *engine.TypeRegistry) !engine.ComponentSchema {
    return types.registerSchema("game", "Stats", 1, .blittable, &.{.{ .name = "hp", .field_type = .i32_t }});
}

fn addStats(pf: *prefab.Prefab, schema: engine.ComponentSchema, id: []const u8, parent: ?[]const u8, hp: i32) !void {
    try pf.addEntity(id, parent);
    var bytes: [4]u8 = undefined;
    try engine.TypeRegistry.setField(schema, &bytes, "hp", .{ .i32_t = hp });
    try pf.addComponent(id, schema, &bytes);
}

/// Authors root -> mid -> leaf plus side under root: three levels, four entities, three internal edges.
fn fillTree(pf: *prefab.Prefab, schema: engine.ComponentSchema) !void {
    try addStats(pf, schema, "root", null, 1);
    try addStats(pf, schema, "mid", "root", 2);
    try addStats(pf, schema, "leaf", "mid", 3);
    try addStats(pf, schema, "side", "root", 4);
}

fn hpOf(world: *engine.World, schema: engine.ComponentSchema, entity: EntityHandle) !i32 {
    const raw = world.getRaw(entity, engine.World.dynamicTypeId(component_name)).?;
    return (try engine.TypeRegistry.getField(schema, raw, "hp")).i32_t;
}

/// Asserts the ChildOf parent of `child`: `expected` null means the entity is a root with no edge.
fn expectParent(world: *const engine.World, child: EntityHandle, expected: ?EntityHandle) !void {
    const actual = graph.parentOf(world, child);
    if (expected) |parent| {
        try testing.expect(actual != null);
        try testing.expect(std.meta.eql(actual.?, parent));
    } else {
        try testing.expect(actual == null);
    }
}

/// Clone rule for the instance component: it holds no entity handle, so no offset needs remapping.
fn statsRules() [1]engine.entity_clone.ComponentRule {
    return .{.{ .type_id = engine.World.dynamicTypeId(component_name), .clone = .{ .copy = no_handle_offsets } }};
}

fn noLink(_: ?*anyopaque, _: *engine.World, _: EntityHandle, _: EntityHandle) anyerror!void {}

fn pumpRegion(
    streamer: *prefab.streaming.CellStreamer,
    world: *engine.World,
    id: u128,
    target: prefab.streaming.RegionState,
    max_entities: usize,
) !void {
    for (0..256) |_| {
        if (streamer.state(id).? == target) return;
        _ = try streamer.update(world, testing.io, .{ .max_entities = max_entities, .max_operations = 2_048, .max_work_ns = 0 });
    }
    return error.RegionPumpLimitExceeded;
}

test "a three-level prefab instantiates with ChildOf links equal to its hierarchy" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const schema = try registerStats(&types);
    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try fillTree(&pf, schema);

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var inst = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{});
    defer inst.deinit();

    const root = inst.find(&pf, "root").?;
    const mid = inst.find(&pf, "mid").?;
    const leaf = inst.find(&pf, "leaf").?;
    const side = inst.find(&pf, "side").?;
    try expectParent(&world, root, null);
    try expectParent(&world, mid, root);
    try expectParent(&world, leaf, mid);
    try expectParent(&world, side, root);
    try testing.expectEqual(@as(usize, 2), graph.childCount(&world, root));
    try testing.expectEqual(@as(usize, 1), graph.childCount(&world, mid));
    try testing.expectEqual(@as(usize, 0), graph.childCount(&world, leaf));
    // Exactly the tree's edges exist: none is missing and none is duplicated.
    try testing.expectEqual(@as(usize, 3), try world.relations.count(graph.ChildOf));
    try testing.expectEqual(@as(i32, 3), try hpOf(&world, schema, leaf));
}

test "two instances of one prefab are independent entities with their own links" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const schema = try registerStats(&types);
    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try fillTree(&pf, schema);

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var a = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{});
    defer a.deinit();
    var b = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{});
    defer b.deinit();

    for (a.handles) |ha| for (b.handles) |hb| try testing.expect(!std.meta.eql(ha, hb));
    try testing.expectEqual(@as(usize, 8), world.entity_count);
    try testing.expectEqual(@as(usize, 6), try world.relations.count(graph.ChildOf));

    // Every link stays inside its own instance.
    try expectParent(&world, b.find(&pf, "leaf").?, b.find(&pf, "mid").?);
    try expectParent(&world, b.find(&pf, "mid").?, b.find(&pf, "root").?);
    try expectParent(&world, a.find(&pf, "leaf").?, a.find(&pf, "mid").?);
    try expectParent(&world, a.find(&pf, "mid").?, a.find(&pf, "root").?);
    try testing.expectEqual(@as(usize, 2), graph.childCount(&world, a.find(&pf, "root").?));
    try testing.expectEqual(@as(usize, 2), graph.childCount(&world, b.find(&pf, "root").?));
}

test "despawning the middle of an instance detaches its children and leaves the other instance intact" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const schema = try registerStats(&types);
    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try fillTree(&pf, schema);

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var a = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{});
    defer a.deinit();
    var b = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{});
    defer b.deinit();
    const a_root = a.find(&pf, "root").?;
    const a_mid = a.find(&pf, "mid").?;
    const a_leaf = a.find(&pf, "leaf").?;
    const a_side = a.find(&pf, "side").?;

    // A raw despawn: the registry's detach observer removes the edges of the despawned node.
    try testing.expect(try world.despawn(a_mid));
    try expectParent(&world, a_leaf, null);
    try testing.expect(!try world.relations.contains(graph.ChildOf, a_leaf, a_mid));
    try expectParent(&world, a_side, a_root);
    try testing.expectEqual(@as(usize, 1), graph.childCount(&world, a_root));

    // Remaining edges: side -> root in A, and the three edges of B.
    try testing.expectEqual(@as(usize, 4), try world.relations.count(graph.ChildOf));
    try expectParent(&world, b.find(&pf, "mid").?, b.find(&pf, "root").?);
    try expectParent(&world, b.find(&pf, "leaf").?, b.find(&pf, "mid").?);
    try expectParent(&world, b.find(&pf, "side").?, b.find(&pf, "root").?);
    try testing.expectEqual(@as(usize, 2), graph.childCount(&world, b.find(&pf, "root").?));
}

test "cascade cleanup of an instance despawns its subtree and every edge it held" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const schema = try registerStats(&types);
    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try fillTree(&pf, schema);

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var a = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{});
    defer a.deinit();
    var b = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{});
    defer b.deinit();

    try graph.despawnNode(&world, a.find(&pf, "root").?, .cascade);
    for (a.handles) |h| try testing.expect(!world.isAlive(h));
    try testing.expectEqual(@as(usize, 4), world.entity_count);
    try testing.expectEqual(@as(usize, 3), try world.relations.count(graph.ChildOf));
    try expectParent(&world, b.find(&pf, "leaf").?, b.find(&pf, "mid").?);
}

test "cloning an instance remaps its internal links and leaves the source untouched" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const schema = try registerStats(&types);
    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try fillTree(&pf, schema);

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var inst = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{});
    defer inst.deinit();
    const root = inst.find(&pf, "root").?;
    const mid = inst.find(&pf, "mid").?;
    const leaf = inst.find(&pf, "leaf").?;
    const side = inst.find(&pf, "side").?;

    const rules = statsRules();
    const roots = [_]EntityHandle{root};
    var clone = try graph.cloneSubtree(&world, testing.allocator, &roots, .clear, &rules);
    defer clone.deinit(testing.allocator);
    const c_root = clone.remap.get(root).?;
    const c_mid = clone.remap.get(mid).?;
    const c_leaf = clone.remap.get(leaf).?;
    const c_side = clone.remap.get(side).?;

    // Every internal edge of the clone points at a clone, with the same shape as the source.
    try expectParent(&world, c_root, null);
    try expectParent(&world, c_mid, c_root);
    try expectParent(&world, c_leaf, c_mid);
    try expectParent(&world, c_side, c_root);
    try testing.expectEqual(@as(i32, 3), try hpOf(&world, schema, c_leaf));
    try testing.expectEqual(@as(usize, 8), world.entity_count);
    try testing.expectEqual(@as(usize, 6), try world.relations.count(graph.ChildOf));

    // The source is unchanged.
    try expectParent(&world, mid, root);
    try expectParent(&world, leaf, mid);
    try expectParent(&world, side, root);
}

test "a prefab root parented outside the prefab follows keep_external, clear, or error" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const schema = try registerStats(&types);
    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try fillTree(&pf, schema);

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const outside = try world.spawn();

    var kept = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{ .root_parent = outside, .external_refs = .keep_external });
    defer kept.deinit();
    try expectParent(&world, kept.find(&pf, "root").?, outside);
    try expectParent(&world, kept.find(&pf, "mid").?, kept.find(&pf, "root").?);

    var cleared = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{ .root_parent = outside, .external_refs = .clear });
    defer cleared.deinit();
    try expectParent(&world, cleared.find(&pf, "root").?, null);
    try expectParent(&world, cleared.find(&pf, "leaf").?, cleared.find(&pf, "mid").?);

    // `error` rejects the live external reference before anything is spawned.
    const before = world.entity_count;
    try testing.expectError(error.ExternalReference, prefab.instantiate(testing.allocator, &world, &types, &pf, .{
        .root_parent = outside,
        .external_refs = .@"error",
    }));
    try testing.expectEqual(before, world.entity_count);

    // A dead parent is rejected under keep_external and error, and ignored under clear.
    try testing.expect(try world.despawn(outside));
    const after_despawn = world.entity_count;
    try testing.expectError(error.InvalidEntity, prefab.instantiate(testing.allocator, &world, &types, &pf, .{
        .root_parent = outside,
        .external_refs = .keep_external,
    }));
    try testing.expectError(error.StaleExternalReference, prefab.instantiate(testing.allocator, &world, &types, &pf, .{
        .root_parent = outside,
        .external_refs = .@"error",
    }));
    try testing.expectEqual(after_despawn, world.entity_count);
    var dropped = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{ .root_parent = outside, .external_refs = .clear });
    defer dropped.deinit();
    try expectParent(&world, dropped.find(&pf, "root").?, null);
}

test "cloning an instance under an outside parent follows the same external policy" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const schema = try registerStats(&types);
    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try fillTree(&pf, schema);

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const outside = try world.spawn();
    var inst = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{ .root_parent = outside });
    defer inst.deinit();
    const root = inst.find(&pf, "root").?;
    const mid = inst.find(&pf, "mid").?;

    const rules = statsRules();
    const roots = [_]EntityHandle{root};
    var kept = try graph.cloneSubtree(&world, testing.allocator, &roots, .keep_external, &rules);
    defer kept.deinit(testing.allocator);
    try expectParent(&world, kept.remap.get(root).?, outside);
    try expectParent(&world, kept.remap.get(mid).?, kept.remap.get(root).?);

    const before = world.entity_count;
    try testing.expectError(error.ExternalReference, graph.cloneSubtree(&world, testing.allocator, &roots, .@"error", &rules));
    try testing.expectEqual(before, world.entity_count);

    var cleared = try graph.cloneSubtree(&world, testing.allocator, &roots, .clear, &rules);
    defer cleared.deinit(testing.allocator);
    try expectParent(&world, cleared.remap.get(root).?, null);
    try expectParent(&world, cleared.remap.get(mid).?, cleared.remap.get(root).?);
}

test "a custom link function replaces the hierarchy owner for that instance" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const schema = try registerStats(&types);
    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try fillTree(&pf, schema);

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var inst = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{ .link = noLink });
    defer inst.deinit();
    try testing.expect(!world.relations.isRegistered(graph.ChildOf));
    try expectParent(&world, inst.find(&pf, "leaf").?, null);
}

test "a streamed prefab instance links its hierarchy through ChildOf and unloads without dangling edges" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const schema = try registerStats(&types);
    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try fillTree(&pf, schema);

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const outside = try world.spawn();

    var streamer = prefab.streaming.CellStreamer.init(testing.allocator);
    defer streamer.deinit();
    try streamer.defineRegion(.{ .id = 5, .scene_uri = "scene://test/hierarchy" });
    const token = try streamer.requestRegion(5);
    var ticket = try streamer.preparationTicket(token);
    defer ticket.deinit();
    const plan = try prefab.prepare(testing.allocator, &types, &pf, .{});
    try testing.expect(try streamer.publishPrepared(token, plan, .{ .root_parent = outside }));

    try pumpRegion(&streamer, &world, 5, .active, 8);
    // Four entities and an outside parent: three internal edges plus the root's edge to the outside entity.
    try testing.expectEqual(@as(usize, 5), world.entity_count);
    try testing.expectEqual(@as(usize, 4), try world.relations.count(graph.ChildOf));

    try testing.expect(streamer.beginUnload(5));
    try pumpRegion(&streamer, &world, 5, .unloaded, 8);
    try testing.expectEqual(@as(usize, 1), world.entity_count);
    try testing.expectEqual(@as(usize, 0), try world.relations.count(graph.ChildOf));
    try testing.expect(world.isAlive(outside));
}
