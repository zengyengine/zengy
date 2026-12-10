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

/// Counts allocator traffic and peak live bytes for one benchmark section.
///
/// The counters include setup and teardown done by that section, so they describe its total allocator
/// work rather than steady-state allocations inside only the timed loop.
pub const CountingAllocator = struct {
    backing: std.mem.Allocator,
    mutex: std.atomic.Mutex = .unlocked,
    live_allocations: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    alloc_calls: u64 = 0,
    resize_calls: u64 = 0,
    remap_calls: u64 = 0,
    free_calls: u64 = 0,
    live_bytes: usize = 0,
    peak_live_bytes: usize = 0,
    total_allocated_bytes: u64 = 0,
    untracked_frees: u64 = 0,

    pub const Stats = struct {
        alloc_calls: u64,
        resize_calls: u64,
        remap_calls: u64,
        free_calls: u64,
        live_bytes: usize,
        peak_live_bytes: usize,
        total_allocated_bytes: u64,
        live_allocations: usize,
        untracked_frees: u64,
    };

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    /// Wraps `backing` and starts all counters at zero.
    pub fn init(backing: std.mem.Allocator) CountingAllocator {
        return .{ .backing = backing };
    }

    /// Releases the private allocation-size index. No allocation operation may be in flight.
    pub fn deinit(self: *CountingAllocator) void {
        self.lock();
        defer self.mutex.unlock();
        std.debug.assert(self.live_allocations.count() == 0);
        self.live_allocations.deinit(self.backing);
    }

    /// Returns an allocator that forwards memory operations and records successful traffic.
    pub fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Clears completed-operation counters while retaining currently live bytes.
    pub fn reset(self: *CountingAllocator) void {
        self.lock();
        defer self.mutex.unlock();
        self.alloc_calls = 0;
        self.resize_calls = 0;
        self.remap_calls = 0;
        self.free_calls = 0;
        self.peak_live_bytes = self.live_bytes;
        self.total_allocated_bytes = 0;
        self.untracked_frees = 0;
    }

    /// Returns a consistent view of all counters and the tracked pointer index.
    pub fn snapshot(self: *CountingAllocator) Stats {
        self.lock();
        defer self.mutex.unlock();
        return .{
            .alloc_calls = self.alloc_calls,
            .resize_calls = self.resize_calls,
            .remap_calls = self.remap_calls,
            .free_calls = self.free_calls,
            .live_bytes = self.live_bytes,
            .peak_live_bytes = self.peak_live_bytes,
            .total_allocated_bytes = self.total_allocated_bytes,
            .live_allocations = self.live_allocations.count(),
            .untracked_frees = self.untracked_frees,
        };
    }

    fn lock(self: *CountingAllocator) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.mutex.unlock();
        const memory = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.live_allocations.put(self.backing, @intFromPtr(memory), len) catch {
            self.backing.rawFree(memory[0..len], alignment, ret_addr);
            return null;
        };
        self.alloc_calls += 1;
        self.recordGrowth(len);
        return memory;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.mutex.unlock();
        const old_len = self.live_allocations.get(@intFromPtr(memory.ptr)) orelse memory.len;
        self.live_allocations.ensureUnusedCapacity(self.backing, 1) catch return false;
        if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.live_allocations.putAssumeCapacity(@intFromPtr(memory.ptr), new_len);
        self.resize_calls += 1;
        self.recordResize(old_len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.mutex.unlock();
        const old_len = self.live_allocations.get(@intFromPtr(memory.ptr)) orelse memory.len;
        self.live_allocations.ensureUnusedCapacity(self.backing, 1) catch return null;
        const moved = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        _ = self.live_allocations.remove(@intFromPtr(memory.ptr));
        self.live_allocations.putAssumeCapacity(@intFromPtr(moved), new_len);
        self.remap_calls += 1;
        self.recordResize(old_len, new_len);
        return moved;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.mutex.unlock();
        const tracked_len = if (self.live_allocations.fetchRemove(@intFromPtr(memory.ptr))) |entry| entry.value else blk: {
            self.untracked_frees += 1;
            break :blk memory.len;
        };
        self.backing.rawFree(memory, alignment, ret_addr);
        self.free_calls += 1;
        self.live_bytes -= tracked_len;
    }

    fn recordGrowth(self: *CountingAllocator, amount: usize) void {
        self.live_bytes += amount;
        self.total_allocated_bytes +|= @intCast(amount);
        self.peak_live_bytes = @max(self.peak_live_bytes, self.live_bytes);
    }

    fn recordResize(self: *CountingAllocator, old_len: usize, new_len: usize) void {
        if (new_len >= old_len) {
            self.recordGrowth(new_len - old_len);
        } else {
            self.live_bytes -= old_len - new_len;
        }
    }
};

