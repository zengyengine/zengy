//! Reload tests (A06.5). A `.zsn` scene reloaded into a live instance keeps the local overrides that the author did not
//! also change, reports the conflicts it keeps, never writes runtime-owned fields, spawns added nodes under their parent,
//! despawns removed nodes by policy, rejects structural changes, and fails without any change at every allocation
//! failure. Also covers the `EntityGuid` each local id maps to (`SceneInstance.findGuid`).

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scene = @import("scene");
const assets = @import("assets");

const composition = scene.composition;
const graph = scene.graph;
const TypeRef = composition.TypeRef;
const Definition = composition.Definition;

const Health = struct {
    pub const reflection = .{
        .namespace = "test",
        .name = "Health",
        .version = 1,
        .fields = .{ .current = .{ .min = 0 }, .maximum = .{ .min = 1 } },
    };
    current: f32 = 1,
    maximum: f32 = 1,
};

const Weapon = struct {
    pub const reflection = .{
        .namespace = "test",
        .name = "Weapon",
        .version = 1,
        .fields = .{ .damage = .{ .max = 1000 } },
    };
    damage: u32 = 10,
};

/// Runtime-owned ammo: `transient` keeps it out of every definition, so only the World decides its value.
const Gauge = struct {
    pub const reflection = .{
        .namespace = "test",
        .name = "Gauge",
        .version = 1,
        .fields = .{ .ammo = .{ .transient = true } },
    };
    ammo: u32 = 0,
    level: u32 = 1,
};

const Mesh = struct { vertices: u32 };

/// Managed component: it holds an asset lease, so a load that adds it needs an asset scope.
const Model = struct {
    pub const reflection = .{ .namespace = "test", .name = "Model", .version = 1 };
    mesh: assets.AssetLease(Mesh) = .{},
    tag: u32 = 0,
};

const OwnedBy = struct {
    pub const relationship = .{};
};

const health_ref: TypeRef = .{ .namespace = "test", .name = "Health" };
const weapon_ref: TypeRef = .{ .namespace = "test", .name = "Weapon" };
const gauge_ref: TypeRef = .{ .namespace = "test", .name = "Gauge" };
const owned_by_ref: TypeRef = .{ .namespace = "test", .name = "OwnedBy" };

const component_bindings = [_]composition.ComponentBinding{
    composition.componentBinding(Health),
    composition.componentBinding(Weapon),
    composition.componentBinding(Gauge),
    composition.componentBinding(Model),
};
const relation_bindings = [_]composition.RelationBinding{
    composition.relationBinding(OwnedBy, owned_by_ref),
};
const catalog: composition.Catalog = .{
    .components = &component_bindings,
    .relations = &relation_bindings,
};

const base_zsn =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy {
    \\        test.Health@1 { current: 100, maximum: 100 }
    \\        entity weapon { test.Weapon@1 { damage: 10 } }
    \\    }
    \\}
;

const max_150_zsn =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy {
    \\        test.Health@1 { current: 100, maximum: 150 }
    \\        entity weapon { test.Weapon@1 { damage: 10 } }
    \\    }
    \\}
;

const weapon_20_zsn =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy {
    \\        test.Health@1 { current: 100, maximum: 100 }
    \\        entity weapon { test.Weapon@1 { damage: 20 } }
    \\    }
    \\}
;

const weapon_15_zsn =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy {
    \\        test.Health@1 { current: 100, maximum: 100 }
    \\        entity weapon { test.Weapon@1 { damage: 15 } }
    \\    }
    \\}
;

const no_weapon_zsn =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy { test.Health@1 { current: 100, maximum: 100 } }
    \\}
;

const weapon_at_root_zsn =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy { test.Health@1 { current: 100, maximum: 100 } }
    \\    entity weapon { test.Weapon@1 { damage: 10 } }
    \\}
;

const shield_zsn =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy {
    \\        test.Health@1 { current: 100, maximum: 100 }
    \\        entity weapon { test.Weapon@1 { damage: 10 } }
    \\        entity shield { test.Health@1 { current: 5, maximum: 5 } }
    \\    }
    \\}
