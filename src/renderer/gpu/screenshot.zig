//! Frame screenshots: copy the finished swapchain image into a readback buffer during the frame, then read it back
//! after `present` and write it as a PNG. The copy has to run inside the frame and the read after it, because the
//! buffer holds the image only once the frame has been submitted.
//!
//! Typical use: register `Screenshot.renderHook` with `frame.Order.ui + 1000`, call `request(path)`, present the
//! frame, then call `finish(io, device)`, which returns true when a file was written.

const std = @import("std");
const gpu = @import("gpu.zig");
const frame = @import("frame.zig");
const image_encode = @import("image_encode.zig");

/// One-frame capture. Keep the instance alive while its hook is registered.
pub const Screenshot = struct {
    allocator: std.mem.Allocator,
    pending_path: ?[]u8 = null,
    buffer: ?gpu.BufferHandle = null,
    width: u32 = 0,
    height: u32 = 0,
    pitch: u32 = 0,
    dpi: f32 = 1,
    format: gpu.TextureFormat = .bgra8_unorm,
    copied: bool = false,

    /// Starts with no pending request and no GPU buffer.
    pub fn init(allocator: std.mem.Allocator) Screenshot {
        return .{ .allocator = allocator };
    }

    /// Releases the pending path and the readback buffer. Pass the device that created the buffer.
    pub fn deinit(self: *Screenshot, device: gpu.GpuDevice) void {
        if (self.pending_path) |path| self.allocator.free(path);
        self.pending_path = null;
        if (self.buffer) |buffer| device.destroyBuffer(buffer);
        self.buffer = null;
    }

    /// Asks for the next frame that draws something to be written as a PNG at `path`. A new request replaces an
    /// unfinished one. The path is copied.
    pub fn request(self: *Screenshot, path: []const u8) !void {
        const owned = try self.allocator.dupe(u8, path);
        if (self.pending_path) |old| self.allocator.free(old);
        self.pending_path = owned;
        self.copied = false;
    }

    /// Frame renderer hook. It does nothing without a pending request, or when the frame drew nothing.
    pub fn renderHook(ctx: *anyopaque, input: *frame.FrameInput) anyerror!void {
        const self: *Screenshot = @ptrCast(@alignCast(ctx));
        if (self.pending_path == null or !input.color_target_used) return;

        const width = input.target.width;
        const height = input.target.height;
        const pitch = gpu.alignedBytesPerRow(width * 4);
        if (self.buffer == null or self.width != width or self.height != height) {
            if (self.buffer) |old| input.device.destroyBuffer(old);
            self.buffer = try input.device.createBuffer(.{
                .size = @as(u64, pitch) * height,
                .usage = .{ .map_read = true, .copy_dst = true },
            });
            self.width = width;
            self.height = height;
            self.pitch = pitch;
        }
        self.format = input.target.color_format;
        self.dpi = input.target.dpi_scale;
        try input.recorder.copySwapchainToBuffer(self.buffer.?, .{ .bytes_per_row = self.pitch, .rows_per_image = self.height });
        self.copied = true;
    }

    /// Call after `present`. If the hook copied a frame since the last request, reads it back, writes the PNG and
    /// returns true. Returns false when there was nothing to write. A format that is not 8-bit RGBA or BGRA clears
    /// the request and returns `error.UnsupportedScreenshotFormat`.
    pub fn finish(self: *Screenshot, io: std.Io, device: gpu.GpuDevice) !bool {
        if (!self.copied) return false;
        const path = self.pending_path orelse return false;
        self.copied = false;
        self.pending_path = null;
        defer self.allocator.free(path);
        if (!isRgba8Family(self.format)) return error.UnsupportedScreenshotFormat;

        const rows = try self.allocator.alloc(u8, @as(usize, self.pitch) * self.height);
        defer self.allocator.free(rows);
        try device.readBufferBlocking(self.buffer.?, 0, rows);

        const pixels = try self.allocator.alloc(u8, @as(usize, self.width) * self.height * 4);
        defer self.allocator.free(pixels);
        packRgba8(pixels, rows, self.width, self.height, self.pitch, self.format);
        try image_encode.writePngRgba8(self.allocator, io, path, self.width, self.height, pixels);
        return true;
    }
};

/// True for the 8-bit RGBA and BGRA formats that `packRgba8` understands.
pub fn isRgba8Family(format: gpu.TextureFormat) bool {
    return switch (format) {
        .rgba8_unorm, .rgba8_unorm_srgb, .bgra8_unorm, .bgra8_unorm_srgb => true,
        else => false,
    };
}

/// Copies a readback of `height` rows, each `pitch` bytes, into tight RGBA8 pixels in `out`. BGRA rows swap red and
/// blue. `out` must hold `width * height * 4` bytes, and `rows` must hold `pitch * height` bytes.
pub fn packRgba8(out: []u8, rows: []const u8, width: u32, height: u32, pitch: u32, format: gpu.TextureFormat) void {
    const swap = switch (format) {
        .bgra8_unorm, .bgra8_unorm_srgb => true,
        else => false,
    };
    const row_bytes = @as(usize, width) * 4;
    for (0..height) |y| {
        const src = rows[y * @as(usize, pitch) ..][0..row_bytes];
        const dst = out[y * row_bytes ..][0..row_bytes];
        if (!swap) {
            @memcpy(dst, src);
            continue;
        }
        for (0..width) |x| {
            dst[x * 4 + 0] = src[x * 4 + 2];
            dst[x * 4 + 1] = src[x * 4 + 1];
            dst[x * 4 + 2] = src[x * 4 + 0];
            dst[x * 4 + 3] = src[x * 4 + 3];
        }
    }
}

test "packRgba8 swaps BGRA channels and skips row padding" {
    // Two pixels per row, with a pitch of 12 bytes so each row carries 4 bytes of padding.
    const rows = [_]u8{
        1, 2,  3,  4,  5,  6,  7,  8,  0xEE, 0xEE, 0xEE, 0xEE,
        9, 10, 11, 12, 13, 14, 15, 16, 0xEE, 0xEE, 0xEE, 0xEE,
    };
    var out: [16]u8 = undefined;
    packRgba8(&out, &rows, 2, 2, 12, .bgra8_unorm);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 4, 7, 6, 5, 8, 11, 10, 9, 12, 15, 14, 13, 16 }, &out);

    var rgba: [16]u8 = undefined;
    packRgba8(&rgba, &rows, 2, 2, 12, .rgba8_unorm);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 }, &rgba);
}

test "only 8-bit RGBA and BGRA formats are accepted for screenshots" {
    try std.testing.expect(isRgba8Family(.rgba8_unorm));
    try std.testing.expect(isRgba8Family(.bgra8_unorm_srgb));
    try std.testing.expect(!isRgba8Family(.rgba16_float));
}
