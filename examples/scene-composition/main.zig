//! Scene composition example (milestone A06.6).
//!
//! The `Enemy` scene is written twice: once with the Zig builder and once as ZSN text. The canonical writer prints
//! the builder definition, the parser reads the text back, and both must have one fingerprint. The scene is then
//! lowered into a World, patched and undone, and instanced a second time. The asset in the scene is a native
//! `AssetLease` field of a reflected component. The file is a test root: `zig build test` runs its assertions with
//! the asset suite. It needs no window or GPU.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scene = @import("scene");
const assets = @import("assets");

const composition = scene.composition;
const Builder = composition.Builder;
const Definition = composition.Definition;
const TypeRef = composition.TypeRef;

/// Health of a damageable entity. `current` and `maximum` keep the bounds of their schema.
pub const Health = struct {
    pub const reflection = .{
        .namespace = "game",
        .name = "Health",
        .version = 1,
        .fields = .{ .current = .{ .min = 0 }, .maximum = .{ .min = 1 } },
    };
    current: f32 = 1,
    maximum: f32 = 1,
};

/// Damage a weapon deals per hit.
pub const Weapon = struct {
    pub const reflection = .{
        .namespace = "game",
        .name = "Weapon",
        .version = 1,
        .fields = .{ .damage = .{ .max = 1000 } },
    };
    damage: u32 = 10,
};

/// Mesh payload of the example asset. A `MeshRenderer` lease keeps one reference to it.
pub const Mesh = struct { vertices: u32 };

/// Renders a mesh. `mesh` is a native `AssetLease` field: its reflected form is the asset URI, and each instance
/// holds one lease through the asset scope, which is released when the instance is despawned.
pub const MeshRenderer = struct {
    pub const reflection = .{ .namespace = "game", .name = "MeshRenderer", .version = 1 };
    mesh: assets.AssetLease(Mesh) = .{},
};

/// Component kinds that the builder, the ZSN parser and the ZSN writer all accept.
const component_bindings = [_]composition.ComponentBinding{
    composition.componentBinding(Health),
    composition.componentBinding(Weapon),
    composition.componentBinding(MeshRenderer),
};

/// Catalog shared by the builder, the ZSN parser and the ZSN writer.
const catalog: composition.Catalog = .{ .components = &component_bindings };

const health_ref: TypeRef = .{ .namespace = "game", .name = "Health" };
const enemy_name = "Enemy";
const enemy_mesh_uri = "project://models/enemy.bin";
const base_health: f32 = 100;
const weapon_damage: u32 = 15;
/// Owner id of the asset scope, so leases from this example are attributed to it.
const scene_owner: u64 = 77;

/// Builds `Enemy` in code: the root `enemy` with Health and a MeshRenderer, and its child `weapon` with a Weapon.
/// The child link is the builder's `parent` argument. `load` lowers it to the `graph.ChildOf` hierarchy edge.
fn buildEnemy(allocator: std.mem.Allocator) !Definition {
    var builder = try Builder.init(allocator, enemy_name);
    defer builder.deinit();
    const root = try builder.entity("enemy", null);
    try builder.component(root, Health{ .current = base_health, .maximum = base_health });
    try builder.component(root, MeshRenderer{ .mesh = .{ .uri = try assets.FixedUri.normalized(enemy_mesh_uri) } });
    try builder.assetDependency(enemy_mesh_uri);
    const weapon = try builder.entity("weapon", root);
    try builder.component(weapon, Weapon{ .damage = weapon_damage });
    return builder.finish();
}

test "the builder definition and the ZSN text the writer prints have one fingerprint" {
    var built = try buildEnemy(testing.allocator);
    defer built.deinit();

    const text = try composition.zsn_writer.writeAlloc(testing.allocator, &catalog, &built, .{});
    defer testing.allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "zsn 1;"));
    try testing.expect(std.mem.indexOf(u8, text, "@asset(\"" ++ enemy_mesh_uri ++ "\")") != null);
    try testing.expect(std.mem.indexOf(u8, text, "entity weapon") != null);

    var parsed = try composition.zsn.parse(testing.allocator, text, &catalog, .{}, null);
    defer parsed.deinit();
    const built_print = try built.fingerprint(testing.allocator);
    const parsed_print = try parsed.fingerprint(testing.allocator);
    try testing.expectEqualSlices(u8, &built_print, &parsed_print);

    // The writer is canonical: writing the parsed definition again gives the same bytes.
    const again = try composition.zsn_writer.writeAlloc(testing.allocator, &catalog, &parsed, .{});
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(text, again);
}

