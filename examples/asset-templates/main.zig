//! Headless asset templates example (milestone A05).
//!
//! `AssetTemplate(Prop)` describes a component with two asset slots and a default value:
//! - `mesh` is required and is resolved through the `cooked-meshes` provider;
//! - `texture` is optional and is resolved through the `cooked-textures` provider.
//! Each instance is given a `BindingTable` that names the URIs. An asset field of an instance is a lease held
//! by the `EntityAssetBindings` scope of the World, so despawning the instance releases it.
//!
//! The file is a test root: `zig build test` runs its assertions with the assets suite. It needs no window,
//! GPU or file system, because the providers read their cooked bytes from memory:
//! 1. two instances share one mesh asset, keep independent components and release every lease on despawn;
//! 2. a missing required binding is refused before anything is acquired;
//! 3. the template is written with the cook writer, read back, and instanced to the same references;
//! 4. a failing slot is named by the `BindingDiagnostic`, and the lease taken for the slot before it is released.

const std = @import("std");
const engine = @import("engine");
const assets = @import("assets");
const testing = std.testing;
const format = assets.template_format;

/// Owner id of the entity scope and of the providers. A host would use its own module id here.
const example_owner: u64 = 505;

/// Provider names that the template slots use. The registry resolves a slot's provider by its name.
const mesh_provider = "cooked-meshes";
const texture_provider = "cooked-textures";

/// Asset URIs. Their paths are already canonical, so the normalized and the written forms are identical.
const mesh_uri = "project://models/crate.bin";
const texture_uri = "project://textures/crate.bin";
const missing_texture_uri = "project://textures/absent.bin";

/// Cooked bytes of the mesh and the texture. The decoders only record their length.
const crate_vertices = "crate-vertices";
const crate_texels = "crate-texels";

/// Mesh payload decoded from cooked bytes.
const Mesh = struct { vertices: u32 };

/// Texture payload decoded from cooked bytes.
const Texture = struct { width: u32 };

/// Component instanced from the template. Its asset fields are leases; `hp` is a plain field.
const Prop = struct {
    /// Identity written into a cooked template. `format.write` and `format.read` require it.
    pub const reflection = .{ .namespace = "zengy.example", .name = "Prop", .version = 1 };

    mesh: assets.AssetLease(Mesh) = .{},
    texture: assets.AssetLease(Texture) = .{},
    hp: u32 = 0,
};

/// One cooked asset: the URI it is served under and the bytes its decoder reads.
const Cooked = struct { uri: []const u8, bytes: []const u8 };

/// Cooked assets of each kind. A real package would read them from disk; the example keeps them in memory.
const cooked_meshes = [_]Cooked{.{ .uri = mesh_uri, .bytes = crate_vertices }};
const cooked_textures = [_]Cooked{.{ .uri = texture_uri, .bytes = crate_texels }};

/// Context of both providers: the cooked entries they serve, and how often each provider was called.
const Package = struct {
    meshes: []const Cooked = &cooked_meshes,
    textures: []const Cooked = &cooked_textures,
    mesh_calls: usize = 0,
    texture_calls: usize = 0,
};

/// Default template value of `Prop`, and the `hp` every instance of the crate template gets.
const default_hp: u32 = 7;

/// Canonical cooked text of `crateTemplate`. Any change to the format or to the defaults must update it on purpose.
const crate_text =
    \\zengy-asset-template 1
    \\name "crate"
    \\component "zengy.example" "Prop" 1
    \\ref "mesh" 1 - "cooked-meshes"
    \\ref "texture" 0 - "cooked-textures"
    \\default "mesh" ""
    \\default "texture" ""
    \\default "hp" u7
    \\end
    \\
;

/// Binds both slots. Two instances with this table share one mesh and one texture.
const both_slots = [_]assets.BindingTable.Entry{
    .{ .field = "mesh", .uri = mesh_uri },
    .{ .field = "texture", .uri = texture_uri },
};

