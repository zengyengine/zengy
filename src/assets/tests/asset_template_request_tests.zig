//! Asynchronous template instancing (A05.3): `TemplateRequest` stays pending until its loads finish, is ready and
//! committable after that, and releases every lease on failure or cancellation. Provider slots resolve on the owner
//! thread, duplicate slots share one load, optional and missing bindings follow the template rules, and a commit that
//! fails keeps the entity's old component. Labels are refused by the request's base load, and a label the loader does
//! not produce fails a `ReferenceRequest` by label.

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

/// Component with two slots of one type, for duplicate references.
const Pair = struct {
    first: assets.AssetLease(Mesh) = .{},
    second: assets.AssetLease(Mesh) = .{},
};

const owner: u64 = 93;

/// Typed loader for `.mesh` sources. `BAD` fails the load on the worker, as a corrupt file would.
const MeshLoader = struct {
    fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
        if (std.mem.eql(u8, source, "BAD")) return error.InvalidMesh;
        return ctx.setPrimaryTyped(Mesh, "test/mesh", .{ .vertices = @intCast(source.len) });
    }
};

/// Typed loader for `.tex` sources. `BAD` fails the load on the worker.
const TextureLoader = struct {
    fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
        if (std.mem.eql(u8, source, "BAD")) return error.InvalidTexture;
        return ctx.setPrimaryTyped(Texture, "test/texture", .{ .width = @intCast(source.len) });
    }
};

const mesh_vtable = assets.AssetLoaderVTable{ .load = MeshLoader.load };
const texture_vtable = assets.AssetLoaderVTable{ .load = TextureLoader.load };

/// Registers the in-memory source and the typed loaders for `.mesh` and `.tex`.
fn configure(svc: *assets.AssetService, mem: *assets.MemoryAssetSource) !void {
    try svc.registerSource(mem.descriptor("mem", "memory", 100, 0));
    try svc.registerLoader(.{ .id = "mesh", .extension = ".mesh", .vtable = &mesh_vtable });
    try svc.registerLoader(.{ .id = "texture", .extension = ".tex", .vtable = &texture_vtable });
}

/// Runs queued work until `request` leaves `pending` and returns the state it reached. Fails when the pool runs dry first,
/// so a request that waits for work nobody queued cannot hang the test.
fn settle(pool: *engine.TaskPool, request: anytype) !assets.TemplateRequestState {
    var state = request.poll();
    while (state == .pending) {
        if (!(try pool.runOne())) return error.TestPoolDrained;
        state = request.poll();
    }
    return state;
}

/// Provider state for the tests: it returns a fixed handle and counts its calls.
const Provided = struct {
    handle: assets.AssetHandle,
    calls: usize = 0,
};

fn resolveProvided(context: ?*anyopaque, _: *assets.AssetService, _: []const u8) anyerror!assets.AssetHandle {
    const provided: *Provided = @ptrCast(@alignCast(context.?));
    provided.calls += 1;
    return provided.handle;
}

fn resolveDown(_: ?*anyopaque, _: *assets.AssetService, _: []const u8) anyerror!assets.AssetHandle {
    return error.ProviderDown;
}