;

const gauge_level_1_zsn =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy {
    \\        test.Health@1 { current: 100, maximum: 100 }
    \\        test.Gauge@1 { level: 1 }
    \\        entity weapon { test.Weapon@1 { damage: 10 } }
    \\    }
    \\}
;

const gauge_level_2_zsn =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy {
    \\        test.Health@1 { current: 100, maximum: 100 }
    \\        test.Gauge@1 { level: 2 }
    \\        entity weapon { test.Weapon@1 { damage: 10 } }
    \\    }
    \\}
;

const relation_zsn =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy {
    \\        test.Health@1 { current: 100, maximum: 100 }
    \\        relation test.OwnedBy@1 -> @entity(weapon);
    \\        entity weapon { test.Weapon@1 { damage: 10 } }
    \\    }
    \\}
;

const model_weapon_zsn =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy {
    \\        test.Health@1 { current: 100, maximum: 150 }
    \\        entity weapon {
    \\            test.Weapon@1 { damage: 10 }
    \\            test.Model@1 { mesh: @asset("project://models/house.bin"), tag: 4 }
    \\        }
    \\    }
    \\}
;

const combined_zsn =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy {
    \\        test.Health@1 { current: 100, maximum: 150 }
    \\        entity weapon { test.Weapon@1 { damage: 20 } }
    \\        entity shield { test.Health@1 { current: 5, maximum: 5 } }
    \\    }
    \\}
;

/// The World and relation registry a scene instance lives in. Keep it in place once `ctx` has been taken.
const Harness = struct {
    world: engine.World,
    relations: engine.relationships.Registry,

    fn init(allocator: std.mem.Allocator) Harness {
        return .{
            .world = engine.World.init(allocator, .{ .index = 0, .generation = 1 }),
            .relations = engine.relationships.Registry.init(allocator),
        };
    }

    fn deinit(self: *Harness) void {
        self.relations.deinit();
        self.world.deinit();
    }

    fn ctx(self: *Harness) composition.LoadContext {
        return .{ .world = &self.world, .relations = &self.relations, .catalog = &catalog };
    }
};

fn parse(allocator: std.mem.Allocator, text: []const u8) !Definition {
    return composition.zsn.parse(allocator, text, &catalog, .{}, null);
}

/// Fails unless `definition` has the fingerprint `expected`.
fn expectDigest(allocator: std.mem.Allocator, expected: composition.Fingerprint, definition: *const Definition) !void {
    const actual = try definition.fingerprint(allocator);
    try testing.expectEqualSlices(u8, &expected, &actual);
}

/// Included documents served from memory, standing in for the files an include names. The entries can change
/// between two parses, which is how a changed file reaches a reload.
const MemoryDocuments = struct {
    entries: []Entry,

    const Entry = struct {
        reference: []const u8,
        text: []const u8,
    };

    fn resolve(context: ?*anyopaque, reference: []const u8) composition.zsn.ResolveError![]const u8 {
        const documents: *MemoryDocuments = @ptrCast(@alignCast(context.?));
        for (documents.entries) |entry| {
            if (std.mem.eql(u8, entry.reference, reference)) return entry.text;
        }
        return error.NotFound;
    }

    fn resolver(self: *MemoryDocuments) composition.zsn.Resolver {
        return .{ .context = self, .resolve = resolve };
    }
};

const include_reference = "project://scenes/enemy.zsn#Enemy";

/// The included enemy as it is first loaded: a weapon of damage 15.
const enemy_on_disk =
    \\zsn 2;
    \\scene Enemy(health: f32 = 100) {
    \\    entity enemy {
    \\        test.Health@1 { current: $health, maximum: $health }
    \\        entity weapon {
    \\            test.Weapon@1 { damage: 15 }
    \\            relation required test.OwnedBy@1 -> @entity("enemy");
    \\        }
    \\    }
    \\}
;

