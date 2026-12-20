//! Asynchronous reference requests (A05.3): pending until every load completes, ready and committable after that,
//! cancel and failure releasing every lease the request took, duplicate and invalid references, and the readiness policy.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const assets = @import("assets");

const Mesh = struct { vertices: u32 };

/// Component with one lease field, used to adopt a committed lease into an entity.
const Prop = struct {
    mesh: assets.AssetLease(Mesh) = .{},
    hp: u32 = 0,
};

const owner: u64 = 92;

/// Typed loader for `.mesh` sources. `BAD` fails the load on the worker.
const MeshLoader = struct {
    fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
        if (std.mem.eql(u8, source, "BAD")) return error.InvalidMesh;
        return ctx.setPrimaryTyped(Mesh, "test/mesh", .{ .vertices = @intCast(source.len) });
    }
};

const loader_vtable = assets.AssetLoaderVTable{ .load = MeshLoader.load };

fn rawImport(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
    return .{ .kind = try allocator.dupe(u8, "test/raw"), .bytes = try allocator.dupe(u8, raw) };
}

/// Registers the in-memory source, the typed `.mesh` loader and the untyped `.bin` importer.
fn configure(svc: *assets.AssetService, mem: *assets.MemoryAssetSource) !void {
    try svc.registerSource(mem.descriptor("mem", "memory", 100, 0));
    try svc.registerLoader(.{ .id = "mesh", .extension = ".mesh", .vtable = &loader_vtable });
    try svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
}

test "pending until every load completes, then ready, and commit hands the leases to the caller" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put("a.mesh", "aaaa");
    try mem.put("b.mesh", "bbbbbb");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc, &mem);

    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const refs = [_]assets.AssetRef(Mesh){
        assets.AssetRef(Mesh).init("memory://a.mesh"),
        assets.AssetRef(Mesh).init("memory://b.mesh"),
    };
    var request = try assets.ReferenceRequest(Mesh).prepare(&scope, &pool, &refs, .loaded);
    defer request.deinit();
    try testing.expectEqual(assets.ReferenceRequestState.pending, request.poll());

    try testing.expect(try pool.runOne());
    try testing.expectEqual(assets.ReferenceRequestState.pending, request.poll());
    try testing.expectEqual(@as(usize, 1), table.liveCount());

    try testing.expect(try pool.runOne());
    try testing.expectEqual(assets.ReferenceRequestState.ready, request.poll());
    try testing.expectEqual(assets.ReferenceRequestState.ready, request.state());
    try testing.expectEqual(@as(usize, 2), table.liveCount());

    var leases: [2]assets.AssetLease(Mesh) = undefined;
    try testing.expectError(error.RequestNotReady, request.commit(leases[0..1]));
    try request.commit(&leases);
    try testing.expectEqual(assets.ReferenceRequestState.committed, request.state());
    try testing.expectEqual(@as(u32, 4), leases[0].get(&svc).?.vertices);
    try testing.expectEqual(@as(u32, 6), leases[1].get(&svc).?.vertices);
    try testing.expectEqual(@as(usize, 2), table.liveCount());

    // The committed lease is adopted by the entity scope, which releases it when the entity despawns.
    const entity = try world.spawn();
    try scope.setComponent(entity, Prop, .{ .mesh = leases[0] });
    try testing.expectEqual(@as(u32, 1), svc.refCount(leases[0].handle.raw));
    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(u32, 0), svc.refCount(leases[0].handle.raw));

    // The second lease belongs to the caller, who releases it through the table.
    try table.release(&svc, leases[1]);
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "cancel releases every lease the request took and cancels the loads still in flight" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put("a.mesh", "aaaa");
    try mem.put("b.mesh", "bbbbbb");
    try mem.put("c.mesh", "cccccccc");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc, &mem);
    const cached = try svc.loadUri("memory://c.mesh");

    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const refs = [_]assets.AssetRef(Mesh){
        assets.AssetRef(Mesh).init("memory://c.mesh"),
        assets.AssetRef(Mesh).init("memory://a.mesh"),
        assets.AssetRef(Mesh).init("memory://b.mesh"),
    };
    var request = try assets.ReferenceRequest(Mesh).prepare(&scope, &pool, &refs, .loaded);
    defer request.deinit();
    try testing.expectEqual(@as(usize, 1), table.liveCount());
    try testing.expectEqual(@as(u32, 1), svc.refCount(cached));

    try testing.expect(try pool.runOne());
    try testing.expectEqual(assets.ReferenceRequestState.pending, request.poll());
    try testing.expectEqual(@as(usize, 2), table.liveCount());

    try testing.expect(request.cancel());
    try testing.expectEqual(assets.ReferenceRequestState.cancelled, request.state());
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(u32, 0), svc.refCount(cached));
    try testing.expectEqual(assets.ReferenceRequestState.cancelled, request.poll());
    try testing.expect(!request.cancel());
}