test "prepare, settle to ready, and commit spawns an entity whose leases the scope releases on despawn" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put("a.mesh", "aaaa");
    try mem.put("b.tex", "bbbbbb");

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

    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{ .hp = 3 });
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = "memory://a.mesh" });
    try tpl.declareRef("texture", .{ .uri = "memory://b.tex" });

    var request = try assets.TemplateRequest(Prop).prepare(&scope, &pool, &tpl, .{}, .loaded);
    defer request.deinit();
    try testing.expectEqual(assets.TemplateRequestState.pending, request.poll());
    try testing.expectEqual(@as(usize, 0), table.liveCount());

    try testing.expectEqual(assets.TemplateRequestState.ready, try settle(&pool, &request));
    try testing.expectEqual(@as(usize, 2), request.leaseCount());
    try testing.expectEqual(@as(usize, 2), table.liveCount());
    const mesh = (try svc.findByUri("memory://a.mesh")) orelse return error.TestExpectedLoaded;
    const texture = (try svc.findByUri("memory://b.tex")) orelse return error.TestExpectedLoaded;
    try testing.expectEqual(@as(u32, 1), svc.refCount(mesh));
    try testing.expectEqual(@as(u32, 1), svc.refCount(texture));

    const entity = try request.commitSpawn();
    try testing.expectEqual(assets.TemplateRequestState.committed, request.state());
    try testing.expectEqual(@as(usize, 0), request.leaseCount());
    try testing.expectEqual(@as(usize, 2), table.liveCount());
    const prop = world.getConst(entity, Prop).?;
    try testing.expectEqual(@as(u32, 3), prop.hp);
    try testing.expectEqualStrings("memory://a.mesh", prop.mesh.assetUri());
    try testing.expectEqual(@as(u32, 4), prop.mesh.get(&svc).?.vertices);
    try testing.expectEqual(@as(u32, 6), prop.texture.get(&svc).?.width);

    // A committed request holds nothing and cannot commit again.
    try testing.expectError(error.RequestNotReady, request.commitSpawn());

    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh));
}

test "a load that fails makes the request failed, names the slot and releases every lease it held" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put("a.mesh", "aaaa");
    try mem.put("bad.tex", "BAD");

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

    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{});
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = "memory://a.mesh" });
    try tpl.declareRef("texture", .{ .uri = "memory://bad.tex" });

    var report: assets.BindingDiagnostic = .{};
    var request = try assets.TemplateRequest(Prop).prepare(&scope, &pool, &tpl, .{ .report = &report }, .loaded);
    defer request.deinit();
    try testing.expectEqual(assets.TemplateRequestState.failed, try settle(&pool, &request));
    try testing.expect(request.failure() != null);
    try testing.expectEqual(@as(usize, 0), request.leaseCount());
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    if (try svc.findByUri("memory://a.mesh")) |mesh| try testing.expectEqual(@as(u32, 0), svc.refCount(mesh));

    try testing.expectEqualStrings("crate", report.template);
    try testing.expectEqualStrings("texture", report.field);
    try testing.expectEqualStrings("memory://bad.tex", report.uri.text());

    // The failure is final: polling, cancelling and committing do not change it, and nothing was spawned.
    try testing.expectEqual(assets.TemplateRequestState.failed, request.poll());
    try testing.expect(!request.cancel());
    try testing.expectError(error.RequestNotReady, request.commitSpawn());
    try testing.expectEqual(@as(usize, 0), world.entity_count);
}

