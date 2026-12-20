//! Prefab package tests: batched atomic instantiation, migration, overrides, hierarchy hook.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const prefab = @import("prefab");
const toml_format = @import("toml_format");

const StreamTestComponent = struct { value: u32 };

fn makeStreamPlan(allocator: std.mem.Allocator, entity_count: usize) !prefab.Prepared {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const entities = try a.alloc(prefab.PreparedEntity, entity_count);
    for (entities, 0..) |*entity, index| {
        const value: StreamTestComponent = .{ .value = @intCast(index) };
        const bytes = try a.dupe(u8, std.mem.asBytes(&value));
        const components = try a.alloc(prefab.PreparedComponent, 1);
        components[0] = .{ .name = @typeName(StreamTestComponent), .size = @sizeOf(StreamTestComponent), .bytes = bytes };
        entity.* = .{ .parent = null, .components = components };
    }
    return .{ .arena = arena, .entities = entities, .top_level = entity_count };
}

fn countVisibleStreamEntities(world: *engine.World) !usize {
    var query = try world.query(.{ .read = .{StreamTestComponent} });
    defer query.deinit();
    var count: usize = 0;
    while (query.next()) |_| count += 1;
    return count;
}

fn defineStreamRegion(streamer: *prefab.streaming.CellStreamer, id: u128) !void {
    try streamer.defineRegion(.{ .id = id, .scene_uri = "scene://test/region" });
}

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

fn failRegionParticipants(_: ?*anyopaque, _: *engine.World, _: *const prefab.streaming.RegionDefinition, _: []const engine.EntityHandle) anyerror!void {
    return error.ParticipantStartFailed;
}

const Link = struct { child: engine.EntityHandle, parent: engine.EntityHandle };
var links: [8]Link = undefined;
var link_count: usize = 0;

fn recordLink(_: ?*anyopaque, _: *engine.World, child: engine.EntityHandle, parent: engine.EntityHandle) anyerror!void {
    links[link_count] = .{ .child = child, .parent = parent };
    link_count += 1;
}

fn failingLink(_: ?*anyopaque, _: *engine.World, _: engine.EntityHandle, _: engine.EntityHandle) anyerror!void {
    return error.LinkFailed;
}

fn failOneRegion(_: ?*anyopaque, _: *engine.World, definition: *const prefab.streaming.RegionDefinition, _: []const engine.EntityHandle) anyerror!void {
    if (definition.id == 51) return error.RegionActivationFailed;
}

fn statsV1ToV2(allocator: std.mem.Allocator, old: []const u8) anyerror![]u8 {
    const out = try allocator.alloc(u8, 8);
    @memcpy(out[0..4], old[0..4]);
    const armor: f32 = 1.5;
    @memcpy(out[4..8], std.mem.asBytes(&armor));
    return out;
}

test "instantiate builds entities, migrates old components, applies overrides, and links parents" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const v1 = try types.registerSchema("game", "Stats", 1, .blittable, &.{.{ .name = "hp", .field_type = .i32_t }});
    const v2 = try types.registerSchema("game", "Stats", 2, .blittable, &.{
        .{ .name = "hp", .field_type = .i32_t },
        .{ .name = "armor", .field_type = .f32_t },
    });
    try types.registerMigration("game", "Stats", 1, statsV1ToV2);
    const tag = try types.registerSchema("game", "Name", 1, .blittable, &.{.{ .name = "id", .field_type = .u32_t }});

    // The prefab was authored when only Stats v1 existed.
    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try pf.addEntity("guard", null);
    try pf.addEntity("sword", "guard");
    var v1bytes: [4]u8 = undefined;
    try engine.TypeRegistry.setField(v1, &v1bytes, "hp", .{ .i32_t = 100 });
    try pf.addComponent("guard", v1, &v1bytes);
    var name_bytes: [4]u8 = undefined;
    try engine.TypeRegistry.setField(tag, &name_bytes, "id", .{ .u32_t = 7 });
    try pf.addComponent("sword", tag, &name_bytes);
    try testing.expectError(error.DuplicateLocalId, pf.addEntity("guard", null));
    try testing.expectError(error.UnknownParent, pf.addEntity("x", "missing"));

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    link_count = 0;
    var inst = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{
        .overrides = &.{.{ .local_id = "guard", .stable_id = v2.stable_id, .field = "hp", .value = .{ .i32_t = 250 } }},
        .link = recordLink,
    });
    defer inst.deinit();

    try testing.expectEqual(@as(usize, 2), world.entity_count);
    const guard = inst.find(&pf, "guard").?;
    const sword = inst.find(&pf, "sword").?;
    const stats_tid = engine.World.dynamicTypeId("game.Stats");
    const raw = world.getRaw(guard, stats_tid).?;
    try testing.expectEqual(@as(i32, 250), (try engine.TypeRegistry.getField(v2, raw, "hp")).i32_t); // override wins
    try testing.expectEqual(@as(f32, 1.5), (try engine.TypeRegistry.getField(v2, raw, "armor")).f32_t); // migrated default
    try testing.expectEqual(@as(usize, 1), link_count);
    try testing.expectEqual(sword, links[0].child);
    try testing.expectEqual(guard, links[0].parent);

    // Instantiating again yields independent entities (10k-style repeat use).
    var inst2 = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{});
    defer inst2.deinit();
    try testing.expectEqual(@as(usize, 4), world.entity_count);
    try testing.expect(!std.meta.eql(inst2.find(&pf, "guard").?, guard));
}

test "instantiate is atomic: bad overrides and link failures leave the world untouched" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const s = try types.registerSchema("game", "Stats", 1, .blittable, &.{.{ .name = "hp", .field_type = .i32_t }});
    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try pf.addEntity("a", null);
    try pf.addEntity("b", "a");
    var b4: [4]u8 = @splat(0);
    try pf.addComponent("a", s, &b4);
    try pf.addComponent("b", s, &b4);

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();

    try testing.expectError(error.UnknownOverrideTarget, prefab.instantiate(testing.allocator, &world, &types, &pf, .{
        .overrides = &.{.{ .local_id = "ghost", .stable_id = s.stable_id, .field = "hp", .value = .{ .i32_t = 1 } }},
    }));
    try testing.expectError(error.FieldNotFound, prefab.instantiate(testing.allocator, &world, &types, &pf, .{
        .overrides = &.{.{ .local_id = "a", .stable_id = s.stable_id, .field = "nope", .value = .{ .i32_t = 1 } }},
    }));
    try testing.expectEqual(@as(usize, 0), world.entity_count);

    try testing.expectError(error.LinkFailed, prefab.instantiate(testing.allocator, &world, &types, &pf, .{ .link = failingLink }));
    try testing.expectEqual(@as(usize, 0), world.entity_count);

    // Unknown stored schema (e.g. plugin removed) is reported, not skipped.
    var other = engine.TypeRegistry.init(testing.allocator);
    defer other.deinit();
    try testing.expectError(error.UnknownSchema, prefab.instantiate(testing.allocator, &world, &other, &pf, .{}));
    try testing.expectEqual(@as(usize, 0), world.entity_count);
}

test "official.prefab module provides a PrefabLibrary resource and service" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(prefab.module());
    try app.initialize();
    const lib = app.resources.get(prefab.PrefabLibrary).?;
    var pf = prefab.Prefab.init(testing.allocator);
    try pf.addEntity("root", null);
    try lib.put("enemy", pf);
    var pf2 = prefab.Prefab.init(testing.allocator);
    try pf2.addEntity("replacement", null);
    try lib.put("enemy", pf2);
    try testing.expectEqualStrings("replacement", lib.get("enemy").?.entities.items[0].local_id);
    try testing.expect(lib.get("missing") == null);
}

