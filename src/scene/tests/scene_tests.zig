//! 2D Scene & Transform Graph Tests (`src/scene/tests/scene_tests.zig`).
//!
//! Validates Phase 11 `official.scene`: parent-child `Transform2D` propagation
//! during `.post_update` and headless `SceneSnapshot` capture/restore across Worlds.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scene = @import("scene");

const authoring = scene.authoring;

test "Transform2D parent-child propagation and SceneSnapshot restore" {
    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();

    try app.registerModule(scene.module());

    const parent = try app.world.spawn();
    try app.world.set(parent, scene.Transform2D, .{ .x = 100, .y = 50 });

    const child = try app.world.spawn();
    try app.world.set(child, scene.Transform2D, .{ .x = 25, .y = -10 });
    try scene.graph.reparent(&app.world, child, parent, .{});

    try app.tick(1.0 / 60.0);

    const ct = app.world.getConst(child, scene.Transform2D).?;
    try testing.expectApproxEqAbs(@as(f32, 125.0), ct.world_x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 40.0), ct.world_y, 0.001);

    // Capture and restore into an independent World without editor dependencies.
    var snap = try scene.SceneSnapshot.capture(testing.allocator, &app.world);
    defer snap.deinit();
    try testing.expectEqual(@as(usize, 2), snap.records.items.len);

    var restored_world = engine.World.init(testing.allocator, .{ .index = 1, .generation = 1 });
    defer restored_world.deinit();
    const count = try snap.restore(&restored_world);
    try testing.expectEqual(@as(usize, 2), count);

    // Verify restored hierarchy & persistent GUIDs
    var rq = try restored_world.query(.{ .read = .{scene.Transform2D} });
    var found_parent_link = false;
    const parent_guid_orig = app.world.getGuid(parent).?;
    const child_guid_orig = app.world.getGuid(child).?;
    while (rq.next()) |row| {
        const g = restored_world.getGuid(row.entity).?;
        if (g == child_guid_orig) {
            const p_comp = scene.graph.parentView(&restored_world, row.entity).?;
            try testing.expectEqual(parent_guid_orig, restored_world.getGuid(p_comp.entity).?);
            found_parent_link = true;
        }
    }
    rq.deinit();
    try testing.expect(found_parent_link);
}

test "glTF scene metadata preserves stable IDs and rejects unsupported authoring schemas" {
    const extras =
        \\{"zengy":{"schema":"zengy.scene/1","stable_id":"village.front_door","role":"door-anchor","asset_uri":"project://village/doors.glb#Door"},"game":{"destination":"village.interior"}}
    ;
    var metadata = try authoring.parseNodeMetadata(testing.allocator, extras);
    defer metadata.deinit();
    try testing.expectEqualStrings("village.front_door", metadata.stable_id.?);
    try testing.expectEqualStrings("door-anchor", metadata.role.?);
    try testing.expectEqualStrings("project://village/doors.glb#Door", metadata.asset_uri.?);

    try testing.expectError(error.InvalidSceneMetadata, authoring.parseNodeMetadata(testing.allocator,
        \\{"zengy":{"schema":"zengy.scene/1"}}
    ));
    try testing.expectError(error.UnsupportedSceneMetadataSchema, authoring.parseNodeMetadata(testing.allocator,
        \\{"zengy":{"schema":"zengy.scene/2","stable_id":"village.front_door"}}
    ));
}

test "stable metadata validation reports missing and duplicate IDs with source indices" {
    const nodes = [_]authoring.MetadataNode{
        .{ .node_index = 3, .stable_id = "house.root", .requires_stable_id = true },
        .{ .node_index = 8, .stable_id = "house.root" },
        .{ .node_index = 11, .stable_id = null, .requires_stable_id = true },
    };
    var report = try authoring.validateMetadataNodes(testing.allocator, &nodes, false);
    defer report.deinit();
    try testing.expect(!report.isValid());
    try testing.expectEqual(@as(usize, 2), report.diagnostics.items.len);
    try testing.expectEqual(authoring.MetadataDiagnostic.Code.duplicate_stable_id, report.diagnostics.items[0].code);
    try testing.expectEqual(@as(?usize, 3), report.diagnostics.items[0].first_node_index);
    try testing.expectEqual(authoring.MetadataDiagnostic.Code.missing_stable_id, report.diagnostics.items[1].code);
}

test "editable scene document validates references, serializes, and round-trips placement transforms" {
    var placements = [_]authoring.ScenePlacement{
        .{
            .id = "village.house.blacksmith",
            .source_node_id = "village.blacksmith.root",
            .prefab_uri = "project://prefabs/house.prefab.json",
            .transform = .{ .translation = .{ 2, 0, -4 }, .rotation_euler_radians = .{ 0, 1.25, 0 }, .scale = .{ 1, 1, 1 } },
        },
        .{
            .id = "village.house.blacksmith.door",
            .parent_id = "village.house.blacksmith",
            .source_node_id = "village.blacksmith.front_door",
            .asset_uri = "project://village/blacksmith.glb#Scene0",
        },
    };
    const dependencies = [_][]const u8{
        "project://materials/village.mat",
        "project://collision/village.phys",
    };
    const document = authoring.SceneDocument{
        .source_uri = "project://village/blacksmith.glb#Scene0",
        .asset_dependencies = &dependencies,
        .placements = &placements,
    };
    const encoded = try authoring.encodeSceneDocument(testing.allocator, &document);
    defer testing.allocator.free(encoded);
    var parsed = try authoring.parseSceneDocument(testing.allocator, encoded);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 2), parsed.value.placements.len);
    try testing.expectEqualStrings("village.blacksmith.front_door", parsed.value.placements[1].source_node_id.?);
    try testing.expectApproxEqAbs(@as(f32, 1.25), parsed.value.placements[0].transform.rotation_euler_radians[1], 1e-6);

    placements[0].parent_id = "village.house.blacksmith.door";
    placements[1].parent_id = "village.house.blacksmith";
    try testing.expectError(error.ParentCycle, authoring.validateSceneDocument(testing.allocator, &document));
}

