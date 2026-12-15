//! Render extraction workloads (`benchmarks/render_extract.zig`), run by `zig build run-bench`.
//!
//! One `Instance` component per renderable, copied each frame by a `ComponentExtractor` into one published lane of
//! an `ExtractRegistry` (`prism.extract`, A07.1). Instance counts are 1,000 and 10,000. Before each frame, untimed,
//! the dirty instances get a new `x`. Instance `i` is dirty when `i % 100 < percent`, so the dirty share is exact for
//! both counts: 0%, 10% and 100%.
//!
//! Extraction is a full rebuild with no dirty-aware path, so the dirty share changes the emitted values, not the work.
//! The timed region is `ExtractRegistry.extractFrame` only; it is run `frame_rows / instances` times per sample, after
//! two untimed frames that grow both lane buffers. Every frame is checked outside the timed region: the lane must hold
//! one row per instance, sorted by entity GUID, and the order-independent sum of the row hashes must equal the sum
//! computed from the workload's own model of the values it wrote. The sample checksum is the sum over timed frames.

const std = @import("std");
const engine = @import("engine");
const prism = @import("prism");
const workload = @import("workload.zig");

const ExtractRegistry = prism.extract.ExtractRegistry;

/// Renderable source data. Only `x` changes between frames.
const Instance = struct { x: f32 = 0, y: f32 = 0, z: f32 = 0, scale: f32 = 1 };

/// Plain value published in the lane (see `prism.extract` rules: no pointers, slices or optionals).
const InstanceRow = struct { x: f32 = 0, y: f32 = 0, z: f32 = 0, scale: f32 = 1 };

fn extractInstance(source: *const Instance) InstanceRow {
    return .{ .x = source.x, .y = source.y, .z = source.z, .scale = source.scale };
}

const InstanceExtractor = prism.extract.ComponentExtractor(Instance, InstanceRow, extractInstance, .{});

const lane_name = "bench.render.instances";
/// Rows extracted per sample (instances times timed frames), so that both counts run for a similar time.
const frame_rows = 2_000_000;
/// Untimed frames before the timed ones. Each grows one of the two lane buffers.
const warmup_frames = 2;

const Config = struct { instances: usize, percent: usize, name: []const u8 };
const configs = [_]Config{
    .{ .instances = 1_000, .percent = 0, .name = "extract 1k instances, 0% dirty" },
    .{ .instances = 1_000, .percent = 10, .name = "extract 1k instances, 10% dirty" },
    .{ .instances = 1_000, .percent = 100, .name = "extract 1k instances, 100% dirty" },
    .{ .instances = 10_000, .percent = 0, .name = "extract 10k instances, 0% dirty" },
    .{ .instances = 10_000, .percent = 10, .name = "extract 10k instances, 10% dirty" },
    .{ .instances = 10_000, .percent = 100, .name = "extract 10k instances, 100% dirty" },
};

/// Nanoseconds per frame and the checksum of one sample.
const Sample = struct { ns_per_op: f64, checksum: u64 };

/// Instance `i` is rewritten every frame when this returns true.
fn isDirty(i: usize, percent: usize) bool {
    return i % 100 < percent;
}

/// Hash of one published row. Mixes the GUID and the four values bit for bit, so any changed value changes it.
fn rowWord(guid: engine.EntityGuid, value: InstanceRow) u64 {
    var h: u64 = @truncate(guid);
    inline for (.{ value.x, value.y, value.z, value.scale }) |field| {
        h = (h ^ @as(u64, @as(u32, @bitCast(field)))) *% 0x100000001b3;
        h ^= h >> 29;
    }
    return h;
}

/// Checks the published lane of one frame and returns the sum of its row hashes.
fn publishedFrameWord(registry: *const ExtractRegistry, instances: usize) !u64 {
    const lane = registry.lane(lane_name) orelse return error.MissingLane;
    const rows = lane.rows(InstanceRow) orelse return error.LaneTypeMismatch;
    if (rows.len != instances) return error.PublishedRowCount;
    var sum: u64 = 0;
    for (rows, 0..) |row, j| {
        if (j > 0 and rows[j - 1].entity_guid >= row.entity_guid) return error.RowsNotSorted;
        sum +%= rowWord(row.entity_guid, row.value);
    }
    return sum;
}

/// The sum that a correct frame publishes for `frame`, from the workload's own model of the written values.
fn expectedFrameWord(guids: []const engine.EntityGuid, percent: usize, frame: usize) u64 {
    var sum: u64 = 0;
    for (guids, 0..) |guid, i| {
        const x: f32 = if (isDirty(i, percent)) @floatFromInt(i + frame) else @floatFromInt(i);
        sum +%= rowWord(guid, .{ .x = x, .y = 0, .z = 0, .scale = 1 });
    }
    return sum;
}

