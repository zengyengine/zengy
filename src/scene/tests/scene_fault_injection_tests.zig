//! Scene and asset fault injection and invariant sweeps (A10.2).
//!
//! Covers, on CPU only and without threads:
//! - scene instantiate, live patch, managed asset replacement through `EntityAssetBindings`, and managed clone,
//!   each under a one-shot allocator that fails one allocation per run, sweeping every allocation of the
//!   operation. After each failure the entity census, the lease count, the bound-entity count, the asset refcount
//!   and the revision must match their values before the operation. The one-shot form matters: rollback is best
//!   effort when the World's allocator keeps failing (see `scene.composition.instance`), which is documented and
//!   not swept here.
//! - stale asset handles, which every `AssetService` entry point must reject without touching another asset.
//! - ZSN parser fuzzing: a fixed seed, 700 mutated documents of at most 1024 bytes (the mutation never grows past
//!   that), each returning a definition or an error, with `std.testing.allocator` checking for leaks.
//! - oversized ZSN source bytes, node count and nesting, rejected with the limit error before any allocation.
//! - determinism: two loads of the same ZSN document give identical handles, GUIDs, patch results and canonical text.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scene = @import("scene");
const assets = @import("assets");

const composition = scene.composition;
const zsn = composition.zsn;
const TypeRef = composition.TypeRef;
const Definition = composition.Definition;

const Mesh = struct { vertices: u32 };

/// Managed component: holds a lease on a mesh, so every instance adds one lease and one refcount.
const Model = struct {
    pub const reflection = .{ .namespace = "test", .name = "Model", .version = 1 };
    mesh: assets.AssetLease(Mesh) = .{},
    tag: u32 = 0,
};

const Health = struct {
    pub const reflection = .{
        .namespace = "test",
        .name = "Health",
        .version = 1,
        .fields = .{ .current = .{ .min = 0 }, .maximum = .{ .min = 1 } },
    };
    current: f32 = 1,
    maximum: f32 = 1,
};

const Weapon = struct {
    pub const reflection = .{
        .namespace = "test",
        .name = "Weapon",
        .version = 1,
        .fields = .{ .damage = .{ .max = 1000 } },
    };
    damage: u32 = 10,
};

const OwnedBy = struct {
    pub const relationship = .{};
};

const model_ref: TypeRef = .{ .namespace = "test", .name = "Model" };
const health_ref: TypeRef = .{ .namespace = "test", .name = "Health" };
const owned_by_ref: TypeRef = .{ .namespace = "test", .name = "OwnedBy" };

const component_bindings = [_]composition.ComponentBinding{
    composition.componentBinding(Model),
    composition.componentBinding(Health),
    composition.componentBinding(Weapon),
};
const relation_bindings = [_]composition.RelationBinding{
    composition.relationBinding(OwnedBy, owned_by_ref),
};
const catalog: composition.Catalog = .{
    .components = &component_bindings,
    .relations = &relation_bindings,
};

const mesh_uri = "project://models/house.bin";
const other_uri = "project://models/other.bin";
const owner: u64 = 77;

/// Two managed entities in one scene, so a failure can strike after the first one is live.
const two_models_source =
    \\zsn 1;
    \\scene Pair {
    \\    entity alpha { test.Model { tag: 1 } }
    \\    entity beta { test.Model { tag: 2 } }
    \\}
;

/// Health and a child Weapon owned through a relation: the same shape the ZSN tests use.
const enemy_source =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy {
    \\        test.Health { current: 100, maximum: 100 }
    \\        entity weapon {
    \\            test.Weapon { damage: 15 }
    \\            relation required test.OwnedBy -> @entity("enemy");
    \\        }
    \\    }
    \\}
;

/// Flat scene with a relation between two entities; the second seed of the ZSN fuzzer.
const pair_source =
    \\zsn 1;
    \\scene Pair {
    \\    entity alpha {
    \\        test.Weapon { damage: 1 }
    \\        relation test.OwnedBy -> @entity("beta");
    \\    }
    \\    entity beta {
    \\        test.Weapon { damage: 2 }
    \\    }
    \\}
;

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

fn loadMesh(svc: *assets.AssetService, uri: []const u8) !assets.TypedAssetHandle(Mesh) {
    try svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
    return svc.loadTypedFromBytes(Mesh, uri, "mesh-bytes", decodeMesh, destroyMesh);
}

