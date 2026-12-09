//! Custom schedule identity and registry (`core/schedule/registry`).
//!
//! Every schedule has a `ScheduleId` that is stable for the life of the process. The seven `Stage` values
//! are reserved ids (`generation` 0), so `Stage` keeps its meaning and its size. A custom schedule gets a
//! key derived from a hash of its qualified name with the top key bit set, so it never equals a reserved
//! key. A registration generation makes the id of a removed schedule stale, even when the same name is
//! registered again. Two live names that hash to the same key are rejected with `error.ScheduleIdCollision`.
//!
//! The registry also stores ordering edges between schedules. An edge `before -> after` makes `before` run
//! first in the frame plan (`schedule/plan.zig`). An edge may connect an automatic custom schedule with
//! another automatic custom schedule or with a frame stage of the default pipeline. Edges between two stages
//! are rejected, because the default pipeline already fixes their order. An edge that would close a cycle is
//! rejected, so a rejected edge leaves the registry unchanged.
//!
//! The registry stores metadata only. Systems and the per-schedule execution state live in the scheduler, and
//! `ScheduleRegistry.records[i]` always pairs with the scheduler's lane `i`.

const std = @import("std");

/// Key bit that separates custom schedule keys from the reserved stage keys.
const custom_key_bit: u32 = 0x8000_0000;

/// Seed for the qualified-name hash. Changing it changes every custom key, so it is fixed.
const key_seed: u64 = 0x7a656e6779736368;

/// Stable in-process identifier of one schedule. Copy it freely and compare with `eql`.
pub const ScheduleId = struct {
    /// Reserved stage key (`1..Stage.count`), or a name hash with the top bit set for a custom schedule.
    /// Key 0 never names a schedule.
    key: u32,
    /// Registration generation of a custom schedule. Always 0 for reserved stage ids.
    generation: u32,

    /// An id that names no schedule.
    pub const invalid: ScheduleId = .{ .key = 0, .generation = 0 };

    /// Returns the reserved id of the stage at 0-based index `stage_index` (the `Stage` enum value).
    pub fn reserved(stage_index: usize) ScheduleId {
        return .{ .key = @intCast(stage_index + 1), .generation = 0 };
    }

    /// Returns whether this id names one of the reserved stages. Such ids are never registry records.
    pub fn isReserved(self: ScheduleId) bool {
        return self.key != 0 and self.key < custom_key_bit;
    }

    /// Returns whether two ids name the same registration. A stale id differs from a live one by generation.
    pub fn eql(a: ScheduleId, b: ScheduleId) bool {
        return a.key == b.key and a.generation == b.generation;
    }
};

/// Derives the key of a custom schedule from its qualified name. Equal names always give equal keys.
pub fn keyFor(name: []const u8) u32 {
    return @as(u32, @truncate(std.hash.Wyhash.hash(key_seed, name))) | custom_key_bit;
}

/// How a custom schedule is driven. `manual` schedules run only through `App.runSchedule`. `automatic`
/// schedules are placed in the frame plan with edges and run from `App.tick` or `App.tickFixed`.
pub const ScheduleExecution = enum { manual, automatic };

/// Timing domain of an automatic schedule. A `frame` schedule runs once per frame. A `fixed` schedule runs
/// once per fixed tick, inside the accumulator loop of `App.tick`.
pub const ScheduleDomain = enum { frame, fixed };

/// Registration request for a custom schedule. A `manual` schedule must keep the default `frame` domain.
pub const ScheduleDescriptor = struct {
    /// Qualified name, unique among live schedules of one `App`. Use dotted names, for example
    /// `network.prediction`. The name must not equal a `Stage` name.
    name: []const u8,
    execution: ScheduleExecution = .manual,
    domain: ScheduleDomain = .frame,
};

/// Registry entry of one live custom schedule. `name` is owned by the registry and freed on removal.
pub const ScheduleRecord = struct {
    id: ScheduleId,
    name: []u8,
    /// Registrant; 0 for schedules registered by the application itself.
    owner_id: u64,
    execution: ScheduleExecution,
    domain: ScheduleDomain,
};

