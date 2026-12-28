//! Reflected asset fields, the managed reflection adapter, per-slot diagnostics and named providers (A05).
//!
//! Covers: an asset field reflects as its URI only; a raw reflected write to a managed type is rejected and changes
//! nothing; a managed reflected patch acquires through the scope and releases what it replaces; failures name the
//! slot, the component, the template and the URI; provider names are unique and unknown names are reported; a URI
//! longer than the lease storage is rejected.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const assets = @import("assets");

const native = engine.reflection.native;
const patch = engine.reflection.patch;
const ReflectValue = engine.ReflectValue;

const Mesh = struct { vertices: u32 };
const Texture = struct { width: u32 };

/// Component with two asset fields and one plain field.
const Prop = struct {
    mesh: assets.AssetLease(Mesh) = .{},
    texture: assets.AssetLease(Texture) = .{},
    hp: u32 = 0,
};

const mesh_uri = "project://models/house.bin";
const other_mesh_uri = "project://models/other.bin";
const missing_uri = "project://models/missing.bin";
const texture_uri = "project://textures/brick.bin";
const missing_texture_uri = "project://textures/missing.bin";
const owner: u64 = 91;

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

fn decodeTexture(_: std.mem.Allocator, bytes: []const u8) anyerror!Texture {
    return .{ .width = @intCast(bytes.len) };
}

fn destroyTexture(_: std.mem.Allocator, _: *Texture) void {}

/// Registers the raw importer used for every `.bin` test asset.
fn configure(svc: *assets.AssetService) !void {
    try svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
}

fn loadMesh(svc: *assets.AssetService, uri: []const u8) !assets.TypedAssetHandle(Mesh) {
    return svc.loadTypedFromBytes(Mesh, uri, "mesh-bytes", decodeMesh, destroyMesh);
}

fn loadTexture(svc: *assets.AssetService, uri: []const u8) !assets.TypedAssetHandle(Texture) {
    return svc.loadTypedFromBytes(Texture, uri, "texture-bytes", decodeTexture, destroyTexture);
}

fn sameHandle(a: assets.AssetHandle, b: assets.AssetHandle) bool {
    return a.index == b.index and a.generation == b.generation;
}

/// A reflected string. Reflected strings are mutable slices, so tests make a mutable view of their constant text.
fn stringValue(text: []const u8) ReflectValue {
    return .{ .string = @constCast(text) };
}

test "asset fields reflect as their URI and never expose the token or the handle" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    _ = try loadMesh(&svc, mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const entity = try world.spawn();
    try scope.setComponent(entity, Prop, .{ .mesh = try scope.bind(Mesh, mesh_uri), .hp = 3 });

    var tree = try native.toValue(Prop, testing.allocator, world.getConst(entity, Prop).?.*);
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), tree.object.len);
    try testing.expectEqualStrings(mesh_uri, tree.getPath("mesh").?.string);
    try testing.expectEqualStrings("", tree.getPath("texture").?.string);
    try testing.expect(tree.getPath("mesh.token") == null);
    try testing.expect(tree.getPath("mesh.handle") == null);

    const desc = native.describe(Prop);
    try testing.expect(desc.fields[0].type_desc.managed);
    try testing.expectEqual(native.Kind.custom, desc.fields[0].type_desc.kind);
    try testing.expect(!desc.fields[2].type_desc.managed);
    try testing.expect(native.containsManaged(Prop));
    try testing.expect(!native.containsManaged(Mesh));
}