fn loadMeshAt(svc: *assets.AssetService, uri: []const u8) !assets.TypedAssetHandle(Mesh) {
    return svc.loadTypedFromBytes(Mesh, uri, "mesh-bytes", decodeMesh, destroyMesh);
}

/// Fails exactly one allocation, the `fail_at`-th counted from `calls = 0`, and serves every other call from `backing`,
/// including the rollback that follows the failure. `testing.FailingAllocator` keeps failing once its index is reached,
/// which models exhaustion that outlasts the operation. `scene.composition.instance` documents rollback as best effort
/// in that case, so these sweeps use a transient failure and test the rollback contract where that contract applies.
const OneShotAllocator = struct {
    backing: std.mem.Allocator,
    fail_at: usize = std.math.maxInt(usize),
    calls: usize = 0,

    /// Returns the `std.mem.Allocator` view of this allocator. The allocator must outlive every allocation made through it.
    fn allocator(self: *OneShotAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *OneShotAllocator = @ptrCast(@alignCast(ctx));
        const index = self.calls;
        self.calls += 1;
        if (index == self.fail_at) return null;
        return self.backing.rawAlloc(len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *OneShotAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *OneShotAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *OneShotAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ra);
    }

    /// Arms the allocator so that the next operation fails at its `index`-th allocation (counted from zero).
    fn arm(self: *OneShotAllocator, index: usize) void {
        self.calls = 0;
        self.fail_at = index;
    }
};

/// Asset service, lease table, World, relation registry and managed scope. Every allocation of the world, the
/// table, the registry and the scope goes through `oneshot`, so a test can strike any of them. The scope points
/// at the other fields, so an `Env` must not move after `initEnv`.
const Env = struct {
    oneshot: OneShotAllocator,
    svc: assets.AssetService,
    table: assets.LeaseTable,
    world: engine.World,
    relations: engine.relationships.Registry,
    scope: assets.EntityAssetBindings,
};

fn initEnv(env: *Env) !void {
    env.oneshot = .{ .backing = testing.allocator };
    const allocator = env.oneshot.allocator();
    env.svc = assets.AssetService.init(testing.allocator);
    env.table = assets.LeaseTable.init(allocator);
    env.world = engine.World.init(allocator, .{ .index = 0, .generation = 1 });
    env.relations = engine.relationships.Registry.init(allocator);
    env.scope = assets.EntityAssetBindings.init(allocator, &env.world, &env.svc, &env.table, owner);
    try env.scope.attach();
}

fn deinitEnv(env: *Env) void {
    env.scope.deinit();
    env.relations.deinit();
    env.world.deinit();
    _ = env.table.deinit(&env.svc);
    env.svc.deinit();
}

/// Number of live entities holding a `Model`. With only managed entities in the world, it is the census of owned entities.
fn modelCount(world: *engine.World) !usize {
    var query = try world.query(.{ .read = .{Model} });
    defer query.deinit();
    var n: usize = 0;
    while (query.next()) |_| n += 1;
    return n;
}

/// Builds `alpha` and `beta`, each a `Model` on `uri`, under the root `Pair`.
fn buildTwoModels(allocator: std.mem.Allocator, uri: []const u8) !Definition {
    var builder = try composition.Builder.init(allocator, "Pair");
    defer builder.deinit();
    const alpha = try builder.entity("alpha", null);
    try builder.component(alpha, Model{ .mesh = .{ .uri = try assets.FixedUri.normalized(uri) }, .tag = 1 });
    const beta = try builder.entity("beta", null);
    try builder.component(beta, Model{ .mesh = .{ .uri = try assets.FixedUri.normalized(uri) }, .tag = 2 });
    try builder.assetDependency(uri);
    return builder.finish();
}

/// Builds one `body` entity holding a `Model` on `uri`.
fn buildModel(allocator: std.mem.Allocator, uri: []const u8) !Definition {
    var builder = try composition.Builder.init(allocator, "Model");
    defer builder.deinit();
    const body = try builder.entity("body", null);
    try builder.component(body, Model{ .mesh = .{ .uri = try assets.FixedUri.normalized(uri) }, .tag = 4 });
    try builder.assetDependency(uri);
    return builder.finish();
}