test "a prepare that cannot start a load fails, names the slot, and retains nothing" {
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

    // The first slot starts a load, then the second names a scheme with no source: the first load is cancelled.
    var unknown = try assets.AssetTemplate(Prop).init(testing.allocator, "unknown", .{});
    defer unknown.deinit();
    try unknown.declareRef("mesh", .{ .uri = "memory://a.mesh" });
    try unknown.declareRef("texture", .{ .uri = "other://b.tex" });
    var report: assets.BindingDiagnostic = .{};
    try testing.expectError(error.AssetSourceNotFound, assets.TemplateRequest(Prop).prepare(&scope, &pool, &unknown, .{ .report = &report }, .loaded));
    try testing.expectEqualStrings("texture", report.field);
    try testing.expectEqualStrings("other://b.tex", report.uri.text());
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    if (try svc.findByUri("memory://a.mesh")) |mesh| try testing.expectEqual(@as(u32, 0), svc.refCount(mesh));

    // A required slot with no binding fails the same way, and names the slot with no URI.
    var strict = try assets.AssetTemplate(Prop).init(testing.allocator, "strict", .{});
    defer strict.deinit();
    try strict.declareRef("mesh", .{ .uri = "memory://a.mesh" });
    try strict.declareRef("texture", .{});
    try testing.expectError(error.MissingAssetBinding, assets.TemplateRequest(Prop).prepare(&scope, &pool, &strict, .{ .report = &report }, .loaded));
    try testing.expectEqualStrings("strict", report.template);
    try testing.expectEqualStrings("texture", report.field);
    try testing.expectEqual(@as(usize, 0), report.uri.len);
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "cancel releases every lease and cancels loads in flight, and a cancelled request cannot commit" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put("a.mesh", "aaaa");
    try mem.put("b.tex", "bbbbbb");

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

    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{});
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = "memory://a.mesh" });
    try tpl.declareRef("texture", .{ .uri = "memory://b.tex" });

    // Pending: one load has finished and its lease is held, the other is still in flight.
    var pending = try assets.TemplateRequest(Prop).prepare(&scope, &pool, &tpl, .{}, .loaded);
    defer pending.deinit();
    try testing.expect(try pool.runOne());
    try testing.expectEqual(assets.TemplateRequestState.pending, pending.poll());
    try testing.expectEqual(@as(usize, 1), table.liveCount());
    try testing.expect(pending.cancel());
    try testing.expectEqual(assets.TemplateRequestState.cancelled, pending.state());
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(assets.TemplateRequestState.cancelled, pending.poll());
    try testing.expect(!pending.cancel());
    try testing.expectError(error.RequestNotReady, pending.commitSpawn());

    // Ready: every lease is held, and cancelling releases all of them.
    var ready = try assets.TemplateRequest(Prop).prepare(&scope, &pool, &tpl, .{}, .loaded);
    defer ready.deinit();
    try testing.expectEqual(assets.TemplateRequestState.ready, try settle(&pool, &ready));
    try testing.expectEqual(@as(usize, 2), table.liveCount());
    try testing.expect(ready.cancel());
    try testing.expectEqual(assets.TemplateRequestState.cancelled, ready.state());
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectError(error.RequestNotReady, ready.commitSpawn());
    try testing.expectEqual(@as(usize, 0), world.entity_count);
}

test "provider slots are resolved on the owner thread, named or routed by scheme, and a provider error fails the request" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put("c.mesh", "cccc");
    try mem.put("t.tex", "tttttttt");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc, &mem);
    const cached_mesh = try svc.loadUri("memory://c.mesh");
    const cached_tex = try svc.loadUri("memory://t.tex");

    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    var mesh_state = Provided{ .handle = cached_mesh };
    var tex_state = Provided{ .handle = cached_tex };
    var registry = assets.ProviderRegistry.init(testing.allocator);
    defer registry.deinit();
    try registry.register(.{ .name = "cooked", .context = &mesh_state, .resolve = resolveProvided });
    try registry.register(.{ .name = "cooked-tex", .context = &tex_state, .resolve = resolveProvided });
    try registry.register(.{ .name = "down", .resolve = resolveDown });

    // The mesh names its provider; the texture is routed to `cooked-tex` by its scheme.
    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{});
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = "cooked://models/crate.mesh", .provider = "cooked" });
    try tpl.declareRef("texture", .{ .uri = "cooked-tex://textures/crate.tex" });

    var request = try assets.TemplateRequest(Prop).prepare(&scope, &pool, &tpl, .{ .registry = &registry }, .loaded);
    defer request.deinit();
    try testing.expectEqual(@as(usize, 0), mesh_state.calls);
    try testing.expectEqual(assets.TemplateRequestState.ready, try settle(&pool, &request));
    try testing.expectEqual(@as(usize, 1), mesh_state.calls);
    try testing.expectEqual(@as(usize, 1), tex_state.calls);
    try testing.expectEqual(@as(u32, 1), svc.refCount(cached_mesh));
    try testing.expectEqual(@as(u32, 1), svc.refCount(cached_tex));

    const entity = try request.commitSpawn();
    try testing.expect(std.meta.eql(world.getConst(entity, Prop).?.mesh.handle.raw, cached_mesh));
    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(u32, 0), svc.refCount(cached_mesh));

    // A provider that fails fails the request on the owner thread, names its provider and releases the other slot.
    var down = try assets.AssetTemplate(Prop).init(testing.allocator, "down", .{});
    defer down.deinit();
    try down.declareRef("mesh", .{ .uri = "down://models/crate.mesh", .provider = "down" });
    try down.declareRef("texture", .{ .uri = "cooked-tex://textures/crate.tex" });
    var report: assets.BindingDiagnostic = .{};
    var failed = try assets.TemplateRequest(Prop).prepare(&scope, &pool, &down, .{ .registry = &registry, .report = &report }, .loaded);
    defer failed.deinit();
    try testing.expectEqual(assets.TemplateRequestState.failed, failed.poll());
    try testing.expectEqual(@as(?anyerror, error.ProviderDown), failed.failure());
    try testing.expectEqualStrings("down", report.provider);
    try testing.expectEqualStrings("mesh", report.field);
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "two slots that name the same asset start one load and both lease it" {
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

    var tpl = try assets.AssetTemplate(Pair).init(testing.allocator, "pair", .{});
    defer tpl.deinit();
    try tpl.declareRef("first", .{ .uri = "memory://a.mesh" });
    try tpl.declareRef("second", .{ .uri = "memory://a.mesh" });

    var request = try assets.TemplateRequest(Pair).prepare(&scope, &pool, &tpl, .{}, .loaded);
    defer request.deinit();
    try testing.expect(try pool.runOne());
    try testing.expect(!(try pool.runOne()));
    try testing.expectEqual(assets.TemplateRequestState.ready, try settle(&pool, &request));
    try testing.expectEqual(@as(usize, 2), request.leaseCount());
    const mesh = (try svc.findByUri("memory://a.mesh")) orelse return error.TestExpectedLoaded;
    try testing.expectEqual(@as(u32, 2), svc.refCount(mesh));

    const entity = try request.commitSpawn();
    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh));
}