test "scene document normalisation fills defaults and keeps every stable placement ID" {
    // Authored text omits the format tag and every default transform; normalising must add them without touching IDs.
    const authored =
        \\{"source_uri":"project://village/blacksmith.glb#Scene0",
        \\ "placements":[
        \\   {"id":"village.house.blacksmith","source_node_id":"village.blacksmith.root","prefab_uri":"project://prefabs/house.prefab.json"},
        \\   {"id":"village.house.blacksmith.door","parent_id":"village.house.blacksmith","asset_uri":"project://village/blacksmith.glb#Scene0"}]}
    ;
    var first = try authoring.parseSceneDocument(testing.allocator, authored);
    defer first.deinit();
    try testing.expectEqualStrings(authoring.scene_document_format, first.value.format);
    try testing.expectEqual(@as(f32, 1), first.value.placements[0].transform.scale[0]);

    const canonical = try authoring.encodeSceneDocument(testing.allocator, &first.value);
    defer testing.allocator.free(canonical);
    var second = try authoring.parseSceneDocument(testing.allocator, canonical);
    defer second.deinit();

    try testing.expectEqual(first.value.placements.len, second.value.placements.len);
    for (first.value.placements, second.value.placements) |before, after| {
        try testing.expectEqualStrings(before.id, after.id);
        if (before.parent_id) |parent| try testing.expectEqualStrings(parent, after.parent_id.?) else try testing.expect(after.parent_id == null);
        if (before.source_node_id) |source| try testing.expectEqualStrings(source, after.source_node_id.?) else try testing.expect(after.source_node_id == null);
    }
    try testing.expectEqualStrings("project://prefabs/house.prefab.json", second.value.placements[0].prefab_uri.?);

    // Normalised output is a fixed point: encoding it again yields the same bytes.
    const again = try authoring.encodeSceneDocument(testing.allocator, &second.value);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(canonical, again);
}

test "scene document asset resolver reports missing prefab and collision dependencies" {
    const ResolverState = struct {
        uris: []const []const u8,

        fn contains(context: ?*anyopaque, uri: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            for (self.uris) |candidate| if (std.mem.eql(u8, candidate, uri)) return true;
            return false;
        }
    };
    var placements = [_]authoring.ScenePlacement{
        .{ .id = "house", .prefab_uri = "project://prefabs/house.prefab.json" },
    };
    const dependencies = [_][]const u8{"project://collision/house.phys"};
    const document = authoring.SceneDocument{
        .source_uri = "project://scenes/village.glb",
        .asset_dependencies = &dependencies,
        .placements = &placements,
    };
    var state = ResolverState{ .uris = &.{
        "project://scenes/village.glb",
        "project://prefabs/house.prefab.json",
    } };
    try testing.expectError(error.MissingAssetDependency, authoring.validateAssetReferences(&document, .{
        .context = &state,
        .contains = ResolverState.contains,
    }));
    state.uris = &.{
        "project://scenes/village.glb",
        "project://prefabs/house.prefab.json",
        "project://collision/house.phys",
    };
    try authoring.validateAssetReferences(&document, .{ .context = &state, .contains = ResolverState.contains });
}

const PlacementTestState = struct {
    spawned: usize = 0,
    despawned: usize = 0,
    fail_parent_link: bool = false,
    parent_links: std.AutoHashMap(u64, u64),

    fn contains(_: ?*anyopaque, _: []const u8) bool {
        return true;
    }

    fn spawn(context: ?*anyopaque, world: *engine.World, _: *const authoring.ScenePlacement) anyerror!engine.EntityHandle {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        const entity = try world.spawn();
        self.spawned += 1;
        return entity;
    }

    fn setParent(context: ?*anyopaque, _: *engine.World, child: engine.EntityHandle, parent: engine.EntityHandle) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (self.fail_parent_link) return error.ParentLinkRejected;
        try self.parent_links.put(child.toU64(), parent.toU64());
    }

    fn despawn(context: ?*anyopaque, world: *engine.World, entity: engine.EntityHandle) void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        _ = world.despawn(entity) catch unreachable;
        self.despawned += 1;
    }
};

test "scene document batch placement supports forward parents and owns spawned entities" {
    var world = engine.World.init(testing.allocator, .{ .index = 3, .generation = 1 });
    defer world.deinit();
    var placements = [_]authoring.ScenePlacement{
        .{ .id = "village.house.front_door", .parent_id = "village.house", .source_node_id = "house.door" },
        .{ .id = "village.house", .prefab_uri = "project://prefabs/house.prefab.json" },
    };
    const document = authoring.SceneDocument{ .source_uri = "project://scenes/village.json", .placements = &placements };
    var state = PlacementTestState{ .parent_links = std.AutoHashMap(u64, u64).init(testing.allocator) };
    defer state.parent_links.deinit();
    var batch = try authoring.instantiateDocument(testing.allocator, &world, &document, .{
        .context = &state,
        .contains = PlacementTestState.contains,
    }, .{
        .context = &state,
        .spawn = PlacementTestState.spawn,
        .set_parent = PlacementTestState.setParent,
        .despawn = PlacementTestState.despawn,
    });
    const door = batch.find("village.house.front_door").?;
    const house = batch.find("village.house").?;
    try testing.expectEqual(house.toU64(), state.parent_links.get(door.toU64()).?);
    try testing.expect(world.isAlive(door) and world.isAlive(house));
    batch.deinit();
    try testing.expect(!world.isAlive(door) and !world.isAlive(house));
    try testing.expectEqual(@as(usize, 2), state.despawned);
}

test "scene document batch placement rolls back entities when hierarchy linking fails" {
    var world = engine.World.init(testing.allocator, .{ .index = 4, .generation = 1 });
    defer world.deinit();
    var placements = [_]authoring.ScenePlacement{
        .{ .id = "child", .parent_id = "parent", .source_node_id = "scene.child" },
        .{ .id = "parent", .asset_uri = "project://assets/parent.glb" },
    };
    const document = authoring.SceneDocument{ .source_uri = "project://scenes/test.json", .placements = &placements };
    var state = PlacementTestState{
        .fail_parent_link = true,
        .parent_links = std.AutoHashMap(u64, u64).init(testing.allocator),
    };
    defer state.parent_links.deinit();
    try testing.expectError(error.ParentLinkRejected, authoring.instantiateDocument(testing.allocator, &world, &document, .{
        .context = &state,
        .contains = PlacementTestState.contains,
    }, .{
        .context = &state,
        .spawn = PlacementTestState.spawn,
        .set_parent = PlacementTestState.setParent,
        .despawn = PlacementTestState.despawn,
    }));
    try testing.expectEqual(@as(usize, 2), state.spawned);
    try testing.expectEqual(@as(usize, 2), state.despawned);
}

