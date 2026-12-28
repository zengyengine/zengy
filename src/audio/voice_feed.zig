//! Position of one voice in its decoded source, for providers whose audio device pulls data in blocks, and the
//! bookkeeping that keeps voices moving while no device exists.

const std = @import("std");

/// Hands out a source in blocks of whole frames, once or in a loop. It borrows the source and does no locking: one
/// thread reads it at a time.
pub const VoiceFeed = struct {
    bytes: []const u8,
    frame_size: usize,
    looping: bool,
    offset: usize = 0,

    /// Starts at the first frame of `bytes`. An incomplete last frame is ignored. `frame_size` must not be zero.
    pub fn init(bytes: []const u8, frame_size: usize, looping: bool) VoiceFeed {
        return .{ .bytes = bytes[0 .. bytes.len - bytes.len % frame_size], .frame_size = frame_size, .looping = looping };
    }

    /// Returns the next block of at most `max_bytes` and moves past it. A block ends at the end of the source, so a
    /// loop needs more than one call to fill a request across its seam. An empty block means that nothing is left or
    /// that `max_bytes` holds no whole frame.
    pub fn next(self: *VoiceFeed, max_bytes: usize) []const u8 {
        const len = @min(max_bytes - max_bytes % self.frame_size, self.bytes.len - self.offset);
        const block = self.bytes[self.offset..][0..len];
        self.offset += len;
        if (self.looping and self.offset == self.bytes.len) self.offset = 0;
        return block;
    }

    /// Moves past `frames` frames without reading them.
    pub fn skip(self: *VoiceFeed, frames: usize) void {
        if (self.bytes.len == 0) return;
        const position = self.offset +| frames *| self.frame_size;
        self.offset = if (self.looping) (self.offset + frames % (self.bytes.len / self.frame_size) * self.frame_size) % self.bytes.len else @min(position, self.bytes.len);
    }

    /// Whether every frame was handed out. A loop never ends unless its source is empty.
    pub fn atEnd(self: *const VoiceFeed) bool {
        return self.offset == self.bytes.len;
    }
};

/// Moves a voice through its source by elapsed time while no device plays it, so that a one-shot still ends and a loop
/// continues at the right place when a device appears.
pub const SilentClock = struct {
    last_ns: u64,
    /// Part of a frame carried to the next call.
    remainder: f64 = 0,

    /// Starts counting at `now_ns`. Start again after a pause.
    pub fn init(now_ns: u64) SilentClock {
        return .{ .last_ns = now_ns };
    }

    /// Skips the frames that play between the last call and `now_ns` at `frames_per_second`.
    pub fn advance(self: *SilentClock, feed: *VoiceFeed, now_ns: u64, frames_per_second: f64) void {
        const elapsed: f64 = @floatFromInt(now_ns -| self.last_ns);
        self.last_ns = @max(self.last_ns, now_ns);
        const frames = elapsed * frames_per_second / std.time.ns_per_s + self.remainder;
        const whole = @floor(frames);
        self.remainder = frames - whole;
        feed.skip(std.math.lossyCast(usize, whole));
    }
};

/// Spaces the attempts to open an output device, so that a machine without one does not stall frames.
pub const DeviceRetry = struct {
    next_ns: u64,
    delay_ns: u64 = first_delay_ns,

    const first_delay_ns = 2 * std.time.ns_per_s;
    const max_delay_ns = 32 * std.time.ns_per_s;

    /// Schedules the first attempt after a failure at `now_ns`.
    pub fn init(now_ns: u64) DeviceRetry {
        return .{ .next_ns = now_ns + first_delay_ns };
    }

    /// Whether to try again at `now_ns`.
    pub fn due(self: *const DeviceRetry, now_ns: u64) bool {
        return now_ns >= self.next_ns;
    }

    /// Schedules the next attempt after a failure at `now_ns`. Starting the audio system may block, so each failure of
    /// it doubles the delay. Looking for a device in a running system is `cheap` and keeps the short delay.
    pub fn failed(self: *DeviceRetry, now_ns: u64, cheap: bool) void {
        self.delay_ns = if (cheap) first_delay_ns else @min(self.delay_ns * 2, max_delay_ns);
        self.next_ns = now_ns + self.delay_ns;
    }
};
