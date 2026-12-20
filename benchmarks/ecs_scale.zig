//! ECS scale workloads (`benchmarks/ecs_scale.zig`), run by `zig build run-bench`.
//!
//! Spawn, query iteration and despawn of 1,000, 10,000 and 100,000 entities (quick mode: 1,000). Every entity holds two
//! dense components, `Position` and `Velocity`, and a sample builds a new World:
//!
//! - Spawn: `World.spawn` plus one `World.set` per component. The entity count is checked after the spawn.
//! - Query: passes over `query(.{ .write = .{Position}, .read = .{Velocity} })`. The passes per sample visit one million
//!   rows (quick mode: 100,000), so ns per row compares across sizes. Every pass must visit each entity once.
//! - Despawn: every entity, in spawn order. Afterwards no entity has a `Position`.
//!
//! The reported figures are measurements, not guarantees. Spawn and despawn are per entity. The query is per row.

const std = @import("std");
const engine = @import("engine");
const workload = @import("workload.zig");

const Position = struct { x: f32 = 0, y: f32 = 0 };
const Velocity = struct { x: f32 = 1, y: f32 = 2 };

const entity_counts = [_]usize{ 1_000, 10_000, 100_000 };
const quick_entity_counts = [_]usize{1_000};
/// Query rows per sample, for every size: passes = rows / entities.
const rows_per_sample = 1_000_000;
const quick_rows_per_sample = 100_000;

/// Nanoseconds per entity (spawn and despawn) and per row (query). The counts are the checked totals of one sample.
const Sample = struct {
    spawn_ns: f64,
    query_ns: f64,
    despawn_ns: f64,
    spawned: u64,
    rows: u64,
    despawned: u64,
};

fn runSample(allocator: std.mem.Allocator, io: std.Io, entities: usize, passes: usize) !Sample {
    var world = engine.World.init(allocator, .{ .index = 5, .generation = 1 });
    defer world.deinit();
    _ = try world.registerComponent(Position);
    _ = try world.registerComponent(Velocity);

    const handles = try allocator.alloc(engine.EntityHandle, entities);
    defer allocator.free(handles);

    const t_spawn = std.Io.Clock.now(.awake, io);
    for (handles, 0..) |*handle, i| {
        handle.* = try world.spawn();
        try world.set(handle.*, Position, .{ .x = @floatFromInt(i), .y = 0 });
        try world.set(handle.*, Velocity, .{ .x = 60.0, .y = 30.0 });
    }
    const spawn_ns = workload.nsToF64(workload.elapsedNs(io, t_spawn));

    var alive: u64 = 0;
    for (handles) |handle| {
        if (world.isAlive(handle)) alive += 1;
    }
    try workload.expectChecksum("ecs spawned entity count", alive, entities);

    var rows: u64 = 0;
    const t_query = std.Io.Clock.now(.awake, io);
    for (0..passes) |_| {
        var q = try world.query(.{ .write = .{Position}, .read = .{Velocity} });
        defer q.deinit();
        while (q.next()) |row| {
            const p = row.write(Position);
            const v = row.read(Velocity);
            p.x += v.x * 0.016;
            p.y += v.y * 0.016;
            rows += 1;
        }
    }
    const query_ns = workload.nsToF64(workload.elapsedNs(io, t_query));
    try workload.expectChecksum("ecs query rows", rows, @as(u64, passes) * entities);

    const t_despawn = std.Io.Clock.now(.awake, io);
    var despawned: u64 = 0;
    for (handles) |handle| {
        if (try world.despawn(handle)) despawned += 1;
    }
    const despawn_ns = workload.nsToF64(workload.elapsedNs(io, t_despawn));
    try workload.expectChecksum("ecs despawned entity count", despawned, entities);

    var left: u64 = 0;
    var empty = try world.query(.{ .read = .{Position} });
    defer empty.deinit();
    while (empty.next()) |_| left += 1;
    try workload.expectChecksum("ecs rows after despawn", left, 0);

    return .{
        .spawn_ns = spawn_ns / @as(f64, @floatFromInt(entities)),
        .query_ns = query_ns / @as(f64, @floatFromInt(rows)),
        .despawn_ns = despawn_ns / @as(f64, @floatFromInt(entities)),
        .spawned = alive,
        .rows = rows,
        .despawned = despawned,
    };
}

/// Prints the ECS scale rows: spawn, query and despawn for each entity count.
pub fn run(allocator: std.mem.Allocator, io: std.Io, options: workload.Options) !void {
    const counts: []const usize = if (options.quick) &quick_entity_counts else &entity_counts;
    const rows_budget: usize = if (options.quick) quick_rows_per_sample else rows_per_sample;

    workload.printSection("21. ECS scale: spawn (2 components), query (write Position, read Velocity), despawn");
    for (counts) |entities| {
        const passes = @max(1, rows_budget / entities);
        var spawn_ns: [workload.samples]f64 = undefined;
        var query_ns: [workload.samples]f64 = undefined;
        var despawn_ns: [workload.samples]f64 = undefined;
        var last: Sample = undefined;
        for (0..workload.samples + 1) |sample| {
            const result = try runSample(allocator, io, entities, passes);
            if (sample > 0) {
                spawn_ns[sample - 1] = result.spawn_ns;
                query_ns[sample - 1] = result.query_ns;
                despawn_ns[sample - 1] = result.despawn_ns;
            }
            last = result;
        }

        var name_buf: [64]u8 = undefined;
        const spawn_name = try std.fmt.bufPrint(&name_buf, "spawn+2 set, {d} entities", .{entities});
        workload.printRow(workload.summarize(spawn_name, entities, 0, &spawn_ns, last.spawned));
        const query_name = try std.fmt.bufPrint(&name_buf, "query, {d} entities x {d} passes", .{ entities, passes });
        workload.printRow(workload.summarize(query_name, last.rows, 0, &query_ns, last.rows));
        const despawn_name = try std.fmt.bufPrint(&name_buf, "despawn, {d} entities", .{entities});
        workload.printRow(workload.summarize(despawn_name, entities, 0, &despawn_ns, last.despawned));
    }
    std.debug.print("   per-entity rows: ns/op is one entity (spawn, despawn) or one row visited (query)\n", .{});
}
