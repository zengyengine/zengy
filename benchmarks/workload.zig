//! Shared measurement helpers for the workload sections (`relationships.zig`, `entity_clone.zig`,
//! `schedules.zig`, `scene_ir.zig`, `render_extract.zig`, `asset_refs.zig`, `animation_graph.zig`,
//! `ecs_scale.zig`, `ecs_churn.zig`, `reflection.zig`, `prefab_instance.zig`, `hot_reload.zig`), run by
//! `zig build run-bench`.
//!
//! Each workload runs one untimed warm-up, then `samples` timed samples. A sample reports its
//! nanoseconds per operation and a checksum computed from the output of the timed operations. The
//! checksum must equal an expected value that the timed code does not produce, otherwise the run fails
//! with `error.ChecksumMismatch`. This catches work that the optimizer removed and results that changed.
//! Timing has no pass/fail thresholds. Figures vary between runs on a shared CPU, so report ranges over
//! several runs.
//!
//! Options: `zig build run-bench -Dbench-quick=true` (or running the binary with `--quick`) shrinks the sizes and
//! iteration counts of the sections that take it (`Options.quick`), for a fast local run. The default sizes are the
//! ones that CI reports. Every other argument is rejected with `error.UnknownArgument`.

const std = @import("std");

/// Timed samples per workload, after one untimed warm-up.
pub const samples = 5;

/// Options that every workload section receives from `main`.
pub const Options = struct {
    /// Smallest sizes and fewest iterations, for a quick local run. The figures are not comparable with a full run.
    quick: bool = false,
};

/// Reads the options from the process arguments. The first argument is the program name and is skipped.
pub fn parseOptions(args: std.process.Args) error{UnknownArgument}!Options {
    var options: Options = .{};
    var it = args.iterate();
    _ = it.next();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--quick")) {
            options.quick = true;
        } else {
            std.debug.print("unknown benchmark argument: {s}\n", .{arg});
            return error.UnknownArgument;
        }
    }
    return options;
}

/// One printed table row. The median and minimum are taken over the samples of one workload.
pub const Row = struct {
    name: []const u8,
    /// Operations in one sample.
    iterations: u64,
    /// Median of the per-sample nanoseconds per operation.
    median_ns: f64,
    /// Smallest per-sample nanoseconds per operation.
    min_ns: f64,
    /// Checksum that every sample verified.
    checksum: u64,
    /// Items (entities or nodes) one operation handles. Zero omits the per-item columns.
    items_per_op: u64 = 0,
};

/// Nanoseconds elapsed since `start` on the awake clock.
pub fn elapsedNs(io: std.Io, start: std.Io.Timestamp) i96 {
    const end = std.Io.Clock.now(.awake, io);
    return start.durationTo(end).nanoseconds;
}

/// Nanoseconds in `ns`, as a float, for arithmetic on sample totals.
pub fn nsToF64(ns: i96) f64 {
    return @floatFromInt(ns);
}

/// Median of `values`, which is reordered in place.
pub fn median(values: []f64) f64 {
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    return values[values.len / 2];
}

/// Smallest value of a non-empty slice.
pub fn minimum(values: []const f64) f64 {
    var best = values[0];
    for (values[1..]) |value| best = @min(best, value);
    return best;
}

/// Fails with `error.ChecksumMismatch`, after printing both values, unless `actual` equals `expected`.
pub fn expectChecksum(name: []const u8, actual: u64, expected: u64) !void {
    if (actual == expected) return;
    std.debug.print("   {s}: checksum 0x{x} does not match expected 0x{x}\n", .{ name, actual, expected });
    return error.ChecksumMismatch;
}

/// Prints a section title followed by the column titles.
pub fn printSection(title: []const u8) void {
    std.debug.print("{s}\n   {s:<36} {s:>10} {s:>14} {s:>14} {s:>18}\n", .{
        title, "workload", "iter/sample", "median ns/op", "min ns/op", "checksum",
    });
}

/// Prints one row. Rows with `items_per_op` also show nanoseconds per item and items per second (median).
pub fn printRow(row: Row) void {
    std.debug.print("   {s:<36} {d:>10} {d:>14.1} {d:>14.1}   0x{x:0>16}", .{
        row.name, row.iterations, row.median_ns, row.min_ns, row.checksum,
    });
    if (row.items_per_op > 0) {
        const items: f64 = @floatFromInt(row.items_per_op);
        std.debug.print("  {d:.2} ns/item, {d:.0} items/s", .{ row.median_ns / items, items * 1e9 / row.median_ns });
    }
    std.debug.print("\n", .{});
}

/// Reduces the per-sample figures of one workload to a row. `per_sample_ns` is reordered in place.
pub fn summarize(
    name: []const u8,
    iterations: u64,
    items_per_op: u64,
    per_sample_ns: []f64,
    checksum: u64,
) Row {
    return .{
        .name = name,
        .iterations = iterations,
        .median_ns = median(per_sample_ns),
        .min_ns = minimum(per_sample_ns),
        .checksum = checksum,
        .items_per_op = items_per_op,
    };
}
