//! Component lifecycle and template resolver tests (A05.2 and A05.3).
//!
//! Covers replace, failed replace, prepared writes that fail at commit, remove, clone retention, double
//! release, revoked leases, duplicate ownership, optional and missing template references, binding-table
//! overrides, and zero leaked leases at teardown.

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

/// Component with two lease fields of the same type, for duplicate-ownership checks.
const Holder = struct {
    first: assets.AssetLease(Mesh) = .{},
    second: assets.AssetLease(Mesh) = .{},
};

const mesh_uri = "project://models/house.bin";
const other_mesh_uri = "project://models/other.bin";
const texture_uri = "project://textures/brick.bin";
const missing_texture_uri = "project://textures/absent.bin";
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

test "replacing a component releases the old lease once and holds the new one" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const old_mesh = try loadMesh(&svc, mesh_uri);
    const new_mesh = try loadMesh(&svc, other_mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const entity = try world.spawn();
    const first = try scope.bind(Mesh, mesh_uri);
    try scope.setComponent(entity, Prop, .{ .mesh = first });
    try testing.expectEqual(@as(u32, 1), svc.refCount(old_mesh.raw));

    const second = try scope.bind(Mesh, other_mesh_uri);
    try scope.setComponent(entity, Prop, .{ .mesh = second, .hp = 2 });
    try testing.expectEqual(@as(u32, 0), svc.refCount(old_mesh.raw));
    try testing.expectEqual(@as(u32, 1), svc.refCount(new_mesh.raw));
    try testing.expectEqual(@as(usize, 1), scope.leaseCount(entity));
    try testing.expectEqual(@as(u32, 2), world.getConst(entity, Prop).?.hp);
    // The component's lease keeps the new asset alive, so a forced-free unload is refused.
    try testing.expectError(error.AssetInUse, svc.unload(new_mesh.raw));

    // Writing the same lease again keeps it: nothing is released and nothing is added.
    try scope.setComponent(entity, Prop, .{ .mesh = second, .hp = 3 });
    try testing.expectEqual(@as(u32, 1), svc.refCount(new_mesh.raw));
    try testing.expectEqual(@as(usize, 1), scope.leaseCount(entity));

    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(u32, 0), svc.refCount(new_mesh.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "a failing replace keeps the old lease in place" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);
    _ = try loadMesh(&svc, other_mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const entity = try world.spawn();
    const held = try scope.bind(Mesh, mesh_uri);
    try scope.setComponent(entity, Prop, .{ .mesh = held });

    // The replacement lease is already released, so the prepare step rejects it before anything changes.
    const stale = try scope.bind(Mesh, other_mesh_uri);
    try table.release(&svc, stale);
    try testing.expectError(error.LeaseReleased, scope.setComponent(entity, Prop, .{ .mesh = stale }));
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 1), scope.leaseCount(entity));
    try testing.expect(std.meta.eql(world.getConst(entity, Prop).?.mesh.token, held.token));

    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "a prepared write that fails at commit keeps the old lease and can be retried" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const old_mesh = try loadMesh(&svc, mesh_uri);
    const new_mesh = try loadMesh(&svc, other_mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const entity = try world.spawn();
    const held = try scope.bind(Mesh, mesh_uri);
    try scope.setComponent(entity, Prop, .{ .mesh = held });
    const fresh = try scope.bind(Mesh, other_mesh_uri);

    var write = try scope.prepareSet(entity, Prop, .{ .mesh = fresh });
    defer write.abort();
    {
        // An open query makes the World refuse the structural write at commit time.
        var query = try world.query(.{ .read = .{Prop} });
        defer query.deinit();
        try testing.expectError(error.MutationDuringActiveQuery, write.commit());
    }
    try testing.expectEqual(@as(u32, 1), svc.refCount(old_mesh.raw));
    try testing.expectEqual(@as(u32, 1), svc.refCount(new_mesh.raw));
    try testing.expectEqual(@as(usize, 1), scope.leaseCount(entity));
    try testing.expect(std.meta.eql(world.getConst(entity, Prop).?.mesh.token, held.token));

    // The write is still pending, so the same commit succeeds once the query is closed.
    try testing.expect(try write.commit());
    try testing.expectEqual(@as(u32, 0), svc.refCount(old_mesh.raw));
    try testing.expectEqual(@as(u32, 1), svc.refCount(new_mesh.raw));
    try testing.expectError(error.StalePreparedWrite, write.commit());

    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "a prepared write is rejected when the scope changed after it was prepared" {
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
    const other = try world.spawn();
    try scope.setComponent(entity, Prop, .{ .mesh = try scope.bind(Mesh, mesh_uri) });

    var write = try scope.prepareRemove(entity, Prop);
    defer write.abort();
    try scope.setComponent(other, Prop, .{});
    try testing.expectError(error.StalePreparedWrite, write.commit());
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 1), scope.leaseCount(entity));

    try testing.expect(try world.despawn(entity));
    try testing.expect(try world.despawn(other));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "removing a component releases its lease exactly once" {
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
    try scope.setComponent(entity, Prop, .{ .mesh = try scope.bind(Mesh, mesh_uri) });
    try testing.expect(try scope.removeComponent(entity, Prop));
    try testing.expect(!world.has(entity, Prop));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), scope.leaseCount(entity));

    // Removing an absent component is a no-op and releases nothing again.
    try testing.expect(!(try scope.removeComponent(entity, Prop)));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "leases the scope does not own are never released by a managed write" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);
    _ = try loadMesh(&svc, other_mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    // Written with a raw World write, so the scope never adopted this lease.
    const entity = try world.spawn();
    const manual = try table.acquire(&svc, owner, assets.AssetRef(Mesh).init(mesh_uri));
    try world.set(entity, Prop, .{ .mesh = manual });

    try scope.setComponent(entity, Prop, .{});
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), scope.leaseCount(entity));
    try table.release(&svc, manual);
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expect(try world.despawn(entity));
}

