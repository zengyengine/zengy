//! Loader, template instancing and live patch tests (A06.5).
//!
//! Covers a template node instanced with bindings, rollback of a failed composition (missing required
//! binding after an earlier template entity), two independent instances sharing asset handles, template
//! release through a removal patch, patch undo for values, structure, components and relations, rejected
//! batches (unknown and stale node ids, stale revision), and a failing allocator swept across a patch batch.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scene = @import("scene");
const assets = @import("assets");

const composition = scene.composition;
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

const OwnedBy = struct {
    pub const relationship = .{};
};

/// Relation registered in the catalog but unused by the base scene, so its first edge allocates in the registry.
const Parked = struct {
    pub const relationship = .{ .source = .one };
};

/// Component written by a template. It is not in the component catalog: only the template creates it.
const Mesh = struct { vertices: u32 };
const Texture = struct { width: u32 };
const Prop = struct {
    mesh: assets.AssetLease(Mesh) = .{},
    texture: assets.AssetLease(Texture) = .{},
    hp: u32 = 0,
};

const health_ref: TypeRef = .{ .namespace = "test", .name = "Health" };
const weapon_ref: TypeRef = .{ .namespace = "test", .name = "Weapon" };
const owned_by_ref: TypeRef = .{ .namespace = "test", .name = "OwnedBy" };
const parked_ref: TypeRef = .{ .namespace = "test", .name = "Parked" };
const prop_ref: TypeRef = .{ .namespace = "test", .name = "Prop" };

const mesh_uri = "project://models/house.bin";
const template_uri = "project://templates/crate.tpl";
const owner: u64 = 77;

const component_bindings = [_]composition.ComponentBinding{
    composition.componentBinding(Health),
    composition.componentBinding(Weapon),
};
const relation_bindings = [_]composition.RelationBinding{
    composition.relationBinding(OwnedBy, owned_by_ref),
    composition.relationBinding(Parked, parked_ref),
};
const plain_catalog: composition.Catalog = .{
    .components = &component_bindings,
    .relations = &relation_bindings,
};

/// Asset service, lease table, World, relation registry and asset scope, initialized in place. The scope points
/// at the other fields, so an `Env` must not move after `initEnv`.
const Env = struct {
    svc: assets.AssetService,
    table: assets.LeaseTable,
    world: engine.World,
    relations: engine.relationships.Registry,
    scope: assets.EntityAssetBindings,
};

fn rawImport(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
    return .{
        .kind = try allocator.dupe(u8, "test/raw"),
        .bytes = try allocator.dupe(u8, raw),
    };
}

fn decodeMesh(_: std.mem.Allocator, bytes: []const u8) anyerror!Mesh {
    return .{ .vertices = @intCast(bytes.len) };
}

fn destroyMesh(_: std.mem.Allocator, _: *Mesh) void {}

fn loadMesh(svc: *assets.AssetService, uri: []const u8) !assets.TypedAssetHandle(Mesh) {
    try svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
    return svc.loadTypedFromBytes(Mesh, uri, "mesh-bytes", decodeMesh, destroyMesh);
}

fn initEnv(env: *Env) !void {
    env.svc = assets.AssetService.init(testing.allocator);
    env.table = assets.LeaseTable.init(testing.allocator);
    env.world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    env.relations = engine.relationships.Registry.init(testing.allocator);
    env.scope = assets.EntityAssetBindings.init(testing.allocator, &env.world, &env.svc, &env.table, owner);
    try env.scope.attach();
}

fn deinitEnv(env: *Env) void {
    env.scope.deinit();
    env.relations.deinit();
    env.world.deinit();
    _ = env.table.deinit(&env.svc);
    env.svc.deinit();
}

/// Template "crate" over Prop: `mesh` is a required slot, `texture` optional, `hp` defaults to 7.
fn makeCrate(allocator: std.mem.Allocator) !assets.AssetTemplate(Prop) {
    var template = try assets.AssetTemplate(Prop).init(allocator, "crate", .{ .hp = 7 });
    errdefer template.deinit();
    try template.declareRef("mesh", .{});
    try template.declareRef("texture", .{ .required = false });
    return template;
}

/// Builds a definition with one template node `id` (slots `slots`) that also carries a Weapon of 9 damage.
fn buildCrate(allocator: std.mem.Allocator, id: []const u8, slots: []const composition.SlotBinding) !Definition {
    var builder = try composition.Builder.init(allocator, "Crate");
    defer builder.deinit();
    const crate = try builder.templateEntity(id, null, template_uri, slots);
    try builder.component(crate, Weapon{ .damage = 9 });
    return builder.finish();
}