/// Prints successful allocation counts, total bytes handed out and peak live bytes for a section.
pub fn printAllocationStats(name: []const u8, counts: *CountingAllocator) void {
    const stats = counts.snapshot();
    std.debug.print(
        "   allocator {s}: alloc={d}, resize={d}, remap={d}, free={d}, bytes={d}, peak_live={d}, live={d}, untracked_free={d}\n",
        .{ name, stats.alloc_calls, stats.resize_calls, stats.remap_calls, stats.free_calls, stats.total_allocated_bytes, stats.peak_live_bytes, stats.live_bytes, stats.untracked_frees },
    );
}

/// Timed samples per workload, after one untimed warm-up.
pub const samples = 5;

/// Options that every workload section receives from `main`.
pub const Options = struct {
    /// Smallest sizes and fewest iterations, for a quick local run. The figures are not comparable with a full run.
    quick: bool = false,
};

/// Reads the options from the process arguments. The first argument is the program name and is skipped.
pub fn parseOptions(args: std.process.Args, allocator: std.mem.Allocator) !Options {
    var options: Options = .{};
    var it = try args.iterateAllocator(allocator);
    defer it.deinit();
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

/// One printed table row. Median, minimum, p50 and p95 are taken over the samples of one workload.
pub const Row = struct {
    name: []const u8,
    /// Operations in one sample.
    iterations: u64,
    /// Median of the per-sample nanoseconds per operation.
    median_ns: f64,
    /// Smallest per-sample nanoseconds per operation.
    min_ns: f64,
    /// Nearest-rank 50th percentile of the measured samples.
    p50_ns: f64,
    /// Nearest-rank 95th percentile of the measured samples.
    p95_ns: f64,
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
    std.debug.print("{s}\n   {s:<36} {s:>10} {s:>14} {s:>14} {s:>14} {s:>14} {s:>18}\n", .{
        title, "workload", "iter/sample", "median ns/op", "min ns/op", "p50 ns/op", "p95 ns/op", "checksum",
    });
}

/// Prints one row. Rows with `items_per_op` also show nanoseconds per item and items per second (median).
pub fn printRow(row: Row) void {
    std.debug.print("   {s:<36} {d:>10} {d:>14.1} {d:>14.1} {d:>14.1} {d:>14.1}   0x{x:0>16}", .{
        row.name, row.iterations, row.median_ns, row.min_ns, row.p50_ns, row.p95_ns, row.checksum,
    });
    if (row.items_per_op > 0) {
        const items: f64 = @floatFromInt(row.items_per_op);
        std.debug.print("  {d:.2} ns/item, {d:.0} items/s", .{ row.median_ns / items, items * 1e9 / row.median_ns });
    }
    std.debug.print("\n", .{});
}

/// Reduces the raw per-sample figures of one workload to a row. `per_sample_ns` is sorted in place.
/// Percentiles use the nearest-rank method; with the standard five samples p50 is the median and p95 is the maximum.
pub fn summarize(
    name: []const u8,
    iterations: u64,
    items_per_op: u64,
    per_sample_ns: []f64,
    checksum: u64,
) Row {
    const median_ns = median(per_sample_ns);
    return .{
        .name = name,
        .iterations = iterations,
        .median_ns = median_ns,
        .min_ns = minimum(per_sample_ns),
        .p50_ns = percentileNearestRank(per_sample_ns, 50),
        .p95_ns = percentileNearestRank(per_sample_ns, 95),
        .checksum = checksum,
        .items_per_op = items_per_op,
    };
}

/// Returns the nearest-rank percentile of a non-empty sorted sample slice for percentile `1..=100`.
fn percentileNearestRank(sorted: []const f64, percentile: u8) f64 {
    std.debug.assert(sorted.len > 0);
    std.debug.assert(percentile >= 1 and percentile <= 100);
    const rank = std.math.divCeil(usize, sorted.len * @as(usize, percentile), 100) catch unreachable;
    return sorted[rank - 1];
}

test "summary percentiles use nearest rank on measured samples" {
    var values = [_]f64{ 50, 10, 100, 40, 20 };
    const row = summarize("sample", 1, 0, &values, 0);
    try std.testing.expectEqual(@as(f64, 40), row.median_ns);
    try std.testing.expectEqual(@as(f64, 10), row.min_ns);
    try std.testing.expectEqual(@as(f64, 40), row.p50_ns);
    try std.testing.expectEqual(@as(f64, 100), row.p95_ns);
}

test "counting allocator reports successful allocation traffic and peak live bytes" {
    var counts = CountingAllocator.init(std.testing.allocator);
    defer counts.deinit();
    const allocator = counts.allocator();
    const bytes = try allocator.alloc(u8, 17);
    allocator.free(bytes);
    try std.testing.expectEqual(@as(u64, 1), counts.alloc_calls);
    try std.testing.expectEqual(@as(u64, 1), counts.free_calls);
    try std.testing.expectEqual(@as(u64, 17), counts.total_allocated_bytes);
    try std.testing.expectEqual(@as(usize, 17), counts.peak_live_bytes);
    try std.testing.expectEqual(@as(usize, 0), counts.live_bytes);
}

test "counting allocator retains live allocation tracking when resize and remap are refused" {
    var counts = CountingAllocator.init(std.testing.allocator);
    defer counts.deinit();
    const allocator = counts.allocator();
    var bytes = try allocator.alloc(u8, 31);
    if (allocator.resize(bytes, 19)) bytes = bytes.ptr[0..19];
    if (allocator.remap(bytes, 7)) |moved| bytes = moved[0..7];
    allocator.free(bytes);
    const stats = counts.snapshot();
    try std.testing.expectEqual(@as(usize, 0), stats.live_bytes);
    try std.testing.expectEqual(@as(usize, 31), stats.peak_live_bytes);
    try std.testing.expectEqual(@as(usize, 0), stats.live_allocations);
}

const AllocatorStressWorker = struct {
    allocator: std.mem.Allocator,
    iterations: usize,
    failed: *std.atomic.Value(bool),

    fn run(worker: @This()) void {
        for (0..worker.iterations) |iteration| {
            const initial_len = 64 + iteration % 63;
            var memory = worker.allocator.alloc(u8, initial_len) catch {
                worker.failed.store(true, .release);
                return;
            };
            @memset(memory, @intCast(iteration & 0xff));

            const grown_len = memory.len + 128;
            if (worker.allocator.resize(memory, grown_len)) memory = memory.ptr[0..grown_len];
            const shrunk_len = @max(1, memory.len / 2);
            if (worker.allocator.resize(memory, shrunk_len)) memory = memory.ptr[0..shrunk_len];
            if (worker.allocator.remap(memory, memory.len + 512)) |remapped| memory = remapped;
            worker.allocator.free(memory);
        }
    }
};

test "counting allocator tracking remains consistent under concurrent traffic" {
    const thread_count = 8;
    const iterations_per_thread = 256;
    var counts = CountingAllocator.init(std.heap.smp_allocator);
    defer counts.deinit();
    var failed = std.atomic.Value(bool).init(false);
    var threads: [thread_count]std.Thread = undefined;
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, AllocatorStressWorker.run, .{AllocatorStressWorker{
            .allocator = counts.allocator(),
            .iterations = iterations_per_thread,
            .failed = &failed,
        }});
    }
    for (threads) |thread| thread.join();

    const stats = counts.snapshot();
    try std.testing.expect(!failed.load(.acquire));
    try std.testing.expectEqual(@as(u64, thread_count * iterations_per_thread), stats.alloc_calls);
    try std.testing.expectEqual(stats.alloc_calls, stats.free_calls);
    try std.testing.expectEqual(@as(usize, 0), stats.live_bytes);
    try std.testing.expectEqual(@as(usize, 0), stats.live_allocations);
    try std.testing.expectEqual(@as(u64, 0), stats.untracked_frees);
    try std.testing.expect(stats.peak_live_bytes > 0);
    try std.testing.expect(stats.peak_live_bytes <= stats.total_allocated_bytes);
}
