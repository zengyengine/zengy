//! Asset reference, lease, entity binding and template tests (A05, core slice).
//!
//! Covers double release, stale handles, wrong types, duplicate URIs, release while bound,
//! owner revocation, templates instanced twice, despawn release, and zero leaks at teardown.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const assets = @import("assets");

const Mesh = struct { vertices: u32 };
const Texture = struct { width: u32 };

/// Component with two asset slots and one plain field.
const Prop = struct {
    mesh: assets.AssetLease(Mesh) = .{},
    texture: assets.AssetLease(Texture) = .{},
    hp: u32 = 0,
};

const mesh_uri = "project://models/house.bin";
const other_mesh_uri = "project://models/other.bin";
const texture_uri = "project://textures/brick.bin";
const owner: u64 = 77;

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

test "AssetRef resolves typed assets and reports unknown and wrong-type" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);

    const ref = assets.AssetRef(Mesh).init(mesh_uri);
    try ref.validate();
    try testing.expect(sameHandle((try ref.lookup(&svc)).raw, mesh.raw));
    try testing.expect(sameHandle((try ref.resolve(&svc)).raw, mesh.raw));
    try testing.expect(mesh.get(&svc) != null);

    try testing.expectError(error.UnknownAsset, assets.AssetRef(Mesh).init("project://models/missing.bin").lookup(&svc));
    try testing.expectError(error.UnknownAsset, assets.AssetRef(Mesh).init("project://models/missing.bin").resolve(&svc));
    try testing.expectError(error.AssetTypeMismatch, assets.AssetRef(Texture).init(mesh_uri).lookup(&svc));
    try testing.expectError(error.AssetTypeMismatch, assets.AssetRef(Texture).init(mesh_uri).resolve(&svc));
    try testing.expectError(error.InvalidAssetUri, assets.AssetRef(Mesh).init("project://").validate());

    // Failed lookups and resolutions must not load anything.
    try testing.expectEqual(@as(usize, 1), svc.liveCount());
}

test "duplicate URIs resolve to one asset and share its retain count" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const first = try loadMesh(&svc, mesh_uri);
    const second = try loadMesh(&svc, "project://models/./house.bin");
    try testing.expect(sameHandle(first.raw, second.raw));

    const via_ref = try assets.AssetRef(Mesh).init("project://models//house.bin").resolve(&svc);
    try testing.expect(sameHandle(first.raw, via_ref.raw));
    try testing.expectEqual(@as(usize, 1), svc.liveCount());

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    const a = try table.acquire(&svc, 1, assets.AssetRef(Mesh).init(mesh_uri));
    const b = try table.acquire(&svc, 2, assets.AssetRef(Mesh).init("project://models/./house.bin"));
    try testing.expect(sameHandle(a.handle.raw, b.handle.raw));
    try testing.expectEqual(@as(u32, 2), svc.refCount(first.raw));
    try table.release(&svc, a);
    try table.release(&svc, b);
    try testing.expectEqual(@as(u32, 0), svc.refCount(first.raw));
}

test "double release is rejected and never over-releases the asset" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    const first = try table.acquire(&svc, 1, assets.AssetRef(Mesh).init(mesh_uri));
    const second = try table.acquire(&svc, 2, assets.AssetRef(Mesh).init(mesh_uri));
    try testing.expectEqual(@as(u32, 2), svc.refCount(mesh.raw));

    try table.release(&svc, first);
    try testing.expectError(error.LeaseReleased, table.release(&svc, first));
    // A copy of a released lease carries the same token and cannot release again either.
    const copy = first;
    try testing.expectError(error.LeaseReleased, table.release(&svc, copy));
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));

    try table.release(&svc, second);
    try testing.expectError(error.LeaseReleased, table.release(&svc, second));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "none and foreign lease tokens are rejected as invalid" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var other = assets.LeaseTable.init(testing.allocator);
    defer _ = other.deinit(&svc);

    const lease = try table.acquire(&svc, owner, assets.AssetRef(Mesh).init(mesh_uri));
    try testing.expectError(error.InvalidLease, table.release(&svc, assets.AssetLease(Mesh){}));
    try testing.expectError(error.InvalidLease, other.release(&svc, lease));
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try table.release(&svc, lease);
}