/// Builds `enemy` (root, Health) with `weapon` (child, Weapon) and a required OwnedBy edge from weapon to enemy.
fn buildEnemy(allocator: std.mem.Allocator, health: f32) !Definition {
    var builder = try composition.Builder.init(allocator, "Enemy");
    defer builder.deinit();
    const root = try builder.entity("enemy", null);
    try builder.component(root, Health{ .current = health, .maximum = health });
    const weapon = try builder.entity("weapon", root);
    try builder.component(weapon, Weapon{ .damage = 15 });
    try builder.relation(weapon, owned_by_ref, root, .{ .required = true });
    return builder.finish();
}

test "a template reference instanced with bindings produces the expected entity" {
    var env: Env = undefined;
    try initEnv(&env);
    defer deinitEnv(&env);
    const mesh = try loadMesh(&env.svc, mesh_uri);
    const mesh_before = env.svc.refCount(mesh.raw);

    var template = try makeCrate(testing.allocator);
    defer template.deinit();
    const templates = [_]composition.TemplateBinding{composition.templateBinding(&template, template_uri, prop_ref)};
    const catalog: composition.Catalog = .{ .components = &component_bindings, .relations = &relation_bindings, .templates = &templates };
    const ctx: composition.LoadContext = .{ .world = &env.world, .relations = &env.relations, .catalog = &catalog, .asset_scope = &env.scope };

    const slots = [_]composition.SlotBinding{.{ .field = "mesh", .uri = mesh_uri }};
    var definition = try buildCrate(testing.allocator, "crate", &slots);
    defer definition.deinit();

    var instance = try composition.load(testing.allocator, ctx, &definition);
    defer instance.deinit();

    try testing.expectEqual(@as(usize, 1), instance.len());
    try testing.expectEqual(@as(usize, 1), env.world.entity_count);
    const crate = instance.find("crate").?;
    const prop = env.world.getConst(crate, Prop).?;
    try testing.expectEqual(@as(u32, 7), prop.hp);
    try testing.expect(prop.mesh.isBound());
    try testing.expect(!prop.texture.isBound());
    try testing.expectEqual(@as(u32, 9), env.world.getConst(crate, Weapon).?.damage);
    try testing.expectEqual(@as(usize, 1), env.scope.leaseCount(crate));
    try testing.expectEqual(@as(usize, 1), env.table.liveCount());
    try testing.expectEqual(mesh_before + 1, env.svc.refCount(mesh.raw));

    try instance.despawn(&env.world);
    try testing.expectEqual(@as(usize, 0), env.world.entity_count);
    try testing.expectEqual(@as(usize, 0), env.table.liveCount());
    try testing.expectEqual(mesh_before, env.svc.refCount(mesh.raw));
}

test "a missing required binding fails the whole composition and rolls back the earlier template entity" {
    var env: Env = undefined;
    try initEnv(&env);
    defer deinitEnv(&env);
    _ = try loadMesh(&env.svc, mesh_uri);

    var template = try makeCrate(testing.allocator);
    defer template.deinit();
    const templates = [_]composition.TemplateBinding{composition.templateBinding(&template, template_uri, prop_ref)};
    const catalog: composition.Catalog = .{ .components = &component_bindings, .relations = &relation_bindings, .templates = &templates };
    const ctx: composition.LoadContext = .{ .world = &env.world, .relations = &env.relations, .catalog = &catalog, .asset_scope = &env.scope };

    // "a" binds its mesh and is instanced first. "b" has no mesh and no default, so it fails after "a" is live.
    var builder = try composition.Builder.init(testing.allocator, "Pair");
    defer builder.deinit();
    const slots = [_]composition.SlotBinding{.{ .field = "mesh", .uri = mesh_uri }};
    _ = try builder.templateEntity("a", null, template_uri, &slots);
    _ = try builder.templateEntity("b", null, template_uri, &.{});
    var definition = try builder.finish();
    defer definition.deinit();

    try testing.expectError(error.MissingAssetBinding, composition.load(testing.allocator, ctx, &definition));
    try testing.expectEqual(@as(usize, 0), env.world.entity_count);
    try testing.expectEqual(@as(usize, 0), env.table.liveCount());
    try testing.expectEqual(@as(usize, 0), env.scope.boundEntityCount());
}