test "JSON loader builds a prefab and overrides from authoring text, strictly" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    _ = try types.registerSchema("game", "Stats", 2, .blittable, &.{
        .{ .name = "hp", .field_type = .i32_t },
        .{ .name = "armor", .field_type = .f32_t },
    });
    const pose = try types.registerSchema("game", "Pose", 1, .blittable, &.{
        .{ .name = "alive", .field_type = .bool_t },
        .{ .name = "pos", .field_type = .vec3_t },
    });
    const stats = types.getLatest("game", "Stats").?;

    const doc =
        \\{ "entities": [
        \\    { "id": "guard", "components": { "game.Stats": { "hp": 150, "armor": 2.5 } } },
        \\    { "id": "sword", "parent": "guard", "components": { "game.Pose": { "alive": true, "pos": [0, 1.5, 0] } } } ] }
    ;
    var pf = try prefab.json.parsePrefab(testing.allocator, &types, doc);
    defer pf.deinit();
    try testing.expectEqual(@as(usize, 2), pf.entities.items.len);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ovs = try prefab.json.parseOverrides(arena.allocator(), &types,
        \\[ { "entity": "guard", "component": "game.Stats", "field": "hp", "value": 999 } ]
    );
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var inst = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{ .overrides = ovs });
    defer inst.deinit();

    const guard = inst.find(&pf, "guard").?;
    const sg = world.getRaw(guard, engine.World.dynamicTypeId("game.Stats")).?;
    try testing.expectEqual(@as(i32, 999), (try engine.TypeRegistry.getField(stats, sg, "hp")).i32_t);
    try testing.expectEqual(@as(f32, 2.5), (try engine.TypeRegistry.getField(stats, sg, "armor")).f32_t);
    const sw = world.getRaw(inst.find(&pf, "sword").?, engine.World.dynamicTypeId("game.Pose")).?;
    try testing.expectEqual([3]f32{ 0, 1.5, 0 }, (try engine.TypeRegistry.getField(pose, sw, "pos")).vec3_t);
    try testing.expect((try engine.TypeRegistry.getField(pose, sw, "alive")).bool_t);

    // Strictness: each of these must fail loudly.
    const bad = [_]struct { text: []const u8, err: anyerror }{
        .{ .text = "{\"entities\":[{\"id\":\"a\",\"components\":{\"game.Nope\":{}}}]}", .err = error.UnknownComponentType },
        .{ .text = "{\"entities\":[{\"id\":\"a\",\"components\":{\"game.Stats\":{\"mana\":1}}}]}", .err = error.UnknownField },
        .{ .text = "{\"entities\":[{\"id\":\"a\",\"components\":{\"game.Stats\":{\"hp\":\"many\"}}}]}", .err = error.InvalidFieldValue },
        .{ .text = "{\"entities\":[{\"id\":\"a\",\"components\":{\"game.Stats\":{\"hp\":99999999999}}}]}", .err = error.InvalidFieldValue },
        .{ .text = "{\"entities\":[{\"id\":\"a\",\"components\":{\"game.Pose\":{\"pos\":[1,2]}}}]}", .err = error.InvalidFieldValue },
        .{ .text = "{\"entities\":[{\"id\":\"a\"},{\"id\":\"a\"}]}", .err = error.DuplicateLocalId },
        .{ .text = "{\"entities\":[{\"id\":\"a\",\"parent\":\"zzz\"}]}", .err = error.UnknownParent },
        .{ .text = "{\"nothing\":1}", .err = error.InvalidDocument },
    };
    for (bad) |b| try testing.expectError(b.err, prefab.json.parsePrefab(testing.allocator, &types, b.text));
}

const AcceptAllAssets = struct {
    fn contains(_: ?*anyopaque, _: []const u8) bool {
        return true;
    }
};

const RejectAllAssets = struct {
    fn contains(_: ?*anyopaque, _: []const u8) bool {
        return false;
    }
};

test "JSON components start from schema defaults, and written zeros are kept" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const stats = try types.registerSchema("game", "Stats", 1, .blittable, &.{
        .{ .name = "hp", .field_type = .i32_t, .default_value = .{ .i32_t = 100 } },
        .{ .name = "armor", .field_type = .f32_t, .default_value = .{ .f32_t = 2.5 } },
        .{ .name = "level", .field_type = .u32_t },
    });
    var pf = try prefab.json.parsePrefab(testing.allocator, &types,
        \\{"entities":[
        \\  {"id":"omitted","components":{"game.Stats":{}}},
        \\  {"id":"zeroed","components":{"game.Stats":{"hp":0,"armor":0.0}}}]}
    );
    defer pf.deinit();
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var inst = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{});
    defer inst.deinit();

    const omitted = world.getRaw(inst.find(&pf, "omitted").?, engine.World.dynamicTypeId("game.Stats")).?;
    try testing.expectEqual(@as(i32, 100), (try engine.TypeRegistry.getField(stats, omitted, "hp")).i32_t);
    try testing.expectEqual(@as(f32, 2.5), (try engine.TypeRegistry.getField(stats, omitted, "armor")).f32_t);
    // A field with no declared default is still zero.
    try testing.expectEqual(@as(u32, 0), (try engine.TypeRegistry.getField(stats, omitted, "level")).u32_t);

    const zeroed = world.getRaw(inst.find(&pf, "zeroed").?, engine.World.dynamicTypeId("game.Stats")).?;
    try testing.expectEqual(@as(i32, 0), (try engine.TypeRegistry.getField(stats, zeroed, "hp")).i32_t);
    try testing.expectEqual(@as(f32, 0), (try engine.TypeRegistry.getField(stats, zeroed, "armor")).f32_t);
}

test "legacy zero-default documents still load; omitted defaults change, written zeros do not" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const stats = try types.registerSchema("game", "Stats", 1, .blittable, &.{
        .{ .name = "hp", .field_type = .i32_t, .default_value = .{ .i32_t = 100 } },
        .{ .name = "armor", .field_type = .f32_t, .default_value = .{ .f32_t = 2.5 } },
        .{ .name = "level", .field_type = .u32_t },
    });
    const pose = try types.registerSchema("game", "Pose", 1, .blittable, &.{
        .{ .name = "alive", .field_type = .bool_t, .default_value = .{ .bool_t = true } },
        .{ .name = "pos", .field_type = .vec3_t, .default_value = .{ .vec3_t = .{ 0, 1, 0 } } },
    });

    // Written before defaults were applied: every omitted field was zero then.
    var pf = try prefab.json.parsePrefab(testing.allocator, &types, @embedFile("fixtures/legacy_zero_default.json"));
    defer pf.deinit();
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var inst = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{});
    defer inst.deinit();

    // Changed: armor was 0 before, and now loads as its declared default.
    const guard = world.getRaw(inst.find(&pf, "guard").?, engine.World.dynamicTypeId("game.Stats")).?;
    try testing.expectEqual(@as(i32, 150), (try engine.TypeRegistry.getField(stats, guard, "hp")).i32_t);
    try testing.expectEqual(@as(f32, 2.5), (try engine.TypeRegistry.getField(stats, guard, "armor")).f32_t);
    try testing.expectEqual(@as(u32, 0), (try engine.TypeRegistry.getField(stats, guard, "level")).u32_t);

    // Changed: alive was false before, and now loads as its declared default.
    const sword = world.getRaw(inst.find(&pf, "sword").?, engine.World.dynamicTypeId("game.Pose")).?;
    try testing.expect((try engine.TypeRegistry.getField(pose, sword, "alive")).bool_t);
    try testing.expectEqual([3]f32{ 0, 1.5, 0 }, (try engine.TypeRegistry.getField(pose, sword, "pos")).vec3_t);

    // Unchanged: zeros the document wrote explicitly keep their meaning.
    const shield = world.getRaw(inst.find(&pf, "shield").?, engine.World.dynamicTypeId("game.Stats")).?;
    try testing.expectEqual(@as(i32, 0), (try engine.TypeRegistry.getField(stats, shield, "hp")).i32_t);
    try testing.expectEqual(@as(f32, 0), (try engine.TypeRegistry.getField(stats, shield, "armor")).f32_t);
}

