//! Relationship workloads (`benchmarks/relationships.zig`), run by `zig build run-bench`.
//!
//! The hierarchy is a heap-shaped tree of 10,000 entities with eight children per parent, stored as
//! `ChildOf` edges (child -> parent, one parent per child). The expected checksums come from the index
//! arithmetic of that shape, not from the relationship code, so a missing or misdirected edge fails the run.
//!
//! 1. Walk up: from every entity, follow parent edges to the root.
//! 2. Descend: breadth-first from the root over child edges, visiting every entity.
//! 3. Connect: add the 9,999 parent edges to an empty set.
//! 4. Disconnect: remove the same edges again.

const std = @import("std");
const engine = @import("engine");
const workload = @import("workload.zig");

const EntityHandle = engine.EntityHandle;
const Registry = engine.relationships.Registry;

/// Parent edge. A child has one parent, and cycles are rejected, as for any tree.
const ChildOf = struct {
    pub const relationship = .{ .source = .one, .allow_cycles = false };
};

const entity_count = 10_000;
const fanout = 8;
/// Traversals per sample for the walk and the descent.
const traversal_iterations = 5;
/// Connect and disconnect passes per sample.
const pass_iterations = 5;

/// Index of the parent of node `i`, for `i > 0`.
fn parentIndex(i: usize) usize {
    return (i - 1) / fanout;
}

/// Connects every non-root node to its parent. Returns how many edges were new.
fn connectAll(reg: *Registry, handles: []const EntityHandle) !u64 {
    var added: u64 = 0;
    for (1..handles.len) |i| {
        if (try reg.connect(ChildOf, handles[i], handles[parentIndex(i)])) added += 1;
    }
    return added;
}

/// Removes every parent edge. Returns how many edges were present.
fn disconnectAll(reg: *Registry, handles: []const EntityHandle) !u64 {
    var removed: u64 = 0;
    for (1..handles.len) |i| {
        if (try reg.disconnect(ChildOf, handles[i], handles[parentIndex(i)])) removed += 1;
    }
    return removed;
}

/// Follows parent edges from every entity up to the root. Returns the wrapping sum of the handles of every
/// ancestor visited, plus the number of hops.
fn walkUpAll(reg: *const Registry, handles: []const EntityHandle) u64 {
    var sum: u64 = 0;
    var hops: u64 = 0;
    for (handles) |start| {
        var current = start;
        while (true) {
            var it = reg.relatedTo(ChildOf, current);
            const parent = it.next() orelse break;
            sum +%= parent.toU64();
            hops += 1;
            current = parent;
        }
    }
    return sum +% hops;
}

/// The `walkUpAll` checksum, computed from the heap indices and the handle array only.
fn expectedWalkUp(handles: []const EntityHandle) u64 {
    var sum: u64 = 0;
    var hops: u64 = 0;
    for (0..handles.len) |start| {
        var index = start;
        while (index != 0) {
            index = parentIndex(index);
            sum +%= handles[index].toU64();
            hops += 1;
        }
    }
    return sum +% hops;
}

/// Breadth-first traversal from `root` over child edges. Returns the wrapping sum of every visited handle plus
/// the number of visits. `queue` keeps its capacity between calls and must hold `entity_count` items.
fn descendAll(reg: *const Registry, root: EntityHandle, queue: *std.ArrayList(EntityHandle)) u64 {
    queue.clearRetainingCapacity();
    queue.appendAssumeCapacity(root);
    var head: usize = 0;
    var sum: u64 = 0;
    while (head < queue.items.len) : (head += 1) {
        const node = queue.items[head];
        sum +%= node.toU64();
        var it = reg.relatedFrom(ChildOf, node);
        while (it.next()) |child| queue.appendAssumeCapacity(child);
    }
    return sum +% @as(u64, queue.items.len);
}

/// The `descendAll` checksum from the handle array: every entity is reachable from the root.
fn expectedDescend(handles: []const EntityHandle) u64 {
    var sum: u64 = 0;
    for (handles) |handle| sum +%= handle.toU64();
    return sum +% @as(u64, handles.len);
}

