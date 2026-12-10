//! Hot reload workloads (`benchmarks/hot_reload.zig`), run by `zig build run-bench`.
//!
//! A scene of 1,000 nodes (quick mode: 100), each with a `bench.Health` and a `bench.Weapon`, is parsed from ZSN and
//! loaded into a World as a `SceneInstance`. The two authored versions differ in the weapons of the nodes with
//! `i % 100 < percent`: those have damage 11 in the changed version and 10 in the base version. So `percent` is the
//! share of nodes that a reload changes: 0%, 1%, 10% and 100%.
//!
//! Reloads alternate between the two versions, so each reload diffs against the previous authored baseline, as a save in
//! an editor does. The timed region is `SceneInstance.reload` (plan, apply and reconcile). Outside it, the weapon damage of
//! every node is read back from the World and summed, and the sum must equal what the authored version implies. A sample
//! loads a fresh instance and runs 10 reloads (quick mode: 2).

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const workload = @import("workload.zig");

const composition = scene.composition;
const Definition = composition.Definition;

const Health = struct {
    pub const reflection = .{ .namespace = "bench", .name = "Health", .version = 1 };
    current: f32 = 1,
    maximum: f32 = 1,
};

const Weapon = struct {
    pub const reflection = .{ .namespace = "bench", .name = "Weapon", .version = 1 };
    damage: u32 = 10,
};

const component_bindings = [_]composition.ComponentBinding{
    composition.componentBinding(Health),
    composition.componentBinding(Weapon),
};
const catalog: composition.Catalog = .{ .components = &component_bindings, .relations = &.{} };

const node_count = 1_000;
const quick_node_count = 100;
const reloads_per_sample = 10;
const quick_reloads_per_sample = 2;
const percents = [_]usize{ 0, 1, 10, 100 };
const base_damage: u64 = 10;
const changed_damage: u64 = 11;

/// True when node `i` has a different weapon in the changed version.
fn changesNode(i: usize, percent: usize) bool {
    return i % 100 < percent;
}

/// Number of nodes that differ between the two versions.
fn changedNodes(count: usize, percent: usize) usize {
    var changed: usize = 0;
    for (0..count) |i| {
        if (changesNode(i, percent)) changed += 1;
    }
    return changed;
}

/// Sum of the weapon damage of every node in one version, computed from the rule above and not from the reload code.
fn expectedDamageSum(count: usize, percent: usize, changed: bool) u64 {
    var sum: u64 = 0;
    for (0..count) |i| {
        sum += if (changed and changesNode(i, percent)) changed_damage else base_damage;
    }
    return sum;
}

/// ZSN source of one version of the scene. Caller frees it.
fn sceneText(allocator: std.mem.Allocator, count: usize, percent: usize, changed: bool) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    try text.appendSlice(allocator, "zsn 1;\nscene Bench {\n");
    for (0..count) |i| {
        const damage: u64 = if (changed and changesNode(i, percent)) changed_damage else base_damage;
        const line = try std.fmt.allocPrint(
            allocator,
            "    entity n{d} {{ bench.Health@1 {{ current: 100, maximum: 100 }} bench.Weapon@1 {{ damage: {d} }} }}\n",
            .{ i, damage },
        );
        defer allocator.free(line);
        try text.appendSlice(allocator, line);
    }
    try text.appendSlice(allocator, "}\n");
    return text.toOwnedSlice(allocator);
}

/// Sum of the weapon damage of the instance nodes, read back from the World.
fn weaponSum(world: *const engine.World, entities: []const engine.EntityHandle) !u64 {
    var sum: u64 = 0;
    for (entities) |entity| {
        const weapon = world.getConst(entity, Weapon) orelse return error.MissingComponent;
        sum += weapon.damage;
    }
    return sum;
}

/// Nanoseconds per reload and the checksum (the sum of every reload's weapon damage) of one sample.
const Sample = struct { ns_per_op: f64, checksum: u64 };

fn runSample(
    allocator: std.mem.Allocator,
    io: std.Io,
    base: *const Definition,
    changed: *const Definition,
    reloads: usize,
    expect_base: u64,
    expect_changed: u64,
) !Sample {
    var world = engine.World.init(allocator, .{ .index = 10, .generation = 1 });
    defer world.deinit();
    // Declared after `world`, so it is released first: a relation set must detach before its World is freed.
    var relations = engine.relationships.Registry.init(allocator);
    defer relations.deinit();
    const ctx: composition.LoadContext = .{ .world = &world, .relations = &relations, .catalog = &catalog };

    var instance = try composition.load(allocator, ctx, base);
    defer instance.deinit();

    var total_ns: f64 = 0;
    var checksum: u64 = 0;
    for (0..reloads) |index| {
        const to_changed = index % 2 == 0;
        const next: *const Definition = if (to_changed) changed else base;
        const t0 = std.Io.Clock.now(.awake, io);
        try instance.reload(ctx, next, .{}, null);
        total_ns += workload.nsToF64(workload.elapsedNs(io, t0));

        const sum = try weaponSum(&world, instance.entities);
        try workload.expectChecksum("hot reload weapon damage sum", sum, if (to_changed) expect_changed else expect_base);
        checksum +%= sum;
    }
    try workload.expectChecksum("hot reload revision", instance.revision, @as(u64, reloads));
    return .{ .ns_per_op = total_ns / @as(f64, @floatFromInt(reloads)), .checksum = checksum };
}

/// Prints the hot reload rows, one per share of changed nodes.
pub fn run(allocator: std.mem.Allocator, io: std.Io, options: workload.Options) !void {
    const count: usize = if (options.quick) quick_node_count else node_count;
    const reloads: usize = if (options.quick) quick_reloads_per_sample else reloads_per_sample;

    workload.printSection("25. Hot reload: SceneInstance.reload with diff (Health, Weapon), share of changed nodes");
    for (percents) |percent| {
        const base_text = try sceneText(allocator, count, percent, false);
        defer allocator.free(base_text);
        const changed_text = try sceneText(allocator, count, percent, true);
        defer allocator.free(changed_text);

        var base = try composition.zsn.parse(allocator, base_text, &catalog, .{}, null);
        defer base.deinit();
        var changed = try composition.zsn.parse(allocator, changed_text, &catalog, .{}, null);
        defer changed.deinit();

        const expect_base = expectedDamageSum(count, percent, false);
        const expect_changed = expectedDamageSum(count, percent, true);
        const expected_checksum = @as(u64, reloads / 2) * (expect_base + expect_changed);

        var ns: [workload.samples]f64 = undefined;
        var checksum: u64 = 0;
        for (0..workload.samples + 1) |sample| {
            const result = try runSample(allocator, io, &base, &changed, reloads, expect_base, expect_changed);
            try workload.expectChecksum("hot reload checksum", result.checksum, expected_checksum);
            if (sample > 0) ns[sample - 1] = result.ns_per_op;
            checksum = result.checksum;
        }

        var name_buf: [96]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "reload, {d} nodes, {d}% changed ({d} nodes)", .{ count, percent, changedNodes(count, percent) });
        workload.printRow(workload.summarize(name, reloads, count, &ns, checksum));
    }
    std.debug.print("   every reload leaves the World at the authored damage of each node; changed nodes alternate 10 <-> 11\n", .{});
}
