//! Deferred ECS Command Buffer (`core/commands`).
//!
//! Structural ECS mutations (`spawn`, `despawn`, `set`, `remove`) and deferred events
//! recorded during active queries or system execution are queued in `CommandBuffer`
//! and flushed deterministically at scheduler stage barriers via `apply()`.
//!
//! This prevents iterator invalidation and keeps cross-language/scripting mutations
//! synchronized with the ECS world state.

const std = @import("std");
const world_mod = @import("world.zig");
const events_mod = @import("events.zig");

const World = world_mod.World;
const EntityHandle = world_mod.EntityHandle;
const ComponentTypeId = world_mod.ComponentTypeId;
const EventBus = events_mod.EventBus;
const EventEnvelope = events_mod.EventEnvelope;

const Command = union(enum) {
    spawn_empty: void,
    despawn: EntityHandle,
    /// Handles owned by the buffer's arena.
    despawn_many: []const EntityHandle,
    set_raw: struct {
        entity: EntityHandle,
        type_id: ComponentTypeId,
        descriptor: world_mod.ComponentDescriptor,
        only_if_missing: bool,
        bytes: []const u8,
    },
    remove_raw: struct {
        entity: EntityHandle,
        type_id: ComponentTypeId,
    },
    emit_event: struct {
        name: []const u8,
        payload: []const u8,
        world_id: u64,
        entity_handle: u64,
    },
};