test "scene instantiate fails at any allocation and rolls back entities, leases and refcounts" {
    var completed = false;
    var fail_at: usize = 0;
    while (fail_at < 512 and !completed) : (fail_at += 1) {
        var env: Env = undefined;
        try initEnv(&env);
        defer deinitEnv(&env);
        const mesh = try loadMesh(&env.svc, mesh_uri);
        const mesh_before = env.svc.refCount(mesh.raw);
        const ctx: composition.LoadContext = .{ .world = &env.world, .relations = &env.relations, .catalog = &catalog, .asset_scope = &env.scope };
        var definition = try buildTwoModels(testing.allocator, mesh_uri);
        defer definition.deinit();

        env.oneshot.arm(fail_at);
        if (composition.load(env.oneshot.allocator(), ctx, &definition)) |loaded| {
            // The operation finished without tripping the armed index. Disarm it so the cleanup below cannot fail.
            env.oneshot.arm(std.math.maxInt(usize));
            var instance = loaded;
            defer instance.deinit();
            completed = true;
            try testing.expectEqual(@as(usize, 2), env.world.entity_count);
            try testing.expectEqual(@as(usize, 2), env.table.liveCount());
            try testing.expectEqual(mesh_before + 2, env.svc.refCount(mesh.raw));
            try instance.despawn(&env.world);
            try testing.expectEqual(@as(usize, 0), env.world.entity_count);
            try testing.expectEqual(@as(usize, 0), env.table.liveCount());
            try testing.expectEqual(mesh_before, env.svc.refCount(mesh.raw));
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(@as(usize, 0), env.world.entity_count);
            try testing.expectEqual(@as(usize, 0), try modelCount(&env.world));
            try testing.expectEqual(@as(usize, 0), env.table.liveCount());
            try testing.expectEqual(@as(usize, 0), env.scope.boundEntityCount());
            try testing.expectEqual(mesh_before, env.svc.refCount(mesh.raw));
        }
    }
    try testing.expect(completed);
}

test "live patch that fails at any allocation leaves the revision, leases and refcounts of both assets unchanged" {
    var completed = false;
    var fail_at: usize = 0;
    while (fail_at < 512 and !completed) : (fail_at += 1) {
        var env: Env = undefined;
        try initEnv(&env);
        defer deinitEnv(&env);
        const mesh_a = try loadMesh(&env.svc, mesh_uri);
        const mesh_b = try loadMeshAt(&env.svc, other_uri);
        const ctx: composition.LoadContext = .{ .world = &env.world, .relations = &env.relations, .catalog = &catalog, .asset_scope = &env.scope };
        var definition = try buildModel(testing.allocator, mesh_uri);
        defer definition.deinit();

        // The instance keeps the allocator it was loaded with; the load itself runs with no failure armed.
        var instance = try composition.load(env.oneshot.allocator(), ctx, &definition);
        defer instance.deinit();
        const body = instance.find("body").?;
        const a_before = env.svc.refCount(mesh_a.raw);
        const b_before = env.svc.refCount(mesh_b.raw);
        const revision_before = instance.revision;
        const patches = [_]composition.Patch{
            .{ .set = .{ .node = "body", .component = model_ref, .path = "mesh", .value = .{ .string = @constCast(other_uri) } } },
            .{ .set = .{ .node = "body", .component = model_ref, .path = "tag", .value = .{ .unsigned = 9 } } },
        };

        env.oneshot.arm(fail_at);
        if (instance.apply(ctx, .{}, &patches)) |applied| {
            env.oneshot.arm(std.math.maxInt(usize));
            var undo = applied;
            defer undo.deinit();
            completed = true;
            try testing.expectEqual(revision_before + 1, instance.revision);
            try testing.expectEqual(a_before - 1, env.svc.refCount(mesh_a.raw));
            try testing.expectEqual(b_before + 1, env.svc.refCount(mesh_b.raw));
            try testing.expectEqualStrings(other_uri, env.world.getConst(body, Model).?.mesh.assetUri());
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(revision_before, instance.revision);
            try testing.expectEqual(a_before, env.svc.refCount(mesh_a.raw));
            try testing.expectEqual(b_before, env.svc.refCount(mesh_b.raw));
            try testing.expectEqualStrings(mesh_uri, env.world.getConst(body, Model).?.mesh.assetUri());
            try testing.expectEqual(@as(u32, 4), env.world.getConst(body, Model).?.tag);
            try testing.expectEqual(@as(usize, 1), env.table.liveCount());
            try testing.expectEqual(@as(usize, 1), env.scope.leaseCount(body));
        }
    }
    try testing.expect(completed);
}