test "a template node with no template in the catalog or no asset scope fails explicitly" {
    var env: Env = undefined;
    try initEnv(&env);
    defer deinitEnv(&env);

    const slots = [_]composition.SlotBinding{.{ .field = "mesh", .uri = mesh_uri }};
    var definition = try buildCrate(testing.allocator, "crate", &slots);
    defer definition.deinit();

    const ctx_without_template: composition.LoadContext = .{
        .world = &env.world,
        .relations = &env.relations,
        .catalog = &plain_catalog,
        .asset_scope = &env.scope,
    };
    try testing.expectError(error.UnknownTemplate, composition.load(testing.allocator, ctx_without_template, &definition));

    const ctx_without_scope: composition.LoadContext = .{ .world = &env.world, .relations = &env.relations, .catalog = &plain_catalog };
    try testing.expectError(error.UnresolvedTemplate, composition.load(testing.allocator, ctx_without_scope, &definition));
    try testing.expectEqual(@as(usize, 0), env.world.entity_count);
}

test "two instances of one composition are independent entities that share asset handles" {
    var env: Env = undefined;
    try initEnv(&env);
    defer deinitEnv(&env);
    const mesh = try loadMesh(&env.svc, mesh_uri);
    const mesh_before = env.svc.refCount(mesh.raw);

    var template = try makeCrate(testing.allocator);
    defer template.deinit();
    const templates = [_]composition.TemplateBinding{composition.templateBinding(&template, template_uri, prop_ref)};
    const catalog: composition.Catalog = .{ .components = &component_bindings, .relations = &relation_bindings, .templates = &templates };
    const ctx: composition.LoadContext = .{ .world = &env.world, .relations = &env.relations, .catalog = &catalog, .asset_scope = &env.scope };

    const slots = [_]composition.SlotBinding{.{ .field = "mesh", .uri = mesh_uri }};
    var definition = try buildCrate(testing.allocator, "crate", &slots);
    defer definition.deinit();

    var first = try composition.load(testing.allocator, ctx, &definition);
    defer first.deinit();
    var second = try composition.load(testing.allocator, ctx, &definition);
    defer second.deinit();

    const a = first.find("crate").?;
    const b = second.find("crate").?;
    try testing.expect(a.toU64() != b.toU64());
    try testing.expectEqual(@as(usize, 2), env.world.entity_count);

    const lease_a = env.world.getConst(a, Prop).?.mesh;
    const lease_b = env.world.getConst(b, Prop).?.mesh;
    try testing.expect(lease_a.token.serial != lease_b.token.serial);
    try testing.expectEqual(lease_a.handle.raw.index, lease_b.handle.raw.index);
    try testing.expectEqual(lease_a.handle.raw.generation, lease_b.handle.raw.generation);
    try testing.expectEqual(mesh_before + 2, env.svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 2), env.table.liveCount());

    try first.despawn(&env.world);
    try testing.expectEqual(@as(usize, 1), env.world.entity_count);
    try second.despawn(&env.world);
    try testing.expectEqual(@as(usize, 0), env.table.liveCount());
    try testing.expectEqual(mesh_before, env.svc.refCount(mesh.raw));
}

test "a patch that removes a template node releases its leases, and undo instances it again" {
    var env: Env = undefined;
    try initEnv(&env);
    defer deinitEnv(&env);
    _ = try loadMesh(&env.svc, mesh_uri);

    var template = try makeCrate(testing.allocator);
    defer template.deinit();
    const templates = [_]composition.TemplateBinding{composition.templateBinding(&template, template_uri, prop_ref)};
    const catalog: composition.Catalog = .{ .components = &component_bindings, .relations = &relation_bindings, .templates = &templates };
    const ctx: composition.LoadContext = .{ .world = &env.world, .relations = &env.relations, .catalog = &catalog, .asset_scope = &env.scope };

    const slots = [_]composition.SlotBinding{.{ .field = "mesh", .uri = mesh_uri }};
    var definition = try buildCrate(testing.allocator, "crate", &slots);
    defer definition.deinit();
    var instance = try composition.load(testing.allocator, ctx, &definition);
    defer instance.deinit();

    var removed = try instance.apply(ctx, .{}, &.{.{ .remove_child = "crate" }});
    defer removed.deinit();
    try testing.expect(instance.find("crate") == null);
    try testing.expectEqual(@as(usize, 0), env.world.entity_count);
    try testing.expectEqual(@as(usize, 0), env.table.liveCount());

    var restored = try instance.apply(ctx, .{}, removed.patches);
    defer restored.deinit();
    const crate = instance.find("crate").?;
    try testing.expectEqual(@as(u32, 7), env.world.getConst(crate, Prop).?.hp);
    try testing.expect(env.world.getConst(crate, Prop).?.mesh.isBound());
    try testing.expectEqual(@as(u32, 9), env.world.getConst(crate, Weapon).?.damage);
    try testing.expectEqual(@as(usize, 1), env.table.liveCount());
    try testing.expectEqual(@as(u64, 2), instance.revision);
}

