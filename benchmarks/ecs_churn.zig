//! ECS churn workloads (`benchmarks/ecs_churn.zig`), run by `zig build run-bench`.
//!
//! A live set of 10,000 entities (quick mode: 1,000), each with a `Position`. The set is cut into ten windows. Every
//! cycle churns one window: each entity is despawned, a new one is spawned with `Position`, `Velocity` is added, and
//! `Velocity` is removed again from the even slots. The windows rotate: a sample runs 50 cycles, five trips around the
//! ring (quick mode: 5 cycles, half a trip). A second phase despawns every even slot at once and spawns into the holes.
//! Neither phase changes the number of live entities.
//!
//! Free-list reuse: a spawn after a despawn takes a freed slot, so the highest slot index handed out stays at the live
//! count. The run fails with `error.ChecksumMismatch` if a spawn needed a new slot, which would mean the free list is
//! not reused. Holes are reported in the same way.
//!
//! Model checks: a per-slot model records whether each slot holds `Velocity`. After the churn, the query row count of
//! `Velocity` must equal the model. Initial handles of churned slots must be dead (their generation moved on), and the
//! other initial handles must still be alive.
//!
//! The figures are measurements: churn is per entity churned in a cycle, refill is per entity spawned in the hole phase.
//! The benchmark does not measure bytes, so memory growth is not reported here.

const std = @import("std");
const engine = @import("engine");
const workload = @import("workload.zig");

const Position = struct { x: f32 = 0, y: f32 = 0 };
const Velocity = struct { x: f32 = 1, y: f32 = 2 };

const live_count = 10_000;
const quick_live_count = 1_000;
/// The live set is cut into this many windows. One window is churned per cycle, and the windows rotate.
const window_count = 10;
const cycles_per_sample = 50;
const quick_cycles_per_sample = 5;

/// Per-entity nanoseconds of the two phases, and the checked totals of one sample.
const Sample = struct {
    churn_ns: f64,
    refill_ns: f64,
    velocity_rows: u64,
    high_water: u64,
    refilled: u64,
};

/// Spawns one entity with `Position` at `slot` and returns its handle. Tracks the highest slot index handed out.
fn spawnAt(world: *engine.World, slot: usize, high_water: *u64) !engine.EntityHandle {
    const handle = try world.spawn();
    high_water.* = @max(high_water.*, @as(u64, handle.index) + 1);
    try world.set(handle, Position, .{ .x = @floatFromInt(slot) });
    return handle;
}

