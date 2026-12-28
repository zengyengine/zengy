//! Named render resources (`src/renderer/prism/core/render_resources.zig`, A07.2).
//!
//! A render resource is a name that passes and extraction lanes read or write. A resource is declared before any
//! pass refers to it. Each resource has an owner id (0 is the host, every other id is a loaded extension) and a kind
//! that decides who may write it. The registry owns every name it stores. A pointer returned by `find` stays valid
//! until the next mutation of the registry.

const std = @import("std");

/// Who may write a resource and how it is produced.
pub const ResourceKind = enum(u8) {
    /// Written by passes of any owner. Several writers need an explicit order (see `render_graph.zig`).
    transient = 0,
    /// Owned by the host. Only host passes (owner 0) may write it, so an extension cannot replace the swapchain or a
    /// built-in attachment. Extensions may read it.
    host = 1,
    /// Output lane of an extractor. Created by `RenderGraph.registerExtractor` and written only by that extractor.
    /// `RenderResourceRegistry` and `RenderGraph.declareResource` refuse to declare this kind directly.
    extracted = 2,
};

/// Declaration request for a render resource.
pub const ResourceDesc = struct {
    /// Unique name among all resources. Must not be empty.
    name: []const u8,
    /// 0 for the host; otherwise the extension that declared the resource. Unloading the owner removes it.
    owner_id: u64 = 0,
    /// Write policy; see `ResourceKind`.
    kind: ResourceKind = .transient,
    /// True when the host fills the resource before the graph runs (for example an imported depth buffer). A read of
    /// an imported resource does not need a writer inside the graph.
    imported: bool = false,
    /// True for an accumulating attachment (blended color). Passes of different plugins may then write it
    /// without an `after` / `before` edge between them, and are ordered by name. They still have to be
    /// ordered against every host writer.
    shared_writes: bool = false,
};

/// One stored resource. `name` is owned by the registry.
pub const ResourceRecord = struct {
    name: []u8,
    owner_id: u64,
    kind: ResourceKind,
    imported: bool,
    shared_writes: bool = false,
    /// True once the owner was torn down while a remaining pass still uses the resource. The resource is removed by the
    /// first teardown or unload after no pass refers to it.
    orphaned: bool = false,
};

/// Errors returned by `RenderResourceRegistry.declare`.
pub const ResourceError = error{ InvalidResourceName, DuplicateResource, OutOfMemory };

/// Owner-scoped table of render resource names.
pub const RenderResourceRegistry = struct {
    allocator: std.mem.Allocator,
    records: std.ArrayList(ResourceRecord) = .empty,

    /// Creates an empty registry that allocates names and records with `allocator`.
    pub fn init(allocator: std.mem.Allocator) RenderResourceRegistry {
        return .{ .allocator = allocator };
    }

    /// Frees every stored name and the record list. Pointers returned by `find` become invalid.
    pub fn deinit(self: *RenderResourceRegistry) void {
        for (self.records.items) |record| self.allocator.free(record.name);
        self.records.deinit(self.allocator);
    }

    /// Declares `desc`. Errors: `InvalidResourceName` for an empty name, `DuplicateResource` when the name is taken,
    /// `OutOfMemory`. On error the registry is unchanged.
    pub fn declare(self: *RenderResourceRegistry, desc: ResourceDesc) ResourceError!void {
        if (desc.name.len == 0) return error.InvalidResourceName;
        if (self.find(desc.name) != null) return error.DuplicateResource;
        const name = try self.allocator.dupe(u8, desc.name);
        errdefer self.allocator.free(name);
        try self.records.append(self.allocator, .{
            .name = name,
            .owner_id = desc.owner_id,
            .kind = desc.kind,
            .imported = desc.imported,
            .shared_writes = desc.shared_writes,
        });
    }

    /// Returns the record named `name`, or null. The pointer is invalidated by the next mutation.
    pub fn find(self: *const RenderResourceRegistry, name: []const u8) ?*const ResourceRecord {
        for (self.records.items) |*record| {
            if (std.mem.eql(u8, record.name, name)) return record;
        }
        return null;
    }

    /// Removes the resource named `name`. Returns false when no such resource exists. Never fails.
    pub fn removeName(self: *RenderResourceRegistry, name: []const u8) bool {
        for (self.records.items, 0..) |record, i| {
            if (!std.mem.eql(u8, record.name, name)) continue;
            const removed = self.records.orderedRemove(i);
            self.allocator.free(removed.name);
            return true;
        }
        return false;
    }

    /// Removes the resource at `index` in declaration order and frees its name. Never fails. The caller must already have
    /// checked that no remaining pass refers to it, and `index` must be below the number of records.
    pub fn removeAt(self: *RenderResourceRegistry, index: usize) void {
        const gone = self.records.orderedRemove(index);
        self.allocator.free(gone.name);
    }

    /// Marks the resource at `index` as orphaned. Never fails. Its owner is gone, so it stays only while a pass refers to it.
    pub fn markOrphaned(self: *RenderResourceRegistry, index: usize) void {
        self.records.items[index].orphaned = true;
    }

    /// Removes every resource owned by `owner_id` and returns how many were removed. Never fails.
    /// The caller must already have checked that no remaining pass depends on them (see `RenderGraph.unloadOwner`).
    pub fn removeOwner(self: *RenderResourceRegistry, owner_id: u64) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.records.items.len) {
            if (self.records.items[i].owner_id != owner_id) {
                i += 1;
                continue;
            }
            const gone = self.records.orderedRemove(i);
            self.allocator.free(gone.name);
            removed += 1;
        }
        return removed;
    }

    /// Returns the number of declared resources.
    pub fn count(self: *const RenderResourceRegistry) usize {
        return self.records.items.len;
    }
};

test "RenderResourceRegistry rejects empty and duplicate names and removes by owner" {
    var registry = RenderResourceRegistry.init(std.testing.allocator);
    defer registry.deinit();

    try registry.declare(.{ .name = "scene.depth", .kind = .host, .imported = true });
    try registry.declare(.{ .name = "weather.fog", .owner_id = 7 });
    try std.testing.expectError(error.InvalidResourceName, registry.declare(.{ .name = "" }));
    try std.testing.expectError(error.DuplicateResource, registry.declare(.{ .name = "weather.fog", .owner_id = 8 }));
    try std.testing.expectEqual(@as(usize, 2), registry.count());
    try std.testing.expect(registry.find("scene.depth").?.imported);

    try std.testing.expectEqual(@as(usize, 1), registry.removeOwner(7));
    try std.testing.expect(registry.find("weather.fog") == null);
    try std.testing.expect(!registry.removeName("weather.fog"));
    try std.testing.expect(registry.removeName("scene.depth"));
    try std.testing.expectEqual(@as(usize, 0), registry.count());
}