test "managed asset replacement through the scope fails atomically at every allocation" {
    var completed = false;
    var fail_at: usize = 0;
    while (fail_at < 512 and !completed) : (fail_at += 1) {
        var env: Env = undefined;
        try initEnv(&env);
        defer deinitEnv(&env);
        const mesh_a = try loadMesh(&env.svc, mesh_uri);
        const mesh_b = try loadMeshAt(&env.svc, other_uri);
        const body = try env.world.spawn();
        try env.scope.setComponent(body, Model, .{ .mesh = try env.scope.bind(Mesh, mesh_uri), .tag = 4 });
        const a_before = env.svc.refCount(mesh_a.raw);
        const b_before = env.svc.refCount(mesh_b.raw);
        const leases_before = env.table.liveCount();

        env.oneshot.arm(fail_at);
        // A failed bind acquires nothing, so the old lease stays the only one.
        const replacement = env.scope.bind(Mesh, other_uri) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(leases_before, env.table.liveCount());
            try testing.expectEqual(a_before, env.svc.refCount(mesh_a.raw));
            try testing.expectEqual(b_before, env.svc.refCount(mesh_b.raw));
            try testing.expectEqual(@as(usize, 1), env.scope.leaseCount(body));
            continue;
        };
        if (env.scope.setComponent(body, Model, .{ .mesh = replacement, .tag = 9 })) |_| {
            env.oneshot.arm(std.math.maxInt(usize));
            completed = true;
            try testing.expectEqual(a_before - 1, env.svc.refCount(mesh_a.raw));
            try testing.expectEqual(b_before + 1, env.svc.refCount(mesh_b.raw));
            try testing.expectEqual(@as(usize, 1), env.scope.leaseCount(body));
            try testing.expectEqual(@as(usize, 1), env.table.liveCount());
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            // A failed write changes nothing, and the leases in `value` stay owned by the caller (see
            // `EntityAssetBindings.setComponent`), so the caller releases the replacement here.
            try env.table.release(&env.svc, replacement);
            // The old lease still holds mesh A, and mesh B is back to its count before the bind.
            try testing.expectEqual(a_before, env.svc.refCount(mesh_a.raw));
            try testing.expectEqual(b_before, env.svc.refCount(mesh_b.raw));
            try testing.expectEqual(leases_before, env.table.liveCount());
            try testing.expectEqual(@as(usize, 1), env.scope.leaseCount(body));
            try testing.expectEqualStrings(mesh_uri, env.world.getConst(body, Model).?.mesh.assetUri());
            try testing.expectEqual(@as(u32, 4), env.world.getConst(body, Model).?.tag);
        }
    }
    try testing.expect(completed);
}

test "managed clone through the scope fails atomically at every allocation and keeps lease counts exact" {
    var completed = false;
    var fail_at: usize = 0;
    while (fail_at < 512 and !completed) : (fail_at += 1) {
        var env: Env = undefined;
        try initEnv(&env);
        defer deinitEnv(&env);
        const mesh = try loadMesh(&env.svc, mesh_uri);
        const body = try env.world.spawn();
        try env.scope.setComponent(body, Model, .{ .mesh = try env.scope.bind(Mesh, mesh_uri), .tag = 4 });
        const refs_before = env.svc.refCount(mesh.raw);
        const entities_before = env.world.entity_count;

        env.oneshot.arm(fail_at);
        if (env.scope.cloneEntities(.{ .roots = &.{body}, .external_refs = .keep_external }, .{Model})) |clone_value| {
            env.oneshot.arm(std.math.maxInt(usize));
            var result = clone_value;
            defer result.deinit(env.oneshot.allocator());
            completed = true;
            const clone = result.remap.get(body).?;
            try testing.expectEqual(entities_before + 1, env.world.entity_count);
            try testing.expectEqual(@as(usize, 2), env.table.liveCount());
            try testing.expectEqual(@as(usize, 1), env.scope.leaseCount(clone));
            try testing.expectEqual(refs_before + 1, env.svc.refCount(mesh.raw));
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(entities_before, env.world.entity_count);
            try testing.expectEqual(@as(usize, 1), env.table.liveCount());
            try testing.expectEqual(@as(usize, 1), env.scope.boundEntityCount());
            try testing.expectEqual(@as(usize, 1), env.scope.leaseCount(body));
            try testing.expectEqual(refs_before, env.svc.refCount(mesh.raw));
        }
    }
    try testing.expect(completed);
}

