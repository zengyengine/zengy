//! Compiled frame plan (`core/schedule/plan`).
//!
//! The frame plan orders the frame pipeline: the default frame stages plus every automatic custom schedule.
//! It is a topological sort over the registry's edges and the pipeline chain. Ready nodes are taken in
//! pipeline order, and a ready fixed-domain node is taken before a frame node, so the fixed block stays
//! contiguous whenever an order exists that allows it. The sorted order is split into three parts:
//!
//! - `pre`: frame entries before the fixed block. They run once per frame, before the accumulator loop.
//! - `fixed`: one contiguous block of fixed-domain entries. It runs once per fixed tick.
//! - `post`: frame entries after the fixed block. They run once per frame, after the loop.
//!
//! Manual schedules never appear in the plan. The plan is a value: the scheduler caches it and recompiles it
//! when the registry revision changes.

const std = @import("std");
const registry_mod = @import("registry.zig");

/// Stable identifier of a schedule (see `registry.ScheduleId`).
pub const ScheduleId = registry_mod.ScheduleId;
/// Timing domain of a plan entry (see `registry.ScheduleDomain`).
pub const ScheduleDomain = registry_mod.ScheduleDomain;

/// Errors returned by `compile`. Each one describes a constraint the plan cannot satisfy.
pub const PlanError = error{
    /// An automatic schedule has no edge, so it has no place in the frame.
    UnplacedSchedule,
    /// Fixed-domain entries are not one contiguous block, or a frame entry sits inside the block.
    FixedDomainNotContiguous,
    /// The edges contain a cycle. The registry refuses such edges, so this reports a corrupted registry.
    ScheduleOrderCycle,
    /// An edge names a schedule the plan does not contain.
    InvalidScheduleEdge,
    OutOfMemory,
};

/// Ordered frame entries of one `App`. The plan owns `entries`; free it with `deinit`.
pub const SchedulePlan = struct {
    allocator: std.mem.Allocator,
    /// Frame order: reserved stage ids and automatic custom schedule ids. Every id is run in this order.
    entries: []const ScheduleId,
    /// Index of the first fixed-domain entry. `pre` is `entries[0..fixed_start]`.
    fixed_start: usize,
    /// One past the last fixed-domain entry.
    fixed_end: usize,

    /// Frees `entries`. The plan must not be used afterwards.
    pub fn deinit(self: *SchedulePlan) void {
        self.allocator.free(self.entries);
    }

    /// Frame entries that run once per frame before the fixed loop.
    pub fn pre(self: *const SchedulePlan) []const ScheduleId {
        return self.entries[0..self.fixed_start];
    }

    /// Fixed-domain entries that run once per fixed tick, in order.
    pub fn fixed(self: *const SchedulePlan) []const ScheduleId {
        return self.entries[self.fixed_start..self.fixed_end];
    }

    /// Frame entries that run once per frame after the fixed loop.
    pub fn post(self: *const SchedulePlan) []const ScheduleId {
        return self.entries[self.fixed_end..];
    }
};

/// A node of the sort: a pipeline chain entry or an automatic custom schedule.
const Node = struct {
    id: ScheduleId,
    domain: ScheduleDomain,
};

