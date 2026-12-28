//! Public render phases for external geometry (`src/renderer/prism/core/draw_phase.zig`).
//!
//! A draw provider queues `DrawItem`s for one view. The renderer sorts them, records them into the live
//! HDR scene with the scene depth, and removes redundant state changes. Transparent items are drawn back
//! to front by camera depth; opaque items are grouped by pipeline and bind groups. Adjacent non-indexed
//! draws that share all state and use contiguous instance ranges are merged into one draw.
//!
//! Transparent plugin items share the renderer's camera depth with transparent meshes, so a particle
//! between two glass meshes draws between them in both camera directions. Plugin items write no motion vectors.

const std = @import("std");
const graphics = @import("graphics");

const gpu = graphics.gpu;

/// Where a provider's items are recorded in the frame.
pub const RenderPhase = enum(u8) {
    /// Right after the renderer's lit meshes, writing depth. Later effects (fog, depth of field) see it.
    opaque_geometry,
    /// Interleaved with the renderer's transparent meshes by camera depth, before temporal effects and bloom.
    /// Depth is tested and never written.
    transparent,
};

/// Bind group of one draw.
pub const BindGroupRef = struct {
    index: u32,
    group: gpu.BindGroupHandle,
};

/// Vertex or instance buffer of one draw.
pub const VertexBufferRef = struct {
    slot: u32,
    buffer: gpu.BufferHandle,
    offset: u64 = 0,
    size: u64,
};

/// Index buffer of an indexed draw.
pub const IndexBufferRef = struct {
    buffer: gpu.BufferHandle,
    format: gpu.IndexFormat,
    offset: u64 = 0,
    size: u64,
};

/// How one item is drawn. Indirect arguments follow the layout of the matching WebGPU indirect draw.
pub const DrawCall = union(enum) {
    vertices: struct { vertex_count: u32, instance_count: u32 = 1, first_vertex: u32 = 0, first_instance: u32 = 0 },
    indexed: struct { index_count: u32, instance_count: u32 = 1, first_index: u32 = 0, base_vertex: i32 = 0, first_instance: u32 = 0 },
    indirect: struct { buffer: gpu.BufferHandle, offset: u64 = 0 },
    indexed_indirect: struct { buffer: gpu.BufferHandle, offset: u64 = 0 },
};

/// One draw submitted by a provider. The collector copies the slices.
pub const DrawItem = struct {
    pipeline: gpu.RenderPipelineHandle,
    bind_groups: []const BindGroupRef = &.{},
    vertex_buffers: []const VertexBufferRef = &.{},
    index_buffer: ?IndexBufferRef = null,
    draw: DrawCall,
    /// World-space anchor used to sort transparent items.
    position: [3]f32 = .{ 0, 0, 0 },
    /// Breaks depth ties: a larger bias is drawn later.
    sort_bias: f32 = 0,
};

/// Camera-forward depth of `position`. Larger values are farther along `forward`.
pub fn cameraDepth(position: [3]f32, camera: [3]f32, forward: [3]f32) f32 {
    var depth: f32 = 0;
    for (0..3) |axis| depth += (position[axis] - camera[axis]) * forward[axis];
    if (!std.math.isFinite(depth)) depth = 0;
    return depth;
}

/// One step of a back-to-front merge of renderer depths and plugin depths.
pub const TransparentStep = union(enum) {
    engine: usize,
    plugin: usize,
};

