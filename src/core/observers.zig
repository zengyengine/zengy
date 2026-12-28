//! Typed observers and bounded typed message queues.
//!
//! `ObserverRegistry` dispatches borrowed typed notifications immediately in registration order.
//! `MessageQueue(T)` stores copied values in a bounded ring and gives each reader an independent
//! cursor. The existing `EventBus` remains the API for dynamically named, byte-oriented events;
//! this module provides a separate typed API where a stable schema and per-consumer history matter.

const std = @import("std");
const world_mod = @import("world.zig");
const commands_mod = @import("commands.zig");
const events_mod = @import("events.zig");
const resources_mod = @import("resources.zig");
const diagnostics_mod = @import("diagnostics.zig");

/// Stable subscription identifier returned by `ObserverRegistry.subscribe`.
pub const ObserverId = u64;
/// Hash of a Zig type's fully qualified name, used to route typed observers.
pub const ObserverTypeId = u64;

/// Typed callback invoked synchronously by `ObserverRegistry.trigger`.
pub fn ObserverFn(comptime T: type) type {
    return *const fn (context: *ObserverContext, event: *const T) anyerror!void;
}

/// Optional gate checked before an observer callback. Returning false skips that observer for this trigger.
/// It sees the same runtime handles as the callback, so it can read resources.
pub fn ObserverCondition(comptime T: type) type {
    return *const fn (runtime: ObserverRuntimeContext, event: *const T) bool;
}

/// Runtime handles borrowed by observers triggered inside a scheduled system.
pub const ObserverRuntimeContext = struct {
    world: ?*world_mod.World = null,
    commands: ?*commands_mod.CommandBuffer = null,
    events: ?*events_mod.EventBus = null,
    resources: ?*resources_mod.ResourceRegistry = null,
    diagnostics: ?*diagnostics_mod.Diagnostics = null,
    dt: f32 = 0,
    fixed_dt: f32 = 0,
    tick: u64 = 0,
    query_since: u64 = 0,
};

/// Mutable stop flag shared by every observer invoked during one `triggerAlong` walk.
pub const Propagation = struct {
    stopped: bool = false,
};

/// Walks one step of a chosen relation. Return null to end the walk.
pub const RelationStep = *const fn (ctx: ?*anyopaque, entity: world_mod.EntityHandle) ?world_mod.EntityHandle;

/// Context supplied to an observer, including its owner and registration identity.
pub const ObserverContext = struct {
    registry: *ObserverRegistry,
    observer_id: ObserverId,
    owner_id: u64,
    user_data: ?*anyopaque,
    runtime: ObserverRuntimeContext = .{},
    /// Entity currently receiving a relation walk. Invalid for a plain `trigger`.
    entity: world_mod.EntityHandle = .invalid,
    propagation: ?*Propagation = null,

    /// Stops a `triggerAlong` walk after the current entity. Later ancestors are not visited.
    /// A plain trigger ignores this call.
    pub fn stopPropagation(self: *ObserverContext) void {
        if (self.propagation) |state| state.stopped = true;
    }

    /// Removes this observer. During dispatch, removal is deferred until the outermost dispatch ends.
    pub fn unsubscribeSelf(self: *ObserverContext) bool {
        return self.registry.unsubscribe(self.observer_id);
    }

    /// Queries with this observer's system-specific change-detection cursor.
    pub fn query(self: *ObserverContext, comptime spec: anytype) !world_mod.Query(spec) {
        const world = self.runtime.world orelse return error.ObserverRuntimeUnavailable;
        if (self.runtime.tick != 0) {
            return world_mod.Query(spec).initWith(world, self.runtime.query_since, self.runtime.tick);
        }
        return world.query(spec);
    }

    /// Removal events after this observer's system-specific cursor.
    pub fn removedSince(self: *const ObserverContext, comptime T: type) world_mod.World.RemovedIterator {
        if (self.runtime.world) |world| return world.removedSinceFrom(T, self.runtime.query_since);
        return .{ .records = &.{}, .since = self.runtime.query_since };
    }

    /// Mutable direct component access stamped with this observer's system tick.
    pub fn get(self: *ObserverContext, entity: world_mod.EntityHandle, comptime T: type) ?*T {
        const world = self.runtime.world orelse return null;
        if (self.runtime.tick != 0) return world.getAtTick(entity, T, self.runtime.tick);
        return world.get(entity, T);
    }

    /// Read-only direct component access.
    pub fn getConst(self: *const ObserverContext, entity: world_mod.EntityHandle, comptime T: type) ?*const T {
        const world = self.runtime.world orelse return null;
        return world.getConst(entity, T);
    }

    /// Raw mutable access stamped with this observer's system tick.
    pub fn getRaw(self: *ObserverContext, entity: world_mod.EntityHandle, tid: world_mod.ComponentTypeId) ?[]u8 {
        const world = self.runtime.world orelse return null;
        if (self.runtime.tick != 0) return world.getRawAtTick(entity, tid, self.runtime.tick);
        return world.getRaw(entity, tid);
    }

    /// Marks a direct or raw write using this observer's system tick.
    pub fn markChanged(self: *ObserverContext, entity: world_mod.EntityHandle, comptime T: type) void {
        const world = self.runtime.world orelse return;
        if (self.runtime.tick != 0) {
            world.markChangedAtTick(entity, T, self.runtime.tick);
        } else {
            world.markChanged(entity, T);
        }
    }
};