/// The same file after its author saved a new weapon damage.
const enemy_changed_on_disk =
    \\zsn 2;
    \\scene Enemy(health: f32 = 100) {
    \\    entity enemy {
    \\        test.Health@1 { current: $health, maximum: $health }
    \\        entity weapon {
    \\            test.Weapon@1 { damage: 20 }
    \\            relation required test.OwnedBy@1 -> @entity("enemy");
    \\        }
    \\    }
    \\}
;

/// The top-level scene includes the enemy at its top level.
const elite_with_include =
    \\zsn 2;
    \\scene Elite {
    \\    include "project://scenes/enemy.zsn#Enemy" as base(health: 150);
    \\}
;

/// The same include placed inside an entity, so its root becomes a child of `guard`.
const guarded_with_include =
    \\zsn 2;
    \\scene Guarded {
    \\    entity guard {
    \\        include "project://scenes/enemy.zsn#Enemy" as base(health: 150);
    \\    }
    \\}
;

/// Parses `text` with the in-memory documents as its include resolver. The caller releases the definition.
fn parseWithIncludes(allocator: std.mem.Allocator, text: []const u8, documents: *MemoryDocuments) !Definition {
    return composition.zsn.parse(allocator, text, &catalog, .{ .resolver = documents.resolver() }, null);
}

test "an include whose file changes on disk reloads into the live instance" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var entries = [_]MemoryDocuments.Entry{.{ .reference = include_reference, .text = enemy_on_disk }};
    var documents: MemoryDocuments = .{ .entries = &entries };
    var base = try parseWithIncludes(testing.allocator, elite_with_include, &documents);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const weapon = instance.find("base.weapon").?;
    try testing.expectEqual(@as(u32, 15), h.world.getConst(weapon, Weapon).?.damage);

    // The included file changes, and the scene is parsed again through the same resolver.
    entries[0].text = enemy_changed_on_disk;
    var next = try parseWithIncludes(testing.allocator, elite_with_include, &documents);
    defer next.deinit();
    var report = composition.ReloadReport.init(testing.allocator);
    defer report.deinit();
    try instance.reload(h.ctx(), &next, .{}, &report);

    try testing.expectEqual(@as(u32, 20), h.world.getConst(weapon, Weapon).?.damage);
    try testing.expectEqual(@as(usize, 0), report.conflicts.items.len);
    try testing.expectEqual(@as(u64, 1), instance.revision);
    try expectDigest(testing.allocator, try next.fingerprint(testing.allocator), &instance.authored);
}

test "a local override of an included field survives a change to the include on disk and is reported" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var entries = [_]MemoryDocuments.Entry{.{ .reference = include_reference, .text = enemy_on_disk }};
    var documents: MemoryDocuments = .{ .entries = &entries };
    var base = try parseWithIncludes(testing.allocator, elite_with_include, &documents);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const weapon = instance.find("base.weapon").?;

    var local = try instance.apply(h.ctx(), .{}, &.{.{ .set = .{
        .node = "base.weapon",
        .component = weapon_ref,
        .path = "damage",
        .value = .{ .unsigned = 33 },
    } }});
    local.deinit();

    entries[0].text = enemy_changed_on_disk;
    var next = try parseWithIncludes(testing.allocator, elite_with_include, &documents);
    defer next.deinit();
    var report = composition.ReloadReport.init(testing.allocator);
    defer report.deinit();
    try instance.reload(h.ctx(), &next, .{}, &report);

    // The author and the local value both changed the field, so the local value stays and the conflict is reported.
    try testing.expectEqual(@as(u32, 33), h.world.getConst(weapon, Weapon).?.damage);
    try testing.expectEqual(@as(usize, 1), report.conflicts.items.len);
}

