//! Entity clone and spawn workloads (`benchmarks/entity_clone.zig`), run by `zig build run-bench`.
//!
//! The source is a heap-shaped subtree of 1,000 entities with eight children per parent. Each entity
//! has a `Position`, a `Speed` and an `Aim` whose target is its parent, so the root aims at itself.
//! Relations: `ChildOf` (child -> parent) and `Links` (node i -> node i+1, a ring of 1,000 edges).
//!
//! 1. Clone: `World.cloneEntities` copies the subtree with its descendants, a rule for each component and
//!    every registered relation. Each clone is checked: the remap covers all sources, `Aim` points at the
//!    cloned parent, values match, and the relation counts grow by the expected edges. The clones are
//!    then despawned, and the counts must return to the source values.
//! 2. Spawn: 1,000 entities with the same three components, for comparison. Spawn creates no edges, so
//!    it is a lower bound on the work of a clone.

const std = @import("std");
const engine = @import("engine");
const workload = @import("workload.zig");

const EntityHandle = engine.EntityHandle;
const Registry = engine.relationships.Registry;

const Position = struct { x: u32 = 0 };
const Speed = struct { v: u32 = 0 };
/// Entity reference at offset 0. Clones remap it to the cloned target.
const Aim = struct { target: EntityHandle = EntityHandle.invalid, weight: u32 = 0 };

/// Parent edge. A child has one parent, and cycles are rejected.
const ChildOf = struct {
    pub const relationship = .{ .source = .one, .allow_cycles = false };
};
/// Unrestricted edges, so the ring is allowed.
const Links = struct {
    pub const relationship = .{};
};

const node_count = 1_000;
const fanout = 8;
const clones_per_sample = 8;
const spawn_groups_per_sample = 8;

const rules = [_]engine.ComponentRule{
    engine.entity_clone.rule(Position, .{ .copy = &.{} }),
    engine.entity_clone.rule(Speed, .{ .copy = &.{} }),
    engine.entity_clone.rule(Aim, .{ .copy = &.{@offsetOf(Aim, "target")} }),
};

/// Index of the parent of node `i`. The root (node 0) is its own parent.
fn parentIndex(i: usize) usize {
    return if (i == 0) 0 else (i - 1) / fanout;
}

/// Creates the source subtree and its edges. `handles` receives one handle per node.
fn buildSource(world: *engine.World, reg: *Registry, handles: []EntityHandle) !void {
    for (handles, 0..) |*handle, i| {
        handle.* = try world.spawn();
        try world.set(handle.*, Position, .{ .x = @intCast(i) });
        try world.set(handle.*, Speed, .{ .v = 2 });
        try world.set(handle.*, Aim, .{ .target = handles[parentIndex(i)], .weight = 3 });
    }
    for (1..node_count) |i| {
        if (!(try reg.connect(ChildOf, handles[i], handles[parentIndex(i)]))) return error.UnexpectedDuplicateEdge;
    }
    for (0..node_count) |i| {
        if (!(try reg.connect(Links, handles[i], handles[(i + 1) % node_count]))) return error.UnexpectedDuplicateEdge;
    }
}

/// Checks one clone of the source. Returns its checksum contribution: the sum of the position, speed and
/// weight values, plus the remap size.
fn verifyClone(world: *const engine.World, source: []const EntityHandle, result: *const engine.CloneResult) !u64 {
    if (result.remap.count() != node_count) return error.CloneRemapIncomplete;
    var sum: u64 = result.remap.count();
    for (source, 0..) |handle, i| {
        const clone = result.remap.get(handle) orelse return error.CloneRemapIncomplete;
        if (!world.isAlive(clone)) return error.CloneEntityNotAlive;
        const position = world.getConst(clone, Position) orelse return error.CloneComponentMissing;
        const speed = world.getConst(clone, Speed) orelse return error.CloneComponentMissing;
        const aim = world.getConst(clone, Aim) orelse return error.CloneComponentMissing;
        const expected_target = result.remap.get(source[parentIndex(i)]) orelse return error.CloneRemapIncomplete;
        if (aim.target.toU64() != expected_target.toU64()) return error.CloneReferenceNotRemapped;
        if (position.x != @as(u32, @intCast(i)) or speed.v != 2 or aim.weight != 3) return error.CloneValueMismatch;
        sum +%= @as(u64, position.x) + speed.v + aim.weight;
    }
    return sum;
}

