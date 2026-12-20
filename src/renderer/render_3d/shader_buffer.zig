//! Typed GPU storage buffer resource (`ShaderBuffer`) for custom materials, instancing, compute, and VFX.

const std = @import("std");

/// Intended GPU access and CPU readback usage for a `ShaderBuffer`.
pub const ShaderBufferUsage = enum {
    read_only,
    read_write,
    readback,
};

/// Errors returned when validating a Zig type for WGSL storage buffer compatibility.
pub const WgslLayoutError = error{
    ZeroSizedWgslType,
    NonExternWgslStruct,
    InvalidWgslStride,
    InvalidWgslAlignment,
    UnsupportedWgslFieldType,
};

/// Summary of WGSL storage buffer layout inspection for a Zig type.
pub const WgslLayoutValidation = struct {
    valid: bool,
    size_bytes: usize,
    alignment_bytes: usize,
    stride_bytes: usize,
    reason: ?[]const u8 = null,
};

/// Returns the WGSL std430 alignment in bytes for host-shareable type `T`.
pub fn wgslAlignOf(comptime T: type) WgslLayoutError!usize {
    if (@sizeOf(T) == 0) return error.ZeroSizedWgslType;
    return switch (@typeInfo(T)) {
        .float => |f| if (f.bits == 32) 4 else error.UnsupportedWgslFieldType,
        .int => |i| if (i.bits == 32) 4 else error.UnsupportedWgslFieldType,
        .vector => |v| blk: {
            _ = try wgslAlignOf(v.child);
            break :blk switch (v.len) {
                2 => 8,
                3, 4 => 16,
                else => error.UnsupportedWgslFieldType,
            };
        },
        .array => |a| blk: {
            if (a.len == 0) return error.ZeroSizedWgslType;
            break :blk try wgslAlignOf(a.child);
        },
        .@"struct" => |s| blk: {
            if (s.layout != .@"extern") return error.NonExternWgslStruct;
            var max_align: usize = 4;
            inline for (s.field_types) |field_type| {
                const field_align = try wgslAlignOf(field_type);
                max_align = @max(max_align, field_align);
            }
            break :blk max_align;
        },
        else => error.UnsupportedWgslFieldType,
    };
}

/// Returns the WGSL std430 size in bytes for host-shareable type `T`.
pub fn wgslSizeOf(comptime T: type) WgslLayoutError!usize {
    if (@sizeOf(T) == 0) return error.ZeroSizedWgslType;
    return switch (@typeInfo(T)) {
        .float => |f| if (f.bits == 32) 4 else error.UnsupportedWgslFieldType,
        .int => |i| if (i.bits == 32) 4 else error.UnsupportedWgslFieldType,
        .vector => |v| blk: {
            _ = try wgslSizeOf(v.child);
            break :blk switch (v.len) {
                2 => 8,
                3 => 12,
                4 => 16,
                else => error.UnsupportedWgslFieldType,
            };
        },
        .array => |a| blk: {
            if (a.len == 0) return error.ZeroSizedWgslType;
            const elem_align = try wgslAlignOf(a.child);
            const elem_size = try wgslSizeOf(a.child);
            const elem_stride = std.mem.alignForward(usize, elem_size, elem_align);
            break :blk a.len * elem_stride;
        },
        .@"struct" => |s| blk: {
            if (s.layout != .@"extern") return error.NonExternWgslStruct;
            var max_end: usize = 0;
            inline for (s.field_names, s.field_types) |field_name, field_type| {
                const off = @offsetOf(T, field_name);
                const fsize = try wgslSizeOf(field_type);
                max_end = @max(max_end, off + fsize);
            }
            if (max_end == 0) return error.ZeroSizedWgslType;
            break :blk max_end;
        },
        else => error.UnsupportedWgslFieldType,
    };
}