test "a reflected write yields a pending lease that only the scope acquires" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    var tree = try native.toValue(Prop, testing.allocator, Prop{ .hp = 1 });
    defer tree.deinit(testing.allocator);
    var uri = stringValue(mesh_uri);
    try tree.setPath(testing.allocator, "mesh", &uri);

    // Decoding names the asset but retains nothing.
    const decoded = try native.fromValue(Prop, &tree);
    try testing.expect(!decoded.mesh.isBound());
    try testing.expectEqualStrings(mesh_uri, decoded.mesh.assetUri());
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());

    // Writing it through the scope acquires the lease, and despawning releases it.
    const entity = try world.spawn();
    try scope.setComponent(entity, Prop, decoded);
    const stored = world.getConst(entity, Prop).?.mesh;
    try testing.expect(stored.isBound());
    try testing.expect(sameHandle(stored.handle.raw, mesh.raw));
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "raw reflected writes to a component with a managed field are rejected and change nothing" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const entity = try world.spawn();
    try scope.setComponent(entity, Prop, .{ .mesh = try scope.bind(Mesh, mesh_uri), .hp = 3 });
    const base = world.getConst(entity, Prop).?.*;

    const hp_edit = [_]patch.Entry{.{ .path = "hp", .value = .{ .unsigned = 9 } }};
    const mesh_edit = [_]patch.Entry{.{ .path = "mesh", .value = stringValue(other_mesh_uri) }};
    try testing.expectError(error.ManagedWriteRequired, patch.apply(Prop, testing.allocator, base, &hp_edit));
    try testing.expectError(error.ManagedWriteRequired, patch.apply(Prop, testing.allocator, base, &mesh_edit));
    try testing.expectError(error.ManagedWriteRequired, patch.resetToDefault(Prop, testing.allocator, base, &.{"hp"}));
    try testing.expectError(error.ManagedWriteRequired, patch.patchComponent(testing.allocator, &world, entity, Prop, &hp_edit));

    try testing.expectEqual(@as(u32, 3), world.getConst(entity, Prop).?.hp);
    try testing.expectEqualStrings(mesh_uri, world.getConst(entity, Prop).?.mesh.assetUri());
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 1), table.liveCount());
    try testing.expect(try world.despawn(entity));
}

test "a managed reflected patch rebinds an asset field through the scope and keeps the rest" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);
    const other = try loadMesh(&svc, other_mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const entity = try world.spawn();
    try scope.setComponent(entity, Prop, .{ .mesh = try scope.bind(Mesh, mesh_uri), .hp = 3 });

    const edits = [_]patch.Entry{.{ .path = "mesh", .value = stringValue(other_mesh_uri) }};
    try scope.patchComponent(entity, Prop, &edits, null);
    const after = world.getConst(entity, Prop).?.*;
    try testing.expectEqualStrings(other_mesh_uri, after.mesh.assetUri());
    try testing.expect(sameHandle(after.mesh.handle.raw, other.raw));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(u32, 1), svc.refCount(other.raw));
    try testing.expectEqual(@as(usize, 1), table.liveCount());
    try testing.expectEqual(@as(u32, 3), after.hp);

    // A patch that leaves the URI alone keeps the same lease.
    const hp_edit = [_]patch.Entry{.{ .path = "hp", .value = .{ .unsigned = 9 } }};
    try scope.patchComponent(entity, Prop, &hp_edit, null);
    const kept = world.getConst(entity, Prop).?.*;
    try testing.expect(std.meta.eql(kept.mesh.token, after.mesh.token));
    try testing.expectEqual(@as(u32, 9), kept.hp);
    try testing.expectEqual(@as(u32, 1), svc.refCount(other.raw));

    // A patch on an entity without the component is refused before anything changes.
    const bare = try world.spawn();
    try testing.expectError(error.ComponentNotFound, scope.patchComponent(bare, Prop, &hp_edit, null));

    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(u32, 0), svc.refCount(other.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expect(try world.despawn(bare));
}

