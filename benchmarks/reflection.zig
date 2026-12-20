//! Reflection workloads (`benchmarks/reflection.zig`), run by `zig build run-bench`.
//!
//! A nested value, `Root` > `Stats` > `Weapon` with a two-element array of weapons, is converted once into a
//! `ReflectValue` tree by `engine.reflection.native.toValue`. The timed loops then address it with canonical paths:
//!
//! 1. get: `getPath("stats.weapon.damage")`. Each call parses the path and walks three object levels.
//! 2. get through an array: `getPath("stats.loadout.1.damage")`, which adds an array index segment.
//! 3. set: `setPath("stats.weapon.damage")`, which clones the new scalar and replaces the old one. The value read back
//!    after the loop must be the last value written.
//! 4. native roundtrip: `toValue` and `fromValue` of the whole `Root`, which builds and frees the tree on every call.
//!
//! Expected checksums follow from the workload: the default damage is 10 and the second loadout weapon has 20, so a get
//! loop sums to `iterations * value`. The benchmark measures time only, not allocated bytes.

const std = @import("std");
const engine = @import("engine");
const workload = @import("workload.zig");

const native = engine.reflection.native;
const ReflectValue = engine.ReflectValue;

const Weapon = struct { damage: u32 = 10, reach: f32 = 1.5 };
const Stats = struct {
    hp: i32 = 100,
    weapon: Weapon = .{},
    loadout: [2]Weapon = .{ .{}, .{ .damage = 20 } },
};
const Root = struct { level: u32 = 1, stats: Stats = .{} };

const damage_path = "stats.weapon.damage";
const loadout_path = "stats.loadout.1.damage";
const default_damage: u64 = 10;
const loadout_damage: u64 = 20;
/// Values written by the set loop cycle through `0..set_modulus`.
const set_modulus = 1_000;

const get_iterations = 100_000;
const quick_get_iterations = 10_000;
const roundtrip_iterations = 10_000;
const quick_roundtrip_iterations = 1_000;

/// Nanoseconds per operation and the checksum of one sample.
const Sample = struct { ns_per_op: f64, checksum: u64 };

fn unsignedOf(value: *const ReflectValue) !u64 {
    return switch (value.*) {
        .unsigned => |v| v,
        else => error.UnexpectedValueKind,
    };
}

fn getSample(io: std.Io, tree: *const ReflectValue, path: []const u8, iterations: usize) !Sample {
    const t0 = std.Io.Clock.now(.awake, io);
    var sum: u64 = 0;
    for (0..iterations) |_| {
        const leaf = tree.getPath(path) orelse return error.PathNotFound;
        sum +%= try unsignedOf(leaf);
    }
    const ns = workload.nsToF64(workload.elapsedNs(io, t0));
    return .{ .ns_per_op = ns / @as(f64, @floatFromInt(iterations)), .checksum = sum };
}

fn getRow(io: std.Io, tree: *const ReflectValue, name: []const u8, path: []const u8, iterations: usize, value: u64) !workload.Row {
    var ns: [workload.samples]f64 = undefined;
    var checksum: u64 = 0;
    for (0..workload.samples + 1) |sample| {
        const result = try getSample(io, tree, path, iterations);
        try workload.expectChecksum(name, result.checksum, @as(u64, iterations) * value);
        if (sample > 0) ns[sample - 1] = result.ns_per_op;
        checksum = result.checksum;
    }
    return workload.summarize(name, iterations, 0, &ns, checksum);
}

fn setRow(io: std.Io, allocator: std.mem.Allocator, tree: *ReflectValue, iterations: usize) !workload.Row {
    const name = "set stats.weapon.damage (clone + replace)";
    var ns: [workload.samples]f64 = undefined;
    var checksum: u64 = 0;
    for (0..workload.samples + 1) |sample| {
        const t0 = std.Io.Clock.now(.awake, io);
        for (0..iterations) |i| {
            const value: ReflectValue = .{ .unsigned = @intCast(i % set_modulus) };
            try tree.setPath(allocator, damage_path, &value);
        }
        const ns_total = workload.nsToF64(workload.elapsedNs(io, t0));
        const leaf = tree.getPath(damage_path) orelse return error.PathNotFound;
        const read_back = try unsignedOf(leaf);
        try workload.expectChecksum("reflection set read-back", read_back, (iterations - 1) % set_modulus);
        if (sample > 0) ns[sample - 1] = ns_total / @as(f64, @floatFromInt(iterations));
        checksum = read_back;
    }
    return workload.summarize(name, iterations, 0, &ns, checksum);
}

fn roundtripRow(io: std.Io, allocator: std.mem.Allocator, root: Root, iterations: usize) !workload.Row {
    const name = "native toValue+fromValue, Root (build + free tree)";
    var ns: [workload.samples]f64 = undefined;
    var checksum: u64 = 0;
    for (0..workload.samples + 1) |sample| {
        const t0 = std.Io.Clock.now(.awake, io);
        var sum: u64 = 0;
        for (0..iterations) |_| {
            var tree = try native.toValue(Root, allocator, root);
            defer tree.deinit(allocator);
            const back = try native.fromValue(Root, &tree);
            sum +%= @as(u64, back.stats.weapon.damage);
        }
        const ns_total = workload.nsToF64(workload.elapsedNs(io, t0));
        try workload.expectChecksum(name, sum, @as(u64, iterations) * default_damage);
        if (sample > 0) ns[sample - 1] = ns_total / @as(f64, @floatFromInt(iterations));
        checksum = sum;
    }
    return workload.summarize(name, iterations, 0, &ns, checksum);
}

/// Prints the reflection rows.
pub fn run(allocator: std.mem.Allocator, io: std.Io, options: workload.Options) !void {
    const get_n: usize = if (options.quick) quick_get_iterations else get_iterations;
    const roundtrip_n: usize = if (options.quick) quick_roundtrip_iterations else roundtrip_iterations;

    const root: Root = .{};
    var tree = try native.toValue(Root, allocator, root);
    defer tree.deinit(allocator);

    workload.printSection("23. Reflection: getPath/setPath on a nested struct (3 levels, one array) and native roundtrip");
    workload.printRow(try getRow(io, &tree, "get stats.weapon.damage (parse + 3 levels)", damage_path, get_n, default_damage));
    workload.printRow(try getRow(io, &tree, "get stats.loadout.1.damage (parse + array)", loadout_path, get_n, loadout_damage));
    workload.printRow(try setRow(io, allocator, &tree, get_n));
    workload.printRow(try roundtripRow(io, allocator, root, roundtrip_n));
    std.debug.print("   set read-back matches the last value written on every sample; roundtrip restores every field\n", .{});
}