/// Deferred mutation queue applied deterministically at scheduler stage barriers.
pub const CommandBuffer = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    commands: std.ArrayList(Command),
    pending_spawns: u32 = 0,

    /// Initializes an empty `CommandBuffer` backed by `allocator` for commands and payload copies.
    pub fn init(allocator: std.mem.Allocator) CommandBuffer {
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .commands = .empty,
            .pending_spawns = 0,
        };
    }

    /// Releases the command list and its internal payload arena.
    pub fn deinit(self: *CommandBuffer) void {
        self.commands.deinit(self.allocator);
        self.arena.deinit();
    }

    /// Discards all queued commands and resets pending-spawn tracking while retaining capacity.
    pub fn clear(self: *CommandBuffer) void {
        self.commands.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        self.pending_spawns = 0;
    }

    /// Position in the queue, taken with `mark` and given back to `rollbackTo`.
    pub const Mark = struct { commands: usize, pending_spawns: u32 };

    /// Returns the current end of the queue.
    pub fn mark(self: *const CommandBuffer) Mark {
        return .{ .commands = self.commands.items.len, .pending_spawns = self.pending_spawns };
    }

    /// Drops every command queued after `mark`. Pending handles returned since then are no longer valid.
    pub fn rollbackTo(self: *CommandBuffer, to: Mark) void {
        std.debug.assert(to.commands <= self.commands.items.len);
        self.commands.shrinkRetainingCapacity(to.commands);
        self.pending_spawns = to.pending_spawns;
    }

    /// Queues an entity spawn and returns a pending handle (`generation == 0`, `index == n + 1`
    /// for the n-th spawn) that can be passed to subsequent `set()`, `remove()`, or `despawn()`
    /// calls in the same buffer. The `+ 1` bias guarantees the all-zero bit pattern (a
    /// zero-initialized `EntityHandle`) is never mistaken for a pending spawn.
    ///
    /// Limitation: pending handles embedded *inside* component payloads are not rewritten;
    /// only the command's target entity is resolved.
    pub fn spawn(self: *CommandBuffer) !EntityHandle {
        if (self.pending_spawns >= std.math.maxInt(u32) - 1) return error.TooManyPendingSpawns;
        try self.commands.append(self.allocator, .{ .spawn_empty = {} });
        self.pending_spawns += 1;
        return .{ .index = self.pending_spawns, .generation = 0 };
    }

    /// Returns true when `entity` is a pending handle produced by `spawn()` (not yet applied).
    pub fn isPending(entity: EntityHandle) bool {
        return entity.generation == 0 and entity.index != 0 and entity.index != std.math.maxInt(u32);
    }

    /// Queues despawning `entity` (including pending handles from `spawn()`) for the next `apply()`.
    pub fn despawn(self: *CommandBuffer, entity: EntityHandle) !void {
        try self.commands.append(self.allocator, .{ .despawn = entity });
    }

    /// Queues despawning every entity of `entities` as one batch. The handles are copied; pending, dead and repeated ones
    /// are accepted. Cheaper than one `despawn` per entity, in the queue and when it is applied.
    pub fn despawnMany(self: *CommandBuffer, entities: []const EntityHandle) !void {
        if (entities.len == 0) return;
        const copy = try self.arena.allocator().dupe(EntityHandle, entities);
        try self.commands.append(self.allocator, .{ .despawn_many = copy });
    }

    /// Queues despawning every entity that `world.query(spec)` matches at the time of this call. Entities that start to
    /// match later are not included, and an entity that stops matching before `apply` is still despawned.
    pub fn despawnAll(self: *CommandBuffer, world: *World, comptime spec: anytype) !void {
        var matched: std.ArrayList(EntityHandle) = .empty;
        const scratch = self.arena.allocator();
        try world.collectMatches(spec, scratch, &matched);
        if (matched.items.len == 0) return;
        try self.commands.append(self.allocator, .{ .despawn_many = matched.items });
    }

    /// Queues setting component `T` (and any missing `T.required_components` defaults) on `entity`.
    /// Rejects cycles (`error.RequiredComponentCycle`) and excessive depth (`error.RequiredComponentDepthExceeded`).
    pub fn set(self: *CommandBuffer, entity: EntityHandle, comptime T: type, value: T) !void {
        const checkpoint = self.commands.items.len;
        errdefer self.commands.items.len = checkpoint;
        var stack: [64]ComponentTypeId = undefined;
        try self.appendTyped(entity, T, value, true, &stack, 0);
    }

    fn appendTyped(
        self: *CommandBuffer,
        entity: EntityHandle,
        comptime T: type,
        value: T,
        explicit: bool,
        stack: *[64]ComponentTypeId,
        depth: usize,
    ) anyerror!void {
        if (depth == stack.len) return error.RequiredComponentDepthExceeded;
        const type_id = World.comptimeTypeId(T);
        for (stack[0..depth]) |parent_id| if (parent_id == type_id) return error.RequiredComponentCycle;
        stack[depth] = type_id;
        if (@hasDecl(T, "required_components")) {
            inline for (T.required_components) |Required| {
                const required_value: Required = .{};
                try self.appendTyped(entity, Required, required_value, false, stack, depth + 1);
            }
        }
        const scratch = self.arena.allocator();
        const bytes_copy = try scratch.dupe(u8, std.mem.asBytes(&value));
        try self.commands.append(self.allocator, .{ .set_raw = .{
            .entity = entity,
            .type_id = type_id,
            .descriptor = World.componentDescriptor(T),
            .only_if_missing = !explicit,
            .bytes = bytes_copy,
        } });
    }

    /// Queues removing component `T` from `entity` when `apply()` runs.
    pub fn remove(self: *CommandBuffer, entity: EntityHandle, comptime T: type) !void {
        try self.commands.append(self.allocator, .{
            .remove_raw = .{
                .entity = entity,
                .type_id = World.comptimeTypeId(T),
            },
        });
    }

    /// Copies `envelope`'s name and payload into the buffer's arena and queues an event post for `apply()`.
    pub fn emit(self: *CommandBuffer, envelope: EventEnvelope) !void {
        const scratch = self.arena.allocator();
        const name_copy = try scratch.dupe(u8, envelope.name);
        const payload_copy = try scratch.dupe(u8, envelope.payload);

        try self.commands.append(self.allocator, .{
            .emit_event = .{
                .name = name_copy,
                .payload = payload_copy,
                .world_id = envelope.world_id,
                .entity_handle = envelope.entity_handle,
            },
        });
    }

    /// Appends every command of `other` to this buffer, in order, re-basing pending-spawn handles
    /// so they stay unique. Used to merge per-worker buffers deterministically after a parallel
    /// batch. `other` is left untouched (clear or free it afterwards). Strings and component bytes
    /// are copied into this buffer's arena. If it fails, this buffer keeps only the commands it had before.
    pub fn append(self: *CommandBuffer, other: *const CommandBuffer) !void {
        if (@as(u64, self.pending_spawns) + other.pending_spawns >= std.math.maxInt(u32) - 1) return error.TooManyPendingSpawns;
        try self.commands.ensureUnusedCapacity(self.allocator, other.commands.items.len);
        const base = self.pending_spawns;
        // A half-appended buffer would hold spawns that `pending_spawns` does not count, and `apply` reserves by that count.
        const original_len = self.commands.items.len;
        errdefer self.commands.shrinkRetainingCapacity(original_len);
        const scratch = self.arena.allocator();
        for (other.commands.items) |cmd| {
            var c = cmd;
            switch (c) {
                .spawn_empty => {},
                .despawn => |*e| e.* = rebase(e.*, base),
                .despawn_many => |*list| {
                    const copy = try scratch.dupe(EntityHandle, list.*);
                    for (copy) |*e| e.* = rebase(e.*, base);
                    list.* = copy;
                },
                .set_raw => |*sr| {
                    sr.entity = rebase(sr.entity, base);
                    sr.bytes = try scratch.dupe(u8, sr.bytes);
                },
                .remove_raw => |*r| r.entity = rebase(r.entity, base),
                .emit_event => |*ev| {
                    ev.name = try scratch.dupe(u8, ev.name);
                    ev.payload = try scratch.dupe(u8, ev.payload);
                    if (ev.entity_handle != 0) ev.entity_handle = rebase(EntityHandle.fromU64(ev.entity_handle), base).toU64();
                },
            }
            self.commands.appendAssumeCapacity(c);
        }
        self.pending_spawns += other.pending_spawns;
    }

    /// Entities a despawn command names; empty for every other command. The slice borrows `command`.
    fn despawnTargets(command: *const Command) []const EntityHandle {
        return switch (command.*) {
            .despawn => |*entity| entity[0..1],
            .despawn_many => |list| list,
            else => &.{},
        };
    }

    fn rebase(e: EntityHandle, base: u32) EntityHandle {
        if (!isPending(e)) return e;
        return .{ .index = e.index + base, .generation = 0 };
    }

    /// Returns the number of queued commands currently awaiting `apply()`.
    pub fn pendingCount(self: *const CommandBuffer) usize {
        return self.commands.items.len;
    }

    fn resolveEntity(entity: EntityHandle, spawned: []const EntityHandle) EntityHandle {
        if (isPending(entity) and entity.index - 1 < spawned.len) {
            return spawned[entity.index - 1];
        }
        return entity;
    }

    /// Validates component layouts, reserves world/event storage up front, applies all queued mutations
    /// and events deterministically, and clears the buffer on completion.
    ///
    /// While the world's relation registry is frozen (a transactional sub-app tick), a despawn of an entity that has
    /// relation edges fails with `error.RelationRemovalRefused` in the preflight, before any mutation.
    ///
    /// An `error.OutOfMemory` from this call leaves the world's entities, generations, GUID counter and
    /// change tick, and the event queue, unchanged. The one exception is a component type first introduced
    /// by this buffer, whose empty pool stays registered. Buffers are cleared on every return past
    /// validation, so a failed buffer cannot be applied twice.
    pub fn apply(self: *CommandBuffer, world: *World, events: *EventBus) !void {
        if (self.commands.items.len == 0) return;
        // A failed apply discards the batch. Retrying requires queuing a new batch explicitly.
        defer self.clear();
        try world.checkMutable();

        // Pre-validate every command before mutating the world so that schema errors are reported
        // up front instead of leaving a half-applied buffer. Layouts are also cross-checked
        // between commands that introduce the same new type.
        var seen: std.AutoHashMapUnmanaged(ComponentTypeId, struct { name: []const u8, size: usize, alignment: usize }) = .empty;
        defer seen.deinit(self.allocator);
        for (self.commands.items) |*queued| {
            const cmd = queued.*;
            switch (cmd) {
                .set_raw => |s| {
                    const descriptor = s.descriptor;
                    if (!std.math.isPowerOfTwo(descriptor.alignment)) return error.InvalidComponentAlignment;
                    if (descriptor.alignment > world_mod.max_component_alignment) return error.UnsupportedComponentAlignment;
                    if (descriptor.size != s.bytes.len) return error.ComponentLayoutMismatch;
                    const gop = try seen.getOrPut(self.allocator, s.type_id);
                    if (gop.found_existing) {
                        const prev = gop.value_ptr.*;
                        if (!std.mem.eql(u8, prev.name, descriptor.name)) return error.ComponentNameCollision;
                        if (prev.size != descriptor.size or prev.alignment != descriptor.alignment) return error.ComponentLayoutMismatch;
                    } else {
                        gop.value_ptr.* = .{ .name = descriptor.name, .size = descriptor.size, .alignment = descriptor.alignment };
                    }
                    if (world.pools.get(s.type_id)) |pool| {
                        if (!std.mem.eql(u8, pool.name, descriptor.name)) {
                            return error.ComponentNameCollision;
                        }
                        if (pool.elem_size != descriptor.size or pool.elem_align != descriptor.alignment) {
                            return error.ComponentLayoutMismatch;
                        }
                    }
                },
                // Refused here, before any mutation: the despawn step below cannot fail half-way through a buffer.
                .despawn, .despawn_many => if (world.relations.removals_frozen) {
                    for (despawnTargets(queued)) |entity| {
                        if (!isPending(entity) and world.isAlive(entity) and world.relations.hasEdgesOf(entity)) return error.RelationRemovalRefused;
                    }
                },
                else => {},
            }
        }

        const DespawnRange = struct { start: usize = 0, end: usize = 0 };
        var despawn_ranges: std.ArrayListUnmanaged(DespawnRange) = .empty;
        defer despawn_ranges.deinit(self.allocator);
        try despawn_ranges.appendNTimes(self.allocator, .{}, self.commands.items.len);
        var prepared_despawns: std.ArrayList(EntityHandle) = .empty;
        defer prepared_despawns.deinit(self.allocator);
        var already_removed: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer already_removed.deinit(self.allocator);
        var plan: std.ArrayList(EntityHandle) = .empty;
        defer plan.deinit(self.allocator);

        // Simulate despawns in command order. Earlier committed despawns remove their relationship
        // edges, so their sources must not block a later command's reject policy.
        // Without such policies a despawn removes only its own entity, and `despawnPrepared` skips a handle that is
        // already dead, so the batch needs no bookkeeping per entity.
        const has_policies = world.relations.hasTargetPolicies();
        for (self.commands.items, 0..) |*cmd, command_index| {
            const targets = despawnTargets(cmd);
            if (targets.len == 0) continue;
            const start = prepared_despawns.items.len;
            try prepared_despawns.ensureUnusedCapacity(self.allocator, targets.len);
            for (targets) |entity| {
                if (!has_policies) {
                    if (isPending(entity) or world.isAlive(entity)) prepared_despawns.appendAssumeCapacity(entity);
                } else if (isPending(entity)) {
                    if (!already_removed.contains(entity.toU64())) {
                        try prepared_despawns.append(self.allocator, entity);
                        try already_removed.put(self.allocator, entity.toU64(), {});
                    }
                } else if (world.isAlive(entity) and !already_removed.contains(entity.toU64())) {
                    try world.relations.planTargetDespawnAfter(self.allocator, entity, &already_removed, &plan);
                    for (plan.items) |removed| try already_removed.put(self.allocator, removed.toU64(), {});
                    var index = plan.items.len;
                    while (index > 0) {
                        index -= 1;
                        try prepared_despawns.append(self.allocator, plan.items[index]);
                    }
                }
            }
            despawn_ranges.items[command_index] = .{ .start = start, .end = prepared_despawns.items.len };
        }

        // Reserve-then-commit. Every step that can run out of memory runs before the first visible
        // mutation of `world` or `events`, so an `error.OutOfMemory` leaves entities, generations, GUIDs,
        // the change tick and pending events exactly as they were. Steps, in order:
        //  1. register every component type the buffer introduces (a newly created pool stays after a
        //     later failure, with no entities),
        //  2. reserve free-list, removal-log and new-slot capacity for every despawn and spawn,
        //  3. reserve component storage and removal history; pending spawns are bounded by the highest
        //     slot index they can take, so their handles need no spawn to be resolved,
        //  4. reserve the spawned-handle list and prepare every event, remembering the events that name a
        //     pending entity,
        //  5. spawn the pending entities (cannot fail now) and patch those event handles,
        //  6. run the remaining commands in order (they cannot fail on allocation).
        for (self.commands.items) |cmd| {
            switch (cmd) {
                .set_raw => |s| _ = try world.registerComponentDesc(s.descriptor),
                else => {},
            }
        }
        const pending: usize = self.pending_spawns;
        try world.reserveDespawns(prepared_despawns.items.len + pending);
        try world.reserveSpawns(pending);

        // A pending spawn takes either a free slot below `slot_base` or the new slot `slot_base + j`,
        // so `slot_base + pending - 1` bounds every index a pending handle can resolve to.
        const slot_base = world.generations.items.len;
        const pending_max_index: u32 = if (pending == 0)
            0
        else
            std.math.cast(u32, slot_base + pending - 1) orelse return error.EntityCapacityExceeded;

        const Need = struct { extra: usize, max_index: u32, removals: usize };
        var needs: std.AutoHashMapUnmanaged(ComponentTypeId, Need) = .empty;
        defer needs.deinit(self.allocator);
        var exclusive_writes: usize = 0;
        for (self.commands.items) |cmd| {
            switch (cmd) {
                .set_raw => |s| {
                    const pending_target = isPending(s.entity);
                    if (!pending_target and !world.isAlive(s.entity)) continue;
                    if (!pending_target and s.only_if_missing and world.hasRaw(s.entity, s.type_id)) continue;
                    if (s.descriptor.exclusive_group != null) exclusive_writes += 1;
                    const gop = try needs.getOrPut(self.allocator, s.type_id);
                    if (!gop.found_existing) gop.value_ptr.* = .{ .extra = 0, .max_index = 0, .removals = 0 };
                    gop.value_ptr.extra += 1;
                    const index = if (pending_target) pending_max_index else s.entity.index;
                    gop.value_ptr.max_index = @max(gop.value_ptr.max_index, index);
                },
                .remove_raw => |r| {
                    if (!isPending(r.entity) and !world.isAlive(r.entity)) continue;
                    if (world.pools.get(r.type_id) == null) continue;
                    const gop = try needs.getOrPut(self.allocator, r.type_id);
                    if (!gop.found_existing) gop.value_ptr.* = .{ .extra = 0, .max_index = 0, .removals = 0 };
                    gop.value_ptr.removals += 1;
                },
                else => {},
            }
        }
        var need_it = needs.iterator();
        while (need_it.next()) |entry| {
            if (entry.value_ptr.extra > 0) {
                try world.reserveComponentSlots(entry.key_ptr.*, entry.value_ptr.extra, entry.value_ptr.max_index);
            }
            if (entry.value_ptr.removals > 0) {
                const despawns_and_pending = try std.math.add(usize, prepared_despawns.items.len, pending);
                const total = try std.math.add(usize, entry.value_ptr.removals, despawns_and_pending);
                try world.reserveRemovalRecords(entry.key_ptr.*, total);
            }
        }

        if (exclusive_writes > 0) {
            const despawns_and_pending = try std.math.add(usize, prepared_despawns.items.len, pending);
            var others: usize = 0;
            for (self.commands.items) |cmd| others += @intFromBool(cmd == .remove_raw);
            try world.reserveExclusiveRemovals(try std.math.add(usize, exclusive_writes + others, despawns_and_pending));
        }

        var spawned: std.ArrayList(EntityHandle) = .empty;
        try spawned.ensureTotalCapacity(self.arena.allocator(), pending);

        var event_count: usize = 0;
        for (self.commands.items) |cmd| {
            if (cmd == .emit_event) event_count += 1;
        }
        // An event that names a pending spawn is prepared with the pending encoding; its handle is
        // rewritten in step 5, once the spawn has produced the real handle.
        const PendingEvent = struct { prepared_index: usize, handle: EntityHandle };
        var pending_events: std.ArrayList(PendingEvent) = .empty;
        try pending_events.ensureTotalCapacity(self.arena.allocator(), event_count);

        try events.beginPreparedPosts(event_count);
        var prepared_events_pending = true;
        defer if (prepared_events_pending) events.discardPreparedPosts();
        for (self.commands.items) |cmd| {
            if (cmd != .emit_event) continue;
            const e = cmd.emit_event;
            const prepared_index = events.preparedPostCount();
            try events.preparePost(.{
                .name = e.name,
                .payload = e.payload,
                .world_id = e.world_id,
                .entity_handle = e.entity_handle,
            });
            const handle = EntityHandle.fromU64(e.entity_handle);
            if (isPending(handle) and events.preparedPostCount() > prepared_index) {
                pending_events.appendAssumeCapacity(.{ .prepared_index = prepared_index, .handle = handle });
            }
        }

        // Step 5. The errdefer is registered only now: nothing above has made a visible change to undo.
        errdefer for (spawned.items) |e| {
            _ = world.despawn(e) catch unreachable; // free list reserved above
        };
        for (self.commands.items) |cmd| {
            if (cmd == .spawn_empty) spawned.appendAssumeCapacity(try world.spawn());
        }
        for (pending_events.items) |pe| {
            events.patchPreparedEntityHandle(pe.prepared_index, resolveEntity(pe.handle, spawned.items).toU64());
        }

        // Step 6.
        for (self.commands.items, 0..) |cmd, command_index| {
            switch (cmd) {
                .spawn_empty => {}, // already spawned in step 5
                .despawn, .despawn_many => {
                    const range = despawn_ranges.items[command_index];
                    for (prepared_despawns.items[range.start..range.end]) |entity| {
                        _ = try world.despawnPrepared(resolveEntity(entity, spawned.items));
                    }
                },
                .set_raw => |s| {
                    const target = resolveEntity(s.entity, spawned.items);
                    if (world.isAlive(target) and !(s.only_if_missing and world.hasRawOrRival(target, s.type_id))) {
                        // Required components were expanded by `set()` before this buffer was
                        // committed, and component capacity was reserved above. Bypass the typed
                        // setter here so the commit does not build another fallible write plan.
                        try world.setRawPrepared(target, s.type_id, s.bytes);
                    }
                },
                .remove_raw => |r| {
                    const target = resolveEntity(r.entity, spawned.items);
                    if (world.isAlive(target)) {
                        _ = try world.removeRaw(target, r.type_id);
                    }
                },
                .emit_event => {}, // staged and allocated during preflight above
            }
        }
        events.commitPreparedPosts();
        prepared_events_pending = false;
    }
};

