//! Minimal 8-bit non-interlaced PNG (RGB/RGBA) decoder for `visual-ui` embedded icons.

const std = @import("std");

const png_signature = [8]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };

pub const Rgba8 = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    pub fn deinit(self: Rgba8, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
    }
};

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p: i32 = @as(i32, a) + @as(i32, b) - @as(i32, c);
    const pa = @abs(p - @as(i32, a));
    const pb = @abs(p - @as(i32, b));
    const pc = @abs(p - @as(i32, c));
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// Decodes an 8-bit non-interlaced RGB or RGBA PNG into tightly packed RGBA8 pixels.
pub fn decodePngRgba8(allocator: std.mem.Allocator, bytes: []const u8) !Rgba8 {
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], &png_signature)) return error.InvalidPng;

    var pos: usize = 8;
    var width: u32 = 0;
    var height: u32 = 0;
    var color_type: u8 = 0;
    var ihdr_seen = false;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(allocator);

    while (pos + 12 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        const tag = bytes[pos + 4 ..][0..4];
        const data_start = pos + 8;
        if (data_start + len + 4 > bytes.len) return error.InvalidPng;
        const data = bytes[data_start .. data_start + len];
        pos = data_start + len + 4;

        if (std.mem.eql(u8, tag, "IHDR")) {
            if (len != 13) return error.InvalidPng;
            width = std.mem.readInt(u32, data[0..4], .big);
            height = std.mem.readInt(u32, data[4..8], .big);
            const bit_depth = data[8];
            color_type = data[9];
            if (width == 0 or height == 0 or bit_depth != 8) return error.UnsupportedPng;
            if (color_type != 6 and color_type != 2) return error.UnsupportedPng;
            if (data[10] != 0 or data[11] != 0 or data[12] != 0) return error.UnsupportedPng;
            ihdr_seen = true;
        } else if (std.mem.eql(u8, tag, "IDAT")) {
            try idat.appendSlice(allocator, data);
        } else if (std.mem.eql(u8, tag, "IEND")) {
            break;
        }
    }

    if (!ihdr_seen or idat.items.len == 0) return error.InvalidPng;

    const bpp: usize = if (color_type == 6) 4 else 3;
    const stride = @as(usize, width) * bpp;
    const expected_raw = (@as(usize, height)) * (1 + stride);

    var in_reader = std.Io.Reader.fixed(idat.items);
    var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var decomp = std.compress.flate.Decompress.init(&in_reader, .zlib, &flate_buf);
    var raw_out: std.Io.Writer.Allocating = .init(allocator);
    defer raw_out.deinit();
    _ = try decomp.reader.streamRemaining(&raw_out.writer);
    const raw = raw_out.written();
    if (raw.len < expected_raw) return error.InvalidPng;

    const rgba = try allocator.alloc(u8, @as(usize, width) * @as(usize, height) * 4);
    errdefer allocator.free(rgba);

    const prev_row = try allocator.alloc(u8, stride);
    defer allocator.free(prev_row);
    @memset(prev_row, 0);

    const cur_row = try allocator.alloc(u8, stride);
    defer allocator.free(cur_row);

    for (0..height) |y| {
        const row_in = raw[y * (1 + stride) ..];
        const filter = row_in[0];
        const src = row_in[1 .. 1 + stride];

        for (0..stride) |i| {
            const left: u8 = if (i >= bpp) cur_row[i - bpp] else 0;
            const up: u8 = prev_row[i];
            const up_left: u8 = if (i >= bpp) prev_row[i - bpp] else 0;
            cur_row[i] = switch (filter) {
                0 => src[i],
                1 => src[i] +% left,
                2 => src[i] +% up,
                3 => src[i] +% @as(u8, @intCast((@as(u16, left) + @as(u16, up)) / 2)),
                4 => src[i] +% paeth(left, up, up_left),
                else => return error.InvalidPng,
            };
        }

        const dst = rgba[y * @as(usize, width) * 4 ..][0 .. @as(usize, width) * 4];
        if (bpp == 4) {
            @memcpy(dst, cur_row);
        } else {
            for (0..width) |x| {
                dst[x * 4 + 0] = cur_row[x * 3 + 0];
                dst[x * 4 + 1] = cur_row[x * 3 + 1];
                dst[x * 4 + 2] = cur_row[x * 3 + 2];
                dst[x * 4 + 3] = 255;
            }
        }
        @memcpy(prev_row, cur_row);
    }

    return .{ .width = width, .height = height, .pixels = rgba };
}