/// Inspects a Zig type `T` for WGSL host-shareable storage buffer layout rules without failing.
pub fn inspectWgslStorageLayout(comptime T: type) WgslLayoutValidation {
    const size = wgslSizeOf(T) catch @sizeOf(T);
    const align_bytes = wgslAlignOf(T) catch @alignOf(T);
    const stride = if (align_bytes == 0) size else std.mem.alignForward(usize, size, align_bytes);
    validateWgslStorageLayout(T) catch |err| {
        return .{
            .valid = false,
            .size_bytes = size,
            .alignment_bytes = align_bytes,
            .stride_bytes = stride,
            .reason = @errorName(err),
        };
    };
    return .{
        .valid = true,
        .size_bytes = size,
        .alignment_bytes = align_bytes,
        .stride_bytes = stride,
    };
}

/// Validates that `T` obeys WGSL std430 host-shareable storage buffer layout, alignment, and stride rules.
/// Rejects non-`extern` Zig structs and unsupported host-shareable types.
pub fn validateWgslStorageLayout(comptime T: type) WgslLayoutError!void {
    if (@sizeOf(T) == 0) return error.ZeroSizedWgslType;
    switch (@typeInfo(T)) {
        .float => |f| if (f.bits != 32) return error.UnsupportedWgslFieldType,
        .int => |i| if (i.bits != 32) return error.UnsupportedWgslFieldType,
        .vector => |v| {
            if (v.len < 2 or v.len > 4) return error.UnsupportedWgslFieldType;
            try validateWgslStorageLayout(v.child);
        },
        .array => |a| {
            if (a.len == 0) return error.ZeroSizedWgslType;
            try validateWgslStorageLayout(a.child);
            const elem_align = try wgslAlignOf(a.child);
            const elem_size = try wgslSizeOf(a.child);
            const elem_stride = std.mem.alignForward(usize, elem_size, elem_align);
            if (@sizeOf(a.child) != elem_stride or (@sizeOf(a.child) % elem_align) != 0) {
                return error.InvalidWgslStride;
            }
            if ((@sizeOf(T) % 4) != 0) return error.InvalidWgslStride;
        },
        .@"struct" => |s| {
            if (s.layout != .@"extern") return error.NonExternWgslStruct;
            const struct_align = try wgslAlignOf(T);
            if ((@sizeOf(T) % 4) != 0 or (@sizeOf(T) % struct_align) != 0) {
                return error.InvalidWgslStride;
            }
            inline for (s.field_names, s.field_types) |field_name, field_type| {
                try validateWgslStorageLayout(field_type);
                const off = @offsetOf(T, field_name);
                const req_align = try wgslAlignOf(field_type);
                if ((off % req_align) != 0) return error.InvalidWgslAlignment;
            }
        },
        else => return error.UnsupportedWgslFieldType,
    }
}

/// Generational handle to a `ShaderBuffer` stored in `ShaderBufferRegistry`.
pub const ShaderBufferHandle = struct {
    index: u32,
    generation: u32,
};

/// Pending GPU-to-CPU readback request descriptor for a `ShaderBuffer`.
pub const ReadbackRequest = struct {
    handle: ShaderBufferHandle,
    offset_bytes: usize = 0,
    size_bytes: usize = 0,
};

