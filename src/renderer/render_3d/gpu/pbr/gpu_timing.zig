//! GPU pass timing through timestamp queries (when the adapter supports them).
//!
//! Passes are timed by post-processing the recorded command list: every labelled render/compute pass gets
//! `begin`/`end` timestamp slots, so pass code stays free of profiling calls. Labels the engine does not know,
//! such as those of plugin passes, are reported under their own label as `external`. Results are read back
//! asynchronously with a three-slot ring and arrive two or three frames late; nothing here blocks the frame.
const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");

const gpu = graphics.gpu;

/// Pass groups reported to the profiler. A consumer maps them by name onto its own category enum.
pub const Category = enum { shadow, ssao, volumetric, forward_plus, bloom, postfx, taa, motion_blur, depth_of_field, screen_transport, external };

/// CPU-side submission counts for a completed PBR lit pass.
pub const SubmissionStats = struct {
    /// Objects queued for the visible lit pass.
    visible_objects: u32 = 0,
    /// Indexed draw calls recorded by the lit pass.
    recorded_draw_calls: u32 = 0,
    /// Triangles submitted by the lit pass, counting every instance.
    submitted_triangles: u64 = 0,
    /// Compatible opaque groups recorded with instancing.
    instanced_batches: u32 = 0,
    /// Objects submitted across instanced groups.
    instanced_objects: u32 = 0,
    /// Capacity of the reusable instance-transform storage buffer.
    instance_buffer_bytes: u64 = 0,
    /// Bytes written to the instance buffer for this submission. Zero when the previous upload was reused.
    instance_bytes_transmitted: u64 = 0,
    /// Culling mode the recorder actually used. `0` is CPU fallback. See `culling_contracts.CullingExecutionMode`.
    culling_execution_mode: u8 = 0,
    /// Why the effective mode is CPU fallback. `1` is feature disabled. See `culling_contracts.FallbackReason`.
    culling_fallback_reason: u8 = 1,
    /// Camera view key of this submission. Zero when the frame has no camera key.
    camera_key: u64 = 0,
};

/// Receives one completed frame of GPU timings. `frame_ns` is the wall-clock frame interval.
pub const Sink = struct {
    ctx: *anyopaque,
    begin_frame: *const fn (ctx: *anyopaque) void,
    record: *const fn (ctx: *anyopaque, name: []const u8, category: Category, duration_ns: u64) void,
    end_frame: *const fn (ctx: *anyopaque, frame_ns: u64) void,
    submission: ?*const fn (ctx: *anyopaque, stats: SubmissionStats) void = null,
    /// Receives every timed pass by its own label, between `begin_frame` and `end_frame`. `offset_ns` is the start
    /// relative to the first timed pass of the same GPU frame. `label` is borrowed for the call.
    pass: ?*const fn (ctx: *anyopaque, label: []const u8, category: Category, offset_ns: u64, duration_ns: u64) void = null,
};

const Span = struct { name: []const u8, category: Category };

