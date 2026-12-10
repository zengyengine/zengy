//! Component lifecycle hook churn benchmark (`benchmarks/component_hook_churn.zig`).

const std = @import("std");
const engine = @import("engine");
const workload = @import("workload.zig");

const HookCounts = struct {
    add: std.atomic.Value(u64) = .init(0),
    insert: std.atomic.Value(u64) = .init(0),
    replace: std.atomic.Value(u64) = .init(0),
    remove: std.atomic.Value(u64) = .init(0),
    despawn: std.atomic.Value(u64) = .init(0),
    digest: std.atomic.Value(u64) = .init(0),

    fn reset(self: *HookCounts) void {
        self.add.store(0, .monotonic);
        self.insert.store(0, .monotonic);
        self.replace.store(0, .monotonic);
        self.remove.store(0, .monotonic);
        self.despawn.store(0, .monotonic);
        self.digest.store(0, .monotonic);
    }

    fn total(self: *const HookCounts) u64 {
        return self.add.load(.monotonic) +
            self.insert.load(.monotonic) +
            self.replace.load(.monotonic) +
            self.remove.load(.monotonic) +
            self.despawn.load(.monotonic);
    }
};

var observed: HookCounts = .{};

fn record(ctx: *engine.world.ComponentHookContext, kind: engine.world.ComponentHookKind, weight: u64) void {
    std.debug.assert(ctx.kind == kind);
    const target = switch (kind) {
        .add => &observed.add,
        .insert => &observed.insert,
        .replace => &observed.replace,
        .remove => &observed.remove,
        .despawn => &observed.despawn,
    };
    _ = target.fetchAdd(1, .monotonic);
    _ = observed.digest.fetchAdd((@as(u64, ctx.entity.index) + 1) *% weight, .monotonic);
}

const Hooked = struct {
    value: u64,

    pub fn onAdd(ctx: *engine.world.ComponentHookContext) void {
        record(ctx, .add, 1);
    }

    pub fn onInsert(ctx: *engine.world.ComponentHookContext) void {
        record(ctx, .insert, 2);
    }

    pub fn onReplace(ctx: *engine.world.ComponentHookContext) void {
        record(ctx, .replace, 3);
    }

    pub fn onRemove(ctx: *engine.world.ComponentHookContext) void {
        record(ctx, .remove, 4);
    }

    pub fn onDespawn(ctx: *engine.world.ComponentHookContext) void {
        record(ctx, .despawn, 5);
    }
};

const live_entities = 10_000;
const quick_live_entities = 256;

const Sample = struct {
    ns_per_hook: f64,
    hook_count: u64,
    digest: u64,
};

fn expectedDigest(entity_count: usize) u64 {
    // Each entity produces add, insert, replace, insert, remove, add, insert, remove, and despawn callbacks.
    var sum: u64 = 0;
    for (0..entity_count) |index| sum += @as(u64, @intCast(index)) + 1;
    return sum *% 24;
}

fn runSample(allocator: std.mem.Allocator, io: std.Io, entity_count: usize) !Sample {
    observed.reset();

    var world = engine.World.init(allocator, .{ .index = 15, .generation = 1 });
    defer world.deinit();
    _ = try world.registerComponent(Hooked);

    const entities = try allocator.alloc(engine.EntityHandle, entity_count);
    defer allocator.free(entities);
    for (entities) |*entity| entity.* = try world.spawn();

    const start = std.Io.Clock.now(.awake, io);
    for (entities, 0..) |entity, index| {
        try world.set(entity, Hooked, .{ .value = @intCast(index + 1) }); // add + insert
        try world.set(entity, Hooked, .{ .value = @intCast(index + 2) }); // replace + insert
        if (!(try world.remove(entity, Hooked))) return error.HookRemoveFailed;
        try world.set(entity, Hooked, .{ .value = @intCast(index + 3) }); // add + insert
        if (!(try world.despawn(entity))) return error.HookDespawnFailed; // remove + despawn
    }
    const elapsed = workload.nsToF64(workload.elapsedNs(io, start));

    const expected_each = @as(u64, @intCast(entity_count));
    try workload.expectChecksum("component add hooks", observed.add.load(.monotonic), expected_each * 2);
    try workload.expectChecksum("component insert hooks", observed.insert.load(.monotonic), expected_each * 3);
    try workload.expectChecksum("component replace hooks", observed.replace.load(.monotonic), expected_each);
    try workload.expectChecksum("component remove hooks", observed.remove.load(.monotonic), expected_each * 2);
    try workload.expectChecksum("component despawn hooks", observed.despawn.load(.monotonic), expected_each);
    const expected_total = expected_each * 9;
    try workload.expectChecksum("component lifecycle hook total", observed.total(), expected_total);
    try workload.expectChecksum("component lifecycle hook digest", observed.digest.load(.monotonic), expectedDigest(entity_count));

    return .{
        .ns_per_hook = elapsed / @as(f64, @floatFromInt(expected_total)),
        .hook_count = expected_total,
        .digest = observed.digest.load(.monotonic),
    };
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, options: workload.Options) !void {
    const entity_count: usize = if (options.quick) quick_live_entities else live_entities;
    const expected_digest = expectedDigest(entity_count);
    const expected_hooks = @as(u64, @intCast(entity_count)) * 9;
    var samples: [workload.samples]f64 = undefined;
    var checksum: u64 = 0;

    workload.printSection("29. ECS hooks: add/insert/replace/remove/despawn lifecycle churn");
    for (0..workload.samples + 1) |sample| {
        const result = try runSample(allocator, io, entity_count);
        try workload.expectChecksum("component hook digest", result.digest, expected_digest);
        try workload.expectChecksum("component hook count", result.hook_count, expected_hooks);
        if (sample > 0) samples[sample - 1] = result.ns_per_hook;
        checksum = result.digest;
    }

    var label_buf: [64]u8 = undefined;
    const label = try std.fmt.bufPrint(&label_buf, "9 lifecycle callbacks/entity ({d} entities)", .{entity_count});
    workload.printRow(workload.summarize(label, expected_hooks, 0, &samples, checksum));
    std.debug.print("   per-kind callback counts and entity-index digest verified for every sample\n", .{});
}

test "component hook churn reports every lifecycle event exactly once" {
    const result = try runSample(std.testing.allocator, std.testing.io, 3);
    try std.testing.expectEqual(@as(u64, 27), result.hook_count);
    try std.testing.expectEqual(expectedDigest(3), result.digest);
    try std.testing.expect(result.ns_per_hook >= 0);
}