test "a failing managed write names the slot and URI, and keeps the old lease" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);
    const texture = try loadTexture(&svc, texture_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const entity = try world.spawn();
    try scope.setComponent(entity, Prop, .{ .mesh = try scope.bind(Mesh, mesh_uri) });

    var report: assets.BindingDiagnostic = .{};
    const missing = [_]patch.Entry{.{ .path = "mesh", .value = stringValue(missing_uri) }};
    try testing.expectError(error.UnknownAsset, scope.patchComponent(entity, Prop, &missing, &report));
    try testing.expectEqualStrings(@typeName(Prop), report.component);
    try testing.expectEqualStrings("mesh", report.field);
    try testing.expectEqualStrings(missing_uri, report.uri.text());
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try testing.expectEqualStrings(mesh_uri, world.getConst(entity, Prop).?.mesh.assetUri());

    // A pending lease of the wrong asset type fails the same way, through the report-taking setter.
    report = .{};
    const wrong_type: Prop = .{ .texture = .{ .uri = try assets.FixedUri.normalized(mesh_uri) } };
    try testing.expectError(error.AssetTypeMismatch, scope.setComponentReport(entity, Prop, wrong_type, &report));
    try testing.expectEqualStrings("texture", report.field);
    try testing.expectEqualStrings(mesh_uri, report.uri.text());
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(u32, 0), svc.refCount(texture.raw));

    // A successful write clears the report.
    report = .{ .field = "mesh", .uri = assets.FixedUri.truncated(missing_uri) };
    const fine = [_]patch.Entry{.{ .path = "mesh", .value = stringValue(mesh_uri) }};
    try scope.patchComponent(entity, Prop, &fine, &report);
    try testing.expectEqualStrings("", report.field);
    try testing.expectEqual(@as(usize, 0), report.uri.len);

    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "a failed instancing names the template, component, slot and URI, and the report is optional" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);
    const texture = try loadTexture(&svc, texture_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{ .hp = 2 });
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = mesh_uri });
    try tpl.declareRef("texture", .{ .uri = missing_texture_uri });

    var report: assets.BindingDiagnostic = .{};
    try testing.expectError(error.UnknownAsset, tpl.instantiate(&scope, .{ .report = &report }));
    try testing.expectEqualStrings("crate", report.template);
    try testing.expectEqualStrings(@typeName(Prop), report.component);
    try testing.expectEqualStrings("texture", report.field);
    try testing.expectEqualStrings(missing_texture_uri, report.uri.text());
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());

    // Without a report the same failure still fails, and nothing is left behind.
    try testing.expectError(error.UnknownAsset, tpl.instantiate(&scope, .empty));
    try testing.expectEqual(@as(usize, 0), world.entity_count);

    // A required slot with no binding names the slot but has no URI to report.
    var strict = try assets.AssetTemplate(Prop).init(testing.allocator, "strict", .{});
    defer strict.deinit();
    try strict.declareRef("mesh", .{ .uri = mesh_uri });
    try strict.declareRef("texture", .{});
    try testing.expectError(error.MissingAssetBinding, strict.instantiate(&scope, .{ .report = &report }));
    try testing.expectEqualStrings("strict", report.template);
    try testing.expectEqualStrings("texture", report.field);
    try testing.expectEqual(@as(usize, 0), report.uri.len);

    // A table that fixes the failing slot succeeds, and the report is left cleared.
    const fixed = [_]assets.BindingTable.Entry{.{ .field = "texture", .uri = texture_uri }};
    const entity = try tpl.instantiate(&scope, .{ .entries = &fixed, .report = &report });
    try testing.expectEqualStrings("", report.field);
    try testing.expectEqualStrings("", report.component);
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(u32, 1), svc.refCount(texture.raw));
    try testing.expect(try world.despawn(entity));
}

test "a provider is registered once by name, resolves its slots and unknown names are reported" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);
    const texture = try loadTexture(&svc, texture_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    var registry = assets.ProviderRegistry.init(testing.allocator);
    defer registry.deinit();
    var cooked = Cooked{ .handle = mesh.raw };
    var wrong = Cooked{ .handle = texture.raw };
    try registry.register(.{ .name = "cooked", .owner_id = 5, .context = &cooked, .resolve = resolveCooked });
    try testing.expectError(error.DuplicateProvider, registry.register(.{ .name = "cooked", .owner_id = 6, .resolve = resolveFailing }));
    try testing.expectError(error.InvalidProviderName, registry.register(.{ .name = "", .resolve = resolveFailing }));
    try registry.register(.{ .name = "wrong", .owner_id = 7, .context = &wrong, .resolve = resolveCooked });
    try testing.expectEqual(@as(usize, 2), registry.count());
    try testing.expectEqual(@as(u64, 5), registry.find("cooked").?.owner_id);

    // A slot that names a provider resolves through it and retains the handle the provider returned.
    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{});
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = mesh_uri, .provider = "cooked" });
    try tpl.declareRef("texture", .{ .uri = texture_uri });

    var report: assets.BindingDiagnostic = .{};
    const entity = try tpl.instantiate(&scope, .{ .registry = &registry, .report = &report });
    try testing.expectEqual(@as(usize, 1), cooked.calls);
    try testing.expectEqualStrings(mesh_uri, world.getConst(entity, Prop).?.mesh.assetUri());
    try testing.expect(sameHandle(world.getConst(entity, Prop).?.mesh.handle.raw, mesh.raw));
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));

    // A name that is not registered is reported by name, with or without a registry.
    var ghost = try assets.AssetTemplate(Prop).init(testing.allocator, "ghost", .{});
    defer ghost.deinit();
    try ghost.declareRef("mesh", .{ .uri = mesh_uri, .provider = "missing-cooked" });
    try ghost.declareRef("texture", .{ .uri = texture_uri });
    try testing.expectError(error.UnknownProvider, ghost.instantiate(&scope, .{ .registry = &registry, .report = &report }));
    try testing.expectEqualStrings("missing-cooked", report.provider);
    try testing.expectEqualStrings("mesh", report.field);
    try testing.expectEqualStrings("ghost", report.template);
    try testing.expectError(error.UnknownProvider, ghost.instantiate(&scope, .{ .report = &report }));
    try testing.expectEqualStrings("missing-cooked", report.provider);

    // A provider that returns an asset of the wrong type is refused like any other wrong-type lease.
    var mismatch = try assets.AssetTemplate(Prop).init(testing.allocator, "mismatch", .{});
    defer mismatch.deinit();
    try mismatch.declareRef("mesh", .{ .uri = mesh_uri, .provider = "wrong" });
    try mismatch.declareRef("texture", .{ .uri = texture_uri });
    try testing.expectError(error.AssetTypeMismatch, mismatch.instantiate(&scope, .{ .registry = &registry, .report = &report }));
    try testing.expectEqualStrings("wrong", report.provider);
    // Only the entity instanced above holds the texture; the refused mismatch retained nothing.
    try testing.expectEqual(@as(u32, 1), svc.refCount(texture.raw));

    // Unregistering by owner removes exactly that owner's providers.
    try testing.expectEqual(@as(usize, 1), registry.unregisterByOwner(5));
    try testing.expect(registry.find("cooked") == null);
    try testing.expectEqual(@as(usize, 1), registry.count());

    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

