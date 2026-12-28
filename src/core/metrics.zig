//! Named runtime metrics with bounded history (`core/metrics`).
//!
//! `MetricsRegistry` is the shared store that the engine, official packages and plugins publish measurements to
//! and that tools read from. It has no presentation and no transport: overlays, dashboards and remote protocols
//! are consumers. The registry is an ordinary resource, inserted by `App.ensureMetrics` or by the optional
//! `observability` module. Code that publishes should treat a missing registry as "nobody is measuring":
//!
//! ```zig
//! const metrics = ctx.resources.get(engine.MetricsRegistry) orelse return;
//! metrics.record(self.spawned, 12);
//! ```
//!
//! Threading: the registry follows the resource rules of the scheduler. It is not synchronized, so a system that
//! records into it from a worker thread must declare the resource as written.

const std = @import("std");

/// Unit of a metric's values. It is presentation data: values are never converted.
pub const MetricUnit = enum {
    none,
    count,
    bytes,
    nanoseconds,
    milliseconds,
    seconds,
    /// 0 to 100.
    percent,
    /// Events per second, such as frames per second.
    per_second,

    /// Short suffix for display, or an empty string when the unit has none.
    pub fn suffix(self: MetricUnit) []const u8 {
        return switch (self) {
            .none, .count => "",
            .bytes => "B",
            .nanoseconds => "ns",
            .milliseconds => "ms",
            .seconds => "s",
            .percent => "%",
            .per_second => "/s",
        };
    }
};

/// Stable handle of a registered metric. A handle becomes stale when its metric is unregistered; stale handles are
/// ignored by `record` and return null from reads.
pub const MetricId = struct {
    index: u32,
    generation: u32,
};

/// Registration request of `MetricsRegistry.register`. Every string is copied.
pub const MetricDescriptor = struct {
    /// Unique path such as `frame/fps` or `my_plugin/active_agents`: 1 to `max_name_bytes` printable ASCII
    /// characters without spaces, quotes or backslashes.
    name: []const u8,
    unit: MetricUnit = .none,
    description: []const u8 = "",
    /// Number of samples kept. Older samples are overwritten. At least one is always kept.
    history: u32 = default_history,
    /// Weight of a new sample in `MetricStats.smoothed`, from 0 (never moves) to 1 (no smoothing).
    smoothing: f64 = 0.1,
    /// Minimum time between two stored samples, on the clock given to `advance`. Zero stores every sample.
    min_interval_s: f64 = 0,
    /// Owner for `unregisterByOwner`; zero is the application. `App.registerPluginMetric` fills it.
    owner_id: u64 = 0,
};

/// Default number of samples a metric keeps.
pub const default_history: u32 = 120;
/// Longest accepted metric name.
pub const max_name_bytes: usize = 128;

/// One stored measurement.
pub const MetricSample = struct {
    /// Registry time of the sample in seconds; see `MetricsRegistry.advance`.
    time_s: f64,
    value: f64,
};

/// Statistics over the retained history of one metric. All values are zero before the first sample.
pub const MetricStats = struct {
    latest: f64 = 0,
    /// Exponential moving average, weighted by `MetricDescriptor.smoothing`.
    smoothed: f64 = 0,
    average: f64 = 0,
    minimum: f64 = 0,
    maximum: f64 = 0,
    /// Samples currently retained.
    retained: usize = 0,
    /// Samples stored since registration or `reset`, including the overwritten ones.
    total_samples: u64 = 0,
};

/// Read-only description of a registered metric. Strings are borrowed until the metric is unregistered.
pub const MetricInfo = struct {
    id: MetricId,
    name: []const u8,
    description: []const u8,
    unit: MetricUnit,
    owner_id: u64,
    enabled: bool,
    history_capacity: usize,
};

/// Callback that publishes measurements when the host samples the registry, usually once per frame.
/// Use it for values that are cheap to read and that no system already computes.
pub const MetricSource = struct {
    context: *anyopaque,
    /// Owner for `unregisterByOwner`; zero is the application.
    owner_id: u64 = 0,
    /// Minimum registry time between two runs. Zero runs the source every time. Use it when measuring costs more than
    /// recording, such as a scan over all assets.
    min_interval_s: f64 = 0,
    sample: *const fn (context: *anyopaque, registry: *MetricsRegistry) void,
    /// Registry time of the last run. Set by the registry.
    last_run_s: ?f64 = null,
};

/// Errors of `MetricsRegistry.register`.
pub const RegisterError = std.mem.Allocator.Error || error{ InvalidMetricName, InvalidMetricDescriptor, DuplicateMetric };