test "scene reimport reports renamed, reidentified, deleted overridden, and added nodes" {
    const previous = [_]authoring.SourceNode{
        .{ .stable_id = "house.door", .name = "Door" },
        .{ .stable_id = "tree.old", .name = "Oak" },
        .{ .stable_id = "marker.spawn", .name = "Spawn" },
    };
    const current = [_]authoring.SourceNode{
        .{ .stable_id = "house.door", .name = "Front Door" },
        .{ .stable_id = "tree.reidentified", .name = "Oak" },
        .{ .stable_id = "tree.birch", .name = "Birch" },
    };
    var placements = [_]authoring.ScenePlacement{
        .{ .id = "door.placed", .source_node_id = "house.door", .asset_uri = "project://village/doors.glb" },
        .{ .id = "oak.override", .source_node_id = "tree.old", .asset_uri = "project://village/trees.glb" },
        .{ .id = "spawn.override", .source_node_id = "marker.spawn", .prefab_uri = "project://prefabs/spawn.prefab.json" },
    };
    const document = authoring.SceneDocument{ .source_uri = "project://village.glb", .placements = &placements };
    var report = try authoring.diffSourceNodes(testing.allocator, &previous, &current, &document);
    defer report.deinit();

    var renamed = false;
    var reidentified = false;
    var deleted_override = false;
    var added = false;
    for (report.issues.items) |issue| switch (issue.kind) {
        .renamed => renamed = std.mem.eql(u8, issue.stable_id, "house.door"),
        .stable_id_changed => reidentified = std.mem.eql(u8, issue.stable_id, "tree.old") and
            std.mem.eql(u8, issue.replacement_stable_id.?, "tree.reidentified") and issue.has_placement_override,
        .deleted_node_has_override => deleted_override = std.mem.eql(u8, issue.stable_id, "marker.spawn"),
        .added => added = std.mem.eql(u8, issue.stable_id, "tree.birch"),
        .removed => {},
    };
    try testing.expect(renamed and reidentified and deleted_override and added);
    try testing.expectEqualStrings("tree.old", placements[1].source_node_id.?);
}

test "placement transform history applies undo redo and discards an abandoned redo branch" {
    var placements = [_]authoring.ScenePlacement{
        .{ .id = "tree.001", .source_node_id = "village.tree.001", .asset_uri = "project://village/tree.glb" },
    };
    var document = authoring.SceneDocument{ .source_uri = "project://village.glb", .placements = &placements };
    var history = authoring.TransformHistory.init(testing.allocator);
    defer history.deinit();

    const first = authoring.PlacementTransform{ .translation = .{ 4, 0, 2 } };
    try testing.expect(try history.setTransform(&document, "tree.001", first));
    try testing.expectEqual(first, placements[0].transform);
    try testing.expect(try history.undo(&document));
    try testing.expectEqual(authoring.PlacementTransform{}, placements[0].transform);
    try testing.expect(try history.redo(&document));
    try testing.expectEqual(first, placements[0].transform);
    try testing.expect(try history.undo(&document));

    const branch = authoring.PlacementTransform{ .translation = .{ -3, 0, 7 } };
    try testing.expect(try history.setTransform(&document, "tree.001", branch));
    try testing.expect(!(try history.redo(&document)));
    try testing.expectEqual(branch, placements[0].transform);
}

test "Transform2D propagates parent rotation + scale and breaks Parent cycles safely" {
    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();

    try app.registerModule(scene.module());

    // Parent at (10, 0) rotated +90 deg with scale 2x
    const p = try app.world.spawn();
    try app.world.set(p, scene.Transform2D, .{
        .x = 10,
        .y = 0,
        .rotation_rad = std.math.pi / 2.0,
        .scale_x = 2.0,
        .scale_y = 2.0,
    });
    // Child at local (5, 0) -> scaled (10, 0) -> rotated 90 deg (0, 10) -> world (10, 10)
    const c = try app.world.spawn();
    try app.world.set(c, scene.Transform2D, .{ .x = 5, .y = 0 });
    try scene.graph.reparent(&app.world, c, p, .{});

    // A is a child of B; the reverse link would close a cycle and is rejected, so B stays a root.
    const a = try app.world.spawn();
    const b = try app.world.spawn();
    try app.world.set(a, scene.Transform2D, .{ .x = 3, .y = 4 });
    try app.world.set(b, scene.Transform2D, .{ .x = 7, .y = 8 });
    try scene.graph.reparent(&app.world, a, b, .{});
    try testing.expectError(error.HierarchyCycle, scene.graph.reparent(&app.world, b, a, .{}));

    try app.tick(1.0 / 60.0);

    const ct = app.world.getConst(c, scene.Transform2D).?;
    try testing.expectApproxEqAbs(@as(f32, 10.0), ct.world_x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 10.0), ct.world_y, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 2.0), ct.world_scale_x, 0.001);

    // World of A = world of B (7, 8) plus its local (3, 4).
    const at = app.world.getConst(a, scene.Transform2D).?;
    try testing.expectApproxEqAbs(@as(f32, 10.0), at.world_x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 12.0), at.world_y, 0.001);
}

test "Transform2D propagation resolves deep chains once and rejects cycle links" {
    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();
    try app.registerModule(scene.module());

    var prev = try app.world.spawn();
    try app.world.set(prev, scene.Transform2D, .{ .x = 1 });
    const depth = 3000;
    for (1..depth) |_| {
        const e = try app.world.spawn();
        try app.world.set(e, scene.Transform2D, .{ .x = 1 });
        try scene.graph.reparent(&app.world, e, prev, .{});
        prev = e;
    }

    // A is a child of B; the reverse link is a cycle and is rejected. C hangs off A.
    const a = try app.world.spawn();
    const b = try app.world.spawn();
    const c = try app.world.spawn();
    try app.world.set(a, scene.Transform2D, .{ .x = 10 });
    try app.world.set(b, scene.Transform2D, .{ .x = 20 });
    try app.world.set(c, scene.Transform2D, .{ .x = 30 });
    try scene.graph.reparent(&app.world, a, b, .{});
    try testing.expectError(error.HierarchyCycle, scene.graph.reparent(&app.world, b, a, .{}));
    try scene.graph.reparent(&app.world, c, a, .{});

    try app.tick(1.0 / 60.0);

    try testing.expectApproxEqAbs(@as(f32, depth), app.world.getConst(prev, scene.Transform2D).?.world_x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 30), app.world.getConst(a, scene.Transform2D).?.world_x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 20), app.world.getConst(b, scene.Transform2D).?.world_x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 60), app.world.getConst(c, scene.Transform2D).?.world_x, 0.001);
}

const graph = scene.graph;

fn spawnNode(world: *engine.World, x: f32) !engine.EntityHandle {
    const e = try world.spawn();
    try world.set(e, scene.Transform2D, .{ .x = x });
    return e;
}

