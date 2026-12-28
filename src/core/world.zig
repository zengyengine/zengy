//! Generational ECS World Facade (`core/world`).
//!
//! Provides the public entity-component-system contract (`World`, `EntityHandle`,
//! `EntityGuid`, `WorldId`, `ComponentTypeId`, `Query`) without exposing any
//! third-party ECS types or raw internal pointers (ADR-007).
//!
//! Memory & Safety Guarantees:
//! - `EntityHandle` packs `(index: u32, generation: u32)`; despawning bumps generation
//!   so stale handles are deterministically rejected by `isAlive()`, `get()`, and `set()`.
//! - Each component type is stored in a dense sparse-set `ComponentPool` whose backing is
//!   `max_component_alignment` (64) aligned; larger or non-power-of-two alignments are rejected.
//! - A per-entity membership bitset records which pools hold the entity, so `despawn`
//!   visits only the pools actually present instead of every registered pool.
//! - Change tracking is opt-in per component (`enableChangeTracking`); `Query` filters
//!   `.added`/`.changed` compare against the running system's last-run tick, `.without`
//!   excludes, and `.optional` exposes `Row.optional(T)`.
//! - Pointers from `get`/`getRaw`/`Query` rows are valid only until the next structural
//!   mutation (`spawn`, `despawn`, `set` of a new component, `remove`, `CommandBuffer.apply`);
//!   never store them across stages. Mutable access marks tracked components as changed.
//! - The top 8 bits of a handle's generation carry `WorldId.index & 0xFF`, so a handle from another
//!   World is rejected by `isAlive`/`get`/`set` (worlds sharing those 8 bits cannot tell each other apart).
//! - `SystemContext.removedSince(T)` uses a per-system cursor; the scheduler prunes logs against
//!   recurring-stage consumers and advances cursors for stages skipped by fixed-only stepping.
//! - `active_queries` tracks open iterators and rejects structural mutations (`spawn`,
//!   `despawn`, `set`, `remove`) while a query is active; use `CommandBuffer` instead.

const std = @import("std");
const tasks_mod = @import("tasks.zig");
const resources = @import("resources.zig");
const entity_clone = @import("entity_clone.zig");
const relationships = @import("relationships.zig");

/// Generational identifier distinguishing separate `World` instances.
pub const WorldId = packed struct(u64) {
    index: u32,
    generation: u32,
};

/// Generational 64-bit entity handle; `generation == 0` marks invalid/pending handles.
pub const EntityHandle = packed struct(u64) {
    index: u32,
    generation: u32,

    /// Sentinel handle (`index == maxInt(u32)`, `generation == 0`) representing no entity.
    pub const invalid: EntityHandle = .{
        .index = std.math.maxInt(u32),
        .generation = 0,
    };

    /// Returns `true` if this handle is neither the sentinel index nor generation `0`.
    pub fn isValid(self: EntityHandle) bool {
        return self.index != std.math.maxInt(u32) and self.generation != 0;
    }

    /// Bit-casts the packed `(index, generation)` handle into a raw `u64`.
    pub fn toU64(self: EntityHandle) u64 {
        return @bitCast(self);
    }

    /// Bit-casts a raw `u64` back into an `EntityHandle`.
    pub fn fromU64(raw: u64) EntityHandle {
        return @bitCast(raw);
    }
};

/// Shared query-visibility gate for entities staged as one logical activation group.
/// It is one of the two default query filters, beside disabling components such as `Disabled`: a gate hides a
/// whole group and opens it with one store, a disabling component hides one entity. A query that lists
/// `VisibilityGate` in `.allow` also sees entities behind inactive gates. The gate filters ECS queries only. Relationship edges, relationship traversal, cycle checks and entity clones
/// ignore it, so a hidden entity keeps and traverses its edges. Change `active` only at a scheduler boundary;
/// query readers use acquire loads.
pub const VisibilityGate = struct {
    active: bool = false,

    /// Publishes the gate state to concurrent query readers.
    pub fn setActive(self: *VisibilityGate, active: bool) void {
        @atomicStore(bool, &self.active, active, .release);
    }

    /// Returns whether entities using this gate participate in queries.
    pub fn isActive(self: *const VisibilityGate) bool {
        return @atomicLoad(bool, &self.active, .acquire);
    }
};

/// Marker component that disables an entity: default queries skip every entity holding it.
///
/// Insert it (`World.set(entity, Disabled, .{})` or `CommandBuffer`) to take an entity out of every system
/// that does not ask for disabled entities, and remove it to bring the entity back. The entity stays alive:
/// handles, direct access (`get`, `getConst`, `has`), relationships, clones and world serialization are not
/// affected, and its children are not disabled with it. A query sees disabled entities only when it names
/// `Disabled` in a term (`read`, `write`, `optional`, `any_of`, `without`, `added`, `changed`) or in `allow`.
/// `Disabled` is the built-in disabling component; `World.registerDisablingComponent` adds others.
pub const Disabled = struct {};

/// Most disabling components a World tracks, `Disabled` included.
pub const max_disabling_components = 8;

/// Persistent 128-bit entity identifier preserved across scene snapshots.
pub const EntityGuid = u128;
/// Deterministic hash identifier for a component type.
pub const ComponentTypeId = u64;

const ABSENT_INDEX: u32 = std.math.maxInt(u32);

/// Largest component alignment supported by pool backing storage (bytes).
pub const max_component_alignment: usize = 64;

/// One logged component removal (see `World.removedSince`). `entity` is stale by now.
pub const RemovedRecord = struct {
    entity: EntityHandle,
    tick: u64,
};

/// Lifecycle events emitted by component insertions, replacements, removals, and despawns.
pub const ComponentHookKind = enum { add, insert, replace, remove, despawn };

/// Non-fallible lifecycle notification. `value` refers to component bytes that are valid only
/// during the callback; `world` is read-only so a hook cannot invalidate the mutation in flight.
pub const ComponentHookContext = struct {
    world: *const World,
    entity: EntityHandle,
    type_id: ComponentTypeId,
    kind: ComponentHookKind,
    value: []const u8,
};

fn validateComponentBundle(comptime Bundle: type) void {
    if (@typeInfo(Bundle) != .@"struct") @compileError("Component bundles must be structs");
    const field_types = @typeInfo(Bundle).@"struct".field_types;
    inline for (field_types, 0..) |field_type, index| {
        inline for (field_types[0..index]) |previous_type| {
            if (previous_type == field_type) {
                @compileError("Component bundles cannot contain the same component type twice");
            }
        }
    }
}

/// Optional component lifecycle callbacks. Callbacks cannot fail, so component mutations remain
/// infallible after their storage has been prepared.
pub const ComponentHookFn = *const fn (*ComponentHookContext) void;

/// Lifecycle callbacks associated with a component pool.
pub const ComponentHooks = struct {
    on_add: ?ComponentHookFn = null,
    on_insert: ?ComponentHookFn = null,
    on_replace: ?ComponentHookFn = null,
    on_remove: ?ComponentHookFn = null,
    on_despawn: ?ComponentHookFn = null,
};

/// Type-erased setter used to route raw integrations through typed component requirements.
pub const ComponentSetBytesFn = *const fn (*World, EntityHandle, []const u8) anyerror!void;

/// Schema metadata used to register and validate component pools (name, size, alignment, version).
pub const ComponentDescriptor = struct {
    name: []const u8,
    size: usize,
    alignment: usize = 16,
    schema_version: u32 = 1,
    hooks: ComponentHooks = .{},
    set_bytes_fn: ?ComponentSetBytesFn = null,
    /// Components with the same group are mutually exclusive: an entity holds at most one of them, and writing one
    /// removes the other. Typed components declare `pub const exclusive_group = Marker;`, where `Marker` is any
    /// type, and its `World.comptimeTypeId` is the group.
    exclusive_group: ?ComponentTypeId = null,
    /// When true, the component may be replaced with `set` / `setRaw` but not mutated in place.
    /// Typed components declare `pub const immutable = true`.
    immutable: bool = false,
};

fn typedSetBytes(comptime T: type) ComponentSetBytesFn {
    return struct {
        fn set(world: *World, entity: EntityHandle, bytes: []const u8) anyerror!void {
            if (bytes.len != @sizeOf(T)) return error.ComponentSizeMismatch;
            var value: T = undefined;
            @memcpy(std.mem.asBytes(&value), bytes);
            try world.set(entity, T, value);
        }
    }.set;
}

fn typedComponentHook(comptime T: type, comptime decl_name: []const u8) ?ComponentHookFn {
    if (!@hasDecl(T, decl_name)) return null;
    return struct {
        fn invoke(ctx: *ComponentHookContext) void {
            @field(T, decl_name)(ctx);
        }
    }.invoke;
}

const ComponentPool = struct {
    type_id: ComponentTypeId,
    name: []const u8,
    elem_size: usize,
    elem_align: usize,
    schema_version: u32,
    stride: usize,
    /// Dense index of this pool in `World.pool_list`; also its membership bit position.
    pool_index: u32 = 0,
    sparse: std.ArrayList(u32),
    dense_entities: std.ArrayList(EntityHandle),
    dense_bytes: std.array_list.Aligned(u8, .@"64"),
    /// Opt-in change tracking (`World.enableChangeTracking`): per-dense-slot tick of the last
    /// add / last mutation. Empty (and unused) while `tracked` is false.
    tracked: bool = false,
    added_ticks: std.ArrayList(u64) = .empty,
    changed_ticks: std.ArrayList(u64) = .empty,
    /// Upper bound of `added_ticks`. A query with an `.added` term skips the pool when nothing was added since.
    last_added_tick: u64 = 0,
    /// Upper bound of `changed_ticks`, kept by `stampChanged`. It may stay above the real maximum after a removal, a
    /// rollback or a restore, which costs one scan and never hides a change.
    last_changed_tick: u64 = 0,
    /// Components removed (or despawned) while tracked; consumed through `World.removedSince`.
    removed_log: std.ArrayList(RemovedRecord) = .empty,
    hooks: ComponentHooks = .{},
    set_bytes_fn: ?ComponentSetBytesFn = null,
    /// See `ComponentDescriptor.exclusive_group`.
    exclusive_group: ?ComponentTypeId = null,
    /// See `ComponentDescriptor.immutable`.
    immutable: bool = false,
    /// True after `World.retireDynamicComponent`. The pool stays in `pool_list` so membership bit
    /// positions of later pools do not move, and it is omitted from `pools`.
    retired: bool = false,

    fn init(
        allocator: std.mem.Allocator,
        type_id: ComponentTypeId,
        name: []const u8,
        elem_size: usize,
        elem_align: usize,
        schema_version: u32,
        hooks: ComponentHooks,
        set_bytes_fn: ?ComponentSetBytesFn,
    ) !ComponentPool {
        const safe_align = if (elem_align == 0) 1 else elem_align;
        const stride = if (elem_size == 0) 0 else blk: {
            const sum = std.math.add(usize, elem_size, safe_align - 1) catch return error.ComponentSizeOverflow;
            break :blk sum & ~(safe_align - 1);
        };
        const name_copy = try allocator.dupe(u8, name);
        return .{
            .type_id = type_id,
            .name = name_copy,
            .elem_size = elem_size,
            .elem_align = safe_align,
            .schema_version = schema_version,
            .stride = stride,
            .sparse = .empty,
            .dense_entities = .empty,
            .dense_bytes = .empty,
            .hooks = hooks,
            .set_bytes_fn = set_bytes_fn,
        };
    }

    fn invokeHook(self: *ComponentPool, world: *const World, entity: EntityHandle, kind: ComponentHookKind, value: []const u8) void {
        const callback = switch (kind) {
            .add => self.hooks.on_add,
            .insert => self.hooks.on_insert,
            .replace => self.hooks.on_replace,
            .remove => self.hooks.on_remove,
            .despawn => self.hooks.on_despawn,
        } orelse return;
        var ctx = ComponentHookContext{
            .world = world,
            .entity = entity,
            .type_id = self.type_id,
            .kind = kind,
            .value = value,
        };
        callback(&ctx);
    }

    fn deinit(self: *ComponentPool, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        self.sparse.deinit(allocator);
        self.dense_entities.deinit(allocator);
        self.dense_bytes.deinit(allocator);
        self.added_ticks.deinit(allocator);
        self.changed_ticks.deinit(allocator);
        self.removed_log.deinit(allocator);
    }

    /// Records a change of dense slot `dense` at `tick`, in the slot and in the pool summary. Rows of one query may be
    /// written by several tasks at once (`Query.parIter`), so the summary is atomic; after the first write of a tick
    /// it is only read.
    inline fn stampChanged(self: *ComponentPool, dense: usize, tick: u64) void {
        self.changed_ticks.items[dense] = tick;
        if (@atomicLoad(u64, &self.last_changed_tick, .monotonic) < tick) _ = @atomicRmw(u64, &self.last_changed_tick, .Max, tick, .monotonic);
    }

    /// Reserves room for one removal record so `remove` itself can never fail.
    fn reserveRemoval(self: *ComponentPool, allocator: std.mem.Allocator) !void {
        if (self.tracked) try self.removed_log.ensureUnusedCapacity(allocator, 1);
    }

    /// Starts tracking; components that already exist are stamped with tick 0 (never "new").
    fn enableTracking(self: *ComponentPool, allocator: std.mem.Allocator) !void {
        if (self.tracked) return;
        const n = self.dense_entities.items.len;
        try self.added_ticks.resize(allocator, n);
        errdefer self.added_ticks.clearRetainingCapacity();
        try self.changed_ticks.resize(allocator, n);
        @memset(self.added_ticks.items, 0);
        @memset(self.changed_ticks.items, 0);
        self.tracked = true;
    }

    /// Pre-allocates room for `extra` more components and for sparse index `max_entity_index`
    /// so the following `setBytes` calls cannot fail with OutOfMemory.
    fn reserve(self: *ComponentPool, allocator: std.mem.Allocator, extra: usize, max_entity_index: u32) !void {
        try self.ensureSparse(allocator, max_entity_index);
        const total = std.math.add(usize, self.dense_entities.items.len, extra) catch return error.ComponentSizeOverflow;
        try self.dense_entities.ensureTotalCapacity(allocator, total);
        if (self.stride > 0) {
            const bytes = std.math.mul(usize, total, self.stride) catch return error.ComponentSizeOverflow;
            try self.dense_bytes.ensureTotalCapacity(allocator, bytes);
        }
        if (self.tracked) {
            try self.added_ticks.ensureTotalCapacity(allocator, total);
            try self.changed_ticks.ensureTotalCapacity(allocator, total);
        }
    }

    fn ensureSparse(self: *ComponentPool, allocator: std.mem.Allocator, entity_index: u32) !void {
        const old_len = self.sparse.items.len;
        if (old_len <= entity_index) {
            const new_len = @as(usize, entity_index) + 1;
            try self.sparse.resize(allocator, new_len);
            @memset(self.sparse.items[old_len..new_len], ABSENT_INDEX);
        }
    }

    fn has(self: *const ComponentPool, entity: EntityHandle) bool {
        if (entity.index >= self.sparse.items.len) return false;
        const dense_idx = self.sparse.items[entity.index];
        if (dense_idx == ABSENT_INDEX) return false;
        return self.dense_entities.items[dense_idx].generation == entity.generation;
    }

    fn getBytes(self: *ComponentPool, entity: EntityHandle) ?[]u8 {
        if (!self.has(entity)) return null;
        const dense_idx = self.sparse.items[entity.index];
        if (self.stride == 0) return &.{};
        const start = @as(usize, dense_idx) * self.stride;
        return self.dense_bytes.items[start .. start + self.elem_size];
    }

    /// Returns an immutable byte slice for `entity`'s component, or `null` if absent.
    pub fn getBytesConst(self: *const ComponentPool, entity: EntityHandle) ?[]const u8 {
        if (!self.has(entity)) return null;
        const dense_idx = self.sparse.items[entity.index];
        if (self.stride == 0) return &.{};
        const start = @as(usize, dense_idx) * self.stride;
        return self.dense_bytes.items[start .. start + self.elem_size];
    }

    /// Position of `bytes` inside the dense storage, or null when it lives elsewhere.
    fn offsetInStorage(self: *const ComponentPool, bytes: []const u8) ?usize {
        const base = @intFromPtr(self.dense_bytes.items.ptr);
        const start = @intFromPtr(bytes.ptr);
        if (start < base or start - base >= self.dense_bytes.items.len) return null;
        return start - base;
    }

    /// Stores `bytes` for `entity`. `bytes` may be a slice of this pool: growing the storage can move it, so an
    /// insert finds the source again by position.
    fn setBytes(self: *ComponentPool, allocator: std.mem.Allocator, entity: EntityHandle, bytes: []const u8, tick: u64) !void {
        if (bytes.len != self.elem_size) return error.ComponentSizeMismatch;
        try self.ensureSparse(allocator, entity.index);

        const existing = self.sparse.items[entity.index];
        if (existing != ABSENT_INDEX and self.dense_entities.items[existing].generation == entity.generation) {
            if (self.stride > 0) {
                const start = @as(usize, existing) * self.stride;
                @memmove(self.dense_bytes.items[start .. start + self.elem_size], bytes);
            }
            if (self.tracked) self.stampChanged(existing, tick);
            return;
        }

        if (self.tracked) {
            try self.added_ticks.ensureUnusedCapacity(allocator, 1);
            try self.changed_ticks.ensureUnusedCapacity(allocator, 1);
        }
        const new_dense: u32 = @intCast(self.dense_entities.items.len);
        try self.dense_entities.append(allocator, entity);
        errdefer _ = self.dense_entities.pop();

        if (self.stride > 0) {
            const old_len = self.dense_bytes.items.len;
            const new_len = std.math.add(usize, old_len, self.stride) catch return error.ComponentSizeOverflow;
            const aliased = self.offsetInStorage(bytes);
            try self.dense_bytes.resize(allocator, new_len);
            const source = if (aliased) |offset| self.dense_bytes.items[offset..][0..self.elem_size] else bytes;
            @memset(self.dense_bytes.items[old_len..new_len], 0);
            @memcpy(self.dense_bytes.items[old_len .. old_len + self.elem_size], source);
        }

        if (self.tracked) {
            self.added_ticks.appendAssumeCapacity(tick);
            self.changed_ticks.appendAssumeCapacity(tick);
            self.last_added_tick = @max(self.last_added_tick, tick);
            self.stampChanged(new_dense, tick);
        }
        self.sparse.items[entity.index] = new_dense;
    }

    /// Removes `entity`'s component. For tracked pools a record is logged at `tick`; callers must
    /// have called `reserveRemoval` first.
    pub fn remove(self: *ComponentPool, entity: EntityHandle, tick: u64) bool {
        return self.removeInternal(entity, tick);
    }

    fn removeWithoutLog(self: *ComponentPool, entity: EntityHandle) bool {
        return self.removeInternal(entity, null);
    }

    fn removeInternal(self: *ComponentPool, entity: EntityHandle, tick: ?u64) bool {
        if (!self.has(entity)) return false;
        if (self.tracked) {
            if (tick) |remove_tick| self.removed_log.appendAssumeCapacity(.{ .entity = entity, .tick = remove_tick });
        }
        const dense_idx = self.sparse.items[entity.index];
        const last_idx: u32 = @intCast(self.dense_entities.items.len - 1);

        if (dense_idx != last_idx) {
            const last_entity = self.dense_entities.items[last_idx];
            self.dense_entities.items[dense_idx] = last_entity;
            self.sparse.items[last_entity.index] = dense_idx;

            if (self.stride > 0) {
                const dst_start = @as(usize, dense_idx) * self.stride;
                const src_start = @as(usize, last_idx) * self.stride;
                @memcpy(
                    self.dense_bytes.items[dst_start .. dst_start + self.stride],
                    self.dense_bytes.items[src_start .. src_start + self.stride],
                );
            }
        }

        _ = self.dense_entities.pop();
        if (self.tracked) {
            _ = self.added_ticks.swapRemove(dense_idx);
            _ = self.changed_ticks.swapRemove(dense_idx);
        }
        if (self.stride > 0) {
            self.dense_bytes.items.len -= self.stride;
        }
        self.sparse.items[entity.index] = ABSENT_INDEX;
        return true;
    }
};

