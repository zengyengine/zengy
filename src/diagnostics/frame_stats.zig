//! Rolling frame-time statistics for an on-screen FPS overlay.
//!
//! `FrameStats` keeps the last `WINDOW` frame durations in a ring buffer and answers average FPS, worst frame and a
//! one-line summary. It holds no allocations and does no I/O, so a host can feed it every frame and draw the text.

const std = @import("std");

pub const FrameStats = struct {
    /// Number of frames kept in the window.
    pub const WINDOW: usize = 120;

    samples: [WINDOW]f32 = @splat(0),
    len: usize = 0,
    next: usize = 0,

    /// Records one frame duration in seconds. Non-finite and non-positive durations are ignored, so a paused or
    /// broken clock cannot make the average divide by zero.
    pub fn push(self: *FrameStats, seconds: f32) void {
        if (!std.math.isFinite(seconds) or seconds <= 0) return;
        self.samples[self.next] = seconds;
        self.next = (self.next + 1) % WINDOW;
        if (self.len < WINDOW) self.len += 1;
    }

    /// Frames per second over the window: frames divided by their total duration. Zero when no samples exist.
    pub fn averageFps(self: *const FrameStats) f32 {
        const total = self.totalSeconds();
        if (self.len == 0 or total <= 0) return 0;
        return @as(f32, @floatFromInt(self.len)) / total;
    }

    /// The longest frame in the window, in milliseconds.
    pub fn worstFrameMs(self: *const FrameStats) f32 {
        var worst: f32 = 0;
        for (self.samples[0..self.len]) |s| worst = @max(worst, s);
        return worst * 1000.0;
    }

    /// Writes `"<fps> fps  <avg> ms avg  <worst> ms worst"` into `buf`. Returns the written slice.
    pub fn formatLine(self: *const FrameStats, buf: []u8) ![]const u8 {
        const avg_ms: f32 = if (self.len == 0) 0 else self.totalSeconds() * 1000.0 / @as(f32, @floatFromInt(self.len));
        return std.fmt.bufPrint(buf, "{d:.0} fps  {d:.2} ms avg  {d:.2} ms worst", .{ self.averageFps(), avg_ms, self.worstFrameMs() });
    }

    fn totalSeconds(self: *const FrameStats) f32 {
        var total: f32 = 0;
        for (self.samples[0..self.len]) |s| total += s;
        return total;
    }
};

test "average FPS and worst frame come from the window" {
    var stats = FrameStats{};
    for (0..4) |_| stats.push(0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 10), stats.averageFps(), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 100), stats.worstFrameMs(), 1e-3);

    // Four frames of 0.1 s and one of 0.25 s: 5 frames in 0.65 s, and the worst frame is 250 ms.
    stats.push(0.25);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0 / 0.65), stats.averageFps(), 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 250), stats.worstFrameMs(), 1e-3);
}

test "old frames leave the window and invalid durations are ignored" {
    var stats = FrameStats{};
    stats.push(0.5); // slot 0
    // 120 more frames overwrite every slot, including slot 0, so the 0.5 s frame is gone.
    for (0..FrameStats.WINDOW) |_| stats.push(0.01);
    try std.testing.expectEqual(FrameStats.WINDOW, stats.len);
    try std.testing.expectApproxEqAbs(@as(f32, 100), stats.averageFps(), 1e-2);
    try std.testing.expectApproxEqAbs(@as(f32, 10), stats.worstFrameMs(), 1e-3);

    const before = stats.len;
    stats.push(0);
    stats.push(-1);
    stats.push(std.math.nan(f32));
    stats.push(std.math.inf(f32));
    try std.testing.expectEqual(before, stats.len);
    try std.testing.expectApproxEqAbs(@as(f32, 100), stats.averageFps(), 1e-2);
}

test "an empty window reports zeros and a readable line" {
    var stats = FrameStats{};
    try std.testing.expectEqual(@as(f32, 0), stats.averageFps());
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("0 fps  0.00 ms avg  0.00 ms worst", try stats.formatLine(&buf));

    for (0..10) |_| stats.push(1.0 / 60.0);
    const line = try stats.formatLine(&buf);
    try std.testing.expectEqualStrings("60 fps  16.67 ms avg  16.67 ms worst", line);
}