const ObserverRecord = struct {
    id: ObserverId,
    owner_id: u64,
    type_id: ObserverTypeId,
    type_name: []const u8,
    state: *anyopaque,
    invoke: *const fn (*anyopaque, *ObserverRegistry, ObserverId, *const anyopaque, ObserverRuntimeContext, world_mod.EntityHandle, ?*Propagation) anyerror!bool,
    destroy: *const fn (std.mem.Allocator, *anyopaque) void,
    pending_remove: bool = false,
};

fn ObserverState(comptime T: type) type {
    return struct {
        callback: ObserverFn(T),
        condition: ?ObserverCondition(T),
        owner_id: u64,
        user_data: ?*anyopaque,

        /// Returns true when the callback ran, so `trigger` counts only observers that were invoked.
        fn invoke(
            raw: *anyopaque,
            registry: *ObserverRegistry,
            observer_id: ObserverId,
            raw_event: *const anyopaque,
            runtime: ObserverRuntimeContext,
            entity: world_mod.EntityHandle,
            propagation: ?*Propagation,
        ) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const event: *const T = @ptrCast(@alignCast(raw_event));
            if (self.condition) |condition| {
                if (!condition(runtime, event)) return false;
            }
            var context = ObserverContext{
                .registry = registry,
                .observer_id = observer_id,
                .owner_id = self.owner_id,
                .user_data = self.user_data,
                .runtime = runtime,
                .entity = entity,
                .propagation = propagation,
            };
            try self.callback(&context, event);
            return true;
        }

        fn destroy(allocator: std.mem.Allocator, raw: *anyopaque) void {
            allocator.destroy(@as(*@This(), @ptrCast(@alignCast(raw))));
        }
    };
}

