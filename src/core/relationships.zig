//! Typed, directed entity relationships with forward and reverse indexes.
//!
//! Each `RelationshipSet(Relation)` owns one relationship kind. A set can attach to a World to
//! remove edges automatically on despawn. The World must outlive an attached set.

const std = @import("std");
const world_mod = @import("world.zig");
const EntityHandle = world_mod.EntityHandle;

/// Creates a relationship set with compile-time identity `Relation`.
///
/// Edges are directed and unique by `(source, target)`. Iteration order follows the internal dense
/// edge order, which is deterministic for the same sequence of operations. Structural changes
/// invalidate active iterators. Failed `connect` calls leave the logical graph unchanged.
pub fn RelationshipSet(comptime Relation: type) type {
    return struct {
        const Self = @This();

        /// One directed relationship edge.
        pub const Edge = struct {
            source: EntityHandle,
            target: EntityHandle,
            source_position: u32,
            target_position: u32,
        };

        const Index = struct {
            entries: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(u32)) = .empty,

            const PreparedBucket = union(enum) {
                existing: *std.ArrayListUnmanaged(u32),
                fresh: std.ArrayListUnmanaged(u32),

                fn deinit(self: *PreparedBucket, allocator: std.mem.Allocator) void {
                    switch (self.*) {
                        .existing => {},
                        .fresh => |*indices| indices.deinit(allocator),
                    }
                }
            };

            fn prepare(self: *Index, allocator: std.mem.Allocator, entity: EntityHandle, extra: usize) !PreparedBucket {
                if (self.entries.getPtr(entity.toU64())) |indices| {
                    try indices.ensureUnusedCapacity(allocator, extra);
                    return .{ .existing = indices };
                } else {
                    try self.entries.ensureUnusedCapacity(allocator, 1);
                    var indices: std.ArrayListUnmanaged(u32) = .empty;
                    errdefer indices.deinit(allocator);
                    try indices.ensureUnusedCapacity(allocator, extra);
                    return .{ .fresh = indices };
                }
            }

            fn commitAssumeCapacity(self: *Index, entity: EntityHandle, prepared: *PreparedBucket) *std.ArrayListUnmanaged(u32) {
                const key = entity.toU64();
                switch (prepared.*) {
                    .existing => |indices| return indices,
                    .fresh => |*indices| {
                        self.entries.putAssumeCapacity(key, indices.*);
                        indices.* = .empty;
                    },
                }
                return self.entries.getPtr(key).?;
            }

            fn removeIndexAt(self: *Index, entity: EntityHandle, position: u32) ?u32 {
                const indices = self.entries.getPtr(entity.toU64()).?;
                const slot: usize = position;
                std.debug.assert(slot < indices.items.len);
                const moved = if (slot + 1 < indices.items.len) indices.items[indices.items.len - 1] else null;
                _ = indices.swapRemove(slot);
                return moved;
            }

            fn removeEmpty(self: *Index, allocator: std.mem.Allocator, entity: EntityHandle) void {
                const key = entity.toU64();
                const indices = self.entries.getPtr(key).?;
                if (indices.items.len != 0) return;
                indices.deinit(allocator);
                _ = self.entries.remove(key);
            }

            fn deinit(self: *Index, allocator: std.mem.Allocator) void {
                var values = self.entries.valueIterator();
                while (values.next()) |indices| indices.deinit(allocator);
                self.entries.deinit(allocator);
            }
        };

        /// Iterates related entities from either the forward or reverse index.
        pub const Iterator = struct {
            set: *const Self,
            entity: EntityHandle,
            reverse: bool,
            cursor: usize = 0,

            /// Returns the next target, or source when iterating incoming edges.
            pub fn next(self: *Iterator) ?EntityHandle {
                const index = if (self.reverse) &self.set.incoming else &self.set.outgoing;
                const indices = index.entries.get(self.entity.toU64()) orelse return null;
                if (self.cursor >= indices.items.len) return null;
                const edge_index = indices.items[self.cursor];
                self.cursor += 1;
                const edge = self.set.edges.items[edge_index];
                return if (self.reverse) edge.source else edge.target;
            }
        };

        /// Relationship type represented by this set.
        pub const relationship_type = Relation;

        allocator: std.mem.Allocator,
        edges: std.ArrayListUnmanaged(Edge) = .empty,
        outgoing: Index = .{},
        incoming: Index = .{},
        attached_world: ?*world_mod.World = null,
        despawn_observer_id: ?world_mod.World.DespawnObserverId = null,

        /// Initializes an empty relationship set.
        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        /// Releases edges and both indexes. The allocator must outlive the set.
        pub fn deinit(self: *Self) void {
            self.detach();
            self.edges.deinit(self.allocator);
            self.outgoing.deinit(self.allocator);
            self.incoming.deinit(self.allocator);
        }

        /// Attaches this set to one World so entity despawns automatically remove its edges.
        /// The World must outlive this set; each set may be attached to at most one World.
        pub fn attach(self: *Self, world: *world_mod.World) !void {
            if (self.attached_world != null) return error.RelationshipSetAlreadyAttached;
            for (self.edges.items) |edge| {
                if (!world.isAlive(edge.source) or !world.isAlive(edge.target)) return error.InvalidEntity;
            }
            const observer_id = try world.addDespawnObserver(onEntityDespawn, @ptrCast(self));
            self.attached_world = world;
            self.despawn_observer_id = observer_id;
        }

        /// Removes the World callback while preserving the current relationship edges.
        pub fn detach(self: *Self) void {
            const world = self.attached_world orelse return;
            const observer_id = self.despawn_observer_id.?;
            _ = world.removeDespawnObserver(observer_id);
            self.attached_world = null;
            self.despawn_observer_id = null;
        }

        /// Number of currently stored edges.
        pub fn count(self: *const Self) usize {
            return self.edges.items.len;
        }

        /// Returns whether the directed edge exists.
        pub fn contains(self: *const Self, source: EntityHandle, target: EntityHandle) bool {
            const indices = self.outgoing.entries.get(source.toU64()) orelse return false;
            for (indices.items) |index| {
                const edge = self.edges.items[index];
                if (edge.target.toU64() == target.toU64()) return true;
            }
            return false;
        }

        /// Adds a directed edge. Returns false when it already exists.
        ///
        /// Returns `error.InvalidEntity` for an invalid handle and `error.RelationshipCapacityExceeded`
        /// if the compact index cannot represent another edge.
        pub fn connect(self: *Self, source: EntityHandle, target: EntityHandle) !bool {
            if (!source.isValid() or !target.isValid()) return error.InvalidEntity;
            if (self.attached_world) |world| {
                if (!world.isAlive(source) or !world.isAlive(target)) return error.InvalidEntity;
            }
            if (self.contains(source, target)) return false;
            if (self.edges.items.len > std.math.maxInt(u32)) return error.RelationshipCapacityExceeded;

            // Reserve every fallible allocation before changing the logical graph.
            try self.edges.ensureUnusedCapacity(self.allocator, 1);
            var outgoing_bucket = try self.outgoing.prepare(self.allocator, source, 1);
            defer outgoing_bucket.deinit(self.allocator);
            var incoming_bucket = try self.incoming.prepare(self.allocator, target, 1);
            defer incoming_bucket.deinit(self.allocator);

            const edge_index: u32 = @intCast(self.edges.items.len);
            const source_indices = self.outgoing.commitAssumeCapacity(source, &outgoing_bucket);
            const target_indices = self.incoming.commitAssumeCapacity(target, &incoming_bucket);
            const source_position: u32 = @intCast(source_indices.items.len);
            const target_position: u32 = @intCast(target_indices.items.len);
            self.edges.appendAssumeCapacity(.{
                .source = source,
                .target = target,
                .source_position = source_position,
                .target_position = target_position,
            });
            source_indices.appendAssumeCapacity(edge_index);
            target_indices.appendAssumeCapacity(edge_index);
            return true;
        }

        /// Removes a directed edge, returning whether it was present.
        pub fn disconnect(self: *Self, source: EntityHandle, target: EntityHandle) bool {
            const indices = self.outgoing.entries.get(source.toU64()) orelse return false;
            var edge_index: ?u32 = null;
            for (indices.items) |index| {
                if (self.edges.items[index].target.toU64() == target.toU64()) {
                    edge_index = index;
                    break;
                }
            }
            if (edge_index) |index| {
                self.removeAt(index);
                return true;
            }
            return false;
        }

        /// Removes every incoming and outgoing edge for an entity without allocation.
        pub fn removeEntity(self: *Self, entity: EntityHandle) usize {
            var removed: usize = 0;
            while (self.outgoing.entries.get(entity.toU64())) |indices| {
                if (indices.items.len == 0) break;
                self.removeAt(indices.items[0]);
                removed += 1;
            }
            while (self.incoming.entries.get(entity.toU64())) |indices| {
                if (indices.items.len == 0) break;
                self.removeAt(indices.items[0]);
                removed += 1;
            }
            return removed;
        }

        /// Iterates targets of edges that start at `source`.
        pub fn relatedTo(self: *const Self, source: EntityHandle) Iterator {
            return .{ .set = self, .entity = source, .reverse = false };
        }

        /// Iterates sources of edges that end at `target`.
        pub fn relatedFrom(self: *const Self, target: EntityHandle) Iterator {
            return .{ .set = self, .entity = target, .reverse = true };
        }

        fn findEdgeIndex(self: *const Self, source: EntityHandle, target: EntityHandle) ?u32 {
            const indices = self.outgoing.entries.get(source.toU64()) orelse return null;
            for (indices.items) |index| {
                const edge = self.edges.items[index];
                if (edge.target.toU64() == target.toU64()) return index;
            }
            return null;
        }

        fn onEntityDespawn(user_data: ?*anyopaque, entity: EntityHandle) void {
            const self: *Self = @ptrCast(@alignCast(user_data.?));
            _ = self.removeEntity(entity);
        }

        fn removeAt(self: *Self, edge_index: u32) void {
            const removed_edge = self.edges.items[edge_index];
            const last_index: u32 = @intCast(self.edges.items.len - 1);
            if (self.outgoing.removeIndexAt(removed_edge.source, removed_edge.source_position)) |moved_index| {
                self.edges.items[moved_index].source_position = removed_edge.source_position;
            }
            if (self.incoming.removeIndexAt(removed_edge.target, removed_edge.target_position)) |moved_index| {
                self.edges.items[moved_index].target_position = removed_edge.target_position;
            }

            if (edge_index != last_index) {
                const moved = self.edges.items[last_index];
                self.edges.items[edge_index] = moved;
                self.outgoing.entries.getPtr(moved.source.toU64()).?.items[moved.source_position] = edge_index;
                self.incoming.entries.getPtr(moved.target.toU64()).?.items[moved.target_position] = edge_index;
            }
            _ = self.edges.pop();
            self.outgoing.removeEmpty(self.allocator, removed_edge.source);
            self.incoming.removeEmpty(self.allocator, removed_edge.target);
        }
    };
}
