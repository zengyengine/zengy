//! Engine metrics and frame profiling (`zengy.diagnostics.observability`).
//!
//! `ObservabilityPlugin` connects the core contracts `engine.MetricsRegistry` and `engine.Profiler` to a running
//! `App`: it installs the scheduler probe, records every frame, and publishes the engine's own metrics. It is
//! optional and works headless. Without it nothing is measured, and plugins that publish metrics or spans keep
//! working because both resources are looked up at the point of use.
//!
//! ```zig
//! try app.addPluginWithConfig(observability.ObservabilityPlugin, .{ .interval_s = 0.25 });
//! ```
//!
//! Metrics published here, once per frame:
//! - `frame/fps`, `frame/interval`, `frame/cpu_time`, `frame/delta_time`
//! - `ecs/entities`, `ecs/components`, `ecs/component_types` (the world stores components in sparse sets, so there
//!   are no archetypes to count)
//! - `scheduler/systems`, `scheduler/systems_run`, `scheduler/parallel_share`, `scheduler/system_time`
//! - `memory/live`, `memory/peak`, `memory/live_blocks`, `memory/allocations`, only with `Config.memory`
//!
//! Other packages add their own through `MetricsRegistry.addSource`: `assets/*`, `gpu/*`, `renderer/*`.

const std = @import("std");
const engine = @import("engine");

/// Settings of `ObservabilityPlugin`.
pub const Config = struct {
    /// Publish the engine metrics listed in the file header and run the registered metric sources.
    metrics: bool = true,
    /// Minimum time between two stored samples of each engine metric. Zero samples every frame.
    interval_s: f64 = 0,
    /// Samples kept per engine metric.
    history: u32 = engine.metrics.default_history,
    /// Start with span recording on. `Profiler.setEnabled` changes it at run time.
    profiling: bool = true,
    /// Size of the profiler's frame ring and its clock.
    profiler: engine.profiling.ProfilerOptions = .{},
    /// Counters of the allocator the app runs on. Borrowed; it must outlive the app.
    memory: ?*const engine.TrackingAllocator = null,

    pub fn eql(a: Config, b: Config) bool {
        return std.meta.eql(a, b);
    }
};

const Ids = struct {
    fps: engine.MetricId,
    interval: engine.MetricId,
    cpu_time: engine.MetricId,
    delta_time: engine.MetricId,
    entities: engine.MetricId,
    components: engine.MetricId,
    component_types: engine.MetricId,
    systems: engine.MetricId,
    systems_run: engine.MetricId,
    parallel_share: engine.MetricId,
    system_time: engine.MetricId,
};

const MemoryIds = struct {
    live: engine.MetricId,
    peak: engine.MetricId,
    live_blocks: engine.MetricId,
    allocations: engine.MetricId,
};

const Service = struct {
    app: *engine.App,
    profiler: *engine.Profiler,
    metrics: ?*engine.MetricsRegistry = null,
    ids: Ids = undefined,
    memory: ?*const engine.TrackingAllocator = null,
    memory_ids: MemoryIds = undefined,
    frame_token: u64 = 0,
    last_frame_start: ?u64 = null,
    last_stats: engine.scheduler.Stats = .{},
    last_allocations: u64 = 0,
    /// Nanoseconds spent in systems this frame, summed over threads.
    system_ns: std.atomic.Value(u64) = .init(0),

    fn probe(self: *Service) engine.Probe {
        return .{ .context = self, .begin = begin, .end = end };
    }

    fn begin(context: *anyopaque, scope: engine.profiling.ProbeScope, _: []const u8) u64 {
        const self: *Service = @ptrCast(@alignCast(context));
        if (scope != .frame) return self.profiler.probeBegin(scope);
        // Metrics need the frame time even while the profiler is paused, so it is measured separately.
        self.system_ns.store(0, .monotonic);
        self.frame_token = self.profiler.probeBegin(.frame);
        return self.profiler.now();
    }

    fn end(context: *anyopaque, scope: engine.profiling.ProbeScope, name: []const u8, token: u64) void {
        const self: *Service = @ptrCast(@alignCast(context));
        if (scope != .frame) {
            if (scope == .system and token != std.math.maxInt(u64)) {
                _ = self.system_ns.fetchAdd(self.profiler.now() -| token, .monotonic);
            }
            _ = self.profiler.probeEnd(scope, name, token);
            return;
        }
        const duration = self.profiler.now() -| token;
        _ = self.profiler.probeEnd(.frame, name, self.frame_token);
        self.publish(token, duration);
    }

    fn publish(self: *Service, start_ns: u64, duration_ns: u64) void {
        const registry = self.metrics orelse return;
        const interval_ns: ?u64 = if (self.last_frame_start) |previous| start_ns -| previous else null;
        self.last_frame_start = start_ns;
        const stats = self.app.scheduler.stats;
        defer self.last_stats = stats;
        if (interval_ns) |ns| registry.advance(@as(f64, @floatFromInt(ns)) / 1e9);
        if (!registry.enabled) return;

        const ids = &self.ids;
        if (interval_ns) |ns| if (ns > 0) {
            registry.record(ids.interval, millis(ns));
            registry.record(ids.fps, 1e9 / @as(f64, @floatFromInt(ns)));
        };
        registry.record(ids.cpu_time, millis(duration_ns));
        if (self.app.resources.getConst(engine.Time)) |time| registry.record(ids.delta_time, @as(f64, time.delta_s) * 1000);

        const world = &self.app.world;
        registry.recordCount(ids.entities, world.entity_count);
        if (registry.wants(ids.components)) {
            var components: u64 = 0;
            var pools = world.pools.valueIterator();
            while (pools.next()) |pool| components += pool.*.dense_entities.items.len;
            registry.recordCount(ids.components, components);
        }
        registry.recordCount(ids.component_types, world.pools.count());

        var systems: u64 = 0;
        for (self.app.scheduler.stages) |stage| systems += stage.items.len;
        for (self.app.scheduler.custom.items) |lane| systems += lane.systems.items.len;
        registry.recordCount(ids.systems, systems);
        // `resetStats` may have run in between, so the differences saturate.
        const parallel = stats.parallel_systems -| self.last_stats.parallel_systems;
        const run = parallel + (stats.serial_systems -| self.last_stats.serial_systems);
        registry.recordCount(ids.systems_run, run);
        if (run > 0) registry.record(ids.parallel_share, 100 * @as(f64, @floatFromInt(parallel)) / @as(f64, @floatFromInt(run)));
        // System durations come from the profiler's spans, so a paused profiler has none to report.
        if (self.profiler.isEnabled()) registry.record(ids.system_time, millis(self.system_ns.load(.monotonic)));

        if (self.memory) |memory| {
            const counters = memory.counters();
            registry.recordCount(self.memory_ids.live, counters.live_bytes);
            registry.recordCount(self.memory_ids.peak, counters.peak_bytes);
            registry.recordCount(self.memory_ids.live_blocks, counters.liveBlocks());
            registry.recordCount(self.memory_ids.allocations, counters.allocations -| self.last_allocations);
            self.last_allocations = counters.allocations;
        }
        registry.sampleSources();
    }
};

