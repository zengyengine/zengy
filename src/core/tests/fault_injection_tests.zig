//! Fault injection and invariant sweeps for core mutating operations (A10.2).
//!
//! Covers, on CPU only and without threads:
//! - relation registration and connect, and entity clone with relations and descendants, under a
//!   `FailingAllocator` whose failure index sweeps every allocation of the operation. After each failure
//!   the entity census, the edge counts and the stored component values must match their pre-operation values,
//!   and no clone handle may stay alive. A retry after the failure must then complete the graph.
//! - lifecycle hazards: duplicate plugin owners, a sub-app that is running, stale entity and sub-app handles,
//!   cross-world handles, scheduler reentrancy and relation cycles.
//! - determinism: two runs of the same core command sequence produce identical handles, GUIDs, edge
//!   order and schedule order.
//! - the reflection codec: a fixed-seed fuzz of 800 mutated envelopes (bounded length, checksum recomputed so
//!   corruption reaches the value decoder), and oversized payload rejection before any allocation.
//!
//! Scene and animation fuzzers live in their own roots, so the A10.2 budget of 2000 iterations is split as
//! 800 codec (here), 700 ZSN documents and 500 graph documents.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");

const World = engine.World;
const EntityHandle = engine.EntityHandle;
const relationships = engine.relationships;
const entity_clone = engine.entity_clone;
const codec = engine.reflection.codec;

/// Carried by every entity these tests create. Counting its holders counts the live entities the test owns.
const Marker = struct { tag: u32 = 0 };
/// Plain data, copied verbatim by clones.
const Payload = struct { value: u32 = 0 };
/// Unrestricted edges, so self and mutual references are allowed.
const Links = struct {
    pub const relationship = .{};
};
/// Acyclic parent edges, one parent per child.
const Parents = struct {
    pub const relationship = .{ .source = .one, .allow_cycles = false };
};

const family_rules = [_]engine.ComponentRule{
    entity_clone.rule(Marker, .{ .copy = &.{} }),
    entity_clone.rule(Payload, .{ .copy = &.{} }),
};

/// Counts the state a failed mutation must leave unchanged.
const Snapshot = struct {
    entities: usize,
    markers: usize,
    links: usize,
    parents: usize,
};

/// Reads the snapshot of `world` and its registry. A relation that is not registered counts as zero edges.
fn snapshot(world: *World, registry: *const relationships.Registry) !Snapshot {
    var query = try world.query(.{ .read = .{Marker} });
    defer query.deinit();
    var markers: usize = 0;
    while (query.next()) |_| markers += 1;
    return .{
        .entities = world.entity_count,
        .markers = markers,
        .links = if (registry.isRegistered(Links)) try registry.count(Links) else 0,
        .parents = if (registry.isRegistered(Parents)) try registry.count(Parents) else 0,
    };
}

/// Spawns a parent with two children. Each child points at the parent through `Parents`, and the children share a `Links` edge.
const Family = struct {
    parent: EntityHandle,
    first: EntityHandle,
    second: EntityHandle,

    fn build(world: *World, registry: *relationships.Registry) !Family {
        const parent = try world.spawn();
        try world.set(parent, Marker, .{ .tag = 1 });
        try world.set(parent, Payload, .{ .value = 10 });
        const first = try world.spawn();
        try world.set(first, Marker, .{ .tag = 2 });
        try world.set(first, Payload, .{ .value = 20 });
        const second = try world.spawn();
        try world.set(second, Marker, .{ .tag = 3 });
        try world.set(second, Payload, .{ .value = 30 });
        _ = try registry.connect(Parents, first, parent);
        _ = try registry.connect(Parents, second, parent);
        _ = try registry.connect(Links, first, second);
        return .{ .parent = parent, .first = first, .second = second };
    }
};

/// Registers both relations, then connects a triangle one edge at a time. Used by the registration sweep.
fn relationSequence(world: *World, registry: *relationships.Registry, a: EntityHandle, b: EntityHandle, c: EntityHandle) !void {
    try registry.register(Links, world);
    _ = try registry.connect(Links, a, b);
    _ = try registry.connect(Links, b, c);
    _ = try registry.connect(Links, a, c);
}

