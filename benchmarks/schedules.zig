//! Schedule workloads (`benchmarks/schedules.zig`), run by `zig build run-bench`.
//!
//! 1. Empty manual schedule: `App.runSchedule` on a manual schedule with no systems. Each run advances the
//!    world tick twice (before and after the command flush), so the checksum is that tick advance.
//! 2. Frame with the default pipeline: `App.tick` with the default stages and no systems. The checksum is
//!    the frame count.
//! 3. Frame plan cache: `Scheduler.framePlan` with an unchanged topology (cache hit), and after an edge moves
//!    one automatic schedule from before `update` to after it, or back (rebuild). Only the `framePlan` call is
//!    timed; the edge change is not. The hit checksum is the plan length. The rebuild checksum counts the plans
//!    that order the schedule as its edges require, which fails if a plan was not recompiled after the change.

const std = @import("std");
const engine = @import("engine");
const workload = @import("workload.zig");

const ScheduleId = engine.scheduler.ScheduleId;

const empty_iterations = 100_000;
const frame_iterations = 20_000;
const plan_hit_iterations = 1_000_000;
const plan_rebuild_iterations = 5_000;
/// Entries of the frame plan with one automatic schedule: pre_update, fixed_update, the schedule, update,
/// post_update and render_extract.
const plan_entries = 6;

/// Nanoseconds per operation and the checksum of one sample.
const Sample = struct { ns_per_op: f64, checksum: u64 };

/// Runs an empty manual schedule `empty_iterations` times and checks the world tick advance.
fn emptyManualRunSample(allocator: std.mem.Allocator, io: std.Io) !Sample {
    var app = engine.App.init(allocator, .{});
    defer app.deinit();
    const id = try app.registerSchedule(.{ .name = "bench.empty", .execution = .manual });
    try app.initialize();

    const tick_before = app.world.tick;
    const t0 = std.Io.Clock.now(.awake, io);
    for (0..empty_iterations) |_| try app.runSchedule(id, .{});
    const ns = workload.nsToF64(workload.elapsedNs(io, t0));

    const ticks = app.world.tick - tick_before;
    try workload.expectChecksum("empty manual schedule", ticks, 2 * empty_iterations);
    return .{ .ns_per_op = ns / empty_iterations, .checksum = ticks };
}

/// Ticks an app with the default pipeline and no systems `frame_iterations` times and checks the frame count.
fn defaultFrameSample(allocator: std.mem.Allocator, io: std.Io) !Sample {
    var app = engine.App.init(allocator, .{});
    defer app.deinit();
    try app.initialize();

    const frames_before = app.diagnostics.frame_count;
    const t0 = std.Io.Clock.now(.awake, io);
    for (0..frame_iterations) |_| try app.tick(1.0 / 60.0);
    const ns = workload.nsToF64(workload.elapsedNs(io, t0));

    const frames = app.diagnostics.frame_count - frames_before;
    try workload.expectChecksum("default frame", frames, frame_iterations);
    return .{ .ns_per_op = ns / frame_iterations, .checksum = frames };
}

/// Registers an automatic frame schedule placed before `update`, then initializes the app.
fn setupAutomaticSchedule(app: *engine.App) !ScheduleId {
    const auto = try app.registerSchedule(.{ .name = "bench.auto", .execution = .automatic, .domain = .frame });
    try app.insertScheduleBefore(auto, engine.scheduler.stageId(.update));
    try app.initialize();
    return auto;
}

/// Position of `id` in `entries`, or `entries.len` when it is absent.
fn positionOf(entries: []const ScheduleId, id: ScheduleId) usize {
    for (entries, 0..) |entry, index| {
        if (entry.eql(id)) return index;
    }
    return entries.len;
}

