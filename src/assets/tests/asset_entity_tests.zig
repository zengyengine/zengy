//! Assets mirrored as entities: spawn, change, reload, unload, slot reuse and the installed system.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const assets = @import("assets");

const AssetEntity = assets.entities.AssetEntity;
const Mesh = struct { vertices: u32 };
const Texture = struct { width: u32 };
const Note = struct { value: u32 };

fn rawImport(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
    return .{ .kind = try allocator.dupe(u8, "test/raw"), .bytes = try allocator.dupe(u8, raw) };
}

fn decodeMesh(_: std.mem.Allocator, bytes: []const u8) anyerror!Mesh {
    return .{ .vertices = @intCast(bytes.len) };
}

fn destroyMesh(_: std.mem.Allocator, _: *Mesh) void {}

fn loadMesh(svc: *assets.AssetService, uri: []const u8) !assets.AssetHandle {
    return (try svc.loadTypedFromBytes(Mesh, uri, "abc", decodeMesh, destroyMesh)).raw;
}

const importer: assets.ImporterDescriptor = .{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport };

test "each asset has one entity that follows it from load to unload" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerImporter(importer);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var mirror: assets.entities.AssetEntities = .init(testing.allocator);
    defer mirror.deinit();

    const mesh = try loadMesh(&svc, "project://a.bin");
    const raw = try svc.loadFromBytes("project://b.bin", "raw");
    try testing.expectEqual(@as(?engine.EntityHandle, null), mirror.entityOf(mesh));
    try mirror.sync(&world, &svc);
    const mesh_entity = mirror.entityOf(mesh).?;
    const raw_entity = mirror.entityOf(raw).?;
    try testing.expect(!std.meta.eql(mesh_entity, raw_entity));
    const seen = world.getConst(mesh_entity, AssetEntity).?;
    try testing.expectEqual(mesh, seen.handle);
    try testing.expectEqual(assets.AssetLoadState.ready, seen.state);
    try testing.expect(seen.is(Mesh) and !seen.is(Texture));
    try testing.expect(!world.getConst(raw_entity, AssetEntity).?.is(Mesh));

    // A reload keeps the entity and what systems attached to it.
    try world.set(mesh_entity, Note, .{ .value = 7 });
    const before = seen.version;
    try svc.reload(mesh, "abcdef");
    try mirror.sync(&world, &svc);
    try testing.expectEqual(mesh_entity, mirror.entityOf(mesh).?);
    try testing.expect(world.getConst(mesh_entity, AssetEntity).?.version > before);
    try testing.expectEqual(@as(u32, 7), world.getConst(mesh_entity, Note).?.value);
    try testing.expect(svc.setGpuState(mesh, .gpu_ready));
    try mirror.sync(&world, &svc);
    try testing.expectEqual(assets.GpuResidencyState.gpu_ready, world.getConst(mesh_entity, AssetEntity).?.gpu_state);

    // Despawning the entity does not unload the asset, and the next sync brings it back.
    _ = try world.despawn(raw_entity);
    try mirror.sync(&world, &svc);
    try testing.expect(world.isAlive(mirror.entityOf(raw).?));
    try testing.expect(svc.getLoadState(raw) != null);

    // A new asset in the same slot gets a new entity.
    try testing.expect(svc.forceUnload(mesh));
    const other = try loadMesh(&svc, "project://c.bin");
    try testing.expectEqual(mesh.index, other.index);
    try mirror.sync(&world, &svc);
    try testing.expect(!world.isAlive(mesh_entity));
    try testing.expectEqual(@as(?engine.EntityHandle, null), mirror.entityOf(mesh));
    try testing.expectEqual(other, world.getConst(mirror.entityOf(other).?, AssetEntity).?.handle);

    try testing.expect(svc.forceUnload(other));
    try testing.expect(svc.forceUnload(raw));
    try mirror.sync(&world, &svc);
    var left = try world.query(.{ .read = .{AssetEntity} });
    defer left.deinit();
    try testing.expect(left.next() == null);
}

const Changes = struct { count: u32 = 0 };

fn countChanges(ctx: *engine.SystemContext) !void {
    var query = try ctx.query(.{ .read = .{AssetEntity}, .changed = .{AssetEntity} });
    defer query.deinit();
    while (query.next()) |_| ctx.resources.get(Changes).?.count += 1;
}

test "systems see assets through queries, and only changed ones as changed" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(assets.module());
    try assets.entities.install(&app);
    try app.resources.insert(Changes, .{});
    try app.addSystem(.{ .name = "test.count", .stage = .update, .run = countChanges });
    try app.initialize();
    const svc = app.resources.get(assets.AssetService).?;
    try svc.registerImporter(importer);
    const first = try svc.loadFromBytes("project://a.bin", "a");
    _ = try svc.loadFromBytes("project://b.bin", "b");

    const changes = app.resources.get(Changes).?;
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), changes.count);
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), changes.count);
    try svc.reload(first, "aa");
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 3), changes.count);
}