test "relation registration and connect leave the graph consistent at every allocation failure" {
    var completed = false;
    var fail_at: usize = 0;
    while (fail_at < 128 and !completed) : (fail_at += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        var world = World.init(testing.allocator, .{ .index = 0, .generation = 1 });
        defer world.deinit();
        var registry = relationships.Registry.init(failing.allocator());
        defer registry.deinit();
        const a = try world.spawn();
        const b = try world.spawn();
        const c = try world.spawn();
        try world.set(a, Marker, .{});
        try world.set(b, Marker, .{});
        try world.set(c, Marker, .{});

        if (relationSequence(&world, &registry, a, b, c)) |_| {
            completed = true;
            try testing.expectEqual(@as(usize, 3), try registry.count(Links));
        } else |err| {
            // A failing allocation does not advance `alloc_index`, so the induced failure repeats until the index is cleared.
            failing.fail_index = std.math.maxInt(usize);
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(@as(usize, 3), world.entity_count);
            // Edges are stored all or nothing, so the count equals the edges that are present.
            const present = blk: {
                if (!registry.isRegistered(Links)) break :blk 0;
                var n: usize = 0;
                if (try registry.contains(Links, a, b)) n += 1;
                if (try registry.contains(Links, b, c)) n += 1;
                if (try registry.contains(Links, a, c)) n += 1;
                break :blk n;
            };
            const stored: usize = if (registry.isRegistered(Links)) try registry.count(Links) else 0;
            try testing.expectEqual(present, stored);
            // A retry with the allocator healthy completes the same graph; the failed attempt left nothing behind.
            failing.fail_index = std.math.maxInt(usize);
            try relationSequence(&world, &registry, a, b, c);
            try testing.expectEqual(@as(usize, 3), try registry.count(Links));
        }
    }
    try testing.expect(completed);
}

test "entity clone with relations and descendants is atomic at every allocation failure" {
    var completed = false;
    var fail_at: usize = 0;
    while (fail_at < 512 and !completed) : (fail_at += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
        const allocator = failing.allocator();
        var world = World.init(allocator, .{ .index = 0, .generation = 1 });
        defer world.deinit();
        var registry = relationships.Registry.init(allocator);
        defer registry.deinit();
        try registry.register(Parents, &world);
        try registry.register(Links, &world);
        const family = try Family.build(&world, &registry);
        const before = try snapshot(&world, &registry);
        const plan: entity_clone.EntityClonePlan = .{
            .roots = &.{family.parent},
            .include_descendants = true,
            .hierarchy = try entity_clone.childrenOf(Parents, &registry),
            .external_refs = .@"error",
            .components = &family_rules,
            .relations = &registry,
        };

        failing.fail_index = failing.alloc_index + fail_at;
        if (world.cloneEntities(allocator, plan)) |clone_result| {
            var result = clone_result;
            defer result.deinit(allocator);
            completed = true;
            const after = try snapshot(&world, &registry);
            try testing.expectEqual(before.entities + 3, after.entities);
            try testing.expectEqual(before.markers + 3, after.markers);
            try testing.expectEqual(before.parents + 2, after.parents);
            try testing.expectEqual(before.links + 1, after.links);
            try testing.expectEqual(@as(usize, 3), result.remap.count());
            const clone_first = result.remap.get(family.first).?;
            const clone_parent = result.remap.get(family.parent).?;
            try testing.expect(registry.contains(Parents, clone_first, clone_parent) catch false);
            try testing.expectEqual(@as(u32, 20), world.getConst(clone_first, Payload).?.value);
        } else |err| {
            failing.fail_index = std.math.maxInt(usize);
            try testing.expectEqual(error.OutOfMemory, err);
            // A failed clone spawns nothing, keeps every source value and edge, and leaves no clone alive.
            try testing.expectEqual(before, try snapshot(&world, &registry));
            try testing.expectEqual(@as(u32, 10), world.getConst(family.parent, Payload).?.value);
            try testing.expectEqual(@as(u32, 20), world.getConst(family.first, Payload).?.value);
            try testing.expectEqual(@as(u32, 30), world.getConst(family.second, Payload).?.value);
            try testing.expect(registry.contains(Parents, family.first, family.parent) catch false);
        }
    }
    try testing.expect(completed);
}