test "stale asset handles are rejected by every AssetService entry point and never resurrect" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    const live = try loadMesh(&svc, mesh_uri);
    const other = try loadMeshAt(&svc, other_uri);
    const stale = live.raw;
    try testing.expect(try svc.unload(stale));
    const other_refs = svc.refCount(other.raw);

    try testing.expectError(error.InvalidAssetHandle, svc.retain(stale));
    svc.release(stale);
    try testing.expectEqual(@as(u32, 0), svc.refCount(stale));
    try testing.expect(svc.getTyped(Mesh, stale) == null);
    try testing.expect(svc.getLoadState(stale) == null);
    try testing.expect(svc.getBytes(stale) == null);
    try testing.expect(svc.getVersion(stale) == null);
    try testing.expectError(error.InvalidAssetHandle, svc.reload(stale, "new-bytes"));
    try testing.expect(!(try svc.unload(stale)));
    try testing.expect(!svc.forceUnload(stale));
    // A release on a stale handle must not change a live neighbour.
    try testing.expectEqual(other_refs, svc.refCount(other.raw));

    // A new asset may take the freed slot. The stale handle names a generation that is gone, so it still resolves to nothing.
    const reused = try loadMeshAt(&svc, "project://models/reused.bin");
    if (reused.raw.index == stale.index) try testing.expect(reused.raw.generation != stale.generation);
    try testing.expect(svc.getTyped(Mesh, stale) == null);
    try testing.expect(svc.getTyped(Mesh, reused.raw) != null);
}

/// Source of one ZSN fuzz seed, and the bound on every mutated document.
const max_fuzz_source = 1024;
/// Number of ZSN documents the fuzzer parses in this root (the A10.2 budget is 2000 across the three fuzzers).
const zsn_fuzz_iterations = 700;

/// Run of open braces inserted by the fuzzer to push nesting past the default limit.
const open_braces = blk: {
    var run: []const u8 = "";
    for (0..96) |_| run = run ++ "{";
    break :blk run;
};

/// Inserts `bytes` at `at`, shifting the tail. Returns false, leaving `out` unchanged, when the result would not fit.
fn insertBytes(out: *[max_fuzz_source]u8, len: *usize, at: usize, bytes: []const u8) bool {
    if (len.* + bytes.len > out.len) return false;
    std.mem.copyBackwards(u8, out[at + bytes.len .. len.* + bytes.len], out[at..len.*]);
    @memcpy(out[at .. at + bytes.len], bytes);
    len.* += bytes.len;
    return true;
}

/// Applies one seeded edit to a copy of `seed` in `out` and returns the mutated document. The result never exceeds `out`.
fn mutateSource(random: std.Random, out: *[max_fuzz_source]u8, seed: []const u8) []const u8 {
    const structural = "{}[]()@#:;,\"=-.";
    const keywords = [_][]const u8{ "entity", "relation", "scene", "zsn 2;", "@entity(\"", "required", "test.Health", "\n", "@asset(" };
    var len = seed.len;
    @memcpy(out[0..len], seed);
    switch (random.uintLessThan(u8, 6)) {
        0 => for (0..1 + random.uintLessThan(u8, 4)) |_| {
            if (len > 0) out[random.uintLessThan(usize, len)] = random.int(u8);
        },
        1 => len = random.uintLessThan(usize, len + 1),
        2 => _ = insertBytes(out, &len, random.uintLessThan(usize, len + 1), structural[random.uintLessThan(usize, structural.len)..][0..1]),
        3 => if (len > 0) {
            const at = random.uintLessThan(usize, len);
            const count = 1 + random.uintLessThan(usize, len - at);
            std.mem.copyForwards(u8, out[at .. len - count], out[at + count .. len]);
            len -= count;
        },
        // Deep nesting, up to 96 open braces, so some documents exceed the default `max_nesting` of 64.
        4 => _ = insertBytes(out, &len, random.uintLessThan(usize, len + 1), open_braces[0 .. 1 + random.uintLessThan(usize, open_braces.len)]),
        else => _ = insertBytes(out, &len, random.uintLessThan(usize, len + 1), keywords[random.uintLessThan(usize, keywords.len)]),
    }
    return out[0..len];
}