test "JSON authoring errors name the entity, component, or field that failed" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    _ = try types.registerSchema("game", "Stats", 2, .blittable, &.{
        .{ .name = "hp", .field_type = .i32_t },
        .{ .name = "armor", .field_type = .f32_t },
    });
    _ = try types.registerSchema("game", "Pose", 1, .blittable, &.{.{ .name = "pos", .field_type = .vec3_t }});
    _ = try types.registerSchema("game", "Label", 1, .blittable, &.{.{ .name = "text", .field_type = .fixed_str64_t }});

    var sixty_five: [65]u8 = undefined;
    @memset(&sixty_five, 'x');
    const long_label = try std.fmt.allocPrint(testing.allocator, "{{\"entities\":[{{\"id\":\"sign\",\"components\":{{\"game.Label\":{{\"text\":\"{s}\"}}}}}}]}}", .{sixty_five[0..]});
    defer testing.allocator.free(long_label);
    const cases = [_]struct { text: []const u8, err: anyerror, needles: []const []const u8 }{
        .{ .text = "{\"entities\":[{\"id\":\"guard\",\"components\":{\"game.Stats\":{\"mana\":1}}}]}", .err = error.UnknownField, .needles = &.{ "mana", "game.Stats", "guard" } },
        .{ .text = "{\"entities\":[{\"id\":\"guard\",\"components\":{\"game.Stats\":{\"hp\":\"many\"}}}]}", .err = error.InvalidFieldValue, .needles = &.{ "\"hp\"", "i32_t", "guard" } },
        .{ .text = "{\"entities\":[{\"id\":\"guard\",\"components\":{\"game.Stats\":{\"hp\":99999999999}}}]}", .err = error.InvalidFieldValue, .needles = &.{ "\"hp\"", "i32_t" } },
        .{ .text = "{\"entities\":[{\"id\":\"guard\",\"components\":{\"game.Stats\":{\"armor\":1e39}}}]}", .err = error.InvalidFieldValue, .needles = &.{ "armor", "f32_t" } },
        .{ .text = "{\"entities\":[{\"id\":\"guard\",\"components\":{\"game.Pose\":{\"pos\":[1,2]}}}]}", .err = error.InvalidFieldValue, .needles = &.{ "pos", "vec3_t" } },
        .{ .text = long_label, .err = error.InvalidFieldValue, .needles = &.{ "text", "at most 64 bytes", "sign" } },
        .{ .text = "{\"entities\":[{\"id\":\"guard\",\"components\":{\"game.Nope\":{}}}]}", .err = error.UnknownComponentType, .needles = &.{ "game.Nope", "guard" } },
        .{ .text = "{\"entities\":[{\"id\":\"guard\",\"componnets\":{}}]}", .err = error.UnknownKey, .needles = &.{ "componnets", "guard" } },
        .{ .text = "{\"entities\":[],\"extra\":1}", .err = error.UnknownKey, .needles = &.{"extra"} },
        .{ .text = "{\"prefab\":{\"id\":\"enemy.guard\"},\"entities\":[]}", .err = error.UnsupportedPrefabMetadata, .needles = &.{"prefab"} },
        .{ .text = "{\"entities\":[{\"id\":\"a\"},{\"id\":\"a\"}]}", .err = error.DuplicateLocalId, .needles = &.{"\"a\""} },
        .{ .text = "{\"entities\":[{\"id\":\"a\",\"parent\":\"zzz\"}]}", .err = error.UnknownParent, .needles = &.{"\"a\""} },
    };
    for (cases) |case| {
        var diag: prefab.json.Diagnostic = .{};
        try testing.expectError(case.err, prefab.json.parsePrefabDiagnostic(testing.allocator, &types, case.text, &diag));
        for (case.needles) |needle| {
            if (std.mem.indexOf(u8, diag.message(), needle) == null) {
                std.debug.print("diagnostic lacks '{s}': {s}\n", .{ needle, diag.message() });
                return error.TestUnexpectedResult;
            }
        }
    }

    // Malformed JSON is reported as such, and the message says so.
    var malformed: prefab.json.Diagnostic = .{};
    try testing.expect(std.meta.isError(prefab.json.parsePrefabDiagnostic(testing.allocator, &types, "{\"entities\":[", &malformed)));
    try testing.expect(std.mem.indexOf(u8, malformed.message(), "malformed JSON") != null);

    // Exactly 64 bytes is accepted and kept whole.
    var sixty_four: [64]u8 = undefined;
    @memset(&sixty_four, 'y');
    const exact_text = try std.fmt.allocPrint(testing.allocator, "{{\"entities\":[{{\"id\":\"sign\",\"components\":{{\"game.Label\":{{\"text\":\"{s}\"}}}}}}]}}", .{sixty_four[0..]});
    defer testing.allocator.free(exact_text);
    var exact = try prefab.json.parsePrefab(testing.allocator, &types, exact_text);
    defer exact.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const decoded = try types.decodeComponent(arena.allocator(), exact.entities.items[0].components.items[0]);
    const stored = (try engine.TypeRegistry.getField(decoded.schema, decoded.bytes, "text")).fixed_str64_t;
    try testing.expectEqualSlices(u8, &sixty_four, &stored);
}

test "override documents are strict and must target a component the entity carries" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    _ = try types.registerSchema("game", "Stats", 1, .blittable, &.{.{ .name = "hp", .field_type = .i32_t }});
    const pose = try types.registerSchema("game", "Pose", 1, .blittable, &.{.{ .name = "alive", .field_type = .bool_t }});

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag: prefab.json.Diagnostic = .{};
    try testing.expectError(error.UnknownField, prefab.json.parseOverridesDiagnostic(arena.allocator(), &types,
        \\[{"entity":"guard","component":"game.Stats","field":"mana","value":1}]
    , &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "mana") != null);

    diag = .{};
    try testing.expectError(error.UnknownKey, prefab.json.parseOverridesDiagnostic(arena.allocator(), &types,
        \\[{"entity":"guard","component":"game.Stats","field":"hp","value":1,"note":"x"}]
    , &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "note") != null);

    try testing.expectError(error.InvalidDocument, prefab.json.parseOverrides(arena.allocator(), &types,
        \\[{"entity":"guard","component":"game.Stats","field":"hp"}]
    ));
    try testing.expectError(error.InvalidFieldValue, prefab.json.parseOverrides(arena.allocator(), &types,
        \\[{"entity":"guard","component":"game.Stats","field":"hp","value":"x"}]
    ));

    // The type is valid, but the target entity carries only a Pose: the override must fail, not be dropped.
    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try pf.addEntity("guard", null);
    var pose_bytes: [16]u8 = @splat(0);
    try pf.addComponent("guard", pose, &pose_bytes);
    const ovs = try prefab.json.parseOverrides(arena.allocator(), &types,
        \\[{"entity":"guard","component":"game.Stats","field":"hp","value":5}]
    );
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    try testing.expectError(error.UnknownOverrideComponent, prefab.instantiate(testing.allocator, &world, &types, &pf, .{ .overrides = ovs }));
    try testing.expectEqual(@as(usize, 0), world.entity_count);
}

test "nested prefabs resolve their own asset dependencies, and only real cycles are rejected" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const stats = try makeStatsTypes(&types);

    var lib = prefab.PrefabLibrary.init(testing.allocator);
    defer lib.deinit();
    var weapon = prefab.Prefab.init(testing.allocator);
    try addStatsEntity(&weapon, stats, "blade", null, 10);
    try weapon.addAssetDependency("project://models/blade.glb");
    try lib.put("weapon", weapon);

    var guard = prefab.Prefab.init(testing.allocator);
    defer guard.deinit();
    try addStatsEntity(&guard, stats, "body", null, 100);
    try guard.addNested("hand", "body", "weapon", &.{});

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    // The top-level prefab declares no dependency, but the nested one does, so the resolvers are still needed.
    try testing.expectError(error.MissingAssetResolver, prefab.instantiate(testing.allocator, &world, &types, &guard, .{ .resolver = lib.resolver() }));
    try testing.expectError(error.MissingAssetDependency, prefab.instantiate(testing.allocator, &world, &types, &guard, .{
        .resolver = lib.resolver(),
        .asset_resolver = .{ .contains = RejectAllAssets.contains },
    }));
    try testing.expectEqual(@as(usize, 0), world.entity_count);

    var inst = try prefab.instantiate(testing.allocator, &world, &types, &guard, .{
        .resolver = lib.resolver(),
        .asset_resolver = .{ .contains = AcceptAllAssets.contains },
    });
    defer inst.deinit();
    try testing.expectEqual(@as(usize, 3), world.entity_count); // body, hand, blade
    try testing.expectEqual(@as(i32, 10), try hpOf(&world, stats, inst.handles[2]));

    // A prefab that nests itself is a cycle at its first repetition.
    var self_nest = prefab.Prefab.init(testing.allocator);
    try self_nest.addNested("loop", null, "self", &.{});
    try lib.put("self", self_nest);
    try testing.expectError(error.NestedPrefabCycle, prefab.instantiate(testing.allocator, &world, &types, lib.get("self").?, .{ .resolver = lib.resolver() }));
    try testing.expectEqual(@as(usize, 3), world.entity_count);

    // The same prefab under two anchors is a shared subtree, not a cycle.
    var twin = prefab.Prefab.init(testing.allocator);
    try twin.addNested("left", null, "weapon", &.{});
    try twin.addNested("right", null, "weapon", &.{});
    try lib.put("twin", twin);
    var twin_inst = try prefab.instantiate(testing.allocator, &world, &types, lib.get("twin").?, .{
        .resolver = lib.resolver(),
        .asset_resolver = .{ .contains = AcceptAllAssets.contains },
    });
    defer twin_inst.deinit();
    try testing.expectEqual(@as(usize, 4), twin_inst.handles.len);
    try testing.expectEqual(@as(usize, 7), world.entity_count);
}

test "reinstantiate swaps instances atomically and keeps the old one on failure" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const s = try types.registerSchema("game", "Stats", 1, .blittable, &.{.{ .name = "hp", .field_type = .i32_t }});
    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try pf.addEntity("a", null);
    var b4: [4]u8 = @splat(0);
    try pf.addComponent("a", s, &b4);

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var inst = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{});
    const old_handle = inst.handles[0];

    // Failing reload (bad override target) keeps the running instance.
    try testing.expectError(error.UnknownOverrideTarget, prefab.reinstantiate(testing.allocator, &world, &types, &pf, &inst, .{
        .overrides = &.{.{ .local_id = "zzz", .stable_id = s.stable_id, .field = "hp", .value = .{ .i32_t = 1 } }},
    }));
    try testing.expect(world.isAlive(old_handle));
    try testing.expectEqual(@as(usize, 1), world.entity_count);

    var fresh = try prefab.reinstantiate(testing.allocator, &world, &types, &pf, &inst, .{});
    defer fresh.deinit();
    try testing.expect(!world.isAlive(old_handle));
    try testing.expect(world.isAlive(fresh.handles[0]));
    try testing.expectEqual(@as(usize, 1), world.entity_count);
}