test "an include inside an entity keeps its parent through a reload of the included file" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var entries = [_]MemoryDocuments.Entry{.{ .reference = include_reference, .text = enemy_on_disk }};
    var documents: MemoryDocuments = .{ .entries = &entries };
    var base = try parseWithIncludes(testing.allocator, guarded_with_include, &documents);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const weapon = instance.find("base.weapon").?;

    entries[0].text = enemy_changed_on_disk;
    var next = try parseWithIncludes(testing.allocator, guarded_with_include, &documents);
    defer next.deinit();
    var report = composition.ReloadReport.init(testing.allocator);
    defer report.deinit();
    // A reload that moved the included root would fail with UnsupportedStructuralChange, so success shows the parent held.
    try instance.reload(h.ctx(), &next, .{}, &report);

    try testing.expectEqual(@as(u32, 20), h.world.getConst(weapon, Weapon).?.damage);
    try testing.expectEqual(@as(usize, 0), report.conflicts.items.len);
    try expectDigest(testing.allocator, try next.fingerprint(testing.allocator), &instance.authored);
}

test "an authored field changed without a local override is updated on reload" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var base = try parse(testing.allocator, base_zsn);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const enemy = instance.find("enemy").?;

    var next = try parse(testing.allocator, max_150_zsn);
    defer next.deinit();
    var report = composition.ReloadReport.init(testing.allocator);
    defer report.deinit();
    try instance.reload(h.ctx(), &next, .{}, &report);

    try testing.expectEqual(@as(f32, 150), h.world.getConst(enemy, Health).?.maximum);
    try testing.expectEqual(@as(usize, 0), report.conflicts.items.len);
    try testing.expectEqual(@as(u64, 1), instance.revision);
    try expectDigest(testing.allocator, try next.fingerprint(testing.allocator), &instance.authored);
}

test "a local override is kept, and the author's conflicting change to the same field is reported" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var base = try parse(testing.allocator, base_zsn);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const weapon = instance.find("weapon").?;

    var local = try instance.apply(h.ctx(), .{}, &.{.{ .set = .{
        .node = "weapon",
        .component = weapon_ref,
        .path = "damage",
        .value = .{ .unsigned = 15 },
    } }});
    local.deinit();

    var next = try parse(testing.allocator, weapon_20_zsn);
    defer next.deinit();
    var report = composition.ReloadReport.init(testing.allocator);
    defer report.deinit();
    try instance.reload(h.ctx(), &next, .{}, &report);

    try testing.expectEqual(@as(u32, 15), h.world.getConst(weapon, Weapon).?.damage);
    try testing.expectEqual(@as(usize, 1), report.conflicts.items.len);
    const conflict = report.conflicts.items[0];
    try testing.expectEqual(composition.ReloadConflictKind.field_conflict, conflict.kind);
    try testing.expectEqualStrings("weapon", conflict.node);
    try testing.expectEqualStrings("test.Weapon@1", conflict.component);
    try testing.expectEqualStrings("damage", conflict.field);
}

test "a local override that already equals the new authored value converges without a conflict" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var base = try parse(testing.allocator, base_zsn);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const weapon = instance.find("weapon").?;

    var local = try instance.apply(h.ctx(), .{}, &.{.{ .set = .{
        .node = "weapon",
        .component = weapon_ref,
        .path = "damage",
        .value = .{ .unsigned = 15 },
    } }});
    local.deinit();

    var next = try parse(testing.allocator, weapon_15_zsn);
    defer next.deinit();
    var report = composition.ReloadReport.init(testing.allocator);
    defer report.deinit();
    try instance.reload(h.ctx(), &next, .{}, &report);

    try testing.expectEqual(@as(u32, 15), h.world.getConst(weapon, Weapon).?.damage);
    try testing.expectEqual(@as(usize, 0), report.conflicts.items.len);
}