/// Which clock a time delay reads. `frame` uses the visual frame delta, `fixed` uses the fixed
/// step, and `named` uses a `ClockRegistry` clock. Pause on that clock freezes the delay.
pub const DelayClock = enum { frame, fixed, named };

/// Command buffers that apply after a number of frames or after a duration. Each entry owns its
/// buffer until it applies or fails.
///
/// Advance point: `App.tick` advances time delays on a registered `DelayedCommands` resource once,
/// after message channels close. Frame-count delays still advance only when the caller calls `advance`.
/// `App.tickFixed` and `App.runSchedule` do not advance time delays. A fixed-only or schedule-only
/// loop calls `App.advanceDelayedCommands` at the same logical frame boundary it chooses for
/// `closeMessageFrame`.
pub const DelayedCommands = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// Entries of `entries` whose buffer has not been taken yet.
    waiting: usize = 0,
    /// Nested `advance` calls: a hook that runs during an apply can call `advance` again.
    advancing: u32 = 0,
    /// Clock used by `scheduleAfter` time delays. Frame-count delays ignore it.
    clock: DelayClock = .frame,
    /// Clock name when `clock` is `.named`. Borrowed; the caller keeps it alive.
    clock_name: []const u8 = "",

    const Entry = struct {
        frames_left: u32 = 0,
        seconds_left: f32 = 0,
        timed: bool = false,
        /// Null once `advance` has taken the buffer to apply it.
        buffer: ?CommandBuffer,
    };

    /// Initializes an empty queue whose entries are allocated from `allocator`.
    pub fn init(allocator: std.mem.Allocator) DelayedCommands {
        return .{ .allocator = allocator };
    }

    /// Releases every queued buffer that has not applied yet, then the queue itself.
    pub fn deinit(self: *DelayedCommands) void {
        for (self.entries.items) |*entry| if (entry.buffer) |*buffer| buffer.deinit();
        self.entries.deinit(self.allocator);
    }

    /// Takes ownership of `buffer`. It applies on the `frames`-th call to `advance`. Zero and one both apply on
    /// the next call. On failure the buffer is released and the queue is unchanged.
    pub fn schedule(self: *DelayedCommands, frames: u32, buffer: CommandBuffer) !void {
        var owned = buffer;
        errdefer owned.deinit();
        try self.entries.append(self.allocator, .{ .frames_left = frames, .buffer = owned });
        self.waiting += 1;
    }

    /// Takes ownership of `buffer`. It applies once `seconds` of the selected clock have elapsed
    /// across `advanceTimed` calls. A non-positive or non-finite duration applies on the next
    /// advance. Pause (`dt == 0`) does not reduce the remaining time. On failure the buffer is
    /// released and the queue is unchanged.
    pub fn scheduleAfter(self: *DelayedCommands, seconds: f32, buffer: CommandBuffer) !void {
        var owned = buffer;
        errdefer owned.deinit();
        const delay = if (std.math.isFinite(seconds) and seconds > 0) seconds else 0;
        try self.entries.append(self.allocator, .{ .timed = true, .seconds_left = delay, .buffer = owned });
        self.waiting += 1;
    }

    /// Number of buffers still waiting to apply.
    pub fn pendingCount(self: *const DelayedCommands) usize {
        return self.waiting;
    }

    /// Counts every entry down by one frame and applies those that reach zero. If an apply fails, that entry is
    /// released and the error is returned; entries after it stay queued and apply on the next call.
    pub fn advance(self: *DelayedCommands, world: *World, events: *EventBus) !void {
        self.advancing += 1;
        defer {
            self.advancing -= 1;
            // Taken entries leave in one pass; removing each from the middle would move the rest every time. An outer
            // call still holds an index into the list, so only the outermost one compacts.
            if (self.advancing == 0) self.dropTaken();
        }
        // An apply can run hooks that schedule more buffers, so the list is read again on every step.
        var i: usize = 0;
        while (i < self.entries.items.len) : (i += 1) {
            const entry = &self.entries.items[i];
            if (entry.buffer == null) continue;
            if (entry.timed) continue;
            entry.frames_left -|= 1;
            if (entry.frames_left > 0) continue;
            var ready = entry.buffer.?;
            entry.buffer = null;
            self.waiting -= 1;
            defer ready.deinit();
            try ready.apply(world, events);
        }
    }

    /// Advances time entries by `dt` seconds. Frame-count entries stay put, so `App.tick` can close
    /// a time delay without also counting a frame that the caller still advances with `advance`.
    /// A non-finite or negative `dt` is treated as zero, which is the paused case.
    pub fn advanceTimed(self: *DelayedCommands, world: *World, events: *EventBus, dt: f32) !void {
        const step = if (std.math.isFinite(dt) and dt > 0) dt else 0;
        self.advancing += 1;
        defer {
            self.advancing -= 1;
            if (self.advancing == 0) self.dropTaken();
        }
        var i: usize = 0;
        while (i < self.entries.items.len) : (i += 1) {
            const entry = &self.entries.items[i];
            if (entry.buffer == null or !entry.timed) continue;
            entry.seconds_left -= step;
            if (entry.seconds_left > 0) continue;
            var ready = entry.buffer.?;
            entry.buffer = null;
            self.waiting -= 1;
            defer ready.deinit();
            try ready.apply(world, events);
        }
    }

    fn dropTaken(self: *DelayedCommands) void {
        var kept: usize = 0;
        for (self.entries.items) |entry| {
            if (entry.buffer == null) continue;
            self.entries.items[kept] = entry;
            kept += 1;
        }
        self.entries.shrinkRetainingCapacity(kept);
    }
};