test "a failed load leaves no lease, whichever reference fails first" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put("a.mesh", "aaaa");
    try mem.put("bad.mesh", "BAD");
    try mem.put("c.mesh", "cccccc");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc, &mem);

    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    // The good reference completes first and takes its lease, then the bad one fails and the lease is released.
    const good_first = [_]assets.AssetRef(Mesh){
        assets.AssetRef(Mesh).init("memory://a.mesh"),
        assets.AssetRef(Mesh).init("memory://bad.mesh"),
    };
    var first = try assets.ReferenceRequest(Mesh).prepare(&scope, &pool, &good_first, .loaded);
    defer first.deinit();
    try testing.expect(try pool.runOne());
    try testing.expect(try pool.runOne());
    try testing.expectEqual(assets.ReferenceRequestState.failed, first.poll());
    try testing.expectEqual(@as(?anyerror, error.InvalidMesh), first.failure());
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(assets.ReferenceRequestState.failed, first.poll());

    // The bad reference is first: nothing is leased, and the good load it leaves unpolled is discarded, never committed.
    const bad_first = [_]assets.AssetRef(Mesh){
        assets.AssetRef(Mesh).init("memory://bad.mesh"),
        assets.AssetRef(Mesh).init("memory://c.mesh"),
    };
    var second = try assets.ReferenceRequest(Mesh).prepare(&scope, &pool, &bad_first, .loaded);
    defer second.deinit();
    try testing.expect(try pool.runOne());
    try testing.expect(try pool.runOne());
    try testing.expectEqual(assets.ReferenceRequestState.failed, second.poll());
    try testing.expectEqual(@as(?anyerror, error.InvalidMesh), second.failure());
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expect((try svc.findByUri("memory://c.mesh")) == null);
}

test "a reference that is already live leases at prepare, and a wrong type fails prepare with nothing retained" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put("c.mesh", "cccc");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc, &mem);
    const cached = try svc.loadUri("memory://c.mesh");
    _ = try svc.loadFromBytes("memory://raw.bin", "untyped");

    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const wrong = [_]assets.AssetRef(Mesh){
        assets.AssetRef(Mesh).init("memory://c.mesh"),
        assets.AssetRef(Mesh).init("memory://raw.bin"),
    };
    try testing.expectError(error.AssetTypeMismatch, assets.ReferenceRequest(Mesh).prepare(&scope, &pool, &wrong, .loaded));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(u32, 0), svc.refCount(cached));

    // An invalid URI is refused before any load starts, so the pool has nothing to run.
    const invalid = [_]assets.AssetRef(Mesh){assets.AssetRef(Mesh).init("project://")};
    try testing.expectError(error.InvalidAssetUri, assets.ReferenceRequest(Mesh).prepare(&scope, &pool, &invalid, .loaded));
    try testing.expect(!(try pool.runOne()));

    // A fully cached set is ready at the first poll, with no task to wait for.
    const live = [_]assets.AssetRef(Mesh){assets.AssetRef(Mesh).init("memory://c.mesh")};
    var request = try assets.ReferenceRequest(Mesh).prepare(&scope, &pool, &live, .cpu_ready);
    defer request.deinit();
    try testing.expectEqual(assets.ReferenceRequestState.ready, request.poll());
    var out: [1]assets.AssetLease(Mesh) = undefined;
    try request.commit(&out);
    try testing.expectEqual(@as(u32, 1), svc.refCount(cached));
    try table.release(&svc, out[0]);
    try testing.expectEqual(@as(u32, 0), svc.refCount(cached));
}

test "a duplicate reference shares one load and each occurrence holds its own lease" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put("a.mesh", "aaaa");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc, &mem);

    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const refs = [_]assets.AssetRef(Mesh){
        assets.AssetRef(Mesh).init("memory://a.mesh"),
        assets.AssetRef(Mesh).init("memory://a.mesh"),
    };
    var request = try assets.ReferenceRequest(Mesh).prepare(&scope, &pool, &refs, .cpu_ready);
    defer request.deinit();
    try testing.expect(try pool.runOne());
    try testing.expectEqual(assets.ReferenceRequestState.ready, request.poll());
    try testing.expectEqual(@as(usize, 2), table.liveCount());

    var out: [2]assets.AssetLease(Mesh) = undefined;
    try request.commit(&out);
    try testing.expect(out[0].handle.raw.index == out[1].handle.raw.index);
    try testing.expectEqual(@as(u32, 2), svc.refCount(out[0].handle.raw));
    try table.release(&svc, out[0]);
    try table.release(&svc, out[1]);
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "deinit while pending releases the leases taken so far and cancels the rest" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put("a.mesh", "aaaa");
    try mem.put("b.mesh", "bbbbbb");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc, &mem);
    const cached = try svc.loadUri("memory://a.mesh");

    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    const refs = [_]assets.AssetRef(Mesh){
        assets.AssetRef(Mesh).init("memory://a.mesh"),
        assets.AssetRef(Mesh).init("memory://b.mesh"),
    };
    var request = try assets.ReferenceRequest(Mesh).prepare(&scope, &pool, &refs, .loaded);
    try testing.expectEqual(@as(u32, 1), svc.refCount(cached));
    request.deinit();
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(u32, 0), svc.refCount(cached));
}