test "template batch shares duplicate loads and atomically spawns every component" {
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

    var first_tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "first", .{ .hp = 10 });
    defer first_tpl.deinit();
    try first_tpl.declareRef("mesh", .{ .uri = "memory://a.mesh" });
    try first_tpl.declareRef("texture", .{ .required = false });
    var second_tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "second", .{ .hp = 20 });
    defer second_tpl.deinit();
    try second_tpl.declareRef("mesh", .{ .uri = "memory://a.mesh" });
    try second_tpl.declareRef("texture", .{ .required = false });
    const templates = [_]*const assets.AssetTemplate(Prop){ &first_tpl, &second_tpl };

    var batch = try assets.TemplateBatchRequest(Prop).prepare(testing.allocator, &scope, &pool, &templates, .{}, .loaded);
    defer batch.deinit();
    try testing.expectEqual(assets.TemplateRequestState.pending, batch.state());
    try testing.expectEqual(assets.TemplateRequestState.ready, try settle(&pool, &batch));

    const entities = try batch.commitSpawnAll();
    defer testing.allocator.free(entities);
    try testing.expectEqual(@as(usize, 2), entities.len);
    try testing.expectEqual(@as(u32, 10), world.getConst(entities[0], Prop).?.hp);
    try testing.expectEqual(@as(u32, 20), world.getConst(entities[1], Prop).?.hp);
    try testing.expectEqual(@as(usize, 1), scope.leaseCount(entities[0]));
    try testing.expectEqual(@as(usize, 1), scope.leaseCount(entities[1]));
    const mesh = (try svc.findByUri("memory://a.mesh")) orelse return error.TestExpectedLoaded;
    try testing.expectEqual(@as(u32, 2), svc.refCount(mesh));
    try testing.expect(try world.despawn(entities[0]));
    try testing.expect(try world.despawn(entities[1]));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh));
    try testing.expectEqual(assets.TemplateRequestState.committed, batch.state());
}