/// Copy of a pass label. The recorded label may be gone when the results arrive, for example after a plugin unload.
const Label = struct {
    bytes: [48]u8 = undefined,
    len: u8 = 0,

    fn init(text: []const u8) Label {
        var self: Label = .{};
        const n = engine.profiling.utf8Prefix(text, self.bytes.len);
        @memcpy(self.bytes[0..n], text[0..n]);
        self.len = @intCast(n);
        return self;
    }

    fn slice(self: *const Label) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Maps a pass label to the profiler entry it is summed into.
fn classify(label: []const u8) ?Span {
    const table = [_]struct { prefix: []const u8, span: Span }{
        .{ .prefix = "shadow", .span = .{ .name = "Shadow", .category = .shadow } },
        .{ .prefix = "local shadow", .span = .{ .name = "Shadow", .category = .shadow } },
        .{ .prefix = "depth prepass", .span = .{ .name = "SSAO", .category = .ssao } },
        .{ .prefix = "ssao", .span = .{ .name = "SSAO", .category = .ssao } },
        .{ .prefix = "sky", .span = .{ .name = "Forward+", .category = .forward_plus } },
        .{ .prefix = "hdri sky", .span = .{ .name = "Forward+", .category = .forward_plus } },
        .{ .prefix = "pbr lit", .span = .{ .name = "Forward+", .category = .forward_plus } },
        .{ .prefix = "helios gpu gi", .span = .{ .name = "Helios GPU GI", .category = .forward_plus } },
        .{ .prefix = "hiz", .span = .{ .name = "Screen transport", .category = .screen_transport } },
        .{ .prefix = "screen transport", .span = .{ .name = "Screen transport", .category = .screen_transport } },
        .{ .prefix = "volumetric", .span = .{ .name = "Volumetric", .category = .volumetric } },
        .{ .prefix = "froxel", .span = .{ .name = "Volumetric", .category = .volumetric } },
        .{ .prefix = "taa", .span = .{ .name = "TAA", .category = .taa } },
        .{ .prefix = "motion blur", .span = .{ .name = "Motion Blur", .category = .motion_blur } },
        .{ .prefix = "depth of field", .span = .{ .name = "Depth of Field", .category = .depth_of_field } },
        .{ .prefix = "bloom", .span = .{ .name = "Bloom", .category = .bloom } },
        .{ .prefix = "exposure", .span = .{ .name = "AutoExposure", .category = .postfx } },
        .{ .prefix = "postfx", .span = .{ .name = "PostFX", .category = .postfx } },
    };
    for (table) |entry| if (std.mem.startsWith(u8, label, entry.prefix)) return entry.span;
    return null;
}

const slot_count = 3;
const max_spans = 64;
const query_bytes = max_spans * 2 * 8;

const Slot = struct {
    set: gpu.QuerySetHandle,
    resolve: gpu.BufferHandle,
    staging: gpu.BufferHandle,
    labels: [max_spans]Label = undefined,
    count: u32 = 0,
    frame_ns: u64 = 0,
    state: enum { idle, submitted, reading } = .idle,
    ticket: gpu.ReadbackHandle = undefined,
};

pub const Timing = struct {
    device: gpu.GpuDevice,
    slots: [slot_count]Slot,
    period_ns: f64,
    /// Slot being recorded this frame.
    current: ?usize = null,
    last_recorded: ?usize = null,
    dropped_spans: u64 = 0,

    /// Returns null when the adapter has no timestamp queries (the profiler then simply shows no GPU passes).
    pub fn init(device: gpu.GpuDevice) ?Timing {
        const caps = device.capabilities();
        if (!caps.features.timestamp_query or !std.math.isFinite(caps.timestamp_period_ns) or caps.timestamp_period_ns <= 0) return null;
        var self: Timing = .{ .device = device, .slots = undefined, .period_ns = caps.timestamp_period_ns };
        var made: usize = 0;
        while (made < slot_count) : (made += 1) {
            self.slots[made] = makeSlot(device) catch {
                self.destroySlots(made);
                return null;
            };
        }
        return self;
    }

    fn makeSlot(device: gpu.GpuDevice) !Slot {
        const set = try device.createQuerySet(.{ .label = "pbr timing", .count = max_spans * 2 });
        errdefer device.destroyQuerySet(set);
        const resolve = try device.createBuffer(.{ .label = "pbr timing resolve", .size = query_bytes, .usage = .{ .query_resolve = true, .copy_src = true } });
        errdefer device.destroyBuffer(resolve);
        const staging = try device.createBuffer(.{ .label = "pbr timing readback", .size = query_bytes, .usage = .{ .map_read = true, .copy_dst = true } });
        return .{ .set = set, .resolve = resolve, .staging = staging };
    }

    fn destroySlots(self: *Timing, count: usize) void {
        for (self.slots[0..count]) |slot| {
            if (slot.state == .reading) self.device.cancelReadback(slot.ticket);
            self.device.destroyQuerySet(slot.set);
            self.device.destroyBuffer(slot.resolve);
            self.device.destroyBuffer(slot.staging);
        }
    }

    pub fn deinit(self: *Timing) void {
        self.destroySlots(slot_count);
    }

    /// Start of a frame: collects finished readbacks and picks a free slot to record into.
    pub fn beginFrame(self: *Timing, sink: ?Sink, frame_ns: u64) void {
        self.current = null;
        self.last_recorded = null;
        for (&self.slots, 0..) |*slot, i| {
            switch (slot.state) {
                .idle => if (self.current == null) {
                    self.current = i;
                },
                .submitted => {
                    // The commands were submitted last frame, so the staging copy is queued behind them.
                    if (self.device.beginReadback(slot.staging, 0, slot.count * 2 * 8)) |ticket| {
                        slot.ticket = ticket;
                        slot.state = .reading;
                    } else |_| slot.state = .idle;
                },
                .reading => {
                    var raw: [query_bytes]u8 = undefined;
                    const bytes = raw[0 .. slot.count * 2 * 8];
                    const done = self.device.pollReadback(slot.ticket, bytes) catch {
                        self.device.cancelReadback(slot.ticket);
                        slot.state = .idle;
                        continue;
                    };
                    if (done) {
                        if (sink) |s| self.publish(slot, bytes, s, slot.frame_ns);
                        slot.state = .idle;
                        if (self.current == null) self.current = i;
                    }
                },
            }
        }
        if (sink == null) self.current = null;
        if (self.current) |index| self.slots[index].frame_ns = frame_ns;
    }

    pub fn abortRecorded(self: *Timing) void {
        if (self.last_recorded) |i| self.slots[i].state = .idle;
        self.last_recorded = null;
        self.current = null;
    }

    fn publish(self: *Timing, slot: *const Slot, bytes: []const u8, sink: Sink, frame_ns: u64) void {
        var names: [max_spans]Span = undefined;
        var totals: [max_spans]u64 = @splat(0);
        var distinct: usize = 0;
        var first: u64 = std.math.maxInt(u64);
        for (0..slot.count) |i| first = @min(first, std.mem.readInt(u64, bytes[i * 16 ..][0..8], .little));
        sink.begin_frame(sink.ctx);
        for (0..slot.count) |i| {
            const begin = std.mem.readInt(u64, bytes[i * 16 ..][0..8], .little);
            const end = std.mem.readInt(u64, bytes[i * 16 + 8 ..][0..8], .little);
            const ns = self.ticksToNs(begin, end) orelse continue;
            const label = slot.labels[i].slice();
            const span = classify(label) orelse Span{ .name = label, .category = .external };
            if (sink.pass) |report| report(sink.ctx, label, span.category, self.ticksToNs(first, begin) orelse 0, ns);
            var found: ?usize = null;
            for (names[0..distinct], 0..) |n, j| if (std.mem.eql(u8, n.name, span.name)) {
                found = j;
                break;
            };
            const index = found orelse blk: {
                names[distinct] = span;
                distinct += 1;
                break :blk distinct - 1;
            };
            totals[index] +|= ns;
        }
        for (names[0..distinct], totals[0..distinct]) |n, t| sink.record(sink.ctx, n.name, n.category, t);
        sink.end_frame(sink.ctx, frame_ns);
    }

    /// Duration between two raw timestamps, or null when the pair is not usable.
    fn ticksToNs(self: *const Timing, begin: u64, end: u64) ?u64 {
        if (end < begin) return null;
        const elapsed = @as(f64, @floatFromInt(end - begin)) * self.period_ns;
        if (!std.math.isFinite(elapsed) or elapsed < 0 or elapsed >= 18446744073709551616.0) return null;
        return @intFromFloat(elapsed);
    }

    /// End of the renderer's recording: stamps the passes recorded since `first_command` and queues the resolve.
    pub fn endFrame(self: *Timing, rec: *gpu.CommandRecorder, first_command: usize) !void {
        const index = self.current orelse return;
        // Resolve commands cannot be recorded inside an open pass (e.g. after an error mid-frame).
        if (rec.open_render_pass or rec.open_compute_pass) return;
        const slot = &self.slots[index];
        var count: u32 = 0;
        for (rec.commands.items[first_command..]) |*command| {
            const optional_label: ?[]const u8 = switch (command.*) {
                .begin_render_pass => |d| d.label,
                .begin_compute_pass => |d| d.label,
                else => continue,
            };
            const label = optional_label orelse continue;
            if (label.len == 0) continue;
            if (count >= max_spans) {
                self.dropped_spans +|= 1;
                continue;
            }
            const stamps: gpu.PassTimestamps = .{ .query_set = slot.set, .begin_index = count * 2, .end_index = count * 2 + 1 };
            switch (command.*) {
                .begin_render_pass => |*d| d.timestamps = stamps,
                .begin_compute_pass => |*d| d.timestamps = stamps,
                else => unreachable,
            }
            slot.labels[count] = .init(label);
            count += 1;
        }
        if (count == 0) return;
        try rec.resolveQuerySet(slot.set, 0, count * 2, slot.resolve, 0);
        try rec.copyBufferToBuffer(slot.resolve, 0, slot.staging, 0, count * 2 * 8);
        slot.count = count;
        slot.state = .submitted;
        self.last_recorded = index;
        self.current = null;
    }
};

test "pass labels map to profiler entries" {
    try std.testing.expectEqualStrings("Shadow", classify("shadow cascades").?.name);
    try std.testing.expectEqualStrings("Shadow", classify("local shadow atlas").?.name);
    try std.testing.expectEqualStrings("SSAO", classify("ssao blur").?.name);
    try std.testing.expectEqualStrings("Forward+", classify("pbr lit").?.name);
    try std.testing.expectEqualStrings("Screen transport", classify("hiz reduce").?.name);
    try std.testing.expectEqual(Category.screen_transport, classify("screen transport").?.category);
    try std.testing.expectEqualStrings("Volumetric", classify("froxel integrate").?.name);
    try std.testing.expectEqual(Category.taa, classify("taa resolve").?.category);
    try std.testing.expect(classify("clear") == null);
}
