//! Developer Tools & Per-Pass Frame Profiler (`official.dev_tools`).
//!
//! Provides a backend-agnostic `FrameProfilerService` (`engine.dev_tools.profiler/1`)
//! that tracks per-pass GPU/CPU timings (`Shadow`, `SSAO`, `Volumetric`, `Forward+`,
//! `Bloom`, `PostFX`, `Gizmos`, `UI`) and rolling frame history for editor tooling
//! and `remote` inspection.

const std = @import("std");
const engine = @import("engine");

/// Rolling FPS and frame-time statistics for an on-screen overlay (defined in frame_stats.zig).
pub const FrameStats = @import("frame_stats.zig").FrameStats;

/// Owner ID used when registering `official.dev_tools` services.
pub const MODULE_OWNER_ID: u64 = 2042;

/// Maximum number of render passes recorded per frame.
pub const MAX_PASSES: usize = 64;

/// Number of recent frame durations retained in the rolling history buffer.
pub const HISTORY_CAP: usize = 120;

/// Logical render pass category for grouping and summary metrics.
pub const PassCategory = enum(u8) {
    shadow = 0,
    ssao = 1,
    volumetric = 2,
    forward_plus = 3,
    bloom = 4,
    postfx = 5,
    gizmos = 6,
    ui = 7,
    other = 8,
    taa = 9,
    motion_blur = 10,
    depth_of_field = 11,
    screen_transport = 12,
    /// Passes without an engine category, such as those of plugins, reported under their own label.
    external = 13,
};

