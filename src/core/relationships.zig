//! Typed, directed entity relationships with forward and reverse indexes.
//!
//! Each `RelationshipSet(Relation)` owns one relationship kind. A set can attach to a World to
//! remove edges automatically on despawn. The World must outlive an attached set.
//!
//! Visibility gates do not filter the relationship graph. `connect`, `contains`, the traversal
//! iterators, the cycle check and the clone planner see a hidden entity's edges exactly like a visible
//! entity's. A `VisibilityGate` only hides entities from ECS queries (`World.query`).
//!
//! ## Relation ids
//!
//! Every relation type has a stable id. `pub const relationship = .{ .id = "..." }` names it explicitly; without that
//! option the id is `@typeName(T)`. The id comes from the declaration alone, never from the order of registration, so
//! snapshots and saved data can name a relation across runs. An id is non-empty and at most `max_id_len` bytes.
//! A Registry refuses a second type with an id that is already registered (`error.DuplicateRelationshipId`), and an id
//! is free again once its owner unloads. The default follows the Zig type name, which changes when the type is moved or
//! renamed, so data that must outlive such a change needs an explicit id. The Registry keys types by their in-process
//! address, which is never persisted: the id is what identifies a relation outside the process.
//!
//! ## Target despawn policies
//!
//! `on_target_despawn` says what despawning a target does to the sources of its edges:
//!   - `.detach` (default): the edges are removed and each source is marked for `RelationshipSet.takeDetached`.
//!   - `.cascade`: each source is despawned too, transitively through every relation that cascades. No edge is left
//!     dangling, and a cycle of cascades is removed once. Sources are despawned before the target.
//!   - `.reject`: the despawn fails with `error.RelationshipTargetInUse` while the target has any source, and changes nothing.
//!
//! The policies apply to `World.despawn`. Terminal cleanup (`World.destroyEntities`) removes every entity, so it ignores them.
//! The plan of a despawn is computed before anything changes, so a refusal leaves the World unchanged. In a transactional
//! tick (`Registry.removals_frozen`) a despawn that would remove an edge fails with `error.RelationRemovalRefused`. A
//! `.reject` refusal removes nothing, so it is reported first and needs no freeze rule of its own.

const std = @import("std");
const world_mod = @import("world.zig");
const EntityHandle = world_mod.EntityHandle;

