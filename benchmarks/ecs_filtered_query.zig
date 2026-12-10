//! Wide filtered ECS query benchmark (`benchmarks/ecs_filtered_query.zig`).

const std = @import("std");
const engine = @import("engine");
const workload = @import("workload.zig");

const Position = struct { value: u64 };
const Excluded = struct {};

const exclude_every: usize = 4;
const entities: usize = 50_000;
const quick_entities: usize = 2_000;
const passes: usize = 20;
const quick_passes: usize = 4;

pub const Sample = struct {
    ns_per_candidate: f64,
    rows: u64,
    value_sum: u64,

    pub fn checksum(self: Sample) u64 {
        return self.rows ^ self.value_sum;
    }
};

fn expectedValues(count: usize) struct { rows: u64, sum: u64 } {
    var rows: u64 = 0;
    var sum: u64 = 0;
    for (1..count + 1) |value| {
        if (value % exclude_every == 0) continue;
        rows += 1;
        sum += value;
    }
    return .{ .rows = rows, .sum = sum };
}

/// Measures query iteration across all entities while excluding one quarter by component presence.
pub fn runSample(allocator: std.mem.Allocator, io: std.Io, count: usize, query_passes: usize) !Sample {
    var world = engine.World.init(allocator, .{ .index = 13, .generation = 1 });
    defer world.deinit();
    _ = try world.registerComponent(Position);
    _ = try world.registerComponent(Excluded);

    for (0..count) |index| {
        const entity = try world.spawn();
        try world.set(entity, Position, .{ .value = index + 1 });
        if ((index + 1) % exclude_every == 0) try world.set(entity, Excluded, .{});
    }

    var rows: u64 = 0;
    var sum: u64 = 0;
    const start = std.Io.Clock.now(.awake, io);
    for (0..query_passes) |_| {
        var query = try world.query(.{ .read = .{Position}, .without = .{Excluded} });
        defer query.deinit();
        while (query.next()) |row| {
            rows += 1;
            sum += row.read(Position).value;
        }
    }
    const elapsed = workload.nsToF64(workload.elapsedNs(io, start));

    const expected = expectedValues(count);
    try workload.expectChecksum("filtered ECS query row count", rows, expected.rows * query_passes);
    try workload.expectChecksum("filtered ECS query value sum", sum, expected.sum * query_passes);

    return .{
        .ns_per_candidate = elapsed / @as(f64, @floatFromInt(count * query_passes)),
        .rows = rows,
        .value_sum = sum,
    };
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, options: workload.Options) !void {
    const count = if (options.quick) quick_entities else entities;
    const query_passes = if (options.quick) quick_passes else passes;
    const expected = expectedValues(count);
    const expected_rows = expected.rows * query_passes;
    const expected_sum = expected.sum * query_passes;
    const checksum = expected_rows ^ expected_sum;
    var timings: [workload.samples]f64 = undefined;

    workload.printSection("27. ECS query: wide scan with one absent-component filter (25% excluded)");
    for (0..workload.samples + 1) |sample_index| {
        const sample = try runSample(allocator, io, count, query_passes);
        try workload.expectChecksum("filtered ECS query sample", sample.checksum(), checksum);
        if (sample_index > 0) timings[sample_index - 1] = sample.ns_per_candidate;
    }

    var name_buf: [80]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "filtered wide query {d}x{d}", .{ count, query_passes });
    workload.printRow(workload.summarize(name, count * query_passes, 0, &timings, checksum));
    std.debug.print("   ns/op is per candidate scanned; row count and Position sum verify the 25% exclusion\n", .{});
}

test "wide filtered query excludes marked entities and preserves the sum" {
    const sample = try runSample(std.testing.allocator, std.testing.io, 12, 2);
    try std.testing.expectEqual(@as(u64, 18), sample.rows);
    try std.testing.expectEqual(@as(u64, 108), sample.value_sum);
    try std.testing.expectEqual(@as(u64, 18 ^ 108), sample.checksum());
}