/// Binds only the required slot, so the optional texture stays `AssetLease.none`.
const mesh_only = [_]assets.BindingTable.Entry{
    .{ .field = "mesh", .uri = mesh_uri },
};

/// Binds only the optional texture. The required mesh is missing, so the instance must be refused.
const texture_only = [_]assets.BindingTable.Entry{
    .{ .field = "texture", .uri = texture_uri },
};

/// Resolves a mesh URI: finds its cooked bytes, loads the typed mesh into the service and returns its handle.
/// The provider retains nothing. The lease that the template acquires does the retaining.
fn resolveMesh(context: ?*anyopaque, service: *assets.AssetService, uri: []const u8) anyerror!assets.AssetHandle {
    const package: *Package = @ptrCast(@alignCast(context.?));
    package.mesh_calls += 1;
    const bytes = findBytes(package.meshes, uri) orelse return error.UnknownAsset;
    return (try service.loadTypedFromBytes(Mesh, uri, bytes, decodeMesh, destroyMesh)).raw;
}

/// Resolves a texture URI the same way `resolveMesh` resolves a mesh URI.
fn resolveTexture(context: ?*anyopaque, service: *assets.AssetService, uri: []const u8) anyerror!assets.AssetHandle {
    const package: *Package = @ptrCast(@alignCast(context.?));
    package.texture_calls += 1;
    const bytes = findBytes(package.textures, uri) orelse return error.UnknownAsset;
    return (try service.loadTypedFromBytes(Texture, uri, bytes, decodeTexture, destroyTexture)).raw;
}

/// Returns the cooked bytes stored under `uri`, or `null` when the package has no such asset.
fn findBytes(entries: []const Cooked, uri: []const u8) ?[]const u8 {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.uri, uri)) return entry.bytes;
    }
    return null;
}

fn decodeMesh(_: std.mem.Allocator, bytes: []const u8) anyerror!Mesh {
    return .{ .vertices = @intCast(bytes.len) };
}

fn destroyMesh(_: std.mem.Allocator, _: *Mesh) void {}

fn decodeTexture(_: std.mem.Allocator, bytes: []const u8) anyerror!Texture {
    return .{ .width = @intCast(bytes.len) };
}

fn destroyTexture(_: std.mem.Allocator, _: *Texture) void {}

/// Raw importer for `.bin` URIs: the artifact keeps the cooked bytes unchanged.
fn rawImport(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
    return .{
        .kind = try allocator.dupe(u8, "example/raw"),
        .bytes = try allocator.dupe(u8, raw),
    };
}

/// Registers the raw importer and the two providers that serve the cooked package.
fn configure(svc: *assets.AssetService, registry: *assets.ProviderRegistry, package: *Package) !void {
    try svc.registerImporter(.{ .id = "example-raw", .extension = ".bin", .import_fn = rawImport });
    try registry.register(.{ .name = mesh_provider, .owner_id = example_owner, .context = package, .resolve = resolveMesh });
    try registry.register(.{ .name = texture_provider, .owner_id = example_owner, .context = package, .resolve = resolveTexture });
}

/// Declares the crate template: a required mesh and an optional texture, each resolved by its own provider.
/// The default value sets `hp`. Instancing fills the asset fields from the binding table.
fn crateTemplate(allocator: std.mem.Allocator) !assets.AssetTemplate(Prop) {
    var tpl = try assets.AssetTemplate(Prop).init(allocator, "crate", .{ .hp = default_hp });
    errdefer tpl.deinit();
    try tpl.declareRef("mesh", .{ .provider = mesh_provider });
    try tpl.declareRef("texture", .{ .provider = texture_provider, .required = false });
    return tpl;
}

/// Returns `true` when both handles name the same loaded asset slot.
fn sameHandle(a: assets.AssetHandle, b: assets.AssetHandle) bool {
    return a.index == b.index and a.generation == b.generation;
}

