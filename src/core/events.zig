//! Bounded Event Bus (`core/events`).
//!
//! Provides a host-managed, world-isolated event queue using a language-neutral
//! `EventEnvelope` (event name, byte payload, world ID, entity handle).
//!
//! Key guarantees & performance:
//! - O(1) pre-allocated circular ring buffer with explicit overflow policy (`drop_newest` / `drop_oldest`).
//! - Small-buffer optimization (inline 64B name + 128B payload) avoids heap allocations on the hot path.
//! - Pre-hashed `u64` event names accelerate subscriber filtering before string comparison.
//! - Reentrancy-safe `drain()` with `dispatch_depth` and tombstoned subscriptions.
//! - Subscriptions carry an `owner_id` so module/plugin unload cancels all owned subscriptions.

const std = @import("std");

/// Policy applied when an `EventBus` or `EventPostBuffer` reaches capacity.
pub const OverflowPolicy = enum {
    drop_newest,
    drop_oldest,
};

/// Language-neutral event envelope with borrowed name/payload slices and optional world/entity ids.
pub const EventEnvelope = struct {
    name: []const u8,
    payload: []const u8,
    world_id: u64 = 0,
    entity_handle: u64 = 0,
};

/// Callback invoked by `EventBus.drain()` for each matching event.
pub const EventCallback = *const fn (user_data: ?*anyopaque, event: EventEnvelope) void;

/// Unique identifier returned by `EventBus.subscribe()`.
pub const SubscriptionId = u64;

const INLINE_NAME_CAP = 64;
const INLINE_PAYLOAD_CAP = 128;

const Subscription = struct {
    id: SubscriptionId,
    owner_id: u64,
    event_name: []const u8,
    name_hash: u64,
    is_wildcard: bool,
    callback: EventCallback,
    user_data: ?*anyopaque,
    pending_remove: bool = false,
};

const QueuedEvent = struct {
    name_hash: u64,
    name_len: usize,
    name_inline: [INLINE_NAME_CAP]u8,
    name_heap: ?[]const u8,
    payload_len: usize,
    payload_inline: [INLINE_PAYLOAD_CAP]u8,
    payload_heap: ?[]const u8,
    world_id: u64,
    entity_handle: u64,

    fn nameSlice(self: *const QueuedEvent) []const u8 {
        if (self.name_heap) |h| return h;
        return self.name_inline[0..self.name_len];
    }

    fn payloadSlice(self: *const QueuedEvent) []const u8 {
        if (self.payload_heap) |h| return h;
        return self.payload_inline[0..self.payload_len];
    }

    fn freeHeap(self: *const QueuedEvent, allocator: std.mem.Allocator) void {
        if (self.name_heap) |h| allocator.free(h);
        if (self.payload_heap) |h| allocator.free(h);
    }
};

fn copyQueuedEvent(allocator: std.mem.Allocator, envelope: EventEnvelope) !QueuedEvent {
    var ev: QueuedEvent = .{
        .name_hash = std.hash.Wyhash.hash(0, envelope.name),
        .name_len = envelope.name.len,
        .name_inline = undefined,
        .name_heap = null,
        .payload_len = envelope.payload.len,
        .payload_inline = undefined,
        .payload_heap = null,
        .world_id = envelope.world_id,
        .entity_handle = envelope.entity_handle,
    };

    if (envelope.name.len <= INLINE_NAME_CAP) {
        @memcpy(ev.name_inline[0..envelope.name.len], envelope.name);
    } else {
        ev.name_heap = try allocator.dupe(u8, envelope.name);
    }
    errdefer if (ev.name_heap) |heap| allocator.free(heap);

    if (envelope.payload.len <= INLINE_PAYLOAD_CAP) {
        @memcpy(ev.payload_inline[0..envelope.payload.len], envelope.payload);
    } else {
        ev.payload_heap = try allocator.dupe(u8, envelope.payload);
    }
    return ev;
}