test "TOML authoring files load through the JSON bridge" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    _ = try types.registerSchema("game", "Stats", 1, .blittable, &.{
        .{ .name = "hp", .field_type = .i32_t },
        .{ .name = "armor", .field_type = .f32_t },
    });
    _ = try types.registerSchema("game", "Pose", 1, .blittable, &.{
        .{ .name = "alive", .field_type = .bool_t },
        .{ .name = "pos", .field_type = .vec3_t },
    });

    const doc =
        \\[[entities]]
        \\id = "guard"
        \\[entities.components."game.Stats"]
        \\hp = 150
        \\armor = 2.5
        \\
        \\[[entities]]
        \\id = "sword"
        \\parent = "guard"
        \\[entities.components."game.Pose"]
        \\alive = true
        \\pos = [0.0, 1.5, 0.0]
    ;
    const table = try toml_format.TomlService.parseTable(testing.allocator, doc);
    defer toml_format.TomlService.freeTable(testing.allocator, table);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const json_doc = try toml_format.tableToJsonValue(arena.allocator(), table);

    var pf = try prefab.json.parsePrefabValue(testing.allocator, &types, json_doc);
    defer pf.deinit();
    try testing.expectEqual(@as(usize, 2), pf.entities.items.len);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var inst = try prefab.instantiate(testing.allocator, &world, &types, &pf, .{});
    defer inst.deinit();
    const stats = types.getLatest("game", "Stats").?;
    const raw = world.getRaw(inst.find(&pf, "guard").?, engine.World.dynamicTypeId("game.Stats")).?;
    try testing.expectEqual(@as(i32, 150), (try engine.TypeRegistry.getField(stats, raw, "hp")).i32_t);
    try testing.expectEqual(@as(f32, 2.5), (try engine.TypeRegistry.getField(stats, raw, "armor")).f32_t);

    // Date/time values have no JSON counterpart and are rejected, not silently dropped.
    const bad = try toml_format.TomlService.parseTable(testing.allocator, "when = 2026-11-24\n");
    defer toml_format.TomlService.freeTable(testing.allocator, bad);
    try testing.expectError(error.UnsupportedTomlValue, toml_format.tableToJsonValue(arena.allocator(), bad));
}

fn makeStatsTypes(types: *engine.TypeRegistry) !engine.ComponentSchema {
    return types.registerSchema("game", "Stats", 1, .blittable, &.{.{ .name = "hp", .field_type = .i32_t }});
}

fn addStatsEntity(pf: *prefab.Prefab, schema: engine.ComponentSchema, id: []const u8, parent: ?[]const u8, hp: i32) !void {
    try pf.addEntity(id, parent);
    var b: [4]u8 = undefined;
    try engine.TypeRegistry.setField(schema, &b, "hp", .{ .i32_t = hp });
    try pf.addComponent(id, schema, &b);
}

fn hpOf(world: *engine.World, schema: engine.ComponentSchema, e: engine.EntityHandle) !i32 {
    const raw = world.getRaw(e, engine.World.dynamicTypeId("game.Stats")).?;
    return (try engine.TypeRegistry.getField(schema, raw, "hp")).i32_t;
}

test "nested prefabs expand under an anchor, apply nested overrides, and reject cycles and depth" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const stats = try makeStatsTypes(&types);

    var lib = prefab.PrefabLibrary.init(testing.allocator);
    defer lib.deinit();
    var weapon = prefab.Prefab.init(testing.allocator);
    try addStatsEntity(&weapon, stats, "blade", null, 10);
    try addStatsEntity(&weapon, stats, "gem", "blade", 1);
    try lib.put("weapon", weapon);

    var guard = prefab.Prefab.init(testing.allocator);
    defer guard.deinit();
    try addStatsEntity(&guard, stats, "body", null, 100);
    // The nested weapon's blade gets 99 HP; the gem keeps its authored 1.
    try guard.addNested("hand", "body", "weapon", &.{.{ .local_id = "blade", .stable_id = stats.stable_id, .field = "hp", .value = .{ .i32_t = 99 } }});

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    Linked.reset();
    var inst = try prefab.instantiate(testing.allocator, &world, &types, &guard, .{ .resolver = lib.resolver(), .link = Linked.link });
    defer inst.deinit();

    // body, hand (anchor) + blade, gem from the nested prefab: 4 entities, top-level first.
    try testing.expectEqual(@as(usize, 4), inst.handles.len);
    try testing.expectEqual(@as(usize, 4), world.entity_count);
    try testing.expectEqual(@as(i32, 100), try hpOf(&world, stats, inst.find(&guard, "body").?));
    try testing.expectEqual(@as(i32, 99), try hpOf(&world, stats, inst.handles[2])); // blade
    try testing.expectEqual(@as(i32, 1), try hpOf(&world, stats, inst.handles[3])); // gem
    // hierarchy: hand -> body, blade -> hand, gem -> blade
    try testing.expectEqual(@as(usize, 3), Linked.count);
    try testing.expect(Linked.has(inst.handles[1], inst.handles[0]));
    try testing.expect(Linked.has(inst.handles[2], inst.handles[1]));
    try testing.expect(Linked.has(inst.handles[3], inst.handles[2]));

    // Without a resolver, nesting cannot be satisfied.
    try testing.expectError(error.UnknownPrefab, prefab.instantiate(testing.allocator, &world, &types, &guard, .{}));
    try testing.expectEqual(@as(usize, 4), world.entity_count); // nothing leaked from the failed call

    // Cycle: a -> b -> a.
    var pa = prefab.Prefab.init(testing.allocator);
    try pa.addNested("n", null, "b", &.{});
    try lib.put("a", pa);
    var pb = prefab.Prefab.init(testing.allocator);
    try pb.addNested("n", null, "a", &.{});
    try lib.put("b", pb);
    try testing.expectError(error.NestedPrefabCycle, prefab.instantiate(testing.allocator, &world, &types, lib.get("a").?, .{ .resolver = lib.resolver() }));

    // Override naming a nonexistent nested entity is rejected.
    var bad = prefab.Prefab.init(testing.allocator);
    defer bad.deinit();
    try bad.addNested("h", null, "weapon", &.{.{ .local_id = "nope", .stable_id = stats.stable_id, .field = "hp", .value = .{ .i32_t = 1 } }});
    try testing.expectError(error.UnknownOverrideTarget, prefab.instantiate(testing.allocator, &world, &types, &bad, .{ .resolver = lib.resolver() }));
}

const Linked = struct {
    var pairs: [16]struct { c: engine.EntityHandle, p: engine.EntityHandle } = undefined;
    var count: usize = 0;
    fn reset() void {
        count = 0;
    }
    fn link(_: ?*anyopaque, _: *engine.World, child: engine.EntityHandle, parent: engine.EntityHandle) anyerror!void {
        pairs[count] = .{ .c = child, .p = parent };
        count += 1;
    }
    fn has(c: engine.EntityHandle, p: engine.EntityHandle) bool {
        for (pairs[0..count]) |x| {
            if (std.meta.eql(x.c, c) and std.meta.eql(x.p, p)) return true;
        }
        return false;
    }
};