test "an optional slot without a binding stays none, and a commit of it reports it unbound" {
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

    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{ .hp = 1 });
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = "memory://a.mesh" });
    try tpl.declareRef("texture", .{ .required = false });

    var request = try assets.TemplateRequest(Prop).prepare(&scope, &pool, &tpl, .{}, .loaded);
    defer request.deinit();
    try testing.expectEqual(assets.TemplateRequestState.ready, try settle(&pool, &request));
    try testing.expectEqual(@as(usize, 1), request.leaseCount());
    const entity = try request.commitSpawn();
    try testing.expect(!world.getConst(entity, Prop).?.texture.isBound());
    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "commitTo releases the old leases once, and a failed commit keeps the old component and the request" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put("a.mesh", "aaaa");
    try mem.put("b.mesh", "bbbbbb");
    try mem.put("c.mesh", "cc");
    try mem.put("t.tex", "tttt");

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

    var first_tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{ .hp = 1 });
    defer first_tpl.deinit();
    try first_tpl.declareRef("mesh", .{ .uri = "memory://a.mesh" });
    try first_tpl.declareRef("texture", .{ .uri = "memory://t.tex" });
    var first = try assets.TemplateRequest(Prop).prepare(&scope, &pool, &first_tpl, .{}, .loaded);
    defer first.deinit();
    try testing.expectEqual(assets.TemplateRequestState.ready, try settle(&pool, &first));
    const entity = try first.commitSpawn();
    const a = (try svc.findByUri("memory://a.mesh")) orelse return error.TestExpectedLoaded;
    const t = (try svc.findByUri("memory://t.tex")) orelse return error.TestExpectedLoaded;
    try testing.expectEqual(@as(u32, 1), svc.refCount(a));
    try testing.expectEqual(@as(u32, 1), svc.refCount(t));

    // Replacing the mesh releases the old mesh once and keeps the texture held exactly once.
    var second_tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{ .hp = 9 });
    defer second_tpl.deinit();
    try second_tpl.declareRef("mesh", .{ .uri = "memory://b.mesh" });
    try second_tpl.declareRef("texture", .{ .uri = "memory://t.tex" });
    var second = try assets.TemplateRequest(Prop).prepare(&scope, &pool, &second_tpl, .{}, .loaded);
    defer second.deinit();
    try testing.expectEqual(assets.TemplateRequestState.ready, try settle(&pool, &second));
    try second.commitTo(entity);
    try testing.expectEqual(assets.TemplateRequestState.committed, second.state());
    const b = (try svc.findByUri("memory://b.mesh")) orelse return error.TestExpectedLoaded;
    try testing.expectEqual(@as(u32, 0), svc.refCount(a));
    try testing.expectEqual(@as(u32, 1), svc.refCount(b));
    try testing.expectEqual(@as(u32, 1), svc.refCount(t));
    try testing.expectEqual(@as(usize, 2), table.liveCount());
    try testing.expectEqual(@as(u32, 9), world.getConst(entity, Prop).?.hp);
    try testing.expectEqualStrings("memory://b.mesh", world.getConst(entity, Prop).?.mesh.assetUri());

    // A third request whose new mesh is force-unloaded before the commit: the write is refused with the request still
    // ready, the entity keeps the second mesh, and the failing slot is named.
    var third_tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{ .hp = 11 });
    defer third_tpl.deinit();
    try third_tpl.declareRef("mesh", .{ .uri = "memory://c.mesh" });
    try third_tpl.declareRef("texture", .{ .uri = "memory://t.tex" });
    var report: assets.BindingDiagnostic = .{};
    var third = try assets.TemplateRequest(Prop).prepare(&scope, &pool, &third_tpl, .{ .report = &report }, .loaded);
    defer third.deinit();
    try testing.expectEqual(assets.TemplateRequestState.ready, try settle(&pool, &third));
    const c = (try svc.findByUri("memory://c.mesh")) orelse return error.TestExpectedLoaded;
    try testing.expect(svc.forceUnload(c));
    try testing.expectError(error.ReleasedAsset, third.commitTo(entity));
    try testing.expectEqual(assets.TemplateRequestState.ready, third.state());
    try testing.expectEqualStrings("mesh", report.field);
    // A managed write has no template, so the report names the component only.
    try testing.expectEqualStrings(@typeName(Prop), report.component);
    try testing.expectEqualStrings("", report.template);
    try testing.expectEqualStrings("memory://b.mesh", world.getConst(entity, Prop).?.mesh.assetUri());
    try testing.expectEqual(@as(u32, 9), world.getConst(entity, Prop).?.hp);
    try testing.expectEqual(@as(u32, 1), svc.refCount(b));
    try testing.expectEqual(@as(u32, 2), svc.refCount(t));

    // Cancelling the request releases only what it still holds, and despawning releases the entity's leases.
    try testing.expect(third.cancel());
    try testing.expectEqual(@as(u32, 1), svc.refCount(t));
    try testing.expect(try world.despawn(entity));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(u32, 0), svc.refCount(b));
    try testing.expectEqual(@as(u32, 0), svc.refCount(t));
}