fn runSample(allocator: std.mem.Allocator, io: std.Io, live: usize, cycles: usize) !Sample {
    const window = live / window_count;
    var world = engine.World.init(allocator, .{ .index = 8, .generation = 1 });
    defer world.deinit();
    _ = try world.registerComponent(Position);
    _ = try world.registerComponent(Velocity);

    const handles = try allocator.alloc(engine.EntityHandle, live);
    defer allocator.free(handles);
    const has_velocity = try allocator.alloc(bool, live);
    defer allocator.free(has_velocity);
    @memset(has_velocity, false);

    var high_water: u64 = 0;
    for (handles, 0..) |*handle, slot| handle.* = try spawnAt(&world, slot, &high_water);
    const initial = try allocator.dupe(engine.EntityHandle, handles);
    defer allocator.free(initial);

    const t_churn = std.Io.Clock.now(.awake, io);
    for (0..cycles) |cycle| {
        const base = (cycle % window_count) * window;
        for (base..base + window) |slot| {
            if (!(try world.despawn(handles[slot]))) return error.DespawnFailed;
            handles[slot] = try spawnAt(&world, slot, &high_water);
            try world.set(handles[slot], Velocity, .{});
            has_velocity[slot] = true;
            if (slot % 2 == 0) {
                if (!(try world.remove(handles[slot], Velocity))) return error.RemoveFailed;
                has_velocity[slot] = false;
            }
        }
    }
    const churn_ns = workload.nsToF64(workload.elapsedNs(io, t_churn));

    // The free list hands back the freed slots, so the churn never reaches a new index.
    try workload.expectChecksum("ecs slot high water after churn", high_water, live);
    var alive: u64 = 0;
    for (handles) |handle| {
        if (world.isAlive(handle)) alive += 1;
    }
    try workload.expectChecksum("ecs live entities after churn", alive, live);

    var stale_alive: u64 = 0;
    for (initial) |handle| {
        if (world.isAlive(handle)) stale_alive += 1;
    }
    const churned_slots = @min(cycles, window_count) * window;
    try workload.expectChecksum("ecs initial handles still alive", stale_alive, live - churned_slots);

    var velocity_rows: u64 = 0;
    {
        // The query must end before the World is mutated again: an active query rejects structural changes.
        var with_velocity = try world.query(.{ .read = .{Velocity} });
        defer with_velocity.deinit();
        while (with_velocity.next()) |_| velocity_rows += 1;
    }
    var model_velocity: u64 = 0;
    for (has_velocity) |flag| {
        if (flag) model_velocity += 1;
    }
    try workload.expectChecksum("ecs Velocity rows after churn", velocity_rows, model_velocity);

    // Holes: despawn every even slot first, which leaves live / 2 holes at once, then spawn into them. The free list must
    // hand out the holes, so the high water stays at the live count.
    const t_refill = std.Io.Clock.now(.awake, io);
    var hole: usize = 0;
    while (hole < live) : (hole += 2) {
        if (!(try world.despawn(handles[hole]))) return error.DespawnFailed;
    }
    var refilled: u64 = 0;
    hole = 0;
    while (hole < live) : (hole += 2) {
        handles[hole] = try spawnAt(&world, hole, &high_water);
        has_velocity[hole] = false;
        refilled += 1;
    }
    const refill_ns = workload.nsToF64(workload.elapsedNs(io, t_refill));
    try workload.expectChecksum("ecs slot high water after holes", high_water, live);

    return .{
        .churn_ns = churn_ns / @as(f64, @floatFromInt(cycles * window)),
        .refill_ns = refill_ns / @as(f64, @floatFromInt(refilled)),
        .velocity_rows = velocity_rows,
        .high_water = high_water,
        .refilled = refilled,
    };
}

/// Prints the churn rows: the rotating cycles and the hole refill.
pub fn run(allocator: std.mem.Allocator, io: std.Io, options: workload.Options) !void {
    const live: usize = if (options.quick) quick_live_count else live_count;
    const cycles: usize = if (options.quick) quick_cycles_per_sample else cycles_per_sample;
    const window = live / window_count;

    var churn_ns: [workload.samples]f64 = undefined;
    var refill_ns: [workload.samples]f64 = undefined;
    var last: Sample = undefined;
    for (0..workload.samples + 1) |sample| {
        const result = try runSample(allocator, io, live, cycles);
        if (sample > 0) {
            churn_ns[sample - 1] = result.churn_ns;
            refill_ns[sample - 1] = result.refill_ns;
        }
        last = result;
    }

    workload.printSection("22. ECS churn: spawn/despawn windows, add/remove Velocity, then holes refilled");
    var name_buf: [96]u8 = undefined;
    const churn_name = try std.fmt.bufPrint(&name_buf, "cycles: despawn+spawn+add, remove half ({d} live, window {d})", .{ live, window });
    workload.printRow(workload.summarize(churn_name, cycles * window, 0, &churn_ns, last.velocity_rows));
    const refill_name = try std.fmt.bufPrint(&name_buf, "holes: despawn+spawn of half the slots ({d} live)", .{live});
    workload.printRow(workload.summarize(refill_name, last.refilled, 0, &refill_ns, last.high_water));
    std.debug.print("   slot high water {d} = live count (no new slots after churn); Velocity rows match the model\n", .{last.high_water});
}