test "cooked binary round-trips prefabs (nested + overrides) and rejects corruption" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const stats = try makeStatsTypes(&types);

    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try pf.addAssetDependency("project://models/guard.glb");
    try pf.addAssetDependency("project://materials/iron.mat");
    try addStatsEntity(&pf, stats, "body", null, 100);
    try pf.addNested("hand", "body", "weapon", &.{
        .{ .local_id = "blade", .stable_id = stats.stable_id, .field = "hp", .value = .{ .i32_t = 99 } },
        .{ .local_id = "blade", .stable_id = stats.stable_id, .field = "pos", .value = .{ .vec3_t = .{ 1, 2, 3 } } },
    });

    const bytes = try prefab.cooked.cook(testing.allocator, &pf);
    defer testing.allocator.free(bytes);
    var back = try prefab.cooked.load(testing.allocator, bytes);
    defer back.deinit();
    try testing.expectEqual(@as(usize, 2), back.asset_dependencies.items.len);
    try testing.expectEqualStrings("project://models/guard.glb", back.asset_dependencies.items[0]);

    try testing.expectEqual(@as(usize, 2), back.entities.items.len);
    try testing.expectEqualStrings("hand", back.entities.items[1].local_id);
    try testing.expectEqualStrings("body", back.entities.items[1].parent.?);
    const n = back.entities.items[1].nested.?;
    try testing.expectEqualStrings("weapon", n.prefab_name);
    try testing.expectEqual(@as(usize, 2), n.overrides.len);
    try testing.expectEqual(@as(i32, 99), n.overrides[0].value.i32_t);
    try testing.expectEqual([3]f32{ 1, 2, 3 }, n.overrides[1].value.vec3_t);
    // Re-cooking the loaded prefab is byte-identical (stable format).
    const bytes2 = try prefab.cooked.cook(testing.allocator, &back);
    defer testing.allocator.free(bytes2);
    try testing.expectEqualSlices(u8, bytes, bytes2);

    // Any single flipped bit is caught by the checksum.
    const mutated = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(mutated);
    for (0..mutated.len) |i| {
        mutated[i] ^= 0x10;
        try testing.expectError(error.CorruptPrefab, prefab.cooked.load(testing.allocator, mutated));
        mutated[i] ^= 0x10;
    }
    // Truncation and garbage never read out of bounds.
    for (0..bytes.len) |len| {
        if (prefab.cooked.load(testing.allocator, bytes[0..len])) |p| {
            var pp = p;
            pp.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    try testing.expectError(error.CorruptPrefab, prefab.cooked.load(testing.allocator, "not a prefab at all, definitely"));
}

test "prefab JSON dependencies validate, clone, diff, merge, and require an availability resolver" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();

    var from_json = try prefab.json.parsePrefab(testing.allocator, &types,
        \\{"asset_dependencies":["project://models/tree.glb"],"entities":[{"id":"tree"}]}
    );
    defer from_json.deinit();
    try testing.expectEqual(@as(usize, 1), from_json.asset_dependencies.items.len);
    try testing.expectError(error.InvalidAssetDependencyUri, from_json.addAssetDependency("project://"));
    try testing.expectError(error.DuplicateAssetDependency, from_json.addAssetDependency("project://models/tree.glb"));

    var corrupted_dependency = prefab.Prefab.init(testing.allocator);
    defer corrupted_dependency.deinit();
    try corrupted_dependency.addAssetDependency("project://models/tree.glb");
    corrupted_dependency.asset_dependencies.items[0] = "project://";
    try testing.expectError(error.InvalidAssetDependencyUri, prefab.cooked.cook(testing.allocator, &corrupted_dependency));

    var base = try from_json.clone(testing.allocator);
    defer base.deinit();
    var local = try base.clone(testing.allocator);
    defer local.deinit();
    var remote = try base.clone(testing.allocator);
    defer remote.deinit();
    try local.addAssetDependency("project://materials/leaves.mat");

    var changed = try prefab.Prefab.diff(testing.allocator, &base, &local);
    defer changed.deinit();
    try testing.expect(changed.asset_dependencies_changed);

    var merged = try prefab.Prefab.mergeThreeWay(testing.allocator, &base, &local, &remote);
    defer merged.deinit();
    try testing.expectEqual(@as(usize, 2), merged.asset_dependencies.items.len);

    try testing.expectError(error.MissingAssetResolver, prefab.prepare(testing.allocator, &types, &merged, .{}));
    const EmptyResolver = struct {
        fn contains(_: ?*anyopaque, _: []const u8) bool {
            return false;
        }
    };
    try testing.expectError(error.MissingAssetDependency, prefab.prepare(testing.allocator, &types, &merged, .{
        .asset_resolver = .{ .contains = EmptyResolver.contains },
    }));
}

test "merged prefab cooks, loads, and instantiates when parent follows child" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    var base = prefab.Prefab.init(testing.allocator);
    defer base.deinit();
    try base.addEntity("child", null);
    try base.addEntity("parent", null);

    var local = try base.clone(testing.allocator);
    defer local.deinit();
    var remote = try base.clone(testing.allocator);
    defer remote.deinit();
    remote.entities.items[0].parent = try remote.arena.allocator().dupe(u8, "parent");

    var merged = try prefab.Prefab.mergeThreeWay(testing.allocator, &base, &local, &remote);
    defer merged.deinit();
    try testing.expectEqualStrings("child", merged.entities.items[0].local_id);
    try testing.expectEqualStrings("parent", merged.entities.items[0].parent.?);

    const bytes = try prefab.cooked.cook(testing.allocator, &merged);
    defer testing.allocator.free(bytes);
    var loaded = try prefab.cooked.load(testing.allocator, bytes);
    defer loaded.deinit();
    try testing.expectEqualStrings("parent", loaded.entities.items[0].parent.?);

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    link_count = 0;
    var instance = try prefab.instantiate(testing.allocator, &world, &types, &loaded, .{ .link = recordLink });
    defer instance.deinit();
    const child = instance.find(&loaded, "child").?;
    const parent = instance.find(&loaded, "parent").?;
    try testing.expectEqual(@as(usize, 1), link_count);
    try testing.expectEqual(child, links[0].child);
    try testing.expectEqual(parent, links[0].parent);
}

test "cooked load rejects cyclic parent indices" {
    var cycle = prefab.Prefab.init(testing.allocator);
    defer cycle.deinit();
    try cycle.addEntity("a", null);
    try cycle.addEntity("b", null);
    cycle.entities.items[0].parent = try cycle.arena.allocator().dupe(u8, "b");
    cycle.entities.items[1].parent = try cycle.arena.allocator().dupe(u8, "a");

    const bytes = try prefab.cooked.cook(testing.allocator, &cycle);
    defer testing.allocator.free(bytes);
    try testing.expectError(error.ParentCycle, prefab.cooked.load(testing.allocator, bytes));
}

test "region streaming stages oversized plans behind a gate and unloads within budgets" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var streamer = prefab.streaming.CellStreamer.init(testing.allocator);
    defer streamer.deinit();
    try defineStreamRegion(&streamer, 1);

    const token = try streamer.requestRegion(1);
    var ticket = try streamer.preparationTicket(token);
    defer ticket.deinit();
    try testing.expectEqualStrings("scene://test/region", ticket.definition.scene_uri);
    try testing.expect(try streamer.publishPrepared(token, try makeStreamPlan(testing.allocator, 5), .{}));

    const first = try streamer.update(&world, testing.io, .{ .max_entities = 2, .max_operations = 20, .max_work_ns = 0 });
    try testing.expectEqual(@as(usize, 2), first.spawned_entities);
    try testing.expectEqual(prefab.streaming.RegionState.activating, streamer.state(1).?);
    try testing.expectEqual(@as(usize, 0), try countVisibleStreamEntities(&world));
    try testing.expectEqual(@as(usize, 2), world.entity_count);
    try pumpRegion(&streamer, &world, 1, .active, 2);
    try testing.expectEqual(@as(usize, 5), try countVisibleStreamEntities(&world));
    try testing.expectEqual(@as(usize, 5), streamer.owned_entity_count);

    try testing.expect(streamer.beginUnload(1));
    var live_query = try world.query(.{ .read = .{StreamTestComponent} });
    try testing.expectError(error.MutationDuringActiveQuery, streamer.update(&world, testing.io, .{ .max_entities = 1, .max_work_ns = 0 }));
    live_query.deinit();
    try pumpRegion(&streamer, &world, 1, .unloaded, 1);
    try testing.expectEqual(@as(usize, 0), world.entity_count);
    try testing.expectEqual(@as(usize, 0), streamer.owned_entity_count);
}

test "region ownership accounting follows direct gameplay despawns" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 40 });
    defer world.deinit();
    var streamer = prefab.streaming.CellStreamer.init(testing.allocator);
    defer streamer.deinit();
    try defineStreamRegion(&streamer, 41);

    const token = try streamer.requestRegion(41);
    var ticket = try streamer.preparationTicket(token);
    defer ticket.deinit();
    try testing.expect(try streamer.publishPrepared(token, try makeStreamPlan(testing.allocator, 3), .{}));
    try pumpRegion(&streamer, &world, 41, .active, 3);
    try testing.expectEqual(@as(usize, 3), streamer.resourceCounts().owned_entities);

    var query = try world.query(.{ .read = .{StreamTestComponent} });
    const removed = (query.next() orelse return error.TestExpectedEqual).entity;
    query.deinit();
    try testing.expect(try world.despawn(removed));
    try testing.expectEqual(@as(usize, 2), streamer.resourceCounts().owned_entities);

    try testing.expect(streamer.beginUnload(41));
    try pumpRegion(&streamer, &world, 41, .unloaded, 1);
    try testing.expectEqual(@as(usize, 0), streamer.resourceCounts().owned_entities);
    try testing.expectEqual(@as(usize, 0), world.entity_count);
}

test "a local region activation failure does not starve independent regions" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 51 });
    defer world.deinit();
    var streamer = prefab.streaming.CellStreamer.init(testing.allocator);
    defer streamer.deinit();
    try streamer.setLifecycleHooks(.{ .activate_fn = failOneRegion });
    try defineStreamRegion(&streamer, 51);
    try defineStreamRegion(&streamer, 52);

    const failed = try streamer.requestRegion(51);
    var failed_ticket = try streamer.preparationTicket(failed);
    defer failed_ticket.deinit();
    const healthy = try streamer.requestRegion(52);
    var healthy_ticket = try streamer.preparationTicket(healthy);
    defer healthy_ticket.deinit();
    try testing.expect(try streamer.publishPrepared(failed, try makeStreamPlan(testing.allocator, 1), .{}));
    try testing.expect(try streamer.publishPrepared(healthy, try makeStreamPlan(testing.allocator, 1), .{}));

    for (0..32) |_| {
        if (streamer.state(51).? == .failed and streamer.state(52).? == .active and streamer.owned_entity_count == 1) break;
        _ = streamer.update(&world, testing.io, .{ .max_entities = 4, .max_operations = 64, .max_work_ns = 0 }) catch {};
    }
    try testing.expectEqual(prefab.streaming.RegionState.failed, streamer.state(51).?);
    try testing.expectEqual(prefab.streaming.RegionState.active, streamer.state(52).?);
    try testing.expectEqual(@as(usize, 1), streamer.owned_entity_count);
    try testing.expect(streamer.beginUnload(52));
    try pumpRegion(&streamer, &world, 52, .unloaded, 1);
}