/// Clones the subtree `clones_per_sample` times in one timed batch, verifies every clone, despawns the clones
/// and checks that their edges are released. Returns nanoseconds per clone and the checksum of the batch.
fn cloneSample(allocator: std.mem.Allocator, io: std.Io) !struct { ns_per_op: f64, checksum: u64 } {
    var world = engine.World.init(allocator, .{ .index = 5, .generation = 1 });
    defer world.deinit();
    // Declared after `world`, so it is released first: a set must detach before its World is freed.
    var reg = Registry.init(allocator);
    defer reg.deinit();
    try reg.register(ChildOf, &world);
    try reg.register(Links, &world);

    const handles = try allocator.alloc(EntityHandle, node_count);
    defer allocator.free(handles);
    try buildSource(&world, &reg, handles);
    const source_child_edges = try reg.count(ChildOf);
    const source_link_edges = try reg.count(Links);

    const hierarchy = try engine.entity_clone.childrenOf(ChildOf, &reg);
    const roots = [_]EntityHandle{handles[0]};
    const plan: engine.EntityClonePlan = .{
        .roots = &roots,
        .include_descendants = true,
        .hierarchy = hierarchy,
        .external_refs = .clear,
        .components = &rules,
        .relations = &reg,
    };

    var results: std.ArrayList(engine.CloneResult) = .empty;
    defer {
        for (results.items) |*result| result.deinit(allocator);
        results.deinit(allocator);
    }
    try results.ensureTotalCapacity(allocator, clones_per_sample);

    const t0 = std.Io.Clock.now(.awake, io);
    for (0..clones_per_sample) |_| {
        results.appendAssumeCapacity(try world.cloneEntities(allocator, plan));
    }
    const ns = workload.nsToF64(workload.elapsedNs(io, t0));

    var checksum: u64 = 0;
    for (results.items) |*result| checksum +%= try verifyClone(&world, handles, result);
    checksum +%= try reg.count(ChildOf);
    checksum +%= try reg.count(Links);
    const expected_child_edges = (clones_per_sample + 1) * (node_count - 1);
    const expected_link_edges = (clones_per_sample + 1) * node_count;
    try workload.expectChecksum("clone child edges", try reg.count(ChildOf), expected_child_edges);
    try workload.expectChecksum("clone link edges", try reg.count(Links), expected_link_edges);
    try workload.expectChecksum("clone source child edges", source_child_edges, node_count - 1);
    try workload.expectChecksum("clone source link edges", source_link_edges, node_count);

    for (results.items) |result| {
        for (handles) |handle| {
            const clone = result.remap.get(handle) orelse return error.CloneRemapIncomplete;
            if (!(try world.despawn(clone))) return error.CloneDespawnFailed;
        }
    }
    try workload.expectChecksum("clone edges released", try reg.count(ChildOf), node_count - 1);
    try workload.expectChecksum("clone links released", try reg.count(Links), node_count);

    const per_clone_expected: u64 = node_count * (node_count - 1) / 2 + 6 * node_count;
    const expected = clones_per_sample * per_clone_expected + expected_child_edges + expected_link_edges;
    try workload.expectChecksum("clone", checksum, expected);
    return .{ .ns_per_op = ns / clones_per_sample, .checksum = checksum };
}

/// Spawns `spawn_groups_per_sample` groups of `node_count` entities with the same three components and no
/// relations. Returns nanoseconds per group and the checksum of the batch.
fn spawnSample(allocator: std.mem.Allocator, io: std.Io) !struct { ns_per_op: f64, checksum: u64 } {
    var world = engine.World.init(allocator, .{ .index = 6, .generation = 1 });
    defer world.deinit();

    var spawned: std.ArrayList(EntityHandle) = .empty;
    defer spawned.deinit(allocator);
    try spawned.ensureTotalCapacity(allocator, node_count * spawn_groups_per_sample);

    const t0 = std.Io.Clock.now(.awake, io);
    for (0..spawn_groups_per_sample) |_| {
        for (0..node_count) |i| {
            const entity = try world.spawn();
            try world.set(entity, Position, .{ .x = @intCast(i) });
            try world.set(entity, Speed, .{ .v = 2 });
            try world.set(entity, Aim, .{ .target = EntityHandle.invalid, .weight = 3 });
            spawned.appendAssumeCapacity(entity);
        }
    }
    const ns = workload.nsToF64(workload.elapsedNs(io, t0));

    var checksum: u64 = 0;
    for (spawned.items) |entity| {
        const position = world.getConst(entity, Position) orelse return error.SpawnComponentMissing;
        const speed = world.getConst(entity, Speed) orelse return error.SpawnComponentMissing;
        const aim = world.getConst(entity, Aim) orelse return error.SpawnComponentMissing;
        checksum +%= @as(u64, position.x) + speed.v + aim.weight + 1;
    }
    const per_group_expected: u64 = node_count * (node_count - 1) / 2 + 6 * node_count;
    try workload.expectChecksum("spawn", checksum, spawn_groups_per_sample * per_group_expected);
    return .{ .ns_per_op = ns / spawn_groups_per_sample, .checksum = checksum };
}

/// Prints the clone and spawn rows.
pub fn run(allocator: std.mem.Allocator, io: std.Io) !void {
    var clone_ns: [workload.samples]f64 = undefined;
    var spawn_ns: [workload.samples]f64 = undefined;
    var clone_checksum: u64 = 0;
    var spawn_checksum: u64 = 0;
    for (0..workload.samples + 1) |sample| {
        const cloned = try cloneSample(allocator, io);
        const spawned = try spawnSample(allocator, io);
        if (sample > 0) {
            clone_ns[sample - 1] = cloned.ns_per_op;
            spawn_ns[sample - 1] = spawned.ns_per_op;
        }
        clone_checksum = cloned.checksum;
        spawn_checksum = spawned.checksum;
    }

    workload.printSection("15. Entity clone vs spawn: 1,000 entities, 3 components, subtree with relations");
    workload.printRow(workload.summarize("clone subtree (2 relations)", clones_per_sample, node_count, &clone_ns, clone_checksum));
    workload.printRow(workload.summarize("spawn 1k entities (no relations)", spawn_groups_per_sample, node_count, &spawn_ns, spawn_checksum));
}