/// Synchronous typed observer registry with deterministic order and lifecycle-safe removal.
pub const ObserverRegistry = struct {
    allocator: std.mem.Allocator,
    /// In no particular order: removal moves the last record into the hole. `by_type` holds the dispatch order.
    records: std.ArrayList(ObserverRecord) = .empty,
    by_type: std.AutoHashMapUnmanaged(ObserverTypeId, std.ArrayListUnmanaged(ObserverId)) = .empty,
    record_positions: std.AutoHashMapUnmanaged(ObserverId, usize) = .empty,
    next_id: ObserverId = 1,
    dispatch_depth: u32 = 0,
    closing: bool = false,
    storage_released: bool = false,

    /// Creates an empty registry. The allocator owns each registration until it is removed.
    pub fn init(allocator: std.mem.Allocator) ObserverRegistry {
        return .{ .allocator = allocator };
    }

    /// Releases registrations. If called by an observer, freeing is delayed until dispatch unwinds.
    pub fn deinit(self: *ObserverRegistry) void {
        if (self.closing) return;
        self.closing = true;
        for (self.records.items) |*record| record.pending_remove = true;
        if (self.dispatch_depth == 0) self.releaseStorage();
    }

    /// Registers a typed observer. Registration order defines callback order.
    pub fn subscribe(
        self: *ObserverRegistry,
        comptime T: type,
        owner_id: u64,
        callback: ObserverFn(T),
        user_data: ?*anyopaque,
    ) !ObserverId {
        return self.subscribeWhen(T, owner_id, null, callback, user_data);
    }

    /// Like `subscribe`, but the callback runs only when `condition` returns true for the trigger.
    pub fn subscribeWhen(
        self: *ObserverRegistry,
        comptime T: type,
        owner_id: u64,
        condition: ?ObserverCondition(T),
        callback: ObserverFn(T),
        user_data: ?*anyopaque,
    ) !ObserverId {
        if (self.closing) return error.ObserverRegistryClosed;
        const type_name = @typeName(T);
        const type_id = typeId(T);
        if (self.by_type.get(type_id)) |ids| {
            if (ids.items.len > 0) {
                const first_index = self.record_positions.get(ids.items[0]) orelse return error.ObserverIndexCorrupt;
                if (!std.mem.eql(u8, self.records.items[first_index].type_name, type_name)) return error.ObserverTypeIdCollision;
            }
        }
        const id = self.next_id;
        const next_id = std.math.add(ObserverId, id, 1) catch return error.ObserverIdExhausted;

        try self.records.ensureUnusedCapacity(self.allocator, 1);
        try self.record_positions.ensureUnusedCapacity(self.allocator, 1);
        try self.by_type.ensureUnusedCapacity(self.allocator, 1);
        const type_entry = try self.by_type.getOrPut(self.allocator, type_id);
        const is_new_type = !type_entry.found_existing;
        if (is_new_type) type_entry.value_ptr.* = .empty;
        errdefer if (is_new_type) {
            if (self.by_type.fetchRemove(type_id)) |removed| {
                var values = removed.value;
                values.deinit(self.allocator);
            }
        };
        try type_entry.value_ptr.ensureUnusedCapacity(self.allocator, 1);

        const state = try self.allocator.create(ObserverState(T));
        errdefer self.allocator.destroy(state);
        state.* = .{ .callback = callback, .condition = condition, .owner_id = owner_id, .user_data = user_data };
        self.records.appendAssumeCapacity(.{
            .id = id,
            .owner_id = owner_id,
            .type_id = type_id,
            .type_name = type_name,
            .state = state,
            .invoke = ObserverState(T).invoke,
            .destroy = ObserverState(T).destroy,
        });
        self.record_positions.putAssumeCapacity(id, self.records.items.len - 1);
        self.by_type.getPtr(type_id).?.appendAssumeCapacity(id);
        self.next_id = next_id;
        return id;
    }

    /// Removes one registration. Returns false for unknown or already removed IDs.
    pub fn unsubscribe(self: *ObserverRegistry, id: ObserverId) bool {
        if (self.closing) return false;
        const index = self.record_positions.get(id) orelse return false;
        const record = &self.records.items[index];
        if (record.pending_remove) return false;
        if (self.dispatch_depth > 0) record.pending_remove = true else self.removeAt(index);
        return true;
    }

    /// Removes all registrations owned by `owner_id`. Owner zero is reserved for unowned observers.
    pub fn unsubscribeByOwner(self: *ObserverRegistry, owner_id: u64) usize {
        if (self.closing or owner_id == 0) return 0;
        var removed: usize = 0;
        if (self.dispatch_depth > 0) {
            for (self.records.items) |*record| {
                if (record.owner_id == owner_id and !record.pending_remove) {
                    record.pending_remove = true;
                    removed += 1;
                }
            }
            return removed;
        }
        // From the back, so `removeAt` moves only records that were already checked.
        var index = self.records.items.len;
        while (index > 0) {
            index -= 1;
            if (self.records.items[index].owner_id != owner_id) continue;
            self.removeAt(index);
            removed += 1;
        }
        return removed;
    }

    /// Invokes observers for `T` in registration order. Subscriptions added during this call begin
    /// with the next trigger; removals made during dispatch take effect before later callbacks.
    pub fn trigger(self: *ObserverRegistry, comptime T: type, event: *const T) !usize {
        return self.triggerWithRuntime(T, event, .{});
    }

    /// Like `trigger`, but attaches runtime access supplied by `SystemContext` or another host.
    pub fn triggerWithRuntime(
        self: *ObserverRegistry,
        comptime T: type,
        event: *const T,
        runtime: ObserverRuntimeContext,
    ) !usize {
        if (self.closing) return error.ObserverRegistryClosed;
        if (self.dispatch_depth == std.math.maxInt(u32)) return error.ObserverDispatchDepthOverflow;
        const type_name = @typeName(T);
        const type_id = typeId(T);
        const ids = self.by_type.get(type_id) orelse return @as(usize, 0);
        if (ids.items.len > 0) {
            const first_index = self.record_positions.get(ids.items[0]) orelse return error.ObserverIndexCorrupt;
            if (!std.mem.eql(u8, self.records.items[first_index].type_name, type_name)) return error.ObserverTypeIdCollision;
        }

        const visible_count = ids.items.len;
        self.dispatch_depth += 1;
        defer {
            self.dispatch_depth -= 1;
            if (self.dispatch_depth == 0) {
                if (self.closing) {
                    self.releaseStorage();
                } else {
                    self.sweepTombstones();
                }
            }
        }

        var called: usize = 0;
        var index: usize = 0;
        while (index < visible_count) : (index += 1) {
            if (self.closing) break;
            const live_ids = self.by_type.get(type_id) orelse break;
            if (index >= live_ids.items.len) break;
            const record_index = self.record_positions.get(live_ids.items[index]) orelse continue;
            const record = self.records.items[record_index];
            if (record.pending_remove) continue;
            if (!std.mem.eql(u8, record.type_name, type_name)) return error.ObserverTypeIdCollision;
            if (try record.invoke(record.state, self, record.id, event, runtime, .invalid, null)) called += 1;
        }
        return called;
    }

    /// Dispatches `T` at `start`, then along `step`, after copying that path.
    /// A callback stops the walk with `stopPropagation`. Changing the relation during a callback
    /// does not change the copied path. A cycle, a missing next entity, or 64 steps ends the walk.
    /// Removed entities are skipped when `runtime.world` is set. The walk itself is not invalidated.
    pub fn triggerAlong(
        self: *ObserverRegistry,
        comptime T: type,
        event: *const T,
        start: world_mod.EntityHandle,
        step: RelationStep,
        step_ctx: ?*anyopaque,
        runtime: ObserverRuntimeContext,
    ) !usize {
        var path: [64]world_mod.EntityHandle = undefined;
        var count: usize = 0;
        var current = start;
        while (count < path.len) {
            var seen = false;
            for (path[0..count]) |prior| {
                if (prior.toU64() == current.toU64()) {
                    seen = true;
                    break;
                }
            }
            if (seen) break;
            path[count] = current;
            count += 1;
            current = step(step_ctx, current) orelse break;
        }

        var propagation = Propagation{};
        var called: usize = 0;
        for (path[0..count]) |entity| {
            if (propagation.stopped) break;
            if (runtime.world) |world| {
                if (!world.isAlive(entity)) continue;
            }
            called += try self.triggerAt(T, event, runtime, entity, &propagation);
        }
        return called;
    }

    fn triggerAt(
        self: *ObserverRegistry,
        comptime T: type,
        event: *const T,
        runtime: ObserverRuntimeContext,
        entity: world_mod.EntityHandle,
        propagation: *Propagation,
    ) !usize {
        if (self.closing) return error.ObserverRegistryClosed;
        if (self.dispatch_depth == std.math.maxInt(u32)) return error.ObserverDispatchDepthOverflow;
        const type_name = @typeName(T);
        const type_id = typeId(T);
        const ids = self.by_type.get(type_id) orelse return 0;
        if (ids.items.len > 0) {
            const first_index = self.record_positions.get(ids.items[0]) orelse return error.ObserverIndexCorrupt;
            if (!std.mem.eql(u8, self.records.items[first_index].type_name, type_name)) return error.ObserverTypeIdCollision;
        }
        const visible_count = ids.items.len;
        self.dispatch_depth += 1;
        defer {
            self.dispatch_depth -= 1;
            if (self.dispatch_depth == 0) {
                if (self.closing) {
                    self.releaseStorage();
                } else {
                    self.sweepTombstones();
                }
            }
        }
        var called: usize = 0;
        var index: usize = 0;
        while (index < visible_count) : (index += 1) {
            if (self.closing or propagation.stopped) break;
            const live_ids = self.by_type.get(type_id) orelse break;
            if (index >= live_ids.items.len) break;
            const record_index = self.record_positions.get(live_ids.items[index]) orelse continue;
            const record = self.records.items[record_index];
            if (record.pending_remove) continue;
            if (!std.mem.eql(u8, record.type_name, type_name)) return error.ObserverTypeIdCollision;
            if (try record.invoke(record.state, self, record.id, event, runtime, entity, propagation)) called += 1;
        }
        return called;
    }

    /// Stable hash used when inspecting registration routing metadata.
    pub fn typeId(comptime T: type) ObserverTypeId {
        return std.hash.Wyhash.hash(0x6f62736572766572, @typeName(T));
    }

    fn removeAt(self: *ObserverRegistry, index: usize) void {
        const record = self.records.swapRemove(index);
        _ = self.record_positions.remove(record.id);
        if (index < self.records.items.len) self.record_positions.getPtr(self.records.items[index].id).?.* = index;
        const ids = self.by_type.getPtr(record.type_id).?;
        // Ids only grow and are appended, so each list is sorted.
        const id_index = std.sort.binarySearch(ObserverId, ids.items, record.id, compareIds).?;
        _ = ids.orderedRemove(id_index);
        if (ids.items.len == 0) {
            ids.deinit(self.allocator);
            _ = self.by_type.remove(record.type_id);
        }
        record.destroy(self.allocator, record.state);
    }

    fn compareIds(wanted: ObserverId, id: ObserverId) std.math.Order {
        return std.math.order(wanted, id);
    }

    fn sweepTombstones(self: *ObserverRegistry) void {
        var index = self.records.items.len;
        while (index > 0) {
            index -= 1;
            if (self.records.items[index].pending_remove) self.removeAt(index);
        }
    }

    fn releaseStorage(self: *ObserverRegistry) void {
        if (self.storage_released) return;
        for (self.records.items) |record| record.destroy(self.allocator, record.state);
        self.records.deinit(self.allocator);
        self.record_positions.deinit(self.allocator);
        var lists = self.by_type.valueIterator();
        while (lists.next()) |ids| ids.deinit(self.allocator);
        self.by_type.deinit(self.allocator);
        self.storage_released = true;
    }
};