/// Single pass timing entry for one frame.
pub const PassTiming = struct {
    name: [32]u8 = @splat(0),
    name_len: u8 = 0,
    category: PassCategory = .other,
    duration_ms: f64 = 0.0,
    ema_ms: f64 = 0.0,

    /// Returns the pass name as a slice.
    pub fn nameSlice(self: *const PassTiming) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// Snapshot of all pass timings for one completed frame.
pub const FrameTimingSnapshot = struct {
    frame_index: u64 = 0,
    total_ms: f64 = 0.0,
    passes: [MAX_PASSES]PassTiming = @splat(.{}),
    pass_count: usize = 0,

    /// Returns the recorded passes for this frame.
    pub fn passSlice(self: *const FrameTimingSnapshot) []const PassTiming {
        return self.passes[0..self.pass_count];
    }
};

/// Cameras whose submission counters are kept for one frame export.
pub const MAX_CAMERA_SUBMISSIONS: usize = 8;

/// One camera's latest lit-pass submission. `camera_key` is the renderer view key.
pub const CameraSubmission = struct {
    camera_key: u64 = 0,
    stats: FrameSubmissionStats = .{},
};

/// Most recent CPU-side renderer submission counters for the active GPU backend.
pub const FrameSubmissionStats = struct {
    /// Objects queued for the visible lit pass.
    visible_objects: u32 = 0,
    /// Indexed draw calls recorded by the lit pass.
    recorded_draw_calls: u32 = 0,
    /// Triangles submitted by the lit pass, counting every instance.
    submitted_triangles: u64 = 0,
    /// Compatible opaque groups recorded with instancing.
    instanced_batches: u32 = 0,
    /// Objects submitted across instanced groups.
    instanced_objects: u32 = 0,
    /// Capacity of the reusable instance-transform storage buffer.
    instance_buffer_bytes: u64 = 0,
    /// Bytes written to the instance buffer for this submission. Zero when the previous upload was reused.
    instance_bytes_transmitted: u64 = 0,
    /// Culling mode the recorder actually used. `0` is CPU fallback.
    culling_execution_mode: u8 = 0,
    /// Why the effective mode is CPU fallback. `1` is feature disabled.
    culling_fallback_reason: u8 = 1,
    /// Camera view key of this submission. Zero when the frame has no camera key.
    camera_key: u64 = 0,
};

/// Collects per-pass timings and rolling frame-time metrics.
pub const FrameProfilerService = struct {
    enabled: bool = true,
    frame_active: bool = false,
    frame_start_ns: u64 = 0,
    frame_counter: u64 = 0,
    current_passes: [MAX_PASSES]PassTiming = @splat(.{}),
    current_pass_count: usize = 0,
    latest_snapshot: FrameTimingSnapshot = .{},
    /// Submission counters for the most recently recorded lit pass.
    submission: FrameSubmissionStats = .{},
    /// Latest submission of each camera recorded since `beginFrame` or `reset`.
    cameras: [MAX_CAMERA_SUBMISSIONS]CameraSubmission = @splat(.{}),
    /// Number of valid entries in `cameras`.
    camera_count: usize = 0,
    history: [HISTORY_CAP]f64 = @splat(0.0),
    history_head: usize = 0,
    history_len: usize = 0,
    ema_total_ms: f64 = 0.0,
    ema_by_category: [@typeInfo(PassCategory).@"enum".field_names.len]f64 = @splat(0.0),

    /// Records `stats` for `camera_key`. A repeated key replaces that camera.
    /// Extra cameras past the cap are dropped for the current frame only. `beginFrame` and `reset`
    /// clear the slots, so a later camera is recorded after earlier cameras are gone.
    pub fn recordCameraSubmission(self: *FrameProfilerService, camera_key: u64, stats: FrameSubmissionStats) void {
        for (self.cameras[0..self.camera_count]) |*slot| {
            if (slot.camera_key == camera_key) {
                slot.stats = stats;
                return;
            }
        }
        if (self.camera_count >= MAX_CAMERA_SUBMISSIONS) return;
        self.cameras[self.camera_count] = .{ .camera_key = camera_key, .stats = stats };
        self.camera_count += 1;
    }

    /// Latest submission for `camera_key` in the current profiler frame, or null when that camera
    /// has not been recorded since the last `beginFrame` or `reset`.
    pub fn cameraSubmission(self: *const FrameProfilerService, camera_key: u64) ?FrameSubmissionStats {
        for (self.cameras[0..self.camera_count]) |slot| {
            if (slot.camera_key == camera_key) return slot.stats;
        }
        return null;
    }

    /// Starts a new profiling frame at `now_ns` and clears the per-camera submission slots.
    /// Camera slots are cleared even when the profiler is disabled, so a later enable still
    /// sees a fresh frame and a ninth distinct `camera_key` is not dropped by stale slots.
    pub fn beginFrame(self: *FrameProfilerService, now_ns: u64) void {
        self.clearCameraSubmissions();
        if (!self.enabled) return;
        self.frame_active = true;
        self.frame_start_ns = now_ns;
        self.current_pass_count = 0;
    }

    fn clearCameraSubmissions(self: *FrameProfilerService) void {
        self.cameras = @splat(.{});
        self.camera_count = 0;
    }

    /// Records a render pass duration in nanoseconds under `name` and `category`.
    pub fn recordPass(self: *FrameProfilerService, name: []const u8, category: PassCategory, duration_ns: u64) void {
        if (!self.enabled or self.current_pass_count >= MAX_PASSES) return;
        const ms = @as(f64, @floatFromInt(duration_ns)) / 1_000_000.0;
        const cat_idx = @backingInt(category);
        const prev_ema = self.ema_by_category[cat_idx];
        const next_ema = if (self.frame_counter == 0 or prev_ema == 0.0) ms else (prev_ema * 0.9 + ms * 0.1);
        self.ema_by_category[cat_idx] = next_ema;

        var entry = PassTiming{
            .category = category,
            .duration_ms = ms,
            .ema_ms = next_ema,
        };
        const copy_len = @min(name.len, entry.name.len);
        @memcpy(entry.name[0..copy_len], name[0..copy_len]);
        entry.name_len = @intCast(copy_len);

        self.current_passes[self.current_pass_count] = entry;
        self.current_pass_count += 1;
    }

    /// Finalizes the active frame at `now_ns` and publishes `latest_snapshot`.
    pub fn endFrame(self: *FrameProfilerService, now_ns: u64) void {
        if (!self.enabled or !self.frame_active) return;
        self.frame_active = false;
        self.frame_counter += 1;

        const total_ns: u64 = if (now_ns >= self.frame_start_ns) now_ns - self.frame_start_ns else 0;
        var total_ms: f64 = @as(f64, @floatFromInt(total_ns)) / 1_000_000.0;
        if (total_ms == 0.0 and self.current_pass_count > 0) {
            var sum_ms: f64 = 0.0;
            for (self.current_passes[0..self.current_pass_count]) |p| sum_ms += p.duration_ms;
            total_ms = sum_ms;
        }

        self.ema_total_ms = if (self.frame_counter == 1) total_ms else (self.ema_total_ms * 0.9 + total_ms * 0.1);
        self.history[self.history_head] = total_ms;
        self.history_head = (self.history_head + 1) % HISTORY_CAP;
        if (self.history_len < HISTORY_CAP) self.history_len += 1;

        self.latest_snapshot = .{
            .frame_index = self.frame_counter,
            .total_ms = total_ms,
            .passes = self.current_passes,
            .pass_count = self.current_pass_count,
        };
    }

    /// Returns the pass timings from the most recently completed frame.
    pub fn latestPasses(self: *const FrameProfilerService) []const PassTiming {
        return self.latest_snapshot.passSlice();
    }

    /// Returns the smoothed total frame duration in milliseconds.
    pub fn totalFrameMs(self: *const FrameProfilerService) f64 {
        return if (self.ema_total_ms > 0.0) self.ema_total_ms else self.latest_snapshot.total_ms;
    }

    /// Returns estimated frames per second from the smoothed frame duration.
    pub fn fps(self: *const FrameProfilerService) f64 {
        const ms = self.totalFrameMs();
        if (ms <= 1e-6) return 0.0;
        return 1000.0 / ms;
    }

    /// Returns the smoothed duration (ms) for a specific `PassCategory`.
    pub fn passMs(self: *const FrameProfilerService, category: PassCategory) f64 {
        return self.ema_by_category[@backingInt(category)];
    }

    /// Copies retained frame durations into `out`, oldest first. Returns the number of samples written.
    pub fn copyHistory(self: *const FrameProfilerService, out: []f64) usize {
        const count = @min(out.len, self.history_len);
        if (count == 0) return 0;
        const start = if (self.history_len < HISTORY_CAP) 0 else self.history_head;
        for (0..count) |i| {
            out[i] = self.history[(start + i) % HISTORY_CAP];
        }
        return count;
    }

    /// Returns a percentile of the retained frame-duration history, with `percentile` clamped to [0, 1].
    pub fn frameTimePercentileMs(self: *const FrameProfilerService, percentile: f64) f64 {
        if (self.history_len == 0 or !std.math.isFinite(percentile)) return 0;
        var samples: [HISTORY_CAP]f64 = undefined;
        @memcpy(samples[0..self.history_len], self.history[0..self.history_len]);
        std.mem.sort(f64, samples[0..self.history_len], {}, frameTimeLess);
        const p = std.math.clamp(percentile, 0.0, 1.0);
        const index: usize = @intFromFloat(@ceil(p * @as(f64, @floatFromInt(self.history_len - 1))));
        return samples[index];
    }

    /// Clears recorded pass history, counters, and per-camera submission slots.
    pub fn reset(self: *FrameProfilerService) void {
        self.frame_active = false;
        self.frame_counter = 0;
        self.current_pass_count = 0;
        self.latest_snapshot = .{};
        self.submission = .{};
        self.clearCameraSubmissions();
        @memset(&self.history, 0.0);
        self.history_head = 0;
        self.history_len = 0;
        self.ema_total_ms = 0.0;
        @memset(&self.ema_by_category, 0.0);
    }
};

fn frameTimeLess(_: void, a: f64, b: f64) bool {
    return a < b;
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    try app.resources.insert(FrameProfilerService, .{});
    const svc = app.resources.get(FrameProfilerService).?;
    try app.services.register(.{
        .capability = "engine.dev_tools.profiler",
        .major_version = 1,
        .provider_id = "official.dev_tools",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = svc,
        .api_size = @sizeOf(FrameProfilerService),
    });
}

/// Publishes profiler results as metrics when the app has a `MetricsRegistry`.
const MetricsPublisher = struct {
    profiler: *const FrameProfilerService,
    last_frame: u64 = 0,

    fn sample(context: *anyopaque, registry: *engine.MetricsRegistry) void {
        const self: *MetricsPublisher = @ptrCast(@alignCast(context));
        const snapshot = &self.profiler.latest_snapshot;
        // GPU results arrive late and not every frame; publishing one twice would distort the statistics.
        if (snapshot.frame_index == self.last_frame) return;
        self.last_frame = snapshot.frame_index;

        var gpu_total: f64 = 0;
        for (snapshot.passSlice()) |*pass| {
            gpu_total += pass.duration_ms;
            var buffer: [48]u8 = undefined;
            publish(registry, passMetricName(&buffer, pass.nameSlice()), .milliseconds, pass.duration_ms);
        }
        publish(registry, "gpu/passes_time", .milliseconds, gpu_total);
        const submission = self.profiler.submission;
        publish(registry, "renderer/visible_objects", .count, @floatFromInt(submission.visible_objects));
        publish(registry, "renderer/draw_calls", .count, @floatFromInt(submission.recorded_draw_calls));
        publish(registry, "renderer/triangles", .count, @floatFromInt(submission.submitted_triangles));
        publish(registry, "renderer/instanced_objects", .count, @floatFromInt(submission.instanced_objects));
    }

    fn publish(registry: *engine.MetricsRegistry, name: []const u8, unit: engine.metrics.MetricUnit, value: f64) void {
        // A metric that cannot be registered is skipped; measuring must not stop the frame.
        const id = registry.getOrRegister(.{ .name = name, .unit = unit, .owner_id = MODULE_OWNER_ID }) catch return;
        registry.record(id, value);
    }

    /// `gpu/pass/<name>` in lower case, with every character that metric names reject replaced by `_`.
    fn passMetricName(buffer: *[48]u8, pass_name: []const u8) []const u8 {
        const prefix = "gpu/pass/";
        @memcpy(buffer[0..prefix.len], prefix);
        const n = @min(pass_name.len, buffer.len - prefix.len);
        for (pass_name[0..n], buffer[prefix.len..][0..n]) |byte, *out| {
            out.* = if (std.ascii.isAlphanumeric(byte) or byte == '+' or byte == '-' or byte == '.') std.ascii.toLower(byte) else '_';
        }
        return buffer[0 .. prefix.len + n];
    }
};

fn startModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const registry = app.resources.get(engine.MetricsRegistry) orelse return;
    try app.resources.insert(MetricsPublisher, .{ .profiler = app.resources.get(FrameProfilerService) orelse return });
    try registry.addSource(.{
        .context = app.resources.get(MetricsPublisher).?,
        .owner_id = MODULE_OWNER_ID,
        .sample = MetricsPublisher.sample,
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    if (app.resources.get(engine.MetricsRegistry)) |registry| _ = registry.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(MetricsPublisher);
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(FrameProfilerService);
}

/// Metric drawn by the public performance overlay.
pub const OverlayMetric = enum {
    frame_time,
    fps,
};

/// Public performance overlay. An external consumer toggles it with `toggleKey`, selects a metric,
/// and reads the drawn pixels. The overlay does not expose renderer internals.
pub const PerformancePanel = struct {
    /// Overlay width in pixels.
    pub const width: u32 = 128;
    /// Overlay height in pixels.
    pub const height: u32 = 48;
    /// Whether the overlay is shown.
    visible: bool = false,
    /// Key that toggles the overlay. The default is F3.
    toggle_key: []const u8 = "F3",
    /// Metric drawn when the overlay is visible.
    metric: OverlayMetric = .frame_time,

    /// Shows the overlay when it is hidden, and hides it when it is shown.
    pub fn toggle(self: *PerformancePanel) void {
        self.visible = !self.visible;
    }

    /// Toggles when `key` matches `toggle_key`. Returns whether the overlay changed.
    pub fn toggleKey(self: *PerformancePanel, key: []const u8) bool {
        if (!std.mem.eql(u8, key, self.toggle_key)) return false;
        self.toggle();
        return true;
    }

    /// Selects the metric the overlay draws.
    pub fn selectMetric(self: *PerformancePanel, metric: OverlayMetric) void {
        self.metric = metric;
    }

    /// Byte length of one overlay frame.
    pub fn overlayBytes() usize {
        return @as(usize, width) * height * 4;
    }

    /// Draws frame history into `pixels` when the overlay is visible. Hidden overlays stay clear.
    /// `pixels` must hold `overlayBytes()` RGBA bytes. Returns whether any bar was drawn.
    pub fn draw(self: *const PerformancePanel, profiler: *const FrameProfilerService, pixels: []u8) bool {
        if (pixels.len < overlayBytes()) return false;
        @memset(pixels[0..overlayBytes()], 0);
        if (!self.visible) return false;
        var samples: [HISTORY_CAP]f64 = undefined;
        const count = profiler.copyHistory(&samples);
        if (count == 0) return false;
        var peak: f64 = 1;
        for (samples[0..count]) |sample| peak = @max(peak, sample);
        const bar_w: usize = @max(@as(usize, 1), width / @max(count, 1));
        var drawn = false;
        for (samples[0..count], 0..) |sample, index| {
            const value = switch (self.metric) {
                .frame_time => sample,
                .fps => if (sample <= 1e-6) 0 else 1000.0 / sample,
            };
            const scale = switch (self.metric) {
                .frame_time => peak,
                .fps => 120.0,
            };
            const ratio = std.math.clamp(value / scale, 0.0, 1.0);
            const bar_h: u32 = @intFromFloat(@round(ratio * @as(f64, @floatFromInt(height - 2))));
            if (bar_h == 0) continue;
            const x0: usize = @min(width - 1, index * bar_w);
            const x1: usize = @min(width, x0 + bar_w);
            var y: usize = height - bar_h;
            while (y < height) : (y += 1) {
                var x = x0;
                while (x < x1) : (x += 1) {
                    const i = (y * width + x) * 4;
                    pixels[i] = 40;
                    pixels[i + 1] = 200;
                    pixels[i + 2] = 90;
                    pixels[i + 3] = 255;
                    drawn = true;
                }
            }
        }
        return drawn;
    }
};

/// Returns the `official.dev_tools` module descriptor.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.dev_tools",
            .version = "0.1.0",
            .provides_capabilities = &.{"engine.dev_tools.profiler/1"},
            .required_capabilities = &.{},
        },
        .build = buildModule,
        .start = startModule,
        .stop = stopModule,
    };
}