/// Provider state for the tests: it returns a fixed handle and counts its calls.
const Cooked = struct {
    handle: assets.AssetHandle,
    calls: usize = 0,
};

fn resolveCooked(context: ?*anyopaque, _: *assets.AssetService, _: []const u8) anyerror!assets.AssetHandle {
    const cooked: *Cooked = @ptrCast(@alignCast(context.?));
    cooked.calls += 1;
    return cooked.handle;
}

fn resolveFailing(_: ?*anyopaque, _: *assets.AssetService, _: []const u8) anyerror!assets.AssetHandle {
    return error.UnknownAsset;
}

test "a URI longer than the lease storage is rejected, and invalid URI text is rejected by the adapter" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    // 10 bytes of scheme plus 120 path bytes: longer than any lease can store.
    var long_buffer: [130]u8 = undefined;
    @memcpy(long_buffer[0..10], "project://");
    @memset(long_buffer[10..], 'a');
    const long_uri: []const u8 = &long_buffer;
    try testing.expectError(error.UriTooLong, scope.bind(Mesh, long_uri));
    try testing.expectEqual(@as(usize, 0), table.liveCount());

    var tree = try native.toValue(Prop, testing.allocator, Prop{});
    defer tree.deinit(testing.allocator);
    var long_value = stringValue(long_uri);
    try tree.setPath(testing.allocator, "mesh", &long_value);
    try testing.expectError(error.AdapterRejected, native.fromValue(Prop, &tree));
    var bad_value = stringValue("project://");
    try tree.setPath(testing.allocator, "mesh", &bad_value);
    try testing.expectError(error.AdapterRejected, native.fromValue(Prop, &tree));
}

test "a cloned asset field keeps its URI and holds its own lease" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const entity = try world.spawn();
    try scope.setComponent(entity, Prop, .{ .mesh = try scope.bind(Mesh, mesh_uri), .hp = 4 });

    var result = try scope.cloneEntities(.{ .roots = &.{entity}, .external_refs = .keep_external }, .{Prop});
    defer result.deinit(testing.allocator);
    const clone = result.remap.get(entity).?;
    const copy = world.getConst(clone, Prop).?.mesh;
    try testing.expectEqualStrings(mesh_uri, copy.assetUri());
    try testing.expect(copy.isBound());
    try testing.expectEqual(@as(u32, 2), svc.refCount(mesh.raw));

    try testing.expect(try world.despawn(clone));
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "binding scope lookups stay correct across despawn churn that purges map tombstones" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    _ = try loadMesh(&svc, mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    var live: [16]engine.EntityHandle = undefined;
    for (&live) |*entity| {
        entity.* = try world.spawn();
        try scope.setComponent(entity.*, Prop, .{ .mesh = try scope.bind(Mesh, mesh_uri) });
    }
    const capacity = scope.entries.capacity();
    for (0..2_000) |i| {
        const slot = i % live.len;
        const stale = live[slot];
        _ = try world.despawn(stale);
        try testing.expectEqual(@as(usize, 0), scope.leaseCount(stale));
        live[slot] = try world.spawn();
        try scope.setComponent(live[slot], Prop, .{ .mesh = try scope.bind(Mesh, mesh_uri), .hp = @intCast(i) });
    }
    // Churn reuses the table in place instead of growing it.
    try testing.expectEqual(capacity, scope.entries.capacity());
    try testing.expectEqual(live.len, scope.boundEntityCount());
    for (live) |entity| try testing.expectEqual(@as(usize, 1), scope.leaseCount(entity));
    try testing.expectEqual(live.len, table.liveCount());
}