test "SceneGraph reparent maintains child lists, rejects cycles, and preserves world transform" {
    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();
    try app.registerModule(scene.module());
    const w = &app.world;

    const root = try spawnNode(w, 100);
    const a = try spawnNode(w, 1);
    const b = try spawnNode(w, 2);
    const c = try spawnNode(w, 3);
    try graph.reparent(w, a, root, .{});
    try graph.reparent(w, b, root, .{});
    try graph.reparent(w, c, a, .{});
    try testing.expectEqual(@as(usize, 2), graph.childCount(w, root));
    try testing.expectEqual(@as(usize, 1), graph.childCount(w, a));

    try testing.expectError(error.HierarchyCycle, graph.reparent(w, root, c, .{}));
    try testing.expectError(error.HierarchyCycle, graph.reparent(w, a, a, .{}));
    try testing.expectEqual(@as(usize, 2), graph.childCount(w, root));

    // Head removal and middle removal keep the list consistent.
    try graph.reparent(w, b, null, .{});
    try testing.expectEqual(@as(usize, 1), graph.childCount(w, root));
    try testing.expect(graph.parentOf(w, b) == null);

    // preserve_world: c has world x = 100+1+3 = 104; moving it under b (root at x=2) keeps 104.
    try app.tick(1.0 / 60.0);
    try testing.expectApproxEqAbs(@as(f32, 104), w.getConst(c, scene.Transform2D).?.world_x, 0.001);
    try graph.reparent(w, c, b, .{ .preserve_world = true });
    try testing.expectApproxEqAbs(@as(f32, 102), w.getConst(c, scene.Transform2D).?.x, 0.001);
    try testing.expectEqual(@as(usize, 0), graph.childCount(w, a));
    try testing.expectEqual(@as(usize, 1), graph.childCount(w, b));
}

test "SceneGraph despawn policies" {
    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();
    try app.registerModule(scene.module());
    const w = &app.world;

    const root = try spawnNode(w, 10);
    const mid = try spawnNode(w, 5);
    const leaf1 = try spawnNode(w, 1);
    const leaf2 = try spawnNode(w, 2);
    try graph.reparent(w, mid, root, .{});
    try graph.reparent(w, leaf1, mid, .{});
    try graph.reparent(w, leaf2, mid, .{});
    try app.tick(1.0 / 60.0);

    try graph.despawnNode(w, mid, .reparent_to_parent);
    try testing.expect(!w.isAlive(mid));
    try testing.expectEqual(@as(usize, 2), graph.childCount(w, root));
    try testing.expectEqual(root, graph.parentOf(w, leaf1).?);
    // world x preserved: 10 + 5 + 1
    try testing.expectApproxEqAbs(@as(f32, 16), w.getConst(leaf1, scene.Transform2D).?.x + 10, 0.001);

    try graph.despawnNode(w, root, .orphan);
    try testing.expect(graph.parentOf(w, leaf1) == null);
    try testing.expect(w.isAlive(leaf1));

    const p = try spawnNode(w, 0);
    const k1 = try spawnNode(w, 0);
    const k2 = try spawnNode(w, 0);
    const gk = try spawnNode(w, 0);
    try graph.reparent(w, k1, p, .{});
    try graph.reparent(w, k2, p, .{});
    try graph.reparent(w, gk, k1, .{});
    try graph.despawnNode(w, p, .cascade);
    for ([_]engine.EntityHandle{ p, k1, k2, gk }) |e| try testing.expect(!w.isAlive(e));
    try testing.expect(w.isAlive(leaf1));
}

test "SceneGraph raw World.despawn of a middle node leaves its children without a parent link" {
    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();
    try app.registerModule(scene.module());
    const w = &app.world;

    // root -> mid -> {leaf1, leaf2}. The middle node is despawned with the raw World API, not the graph API.
    const root = try spawnNode(w, 0);
    const mid = try spawnNode(w, 0);
    const leaf1 = try spawnNode(w, 0);
    const leaf2 = try spawnNode(w, 0);
    try graph.reparent(w, mid, root, .{});
    try graph.reparent(w, leaf1, mid, .{});
    try graph.reparent(w, leaf2, mid, .{});
    try testing.expectEqual(@as(usize, 3), try w.relations.count(graph.ChildOf));

    try testing.expect(try w.despawn(mid));

    // The children are alive roots with no parent link, and no relation edge still names the despawned node.
    for ([_]engine.EntityHandle{ leaf1, leaf2 }) |leaf| {
        try testing.expect(w.isAlive(leaf));
        try testing.expect(graph.parentOf(w, leaf) == null);
        try testing.expect(graph.parentView(w, leaf) == null);
        try testing.expect(!(try w.relations.contains(graph.ChildOf, leaf, mid)));
    }
    try testing.expectEqual(@as(usize, 0), graph.childCount(w, root));
    try testing.expectEqual(@as(usize, 0), try w.relations.count(graph.ChildOf));

    // The surviving children can be attached again through the graph API.
    try graph.reparent(w, leaf1, root, .{});
    try testing.expectEqual(@as(usize, 1), graph.childCount(w, root));
    try testing.expectEqual(root, graph.parentOf(w, leaf1).?);
}

const inc = scene.incremental;

var inc_changed_globals: u32 = 0;
fn observeGlobals(ctx: *engine.SystemContext) !void {
    inc_changed_globals = 0;
    var q = try ctx.query(.{ .read = .{inc.GlobalTransform2D}, .changed = .{inc.GlobalTransform2D} });
    defer q.deinit();
    while (q.next()) |_| inc_changed_globals += 1;
}

fn spawnLocal(w: *engine.World, x: f32, y: f32) !engine.EntityHandle {
    const e = try w.spawn();
    try w.set(e, inc.LocalTransform2D, .{ .x = x, .y = y });
    return e;
}

test "incremental 2D propagation matches TRS composition" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    const w = &app.world;

    const root = try w.spawn();
    try w.set(root, inc.LocalTransform2D, .{ .x = 100, .y = 0, .rotation_rad = std.math.pi / 2.0, .scale_x = 2, .scale_y = 2 });
    const child = try spawnLocal(w, 10, 0);
    try scene.graph.reparent(w, child, root, .{});
    try app.tick(1.0 / 60.0);

    const g = w.getConst(child, inc.GlobalTransform2D).?;
    // R(90deg) * S(2) * (10, 0) = (0, 20); plus root translation (100, 0).
    try testing.expectApproxEqAbs(@as(f32, 100), g.tx, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 20), g.ty, 0.001);
}

test "incremental transform propagation remains safe with parallel scheduler enabled" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
    defer threaded.deinit();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    app.scheduler.setParallel(threaded.io());

    const root = try spawnLocal(&app.world, 4, 2);
    const child = try spawnLocal(&app.world, 3, 1);
    try scene.graph.reparent(&app.world, child, root, .{});
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(f32, 7), app.world.getConst(child, inc.GlobalTransform2D).?.tx);
    try testing.expectEqual(@as(f32, 3), app.world.getConst(child, inc.GlobalTransform2D).?.ty);
}