/// Owns events posted by one parallel system until the scheduler merges them in stable order.
pub const EventPostBuffer = struct {
    allocator: std.mem.Allocator,
    storage: []QueuedEvent = &.{},
    head: usize = 0,
    len: usize = 0,
    capacity: usize,
    overflow_policy: OverflowPolicy,
    total_posted: u64 = 0,
    dropped_events: u64 = 0,

    /// Number of bytes used by one retained event slot, excluding payloads larger than inline storage.
    pub const queued_event_storage_size = @sizeOf(QueuedEvent);

    /// Creates a worker-local ring buffer bounded by the main bus capacity.
    pub fn init(allocator: std.mem.Allocator, capacity: usize, overflow_policy: OverflowPolicy) EventPostBuffer {
        return .{ .allocator = allocator, .capacity = capacity, .overflow_policy = overflow_policy };
    }

    /// Releases events that were not transferred to the shared event bus.
    pub fn deinit(self: *EventPostBuffer) void {
        if (self.storage.len > 0) {
            for (0..self.len) |offset| {
                const index = (self.head + offset) % self.storage.len;
                self.storage[index].freeHeap(self.allocator);
            }
            self.allocator.free(self.storage);
        }
        self.storage = &.{};
        self.head = 0;
        self.len = 0;
    }

    fn ensureSlot(self: *EventPostBuffer) !void {
        if (self.len < self.storage.len) return;
        const new_capacity = if (self.storage.len == 0)
            @min(self.capacity, 4)
        else
            self.storage.len + @min(self.storage.len, self.capacity - self.storage.len);
        const replacement = try self.allocator.alloc(QueuedEvent, new_capacity);
        errdefer self.allocator.free(replacement);
        for (0..self.len) |offset| {
            replacement[offset] = self.storage[(self.head + offset) % self.storage.len];
        }
        if (self.storage.len > 0) self.allocator.free(self.storage);
        self.storage = replacement;
        self.head = 0;
    }

    fn reservePosts(self: *EventPostBuffer, additional: usize) !void {
        if (self.capacity == 0) return;
        const retained = @min(additional, self.capacity - self.len);
        const desired = self.len + retained;
        if (desired <= self.storage.len) return;
        const replacement = try self.allocator.alloc(QueuedEvent, desired);
        errdefer self.allocator.free(replacement);
        for (0..self.len) |offset| {
            replacement[offset] = self.storage[(self.head + offset) % self.storage.len];
        }
        if (self.storage.len > 0) self.allocator.free(self.storage);
        self.storage = replacement;
        self.head = 0;
    }

    fn postOwned(self: *EventPostBuffer, event: QueuedEvent) void {
        if (self.capacity == 0 or (self.len >= self.capacity and self.overflow_policy == .drop_newest)) {
            self.total_posted += 1;
            self.dropped_events += 1;
            event.freeHeap(self.allocator);
            return;
        }
        if (self.len >= self.capacity) {
            self.storage[self.head].freeHeap(self.allocator);
            self.storage[self.head] = event;
            self.head = (self.head + 1) % self.storage.len;
            self.dropped_events += 1;
            self.total_posted += 1;
            return;
        }
        const tail = (self.head + self.len) % self.storage.len;
        self.storage[tail] = event;
        self.len += 1;
        self.total_posted += 1;
    }

    fn post(self: *EventPostBuffer, envelope: EventEnvelope) !void {
        if (self.len >= self.capacity and self.overflow_policy == .drop_newest) {
            self.total_posted += 1;
            self.dropped_events += 1;
            return;
        }
        if (self.capacity == 0) {
            self.total_posted += 1;
            self.dropped_events += 1;
            return;
        }
        const event = try copyQueuedEvent(self.allocator, envelope);
        errdefer event.freeHeap(self.allocator);
        if (self.len < self.capacity) try self.ensureSlot();
        self.postOwned(event);
    }
};