/// Merges two back-to-front depth lists. `engine` and `plugin` are camera-forward depths, far items first.
/// A farther plugin is drawn before the engine mesh. Equal depths keep the engine mesh first.
/// The caller owns the returned slice.
pub fn mergeTransparent(allocator: std.mem.Allocator, engine: []const f32, plugin: []const f32) ![]TransparentStep {
    var out: std.ArrayList(TransparentStep) = .empty;
    errdefer out.deinit(allocator);
    var engine_i: usize = 0;
    var plugin_i: usize = 0;
    while (engine_i < engine.len or plugin_i < plugin.len) {
        const take_plugin = plugin_i < plugin.len and (engine_i == engine.len or plugin[plugin_i] > engine[engine_i]);
        if (take_plugin) {
            try out.append(allocator, .{ .plugin = plugin_i });
            plugin_i += 1;
        } else {
            try out.append(allocator, .{ .engine = engine_i });
            engine_i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Counts of one recorded phase.
pub const PhaseStats = struct {
    items: usize = 0,
    draws: usize = 0,
    pipeline_binds: usize = 0,
};

/// Sort key of one item. The index breaks ties, so the order is stable.
const Key = struct {
    rank: u64,
    index: u32,

    fn lessThan(_: void, a: Key, b: Key) bool {
        return if (a.rank != b.rank) a.rank < b.rank else a.index < b.index;
    }
};

/// Per-view list of queued items. Keeps its capacity between frames.
pub const DrawCollector = struct {
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(DrawItem) = .empty,
    /// Result of `sort`: every item once. Empty while the items are unsorted.
    order: std.ArrayList(Key) = .empty,

    /// Creates an empty collector.
    pub fn init(allocator: std.mem.Allocator) DrawCollector {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    /// Releases all storage.
    pub fn deinit(self: *DrawCollector) void {
        self.arena.deinit();
    }

    /// Drops the items of the previous view.
    pub fn reset(self: *DrawCollector) void {
        _ = self.arena.reset(.retain_capacity);
        self.items = .empty;
        self.order = .empty;
    }

    /// Number of queued items.
    pub fn count(self: *const DrawCollector) usize {
        return self.items.items.len;
    }

    /// Discards everything queued after the first `len` items, for a provider that failed midway.
    pub fn truncate(self: *DrawCollector, len: usize) void {
        self.items.shrinkRetainingCapacity(len);
        self.order.clearRetainingCapacity();
    }

    /// Queues one item. An item that could not be recorded is refused here, where only its provider fails and not the
    /// frame. Errors: `InvalidDrawItem` for a missing pipeline, buffer or index buffer, `Unaligned` or `OutOfBounds` for
    /// a bad indirect offset, `OutOfMemory`.
    pub fn add(self: *DrawCollector, item: DrawItem) !void {
        try validate(item);
        const allocator = self.arena.allocator();
        var owned = item;
        owned.bind_groups = try allocator.dupe(BindGroupRef, item.bind_groups);
        owned.vertex_buffers = try allocator.dupe(VertexBufferRef, item.vertex_buffers);
        self.order.clearRetainingCapacity();
        try self.order.ensureTotalCapacity(allocator, self.items.items.len + 1);
        try self.items.append(allocator, owned);
    }

    fn validate(item: DrawItem) !void {
        if (item.pipeline.eql(.none)) return error.InvalidDrawItem;
        for (item.bind_groups) |ref| if (ref.group.eql(.none)) return error.InvalidDrawItem;
        for (item.vertex_buffers) |ref| if (ref.buffer.eql(.none)) return error.InvalidDrawItem;
        switch (item.draw) {
            .indexed, .indexed_indirect => if (item.index_buffer == null) return error.InvalidDrawItem,
            .vertices, .indirect => {},
        }
        if (item.index_buffer) |ib| if (ib.buffer.eql(.none)) return error.InvalidDrawItem;
        switch (item.draw) {
            .indirect => |call| try validateIndirect(call.buffer, call.offset),
            .indexed_indirect => |call| try validateIndirect(call.buffer, call.offset),
            .vertices, .indexed => {},
        }
    }

    fn validateIndirect(buffer: gpu.BufferHandle, offset: u64) !void {
        if (buffer.eql(.none)) return error.InvalidDrawItem;
        if (offset % 4 != 0) return error.Unaligned;
        if (offset > std.math.maxInt(u64) - gpu.draw_indexed_indirect_args_size) return error.OutOfBounds;
    }

    /// Orders the items of `phase` for a camera at `position` looking along the unit vector `forward`. Items queued
    /// afterwards undo the order.
    pub fn sort(self: *DrawCollector, phase: RenderPhase, position: [3]f32, forward: [3]f32) void {
        // `add` reserved the capacity. Only keys move, because items are large.
        self.order.clearRetainingCapacity();
        for (self.items.items, 0..) |item, index| self.order.appendAssumeCapacity(.{
            .rank = switch (phase) {
                .transparent => transparentRank(item, position, forward),
                .opaque_geometry => opaqueRank(item),
            },
            .index = @intCast(index),
        });
        std.mem.sortUnstable(Key, self.order.items, {}, Key.lessThan);
    }

    /// Far items first, then smaller biases first.
    fn transparentRank(item: DrawItem, position: [3]f32, forward: [3]f32) u64 {
        const depth = cameraDepth(item.position, position, forward);
        return @as(u64, orderedBits(-depth)) << 32 | orderedBits(item.sort_bias);
    }

    /// Groups equal pipelines, then equal first bind groups.
    fn opaqueRank(item: DrawItem) u64 {
        const group = if (item.bind_groups.len > 0) item.bind_groups[0].group.index else 0;
        return @as(u64, item.pipeline.index) << 32 | group;
    }

    /// Maps a float to an integer that sorts the same way.
    fn orderedBits(value: f32) u32 {
        // Both zeros are equal.
        const bits: u32 = if (value == 0) 0 else @bitCast(value);
        return if (bits >> 31 == 1) ~bits else bits | 0x8000_0000;
    }

    fn at(self: *const DrawCollector, index: usize) DrawItem {
        return self.items.items[if (self.order.items.len == 0) index else self.order.items[index].index];
    }

    /// Camera-forward depth of the sorted item at `index`. Larger values are farther from the camera.
    pub fn sortedDepth(self: *const DrawCollector, index: usize, position: [3]f32, forward: [3]f32) f32 {
        return cameraDepth(self.at(index).position, position, forward);
    }

    /// Records the sorted items into the render pass that is open on `recorder`.
    pub fn record(self: *const DrawCollector, recorder: *gpu.CommandRecorder) !PhaseStats {
        return self.recordRange(recorder, 0, self.items.items.len);
    }

    /// Records sorted items in `[start, end)`. The render pass must already be open.
    pub fn recordRange(self: *const DrawCollector, recorder: *gpu.CommandRecorder, start: usize, end: usize) !PhaseStats {
        const last = @min(end, self.items.items.len);
        var stats: PhaseStats = .{ .items = last -| start };
        var previous: ?DrawItem = null;
        var index: usize = start;
        while (index < last) {
            const item = self.at(index);
            index += 1;
            const same_pipeline = previous != null and previous.?.pipeline.eql(item.pipeline);
            if (!same_pipeline) {
                try recorder.setRenderPipeline(item.pipeline);
                stats.pipeline_binds += 1;
            }
            // A pipeline change may bring another layout, so bindings are set again after it.
            if (!same_pipeline or !sameSlice(BindGroupRef, previous.?.bind_groups, item.bind_groups)) {
                for (item.bind_groups) |ref| try recorder.setBindGroup(ref.index, ref.group, &.{});
            }
            if (!same_pipeline or !sameSlice(VertexBufferRef, previous.?.vertex_buffers, item.vertex_buffers)) {
                for (item.vertex_buffers) |ref| try recorder.setVertexBuffer(ref.slot, ref.buffer, ref.offset, ref.size);
            }
            if (item.index_buffer) |ib| try recorder.setIndexBuffer(ib.buffer, ib.format, ib.offset, ib.size);
            switch (item.draw) {
                .vertices => |first| {
                    var call = first;
                    while (index < last) : (index += 1) {
                        const next = self.at(index);
                        if (next.draw != .vertices or !sameState(item, next)) break;
                        const other = next.draw.vertices;
                        if (other.vertex_count != call.vertex_count or other.first_vertex != call.first_vertex) break;
                        if (other.first_instance != call.first_instance + call.instance_count) break;
                        call.instance_count += other.instance_count;
                    }
                    try recorder.draw(call.vertex_count, call.instance_count, call.first_vertex, call.first_instance);
                },
                .indexed => |call| try recorder.drawIndexed(call.index_count, call.instance_count, call.first_index, call.base_vertex, call.first_instance),
                .indirect => |call| try recorder.drawIndirect(call.buffer, call.offset),
                .indexed_indirect => |call| try recorder.drawIndexedIndirect(call.buffer, call.offset),
            }
            stats.draws += 1;
            previous = item;
        }
        return stats;
    }

    fn sameState(a: DrawItem, b: DrawItem) bool {
        return a.pipeline.eql(b.pipeline) and a.index_buffer == null and b.index_buffer == null and
            sameSlice(BindGroupRef, a.bind_groups, b.bind_groups) and
            sameSlice(VertexBufferRef, a.vertex_buffers, b.vertex_buffers);
    }

    fn sameSlice(comptime T: type, a: []const T, b: []const T) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            if (!std.meta.eql(x, y)) return false;
        }
        return true;
    }
};