/// Overflow behavior for a bounded typed message queue.
pub const MessageOverflowPolicy = enum {
    drop_newest,
    drop_oldest,
};

/// Initial cursor position for a newly created message reader.
pub const MessageReaderStart = enum {
    /// Begin at the oldest message still retained by the queue.
    oldest,
    /// Observe only messages published after the reader is created.
    future,
};

/// Outcome of publishing one message into a bounded queue.
pub const MessagePublishResult = enum {
    queued,
    dropped,
};

/// Bounded FIFO storing copied `T` values and supporting independent deterministic readers.
///
/// `T` should be a value-semantic message type. The queue copies each value by value; any pointers
/// or slices inside `T` remain borrowed and must stay valid until every interested reader finishes.
/// This type is intentionally single-threaded: publish and read operations require external ordering.
/// A queue may be inserted directly into `App.resources`; `ResourceRegistry` invokes `deinit` when
/// the resource is removed, replaced, or when the app shuts down. Readers must not outlive it.
pub fn MessageQueue(comptime T: type) type {
    const Slot = struct { sequence: u64, value: T };

    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        slots: []Slot,
        head: usize = 0,
        len: usize = 0,
        next_sequence: u64 = 1,
        total_published: u64 = 0,
        dropped_messages: u64 = 0,
        closed: bool = false,
        overflow_policy: MessageOverflowPolicy,

        /// Message returned to one reader, including its stable sequence and loss information.
        pub const Item = struct {
            value: T,
            sequence: u64,
            /// Number of older queued messages this reader missed before this item.
            missed_before: u64,
        };

        /// Independent per-consumer cursor. The queue must outlive all its readers.
        pub const Reader = struct {
            queue: *Self,
            next_sequence: u64,
            missed_pending: u64 = 0,

            /// Reads the next retained message, or null when none is currently available.
            pub fn next(self: *Reader) ?Item {
                return self.queue.read(self);
            }

            /// Returns and clears the number of messages lost to overflow since the last read.
            pub fn takeMissed(self: *Reader) u64 {
                self.queue.synchronize(self);
                const missed = self.missed_pending;
                self.missed_pending = 0;
                return missed;
            }
        };

        /// Creates a queue with a fixed message capacity. Capacity zero drops every published value.
        pub fn init(allocator: std.mem.Allocator, capacity: usize, overflow_policy: MessageOverflowPolicy) !Self {
            return .{
                .allocator = allocator,
                .slots = try allocator.alloc(Slot, capacity),
                .overflow_policy = overflow_policy,
            };
        }

        /// Releases the retained slots. Readers become invalid and must not be used afterward.
        pub fn deinit(self: *Self) void {
            if (self.closed) return;
            self.closed = true;
            if (self.slots.len > 0) self.allocator.free(self.slots);
            self.slots = &.{};
            self.len = 0;
            self.head = 0;
        }

        /// Publishes a copy of `value`, applying the fixed overflow policy when full.
        pub fn publish(self: *Self, value: T) !MessagePublishResult {
            if (self.closed) return error.MessageQueueClosed;
            if (self.total_published == std.math.maxInt(u64)) return error.MessageCounterOverflow;

            if (self.slots.len == 0 or (self.len == self.slots.len and self.overflow_policy == .drop_newest)) {
                if (self.dropped_messages == std.math.maxInt(u64)) return error.MessageCounterOverflow;
                self.total_published += 1;
                self.dropped_messages += 1;
                return .dropped;
            }
            if (self.next_sequence == std.math.maxInt(u64)) return error.MessageSequenceExhausted;

            if (self.len == self.slots.len) {
                if (self.dropped_messages == std.math.maxInt(u64)) return error.MessageCounterOverflow;
                self.head = (self.head + 1) % self.slots.len;
                self.len -= 1;
                self.dropped_messages += 1;
            }

            const sequence = self.next_sequence;
            self.next_sequence += 1;
            const tail = (self.head + self.len) % self.slots.len;
            self.slots[tail] = .{ .sequence = sequence, .value = value };
            self.len += 1;
            self.total_published += 1;
            return .queued;
        }

        /// Creates an independent cursor over this queue.
        pub fn reader(self: *Self, start: MessageReaderStart) Reader {
            return .{
                .queue = self,
                .next_sequence = switch (start) {
                    .oldest => self.oldestSequence(),
                    .future => self.next_sequence,
                },
            };
        }

        /// Releases messages before `reader`'s cursor so a `drop_newest` queue can accept new
        /// values. Call only after every consumer that needs those messages has advanced; slower
        /// readers will observe the discarded sequence range through `missed_before`.
        pub fn discardConsumed(self: *Self, reader_ptr: *const Reader) !usize {
            if (reader_ptr.queue != self) return error.ReaderFromDifferentQueue;
            if (self.len == 0) return 0;
            const oldest = self.oldestSequence();
            const consumed_until = @min(reader_ptr.next_sequence, self.next_sequence);
            if (consumed_until <= oldest) return 0;
            const available: usize = @intCast(consumed_until - oldest);
            const discarded = @min(self.len, available);
            if (self.slots.len != 0) self.head = (self.head + discarded) % self.slots.len;
            self.len -= discarded;
            return discarded;
        }

        /// Number of values retained now.
        pub fn count(self: *const Self) usize {
            return self.len;
        }

        fn oldestSequence(self: *const Self) u64 {
            if (self.len == 0) return self.next_sequence;
            return self.slots[self.head].sequence;
        }

        fn synchronize(self: *Self, reader_ptr: *Reader) void {
            const oldest = self.oldestSequence();
            if (reader_ptr.next_sequence >= oldest) return;
            const missed = oldest - reader_ptr.next_sequence;
            reader_ptr.missed_pending = std.math.add(u64, reader_ptr.missed_pending, missed) catch std.math.maxInt(u64);
            reader_ptr.next_sequence = oldest;
        }

        fn read(self: *Self, reader_ptr: *Reader) ?Item {
            if (self.closed) return null;
            self.synchronize(reader_ptr);
            if (reader_ptr.next_sequence >= self.next_sequence or self.len == 0) return null;
            const oldest = self.oldestSequence();
            const offset = reader_ptr.next_sequence - oldest;
            if (offset >= self.len) return null;
            const slot = self.slots[(self.head + offset) % self.slots.len];
            if (slot.sequence != reader_ptr.next_sequence) return null;
            reader_ptr.next_sequence = slot.sequence + 1;
            const missed = reader_ptr.missed_pending;
            reader_ptr.missed_pending = 0;
            return .{ .value = slot.value, .sequence = slot.sequence, .missed_before = missed };
        }
    };
}
