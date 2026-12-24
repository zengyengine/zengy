//! Public render phases for external geometry (`src/renderer/prism/core/draw_phase.zig`).
//!
//! A draw provider queues `DrawItem`s for one view. The renderer sorts them, records them into the live
//! HDR scene with the scene depth, and removes redundant state changes. Transparent items are drawn back
//! to front by camera depth; opaque items are grouped by pipeline and bind groups. Adjacent non-indexed
//! draws that share all state and use contiguous instance ranges are merged into one draw.
//!
//! Limits: plugin items are sorted among themselves, not against the renderer's own transparent meshes,
//! and they write no motion vectors.

const std = @import("std");
const graphics = @import("graphics");

const gpu = graphics.gpu;

/// Where a provider's items are recorded in the frame.
pub const RenderPhase = enum(u8) {
    /// Right after the renderer's lit meshes, writing depth. Later effects (fog, depth of field) see it.
    opaque_geometry,
    /// After temporal effects and before bloom. Depth is tested and never written.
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

/// Counts of one recorded phase.
pub const PhaseStats = struct {
    items: usize = 0,
    draws: usize = 0,
    pipeline_binds: usize = 0,
};

const Queued = struct {
    item: DrawItem,
    depth: f32 = 0,
    sequence: u32,
};

/// Per-view list of queued items. Keeps its capacity between frames.
pub const DrawCollector = struct {
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(Queued) = .empty,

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
    }

    /// Number of queued items.
    pub fn count(self: *const DrawCollector) usize {
        return self.items.items.len;
    }

    /// Discards everything queued after the first `len` items, for a provider that failed midway.
    pub fn truncate(self: *DrawCollector, len: usize) void {
        self.items.shrinkRetainingCapacity(len);
    }

    /// Queues one item. Errors: `OutOfMemory`.
    pub fn add(self: *DrawCollector, item: DrawItem) !void {
        const allocator = self.arena.allocator();
        var owned = item;
        owned.bind_groups = try allocator.dupe(BindGroupRef, item.bind_groups);
        owned.vertex_buffers = try allocator.dupe(VertexBufferRef, item.vertex_buffers);
        try self.items.append(allocator, .{ .item = owned, .sequence = @intCast(self.items.items.len) });
    }

    /// Orders the items of `phase` for a camera at `position` looking along the unit vector `forward`.
    pub fn sort(self: *DrawCollector, phase: RenderPhase, position: [3]f32, forward: [3]f32) void {
        for (self.items.items) |*queued| {
            var depth: f32 = 0;
            for (0..3) |axis| depth += (queued.item.position[axis] - position[axis]) * forward[axis];
            queued.depth = if (std.math.isFinite(depth)) depth else 0;
        }
        std.mem.sort(Queued, self.items.items, phase, lessThan);
    }

    fn lessThan(phase: RenderPhase, a: Queued, b: Queued) bool {
        switch (phase) {
            .transparent => {
                if (a.depth != b.depth) return a.depth > b.depth;
                if (a.item.sort_bias != b.item.sort_bias) return a.item.sort_bias < b.item.sort_bias;
            },
            .opaque_geometry => {
                const pa = a.item.pipeline;
                const pb = b.item.pipeline;
                if (pa.index != pb.index) return pa.index < pb.index;
                const ga = if (a.item.bind_groups.len > 0) a.item.bind_groups[0].group.index else 0;
                const gb = if (b.item.bind_groups.len > 0) b.item.bind_groups[0].group.index else 0;
                if (ga != gb) return ga < gb;
            },
        }
        return a.sequence < b.sequence;
    }

    /// Records the sorted items into the render pass that is open on `recorder`.
    pub fn record(self: *const DrawCollector, recorder: *gpu.CommandRecorder) !PhaseStats {
        var stats: PhaseStats = .{ .items = self.items.items.len };
        var previous: ?DrawItem = null;
        var index: usize = 0;
        while (index < self.items.items.len) {
            const item = self.items.items[index].item;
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
                    while (index < self.items.items.len) : (index += 1) {
                        const next = self.items.items[index].item;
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