/// Asset service, lease table, World, relation registry and asset scope, initialized in place. The scope points
/// at the other fields, so an `Env` must not move after `initEnv`.
const Env = struct {
    svc: assets.AssetService,
    table: assets.LeaseTable,
    world: engine.World,
    relations: engine.relationships.Registry,
    scope: assets.EntityAssetBindings,
    /// Handle of the mesh the scene names. Instances share it through their leases.
    mesh: assets.TypedAssetHandle(Mesh),
};

fn rawImport(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
    return .{
        .kind = try allocator.dupe(u8, "example/raw"),
        .bytes = try allocator.dupe(u8, raw),
    };
}

fn decodeMesh(_: std.mem.Allocator, bytes: []const u8) anyerror!Mesh {
    return .{ .vertices = @intCast(bytes.len) };
}

fn destroyMesh(_: std.mem.Allocator, _: *Mesh) void {}

fn initEnv(env: *Env) !void {
    env.svc = assets.AssetService.init(testing.allocator);
    env.table = assets.LeaseTable.init(testing.allocator);
    env.world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    env.relations = engine.relationships.Registry.init(testing.allocator);
    env.scope = assets.EntityAssetBindings.init(testing.allocator, &env.world, &env.svc, &env.table, scene_owner);
    try env.scope.attach();
    try env.svc.registerImporter(.{ .id = "example-raw", .extension = ".bin", .import_fn = rawImport });
    env.mesh = try env.svc.loadTypedFromBytes(Mesh, enemy_mesh_uri, "mesh-bytes", decodeMesh, destroyMesh);
}

fn deinitEnv(env: *Env) void {
    env.scope.deinit();
    env.relations.deinit();
    env.world.deinit();
    _ = env.table.deinit(&env.svc);
    env.svc.deinit();
}

fn loadContext(env: *Env) composition.LoadContext {
    return .{ .world = &env.world, .relations = &env.relations, .catalog = &catalog, .asset_scope = &env.scope };
}

/// Requires the Health of `entity` to hold the given values.
fn expectHealth(env: *const Env, entity: engine.EntityHandle, current: f32, maximum: f32) !void {
    const health = env.world.getConst(entity, Health) orelse return error.MissingHealth;
    try testing.expectEqual(current, health.current);
    try testing.expectEqual(maximum, health.maximum);
}

test "the scene lowers into a World with its entities, health, weapon link and one asset lease" {
    var env: Env = undefined;
    try initEnv(&env);
    defer deinitEnv(&env);
    const mesh_before = env.svc.refCount(env.mesh.raw);
    var definition = try buildEnemy(testing.allocator);
    defer definition.deinit();

    var instance = try composition.load(testing.allocator, loadContext(&env), &definition);
    defer instance.deinit();
    const enemy = instance.find("enemy").?;
    const weapon = instance.find("weapon").?;

    try testing.expectEqual(@as(usize, 2), env.world.entity_count);
    try testing.expectEqual(@as(usize, 2), instance.len());
    try expectHealth(&env, enemy, base_health, base_health);
    try testing.expectEqual(weapon_damage, env.world.getConst(weapon, Weapon).?.damage);
    try testing.expectEqual(enemy.toU64(), scene.graph.parentOf(&env.world, weapon).?.toU64());
    try testing.expect(scene.graph.parentOf(&env.world, enemy) == null);

    const renderer = env.world.getConst(enemy, MeshRenderer).?;
    try testing.expect(renderer.mesh.isBound());
    try testing.expectEqualStrings(enemy_mesh_uri, renderer.mesh.assetUri());
    try testing.expectEqual(@as(usize, 1), env.scope.leaseCount(enemy));
    try testing.expectEqual(@as(usize, 1), env.table.liveCount());
    try testing.expectEqual(mesh_before + 1, env.svc.refCount(env.mesh.raw));

    try instance.despawn(&env.world);
    try testing.expectEqual(@as(usize, 0), env.world.entity_count);
    try testing.expectEqual(@as(usize, 0), env.table.liveCount());
    try testing.expectEqual(mesh_before, env.svc.refCount(env.mesh.raw));
}

test "a patch to one field changes only that field, and its undo restores it" {
    var env: Env = undefined;
    try initEnv(&env);
    defer deinitEnv(&env);
    const ctx = loadContext(&env);
    var definition = try buildEnemy(testing.allocator);
    defer definition.deinit();

    var instance = try composition.load(testing.allocator, ctx, &definition);
    defer instance.deinit();
    const enemy = instance.find("enemy").?;
    const weapon = instance.find("weapon").?;

    var applied = try instance.apply(ctx, .{}, &.{
        .{ .set = .{ .node = "enemy", .component = health_ref, .path = "current", .value = .{ .float = 40 } } },
    });
    defer applied.deinit();
    try testing.expectEqual(@as(u64, 1), instance.revision);
    try expectHealth(&env, enemy, 40, base_health);
    try testing.expectEqual(weapon_damage, env.world.getConst(weapon, Weapon).?.damage);
    try testing.expectEqual(enemy.toU64(), scene.graph.parentOf(&env.world, weapon).?.toU64());
    try testing.expectEqual(@as(usize, 2), env.world.entity_count);
    try testing.expectEqualStrings(enemy_mesh_uri, env.world.getConst(enemy, MeshRenderer).?.mesh.assetUri());
    try testing.expectEqual(@as(usize, 1), env.table.liveCount());

    var undone = try instance.apply(ctx, .{ .expected_revision = 1 }, applied.patches);
    defer undone.deinit();
    try testing.expectEqual(@as(u64, 2), instance.revision);
    try expectHealth(&env, enemy, base_health, base_health);
    try testing.expectEqual(weapon_damage, env.world.getConst(weapon, Weapon).?.damage);
    try testing.expectEqual(@as(usize, 1), env.table.liveCount());
}