test "a patch sets a component value and its undo restores it" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();
    const ctx: composition.LoadContext = .{ .world = &world, .relations = &relations, .catalog = &plain_catalog };

    var definition = try buildEnemy(testing.allocator, 100);
    defer definition.deinit();
    var instance = try composition.load(testing.allocator, ctx, &definition);
    defer instance.deinit();
    const enemy = instance.find("enemy").?;

    var undo = try instance.apply(ctx, .{}, &.{
        .{ .set = .{ .node = "enemy", .component = health_ref, .path = "current", .value = .{ .float = 500 } } },
    });
    defer undo.deinit();
    try testing.expectEqual(@as(u64, 1), instance.revision);
    try testing.expectEqual(@as(f32, 500), world.getConst(enemy, Health).?.current);

    var redo = try instance.apply(ctx, .{ .expected_revision = 1 }, undo.patches);
    defer redo.deinit();
    try testing.expectEqual(@as(u64, 2), instance.revision);
    try testing.expectEqual(@as(f32, 100), world.getConst(enemy, Health).?.current);

    var third = try instance.apply(ctx, .{}, redo.patches);
    defer third.deinit();
    try testing.expectEqual(@as(u64, 3), instance.revision);
    try testing.expectEqual(@as(f32, 500), world.getConst(enemy, Health).?.current);
}

test "a batch that addresses an unknown or stale node is rejected before any change" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();
    const ctx: composition.LoadContext = .{ .world = &world, .relations = &relations, .catalog = &plain_catalog };

    var definition = try buildEnemy(testing.allocator, 100);
    defer definition.deinit();
    var instance = try composition.load(testing.allocator, ctx, &definition);
    defer instance.deinit();
    const enemy = instance.find("enemy").?;

    try testing.expectError(error.UnknownNodeReference, instance.apply(ctx, .{}, &.{
        .{ .set = .{ .node = "ghost", .component = health_ref, .path = "current", .value = .{ .float = 1 } } },
    }));
    // A valid first operation does not survive a rejected second one.
    try testing.expectError(error.UnknownNodeReference, instance.apply(ctx, .{}, &.{
        .{ .set = .{ .node = "enemy", .component = health_ref, .path = "current", .value = .{ .float = 500 } } },
        .{ .remove_child = "ghost" },
    }));
    try testing.expectEqual(@as(u64, 0), instance.revision);
    try testing.expectEqual(@as(f32, 100), world.getConst(enemy, Health).?.current);
    try testing.expectEqual(@as(usize, 2), world.entity_count);
    try testing.expectError(error.StaleRevision, instance.apply(ctx, .{ .expected_revision = 5 }, &.{}));

    // A node removed by an earlier batch is stale for later batches.
    var removed = try instance.apply(ctx, .{}, &.{.{ .remove_child = "weapon" }});
    defer removed.deinit();
    try testing.expectError(error.UnknownNodeReference, instance.apply(ctx, .{}, &.{
        .{ .set = .{ .node = "weapon", .component = weapon_ref, .path = "damage", .value = .{ .unsigned = 3 } } },
    }));
    try testing.expectEqual(@as(u64, 1), instance.revision);
}