test "double release is reported and the asset is never over-released" {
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
    const held = try scope.bind(Mesh, mesh_uri);
    try scope.setComponent(entity, Prop, .{ .mesh = held });
    try testing.expectEqual(@as(usize, 1), scope.releaseEntity(entity));
    try testing.expectEqual(@as(usize, 0), scope.releaseEntity(entity));
    try testing.expectError(error.LeaseReleased, table.release(&svc, held));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));

    // A new lease on the same asset is counted on its own; the stale double release did not touch it.
    const again = try table.acquire(&svc, owner, assets.AssetRef(Mesh).init(mesh_uri));
    try testing.expectError(error.LeaseReleased, table.release(&svc, held));
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try table.release(&svc, again);
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expect(try world.despawn(entity));
}

test "cloning an entity gives the clone its own lease, released once by each despawn" {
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
    try testing.expectEqual(@as(u32, 2), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 2), table.liveCount());
    try testing.expectEqual(@as(usize, 1), scope.leaseCount(clone));
    try testing.expectEqual(@as(u32, 4), world.getConst(clone, Prop).?.hp);

    const source = world.getConst(entity, Prop).?.mesh;
    const copy = world.getConst(clone, Prop).?.mesh;
    try testing.expect(!std.meta.eql(source.token, copy.token));
    try testing.expect(sameHandle(source.handle.raw, copy.handle.raw));

    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try testing.expect(copy.get(&svc) != null);
    try testing.expect(try world.despawn(clone));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(usize, 0), scope.releaseEntity(clone));
    try testing.expect(try svc.unload(mesh.raw));
}

test "cloning a component whose lease was revoked fails and leaves no clone behind" {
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
    try scope.setComponent(entity, Prop, .{ .mesh = try scope.bind(Mesh, mesh_uri) });
    try testing.expectEqual(@as(usize, 1), try table.revokeOwner(&svc, owner, true));

    const entities_before = world.entity_count;
    try testing.expectError(error.LeaseRevoked, scope.cloneEntities(.{ .roots = &.{entity}, .external_refs = .keep_external }, .{Prop}));
    try testing.expectEqual(entities_before, world.entity_count);
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(usize, 0), svc.liveCount());

    // The stale lease does not block a later replacement, and its release is not repeated.
    try scope.setComponent(entity, Prop, .{});
    try testing.expectEqual(@as(usize, 0), scope.leaseCount(entity));
    try testing.expect(try world.despawn(entity));
}

