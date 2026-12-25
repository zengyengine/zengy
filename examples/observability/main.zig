//! Headless metrics, profiling and inspection (`examples/observability/main.zig`).
//!
//! A small simulation that measures itself through public APIs only:
//! - `ObservabilityPlugin` publishes the engine metrics and records a span per system.
//! - `SpawnerPlugin` adds a metric and a span of its own.
//! - A reflected resource is read, watched and changed between frames.
//! - The recorded frames become a trace for https://ui.perfetto.dev or `chrome://tracing`.
//!
//! Run with: `zig build run-observability`, or `zig build run-observability -- trace.json` to write the trace.

const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;
const observability = @import("observability");

const Position = struct { x: f32 = 0 };

/// Settings a tool may change while the simulation runs.
const SpawnSettings = struct {
    pub const reflection = .{
        .namespace = "example",
        .name = "SpawnSettings",
        .version = 1,
        .fields = .{
            .per_frame = .{ .script_visible = true, .min = 0, .max = 64, .label = "Spawned per frame" },
            .total = .{ .script_visible = true, .read_only = true },
        },
    };
    per_frame: u32 = 2,
    total: u32 = 0,
};

const SpawnerPlugin = struct {
    pub const id = "example.spawner";
    pub const dependencies = .{observability.ObservabilityPlugin};

    const State = struct { spawned: engine.MetricId };

    pub fn build(app: *engine.App) !void {
        try app.resources.insert(SpawnSettings, .{});
        try app.registerReflectedResource(SpawnSettings);
        // The metric belongs to this plugin and disappears with it.
        const spawned = try app.registerPluginMetric(.{ .name = "example/spawned", .description = "Entities spawned in a frame", .unit = .count });
        try app.resources.insert(State, .{ .spawned = spawned });
        _ = try app.registerComponent(Position);
        try app.addSystem(.{ .name = "example.spawn", .stage = .update, .run = spawn });
        try app.addTypedSystem(.{ .name = "example.move", .stage = .post_update }, move);
    }

    fn spawn(ctx: *engine.SystemContext) !void {
        const settings = ctx.resources.get(SpawnSettings).?;
        {
            const span = engine.profiling.begin(ctx.resources, "spawn batch", "example");
            defer span.end();
            for (0..settings.per_frame) |_| {
                const entity = try ctx.world.spawn();
                try ctx.world.set(entity, Position, .{});
            }
        }
        settings.total += settings.per_frame;
        const metrics = ctx.resources.get(engine.MetricsRegistry) orelse return;
        metrics.recordCount(ctx.resources.get(State).?.spawned, settings.per_frame);
    }

    fn move(time: sp.Res(engine.Time), query: *sp.Query(.{ .write = .{Position} })) !void {
        while (query.next()) |row| row.write(Position).x += time.get().delta_s;
    }
};

fn run(app: *engine.App) !void {
    try app.initialize();
    var watch = try engine.introspection.PropertyWatch.init(app.allocator, .{ .resource = "example.SpawnSettings" }, .full);
    defer watch.deinit();
    // The first poll only remembers the values.
    var baseline = try watch.poll(app);
    baseline.deinit();
    for (0..60) |_| try app.tick(1.0 / 60.0);

    // Queued edits are checked against the field rules and applied before the next frame, from any thread.
    _ = try app.introspection.queuePatch(.{ .resource = "example.SpawnSettings" }, .local, &.{
        .{ .path = "per_frame", .value = .{ .unsigned = 8 } },
    });
    for (0..60) |_| try app.tick(1.0 / 60.0);
    // An editor would refresh only these rows.
    var difference = try watch.poll(app);
    defer difference.deinit();
    std.debug.assert(difference.paths.len == 2);
}

pub fn main(init: std.process.Init) !void {
    var memory = engine.TrackingAllocator.init(init.gpa);
    var app = engine.App.init(memory.allocator(), .{});
    defer app.deinit();
    try app.addPluginWithConfig(observability.ObservabilityPlugin, .{ .memory = &memory });
    try app.addPlugin(SpawnerPlugin);
    try run(&app);

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const metrics = app.resources.get(engine.MetricsRegistry).?;
    var it = metrics.iterator();
    while (it.next()) |info| {
        const stats = metrics.stats(info.id).?;
        if (stats.retained == 0) continue;
        const p95 = try metrics.percentile(init.gpa, info.id, 0.95) orelse 0;
        try out.print("{s:<28} latest {d:>12.3} avg {d:>12.3} p95 {d:>12.3} {s}\n", .{ info.name, stats.latest, stats.average, p95, info.unit.suffix() });
    }

    const profiler = app.resources.get(engine.Profiler).?;
    var timings = try profiler.systemTimings(init.gpa);
    defer timings.deinit();
    for (timings.entries) |entry| {
        try out.print("{s:<28} {d} runs, {d:.1} us on average\n", .{ entry.name, entry.timing.runs, entry.timing.averageNs() / 1000.0 });
    }

    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.next();
    if (args.next()) |path| {
        var file = try std.Io.Dir.cwd().createFile(init.io, path, .{});
        defer file.close(init.io);
        var file_buffer: [4096]u8 = undefined;
        var writer = file.writer(init.io, &file_buffer);
        try profiler.writeChromeTrace(init.gpa, &writer.interface, 120);
        try writer.interface.flush();
        try out.print("Wrote {s}\n", .{path});
    }
    try out.flush();
}

test "the simulation measures itself and accepts edits between frames" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(SpawnerPlugin);
    try run(&app);

    try std.testing.expectEqual(@as(u32, 60 * 2 + 60 * 8), app.resources.get(SpawnSettings).?.total);
    const metrics = app.resources.get(engine.MetricsRegistry).?;
    try std.testing.expectEqual(@as(?f64, 8), metrics.latest(metrics.find("example/spawned").?));
    try std.testing.expectEqual(@as(?f64, 600), metrics.latest(metrics.find("ecs/entities").?));

    var timings = try app.resources.get(engine.Profiler).?.systemTimings(std.testing.allocator);
    defer timings.deinit();
    const spawn_runs = for (timings.entries) |entry| {
        if (std.mem.eql(u8, entry.name, "example.spawn")) break entry.timing.runs;
    } else 0;
    try std.testing.expectEqual(@as(u64, 120), spawn_runs);
}