test "stale entity handles are rejected by every World and relation entry point" {
    var world = World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var registry = relationships.Registry.init(testing.allocator);
    defer registry.deinit();
    try registry.register(Links, &world);

    const live = try world.spawn();
    try world.set(live, Marker, .{ .tag = 1 });
    const stale = try world.spawn();
    try world.set(stale, Marker, .{ .tag = 2 });
    try world.set(stale, Payload, .{ .value = 5 });
    _ = try registry.connect(Links, live, stale);
    try testing.expect(try world.despawn(stale));
    const before = try snapshot(&world, &registry);

    try testing.expect(!world.isAlive(stale));
    try testing.expectError(error.InvalidEntity, world.set(stale, Payload, .{ .value = 9 }));
    try testing.expectError(error.InvalidEntity, world.setVisibilityGate(stale, null));
    try testing.expect(world.get(stale, Payload) == null);
    try testing.expect(world.getGuid(stale) == null);
    try testing.expect(!(try world.despawn(stale)));
    try testing.expect(!(try world.remove(stale, Payload)));
    try testing.expectError(error.InvalidEntity, registry.connect(Links, live, stale));
    try testing.expectError(error.InvalidEntity, registry.connect(Links, stale, live));
    try testing.expect(!(try registry.contains(Links, live, stale)));
    try testing.expect(!(try registry.disconnect(Links, live, stale)));
    try testing.expectError(error.InvalidEntity, world.cloneEntities(testing.allocator, .{
        .roots = &.{stale},
        .external_refs = .keep_external,
    }));
    // The edge that the stale endpoint participated in is gone with the despawn; the live entity is untouched.
    try testing.expectEqual(before, try snapshot(&world, &registry));
    try testing.expect(world.isAlive(live));
}

test "stale sub-app handles are rejected after removal" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const id = try app.createSubApp(.{ .name = "fault.stale" });
    try app.removeSubApp(id);

    try testing.expect(app.subApp(id) == null);
    try testing.expectError(error.StaleSubAppId, app.removeSubApp(id));
    try testing.expectError(error.StaleSubAppId, app.tickSubApp(id, 1.0 / 60.0));
    try testing.expectError(error.StaleSubAppId, app.setSubAppExtractor(id, undefined));
}

test "a handle minted by another world is rejected by the other world" {
    var world_a = World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world_a.deinit();
    var world_b = World.init(testing.allocator, .{ .index = 1, .generation = 1 });
    defer world_b.deinit();
    var links_b = relationships.Registry.init(testing.allocator);
    defer links_b.deinit();
    try links_b.register(Links, &world_b);

    // Both worlds hand out index 0 first, so only the world tag tells the handles apart.
    const foreign = try world_a.spawn();
    try world_a.set(foreign, Marker, .{ .tag = 7 });
    const local = try world_b.spawn();
    try world_b.set(local, Marker, .{ .tag = 8 });
    try testing.expectEqual(foreign.index, local.index);
    try testing.expect(!world_b.isAlive(foreign));

    try testing.expectError(error.InvalidEntity, world_b.set(foreign, Payload, .{ .value = 1 }));
    try testing.expect(world_b.get(foreign, Marker) == null);
    try testing.expect(!(try world_b.despawn(foreign)));
    try testing.expectError(error.InvalidEntity, links_b.connect(Links, local, foreign));
    try testing.expectError(error.InvalidEntity, world_b.cloneEntities(testing.allocator, .{
        .roots = &.{foreign},
        .external_refs = .keep_external,
    }));
    // Neither world changed: the foreign entity is still alive in its own world only.
    try testing.expect(world_a.isAlive(foreign));
    try testing.expect(world_b.isAlive(local));
    try testing.expectEqual(@as(usize, 1), world_b.entity_count);
    try testing.expectEqual(@as(usize, 0), try links_b.count(Links));
}

test "relation cycles are rejected only when allow_cycles is false" {
    var world = World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var registry = relationships.Registry.init(testing.allocator);
    defer registry.deinit();
    try registry.register(Parents, &world);
    try registry.register(Links, &world);

    const n1 = try world.spawn();
    const n2 = try world.spawn();
    const n3 = try world.spawn();
    try testing.expect(try registry.connect(Parents, n1, n2));
    try testing.expect(try registry.connect(Parents, n2, n3));

    try testing.expectError(error.RelationshipCycle, registry.connect(Parents, n3, n1));
    try testing.expectError(error.RelationshipCycle, registry.connect(Parents, n2, n2));
    try testing.expectEqual(@as(usize, 2), try registry.count(Parents));
    try testing.expect(!(try registry.contains(Parents, n3, n1)));
    try testing.expect(!(try registry.contains(Parents, n2, n2)));

    // Unrestricted relations accept the same closing edges.
    try testing.expect(try registry.connect(Links, n3, n1));
    try testing.expect(try registry.connect(Links, n1, n1));
    try testing.expectEqual(@as(usize, 2), try registry.count(Links));
}

