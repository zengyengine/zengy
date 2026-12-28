//! Asset Lifecycle Events (`src/assets/events.zig`).
//!
//! Defines `AssetEventKind`, `AssetEvent`, and `EventQueue` for queuing asset
//! lifecycle transitions and forwarding them to `engine.EventBus` (`"assets.event"`).

const std = @import("std");
const engine = @import("engine");
const types = @import("types.zig");

pub const AssetHandle = types.AssetHandle;

/// Lifecycle event categories emitted by `AssetService`.
pub const AssetEventKind = enum {
    added,
    modified,
    removed,
    loaded_with_dependencies,
    failed,
    invalidated,
};

/// Event record describing an asset lifecycle state transition.
pub const AssetEvent = struct {
    kind: AssetEventKind,
    handle: AssetHandle,
    uri: []const u8,
    version: u32,
    error_name: ?[]const u8 = null,
};

/// Internal event queue that owns string copies until drained into `retired_allocs`
/// or cleared, and optionally forwards events to `engine.EventBus`.
pub const EventQueue = struct {
    const OwnedEvent = struct {
        kind: AssetEventKind,
        handle: AssetHandle,
        uri: []u8,
        version: u32,
        error_name: ?[]u8 = null,
    };

    allocator: std.mem.Allocator,
    items: std.ArrayList(OwnedEvent) = .empty,
    head: usize = 0,
    publication_failures: u64 = 0,
    max_queued_events: usize = 4096,
    dropped_events: u64 = 0,
    /// Events emitted since creation by kind, whether or not they were queued.
    emitted: std.EnumArray(AssetEventKind, u64) = .initFill(0),

    pub fn init(allocator: std.mem.Allocator) EventQueue {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *EventQueue) void {
        self.clear();
        self.items.deinit(self.allocator);
    }

    /// Emits an `AssetEvent` to the internal queue and, when `event_bus` is bound,
    /// publishes an `"assets.event"` envelope on `EventBus`.
    pub fn emit(
        self: *EventQueue,
        event_bus: ?*engine.EventBus,
        kind: AssetEventKind,
        handle: AssetHandle,
        uri: []const u8,
        version: u32,
        error_name: ?[]const u8,
    ) void {
        self.emitted.getPtr(kind).* +|= 1;
        self.appendOwned(kind, handle, uri, version, error_name) catch {
            self.dropped_events += 1;
        };

        if (event_bus) |bus| {
            var buf: [512]u8 = undefined;
            var allocated: ?[]u8 = null;
            defer if (allocated) |bytes| self.allocator.free(bytes);
            const suffix = error_name orelse "";
            const separator = if (error_name != null) "|" else "";
            const format = "{s}|{d}|{s}{s}{s}";
            const args = .{ @tagName(kind), version, uri, separator, suffix };
            const payload = std.fmt.bufPrint(&buf, format, args) catch blk: {
                allocated = std.fmt.allocPrint(self.allocator, format, args) catch {
                    self.publication_failures += 1;
                    return;
                };
                break :blk allocated.?;
            };

            bus.post(.{
                .name = "assets.event",
                .payload = payload,
                .entity_handle = @bitCast(handle),
            }) catch {
                self.publication_failures += 1;
            };
        }
    }

    fn appendOwned(
        self: *EventQueue,
        kind: AssetEventKind,
        handle: AssetHandle,
        uri: []const u8,
        version: u32,
        error_name: ?[]const u8,
    ) !void {
        if (self.max_queued_events == 0) {
            self.dropped_events += 1;
            return;
        }
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);

        const err_copy: ?[]u8 = if (error_name) |e| try self.allocator.dupe(u8, e) else null;
        errdefer if (err_copy) |e| self.allocator.free(e);

        const event: OwnedEvent = .{
            .kind = kind,
            .handle = handle,
            .uri = uri_copy,
            .version = version,
            .error_name = err_copy,
        };
        if (self.items.items.len == self.max_queued_events) {
            const oldest = self.items.items[self.head];
            self.allocator.free(oldest.uri);
            if (oldest.error_name) |name| self.allocator.free(name);
            self.items.items[self.head] = event;
            self.head = (self.head + 1) % self.items.items.len;
            self.dropped_events += 1;
        } else {
            if (self.head != 0) {
                std.mem.rotate(OwnedEvent, self.items.items, self.head);
                self.head = 0;
            }
            while (self.items.items.len > self.max_queued_events - 1) {
                const oldest = self.items.orderedRemove(0);
                self.allocator.free(oldest.uri);
                if (oldest.error_name) |name| self.allocator.free(name);
                self.dropped_events += 1;
            }
            try self.items.append(self.allocator, event);
        }
    }

    /// Moves all queued events into `out`, transferring string ownership to `retired_allocs`
    /// so slices remain valid until `AssetService.collectGarbage()` or `deinit()`.
    pub fn drain(
        self: *EventQueue,
        retired_allocs: *std.ArrayList([]u8),
        out: *std.ArrayList(AssetEvent),
    ) !void {
        if (self.items.items.len == 0) return;

        var alloc_count: usize = self.items.items.len;
        for (self.items.items) |ev| {
            if (ev.error_name != null) alloc_count += 1;
        }

        try retired_allocs.ensureUnusedCapacity(self.allocator, alloc_count);
        try out.ensureUnusedCapacity(self.allocator, self.items.items.len);

        for (0..self.items.items.len) |index| {
            const ev = self.items.items[(self.head + index) % self.items.items.len];
            retired_allocs.appendAssumeCapacity(ev.uri);
            if (ev.error_name) |e| retired_allocs.appendAssumeCapacity(e);
            out.appendAssumeCapacity(.{
                .kind = ev.kind,
                .handle = ev.handle,
                .uri = ev.uri,
                .version = ev.version,
                .error_name = ev.error_name,
            });
        }
        self.items.clearRetainingCapacity();
        self.head = 0;
    }

    /// Discards all queued events and frees their owned strings immediately.
    pub fn clear(self: *EventQueue) void {
        for (self.items.items) |ev| {
            self.allocator.free(ev.uri);
            if (ev.error_name) |e| self.allocator.free(e);
        }
        self.items.clearRetainingCapacity();
        self.head = 0;
    }
};
