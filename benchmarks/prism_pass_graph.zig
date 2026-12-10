//! Prism render pass-graph compilation workloads (`benchmarks/prism_pass_graph.zig`).
//!
//! Measures compilation of Prism's actual all-features Forward+ graph and dependency-ordered synthetic graphs.
//! The synthetic chain scales graph size without requiring a GPU or a window. Each timed operation compiles one
//! existing graph, checks every compiled pass index against the independent expected order, and contributes a
//! deterministic checksum.

const std = @import("std");
const prism = @import("prism");
const workload = @import("workload.zig");

const PassGraph = prism.pass_graph.PassGraph;
const PassResourceAccess = prism.pass_graph.PassResourceAccess;

const compile_repetitions: usize = 64;

const Config = struct { pass_count: usize, name: []const u8 };

const full_graphs = [_]Config{
    .{ .pass_count = 16, .name = "pass graph chain 16" },
    .{ .pass_count = 64, .name = "pass graph chain 64" },
    .{ .pass_count = 256, .name = "pass graph chain 256" },
    .{ .pass_count = 1_024, .name = "pass graph chain 1024" },
};
const quick_graphs = [_]Config{
    .{ .pass_count = 8, .name = "pass graph chain 8 quick" },
    .{ .pass_count = 32, .name = "pass graph chain 32 quick" },
    .{ .pass_count = 128, .name = "pass graph chain 128 quick" },
};

fn graphConfig(quick: bool) []const Config {
    return if (quick) &quick_graphs else &full_graphs;
}

fn expectedOrderWord(pass_count: usize) u64 {
    var word: u64 = 0x5052_4953_4D31;
    for (0..pass_count) |index| {
        word = (word ^ @as(u64, @intCast(index))) *% 0x100000001b3;
        word ^= word >> 31;
    }
    return word;
}

fn compiledOrderWord(schedule: *const prism.pass_graph.CompiledSchedule, pass_count: usize) !u64 {
    if (schedule.order.len != pass_count) return error.CompiledPassCount;
    var word: u64 = 0x5052_4953_4D31;
    for (schedule.order, 0..) |index, expected| {
        if (index != expected) return error.CompiledPassOrder;
        word = (word ^ @as(u64, @intCast(index))) *% 0x100000001b3;
        word ^= word >> 31;
    }
    return word;
}

/// Builds a real PassGraph with a single external input and one producer dependency per pass.
/// The arena owns descriptor names and access slices as well as graph storage.
fn buildChainGraph(arena: *std.heap.ArenaAllocator, pass_count: usize) !PassGraph {
    const allocator = arena.allocator();
    var graph = PassGraph.init(allocator);
    errdefer graph.deinit();

    const resource_names = try allocator.alloc([]const u8, pass_count + 1);
    for (resource_names, 0..) |*name, index| name.* = try std.fmt.allocPrint(allocator, "bench_prism_chain_resource_{d}", .{index});
    for (resource_names, 0..) |name, index| {
        _ = try graph.declareResource(.{ .name = name, .external_initial_state = index == 0 });
    }

    const accesses = try allocator.alloc([2]PassResourceAccess, pass_count);
    for (accesses, 0..) |*pair, index| {
        pair.* = .{
            .{ .resource = @intCast(index), .usage = .read },
            .{ .resource = @intCast(index + 1), .usage = .write, .load_op = .dont_care },
        };
        const name = try std.fmt.allocPrint(allocator, "bench_prism_chain_pass_{d:0>4}", .{index});
        _ = try graph.addPass(.{ .name = name, .kind = .custom, .scope = .frame, .accesses = &pair.* });
    }
    return graph;
}

fn compileChainSample(allocator: std.mem.Allocator, io: std.Io, pass_count: usize, name: []const u8) !workload.Row {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer {
        arena.deinit();
    }
    var graph = try buildChainGraph(&arena, pass_count);
    defer graph.deinit();
    var ns: [workload.samples]f64 = undefined;
    const expected = expectedOrderWord(pass_count);
    var sample_checksum: u64 = 0;
    for (0..workload.samples + 1) |sample| {
        var checksum: u64 = 0;
        var elapsed: f64 = 0;
        for (0..compile_repetitions) |_| {
            const start = std.Io.Clock.now(.awake, io);
            var schedule = try graph.compile(allocator);
            errdefer schedule.deinit();
            elapsed += workload.nsToF64(workload.elapsedNs(io, start));
            const actual = try compiledOrderWord(&schedule, pass_count);
            schedule.deinit();
            try workload.expectChecksum("Prism pass graph order", actual, expected);
            checksum +%= actual;
        }
        if (sample > 0) ns[sample - 1] = elapsed / @as(f64, @floatFromInt(compile_repetitions));
        sample_checksum = checksum;
    }
    const expected_sample = expected *% @as(u64, @intCast(compile_repetitions));
    try workload.expectChecksum("Prism pass graph sample", sample_checksum, expected_sample);
    return workload.summarize(name, compile_repetitions, pass_count, &ns, sample_checksum);
}

