//! Focused benchmark for bounded typed task dispatch.

const std = @import("std");
const engine = @import("engine");

const TaskWork = struct { seed: u64, iterations: u32 };

fn benchmarkTask(work: TaskWork, token: engine.CancellationToken, _: std.Io) anyerror!u64 {
    if (token.isCancelled()) return error.Canceled;
    var value = work.seed;
    for (0..work.iterations) |_| value = value *% 6_364_136_223_846_793_005 +% 1;
    std.mem.doNotOptimizeAway(value);
    return value;
}

fn elapsedNs(io: std.Io, start: std.Io.Timestamp) i96 {
    const end = std.Io.Clock.now(.awake, io);
    return start.durationTo(end).nanoseconds;
}

fn nsToMs(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

/// Compares end-to-end manual and bounded-worker task throughput.
pub fn run(allocator: std.mem.Allocator, io: std.Io) !void {
    var manual_no_op_samples: [3]i96 = undefined;
    var workers_no_op_samples: [3]i96 = undefined;
    var manual_compute_samples: [3]i96 = undefined;
    var workers_compute_samples: [3]i96 = undefined;
    for (0..3) |index| {
        manual_no_op_samples[index] = try runCase(allocator, io, 10_000, 0, 0);
        workers_no_op_samples[index] = try runCase(allocator, io, 10_000, 0, 4);
        manual_compute_samples[index] = try runCase(allocator, io, 128, 100_000, 0);
        workers_compute_samples[index] = try runCase(allocator, io, 128, 100_000, 4);
    }
    const manual_no_op = median(&manual_no_op_samples);
    const workers_no_op = median(&workers_no_op_samples);
    const manual_compute = median(&manual_compute_samples);
    const workers_compute = median(&workers_compute_samples);
    std.debug.print(
        "TaskPool (median of 3 local runs; measurements, not guarantees): 10k no-op manual/workers={d:.3}/{d:.3} ms; 128 x 100k integer steps manual/workers={d:.3}/{d:.3} ms\n",
        .{ nsToMs(manual_no_op), nsToMs(workers_no_op), nsToMs(manual_compute), nsToMs(workers_compute) },
    );
}

fn median(samples: *[3]i96) i96 {
    std.mem.sort(i96, samples, {}, std.sort.asc(i96));
    return samples[1];
}

fn runCase(allocator: std.mem.Allocator, io: std.Io, task_count: usize, iterations: u32, worker_count: usize) !i96 {
    const handles = try allocator.alloc(engine.TaskHandle(u64), task_count);
    defer allocator.free(handles);
    var threaded: ?std.Io.Threaded = null;
    defer if (threaded) |*owned| owned.deinit();

    const task_io = if (worker_count == 0) io else blk: {
        threaded = std.Io.Threaded.init(allocator, .{ .async_limit = .limited(worker_count) });
        break :blk threaded.?.io();
    };
    var pool = try engine.TaskPool.init(allocator, task_io, .{
        .worker_count = worker_count,
        .queue_capacity = task_count,
        .task_capacity = task_count,
    });
    defer pool.deinit();
    try pool.startWorkers();

    const start = std.Io.Clock.now(.awake, io);
    for (handles, 0..) |*handle, index| {
        handle.* = try pool.submit(u64, TaskWork{ .seed = @intCast(index + 1), .iterations = iterations }, benchmarkTask, .{}, null);
    }
    if (worker_count == 0) {
        _ = try pool.runPending();
    } else {
        for (handles) |*handle| try handle.wait();
    }
    for (handles) |*handle| {
        _ = try handle.take();
        try handle.deinit();
    }
    try pool.shutdown(.drain);
    return elapsedNs(io, start);
}

/// Runs this benchmark as a standalone executable.
pub fn main(init: std.process.Init) !void {
    try run(init.gpa, init.io);
}