/// Builds one world with `instances` renderables and one extractor, runs the frames, and returns the timed sample.
fn sampleRun(allocator: std.mem.Allocator, io: std.Io, instances: usize, percent: usize) !Sample {
    var world = engine.World.init(allocator, .{ .index = 5, .generation = 1 });
    defer world.deinit();
    var registry = ExtractRegistry.init(allocator);
    defer registry.deinit();
    try registry.register(InstanceExtractor.descriptor(lane_name, 0));

    const handles = try allocator.alloc(engine.EntityHandle, instances);
    defer allocator.free(handles);
    const guids = try allocator.alloc(engine.EntityGuid, instances);
    defer allocator.free(guids);
    for (handles, guids, 0..) |*handle, *guid, i| {
        handle.* = try world.spawn();
        try world.set(handle.*, Instance, .{ .x = @floatFromInt(i) });
        guid.* = world.getGuid(handle.*) orelse return error.MissingGuid;
    }

    const timed_frames = frame_rows / instances;
    var total_ns: f64 = 0;
    var checksum: u64 = 0;
    var expected: u64 = 0;
    for (0..warmup_frames + timed_frames) |index| {
        const frame = index + 1;
        for (handles, 0..) |handle, i| {
            if (!isDirty(i, percent)) continue;
            world.get(handle, Instance).?.x = @floatFromInt(i + frame);
        }

        const t0 = std.Io.Clock.now(.awake, io);
        _ = try registry.extractFrame(&world);
        const elapsed = workload.nsToF64(workload.elapsedNs(io, t0));

        const published = try publishedFrameWord(&registry, instances);
        const model = expectedFrameWord(guids, percent, frame);
        try workload.expectChecksum("render extract frame", published, model);
        if (index >= warmup_frames) {
            total_ns += elapsed;
            checksum +%= published;
            expected +%= model;
        }
    }
    try workload.expectChecksum("render extract sample", checksum, expected);
    return .{ .ns_per_op = total_ns / @as(f64, @floatFromInt(timed_frames)), .checksum = checksum };
}