test "a reference request with a label the loader does not produce fails at poll, and one base load serves its labels" {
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

    // Both references share the base `a.mesh`, so exactly one load is queued for them.
    const refs = [_]assets.AssetRef(Mesh){
        assets.AssetRef(Mesh).init("memory://a.mesh#Missing"),
        assets.AssetRef(Mesh).init("memory://a.mesh"),
    };
    var request = try assets.ReferenceRequest(Mesh).prepare(&scope, &pool, &refs, .loaded);
    defer request.deinit();
    try testing.expect(try pool.runOne());
    try testing.expect(!(try pool.runOne()));
    try testing.expectEqual(assets.ReferenceRequestState.failed, try settle(&pool, &request));
    try testing.expectEqual(@as(?anyerror, error.SubAssetNotFound), request.failure());
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

/// Polls `request` as a frame loop does, for at most `frames` polls.
fn pollFrames(request: anytype, frames: usize) @TypeOf(request.poll()) {
    var state = request.poll();
    for (1..frames) |_| {
        if (state != .pending) break;
        state = request.poll();
    }
    return state;
}

test "polled requests finish when the I/O implementation cannot start any worker" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put("a.mesh", "aaaa");
    try mem.put("b.tex", "bbbbbb");
    try mem.put("c.mesh", "cc");
    try mem.put("d.mesh", "d");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc, &mem);

    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .nothing, .concurrent_limit = .nothing });
    defer threaded.deinit();
    var pool = try engine.TaskPool.init(testing.allocator, threaded.io(), .{ .worker_count = 1 });
    defer pool.deinit();
    try pool.startWorkers();
    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    var tpl = try assets.AssetTemplate(Prop).init(testing.allocator, "crate", .{ .hp = 3 });
    defer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = "memory://a.mesh" });
    try tpl.declareRef("texture", .{ .uri = "memory://b.tex" });
    var template = try assets.TemplateRequest(Prop).prepare(&scope, &pool, &tpl, .{}, .loaded);
    defer template.deinit();
    // One load per poll, so one frame never pays for the whole request.
    try testing.expectEqual(assets.TemplateRequestState.pending, template.poll());
    try testing.expectEqual(@as(usize, 1), template.leaseCount());
    try testing.expectEqual(assets.TemplateRequestState.ready, pollFrames(&template, 4));

    const refs = [_]assets.AssetRef(Mesh){assets.AssetRef(Mesh).init("memory://c.mesh")};
    var references = try assets.ReferenceRequest(Mesh).prepare(&scope, &pool, &refs, .loaded);
    defer references.deinit();
    try testing.expectEqual(assets.ReferenceRequestState.ready, pollFrames(&references, 4));

    var load = try svc.requestLoad(&pool, "memory://d.mesh");
    defer load.deinit();
    try testing.expectEqual(assets.AssetRequestState.loading, load.state());
    try testing.expect((try load.complete()) != null);
}