test "region dependency validation is iterative for deep chains and detects cycles" {
    var streamer = prefab.streaming.CellStreamer.init(testing.allocator);
    defer streamer.deinit();
    var previous: u128 = 0;
    for (0..512) |index| {
        const id: u128 = @intCast(index + 1);
        var dependency = [_]u128{previous};
        try streamer.defineRegion(.{ .id = id, .scene_uri = "scene://chain", .dependencies = if (index == 0) &.{} else &dependency });
        previous = id;
    }
    const token = try streamer.requestRegion(previous);
    try testing.expect(try streamer.cancelRegion(previous));
    try testing.expect(!streamer.completePreparation(token));

    var cyclic = prefab.streaming.CellStreamer.init(testing.allocator);
    defer cyclic.deinit();
    const to_b = [_]u128{2};
    const to_a = [_]u128{1};
    try cyclic.defineRegion(.{ .id = 1, .scene_uri = "scene://a", .dependencies = &to_b });
    try cyclic.defineRegion(.{ .id = 2, .scene_uri = "scene://b", .dependencies = &to_a });
    try testing.expectError(error.RegionDependencyCycle, cyclic.requestRegion(1));
}

test "region streaming ignores cancelled worker generations and allows a fresh request" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 2 });
    defer world.deinit();
    var streamer = prefab.streaming.CellStreamer.init(testing.allocator);
    defer streamer.deinit();
    try defineStreamRegion(&streamer, 2);

    const stale = try streamer.requestRegion(2);
    var stale_ticket = try streamer.preparationTicket(stale);
    try testing.expect(try streamer.cancelRegion(2));
    try testing.expectError(error.RegionCleanupPending, streamer.requestRegion(2));
    try testing.expect(streamer.completePreparation(stale));
    try testing.expect(!streamer.completePreparation(stale));
    const current = try streamer.requestRegion(2);
    try testing.expect(current.generation > stale.generation);
    var ticket = try streamer.preparationTicket(current);
    defer ticket.deinit();
    try testing.expect(!try streamer.publishPrepared(stale, try makeStreamPlan(testing.allocator, 2), .{}));
    try testing.expectEqual(prefab.streaming.RegionState.preparing, streamer.state(2).?);
    try testing.expect(try streamer.publishPrepared(current, try makeStreamPlan(testing.allocator, 2), .{}));
    stale_ticket.deinit();
    try pumpRegion(&streamer, &world, 2, .active, 8);
    try testing.expect(streamer.beginUnload(2));
    try pumpRegion(&streamer, &world, 2, .unloaded, 8);
}

test "region streaming rolls back failed participant activation without exposing entities" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 3 });
    defer world.deinit();
    var streamer = prefab.streaming.CellStreamer.init(testing.allocator);
    defer streamer.deinit();
    try streamer.setLifecycleHooks(.{ .activate_fn = failRegionParticipants });
    try defineStreamRegion(&streamer, 3);
    const token = try streamer.requestRegion(3);
    var ticket = try streamer.preparationTicket(token);
    defer ticket.deinit();
    try testing.expect(try streamer.publishPrepared(token, try makeStreamPlan(testing.allocator, 4), .{}));

    try testing.expectError(error.ParticipantStartFailed, streamer.update(&world, testing.io, .{ .max_entities = 8, .max_operations = 100, .max_work_ns = 0 }));
    try testing.expectEqual(prefab.streaming.RegionState.failed, streamer.state(3).?);
    try testing.expectEqual(@as(usize, 0), try countVisibleStreamEntities(&world));
    try testing.expectEqual(@as(usize, 4), world.entity_count);
    for (0..8) |_| {
        if (streamer.owned_entity_count == 0) break;
        _ = try streamer.update(&world, testing.io, .{ .max_entities = 1, .max_work_ns = 0 });
    }
    _ = try streamer.update(&world, testing.io, .{ .max_entities = 1, .max_work_ns = 0 });
    // A terminal state is reached only after its staged entities and plan have been released.
    try testing.expectEqual(@as(usize, 0), world.entity_count);
    try testing.expectEqual(@as(usize, 0), streamer.owned_entity_count);
}

test "regions wait for dependencies, preload portal destinations, and tick on game time" {
    const SimulationCounter = struct { calls: usize = 0, elapsed_ms: u64 = 0 };
    const callbacks = struct {
        fn tick(ctx: ?*anyopaque, _: u128, _: prefab.streaming.SimulationTier, elapsed_ms: u64) anyerror!void {
            const counter: *SimulationCounter = @ptrCast(@alignCast(ctx.?));
            counter.calls += 1;
            counter.elapsed_ms += elapsed_ms;
        }
    };
    var counter: SimulationCounter = .{};
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 4 });
    defer world.deinit();
    var streamer = prefab.streaming.CellStreamer.init(testing.allocator);
    defer streamer.deinit();
    try streamer.setLifecycleHooks(.{ .context = &counter, .simulation_tick_fn = callbacks.tick });
    try streamer.defineRegion(.{
        .id = 10,
        .scene_uri = "scene://village",
        .portals = &.{.{ .id = 99, .target_region = 11, .source_anchor = 100, .target_anchor = 101 }},
        .spawn_anchors = &.{.{ .id = 100, .position = .{ 0, 0, 0 } }},
    });
    try streamer.defineRegion(.{
        .id = 11,
        .scene_uri = "scene://interior/inn",
        .dependencies = &.{10},
        .spawn_anchors = &.{.{ .id = 101, .position = .{ 1, 0, 0 } }},
    });
    const village = try streamer.requestRegion(10);
    var village_ticket = try streamer.preparationTicket(village);
    defer village_ticket.deinit();
    try testing.expect(try streamer.publishPrepared(village, try makeStreamPlan(testing.allocator, 1), .{}));
    const interior = try streamer.requestPortalDestination(10, 99);
    try testing.expectEqual(interior, try streamer.requestPortalDestination(10, 99));
    var interior_ticket = try streamer.preparationTicket(interior);
    defer interior_ticket.deinit();
    try testing.expect(try streamer.publishPrepared(interior, try makeStreamPlan(testing.allocator, 1), .{}));
    try pumpRegion(&streamer, &world, 10, .active, 8);
    try pumpRegion(&streamer, &world, 11, .active, 8);
    try testing.expect(streamer.portalReady(10, 99));
    try testing.expect(!streamer.beginUnload(10));
    try testing.expectError(error.RegionHasActiveDependents, streamer.cancelRegion(10));
    try streamer.setSimulationTier(11, .abstract, 0);
    try streamer.advanceGameTime(500);
    try streamer.advanceGameTime(1_000);
    try testing.expectEqual(@as(usize, 2), counter.calls);
    try testing.expectEqual(@as(u64, 1_000), counter.elapsed_ms);

    try streamer.beginShutdown();
    try pumpRegion(&streamer, &world, 10, .unloaded, 2);
    try testing.expectEqual(prefab.streaming.RegionState.unloaded, streamer.state(11).?);
    try testing.expect(streamer.isShutdownComplete());
}