/// Generational ECS container owning entity lifecycles and sparse-set component pools.
pub const World = struct {
    /// Identifier returned by `addDespawnObserver`.
    pub const DespawnObserverId = u64;
    /// Callback fired immediately before an entity's component storage is erased.
    pub const DespawnObserverFn = *const fn (user_data: ?*anyopaque, entity: EntityHandle) void;

    const DespawnObserver = struct {
        id: DespawnObserverId,
        callback: DespawnObserverFn,
        user_data: ?*anyopaque,
        pending_remove: bool = false,
    };

    allocator: std.mem.Allocator,
    id: WorldId,
    generations: std.ArrayList(u32),
    alive_flags: std.ArrayList(bool),
    visibility_gates: std.ArrayList(?*VisibilityGate),
    free_indices: std.ArrayList(u32),
    free_list_rebuild_needed: bool = false,
    guids: std.ArrayList(EntityGuid),
    guid_to_entity: std.AutoHashMapUnmanaged(EntityGuid, EntityHandle) = .empty,
    /// Entries removed from `guid_to_entity` since its last tombstone purge (see `putGuidEntryAssumeCapacity`).
    guid_tombstones: usize = 0,
    next_guid: u128,
    /// References in arrival order. A forgotten one has owner GUID 0 until the next `compactPendingReferences`.
    pending_entity_references: std.ArrayList(PendingEntityReference) = .empty,
    /// For each reference, the next one of the same owner, or `no_pending_reference`.
    pending_reference_links: std.ArrayList(u32) = .empty,
    pending_reference_owners: std.AutoHashMapUnmanaged(EntityGuid, PendingReferenceChain) = .empty,
    forgotten_pending_references: usize = 0,
    /// Pending references dropped because their owner lost the component or the field does not fit in it
    /// (see `resolvePendingEntityReferences`).
    dropped_entity_references: u64 = 0,
    pools: std.AutoHashMapUnmanaged(ComponentTypeId, *ComponentPool),
    /// Pools in registration order; index == `ComponentPool.pool_index`.
    pool_list: std.ArrayList(*ComponentPool),
    /// Flat per-entity membership bitset: `membership_words` u64 words per entity slot.
    membership: std.ArrayList(u64),
    membership_words: usize,
    name_to_type: std.StringHashMapUnmanaged(ComponentTypeId),
    despawn_observers: std.ArrayList(DespawnObserver),
    next_despawn_observer_id: DespawnObserverId = 1,
    despawn_observer_dispatch_depth: u32 = 0,
    /// The relation registry of this World (`core/relationships.zig`). Its sets attach to this World, so a
    /// despawn removes their edges without mutating the World. The scene hierarchy (`scene.graph.ChildOf`) and
    /// App relations share this one registry. Owned by the World: `deinit` detaches and frees it.
    relations: relationships.Registry,
    active_queries: u32,
    /// Open `DynamicQuery` iterators. They count toward `active_queries`, and `retireDynamicComponent`
    /// may run while only these queries are open: the next read then fails with `QuerySchemaInvalid`.
    dynamic_queries: u32 = 0,
    entity_count: usize,
    /// True while the scheduler runs systems concurrently: every mutating `World` API (including
    /// `set` over existing components) fails with `error.MutationDuringParallelPhase`, so parallel
    /// systems can only read, write through query rows / `get`, and record `CommandBuffer` commands.
    parallel_phase: bool = false,
    /// High 8 bits of every generation this world hands out (`WorldId.index & 0xFF`), so a handle
    /// minted by another world never validates here. World index 0 uses tag 0, which keeps its
    /// handles identical to untagged ones. Worlds whose ids differ only above 8 bits share a tag.
    gen_tag: u32,
    /// Monotonic change-detection clock; see `advanceTick`.
    tick: u64 = 1,
    /// Bumped when a component schema is registered or retired. Dynamic queries capture it and
    /// refuse to iterate after a schema they named disappears.
    schema_epoch: u64 = 1,
    /// Tick after which `.added`/`.changed` query filters match. The scheduler sets this to the
    /// running system's previous run tick; outside systems it is 0 (everything counts as new).
    query_since: u64 = 0,
    /// Components that hide an entity from default queries (`registerDisablingComponent`). `Disabled` is
    /// always the first entry. Pools are looked up when a query opens, so a type need not be registered yet.
    disabling_components: [max_disabling_components]ComponentTypeId = initialDisablingComponents(),
    disabling_component_count: usize = 1,

    /// Initializes an empty `World` tagged with `id.index & 0xFF` and starting at tick `1`.
    pub fn init(allocator: std.mem.Allocator, id: WorldId) World {
        return .{
            .allocator = allocator,
            .id = id,
            .generations = .empty,
            .alive_flags = .empty,
            .visibility_gates = .empty,
            .free_indices = .empty,
            .guids = .empty,
            .guid_to_entity = .empty,
            .next_guid = 1,
            .pending_entity_references = .empty,
            .pools = .empty,
            .pool_list = .empty,
            .membership = .empty,
            .membership_words = 1,
            .name_to_type = .empty,
            .despawn_observers = .empty,
            .relations = relationships.Registry.init(allocator),
            .active_queries = 0,
            .entity_count = 0,
            .gen_tag = (id.index & 0xFF) << 24,
        };
    }

    /// Destroys all live entities (invoking hooks and observers) and frees all pools and bookkeeping.
    pub fn deinit(self: *World) void {
        self.destroyEntities();
        // Relation sets detach their despawn observers here, before the observer list is checked and freed.
        self.relations.deinit();
        std.debug.assert(self.despawn_observer_dispatch_depth == 0);
        std.debug.assert(self.despawn_observers.items.len == 0);
        for (self.pool_list.items) |pool_ptr| {
            pool_ptr.deinit(self.allocator);
            self.allocator.destroy(pool_ptr);
        }
        self.pools.deinit(self.allocator);
        self.pool_list.deinit(self.allocator);
        self.membership.deinit(self.allocator);

        var name_it = self.name_to_type.keyIterator();
        while (name_it.next()) |key| {
            self.allocator.free(key.*);
        }
        self.name_to_type.deinit(self.allocator);
        self.despawn_observers.deinit(self.allocator);

        self.generations.deinit(self.allocator);
        self.alive_flags.deinit(self.allocator);
        self.visibility_gates.deinit(self.allocator);
        self.free_indices.deinit(self.allocator);
        self.guids.deinit(self.allocator);
        self.guid_to_entity.deinit(self.allocator);
        self.pending_entity_references.deinit(self.allocator);
        self.pending_reference_links.deinit(self.allocator);
        self.pending_reference_owners.deinit(self.allocator);
    }

    /// Runs removal/despawn hooks for every live entity while its services are still available.
    /// Removes all entity components and retains registered pools. If bookkeeping allocation
    /// fails, slot reuse is rebuilt on the next spawn after the allocator becomes available.
    pub fn destroyEntities(self: *World) void {
        std.debug.assert(@atomicLoad(u32, &self.active_queries, .acquire) == 0);
        std.debug.assert(!@atomicLoad(bool, &self.parallel_phase, .acquire));
        std.debug.assert(self.despawn_observer_dispatch_depth == 0);
        self.forgetPendingReferencesOfVisibleOwners();
        // Make each subsequent despawn allocation-free. This API is used for terminal cleanup
        // and cannot report allocation failure, so preserve the invariant or fail loudly.
        self.reserveDespawns(self.entity_count) catch {
            // `destroyEntities` cannot report allocation failure. Keep the world structurally
            // valid even when a failing allocator prevents removal-log/free-list growth.
            self.destroyEntitiesWithoutAllocations();
            return;
        };
        for (self.alive_flags.items, 0..) |alive, index| {
            if (!alive) continue;
            const entity = EntityHandle{ .index = @intCast(index), .generation = self.generations.items[index] };
            // Every entity goes, so the relation target policies (cascade, reject) do not apply here.
            _ = self.despawnUnchecked(entity) catch unreachable;
        }
    }

    fn destroyEntitiesWithoutAllocations(self: *World) void {
        self.free_indices.clearRetainingCapacity();
        self.free_list_rebuild_needed = true;
        for (self.alive_flags.items, 0..) |alive, index| {
            if (!alive) continue;
            const entity = EntityHandle{ .index = @intCast(index), .generation = self.generations.items[index] };
            const row = self.membershipRow(entity.index);
            for (row, 0..) |word, word_index| {
                var bits = word;
                while (bits != 0) {
                    const bit = @ctz(bits);
                    bits &= bits - 1;
                    const pool = self.pool_list.items[word_index * 64 + bit];
                    if (pool.getBytes(entity)) |bytes| {
                        pool.invokeHook(self, entity, .remove, bytes);
                        pool.invokeHook(self, entity, .despawn, bytes);
                    }
                }
            }
            self.notifyDespawnObservers(entity);
            for (row, 0..) |*word, word_index| {
                var bits = word.*;
                while (bits != 0) {
                    const bit = @ctz(bits);
                    bits &= bits - 1;
                    _ = self.pool_list.items[word_index * 64 + bit].removeWithoutLog(entity);
                }
                word.* = 0;
            }
            self.alive_flags.items[index] = false;
            self.removeGuidEntry(self.guids.items[index]);
            self.visibility_gates.items[index] = null;
            var low = (self.generations.items[index] +% 1) & 0x00FF_FFFF;
            if (low == 0) low = 1;
            self.generations.items[index] = self.gen_tag | low;
            self.entity_count -= 1;
        }
    }

    /// Fails when a structural mutation is not allowed right now (open query or parallel phase).
    pub fn checkMutable(self: *const World) !void {
        if (@atomicLoad(u32, &self.active_queries, .acquire) > 0) return error.MutationDuringActiveQuery;
        if (@atomicLoad(bool, &self.parallel_phase, .acquire)) return error.MutationDuringParallelPhase;
        if (self.despawn_observer_dispatch_depth > 0) return error.MutationDuringDespawnObserver;
    }

    /// Registers a non-fallible callback for entity despawns. Callbacks run in registration order
    /// after all removal-log capacity is reserved and before component storage is erased. A callback
    /// may update external indexes but must not mutate this World. User data must remain valid until
    /// the observer is removed.
    pub fn addDespawnObserver(
        self: *World,
        callback: DespawnObserverFn,
        user_data: ?*anyopaque,
    ) !DespawnObserverId {
        try self.checkMutable();
        if (self.next_despawn_observer_id == std.math.maxInt(DespawnObserverId)) {
            return error.DespawnObserverIdExhausted;
        }
        const id = self.next_despawn_observer_id;
        try self.despawn_observers.append(self.allocator, .{
            .id = id,
            .callback = callback,
            .user_data = user_data,
        });
        self.next_despawn_observer_id += 1;
        return id;
    }

    /// Removes a despawn callback. During dispatch, removal is deferred until callbacks unwind.
    pub fn removeDespawnObserver(self: *World, id: DespawnObserverId) bool {
        for (self.despawn_observers.items, 0..) |*observer, index| {
            if (observer.id != id or observer.pending_remove) continue;
            if (self.despawn_observer_dispatch_depth > 0) {
                observer.pending_remove = true;
            } else {
                _ = self.despawn_observers.orderedRemove(index);
            }
            return true;
        }
        return false;
    }

    fn notifyDespawnObservers(self: *World, entity: EntityHandle) void {
        const visible_count = self.despawn_observers.items.len;
        self.despawn_observer_dispatch_depth += 1;
        defer {
            self.despawn_observer_dispatch_depth -= 1;
            if (self.despawn_observer_dispatch_depth == 0) self.sweepDespawnObservers();
        }
        var index: usize = 0;
        while (index < visible_count and index < self.despawn_observers.items.len) : (index += 1) {
            const observer = self.despawn_observers.items[index];
            if (!observer.pending_remove) observer.callback(observer.user_data, entity);
        }
    }

    fn sweepDespawnObservers(self: *World) void {
        var index: usize = 0;
        while (index < self.despawn_observers.items.len) {
            if (self.despawn_observers.items[index].pending_remove) {
                _ = self.despawn_observers.orderedRemove(index);
            } else {
                index += 1;
            }
        }
    }

    /// Sets the high 64 bits of every `EntityGuid` this world generates, so GUIDs minted by
    /// different worlds, projects, or streamed cells never collide (`guid = namespace << 64 | seq`).
    /// Must be called before the first spawn (`error.WorldNotEmpty` otherwise).
    pub fn setGuidNamespace(self: *World, namespace: u64) !void {
        if (self.generations.items.len != 0) return error.WorldNotEmpty;
        self.next_guid = (@as(u128, namespace) << 64) | 1;
    }

    /// Computes the deterministic `ComponentTypeId` hash from `@typeName(T)`.
    pub fn comptimeTypeId(comptime T: type) ComponentTypeId {
        // Forced to compile time: typed lookups (`get`, `has`, `set`, queries) would otherwise hash the type
        // name on every call when the optimizer does not fold the hash.
        return comptime blk: {
            @setEvalBranchQuota(100_000);
            break :blk dynamicTypeId(@typeName(T));
        };
    }

    /// Returns the stable runtime descriptor for a Zig component, including its lifecycle hooks.
    pub fn componentDescriptor(comptime T: type) ComponentDescriptor {
        return .{
            .name = @typeName(T),
            .size = @sizeOf(T),
            .alignment = @alignOf(T),
            .schema_version = 1,
            .hooks = .{
                .on_add = typedComponentHook(T, "onAdd"),
                .on_insert = typedComponentHook(T, "onInsert"),
                .on_replace = typedComponentHook(T, "onReplace"),
                .on_remove = typedComponentHook(T, "onRemove"),
                .on_despawn = typedComponentHook(T, "onDespawn"),
            },
            .set_bytes_fn = typedSetBytes(T),
            .exclusive_group = if (@hasDecl(T, "exclusive_group")) comptimeTypeId(T.exclusive_group) else null,
            .immutable = @hasDecl(T, "immutable") and T.immutable,
        };
    }

    /// Computes a deterministic `ComponentTypeId` hash from a runtime component name.
    pub fn dynamicTypeId(name: []const u8) ComponentTypeId {
        return std.hash.Wyhash.hash(0x9e3779b97f4a7c15, name);
    }

    /// Registers Zig component type `T` and returns its `ComponentTypeId` (idempotent if layout matches).
    pub fn registerComponent(self: *World, comptime T: type) !ComponentTypeId {
        return self.registerComponentDescWithId(componentDescriptor(T), comptimeTypeId(T));
    }

    /// Registers or validates a component pool from `desc`, rejecting invalid alignments,
    /// layout/hook mismatches, or new pool allocation during queries/parallel phases.
    pub fn registerComponentDesc(self: *World, desc: ComponentDescriptor) !ComponentTypeId {
        return self.registerComponentDescWithId(desc, dynamicTypeId(desc.name));
    }

    /// `registerComponentDesc` with `tid == dynamicTypeId(desc.name)` already computed.
    fn registerComponentDescWithId(self: *World, desc: ComponentDescriptor, tid: ComponentTypeId) !ComponentTypeId {
        const safe_align = if (desc.alignment == 0) 1 else desc.alignment;
        if (!std.math.isPowerOfTwo(safe_align)) return error.InvalidComponentAlignment;
        if (safe_align > max_component_alignment) return error.UnsupportedComponentAlignment;
        if (self.pools.get(tid)) |existing| {
            if (!std.mem.eql(u8, existing.name, desc.name)) {
                return error.ComponentNameCollision;
            }
            if (existing.elem_size != desc.size or existing.elem_align != safe_align or existing.schema_version != desc.schema_version) {
                return error.ComponentLayoutMismatch;
            }
            if (existing.immutable != desc.immutable) return error.ComponentLayoutMismatch;
            if (existing.retired) return error.ComponentNotRegistered;
            const existing_has_hooks = !std.meta.eql(existing.hooks, .{});
            const requested_has_hooks = !std.meta.eql(desc.hooks, .{});
            if (existing_has_hooks and requested_has_hooks and !std.meta.eql(existing.hooks, desc.hooks)) {
                return error.ComponentHooksMismatch;
            }
            if (!existing_has_hooks and requested_has_hooks) {
                try self.checkMutable();
                existing.hooks = desc.hooks;
            }
            if (existing.set_bytes_fn) |existing_set| {
                if (desc.set_bytes_fn) |requested_set| if (existing_set != requested_set) return error.ComponentLayoutMismatch;
            } else if (desc.set_bytes_fn) |requested_set| {
                try self.checkMutable();
                existing.set_bytes_fn = requested_set;
            }
            if (desc.exclusive_group) |requested_group| {
                if (existing.exclusive_group) |group| {
                    if (group != requested_group) return error.ComponentExclusiveGroupMismatch;
                } else {
                    try self.checkMutable();
                    existing.exclusive_group = requested_group;
                }
            }
            return tid;
        }
        try self.checkMutable();

        const pool_ptr = try self.allocator.create(ComponentPool);
        errdefer self.allocator.destroy(pool_ptr);
        pool_ptr.* = try ComponentPool.init(self.allocator, tid, desc.name, desc.size, safe_align, desc.schema_version, desc.hooks, desc.set_bytes_fn);
        errdefer pool_ptr.deinit(self.allocator);
        pool_ptr.exclusive_group = desc.exclusive_group;
        pool_ptr.immutable = desc.immutable;

        try self.pools.ensureUnusedCapacity(self.allocator, 1);
        try self.pool_list.ensureUnusedCapacity(self.allocator, 1);
        try self.name_to_type.ensureUnusedCapacity(self.allocator, 1);
        try self.growMembership(self.pool_list.items.len + 1);
        const key_copy = try self.allocator.dupe(u8, desc.name);

        pool_ptr.pool_index = @intCast(self.pool_list.items.len);
        self.pool_list.appendAssumeCapacity(pool_ptr);
        self.pools.putAssumeCapacity(tid, pool_ptr);
        self.name_to_type.putAssumeCapacity(key_copy, tid);
        self.schema_epoch +%= 1;
        return tid;
    }

    /// Registers a runtime-sized component pool with default 16-byte alignment and schema version 1.
    pub fn registerDynamicComponent(self: *World, name: []const u8, size: usize) !ComponentTypeId {
        return self.registerComponentDesc(.{
            .name = name,
            .size = size,
            .alignment = 16,
            .schema_version = 1,
        });
    }

    /// Widens the per-entity membership rows so `pool_count` bits fit; no-op when they already do.
    fn growMembership(self: *World, pool_count: usize) !void {
        const rounded_pool_count = std.math.add(usize, pool_count, 63) catch return error.ComponentSizeOverflow;
        const needed = @max(1, rounded_pool_count / 64);
        if (needed <= self.membership_words) return;
        const slots = self.generations.items.len;
        const membership_len = std.math.mul(usize, slots, needed) catch return error.ComponentSizeOverflow;
        var fresh: std.ArrayList(u64) = .empty;
        errdefer fresh.deinit(self.allocator);
        try fresh.resize(self.allocator, membership_len);
        @memset(fresh.items, 0);
        for (0..slots) |i| {
            @memcpy(fresh.items[i * needed ..][0..self.membership_words], self.membership.items[i * self.membership_words ..][0..self.membership_words]);
        }
        self.membership.deinit(self.allocator);
        self.membership = fresh;
        self.membership_words = needed;
    }

    fn membershipRow(self: *const World, entity_index: u32) []u64 {
        return self.membership.items[@as(usize, entity_index) * self.membership_words ..][0..self.membership_words];
    }

    fn markMember(self: *World, entity_index: u32, pool: *const ComponentPool) void {
        self.membershipRow(entity_index)[pool.pool_index / 64] |= @as(u64, 1) << @intCast(pool.pool_index % 64);
    }

    fn clearMember(self: *World, entity_index: u32, pool: *const ComponentPool) void {
        self.membershipRow(entity_index)[pool.pool_index / 64] &= ~(@as(u64, 1) << @intCast(pool.pool_index % 64));
    }

    /// Stores bytes for `entity` in `pool`, updating membership only after the pool mutation succeeded.
    fn storeBytes(self: *World, entity: EntityHandle, pool: *ComponentPool, bytes: []const u8) !void {
        const was_member = pool.has(entity);
        try pool.setBytes(self.allocator, entity, bytes, self.tick);
        if (!was_member) self.markMember(entity.index, pool);
    }

    fn storeBytesWithHooks(self: *World, entity: EntityHandle, pool: *ComponentPool, bytes: []const u8) !void {
        if (bytes.len != pool.elem_size) return error.ComponentSizeMismatch;
        const was_present = pool.has(entity);
        if (was_present) {
            pool.invokeHook(self, entity, .replace, pool.getBytes(entity).?);
        } else if (pool.exclusive_group != null) {
            try pool.reserve(self.allocator, 1, entity.index);
            try self.reserveRivalRemoval(entity, pool);
            self.removeRivals(entity, pool);
        }
        try self.storeBytes(entity, pool, bytes);
        const stored = pool.getBytes(entity).?;
        if (!was_present) pool.invokeHook(self, entity, .add, stored);
        pool.invokeHook(self, entity, .insert, stored);
    }

    /// First pool that shares `pool`'s exclusive group and holds a component of `entity`, `pool` itself excluded.
    fn rivalOf(self: *const World, entity: EntityHandle, pool: *const ComponentPool) ?*ComponentPool {
        const group = pool.exclusive_group orelse return null;
        for (self.membershipRow(entity.index), 0..) |word, wi| {
            var bits = word;
            while (bits != 0) {
                const other = self.pool_list.items[wi * 64 + @ctz(bits)];
                bits &= bits - 1;
                if (other != pool and other.exclusive_group == group and other.has(entity)) return other;
            }
        }
        return null;
    }

    /// Makes room for the removal record of the component that writing `pool` on `entity` will remove. An entity holds at
    /// most one, unless a pool joined its group after it already had components.
    fn reserveRivalRemoval(self: *World, entity: EntityHandle, pool: *const ComponentPool) !void {
        const group = pool.exclusive_group orelse return;
        for (self.membershipRow(entity.index), 0..) |word, wi| {
            var bits = word;
            while (bits != 0) {
                const other = self.pool_list.items[wi * 64 + @ctz(bits)];
                bits &= bits - 1;
                if (other != pool and other.exclusive_group == group) try other.reserveRemoval(self.allocator);
            }
        }
    }

    /// Removes the components of `entity` that exclude `pool`. `reserveRivalRemoval` made room for the records.
    fn removeRivals(self: *World, entity: EntityHandle, pool: *const ComponentPool) void {
        while (self.rivalOf(entity, pool)) |rival| {
            const removed = self.removeFromPool(entity, rival) catch unreachable;
            std.debug.assert(removed);
        }
    }

    /// Whether `entity` holds the component `tid`, or one of the same exclusive group. A default that would only fill a
    /// missing component is not written then, because it would replace a value the application chose.
    pub fn hasRawOrRival(self: *const World, entity: EntityHandle, tid: ComponentTypeId) bool {
        if (!self.isAlive(entity)) return false;
        const pool = self.pools.get(tid) orelse return false;
        return pool.has(entity) or self.rivalOf(entity, pool) != null;
    }

    /// Reserves `additional` removal records in every tracked pool with an exclusive group, so that writes of such
    /// components cannot run out of memory while they remove the previous one.
    pub fn reserveExclusiveRemovals(self: *World, additional: usize) !void {
        try self.checkMutable();
        for (self.pool_list.items) |pool| {
            if (pool.tracked and pool.exclusive_group != null) try pool.removed_log.ensureUnusedCapacity(self.allocator, additional);
        }
    }

    /// Enables `.added`/`.changed` filtering for `T` (registering it if needed). Existing
    /// components are not reported as added. Costs 16 bytes per component of this type.
    pub fn enableChangeTracking(self: *World, comptime T: type) !void {
        const tid = try self.registerComponent(T);
        try self.enableChangeTrackingRaw(tid);
    }

    /// Type-id variant of `enableChangeTracking` for dynamically registered components.
    pub fn enableChangeTrackingRaw(self: *World, tid: ComponentTypeId) !void {
        try self.checkMutable();
        const pool = self.pools.get(tid) orelse return error.ComponentNotRegistered;
        try pool.enableTracking(self.allocator);
    }

    /// Advances the change clock. The scheduler calls this around every system run and command
    /// flush; call it manually when driving the world without a scheduler.
    pub fn advanceTick(self: *World) void {
        self.tick += 1;
    }

    /// Marks `T` on `entity` as changed at the current tick (for writes made through raw pointers
    /// obtained from `getConst`/queries). No-op for untracked components.
    pub fn markChanged(self: *World, entity: EntityHandle, comptime T: type) void {
        self.markChangedAtTick(entity, T, self.tick);
    }

    /// Marks `T` on `entity` at an explicit system tick. Used by `SystemContext` so direct mutable
    /// access follows the same per-system change cursor as query writes during parallel runs.
    pub fn markChangedAtTick(self: *World, entity: EntityHandle, comptime T: type, tick: u64) void {
        if (!self.isAlive(entity)) return;
        const pool = self.pools.get(comptimeTypeId(T)) orelse return;
        self.touch(pool, entity, tick);
    }

    fn touch(_: *World, pool: *ComponentPool, entity: EntityHandle, tick: u64) void {
        if (!pool.tracked or !pool.has(entity)) return;
        pool.stampChanged(pool.sparse.items[entity.index], tick);
    }

    /// Pre-allocates room for `extra` more components of type `tid` on entities up to slot
    /// `max_entity_index`, so subsequent `setRaw` calls for them cannot hit OutOfMemory.
    pub fn reserveComponentSlots(self: *World, tid: ComponentTypeId, extra: usize, max_entity_index: u32) !void {
        try self.checkMutable();
        const pool = self.pools.get(tid) orelse return error.ComponentNotRegistered;
        try pool.reserve(self.allocator, extra, max_entity_index);
    }

    /// Pre-allocates bookkeeping so `n` future despawns cannot hit OutOfMemory.
    pub fn reserveDespawns(self: *World, n: usize) !void {
        try self.checkMutable();
        // Rebuild first: a later spawn would otherwise rebuild the list and could drop the reserved capacity.
        try self.rebuildFreeIndicesIfNeeded();
        try self.free_indices.ensureUnusedCapacity(self.allocator, n);
        for (self.pool_list.items) |pool| {
            if (pool.tracked) try pool.removed_log.ensureUnusedCapacity(self.allocator, n);
        }
    }

    /// Reserves slot bookkeeping for `n` spawns that may each need a fresh slot, so those spawns cannot
    /// run out of memory. Reserved capacity is not observable: entity state, generations and GUIDs are
    /// unchanged. Used by `CommandBuffer.apply` before its first visible mutation.
    pub fn reserveSpawns(self: *World, n: usize) !void {
        try self.checkMutable();
        try self.rebuildFreeIndicesIfNeeded();
        try self.generations.ensureUnusedCapacity(self.allocator, n);
        try self.alive_flags.ensureUnusedCapacity(self.allocator, n);
        try self.visibility_gates.ensureUnusedCapacity(self.allocator, n);
        try self.guids.ensureUnusedCapacity(self.allocator, n);
        try self.guid_to_entity.ensureUnusedCapacity(self.allocator, @intCast(n));
        try self.membership.ensureUnusedCapacity(self.allocator, try std.math.mul(usize, n, self.membership_words));
    }

    /// Reserves removal history for `additional` individual component removals.
    pub fn reserveRemovalRecords(self: *World, tid: ComponentTypeId, additional: usize) !void {
        try self.checkMutable();
        const pool = self.pools.get(tid) orelse return;
        if (pool.tracked) try pool.removed_log.ensureUnusedCapacity(self.allocator, additional);
    }

    /// Iterator over entities whose tracked component `T` was removed (or whose entity was
    /// despawned) after the current query threshold. Yields stale handles: use them as ids only.
    pub const RemovedIterator = struct {
        /// The records after the threshold.
        records: []const RemovedRecord,
        since: u64,
        pos: usize = 0,

        /// Returns the next stale `EntityHandle` removed after `since`, or `null` when exhausted.
        pub fn next(self: *RemovedIterator) ?EntityHandle {
            if (self.pos >= self.records.len) return null;
            defer self.pos += 1;
            return self.records[self.pos].entity;
        }
    };

    /// Index of the first record after `tick`. Records are appended at the world tick, which never goes back, so the log
    /// is sorted.
    fn firstRecordAfter(records: []const RemovedRecord, tick: u64) usize {
        return std.sort.partitionPoint(RemovedRecord, records, tick, recordIsAtOrBefore);
    }

    fn recordIsAtOrBefore(tick: u64, record: RemovedRecord) bool {
        return record.tick <= tick;
    }

    /// Removal events for `T` after `World.query_since`. Scheduled systems should use
    /// `SystemContext.removedSince` for their per-system cursor. Requires change tracking.
    pub fn removedSince(self: *const World, comptime T: type) RemovedIterator {
        return self.removedSinceFrom(T, self.query_since);
    }

    /// Removal events for `T` after an explicit per-system cursor.
    pub fn removedSinceFrom(self: *const World, comptime T: type, since: u64) RemovedIterator {
        const pool = self.pools.get(comptimeTypeId(T)) orelse return .{ .records = &.{}, .since = since };
        const records = pool.removed_log.items;
        return .{ .records = records[firstRecordAfter(records, since)..], .since = since };
    }

    /// Drops removal records at or before `tick`. The scheduler uses the oldest recurring-stage
    /// consumer cursor; startup and shutdown systems do not retain gameplay history. Call this
    /// yourself when driving a world without a scheduler, otherwise logs can grow without bound.
    pub fn pruneRemoved(self: *World, tick: u64) void {
        self.pruneRemovedKeeping(tick, tick, 0);
    }

    /// Like `pruneRemoved(tick)`, but keeps records after the older `held_tick` for a consumer that may never come back.
    /// Such records are bounded: when a component has more than `limit` of them, the oldest go until half of `limit` is
    /// left. Records after `tick` always stay.
    pub fn pruneRemovedKeeping(self: *World, tick: u64, held_tick: u64, limit: usize) void {
        for (self.pool_list.items) |pool| {
            const records = pool.removed_log.items;
            if (records.len == 0) continue;
            const required = firstRecordAfter(records, tick);
            var first = firstRecordAfter(records, @min(held_tick, tick));
            // Half, so a long wait does not move the log on every call.
            if (required - first > limit) first = required - limit / 2;
            if (first == 0) continue;
            std.mem.copyForwards(RemovedRecord, records[0 .. records.len - first], records[first..]);
            pool.removed_log.shrinkRetainingCapacity(records.len - first);
        }
    }

    /// Allocates a live entity (reusing a free slot when available) with a fresh `EntityGuid`.
    /// Fails if structural mutations are currently disallowed.
    pub fn spawn(self: *World) !EntityHandle {
        return self.spawnWithVisibilityGate(null);
    }

    /// Allocates a query-hidden entity owned by `gate` until the gate is activated.
    /// The gate must remain alive until every gated entity is despawned or detached.
    pub fn spawnGated(self: *World, gate: *VisibilityGate) !EntityHandle {
        if (gate.isActive()) return error.VisibilityGateAlreadyActive;
        return self.spawnWithVisibilityGate(gate);
    }

    fn spawnWithVisibilityGate(self: *World, gate: ?*VisibilityGate) !EntityHandle {
        try self.checkMutable();
        try self.rebuildFreeIndicesIfNeeded();
        try self.guid_to_entity.ensureUnusedCapacity(self.allocator, 1);

        if (self.free_indices.pop()) |idx| {
            const guid = self.next_guid;
            self.next_guid += 1;
            const gen = self.generations.items[idx];
            self.alive_flags.items[idx] = true;
            self.visibility_gates.items[idx] = gate;
            self.guids.items[idx] = guid;
            self.putGuidEntryAssumeCapacity(guid, .{ .index = idx, .generation = gen });
            self.entity_count += 1;
            return .{ .index = idx, .generation = gen };
        }

        try self.generations.ensureUnusedCapacity(self.allocator, 1);
        try self.alive_flags.ensureUnusedCapacity(self.allocator, 1);
        try self.visibility_gates.ensureUnusedCapacity(self.allocator, 1);
        try self.guids.ensureUnusedCapacity(self.allocator, 1);
        try self.guid_to_entity.ensureUnusedCapacity(self.allocator, 1);
        try self.membership.ensureUnusedCapacity(self.allocator, self.membership_words);

        const guid = self.next_guid;
        self.next_guid += 1;
        const idx: u32 = @intCast(self.generations.items.len);
        self.membership.appendNTimesAssumeCapacity(0, self.membership_words);
        self.generations.appendAssumeCapacity(self.gen_tag | 1);
        self.alive_flags.appendAssumeCapacity(true);
        self.visibility_gates.appendAssumeCapacity(gate);
        self.guids.appendAssumeCapacity(guid);
        self.putGuidEntryAssumeCapacity(guid, .{ .index = idx, .generation = self.generations.items[idx] });
        self.entity_count += 1;
        return .{ .index = idx, .generation = self.gen_tag | 1 };
    }

    /// Runs removal/despawn hooks and despawn observers, erases components, bumps generation, and
    /// recycles the entity slot; returns `false` if `entity` is not alive. Relation target policies apply first
    /// (see `core/relationships.zig`): a `.cascade` relation also despawns the sources of `entity`, transitively, and a
    /// `.reject` relation refuses the despawn with `error.RelationshipTargetInUse` while `entity` has such a source.
    /// The whole plan is checked and its capacity reserved before the first change, so a refusal or an allocation
    /// failure leaves the World unchanged. While the relation registry is frozen (a transactional sub-app tick), a
    /// despawn that would remove relation edges is refused with `error.RelationRemovalRefused`. Nothing changes then.
    pub fn despawn(self: *World, entity: EntityHandle) !bool {
        try self.checkMutable();
        if (!self.isAlive(entity)) return false;
        if (!self.relations.hasTargetPolicyEdges(entity)) return self.despawnUnchecked(entity);
        return self.despawnWithTargetPolicies(entity);
    }

    /// Despawns every live entity of `entities` and returns how many entities were removed, including the sources that
    /// `.cascade` relations pull in. Dead and repeated handles are skipped. Storage is reserved once for the whole
    /// batch, so this is faster than one `despawn` per entity.
    ///
    /// The batch is planned as one: a `.reject` relation between two listed entities does not block it when its
    /// source comes first. Hooks and observers run as in `despawn`. Any error, `error.RelationshipTargetInUse`,
    /// `error.RelationRemovalRefused` and `error.OutOfMemory` included, is returned before the first change.
    pub fn despawnMany(self: *World, entities: []const EntityHandle) !usize {
        try self.checkMutable();
        var planned: std.ArrayList(EntityHandle) = .empty;
        defer planned.deinit(self.allocator);
        var batch = entities;
        if (self.relations.hasTargetPolicies()) {
            var removed: std.AutoHashMapUnmanaged(u64, void) = .empty;
            defer removed.deinit(self.allocator);
            var plan: std.ArrayList(EntityHandle) = .empty;
            defer plan.deinit(self.allocator);
            for (entities) |entity| {
                if (!self.isAlive(entity)) continue;
                try self.relations.planTargetDespawnAfter(self.allocator, entity, &removed, &plan);
                try removed.ensureUnusedCapacity(self.allocator, @intCast(plan.items.len));
                try planned.ensureUnusedCapacity(self.allocator, plan.items.len);
                // A plan lists each source after its target, so its reverse removes sources first.
                var index = plan.items.len;
                while (index > 0) {
                    index -= 1;
                    removed.putAssumeCapacity(plan.items[index].toU64(), {});
                    planned.appendAssumeCapacity(plan.items[index]);
                }
            }
            batch = planned.items;
        }
        if (self.relations.removals_frozen) {
            for (batch) |entity| {
                if (self.isAlive(entity) and self.relations.hasEdgesOf(entity)) return error.RelationRemovalRefused;
            }
        }
        try self.reserveDespawns(batch.len);
        var count: usize = 0;
        for (batch) |entity| {
            if (try self.despawnUnchecked(entity)) count += 1;
        }
        return count;
    }

    /// Despawns every entity that `World.query(spec)` matches, in one `despawnMany` batch, and returns how many entities
    /// were removed. Default query filters apply, so disabled and gated entities stay unless `spec` allows them.
    pub fn despawnAll(self: *World, comptime spec: anytype) !usize {
        try self.checkMutable();
        var matched: std.ArrayList(EntityHandle) = .empty;
        defer matched.deinit(self.allocator);
        try self.collectMatches(spec, self.allocator, &matched);
        return self.despawnMany(matched.items);
    }

    /// Appends the entities that `World.query(spec)` matches now to `out`, in query order.
    pub fn collectMatches(self: *World, comptime spec: anytype, allocator: std.mem.Allocator, out: *std.ArrayList(EntityHandle)) !void {
        var matches = try self.query(spec);
        defer matches.deinit();
        while (matches.next()) |row| try out.append(allocator, row.entity);
    }

    /// Commits one handle from a relationship-aware despawn plan after the caller has validated
    /// the complete command batch and reserved its storage with `reserveDespawns`. The caller must preserve the plan's
    /// source-before-target order and must not interleave structural world mutations.
    pub fn despawnPrepared(self: *World, entity: EntityHandle) !bool {
        try self.checkMutable();
        return self.despawnUnchecked(entity);
    }

    /// Despawns `root` together with the entities its target policies remove (see `Registry.planTargetDespawn`).
    fn despawnWithTargetPolicies(self: *World, root: EntityHandle) !bool {
        var removals: std.ArrayList(EntityHandle) = .empty;
        defer removals.deinit(self.allocator);
        try self.relations.planTargetDespawn(self.allocator, root, &removals);
        if (self.relations.removals_frozen) return error.RelationRemovalRefused;
        try self.reserveDespawns(removals.items.len);
        // The plan lists the root first and each source after its target, so the reverse order despawns sources first.
        var index = removals.items.len;
        while (index > 0) {
            index -= 1;
            _ = try self.despawnUnchecked(removals.items[index]);
        }
        return true;
    }

    /// The despawn itself, without the target policies: the frozen check, hooks, observers, component erasure and slot
    /// recycling. Returns `false` when `entity` is not alive, which also covers an entity a hook already despawned.
    fn despawnUnchecked(self: *World, entity: EntityHandle) !bool {
        if (!self.isAlive(entity)) return false;
        if (self.relations.removals_frozen and self.relations.hasEdgesOf(entity)) return error.RelationRemovalRefused;

        try self.free_indices.ensureUnusedCapacity(self.allocator, 1);

        // Visit only the pools that actually hold this entity. Reserve removal-log space in every
        // tracked pool first so the mutation below cannot fail half-way.
        const row = self.membershipRow(entity.index);
        for (row, 0..) |word, wi| {
            var bits = word;
            while (bits != 0) {
                const bit = @ctz(bits);
                bits &= bits - 1;
                try self.pool_list.items[wi * 64 + bit].reserveRemoval(self.allocator);
            }
        }
        for (row, 0..) |word, wi| {
            var bits = word;
            while (bits != 0) {
                const bit = @ctz(bits);
                bits &= bits - 1;
                const pool = self.pool_list.items[wi * 64 + bit];
                if (pool.hooks.on_remove == null and pool.hooks.on_despawn == null) continue;
                const bytes = pool.getBytes(entity).?;
                pool.invokeHook(self, entity, .remove, bytes);
                pool.invokeHook(self, entity, .despawn, bytes);
            }
        }
        self.notifyDespawnObservers(entity);
        for (row, 0..) |*word, wi| {
            var bits = word.*;
            while (bits != 0) {
                const bit = @ctz(bits);
                bits &= bits - 1;
                _ = self.pool_list.items[wi * 64 + bit].remove(entity, self.tick);
            }
            word.* = 0;
        }

        if (self.pending_entity_references.items.len != 0 and self.isVisible(entity)) {
            self.forgetPendingReferencesOf(self.guids.items[entity.index]);
        }
        self.removeGuidEntry(self.guids.items[entity.index]);
        self.alive_flags.items[entity.index] = false;
        self.visibility_gates.items[entity.index] = null;
        // Only the low 24 bits count; the world tag stays put.
        var low = (self.generations.items[entity.index] +% 1) & 0x00FF_FFFF;
        if (low == 0) low = 1;
        self.generations.items[entity.index] = self.gen_tag | low;
        self.free_indices.appendAssumeCapacity(entity.index);
        self.entity_count -= 1;
        return true;
    }

    /// Returns `true` if `entity` is valid, alive, and matches this world's generation tag.
    pub fn isAlive(self: *const World, entity: EntityHandle) bool {
        if (!entity.isValid()) return false;
        if (entity.index >= self.generations.items.len) return false;
        return self.alive_flags.items[entity.index] and
            self.generations.items[entity.index] == entity.generation;
    }

    /// Returns true when a live entity is visible to ECS queries and world snapshots.
    pub fn isVisible(self: *const World, entity: EntityHandle) bool {
        if (!self.isAlive(entity)) return false;
        const gate = self.visibility_gates.items[entity.index] orelse return true;
        return gate.isActive();
    }

    fn initialDisablingComponents() [max_disabling_components]ComponentTypeId {
        var ids: [max_disabling_components]ComponentTypeId = @splat(0);
        ids[0] = comptimeTypeId(Disabled);
        return ids;
    }

    /// Adds `T` to the components that hide an entity from default queries, like `Disabled`. Use it for
    /// marker components such as a prefab prototype or an editor-only entity. Registering a type twice is a
    /// no-op. Fails with `error.TooManyDisablingComponents` past `max_disabling_components`. Change it only
    /// when no query is open: it is read when a query opens.
    pub fn registerDisablingComponent(self: *World, comptime T: type) !void {
        try self.registerDisablingComponentRaw(comptimeTypeId(T));
    }

    /// Type-id variant of `registerDisablingComponent` for dynamically registered components.
    pub fn registerDisablingComponentRaw(self: *World, tid: ComponentTypeId) !void {
        try self.checkMutable();
        if (self.isDisablingComponent(tid)) return;
        if (self.disabling_component_count == max_disabling_components) return error.TooManyDisablingComponents;
        self.disabling_components[self.disabling_component_count] = tid;
        self.disabling_component_count += 1;
    }

    /// Returns whether `tid` hides entities from default queries.
    pub fn isDisablingComponent(self: *const World, tid: ComponentTypeId) bool {
        return std.mem.indexOfScalar(ComponentTypeId, self.disablingComponents(), tid) != null;
    }

    /// Component types that hide an entity from default queries, `Disabled` first.
    pub fn disablingComponents(self: *const World) []const ComponentTypeId {
        return self.disabling_components[0..self.disabling_component_count];
    }

    /// Returns true when a live entity holds `Disabled` or another disabling component. Does not look at
    /// visibility gates; see `isQueryable`.
    pub fn isDisabled(self: *const World, entity: EntityHandle) bool {
        if (!self.isAlive(entity)) return false;
        for (self.disablingComponents()) |tid| {
            const pool = self.pools.get(tid) orelse continue;
            if (pool.has(entity)) return true;
        }
        return false;
    }

    /// Returns true when a default query (one that allows nothing) can match a live entity: its visibility gate,
    /// if any, is active and it holds no disabling component. Both are default query filters: a gate hides a
    /// group of staged entities at once, a disabling component hides one entity.
    pub fn isQueryable(self: *const World, entity: EntityHandle) bool {
        return self.isVisible(entity) and !self.isDisabled(entity);
    }

    /// Reassigns a live entity to a visibility gate, or detaches it with null.
    /// Structural mutation is rejected while queries or parallel systems are active.
    pub fn setVisibilityGate(self: *World, entity: EntityHandle, gate: ?*VisibilityGate) !void {
        try self.checkMutable();
        if (!self.isAlive(entity)) return error.InvalidEntity;
        self.visibility_gates.items[entity.index] = gate;
    }

    /// Returns the visibility gate a live entity is assigned to, or null when it has none or is dead.
    pub fn visibilityGateOf(self: *const World, entity: EntityHandle) ?*VisibilityGate {
        if (!self.isAlive(entity)) return null;
        return self.visibility_gates.items[entity.index];
    }

    /// Returns the persistent `EntityGuid` of a live entity, or `null` if dead or invalid.
    pub fn getGuid(self: *const World, entity: EntityHandle) ?EntityGuid {
        if (!self.isAlive(entity)) return null;
        return self.guids.items[entity.index];
    }

    /// Returns the live entity carrying `guid`, or null when the GUID is stale or belongs to another World.
    /// Lookup is expected O(1); each World maintains its own index across spawn, despawn, restore and rollback.
    pub fn findByGuid(self: *const World, guid: EntityGuid) ?EntityHandle {
        const entity = self.guid_to_entity.get(guid) orelse return null;
        return if (self.isAlive(entity) and self.guids.items[entity.index] == guid) entity else null;
    }

    /// Removes `guid` from the GUID index without allocating. The removal leaves a tombstone that
    /// `putGuidEntryAssumeCapacity` purges later.
    fn removeGuidEntry(self: *World, guid: EntityGuid) void {
        if (self.guid_to_entity.remove(guid)) self.guid_tombstones += 1;
    }

    /// Inserts into the GUID index; the caller reserved the capacity. Zig's hash map leaves a tombstone for every
    /// removal and does not count it against the free capacity, so it never regrows to drop them. GUIDs are never
    /// reused, so spawn/despawn churn would otherwise turn every free slot into a tombstone, and each spawn and each
    /// missed lookup would probe the whole table. Before an insert, the map is rehashed in place (no allocation, same
    /// capacity) once tombstones reach half of the slots without a live entry, which keeps the amortized cost per
    /// removal O(1). Purging here rather than on removal keeps mass despawns free of rehashes.
    fn putGuidEntryAssumeCapacity(self: *World, guid: EntityGuid, entity: EntityHandle) void {
        if (self.guid_tombstones != 0 and
            self.guid_tombstones * 2 >= self.guid_to_entity.capacity() - self.guid_to_entity.count())
        {
            self.guid_to_entity.rehash(std.hash_map.AutoContext(EntityGuid){});
            self.guid_tombstones = 0;
        }
        self.guid_to_entity.putAssumeCapacity(guid, entity);
    }

    fn rebuildGuidIndexAssumeCapacity(self: *World) void {
        self.guid_to_entity.clearRetainingCapacity();
        self.guid_tombstones = 0;
        for (self.alive_flags.items, 0..) |alive, index| {
            if (!alive) continue;
            const entity = EntityHandle{ .index = @intCast(index), .generation = self.generations.items[index] };
            self.guid_to_entity.putAssumeCapacity(self.guids.items[index], entity);
        }
    }

    /// Returns the next GUID value the world will allocate.
    pub fn guidHighWatermark(self: *const World) EntityGuid {
        return self.next_guid;
    }

    /// Entity/GUID pair used to restore persistent identity during deserialization.
    pub const GuidRestoreRecord = struct {
        entity: EntityHandle,
        guid: EntityGuid,
    };

    /// A persistent component reference whose target entity is not currently resident.
    pub const PendingEntityReference = struct {
        owner_guid: EntityGuid,
        target_guid: EntityGuid,
        component_type_id: ComponentTypeId,
        field_offset: usize,
    };

    const PendingReferenceChain = struct { first: u32, last: u32 };
    const no_pending_reference = std.math.maxInt(u32);

    /// Atomically restores persistent GUIDs for live entities, rejecting zero or duplicate IDs.
    /// Handles remain local to this world; GUIDs are the cross-world save identity. An optional
    /// high-water mark preserves IDs consumed by entities omitted from a filtered snapshot.
    pub fn restoreGuids(self: *World, records: []const GuidRestoreRecord, next_guid_floor: ?EntityGuid) !void {
        try self.checkMutable();
        var updated_entities: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer updated_entities.deinit(self.allocator);
        var used_guids: std.AutoHashMapUnmanaged(EntityGuid, void) = .empty;
        defer used_guids.deinit(self.allocator);

        for (records) |record| {
            if (!self.isAlive(record.entity)) return error.InvalidEntity;
            if (record.guid == 0) return error.InvalidEntityGuid;
            const inserted = try updated_entities.getOrPut(self.allocator, record.entity.index);
            if (inserted.found_existing) return error.DuplicateEntity;
        }

        for (self.alive_flags.items, 0..) |alive, index| {
            if (!alive or updated_entities.contains(@intCast(index))) continue;
            const inserted = try used_guids.getOrPut(self.allocator, self.guids.items[index]);
            if (inserted.found_existing) return error.DuplicateEntityGuid;
        }

        var next_guid = self.next_guid;
        if (next_guid_floor) |floor| {
            if (floor == 0) return error.InvalidEntityGuid;
            next_guid = @max(next_guid, floor);
        }
        for (records) |record| {
            const inserted = try used_guids.getOrPut(self.allocator, record.guid);
            if (inserted.found_existing) return error.DuplicateEntityGuid;
            const after_guid = try std.math.add(EntityGuid, record.guid, 1);
            next_guid = @max(next_guid, after_guid);
        }

        try self.guid_to_entity.ensureUnusedCapacity(self.allocator, @intCast(records.len));
        for (records) |record| self.removeGuidEntry(self.guids.items[record.entity.index]);
        for (records) |record| {
            self.guids.items[record.entity.index] = record.guid;
            self.putGuidEntryAssumeCapacity(record.guid, record.entity);
        }
        self.next_guid = next_guid;
    }

    /// Returns the target GUID for a reflected entity-reference field awaiting region load.
    pub fn pendingEntityReference(self: *const World, owner_guid: EntityGuid, component_type_id: ComponentTypeId, field_offset: usize) ?EntityGuid {
        const chain = self.pending_reference_owners.get(owner_guid) orelse return null;
        var index = chain.first;
        while (index != no_pending_reference) : (index = self.pending_reference_links.items[index]) {
            const reference = self.pending_entity_references.items[index];
            if (reference.component_type_id == component_type_id and reference.field_offset == field_offset) return reference.target_guid;
        }
        return null;
    }

    /// Appends unresolved references captured by a partial world or region snapshot. On failure none is added.
    /// Fails with `error.InvalidEntityGuid` for an owner GUID of zero, which no entity has.
    pub fn appendPendingEntityReferences(self: *World, references: []const PendingEntityReference) !void {
        try self.checkMutable();
        for (references) |reference| if (reference.owner_guid == 0) return error.InvalidEntityGuid;
        const total = std.math.add(usize, self.pending_entity_references.items.len, references.len) catch return error.PendingReferenceCapacityExceeded;
        if (total >= no_pending_reference) return error.PendingReferenceCapacityExceeded;
        try self.pending_entity_references.ensureUnusedCapacity(self.allocator, references.len);
        try self.pending_reference_links.ensureTotalCapacity(self.allocator, total);
        try self.pending_reference_owners.ensureUnusedCapacity(self.allocator, @intCast(references.len));
        for (references) |reference| {
            self.pending_entity_references.appendAssumeCapacity(reference);
            self.linkPendingReference(self.pending_entity_references.items.len - 1);
        }
    }

    /// Number of references waiting for their owner or target.
    pub fn pendingEntityReferenceCount(self: *const World) usize {
        return self.pending_entity_references.items.len - self.forgotten_pending_references;
    }

    /// Takes back every reference that `appendPendingEntityReferences` added after `mark`, a copy of
    /// `pending_entity_references.items.len`. No entity may have been despawned in between.
    pub fn rollbackPendingEntityReferences(self: *World, mark: usize) void {
        if (mark >= self.pending_entity_references.items.len) return;
        self.pending_entity_references.shrinkRetainingCapacity(mark);
        self.compactPendingReferences();
    }

    /// Adds record `index` to the end of its owner's chain, in capacity reserved by the caller.
    fn linkPendingReference(self: *World, index: usize) void {
        const position: u32 = @intCast(index);
        std.debug.assert(self.pending_reference_links.items.len == index);
        self.pending_reference_links.appendAssumeCapacity(no_pending_reference);
        const chain = self.pending_reference_owners.getOrPutAssumeCapacity(self.pending_entity_references.items[index].owner_guid);
        if (chain.found_existing) {
            self.pending_reference_links.items[chain.value_ptr.last] = position;
            chain.value_ptr.last = position;
        } else {
            chain.value_ptr.* = .{ .first = position, .last = position };
        }
    }

    /// Removes forgotten records, keeps the others in order and rebuilds the owner chains. Never allocates: the list
    /// only got shorter since `appendPendingEntityReferences` reserved room for it.
    fn compactPendingReferences(self: *World) void {
        const records = self.pending_entity_references.items;
        self.pending_reference_links.clearRetainingCapacity();
        self.pending_reference_owners.clearRetainingCapacity();
        self.forgotten_pending_references = 0;
        var kept: usize = 0;
        for (records) |reference| {
            if (reference.owner_guid == 0) continue;
            records[kept] = reference;
            self.linkPendingReference(kept);
            kept += 1;
        }
        self.pending_entity_references.shrinkRetainingCapacity(kept);
    }

    /// Drops the pending references owned by `owner_guid`, for an entity that is gone for good. Costs the references of
    /// that owner; the list is compacted once half of it is forgotten, so a mass despawn stays linear.
    fn forgetPendingReferencesOf(self: *World, owner_guid: EntityGuid) void {
        const removed = self.pending_reference_owners.fetchRemove(owner_guid) orelse return;
        var index = removed.value.first;
        while (index != no_pending_reference) : (index = self.pending_reference_links.items[index]) {
            self.pending_entity_references.items[index].owner_guid = 0;
            self.forgotten_pending_references += 1;
        }
        if (self.forgotten_pending_references * 2 >= self.pending_entity_references.items.len) self.compactPendingReferences();
    }

    /// Single-pass form of `forgetPendingReferencesOf` for a call that despawns every entity.
    fn forgetPendingReferencesOfVisibleOwners(self: *World) void {
        for (self.pending_entity_references.items) |*reference| {
            const owner = self.findByGuid(reference.owner_guid) orelse continue;
            if (self.isVisible(owner)) reference.owner_guid = 0;
        }
        self.compactPendingReferences();
    }

    /// Resolves pending references whose owner and target GUIDs are now resident in this world.
    /// Unresolved links remain queued for later region loads. Returns the number of links resolved.
    ///
    /// A reference whose owner no longer has the component, or whose field does not fit in it, can never resolve. It is
    /// dropped, counted in `dropped_entity_references` and reported once in the log, and the others still resolve.
    /// Despawning a visible owner also drops its references. An owner despawned behind an inactive gate keeps them,
    /// because an unloaded region can come back with the same GUIDs.
    pub fn resolvePendingEntityReferences(self: *World) !usize {
        return self.resolvePendingEntityReferencesForGate(null);
    }

    /// Resolves references for visible entities and entities staged behind `gate`.
    /// This lets one hidden region fix internal references before opening its visibility gate.
    pub fn resolvePendingEntityReferencesForGate(self: *World, gate: ?*VisibilityGate) !usize {
        try self.checkMutable();
        if (self.pending_entity_references.items.len == 0) return 0;

        var by_guid: std.AutoHashMapUnmanaged(EntityGuid, EntityHandle) = .empty;
        defer by_guid.deinit(self.allocator);
        try by_guid.ensureTotalCapacity(self.allocator, @intCast(self.entity_count));
        for (self.alive_flags.items, 0..) |alive, index| {
            if (!alive) continue;
            const entity = EntityHandle{ .index = @intCast(index), .generation = self.generations.items[index] };
            if (!self.isVisible(entity) and (gate == null or self.visibility_gates.items[index] != gate)) continue;
            const guid = self.guids.items[index];
            const inserted = by_guid.getOrPutAssumeCapacity(guid);
            if (inserted.found_existing) return error.DuplicateEntityGuid;
            inserted.value_ptr.* = entity;
        }

        const Resolution = struct { owner: EntityHandle, target: EntityHandle, reference: PendingEntityReference };
        var resolutions: std.ArrayList(Resolution) = .empty;
        defer resolutions.deinit(self.allocator);
        var dropped: usize = 0;
        for (self.pending_entity_references.items) |reference| {
            const owner = by_guid.get(reference.owner_guid) orelse continue;
            const target = by_guid.get(reference.target_guid) orelse continue;
            const raw = self.getRawConst(owner, reference.component_type_id) orelse {
                dropped += 1;
                continue;
            };
            if (reference.field_offset > raw.len or raw.len - reference.field_offset < @sizeOf(EntityHandle)) {
                dropped += 1;
                continue;
            }
            try resolutions.append(self.allocator, .{ .owner = owner, .target = target, .reference = reference });
        }

        for (resolutions.items) |resolution| {
            const raw = self.getRaw(resolution.owner, resolution.reference.component_type_id).?;
            @memcpy(raw[resolution.reference.field_offset..][0..@sizeOf(EntityHandle)], std.mem.asBytes(&resolution.target));
        }

        const resolved: usize = resolutions.items.len;
        if (dropped != 0) {
            self.dropped_entity_references += dropped;
            std.log.warn("dropped {d} pending entity reference(s): the owner has no such component or field", .{dropped});
        }
        // Every reference with both ends resident was either resolved or dropped above.
        for (self.pending_entity_references.items) |*reference| {
            if (by_guid.contains(reference.owner_guid) and by_guid.contains(reference.target_guid)) reference.owner_guid = 0;
        }
        self.compactPendingReferences();
        return resolved;
    }

    /// Sets component `T` (and any missing `T.required_components` defaults) on a live entity,
    /// firing lifecycle hooks and marking tracked pools changed.
    pub fn set(self: *World, entity: EntityHandle, comptime T: type, value: T) !void {
        try self.checkMutable();
        if (!self.isAlive(entity)) return error.InvalidEntity;

        if (@hasDecl(T, "required_components")) {
            var plan = ComponentWritePlan.init(self.allocator);
            defer plan.deinit();
            var stack: [64]ComponentTypeId = undefined;
            try plan.collect(self, T, value, true, &stack, 0);
            try plan.apply(self, entity);
            return;
        }

        const tid = try self.registerComponent(T);
        const pool = self.pools.get(tid).?;
        try self.storeBytesWithHooks(entity, pool, std.mem.asBytes(&value));
    }

    /// Sets all components in a struct bundle. Explicit bundle values overwrite matching
    /// requirements and existing components; missing requirements use their default values.
    pub fn setBundle(self: *World, entity: EntityHandle, bundle: anytype) !void {
        try self.checkMutable();
        if (!self.isAlive(entity)) return error.InvalidEntity;
        var plan = ComponentWritePlan.init(self.allocator);
        defer plan.deinit();
        try plan.collectBundle(self, bundle);
        try plan.apply(self, entity);
    }

    /// Spawns one entity with the components in a struct bundle.
    pub fn spawnBundle(self: *World, bundle: anytype) !EntityHandle {
        const Bundle = @TypeOf(bundle);
        var entity: [1]EntityHandle = undefined;
        try self.spawnBatchInto(Bundle, &.{bundle}, &entity);
        return entity[0];
    }

    /// Atomically spawns a batch of entities from struct bundles. On success, the returned handles
    /// are owned by the caller and must be freed with this World's allocator. A failed call leaves
    /// no spawned entities or component changes; component type registrations may remain.
    pub fn spawnBatch(self: *World, comptime Bundle: type, values: []const Bundle) ![]EntityHandle {
        const handles = try self.allocator.alloc(EntityHandle, values.len);
        errdefer self.allocator.free(handles);
        try self.spawnBatchInto(Bundle, values, handles);
        return handles;
    }

    /// Writes one handle per value to `handles`, which has the length of `values`.
    fn spawnBatchInto(self: *World, comptime Bundle: type, values: []const Bundle, handles: []EntityHandle) !void {
        validateComponentBundle(Bundle);
        try self.checkMutable();
        if (values.len == 0) return;

        // Holds the plan of a small bundle and the bookkeeping of a small batch without the heap.
        var scratch_buffer: [1024]u8 = undefined;
        var scratch = std.heap.BufferFirstAllocator.init(&scratch_buffer, self.allocator);
        const scratch_allocator = scratch.allocator();

        // Every value has the same bundle layout and requirements, and required components take their defaults. One
        // plan therefore serves the whole batch: only the bytes of the bundle's own components change per entity.
        var plan = ComponentWritePlan.init(scratch_allocator);
        defer plan.deinit();
        try plan.collectBundle(self, values[0]);
        for (plan.entries.items) |*entry| {
            entry.was_present = false;
            entry.will_write = true;
        }

        const new_slots = try self.reserveSpawnCapacity(values.len);
        const reused = @min(values.len, self.free_indices.items.len);
        const max_entity_index = self.maxSpawnIndex(values.len, reused, new_slots);
        for (plan.entries.items) |*entry| {
            const pool = try entry.resolvePool(self);
            try pool.reserve(self.allocator, values.len, max_entity_index);
        }

        const old_next_guid = self.next_guid;
        var spawned: usize = 0;
        var reused_guids = try scratch_allocator.alloc(EntityGuid, reused);
        defer scratch_allocator.free(reused_guids);
        for (0..reused) |i| {
            const index = self.free_indices.items[self.free_indices.items.len - 1 - i];
            reused_guids[i] = self.guids.items[index];
        }
        for (0..values.len) |i| {
            handles[i] = self.spawn() catch |err| {
                self.rollbackSpawnBatch(handles[0..spawned], reused, reused_guids, old_next_guid);
                return err;
            };
            spawned += 1;
        }

        for (values, handles, 0..) |value, entity, i| {
            plan.setBundleBytes(value);
            plan.writePrepared(self, entity) catch |err| {
                var written = i;
                while (written > 0) {
                    written -= 1;
                    for (plan.entries.items) |*entry| entry.wrote = true;
                    plan.rollback(self, handles[written]);
                }
                self.rollbackSpawnBatch(handles, reused, reused_guids, old_next_guid);
                return err;
            };
        }
        for (handles) |entity| plan.notifyPrepared(self, entity);
    }

    fn reserveSpawnCapacity(self: *World, count: usize) !usize {
        try self.rebuildFreeIndicesIfNeeded();
        _ = std.math.add(usize, self.entity_count, count) catch return error.EntityCapacityExceeded;
        _ = std.math.add(u128, self.next_guid, count) catch return error.EntityGuidOverflow;
        const reused = @min(count, self.free_indices.items.len);
        const new_slots = count - reused;
        if (new_slots > 0) {
            const end_index = std.math.add(usize, self.generations.items.len, new_slots) catch return error.EntityCapacityExceeded;
            if (end_index > std.math.maxInt(u32)) return error.EntityCapacityExceeded;
            try self.generations.ensureUnusedCapacity(self.allocator, new_slots);
            try self.alive_flags.ensureUnusedCapacity(self.allocator, new_slots);
            try self.visibility_gates.ensureUnusedCapacity(self.allocator, new_slots);
            try self.guids.ensureUnusedCapacity(self.allocator, new_slots);
            const membership_extra = std.math.mul(usize, new_slots, self.membership_words) catch return error.EntityCapacityExceeded;
            try self.membership.ensureUnusedCapacity(self.allocator, membership_extra);
        }
        try self.free_indices.ensureUnusedCapacity(self.allocator, count);
        try self.guid_to_entity.ensureUnusedCapacity(self.allocator, @intCast(count));
        return new_slots;
    }

    fn rebuildFreeIndicesIfNeeded(self: *World) !void {
        if (!self.free_list_rebuild_needed) return;
        var dead_count: usize = 0;
        for (self.alive_flags.items) |alive| {
            if (!alive) dead_count += 1;
        }
        try self.free_indices.ensureTotalCapacity(self.allocator, dead_count);
        self.free_indices.clearRetainingCapacity();
        for (self.alive_flags.items, 0..) |alive, index| {
            if (!alive) self.free_indices.appendAssumeCapacity(@intCast(index));
        }
        self.free_list_rebuild_needed = false;
    }

    fn maxSpawnIndex(self: *const World, count: usize, reused: usize, new_slots: usize) u32 {
        if (new_slots > 0) return @intCast(self.generations.items.len + new_slots - 1);
        var max_index: u32 = 0;
        for (0..reused) |i| {
            max_index = @max(max_index, self.free_indices.items[self.free_indices.items.len - 1 - i]);
        }
        _ = count;
        return max_index;
    }

    fn rollbackSpawnBatch(
        self: *World,
        handles: []const EntityHandle,
        reused: usize,
        prior_guids: []const EntityGuid,
        old_next_guid: EntityGuid,
    ) void {
        var i = handles.len;
        while (i > 0) {
            i -= 1;
            const entity = handles[i];
            self.entity_count -= 1;
            self.removeGuidEntry(self.guids.items[entity.index]);
            if (i < reused) {
                self.alive_flags.items[entity.index] = false;
                self.visibility_gates.items[entity.index] = null;
                self.guids.items[entity.index] = prior_guids[i];
                self.putGuidEntryAssumeCapacity(prior_guids[i], entity);
                self.free_indices.appendAssumeCapacity(entity.index);
            } else {
                std.debug.assert(entity.index == self.generations.items.len - 1);
                self.membership.items.len -= self.membership_words;
                _ = self.generations.pop();
                _ = self.alive_flags.pop();
                _ = self.visibility_gates.pop();
                _ = self.guids.pop();
            }
        }
        self.next_guid = old_next_guid;
    }

    /// Writes raw component bytes for `tid` on a live entity, routing through typed setters when
    /// available to enforce required components and invoking lifecycle hooks. `bytes` may come from `getRawConst`
    /// on this World, even for the same component type.
    pub fn setRaw(self: *World, entity: EntityHandle, tid: ComponentTypeId, bytes: []const u8) !void {
        try self.checkMutable();
        if (!self.isAlive(entity)) return error.InvalidEntity;

        const pool = self.pools.get(tid) orelse return error.ComponentNotRegistered;
        if (pool.set_bytes_fn) |set_bytes| return set_bytes(self, entity, bytes);
        try self.storeBytesWithHooks(entity, pool, bytes);
    }

    /// Applies a raw write after a caller has expanded requirements and reserved storage.
    /// Used by CommandBuffer's preflighted commit path to keep application allocation-free.
    pub fn setRawPrepared(self: *World, entity: EntityHandle, tid: ComponentTypeId, bytes: []const u8) !void {
        try self.checkMutable();
        if (!self.isAlive(entity)) return error.InvalidEntity;
        const pool = self.pools.get(tid) orelse return error.ComponentNotRegistered;
        try self.storeBytesWithHooks(entity, pool, bytes);
    }

    /// Returns a mutable pointer to `T` on `entity` (marking tracked components changed at `self.tick`),
    /// or `null` if dead or missing; pointer invalidates on the next structural mutation.
    pub fn get(self: *World, entity: EntityHandle, comptime T: type) ?*T {
        return self.getAtTick(entity, T, self.tick);
    }

    /// Mutable access that records changes at an explicit system tick.
    /// Returns null for an immutable component: replace it with `set` instead of writing through the pointer.
    pub fn getAtTick(self: *World, entity: EntityHandle, comptime T: type, tick: u64) ?*T {
        if (!self.isAlive(entity)) return null;
        const pool = self.pools.get(comptimeTypeId(T)) orelse return null;
        if (pool.immutable) return null;
        const bytes = pool.getBytes(entity) orelse return null;
        self.touch(pool, entity, tick); // mutable access counts as a change; use getConst to read
        return @ptrCast(@alignCast(bytes.ptr));
    }

    /// Returns a read-only pointer to `T` on `entity` without triggering change tracking, or `null` if absent.
    pub fn getConst(self: *const World, entity: EntityHandle, comptime T: type) ?*const T {
        if (!self.isAlive(entity)) return null;
        const pool = self.pools.get(comptimeTypeId(T)) orelse return null;
        const bytes = pool.getBytesConst(entity) orelse return null;
        return @ptrCast(@alignCast(bytes.ptr));
    }

    /// Returns a mutable byte slice for component `tid` on `entity` (marking tracked components changed),
    /// or `null` if dead or absent.
    pub fn getRaw(self: *World, entity: EntityHandle, tid: ComponentTypeId) ?[]u8 {
        return self.getRawAtTick(entity, tid, self.tick);
    }

    /// Returns immutable raw component bytes without advancing change detection.
    pub fn getRawConst(self: *const World, entity: EntityHandle, tid: ComponentTypeId) ?[]const u8 {
        if (!self.isAlive(entity)) return null;
        const pool = self.pools.get(tid) orelse return null;
        return pool.getBytesConst(entity);
    }

    /// Raw mutable access that records changes at an explicit system tick.
    /// Returns null for an immutable component. `setRaw` still replaces the value.
    pub fn getRawAtTick(self: *World, entity: EntityHandle, tid: ComponentTypeId, tick: u64) ?[]u8 {
        if (!self.isAlive(entity)) return null;
        const pool = self.pools.get(tid) orelse return null;
        if (pool.immutable) return null;
        self.touch(pool, entity, tick);
        return pool.getBytes(entity);
    }

    /// True when `tid` was registered as immutable. Unknown ids are not immutable.
    pub fn isImmutable(self: *const World, tid: ComponentTypeId) bool {
        const pool = self.pools.get(tid) orelse return false;
        return pool.immutable;
    }

    /// Returns `true` if `entity` is alive and holds component `T`.
    pub fn has(self: *const World, entity: EntityHandle, comptime T: type) bool {
        if (!self.isAlive(entity)) return false;
        const pool = self.pools.get(comptimeTypeId(T)) orelse return false;
        return pool.has(entity);
    }

    /// Returns whether an entity currently stores the registered component identified by `tid`.
    pub fn hasRaw(self: *const World, entity: EntityHandle, tid: ComponentTypeId) bool {
        if (!self.isAlive(entity)) return false;
        const pool = self.pools.get(tid) orelse return false;
        return pool.has(entity);
    }

    /// Iterates the component type ids stored on one entity, in pool registration order.
    pub const ComponentTypeIterator = struct {
        world: *const World,
        row: []const u64,
        word: usize = 0,
        bits: u64,

        /// Returns the next stored component type id, or null when the entity has no more components.
        pub fn next(self: *ComponentTypeIterator) ?ComponentTypeId {
            while (self.bits == 0) {
                self.word += 1;
                if (self.word >= self.row.len) return null;
                self.bits = self.row[self.word];
            }
            const bit = @ctz(self.bits);
            self.bits &= self.bits - 1;
            return self.world.pool_list.items[self.word * 64 + bit].type_id;
        }
    };

    /// Iterates the component type ids currently stored on `entity`. A dead entity yields nothing. The iterator
    /// reads the membership bitset, so it is invalidated by any structural mutation.
    pub fn componentTypesOf(self: *const World, entity: EntityHandle) ComponentTypeIterator {
        if (!self.isAlive(entity)) return .{ .world = self, .row = &.{}, .bits = 0 };
        const start = @as(usize, entity.index) * self.membership_words;
        const row = self.membership.items[start..][0..self.membership_words];
        return .{ .world = self, .row = row, .bits = row[0] };
    }

    /// Removes component `T` from `entity`, firing `onRemove` and logging tracked removals; returns `false` if absent.
    pub fn remove(self: *World, entity: EntityHandle, comptime T: type) !bool {
        try self.checkMutable();
        if (!self.isAlive(entity)) return false;
        const pool = self.pools.get(comptimeTypeId(T)) orelse return false;
        return try self.removeFromPool(entity, pool);
    }

    /// Removes the component identified by `tid` from `entity`; returns whether it was present.
    pub fn removeRaw(self: *World, entity: EntityHandle, tid: ComponentTypeId) !bool {
        try self.checkMutable();
        if (!self.isAlive(entity)) return false;
        const pool = self.pools.get(tid) orelse return false;
        return try self.removeFromPool(entity, pool);
    }

    fn removeFromPool(self: *World, entity: EntityHandle, pool: *ComponentPool) !bool {
        if (!pool.has(entity)) return false;
        try pool.reserveRemoval(self.allocator);
        pool.invokeHook(self, entity, .remove, pool.getBytes(entity).?);
        if (!pool.remove(entity, self.tick)) return false;
        self.clearMember(entity.index, pool);
        return true;
    }

    /// Contiguous `T` values in dense pool order, or null when a slice would not be a packed `[]T`.
    ///
    /// The slice is returned only when the component is registered, its size is nonzero, and the pool
    /// stride equals `@sizeOf(T)` with storage aligned for `T`. It lists every live entity that has `T`.
    /// Entities without `T` are absent from the pool, so the dense array has no holes; a removal
    /// swap-fills the gap and changes order. A join that also requires another component is not this
    /// slice. The pointer is invalid after the next structural mutation or pool growth.
    /// Change ticks are not stamped: use `get` or a write query when change detection must see the edit.
    /// Immutable types return null here; read them with `componentSliceConst`.
    pub fn componentSlice(self: *World, comptime T: type) ?[]T {
        if (comptime @hasDecl(T, "immutable") and T.immutable) return null;
        const slice = self.packedSlice(T) orelse return null;
        return @constCast(slice);
    }

    /// Read-only dense slice. See `componentSlice` for when the slice is valid.
    pub fn componentSliceConst(self: *const World, comptime T: type) ?[]const T {
        return self.packedSlice(T);
    }

    fn packedSlice(self: *const World, comptime T: type) ?[]const T {
        if (@sizeOf(T) == 0) return null;
        const pool = self.pools.get(comptimeTypeId(T)) orelse return null;
        if (pool.retired or pool.stride != @sizeOf(T)) return null;
        if (pool.dense_bytes.items.len == 0) return &.{};
        if (@intFromPtr(pool.dense_bytes.items.ptr) % @alignOf(T) != 0) return null;
        const count = pool.dense_entities.items.len;
        const bytes = pool.dense_bytes.items[0 .. count * pool.stride];
        const ptr: [*]const T = @ptrCast(@alignCast(bytes.ptr));
        return ptr[0..count];
    }

    /// Opens a `Query(spec)` scoped to `self.query_since` .. `self.tick`; caller must call `deinit()`
    /// before structurally mutating the world. Fails with `error.QueryDuringDespawnObserver` inside despawn observers.
    pub fn query(self: *World, comptime spec: anytype) !Query(spec) {
        if (self.despawn_observer_dispatch_depth > 0) return error.QueryDuringDespawnObserver;
        return Query(spec).init(self);
    }

    /// Retires a runtime-registered component. Typed Zig components stay registered for the life of
    /// the world. Every live instance is removed first, with remove hooks. The schema epoch advances,
    /// so a `DynamicQuery` opened before the call fails with `error.QuerySchemaInvalid` on the next read.
    /// A typed `Query` still blocks the call, because its rows hold pointers into the pool.
    /// Errors: `ComponentNotRegistered`, `TypedComponentCannotRetire`, `MutationDuringParallelPhase`,
    /// `MutationDuringActiveQuery`, `OutOfMemory`.
    pub fn retireDynamicComponent(self: *World, tid: ComponentTypeId) !void {
        if (@atomicLoad(bool, &self.parallel_phase, .acquire)) return error.MutationDuringParallelPhase;
        const open = @atomicLoad(u32, &self.active_queries, .acquire);
        const dynamic_open = @atomicLoad(u32, &self.dynamic_queries, .acquire);
        if (open > dynamic_open) return error.MutationDuringActiveQuery;
        const pool = self.pools.get(tid) orelse return error.ComponentNotRegistered;
        if (pool.set_bytes_fn != null) return error.TypedComponentCannotRetire;
        while (pool.dense_entities.items.len > 0) {
            const entity = pool.dense_entities.items[pool.dense_entities.items.len - 1];
            _ = try self.removeFromPool(entity, pool);
        }
        _ = self.pools.remove(tid);
        if (self.name_to_type.fetchRemove(pool.name)) |entry| self.allocator.free(entry.key);
        pool.retired = true;
        self.schema_epoch +%= 1;
    }

    /// Component id registered under `name`, or null when that schema is absent or retired.
    /// An inspector uses this to assemble a filter without compiling a typed query.
    pub fn componentTypeIdByName(self: *const World, name: []const u8) ?ComponentTypeId {
        return self.name_to_type.get(name);
    }

    /// Opens a read-only query over component ids chosen at runtime. The result owns its entity list
    /// and must be released with `deinit`. Iteration fails with `error.QuerySchemaInvalid` when a
    /// named schema is retired or the world's schema epoch no longer matches the plan.
    pub fn dynamicQuery(self: *World, allocator: std.mem.Allocator, type_ids: []const ComponentTypeId) !DynamicQuery {
        if (self.despawn_observer_dispatch_depth > 0) return error.QueryDuringDespawnObserver;
        return DynamicQuery.open(self, allocator, type_ids);
    }

    /// Clones `plan.roots`, and their descendants when requested, with the components and relationships the plan
    /// selects. Returns the old -> new mapping, which the caller owns and frees with `CloneResult.deinit`; the cloned
    /// entities stay alive. Source entities are not changed. A failed clone creates no entities. Hidden entities are
    /// cloned like visible ones, and each copy shares its source's visibility gate. A stored reference to an entity
    /// that is no longer alive is never copied: the clone writes `EntityHandle.invalid` for it under `.keep_external`
    /// and `.clear`, and fails with `error.StaleExternalReference` under `.error`. See `core/entity_clone.zig` for
    /// the component rules, external-reference policy and rollback guarantees.
    pub fn cloneEntities(self: *World, allocator: std.mem.Allocator, plan: entity_clone.EntityClonePlan) !entity_clone.CloneResult {
        return entity_clone.clone(self, allocator, plan);
    }

    /// Restorable copy of a world's entity, component and change-detection state, used to roll a failed tick back.
    /// `capture` copies the state into buffers the snapshot keeps between calls, so a steady capture/restore cycle
    /// allocates nothing once those buffers have grown. `restore` puts the world back to the captured state without
    /// allocating.
    ///
    /// Covered: entity generations and liveness, free list, GUIDs, visibility gates, pending entity references, and
    /// every pool's storage, change records and removal log. Membership bits are derived from the pools and are rebuilt
    /// on restore. A pool registered after the capture is emptied and keeps its index.
    ///
    /// Relation edges: the snapshot records every edge of each relationship (source, target, and the relationship's
    /// stable id) and its detach marks. Restoring removes the edges added after the capture, so the captured edges come
    /// back exactly, in order and with their marks. That needs the registry to refuse removals (`Registry.removals_frozen`,
    /// which a transactional sub-app tick sets): a removed edge would need an allocation to come back, and restore cannot
    /// allocate. A safe build checks that the captured edges are still a prefix of the live ones.
    ///
    /// Not covered: the change-detection tick (it stays monotonic, so change stamps never repeat), despawn observer
    /// callbacks and component hooks. Those are side effects, not component storage.
    pub const Snapshot = struct {
        allocator: std.mem.Allocator,
        generations: std.ArrayList(u32) = .empty,
        alive_flags: std.ArrayList(bool) = .empty,
        visibility_gates: std.ArrayList(?*VisibilityGate) = .empty,
        free_indices: std.ArrayList(u32) = .empty,
        free_list_rebuild_needed: bool = false,
        guids: std.ArrayList(EntityGuid) = .empty,
        next_guid: u128 = 1,
        pending_entity_references: std.ArrayList(PendingEntityReference) = .empty,
        dropped_entity_references: u64 = 0,
        entity_count: usize = 0,
        /// One copy per pool, indexed by `ComponentPool.pool_index`.
        pools: std.ArrayList(PoolCopy) = .empty,
        /// Every edge and the detach marks of each relationship, from `relationships.Registry.captureState`.
        relation_sets: std.ArrayListUnmanaged(relationships.SetCopy) = .empty,

        const PoolCopy = struct {
            tracked: bool = false,
            sparse: std.ArrayList(u32) = .empty,
            dense_entities: std.ArrayList(EntityHandle) = .empty,
            dense_bytes: std.array_list.Aligned(u8, .@"64") = .empty,
            added_ticks: std.ArrayList(u64) = .empty,
            changed_ticks: std.ArrayList(u64) = .empty,
            removed_log: std.ArrayList(RemovedRecord) = .empty,

            fn deinit(self: *PoolCopy, allocator: std.mem.Allocator) void {
                self.sparse.deinit(allocator);
                self.dense_entities.deinit(allocator);
                self.dense_bytes.deinit(allocator);
                self.added_ticks.deinit(allocator);
                self.changed_ticks.deinit(allocator);
                self.removed_log.deinit(allocator);
            }
        };

        /// Creates an empty snapshot whose buffers use `allocator`. It holds no memory until the first `capture`.
        pub fn init(allocator: std.mem.Allocator) Snapshot {
            return .{ .allocator = allocator };
        }

        /// Frees every buffer. The snapshot must not be restored afterwards.
        pub fn deinit(self: *Snapshot) void {
            const allocator = self.allocator;
            self.generations.deinit(allocator);
            self.alive_flags.deinit(allocator);
            self.visibility_gates.deinit(allocator);
            self.free_indices.deinit(allocator);
            self.guids.deinit(allocator);
            self.pending_entity_references.deinit(allocator);
            for (self.pools.items) |*copy| copy.deinit(allocator);
            self.pools.deinit(allocator);
            for (self.relation_sets.items) |*copy| copy.deinit(allocator);
            self.relation_sets.deinit(allocator);
        }

        /// Copies the state of `world` into this snapshot, replacing an earlier capture. Allocates only while the
        /// buffers grow. On `error.OutOfMemory` the world is untouched, and the snapshot must not be restored.
        pub fn capture(self: *Snapshot, world: *const World) !void {
            const allocator = self.allocator;
            try copyItems(allocator, &self.generations, world.generations.items);
            try copyItems(allocator, &self.alive_flags, world.alive_flags.items);
            try copyItems(allocator, &self.visibility_gates, world.visibility_gates.items);
            try copyItems(allocator, &self.free_indices, world.free_indices.items);
            self.free_list_rebuild_needed = world.free_list_rebuild_needed;
            try copyItems(allocator, &self.guids, world.guids.items);
            self.next_guid = world.next_guid;
            try copyItems(allocator, &self.pending_entity_references, world.pending_entity_references.items);
            self.dropped_entity_references = world.dropped_entity_references;
            self.entity_count = world.entity_count;
            try world.relations.captureState(allocator, &self.relation_sets);

            // Pools are never removed, so the copy list only grows to match the registered pools.
            while (self.pools.items.len < world.pool_list.items.len) try self.pools.append(allocator, .{});
            for (world.pool_list.items, self.pools.items[0..world.pool_list.items.len]) |pool, *copy| {
                copy.tracked = pool.tracked;
                try copyItems(allocator, &copy.sparse, pool.sparse.items);
                try copyItems(allocator, &copy.dense_entities, pool.dense_entities.items);
                try copyItems(allocator, &copy.dense_bytes, pool.dense_bytes.items);
                try copyItems(allocator, &copy.added_ticks, pool.added_ticks.items);
                try copyItems(allocator, &copy.changed_ticks, pool.changed_ticks.items);
                try copyItems(allocator, &copy.removed_log, pool.removed_log.items);
            }
        }

        /// Puts `world` back to the captured state. Does not allocate: capacity never shrinks while a tick runs, so the
        /// world's buffers already have room for everything captured. Call it only on a world that is not being
        /// iterated, and only after `capture` succeeded for that world.
        pub fn restore(self: *const Snapshot, world: *World) void {
            world.relations.restoreState(self.relation_sets.items);
            for (world.pool_list.items, 0..) |pool, index| {
                if (index < self.pools.items.len) {
                    restorePool(pool, &self.pools.items[index]);
                } else {
                    emptyPool(pool);
                }
            }
            restoreItems(&world.generations, self.generations.items);
            restoreItems(&world.alive_flags, self.alive_flags.items);
            restoreItems(&world.visibility_gates, self.visibility_gates.items);
            restoreItems(&world.free_indices, self.free_indices.items);
            world.free_list_rebuild_needed = self.free_list_rebuild_needed;
            restoreItems(&world.guids, self.guids.items);
            world.rebuildGuidIndexAssumeCapacity();
            world.next_guid = self.next_guid;
            restoreItems(&world.pending_entity_references, self.pending_entity_references.items);
            world.compactPendingReferences();
            world.dropped_entity_references = self.dropped_entity_references;
            world.entity_count = self.entity_count;
            world.rebuildMembership();
        }

        /// Replaces the contents of `dst` with `src`, allocating only when `dst` must grow.
        fn copyItems(allocator: std.mem.Allocator, dst: anytype, src: anytype) !void {
            dst.clearRetainingCapacity();
            try dst.appendSlice(allocator, src);
        }

        /// Replaces the contents of `dst` with `saved` without allocating. The caller guarantees the capacity.
        fn restoreItems(dst: anytype, saved: anytype) void {
            std.debug.assert(dst.capacity >= saved.len);
            dst.clearRetainingCapacity();
            dst.appendSliceAssumeCapacity(saved);
        }

        /// Restores the sparse index to `saved`. The live length is kept, with absent entries past `saved`, so no
        /// index that was valid before the restore becomes out of range.
        fn restoreSparse(sparse: *std.ArrayList(u32), saved: []const u32) void {
            const live_len = sparse.items.len;
            restoreItems(sparse, saved);
            if (live_len > saved.len) sparse.appendNTimesAssumeCapacity(ABSENT_INDEX, live_len - saved.len);
        }

        fn restorePool(pool: *ComponentPool, copy: *const PoolCopy) void {
            pool.tracked = copy.tracked;
            restoreSparse(&pool.sparse, copy.sparse.items);
            restoreItems(&pool.dense_entities, copy.dense_entities.items);
            restoreItems(&pool.dense_bytes, copy.dense_bytes.items);
            restoreItems(&pool.added_ticks, copy.added_ticks.items);
            restoreItems(&pool.changed_ticks, copy.changed_ticks.items);
            restoreItems(&pool.removed_log, copy.removed_log.items);
        }

        /// Empties a pool that did not exist at capture time. It stays registered, with every index absent.
        fn emptyPool(pool: *ComponentPool) void {
            pool.tracked = false;
            @memset(pool.sparse.items, ABSENT_INDEX);
            pool.dense_entities.clearRetainingCapacity();
            pool.dense_bytes.clearRetainingCapacity();
            pool.added_ticks.clearRetainingCapacity();
            pool.changed_ticks.clearRetainingCapacity();
            pool.removed_log.clearRetainingCapacity();
        }
    };

    /// Rebuilds the membership bitset from the pools, so it agrees with them after `Snapshot.restore`. Assumes the
    /// membership capacity already covers the restored slot count, which holds because capacity never shrinks.
    fn rebuildMembership(self: *World) void {
        const size = self.generations.items.len * self.membership_words;
        std.debug.assert(self.membership.capacity >= size);
        self.membership.clearRetainingCapacity();
        self.membership.appendNTimesAssumeCapacity(0, size);
        for (self.pool_list.items) |pool| {
            for (pool.dense_entities.items) |entity| self.markMember(entity.index, pool);
        }
    }
};

