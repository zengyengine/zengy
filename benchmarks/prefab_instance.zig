//! Prefab instance workloads (`benchmarks/prefab_instance.zig`), run by `zig build run-bench`.
//!
//! A prefab of 100 or 1,000 entities in a tree with eight children per parent. Every entity has two components,
//! `game.Stats` (hp, armor) and `game.Tag` (id), encoded through `Prefab.addComponent`. The benchmark times the two
//! steps of an instance, separately:
//!
//! - prepare: `prefab.prepare` decodes and validates the prefab and builds the instance plan. It reads the
//!   `TypeRegistry` and the prefab, and never the World.
//! - commit: `prefab.commit` registers the component kinds, spawns every entity, writes the components and links the
//!   hierarchy into the World.
//!
//! Each sample builds a fresh World and repeats prepare and commit with a fixed budget of entities (quick mode: a tenth
//! of it), then despawns the instance. The checksum is the sum of the hp values read back from the committed entities,
//! which the workload knows in advance (entity `i` has hp `i + 1`). Each committed instance must hold every entity.
//!
//! Figures are per instance (ns/op) and per entity (ns/item). Nested prefabs and external references are not measured.

const std = @import("std");
const engine = @import("engine");
const prefab = @import("prefab");
const workload = @import("workload.zig");

const fanout = 8;
const entity_counts = [_]usize{ 100, 1_000 };
const quick_entity_counts = [_]usize{100};
/// Entities committed per sample, for every size: repetitions = budget / entities.
const entities_per_sample = 20_000;
const quick_entities_per_sample = 2_000;

/// Nanoseconds per instance for prepare and commit, and the checksum of one sample.
const Sample = struct { prepare_ns: f64, commit_ns: f64, checksum: u64 };

/// Builds a prefab with `count` entities in a heap-shaped tree, each with one `Stats` and one `Tag` component.
fn buildPrefab(allocator: std.mem.Allocator, stats: engine.ComponentSchema, tag: engine.ComponentSchema, count: usize) !prefab.Prefab {
    var pf = prefab.Prefab.init(allocator);
    errdefer pf.deinit();
    var id_buf: [24]u8 = undefined;
    var parent_buf: [24]u8 = undefined;
    for (0..count) |i| {
        const id = try std.fmt.bufPrint(&id_buf, "e{d}", .{i});
        const parent: ?[]const u8 = if (i == 0) null else try std.fmt.bufPrint(&parent_buf, "e{d}", .{(i - 1) / fanout});
        try pf.addEntity(id, parent);

        var stats_bytes = std.mem.zeroes([32]u8);
        try engine.TypeRegistry.setField(stats, stats_bytes[0..stats.byte_size], "hp", .{ .i32_t = @intCast(i + 1) });
        try engine.TypeRegistry.setField(stats, stats_bytes[0..stats.byte_size], "armor", .{ .f32_t = 0.5 });
        try pf.addComponent(id, stats, stats_bytes[0..stats.byte_size]);

        var tag_bytes = std.mem.zeroes([32]u8);
        try engine.TypeRegistry.setField(tag, tag_bytes[0..tag.byte_size], "id", .{ .u32_t = @intCast(i) });
        try pf.addComponent(id, tag, tag_bytes[0..tag.byte_size]);
    }
    return pf;
}

/// Sum of the hp values of the instance, read back from the World. Entity `i` of the prefab has hp `i + 1`.
fn hpSum(world: *const engine.World, handles: []const engine.EntityHandle, stats: engine.ComponentSchema) !u64 {
    const tid = engine.World.dynamicTypeId("game.Stats");
    var sum: u64 = 0;
    for (handles) |handle| {
        const bytes = world.getRawConst(handle, tid) orelse return error.MissingComponent;
        const hp = try engine.TypeRegistry.getField(stats, bytes, "hp");
        sum += @intCast(hp.i32_t);
    }
    return sum;
}

fn runSample(
    allocator: std.mem.Allocator,
    io: std.Io,
    types: *const engine.TypeRegistry,
    pf: *const prefab.Prefab,
    stats: engine.ComponentSchema,
    count: usize,
    repetitions: usize,
) !Sample {
    var world = engine.World.init(allocator, .{ .index = 9, .generation = 1 });
    defer world.deinit();

    var prepare_total: f64 = 0;
    var commit_total: f64 = 0;
    var checksum: u64 = 0;
    for (0..repetitions) |_| {
        const t_prepare = std.Io.Clock.now(.awake, io);
        var plan = try prefab.prepare(allocator, types, pf, .{});
        defer plan.deinit();
        prepare_total += workload.nsToF64(workload.elapsedNs(io, t_prepare));
        if (plan.entities.len != count) return error.WrongPlanSize;

        const t_commit = std.Io.Clock.now(.awake, io);
        var instance = try prefab.commit(allocator, &world, &plan, .{});
        defer instance.deinit();
        commit_total += workload.nsToF64(workload.elapsedNs(io, t_commit));
        if (instance.handles.len != count) return error.WrongInstanceSize;

        checksum +%= try hpSum(&world, instance.handles, stats);
        for (instance.handles) |handle| {
            if (!(try world.despawn(handle))) return error.DespawnFailed;
        }
    }
    return .{
        .prepare_ns = prepare_total / @as(f64, @floatFromInt(repetitions)),
        .commit_ns = commit_total / @as(f64, @floatFromInt(repetitions)),
        .checksum = checksum,
    };
}

/// Prints the prefab rows: prepare and commit for each prefab size.
pub fn run(allocator: std.mem.Allocator, io: std.Io, options: workload.Options) !void {
    const counts: []const usize = if (options.quick) &quick_entity_counts else &entity_counts;
    const budget: usize = if (options.quick) quick_entities_per_sample else entities_per_sample;

    var types = engine.TypeRegistry.init(allocator);
    defer types.deinit();
    const stats = try types.registerSchema("game", "Stats", 1, .blittable, &.{
        .{ .name = "hp", .field_type = .i32_t },
        .{ .name = "armor", .field_type = .f32_t },
    });
    const tag = try types.registerSchema("game", "Tag", 1, .blittable, &.{.{ .name = "id", .field_type = .u32_t }});

    workload.printSection("24. Prefab instance: prepare (plan) and commit (spawn, components, hierarchy), 2 components per entity");
    for (counts) |count| {
        var pf = try buildPrefab(allocator, stats, tag, count);
        defer pf.deinit();
        const repetitions = @max(1, budget / count);
        const expected = @as(u64, repetitions) * (@as(u64, count) * (@as(u64, count) + 1) / 2);

        var prepare_ns: [workload.samples]f64 = undefined;
        var commit_ns: [workload.samples]f64 = undefined;
        var checksum: u64 = 0;
        for (0..workload.samples + 1) |sample| {
            const result = try runSample(allocator, io, &types, &pf, stats, count, repetitions);
            try workload.expectChecksum("prefab hp sum", result.checksum, expected);
            if (sample > 0) {
                prepare_ns[sample - 1] = result.prepare_ns;
                commit_ns[sample - 1] = result.commit_ns;
            }
            checksum = result.checksum;
        }

        var name_buf: [64]u8 = undefined;
        const prepare_name = try std.fmt.bufPrint(&name_buf, "prepare, {d} entities", .{count});
        workload.printRow(workload.summarize(prepare_name, repetitions, count, &prepare_ns, checksum));
        const commit_name = try std.fmt.bufPrint(&name_buf, "commit, {d} entities", .{count});
        workload.printRow(workload.summarize(commit_name, repetitions, count, &commit_ns, checksum));
    }
}