fn defaultGraphSample(allocator: std.mem.Allocator, io: std.Io) !workload.Row {
    var graph = try prism.buildDefaultForwardPlusGraph(allocator, .{
        .enable_shadows = true,
        .enable_local_shadows = true,
        .enable_dynamic_gi = true,
        .enable_ssao = true,
        .enable_screen_transport = true,
        .enable_volumetric = true,
        .enable_taa = true,
        .enable_motion_blur = true,
        .enable_depth_of_field = true,
        .enable_auto_exposure = true,
        .enable_bloom = true,
    });
    defer graph.deinit();

    var ns: [workload.samples]f64 = undefined;
    const expected_passes = graph.passes.items.len;
    const expected = expectedOrderWord(expected_passes);
    var sample_checksum: u64 = 0;
    for (0..workload.samples + 1) |sample| {
        var checksum: u64 = 0;
        var elapsed: f64 = 0;
        for (0..compile_repetitions) |_| {
            const start = std.Io.Clock.now(.awake, io);
            var schedule = try graph.compile(allocator);
            errdefer schedule.deinit();
            elapsed += workload.nsToF64(workload.elapsedNs(io, start));
            const actual = try compiledOrderWord(&schedule, expected_passes);
            schedule.deinit();
            try workload.expectChecksum("Prism Forward+ pass graph", actual, expected);
            checksum +%= actual;
        }
        if (sample > 0) ns[sample - 1] = elapsed / @as(f64, @floatFromInt(compile_repetitions));
        sample_checksum = checksum;
    }
    try workload.expectChecksum("Prism Forward+ graph sample", sample_checksum, expected *% @as(u64, @intCast(compile_repetitions)));
    return workload.summarize("Forward+ graph (14 passes)", compile_repetitions, expected_passes, &ns, sample_checksum);
}

/// Benchmarks the real Forward+ graph and increasing synthetic Prism pass graphs without GPU access.
pub fn run(allocator: std.mem.Allocator, io: std.Io, options: workload.Options) !void {
    workload.printSection("29. Prism pass graph: dependency compilation, headless");
    const default_row = try defaultGraphSample(allocator, io);
    workload.printRow(default_row);
    for (graphConfig(options.quick)) |config| workload.printRow(try compileChainSample(allocator, io, config.pass_count, config.name));
    std.debug.print("   one external input, linear producer dependencies, 64 compilations/sample; timings exclude descriptor setup\n", .{});
}

test "Prism benchmark graphs compile in deterministic dependency order without a GPU" {
    const forward_row = try defaultGraphSample(std.testing.allocator, std.testing.io);
    try std.testing.expectEqual(@as(u64, 14), forward_row.items_per_op);
    const synthetic_row = try compileChainSample(std.testing.allocator, std.testing.io, 128, "test chain");
    try std.testing.expectEqual(@as(u64, 128), synthetic_row.items_per_op);
    try std.testing.expectEqual(@as(usize, 3), graphConfig(true).len);
    try std.testing.expectEqual(@as(usize, 4), graphConfig(false).len);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chain = try buildChainGraph(&arena, 128);
    defer chain.deinit();
    var chain_schedule = try chain.compile(std.testing.allocator);
    defer chain_schedule.deinit();
    try std.testing.expectEqual(expectedOrderWord(128), try compiledOrderWord(&chain_schedule, 128));

    var forward_plus = try prism.buildDefaultForwardPlusGraph(std.testing.allocator, .{
        .enable_shadows = true,
        .enable_local_shadows = true,
        .enable_dynamic_gi = true,
        .enable_ssao = true,
        .enable_screen_transport = true,
        .enable_volumetric = true,
        .enable_taa = true,
        .enable_motion_blur = true,
        .enable_depth_of_field = true,
        .enable_auto_exposure = true,
        .enable_bloom = true,
    });
    defer forward_plus.deinit();
    var forward_schedule = try forward_plus.compile(std.testing.allocator);
    defer forward_schedule.deinit();
    try std.testing.expectEqual(@as(usize, 14), forward_plus.passes.items.len);
    try std.testing.expectEqual(expectedOrderWord(14), try compiledOrderWord(&forward_schedule, 14));
}
