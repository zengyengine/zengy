//! Metrics, profiler and `ObservabilityPlugin` tests. A manual clock makes every duration exact.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const dev_tools = @import("dev_tools");
const assets = @import("assets");
const observability = @import("observability");

/// Clock that moves only when a test or a system says so.
const ManualClock = struct {
    ns: std.atomic.Value(u64) = .init(1_000),

    fn clock(self: *ManualClock) engine.profiling.Clock {
        return .{ .context = self, .now = now };
    }

    fn now(context: ?*anyopaque) u64 {
        const self: *ManualClock = @ptrCast(@alignCast(context.?));
        return self.ns.load(.monotonic);
    }

    fn step(self: *ManualClock, ms: u64) void {
        _ = self.ns.fetchAdd(ms * std.time.ns_per_ms, .monotonic);
    }
};

const ClockRef = struct { clock: *ManualClock };

fn slowSystem(ctx: *engine.SystemContext) !void {
    const span = engine.profiling.begin(ctx.resources, "inner work", "test");
    defer span.end();
    ctx.resources.get(ClockRef).?.clock.step(3);
}

fn fastSystem(ctx: *engine.SystemContext) !void {
    ctx.resources.get(ClockRef).?.clock.step(1);
}

fn failingSystem(_: *engine.SystemContext) !void {
    return error.Expected;
}

fn value(registry: *const engine.MetricsRegistry, name: []const u8) !f64 {
    return registry.latest(registry.find(name) orelse return error.MissingMetric) orelse error.NoSample;
}

test "metrics keep bounded history and compute statistics" {
    var registry = engine.MetricsRegistry.init(testing.allocator);
    defer registry.deinit();
    const id = try registry.register(.{ .name = "test/value", .unit = .milliseconds, .history = 4, .smoothing = 0.5 });
    try testing.expectEqual(@as(?f64, null), registry.latest(id));
    try testing.expectEqual(@as(usize, 0), registry.stats(id).?.retained);

    for ([_]f64{ 100, 1, 2, 3, 4 }) |sample| {
        registry.advance(0.5);
        registry.record(id, sample);
    }
    registry.record(id, std.math.nan(f64));

    const stats = registry.stats(id).?;
    try testing.expectEqual(@as(usize, 4), stats.retained);
    try testing.expectEqual(@as(u64, 5), stats.total_samples);
    try testing.expectApproxEqAbs(@as(f64, 2.5), stats.average, 1e-9);
    try testing.expectEqual(@as(f64, 1), stats.minimum);
    try testing.expectEqual(@as(f64, 4), stats.maximum);
    try testing.expectEqual(@as(f64, 4), stats.latest);
    try testing.expectEqual(@as(?f64, 2), try registry.percentile(testing.allocator, id, 0.5));
    try testing.expectEqual(@as(?f64, 4), try registry.percentile(testing.allocator, id, 0.99));
    try testing.expectEqual(@as(?f64, 1), try registry.percentile(testing.allocator, id, 0));

    var history = registry.history(id);
    try testing.expectEqual(@as(f64, 1), history.next().?.value);
    try testing.expectEqual(@as(f64, 2), history.next().?.value);
    const third = history.next().?;
    try testing.expectApproxEqAbs(@as(f64, 2.0), third.time_s, 1e-9);
    _ = history.next();
    try testing.expect(history.next() == null);
}

test "metric names are unique, validated, and handles go stale" {
    var registry = engine.MetricsRegistry.init(testing.allocator);
    defer registry.deinit();
    const id = try registry.register(.{ .name = "a/b", .owner_id = 7 });
    try testing.expectError(error.DuplicateMetric, registry.register(.{ .name = "a/b" }));
    try testing.expectError(error.InvalidMetricName, registry.register(.{ .name = "has space" }));
    try testing.expectError(error.InvalidMetricName, registry.register(.{ .name = "" }));
    try testing.expectError(error.InvalidMetricDescriptor, registry.register(.{ .name = "x", .smoothing = 2 }));
    try testing.expectEqual(id, try registry.getOrRegister(.{ .name = "a/b", .unit = .bytes }));

    try testing.expectEqual(@as(usize, 1), registry.unregisterByOwner(7));
    try testing.expect(!registry.unregister(id));
    registry.record(id, 1);
    const reused = try registry.register(.{ .name = "c" });
    try testing.expectEqual(id.index, reused.index);
    try testing.expect(registry.latest(id) == null);
    try testing.expect(registry.stats(id) == null);
}