/// Bounded ring-buffer event queue supporting named and wildcard (`"*"`) subscriptions and owner cleanup.
pub const EventBus = struct {
    allocator: std.mem.Allocator,
    max_queue_len: usize,
    overflow_policy: OverflowPolicy,
    queue: []QueuedEvent,
    queue_head: usize,
    queue_len: usize,
    subscriptions: std.ArrayList(Subscription),
    next_sub_id: SubscriptionId,
    dispatch_depth: u32,
    dropped_events: u64,
    total_posted: u64,
    total_drained: u64,
    post_buffer: ?*EventPostBuffer = null,
    owns_storage: bool = true,
    prepared_posts: std.ArrayList(QueuedEvent) = .empty,
    prepared_allocator: ?std.mem.Allocator = null,
    prepared_seen: usize = 0,
    prepared_discarded: usize = 0,
    prepared_skip_prefix: usize = 0,
    prepared_retain_limit: usize = 0,

    /// Initializes an `EventBus` with ring capacity `max_queue_len` (at least 1) and `overflow_policy`.
    pub fn init(allocator: std.mem.Allocator, max_queue_len: usize, overflow_policy: OverflowPolicy) EventBus {
        const cap = if (max_queue_len == 0) 1 else max_queue_len;
        const ring: []QueuedEvent = allocator.alloc(QueuedEvent, cap) catch &[_]QueuedEvent{};
        return .{
            .allocator = allocator,
            .max_queue_len = if (ring.len == 0) 0 else cap,
            .overflow_policy = overflow_policy,
            .queue = ring,
            .queue_head = 0,
            .queue_len = 0,
            .subscriptions = .empty,
            .next_sub_id = 1,
            .dispatch_depth = 0,
            .dropped_events = 0,
            .total_posted = 0,
            .total_drained = 0,
        };
    }

    /// Creates a lightweight post-only event view for one parallel worker. The view buffers posts
    /// up to its assigned capacity and cannot subscribe, unsubscribe, drain, or inspect the shared
    /// bus. Counters are accounted on the owning bus when `mergePostBuffer` runs.
    pub fn initPostBuffer(allocator: std.mem.Allocator, buffer: *EventPostBuffer) EventBus {
        return .{
            .allocator = allocator,
            .max_queue_len = buffer.capacity,
            .overflow_policy = buffer.overflow_policy,
            .queue = &.{},
            .queue_head = 0,
            .queue_len = 0,
            .subscriptions = .empty,
            .next_sub_id = 1,
            .dispatch_depth = 0,
            .dropped_events = 0,
            .total_posted = 0,
            .total_drained = 0,
            .post_buffer = buffer,
            .owns_storage = false,
        };
    }

    /// Discards prepared posts and frees owned ring storage, heap payloads, and subscription records.
    pub fn deinit(self: *EventBus) void {
        self.discardPreparedPosts();
        self.prepared_posts.deinit(self.allocator);
        if (!self.owns_storage) return;
        for (0..self.queue_len) |i| {
            const idx = (self.queue_head + i) % self.queue.len;
            self.queue[idx].freeHeap(self.allocator);
        }
        if (self.queue.len > 0) {
            self.allocator.free(self.queue);
        }

        for (self.subscriptions.items) |sub| {
            self.allocator.free(sub.event_name);
        }
        self.subscriptions.deinit(self.allocator);
    }

    /// Registers `callback` for `event_name` (or `"*"` for all events) under `owner_id`.
    /// Fails with `error.ParallelEventWriterCannotSubscribe` on post-only worker views.
    pub fn subscribe(
        self: *EventBus,
        owner_id: u64,
        event_name: []const u8,
        callback: EventCallback,
        user_data: ?*anyopaque,
    ) !SubscriptionId {
        if (self.post_buffer != null) return error.ParallelEventWriterCannotSubscribe;
        const name_copy = try self.allocator.dupe(u8, event_name);
        errdefer self.allocator.free(name_copy);

        const id = self.next_sub_id;
        self.next_sub_id += 1;

        try self.subscriptions.append(self.allocator, .{
            .id = id,
            .owner_id = owner_id,
            .event_name = name_copy,
            .name_hash = std.hash.Wyhash.hash(0, event_name),
            .is_wildcard = std.mem.eql(u8, event_name, "*"),
            .callback = callback,
            .user_data = user_data,
            .pending_remove = false,
        });
        return id;
    }

    /// Cancels `sub_id` (deferred via tombstone if called during `drain()`); returns `false` if absent or post-only.
    pub fn unsubscribe(self: *EventBus, sub_id: SubscriptionId) bool {
        if (self.post_buffer != null) return false;
        for (self.subscriptions.items, 0..) |*sub, idx| {
            if (sub.id == sub_id and !sub.pending_remove) {
                if (self.dispatch_depth > 0) {
                    sub.pending_remove = true;
                } else {
                    self.allocator.free(sub.event_name);
                    _ = self.subscriptions.orderedRemove(idx);
                }
                return true;
            }
        }
        return false;
    }

    /// Cancels all subscriptions owned by `owner_id` (tombstoned during dispatch) and returns the count removed.
    pub fn unsubscribeByOwner(self: *EventBus, owner_id: u64) usize {
        if (self.post_buffer != null) return 0;
        var removed: usize = 0;
        if (self.dispatch_depth > 0) {
            for (self.subscriptions.items) |*sub| {
                if (sub.owner_id == owner_id and !sub.pending_remove) {
                    sub.pending_remove = true;
                    removed += 1;
                }
            }
            return removed;
        }

        var i: usize = 0;
        while (i < self.subscriptions.items.len) {
            if (self.subscriptions.items[i].owner_id == owner_id) {
                self.allocator.free(self.subscriptions.items[i].event_name);
                _ = self.subscriptions.orderedRemove(i);
                removed += 1;
            } else {
                i += 1;
            }
        }
        return removed;
    }

    fn sweepTombstones(self: *EventBus) void {
        var i: usize = 0;
        while (i < self.subscriptions.items.len) {
            if (self.subscriptions.items[i].pending_remove) {
                self.allocator.free(self.subscriptions.items[i].event_name);
                _ = self.subscriptions.orderedRemove(i);
            } else {
                i += 1;
            }
        }
    }

    /// Copies `envelope` into the queue (or attached `EventPostBuffer`), applying `overflow_policy` if full.
    pub fn post(self: *EventBus, envelope: EventEnvelope) !void {
        if (self.post_buffer) |buffer| return buffer.post(envelope);
        if (self.queue.len == 0 or (self.queue_len >= self.queue.len and self.overflow_policy == .drop_newest)) {
            self.total_posted += 1;
            self.dropped_events += 1;
            return;
        }
        const ev = try copyQueuedEvent(self.allocator, envelope);
        self.enqueueOwned(ev);
    }

    /// Starts an invisible event batch and reserves storage so committing it cannot allocate.
    pub fn beginPreparedPosts(self: *EventBus, count: usize) !void {
        if (self.prepared_allocator != null) return error.PreparedEventBatchAlreadyOpen;
        const capacity = if (self.post_buffer) |buffer| buffer.capacity else self.queue.len;
        const current_len = if (self.post_buffer) |buffer| buffer.len else self.queue_len;
        const retained = if (self.overflow_policy == .drop_newest)
            @min(count, capacity -| current_len)
        else
            @min(count, capacity);
        if (self.post_buffer) |buffer| try buffer.reservePosts(retained);
        try self.prepared_posts.ensureTotalCapacity(self.allocator, retained);
        self.prepared_seen = 0;
        self.prepared_discarded = count - retained;
        self.prepared_skip_prefix = if (self.overflow_policy == .drop_oldest) count - retained else 0;
        self.prepared_retain_limit = retained;
        self.prepared_allocator = if (self.post_buffer) |buffer| buffer.allocator else self.allocator;
    }

    /// Copies one event into the currently prepared batch.
    pub fn preparePost(self: *EventBus, envelope: EventEnvelope) !void {
        const allocator = self.prepared_allocator orelse return error.NoPreparedEventBatch;
        const ordinal = self.prepared_seen;
        self.prepared_seen += 1;
        if (ordinal < self.prepared_skip_prefix or self.prepared_posts.items.len >= self.prepared_retain_limit) return;
        const event = try copyQueuedEvent(allocator, envelope);
        self.prepared_posts.appendAssumeCapacity(event);
    }

    /// Returns how many events the prepared batch currently holds. Indices for `patchPreparedEntityHandle`
    /// are taken from this count just before a `preparePost` call.
    pub fn preparedPostCount(self: *const EventBus) usize {
        return self.prepared_posts.items.len;
    }

    /// Rewrites the entity handle of prepared event `index` without allocating. Used by `CommandBuffer.apply`
    /// to replace a pending spawn handle once the spawn step has resolved it.
    pub fn patchPreparedEntityHandle(self: *EventBus, index: usize, entity_handle: u64) void {
        std.debug.assert(self.prepared_allocator != null);
        self.prepared_posts.items[index].entity_handle = entity_handle;
    }

    /// Publishes every event in the prepared batch without allocating.
    pub fn commitPreparedPosts(self: *EventBus) void {
        std.debug.assert(self.prepared_allocator != null);
        for (self.prepared_posts.items) |event| {
            if (self.post_buffer) |buffer| {
                buffer.postOwned(event);
            } else {
                self.enqueueOwned(event);
            }
        }
        if (self.prepared_discarded != 0) {
            if (self.post_buffer) |buffer| {
                buffer.total_posted += self.prepared_discarded;
                buffer.dropped_events += self.prepared_discarded;
            } else {
                self.total_posted += self.prepared_discarded;
                self.dropped_events += self.prepared_discarded;
            }
        }
        self.prepared_posts.clearRetainingCapacity();
        self.prepared_allocator = null;
        self.prepared_seen = 0;
        self.prepared_discarded = 0;
        self.prepared_skip_prefix = 0;
        self.prepared_retain_limit = 0;
    }

    /// Frees a prepared batch that was not committed.
    pub fn discardPreparedPosts(self: *EventBus) void {
        const allocator = self.prepared_allocator orelse return;
        for (self.prepared_posts.items) |event| event.freeHeap(allocator);
        self.prepared_posts.clearRetainingCapacity();
        self.prepared_allocator = null;
        self.prepared_seen = 0;
        self.prepared_discarded = 0;
        self.prepared_skip_prefix = 0;
        self.prepared_retain_limit = 0;
    }

    fn enqueueOwned(self: *EventBus, ev: QueuedEvent) void {
        if (self.queue.len == 0) {
            self.total_posted += 1;
            self.dropped_events += 1;
            ev.freeHeap(self.allocator);
            return;
        }

        if (self.queue_len >= self.queue.len and self.overflow_policy == .drop_newest) {
            self.total_posted += 1;
            self.dropped_events += 1;
            ev.freeHeap(self.allocator);
            return;
        }

        self.total_posted += 1;
        if (self.queue_len >= self.queue.len) {
            self.dropped_events += 1;
            // Overflow policy is .drop_oldest (handled .drop_newest above).
            self.queue[self.queue_head].freeHeap(self.allocator);
            self.queue_head = (self.queue_head + 1) % self.queue.len;
            self.queue_len -= 1;
        }

        const tail = (self.queue_head + self.queue_len) % self.queue.len;
        self.queue[tail] = ev;
        self.queue_len += 1;
    }

    /// Transfers worker-local posts into this bus, applying its normal capacity policy.
    pub fn mergePostBuffer(self: *EventBus, buffer: *EventPostBuffer) !void {
        if (self.allocator.ptr != buffer.allocator.ptr or self.allocator.vtable != buffer.allocator.vtable) {
            return error.AllocatorMismatch;
        }
        for (0..buffer.len) |offset| {
            const index = (buffer.head + offset) % buffer.storage.len;
            const event = &buffer.storage[index];
            self.enqueueOwned(event.*);
            event.name_heap = null;
            event.payload_heap = null;
        }
        self.total_posted += buffer.total_posted - buffer.len;
        self.dropped_events += buffer.dropped_events;
        buffer.head = 0;
        buffer.len = 0;
        buffer.total_posted = 0;
        buffer.dropped_events = 0;
    }

    /// Dispatches queued events in FIFO order to matching subscribers, sweeps tombstones, and returns the drained count.
    /// Returns `0` on post-only views or reentrant calls during an active drain.
    pub fn drain(self: *EventBus) usize {
        if (self.post_buffer != null) return 0;
        if (self.dispatch_depth > 0) return 0;
        const count = self.queue_len;
        if (count == 0) return 0;

        self.dispatch_depth += 1;
        defer {
            self.dispatch_depth -= 1;
            if (self.dispatch_depth == 0) {
                self.sweepTombstones();
            }
        }

        for (0..count) |_| {
            const ev = self.queue[self.queue_head];
            self.queue_head = (self.queue_head + 1) % self.queue.len;
            self.queue_len -= 1;
            defer ev.freeHeap(self.allocator);

            const ev_name = ev.nameSlice();
            const env = EventEnvelope{
                .name = ev_name,
                .payload = ev.payloadSlice(),
                .world_id = ev.world_id,
                .entity_handle = ev.entity_handle,
            };
            const sub_len = self.subscriptions.items.len;
            for (0..sub_len) |idx| {
                const sub = self.subscriptions.items[idx];
                if (sub.pending_remove) continue;
                if (sub.is_wildcard or (sub.name_hash == ev.name_hash and std.mem.eql(u8, sub.event_name, ev_name))) {
                    sub.callback(sub.user_data, env);
                }
            }
            self.total_drained += 1;
        }
        return count;
    }

    /// Returns whether callbacks are currently being dispatched by `drain()`.
    pub fn isDraining(self: *const EventBus) bool {
        return self.dispatch_depth > 0;
    }

    /// Returns the number of queued events awaiting `drain()` (or buffered in an attached `EventPostBuffer`).
    pub fn pendingCount(self: *const EventBus) usize {
        if (self.post_buffer) |buffer| return buffer.len;
        return self.queue_len;
    }

    /// Returns the number of active subscriptions (excluding those pending removal during dispatch).
    pub fn subscriptionCount(self: *const EventBus) usize {
        var active: usize = 0;
        for (self.subscriptions.items) |sub| {
            if (!sub.pending_remove) active += 1;
        }
        return active;
    }
};