test "two instances share the mesh asset, keep their own components and release every lease" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    var package: Package = .{};
    var registry = assets.ProviderRegistry.init(testing.allocator);
    defer registry.deinit();
    try configure(&svc, &registry, &package);

    var tpl = try crateTemplate(testing.allocator);
    defer tpl.deinit();

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, example_owner);
    defer scope.deinit();
    try scope.attach();

    const first = try tpl.instantiate(&scope, .{ .entries = &both_slots, .registry = &registry });
    const second = try tpl.instantiate(&scope, .{ .entries = &mesh_only, .registry = &registry });
    const a = world.getConst(first, Prop).?.*;
    const b = world.getConst(second, Prop).?.*;

    // The default value reaches both instances, and both name the same mesh, which is one loaded asset.
    try testing.expectEqual(default_hp, a.hp);
    try testing.expectEqual(default_hp, b.hp);
    try testing.expectEqualStrings(mesh_uri, a.mesh.assetUri());
    try testing.expectEqualStrings(mesh_uri, b.mesh.assetUri());
    try testing.expect(sameHandle(a.mesh.handle.raw, b.mesh.handle.raw));
    try testing.expectEqual(@as(u32, 2), svc.refCount(a.mesh.handle.raw));
    try testing.expectEqual(@as(u32, crate_vertices.len), a.mesh.get(&svc).?.vertices);
    try testing.expectEqual(@as(usize, 2), package.mesh_calls);

    // The texture is bound by the first instance only.
    try testing.expectEqualStrings(texture_uri, a.texture.assetUri());
    try testing.expectEqual(@as(u32, 1), svc.refCount(a.texture.handle.raw));
    try testing.expectEqual(@as(usize, 1), package.texture_calls);

    // The optional slot that the second table leaves unbound holds nothing at all.
    try testing.expect(!b.texture.isBound());
    try testing.expect(std.meta.eql(b.texture, assets.AssetLease(Texture).none));

    // Components are independent copies: changing one instance leaves the other unchanged.
    world.get(second, Prop).?.hp = 9;
    try testing.expectEqual(default_hp, world.getConst(first, Prop).?.hp);
    try testing.expectEqual(@as(u32, 9), world.getConst(second, Prop).?.hp);

    // Each instance owns its own leases: three in total, two for the first instance and one for the second.
    try testing.expect(a.mesh.token.serial != b.mesh.token.serial);
    try testing.expectEqual(@as(usize, 2), scope.leaseCount(first));
    try testing.expectEqual(@as(usize, 1), scope.leaseCount(second));
    try testing.expectEqual(@as(usize, 3), table.liveCount());

    // Despawning both instances releases every lease, so nothing is retained afterwards.
    try testing.expect(try world.despawn(first));
    try testing.expect(try world.despawn(second));
    try testing.expectEqual(@as(u32, 0), svc.refCount(a.mesh.handle.raw));
    try testing.expectEqual(@as(u32, 0), svc.refCount(a.texture.handle.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(usize, 0), scope.boundEntityCount());
}

test "a missing required binding is refused before anything is acquired" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    var package: Package = .{};
    var registry = assets.ProviderRegistry.init(testing.allocator);
    defer registry.deinit();
    try configure(&svc, &registry, &package);

    var tpl = try crateTemplate(testing.allocator);
    defer tpl.deinit();

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, example_owner);
    defer scope.deinit();
    try scope.attach();

    // A sibling entity is alive, so the entity count is compared against a non-zero baseline.
    _ = try world.spawn();
    const entities_before = world.entity_count;

    // The texture is bound, but the required mesh is not. The mesh slot fails in the preflight, before any provider runs.
    try testing.expectError(error.MissingAssetBinding, tpl.instantiate(&scope, .{ .entries = &texture_only, .registry = &registry }));
    try testing.expectEqual(entities_before, world.entity_count);
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(usize, 0), scope.boundEntityCount());
    try testing.expectEqual(@as(usize, 0), svc.liveCount());
    try testing.expectEqual(@as(usize, 0), package.mesh_calls);
    try testing.expectEqual(@as(usize, 0), package.texture_calls);
}