test "runtime-owned fields keep the World's value across a reload and across a later patch" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var base = try parse(testing.allocator, gauge_level_1_zsn);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const enemy = instance.find("enemy").?;
    try h.world.set(enemy, Gauge, .{ .ammo = 7, .level = 1 });

    var next = try parse(testing.allocator, gauge_level_2_zsn);
    defer next.deinit();
    try instance.reload(h.ctx(), &next, .{}, null);
    const after_reload = h.world.getConst(enemy, Gauge).?;
    try testing.expectEqual(@as(u32, 7), after_reload.ammo);
    try testing.expectEqual(@as(u32, 2), after_reload.level);

    var undo = try instance.apply(h.ctx(), .{}, &.{.{ .set = .{
        .node = "enemy",
        .component = gauge_ref,
        .path = "level",
        .value = .{ .unsigned = 3 },
    } }});
    undo.deinit();
    try testing.expectEqual(@as(u32, 7), h.world.getConst(enemy, Gauge).?.ammo);
    try testing.expectEqual(@as(u32, 3), h.world.getConst(enemy, Gauge).?.level);
}

test "an added node is spawned and attached under its parent" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var base = try parse(testing.allocator, base_zsn);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const enemy = instance.find("enemy").?;

    var next = try parse(testing.allocator, shield_zsn);
    defer next.deinit();
    var report = composition.ReloadReport.init(testing.allocator);
    defer report.deinit();
    try instance.reload(h.ctx(), &next, .{}, &report);

    const shield = instance.find("shield").?;
    try testing.expectEqual(enemy.toU64(), graph.parentOf(&h.world, shield).?.toU64());
    try testing.expectEqual(@as(f32, 5), h.world.getConst(shield, Health).?.current);
    try testing.expectEqual(@as(usize, 0), report.conflicts.items.len);
}

test "a removed node is despawned when neither it nor its subtree has a local override" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var base = try parse(testing.allocator, base_zsn);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const weapon = instance.find("weapon").?;

    var next = try parse(testing.allocator, no_weapon_zsn);
    defer next.deinit();
    var report = composition.ReloadReport.init(testing.allocator);
    defer report.deinit();
    try instance.reload(h.ctx(), &next, .{}, &report);

    try testing.expect(instance.find("weapon") == null);
    try testing.expect(!h.world.isAlive(weapon));
    try testing.expectEqual(@as(usize, 0), report.conflicts.items.len);
}

test "a removed node with a local override is kept and reported" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var base = try parse(testing.allocator, base_zsn);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const weapon = instance.find("weapon").?;

    var local = try instance.apply(h.ctx(), .{}, &.{.{ .set = .{
        .node = "weapon",
        .component = weapon_ref,
        .path = "damage",
        .value = .{ .unsigned = 15 },
    } }});
    local.deinit();

    var next = try parse(testing.allocator, no_weapon_zsn);
    defer next.deinit();
    var report = composition.ReloadReport.init(testing.allocator);
    defer report.deinit();
    try instance.reload(h.ctx(), &next, .{}, &report);

    try testing.expect(h.world.isAlive(weapon));
    try testing.expectEqual(weapon.toU64(), instance.find("weapon").?.toU64());
    try testing.expectEqual(@as(usize, 1), report.conflicts.items.len);
    try testing.expectEqual(composition.ReloadConflictKind.removal_blocked, report.conflicts.items[0].kind);
    try testing.expectEqualStrings("weapon", report.conflicts.items[0].node);
}

test "the keep policy keeps every removed node and reports it" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var base = try parse(testing.allocator, base_zsn);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const weapon = instance.find("weapon").?;

    var next = try parse(testing.allocator, no_weapon_zsn);
    defer next.deinit();
    var report = composition.ReloadReport.init(testing.allocator);
    defer report.deinit();
    try instance.reload(h.ctx(), &next, .{ .removed_nodes = .keep }, &report);

    try testing.expect(h.world.isAlive(weapon));
    try testing.expectEqual(@as(usize, 1), report.conflicts.items.len);
    try testing.expectEqual(composition.ReloadConflictKind.removal_blocked, report.conflicts.items[0].kind);
}