test "removing a subtree and undoing it restores its entities, parent, components and relation" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();
    const ctx: composition.LoadContext = .{ .world = &world, .relations = &relations, .catalog = &plain_catalog };

    var definition = try buildEnemy(testing.allocator, 100);
    defer definition.deinit();
    var instance = try composition.load(testing.allocator, ctx, &definition);
    defer instance.deinit();
    const enemy = instance.find("enemy").?;

    var removed = try instance.apply(ctx, .{}, &.{.{ .remove_child = "weapon" }});
    defer removed.deinit();
    try testing.expect(instance.find("weapon") == null);
    try testing.expectEqual(@as(usize, 1), world.entity_count);
    try testing.expectEqual(@as(usize, 0), try relations.count(OwnedBy));

    var restored = try instance.apply(ctx, .{}, removed.patches);
    defer restored.deinit();
    const weapon = instance.find("weapon").?;
    try testing.expectEqual(@as(u32, 15), world.getConst(weapon, Weapon).?.damage);
    try testing.expectEqual(enemy.toU64(), scene.graph.parentOf(&world, weapon).?.toU64());
    try testing.expect(try relations.contains(OwnedBy, weapon, enemy));
    try testing.expectEqual(@as(usize, 2), world.entity_count);
    try testing.expectEqual(@as(u64, 2), instance.revision);
}

test "component and relation removals are reversible" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();
    const ctx: composition.LoadContext = .{ .world = &world, .relations = &relations, .catalog = &plain_catalog };

    var definition = try buildEnemy(testing.allocator, 100);
    defer definition.deinit();
    var instance = try composition.load(testing.allocator, ctx, &definition);
    defer instance.deinit();
    const enemy = instance.find("enemy").?;

    var dropped = try instance.apply(ctx, .{}, &.{
        .{ .remove_component = .{ .node = "enemy", .component = health_ref } },
        .{ .remove_relation = .{ .relation = owned_by_ref, .source = "weapon", .target = "enemy" } },
    });
    defer dropped.deinit();
    try testing.expect(!world.has(enemy, Health));
    try testing.expectEqual(@as(usize, 0), try relations.count(OwnedBy));

    var restored = try instance.apply(ctx, .{}, dropped.patches);
    defer restored.deinit();
    try testing.expectEqual(@as(f32, 100), world.getConst(enemy, Health).?.current);
    try testing.expect(try relations.contains(OwnedBy, instance.find("weapon").?, enemy));
    try testing.expectEqual(@as(u64, 2), instance.revision);
}

test "a patch that fails mid-apply at any allocation leaves the world, its entities and the revision identical" {
    var definition = try buildEnemy(testing.allocator, 100);
    defer definition.deinit();

    // Adds a shield (with a Weapon written on creation), parks it on the enemy and changes the enemy's health.
    var shield_fields = [_]engine.ReflectValue.ObjectField{.{ .name = @constCast("damage"), .value = .{ .unsigned = 3 } }};
    const shield_components = [_]composition.Component{.{ .type_ref = weapon_ref, .value = .{ .object = &shield_fields } }};
    const patches = [_]composition.Patch{
        .{ .add_child = .{ .parent = "enemy", .id = "shield", .components = &shield_components } },
        .{ .set_relation = .{ .relation = parked_ref, .source = "shield", .target = "enemy" } },
        .{ .set = .{ .node = "enemy", .component = health_ref, .path = "current", .value = .{ .float = 200 } } },
    };

    var succeeded = false;
    var fail_index: usize = 0;
    while (fail_index < 512 and !succeeded) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        const allocator = failing.allocator();

        var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
        defer world.deinit();
        var relations = engine.relationships.Registry.init(allocator);
        defer relations.deinit();
        try relations.register(Parked, &world);
        const ctx: composition.LoadContext = .{ .world = &world, .relations = &relations, .catalog = &plain_catalog };

        var instance = try composition.load(allocator, ctx, &definition);
        defer instance.deinit();
        const enemy = instance.find("enemy").?;
        const entities_before = world.entity_count;
        const revision_before = instance.revision;

        failing.fail_index = failing.alloc_index + fail_index;
        if (instance.apply(ctx, .{}, &patches)) |applied| {
            var undo = applied;
            defer undo.deinit();
            succeeded = true;
            try testing.expectEqual(revision_before + 1, instance.revision);
            try testing.expectEqual(entities_before + 1, world.entity_count);
            try testing.expectEqual(@as(f32, 200), world.getConst(enemy, Health).?.current);
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(entities_before, world.entity_count);
            try testing.expectEqual(revision_before, instance.revision);
            try testing.expectEqual(@as(f32, 100), world.getConst(enemy, Health).?.current);
            try testing.expect(instance.find("shield") == null);
            try testing.expectEqual(@as(usize, 1), try relations.count(OwnedBy));
            try testing.expectEqual(@as(usize, 0), try relations.count(Parked));
        }
    }
    try testing.expect(succeeded);
}
