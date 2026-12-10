//! Hot reload of bound assets (A05.2): a same-type reload keeps handle identity and every lease, a payload type
//! change is refused while the asset is retained, a retained sub-asset cannot silently disappear, and every
//! failure keeps the old payload and is reported through `getReloadError`.

const std = @import("std");
const testing = std.testing;
const assets = @import("assets");

const Mesh = struct { vertices: u32 };
const Texture = struct { width: u32 };

const owner: u64 = 91;
const mesh_uri = "memory://model.mesh";
const mesh_path = "model.mesh";
const part_uri = "memory://model.mesh#Part";

/// Typed loader for `.mesh` sources. `BAD` fails, `tex:` changes the payload to `Texture`, and `sub:` adds the `Part` sub-asset.
const MeshLoader = struct {
    fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
        if (std.mem.eql(u8, source, "BAD")) return error.InvalidMesh;
        if (std.mem.startsWith(u8, source, "tex:")) {
            return ctx.setPrimaryTyped(Texture, "test/texture", .{ .width = @intCast(source.len) });
        }
        if (std.mem.startsWith(u8, source, "sub:")) {
            _ = try ctx.addTypedSubAssetValue(Mesh, "Part", "test/part", .{ .vertices = 3 });
        }
        return ctx.setPrimaryTyped(Mesh, "test/mesh", .{ .vertices = @intCast(source.len) });
    }
};

const loader_vtable = assets.AssetLoaderVTable{ .load = MeshLoader.load };

fn sameHandle(a: assets.AssetHandle, b: assets.AssetHandle) bool {
    return a.index == b.index and a.generation == b.generation;
}

/// Registers the in-memory source and the typed `.mesh` loader on `svc`.
fn configure(svc: *assets.AssetService, mem: *assets.MemoryAssetSource) !void {
    try svc.registerSource(mem.descriptor("mem", "memory", 100, 0));
    try svc.registerLoader(.{ .id = "mesh", .extension = ".mesh", .vtable = &loader_vtable });
}

test "a bound asset reloads in place: same handle identity, leases stay valid, and the new payload is read" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put(mesh_path, "mesh-v1");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc, &mem);

    const root = try svc.loadUri(mesh_uri);
    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    const lease = try table.acquire(&svc, owner, assets.AssetRef(Mesh).init(mesh_uri));
    try testing.expectEqual(@as(u32, 7), lease.get(&svc).?.vertices);
    const version_before = svc.getVersion(root).?;

    const v2 = "mesh-version-two";
    try mem.put(mesh_path, v2);
    try testing.expectEqual(@as(usize, 1), try svc.pollHotReloadBudgeted(8));

    try testing.expect(sameHandle(root, lease.handle.raw));
    try testing.expectEqual(@as(u32, @intCast(v2.len)), lease.get(&svc).?.vertices);
    try testing.expectEqual(version_before + 1, svc.getVersion(root).?);
    try testing.expectEqual(@as(u32, 1), svc.refCount(root));
    try testing.expectEqual(@as(?anyerror, null), svc.getReloadError(root));

    try table.release(&svc, lease);
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(u32, 0), svc.refCount(root));
}

test "a failing reload keeps the old payload and records the error until a good source clears it" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put(mesh_path, "mesh-v1");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc, &mem);

    const root = try svc.loadUri(mesh_uri);
    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    const lease = try table.acquire(&svc, owner, assets.AssetRef(Mesh).init(mesh_uri));
    const version_before = svc.getVersion(root).?;

    try mem.put(mesh_path, "BAD");
    try testing.expectEqual(@as(usize, 0), try svc.pollHotReloadBudgeted(8));
    try testing.expect(sameHandle(root, lease.handle.raw));
    try testing.expectEqual(@as(u32, 7), lease.get(&svc).?.vertices);
    try testing.expectEqual(version_before, svc.getVersion(root).?);
    try testing.expectEqual(@as(?anyerror, error.InvalidMesh), svc.getReloadError(root));

    // The failed attempt did not move the recorded modification time, so the corrected source applies on the next poll.
    try mem.put(mesh_path, "mesh-v3");
    try testing.expectEqual(@as(usize, 1), try svc.pollHotReloadBudgeted(8));
    try testing.expectEqual(@as(?anyerror, null), svc.getReloadError(root));
    try testing.expectEqual(@as(u32, 7), lease.get(&svc).?.vertices);

    try table.release(&svc, lease);
}

test "a retained asset refuses a payload type change and keeps its old payload" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put(mesh_path, "mesh-v1");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc, &mem);

    const root = try svc.loadUri(mesh_uri);
    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    const lease = try table.acquire(&svc, owner, assets.AssetRef(Mesh).init(mesh_uri));
    const version_before = svc.getVersion(root).?;

    try mem.put(mesh_path, "tex:wide-texture");
    try testing.expectEqual(@as(usize, 0), try svc.pollHotReloadBudgeted(8));
    try testing.expectEqual(@as(?anyerror, error.AssetTypeChangedWhileRetained), svc.getReloadError(root));
    try testing.expect(sameHandle(root, lease.handle.raw));
    try testing.expect(lease.get(&svc) != null);
    try testing.expect(svc.getTyped(Texture, root) == null);
    try testing.expectEqual(version_before, svc.getVersion(root).?);
    try testing.expectEqual(@as(u32, 1), svc.refCount(root));

    // Once the lease is released the same change is no longer blocked by a retain, so it applies in place.
    try table.release(&svc, lease);
    try testing.expectEqual(@as(usize, 1), try svc.pollHotReloadBudgeted(8));
    try testing.expectEqual(@as(?anyerror, null), svc.getReloadError(root));
    try testing.expect(svc.getTyped(Texture, root) != null);
    try testing.expect(svc.getTyped(Mesh, root) == null);
}

test "a retained sub-asset that the new source no longer provides stays until its lease is released" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put(mesh_path, "sub:part-one");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc, &mem);

    const root = try svc.loadUri(mesh_uri);
    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    const part = try table.acquire(&svc, owner, assets.AssetRef(Mesh).init(part_uri));
    try testing.expect(part.get(&svc) != null);

    try mem.put(mesh_path, "plain-source");
    try testing.expectEqual(@as(usize, 0), try svc.pollHotReloadBudgeted(8));
    try testing.expectEqual(@as(?anyerror, error.RetainedSubAssetRemoved), svc.getReloadError(root));
    try testing.expect(part.get(&svc) != null);
    try testing.expect(svc.getSubAsset(root, "Part") != null);

    try table.release(&svc, part);
    try testing.expectEqual(@as(usize, 1), try svc.pollHotReloadBudgeted(8));
    try testing.expectEqual(@as(?anyerror, null), svc.getReloadError(root));
    try testing.expect(svc.getSubAsset(root, "Part") == null);
}
