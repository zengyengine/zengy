//! Deterministic headless CellStreamer activation and teardown budget workload.

const std = @import("std");
const engine = @import("engine");
const prefab = @import("prefab");
const workload = @import("workload.zig");

const region_count = 2;
const entities_per_region = 256;
const max_ticks = 256;

const TickSample = struct { ns: f64, operations: usize, entities: usize };

fn makePrefab(allocator: std.mem.Allocator, count: usize) !prefab.Prefab {
    var result = prefab.Prefab.init(allocator);
    errdefer result.deinit();
    var id_buf: [24]u8 = undefined;
    var parent_buf: [24]u8 = undefined;
    for (0..count) |i| {
        const id = try std.fmt.bufPrint(&id_buf, "e{d}", .{i});
        const parent = if (i == 0) null else try std.fmt.bufPrint(&parent_buf, "e{d}", .{@as(usize, (i - 1) / 8)});
        try result.addEntity(id, parent);
    }
    return result;
}

fn runPass(allocator: std.mem.Allocator, io: std.Io) !struct { ticks: []TickSample, tick_count: usize, checksum: u64 } {
    var world = engine.World.init(allocator, .{ .index = 72, .generation = 1 });
    defer world.deinit();
    var streamer = prefab.streaming.CellStreamer.init(allocator);
    defer streamer.deinit();
    var registry = engine.TypeRegistry.init(allocator);
    defer registry.deinit();

    const parent_id: prefab.streaming.RegionId = 100;
    const child_id: prefab.streaming.RegionId = 101;
    try streamer.defineRegion(.{ .id = parent_id, .scene_uri = "bench://parent" });
    try streamer.defineRegion(.{ .id = child_id, .scene_uri = "bench://child", .dependencies = &.{parent_id} });
    const ids = [_]prefab.streaming.RegionId{ parent_id, child_id };
    for (ids) |id| {
        var scene = try makePrefab(allocator, entities_per_region);
        defer scene.deinit();
        const token = try streamer.requestRegion(id);
        // Publishing is only valid for a preparation generation that has claimed its
        // worker ticket. Even this synchronous benchmark must exercise that lifecycle.
        var ticket = try streamer.preparationTicket(token);
        defer ticket.deinit();
        const plan = try prefab.prepare(allocator, &registry, &scene, .{});
        if (!try streamer.publishPrepared(token, plan, .{})) return error.PreparationRejected;
    }

    var ticks = try allocator.alloc(TickSample, max_ticks);
    errdefer allocator.free(ticks);
    var tick_count: usize = 0;
    var checksum: u64 = 0;
    while (tick_count < max_ticks and streamer.state(child_id) != .active) : (tick_count += 1) {
        const start = std.Io.Clock.now(.awake, io);
        const report = try streamer.update(&world, io, .{ .max_entities = 16, .max_operations = 32, .max_work_ns = 0 });
        ticks[tick_count] = .{
            .ns = workload.nsToF64(workload.elapsedNs(io, start)),
            .operations = report.operations,
            .entities = report.spawned_entities + report.despawned_entities,
        };
        checksum +%= @as(u64, @intCast(report.spawned_entities)) *% 131 +% @as(u64, @intCast(report.operations));
    }
    if (streamer.state(child_id) != .active or world.entity_count != region_count * entities_per_region) return error.StreamingDidNotActivate;
    try workload.expectChecksum("stream owned entities", @intCast(streamer.resourceCounts().owned_entities), region_count * entities_per_region);

    if (!streamer.beginUnload(child_id)) return error.UnloadRejected;
    while (tick_count < max_ticks and streamer.state(child_id) != .unloaded) : (tick_count += 1) {
        const start = std.Io.Clock.now(.awake, io);
        const report = try streamer.update(&world, io, .{ .max_entities = 16, .max_operations = 32, .max_work_ns = 0 });
        ticks[tick_count] = .{
            .ns = workload.nsToF64(workload.elapsedNs(io, start)),
            .operations = report.operations,
            .entities = report.spawned_entities + report.despawned_entities,
        };
        checksum +%= @as(u64, @intCast(report.despawned_entities)) *% 257 +% @as(u64, @intCast(report.operations));
    }
    if (streamer.state(child_id) != .unloaded or !streamer.beginUnload(parent_id)) return error.UnloadRejected;
    while (tick_count < max_ticks and world.entity_count != 0) : (tick_count += 1) {
        const start = std.Io.Clock.now(.awake, io);
        const report = try streamer.update(&world, io, .{ .max_entities = 16, .max_operations = 32, .max_work_ns = 0 });
        ticks[tick_count] = .{
            .ns = workload.nsToF64(workload.elapsedNs(io, start)),
            .operations = report.operations,
            .entities = report.spawned_entities + report.despawned_entities,
        };
        checksum +%= @as(u64, @intCast(report.despawned_entities)) *% 257 +% @as(u64, @intCast(report.operations));
    }
    if (world.entity_count != 0 or streamer.resourceCounts().owned_entities != 0) return error.StreamingDidNotUnload;
    return .{ .ticks = ticks, .tick_count = tick_count, .checksum = checksum };
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, options: workload.Options) !void {
    const repetitions: usize = if (options.quick) 3 else 7;
    var all_ticks: std.ArrayList(f64) = .empty;
    defer all_ticks.deinit(allocator);
    var checksum: u64 = 0;
    var update_operations: usize = 0;
    var moved_entities: usize = 0;
    var total_ticks: usize = 0;
    for (0..repetitions) |_| {
        const pass = try runPass(allocator, io);
        defer allocator.free(pass.ticks);
        for (pass.ticks[0..pass.tick_count]) |tick| try all_ticks.append(allocator, tick.ns);
        for (pass.ticks[0..pass.tick_count]) |tick| {
            update_operations += tick.operations;
            moved_entities += tick.entities;
        }
        total_ticks += pass.tick_count;
        if (checksum != 0 and checksum != pass.checksum) return error.NonDeterministicChecksum;
        checksum = pass.checksum;
    }
    workload.printSection("28. CellStreamer deterministic headless budgeted activation and unload, 2 regions x 256 entities, 16 entity/frame budget");
    workload.printRow(workload.summarize("stream update tick", @intCast(total_ticks), region_count * entities_per_region, all_ticks.items, checksum));
    std.debug.print("   budget totals: updates={d}, operations={d}, entity changes={d}; zero work-time limit for deterministic cap testing\n", .{ total_ticks, update_operations, moved_entities });
}
