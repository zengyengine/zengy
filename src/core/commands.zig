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
    /// are copied into this buffer's arena.
    pub fn append(self: *CommandBuffer, other: *const CommandBuffer) !void {
        if (@as(u64, self.pending_spawns) + other.pending_spawns >= std.math.maxInt(u32) - 1) return error.TooManyPendingSpawns;
        try self.commands.ensureUnusedCapacity(self.allocator, other.commands.items.len);
        const base = self.pending_spawns;
        const scratch = self.arena.allocator();
        for (other.commands.items) |cmd| {
            var c = cmd;
            switch (c) {
                .spawn_empty => {},
                .despawn => |*e| e.* = rebase(e.*, base),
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
    pub fn apply(self: *CommandBuffer, world: *World, events: *EventBus) !void {
        if (self.commands.items.len == 0) return;
        try world.checkMutable();

        // Pre-validate every command before mutating the world so that schema errors are reported
        // up front instead of leaving a half-applied buffer. Layouts are also cross-checked
        // between commands that introduce the same new type.
        var seen: std.AutoHashMapUnmanaged(ComponentTypeId, struct { name: []const u8, size: usize, alignment: usize }) = .empty;
        defer seen.deinit(self.allocator);
        for (self.commands.items) |cmd| {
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
                else => {},
            }
        }

        defer self.clear();

        // Transactional structure: every step that can run out of memory happens before the first
        // visible mutation, so an OutOfMemory leaves the world exactly as it was (only newly
        // registered component types remain, which is harmless).
        //  1. register every component type the buffer introduces,
        //  2. reserve the free list for despawns and for undoing step 3,
        //  3. spawn all pending entities (undone on failure),
        //  4. reserve component storage for every set,
        //  5. run the remaining commands in order; they can no longer fail on allocation.
        var despawn_count: usize = 0;
        for (self.commands.items) |cmd| {
            switch (cmd) {
                .set_raw => |s| _ = try world.registerComponentDesc(s.descriptor),
                .despawn => despawn_count += 1,
                else => {},
            }
        }
        try world.reserveDespawns(despawn_count + self.pending_spawns);

        var spawned: std.ArrayList(EntityHandle) = .empty;
        try spawned.ensureTotalCapacity(self.arena.allocator(), self.pending_spawns);
        errdefer for (spawned.items) |e| {
            _ = world.despawn(e) catch unreachable; // free list reserved above
        };
        for (self.commands.items) |cmd| {
            if (cmd == .spawn_empty) spawned.appendAssumeCapacity(try world.spawn());
        }

        const Need = struct { extra: usize, max_index: u32, removals: usize };
        var needs: std.AutoHashMapUnmanaged(ComponentTypeId, Need) = .empty;
        defer needs.deinit(self.allocator);
        for (self.commands.items) |cmd| {
            switch (cmd) {
                .set_raw => |s| {
                    const target = resolveEntity(s.entity, spawned.items);
                    if (!world.isAlive(target)) continue;
                    if (s.only_if_missing and world.hasRaw(target, s.type_id)) continue;
                    const gop = try needs.getOrPut(self.allocator, s.type_id);
                    if (!gop.found_existing) gop.value_ptr.* = .{ .extra = 0, .max_index = 0, .removals = 0 };
                    gop.value_ptr.extra += 1;
                    gop.value_ptr.max_index = @max(gop.value_ptr.max_index, target.index);
                },
                .remove_raw => |r| {
                    const target = resolveEntity(r.entity, spawned.items);
                    if (!world.isAlive(target) or world.pools.get(r.type_id) == null) continue;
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
                const despawns = try std.math.add(usize, despawn_count, self.pending_spawns);
                const total = try std.math.add(usize, entry.value_ptr.removals, despawns);
                try world.reserveRemovalRecords(entry.key_ptr.*, total);
            }
        }

        var event_count: usize = 0;
        for (self.commands.items) |cmd| {
            if (cmd == .emit_event) event_count += 1;
        }
        try events.beginPreparedPosts(event_count);
        var prepared_events_pending = true;
        defer if (prepared_events_pending) events.discardPreparedPosts();
        for (self.commands.items) |cmd| {
            if (cmd == .emit_event) {
                const e = cmd.emit_event;
                const resolved_raw = if (e.entity_handle != 0)
                    resolveEntity(EntityHandle.fromU64(e.entity_handle), spawned.items).toU64()
                else
                    0;
                try events.preparePost(.{
                    .name = e.name,
                    .payload = e.payload,
                    .world_id = e.world_id,
                    .entity_handle = resolved_raw,
                });
            }
        }

        for (self.commands.items) |cmd| {
            switch (cmd) {
                .spawn_empty => {}, // already spawned in step 3
                .despawn => |e| {
                    _ = try world.despawn(resolveEntity(e, spawned.items));
                },
                .set_raw => |s| {
                    const target = resolveEntity(s.entity, spawned.items);
                    if (world.isAlive(target) and !(s.only_if_missing and world.hasRaw(target, s.type_id))) {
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