/// Compiles the frame plan of `registry`. On error, `issue` receives the schedule that caused it when one
/// can be named, so a caller can report it. The result uses `allocator` and must be freed with `deinit`.
pub fn compile(
    allocator: std.mem.Allocator,
    registry: *const registry_mod.ScheduleRegistry,
    issue: *?ScheduleId,
) PlanError!SchedulePlan {
    issue.* = null;
    const chain = registry.chain;

    // Chain nodes first, in pipeline order, then automatic custom schedules in registration order.
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(allocator);
    for (chain) |node| try nodes.append(allocator, .{ .id = node.id, .domain = node.domain });
    for (registry.records.items) |record| {
        if (record.execution != .automatic) continue;
        try nodes.append(allocator, .{ .id = record.id, .domain = record.domain });
    }
    const n = nodes.items.len;

    const successors = try allocator.alloc(std.ArrayList(usize), n);
    defer {
        for (successors) |*list| list.deinit(allocator);
        allocator.free(successors);
    }
    for (successors) |*list| list.* = .empty;
    const indegree = try allocator.alloc(usize, n);
    defer allocator.free(indegree);
    @memset(indegree, 0);
    const placed = try allocator.alloc(bool, n);
    defer allocator.free(placed);
    @memset(placed, false);

    // The default pipeline orders its consecutive nodes.
    if (chain.len > 1) {
        for (0..chain.len - 1) |i| try addOrder(allocator, successors, indegree, i, i + 1);
    }
    for (registry.edges.items) |edge| {
        const from = indexOfNode(nodes.items, edge.before) orelse return error.InvalidScheduleEdge;
        const to = indexOfNode(nodes.items, edge.after) orelse return error.InvalidScheduleEdge;
        try addOrder(allocator, successors, indegree, from, to);
        placed[from] = true;
        placed[to] = true;
    }
    for (chain.len..n) |i| {
        if (!placed[i]) {
            issue.* = nodes.items[i].id;
            return error.UnplacedSchedule;
        }
    }

    // Kahn's algorithm with a block-aware tie-break. Before the fixed block starts, ready frame nodes go
    // first, so they land before it. Once the block has started, ready fixed nodes go first, so the block
    // stays together. Otherwise the lowest pipeline index wins.
    const visited = try allocator.alloc(bool, n);
    defer allocator.free(visited);
    @memset(visited, false);
    const order = try allocator.alloc(usize, n);
    defer allocator.free(order);
    var block_started = false;
    for (0..n) |position| {
        var picked: ?usize = null;
        if (block_started) picked = firstReady(nodes.items, visited, indegree, .fixed);
        if (picked == null) picked = firstReady(nodes.items, visited, indegree, .frame);
        if (picked == null) picked = firstReady(nodes.items, visited, indegree, .fixed);
        const node = picked orelse {
            issue.* = nodes.items[0].id;
            return error.ScheduleOrderCycle;
        };
        visited[node] = true;
        order[position] = node;
        if (nodes.items[node].domain == .fixed) block_started = true;
        for (successors[node].items) |next| indegree[next] -= 1;
    }

    // The fixed block is the span from the first to the last fixed-domain node. Nothing else may sit inside it.
    var first_fixed: ?usize = null;
    var last_fixed: usize = 0;
    for (order, 0..) |node, position| {
        if (nodes.items[node].domain != .fixed) continue;
        if (first_fixed == null) first_fixed = position;
        last_fixed = position;
    }
    const start = first_fixed orelse {
        issue.* = nodes.items[1].id;
        return error.FixedDomainNotContiguous;
    };
    for (order[start .. last_fixed + 1]) |node| {
        if (nodes.items[node].domain == .fixed) continue;
        // Blame the last fixed-domain entry: it is the schedule placed away from the block's frame neighbours.
        issue.* = nodes.items[order[last_fixed]].id;
        return error.FixedDomainNotContiguous;
    }

    const entries = try allocator.alloc(ScheduleId, n);
    errdefer allocator.free(entries);
    for (order, 0..) |node, position| entries[position] = nodes.items[node].id;
    return .{
        .allocator = allocator,
        .entries = entries,
        .fixed_start = start,
        .fixed_end = last_fixed + 1,
    };
}

/// Adds the ordering `from -> to` once, updating the in-degree of `to`.
fn addOrder(allocator: std.mem.Allocator, successors: []std.ArrayList(usize), indegree: []usize, from: usize, to: usize) !void {
    for (successors[from].items) |existing| {
        if (existing == to) return;
    }
    try successors[from].append(allocator, to);
    indegree[to] += 1;
}

/// Lowest-index node that is unvisited, has no pending predecessor and has the requested domain.
fn firstReady(nodes: []const Node, visited: []const bool, indegree: []const usize, domain: ScheduleDomain) ?usize {
    for (nodes, 0..) |node, index| {
        if (!visited[index] and indegree[index] == 0 and node.domain == domain) return index;
    }
    return null;
}

/// Index of `id` among `nodes`, or null when it is not there.
fn indexOfNode(nodes: []const Node, id: ScheduleId) ?usize {
    for (nodes, 0..) |node, index| {
        if (node.id.eql(id)) return index;
    }
    return null;
}

const testing = std.testing;