test "incremental propagation touches only dirty subtrees" {
    inc_changed_globals = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.world.enableChangeTracking(inc.GlobalTransform2D);
    try app.addSystem(.{ .name = "test.observe_globals", .stage = .post_update, .run = observeGlobals, .after = &.{"scene.propagate_local_2d"} });
    const w = &app.world;

    // root -> a -> b, and s -> t (independent subtree)
    const root = try spawnLocal(w, 1, 0);
    const a = try spawnLocal(w, 1, 0);
    const b = try spawnLocal(w, 1, 0);
    const s = try spawnLocal(w, 50, 0);
    const t = try spawnLocal(w, 1, 0);
    try scene.graph.reparent(w, a, root, .{});
    try scene.graph.reparent(w, b, a, .{});
    try scene.graph.reparent(w, t, s, .{});

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 5), inc_changed_globals); // everything computed once
    try testing.expectApproxEqAbs(@as(f32, 3), w.getConst(b, inc.GlobalTransform2D).?.tx, 0.001);

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 0), inc_changed_globals); // idle frame: no transform work at all

    w.get(a, inc.LocalTransform2D).?.x = 10; // moves a and its child b only
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), inc_changed_globals);
    try testing.expectApproxEqAbs(@as(f32, 12), w.getConst(b, inc.GlobalTransform2D).?.tx, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 51), w.getConst(t, inc.GlobalTransform2D).?.tx, 0.001); // untouched

    w.get(root, inc.LocalTransform2D).?.x = 2; // whole chain root, a, b
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 3), inc_changed_globals);

    // Rewriting an identical local value recomputes but publishes no global change.
    try w.set(root, inc.LocalTransform2D, .{ .x = 2 });
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 0), inc_changed_globals);

    // Reparenting b under s (Parent changed) moves only b.
    try scene.graph.reparent(w, b, s, .{});
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), inc_changed_globals);
    try testing.expectApproxEqAbs(@as(f32, 51), w.getConst(b, inc.GlobalTransform2D).?.tx, 0.001);

    // Detaching t makes it a root: its global drops the parent's offset.
    try scene.graph.reparent(w, t, null, .{});
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), inc_changed_globals);
    try testing.expectApproxEqAbs(@as(f32, 1), w.getConst(t, inc.GlobalTransform2D).?.tx, 0.001);
}

test "incremental propagation finds dirty ancestors across clean intermediate nodes" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    const w = &app.world;

    // Insert the leaf first so it is visited before the dirty root in dense component order.
    const leaf = try spawnLocal(w, 1, 0);
    const root = try spawnLocal(w, 10, 0);
    const middle = try spawnLocal(w, 2, 0);
    try scene.graph.reparent(w, middle, root, .{});
    try scene.graph.reparent(w, leaf, middle, .{});
    try app.tick(1.0 / 60.0);
    try testing.expectApproxEqAbs(@as(f32, 13), w.getConst(leaf, inc.GlobalTransform2D).?.tx, 0.001);

    w.get(root, inc.LocalTransform2D).?.x = 20;
    w.get(leaf, inc.LocalTransform2D).?.x = 5;
    try app.tick(1.0 / 60.0);
    try testing.expectApproxEqAbs(@as(f32, 27), w.getConst(leaf, inc.GlobalTransform2D).?.tx, 0.001);
}

test "reparent preserve_world works with Local/Global transforms" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    const w = &app.world;
    const parent = try spawnLocal(w, 100, 0);
    const child = try spawnLocal(w, 110, 0);
    try app.tick(1.0 / 60.0);
    try scene.graph.reparent(w, child, parent, .{ .preserve_world = true });
    try testing.expectApproxEqAbs(@as(f32, 10), w.getConst(child, inc.LocalTransform2D).?.x, 0.001);
    try app.tick(1.0 / 60.0);
    try testing.expectApproxEqAbs(@as(f32, 110), w.getConst(child, inc.GlobalTransform2D).?.tx, 0.001);
}

test "3D propagation composes translation, quaternion rotation, and scale" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    const w = &app.world;
    const h = @sqrt(0.5);
    const parent = try w.spawn();
    try w.set(parent, inc.LocalTransform3D, .{ .translation = .{ 1, 2, 3 }, .rotation = .{ 0, 0, h, h }, .scale = .{ 2, 2, 2 } });
    const child = try w.spawn();
    try w.set(child, inc.LocalTransform3D, .{ .translation = .{ 1, 0, 0 } });
    try scene.graph.reparent(w, child, parent, .{});
    try app.tick(1.0 / 60.0);

    const g = w.getConst(child, inc.GlobalTransform3D).?;
    // Rz(90deg) * S(2) * (1,0,0) = (0,2,0); plus parent translation.
    try testing.expectApproxEqAbs(@as(f32, 1), g.m[12], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 4), g.m[13], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 3), g.m[14], 0.001);
    // Child basis X axis is rotated and scaled: (0, 2, 0).
    try testing.expectApproxEqAbs(@as(f32, 0), g.m[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 2), g.m[1], 0.001);
}

/// Child-of edges with one parent per child: the relation twin of the scene `Parent` links.
const ChildOf = struct {
    pub const relationship = .{ .source = .one, .allow_cycles = false };
};

/// Clone rule of the scene components used by the subtree tests: Transform2D is plain data.
const transform_rules = [_]engine.ComponentRule{engine.entity_clone.rule(scene.Transform2D, .{ .copy = &.{} })};

/// Checks that `node` has exactly the children in `expected`, in list order, and that each one points back at `node`.
fn expectChildren(w: *const engine.World, node: engine.EntityHandle, expected: []const engine.EntityHandle) !void {
    var it = graph.children(w, node);
    for (expected) |child| {
        const got = it.next() orelse return error.TestExpectedChild;
        try testing.expectEqual(child.toU64(), got.toU64());
        try testing.expectEqual(node.toU64(), graph.parentOf(w, got).?.toU64());
    }
    try testing.expect(it.next() == null);
}