/// Times one connect pass and one disconnect pass over the set, checking the edge counts.
fn passOnce(io: std.Io, reg: *Registry, handles: []const EntityHandle) !struct { connect_ns: f64, disconnect_ns: f64 } {
    const edges: u64 = entity_count - 1;

    const t0 = std.Io.Clock.now(.awake, io);
    const added = try connectAll(reg, handles);
    const connect_ns = workload.nsToF64(workload.elapsedNs(io, t0));
    try workload.expectChecksum("relations connect", added, edges);
    try workload.expectChecksum("relations count after connect", try reg.count(ChildOf), edges);

    const t1 = std.Io.Clock.now(.awake, io);
    const removed = try disconnectAll(reg, handles);
    const disconnect_ns = workload.nsToF64(workload.elapsedNs(io, t1));
    try workload.expectChecksum("relations disconnect", removed, edges);
    try workload.expectChecksum("relations count after disconnect", try reg.count(ChildOf), 0);

    return .{ .connect_ns = connect_ns, .disconnect_ns = disconnect_ns };
}

/// Prints the relationship workload rows.
pub fn run(allocator: std.mem.Allocator, io: std.Io) !void {
    var world = engine.World.init(allocator, .{ .index = 4, .generation = 1 });
    defer world.deinit();
    // Declared after `world`, so it is released first: a set must detach before its World is freed.
    var reg = Registry.init(allocator);
    defer reg.deinit();
    try reg.register(ChildOf, &world);

    const handles = try allocator.alloc(EntityHandle, entity_count);
    defer allocator.free(handles);
    for (handles) |*handle| handle.* = try world.spawn();
    try workload.expectChecksum("relations build hierarchy", try connectAll(&reg, handles), entity_count - 1);

    const walk_expected = expectedWalkUp(handles);
    var walk_ns: [workload.samples]f64 = undefined;
    var walk_checksum: u64 = 0;
    for (0..workload.samples + 1) |sample| {
        const t0 = std.Io.Clock.now(.awake, io);
        var last: u64 = 0;
        for (0..traversal_iterations) |_| {
            std.mem.doNotOptimizeAway(&reg);
            last = walkUpAll(&reg, handles);
            std.mem.doNotOptimizeAway(last);
        }
        const ns = workload.nsToF64(workload.elapsedNs(io, t0));
        try workload.expectChecksum("relations walk up", last, walk_expected);
        if (sample > 0) walk_ns[sample - 1] = ns / traversal_iterations;
        walk_checksum = last;
    }

    const descend_expected = expectedDescend(handles);
    var queue: std.ArrayList(EntityHandle) = .empty;
    defer queue.deinit(allocator);
    try queue.ensureTotalCapacity(allocator, entity_count);
    var descend_ns: [workload.samples]f64 = undefined;
    var descend_checksum: u64 = 0;
    for (0..workload.samples + 1) |sample| {
        const t0 = std.Io.Clock.now(.awake, io);
        var last: u64 = 0;
        for (0..traversal_iterations) |_| {
            std.mem.doNotOptimizeAway(&reg);
            last = descendAll(&reg, handles[0], &queue);
            std.mem.doNotOptimizeAway(last);
        }
        const ns = workload.nsToF64(workload.elapsedNs(io, t0));
        try workload.expectChecksum("relations descend", last, descend_expected);
        if (sample > 0) descend_ns[sample - 1] = ns / traversal_iterations;
        descend_checksum = last;
    }

    // The hierarchy is removed so that connect and disconnect start from an empty set.
    try workload.expectChecksum("relations clear hierarchy", try disconnectAll(&reg, handles), entity_count - 1);
    var connect_ns: [workload.samples]f64 = undefined;
    var disconnect_ns: [workload.samples]f64 = undefined;
    for (0..workload.samples + 1) |sample| {
        var connect_total: f64 = 0;
        var disconnect_total: f64 = 0;
        for (0..pass_iterations) |_| {
            const pass = try passOnce(io, &reg, handles);
            connect_total += pass.connect_ns;
            disconnect_total += pass.disconnect_ns;
        }
        if (sample > 0) {
            connect_ns[sample - 1] = connect_total / pass_iterations;
            disconnect_ns[sample - 1] = disconnect_total / pass_iterations;
        }
    }

    workload.printSection("14. Relationships: 10,000-entity hierarchy (ChildOf, 8 children per parent)");
    workload.printRow(workload.summarize("walk up, each entity to root", traversal_iterations, entity_count, &walk_ns, walk_checksum));
    workload.printRow(workload.summarize("descend, BFS from root", traversal_iterations, entity_count, &descend_ns, descend_checksum));
    workload.printRow(workload.summarize("connect, 9,999 edges (cycle check)", pass_iterations, entity_count - 1, &connect_ns, entity_count - 1));
    workload.printRow(workload.summarize("disconnect, 9,999 edges", pass_iterations, entity_count - 1, &disconnect_ns, entity_count - 1));
}