/// Ordering edge: `before` runs before `after` in the frame plan. `owner_id` is the registrant (0 = application).
pub const Edge = struct {
    owner_id: u64,
    before: ScheduleId,
    after: ScheduleId,
};

/// A frame pipeline node that edges may name, in default pipeline order. Consecutive nodes are ordered.
pub const ChainNode = struct {
    id: ScheduleId,
    domain: ScheduleDomain,
};

/// Errors returned by registry operations.
pub const RegistryError = error{
    InvalidScheduleName,
    InvalidScheduleDescriptor,
    DuplicateSchedule,
    ScheduleIdCollision,
    UnknownSchedule,
    StaleScheduleId,
    ScheduleInUse,
    InvalidScheduleEdge,
    DuplicateScheduleEdge,
    UnknownScheduleEdge,
    ScheduleOrderCycle,
    OutOfMemory,
};

/// Live custom schedules, their owners, and the ordering edges between them. Owns every name it stores.
pub const ScheduleRegistry = struct {
    allocator: std.mem.Allocator,
    /// Live custom schedules in registration order. `records[i]` pairs with the scheduler lane `i`.
    records: std.ArrayList(ScheduleRecord) = .empty,
    /// Ordering edges in insertion order. Edges are not deduplicated across owners; a duplicate pair is rejected.
    edges: std.ArrayList(Edge) = .empty,
    /// Pipeline nodes that edges may name, in order. The chain itself orders its consecutive nodes.
    chain: []const ChainNode,
    next_generation: u32 = 1,
    /// Advances on every change to a schedule or an edge. A compiled plan is valid only for the revision it saw.
    revision: u64 = 0,

    /// Creates an empty registry. `chain` must outlive the registry; the scheduler passes a constant array.
    pub fn init(allocator: std.mem.Allocator, chain: []const ChainNode) ScheduleRegistry {
        return .{ .allocator = allocator, .chain = chain };
    }

    /// Frees every record name, the records and the edges.
    pub fn deinit(self: *ScheduleRegistry) void {
        for (self.records.items) |record| self.allocator.free(record.name);
        self.records.deinit(self.allocator);
        self.edges.deinit(self.allocator);
    }

    /// Returns a deep copy: names and lists are duplicated, so the copy outlives changes to `self`.
    pub fn clone(self: *const ScheduleRegistry) RegistryError!ScheduleRegistry {
        var copy = ScheduleRegistry.init(self.allocator, self.chain);
        errdefer copy.deinit();
        try copy.records.ensureTotalCapacity(self.allocator, self.records.items.len);
        for (self.records.items) |record| {
            var duplicate = record;
            duplicate.name = try self.allocator.dupe(u8, record.name);
            copy.records.appendAssumeCapacity(duplicate);
        }
        try copy.edges.appendSlice(self.allocator, self.edges.items);
        copy.next_generation = self.next_generation;
        copy.revision = self.revision;
        return copy;
    }

    /// Returns the record index of the live schedule `id`. Fails with `UnknownSchedule` for reserved ids and
    /// unregistered keys, and with `StaleScheduleId` when the key is registered under a newer generation.
    pub fn indexOf(self: *const ScheduleRegistry, id: ScheduleId) RegistryError!usize {
        if (id.isReserved()) return error.UnknownSchedule;
        for (self.records.items, 0..) |record, index| {
            if (record.id.key != id.key) continue;
            if (record.id.generation == id.generation) return index;
            return error.StaleScheduleId;
        }
        return error.UnknownSchedule;
    }

    /// Returns the live record of `id`, or null when `id` is reserved, unknown or stale.
    pub fn find(self: *const ScheduleRegistry, id: ScheduleId) ?*const ScheduleRecord {
        const index = self.indexOf(id) catch return null;
        return &self.records.items[index];
    }

    /// Registers `desc` for `owner_id` and returns its new id. Fails with `DuplicateSchedule` when the name is
    /// live, with `ScheduleIdCollision` when another live name has the same key, and with
    /// `InvalidScheduleDescriptor` for an empty name or a fixed-domain manual schedule.
    pub fn register(self: *ScheduleRegistry, desc: ScheduleDescriptor, owner_id: u64) RegistryError!ScheduleId {
        return self.insertWithKey(desc, owner_id, keyFor(desc.name));
    }

    /// Registration with an explicit key. `register` uses it with the name hash; unit tests use it to force a
    /// collision, which two names of a real hash would almost never produce.
    fn insertWithKey(self: *ScheduleRegistry, desc: ScheduleDescriptor, owner_id: u64, key: u32) RegistryError!ScheduleId {
        if (desc.name.len == 0) return error.InvalidScheduleName;
        if (desc.execution == .manual and desc.domain != .frame) return error.InvalidScheduleDescriptor;
        for (self.records.items) |record| {
            if (record.id.key != key) continue;
            if (std.mem.eql(u8, record.name, desc.name)) return error.DuplicateSchedule;
            return error.ScheduleIdCollision;
        }
        const name = try self.allocator.dupe(u8, desc.name);
        errdefer self.allocator.free(name);
        const id: ScheduleId = .{ .key = key, .generation = self.next_generation };
        try self.records.append(self.allocator, .{
            .id = id,
            .name = name,
            .owner_id = owner_id,
            .execution = desc.execution,
            .domain = desc.domain,
        });
        self.next_generation = if (self.next_generation == std.math.maxInt(u32)) 1 else self.next_generation + 1;
        self.revision +%= 1;
        return id;
    }

    /// Returns whether any edge names `id` as either endpoint.
    pub fn isReferenced(self: *const ScheduleRegistry, id: ScheduleId) bool {
        for (self.edges.items) |edge| {
            if (edge.before.eql(id) or edge.after.eql(id)) return true;
        }
        return false;
    }

    /// Removes the record at `index` and frees its name. The caller must have dropped every edge that names it,
    /// and must free the lane at the same index.
    pub fn removeAt(self: *ScheduleRegistry, index: usize) void {
        const record = self.records.orderedRemove(index);
        self.allocator.free(record.name);
        self.revision +%= 1;
    }

    /// Adds the edge `before -> after` for `owner_id`. Both endpoints must be automatic custom schedules or
    /// frame pipeline nodes, and at least one must be a custom schedule. Fails with `ScheduleOrderCycle` when
    /// `after` already reaches `before`, and with `DuplicateScheduleEdge` for an existing pair.
    pub fn addEdge(self: *ScheduleRegistry, owner_id: u64, before: ScheduleId, after: ScheduleId) RegistryError!void {
        if (before.eql(after)) return error.InvalidScheduleEdge;
        const before_custom = try self.edgeEndpoint(before);
        const after_custom = try self.edgeEndpoint(after);
        if (!before_custom and !after_custom) return error.InvalidScheduleEdge;
        for (self.edges.items) |edge| {
            if (edge.before.eql(before) and edge.after.eql(after)) return error.DuplicateScheduleEdge;
        }
        if (try self.reaches(after, before)) return error.ScheduleOrderCycle;
        try self.edges.append(self.allocator, .{ .owner_id = owner_id, .before = before, .after = after });
        self.revision +%= 1;
    }

    /// Removes the edge `before -> after`. Fails with `UnknownScheduleEdge` when no such edge exists.
    pub fn removeEdge(self: *ScheduleRegistry, before: ScheduleId, after: ScheduleId) RegistryError!void {
        for (self.edges.items, 0..) |edge, index| {
            if (!edge.before.eql(before) or !edge.after.eql(after)) continue;
            _ = self.edges.orderedRemove(index);
            self.revision +%= 1;
            return;
        }
        return error.UnknownScheduleEdge;
    }

    /// Removes every edge registered by `owner_id` and returns how many were removed. Owner 0 removes nothing.
    pub fn removeEdgesByOwner(self: *ScheduleRegistry, owner_id: u64) usize {
        if (owner_id == 0) return 0;
        var removed: usize = 0;
        var index = self.edges.items.len;
        while (index > 0) {
            index -= 1;
            if (self.edges.items[index].owner_id != owner_id) continue;
            _ = self.edges.orderedRemove(index);
            removed += 1;
        }
        if (removed > 0) self.revision +%= 1;
        return removed;
    }

    /// Drops every edge that names `id`, whatever its owner, and returns how many were dropped.
    pub fn dropEdgesReferencing(self: *ScheduleRegistry, id: ScheduleId) usize {
        var removed: usize = 0;
        var index = self.edges.items.len;
        while (index > 0) {
            index -= 1;
            const edge = self.edges.items[index];
            if (!edge.before.eql(id) and !edge.after.eql(id)) continue;
            _ = self.edges.orderedRemove(index);
            removed += 1;
        }
        if (removed > 0) self.revision +%= 1;
        return removed;
    }

    /// Checks that `id` may be an edge endpoint and returns whether it is a custom schedule.
    fn edgeEndpoint(self: *const ScheduleRegistry, id: ScheduleId) RegistryError!bool {
        if (id.isReserved()) {
            for (self.chain) |node| {
                if (node.id.eql(id)) return false;
            }
            return error.InvalidScheduleEdge;
        }
        const index = try self.indexOf(id);
        if (self.records.items[index].execution != .automatic) return error.InvalidScheduleEdge;
        return true;
    }

    /// Returns whether `to` is reachable from `from` over the edges and the pipeline chain.
    fn reaches(self: *const ScheduleRegistry, from: ScheduleId, to: ScheduleId) RegistryError!bool {
        var seen: std.ArrayList(ScheduleId) = .empty;
        defer seen.deinit(self.allocator);
        var pending: std.ArrayList(ScheduleId) = .empty;
        defer pending.deinit(self.allocator);
        try pending.append(self.allocator, from);
        while (pending.pop()) |node| {
            if (node.eql(to)) return true;
            var already = false;
            for (seen.items) |visited| {
                if (visited.eql(node)) {
                    already = true;
                    break;
                }
            }
            if (already) continue;
            try seen.append(self.allocator, node);
            for (self.edges.items) |edge| {
                if (edge.before.eql(node)) try pending.append(self.allocator, edge.after);
            }
            for (self.chain, 0..) |chain_node, index| {
                if (!chain_node.id.eql(node)) continue;
                if (index + 1 < self.chain.len) try pending.append(self.allocator, self.chain[index + 1].id);
            }
        }
        return false;
    }
};