test "a lease already owned by the scope cannot be adopted again" {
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

    const first = try world.spawn();
    const second = try world.spawn();
    const held = try scope.bind(Mesh, mesh_uri);
    try scope.setComponent(first, Prop, .{ .mesh = held });
    try testing.expectError(error.LeaseAlreadyBound, scope.setComponent(second, Prop, .{ .mesh = held }));

    // The same lease twice in one value is rejected too.
    const fresh = try scope.bind(Mesh, mesh_uri);
    try testing.expectError(error.LeaseAlreadyBound, scope.setComponent(second, Holder, .{ .first = fresh, .second = fresh }));
    try testing.expectEqual(@as(u32, 2), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), scope.leaseCount(second));
    try table.release(&svc, fresh);

    try testing.expect(try world.despawn(first));
    try testing.expect(try world.despawn(second));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "template with an optional unbound reference instances without acquiring it" {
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
    try tpl.declareRef("texture", .{ .required = false });

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const entity = try tpl.instantiate(&scope, .empty);
    try testing.expect(world.getConst(entity, Prop).?.mesh.isBound());
    try testing.expect(!world.getConst(entity, Prop).?.texture.isBound());
    try testing.expectEqual(@as(usize, 1), scope.leaseCount(entity));
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(u32, 0), svc.refCount(texture.raw));

    // A later instance binds the optional slot through a table; the shared mesh gains one more holder.
    const bind_texture = [_]assets.BindingTable.Entry{.{ .field = "texture", .uri = texture_uri }};
    const bound = try tpl.instantiate(&scope, .{ .entries = &bind_texture });
    try testing.expect(world.getConst(bound, Prop).?.texture.isBound());
    try testing.expectEqual(@as(usize, 2), scope.leaseCount(bound));
    try testing.expectEqual(@as(u32, 2), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(u32, 1), svc.refCount(texture.raw));

    try testing.expect(try world.despawn(entity));
    try testing.expect(try world.despawn(bound));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "template instancing with a missing or failing required binding leaves no leaked lease" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);

    // Torn down explicitly below, so the leak count can be asserted.
    var table = assets.LeaseTable.init(testing.allocator);
    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{});
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = mesh_uri });
    try tpl.declareRef("texture", .{});

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    try scope.attach();

    // No binding for the required texture: refused before the mesh is acquired.
    try testing.expectError(error.MissingAssetBinding, tpl.instantiate(&scope, .empty));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));

    // The texture binding names a missing asset: the mesh is acquired first and must be released again.
    const missing = [_]assets.BindingTable.Entry{.{ .field = "texture", .uri = missing_texture_uri }};
    try testing.expectError(error.UnknownAsset, tpl.instantiate(&scope, .{ .entries = &missing }));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(usize, 0), world.entity_count);
    try testing.expectEqual(@as(usize, 0), scope.boundEntityCount());

    scope.deinit();
    try testing.expectEqual(@as(usize, 0), table.deinit(&svc));
    try testing.expect(try svc.unload(mesh.raw));
    try testing.expectEqual(@as(usize, 0), svc.liveCount());
}

test "a binding table overrides template defaults per instance and shares handles per URI" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh_a = try loadMesh(&svc, mesh_uri);
    const mesh_b = try loadMesh(&svc, other_mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{});
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = mesh_uri });
    try tpl.declareRef("texture", .{ .required = false });

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const a = try tpl.instantiate(&scope, .empty);
    const override = [_]assets.BindingTable.Entry{.{ .field = "mesh", .uri = other_mesh_uri }};
    const b = try tpl.instantiate(&scope, .{ .entries = &override });
    const c = try tpl.instantiate(&scope, .{ .entries = &override });
    try testing.expect(sameHandle(world.getConst(a, Prop).?.mesh.handle.raw, mesh_a.raw));
    try testing.expect(sameHandle(world.getConst(b, Prop).?.mesh.handle.raw, mesh_b.raw));
    try testing.expect(sameHandle(world.getConst(c, Prop).?.mesh.handle.raw, mesh_b.raw));
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh_a.raw));
    try testing.expectEqual(@as(u32, 2), svc.refCount(mesh_b.raw));

    // Components are independent copies: changing one instance leaves the others alone.
    world.get(c, Prop).?.hp = 9;
    try testing.expectEqual(@as(u32, 0), world.getConst(b, Prop).?.hp);
    try testing.expectEqual(@as(u32, 9), world.getConst(c, Prop).?.hp);

    try testing.expect(try world.despawn(a));
    try testing.expect(try world.despawn(b));
    try testing.expect(try world.despawn(c));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}