test "a structural change is rejected and the instance keeps its state" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var base = try parse(testing.allocator, base_zsn);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const weapon = instance.find("weapon").?;
    const before = try instance.definition.fingerprint(testing.allocator);

    // The weapon moves from under the enemy to the root: its parent changed, so the reload is refused.
    var next = try parse(testing.allocator, weapon_at_root_zsn);
    defer next.deinit();
    try testing.expectError(error.UnsupportedStructuralChange, instance.reload(h.ctx(), &next, .{}, null));

    try testing.expectEqual(@as(u64, 0), instance.revision);
    try expectDigest(testing.allocator, before, &instance.definition);
    try testing.expectEqual(weapon.toU64(), instance.find("weapon").?.toU64());
    try testing.expectEqual(instance.find("enemy").?.toU64(), graph.parentOf(&h.world, weapon).?.toU64());
}

test "a node removed locally is not restored by a reload that still has it" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var base = try parse(testing.allocator, base_zsn);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();

    var local = try instance.apply(h.ctx(), .{}, &.{.{ .remove_child = "weapon" }});
    local.deinit();
    try testing.expect(instance.find("weapon") == null);

    var next = try parse(testing.allocator, base_zsn);
    defer next.deinit();
    var report = composition.ReloadReport.init(testing.allocator);
    defer report.deinit();
    try instance.reload(h.ctx(), &next, .{}, &report);

    try testing.expect(instance.find("weapon") == null);
    try testing.expectEqual(@as(usize, 1), report.conflicts.items.len);
    try testing.expectEqual(composition.ReloadConflictKind.node_removed_locally, report.conflicts.items[0].kind);
}

test "a node the author adds that already exists locally is reported and not added" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var base = try parse(testing.allocator, base_zsn);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const enemy = instance.find("enemy").?;

    var local = try instance.apply(h.ctx(), .{}, &.{.{ .add_child = .{ .parent = "enemy", .id = "shield" } }});
    local.deinit();
    const local_shield = instance.find("shield").?;

    var next = try parse(testing.allocator, shield_zsn);
    defer next.deinit();
    var report = composition.ReloadReport.init(testing.allocator);
    defer report.deinit();
    try instance.reload(h.ctx(), &next, .{}, &report);

    try testing.expectEqual(local_shield.toU64(), instance.find("shield").?.toU64());
    try testing.expect(h.world.getConst(local_shield, Health) == null);
    try testing.expectEqual(enemy.toU64(), graph.parentOf(&h.world, local_shield).?.toU64());
    try testing.expectEqual(@as(usize, 1), report.conflicts.items.len);
    try testing.expectEqual(composition.ReloadConflictKind.node_exists_locally, report.conflicts.items[0].kind);
}

test "a relation the author adds is connected, and one the author removes is disconnected" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var with_relation = try parse(testing.allocator, relation_zsn);
    defer with_relation.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &with_relation);
    defer instance.deinit();
    try testing.expectEqual(@as(usize, 1), try h.relations.count(OwnedBy));

    var without = try parse(testing.allocator, base_zsn);
    defer without.deinit();
    try instance.reload(h.ctx(), &without, .{}, null);
    try testing.expectEqual(@as(usize, 0), try h.relations.count(OwnedBy));

    try instance.reload(h.ctx(), &with_relation, .{}, null);
    try testing.expectEqual(@as(usize, 1), try h.relations.count(OwnedBy));
}

test "a component the author adds or removes is applied when the local state matches the baseline" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var with_gauge = try parse(testing.allocator, gauge_level_1_zsn);
    defer with_gauge.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &with_gauge);
    defer instance.deinit();
    const enemy = instance.find("enemy").?;
    try testing.expectEqual(@as(u32, 1), h.world.getConst(enemy, Gauge).?.level);

    var without = try parse(testing.allocator, base_zsn);
    defer without.deinit();
    try instance.reload(h.ctx(), &without, .{}, null);
    try testing.expect(h.world.getConst(enemy, Gauge) == null);

    try instance.reload(h.ctx(), &with_gauge, .{}, null);
    try testing.expectEqual(@as(u32, 1), h.world.getConst(enemy, Gauge).?.level);
}