test "reserved ids never collide with custom keys and stay stable" {
    const stage_zero = ScheduleId.reserved(0);
    try std.testing.expect(stage_zero.isReserved());
    try std.testing.expectEqual(@as(u32, 1), stage_zero.key);
    const custom_key = keyFor("network.prediction");
    try std.testing.expect(custom_key & custom_key_bit != 0);
    try std.testing.expect(!(ScheduleId{ .key = custom_key, .generation = 1 }).isReserved());
    try std.testing.expect(!ScheduleId.invalid.isReserved());
    try std.testing.expectEqual(keyFor("a.b"), keyFor("a.b"));
}

test "register rejects empty names, duplicates and manual fixed-domain descriptors" {
    var registry = ScheduleRegistry.init(std.testing.allocator, &.{});
    defer registry.deinit();
    try std.testing.expectError(error.InvalidScheduleName, registry.register(.{ .name = "" }, 0));
    try std.testing.expectError(error.InvalidScheduleDescriptor, registry.register(.{ .name = "m", .domain = .fixed }, 0));
    const first = try registry.register(.{ .name = "net.predict" }, 7);
    try std.testing.expectError(error.DuplicateSchedule, registry.register(.{ .name = "net.predict" }, 7));
    const record = registry.find(first).?;
    try std.testing.expectEqualStrings("net.predict", record.name);
    try std.testing.expectEqual(@as(u64, 7), record.owner_id);
}