const labelled_mesh_uri = "project://models/house.scn";
const labelled_sub_uri = "project://models/house.scn#Main";

fn destroyLabelledMesh(allocator: std.mem.Allocator, value: *Mesh) void {
    allocator.destroy(value);
}

const LabelledMeshLoader = struct {
    fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
        const parent = try ctx.allocator.create(Mesh);
        parent.* = .{ .vertices = @intCast(source.len) };
        errdefer destroyLabelledMesh(ctx.allocator, parent);
        try ctx.setPrimaryTyped(Mesh, "mesh", parent.*);
        ctx.allocator.destroy(parent);
        const child = try ctx.allocator.create(Mesh);
        child.* = .{ .vertices = 7 };
        _ = try ctx.addTypedSubAsset(Mesh, "Main", "mesh", child, null, destroyLabelledMeshErased);
    }

    fn destroyLabelledMeshErased(allocator: std.mem.Allocator, erased: *anyopaque) void {
        destroyLabelledMesh(allocator, @ptrCast(@alignCast(erased)));
    }
};

const labelled_loader_vtable = assets.AssetLoaderVTable{ .load = LabelledMeshLoader.load };

fn configureLabelled(svc: *assets.AssetService, mem: *assets.MemoryAssetSource) !void {
    try mem.put("models/house.scn", "house");
    try mem.put("textures/brick.bin", "texture-bytes");
    try svc.registerSource(mem.descriptor("mem", "project", 100, 0));
    try svc.registerLoader(.{ .id = "scn", .extension = ".scn", .vtable = &labelled_loader_vtable });
    try svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
}

test "a restarted service keeps URI, label, and type when load order changes" {
    var first_mem = assets.MemoryAssetSource.init(testing.allocator);
    defer first_mem.deinit();
    var first = assets.AssetService.init(testing.allocator);
    defer first.deinit();
    try configureLabelled(&first, &first_mem);
    _ = try first.load(Mesh, labelled_sub_uri);
    _ = try loadTexture(&first, texture_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&first);
    const mesh_lease = try table.acquire(&first, owner, assets.AssetRef(Mesh).init(labelled_sub_uri));
    const texture_lease = try table.acquire(&first, owner, assets.AssetRef(Texture).init(texture_uri));
    const saved_mesh = mesh_lease.unbound();
    const saved_texture = texture_lease.unbound();
    try testing.expectEqualStrings(labelled_sub_uri, saved_mesh.assetUri());
    try table.release(&first, mesh_lease);
    try table.release(&first, texture_lease);

    var second_mem = assets.MemoryAssetSource.init(testing.allocator);
    defer second_mem.deinit();
    var second = assets.AssetService.init(testing.allocator);
    defer second.deinit();
    try configureLabelled(&second, &second_mem);
    // Reverse load order. The saved lease keeps the labelled URI, not a transient index.
    _ = try loadTexture(&second, saved_texture.assetUri());
    _ = try second.load(Mesh, saved_mesh.assetUri());
    var table2 = assets.LeaseTable.init(testing.allocator);
    defer _ = table2.deinit(&second);
    const mesh_again = try table2.acquire(&second, owner, assets.AssetRef(Mesh).init(saved_mesh.assetUri()));
    const texture_again = try table2.acquire(&second, owner, assets.AssetRef(Texture).init(saved_texture.assetUri()));
    try testing.expectEqualStrings(labelled_sub_uri, mesh_again.assetUri());
    try testing.expectEqualStrings(texture_uri, texture_again.assetUri());
    const parsed = try assets.AssetUri.parse(mesh_again.assetUri());
    try testing.expectEqualStrings("Main", parsed.label.?);
    try testing.expectEqualStrings("models/house.scn", parsed.path);
    try testing.expect(mesh_again.get(&second) != null);
    try testing.expectEqual(@as(u32, 7), mesh_again.get(&second).?.vertices);
    try testing.expect(texture_again.get(&second) != null);
    try testing.expectEqualStrings(@typeName(Mesh), assets.AssetRef(Mesh).type_name);
    try testing.expectEqualStrings(@typeName(Texture), assets.AssetRef(Texture).type_name);
}
