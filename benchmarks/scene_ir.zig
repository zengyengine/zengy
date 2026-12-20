//! Scene composition workloads (`benchmarks/scene_ir.zig`), run by `zig build run-bench`.
//!
//! The composition is a heap-shaped tree of 1,000 nodes with eight children per parent. Each node holds
//! `Health` and `Weapon` (damage = node index), and each non-root node has an `OwnedBy` relation to its parent.
//!
//! 1. Lower: `composition.instantiate` spawns the definition into a new World. Only the lowering is timed;
//!    the World and its relation registry are created beforehand. The checksum covers every entity's values
//!    and the edge count.
//! 2. Parse and write: `zsn.parse` followed by `zsn_writer.writeAlloc` on the 1,000-node document. The
//!    document was produced by the same writer, so the output must equal the input byte for byte.
//!
//! Nodes per second are derived from the median nanoseconds per operation.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const workload = @import("workload.zig");

const composition = scene.composition;

const node_count = 1_000;
const fanout = 8;
const lower_iterations = 3;
const round_trip_iterations = 5;

const Health = struct {
    pub const reflection = .{ .namespace = "bench", .name = "Health", .version = 1 };
    current: f32 = 1,
    maximum: f32 = 100,
};

const Weapon = struct {
    pub const reflection = .{ .namespace = "bench", .name = "Weapon", .version = 1 };
    damage: u32 = 10,
};

/// Relation from a child to its parent.
const OwnedBy = struct {
    pub const relationship = .{};
};

const owned_by_ref: composition.TypeRef = .{ .namespace = "bench", .name = "OwnedBy" };

const component_bindings = [_]composition.ComponentBinding{
    composition.componentBinding(Health),
    composition.componentBinding(Weapon),
};
const relation_bindings = [_]composition.RelationBinding{
    composition.relationBinding(OwnedBy, owned_by_ref),
};
const catalog: composition.Catalog = .{
    .components = &component_bindings,
    .relations = &relation_bindings,
};

/// Index of the parent of node `i`, for `i > 0`.
fn parentIndex(i: usize) usize {
    return (i - 1) / fanout;
}

/// Builds the 1,000-node definition with the code-first builder.
fn buildDefinition(allocator: std.mem.Allocator) !composition.Definition {
    // ZSN scene names are plain identifiers, so no dots here.
    var builder = try composition.Builder.init(allocator, "BenchScene");
    errdefer builder.deinit();
    const refs = try allocator.alloc(composition.NodeRef, node_count);
    defer allocator.free(refs);
    for (refs, 0..) |*ref, i| {
        var id_buf: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "n{d}", .{i});
        const parent: ?composition.NodeRef = if (i == 0) null else refs[parentIndex(i)];
        ref.* = try builder.entity(id, parent);
        try builder.component(ref.*, Health{});
        try builder.component(ref.*, Weapon{ .damage = @intCast(i) });
        if (i != 0) try builder.relation(ref.*, owned_by_ref, refs[parentIndex(i)], .{});
    }
    return builder.finish();
}

/// Nanoseconds per operation and the checksum of one sample.
const Sample = struct { ns_per_op: f64, checksum: u64 };

/// Lowers `definition` into a fresh World `lower_iterations` times, timing only `instantiate`, and checks the
/// values of every entity and the edge count.
fn lowerSample(allocator: std.mem.Allocator, io: std.Io, definition: *const composition.Definition) !Sample {
    // Sum of damage over the nodes, sum of maximum health, and the edge count.
    const expected: u64 = node_count * (node_count - 1) / 2 + 100 * node_count + (node_count - 1);

    var total_ns: f64 = 0;
    var checksum: u64 = 0;
    for (0..lower_iterations) |_| {
        var world = engine.World.init(allocator, .{ .index = 7, .generation = 1 });
        defer world.deinit();
        // Declared after `world`, so it is released first: a set must detach before its World is freed.
        var relations = engine.relationships.Registry.init(allocator);
        defer relations.deinit();

        const t0 = std.Io.Clock.now(.awake, io);
        var instance = try composition.instantiate(allocator, &world, &relations, &catalog, definition);
        total_ns += workload.nsToF64(workload.elapsedNs(io, t0));
        defer instance.deinit();

        if (instance.len() != node_count) return error.LoweredNodeCountMismatch;
        checksum = 0;
        for (instance.entities) |entity| {
            const weapon = world.getConst(entity, Weapon) orelse return error.LoweredComponentMissing;
            const health = world.getConst(entity, Health) orelse return error.LoweredComponentMissing;
            checksum +%= @as(u64, weapon.damage) + @as(u64, @intFromFloat(health.maximum));
        }
        checksum +%= try relations.count(OwnedBy);
        try workload.expectChecksum("scene lower", checksum, expected);
    }
    return .{ .ns_per_op = total_ns / lower_iterations, .checksum = checksum };
}

/// Parses `text` and writes it back `round_trip_iterations` times, timing both steps. Each output must equal
/// `text` byte for byte, and its hash is the checksum.
fn roundTripSample(allocator: std.mem.Allocator, io: std.Io, text: []const u8) !Sample {
    const expected = std.hash.Wyhash.hash(0, text);
    var total_ns: f64 = 0;
    var checksum: u64 = 0;
    for (0..round_trip_iterations) |_| {
        const t0 = std.Io.Clock.now(.awake, io);
        var parsed = try composition.zsn.parse(allocator, text, &catalog, .{}, null);
        const out = try composition.zsn_writer.writeAlloc(allocator, &catalog, &parsed, .{});
        total_ns += workload.nsToF64(workload.elapsedNs(io, t0));

        defer allocator.free(out);
        defer parsed.deinit();
        if (parsed.nodes.len != node_count) return error.ParsedNodeCountMismatch;
        if (!std.mem.eql(u8, out, text)) return error.RoundTripMismatch;
        checksum = std.hash.Wyhash.hash(0, out);
        try workload.expectChecksum("scene zsn round trip", checksum, expected);
    }
    return .{ .ns_per_op = total_ns / round_trip_iterations, .checksum = checksum };
}

/// Prints the scene IR rows.
pub fn run(allocator: std.mem.Allocator, io: std.Io) !void {
    var definition = try buildDefinition(allocator);
    defer definition.deinit();
    const text = try composition.zsn_writer.writeAlloc(allocator, &catalog, &definition, .{});
    defer allocator.free(text);

    var lower_ns: [workload.samples]f64 = undefined;
    var round_ns: [workload.samples]f64 = undefined;
    var lower_checksum: u64 = 0;
    var round_checksum: u64 = 0;
    for (0..workload.samples + 1) |sample| {
        const lowered = try lowerSample(allocator, io, &definition);
        const round = try roundTripSample(allocator, io, text);
        if (sample > 0) {
            lower_ns[sample - 1] = lowered.ns_per_op;
            round_ns[sample - 1] = round.ns_per_op;
        }
        lower_checksum = lowered.checksum;
        round_checksum = round.checksum;
    }

    workload.printSection("17. Scene IR: 1,000-node composition (Health, Weapon, OwnedBy)");
    workload.printRow(workload.summarize("lower to World (instantiate)", lower_iterations, node_count, &lower_ns, lower_checksum));
    workload.printRow(workload.summarize("ZSN parse + write (doc bytes below)", round_trip_iterations, node_count, &round_ns, round_checksum));
    std.debug.print("   ZSN document: {d} bytes, {d} nodes\n", .{ text.len, node_count });
}