/// Frame pipeline used by the tests: `pre`, `fixed`, `update`, `post`, `render`, like the scheduler.
const test_chain = [_]registry_mod.ChainNode{
    .{ .id = registry_mod.ScheduleId.reserved(1), .domain = .frame },
    .{ .id = registry_mod.ScheduleId.reserved(2), .domain = .fixed },
    .{ .id = registry_mod.ScheduleId.reserved(3), .domain = .frame },
    .{ .id = registry_mod.ScheduleId.reserved(4), .domain = .frame },
    .{ .id = registry_mod.ScheduleId.reserved(5), .domain = .frame },
};

test "default pipeline compiles to pre, one fixed entry and post" {
    var registry = registry_mod.ScheduleRegistry.init(testing.allocator, &test_chain);
    defer registry.deinit();
    var issue: ?ScheduleId = null;
    var plan = try compile(testing.allocator, &registry, &issue);
    defer plan.deinit();
    try testing.expectEqual(@as(usize, 1), plan.pre().len);
    try testing.expectEqual(@as(usize, 1), plan.fixed().len);
    try testing.expectEqual(@as(usize, 3), plan.post().len);
    try testing.expect(plan.fixed()[0].eql(test_chain[1].id));
    try testing.expect(plan.post()[2].eql(test_chain[4].id));
}

test "automatic schedules are placed by edges and manual schedules never appear" {
    var registry = registry_mod.ScheduleRegistry.init(testing.allocator, &test_chain);
    defer registry.deinit();
    const late = try registry.register(.{ .name = "late", .execution = .automatic }, 0);
    const early = try registry.register(.{ .name = "early", .execution = .automatic }, 0);
    _ = try registry.register(.{ .name = "manual" }, 0);
    try registry.addEdge(0, test_chain[3].id, late);
    try registry.addEdge(0, early, test_chain[0].id);
    var issue: ?ScheduleId = null;
    var plan = try compile(testing.allocator, &registry, &issue);
    defer plan.deinit();
    // early -> pre -> fixed -> update -> post -> render, then late (after post). The manual schedule is absent.
    try testing.expectEqual(@as(usize, 7), plan.entries.len);
    try testing.expect(plan.pre()[0].eql(early));
    try testing.expectEqual(@as(usize, 2), plan.pre().len);
    try testing.expectEqual(@as(usize, 1), plan.fixed().len);
    try testing.expectEqual(@as(usize, 4), plan.post().len);
    try testing.expect(plan.post()[3].eql(late));
    try testing.expect(issue == null);
}

test "a fixed-domain schedule after the frame stages is reported as non-contiguous" {
    var registry = registry_mod.ScheduleRegistry.init(testing.allocator, &test_chain);
    defer registry.deinit();
    const fixed_late = try registry.register(.{ .name = "fixed.late", .execution = .automatic, .domain = .fixed }, 0);
    try registry.addEdge(0, test_chain[3].id, fixed_late);
    var issue: ?ScheduleId = null;
    try testing.expectError(error.FixedDomainNotContiguous, compile(testing.allocator, &registry, &issue));
    try testing.expect(issue.?.eql(fixed_late));
}

test "an automatic schedule without any edge is reported as unplaced" {
    var registry = registry_mod.ScheduleRegistry.init(testing.allocator, &test_chain);
    defer registry.deinit();
    const loose = try registry.register(.{ .name = "loose", .execution = .automatic }, 0);
    var issue: ?ScheduleId = null;
    try testing.expectError(error.UnplacedSchedule, compile(testing.allocator, &registry, &issue));
    try testing.expect(issue.?.eql(loose));
}

test "a fixed-domain schedule placed before the fixed stage joins the fixed block" {
    var registry = registry_mod.ScheduleRegistry.init(testing.allocator, &test_chain);
    defer registry.deinit();
    const sub_step = try registry.register(.{ .name = "sub.step", .execution = .automatic, .domain = .fixed }, 0);
    try registry.addEdge(0, sub_step, test_chain[1].id);
    var issue: ?ScheduleId = null;
    var plan = try compile(testing.allocator, &registry, &issue);
    defer plan.deinit();
    try testing.expectEqual(@as(usize, 2), plan.fixed().len);
    try testing.expect(plan.fixed()[0].eql(sub_step));
    try testing.expect(plan.fixed()[1].eql(test_chain[1].id));
}