test "drop_newest drops full queues before allocating event copies" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var bus = EventBus.init(failing.allocator(), 1, .drop_newest);
    defer bus.deinit();
    try bus.post(.{ .name = "kept", .payload = "" });
    failing.fail_index = failing.alloc_index;
    const long_name = "this event name is deliberately longer than the inline name storage capacity";
    try bus.post(.{ .name = long_name, .payload = "" });
    try std.testing.expectEqual(@as(u64, 2), bus.total_posted);
    try std.testing.expectEqual(@as(u64, 1), bus.dropped_events);
    try std.testing.expectEqual(@as(usize, 1), bus.pendingCount());
}

test "parallel event views expose post-only semantics and merge bounded counters" {
    var buffer = EventPostBuffer.init(std.testing.allocator, 1, .drop_newest);
    defer buffer.deinit();
    var view = EventBus.initPostBuffer(std.testing.allocator, &buffer);
    try view.post(.{ .name = "kept", .payload = "" });
    try view.post(.{ .name = "dropped", .payload = "" });
    try std.testing.expectEqual(@as(usize, 1), view.pendingCount());
    try std.testing.expectEqual(@as(usize, 0), view.drain());
    try std.testing.expectEqual(@as(usize, 0), view.subscriptionCount());
    try std.testing.expect(!view.unsubscribe(1));
    try std.testing.expectEqual(@as(usize, 0), view.unsubscribeByOwner(1));
    try std.testing.expectError(error.ParallelEventWriterCannotSubscribe, view.subscribe(1, "x", struct {
        fn callback(_: ?*anyopaque, _: EventEnvelope) void {}
    }.callback, null));
    try std.testing.expectEqual(@as(u64, 0), view.total_posted);

    var bus = EventBus.init(std.testing.allocator, 1, .drop_newest);
    defer bus.deinit();
    try bus.mergePostBuffer(&buffer);
    try std.testing.expectEqual(@as(u64, 2), bus.total_posted);
    try std.testing.expectEqual(@as(u64, 1), bus.dropped_events);
    try std.testing.expectEqual(@as(usize, 1), bus.pendingCount());
}