test "region lifecycle retries capture and removes physics navigation and animation participants" {
    const Fixture = struct {
        retained_assets: usize = 0,
        physics_bodies: usize = 0,
        navigation_tiles: usize = 0,
        animators: usize = 0,
        audio_sources: usize = 0,
        ui_prompts: usize = 0,
        deactivations: usize = 0,
        capture_attempts: usize = 0,
    };
    const callbacks = struct {
        fn context(ctx: ?*anyopaque) *Fixture {
            return @ptrCast(@alignCast(ctx.?));
        }
        fn acquire(ctx: ?*anyopaque, _: *const prefab.streaming.RegionDefinition) anyerror!void {
            context(ctx).retained_assets += 1;
        }
        fn release(ctx: ?*anyopaque, _: *const prefab.streaming.RegionDefinition) void {
            context(ctx).retained_assets -= 1;
        }
        fn activate(ctx: ?*anyopaque, _: *engine.World, _: *const prefab.streaming.RegionDefinition, handles: []const engine.EntityHandle) anyerror!void {
            const fixture = context(ctx);
            fixture.physics_bodies += handles.len;
            fixture.navigation_tiles += handles.len;
            fixture.animators += handles.len;
            fixture.audio_sources += handles.len;
            fixture.ui_prompts += handles.len;
        }
        fn deactivate(ctx: ?*anyopaque, _: *engine.World, _: *const prefab.streaming.RegionDefinition, handles: []const engine.EntityHandle) anyerror!void {
            const fixture = context(ctx);
            fixture.deactivations += 1;
            fixture.physics_bodies -= handles.len;
            fixture.navigation_tiles -= handles.len;
            fixture.animators -= handles.len;
            fixture.audio_sources -= handles.len;
            fixture.ui_prompts -= handles.len;
        }
        fn capture(ctx: ?*anyopaque, allocator: std.mem.Allocator, _: *engine.World, _: *const prefab.streaming.RegionDefinition, _: []const engine.EntityHandle) anyerror!?[]u8 {
            const fixture = context(ctx);
            fixture.capture_attempts += 1;
            if (fixture.capture_attempts == 1) return error.PersistenceUnavailable;
            return try allocator.dupe(u8, "persisted-region-state");
        }
    };

    var fixture: Fixture = .{};
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 7 });
    defer world.deinit();
    var streamer = prefab.streaming.CellStreamer.init(testing.allocator);
    defer streamer.deinit();
    try streamer.setLifecycleHooks(.{
        .context = &fixture,
        .acquire_fn = callbacks.acquire,
        .release_fn = callbacks.release,
        .activate_fn = callbacks.activate,
        .deactivate_fn = callbacks.deactivate,
        .capture_state_fn = callbacks.capture,
    });
    try defineStreamRegion(&streamer, 22);
    const token = try streamer.requestRegion(22);
    var ticket = try streamer.preparationTicket(token);
    defer ticket.deinit();
    try testing.expect(try streamer.publishPrepared(token, try makeStreamPlan(testing.allocator, 1), .{}));
    try pumpRegion(&streamer, &world, 22, .active, 8);
    try testing.expectEqual(@as(usize, 1), fixture.retained_assets);
    try testing.expectEqual(@as(usize, 1), fixture.physics_bodies);
    try testing.expectEqual(@as(usize, 1), fixture.navigation_tiles);
    try testing.expectEqual(@as(usize, 1), fixture.animators);
    try testing.expectEqual(@as(usize, 1), fixture.audio_sources);
    try testing.expectEqual(@as(usize, 1), fixture.ui_prompts);

    try testing.expect(streamer.beginUnload(22));
    _ = try streamer.update(&world, testing.io, .{ .max_operations = 1, .max_work_ns = 0 });
    try testing.expectEqual(@as(usize, 0), fixture.physics_bodies);
    try testing.expectEqual(@as(usize, 0), fixture.navigation_tiles);
    try testing.expectEqual(@as(usize, 0), fixture.animators);
    try testing.expectEqual(@as(usize, 0), fixture.audio_sources);
    try testing.expectEqual(@as(usize, 0), fixture.ui_prompts);
    try testing.expectError(error.PersistenceUnavailable, streamer.update(&world, testing.io, .{ .max_operations = 1, .max_work_ns = 0 }));
    try testing.expectEqual(prefab.streaming.RegionState.deactivating, streamer.state(22).?);
    try testing.expectEqual(@as(usize, 1), world.entity_count);
    try testing.expectEqual(@as(usize, 1), fixture.deactivations);

    try pumpRegion(&streamer, &world, 22, .unloaded, 1);
    try testing.expectEqual(@as(usize, 2), fixture.capture_attempts);
    try testing.expectEqual(@as(usize, 0), fixture.retained_assets);
    try testing.expectEqualStrings("persisted-region-state", streamer.regionState(22).?.payload);
    try testing.expectEqual(@as(usize, 0), world.entity_count);
}

test "region streaming rejects prepared plans beyond the shared staging budget" {
    var streamer = prefab.streaming.CellStreamer.initWithOptions(testing.allocator, .{ .max_owned_entities = 8, .max_staged_entities = 10 });
    defer streamer.deinit();
    try defineStreamRegion(&streamer, 27);
    try defineStreamRegion(&streamer, 28);
    try defineStreamRegion(&streamer, 32);
    const first = try streamer.requestRegion(27);
    var first_ticket = try streamer.preparationTicket(first);
    defer first_ticket.deinit();
    const second = try streamer.requestRegion(28);
    var second_ticket = try streamer.preparationTicket(second);
    defer second_ticket.deinit();
    try testing.expect(try streamer.publishPrepared(first, try makeStreamPlan(testing.allocator, 3), .{}));
    try testing.expectError(error.RegionExceedsCapacity, streamer.publishPrepared(second, try makeStreamPlan(testing.allocator, 3), .{}));
    try testing.expectEqual(prefab.streaming.RegionState.failed, streamer.state(28).?);
    try testing.expectEqual(@as(usize, 6), streamer.reserved_staged_entities);
    const oversized = try streamer.requestRegion(32);
    var oversized_ticket = try streamer.preparationTicket(oversized);
    defer oversized_ticket.deinit();
    try testing.expectError(error.RegionExceedsCapacity, streamer.publishPrepared(oversized, try makeStreamPlan(testing.allocator, 6), .{}));
    try testing.expect(try streamer.cancelRegion(27));
    try testing.expectEqual(@as(usize, 0), streamer.reserved_staged_entities);
}

test "region streaming reserves concurrent ownership capacity" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 8 });
    defer world.deinit();
    var streamer = prefab.streaming.CellStreamer.initWithOptions(testing.allocator, .{ .max_owned_entities = 4, .max_staged_entities = 12 });
    defer streamer.deinit();
    try defineStreamRegion(&streamer, 23);
    try defineStreamRegion(&streamer, 24);
    const first = try streamer.requestRegion(23);
    var first_ticket = try streamer.preparationTicket(first);
    defer first_ticket.deinit();
    const second = try streamer.requestRegion(24);
    var second_ticket = try streamer.preparationTicket(second);
    defer second_ticket.deinit();
    try testing.expect(try streamer.publishPrepared(first, try makeStreamPlan(testing.allocator, 3), .{}));
    try testing.expect(try streamer.publishPrepared(second, try makeStreamPlan(testing.allocator, 3), .{}));

    try pumpRegion(&streamer, &world, 23, .active, 8);
    try testing.expectEqual(prefab.streaming.RegionState.ready, streamer.state(24).?);
    try testing.expectEqual(@as(usize, 3), streamer.owned_entity_count);
    try testing.expect(streamer.beginUnload(23));
    try pumpRegion(&streamer, &world, 23, .unloaded, 2);
    try pumpRegion(&streamer, &world, 24, .active, 8);
    try testing.expectEqual(@as(usize, 3), streamer.owned_entity_count);
    try testing.expect(streamer.beginUnload(24));
    try pumpRegion(&streamer, &world, 24, .unloaded, 2);
    try testing.expectEqual(@as(usize, 0), world.entity_count);
}

test "region update shares operation budget fairly across ready regions" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 9 });
    defer world.deinit();
    var streamer = prefab.streaming.CellStreamer.initWithOptions(testing.allocator, .{ .max_owned_entities = 6, .max_staged_entities = 12 });
    defer streamer.deinit();
    try defineStreamRegion(&streamer, 25);
    try defineStreamRegion(&streamer, 26);
    const first = try streamer.requestRegion(25);
    var first_ticket = try streamer.preparationTicket(first);
    defer first_ticket.deinit();
    const second = try streamer.requestRegion(26);
    var second_ticket = try streamer.preparationTicket(second);
    defer second_ticket.deinit();
    try testing.expect(try streamer.publishPrepared(first, try makeStreamPlan(testing.allocator, 3), .{}));
    try testing.expect(try streamer.publishPrepared(second, try makeStreamPlan(testing.allocator, 3), .{}));

    const report = try streamer.update(&world, testing.io, .{ .max_entities = 2, .max_operations = 4, .max_work_ns = 0 });
    try testing.expectEqual(@as(usize, 2), report.spawned_entities);
    try testing.expectEqual(@as(usize, 1), streamer.progress(25).?.completed_entities);
    try testing.expectEqual(@as(usize, 1), streamer.progress(26).?.completed_entities);
    try pumpRegion(&streamer, &world, 25, .active, 8);
    try pumpRegion(&streamer, &world, 26, .active, 8);
    try testing.expectEqual(@as(usize, 6), streamer.owned_entity_count);
    try testing.expect(streamer.beginUnload(25));
    try testing.expect(streamer.beginUnload(26));
    try pumpRegion(&streamer, &world, 25, .unloaded, 2);
    try pumpRegion(&streamer, &world, 26, .unloaded, 2);
}