test "stale handles are rejected after forced unload and do not touch a reused slot" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const old = try loadMesh(&svc, mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    const lease = try table.acquire(&svc, owner, assets.AssetRef(Mesh).init(mesh_uri));
    try testing.expect(lease.get(&svc) != null);

    try testing.expect(svc.forceUnload(old.raw));
    try testing.expect(lease.get(&svc) == null);
    try testing.expectError(error.ReleasedAsset, assets.reference.validateHandle(Mesh, &svc, old.raw));
    try testing.expectEqual(@as(u32, 0), svc.refCount(old.raw));

    // The free slot is reused with a new generation. The stale lease must not touch it.
    const fresh = try loadMesh(&svc, other_mesh_uri);
    try testing.expectEqual(old.raw.index, fresh.raw.index);
    try testing.expect(old.raw.generation != fresh.raw.generation);
    const fresh_lease = try table.acquire(&svc, owner, assets.AssetRef(Mesh).init(other_mesh_uri));
    try testing.expectEqual(@as(u32, 1), svc.refCount(fresh.raw));

    try testing.expectError(error.ReleasedAsset, table.release(&svc, lease));
    try testing.expectEqual(@as(u32, 1), svc.refCount(fresh.raw));
    try table.release(&svc, fresh_lease);
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "wrong-type acquisition fails without leaving a retention" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);
    _ = try loadTexture(&svc, texture_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    try testing.expectError(error.AssetTypeMismatch, table.acquire(&svc, owner, assets.AssetRef(Texture).init(mesh_uri)));
    try testing.expectError(error.AssetTypeMismatch, table.acquire(&svc, owner, assets.AssetRef(Mesh).init(texture_uri)));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
}

test "a bound asset cannot be unloaded until its lease is released" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    const lease = try table.acquire(&svc, owner, assets.AssetRef(Mesh).init(mesh_uri));
    try testing.expectError(error.AssetInUse, svc.unload(mesh.raw));
    try table.release(&svc, lease);
    try testing.expect(try svc.unload(mesh.raw));
    try testing.expectEqual(@as(usize, 0), svc.liveCount());
}

test "owner revocation releases only that owner's leases and unloads orphaned assets" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);
    const texture = try loadTexture(&svc, texture_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    const module_a: u64 = 1;
    const module_b: u64 = 2;
    const a_mesh = try table.acquire(&svc, module_a, assets.AssetRef(Mesh).init(mesh_uri));
    const a_texture = try table.acquire(&svc, module_a, assets.AssetRef(Texture).init(texture_uri));
    const b_mesh = try table.acquire(&svc, module_b, assets.AssetRef(Mesh).init(mesh_uri));

    try testing.expectEqual(@as(usize, 2), try table.revokeOwner(&svc, module_a, true));
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try testing.expect(svc.getLoadState(texture.raw) == null);
    try testing.expectError(error.LeaseRevoked, table.release(&svc, a_mesh));
    try testing.expectError(error.LeaseRevoked, table.release(&svc, a_texture));
    try testing.expect(!table.isLive(a_mesh.token));
    try testing.expect(b_mesh.get(&svc) != null);

    // The revoked owner can acquire again; the new lease is live and unaffected by the revocation.
    const again = try table.acquire(&svc, module_a, assets.AssetRef(Mesh).init(mesh_uri));
    try testing.expect(table.isLive(again.token));
    try table.release(&svc, again);
    try table.release(&svc, b_mesh);
    try testing.expect(try svc.unload(mesh.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(usize, 0), svc.liveCount());
}

test "teardown reports leaked leases and releases them" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    _ = try table.acquire(&svc, owner, assets.AssetRef(Mesh).init(mesh_uri));
    try testing.expectEqual(@as(usize, 1), table.deinit(&svc));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expect(try svc.unload(mesh.raw));
    try testing.expectEqual(@as(usize, 0), svc.liveCount());
}

test "template declaration rejects unknown, non-asset, invalid and duplicate references" {
    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{ .hp = 7 });
    defer tpl.deinit();

    try testing.expectError(error.UnknownTemplateField, tpl.declareRef("nope", .{}));
    try testing.expectError(error.NotAnAssetField, tpl.declareRef("hp", .{}));
    try testing.expectError(error.InvalidAssetUri, tpl.declareRef("mesh", .{ .uri = "project://" }));
    try tpl.declareRef("mesh", .{ .uri = mesh_uri });
    try testing.expectError(error.DuplicateTemplateRef, tpl.declareRef("mesh", .{ .required = false }));
    try testing.expectEqual(@as(usize, 1), tpl.slotCount());
}