/// CPU-staged storage buffer data uploaded to GPU storage bindings.
pub const ShaderBuffer = struct {
    allocator: std.mem.Allocator,
    data: std.ArrayList(u8) = .empty,
    usage: ShaderBufferUsage = .read_only,
    capacity_bytes: usize = 0,
    dirty_offset: usize = 0,
    dirty_size: usize = 0,
    revision: u32 = 1,
    gpu_uploaded_revision: u32 = 0,
    readback_requested: bool = false,
    readback_ready: bool = false,
    readback_bytes: std.ArrayList(u8) = .empty,

    /// Initializes an empty `ShaderBuffer` with the given allocator and usage.
    pub fn init(allocator: std.mem.Allocator) ShaderBuffer {
        return .{ .allocator = allocator };
    }

    /// Releases all CPU-side staging and readback memory.
    pub fn deinit(self: *ShaderBuffer) void {
        self.data.deinit(self.allocator);
        self.readback_bytes.deinit(self.allocator);
    }

    /// Resets buffer contents and sync state while retaining allocated capacity for pool reuse.
    pub fn resetRetainingCapacity(self: *ShaderBuffer, usage: ShaderBufferUsage) void {
        self.data.clearRetainingCapacity();
        self.readback_bytes.clearRetainingCapacity();
        self.usage = usage;
        self.dirty_offset = 0;
        self.dirty_size = 0;
        self.revision = 1;
        self.gpu_uploaded_revision = 0;
        self.readback_requested = false;
        self.readback_ready = false;
    }

    /// Replaces buffer contents with typed slice bytes, marks the full range dirty, and bumps revision.
    pub fn setSlice(self: *ShaderBuffer, comptime T: type, items: []const T) !void {
        try validateWgslStorageLayout(T);
        self.data.clearRetainingCapacity();
        const raw = std.mem.sliceAsBytes(items);
        try self.data.appendSlice(self.allocator, raw);
        self.capacity_bytes = @max(self.capacity_bytes, self.data.capacity);
        self.dirty_offset = 0;
        self.dirty_size = self.data.items.len;
        self.bumpRevision();
    }

    /// Updates a sub-range `[offset_bytes .. offset_bytes + data_bytes.len)` in place,
    /// merging the dirty range and bumping revision.
    pub fn updateRange(self: *ShaderBuffer, offset_bytes: usize, data_bytes: []const u8) !void {
        const end = std.math.add(usize, offset_bytes, data_bytes.len) catch return error.OutOfBounds;
        if (end > self.data.items.len) return error.OutOfBounds;
        if (data_bytes.len == 0) return;
        @memcpy(self.data.items[offset_bytes..end], data_bytes);
        if (self.dirty_size == 0) {
            self.dirty_offset = offset_bytes;
            self.dirty_size = data_bytes.len;
        } else {
            const cur_end = self.dirty_offset + self.dirty_size;
            const new_start = @min(self.dirty_offset, offset_bytes);
            const new_end = @max(cur_end, end);
            self.dirty_offset = new_start;
            self.dirty_size = new_end - new_start;
        }
        self.bumpRevision();
    }

    /// Returns true if CPU data has changed since the last recorded GPU upload.
    pub fn needsGpuUpload(self: *const ShaderBuffer) bool {
        return self.gpu_uploaded_revision != self.revision;
    }

    /// Returns the CPU staging bytes slice.
    pub fn bytes(self: *const ShaderBuffer) []const u8 {
        return self.data.items;
    }

    fn bumpRevision(self: *ShaderBuffer) void {
        self.revision +%= 1;
        if (self.revision == 0) self.revision = 1;
    }
};

const BufferSlot = struct {
    generation: u32 = 1,
    alive: bool = false,
    buffer: ?ShaderBuffer = null,
};