/// Separates the component callback, GUID sort and row-copy costs after lane capacities have been warmed.
/// Components are inserted in a permuted order so the sort workload is not already ordered by construction.
fn profileStages(allocator: std.mem.Allocator, io: std.Io, instances: usize) !void {
    var world = engine.World.init(allocator, .{ .index = 6, .generation = 1 });
    defer world.deinit();
    const handles = try allocator.alloc(engine.EntityHandle, instances);
    defer allocator.free(handles);
    const guids = try allocator.alloc(engine.EntityGuid, instances);
    defer allocator.free(guids);
    for (handles) |*handle| {
        handle.* = try world.spawn();
    }
    for (handles, guids) |handle, *guid| {
        guid.* = world.getGuid(handle) orelse return error.MissingGuid;
    }
    // 7919 is coprime to both benchmark counts, so this permutes dense component order.
    for (0..instances) |i| {
        const index = (i * 7919) % instances;
        try world.set(handles[index], Instance, .{ .x = @floatFromInt(index) });
    }

    const descriptor = InstanceExtractor.descriptor(lane_name, 0);
    var counter = workload.CountingAllocator.init(allocator);
    defer counter.deinit();
    const lane_allocator = counter.allocator();
    var registry = ExtractRegistry.init(lane_allocator);
    defer registry.deinit();
    try registry.register(descriptor);
    const front_ptr = try descriptor.lane.create(lane_allocator);
    defer descriptor.lane.destroy(lane_allocator, front_ptr);
    const back_ptr = try descriptor.lane.create(lane_allocator);
    defer descriptor.lane.destroy(lane_allocator, back_ptr);
    var front: prism.extract.Lane = .{ .allocator = lane_allocator, .ptr = front_ptr, .ops = descriptor.lane };
    var back: prism.extract.Lane = .{ .allocator = lane_allocator, .ptr = back_ptr, .ops = descriptor.lane };
    var context: prism.extract.ExtractionContext = .{ .world = &world, .lane = &back };

    // Grow both lane buffers before measuring steady-state operations.
    try descriptor.run(descriptor.ctx, &context);
    back.ops.sort(back.ptr);
    try front.ops.copy(lane_allocator, front.ptr, back.ptr);
    _ = try registry.extractFrame(&world);
    _ = try registry.extractFrame(&world);
    back.ops.clear(back.ptr);
    counter.reset();

    const dirty_levels = [_]usize{ 0, 10, 100 };
    for (dirty_levels) |percent| {
        var callback_ns: [workload.samples]f64 = undefined;
        var sort_ns: [workload.samples]f64 = undefined;
        var copy_ns: [workload.samples]f64 = undefined;
        var registry_ns: [workload.samples]f64 = undefined;
        var checksum: u64 = 0;

        for (0..workload.samples) |sample| {
            // Static, 10% changing, and fully changing source values; mutation is outside the timed callback.
            for (handles, 0..) |handle, i| {
                if (!isDirty(i, percent)) continue;
                world.get(handle, Instance).?.x = @floatFromInt(i + sample + 1);
            }

            back.ops.clear(back.ptr);
            var started = std.Io.Clock.now(.awake, io);
            try descriptor.run(descriptor.ctx, &context);
            callback_ns[sample] = workload.nsToF64(workload.elapsedNs(io, started));
            if (back.ops.count(back.ptr) != instances) return error.PublishedRowCount;

            started = std.Io.Clock.now(.awake, io);
            back.ops.sort(back.ptr);
            sort_ns[sample] = workload.nsToF64(workload.elapsedNs(io, started));

            // Check sorted GUID order and checksum after timing.
            const rows = back.rows(InstanceRow) orelse return error.LaneTypeMismatch;
            var frame_word: u64 = 0;
            for (rows, 0..) |row, j| {
                if (j > 0 and rows[j - 1].entity_guid >= row.entity_guid) return error.RowsNotSorted;
                frame_word +%= rowWord(row.entity_guid, row.value);
            }
            checksum +%= frame_word;

            started = std.Io.Clock.now(.awake, io);
            try front.ops.copy(lane_allocator, front.ptr, back.ptr);
            copy_ns[sample] = workload.nsToF64(workload.elapsedNs(io, started));

            started = std.Io.Clock.now(.awake, io);
            _ = try registry.extractFrame(&world);
            registry_ns[sample] = workload.nsToF64(workload.elapsedNs(io, started));
            const published = registry.lane(lane_name).?.rows(InstanceRow) orelse return error.LaneTypeMismatch;
            if (published.len != instances) return error.PublishedRowCount;
            for (published, 0..) |row, j| {
                if (j > 0 and published[j - 1].entity_guid >= row.entity_guid) return error.RowsNotSorted;
            }
            try workload.expectChecksum("render extract stage profile", sumRows(published), expectedFrameWord(guids, percent, sample + 1));
        }

        const alloc_stats = counter.snapshot();
        const callback_median = workload.median(&callback_ns);
        const sort_median = workload.median(&sort_ns);
        const copy_median = workload.median(&copy_ns);
        const registry_median = workload.median(&registry_ns);
        const row_bytes: usize = instances * @sizeOf(prism.extract.Row(InstanceRow));
        std.debug.print(
            "   stages {d} rows {d}% changing: callback {d:.1} ns ({d:.2} ns/row, writes {d} B), sort {d:.1} ns, copy {d:.1} ns ({d} B), full extractFrame {d:.1} ns, allocations {d}/sample, checksum 0x{x:0>16}\n",
            .{ instances, percent, callback_median, callback_median / @as(f64, @floatFromInt(instances)), row_bytes, sort_median, copy_median, row_bytes, registry_median, alloc_stats.alloc_calls / workload.samples, checksum },
        );
        back.ops.clear(back.ptr);
        counter.reset();
    }
}

fn sumRows(rows: []const prism.extract.Row(InstanceRow)) u64 {
    var sum: u64 = 0;
    for (rows) |row| sum +%= rowWord(row.entity_guid, row.value);
    return sum;
}

/// Prints the render extraction rows.
pub fn run(allocator: std.mem.Allocator, io: std.Io) !void {
    workload.printSection("18. Render extraction: ExtractRegistry.extractFrame, one ComponentExtractor lane");
    for (configs) |config| {
        var ns: [workload.samples]f64 = undefined;
        var checksum: u64 = 0;
        for (0..workload.samples + 1) |sample| {
            const result = try sampleRun(allocator, io, config.instances, config.percent);
            if (sample > 0) ns[sample - 1] = result.ns_per_op;
            checksum = result.checksum;
        }
        const timed_frames = frame_rows / config.instances;
        workload.printRow(workload.summarize(config.name, timed_frames, config.instances, &ns, checksum));
    }
    std.debug.print("   published rows per frame: 1000 (1k) and 10000 (10k), one per instance, checked on every frame\n", .{});
    std.debug.print("18b. Render extraction stage attribution (steady-state, component storage permuted)\n", .{});
    try profileStages(allocator, io, 1_000);
    try profileStages(allocator, io, 10_000);
}