test "a relation with an invalid handle is rejected before any edge is stored" {
    var world = World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var registry = relationships.Registry.init(testing.allocator);
    defer registry.deinit();
    try registry.register(Links, &world);
    const live = try world.spawn();

    try testing.expectError(error.InvalidEntity, registry.connect(Links, live, EntityHandle.invalid));
    try testing.expectError(error.InvalidEntity, registry.connect(Links, EntityHandle.invalid, live));
    try testing.expectEqual(@as(usize, 0), try registry.count(Links));
}

/// Plugin that counts its builds, so the duplicate-owner test can prove that a rejected re-registration runs nothing.
const OwnedPlugin = struct {
    pub const id = "fault.owned";
    pub const Config = struct {
        level: u32 = 1,

        pub fn eql(a: Config, b: Config) bool {
            return a.level == b.level;
        }
    };

    var build_count: u32 = 0;

    pub fn build(app: *engine.App, config: Config) !void {
        _ = app;
        _ = config;
        build_count += 1;
    }
};

test "duplicate owner registration: an identical config is idempotent and a conflicting one is rejected" {
    OwnedPlugin.build_count = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.addPluginWithConfig(OwnedPlugin, .{ .level = 1 });
    try app.addPluginWithConfig(OwnedPlugin, .{ .level = 1 });
    try testing.expectError(error.PluginConfigurationConflict, app.addPluginWithConfig(OwnedPlugin, .{ .level = 2 }));
    try app.initialize();
    try testing.expectEqual(@as(u32, 1), OwnedPlugin.build_count);
    try testing.expect(app.hasPlugin(OwnedPlugin));
}

/// Set to the app while a test runs so that a system can reach it.
var lifecycle_app: ?*engine.App = null;
var lifecycle_child: ?engine.SubAppId = null;
var lifecycle_remove_error: ?anyerror = null;
var lifecycle_shutdown_error: ?anyerror = null;

/// Runs inside the child's tick, so the child is busy. Records what the parent refuses to do.
fn childTryUnloadSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    const app = lifecycle_app.?;
    lifecycle_remove_error = if (app.removeSubApp(lifecycle_child.?)) |_| null else |err| err;
    lifecycle_shutdown_error = if (app.tryShutdown()) |_| null else |err| err;
}

test "a running sub-app refuses removal and shutdown with SubAppBusy and stays usable" {
    lifecycle_app = null;
    lifecycle_child = null;
    lifecycle_remove_error = null;
    lifecycle_shutdown_error = null;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.initialize();
    lifecycle_app = &app;
    defer lifecycle_app = null;

    const id = try app.createSubApp(.{ .name = "fault.busy" });
    lifecycle_child = id;
    try app.subApp(id).?.addSystem(.{ .name = "fault.busy.unload", .stage = .update, .run = childTryUnloadSystem });
    try app.tickSubApp(id, 1.0 / 60.0);

    try testing.expectEqual(@as(?anyerror, error.SubAppBusy), lifecycle_remove_error);
    try testing.expectEqual(@as(?anyerror, error.SubAppBusy), lifecycle_shutdown_error);
    try testing.expect(app.subApp(id) != null);
    try app.tickSubApp(id, 1.0 / 60.0);
    try app.removeSubApp(id);
    try testing.expect(app.subApp(id) == null);
}

/// Set before the outer run starts: the app, the inner schedule, the error the reentrant call returned and
/// how many times the inner schedule's system ran.
var reentry_app: ?*engine.App = null;
var reentry_inner: ?engine.scheduler.ScheduleId = null;
var reentry_error: ?anyerror = null;
var reentry_inner_runs: usize = 0;

fn reentrantScheduleSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    const app = reentry_app.?;
    reentry_error = if (app.runSchedule(reentry_inner.?, .{})) |_| null else |err| err;
}

fn innerScheduleSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    reentry_inner_runs += 1;
}