test "scene subtree clone remaps internal parent links and keeps external ones like ChildOf edges" {
    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerRelationship(ChildOf);
    const w = &app.world;

    // Scene chain: outside <- s_root <- s_child <- s_gc, plus s_side under s_root, listed before s_child.
    const outside = try spawnNode(w, 500);
    const s_root = try spawnNode(w, 1);
    const s_child = try spawnNode(w, 2);
    const s_gc = try spawnNode(w, 3);
    const s_side = try spawnNode(w, 4);
    try graph.reparent(w, s_root, outside, .{});
    try graph.reparent(w, s_child, s_root, .{});
    try graph.reparent(w, s_gc, s_child, .{});
    try graph.reparent(w, s_side, s_root, .{});

    // Relation chain with the same shape, on the same outside entity.
    const r_root = try w.spawn();
    const r_child = try w.spawn();
    const r_gc = try w.spawn();
    _ = try app.world.relations.connect(ChildOf, r_root, outside);
    _ = try app.world.relations.connect(ChildOf, r_child, r_root);
    _ = try app.world.relations.connect(ChildOf, r_gc, r_child);

    var scene_clone = try graph.cloneSubtree(w, testing.allocator, &.{s_root}, .keep_external, &transform_rules);
    defer scene_clone.deinit(testing.allocator);
    var relation_clone = try w.cloneEntities(testing.allocator, .{
        .roots = &.{r_root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.world.relations),
        .external_refs = .keep_external,
        .relations = &app.world.relations,
    });
    defer relation_clone.deinit(testing.allocator);

    const c_root = scene_clone.remap.get(s_root).?;
    const c_child = scene_clone.remap.get(s_child).?;
    const c_gc = scene_clone.remap.get(s_gc).?;
    const c_side = scene_clone.remap.get(s_side).?;
    try testing.expect(c_root.toU64() != s_root.toU64());

    // Internal links point at the clones; the external link is kept, and the outside entity gains the clone root.
    try testing.expectEqual(outside.toU64(), graph.parentOf(w, c_root).?.toU64());
    // Child order is the edge attach order, so the clone lists its children in the source's order.
    try expectChildren(w, s_root, &.{ s_child, s_side });
    try expectChildren(w, c_root, &.{ c_child, c_side });
    try expectChildren(w, c_child, &.{c_gc});
    try expectChildren(w, outside, &.{ s_root, c_root });

    const q_root = relation_clone.remap.get(r_root).?;
    const q_child = relation_clone.remap.get(r_child).?;
    const q_gc = relation_clone.remap.get(r_gc).?;
    try testing.expect(try app.world.relations.contains(ChildOf, q_root, outside));
    try testing.expect(try app.world.relations.contains(ChildOf, q_child, q_root));
    try testing.expect(try app.world.relations.contains(ChildOf, q_gc, q_child));

    // The source subtree is unchanged.
    try expectChildren(w, s_root, &.{ s_child, s_side });
    try expectChildren(w, s_child, &.{s_gc});
    try testing.expectEqual(outside.toU64(), graph.parentOf(w, s_root).?.toU64());
}

test "scene subtree clone under clear makes the clone root a root, and under error fails without spawning" {
    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerRelationship(ChildOf);
    const w = &app.world;

    const outside = try spawnNode(w, 500);
    const s_root = try spawnNode(w, 1);
    const s_child = try spawnNode(w, 2);
    try graph.reparent(w, s_root, outside, .{});
    try graph.reparent(w, s_child, s_root, .{});
    const r_root = try w.spawn();
    const r_child = try w.spawn();
    _ = try app.world.relations.connect(ChildOf, r_root, outside);
    _ = try app.world.relations.connect(ChildOf, r_child, r_root);

    var scene_clone = try graph.cloneSubtree(w, testing.allocator, &.{s_root}, .clear, &transform_rules);
    defer scene_clone.deinit(testing.allocator);
    var relation_clone = try w.cloneEntities(testing.allocator, .{
        .roots = &.{r_root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.world.relations),
        .external_refs = .clear,
        .relations = &app.world.relations,
    });
    defer relation_clone.deinit(testing.allocator);

    const c_root = scene_clone.remap.get(s_root).?;
    try testing.expect(graph.parentOf(w, c_root) == null);
    try expectChildren(w, c_root, &.{scene_clone.remap.get(s_child).?});
    try expectChildren(w, outside, &.{s_root});
    const q_root = relation_clone.remap.get(r_root).?;
    try testing.expect(!(try app.world.relations.contains(ChildOf, q_root, outside)));

    // Under `error` both clones fail, and neither creates an entity or an edge.
    const before = w.entity_count;
    const edges_before = try app.world.relations.count(ChildOf);
    try testing.expectError(error.ExternalReference, graph.cloneSubtree(w, testing.allocator, &.{s_root}, .@"error", &transform_rules));
    try testing.expectError(error.ExternalReference, w.cloneEntities(testing.allocator, .{
        .roots = &.{r_root},
        .include_descendants = true,
        .hierarchy = try engine.entity_clone.childrenOf(ChildOf, &app.world.relations),
        .external_refs = .@"error",
        .relations = &app.world.relations,
    }));
    try testing.expectEqual(before, w.entity_count);
    try testing.expectEqual(edges_before, try app.world.relations.count(ChildOf));
    try expectChildren(w, outside, &.{s_root});
}

test "scene despawn of a middle node leaves no dangling child link, as relation detach does" {
    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerRelationship(ChildOf);
    const w = &app.world;

    const root = try spawnNode(w, 10);
    const mid = try spawnNode(w, 5);
    const leaf = try spawnNode(w, 1);
    const sibling = try spawnNode(w, 2);
    try graph.reparent(w, mid, root, .{});
    try graph.reparent(w, leaf, mid, .{});
    try graph.reparent(w, sibling, root, .{});

    const r_root = try w.spawn();
    const r_mid = try w.spawn();
    const r_leaf = try w.spawn();
    const r_sibling = try w.spawn();
    _ = try app.world.relations.connect(ChildOf, r_mid, r_root);
    _ = try app.world.relations.connect(ChildOf, r_leaf, r_mid);
    _ = try app.world.relations.connect(ChildOf, r_sibling, r_root);

    // The scene detaches the children of a despawned node, as the relation's `.detach` policy removes its edges.
    try graph.despawnNode(w, mid, .orphan);
    try testing.expect(!w.isAlive(mid));
    try testing.expect(graph.parentOf(w, leaf) == null);
    try expectChildren(w, root, &.{sibling});
    try expectChildren(w, leaf, &.{});

    // The relation registry removes the same edges when the node is despawned by the World.
    try testing.expect(try w.despawn(r_mid));
    try testing.expect(try app.world.relations.contains(ChildOf, r_sibling, r_root));
    var from_leaf = app.world.relations.relatedTo(ChildOf, r_leaf);
    try testing.expect(from_leaf.next() == null);
    try testing.expectEqual(@as(usize, 1), try app.world.relations.count(ChildOf));
}

var detach_changed_locals: u32 = 0;
var detach_changed_globals: u32 = 0;
fn observeDetachChanges(ctx: *engine.SystemContext) !void {
    detach_changed_locals = 0;
    detach_changed_globals = 0;
    {
        var q = try ctx.query(.{ .read = .{inc.LocalTransform2D}, .changed = .{inc.LocalTransform2D} });
        defer q.deinit();
        while (q.next()) |_| detach_changed_locals += 1;
    }
    {
        var q = try ctx.query(.{ .read = .{inc.GlobalTransform2D}, .changed = .{inc.GlobalTransform2D} });
        defer q.deinit();
        while (q.next()) |_| detach_changed_globals += 1;
    }
}