test "minimum interval and switches limit collection" {
    var registry = engine.MetricsRegistry.init(testing.allocator);
    defer registry.deinit();
    const id = try registry.register(.{ .name = "slow", .min_interval_s = 1 });
    for (0..10) |i| {
        registry.record(id, @floatFromInt(i));
        registry.advance(0.25);
    }
    // Stored at 0, 1 and 2 seconds.
    try testing.expectEqual(@as(u64, 3), registry.stats(id).?.total_samples);
    try testing.expectEqual(@as(?f64, 8), registry.latest(id));

    try testing.expect(registry.setInterval(id, 0));
    try testing.expect(registry.setMetricEnabled(id, false));
    registry.record(id, 99);
    try testing.expect(registry.setMetricEnabled(id, true));
    registry.enabled = false;
    registry.record(id, 99);
    try testing.expect(!registry.wants(id));
    try testing.expectEqual(@as(?f64, 8), registry.latest(id));
}

test "metric snapshots outlive the registry" {
    var registry = engine.MetricsRegistry.init(testing.allocator);
    const id = try registry.register(.{ .name = "kept", .description = "text", .unit = .bytes });
    registry.record(id, 42);
    var snapshot = try registry.snapshot(testing.allocator);
    defer snapshot.deinit();
    registry.deinit();
    const entry = snapshot.find("kept").?;
    try testing.expectEqual(@as(f64, 42), entry.stats.latest);
    try testing.expectEqualStrings("text", entry.info.description);
    try testing.expect(snapshot.find("other") == null);
}

test "tracking allocator counts live and peak bytes" {
    var tracking = engine.TrackingAllocator.init(testing.allocator);
    const a = tracking.allocator();
    const first = try a.alloc(u8, 100);
    var list: std.ArrayList(u8) = .empty;
    try list.appendNTimes(a, 1, 300);
    a.free(first);
    const during = tracking.counters();
    try testing.expect(during.peak_bytes >= 400);
    try testing.expect(during.live_bytes >= 300 and during.live_bytes < during.peak_bytes);
    try testing.expectEqual(@as(u64, 1), during.liveBlocks());
    tracking.resetPeak();
    try testing.expectEqual(during.live_bytes, tracking.counters().peak_bytes);
    list.deinit(a);
    try testing.expectEqual(@as(usize, 0), tracking.counters().live_bytes);
    try testing.expectEqual(@as(u64, 0), tracking.counters().liveBlocks());
}

test "observability records frames, nested spans, system timings and engine metrics" {
    var clock: ManualClock = .{};
    var tracking = engine.TrackingAllocator.init(testing.allocator);
    var app = engine.App.init(tracking.allocator(), .{});
    defer app.deinit();
    try app.resources.insert(ClockRef, .{ .clock = &clock });
    try app.addSystem(.{ .name = "test.slow", .stage = .update, .run = slowSystem });
    try app.addSystem(.{ .name = "test.fast", .stage = .update, .run = fastSystem, .after = &.{"test.slow"} });
    try app.addPluginWithConfig(observability.ObservabilityPlugin, .{
        .memory = &tracking,
        .profiler = .{ .frames = 2, .spans_per_frame = 64, .clock = clock.clock() },
    });
    try app.initialize();
    _ = try app.world.spawn();

    for (0..3) |_| {
        try app.tick(0.016);
        clock.step(6);
    }

    const registry = app.resources.get(engine.MetricsRegistry).?;
    try testing.expectApproxEqAbs(@as(f64, 4), try value(registry, "frame/cpu_time"), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 10), try value(registry, "frame/interval"), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 100), try value(registry, "frame/fps"), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 16), try value(registry, "frame/delta_time"), 1e-3);
    try testing.expectApproxEqAbs(@as(f64, 4), try value(registry, "scheduler/system_time"), 1e-9);
    try testing.expectEqual(@as(f64, 2), try value(registry, "scheduler/systems_run"));
    try testing.expectEqual(@as(f64, 1), try value(registry, "ecs/entities"));
    try testing.expect(try value(registry, "memory/live") > 0);

    const profiler = app.resources.get(engine.Profiler).?;
    try testing.expectEqual(@as(usize, 2), profiler.frameCount());
    var frame = (try profiler.copyFrame(testing.allocator, 0)).?;
    defer frame.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 2), frame.index);
    try testing.expectEqual(@as(u64, 4 * std.time.ns_per_ms), frame.duration_ns);
    try testing.expect((try profiler.copyFrame(testing.allocator, 2)) == null);

    var inner: ?engine.profiling.SpanRecord = null;
    var system: ?engine.profiling.SpanRecord = null;
    var schedule: ?engine.profiling.SpanRecord = null;
    for (frame.spans) |span| {
        if (std.mem.eql(u8, span.name(), "inner work")) inner = span;
        if (std.mem.eql(u8, span.name(), "test.slow")) system = span;
        if (std.mem.eql(u8, span.name(), "update")) schedule = span;
    }
    try testing.expectEqual(@as(u16, 0), schedule.?.depth);
    try testing.expectEqual(@as(u16, 1), system.?.depth);
    try testing.expectEqual(@as(u16, 2), inner.?.depth);
    try testing.expectEqualStrings("system", system.?.category());
    try testing.expectEqual(@as(u64, 3 * std.time.ns_per_ms), inner.?.duration_ns);
    try testing.expectEqual(@as(u64, 4 * std.time.ns_per_ms), schedule.?.duration_ns);

    var timings = try profiler.systemTimings(testing.allocator);
    defer timings.deinit();
    try testing.expectEqualStrings("test.slow", timings.entries[0].name);
    try testing.expectEqual(@as(u64, 3), timings.entries[0].timing.runs);
    try testing.expectEqual(@as(u64, std.time.ns_per_ms), profiler.systemTiming("test.fast").?.max_ns);
}

