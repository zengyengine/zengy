//! Frame & Simulation Timing (`core/time`).
//!
//! Provides Bevy-inspired `Time` resource, `Timer`, and `Stopwatch` utilities
//! with zero external dependencies.

const std = @import("std");

fn scaledDelta(raw: f32, scale: f32) f32 {
    const product = @as(f64, raw) * @as(f64, scale);
    return @floatCast(@min(product, @as(f64, std.math.floatMax(f32))));
}

fn addElapsed(elapsed: f64, delta: f32) f64 {
    const prior = if (std.math.isFinite(elapsed) and elapsed >= 0) elapsed else 0;
    const increment: f64 = delta;
    const maximum = std.math.floatMax(f64);
    return if (prior > maximum - increment) maximum else prior + increment;
}

/// Independent scaled clock for a subsystem, gameplay region, or simulation domain.
pub const Clock = struct {
    /// Unscaled delta supplied by the app's frame or fixed tick.
    raw_delta_s: f32 = 0,
    /// Scaled delta supplied by the app's frame or fixed tick.
    delta_s: f32 = 0,
    /// Scaled fixed simulation delta for fixed-update systems.
    fixed_delta_s: f32 = 0,
    /// Total elapsed scaled time, advanced once per app tick.
    elapsed_s: f64 = 0,
    /// Total elapsed unscaled time, advanced once per app tick.
    real_elapsed_s: f64 = 0,
    /// Multiplier applied to frame and fixed deltas.
    time_scale: f32 = 1,
    /// When true, scaled deltas are zero while real time continues.
    paused: bool = false,
    /// Number of frame or fixed ticks applied to this clock.
    tick_count: u64 = 0,

    /// Advances this clock from an unscaled host delta.
    pub fn advance(self: *Clock, raw_dt: f32) void {
        const raw = if (std.math.isFinite(raw_dt) and raw_dt > 0) raw_dt else 0;
        const scale = if (std.math.isFinite(self.time_scale) and self.time_scale >= 0) self.time_scale else 0;
        self.raw_delta_s = raw;
        self.real_elapsed_s = addElapsed(self.real_elapsed_s, raw);
        self.delta_s = if (self.paused) 0 else scaledDelta(raw, scale);
        self.elapsed_s = addElapsed(self.elapsed_s, self.delta_s);
        self.tick_count +%= 1;
    }

    /// Sets the scaled delta for the fixed simulation step without advancing frame elapsed time.
    pub fn setFixedDelta(self: *Clock, fixed_dt: f32) void {
        const fixed = if (std.math.isFinite(fixed_dt) and fixed_dt > 0) fixed_dt else 0;
        const scale = if (std.math.isFinite(self.time_scale) and self.time_scale >= 0) self.time_scale else 0;
        self.fixed_delta_s = if (self.paused) 0 else scaledDelta(fixed, scale);
    }
};

/// Named independent clocks. Names and storage are owned by the registry.
pub const ClockRegistry = struct {
    /// Allocator used for clock records and names.
    allocator: std.mem.Allocator,
    /// Named clocks stored behind stable heap addresses.
    clocks: std.StringHashMapUnmanaged(*Clock) = .empty,

    pub fn init(allocator: std.mem.Allocator) ClockRegistry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ClockRegistry) void {
        var keys = self.clocks.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        var values = self.clocks.valueIterator();
        while (values.next()) |clock| self.allocator.destroy(clock.*);
        self.clocks.deinit(self.allocator);
    }

    /// Returns an existing clock or creates a new clock at default scale 1.
    pub fn getOrCreate(self: *ClockRegistry, name: []const u8) !*Clock {
        if (self.clocks.get(name)) |clock| return clock;
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const clock = try self.allocator.create(Clock);
        errdefer self.allocator.destroy(clock);
        clock.* = .{};
        try self.clocks.put(self.allocator, owned_name, clock);
        return clock;
    }

    /// Returns a named clock or null when it has not been created.
    pub fn get(self: *ClockRegistry, name: []const u8) ?*Clock {
        return self.clocks.get(name);
    }

    /// Advances every registered clock by the same unscaled host delta.
    pub fn advance(self: *ClockRegistry, raw_dt: f32) void {
        var values = self.clocks.valueIterator();
        while (values.next()) |clock| clock.*.advance(raw_dt);
    }

    /// Updates each clock's scaled fixed delta without advancing frame elapsed time.
    pub fn setFixedDelta(self: *ClockRegistry, fixed_dt: f32) void {
        var values = self.clocks.valueIterator();
        while (values.next()) |clock| clock.*.setFixedDelta(fixed_dt);
    }

    /// Removes a clock and releases its owned name.
    pub fn remove(self: *ClockRegistry, name: []const u8) bool {
        const entry = self.clocks.fetchRemove(name) orelse return false;
        self.allocator.free(entry.key);
        self.allocator.destroy(entry.value);
        return true;
    }
};