test "template instanced twice gives independent entities that share asset references" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);
    const texture = try loadTexture(&svc, texture_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);

    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{ .hp = 7 });
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = mesh_uri });
    try tpl.declareRef("texture", .{ .uri = texture_uri });

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const a = try tpl.instantiate(&scope, .empty);
    const b = try tpl.instantiate(&scope, .empty);
    try testing.expect(a.toU64() != b.toU64());

    const pa = world.getConst(a, Prop).?;
    const pb = world.getConst(b, Prop).?;
    try testing.expect(sameHandle(pa.mesh.handle.raw, mesh.raw));
    try testing.expect(sameHandle(pb.mesh.handle.raw, mesh.raw));
    try testing.expect(sameHandle(pa.texture.handle.raw, texture.raw));
    try testing.expect(sameHandle(pb.texture.handle.raw, texture.raw));
    try testing.expect(pa.mesh.get(&svc) != null);
    try testing.expectEqual(@as(u32, 2), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(u32, 2), svc.refCount(texture.raw));
    try testing.expectEqual(@as(usize, 4), table.liveCount());

    // Components are independent copies of the template value.
    world.get(b, Prop).?.hp = 9;
    try testing.expectEqual(@as(u32, 7), world.getConst(a, Prop).?.hp);
    try testing.expectEqual(@as(u32, 9), world.getConst(b, Prop).?.hp);
    try testing.expectEqual(@as(usize, 2), scope.boundEntityCount());

    // Each despawn releases that instance's leases exactly once.
    try testing.expect(try world.despawn(a));
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 1), scope.boundEntityCount());
    try testing.expect(try world.despawn(b));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(u32, 0), svc.refCount(texture.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(usize, 0), scope.releaseEntity(a));

    try testing.expect(try svc.unload(mesh.raw));
    try testing.expect(try svc.unload(texture.raw));
    try testing.expectEqual(@as(usize, 0), svc.liveCount());
}

test "instancing refuses missing bindings and rolls back partial acquisitions" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);
    _ = try loadTexture(&svc, texture_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);

    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{});
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = mesh_uri });
    try tpl.declareRef("texture", .{});

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    // The required texture slot has no binding: refused before the mesh is acquired.
    try testing.expectError(error.MissingAssetBinding, tpl.instantiate(&scope, .empty));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());

    // The mesh binding is acquired first, then the texture binding is a wrong type. The mesh must be released again.
    const wrong_type = [_]assets.BindingTable.Entry{.{ .field = "texture", .uri = mesh_uri }};
    try testing.expectError(error.AssetTypeMismatch, tpl.instantiate(&scope, .{ .entries = &wrong_type }));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(usize, 0), scope.boundEntityCount());
    try testing.expectEqual(@as(usize, 0), world.entity_count);
}

test "despawn releases each instance lease exactly once and teardown leaves nothing behind" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);
    const texture = try loadTexture(&svc, texture_uri);

    // Torn down explicitly below, so it has no defer here.
    var table = assets.LeaseTable.init(testing.allocator);

    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{});
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = mesh_uri });
    try tpl.declareRef("texture", .{ .uri = texture_uri });

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    try scope.attach();

    const a = try tpl.instantiate(&scope, .empty);
    const b = try tpl.instantiate(&scope, .empty);
    try testing.expect(try world.despawn(a));
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), scope.releaseEntity(a));
    try testing.expect(try world.despawn(b));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));

    // Teardown: no lease remains, so nothing is released and no asset stays loaded.
    try testing.expectEqual(@as(usize, 0), scope.boundEntityCount());
    scope.deinit();
    try testing.expectEqual(@as(usize, 0), table.deinit(&svc));
    try testing.expect(try svc.unload(mesh.raw));
    try testing.expect(try svc.unload(texture.raw));
    try testing.expectEqual(@as(usize, 0), svc.liveCount());
}

test "scope teardown releases leases of live entities without despawning them" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);
    const texture = try loadTexture(&svc, texture_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);

    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{});
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = mesh_uri });
    try tpl.declareRef("texture", .{ .uri = texture_uri });

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    try scope.attach();
    const a = try tpl.instantiate(&scope, .empty);

    scope.deinit();
    try testing.expect(world.isAlive(a));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());

    // The observer was detached, so despawning now cannot release anything twice.
    try testing.expect(try world.despawn(a));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expect(try svc.unload(mesh.raw));
    try testing.expect(try svc.unload(texture.raw));
}

test "owner revocation followed by despawn does not release twice" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    _ = try loadMesh(&svc, mesh_uri);
    _ = try loadTexture(&svc, texture_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);

    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{});
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = mesh_uri });
    try tpl.declareRef("texture", .{ .uri = texture_uri });

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();
    const a = try tpl.instantiate(&scope, .empty);

    try testing.expectEqual(@as(usize, 2), try table.revokeOwner(&svc, owner, true));
    try testing.expect(world.getConst(a, Prop).?.mesh.get(&svc) == null);
    try testing.expectEqual(@as(usize, 0), svc.liveCount());

    // Stale tokens are skipped silently, so the despawn releases nothing and nothing fails.
    try testing.expect(try world.despawn(a));
    try testing.expectEqual(@as(usize, 0), scope.boundEntityCount());
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(usize, 0), svc.liveCount());
}
