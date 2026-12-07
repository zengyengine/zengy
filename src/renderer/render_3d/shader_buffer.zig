//! Typed GPU storage buffer resource (`ShaderBuffer`) for custom materials, instancing, and VFX.

const std = @import("std");

/// Generational handle to a `ShaderBuffer` stored in `ShaderBufferRegistry`.
pub const ShaderBufferHandle = struct {
    index: u32,
    generation: u32,
};

/// CPU-staged storage buffer data uploaded to `@storage(..., read_only)` bindings.
pub const ShaderBuffer = struct {
    allocator: std.mem.Allocator,
    data: std.ArrayList(u8) = .empty,
    revision: u32 = 1,

    pub fn init(allocator: std.mem.Allocator) ShaderBuffer {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ShaderBuffer) void {
        self.data.deinit(self.allocator);
    }

    /// Replaces buffer contents with typed slice bytes and bumps revision.
    pub fn setSlice(self: *ShaderBuffer, comptime T: type, items: []const T) !void {
        self.data.clearRetainingCapacity();
        try self.data.appendSlice(self.allocator, std.mem.sliceAsBytes(items));
        self.revision +%= 1;
    }

    pub fn bytes(self: *const ShaderBuffer) []const u8 {
        return self.data.items;
    }
};

const BufferSlot = struct {
    generation: u32 = 1,
    alive: bool = false,
    buffer: ?ShaderBuffer = null,
};

/// Registry owning `ShaderBuffer` instances behind generational handles.
pub const ShaderBufferRegistry = struct {
    allocator: std.mem.Allocator,
    slots: std.ArrayList(BufferSlot) = .empty,

    pub fn init(allocator: std.mem.Allocator) ShaderBufferRegistry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ShaderBufferRegistry) void {
        for (self.slots.items) |*s| {
            if (s.buffer) |*b| b.deinit();
        }
        self.slots.deinit(self.allocator);
    }

    pub fn add(self: *ShaderBufferRegistry, comptime T: type, items: []const T) !ShaderBufferHandle {
        var buf = ShaderBuffer.init(self.allocator);
        errdefer buf.deinit();
        try buf.setSlice(T, items);
        for (self.slots.items, 0..) |*s, i| {
            if (!s.alive) {
                s.alive = true;
                s.buffer = buf;
                return .{ .index = @intCast(i), .generation = s.generation };
            }
        }
        const idx: u32 = @intCast(self.slots.items.len);
        try self.slots.append(self.allocator, .{ .generation = 1, .alive = true, .buffer = buf });
        return .{ .index = idx, .generation = 1 };
    }

    pub fn get(self: *const ShaderBufferRegistry, handle: ShaderBufferHandle) ?*const ShaderBuffer {
        if (handle.index >= self.slots.items.len) return null;
        const s = &self.slots.items[handle.index];
        if (!s.alive or s.generation != handle.generation) return null;
        return &(s.buffer orelse return null);
    }

    pub fn update(self: *ShaderBufferRegistry, handle: ShaderBufferHandle, comptime T: type, items: []const T) !bool {
        if (handle.index >= self.slots.items.len) return false;
        const s = &self.slots.items[handle.index];
        if (!s.alive or s.generation != handle.generation) return false;
        try s.buffer.?.setSlice(T, items);
        return true;
    }

    pub fn remove(self: *ShaderBufferRegistry, handle: ShaderBufferHandle) bool {
        if (handle.index >= self.slots.items.len) return false;
        const s = &self.slots.items[handle.index];
        if (!s.alive or s.generation != handle.generation) return false;
        if (s.buffer) |*b| b.deinit();
        s.buffer = null;
        s.alive = false;
        s.generation +%= 1;
        if (s.generation == 0) s.generation = 1;
        return true;
    }
};

test "ShaderBufferRegistry add, update, and remove reuse slots cleanly" {
    var reg = ShaderBufferRegistry.init(std.testing.allocator);
    defer reg.deinit();
    const h = try reg.add([4]f32, &.{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 } });
    try std.testing.expectEqual(@as(usize, 32), reg.get(h).?.bytes().len);
    try std.testing.expect(try reg.update(h, [4]f32, &.{.{ 0, 0, 1, 1 }}));
    try std.testing.expectEqual(@as(usize, 16), reg.get(h).?.bytes().len);
    try std.testing.expect(reg.remove(h));
    try std.testing.expect(reg.get(h) == null);
}