/// Core timing resource updated automatically on every `App.tick()` / `App.tickFixed()`.
pub const Time = struct {
    /// Unscaled duration of the current frame in seconds.
    raw_delta_s: f32 = 0.0,
    /// Scaled duration of the current frame in seconds (`0.0` while `paused` is true).
    delta_s: f32 = 0.0,
    /// Fixed timestep duration in seconds (`Scheduler.fixed_dt`).
    fixed_delta_s: f32 = 1.0 / 60.0,
    /// Total scaled elapsed simulation time in seconds.
    elapsed_s: f64 = 0.0,
    /// Total unscaled elapsed time in seconds.
    real_elapsed_s: f64 = 0.0,
    /// Multiplier applied to `raw_delta_s` to compute `delta_s`.
    time_scale: f32 = 1.0,
    /// When `true`, `delta_s` is `0.0` and `elapsed_s` does not advance.
    paused: bool = false,
    /// Number of frames/ticks advanced so far.
    frame_count: u64 = 0,

    /// Advances `Time` by `raw_dt` seconds and records `fixed_dt`. Scaled f32 deltas saturate at
    /// the largest finite f32; elapsed f64 counters saturate at their largest finite value.
    pub fn advance(self: *Time, raw_dt: f32, fixed_dt: f32) void {
        const clamped_raw = if (std.math.isFinite(raw_dt) and raw_dt > 0.0) raw_dt else 0.0;
        const scale = if (std.math.isFinite(self.time_scale) and self.time_scale >= 0.0) self.time_scale else 0.0;
        self.raw_delta_s = clamped_raw;
        self.fixed_delta_s = if (std.math.isFinite(fixed_dt) and fixed_dt > 0.0) fixed_dt else 0.0;
        self.real_elapsed_s = addElapsed(self.real_elapsed_s, clamped_raw);
        if (self.paused) {
            self.delta_s = 0.0;
        } else {
            self.delta_s = scaledDelta(clamped_raw, scale);
            self.elapsed_s = addElapsed(self.elapsed_s, self.delta_s);
        }
        self.frame_count += 1;
    }
};

/// Tracks elapsed time with pause and reset support.
pub const Stopwatch = struct {
    elapsed_s: f32 = 0.0,
    paused: bool = false,

    /// Advances the stopwatch by `dt` seconds unless paused.
    pub fn tick(self: *Stopwatch, dt: f32) void {
        if (self.paused or !std.math.isFinite(dt) or dt <= 0.0) return;
        const prior = if (std.math.isFinite(self.elapsed_s) and self.elapsed_s >= 0.0) self.elapsed_s else 0.0;
        self.elapsed_s = @floatCast(@min(@as(f64, prior) + @as(f64, dt), @as(f64, std.math.floatMax(f32))));
    }

    /// Resets elapsed time to zero while preserving `paused`.
    pub fn reset(self: *Stopwatch) void {
        self.elapsed_s = 0.0;
    }
};

/// Behavior of a `Timer` when it reaches its target duration.
pub const TimerMode = enum {
    once,
    repeating,
};

/// Countdown/interval timer supporting `.once` and `.repeating` modes.
pub const Timer = struct {
    duration_s: f32,
    mode: TimerMode = .once,
    elapsed_s: f32 = 0.0,
    paused: bool = false,
    finished_flag: bool = false,
    times_finished_this_tick: u32 = 0,

    /// Creates a new `Timer` with `duration_s` and `mode`.
    pub fn init(duration_s: f32, mode: TimerMode) Timer {
        return .{
            .duration_s = if (std.math.isFinite(duration_s)) @max(0.0, duration_s) else 0.0,
            .mode = mode,
        };
    }

    /// Advances the timer by `dt` seconds and updates completion state for this tick.
    pub fn tick(self: *Timer, dt: f32) void {
        self.times_finished_this_tick = 0;
        if (self.paused or !std.math.isFinite(dt) or dt <= 0.0) return;

        if (self.mode == .once and self.finished_flag) return;

        if (!std.math.isFinite(self.duration_s) or self.duration_s <= 0.0) {
            self.finished_flag = true;
            self.times_finished_this_tick = 1;
            return;
        }

        const prior = if (std.math.isFinite(self.elapsed_s) and self.elapsed_s >= 0.0) self.elapsed_s else 0.0;
        const elapsed = @as(f64, prior) + @as(f64, dt);
        const duration: f64 = self.duration_s;
        if (elapsed >= duration) {
            switch (self.mode) {
                .once => {
                    self.elapsed_s = self.duration_s;
                    self.finished_flag = true;
                    self.times_finished_this_tick = 1;
                },
                .repeating => {
                    const completions = @floor(elapsed / duration);
                    const count: u32 = if (completions >= @as(f64, @floatFromInt(std.math.maxInt(u32)))) std.math.maxInt(u32) else @intFromFloat(completions);
                    self.elapsed_s = @floatCast(@mod(elapsed, duration));
                    self.finished_flag = true;
                    self.times_finished_this_tick = count;
                },
            }
        } else {
            self.elapsed_s = @floatCast(elapsed);
        }
    }

    /// Returns `true` if the timer has reached its duration at least once since creation/reset.
    pub fn finished(self: *const Timer) bool {
        return self.finished_flag;
    }

    /// Returns `true` if the timer completed during the most recent `tick()`.
    pub fn justFinished(self: *const Timer) bool {
        return self.times_finished_this_tick > 0;
    }

    /// Returns how many times the timer completed during the most recent `tick()`.
    pub fn timesFinishedThisTick(self: *const Timer) u32 {
        return self.times_finished_this_tick;
    }

    /// Returns normalized progress in `[0.0, 1.0]`.
    pub fn fraction(self: *const Timer) f32 {
        if (!std.math.isFinite(self.duration_s) or self.duration_s <= 0.0) return if (self.finished_flag) 1.0 else 0.0;
        if (!std.math.isFinite(self.elapsed_s)) return if (self.finished_flag) 1.0 else 0.0;
        return std.math.clamp(self.elapsed_s / self.duration_s, 0.0, 1.0);
    }

    /// Resets elapsed time and completion flags while keeping `duration_s`, `mode`, and `paused`.
    pub fn reset(self: *Timer) void {
        self.elapsed_s = 0.0;
        self.finished_flag = false;
        self.times_finished_this_tick = 0;
    }
};