test "scheduler reentrancy from a running system is rejected and the inner schedule does not run" {
    reentry_app = null;
    reentry_inner = null;
    reentry_error = null;
    reentry_inner_runs = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const inner = try app.registerSchedule(.{ .name = "fault.inner", .execution = .manual });
    try app.addSystemToSchedule(inner, .{ .name = "fault.inner.run", .run = innerScheduleSystem });
    const outer = try app.registerSchedule(.{ .name = "fault.outer", .execution = .manual });
    try app.addSystemToSchedule(outer, .{ .name = "fault.outer.reenter", .run = reentrantScheduleSystem });
    try app.initialize();
    reentry_app = &app;
    reentry_inner = inner;
    defer reentry_app = null;

    try app.runSchedule(outer, .{});
    try testing.expectEqual(@as(?anyerror, error.ReentrantScheduleRun), reentry_error);
    try testing.expectEqual(@as(usize, 0), reentry_inner_runs);
    // Once the outer run has returned, the same inner schedule runs normally.
    try app.runSchedule(inner, .{});
    try testing.expectEqual(@as(usize, 1), reentry_inner_runs);
}

/// Appends one letter per system call. Used to compare command ordering across runs.
var order_buf: [8]u8 = undefined;
var order_len: usize = 0;

fn logA(ctx: *engine.SystemContext) !void {
    _ = ctx;
    order_buf[order_len] = 'a';
    order_len += 1;
}

fn logB(ctx: *engine.SystemContext) !void {
    _ = ctx;
    order_buf[order_len] = 'b';
    order_len += 1;
}

fn logC(ctx: *engine.SystemContext) !void {
    _ = ctx;
    order_buf[order_len] = 'c';
    order_len += 1;
}

/// Runs the same core command sequence once and appends everything an observer can see: handles, GUIDs,
/// clone mapping, edge order and the schedule order. Two calls must produce the same sequence.
fn coreTrace(allocator: std.mem.Allocator, out: *std.ArrayList(u128)) !void {
    var world = World.init(allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var registry = relationships.Registry.init(allocator);
    defer registry.deinit();
    try registry.register(Links, &world);
    try registry.register(Parents, &world);

    var entities: [6]EntityHandle = undefined;
    for (&entities, 0..) |*entity, i| {
        entity.* = try world.spawn();
        try world.set(entity.*, Marker, .{ .tag = @intCast(i) });
        try world.set(entity.*, Payload, .{ .value = @intCast(i * 3) });
        try out.append(allocator, entity.toU64());
        try out.append(allocator, world.getGuid(entity.*).?);
    }

    const pairs = [_][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 0 }, .{ 3, 4 }, .{ 4, 3 }, .{ 0, 5 } };
    for (pairs) |pair| try out.append(allocator, @intFromBool(try registry.connect(Links, entities[pair[0]], entities[pair[1]])));
    _ = try registry.connect(Parents, entities[1], entities[0]);
    _ = try registry.connect(Parents, entities[2], entities[0]);

    const roots = [_]EntityHandle{ entities[0], entities[3] };
    var result = try world.cloneEntities(allocator, .{
        .roots = &roots,
        .include_descendants = true,
        .hierarchy = try entity_clone.childrenOf(Parents, &registry),
        .external_refs = .keep_external,
        .components = &family_rules,
        .relations = &registry,
    });
    defer result.deinit(allocator);
    for (entities) |entity| {
        const copy = result.remap.get(entity) orelse continue;
        try out.append(allocator, copy.toU64());
        try out.append(allocator, world.getGuid(copy).?);
    }
    for (entities) |entity| {
        var it = registry.relatedTo(Links, entity);
        while (it.next()) |target| try out.append(allocator, target.toU64());
    }
}

/// Runs a manual schedule twice and appends the system order. Systems are declared in the same order each run.
fn scheduleTrace(allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    var app = engine.App.init(allocator, .{});
    defer app.deinit();
    const id = try app.registerSchedule(.{ .name = "fault.determinism", .execution = .manual });
    try app.addSystemToSchedule(id, .{ .name = "fault.det.a", .run = logA });
    try app.addSystemToSchedule(id, .{ .name = "fault.det.b", .run = logB });
    try app.addSystemToSchedule(id, .{ .name = "fault.det.c", .run = logC });
    try app.initialize();
    order_len = 0;
    try app.runSchedule(id, .{});
    try app.runSchedule(id, .{});
    try out.appendSlice(allocator, order_buf[0..order_len]);
}