test "incremental raw World.despawn of a parent recomputes the detached child as a root on the next propagation" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    const w = &app.world;

    const parent = try spawnLocal(w, 100, 0);
    const child = try spawnLocal(w, 10, 5);
    const kept_root = try spawnLocal(w, 7, 0);
    const kept = try spawnLocal(w, 3, 0);
    try scene.graph.reparent(w, child, parent, .{});
    try scene.graph.reparent(w, kept, kept_root, .{});
    try app.tick(1.0 / 60.0);
    try testing.expectApproxEqAbs(@as(f32, 110), w.getConst(child, inc.GlobalTransform2D).?.tx, 0.001);

    // The detach runs inside the registry observer and touches no component, so the global is stale until the next propagation.
    try testing.expect(try w.despawn(parent));
    try testing.expect(scene.graph.parentOf(w, child) == null);
    try app.tick(1.0 / 60.0);

    const g = w.getConst(child, inc.GlobalTransform2D).?;
    try testing.expectApproxEqAbs(@as(f32, 10), g.tx, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 5), g.ty, 0.001);
    // A child that was never detached keeps its global transform.
    try testing.expectApproxEqAbs(@as(f32, 10), w.getConst(kept, inc.GlobalTransform2D).?.tx, 0.001);
}

test "incremental raw World.despawn recomputes a detached 3D child as a root on the next propagation" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    const w = &app.world;

    const parent = try w.spawn();
    try w.set(parent, inc.LocalTransform3D, .{ .translation = .{ 100, 0, 0 } });
    const child = try w.spawn();
    try w.set(child, inc.LocalTransform3D, .{ .translation = .{ 10, 2, 3 } });
    try scene.graph.reparent(w, child, parent, .{});
    try app.tick(1.0 / 60.0);
    try testing.expectApproxEqAbs(@as(f32, 110), w.getConst(child, inc.GlobalTransform3D).?.m[12], 0.001);

    try testing.expect(try w.despawn(parent));
    try app.tick(1.0 / 60.0);

    const g = w.getConst(child, inc.GlobalTransform3D).?;
    try testing.expectApproxEqAbs(@as(f32, 10), g.m[12], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 2), g.m[13], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 3), g.m[14], 0.001);
}

test "a detached child is marked once, recomputed once, and not again on later propagations" {
    detach_changed_locals = 0;
    detach_changed_globals = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.world.enableChangeTracking(inc.GlobalTransform2D);
    try app.addSystem(.{ .name = "test.observe_detach", .stage = .post_update, .run = observeDetachChanges, .after = &.{"scene.propagate_local_2d"} });
    const w = &app.world;

    const parent = try spawnLocal(w, 100, 0);
    const child = try spawnLocal(w, 10, 0);
    try scene.graph.reparent(w, child, parent, .{});
    try app.tick(1.0 / 60.0);

    try testing.expect(try w.despawn(parent));
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), detach_changed_locals); // one mark for the one detached child
    try testing.expectEqual(@as(u32, 1), detach_changed_globals); // one recompute, which changed the global
    try testing.expectApproxEqAbs(@as(f32, 10), w.getConst(child, inc.GlobalTransform2D).?.tx, 0.001);

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 0), detach_changed_locals); // no second mark
    try testing.expectEqual(@as(u32, 0), detach_changed_globals); // no second recompute
}

test "scene despawnNode orphan keeps the preserved global and leaves no detach mark" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    const w = &app.world;

    const parent = try spawnLocal(w, 100, 0);
    const child = try spawnLocal(w, 10, 0);
    try scene.graph.reparent(w, child, parent, .{});
    try app.tick(1.0 / 60.0);

    try scene.graph.despawnNode(w, parent, .orphan);
    try testing.expect(w.relations.takeDetached(scene.graph.ChildOf) == null);
    try app.tick(1.0 / 60.0);
    try testing.expectApproxEqAbs(@as(f32, 110), w.getConst(child, inc.GlobalTransform2D).?.tx, 0.001);
}

/// Source snapshot for the restore-policy tests: a three-level chain `root <- mid <- leaf`, and `orphan` under `anchor`.
/// `anchor` has no Transform2D, so it stays outside the snapshot and `orphan`'s parent link is the one external reference.
const PolicyFixture = struct {
    snap: scene.SceneSnapshot,
    root: engine.EntityGuid,
    mid: engine.EntityGuid,
    leaf: engine.EntityGuid,
    orphan: engine.EntityGuid,
    anchor: engine.EntityGuid,
};

fn policyFixture(allocator: std.mem.Allocator) !PolicyFixture {
    var source = engine.World.init(allocator, .{ .index = 0, .generation = 1 });
    defer source.deinit();
    _ = try source.registerComponent(scene.Transform2D);
    try scene.graph.registerHierarchy(&source);

    const root = try source.spawn();
    try source.set(root, scene.Transform2D, .{ .x = 1 });
    const mid = try source.spawn();
    try source.set(mid, scene.Transform2D, .{ .x = 2 });
    try scene.graph.reparent(&source, mid, root, .{});
    const leaf = try source.spawn();
    try source.set(leaf, scene.Transform2D, .{ .x = 3 });
    try scene.graph.reparent(&source, leaf, mid, .{});
    const anchor = try source.spawn();
    const orphan = try source.spawn();
    try source.set(orphan, scene.Transform2D, .{ .x = 4 });
    try scene.graph.reparent(&source, orphan, anchor, .{});

    var snap = try scene.SceneSnapshot.capture(allocator, &source);
    errdefer snap.deinit();
    return .{
        .snap = snap,
        .root = source.getGuid(root).?,
        .mid = source.getGuid(mid).?,
        .leaf = source.getGuid(leaf).?,
        .orphan = source.getGuid(orphan).?,
        .anchor = source.getGuid(anchor).?,
    };
}

/// Handle of the live entity of `world` with persistent GUID `guid`, or null.
fn findByGuid(world: *const engine.World, guid: engine.EntityGuid) ?engine.EntityHandle {
    for (world.alive_flags.items, 0..) |alive, index| {
        if (!alive) continue;
        const handle = engine.EntityHandle{ .index = @intCast(index), .generation = world.generations.items[index] };
        if (world.getGuid(handle)) |found| {
            if (found == guid) return handle;
        }
    }
    return null;
}

/// GUID of the parent of `entity` in `world`, or null for a root.
fn parentGuidOf(world: *const engine.World, entity: engine.EntityHandle) ?engine.EntityGuid {
    const parent = scene.graph.parentOf(world, entity) orelse return null;
    return world.getGuid(parent);
}