test "a cooked template reads back with the same references and instances to the same assets" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    var package: Package = .{};
    var registry = assets.ProviderRegistry.init(testing.allocator);
    defer registry.deinit();
    try configure(&svc, &registry, &package);

    var tpl = try crateTemplate(testing.allocator);
    defer tpl.deinit();

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, example_owner);
    defer scope.deinit();
    try scope.attach();

    // Write the cooked bytes and check their canonical text.
    const bytes = try format.write(testing.allocator, Prop, &tpl);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(crate_text, bytes);

    // Read them back. The copy declares the same references, in the same order.
    var back = try format.read(testing.allocator, Prop, bytes, null);
    defer back.deinit();
    try testing.expectEqual(tpl.slotCount(), back.slotCount());
    for (tpl.slots.items, back.slots.items) |expected_slot, read_slot| {
        try testing.expectEqualStrings(expected_slot.field, read_slot.field);
        try testing.expectEqual(expected_slot.required, read_slot.required);
        try testing.expect(expected_slot.uri == null and read_slot.uri == null);
        try testing.expectEqualStrings(expected_slot.provider.?, read_slot.provider.?);
    }

    // Writing the copy again gives the same bytes, so the fingerprints match.
    const again = try format.write(testing.allocator, Prop, &back);
    defer testing.allocator.free(again);
    try testing.expectEqual(format.fingerprint(bytes), format.fingerprint(again));

    // Instancing the original and the copy with the same table gives the same mesh and texture assets.
    const original = try tpl.instantiate(&scope, .{ .entries = &both_slots, .registry = &registry });
    const restored = try back.instantiate(&scope, .{ .entries = &both_slots, .registry = &registry });
    const original_prop = world.getConst(original, Prop).?.*;
    const restored_prop = world.getConst(restored, Prop).?.*;
    try testing.expectEqualStrings(mesh_uri, restored_prop.mesh.assetUri());
    try testing.expectEqualStrings(texture_uri, restored_prop.texture.assetUri());
    try testing.expect(sameHandle(original_prop.mesh.handle.raw, restored_prop.mesh.handle.raw));
    try testing.expect(sameHandle(original_prop.texture.handle.raw, restored_prop.texture.handle.raw));
    try testing.expectEqual(default_hp, restored_prop.hp);

    try testing.expect(try world.despawn(original));
    try testing.expect(try world.despawn(restored));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "a failing slot is named by the diagnostic, and the lease taken for the slot before it is released" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    var package: Package = .{};
    var registry = assets.ProviderRegistry.init(testing.allocator);
    defer registry.deinit();
    try configure(&svc, &registry, &package);

    var tpl = try crateTemplate(testing.allocator);
    defer tpl.deinit();

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, example_owner);
    defer scope.deinit();
    try scope.attach();

    // The mesh slot resolves first and takes its lease. The texture URI is not in the package, so the instance fails there.
    const missing_texture = [_]assets.BindingTable.Entry{
        .{ .field = "mesh", .uri = mesh_uri },
        .{ .field = "texture", .uri = missing_texture_uri },
    };
    var report: assets.BindingDiagnostic = .{};
    try testing.expectError(error.UnknownAsset, tpl.instantiate(&scope, .{
        .entries = &missing_texture,
        .registry = &registry,
        .report = &report,
    }));

    // The diagnostic names the template, the component, the failing slot, its provider and its URI.
    try testing.expectEqualStrings("crate", report.template);
    try testing.expectEqualStrings(@typeName(Prop), report.component);
    try testing.expectEqualStrings("texture", report.field);
    try testing.expectEqualStrings(texture_provider, report.provider);
    try testing.expectEqualStrings(missing_texture_uri, report.uri.text());

    // Nothing is left behind: the mesh lease was released, and no entity was spawned.
    const mesh = (try svc.findByUri(mesh_uri)).?;
    try testing.expectEqual(@as(usize, 1), package.mesh_calls);
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(usize, 0), world.entity_count);
    try testing.expectEqual(@as(usize, 0), scope.boundEntityCount());
}