test "ZSN fuzz: 700 seeded mutations parse to a definition or an error without panic or leak" {
    const seeds = [_][]const u8{ enemy_source, pair_source, two_models_source };
    var prng = std.Random.DefaultPrng.init(0xFA17_0002);
    const random = prng.random();
    var buffer: [max_fuzz_source]u8 = undefined;
    var accepted: usize = 0;
    var rejected: usize = 0;
    for (0..zsn_fuzz_iterations) |i| {
        const document = mutateSource(random, &buffer, seeds[i % seeds.len]);
        std.debug.assert(document.len <= max_fuzz_source);
        if (zsn.parse(testing.allocator, document, &catalog, .{}, null)) |parsed| {
            var definition = parsed;
            definition.deinit();
            accepted += 1;
        } else |_| {
            rejected += 1;
        }
    }
    try testing.expectEqual(@as(usize, zsn_fuzz_iterations), accepted + rejected);
    try testing.expect(accepted > 0);
    try testing.expect(rejected > 0);
}

test "oversized ZSN source, node count and nesting are rejected with the limit error" {
    // The byte limit is checked before the parser allocates anything, so an allocator that fails at once must not be reached.
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.LimitExceeded, zsn.parse(failing.allocator(), enemy_source, &catalog, .{ .limits = .{ .max_source_bytes = 8 } }, null));
    try testing.expect(!failing.has_induced_failure);

    try testing.expectError(error.LimitExceeded, zsn.parse(testing.allocator, pair_source, &catalog, .{ .limits = .{ .max_nodes = 1 } }, null));
    try testing.expectError(error.NestingTooDeep, zsn.parse(testing.allocator, enemy_source, &catalog, .{ .limits = .{ .max_nesting = 1 } }, null));
}

/// Parses and loads `enemy_source`, then applies one patch, and appends the observable results: entity handles,
/// GUIDs, the revision and the canonical ZSN text. Two calls must append the same bytes.
fn sceneTrace(allocator: std.mem.Allocator, handles: *std.ArrayList(u128), text_out: *std.ArrayList(u8)) !void {
    var env: Env = undefined;
    try initEnv(&env);
    defer deinitEnv(&env);
    var definition = try zsn.parse(allocator, enemy_source, &catalog, .{}, null);
    defer definition.deinit();
    const ctx: composition.LoadContext = .{ .world = &env.world, .relations = &env.relations, .catalog = &catalog, .asset_scope = &env.scope };
    var instance = try composition.load(allocator, ctx, &definition);
    defer instance.deinit();

    const enemy = instance.find("enemy").?;
    const weapon = instance.find("weapon").?;
    try handles.append(allocator, enemy.toU64());
    try handles.append(allocator, weapon.toU64());
    try handles.append(allocator, env.world.getGuid(enemy).?);
    try handles.append(allocator, env.world.getGuid(weapon).?);

    const patches = [_]composition.Patch{
        .{ .set = .{ .node = "enemy", .component = health_ref, .path = "current", .value = .{ .float = 50 } } },
    };
    var applied = try instance.apply(ctx, .{}, &patches);
    defer applied.deinit();
    try handles.append(allocator, instance.revision);
    try handles.append(allocator, @as(u32, @bitCast(env.world.getConst(enemy, Health).?.current)));

    const text = try composition.zsn_writer.writeAlloc(allocator, &catalog, &definition, .{});
    defer allocator.free(text);
    try text_out.appendSlice(allocator, text);
}

test "repeated scene loads of one ZSN document produce identical handles, GUIDs, revisions and canonical text" {
    var first_handles: std.ArrayList(u128) = .empty;
    defer first_handles.deinit(testing.allocator);
    var first_text: std.ArrayList(u8) = .empty;
    defer first_text.deinit(testing.allocator);
    var second_handles: std.ArrayList(u128) = .empty;
    defer second_handles.deinit(testing.allocator);
    var second_text: std.ArrayList(u8) = .empty;
    defer second_text.deinit(testing.allocator);

    try sceneTrace(testing.allocator, &first_handles, &first_text);
    try sceneTrace(testing.allocator, &second_handles, &second_text);
    try testing.expectEqual(@as(usize, 6), first_handles.items.len);
    try testing.expect(first_text.items.len > 0);
    try testing.expectEqualSlices(u128, first_handles.items, second_handles.items);
    try testing.expectEqualSlices(u8, first_text.items, second_text.items);
}