const Metric = struct {
    generation: u32 = 1,
    alive: bool = false,
    name: []u8 = &.{},
    description: []u8 = &.{},
    unit: MetricUnit = .none,
    owner_id: u64 = 0,
    enabled: bool = true,
    smoothing: f64 = 0.1,
    min_interval_s: f64 = 0,
    samples: []MetricSample = &.{},
    head: usize = 0,
    len: usize = 0,
    smoothed: f64 = 0,
    total_samples: u64 = 0,

    fn at(self: *const Metric, index: usize) MetricSample {
        const oldest = (self.head + self.samples.len - self.len) % self.samples.len;
        return self.samples[(oldest + index) % self.samples.len];
    }
};

/// Oldest-to-newest iterator over a metric's retained samples. Valid until the registry changes.
pub const SampleIterator = struct {
    metric: ?*const Metric,
    index: usize = 0,

    /// Returns the next sample, or null after the newest one.
    pub fn next(self: *SampleIterator) ?MetricSample {
        const metric = self.metric orelse return null;
        if (self.index >= metric.len) return null;
        defer self.index += 1;
        return metric.at(self.index);
    }
};

/// Owned copy of every metric's description and statistics, detached from the registry. Free it with `deinit`.
pub const MetricsSnapshot = struct {
    arena: std.heap.ArenaAllocator,
    /// Registry time at which the snapshot was taken.
    time_s: f64,
    entries: []const Entry,

    /// One metric of the snapshot. Strings belong to the snapshot.
    pub const Entry = struct { info: MetricInfo, stats: MetricStats };

    /// Frees everything the snapshot owns.
    pub fn deinit(self: *MetricsSnapshot) void {
        self.arena.deinit();
    }

    /// Returns the entry called `name`, or null.
    pub fn find(self: *const MetricsSnapshot, name: []const u8) ?*const Entry {
        for (self.entries) |*entry| if (std.mem.eql(u8, entry.info.name, name)) return entry;
        return null;
    }
};