test "abstract simulation catches up unloaded region state deterministically across save restore" {
    const Counter = struct { calls: usize = 0, elapsed_ms: u64 = 0 };
    const callbacks = struct {
        fn tick(ctx: ?*anyopaque, _: u128, tier: prefab.streaming.SimulationTier, elapsed_ms: u64) anyerror!void {
            try testing.expectEqual(prefab.streaming.SimulationTier.abstract, tier);
            const counter: *Counter = @ptrCast(@alignCast(ctx.?));
            counter.calls += 1;
            counter.elapsed_ms += elapsed_ms;
        }
    };

    var first_counter: Counter = .{};
    var source = prefab.streaming.CellStreamer.init(testing.allocator);
    defer source.deinit();
    try source.setLifecycleHooks(.{ .context = &first_counter, .simulation_tick_fn = callbacks.tick });
    try source.defineRegion(.{ .id = 29, .scene_uri = "scene://offline-farm", .simulation = .{ .tier = .abstract } });
    try source.advanceGameTime(500);
    try source.advanceGameTime(500);
    try source.advanceGameTime(1_500);
    try testing.expectEqual(@as(usize, 2), first_counter.calls);
    try testing.expectEqual(@as(u64, 1_500), first_counter.elapsed_ms);
    const snapshots = try source.exportRegionStates(testing.allocator);
    defer prefab.streaming.CellStreamer.freeRegionStates(testing.allocator, snapshots);
    try testing.expectEqual(@as(u64, 1_500), snapshots[0].simulation_time_ms);

    var restored_counter: Counter = .{};
    var restored = prefab.streaming.CellStreamer.init(testing.allocator);
    defer restored.deinit();
    try restored.setLifecycleHooks(.{ .context = &restored_counter, .simulation_tick_fn = callbacks.tick });
    try restored.defineRegion(.{ .id = 29, .scene_uri = "scene://offline-farm", .simulation = .{ .tier = .abstract } });
    try restored.restoreRegionState(.{
        .id = snapshots[0].id,
        .schema_version = snapshots[0].schema_version,
        .payload = snapshots[0].payload,
        .simulation_time_ms = snapshots[0].simulation_time_ms,
    });
    try restored.advanceGameTime(1_750);
    try testing.expectEqual(@as(usize, 1), restored_counter.calls);
    try testing.expectEqual(@as(u64, 250), restored_counter.elapsed_ms);
}

test "region transfer preserves entity GUID and detached persistent entities survive unload" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 5 });
    defer world.deinit();
    var streamer = prefab.streaming.CellStreamer.init(testing.allocator);
    defer streamer.deinit();
    try defineStreamRegion(&streamer, 20);
    try defineStreamRegion(&streamer, 21);
    const first = try streamer.requestRegion(20);
    var first_ticket = try streamer.preparationTicket(first);
    defer first_ticket.deinit();
    try testing.expect(try streamer.publishPrepared(first, try makeStreamPlan(testing.allocator, 1), .{}));
    const second = try streamer.requestRegion(21);
    var second_ticket = try streamer.preparationTicket(second);
    defer second_ticket.deinit();
    try testing.expect(try streamer.publishPrepared(second, try makeStreamPlan(testing.allocator, 1), .{}));
    try pumpRegion(&streamer, &world, 20, .active, 8);
    try pumpRegion(&streamer, &world, 21, .active, 8);

    var query = try world.query(.{ .read = .{StreamTestComponent} });
    const player = query.next().?.entity;
    query.deinit();
    const guid = world.getGuid(player).?;
    try streamer.transferEntity(&world, player, 20, 21);
    try testing.expectEqual(guid, world.getGuid(player).?);
    try testing.expectEqual(@as(usize, 2), world.entity_count);
    try streamer.detachPersistentEntity(&world, player, 21);

    try testing.expect(streamer.beginUnload(20));
    try pumpRegion(&streamer, &world, 20, .unloaded, 2);
    try testing.expect(streamer.beginUnload(21));
    try pumpRegion(&streamer, &world, 21, .unloaded, 2);
    try testing.expect(world.isAlive(player) and world.isVisible(player));
    try testing.expectEqual(guid, world.getGuid(player).?);
    try testing.expectEqual(@as(usize, 1), try countVisibleStreamEntities(&world));
    _ = try world.despawn(player);
}

test "unloaded region state exports and restores through preparation tickets" {
    var source = prefab.streaming.CellStreamer.init(testing.allocator);
    defer source.deinit();
    try defineStreamRegion(&source, 30);
    try defineStreamRegion(&source, 31);
    try source.setRegionState(30, 2, "farm-progress-v2");
    try source.setRegionState(31, 1, "village-progress-v1");
    const snapshots = try source.exportRegionStates(testing.allocator);
    defer prefab.streaming.CellStreamer.freeRegionStates(testing.allocator, snapshots);
    try testing.expectEqual(@as(usize, 2), snapshots.len);
    try testing.expectEqual(@as(u128, 30), snapshots[0].id);

    var restored = prefab.streaming.CellStreamer.init(testing.allocator);
    defer restored.deinit();
    try defineStreamRegion(&restored, 30);
    try restored.restoreRegionState(.{
        .id = 30,
        .schema_version = snapshots[0].schema_version,
        .payload = snapshots[0].payload,
        .simulation_time_ms = snapshots[0].simulation_time_ms,
    });
    const token = try restored.requestRegion(30);
    var ticket = try restored.preparationTicket(token);
    defer ticket.deinit();
    try testing.expectEqual(@as(u32, 2), ticket.state_schema_version);
    try testing.expectEqualStrings("farm-progress-v2", ticket.state_payload);
    try testing.expectEqual(snapshots[0].simulation_time_ms, ticket.simulation_time_ms);
    try testing.expect(restored.failPreparation(token, error.FixturePreparationFailed));
}

test "region lifecycle remains bounded across repeated traversals" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 6 });
    defer world.deinit();
    var streamer = prefab.streaming.CellStreamer.initWithOptions(testing.allocator, .{ .max_owned_entities = 8, .max_staged_entities = 8 });
    defer streamer.deinit();
    try defineStreamRegion(&streamer, 40);
    for (0..100) |_| {
        const token = try streamer.requestRegion(40);
        var ticket = try streamer.preparationTicket(token);
        try testing.expect(try streamer.publishPrepared(token, try makeStreamPlan(testing.allocator, 4), .{}));
        ticket.deinit();
        try pumpRegion(&streamer, &world, 40, .active, 2);
        try testing.expectEqual(@as(usize, 4), streamer.resourceCounts().owned_entities);
        try testing.expect(streamer.beginUnload(40));
        try pumpRegion(&streamer, &world, 40, .unloaded, 2);
        const counts = streamer.resourceCounts();
        try testing.expectEqual(@as(usize, 0), counts.owned_entities);
        try testing.expectEqual(@as(usize, 0), counts.staged_entities);
        try testing.expectEqual(@as(usize, 0), counts.reserved_staged_entities);
        try testing.expectEqual(@as(usize, 0), counts.reserved_owned_entities);
        try testing.expectEqual(@as(usize, 0), world.entity_count);
    }
    try streamer.beginShutdown();
    try testing.expect(streamer.isShutdownComplete());
}

test "fuzz: the cooked loader never crashes or reads out of bounds on mutated or random input" {
    var types = engine.TypeRegistry.init(testing.allocator);
    defer types.deinit();
    const stats = try makeStatsTypes(&types);
    var pf = prefab.Prefab.init(testing.allocator);
    defer pf.deinit();
    try addStatsEntity(&pf, stats, "a", null, 1);
    try addStatsEntity(&pf, stats, "b", "a", 2);
    try pf.addNested("n", "a", "other", &.{.{ .local_id = "x", .stable_id = stats.stable_id, .field = "hp", .value = .{ .vec3_t = .{ 1, 2, 3 } } }});
    const good = try prefab.cooked.cook(testing.allocator, &pf);
    defer testing.allocator.free(good);

    const iterations: u64 = blk: {
        const raw = std.testing.environ.getAlloc(testing.allocator, "ZENGY_FUZZ_ITER") catch break :blk 2000;
        defer testing.allocator.free(raw);
        break :blk std.fmt.parseInt(u64, raw, 10) catch 2000;
    };
    var prng = std.Random.DefaultPrng.init(0x5EED);
    const rng = prng.random();
    const buf = try testing.allocator.alloc(u8, good.len + 64);
    defer testing.allocator.free(buf);

    for (0..iterations) |_| {
        // Mutate a valid file in a few places, then *repair the checksum* so the structural
        // parser (not just the CRC) is exercised.
        const len = good.len;
        @memcpy(buf[0..len], good);
        const flips = rng.intRangeAtMost(usize, 1, 4);
        for (0..flips) |_| buf[rng.uintLessThan(usize, len - 4)] = rng.int(u8);
        const crc = std.hash.Crc32.hash(buf[0 .. len - 4]);
        std.mem.writeInt(u32, buf[len - 4 ..][0..4], crc, .little);
        if (prefab.cooked.load(testing.allocator, buf[0..len])) |loaded| {
            var l = loaded;
            l.deinit();
        } else |_| {}

        // Pure noise of random length with a valid CRC trailer.
        const n = rng.intRangeAtMost(usize, 8, buf.len);
        rng.bytes(buf[0..n]);
        @memcpy(buf[0..4], "ZPFB");
        std.mem.writeInt(u32, buf[n - 4 ..][0..4], std.hash.Crc32.hash(buf[0 .. n - 4]), .little);
        if (prefab.cooked.load(testing.allocator, buf[0..n])) |loaded| {
            var l = loaded;
            l.deinit();
        } else |_| {}
    }
}
