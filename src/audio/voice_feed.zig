//! Position of one voice in its decoded source, for providers whose audio device pulls data in blocks.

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

    /// Whether every frame was handed out. A loop never ends unless its source is empty.
    pub fn atEnd(self: *const VoiceFeed) bool {
        return self.offset == self.bytes.len;
    }
};