/// Store of named metrics. See the file header for the threading rules.
pub const MetricsRegistry = struct {
    allocator: std.mem.Allocator,
    /// Master switch. While false, `record` and `sampleSources` do nothing.
    enabled: bool = true,
    /// Registry clock in seconds. It only moves through `advance`, so tests are deterministic.
    now_s: f64 = 0,
    metrics: std.ArrayList(Metric) = .empty,
    by_name: std.StringHashMapUnmanaged(u32) = .empty,
    sources: std.ArrayList(MetricSource) = .empty,

    /// Creates an empty registry.
    pub fn init(allocator: std.mem.Allocator) MetricsRegistry {
        return .{ .allocator = allocator };
    }

    /// Frees every metric and source registration.
    pub fn deinit(self: *MetricsRegistry) void {
        for (self.metrics.items) |*metric| if (metric.alive) self.freeStorage(metric);
        self.metrics.deinit(self.allocator);
        self.by_name.deinit(self.allocator);
        self.sources.deinit(self.allocator);
    }

    fn freeStorage(self: *MetricsRegistry, metric: *Metric) void {
        self.allocator.free(metric.name);
        self.allocator.free(metric.description);
        self.allocator.free(metric.samples);
    }

    /// Registers a metric. Fails with `DuplicateMetric` when the name is taken.
    pub fn register(self: *MetricsRegistry, desc: MetricDescriptor) RegisterError!MetricId {
        if (desc.name.len == 0 or desc.name.len > max_name_bytes) return error.InvalidMetricName;
        for (desc.name) |byte| if (byte <= ' ' or byte > '~' or byte == '"' or byte == '\\') return error.InvalidMetricName;
        if (!(desc.smoothing >= 0 and desc.smoothing <= 1)) return error.InvalidMetricDescriptor;
        if (!std.math.isFinite(desc.min_interval_s) or desc.min_interval_s < 0) return error.InvalidMetricDescriptor;
        if (self.by_name.contains(desc.name)) return error.DuplicateMetric;

        const name = try self.allocator.dupe(u8, desc.name);
        errdefer self.allocator.free(name);
        const description = try self.allocator.dupe(u8, desc.description);
        errdefer self.allocator.free(description);
        const samples = try self.allocator.alloc(MetricSample, @max(desc.history, 1));
        errdefer self.allocator.free(samples);
        try self.by_name.ensureUnusedCapacity(self.allocator, 1);

        const index: usize = for (self.metrics.items, 0..) |metric, i| {
            if (!metric.alive) break i;
        } else blk: {
            try self.metrics.append(self.allocator, .{});
            break :blk self.metrics.items.len - 1;
        };
        const slot = &self.metrics.items[index];
        slot.* = .{
            .generation = slot.generation,
            .alive = true,
            .name = name,
            .description = description,
            .unit = desc.unit,
            .owner_id = desc.owner_id,
            .smoothing = desc.smoothing,
            .min_interval_s = desc.min_interval_s,
            .samples = samples,
        };
        self.by_name.putAssumeCapacity(name, @intCast(index));
        return .{ .index = @intCast(index), .generation = slot.generation };
    }

    /// Returns the metric called `desc.name`, registering it first when it does not exist. An existing metric keeps
    /// its own unit, history and owner. Suits measurements whose names are only known at run time.
    pub fn getOrRegister(self: *MetricsRegistry, desc: MetricDescriptor) RegisterError!MetricId {
        return self.find(desc.name) orelse self.register(desc);
    }

    /// Removes a metric and its history. Returns false for a stale handle.
    pub fn unregister(self: *MetricsRegistry, id: MetricId) bool {
        const metric = self.resolve(id) orelse return false;
        _ = self.by_name.remove(metric.name);
        self.freeStorage(metric);
        metric.* = .{ .generation = metric.generation +% 1 };
        return true;
    }

    /// Removes every metric and source of `owner_id` and returns how many were removed. Owner zero, the
    /// application, is never removed this way.
    pub fn unregisterByOwner(self: *MetricsRegistry, owner_id: u64) usize {
        if (owner_id == 0) return 0;
        var removed: usize = 0;
        for (self.metrics.items, 0..) |metric, index| {
            if (!metric.alive or metric.owner_id != owner_id) continue;
            if (self.unregister(.{ .index = @intCast(index), .generation = metric.generation })) removed += 1;
        }
        var i = self.sources.items.len;
        while (i > 0) {
            i -= 1;
            if (self.sources.items[i].owner_id != owner_id) continue;
            _ = self.sources.orderedRemove(i);
            removed += 1;
        }
        return removed;
    }

    /// Adds a callback that `sampleSources` runs. Its context must stay valid until `removeSource` or
    /// `unregisterByOwner`.
    pub fn addSource(self: *MetricsRegistry, source: MetricSource) !void {
        try self.sources.append(self.allocator, source);
    }

    /// Removes the sources registered with `context`. Returns whether any was found.
    pub fn removeSource(self: *MetricsRegistry, context: *anyopaque) bool {
        var found = false;
        var i = self.sources.items.len;
        while (i > 0) {
            i -= 1;
            if (self.sources.items[i].context != context) continue;
            _ = self.sources.orderedRemove(i);
            found = true;
        }
        return found;
    }

    /// Runs every source that is due, in registration order; see `MetricSource.min_interval_s`. Sources may record and register metrics, but must not add or
    /// remove sources.
    pub fn sampleSources(self: *MetricsRegistry) void {
        if (!self.enabled) return;
        for (self.sources.items) |*source| {
            if (source.last_run_s) |last| if (self.now_s - last < source.min_interval_s - 1e-9) continue;
            source.last_run_s = self.now_s;
            source.sample(source.context, self);
        }
    }

    /// Moves the registry clock forward. Negative and non-finite steps are ignored.
    pub fn advance(self: *MetricsRegistry, dt_s: f64) void {
        if (std.math.isFinite(dt_s) and dt_s > 0) self.now_s += dt_s;
    }

    /// Finds a metric by name.
    pub fn find(self: *const MetricsRegistry, name: []const u8) ?MetricId {
        const index = self.by_name.get(name) orelse return null;
        return .{ .index = index, .generation = self.metrics.items[index].generation };
    }

    /// Enables or disables one metric. A disabled metric keeps its history and ignores new samples.
    pub fn setMetricEnabled(self: *MetricsRegistry, id: MetricId, enabled: bool) bool {
        const metric = self.resolve(id) orelse return false;
        metric.enabled = enabled;
        return true;
    }

    /// Changes how often a metric stores samples; see `MetricDescriptor.min_interval_s`. Returns false for a stale
    /// handle or an invalid interval.
    pub fn setInterval(self: *MetricsRegistry, id: MetricId, min_interval_s: f64) bool {
        if (!std.math.isFinite(min_interval_s) or min_interval_s < 0) return false;
        const metric = self.resolve(id) orelse return false;
        metric.min_interval_s = min_interval_s;
        return true;
    }

    /// True when a sample recorded now would be stored. Check it before computing an expensive value.
    pub fn wants(self: *const MetricsRegistry, id: MetricId) bool {
        const metric = self.resolveConst(id) orelse return false;
        return self.accepts(metric);
    }

    fn accepts(self: *const MetricsRegistry, metric: *const Metric) bool {
        if (!self.enabled or !metric.enabled) return false;
        if (metric.min_interval_s <= 0 or metric.len == 0) return true;
        // The tolerance keeps accumulated rounding from skipping a sample that is due.
        return self.now_s - metric.at(metric.len - 1).time_s >= metric.min_interval_s - 1e-9;
    }

    /// Stores one sample at the current registry time. Never allocates. Stale handles, disabled metrics, samples
    /// inside the minimum interval and non-finite values are ignored.
    pub fn record(self: *MetricsRegistry, id: MetricId, value: f64) void {
        const metric = self.resolve(id) orelse return;
        if (!std.math.isFinite(value) or !self.accepts(metric)) return;
        metric.samples[metric.head] = .{ .time_s = self.now_s, .value = value };
        metric.head = (metric.head + 1) % metric.samples.len;
        if (metric.len < metric.samples.len) metric.len += 1;
        metric.smoothed = if (metric.total_samples == 0) value else metric.smoothed + (value - metric.smoothed) * metric.smoothing;
        metric.total_samples += 1;
    }

    /// `record` for integers.
    pub fn recordCount(self: *MetricsRegistry, id: MetricId, value: u64) void {
        self.record(id, @floatFromInt(value));
    }

    /// Clears the history of one metric.
    pub fn reset(self: *MetricsRegistry, id: MetricId) bool {
        const metric = self.resolve(id) orelse return false;
        metric.head = 0;
        metric.len = 0;
        metric.smoothed = 0;
        metric.total_samples = 0;
        return true;
    }

    fn resolve(self: *MetricsRegistry, id: MetricId) ?*Metric {
        if (id.index >= self.metrics.items.len) return null;
        const metric = &self.metrics.items[id.index];
        return if (metric.alive and metric.generation == id.generation) metric else null;
    }

    fn resolveConst(self: *const MetricsRegistry, id: MetricId) ?*const Metric {
        if (id.index >= self.metrics.items.len) return null;
        const metric = &self.metrics.items[id.index];
        return if (metric.alive and metric.generation == id.generation) metric else null;
    }

    /// Number of registered metrics.
    pub fn count(self: *const MetricsRegistry) usize {
        return self.by_name.count();
    }

    /// Returns the description of a metric, or null for a stale handle.
    pub fn info(self: *const MetricsRegistry, id: MetricId) ?MetricInfo {
        const metric = self.resolveConst(id) orelse return null;
        return .{
            .id = id,
            .name = metric.name,
            .description = metric.description,
            .unit = metric.unit,
            .owner_id = metric.owner_id,
            .enabled = metric.enabled,
            .history_capacity = metric.samples.len,
        };
    }

    /// Iterates the registered metrics in slot order.
    pub fn iterator(self: *const MetricsRegistry) Iterator {
        return .{ .registry = self };
    }

    /// Iterator returned by `iterator`. Valid until a metric is registered or removed.
    pub const Iterator = struct {
        registry: *const MetricsRegistry,
        index: usize = 0,

        /// Returns the next metric, or null at the end.
        pub fn next(self: *Iterator) ?MetricInfo {
            while (self.index < self.registry.metrics.items.len) {
                const metric = &self.registry.metrics.items[self.index];
                const id: MetricId = .{ .index = @intCast(self.index), .generation = metric.generation };
                self.index += 1;
                if (metric.alive) return self.registry.info(id);
            }
            return null;
        }
    };

    /// Newest stored value, or null when the handle is stale or nothing was recorded.
    pub fn latest(self: *const MetricsRegistry, id: MetricId) ?f64 {
        const metric = self.resolveConst(id) orelse return null;
        return if (metric.len == 0) null else metric.at(metric.len - 1).value;
    }

    /// Iterates the retained samples of a metric, oldest first.
    pub fn history(self: *const MetricsRegistry, id: MetricId) SampleIterator {
        return .{ .metric = self.resolveConst(id) };
    }

    /// Computes the statistics of the retained history, or null for a stale handle.
    pub fn stats(self: *const MetricsRegistry, id: MetricId) ?MetricStats {
        const metric = self.resolveConst(id) orelse return null;
        if (metric.len == 0) return .{ .total_samples = metric.total_samples };
        var out: MetricStats = .{
            .latest = metric.at(metric.len - 1).value,
            .smoothed = metric.smoothed,
            .minimum = std.math.inf(f64),
            .maximum = -std.math.inf(f64),
            .retained = metric.len,
            .total_samples = metric.total_samples,
        };
        for (0..metric.len) |i| {
            const value = metric.at(i).value;
            // Dividing first keeps the sum of very large samples finite.
            out.average += value / @as(f64, @floatFromInt(metric.len));
            out.minimum = @min(out.minimum, value);
            out.maximum = @max(out.maximum, value);
        }
        return out;
    }

    /// Nearest-rank percentile of the retained history, with `fraction` clamped to [0, 1]. Returns null when there
    /// are no samples. Allocates a temporary copy of the history.
    pub fn percentile(self: *const MetricsRegistry, allocator: std.mem.Allocator, id: MetricId, fraction: f64) !?f64 {
        const metric = self.resolveConst(id) orelse return null;
        if (metric.len == 0 or std.math.isNan(fraction)) return null;
        const values = try allocator.alloc(f64, metric.len);
        defer allocator.free(values);
        for (values, 0..) |*value, i| value.* = metric.at(i).value;
        std.mem.sort(f64, values, {}, std.sort.asc(f64));
        const rank = @ceil(std.math.clamp(fraction, 0, 1) * @as(f64, @floatFromInt(values.len)));
        return values[@intFromFloat(@max(rank, 1) - 1)];
    }

    /// Copies every metric's description and statistics.
    pub fn snapshot(self: *const MetricsRegistry, allocator: std.mem.Allocator) !MetricsSnapshot {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const entries = try a.alloc(MetricsSnapshot.Entry, self.count());
        var it = self.iterator();
        var i: usize = 0;
        while (it.next()) |item| : (i += 1) {
            entries[i] = .{ .info = item, .stats = self.stats(item.id).? };
            entries[i].info.name = try a.dupe(u8, item.name);
            entries[i].info.description = try a.dupe(u8, item.description);
        }
        return .{ .arena = arena, .time_s = self.now_s, .entries = entries };
    }
};