test "a second instancing gives independent entities that share the asset handle" {
    var env: Env = undefined;
    try initEnv(&env);
    defer deinitEnv(&env);
    const mesh_before = env.svc.refCount(env.mesh.raw);
    const ctx = loadContext(&env);
    var definition = try buildEnemy(testing.allocator);
    defer definition.deinit();

    var first = try composition.load(testing.allocator, ctx, &definition);
    defer first.deinit();
    var second = try composition.load(testing.allocator, ctx, &definition);
    defer second.deinit();
    const enemy_a = first.find("enemy").?;
    const enemy_b = second.find("enemy").?;
    const weapon_a = first.find("weapon").?;
    const weapon_b = second.find("weapon").?;

    try testing.expect(enemy_a.toU64() != enemy_b.toU64());
    try testing.expect(weapon_a.toU64() != weapon_b.toU64());
    try testing.expectEqual(@as(usize, 4), env.world.entity_count);
    try testing.expectEqual(enemy_a.toU64(), scene.graph.parentOf(&env.world, weapon_a).?.toU64());
    try testing.expectEqual(enemy_b.toU64(), scene.graph.parentOf(&env.world, weapon_b).?.toU64());

    const lease_a = env.world.getConst(enemy_a, MeshRenderer).?.mesh;
    const lease_b = env.world.getConst(enemy_b, MeshRenderer).?.mesh;
    try testing.expect(lease_a.token.serial != lease_b.token.serial);
    try testing.expectEqual(lease_a.handle.raw.index, lease_b.handle.raw.index);
    try testing.expectEqual(lease_a.handle.raw.generation, lease_b.handle.raw.generation);
    try testing.expectEqual(@as(usize, 2), env.table.liveCount());
    try testing.expectEqual(mesh_before + 2, env.svc.refCount(env.mesh.raw));

    // A patch to the first instance leaves the second one unchanged.
    var applied = try first.apply(ctx, .{}, &.{
        .{ .set = .{ .node = "enemy", .component = health_ref, .path = "current", .value = .{ .float = 40 } } },
    });
    defer applied.deinit();
    try expectHealth(&env, enemy_a, 40, base_health);
    try expectHealth(&env, enemy_b, base_health, base_health);

    try first.despawn(&env.world);
    try testing.expectEqual(@as(usize, 2), env.world.entity_count);
    try testing.expectEqual(@as(usize, 1), env.table.liveCount());
    try testing.expectEqual(mesh_before + 1, env.svc.refCount(env.mesh.raw));

    try second.despawn(&env.world);
    try testing.expectEqual(@as(usize, 0), env.world.entity_count);
    try testing.expectEqual(@as(usize, 0), env.table.liveCount());
    try testing.expectEqual(mesh_before, env.svc.refCount(env.mesh.raw));
}

test "one planter definition spawns three independently editable garden beds" {
    const Planter = struct {
        pub const reflection = .{ .namespace = "farm", .name = "Planter", .version = 1 };
        column: i32 = 0,
        species: i32 = 0,
    };
    const schemas: composition.Catalog = .{ .components = &.{composition.componentBinding(Planter)} };
    var definition = try composition.zsn.parse(testing.allocator, @embedFile("planter.zsn"), &schemas, .{}, null);
    defer definition.deinit();
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();
    const ctx = composition.LoadContext{ .world = &world, .relations = &relations, .catalog = &schemas };
    var roots: [3]engine.EntityHandle = undefined;
    for (&roots, 0..) |*root, index| {
        var instance = try composition.load(testing.allocator, ctx, &definition);
        defer instance.deinit();
        root.* = instance.find("bed").?;
        try world.set(root.*, Planter, .{ .column = @intCast(index * 2), .species = @intCast(index + 1) });
    }
    _ = try world.despawn(roots[1]);
    try testing.expectEqual(@as(i32, 1), world.getConst(roots[0], Planter).?.species);
    try testing.expectEqual(@as(i32, 4), world.getConst(roots[2], Planter).?.column);
}
