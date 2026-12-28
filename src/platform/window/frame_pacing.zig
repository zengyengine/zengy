//! Frame pacing decision for loops that own the display: how long to wait after a frame.
//!
//! Without a cap the display paces the loop, because presenting blocks until the next refresh. `FramePacer` only
//! steps in when frames keep finishing faster than the display can show them, which means that nothing blocks:
//! no renderer presents, or the window is occluded and its frames are skipped. The decision uses only the times
//! given to it, so tests need no clock.

const std = @import("std");

/// Refresh rate assumed when the platform does not report one. That is mostly the case on virtual displays, where
/// presenting often does not block either.
pub const unknown_refresh_hz: f32 = 60;

/// Frames that may finish ahead of the display before the fallback waits. A swapchain accepts a few frames without
/// blocking, for example after a hitch.
const free_frames = 3;

/// Limits that apply to one frame.
pub const Limits = struct {
    /// Maximum frames per second, or null to follow the display. Values that are not positive and finite are ignored.
    max_fps: ?f32 = null,
    /// Refresh rate of the display that shows the window; 0 when unknown.
    refresh_hz: f32 = 0,
};

/// Decides the wait at the end of each frame of a loop.
pub const FramePacer = struct {
    /// Time at which the current frame should end.
    due_ns: u64,

    /// Starts pacing at `now_ns`. Call it again after a pause so that the pause is not caught up.
    pub fn init(now_ns: u64) FramePacer {
        return .{ .due_ns = now_ns };
    }

    /// Ends a frame at `now_ns` and returns how many nanoseconds to wait before the next one.
    pub fn endFrame(self: *FramePacer, now_ns: u64, limits: Limits) u64 {
        if (validRate(limits.max_fps orelse 0)) |fps| {
            const period = periodNs(fps);
            self.due_ns += period;
            if (self.due_ns > now_ns) return self.due_ns - now_ns;
            // A slightly late frame shortens the next wait and keeps the average rate. A hitch is not caught up.
            if (now_ns - self.due_ns >= period) self.due_ns = now_ns;
            return 0;
        }
        // Slightly faster than the display, so a loop paced by the display never gets ahead and never waits here.
        const period = periodNs((validRate(limits.refresh_hz) orelse unknown_refresh_hz) * 1.125);
        self.due_ns = @max(self.due_ns + period, now_ns);
        return (self.due_ns - now_ns) -| free_frames * period;
    }
};

fn validRate(hz: f32) ?f32 {
    return if (std.math.isFinite(hz) and hz > 0) hz else null;
}

fn periodNs(hz: f32) u64 {
    // The lower bound on the rate keeps the period finite in nanoseconds.
    return @intFromFloat(@as(f64, std.time.ns_per_s) / @max(@as(f64, hz), 0.001));
}