/// Allocator wrapper that counts live bytes, peak bytes and operations. Wrap the application's allocator with it
/// and pass `allocator()` to `App.init`; `observability` publishes its counters as `memory/*` metrics.
/// Counters are atomic, so the wrapper is as thread safe as its child. It must not move while in use.
pub const TrackingAllocator = struct {
    child: std.mem.Allocator,
    live_bytes: std.atomic.Value(usize) = .init(0),
    peak_bytes: std.atomic.Value(usize) = .init(0),
    allocations: std.atomic.Value(u64) = .init(0),
    frees: std.atomic.Value(u64) = .init(0),
    failures: std.atomic.Value(u64) = .init(0),

    /// Copied counters of a `TrackingAllocator`.
    pub const Counters = struct {
        live_bytes: usize,
        peak_bytes: usize,
        /// Successful allocations since the start.
        allocations: u64,
        frees: u64,
        /// Allocations the child refused.
        failures: u64,

        /// Blocks currently allocated.
        pub fn liveBlocks(self: Counters) u64 {
            return self.allocations -| self.frees;
        }
    };

    /// Wraps `child`.
    pub fn init(child: std.mem.Allocator) TrackingAllocator {
        return .{ .child = child };
    }

    /// Allocator interface that counts through this wrapper.
    pub fn allocator(self: *TrackingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// Reads the counters. Fields are read one by one, so they may be slightly apart while other threads allocate.
    pub fn counters(self: *const TrackingAllocator) Counters {
        return .{
            .live_bytes = self.live_bytes.load(.monotonic),
            .peak_bytes = self.peak_bytes.load(.monotonic),
            .allocations = self.allocations.load(.monotonic),
            .frees = self.frees.load(.monotonic),
            .failures = self.failures.load(.monotonic),
        };
    }

    /// Restarts peak tracking from the current live size.
    pub fn resetPeak(self: *TrackingAllocator) void {
        self.peak_bytes.store(self.live_bytes.load(.monotonic), .monotonic);
    }

    fn grew(self: *TrackingAllocator, bytes: usize) void {
        const live = self.live_bytes.fetchAdd(bytes, .monotonic) + bytes;
        _ = self.peak_bytes.fetchMax(live, .monotonic);
    }

    fn resized(self: *TrackingAllocator, old: usize, new: usize) void {
        if (new >= old) self.grew(new - old) else _ = self.live_bytes.fetchSub(old - new, .monotonic);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret) orelse {
            _ = self.failures.fetchAdd(1, .monotonic);
            return null;
        };
        _ = self.allocations.fetchAdd(1, .monotonic);
        self.grew(len);
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret)) return false;
        self.resized(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret) orelse return null;
        self.resized(memory.len, new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret);
        _ = self.frees.fetchAdd(1, .monotonic);
        _ = self.live_bytes.fetchSub(memory.len, .monotonic);
    }
};