test "empty parallel event buffers do not allocate queue storage" {
    var buffer = EventPostBuffer.init(std.testing.allocator, 4096, .drop_newest);
    defer buffer.deinit();
    try std.testing.expectEqual(@as(usize, 0), buffer.storage.len);
    try std.testing.expectEqual(@as(usize, 0), buffer.len);
}

test "drop_oldest worker event buffers evict in constant time and preserve newest order" {
    var buffer = EventPostBuffer.init(std.testing.allocator, 3, .drop_oldest);
    defer buffer.deinit();
    var view = EventBus.initPostBuffer(std.testing.allocator, &buffer);
    for (1..6) |id| try view.post(.{ .name = "ring", .payload = "", .entity_handle = id });

    const Recorder = struct {
        ids: [3]u64 = undefined,
        len: usize = 0,
        fn onEvent(raw: ?*anyopaque, event: EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.ids[self.len] = event.entity_handle;
            self.len += 1;
        }
    };
    var bus = EventBus.init(std.testing.allocator, 3, .drop_oldest);
    defer bus.deinit();
    var recorder = Recorder{};
    _ = try bus.subscribe(1, "ring", Recorder.onEvent, &recorder);
    try bus.mergePostBuffer(&buffer);
    try std.testing.expectEqual(@as(u64, 5), bus.total_posted);
    try std.testing.expectEqual(@as(u64, 2), bus.dropped_events);
    _ = bus.drain();
    try std.testing.expectEqual([_]u64{ 3, 4, 5 }, recorder.ids);
}