/// Registry owning `ShaderBuffer` instances behind generational handles, with pool reuse and readback tracking.
pub const ShaderBufferRegistry = struct {
    allocator: std.mem.Allocator,
    slots: std.ArrayList(BufferSlot) = .empty,

    /// Creates an empty buffer registry.
    pub fn init(allocator: std.mem.Allocator) ShaderBufferRegistry {
        return .{ .allocator = allocator };
    }

    /// Frees all buffer storage and registry slots.
    pub fn deinit(self: *ShaderBufferRegistry) void {
        for (self.slots.items) |*s| {
            if (s.buffer) |*b| b.deinit();
        }
        self.slots.deinit(self.allocator);
    }

    /// Adds a read-only storage buffer initialized from `items`.
    pub fn add(self: *ShaderBufferRegistry, comptime T: type, items: []const T) !ShaderBufferHandle {
        return self.addWithUsage(T, items, .read_only);
    }

    /// Adds a storage buffer with explicit `usage` initialized from `items`, reusing a pooled slot if available.
    pub fn addWithUsage(self: *ShaderBufferRegistry, comptime T: type, items: []const T, usage: ShaderBufferUsage) !ShaderBufferHandle {
        try validateWgslStorageLayout(T);
        const needed_bytes = std.mem.sliceAsBytes(items).len;
        const handle = try self.allocateFromPool(needed_bytes, usage);
        const slot = &self.slots.items[handle.index];
        try slot.buffer.?.setSlice(T, items);
        // `allocateFromPool` sets revision = 1 and `setSlice` bumps it; normalize initial revision to 1.
        slot.buffer.?.revision = 1;
        return handle;
    }

    /// Acquires a buffer slot from the internal pool (reusing an inactive slot with sufficient capacity
    /// when available) with `min_capacity_bytes` reserved and `usage` configured.
    pub fn allocateFromPool(self: *ShaderBufferRegistry, min_capacity_bytes: usize, usage: ShaderBufferUsage) !ShaderBufferHandle {
        var fallback_idx: ?usize = null;
        for (self.slots.items, 0..) |*s, i| {
            if (!s.alive) {
                if (s.buffer) |*b| {
                    if (b.capacity_bytes >= min_capacity_bytes) {
                        b.resetRetainingCapacity(usage);
                        s.alive = true;
                        return .{ .index = @intCast(i), .generation = s.generation };
                    }
                }
                if (fallback_idx == null) fallback_idx = i;
            }
        }
        if (fallback_idx) |i| {
            const s = &self.slots.items[i];
            if (s.buffer == null) {
                s.buffer = ShaderBuffer.init(self.allocator);
            }
            var b = &s.buffer.?;
            b.resetRetainingCapacity(usage);
            if (min_capacity_bytes > 0) {
                try b.data.ensureTotalCapacity(self.allocator, min_capacity_bytes);
                b.capacity_bytes = @max(b.capacity_bytes, b.data.capacity);
            }
            s.alive = true;
            return .{ .index = @intCast(i), .generation = s.generation };
        }
        var buf = ShaderBuffer.init(self.allocator);
        errdefer buf.deinit();
        buf.usage = usage;
        if (min_capacity_bytes > 0) {
            try buf.data.ensureTotalCapacity(self.allocator, min_capacity_bytes);
            buf.capacity_bytes = buf.data.capacity;
        }
        const idx: u32 = @intCast(self.slots.items.len);
        try self.slots.append(self.allocator, .{ .generation = 1, .alive = true, .buffer = buf });
        return .{ .index = idx, .generation = 1 };
    }

    /// Returns a read-only pointer to a live `ShaderBuffer`, or `null` if the handle is stale.
    pub fn get(self: *const ShaderBufferRegistry, handle: ShaderBufferHandle) ?*const ShaderBuffer {
        if (handle.index >= self.slots.items.len) return null;
        const s = &self.slots.items[handle.index];
        if (!s.alive or s.generation != handle.generation) return null;
        return &(s.buffer orelse return null);
    }

    /// Replaces the entire buffer contents with `items` and bumps revision.
    pub fn update(self: *ShaderBufferRegistry, handle: ShaderBufferHandle, comptime T: type, items: []const T) !bool {
        if (handle.index >= self.slots.items.len) return false;
        const s = &self.slots.items[handle.index];
        if (!s.alive or s.generation != handle.generation) return false;
        try s.buffer.?.setSlice(T, items);
        return true;
    }

    /// Updates a byte sub-range `[offset_bytes .. offset_bytes + data_bytes.len)` of a live buffer.
    pub fn updateRange(self: *ShaderBufferRegistry, handle: ShaderBufferHandle, offset_bytes: usize, data_bytes: []const u8) !bool {
        if (handle.index >= self.slots.items.len) return false;
        const s = &self.slots.items[handle.index];
        if (!s.alive or s.generation != handle.generation) return false;
        try s.buffer.?.updateRange(offset_bytes, data_bytes);
        return true;
    }

    /// Records that the backend has uploaded `revision` to the GPU, clearing the dirty range
    /// if `revision` matches the current CPU revision.
    pub fn markGpuUploaded(self: *ShaderBufferRegistry, handle: ShaderBufferHandle, revision: u32) bool {
        if (handle.index >= self.slots.items.len) return false;
        const s = &self.slots.items[handle.index];
        if (!s.alive or s.generation != handle.generation) return false;
        var b = &(s.buffer orelse return false);
        b.gpu_uploaded_revision = revision;
        if (b.revision == revision) {
            b.dirty_offset = 0;
            b.dirty_size = 0;
        }
        return true;
    }

    /// Marks a buffer as awaiting GPU-to-CPU readback. Fails with `error.BufferNotReadable`
    /// if the buffer was created with `.read_only` usage.
    pub fn requestReadback(self: *ShaderBufferRegistry, handle: ShaderBufferHandle) !bool {
        if (handle.index >= self.slots.items.len) return false;
        const s = &self.slots.items[handle.index];
        if (!s.alive or s.generation != handle.generation) return false;
        var b = &(s.buffer orelse return false);
        if (b.usage == .read_only) return error.BufferNotReadable;
        b.readback_requested = true;
        b.readback_ready = false;
        b.readback_bytes.clearRetainingCapacity();
        return true;
    }

    /// Stores completed GPU readback bytes on the buffer and marks `readback_ready`.
    pub fn completeReadback(self: *ShaderBufferRegistry, handle: ShaderBufferHandle, bytes: []const u8) !bool {
        if (handle.index >= self.slots.items.len) return false;
        const s = &self.slots.items[handle.index];
        if (!s.alive or s.generation != handle.generation) return false;
        var b = &(s.buffer orelse return false);
        b.readback_bytes.clearRetainingCapacity();
        try b.readback_bytes.appendSlice(self.allocator, bytes);
        b.readback_requested = false;
        b.readback_ready = true;
        return true;
    }

    /// Transfers ownership of completed readback bytes to the caller (allocated with `allocator`),
    /// returning `null` if no readback is ready or the handle is stale.
    pub fn takeReadback(self: *ShaderBufferRegistry, handle: ShaderBufferHandle, allocator: std.mem.Allocator) !?[]u8 {
        if (handle.index >= self.slots.items.len) return null;
        const s = &self.slots.items[handle.index];
        if (!s.alive or s.generation != handle.generation) return null;
        var b = &(s.buffer orelse return null);
        if (!b.readback_ready) return null;
        const out = try allocator.dupe(u8, b.readback_bytes.items);
        b.readback_bytes.clearRetainingCapacity();
        b.readback_ready = false;
        return out;
    }

    /// Retires a buffer handle and returns its backing memory to the internal pool for reuse.
    pub fn remove(self: *ShaderBufferRegistry, handle: ShaderBufferHandle) bool {
        if (handle.index >= self.slots.items.len) return false;
        const s = &self.slots.items[handle.index];
        if (!s.alive or s.generation != handle.generation) return false;
        if (s.buffer) |*b| b.resetRetainingCapacity(.read_only);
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

test "validateWgslStorageLayout accepts extern structs and rejects non-extern Zig structs" {
    const GoodExtern = extern struct {
        pos: [4]f32,
        scale: f32,
        flags: u32,
        _pad0: f32 = 0,
        _pad1: f32 = 0,
    };
    const BadAuto = struct {
        a: f32,
        b: u32,
    };
    const BadByteField = extern struct {
        flag: u8,
        pad: [3]u8,
    };
    try validateWgslStorageLayout(GoodExtern);
    try std.testing.expect(inspectWgslStorageLayout(GoodExtern).valid);
    try std.testing.expectError(error.NonExternWgslStruct, validateWgslStorageLayout(BadAuto));
    try std.testing.expectError(error.UnsupportedWgslFieldType, validateWgslStorageLayout(BadByteField));
}

test "validateWgslStorageLayout enforces WGSL std430 vec2/vec3/vec4 alignment and stride rules" {
    const vec3_info = inspectWgslStorageLayout(@Vector(3, f32));
    try std.testing.expect(vec3_info.valid);
    try std.testing.expectEqual(@as(usize, 12), vec3_info.size_bytes);
    try std.testing.expectEqual(@as(usize, 16), vec3_info.alignment_bytes);
    try std.testing.expectEqual(@as(usize, 16), vec3_info.stride_bytes);
    // Zig's own @sizeOf(@Vector(3, f32)) is 16 bytes, whereas WGSL vec3 size is 12 bytes with 16-byte alignment/stride.
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(@Vector(3, f32)));

    const vec2_info = inspectWgslStorageLayout(@Vector(2, f32));
    try std.testing.expect(vec2_info.valid);
    try std.testing.expectEqual(@as(usize, 8), vec2_info.size_bytes);
    try std.testing.expectEqual(@as(usize, 8), vec2_info.alignment_bytes);
    try std.testing.expectEqual(@as(usize, 8), vec2_info.stride_bytes);

    const vec4_info = inspectWgslStorageLayout(@Vector(4, f32));
    try std.testing.expect(vec4_info.valid);
    try std.testing.expectEqual(@as(usize, 16), vec4_info.size_bytes);
    try std.testing.expectEqual(@as(usize, 16), vec4_info.alignment_bytes);
    try std.testing.expectEqual(@as(usize, 16), vec4_info.stride_bytes);

    // Array of vec3<f32> has stride 16 in both WGSL and Zig.
    try validateWgslStorageLayout([2]@Vector(3, f32));
    const arr_info = inspectWgslStorageLayout([2]@Vector(3, f32));
    try std.testing.expect(arr_info.valid);
    try std.testing.expectEqual(@as(usize, 32), arr_info.size_bytes);
    try std.testing.expectEqual(@as(usize, 16), arr_info.alignment_bytes);
    try std.testing.expectEqual(@as(usize, 32), arr_info.stride_bytes);

    // Unsupported vector length (e.g. 5) is rejected.
    try std.testing.expectError(error.UnsupportedWgslFieldType, validateWgslStorageLayout(@Vector(5, f32)));
}

test "ShaderBufferRegistry partial updates and GPU sync revision tracking" {
    var reg = ShaderBufferRegistry.init(std.testing.allocator);
    defer reg.deinit();

    const h = try reg.add(u32, &.{ 10, 20, 30, 40 });
    const buf0 = reg.get(h).?;
    try std.testing.expect(buf0.needsGpuUpload());
    try std.testing.expectEqual(@as(usize, 0), buf0.dirty_offset);
    try std.testing.expectEqual(@as(usize, 16), buf0.dirty_size);

    try std.testing.expect(reg.markGpuUploaded(h, buf0.revision));
    const buf1 = reg.get(h).?;
    try std.testing.expect(!buf1.needsGpuUpload());
    try std.testing.expectEqual(@as(usize, 0), buf1.dirty_size);

    const patch = [_]u32{99};
    try std.testing.expect(try reg.updateRange(h, 8, std.mem.sliceAsBytes(&patch)));
    const buf2 = reg.get(h).?;
    try std.testing.expect(buf2.needsGpuUpload());
    try std.testing.expectEqual(@as(usize, 8), buf2.dirty_offset);
    try std.testing.expectEqual(@as(usize, 4), buf2.dirty_size);
    const words = std.mem.bytesAsSlice(u32, buf2.bytes());
    try std.testing.expectEqual(@as(u32, 99), words[2]);

    try std.testing.expectError(error.OutOfBounds, reg.updateRange(h, 16, std.mem.sliceAsBytes(&patch)));
}

test "ShaderBufferRegistry readback lifecycle and pool capacity retention" {
    var reg = ShaderBufferRegistry.init(std.testing.allocator);
    defer reg.deinit();

    const ro = try reg.addWithUsage(u32, &.{ 1, 2 }, .read_only);
    try std.testing.expectError(error.BufferNotReadable, reg.requestReadback(ro));

    const rw = try reg.addWithUsage(u32, &.{ 1, 2, 3, 4 }, .readback);
    try std.testing.expect(try reg.requestReadback(rw));
    try std.testing.expect(reg.get(rw).?.readback_requested);

    const gpu_result = [_]u32{ 5, 6, 7, 8 };
    try std.testing.expect(try reg.completeReadback(rw, std.mem.sliceAsBytes(&gpu_result)));
    try std.testing.expect(reg.get(rw).?.readback_ready);

    const taken = (try reg.takeReadback(rw, std.testing.allocator)).?;
    defer std.testing.allocator.free(taken);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&gpu_result), taken);
    try std.testing.expect(!reg.get(rw).?.readback_ready);

    // Pool reuse retains capacity.
    const cap_before = reg.get(rw).?.capacity_bytes;
    try std.testing.expect(reg.remove(rw));
    const pooled = try reg.allocateFromPool(16, .read_write);
    try std.testing.expectEqual(rw.index, pooled.index);
    try std.testing.expect(pooled.generation != rw.generation);
    try std.testing.expect(reg.get(pooled).?.capacity_bytes >= cap_before);
}