test "a paused profiler keeps metrics running and a failing system closes its spans" {
    var clock: ManualClock = .{};
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(ClockRef, .{ .clock = &clock });
    try app.addSystem(.{ .name = "test.fast", .stage = .update, .run = fastSystem });
    try app.addSystem(.{ .name = "test.fail", .stage = .post_update, .run = failingSystem });
    try app.addPluginWithConfig(observability.ObservabilityPlugin, .{ .profiling = false, .profiler = .{ .clock = clock.clock() } });
    try app.initialize();
    const profiler = app.resources.get(engine.Profiler).?;
    try testing.expectError(error.Expected, app.tick(0.016));
    try testing.expectEqual(@as(usize, 0), profiler.frameCount());
    try testing.expectApproxEqAbs(@as(f64, 1), try value(app.resources.get(engine.MetricsRegistry).?, "frame/cpu_time"), 1e-9);

    profiler.setEnabled(true);
    try testing.expectError(error.Expected, app.tick(0.016));
    try testing.expectError(error.Expected, app.tick(0.016));
    var frame = (try profiler.copyFrame(testing.allocator, 0)).?;
    defer frame.deinit(testing.allocator);
    for (frame.spans) |span| if (std.mem.eql(u8, span.category(), "schedule")) try testing.expectEqual(@as(u16, 0), span.depth);
}

test "parallel systems record their spans from worker threads" {
    var app = engine.App.init(testing.allocator, .{ .enable_parallel = true });
    defer app.deinit();
    const Work = struct {
        fn run(_: *engine.SystemContext) !void {}
    };
    inline for (.{ "p.a", "p.b", "p.c", "p.d" }) |name| {
        try app.addSystem(.{ .name = name, .stage = .update, .run = Work.run, .thread_affinity = .worker });
    }
    try app.addPlugin(observability.ObservabilityPlugin);
    try app.initialize();
    for (0..50) |_| try app.tick(0.016);
    const profiler = app.resources.get(engine.Profiler).?;
    for ([_][]const u8{ "p.a", "p.b", "p.c", "p.d" }) |name| {
        try testing.expectEqual(@as(u64, 50), profiler.systemTiming(name).?.runs);
    }
    try testing.expectEqual(@as(f64, 100), try value(app.resources.get(engine.MetricsRegistry).?, "scheduler/parallel_share"));
}

