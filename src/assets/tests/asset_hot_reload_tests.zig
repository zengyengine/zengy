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

/// Loader for `.set` sources that counts its runs. `dep:<uri>` loads a dependency, `BAD` fails, `OOM` runs out of memory.
const CountingLoader = struct {
    var runs: usize = 0;

    fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
        runs += 1;
        if (std.mem.eql(u8, source, "BAD")) return error.InvalidSet;
        if (std.mem.eql(u8, source, "OOM")) return error.OutOfMemory;
        if (std.mem.startsWith(u8, source, "tex:")) {
            return ctx.setPrimaryTyped(Texture, "test/texture", .{ .width = @intCast(source.len) });
        }
        if (std.mem.startsWith(u8, source, "dep:")) {
            _ = try ctx.loadTypedDependency(Mesh, source["dep:".len..]);
        }
        return ctx.setPrimaryTyped(Mesh, "test/mesh", .{ .vertices = @intCast(source.len) });
    }

    const vtable = assets.AssetLoaderVTable{ .load = load };
};

const set_uri = "memory://scene.set";
const set_path = "scene.set";

/// Polls often and expects no applied reload. Returns how many times the `.set` loader ran.
fn pollWithoutChange(svc: *assets.AssetService) !usize {
    const before = CountingLoader.runs;
    for (0..20) |_| try testing.expectEqual(@as(usize, 0), try svc.pollHotReload());
    return CountingLoader.runs - before;
}

test "a failed reload runs again only after its source, a dependency, a retain or a loader changes" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put(set_path, "set-v1");
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc, &mem);
    try svc.registerLoader(.{ .id = "set", .extension = ".set", .vtable = &CountingLoader.vtable });
    const root = try svc.loadUri(set_uri);

    try mem.put(set_path, "BAD");
    try testing.expectEqual(@as(usize, 1), try pollWithoutChange(&svc));
    try testing.expectEqual(@as(?anyerror, error.InvalidSet), svc.getReloadError(root));
    // Another bad edit is another attempt, and a good one applies at once.
    try mem.put(set_path, "BAD");
    try testing.expectEqual(@as(usize, 1), try pollWithoutChange(&svc));
    try mem.put(set_path, "set-v2");
    try testing.expectEqual(@as(usize, 1), try svc.pollHotReload());
    try testing.expectEqual(@as(usize, 0), try pollWithoutChange(&svc));

    // A dependency that does not exist yet, then exists but does not load, then loads.
    try mem.put(set_path, "dep:memory://late.mesh");
    try testing.expectEqual(@as(usize, 1), try pollWithoutChange(&svc));
    try mem.put("late.mesh", "BAD");
    try testing.expectEqual(@as(usize, 1), try pollWithoutChange(&svc));
    try mem.put("late.mesh", "late");
    try testing.expectEqual(@as(usize, 1), try svc.pollHotReload());
    try testing.expectEqual(@as(?anyerror, null), svc.getReloadError(root));

    // A dependency that is loaded with the wrong payload type and is then reloaded with the right one.
    try mem.put("wrong.mesh", "tex:wide");
    try mem.put(set_path, "dep:memory://wrong.mesh");
    // The first attempt loads the dependency, which is a change, so the second attempt is the last one.
    try testing.expectEqual(@as(usize, 2), try pollWithoutChange(&svc));
    try mem.put("wrong.mesh", "mesh");
    _ = try svc.pollHotReload();
    _ = try svc.pollHotReload();
    try testing.expectEqual(@as(?anyerror, null), svc.getReloadError(root));

    // A refusal because of a retain is tried again when the retain goes away.
    try svc.retain(root);
    try mem.put(set_path, "tex:wide");
    try testing.expectEqual(@as(usize, 1), try pollWithoutChange(&svc));
    try testing.expectEqual(@as(?anyerror, error.AssetTypeChangedWhileRetained), svc.getReloadError(root));
    svc.release(root);
    try testing.expectEqual(@as(usize, 1), try svc.pollHotReload());

    // Running out of memory says nothing about the source, so every poll tries again.
    try mem.put(set_path, "OOM");
    try testing.expectEqual(@as(usize, 20), try pollWithoutChange(&svc));

    // A new loader can accept what the old one refused.
    try mem.put(set_path, "BAD");
    try testing.expectEqual(@as(usize, 1), try pollWithoutChange(&svc));
    const Accepting = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            return ctx.setPrimaryTyped(Texture, "test/texture", .{ .width = @intCast(source.len) });
        }
        const vtable = assets.AssetLoaderVTable{ .load = load };
    };
    try svc.registerLoader(.{ .id = "set-next", .extension = ".set", .priority = 1000, .vtable = &Accepting.vtable });
    try testing.expectEqual(@as(usize, 1), try svc.pollHotReload());
    try testing.expectEqual(@as(?anyerror, null), svc.getReloadError(root));

    // An asset can be unloaded while its last reload has failed.
    try mem.put(mesh_path, "mesh");
    _ = try svc.loadUri(mesh_uri);
    try mem.put(mesh_path, "BAD");
    _ = try svc.pollHotReload();
    try testing.expect(try svc.unload(try svc.loadUri(mesh_uri)));
}