test "a forced key collision between two live names is rejected" {
    var registry = ScheduleRegistry.init(std.testing.allocator, &.{});
    defer registry.deinit();
    _ = try registry.insertWithKey(.{ .name = "first" }, 0, custom_key_bit | 42);
    try std.testing.expectError(error.ScheduleIdCollision, registry.insertWithKey(.{ .name = "second" }, 0, custom_key_bit | 42));
    try std.testing.expectEqual(@as(usize, 1), registry.records.items.len);
}

test "ids of removed schedules are stale even when the name is registered again" {
    var registry = ScheduleRegistry.init(std.testing.allocator, &.{});
    defer registry.deinit();
    const old = try registry.register(.{ .name = "tmp.sched" }, 0);
    _ = try registry.indexOf(old);
    registry.removeAt(try registry.indexOf(old));
    try std.testing.expectError(error.UnknownSchedule, registry.indexOf(old));
    const fresh = try registry.register(.{ .name = "tmp.sched" }, 0);
    try std.testing.expectEqual(old.key, fresh.key);
    try std.testing.expect(!old.eql(fresh));
    try std.testing.expectError(error.StaleScheduleId, registry.indexOf(old));
    try std.testing.expect(registry.find(old) == null);
    _ = try registry.indexOf(fresh);
}