test "repeated runs of the same core command sequence produce identical handles, GUIDs and schedule order" {
    var first: std.ArrayList(u128) = .empty;
    defer first.deinit(testing.allocator);
    var second: std.ArrayList(u128) = .empty;
    defer second.deinit(testing.allocator);
    try coreTrace(testing.allocator, &first);
    try coreTrace(testing.allocator, &second);
    try testing.expect(first.items.len > 20);
    try testing.expectEqualSlices(u128, first.items, second.items);

    var order_first: std.ArrayList(u8) = .empty;
    defer order_first.deinit(testing.allocator);
    var order_second: std.ArrayList(u8) = .empty;
    defer order_second.deinit(testing.allocator);
    try scheduleTrace(testing.allocator, &order_first);
    try scheduleTrace(testing.allocator, &order_second);
    try testing.expectEqual(@as(usize, 6), order_first.items.len);
    try testing.expectEqualSlices(u8, order_first.items, order_second.items);
}

/// Reflected value used by the codec fuzz and the oversized check.
const FuzzItem = struct {
    pub const reflection = .{ .namespace = "fault", .name = "Item", .version = 1 };
    id: u32 = 1,
    amount: u32 = 2,
};
const FuzzSlot = union(enum) {
    empty: void,
    item: FuzzItem,
    count: u16,
};
const FuzzStore = struct {
    pub const reflection = .{ .namespace = "fault", .name = "Store", .version = 1 };
    capacity: u8 = 8,
    items: [2]FuzzItem = .{ .{}, .{ .id = 7, .amount = 3 } },
    slot: FuzzSlot = .{ .item = .{ .id = 9 } },
    owner: ?FuzzItem = null,
    weight: f32 = 1.5,
};

/// Iterations of the reflection codec fuzz in this root (the A10.2 budget is 2000 across the three fuzzers).
const codec_fuzz_iterations = 800;

/// Returns a copy of `source` with one seeded mutation applied to its payload. The header is rebuilt with the
/// new payload length and checksum, so the corruption reaches the value decoder rather than the envelope check.
fn corruptEnvelope(random: std.Random, allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try body.appendSlice(allocator, source[codec.header_size..]);
    switch (random.uintLessThan(u8, 5)) {
        0 => for (0..1 + random.uintLessThan(u8, 4)) |_| {
            if (body.items.len > 0) body.items[random.uintLessThan(usize, body.items.len)] = random.int(u8);
        },
        1 => body.shrinkRetainingCapacity(random.uintLessThan(usize, body.items.len + 1)),
        2 => {
            var extra: [8]u8 = undefined;
            const count = 1 + random.uintLessThan(usize, extra.len);
            random.bytes(extra[0..count]);
            try body.insertSlice(allocator, random.uintLessThan(usize, body.items.len + 1), extra[0..count]);
        },
        3 => if (body.items.len > 0) {
            const at = random.uintLessThan(usize, body.items.len);
            const count = 1 + random.uintLessThan(usize, body.items.len - at);
            std.mem.copyForwards(u8, body.items[at..], body.items[at + count ..]);
            body.shrinkRetainingCapacity(body.items.len - count);
        },
        else => if (body.items.len > 0) {
            body.items[random.uintLessThan(usize, body.items.len)] = 0xff;
        },
    }
    const out = try allocator.alloc(u8, codec.header_size + body.items.len);
    @memcpy(out[0..codec.header_size], source[0..codec.header_size]);
    @memcpy(out[codec.header_size..], body.items);
    std.mem.writeInt(u32, out[28..32], @intCast(body.items.len), .little);
    std.mem.writeInt(u32, out[32..36], std.hash.Crc32.hash(body.items), .little);
    return out;
}