const PlannedComponentWrite = struct {
    type_id: ComponentTypeId,
    /// Set while storage is reserved. Pools are never moved or removed.
    pool: ?*ComponentPool = null,
    bytes: []u8,
    explicit: bool = false,
    was_present: bool = false,
    will_write: bool = false,
    wrote: bool = false,
    backup_bytes: ?[]u8 = null,
    backup_added_tick: u64 = 0,
    backup_changed_tick: u64 = 0,

    fn resolvePool(self: *PlannedComponentWrite, world: *World) !*ComponentPool {
        const pool = world.pools.get(self.type_id) orelse return error.ComponentNotRegistered;
        self.pool = pool;
        return pool;
    }
};

/// Prepares a set of typed components before mutating an entity. All fallible allocation occurs
/// during collection/preflight; after that, application writes are allocation-free and callbacks
/// are non-fallible.
const ComponentWritePlan = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(PlannedComponentWrite) = .empty,

    fn init(allocator: std.mem.Allocator) ComponentWritePlan {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *ComponentWritePlan) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.bytes);
            if (entry.backup_bytes) |backup| self.allocator.free(backup);
        }
        self.entries.deinit(self.allocator);
    }

    fn collect(
        self: *ComponentWritePlan,
        world: *World,
        comptime T: type,
        value: T,
        explicit: bool,
        stack: *[64]ComponentTypeId,
        depth: usize,
    ) anyerror!void {
        if (depth == stack.len) return error.RequiredComponentDepthExceeded;
        const type_id = try world.registerComponent(T);
        for (stack[0..depth]) |parent_id| {
            if (parent_id == type_id) return error.RequiredComponentCycle;
        }
        stack[depth] = type_id;

        if (@hasDecl(T, "required_components")) {
            inline for (T.required_components) |Required| {
                const required_value: Required = .{};
                try self.collect(world, Required, required_value, false, stack, depth + 1);
            }
        }
        if (@hasDecl(T, "exclusive_group")) {
            if (!try self.admitExclusive(world, type_id, explicit)) return;
        }
        try self.add(type_id, std.mem.asBytes(&value), explicit);
    }

    /// Keeps at most one component of an exclusive group in the plan. An explicit value replaces a required default,
    /// and a required default is dropped (returns false) next to any other member. Two explicit members fail.
    fn admitExclusive(self: *ComponentWritePlan, world: *World, type_id: ComponentTypeId, explicit: bool) !bool {
        const group = world.pools.get(type_id).?.exclusive_group;
        for (self.entries.items, 0..) |entry, index| {
            if (entry.type_id == type_id or world.pools.get(entry.type_id).?.exclusive_group != group) continue;
            if (!explicit) return false;
            if (entry.explicit) return error.ExclusiveComponentConflict;
            self.allocator.free(entry.bytes);
            _ = self.entries.orderedRemove(index);
            return true;
        }
        return true;
    }

    fn add(self: *ComponentWritePlan, type_id: ComponentTypeId, bytes: []const u8, explicit: bool) !void {
        for (self.entries.items) |*entry| {
            if (entry.type_id != type_id) continue;
            if (explicit) {
                if (entry.bytes.len != bytes.len) return error.ComponentLayoutMismatch;
                @memcpy(entry.bytes, bytes);
                entry.explicit = true;
            }
            return;
        }
        const bytes_copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(bytes_copy);
        try self.entries.append(self.allocator, .{
            .type_id = type_id,
            .bytes = bytes_copy,
            .explicit = explicit,
        });
    }

    fn collectBundle(self: *ComponentWritePlan, world: *World, bundle: anytype) !void {
        const Bundle = @TypeOf(bundle);
        validateComponentBundle(Bundle);
        var stack: [64]ComponentTypeId = undefined;
        const struct_info = @typeInfo(Bundle).@"struct";
        inline for (struct_info.field_names, struct_info.field_types) |field_name, Component| {
            const value: Component = @field(bundle, field_name);
            try self.collect(world, Component, value, true, &stack, 0);
        }
    }

    /// Replaces the bytes of the bundle's own components in a plan that `collectBundle` built for the same type.
    fn setBundleBytes(self: *ComponentWritePlan, bundle: anytype) void {
        const struct_info = @typeInfo(@TypeOf(bundle)).@"struct";
        inline for (struct_info.field_names, struct_info.field_types) |field_name, Component| {
            const type_id = World.comptimeTypeId(Component);
            const entry = for (self.entries.items) |*candidate| {
                if (candidate.type_id == type_id) break candidate;
            } else unreachable;
            const value: Component = @field(bundle, field_name);
            @memcpy(entry.bytes, std.mem.asBytes(&value));
        }
    }

    fn reserveForEntity(self: *ComponentWritePlan, world: *World, entity: EntityHandle) !void {
        for (self.entries.items) |*entry| {
            const pool = try entry.resolvePool(world);
            entry.was_present = pool.has(entity);
            entry.will_write = entry.explicit or (!entry.was_present and world.rivalOf(entity, pool) == null);
            if (!entry.will_write) continue;
            if (!entry.was_present) try world.reserveRivalRemoval(entity, pool);
            if (entry.was_present) {
                const current = pool.getBytes(entity).?;
                entry.backup_bytes = try self.allocator.dupe(u8, current);
                if (pool.tracked) {
                    const dense = pool.sparse.items[entity.index];
                    entry.backup_added_tick = pool.added_ticks.items[dense];
                    entry.backup_changed_tick = pool.changed_ticks.items[dense];
                }
            } else {
                try pool.reserve(world.allocator, 1, entity.index);
            }
        }
    }

    fn rollback(self: *ComponentWritePlan, world: *World, entity: EntityHandle) void {
        var i = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            const entry = &self.entries.items[i];
            if (!entry.wrote) continue;
            const pool = entry.pool.?;
            if (entry.was_present) {
                pool.setBytes(world.allocator, entity, entry.backup_bytes.?, world.tick) catch unreachable;
                if (pool.tracked) {
                    const dense = pool.sparse.items[entity.index];
                    pool.added_ticks.items[dense] = entry.backup_added_tick;
                    pool.changed_ticks.items[dense] = entry.backup_changed_tick;
                }
            } else {
                _ = pool.removeWithoutLog(entity);
                world.clearMember(entity.index, pool);
            }
            entry.wrote = false;
        }
    }

    fn writePrepared(self: *ComponentWritePlan, world: *World, entity: EntityHandle) !void {
        // Replacements report the previous bytes before any value in the set is changed.
        for (self.entries.items) |entry| {
            if (!entry.will_write or !entry.was_present) continue;
            const pool = entry.pool.?;
            pool.invokeHook(world, entity, .replace, entry.backup_bytes.?);
        }

        for (self.entries.items) |*entry| {
            if (!entry.will_write) continue;
            const pool = entry.pool.?;
            world.storeBytes(entity, pool, entry.bytes) catch |err| {
                self.rollback(world, entity);
                return err;
            };
            entry.wrote = true;
        }
    }

    fn notifyPrepared(self: *ComponentWritePlan, world: *World, entity: EntityHandle) void {
        // A component that the new values exclude leaves first, so no onAdd sees both.
        for (self.entries.items) |*entry| {
            if (entry.will_write and !entry.was_present) world.removeRivals(entity, entry.pool.?);
        }
        // onInsert runs after every insertion and replacement; onAdd runs only for new values.
        for (self.entries.items) |*entry| {
            if (!entry.will_write) continue;
            const pool = entry.pool.?;
            const current = pool.getBytes(entity).?;
            if (!entry.was_present) pool.invokeHook(world, entity, .add, current);
            pool.invokeHook(world, entity, .insert, current);
            entry.wrote = false;
        }
    }

    fn apply(self: *ComponentWritePlan, world: *World, entity: EntityHandle) !void {
        try self.reserveForEntity(world, entity);
        try self.writePrepared(world, entity);
        self.notifyPrepared(world, entity);
    }
};