test "span storage is bounded and the trace is valid JSON" {
    var clock: ManualClock = .{};
    var profiler = try engine.Profiler.init(testing.allocator, .{ .frames = 2, .spans_per_frame = 2, .clock = clock.clock() });
    defer profiler.deinit();
    try profiler.nameThread("main \"quoted\"");
    // Without an open frame spans are discarded.
    profiler.beginSpan("lost", "test").end();
    profiler.beginFrame();
    profiler.beginSpan("quote \" and \\ slash", "test").end();
    profiler.recordGpuSpan("shadow cascades", "shadow", 100, 2_000_000);
    profiler.beginSpan("over", "test").end();
    clock.step(5);
    try testing.expectEqual(@as(?u64, 5 * std.time.ns_per_ms), profiler.endFrame());
    try testing.expectEqual(@as(?u64, null), profiler.endFrame());

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try profiler.writeChromeTrace(testing.allocator, &out.writer, 100);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    const events = parsed.value.object.get("traceEvents").?.array.items;
    // Two process names, one thread name, the frame and the two spans that fit.
    try testing.expectEqual(@as(usize, 6), events.len);
    try testing.expectEqual(@as(i64, 1), events[3].object.get("args").?.object.get("dropped_spans").?.integer);
    const gpu = events[5].object;
    try testing.expectEqualStrings("shadow cascades", gpu.get("name").?.string);
    try testing.expectEqual(@as(i64, 2), gpu.get("pid").?.integer);
    try testing.expectApproxEqAbs(@as(f64, 2000), gpu.get("dur").?.float, 1e-6);
}

const MetricPlugin = struct {
    pub const id = "test.metrics";
    var sampled: u32 = 0;
    pub fn build(app: *engine.App) !void {
        const metric = try app.registerPluginMetric(.{ .name = "test/agents", .unit = .count });
        app.resources.get(engine.MetricsRegistry).?.record(metric, 3);
        try app.registerPluginMetricSource(.{ .context = &sampled, .sample = sample });
    }
    fn sample(context: *anyopaque, _: *engine.MetricsRegistry) void {
        const count: *u32 = @ptrCast(@alignCast(context));
        count.* += 1;
    }
};

test "plugins publish metrics without the observability plugin and lose them on stop" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(MetricPlugin);
    try app.initialize();
    const registry = app.resources.get(engine.MetricsRegistry).?;
    try testing.expectEqual(@as(f64, 3), try value(registry, "test/agents"));
    try testing.expectError(error.NotBuildingPlugin, app.registerPluginMetric(.{ .name = "late" }));
    MetricPlugin.sampled = 0;
    registry.sampleSources();
    try testing.expectEqual(@as(u32, 1), MetricPlugin.sampled);
    app.shutdown();
    try testing.expectEqual(@as(usize, 0), registry.count());
    registry.sampleSources();
    try testing.expectEqual(@as(u32, 1), MetricPlugin.sampled);
}

test "observability removes its probe and refuses to replace another one" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(observability.ObservabilityPlugin);
    try app.initialize();
    try testing.expect(app.scheduler.probe != null);
    app.shutdown();
    try testing.expect(app.scheduler.probe == null);
    try testing.expect(!app.resources.contains(engine.Profiler));

    var other = engine.App.init(testing.allocator, .{});
    defer other.deinit();
    var profiler = try engine.Profiler.init(testing.allocator, .{});
    defer profiler.deinit();
    other.scheduler.probe = profiler.probe();
    try other.addPlugin(observability.ObservabilityPlugin);
    try testing.expectError(error.SchedulerProbeInUse, other.initialize());
    try testing.expect(other.scheduler.probe != null);
}

test "assets and renderer results are published as metrics" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(assets.module());
    try app.registerModule(dev_tools.module());
    try app.addPlugin(observability.ObservabilityPlugin);
    try app.initialize();
    const service = app.resources.get(assets.AssetService).?;
    try testing.expectError(error.AssetSourceNotFound, service.loadUri("missing://thing.bin"));

    const frames = app.resources.get(dev_tools.FrameProfilerService).?;
    frames.beginFrame(0);
    frames.recordPass("Helios GPU GI", .forward_plus, 2_000_000);
    frames.recordPass("my plugin", .external, 1_000_000);
    frames.submission.submitted_triangles = 1234;
    frames.endFrame(8_000_000);
    try app.tick(0.016);
    try app.tick(0.016);

    const registry = app.resources.get(engine.MetricsRegistry).?;
    try testing.expectEqual(@as(f64, 1), try value(registry, "assets/failures"));
    try testing.expectEqual(@as(f64, 0), try value(registry, "assets/live"));
    try testing.expectApproxEqAbs(@as(f64, 2), try value(registry, "gpu/pass/helios_gpu_gi"), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1), try value(registry, "gpu/pass/my_plugin"), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 3), try value(registry, "gpu/passes_time"), 1e-9);
    try testing.expectEqual(@as(f64, 1234), try value(registry, "renderer/triangles"));
    // The same GPU frame is published once.
    try testing.expectEqual(@as(u64, 1), registry.stats(registry.find("gpu/passes_time").?).?.total_samples);
}
