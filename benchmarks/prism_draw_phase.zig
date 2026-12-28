//! Extension draw-phase workloads (`benchmarks/prism_draw_phase.zig`): queueing, sorting and recording
//! the items of one transparent view, headless. One case batches into a single instanced draw, the other
//! alternates pipelines so that nothing merges.

const std = @import("std");
const prism = @import("prism");
const graphics = @import("graphics");
const workload = @import("workload.zig");

const repetitions: usize = 32;

const Case = struct { items: u32, pipelines: u32, name: []const u8 };

const full_cases = [_]Case{
    .{ .items = 1_000, .pipelines = 1, .name = "transparent phase 1k batched" },
    .{ .items = 1_000, .pipelines = 2, .name = "transparent phase 1k unbatched" },
    .{ .items = 10_000, .pipelines = 1, .name = "transparent phase 10k batched" },
    .{ .items = 10_000, .pipelines = 2, .name = "transparent phase 10k unbatched" },
};
const quick_cases = [_]Case{
    .{ .items = 100, .pipelines = 1, .name = "transparent phase 100 batched quick" },
    .{ .items = 100, .pipelines = 2, .name = "transparent phase 100 unbatched quick" },
};

fn sample(collector: *prism.draw_phase.DrawCollector, recorder: *graphics.gpu.CommandRecorder, case: Case) !prism.draw_phase.PhaseStats {
    collector.reset();
    for (0..case.items) |i| {
        const index: u32 = @intCast(i);
        // Instance ranges follow the back-to-front order, so equal state merges.
        try collector.add(.{
            .pipeline = .{ .index = 1 + index % case.pipelines, .generation = 1 },
            .draw = .{ .vertices = .{ .vertex_count = 6, .first_instance = index } },
            .position = .{ 0, 0, -@as(f32, @floatFromInt(case.items - index)) },
        });
    }
    collector.sort(.transparent, .{ 0, 0, 0 }, .{ 0, 0, -1 });
    recorder.reset();
    try recorder.beginRenderPass(.{});
    const stats = try collector.record(recorder);
    try recorder.endRenderPass();
    return stats;
}

/// Times each case and checks how many draws it records.
pub fn run(allocator: std.mem.Allocator, io: std.Io, options: workload.Options) !void {
    workload.printSection("30. Prism extension draw phase: queue, sort and record, headless");
    for (if (options.quick) &quick_cases else &full_cases) |case| {
        var collector = prism.draw_phase.DrawCollector.init(allocator);
        defer collector.deinit();
        var recorder = graphics.gpu.CommandRecorder.init(allocator);
        defer recorder.deinit();
        var ns: [workload.samples]f64 = undefined;
        var draws: usize = 0;
        for (0..workload.samples + 1) |index| {
            var elapsed: f64 = 0;
            for (0..repetitions) |_| {
                const start = std.Io.Clock.now(.awake, io);
                draws = (try sample(&collector, &recorder, case)).draws;
                elapsed += workload.nsToF64(workload.elapsedNs(io, start));
            }
            if (index > 0) ns[index - 1] = elapsed / @as(f64, @floatFromInt(repetitions));
        }
        const expected: usize = if (case.pipelines == 1) 1 else case.items;
        try workload.expectChecksum(case.name, draws, expected);
        workload.printRow(workload.summarize(case.name, repetitions, case.items, &ns, draws));
    }
}