/// Builds an ECS query iterator type over `spec` (`write`, `read`, `without`, `added`, `changed`, `optional`, `any_of`,
/// `allow`). Active queries increment `World.active_queries` until `deinit()`, blocking structural world mutations.
///
/// Default filters: a query skips entities behind an inactive `VisibilityGate` and entities holding `Disabled` or
/// another disabling component (`World.registerDisablingComponent`). Naming a disabling component in any term
/// lifts its filter. `.allow = .{T, ...}` lifts filters without other effect: list a disabling component to see
/// entities that hold it, or `VisibilityGate` to also see entities behind inactive gates.
pub fn Query(comptime spec: anytype) type {
    const write_types = if (@hasField(@TypeOf(spec), "write")) spec.write else .{};
    const read_types = if (@hasField(@TypeOf(spec), "read")) spec.read else .{};
    // `.without = .{T, ...}` excludes entities that currently hold any listed component.
    const without_types = if (@hasField(@TypeOf(spec), "without")) spec.without else .{};
    // `.added` / `.changed` keep only entities whose component was added / modified since the
    // query's `since` tick (requires `World.enableChangeTracking`). `.optional` terms are read
    // through `Row.optional`.
    const added_types = if (@hasField(@TypeOf(spec), "added")) spec.added else .{};
    const changed_types = if (@hasField(@TypeOf(spec), "changed")) spec.changed else .{};
    const optional_types = if (@hasField(@TypeOf(spec), "optional")) spec.optional else .{};
    // `.any_of = .{A, B}` matches when the entity has at least one listed component.
    const any_of_types = if (@hasField(@TypeOf(spec), "any_of")) spec.any_of else .{};
    // `.allow = .{T, ...}` lifts the default filter for each listed disabling component, or for visibility
    // gates when it lists `VisibilityGate`, without requiring or excluding anything.
    const allow_types = if (@hasField(@TypeOf(spec), "allow")) spec.allow else .{};
    comptime {
        for (write_types) |T| {
            if (@hasDecl(T, "immutable") and T.immutable) {
                @compileError("Query cannot write immutable component " ++ @typeName(T) ++ "; read it and replace it with World.set");
            }
        }
    }
    const total_terms = write_types.len + read_types.len;
    const mentioned_types = write_types ++ read_types ++ without_types ++ added_types ++ changed_types ++
        optional_types ++ any_of_types ++ allow_types;
    const allows_hidden = comptime blk: {
        for (allow_types) |T| {
            if (T == VisibilityGate) break :blk true;
        }
        break :blk false;
    };
    // Type ids of every component the query names; a disabling component among them is not filtered.
    const mentioned_ids = comptime blk: {
        var ids: [mentioned_types.len]ComponentTypeId = undefined;
        for (mentioned_types, 0..) |T, i| ids[i] = World.comptimeTypeId(T);
        const frozen = ids;
        break :blk frozen;
    };

    return struct {
        const Self = @This();

        /// Matched entity row returned by `next()`, `single()`, or `getMany()`.
        pub const Row = struct {
            query_ptr: *const Self,
            entity: EntityHandle,
            w_dense: [write_types.len]u32,
            r_dense: [read_types.len]u32,

            /// Returns a read-only pointer to component `T` declared in `read` or `write`.
            pub fn read(self: Row, comptime T: type) *const T {
                inline for (read_types, 0..) |RT, idx| {
                    if (RT == T) {
                        if (@sizeOf(T) == 0) {
                            const Zst = struct {
                                var dummy: T = undefined;
                            };
                            return &Zst.dummy;
                        }
                        const pool = self.query_ptr.read_pools[idx].?;
                        const start = @as(usize, self.r_dense[idx]) * pool.stride;
                        return @ptrCast(@alignCast(pool.dense_bytes.items[start .. start + pool.elem_size].ptr));
                    }
                }
                inline for (write_types, 0..) |WT, idx| {
                    if (WT == T) {
                        if (@sizeOf(T) == 0) {
                            const Zst = struct {
                                var dummy: T = undefined;
                            };
                            return &Zst.dummy;
                        }
                        const pool = self.query_ptr.write_pools[idx].?;
                        const start = @as(usize, self.w_dense[idx]) * pool.stride;
                        return @ptrCast(@alignCast(pool.dense_bytes.items[start .. start + pool.elem_size].ptr));
                    }
                }
                @compileError("Component type not present in Query spec");
            }

            /// Returns the optional component `T` of this row's entity, or null when absent.
            pub fn optional(self: Row, comptime T: type) ?*const T {
                inline for (optional_types, 0..) |OT, idx| {
                    if (OT == T) {
                        const pool = self.query_ptr.optional_pools[idx] orelse return null;
                        const bytes = pool.getBytesConst(self.entity) orelse return null;
                        if (@sizeOf(T) == 0) {
                            const Zst = struct {
                                var dummy: T = undefined;
                            };
                            return &Zst.dummy;
                        }
                        return @ptrCast(@alignCast(bytes.ptr));
                    }
                }
                @compileError("Component type not declared as optional in Query spec");
            }

            /// Returns a mutable pointer to component `T` declared in `write`, stamping `write_tick` if tracked.
            pub fn write(self: Row, comptime T: type) *T {
                inline for (write_types, 0..) |WT, idx| {
                    if (WT == T) {
                        if (@sizeOf(T) == 0) {
                            const Zst = struct {
                                var dummy: T = undefined;
                            };
                            return &Zst.dummy;
                        }
                        const pool = self.query_ptr.write_pools[idx].?;
                        if (pool.tracked) pool.stampChanged(self.w_dense[idx], self.query_ptr.write_tick);
                        const start = @as(usize, self.w_dense[idx]) * pool.stride;
                        return @ptrCast(@alignCast(pool.dense_bytes.items[start .. start + pool.elem_size].ptr));
                    }
                }
                @compileError("Component type not declared as write in Query spec");
            }
        };

        /// Errors from `single` when the query does not match exactly one entity.
        pub const SingleError = error{ NoEntities, MultipleEntities, InactiveQuery };

        /// Errors from `getMany` when one of the requested entities cannot produce a unique row.
        pub const GetManyError = error{
            InactiveQuery,
            NoRequiredComponents,
            InvalidOutputLength,
            DuplicateEntity,
            EntityDoesNotMatch,
            OutOfMemory,
        };

        world: *World,
        driver_pool: ?*ComponentPool,
        write_pools: [write_types.len]?*ComponentPool,
        read_pools: [read_types.len]?*ComponentPool,
        /// Pools of excluded types; null when the type is not registered (nothing to exclude).
        without_pools: [without_types.len]?*ComponentPool,
        added_pools: [added_types.len]?*ComponentPool,
        changed_pools: [changed_types.len]?*ComponentPool,
        optional_pools: [optional_types.len]?*ComponentPool,
        any_of_pools: [any_of_types.len]?*ComponentPool,
        /// Change-detection threshold (`World.query_since` for `init`, the system's for `initWith`).
        since: u64,
        /// Tick stamped on components written through `Row.write`.
        write_tick: u64,
        cursor: usize,
        active: bool = true,
        /// True when `disabled_pools` holds at least one pool; `next` reads it once per call.
        has_disabled_pools: bool = false,
        any_of_pool_cursor: usize = 0,
        /// Number of entries of `disabled_pools` in use. Zero in the common case.
        disabled_pool_count: usize = 0,
        /// Non-empty pools of disabling components this query filters out; see `World.disablingComponents`.
        disabled_pools: [max_disabling_components]*ComponentPool = undefined,

        /// Opens a query using `world`'s current `query_since` and `tick`. Caller must call `deinit()`.
        pub fn init(world: *World) !Self {
            return initWith(world, world.query_since, world.tick);
        }

        /// Like `init` but with explicit change-detection state, so concurrently running systems
        /// each use their own threshold and write tick instead of the shared world values.
        pub fn initWith(world: *World, since: u64, write_tick: u64) !Self {
            var smallest: ?*ComponentPool = null;
            var w_pools: [write_types.len]?*ComponentPool = @splat(null);
            var r_pools: [read_types.len]?*ComponentPool = @splat(null);
            var missing = false;

            inline for (write_types, 0..) |T, idx| {
                const pool = world.pools.get(World.comptimeTypeId(T));
                w_pools[idx] = pool;
                if (pool == null) {
                    missing = true;
                } else if (smallest == null or pool.?.dense_entities.items.len < smallest.?.dense_entities.items.len) {
                    smallest = pool;
                }
            }
            inline for (read_types, 0..) |T, idx| {
                const pool = world.pools.get(World.comptimeTypeId(T));
                r_pools[idx] = pool;
                if (pool == null) {
                    missing = true;
                } else if (smallest == null or pool.?.dense_entities.items.len < smallest.?.dense_entities.items.len) {
                    smallest = pool;
                }
            }

            var x_pools: [without_types.len]?*ComponentPool = @splat(null);
            inline for (without_types, 0..) |T, idx| {
                x_pools[idx] = world.pools.get(World.comptimeTypeId(T));
            }

            var ad_pools: [added_types.len]?*ComponentPool = @splat(null);
            var ch_pools: [changed_types.len]?*ComponentPool = @splat(null);
            var op_pools: [optional_types.len]?*ComponentPool = @splat(null);
            var any_pools: [any_of_types.len]?*ComponentPool = @splat(null);
            inline for (added_types, 0..) |T, idx| {
                if (world.pools.get(World.comptimeTypeId(T))) |pool| {
                    if (!pool.tracked) return error.ChangeTrackingNotEnabled;
                    ad_pools[idx] = pool;
                } else {
                    missing = true;
                }
            }
            inline for (changed_types, 0..) |T, idx| {
                if (world.pools.get(World.comptimeTypeId(T))) |pool| {
                    if (!pool.tracked) return error.ChangeTrackingNotEnabled;
                    ch_pools[idx] = pool;
                } else {
                    missing = true;
                }
            }
            inline for (optional_types, 0..) |T, idx| {
                op_pools[idx] = world.pools.get(World.comptimeTypeId(T));
            }
            inline for (any_of_types, 0..) |T, idx| {
                any_pools[idx] = world.pools.get(World.comptimeTypeId(T));
            }

            // Resolved once per query. Membership cannot change while the query is open (structural
            // mutation is rejected), so an empty pool here stays empty and can be skipped.
            var dis_pools: [max_disabling_components]*ComponentPool = undefined;
            var dis_count: usize = 0;
            for (world.disablingComponents()) |tid| {
                if (std.mem.indexOfScalar(ComponentTypeId, &mentioned_ids, tid) != null) continue;
                const pool = world.pools.get(tid) orelse continue;
                if (pool.dense_entities.items.len == 0) continue;
                dis_pools[dis_count] = pool;
                dis_count += 1;
            }

            _ = @atomicRmw(u32, &world.active_queries, .Add, 1, .acq_rel);
            return .{
                .disabled_pools = dis_pools,
                .disabled_pool_count = dis_count,
                .has_disabled_pools = dis_count != 0,
                .world = world,
                .driver_pool = if (missing) null else smallest,
                .write_pools = w_pools,
                .read_pools = r_pools,
                .without_pools = x_pools,
                .added_pools = ad_pools,
                .changed_pools = ch_pools,
                .optional_pools = op_pools,
                .any_of_pools = any_pools,
                .since = since,
                .write_tick = write_tick,
                .cursor = 0,
            };
        }

        fn addedMatches(self: *const Self, idx: usize, entity: EntityHandle) bool {
            const pool = self.added_pools[idx] orelse return false;
            if (entity.index >= pool.sparse.items.len) return false;
            const d = pool.sparse.items[entity.index];
            if (d == ABSENT_INDEX or pool.dense_entities.items[d].generation != entity.generation) return false;
            return pool.added_ticks.items[d] > self.since;
        }

        fn changedMatches(self: *const Self, idx: usize, entity: EntityHandle) bool {
            const pool = self.changed_pools[idx] orelse return false;
            if (entity.index >= pool.sparse.items.len) return false;
            const d = pool.sparse.items[entity.index];
            if (d == ABSENT_INDEX or pool.dense_entities.items[d].generation != entity.generation) return false;
            return pool.changed_ticks.items[d] > self.since;
        }

        /// Whether an `.added` or `.changed` term names a pool without any such component since `since`. Then no row can
        /// match, and `next` returns without visiting an entity.
        inline fn nothingNew(self: *const Self) bool {
            inline for (0..added_types.len) |idx| {
                const pool = self.added_pools[idx] orelse return true;
                if (pool.last_added_tick <= self.since) return true;
            }
            inline for (0..changed_types.len) |idx| {
                const pool = self.changed_pools[idx] orelse return true;
                if (@atomicLoad(u64, &pool.last_changed_tick, .monotonic) <= self.since) return true;
            }
            return false;
        }

        fn filtersMatch(self: *const Self, entity: EntityHandle) bool {
            if (self.has_disabled_pools and self.anyDisabledPoolHas(entity)) return false;
            return self.filtersMatchExceptDisabled(entity);
        }

        inline fn filtersMatchExceptDisabled(self: *const Self, entity: EntityHandle) bool {
            if (comptime allows_hidden) {
                if (!self.world.isAlive(entity)) return false;
            } else if (!self.world.isVisible(entity)) return false;
            inline for (0..without_types.len) |idx| {
                if (self.without_pools[idx]) |pool| {
                    if (pool.has(entity)) return false;
                }
            }
            inline for (0..added_types.len) |idx| {
                if (!self.addedMatches(idx, entity)) return false;
            }
            inline for (0..changed_types.len) |idx| {
                if (!self.changedMatches(idx, entity)) return false;
            }
            if (any_of_types.len > 0) {
                var has_any = false;
                inline for (0..any_of_types.len) |idx| {
                    if (self.any_of_pools[idx]) |pool| {
                        if (pool.has(entity)) has_any = true;
                    }
                }
                if (!has_any) return false;
            }
            return true;
        }

        // Inline: an out-of-line call on the row path measured slower for every row, even when it was never taken.
        inline fn anyDisabledPoolHas(self: *const Self, entity: EntityHandle) bool {
            for (self.disabled_pools[0..self.disabled_pool_count]) |pool| {
                if (pool.has(entity)) return true;
            }
            return false;
        }

        fn rowForEntity(self: *Self, entity: EntityHandle) ?Row {
            if (!self.world.isAlive(entity) or !self.filtersMatch(entity)) return null;

            var w_dense: [write_types.len]u32 = undefined;
            var r_dense: [read_types.len]u32 = undefined;
            inline for (write_types, 0..) |_, idx| {
                const pool = self.write_pools[idx] orelse return null;
                if (entity.index >= pool.sparse.items.len) return null;
                const dense = pool.sparse.items[entity.index];
                if (dense == ABSENT_INDEX or pool.dense_entities.items[dense].generation != entity.generation) return null;
                w_dense[idx] = dense;
            }
            inline for (read_types, 0..) |_, idx| {
                const pool = self.read_pools[idx] orelse return null;
                if (entity.index >= pool.sparse.items.len) return null;
                const dense = pool.sparse.items[entity.index];
                if (dense == ABSENT_INDEX or pool.dense_entities.items[dense].generation != entity.generation) return null;
                r_dense[idx] = dense;
            }
            return .{
                .query_ptr = self,
                .entity = entity,
                .w_dense = w_dense,
                .r_dense = r_dense,
            };
        }

        fn nextAnyOfOnly(self: *Self) ?Row {
            while (self.any_of_pool_cursor < any_of_types.len) {
                const pool_index = self.any_of_pool_cursor;
                const pool = self.any_of_pools[pool_index] orelse {
                    self.any_of_pool_cursor += 1;
                    self.cursor = 0;
                    continue;
                };
                while (self.cursor < pool.dense_entities.items.len) {
                    const entity = pool.dense_entities.items[self.cursor];
                    self.cursor += 1;
                    var already_emitted = false;
                    inline for (0..any_of_types.len) |previous_index| {
                        if (previous_index < pool_index) {
                            if (self.any_of_pools[previous_index]) |previous_pool| {
                                if (previous_pool.has(entity)) already_emitted = true;
                            }
                        }
                    }
                    if (already_emitted or !self.world.isAlive(entity) or !self.filtersMatch(entity)) continue;
                    return .{
                        .query_ptr = self,
                        .entity = entity,
                        .w_dense = .{},
                        .r_dense = .{},
                    };
                }
                self.any_of_pool_cursor += 1;
                self.cursor = 0;
            }
            return null;
        }

        /// Returns the sole matching row, or an error if the query matches zero or multiple entities.
        pub fn single(self: *Self) SingleError!Row {
            if (!self.active) return error.InactiveQuery;
            const first = self.next() orelse return error.NoEntities;
            if (self.next() != null) return error.MultipleEntities;
            return first;
        }

        /// Resolves explicit entities without advancing the query iterator. Output rows retain the
        /// input order. Duplicate handles are rejected to prevent aliased mutable rows. Concurrent
        /// calls require this World's allocator to support concurrent allocations.
        pub fn getMany(self: *Self, entities: []const EntityHandle, out_rows: []Row) GetManyError!void {
            if (!self.active) return error.InactiveQuery;
            if (total_terms == 0 and any_of_types.len == 0) return error.NoRequiredComponents;
            if (out_rows.len != entities.len) return error.InvalidOutputLength;
            if (entities.len <= 16) {
                for (entities, 0..) |entity, idx| {
                    for (entities[0..idx]) |previous| {
                        if (std.meta.eql(entity, previous)) return error.DuplicateEntity;
                    }
                }
            } else {
                var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
                defer seen.deinit(self.world.allocator);
                try seen.ensureTotalCapacity(self.world.allocator, @intCast(entities.len));
                for (entities) |entity| {
                    const entry = try seen.getOrPut(self.world.allocator, entity.toU64());
                    if (entry.found_existing) return error.DuplicateEntity;
                }
            }
            for (entities, 0..) |entity, idx| {
                out_rows[idx] = self.rowForEntity(entity) orelse return error.EntityDoesNotMatch;
            }
        }

        /// Streams matching rows into bounded batches. Each task owns its row slice, so temporary
        /// row storage is bounded by the number of outstanding task handles, not the query size.
        /// The query must stay active until this call returns, and callback context must be safe
        /// to share between workers.
        ///
        /// A task of `pool` cannot wait for other tasks of the same pool, so a call from inside one runs every row on the
        /// calling thread. It stops with `error.Canceled` when that task is cancelled.
        pub fn parIter(
            self: *Self,
            pool: *tasks_mod.TaskPool,
            allocator: std.mem.Allocator,
            comptime chunk_size: usize,
            context: anytype,
            comptime callback: fn (@TypeOf(context), Row) anyerror!void,
        ) anyerror!void {
            if (!self.active) return error.InactiveQuery;
            if (chunk_size == 0) return error.InvalidChunkSize;
            if (pool.callerToken()) |token| {
                while (self.next()) |row| {
                    if (token.isCancelled()) return error.Canceled;
                    try callback(context, row);
                }
                return;
            }
            var handles: std.ArrayList(tasks_mod.TaskHandle(void)) = .empty;
            defer handles.deinit(allocator);
            const configured_limit = std.math.add(usize, pool.config.queue_capacity, pool.config.worker_count) catch return error.BatchCapacityOverflow;
            const in_flight_limit = @max(@as(usize, 1), configured_limit);
            try handles.ensureTotalCapacity(allocator, in_flight_limit);
            const group = try pool.createGroup();
            const Batch = struct {
                rows: []Row,
                rows_allocator: std.mem.Allocator,
                context: @TypeOf(context),
                callback: *const fn (@TypeOf(context), Row) anyerror!void,

                fn execute(batch: @This(), token: tasks_mod.CancellationToken, _: std.Io) anyerror!void {
                    for (batch.rows) |row| {
                        if (token.isCancelled()) return error.Canceled;
                        try batch.callback(batch.context, row);
                    }
                }

                fn deinit(_: std.mem.Allocator, batch: *@This()) void {
                    batch.rows_allocator.free(batch.rows);
                }
            };
            var handles_finished = false;
            errdefer if (!handles_finished) {
                _ = finishTaskHandles(handles.items, pool, group, true);
                handles.clearRetainingCapacity();
            };
            errdefer _ = pool.cancelAndWaitGroup(group);

            while (true) {
                var chunk: std.ArrayList(Row) = .empty;
                defer chunk.deinit(allocator);
                try chunk.ensureTotalCapacity(allocator, chunk_size);
                while (chunk.items.len < chunk_size) {
                    const row = self.next() orelse break;
                    chunk.appendAssumeCapacity(row);
                }
                if (chunk.items.len == 0) break;
                const owned_rows = try chunk.toOwnedSlice(allocator);
                var context_owned = true;
                errdefer if (context_owned) allocator.free(owned_rows);
                while (context_owned) {
                    const batch = Batch{ .rows = owned_rows, .rows_allocator = allocator, .context = context, .callback = callback };
                    const handle = pool.submitOwned(void, batch, Batch.execute, .{ .group = group }, Batch.deinit, null) catch |err| {
                        if ((err == error.QueueFull or err == error.TaskCapacityFull) and handles.items.len > 0) {
                            if (finishTaskHandles(handles.items, pool, group, false)) |task_err| {
                                handles_finished = true;
                                allocator.free(owned_rows);
                                context_owned = false;
                                return task_err;
                            }
                            handles.clearRetainingCapacity();
                            continue;
                        }
                        allocator.free(owned_rows);
                        context_owned = false;
                        _ = pool.cancelGroup(group);
                        _ = finishTaskHandles(handles.items, pool, group, true);
                        handles_finished = true;
                        return err;
                    };
                    context_owned = false;
                    handles.appendAssumeCapacity(handle);
                }
                if (handles.items.len >= in_flight_limit) {
                    if (finishTaskHandles(handles.items, pool, group, false)) |task_err| {
                        handles_finished = true;
                        return task_err;
                    }
                    handles.clearRetainingCapacity();
                }
            }
            if (finishTaskHandles(handles.items, pool, group, false)) |task_err| {
                handles_finished = true;
                return task_err;
            }
            handles_finished = true;
            _ = pool.cancelAndWaitGroup(group);
        }

        fn finishTaskHandles(
            handles: []tasks_mod.TaskHandle(void),
            pool: *tasks_mod.TaskPool,
            group: tasks_mod.TaskGroup,
            cancel_remaining: bool,
        ) ?anyerror {
            if (cancel_remaining) _ = pool.cancelGroup(group);
            var first_error: ?anyerror = null;
            for (handles) |*handle| {
                handle.wait() catch |err| {
                    if (first_error == null) first_error = err;
                };
                _ = handle.take() catch |err| {
                    if (first_error == null) first_error = err;
                    if (!cancel_remaining) _ = pool.cancelGroup(group);
                };
                handle.deinit() catch |err| {
                    if (first_error == null) first_error = err;
                };
            }
            return first_error;
        }

        /// Live query values must not be copied; deinitializing the same value more than once is safe.
        pub fn deinit(self: *Self) void {
            if (!self.active) return;
            self.active = false;
            _ = @atomicRmw(u32, &self.world.active_queries, .Sub, 1, .acq_rel);
        }

        /// Advances the cursor and returns the next matching `Row`, or `null` when exhausted or inactive.
        pub fn next(self: *Self) ?Row {
            if (!self.active) return null;
            if (total_terms == 0) {
                if (any_of_types.len == 0) return null;
                return self.nextAnyOfOnly();
            }
            const driver = self.driver_pool orelse return null;
            if (self.nothingNew()) return null;
            // Read once per call: the common case has no disabled pool, so skipped rows test a local, not the query.
            const check_disabled = self.has_disabled_pools;

            while (self.cursor < driver.dense_entities.items.len) {
                const driver_dense: u32 = @intCast(self.cursor);
                const entity = driver.dense_entities.items[self.cursor];
                self.cursor += 1;

                var w_dense: [write_types.len]u32 = undefined;
                var r_dense: [read_types.len]u32 = undefined;
                if (!self.filtersMatchExceptDisabled(entity)) continue;
                if (check_disabled and self.anyDisabledPoolHas(entity)) continue;

                var matches = true;

                inline for (0..write_types.len) |idx| {
                    const pool = self.write_pools[idx].?;
                    if (pool == driver) {
                        w_dense[idx] = driver_dense;
                    } else if (entity.index < pool.sparse.items.len) {
                        const d = pool.sparse.items[entity.index];
                        if (d == ABSENT_INDEX or pool.dense_entities.items[d].generation != entity.generation) {
                            matches = false;
                            break;
                        }
                        w_dense[idx] = d;
                    } else {
                        matches = false;
                        break;
                    }
                }
                if (matches) {
                    inline for (0..read_types.len) |idx| {
                        const pool = self.read_pools[idx].?;
                        if (pool == driver) {
                            r_dense[idx] = driver_dense;
                        } else if (entity.index < pool.sparse.items.len) {
                            const d = pool.sparse.items[entity.index];
                            if (d == ABSENT_INDEX or pool.dense_entities.items[d].generation != entity.generation) {
                                matches = false;
                                break;
                            }
                            r_dense[idx] = d;
                        } else {
                            matches = false;
                            break;
                        }
                    }
                }
                if (matches) {
                    return .{
                        .query_ptr = self,
                        .entity = entity,
                        .w_dense = w_dense,
                        .r_dense = r_dense,
                    };
                }
            }
            return null;
        }
    };
}