test "a reload that cannot apply the new definition leaves the instance, its entities and the World unchanged" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var base = try parse(testing.allocator, base_zsn);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const enemy = instance.find("enemy").?;
    const before = try instance.definition.fingerprint(testing.allocator);

    // The managed Model needs an asset scope, which this context does not have. The health change in the same
    // reload must not survive the failure.
    var next = try parse(testing.allocator, model_weapon_zsn);
    defer next.deinit();
    try testing.expectError(error.MissingAssetScope, instance.reload(h.ctx(), &next, .{}, null));

    try testing.expectEqual(@as(u64, 0), instance.revision);
    try testing.expectEqual(@as(f32, 100), h.world.getConst(enemy, Health).?.maximum);
    try expectDigest(testing.allocator, before, &instance.definition);
    try testing.expectEqual(@as(usize, 2), instance.len());
}

test "a reload that fails at any allocation leaves the instance unchanged, and a reload that completes applies every change" {
    var fail_index: usize = 0;
    var completed = false;
    while (fail_index < 400 and !completed) : (fail_index += 1) {
        var h = Harness.init(testing.allocator);
        defer h.deinit();
        var base = try parse(testing.allocator, base_zsn);
        defer base.deinit();
        var instance = try composition.load(testing.allocator, h.ctx(), &base);
        defer instance.deinit();
        const enemy = instance.find("enemy").?;
        const weapon = instance.find("weapon").?;
        const before = try instance.definition.fingerprint(testing.allocator);

        var next = try parse(testing.allocator, combined_zsn);
        defer next.deinit();
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        instance.allocator = failing.allocator();
        const result = instance.reload(h.ctx(), &next, .{}, null);
        instance.allocator = testing.allocator;

        if (result) |_| {
            completed = true;
            try testing.expectEqual(@as(f32, 150), h.world.getConst(enemy, Health).?.maximum);
            try testing.expectEqual(@as(u32, 20), h.world.getConst(weapon, Weapon).?.damage);
            try testing.expect(instance.find("shield") != null);
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(@as(u64, 0), instance.revision);
            try testing.expectEqual(@as(f32, 100), h.world.getConst(enemy, Health).?.maximum);
            try testing.expectEqual(@as(u32, 10), h.world.getConst(weapon, Weapon).?.damage);
            try testing.expect(instance.find("shield") == null);
            try expectDigest(testing.allocator, before, &instance.definition);
            try testing.expectEqual(@as(usize, 2), instance.len());
        }
    }
    try testing.expect(completed);
}

test "each local id maps to the persistent GUID of its entity, and the mapping follows a reload" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var base = try parse(testing.allocator, base_zsn);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();

    const enemy_guid = instance.findGuid("enemy").?;
    try testing.expectEqual(h.world.getGuid(instance.find("enemy").?).?, enemy_guid);
    try testing.expectEqual(h.world.getGuid(instance.find("weapon").?).?, instance.findGuid("weapon").?);
    try testing.expect(instance.findGuid("missing") == null);

    var next = try parse(testing.allocator, shield_zsn);
    defer next.deinit();
    try instance.reload(h.ctx(), &next, .{}, null);
    try testing.expectEqual(enemy_guid, instance.findGuid("enemy").?);
    try testing.expectEqual(h.world.getGuid(instance.find("shield").?).?, instance.findGuid("shield").?);
    try testing.expect(instance.findGuid("shield").? != enemy_guid);
}

test "a reload that would remove edges while removals are frozen changes nothing" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var base = try parse(testing.allocator, base_zsn);
    defer base.deinit();
    var instance = try composition.load(testing.allocator, h.ctx(), &base);
    defer instance.deinit();
    const weapon = instance.find("weapon").?;

    var next = try parse(testing.allocator, no_weapon_zsn);
    defer next.deinit();
    var report = composition.ReloadReport.init(testing.allocator);
    defer report.deinit();
    h.world.relations.removals_frozen = true;
    defer h.world.relations.removals_frozen = false;
    try testing.expectError(error.RelationRemovalRefused, instance.reload(h.ctx(), &next, .{}, &report));
    try testing.expectEqual(@as(u64, 0), instance.revision);
    try testing.expect(h.world.isAlive(weapon));
}