fn millis(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

/// Records frames and publishes engine metrics. Inserts the `engine.Profiler` resource, and
/// `engine.MetricsRegistry` when `Config.metrics` is set and none exists. Building fails with
/// `error.SchedulerProbeInUse` when the app already has a probe.
pub const ObservabilityPlugin = struct {
    pub const id = "official.observability";
    pub const version = "0.1.0";
    pub const Config = @import("observability.zig").Config;

    pub fn build(app: *engine.App, config: ObservabilityPlugin.Config) !void {
        if (app.scheduler.probe != null) return error.SchedulerProbeInUse;
        if (app.resources.contains(engine.Profiler)) return error.ProfilerAlreadyInstalled;

        var ids: Ids = undefined;
        var memory_ids: MemoryIds = undefined;
        if (config.metrics) {
            const reg = struct {
                app: *engine.App,
                config: ObservabilityPlugin.Config,
                fn add(self: @This(), name: []const u8, unit: engine.metrics.MetricUnit, description: []const u8) !engine.MetricId {
                    return self.app.registerPluginMetric(.{
                        .name = name,
                        .unit = unit,
                        .description = description,
                        .history = self.config.history,
                        .min_interval_s = self.config.interval_s,
                    });
                }
            }{ .app = app, .config = config };
            ids = .{
                .fps = try reg.add("frame/fps", .per_second, "Frames per second, from the time between frame starts"),
                .interval = try reg.add("frame/interval", .milliseconds, "Real time between the starts of two frames"),
                .cpu_time = try reg.add("frame/cpu_time", .milliseconds, "Real time spent inside App.tick"),
                .delta_time = try reg.add("frame/delta_time", .milliseconds, "Delta time that the simulation received"),
                .entities = try reg.add("ecs/entities", .count, "Live entities"),
                .components = try reg.add("ecs/components", .count, "Component instances over all types"),
                .component_types = try reg.add("ecs/component_types", .count, "Registered component types"),
                .systems = try reg.add("scheduler/systems", .count, "Registered systems"),
                .systems_run = try reg.add("scheduler/systems_run", .count, "Systems that ran in the frame"),
                .parallel_share = try reg.add("scheduler/parallel_share", .percent, "Share of system runs that ran concurrently"),
                .system_time = try reg.add("scheduler/system_time", .milliseconds, "Time spent in systems, summed over threads"),
            };
            if (config.memory != null) memory_ids = .{
                .live = try reg.add("memory/live", .bytes, "Bytes currently allocated"),
                .peak = try reg.add("memory/peak", .bytes, "Highest number of bytes allocated at once"),
                .live_blocks = try reg.add("memory/live_blocks", .count, "Blocks currently allocated"),
                .allocations = try reg.add("memory/allocations", .count, "Allocations made in the frame"),
            };
        }

        {
            var profiler = try engine.Profiler.init(app.allocator, config.profiler);
            errdefer profiler.deinit();
            profiler.setEnabled(config.profiling);
            try profiler.nameThread("main");
            try app.resources.insert(engine.Profiler, profiler);
        }
        errdefer _ = app.resources.remove(engine.Profiler);
        try app.resources.insert(Service, .{
            .app = app,
            .profiler = app.resources.get(engine.Profiler).?,
            .metrics = if (config.metrics) app.resources.get(engine.MetricsRegistry) else null,
            .ids = ids,
            .memory = if (config.metrics) config.memory else null,
            .memory_ids = memory_ids,
            .last_allocations = if (config.memory) |memory| memory.counters().allocations else 0,
        });
        app.scheduler.probe = app.resources.get(Service).?.probe();
    }

    pub fn rollback(app: *engine.App) void {
        detach(app);
    }

    pub fn stop(app: *engine.App) void {
        detach(app);
    }

    /// Removes the probe before the service it points to. A probe installed by someone else stays.
    fn detach(app: *engine.App) void {
        const service = app.resources.get(Service) orelse return;
        if (app.scheduler.probe) |probe| if (probe.context == @as(*anyopaque, service)) {
            app.scheduler.probe = null;
        };
        _ = app.resources.remove(Service);
        _ = app.resources.remove(engine.Profiler);
    }
};