/// Read-only join over component schemas selected at runtime.
///
/// The plan records the world's schema epoch and the requested type ids. `next` returns
/// `error.QuerySchemaInvalid` if any of those schemas was retired, so a tool cannot keep reading
/// bytes of a plugin component after the plugin removed the schema. Rows expose const bytes only.
pub const DynamicQuery = struct {
    world: *World,
    allocator: std.mem.Allocator,
    type_ids: []ComponentTypeId,
    entities: []EntityHandle,
    epoch: u64,
    cursor: usize = 0,
    active: bool = true,

    /// One matching entity. Component bytes stay valid until the next structural mutation.
    pub const Row = struct {
        query: *DynamicQuery,
        entity: EntityHandle,

        /// Const bytes of `tid` on this entity, or null when the row's query did not request it or the entity lost it.
        pub fn read(self: Row, tid: ComponentTypeId) ?[]const u8 {
            for (self.query.type_ids) |wanted| {
                if (wanted == tid) return self.query.world.getRawConst(self.entity, tid);
            }
            return null;
        }
    };

    fn open(world: *World, allocator: std.mem.Allocator, type_ids: []const ComponentTypeId) !DynamicQuery {
        if (type_ids.len == 0) return error.EmptyDynamicQuery;
        const owned_ids = try allocator.dupe(ComponentTypeId, type_ids);
        errdefer allocator.free(owned_ids);
        for (owned_ids) |tid| {
            const pool = world.pools.get(tid) orelse return error.ComponentNotRegistered;
            if (pool.retired) return error.ComponentNotRegistered;
        }
        var matched: std.ArrayList(EntityHandle) = .empty;
        errdefer matched.deinit(allocator);
        // Drive from the smallest pool so a sparse join does not scan the whole world.
        var driver = world.pools.get(owned_ids[0]).?;
        for (owned_ids[1..]) |tid| {
            const pool = world.pools.get(tid).?;
            if (pool.dense_entities.items.len < driver.dense_entities.items.len) driver = pool;
        }
        for (driver.dense_entities.items) |entity| {
            if (!world.isAlive(entity)) continue;
            var matches = true;
            for (owned_ids) |tid| {
                if (!world.hasRaw(entity, tid)) {
                    matches = false;
                    break;
                }
            }
            if (matches) try matched.append(allocator, entity);
        }
        const entities = try matched.toOwnedSlice(allocator);
        _ = @atomicRmw(u32, &world.active_queries, .Add, 1, .acq_rel);
        _ = @atomicRmw(u32, &world.dynamic_queries, .Add, 1, .acq_rel);
        return .{
            .world = world,
            .allocator = allocator,
            .type_ids = owned_ids,
            .entities = entities,
            .epoch = world.schema_epoch,
        };
    }

    /// Releases the entity list and the type-id copy, and ends the structural-mutation lock.
    pub fn deinit(self: *DynamicQuery) void {
        if (!self.active) return;
        self.active = false;
        _ = @atomicRmw(u32, &self.world.active_queries, .Sub, 1, .acq_rel);
        _ = @atomicRmw(u32, &self.world.dynamic_queries, .Sub, 1, .acq_rel);
        self.allocator.free(self.type_ids);
        self.allocator.free(self.entities);
        self.* = undefined;
    }

    /// Next matching row, or null at the end. Fails with `error.QuerySchemaInvalid` when the plan is stale.
    pub fn next(self: *DynamicQuery) !?Row {
        if (!self.active) return error.InactiveQuery;
        if (self.world.schema_epoch != self.epoch) return error.QuerySchemaInvalid;
        for (self.type_ids) |tid| {
            const pool = self.world.pools.get(tid) orelse return error.QuerySchemaInvalid;
            if (pool.retired) return error.QuerySchemaInvalid;
        }
        while (self.cursor < self.entities.len) {
            const entity = self.entities[self.cursor];
            self.cursor += 1;
            if (!self.world.isAlive(entity)) continue;
            var matches = true;
            for (self.type_ids) |tid| {
                if (!self.world.hasRaw(entity, tid)) {
                    matches = false;
                    break;
                }
            }
            if (!matches) continue;
            return .{ .query = self, .entity = entity };
        }
        return null;
    }
};
