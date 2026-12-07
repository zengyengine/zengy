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
    max_queued_events: usize = 4096,
    dropped_events: u64 = 0,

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
        self.appendOwned(kind, handle, uri, version, error_name) catch {
            self.dropped_events += 1;
        };

        if (event_bus) |bus| {
            var buf: [512]u8 = undefined;
            const payload = if (error_name) |err_str|
                std.fmt.bufPrint(&buf, "{s}|{d}|{s}|{s}", .{ @tagName(kind), version, uri, err_str }) catch buf[0..0]
            else
                std.fmt.bufPrint(&buf, "{s}|{d}|{s}", .{ @tagName(kind), version, uri }) catch buf[0..0];

            bus.post(.{
                .name = "assets.event",
                .payload = payload,
                .entity_handle = @bitCast(handle),
            }) catch {};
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
        while (self.items.items.len >= self.max_queued_events) {
            const oldest = self.items.orderedRemove(0);
            self.allocator.free(oldest.uri);
            if (oldest.error_name) |e| self.allocator.free(e);
            self.dropped_events += 1;
        }

        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);

        const err_copy: ?[]u8 = if (error_name) |e| try self.allocator.dupe(u8, e) else null;
        errdefer if (err_copy) |e| self.allocator.free(e);

        try self.items.append(self.allocator, .{
            .kind = kind,
            .handle = handle,
            .uri = uri_copy,
            .version = version,
            .error_name = err_copy,
        });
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

        for (self.items.items) |ev| {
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
    }

    /// Discards all queued events and frees their owned strings immediately.
    pub fn clear(self: *EventQueue) void {
        for (self.items.items) |ev| {
            self.allocator.free(ev.uri);
            if (ev.error_name) |e| self.allocator.free(e);
        }
        self.items.clearRetainingCapacity();
    }
};