test "edges reject stage-to-stage, manual endpoints, duplicates and cycles without changing state" {
    const stage_chain = [_]ChainNode{
        .{ .id = ScheduleId.reserved(1), .domain = .frame },
        .{ .id = ScheduleId.reserved(2), .domain = .fixed },
        .{ .id = ScheduleId.reserved(3), .domain = .frame },
    };
    var registry = ScheduleRegistry.init(std.testing.allocator, &stage_chain);
    defer registry.deinit();
    const auto_a = try registry.register(.{ .name = "a", .execution = .automatic }, 0);
    const auto_b = try registry.register(.{ .name = "b", .execution = .automatic }, 0);
    const manual = try registry.register(.{ .name = "m" }, 0);

    try std.testing.expectError(error.InvalidScheduleEdge, registry.addEdge(0, ScheduleId.reserved(1), ScheduleId.reserved(3)));
    try std.testing.expectError(error.InvalidScheduleEdge, registry.addEdge(0, manual, auto_a));
    try std.testing.expectError(error.InvalidScheduleEdge, registry.addEdge(0, auto_a, auto_a));
    try registry.addEdge(0, ScheduleId.reserved(1), auto_a);
    try std.testing.expectError(error.DuplicateScheduleEdge, registry.addEdge(0, ScheduleId.reserved(1), auto_a));
    try registry.addEdge(0, auto_a, auto_b);
    const revision_before = registry.revision;
    try std.testing.expectError(error.ScheduleOrderCycle, registry.addEdge(0, auto_b, auto_a));
    try registry.addEdge(0, auto_b, ScheduleId.reserved(3));
    // pre -> a -> b -> pre would loop through the chain, so the edge is refused and nothing changes.
    try std.testing.expectError(error.ScheduleOrderCycle, registry.addEdge(0, auto_b, ScheduleId.reserved(1)));
    try std.testing.expectEqual(@as(usize, 3), registry.edges.items.len);
    try std.testing.expect(registry.revision != revision_before);
}

test "removal is refused while an edge names the schedule and owner removal drops its edges" {
    const stage_chain = [_]ChainNode{.{ .id = ScheduleId.reserved(3), .domain = .frame }};
    var registry = ScheduleRegistry.init(std.testing.allocator, &stage_chain);
    defer registry.deinit();
    const owned = try registry.register(.{ .name = "owned", .execution = .automatic }, 9);
    const app_owned = try registry.register(.{ .name = "app", .execution = .automatic }, 0);
    try registry.addEdge(9, ScheduleId.reserved(3), owned);
    try registry.addEdge(0, owned, app_owned);
    try std.testing.expect(registry.isReferenced(owned));
    try std.testing.expectError(error.UnknownSchedule, registry.indexOf(ScheduleId.reserved(3)));
    try std.testing.expectEqual(@as(usize, 2), registry.dropEdgesReferencing(owned));
    try std.testing.expectEqual(@as(usize, 0), registry.edges.items.len);
    try std.testing.expect(!registry.isReferenced(owned));
    try std.testing.expectEqual(@as(usize, 0), registry.removeEdgesByOwner(0));
}

test "clone copies names and state so the copy outlives the original" {
    var registry = ScheduleRegistry.init(std.testing.allocator, &.{});
    defer registry.deinit();
    const id = try registry.register(.{ .name = "kept" }, 3);
    var copy = try registry.clone();
    defer copy.deinit();
    registry.removeAt(try registry.indexOf(id));
    try std.testing.expectEqualStrings("kept", copy.find(id).?.name);
    try std.testing.expectEqual(registry.next_generation, copy.next_generation);
}