test "reflection codec fuzz: 800 seeded mutations decode to a value or an error without panic or leak" {
    const allocator = testing.allocator;
    const bytes = try codec.encodeTyped(FuzzStore, allocator, .{}, .{});
    defer allocator.free(bytes);
    const restored = try codec.decodeTyped(FuzzStore, allocator, bytes, .{});
    try testing.expectEqual(@as(u8, 8), restored.capacity);

    var prng = std.Random.DefaultPrng.init(0xFA17_0001);
    const random = prng.random();
    var accepted: usize = 0;
    var rejected: usize = 0;
    for (0..codec_fuzz_iterations) |_| {
        const mutated = try corruptEnvelope(random, allocator, bytes);
        defer allocator.free(mutated);
        if (codec.decodeTyped(FuzzStore, allocator, mutated, .{})) |_| {
            accepted += 1;
        } else |_| {
            rejected += 1;
        }
    }
    try testing.expectEqual(@as(usize, codec_fuzz_iterations), accepted + rejected);
    try testing.expect(rejected > 0);
}

test "reflection codec seeded values round-trip across reflected shapes" {
    var prng = std.Random.DefaultPrng.init(0xC0DEC0DE);
    const random = prng.random();
    for (0..192) |_| {
        const value = FuzzStore{
            .capacity = random.int(u8),
            .items = .{
                .{ .id = random.int(u32), .amount = random.int(u32) },
                .{ .id = random.int(u32), .amount = random.int(u32) },
            },
            .slot = switch (random.uintLessThan(u8, 3)) {
                0 => .empty,
                1 => .{ .item = .{ .id = random.int(u32), .amount = random.int(u32) } },
                else => .{ .count = random.int(u16) },
            },
            .owner = if (random.boolean()) .{ .id = random.int(u32), .amount = random.int(u32) } else null,
            // Use finite exactly representable values so equality checks the serialized value, not NaN semantics.
            .weight = @as(f32, @floatFromInt(random.int(i16))) / 16.0,
        };
        const bytes = try codec.encodeTyped(FuzzStore, testing.allocator, value, .{});
        defer testing.allocator.free(bytes);
        const restored = try codec.decodeTyped(FuzzStore, testing.allocator, bytes, .{});
        try testing.expectEqualDeep(value, restored);
    }
}

test "reflection codec encode and decode return OOM at every allocator failure and retry" {
    const value = FuzzStore{
        .capacity = 17,
        .items = .{ .{ .id = 0x12345678, .amount = 9 }, .{ .id = 11, .amount = 0xabcdef01 } },
        .slot = .{ .count = 65500 },
        .owner = .{ .id = 99, .amount = 101 },
        .weight = 2.25,
    };
    const bytes = try codec.encodeTyped(FuzzStore, testing.allocator, value, .{});
    defer testing.allocator.free(bytes);

    var encode_completed = false;
    var encode_fail_at: usize = 0;
    while (encode_fail_at < 256 and !encode_completed) : (encode_fail_at += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = encode_fail_at });
        if (codec.encodeTyped(FuzzStore, failing.allocator(), value, .{})) |encoded| {
            defer failing.allocator().free(encoded);
            try testing.expectEqualSlices(u8, bytes, encoded);
            encode_completed = true;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            failing.fail_index = std.math.maxInt(usize);
            const retry = try codec.encodeTyped(FuzzStore, failing.allocator(), value, .{});
            defer failing.allocator().free(retry);
            try testing.expectEqualSlices(u8, bytes, retry);
        }
    }
    try testing.expect(encode_completed);

    var decode_completed = false;
    var decode_fail_at: usize = 0;
    while (decode_fail_at < 256 and !decode_completed) : (decode_fail_at += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = decode_fail_at });
        if (codec.decodeTyped(FuzzStore, failing.allocator(), bytes, .{})) |decoded| {
            try testing.expectEqualDeep(value, decoded);
            decode_completed = true;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            failing.fail_index = std.math.maxInt(usize);
            const retry = try codec.decodeTyped(FuzzStore, failing.allocator(), bytes, .{});
            try testing.expectEqualDeep(value, retry);
        }
    }
    try testing.expect(decode_completed);
}

test "codec rejects an oversized payload or element count before allocating" {
    const bytes = try codec.encodeTyped(FuzzStore, testing.allocator, .{}, .{});
    defer testing.allocator.free(bytes);

    var payload_failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.LimitExceeded, codec.decodeTyped(FuzzStore, payload_failing.allocator(), bytes, .{ .max_payload_bytes = 4 }));
    try testing.expect(!payload_failing.has_induced_failure);

    var element_failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.LimitExceeded, codec.decodeTyped(FuzzStore, element_failing.allocator(), bytes, .{ .max_elements = 1 }));
    try testing.expect(!element_failing.has_induced_failure);
}