/// Requests the frame plan `plan_hit_iterations` times without a topology change: every call is a cache hit.
fn planHitSample(allocator: std.mem.Allocator, io: std.Io) !Sample {
    var app = engine.App.init(allocator, .{});
    defer app.deinit();
    _ = try setupAutomaticSchedule(&app);
    _ = try app.scheduler.framePlan(); // compiles the plan once, before timing

    var entries: u64 = 0;
    const t0 = std.Io.Clock.now(.awake, io);
    for (0..plan_hit_iterations) |_| {
        const plan = try app.scheduler.framePlan();
        entries += plan.entries.len;
    }
    const ns = workload.nsToF64(workload.elapsedNs(io, t0));

    try workload.expectChecksum("plan cache hit", entries, plan_hit_iterations * plan_entries);
    return .{ .ns_per_op = ns / plan_hit_iterations, .checksum = entries };
}

/// Toggles the automatic schedule between "before `update`" (edge auto -> update) and "after `update`"
/// (edge update -> auto) before each timed `framePlan` call, so that every call recompiles the plan. The
/// untimed edge change is the only mutation. The checksum counts the plans whose order matches the edge
/// that was just placed. A stale plan would keep the old order and fail the check.
fn planRebuildSample(allocator: std.mem.Allocator, io: std.Io) !Sample {
    var app = engine.App.init(allocator, .{});
    defer app.deinit();
    const auto = try setupAutomaticSchedule(&app); // placed before `update`
    const update = engine.scheduler.stageId(.update);

    var placed_before = true;
    var ordered: u64 = 0;
    var total_ns: f64 = 0;
    for (0..plan_rebuild_iterations) |_| {
        if (placed_before) {
            try app.removeScheduleEdge(auto, update);
            try app.insertScheduleAfter(auto, update);
        } else {
            try app.removeScheduleEdge(update, auto);
            try app.insertScheduleBefore(auto, update);
        }
        placed_before = !placed_before;

        const t0 = std.Io.Clock.now(.awake, io);
        const plan = try app.scheduler.framePlan();
        total_ns += workload.nsToF64(workload.elapsedNs(io, t0));

        const auto_index = positionOf(plan.entries, auto);
        const update_index = positionOf(plan.entries, update);
        const in_order = if (placed_before) auto_index < update_index else update_index < auto_index;
        if (in_order) ordered += 1;
    }

    try workload.expectChecksum("plan rebuild order", ordered, plan_rebuild_iterations);
    return .{ .ns_per_op = total_ns / plan_rebuild_iterations, .checksum = ordered };
}

/// Prints the schedule rows.
pub fn run(allocator: std.mem.Allocator, io: std.Io) !void {
    var empty_ns: [workload.samples]f64 = undefined;
    var frame_ns: [workload.samples]f64 = undefined;
    var hit_ns: [workload.samples]f64 = undefined;
    var rebuild_ns: [workload.samples]f64 = undefined;
    var empty_checksum: u64 = 0;
    var frame_checksum: u64 = 0;
    var hit_checksum: u64 = 0;
    var rebuild_checksum: u64 = 0;
    for (0..workload.samples + 1) |sample| {
        const empty = try emptyManualRunSample(allocator, io);
        const frame = try defaultFrameSample(allocator, io);
        const hit = try planHitSample(allocator, io);
        const rebuild = try planRebuildSample(allocator, io);
        if (sample > 0) {
            empty_ns[sample - 1] = empty.ns_per_op;
            frame_ns[sample - 1] = frame.ns_per_op;
            hit_ns[sample - 1] = hit.ns_per_op;
            rebuild_ns[sample - 1] = rebuild.ns_per_op;
        }
        empty_checksum = empty.checksum;
        frame_checksum = frame.checksum;
        hit_checksum = hit.checksum;
        rebuild_checksum = rebuild.checksum;
    }

    workload.printSection("16. Schedules: manual runs, default frame and frame plan cache (no systems)");
    workload.printRow(workload.summarize("runSchedule, manual, empty", empty_iterations, 0, &empty_ns, empty_checksum));
    workload.printRow(workload.summarize("tick, default pipeline, empty", frame_iterations, 0, &frame_ns, frame_checksum));
    workload.printRow(workload.summarize("framePlan, cache hit (6 entries)", plan_hit_iterations, 0, &hit_ns, hit_checksum));
    workload.printRow(workload.summarize("framePlan, rebuild after edge change", plan_rebuild_iterations, 0, &rebuild_ns, rebuild_checksum));
}