test "scene snapshot restore into a fresh world keeps a three-level hierarchy and remaps parents by GUID" {
    var fx = try policyFixture(testing.allocator);
    defer fx.snap.deinit();

    var target = engine.World.init(testing.allocator, .{ .index = 1, .generation = 1 });
    defer target.deinit();
    var load = try fx.snap.restoreWithPolicy(&target, .{ .external_refs = .clear });
    defer load.deinit();
    try load.finish();
    try testing.expectEqual(@as(usize, 4), load.restored);
    try testing.expectEqual(@as(usize, 1), load.cleared);
    try testing.expectEqual(@as(usize, 0), load.pendingLinks().len);

    // Every GUID survives, and the same edges exist: leaf -> mid -> root, while the orphan has no parent in the snapshot.
    const root = findByGuid(&target, fx.root).?;
    const mid = findByGuid(&target, fx.mid).?;
    const leaf = findByGuid(&target, fx.leaf).?;
    try testing.expectEqual(@as(?engine.EntityGuid, null), parentGuidOf(&target, root));
    try testing.expectEqual(@as(?engine.EntityGuid, fx.root), parentGuidOf(&target, mid));
    try testing.expectEqual(@as(?engine.EntityGuid, fx.mid), parentGuidOf(&target, leaf));
    try testing.expectEqual(@as(?engine.EntityGuid, null), parentGuidOf(&target, findByGuid(&target, fx.orphan).?));
    try testing.expectEqual(@as(usize, 2), try target.relations.count(scene.graph.ChildOf));
    try testing.expectEqual(@as(f32, 3), target.getConst(leaf, scene.Transform2D).?.x);
}

test "an external parent follows keep_external, clear, error, and defer_resolution in a scene restore" {
    var fx = try policyFixture(testing.allocator);
    defer fx.snap.deinit();

    // keep_external and error: the anchor is not alive in a fresh world, so there is nothing to keep. Nothing is created.
    var fresh = engine.World.init(testing.allocator, .{ .index = 1, .generation = 1 });
    defer fresh.deinit();
    try testing.expectError(error.UnresolvedExternalReference, fx.snap.restoreWithPolicy(&fresh, .{ .external_refs = .keep_external }));
    try testing.expectError(error.ExternalReference, fx.snap.restoreWithPolicy(&fresh, .{ .external_refs = .@"error" }));
    try testing.expectEqual(@as(usize, 0), fresh.entity_count);
    try testing.expectEqual(@as(usize, 0), fresh.generations.items.len);

    // With the anchor alive under its GUID, keep_external links the orphan to that handle. error still refuses it.
    var with_anchor = engine.World.init(testing.allocator, .{ .index = 2, .generation = 1 });
    defer with_anchor.deinit();
    const anchor = try with_anchor.spawn();
    try with_anchor.restoreGuids(&.{.{ .entity = anchor, .guid = fx.anchor }}, null);
    try testing.expectError(error.ExternalReference, fx.snap.restoreWithPolicy(&with_anchor, .{ .external_refs = .@"error" }));
    try testing.expectEqual(@as(usize, 1), with_anchor.entity_count);
    {
        var load = try fx.snap.restoreWithPolicy(&with_anchor, .{ .external_refs = .keep_external });
        defer load.deinit();
        try load.finish();
        try testing.expectEqual(@as(usize, 0), load.cleared);
        const orphan = findByGuid(&with_anchor, fx.orphan).?;
        try testing.expect(std.meta.eql(anchor, scene.graph.parentOf(&with_anchor, orphan).?));
    }

    // defer_resolution: the orphan waits in the loader, and its link is connected once an entity with the anchor GUID exists.
    var later = engine.World.init(testing.allocator, .{ .index = 3, .generation = 1 });
    defer later.deinit();
    var deferred = try fx.snap.restoreWithPolicy(&later, .{ .external_refs = .defer_resolution });
    defer deferred.deinit();
    try testing.expectEqual(@as(usize, 4), deferred.restored);
    try testing.expectEqual(@as(usize, 1), deferred.pendingLinks().len);
    try testing.expectEqual(fx.orphan, deferred.pendingLinks()[0].child);
    try testing.expectEqual(fx.anchor, deferred.pendingLinks()[0].parent);
    try testing.expectError(error.UnresolvedDeferredReference, deferred.finish());
    try testing.expectEqual(@as(usize, 0), try deferred.resolvePending(&later));
    const late_anchor = try later.spawn();
    try later.restoreGuids(&.{.{ .entity = late_anchor, .guid = fx.anchor }}, null);
    try testing.expectEqual(@as(usize, 1), try deferred.resolvePending(&later));
    try deferred.finish();
    try testing.expectEqual(@as(usize, 0), deferred.pendingLinks().len);
    try testing.expect(std.meta.eql(late_anchor, scene.graph.parentOf(&later, findByGuid(&later, fx.orphan).?).?));

    // A parent that never appears is reported by finish. The other entities were still restored.
    var absent = engine.World.init(testing.allocator, .{ .index = 4, .generation = 1 });
    defer absent.deinit();
    var stuck = try fx.snap.restoreWithPolicy(&absent, .{ .external_refs = .defer_resolution });
    defer stuck.deinit();
    try testing.expectEqual(@as(usize, 0), try stuck.resolvePending(&absent));
    try testing.expectError(error.UnresolvedDeferredReference, stuck.finish());
    try testing.expectEqual(@as(usize, 1), stuck.pendingLinks().len);
    try testing.expectEqual(@as(usize, 4), absent.entity_count);
}

test "scene restore refuses an alive GUID and a parent cycle before creating any entity" {
    var fx = try policyFixture(testing.allocator);
    defer fx.snap.deinit();

    var target = engine.World.init(testing.allocator, .{ .index = 1, .generation = 1 });
    defer target.deinit();
    var first = try fx.snap.restoreWithPolicy(&target, .{ .external_refs = .clear });
    first.deinit();
    try testing.expectError(error.DuplicateEntityGuid, fx.snap.restoreWithPolicy(&target, .{ .external_refs = .clear }));
    try testing.expectEqual(@as(usize, 4), target.entity_count);

    // The root names the leaf as its parent, so root -> leaf -> mid -> root loops.
    for (fx.snap.records.items) |*rec| {
        if (rec.guid == fx.root) rec.parent_guid = fx.leaf;
    }
    var cyclic = engine.World.init(testing.allocator, .{ .index = 2, .generation = 1 });
    defer cyclic.deinit();
    try testing.expectError(error.HierarchyCycle, fx.snap.restoreWithPolicy(&cyclic, .{ .external_refs = .clear }));
    try testing.expectEqual(@as(usize, 0), cyclic.entity_count);
}