/// Creates a relationship set with compile-time identity `Relation`.
///
/// Edges are directed and unique by `(source, target)`. `relatedTo` and `relatedFrom` iterate in attach order, which is
/// deterministic for the same sequence of operations (see `Iterator`). Structural changes invalidate active iterators.
/// Failed `connect` calls leave the logical graph unchanged.
pub fn RelationshipSet(comptime Relation: type) type {
    return struct {
        const Self = @This();

        /// One directed relationship edge.
        pub const Edge = struct {
            source: EntityHandle,
            target: EntityHandle,
            /// Neighbours in the source's list of outgoing edges and in the target's list of incoming edges, both in attach
            /// order. `none` marks an end.
            next_outgoing: u32 = none,
            previous_outgoing: u32 = none,
            next_incoming: u32 = none,
            previous_incoming: u32 = none,

            const none = std.math.maxInt(u32);
        };

        const Direction = enum { outgoing, incoming };

        /// The edges of one entity in one direction: a doubly linked list through `edges`. Any edge leaves in O(1) and the
        /// others keep their attach order, so despawning the sources of one target costs the same in every order.
        const Bucket = struct {
            head: u32 = Edge.none,
            tail: u32 = Edge.none,
            count: u32 = 0,
        };

        const Index = struct {
            entries: std.AutoHashMapUnmanaged(u64, Bucket) = .empty,
            /// Buckets removed from `entries` since its last tombstone purge (see `putAssumeCapacity`).
            tombstones: usize = 0,

            /// Makes room for the bucket of `entity` without creating it.
            fn reserve(self: *Index, allocator: std.mem.Allocator, entity: EntityHandle) !void {
                if (self.entries.contains(entity.toU64())) return;
                try self.entries.ensureUnusedCapacity(allocator, 1);
            }

            /// Returns the bucket of `entity`, creating an empty one in the capacity that `reserve` made.
            fn getOrCreateAssumeCapacity(self: *Index, entity: EntityHandle) *Bucket {
                const key = entity.toU64();
                if (self.entries.getPtr(key)) |bucket| return bucket;
                self.putAssumeCapacity(key, .{});
                return self.entries.getPtr(key).?;
            }

            fn get(self: *const Index, entity: EntityHandle) Bucket {
                return self.entries.get(entity.toU64()) orelse .{};
            }

            /// Inserts a new bucket; the caller reserved the capacity. Keys embed the entity generation, so despawn
            /// churn never reuses one. Zig's hash map keeps a tombstone per removal without regrowing, which would end
            /// with every free slot a tombstone and every insert or lookup of an absent bucket probing the whole table.
            /// Before an insert, rehash in place (no allocation, same capacity) once tombstones reach half of the slots
            /// without a live bucket; the amortized cost per removal stays O(1). Invalidates pointers into `entries`.
            fn putAssumeCapacity(self: *Index, key: u64, bucket: Bucket) void {
                if (self.tombstones != 0 and self.tombstones * 2 >= self.entries.capacity() - self.entries.count()) {
                    self.entries.rehash(std.hash_map.AutoContext(u64){});
                    self.tombstones = 0;
                }
                self.entries.putAssumeCapacity(key, bucket);
            }

            /// Drops the bucket of `entity` when it exists and is empty. Never allocates.
            fn dropIfEmpty(self: *Index, entity: EntityHandle) void {
                const key = entity.toU64();
                const bucket = self.entries.get(key) orelse return;
                if (bucket.count != 0) return;
                _ = self.entries.remove(key);
                self.tombstones += 1;
            }
        };

        /// Lazy iterator over the edges of one entity, in attach order: the edges that currently exist, in the order
        /// they were connected. Removing an edge keeps the order of the others; a re-connected edge goes to the end.
        ///
        /// The iterator borrows the set and takes no allocation. Any structural change of the set invalidates it:
        /// an edge added or removed (`connect`, `disconnect`, `removeEntity`, `removeAllEdges`, a despawn of an endpoint,
        /// `restoreEdge`). Advancing an invalidated iterator would skip or repeat edges, so Debug and ReleaseSafe builds
        /// assert that the set has not changed since the iterator was created. Hidden entities are iterated like visible ones.
        pub const Iterator = struct {
            set: *const Self,
            entity: EntityHandle,
            reverse: bool,
            /// Next edge to return; `Edge.none` when none is left.
            cursor: u32,
            /// `set.generation` when the iterator was created.
            generation: u64,

            /// Returns the next target, or source when iterating incoming edges. Null when none is left.
            pub fn next(self: *Iterator) ?EntityHandle {
                std.debug.assert(self.generation == self.set.generation);
                if (self.cursor == Edge.none) return null;
                const edge = self.set.edges.items[self.cursor];
                self.cursor = if (self.reverse) edge.next_incoming else edge.next_outgoing;
                return if (self.reverse) edge.source else edge.target;
            }
        };

        /// Relationship type represented by this set.
        pub const relationship_type = Relation;

        allocator: std.mem.Allocator,
        edges: std.ArrayListUnmanaged(Edge) = .empty,
        outgoing: Index = .{},
        incoming: Index = .{},
        /// Incremented by every edge insertion and removal. Iterators record it to detect invalidation.
        generation: u64 = 0,
        attached_world: ?*world_mod.World = null,
        despawn_observer_id: ?world_mod.World.DespawnObserverId = null,
        /// Detach marks indexed by source entity index: the source of an edge whose target was despawned, until
        /// `takeDetached` returns it. An unmarked slot holds `EntityHandle.invalid`. A slot is reserved before the first
        /// edge of its source is connected, so the despawn observer only writes into existing storage.
        detached: std.ArrayListUnmanaged(EntityHandle) = .empty,
        /// Number of valid marks in `detached`.
        detached_count: usize = 0,
        /// Scan position of `takeDetached`; it returns to 0 whenever a scan ends.
        detached_cursor: usize = 0,

        /// Initializes an empty relationship set.
        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        /// Releases edges, both indexes and the detach marks. The allocator must outlive the set.
        pub fn deinit(self: *Self) void {
            self.detach();
            self.edges.deinit(self.allocator);
            self.outgoing.entries.deinit(self.allocator);
            self.incoming.entries.deinit(self.allocator);
            self.detached.deinit(self.allocator);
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

        /// Whether an edge starts or ends at `entity`, so that despawning it would remove that edge. Never allocates.
        pub fn hasEdgesOf(self: *const Self, entity: EntityHandle) bool {
            return self.outgoing.get(entity).count != 0 or self.incoming.get(entity).count != 0;
        }

        /// Whether an edge ends at `entity`, so that despawning it would affect that target's sources. Never allocates.
        pub fn hasIncoming(self: *const Self, entity: EntityHandle) bool {
            return self.incoming.get(entity).count != 0;
        }

        /// Appends the source of every edge that ends at `entity`, in attach order. Allocates only for `out`.
        fn appendSources(self: *const Self, allocator: std.mem.Allocator, entity: EntityHandle, out: *std.ArrayList(EntityHandle)) std.mem.Allocator.Error!void {
            const bucket = self.incoming.get(entity);
            try out.ensureUnusedCapacity(allocator, bucket.count);
            var index = bucket.head;
            while (index != Edge.none) : (index = self.edges.items[index].next_incoming) {
                out.appendAssumeCapacity(self.edges.items[index].source);
            }
        }

        /// Returns whether the directed edge exists. Costs the smaller of the source's outgoing and the target's incoming
        /// edge counts.
        pub fn contains(self: *const Self, source: EntityHandle, target: EntityHandle) bool {
            return self.findEdgeIndex(source, target) != null;
        }

        /// Adds a directed edge. Returns false when it already exists.
        ///
        /// Endpoints must be alive, not visible: a hidden entity is a valid endpoint, and its edge is stored and
        /// traversed like any other. Returns `error.InvalidEntity` for an invalid or dead handle (for an attached set,
        /// a handle not alive in its World) and `error.RelationshipCapacityExceeded` if the compact index cannot
        /// represent another edge. Handles are copied into the set, which owns its edges.
        pub fn connect(self: *Self, source: EntityHandle, target: EntityHandle) !bool {
            try self.checkEndpoints(source, target);
            if (self.contains(source, target)) return false;
            if (self.edges.items.len >= Edge.none) return error.RelationshipCapacityExceeded;

            // Reserve every fallible allocation before changing the logical graph.
            try self.edges.ensureUnusedCapacity(self.allocator, 1);
            try self.reserveMark(source.index);
            try self.outgoing.reserve(self.allocator, source);
            try self.incoming.reserve(self.allocator, target);

            const edge_index: u32 = @intCast(self.edges.items.len);
            _ = self.outgoing.getOrCreateAssumeCapacity(source);
            _ = self.incoming.getOrCreateAssumeCapacity(target);
            self.edges.appendAssumeCapacity(.{ .source = source, .target = target });
            self.link(.outgoing, edge_index);
            self.link(.incoming, edge_index);
            self.generation += 1;
            return true;
        }

        /// Removes a directed edge, returning whether it was present. The index buckets of both endpoints are kept,
        /// so `restoreEdge` can re-add the edge without allocating. Buckets are freed when their entity is removed.
        pub fn disconnect(self: *Self, source: EntityHandle, target: EntityHandle) bool {
            const index = self.findEdgeIndex(source, target) orelse return false;
            self.removeAt(index, false);
            return true;
        }

        /// Reserves room so that `restoreEdge` for `source -> target` cannot allocate, for up to `extra` restores that
        /// touch the same buckets. Requires both endpoints to be alive; a bucket that does not exist is created empty.
        pub fn reserveRestore(self: *Self, source: EntityHandle, target: EntityHandle, extra: usize) !void {
            try self.edges.ensureUnusedCapacity(self.allocator, extra);
            try self.outgoing.reserve(self.allocator, source);
            try self.incoming.reserve(self.allocator, target);
            try self.reserveMark(source.index);
            // The buckets exist from here on, so other inserts cannot use up the room reserved for them.
            _ = self.outgoing.getOrCreateAssumeCapacity(source);
            _ = self.incoming.getOrCreateAssumeCapacity(target);
        }

        /// Re-adds an edge that a journaled `disconnect` removed. The cycle check is the caller's business: an edge
        /// that was present before cannot close a cycle when the graph is restored in reverse order. Allocation-free
        /// after `reserveRestore` covered it. Returns false when the edge already exists. The edge is attached again,
        /// so it goes to the end of its buckets; attach order follows the restore.
        pub fn restoreEdge(self: *Self, source: EntityHandle, target: EntityHandle) !bool {
            return self.connect(source, target);
        }

        /// Removes every incoming and outgoing edge for an entity and frees its buckets. Never allocates.
        /// The source of each removed incoming edge is marked as detached, so `takeDetached` returns it once.
        /// Edges leave from the back of each bucket, so the order of the remaining edges is kept at O(1) per edge.
        pub fn removeEntity(self: *Self, entity: EntityHandle) usize {
            self.clearMark(entity);
            var removed: usize = 0;
            while (true) : (removed += 1) {
                const edge_index = self.outgoing.get(entity).tail;
                if (edge_index == Edge.none) break;
                self.removeAt(edge_index, true);
            }
            while (true) : (removed += 1) {
                const edge_index = self.incoming.get(entity).tail;
                if (edge_index == Edge.none) break;
                const source = self.edges.items[edge_index].source;
                self.removeAt(edge_index, true);
                self.markDetached(source);
            }
            self.outgoing.dropIfEmpty(entity);
            self.incoming.dropIfEmpty(entity);
            return removed;
        }

        /// Removes every edge of the set through `removeEntity`, the path a despawn takes, and returns how many were removed.
        /// Used when the relation is unloaded; the detach marks are dropped together with the set.
        pub fn removeAllEdges(self: *Self) usize {
            var removed: usize = 0;
            while (self.edges.items.len > 0) {
                const source = self.edges.items[self.edges.items.len - 1].source;
                removed += self.removeEntity(source);
            }
            return removed;
        }

        /// Returns the next source that lost an edge because its target was despawned, and clears its mark, or null
        /// when none is left. Sources are taken in index order. A call that returns null ends a scan and restarts the next
        /// one from the first slot, so a consumer must drain to null: a scan stopped early delays the rest to the next
        /// drain. Never allocates. A source is marked again only by a later despawn of its target.
        pub fn takeDetached(self: *Self) ?EntityHandle {
            if (self.detached_count == 0) {
                self.detached_cursor = 0;
                return null;
            }
            while (self.detached_cursor < self.detached.items.len) {
                const slot = &self.detached.items[self.detached_cursor];
                self.detached_cursor += 1;
                if (!slot.isValid()) continue;
                const source = slot.*;
                slot.* = EntityHandle.invalid;
                self.detached_count -= 1;
                return source;
            }
            self.detached_cursor = 0;
            return null;
        }

        /// Makes room for the detach mark of `index`. Mark slots follow the source index, so a later mark only writes.
        fn reserveMark(self: *Self, index: u32) !void {
            const needed: usize = @as(usize, index) + 1;
            if (self.detached.items.len >= needed) return;
            try self.detached.ensureTotalCapacity(self.allocator, needed);
            self.detached.appendNTimesAssumeCapacity(EntityHandle.invalid, needed - self.detached.items.len);
        }

        /// Marks `source` as detached. The slot exists because `connect` or `reserveRestore` reserved it, so this never
        /// allocates. A mark already present is replaced, which keeps the count exact for a reused slot.
        fn markDetached(self: *Self, source: EntityHandle) void {
            std.debug.assert(source.index < self.detached.items.len);
            const slot = &self.detached.items[source.index];
            const was_marked = slot.isValid();
            slot.* = source;
            if (!was_marked) self.detached_count += 1;
        }

        /// Drops the detach mark of `entity`, if any. A despawned source must not be taken later.
        fn clearMark(self: *Self, entity: EntityHandle) void {
            if (entity.index >= self.detached.items.len) return;
            const slot = &self.detached.items[entity.index];
            if (!slot.isValid()) return;
            slot.* = EntityHandle.invalid;
            self.detached_count -= 1;
        }

        /// Iterates targets of edges that start at `source`, in attach order. The gate is not applied: hidden targets are
        /// returned. The iterator borrows the set and is invalidated by any structural change (see `Iterator`).
        pub fn relatedTo(self: *const Self, source: EntityHandle) Iterator {
            return .{ .set = self, .entity = source, .reverse = false, .cursor = self.outgoing.get(source).head, .generation = self.generation };
        }

        /// Iterates sources of edges that end at `target`, in attach order. The gate is not applied: hidden sources are
        /// returned. The iterator borrows the set and is invalidated by any structural change (see `Iterator`).
        pub fn relatedFrom(self: *const Self, target: EntityHandle) Iterator {
            return .{ .set = self, .entity = target, .reverse = true, .cursor = self.incoming.get(target).head, .generation = self.generation };
        }

        /// Fails with `error.InvalidEntity` when a handle is invalid or, for an attached set, not alive in its World.
        fn checkEndpoints(self: *const Self, source: EntityHandle, target: EntityHandle) error{InvalidEntity}!void {
            if (!source.isValid() or !target.isValid()) return error.InvalidEntity;
            if (self.attached_world) |world| {
                if (!world.isAlive(source) or !world.isAlive(target)) return error.InvalidEntity;
            }
        }

        fn findEdgeIndex(self: *const Self, source: EntityHandle, target: EntityHandle) ?u32 {
            const outgoing = self.outgoing.get(source);
            const incoming = self.incoming.get(target);
            // An edge is in both lists, so the shorter one decides: a source with many targets, or a target with many
            // sources, does not make each `connect` scan all of them.
            if (outgoing.count <= incoming.count) {
                var index = outgoing.head;
                while (index != Edge.none) : (index = self.edges.items[index].next_outgoing) {
                    if (self.edges.items[index].target.toU64() == target.toU64()) return index;
                }
            } else {
                var index = incoming.head;
                while (index != Edge.none) : (index = self.edges.items[index].next_incoming) {
                    if (self.edges.items[index].source.toU64() == source.toU64()) return index;
                }
            }
            return null;
        }

        /// Appends the stored edge `edge_index` to the end of its endpoint's list. The bucket must exist.
        fn link(self: *Self, comptime direction: Direction, edge_index: u32) void {
            const names = comptime linkNames(direction);
            const edge = &self.edges.items[edge_index];
            const bucket = @field(self, @tagName(direction)).entries.getPtr(@field(edge, names.end).toU64()).?;
            @field(edge, names.next) = Edge.none;
            @field(edge, names.previous) = bucket.tail;
            if (bucket.tail == Edge.none) bucket.head = edge_index else @field(self.edges.items[bucket.tail], names.next) = edge_index;
            bucket.tail = edge_index;
            bucket.count += 1;
        }

        /// Takes the edge `edge_index` out of its endpoint's list; the other edges keep their order.
        fn unlink(self: *Self, comptime direction: Direction, edge_index: u32) void {
            const names = comptime linkNames(direction);
            const edge = self.edges.items[edge_index];
            self.pointNeighboursAt(direction, edge_index, @field(edge, names.next), @field(edge, names.previous));
            @field(self, @tagName(direction)).entries.getPtr(@field(edge, names.end).toU64()).?.count -= 1;
        }

        /// Replaces every reference to the edge `edge_index` in one list: what follows it becomes `next`, what precedes it
        /// `previous`. Passing one new index for both moves the edge there.
        fn pointNeighboursAt(self: *Self, comptime direction: Direction, edge_index: u32, next: u32, previous: u32) void {
            const names = comptime linkNames(direction);
            const edge = self.edges.items[edge_index];
            const bucket = @field(self, @tagName(direction)).entries.getPtr(@field(edge, names.end).toU64()).?;
            const before = @field(edge, names.previous);
            const after = @field(edge, names.next);
            if (before == Edge.none) bucket.head = next else @field(self.edges.items[before], names.next) = next;
            if (after == Edge.none) bucket.tail = previous else @field(self.edges.items[after], names.previous) = previous;
        }

        const LinkNames = struct { end: []const u8, next: []const u8, previous: []const u8 };

        fn linkNames(comptime direction: Direction) LinkNames {
            return switch (direction) {
                .outgoing => .{ .end = "source", .next = "next_outgoing", .previous = "previous_outgoing" },
                .incoming => .{ .end = "target", .next = "next_incoming", .previous = "previous_incoming" },
            };
        }

        fn onEntityDespawn(user_data: ?*anyopaque, entity: EntityHandle) void {
            const self: *Self = @ptrCast(@alignCast(user_data.?));
            _ = self.removeEntity(entity);
        }

        /// Removes the edge at `edge_index`. Empty buckets of its endpoints are freed only when `release_empty` is set.
        fn removeAt(self: *Self, edge_index: u32, release_empty: bool) void {
            self.generation += 1;
            const removed_edge = self.edges.items[edge_index];
            const last_index: u32 = @intCast(self.edges.items.len - 1);
            // Unlinked first, so the edge moved into `edge_index` below no longer refers to the removed one.
            self.unlink(.outgoing, edge_index);
            self.unlink(.incoming, edge_index);

            if (edge_index != last_index) {
                self.pointNeighboursAt(.outgoing, last_index, edge_index, edge_index);
                self.pointNeighboursAt(.incoming, last_index, edge_index, edge_index);
                self.edges.items[edge_index] = self.edges.items[last_index];
            }
            _ = self.edges.pop();
            if (release_empty) {
                self.outgoing.dropIfEmpty(removed_edge.source);
                self.incoming.dropIfEmpty(removed_edge.target);
            }
        }
    };
}

/// Cardinality of one end of a relationship. `.one` allows a single edge at that end; `.many` allows any number.
pub const Cardinality = enum { one, many };

/// What happens to a relationship's edges when their target is despawned (see the module doc for the rules).
pub const TargetDespawnPolicy = enum { detach, cascade, reject };

/// Longest accepted relation id, in bytes. Ids name relations in snapshots, so they stay short.
pub const max_id_len = 128;

/// What unloading a relation's owner does when another owner's relation shares an endpoint with one of this relation's
/// edges (see `Registry.unloadOwner`). `.detach` removes the edges anyway; `.reject` refuses the unload.
pub const OwnerUnloadPolicy = enum { detach, reject };

/// Options a relationship type declares in `pub const relationship = .{ ... }`. Missing fields use these defaults.
pub const Options = struct {
    /// Stable relation id (see the module doc). Empty means the default, `@typeName(T)`.
    id: []const u8 = "",
    /// Edges per source. `.one` makes a new target replace the source's previous target.
    source: Cardinality = .many,
    /// Edges per target. `.one` makes a new source replace the target's previous source.
    target: Cardinality = .many,
    on_target_despawn: TargetDespawnPolicy = .detach,
    /// When false, `connect` rejects an edge that would close a cycle, including a self edge.
    allow_cycles: bool = true,
    /// Policy for unloading the owner of this relation while another owner's relation shares an endpoint with its edges.
    on_owner_unload: OwnerUnloadPolicy = .detach,
};

/// Reads and validates `T.relationship`. Unknown options, an empty or overlong id and unknown enum values are compile errors.
pub fn optionsOf(comptime T: type) Options {
    if (!@hasDecl(T, "relationship")) {
        @compileError(@typeName(T) ++ " must declare `pub const relationship = .{ ... }`");
    }
    const decl = T.relationship;
    const Decl = @TypeOf(decl);
    inline for (@typeInfo(Decl).@"struct".field_names) |name| {
        if (!@hasField(Options, name)) {
            @compileError(@typeName(T) ++ ": unknown relationship option '" ++ name ++ "'");
        }
    }
    var out: Options = .{};
    if (@hasField(Decl, "id")) {
        const id: []const u8 = decl.id;
        if (id.len == 0) @compileError(@typeName(T) ++ ": relationship id must not be empty");
        if (id.len > max_id_len) @compileError(@typeName(T) ++ ": relationship id is longer than " ++ std.fmt.comptimePrint("{d}", .{max_id_len}) ++ " bytes");
        out.id = id;
    }
    if (@hasField(Decl, "source")) out.source = decl.source;
    if (@hasField(Decl, "target")) out.target = decl.target;
    if (@hasField(Decl, "on_target_despawn")) out.on_target_despawn = decl.on_target_despawn;
    if (@hasField(Decl, "allow_cycles")) out.allow_cycles = decl.allow_cycles;
    if (@hasField(Decl, "on_owner_unload")) out.on_owner_unload = decl.on_owner_unload;
    return out;
}

/// The stable id of relation `T`: its explicit `.id`, or `@typeName(T)` when it declares none. Compile-time only.
pub fn relationIdOf(comptime T: type) []const u8 {
    const options = comptime optionsOf(T);
    return if (options.id.len != 0) options.id else @typeName(T);
}

/// Unique address per relationship type, used as the registry key.
fn TypeKeyAnchor(comptime T: type) type {
    return struct {
        // Naming `T` makes every relationship type's anchor a distinct declaration, so keys never collide.
        const Subject = T;
        var anchor: u8 = 0;
    };
}

fn typeKey(comptime T: type) usize {
    return @intFromPtr(&TypeKeyAnchor(T).anchor);
}

/// What a remap does with a reference whose target lies outside the remapped entity set.
///
/// A reference is external when it names a live entity outside the set. A handle whose entity is no longer alive is
/// stale, and `World.cloneEntities` never copies a stale stored handle: it is not a live external target, so no
/// policy keeps it. Under `.keep_external` and `.clear` it is written as `EntityHandle.invalid`, the same no-reference
/// value that `.clear` writes, so the clone holds no dangling handle. Under `.error` it fails with
/// `error.StaleExternalReference`. Relation edges never hold a stale endpoint, because an attached set removes the
/// edges of a despawned entity.
///
/// `.defer_resolution` only has meaning for a load that owns a pending list (the scene snapshot restore, see
/// `scene.SceneSnapshot.restoreWithPolicy`). Clones, remaps and prefab instantiation have no such owner, so they fail
/// with `error.DeferredResolutionUnsupported` before they change anything.
pub const ExternalRefPolicy = enum {
    /// The copy keeps a live external target unchanged. A stale target is not copied: it becomes `EntityHandle.invalid`.
    keep_external,
    /// The copy drops every external reference, live or stale: no edge is created, and a stored handle becomes `EntityHandle.invalid`.
    clear,
    /// The remap fails and produces nothing: `error.ExternalReference` for a live external target and
    /// `error.StaleExternalReference` for a stale one.
    @"error",
    /// Load only: a reference whose target is not present yet is recorded as pending in the loader and connected once the
    /// target exists. A pending reference that is never resolved is reported when the load finishes, never dropped.
    defer_resolution,
};

/// Remap failures: `error.ExternalReference` and `error.StaleExternalReference` for policy `.error` (a live or a stale
/// external target), `error.RelationshipCardinalityConflict` when keeping an external target would give a `.one`
/// target a second source, `error.DeferredResolutionUnsupported` for policy `.defer_resolution` (no loader owns a
/// pending list here), and `error.OutOfMemory`. `StaleExternalReference` is produced by the World-aware clone,
/// which is the only caller that can tell a stale handle from a live one.
pub const RemapError = std.mem.Allocator.Error || error{ ExternalReference, StaleExternalReference, RelationshipCardinalityConflict, DeferredResolutionUnsupported };

/// Failures of connecting one edge: invalid endpoints, a full edge index, allocation failure, and, for a planned
/// connect only, `RelationshipCardinalityConflict` (a `.one` end already has an edge; planned connects never replace).
pub const ConnectError = error{ InvalidEntity, RelationshipCapacityExceeded, RelationshipCardinalityConflict, OutOfMemory };

/// Failures of planning a target despawn: `RelationshipTargetInUse` when a `.reject` relation still has a source of an
/// entity the despawn would remove, and `OutOfMemory`.
pub const TargetDespawnError = error{RelationshipTargetInUse} || std.mem.Allocator.Error;

/// Edges that one replacing connect removed at its `.one` ends. `source_end` is `source -> previous target` and
/// `target_end` is `previous source -> target`; either is null when that end had no edge to replace. Both edges are
/// already disconnected when `Registry.connectReplacing` returns, so the caller owns the record of them. A journal
/// restores each one with `Registry.restoreEdge`, which needs no allocation after `connectReplacing` reserved it.
/// The struct owns nothing and holds endpoints by value.
pub const Replaced = struct {
    source_end: ?EdgeEndpoints = null,
    target_end: ?EdgeEndpoints = null,
};

/// Old -> new entity map for one remap or clone. Keys are source handles and values are their replacements.
/// The map owns no entities: `deinit` only frees the table.
pub const EntityRemap = struct {
    entries: std.AutoHashMapUnmanaged(u64, EntityHandle) = .empty,

    /// Frees the table. Mapped entities are not affected.
    pub fn deinit(self: *EntityRemap, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
    }

    /// Number of mapped source entities.
    pub fn count(self: *const EntityRemap) usize {
        return @as(usize, self.entries.count());
    }

    /// Replacement handle for `old`, or null when `old` is not mapped.
    pub fn get(self: *const EntityRemap, old: EntityHandle) ?EntityHandle {
        return self.entries.get(old.toU64());
    }

    /// Whether `old` has a mapping.
    pub fn contains(self: *const EntityRemap, old: EntityHandle) bool {
        return self.entries.contains(old.toU64());
    }

    /// Adds or replaces the mapping `old -> new`. On `error.OutOfMemory` the map is unchanged.
    pub fn put(self: *EntityRemap, allocator: std.mem.Allocator, old: EntityHandle, new: EntityHandle) std.mem.Allocator.Error!void {
        try self.entries.put(allocator, old.toU64(), new);
    }
};

/// Maps one stored entity reference through `map`. The invalid handle is a null reference and passes through
/// unchanged, so it is never an external reference. A mapped handle returns its replacement. Any other handle
/// is external: `keep_external` returns it, `clear` returns `EntityHandle.invalid`, and `.error` fails with
/// `error.ExternalReference`. This function does not check liveness. `entity_clone` applies the stale rule of
/// `ExternalRefPolicy` to stored component handles before it calls this function.
pub fn remapHandle(map: *const EntityRemap, handle: EntityHandle, policy: ExternalRefPolicy) RemapError!EntityHandle {
    // Refused before the mapping is consulted, so the policy fails the same way for every handle.
    if (policy == .defer_resolution) return error.DeferredResolutionUnsupported;
    if (!handle.isValid()) return handle;
    if (map.get(handle)) |replacement| return replacement;
    return switch (policy) {
        .keep_external => handle,
        .clear => EntityHandle.invalid,
        .@"error" => error.ExternalReference,
        .defer_resolution => unreachable,
    };
}

/// Source and target of one directed edge, without the dense positions stored by `RelationshipSet.Edge`.
pub const EdgeEndpoints = struct {
    source: EntityHandle,
    target: EntityHandle,
};

/// Pure remap of one relation: appends to `out` the endpoints of every edge in `set` whose source is in `map`,
/// rewritten through `map`. External targets follow `policy`, and an edge whose target is cleared is skipped.
/// `set` is not modified. Output follows the set's dense edge order, so it is deterministic. On error `out` is
/// restored to its previous length.
///
/// The copy keeps the original cardinality and acyclicity. The map is injective, so each mapped source and target
/// keeps its degree. A kept external target cannot lead back into the mapped set, so no cycle can form.
/// A `.one` target that is external and already has a source is rejected with `error.RelationshipCardinalityConflict`,
/// because keeping the edge would give that target a second source.
pub fn remapEdges(
    comptime Relation: type,
    allocator: std.mem.Allocator,
    set: *const RelationshipSet(Relation),
    map: *const EntityRemap,
    policy: ExternalRefPolicy,
    out: *std.ArrayList(EdgeEndpoints),
) RemapError!void {
    const options = comptime optionsOf(Relation);
    if (policy == .defer_resolution) return error.DeferredResolutionUnsupported;
    const start = out.items.len;
    errdefer out.shrinkRetainingCapacity(start);
    for (set.edges.items) |edge| {
        const source = map.get(edge.source) orelse continue;
        const target_is_mapped = map.contains(edge.target);
        const target = try remapHandle(map, edge.target, policy);
        if (!target.isValid()) continue;
        if (!target_is_mapped and options.target == .one) {
            var incoming = set.relatedFrom(edge.target);
            if (incoming.next() != null) return error.RelationshipCardinalityConflict;
        }
        try out.append(allocator, .{ .source = source, .target = target });
    }
}

/// Copy of one registered relationship's state: its stable id, every edge in dense order and its detach marks.
/// `Registry.captureState` fills it and `Registry.restoreState` reads it back.
pub const SetCopy = struct {
    /// Type key of the relationship in its registry. In-process only; `id` is the name that outlives the process.
    key: usize = 0,
    /// Stable relation id at capture time (see the module doc).
    id: []const u8 = "",
    /// Every edge at capture time, in the set's dense order. Restoring keeps this list as a prefix of the live edges.
    edges: std.ArrayListUnmanaged(EdgeEndpoints) = .empty,
    /// Detach marks at capture time, one slot per source index.
    detached: std.ArrayListUnmanaged(EntityHandle) = .empty,
    detached_count: usize = 0,
    detached_cursor: usize = 0,

    /// Frees the edge and mark buffers. The copy must not be restored afterwards.
    pub fn deinit(self: *SetCopy, allocator: std.mem.Allocator) void {
        self.edges.deinit(allocator);
        self.detached.deinit(allocator);
    }
};

/// Type-erased operations of one registered relationship, generated per type by `opsFor`.
const EntryOps = struct {
    destroy: *const fn (std.mem.Allocator, *anyopaque) void,
    plan: *const fn (std.mem.Allocator, *anyopaque, *const EntryOps, *const EntityRemap, ExternalRefPolicy, *std.ArrayList(PlannedEdge)) RemapError!void,
    connect: *const fn (*anyopaque, EntityHandle, EntityHandle) ConnectError!bool,
    disconnect: *const fn (*anyopaque, EntityHandle, EntityHandle) bool,
    has_edges: *const fn (*const anyopaque, EntityHandle) bool,
    has_sources: *const fn (*const anyopaque, EntityHandle) bool,
    append_sources: *const fn (*const anyopaque, std.mem.Allocator, EntityHandle, *std.ArrayList(EntityHandle)) std.mem.Allocator.Error!void,
    edge_count: *const fn (*const anyopaque) usize,
    edge_endpoints: *const fn (*const anyopaque, usize) EdgeEndpoints,
    remove_all: *const fn (*anyopaque) usize,
    capture: *const fn (*const anyopaque, std.mem.Allocator, *SetCopy) std.mem.Allocator.Error!void,
    restore: *const fn (*anyopaque, *const SetCopy) void,
};

/// One edge produced by `Registry.planRemap`: the relation it belongs to and its endpoints.
/// Connect planned edges with `connectPlanned`; they stay valid while the registry is alive.
pub const PlannedEdge = struct {
    ops: *const EntryOps,
    set: *anyopaque,
    endpoints: EdgeEndpoints,
};

fn opsFor(comptime T: type) *const EntryOps {
    return &struct {
        const table: EntryOps = .{
            .destroy = destroy,
            .plan = plan,
            .connect = connect,
            .disconnect = disconnect,
            .has_edges = hasEdges,
            .has_sources = hasSources,
            .append_sources = appendSources,
            .edge_count = edgeCount,
            .edge_endpoints = edgeEndpoints,
            .remove_all = removeAll,
            .capture = capture,
            .restore = restore,
        };

        fn destroy(allocator: std.mem.Allocator, raw: *anyopaque) void {
            const set: *RelationshipSet(T) = @ptrCast(@alignCast(raw));
            set.deinit();
            allocator.destroy(set);
        }

        fn plan(
            allocator: std.mem.Allocator,
            raw: *anyopaque,
            ops: *const EntryOps,
            map: *const EntityRemap,
            policy: ExternalRefPolicy,
            out: *std.ArrayList(PlannedEdge),
        ) RemapError!void {
            const set: *const RelationshipSet(T) = @ptrCast(@alignCast(raw));
            var local: std.ArrayList(EdgeEndpoints) = .empty;
            defer local.deinit(allocator);
            try remapEdges(T, allocator, set, map, policy, &local);
            try out.ensureUnusedCapacity(allocator, local.items.len);
            for (local.items) |endpoints| out.appendAssumeCapacity(.{ .ops = ops, .set = raw, .endpoints = endpoints });
        }

        /// Planned connect: never replaces. A `.one` end that already has an edge fails, because a replacement would
        /// remove an edge that `connectPlanned` cannot journal.
        fn connect(raw: *anyopaque, source: EntityHandle, target: EntityHandle) ConnectError!bool {
            const options = comptime optionsOf(T);
            const set: *RelationshipSet(T) = @ptrCast(@alignCast(raw));
            try set.checkEndpoints(source, target);
            if (set.contains(source, target)) return false;
            if (options.source == .one) {
                var outgoing = set.relatedTo(source);
                if (outgoing.next() != null) return error.RelationshipCardinalityConflict;
            }
            if (options.target == .one) {
                var incoming = set.relatedFrom(target);
                if (incoming.next() != null) return error.RelationshipCardinalityConflict;
            }
            return set.connect(source, target);
        }

        fn disconnect(raw: *anyopaque, source: EntityHandle, target: EntityHandle) bool {
            const set: *RelationshipSet(T) = @ptrCast(@alignCast(raw));
            return set.disconnect(source, target);
        }

        fn hasEdges(raw: *const anyopaque, entity: EntityHandle) bool {
            const set: *const RelationshipSet(T) = @ptrCast(@alignCast(raw));
            return set.hasEdgesOf(entity);
        }

        fn hasSources(raw: *const anyopaque, entity: EntityHandle) bool {
            const set: *const RelationshipSet(T) = @ptrCast(@alignCast(raw));
            return set.hasIncoming(entity);
        }

        fn appendSources(raw: *const anyopaque, allocator: std.mem.Allocator, entity: EntityHandle, out: *std.ArrayList(EntityHandle)) std.mem.Allocator.Error!void {
            const set: *const RelationshipSet(T) = @ptrCast(@alignCast(raw));
            return set.appendSources(allocator, entity, out);
        }

        fn edgeCount(raw: *const anyopaque) usize {
            const set: *const RelationshipSet(T) = @ptrCast(@alignCast(raw));
            return set.edges.items.len;
        }

        fn edgeEndpoints(raw: *const anyopaque, index: usize) EdgeEndpoints {
            const set: *const RelationshipSet(T) = @ptrCast(@alignCast(raw));
            const edge = set.edges.items[index];
            return .{ .source = edge.source, .target = edge.target };
        }

        fn removeAll(raw: *anyopaque) usize {
            const set: *RelationshipSet(T) = @ptrCast(@alignCast(raw));
            return set.removeAllEdges();
        }

        /// Records every edge and the detach marks: the state that a frozen tick can change.
        fn capture(raw: *const anyopaque, allocator: std.mem.Allocator, copy: *SetCopy) std.mem.Allocator.Error!void {
            const set: *const RelationshipSet(T) = @ptrCast(@alignCast(raw));
            copy.edges.clearRetainingCapacity();
            try copy.edges.ensureTotalCapacity(allocator, set.edges.items.len);
            for (set.edges.items) |edge| copy.edges.appendAssumeCapacity(.{ .source = edge.source, .target = edge.target });
            copy.detached_count = set.detached_count;
            copy.detached_cursor = set.detached_cursor;
            copy.detached.clearRetainingCapacity();
            try copy.detached.appendSlice(allocator, set.detached.items);
        }

        /// Undoes a frozen tick. Removals are refused while frozen, so the captured edges are still the first edges of the
        /// set, in the same order. The edges past them are the ones the tick added: they
        /// are removed from the end, last added first, which leaves the order of the captured edges unchanged.
        /// Then the marks are restored. Never allocates: the buckets of removed edges are freed, not created, and the marks
        /// fit the capacity that the set has kept since the capture. A safe build checks the prefix; a live edge missing from
        /// the captured list means a removal happened outside the freeze, which this restore cannot undo without allocating.
        fn restore(raw: *anyopaque, copy: *const SetCopy) void {
            const set: *RelationshipSet(T) = @ptrCast(@alignCast(raw));
            const saved = copy.edges.items;
            std.debug.assert(set.edges.items.len >= saved.len);
            for (saved, set.edges.items[0..saved.len]) |want, have| {
                std.debug.assert(want.source.toU64() == have.source.toU64() and want.target.toU64() == have.target.toU64());
            }
            while (set.edges.items.len > saved.len) set.removeAt(@intCast(set.edges.items.len - 1), true);

            std.debug.assert(set.detached.capacity >= copy.detached.items.len);
            const live_marks = set.detached.items.len;
            set.detached.clearRetainingCapacity();
            set.detached.appendSliceAssumeCapacity(copy.detached.items);
            // Slots past the captured length were unmarked at capture time.
            if (live_marks > copy.detached.items.len) {
                set.detached.appendNTimesAssumeCapacity(EntityHandle.invalid, live_marks - copy.detached.items.len);
            }
            set.detached_count = copy.detached_count;
            set.detached_cursor = copy.detached_cursor;
        }
    }.table;
}

/// Connects planned edges in order. If one fails, the edges this call already connected are removed again, so
/// the relationships are unchanged on error. An edge that already exists fails with `error.RelationshipDuplicate`.
pub fn connectPlanned(planned: []const PlannedEdge) (ConnectError || error{RelationshipDuplicate})!void {
    for (planned, 0..) |edge, index| {
        const added = edge.ops.connect(edge.set, edge.endpoints.source, edge.endpoints.target) catch |err| {
            disconnectPlanned(planned[0..index]);
            return err;
        };
        if (!added) {
            disconnectPlanned(planned[0..index]);
            return error.RelationshipDuplicate;
        }
    }
}

/// Removes planned edges in reverse order. Pass only edges that were connected by `connectPlanned` (or a prefix of
/// them after its failure); edges that were not connected by this call must not be passed.
pub fn disconnectPlanned(planned: []const PlannedEdge) void {
    var index = planned.len;
    while (index > 0) {
        index -= 1;
        const edge = planned[index];
        _ = edge.ops.disconnect(edge.set, edge.endpoints.source, edge.endpoints.target);
    }
}

/// First entity related to `entity`: a target when `reverse` is false, a source when it is true.
fn firstRelated(set: anytype, entity: EntityHandle, comptime reverse: bool) ?EntityHandle {
    var it = if (reverse) set.relatedFrom(entity) else set.relatedTo(entity);
    return it.next();
}

/// Whether `to` is reachable from `from` along existing edges. Iterative, so long chains do not recurse.
/// Visibility gates are not consulted: an edge through a hidden entity still closes a cycle.
fn reaches(allocator: std.mem.Allocator, set: anytype, from: EntityHandle, to: EntityHandle) !bool {
    if (from.toU64() == to.toU64()) return true;
    var stack: std.ArrayList(EntityHandle) = .empty;
    defer stack.deinit(allocator);
    var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer visited.deinit(allocator);
    try visited.put(allocator, from.toU64(), {});
    try stack.append(allocator, from);
    while (stack.pop()) |node| {
        var it = set.relatedTo(node);
        while (it.next()) |next| {
            if (next.toU64() == to.toU64()) return true;
            const found = try visited.getOrPut(allocator, next.toU64());
            if (!found.found_existing) try stack.append(allocator, next);
        }
    }
    return false;
}

/// Failures of `Registry.unloadOwner`: `RelationshipInUse` when a `.reject` relation of the owner shares an endpoint with a
/// relation of another owner, and `RelationRemovalRefused` while `removals_frozen` is set.
pub const UnloadError = error{ RelationshipInUse, RelationRemovalRefused };

/// Relationship sets of one World, one per relationship type. Each set is attached to that World, so despawning an
/// entity removes its edges. The World owns the registry (`World.relations`), and so does the scene hierarchy
/// (`scene.graph.ChildOf`). Methods take the relationship type, so one registry holds any number of kinds.
/// Ownership: `Registry.deinit` detaches and frees every set, and it must run while the World is alive.
pub const Registry = struct {
    allocator: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(usize, Entry) = .empty,
    /// World whose entity handles are stored in the registered sets. The first successful registration binds it.
    bound_world: ?*world_mod.World = null,
    /// When true, the registry refuses every change that could remove a stored edge, and refuses `register`:
    /// `disconnect`, a `connect` that would replace a `.one` edge, and `World.despawn` of an entity with edges fail
    /// with `error.RelationRemovalRefused`. A transactional sub-app tick sets it, so undoing the tick only has to remove
    /// the edges it added (see `captureState` and `restoreState`). Off by default; nothing else sets it.
    removals_frozen: bool = false,

    const Entry = struct {
        set: *anyopaque,
        ops: *const EntryOps,
        /// Owner given at registration: a plugin's id, or 0 for the core. `unloadOwner` removes the entries of one owner.
        owner: u64,
        /// The relation's `on_owner_unload` option, read at registration.
        unload_policy: OwnerUnloadPolicy,
        /// Stable relation id, fixed at registration (see the module doc).
        id: []const u8,
        /// The relation's `on_target_despawn` option, read at registration.
        target_policy: TargetDespawnPolicy,
    };

    /// Creates an empty registry whose sets allocate with `allocator`.
    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator };
    }

    /// Detaches and frees every set. The world the sets are attached to must still be alive.
    pub fn deinit(self: *Registry) void {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| entry.ops.destroy(self.allocator, entry.set);
        self.entries.deinit(self.allocator);
    }

    /// Registers relationship `T` for the core (owner 0) and attaches it to `world`. See `registerOwned`.
    pub fn register(self: *Registry, comptime T: type, world: *world_mod.World) !void {
        return self.registerOwned(T, world, 0);
    }

    /// Registers relationship `T` for `owner` (a plugin's id, or 0 for the core) and attaches it to `world`. Registering
    /// the same type again for the same owner does nothing. Ownership: the core (owner 0) never unloads, so a core
    /// registration of a type that a plugin registered makes the type core-owned, and the core's own code keeps working
    /// after that plugin unloads. A plugin's registration of a type that the core or the same plugin owns does nothing.
    /// A type owned by one plugin and registered by a different plugin fails with `error.RelationshipOwnerConflict`.
    /// Fails with `error.OutOfMemory`, with `error.RelationRegistrationRefused` while `removals_frozen` is set (nothing is
    /// left registered then), with `error.RelationshipOwnerConflict`, and with `error.DuplicateRelationshipId` when another
    /// registered type already has this type's stable id (see the module doc). A refused registration changes nothing.
    pub fn registerOwned(self: *Registry, comptime T: type, world: *world_mod.World, owner: u64) !void {
        if (self.bound_world) |bound| {
            if (bound != world) return error.RelationshipWorldMismatch;
        }
        const options = comptime optionsOf(T);
        const id = comptime relationIdOf(T);
        const key = typeKey(T);
        if (self.entries.getPtr(key)) |existing| {
            if (owner == 0) {
                existing.owner = 0;
            } else if (existing.owner != 0 and existing.owner != owner) {
                return error.RelationshipOwnerConflict;
            }
            return;
        }
        if (self.removals_frozen) return error.RelationRegistrationRefused;
        // The key is new here, so any entry with this id belongs to another type.
        var registered = self.entries.valueIterator();
        while (registered.next()) |entry| {
            if (std.mem.eql(u8, entry.id, id)) return error.DuplicateRelationshipId;
        }

        const Set = RelationshipSet(T);
        const set = try self.allocator.create(Set);
        errdefer self.allocator.destroy(set);
        set.* = Set.init(self.allocator);
        errdefer set.deinit();
        try set.attach(world);
        try self.entries.put(self.allocator, key, .{
            .set = set,
            .ops = opsFor(T),
            .owner = owner,
            .unload_policy = options.on_owner_unload,
            .id = id,
            .target_policy = options.on_target_despawn,
        });
        self.bound_world = world;
    }

    /// Describes one registered relation, for tools.
    pub const RelationInfo = struct {
        /// Stable relation id, valid while the relation is registered.
        id: []const u8,
        owner: u64,
        edge_count: usize,
    };

    /// Lists every relation, sorted by id. The caller frees the slice.
    pub fn listRelations(self: *const Registry, allocator: std.mem.Allocator) std.mem.Allocator.Error![]RelationInfo {
        const out = try allocator.alloc(RelationInfo, self.entries.count());
        var it = self.entries.valueIterator();
        for (out) |*info| {
            const entry = it.next().?;
            info.* = .{ .id = entry.id, .owner = entry.owner, .edge_count = entry.ops.edge_count(entry.set) };
        }
        std.mem.sort(RelationInfo, out, {}, struct {
            fn less(_: void, a: RelationInfo, b: RelationInfo) bool {
                return std.mem.lessThan(u8, a.id, b.id);
            }
        }.less);
        return out;
    }

    /// Appends the entities that relation `id` connects to `entity`: the targets of its edges, or the sources that
    /// point to it. For the scene hierarchy, targets are parents and sources are children. An unknown id appends
    /// nothing. Finding targets visits every edge of the relation; typed code should use `relatedTo`.
    pub fn appendRelated(
        self: *const Registry,
        allocator: std.mem.Allocator,
        id: []const u8,
        entity: EntityHandle,
        direction: enum { targets, sources },
        out: *std.ArrayList(EntityHandle),
    ) std.mem.Allocator.Error!void {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| {
            if (!std.mem.eql(u8, entry.id, id)) continue;
            if (direction == .sources) return entry.ops.append_sources(entry.set, allocator, entity, out);
            for (0..entry.ops.edge_count(entry.set)) |index| {
                const edge = entry.ops.edge_endpoints(entry.set, index);
                if (edge.source.toU64() == entity.toU64()) try out.append(allocator, edge.target);
            }
            return;
        }
    }

    /// Returns whether this registry has no bound world or belongs to `world`.
    /// An empty, never-registered registry is safe to use with any world because it contains no handles.
    pub fn belongsTo(self: *const Registry, world: *const world_mod.World) bool {
        const bound = self.bound_world orelse return true;
        return bound == world;
    }

    /// Returns the world this registry was first attached to, if any.
    pub fn boundWorld(self: *const Registry) ?*const world_mod.World {
        return self.bound_world;
    }

    /// Whether some relation with a target policy other than `.detach` has an edge that ends at `entity`. When this is
    /// false, despawning `entity` needs no plan and removes its edges as `.detach` does. Never allocates.
    pub fn hasTargetPolicyEdges(self: *const Registry, entity: EntityHandle) bool {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| {
            if (entry.target_policy != .detach and entry.ops.has_sources(entry.set, entity)) return true;
        }
        return false;
    }

    /// Whether a registered relation has a target policy other than `.detach`. When false, no despawn cascades or is refused.
    pub fn hasTargetPolicies(self: *const Registry) bool {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| if (entry.target_policy != .detach) return true;
        return false;
    }

    /// Computes everything that despawning `root` removes under the target policies, and writes it to `out`: `root`
    /// first, then the sources that `.cascade` pulls in, each once, in discovery order. The cascade is transitive and
    /// terminates on cycles. Only plans: no edge, entity or mark changes, so a failed plan leaves the World unchanged.
    /// Fails with `error.RelationshipTargetInUse` when an entity in the plan is the target of a `.reject` relation, and
    /// with `error.OutOfMemory`.
    pub fn planTargetDespawn(self: *const Registry, allocator: std.mem.Allocator, root: EntityHandle, out: *std.ArrayList(EntityHandle)) TargetDespawnError!void {
        var removed: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer removed.deinit(allocator);
        return self.planTargetDespawnAfter(allocator, root, &removed, out);
    }

    /// Plans a target despawn as if every handle in `already_removed` had been despawned earlier
    /// in the same ordered command batch. Such handles no longer contribute relationship sources.
    /// The registry itself is never changed.
    pub fn planTargetDespawnAfter(
        self: *const Registry,
        allocator: std.mem.Allocator,
        root: EntityHandle,
        already_removed: *const std.AutoHashMapUnmanaged(u64, void),
        out: *std.ArrayList(EntityHandle),
    ) TargetDespawnError!void {
        out.clearRetainingCapacity();
        if (already_removed.contains(root.toU64())) return;
        try out.append(allocator, root);
        // Most entities have no source whose policy matters, and then the plan is the entity itself.
        if (!self.hasTargetPolicyEdges(root)) return;
        // Relations are visited in stable-id order, so the plan does not follow the hash order of `entries`, which depends
        // on the addresses of the relation types.
        var ordered: std.ArrayList(*const Entry) = .empty;
        defer ordered.deinit(allocator);
        var all = self.entries.valueIterator();
        while (all.next()) |entry| try ordered.append(allocator, entry);
        std.mem.sort(*const Entry, ordered.items, {}, lessById);

        var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer visited.deinit(allocator);
        try visited.put(allocator, root.toU64(), {});
        var sources: std.ArrayList(EntityHandle) = .empty;
        defer sources.deinit(allocator);
        var cursor: usize = 0;
        while (cursor < out.items.len) : (cursor += 1) {
            const entity = out.items[cursor];
            for (ordered.items) |entry| {
                if (entry.target_policy == .detach or !entry.ops.has_sources(entry.set, entity)) continue;
                sources.clearRetainingCapacity();
                try entry.ops.append_sources(entry.set, allocator, entity, &sources);
                if (entry.target_policy == .reject) {
                    for (sources.items) |source| {
                        if (!already_removed.contains(source.toU64())) return error.RelationshipTargetInUse;
                    }
                    continue;
                }
                for (sources.items) |source| {
                    if (already_removed.contains(source.toU64())) continue;
                    const found = try visited.getOrPut(allocator, source.toU64());
                    if (!found.found_existing) try out.append(allocator, source);
                }
            }
        }
    }

    fn lessById(_: void, lhs: *const Entry, rhs: *const Entry) bool {
        return std.mem.order(u8, lhs.id, rhs.id) == .lt;
    }

    /// Whether relationship `T` has been registered.
    pub fn isRegistered(self: *const Registry, comptime T: type) bool {
        return self.entries.contains(typeKey(T));
    }

    fn setOf(self: *const Registry, comptime T: type) error{RelationshipNotRegistered}!*RelationshipSet(T) {
        const entry = self.entries.get(typeKey(T)) orelse return error.RelationshipNotRegistered;
        return @ptrCast(@alignCast(entry.set));
    }

    /// Adds the edge `source -> target` for relationship `T`. Returns false when it already exists.
    ///
    /// Handles are checked first, and cycles too when `allow_cycles` is false. A `.one` end then
    /// replaces its previous edge: the new edge is stored before the old one is removed, so a failure
    /// leaves the graph unchanged. Fails with `error.RelationshipNotRegistered` for unknown `T`.
    /// Visibility gates do not apply: a hidden endpoint is accepted, and the cycle check follows hidden edges.
    /// The replaced edges are not reported here; a journaled caller uses `connectReplacing`.
    pub fn connect(self: *Registry, comptime T: type, source: EntityHandle, target: EntityHandle) !bool {
        var replaced: Replaced = .{};
        return self.connectReplacing(T, source, target, &replaced);
    }

    /// Same as `connect`, and writes into `replaced` the edges that the `.one` ends removed. `replaced` is cleared first
    /// and stays empty when the edge already existed or the call failed. Every fallible allocation that a later
    /// `restoreEdge` of a replaced edge can need is reserved before the first mutation, so after a successful call
    /// the caller can undo the replacement in reverse order without allocating. Errors: `RelationshipNotRegistered`,
    /// `InvalidEntity`, `RelationshipCycle`, `RelationshipCapacityExceeded`, `OutOfMemory`, and `RelationRemovalRefused`
    /// when the call would replace an edge while `removals_frozen` is set; on error the graph is unchanged.
    pub fn connectReplacing(self: *Registry, comptime T: type, source: EntityHandle, target: EntityHandle, replaced: *Replaced) !bool {
        const options = comptime optionsOf(T);
        replaced.* = .{};
        const set = try self.setOf(T);
        try set.checkEndpoints(source, target);
        if (set.contains(source, target)) return false;
        if (!options.allow_cycles) {
            if (try reaches(self.allocator, set, target, source)) return error.RelationshipCycle;
        }
        const old_target: ?EntityHandle = if (options.source == .one) firstRelated(set, source, false) else null;
        const old_source: ?EntityHandle = if (options.target == .one) firstRelated(set, target, true) else null;

        // A replacement removes an edge, which a frozen registry refuses before anything changes.
        if (self.removals_frozen and (old_target != null or old_source != null)) return error.RelationRemovalRefused;

        // Reserve before the first mutation. The replaced edge's buckets already exist, so this only raises their
        // capacity; restoring the edge later then fits without allocation.
        if (old_target) |old| try set.reserveRestore(source, old, 1);
        if (old_source) |old| try set.reserveRestore(old, target, 1);

        _ = try set.connect(source, target);
        if (old_target) |old| {
            _ = set.disconnect(source, old);
            replaced.source_end = .{ .source = source, .target = old };
        }
        if (old_source) |old| {
            _ = set.disconnect(old, target);
            replaced.target_end = .{ .source = old, .target = target };
        }
        return true;
    }

    /// Removes the edge `source -> target` for relationship `T`, returning whether it existed. Frees no index
    /// bucket, so a journaled removal can be undone with `restoreEdge` after `reserveRestore`. Fails with
    /// `error.RelationRemovalRefused` while `removals_frozen` is set, even when the edge does not exist.
    pub fn disconnect(self: *Registry, comptime T: type, source: EntityHandle, target: EntityHandle) !bool {
        if (self.removals_frozen) return error.RelationRemovalRefused;
        return (try self.setOf(T)).disconnect(source, target);
    }

    /// Reserves the storage that `restoreEdge` needs for `extra` restores of relationship `T` between `source` and
    /// `target` (see `RelationshipSet.reserveRestore`). Errors: `RelationshipNotRegistered`, `OutOfMemory`.
    pub fn reserveRestore(self: *Registry, comptime T: type, source: EntityHandle, target: EntityHandle, extra: usize) !void {
        return (try self.setOf(T)).reserveRestore(source, target, extra);
    }

    /// Re-adds `source -> target` for relationship `T` after a journaled removal. Skips the cycle check, which is
    /// sound only when the registry is restored in reverse order of its removals. Allocation-free once
    /// `reserveRestore` covered it. Errors: `RelationshipNotRegistered`, `InvalidEntity`.
    pub fn restoreEdge(self: *Registry, comptime T: type, source: EntityHandle, target: EntityHandle) !bool {
        return (try self.setOf(T)).restoreEdge(source, target);
    }

    /// Returns the next source of relationship `T` that lost its target to a despawn and has not been taken yet, or null
    /// when none is left or `T` is not registered. Drain it to null in one pass (see `RelationshipSet.takeDetached`).
    /// Never allocates. The despawn observer only records the marks, so a consumer takes them outside the observer.
    pub fn takeDetached(self: *Registry, comptime T: type) ?EntityHandle {
        const set = self.setOf(T) catch return null;
        return set.takeDetached();
    }

    /// Whether the edge `source -> target` exists for relationship `T`.
    pub fn contains(self: *const Registry, comptime T: type, source: EntityHandle, target: EntityHandle) !bool {
        return (try self.setOf(T)).contains(source, target);
    }

    /// Number of edges stored for relationship `T`.
    pub fn count(self: *const Registry, comptime T: type) !usize {
        return (try self.setOf(T)).count();
    }

    /// Iterates the targets of `source` for relationship `T` in attach order. Panics when `T` is not registered.
    /// Hidden targets are returned: the visibility gate does not filter edges. The iterator borrows the
    /// registry's set, takes no allocation, and is invalidated by any structural change of `T` (see `RelationshipSet.Iterator`).
    pub fn relatedTo(self: *const Registry, comptime T: type, source: EntityHandle) RelationshipSet(T).Iterator {
        const set = self.setOf(T) catch std.debug.panic("relationship {s} is not registered", .{@typeName(T)});
        return set.relatedTo(source);
    }

    /// Iterates the sources of `target` for relationship `T` in attach order. Panics when `T` is not registered.
    /// Hidden sources are returned: the visibility gate does not filter edges. The iterator borrows the
    /// registry's set, takes no allocation, and is invalidated by any structural change of `T` (see `RelationshipSet.Iterator`).
    pub fn relatedFrom(self: *const Registry, comptime T: type, target: EntityHandle) RelationshipSet(T).Iterator {
        const set = self.setOf(T) catch std.debug.panic("relationship {s} is not registered", .{@typeName(T)});
        return set.relatedFrom(target);
    }

    /// Plans the remapped copies of every registered relationship's edges whose source is in `map`, for all
    /// relation types (see `remapEdges`), and appends them to `out`. Pure: no set is modified. Connect the result with
    /// `connectPlanned`. On error `out` may hold partial output from earlier relations; discard it. Visibility gates do
    /// not filter the plan: edges of hidden entities are planned like any other. Edge endpoints need no liveness check
    /// here, because an attached set removes the edges of a despawned entity, so every stored endpoint is alive.
    pub fn planRemap(
        self: *const Registry,
        allocator: std.mem.Allocator,
        map: *const EntityRemap,
        policy: ExternalRefPolicy,
        out: *std.ArrayList(PlannedEdge),
    ) RemapError!void {
        if (policy == .defer_resolution) return error.DeferredResolutionUnsupported;
        var it = self.entries.valueIterator();
        while (it.next()) |entry| try entry.ops.plan(allocator, entry.set, entry.ops, map, policy, out);
    }

    /// Unloads every relation registered for `owner`: its edges are removed through the despawn path, its World observer
    /// is detached and the type is unregistered, so no edge or callback of it survives. Returns the number of edges removed.
    ///
    /// Unload rule: a relation with `on_owner_unload = .detach` (the default) is removed with its owner even when another
    /// owner's relation shares an endpoint with its edges. A relation with `on_owner_unload = .reject` refuses the unload
    /// with `error.RelationshipInUse` while any relation of another owner, the core (owner 0) included, has an edge that
    /// shares an endpoint with one of its edges. Nothing changes on refusal. Fails with `error.RelationRemovalRefused` while
    /// `removals_frozen` is set and the owner has relations.
    pub fn unloadOwner(self: *Registry, owner: u64) UnloadError!usize {
        if (self.removals_frozen and self.findOwned(owner) != null) return error.RelationRemovalRefused;
        if (self.isSharedWithOtherOwner(owner)) return error.RelationshipInUse;
        return self.removeOwned(owner);
    }

    /// Same as `unloadOwner` without the `.reject` rule: every relation of `owner` is removed even when another owner still
    /// shares an endpoint with it. Used where all owners leave together: App shutdown and failed initialization destroy every
    /// entity before plugin stop and rollback hooks run, so no edge is left for the rule to refuse, and those hooks cannot
    /// return an error. Fails with `error.RelationRemovalRefused` while `removals_frozen` is set and the owner has relations.
    pub fn unloadOwnerUnchecked(self: *Registry, owner: u64) error{RelationRemovalRefused}!usize {
        if (self.removals_frozen and self.findOwned(owner) != null) return error.RelationRemovalRefused;
        return self.removeOwned(owner);
    }

    /// Removes every entry of `owner` without any check; the caller has validated the unload.
    fn removeOwned(self: *Registry, owner: u64) usize {
        var removed: usize = 0;
        while (self.findOwned(owner)) |key| {
            const entry = self.entries.fetchRemove(key).?.value;
            removed += entry.ops.remove_all(entry.set);
            entry.ops.destroy(self.allocator, entry.set);
        }
        return removed;
    }

    /// Key of the first entry registered for `owner`, or null.
    fn findOwned(self: *const Registry, owner: u64) ?usize {
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.owner == owner) return entry.key_ptr.*;
        }
        return null;
    }

    /// Whether a `.reject` relation of `owner` has an edge whose endpoint is also an endpoint of an edge of another owner's
    /// relation. Never allocates.
    fn isSharedWithOtherOwner(self: *const Registry, owner: u64) bool {
        var owned_it = self.entries.valueIterator();
        while (owned_it.next()) |owned| {
            if (owned.owner != owner or owned.unload_policy != .reject) continue;
            for (0..owned.ops.edge_count(owned.set)) |index| {
                const edge = owned.ops.edge_endpoints(owned.set, index);
                var other_it = self.entries.valueIterator();
                while (other_it.next()) |other| {
                    if (other.owner == owner) continue;
                    if (other.ops.has_edges(other.set, edge.source) or other.ops.has_edges(other.set, edge.target)) return true;
                }
            }
        }
        return false;
    }

    /// Whether any registered relationship has an edge that starts or ends at `entity`. Despawning such an entity
    /// would remove those edges. Never allocates.
    pub fn hasEdgesOf(self: *const Registry, entity: EntityHandle) bool {
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.ops.has_edges(entry.value_ptr.set, entity)) return true;
        }
        return false;
    }

    /// Copies, into `out`, the state that a frozen tick can change: every edge and the detach marks of each registered
    /// relationship, one `SetCopy` per relationship in registry order, each tagged with its stable id. The copies keep
    /// their buffers between captures. Errors: `OutOfMemory`.
    pub fn captureState(self: *const Registry, allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(SetCopy)) std.mem.Allocator.Error!void {
        var it = self.entries.iterator();
        var index: usize = 0;
        while (it.next()) |entry| : (index += 1) {
            if (index == out.items.len) try out.append(allocator, .{});
            const copy = &out.items[index];
            copy.key = entry.key_ptr.*;
            copy.id = entry.value_ptr.id;
            try entry.value_ptr.ops.capture(entry.value_ptr.set, allocator, copy);
        }
        // `unloadOwner` can have removed relations since the last capture; their copies must not be restored.
        for (out.items[index..]) |*stale| stale.deinit(allocator);
        out.shrinkRetainingCapacity(index);
    }

    /// Undoes the changes that a frozen tick made since `captureState` produced `copies`: removes the edges it added and
    /// restores the detach marks. Never allocates. Call it after the tick, and only with copies of this registry; a copy
    /// whose id differs from its entry's id is a caller bug.
    pub fn restoreState(self: *const Registry, copies: []const SetCopy) void {
        for (copies) |*copy| {
            const entry = self.entries.get(copy.key) orelse unreachable;
            std.debug.assert(std.mem.eql(u8, entry.id, copy.id));
            entry.ops.restore(entry.set, copy);
        }
    }
};
