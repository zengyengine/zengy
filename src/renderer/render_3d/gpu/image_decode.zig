//! Self-contained PNG decoder for `gpu_3d` texture uploads.
//!
//! Supports 8-bit non-interlaced PNGs (Grayscale, RGB, Palette/PLTE + tRNS,
//! Grayscale+Alpha, RGBA) using `std.compress.flate` zlib decompression and
//! PNG scanline filters 0..4.

const std = @import("std");

/// Maximum supported image width or height in pixels.
pub const MAX_IMAGE_DIM: u32 = 16_384;
/// Maximum decoded RGBA8 buffer size in bytes (256 MiB).
pub const MAX_DECODED_BYTES: usize = 256 * 1024 * 1024;

pub const DecodedImage = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    pub fn deinit(self: DecodedImage, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
    }
};

const png_signature = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };

fn paethPredictor(a: u8, b: u8, c: u8) u8 {
    const ia: i32 = @intCast(a);
    const ib: i32 = @intCast(b);
    const ic: i32 = @intCast(c);
    const p = ia + ib - ic;
    const pa: u32 = @abs(p - ia);
    const pb: u32 = @abs(p - ib);
    const pc: u32 = @abs(p - ic);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// Decodes a PNG byte stream into tightly packed RGBA8 pixels.
pub fn decodePng(allocator: std.mem.Allocator, bytes: []const u8) !DecodedImage {
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], &png_signature)) {
        return error.InvalidPngSignature;
    }

    var pos: usize = 8;
    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 0;
    var ihdr_seen = false;
    var iend_seen = false;

    var palette: []const u8 = &.{};
    var trns: []const u8 = &.{};
    var idat_buf: std.ArrayList(u8) = .empty;
    defer idat_buf.deinit(allocator);

    while (pos + 12 <= bytes.len) {
        const chunk_len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        const chunk_type = bytes[pos + 4 ..][0..4];
        const data_start = pos + 8;
        const data_end = data_start + @as(usize, chunk_len);
        if (data_end + 4 > bytes.len) return error.TruncatedPngChunk;
        const chunk_data = bytes[data_start..data_end];
        pos = data_end + 4;

        if (std.mem.eql(u8, chunk_type, "IHDR")) {
            if (chunk_data.len != 13) return error.InvalidPngHeader;
            width = std.mem.readInt(u32, chunk_data[0..4], .big);
            height = std.mem.readInt(u32, chunk_data[4..8], .big);
            bit_depth = chunk_data[8];
            color_type = chunk_data[9];
            const compression = chunk_data[10];
            const filter = chunk_data[11];
            const interlace = chunk_data[12];
            if (width == 0 or height == 0) return error.InvalidPngDimensions;
            if (width > MAX_IMAGE_DIM or height > MAX_IMAGE_DIM) return error.ImageTooLarge;
            if (bit_depth != 8) return error.UnsupportedPngBitDepth;
            if (compression != 0 or filter != 0 or interlace != 0) return error.UnsupportedPngFormat;
            ihdr_seen = true;
        } else if (std.mem.eql(u8, chunk_type, "PLTE")) {
            palette = chunk_data;
        } else if (std.mem.eql(u8, chunk_type, "tRNS")) {
            trns = chunk_data;
        } else if (std.mem.eql(u8, chunk_type, "IDAT")) {
            try idat_buf.appendSlice(allocator, chunk_data);
        } else if (std.mem.eql(u8, chunk_type, "IEND")) {
            iend_seen = true;
            break;
        }
    }

    if (!ihdr_seen or !iend_seen or idat_buf.items.len == 0) {
        return error.InvalidPngStructure;
    }

    const bpp: usize = switch (color_type) {
        0 => 1, // Grayscale
        2 => 3, // RGB
        3 => 1, // Indexed
        4 => 2, // Grayscale + Alpha
        6 => 4, // RGBA
        else => return error.UnsupportedPngColorType,
    };

    const stride = std.math.mul(usize, @as(usize, width), bpp) catch return error.ImageTooLarge;
    const row_len = std.math.add(usize, 1, stride) catch return error.ImageTooLarge;
    const expected_raw_len = std.math.mul(usize, @as(usize, height), row_len) catch return error.ImageTooLarge;
    const pixel_count = std.math.mul(usize, @as(usize, width), @as(usize, height)) catch return error.ImageTooLarge;
    const rgba_len = std.math.mul(usize, pixel_count, 4) catch return error.ImageTooLarge;
    if (rgba_len > MAX_DECODED_BYTES or expected_raw_len > MAX_DECODED_BYTES + MAX_IMAGE_DIM) {
        return error.ImageTooLarge;
    }

    var reader: std.Io.Reader = .fixed(idat_buf.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decomp: std.compress.flate.Decompress = .init(&reader, .zlib, &window);

    const raw = try allocator.alloc(u8, expected_raw_len);
    defer allocator.free(raw);
    try decomp.reader.readSliceAll(raw);

    const unfilt_len = std.math.mul(usize, @as(usize, height), stride) catch return error.ImageTooLarge;
    const unfilt = try allocator.alloc(u8, unfilt_len);
    defer allocator.free(unfilt);

    for (0..height) |y| {
        const src_row = raw[y * (1 + stride) ..][0 .. 1 + stride];
        const filter_type = src_row[0];
        const filt_data = src_row[1..];
        const dst_row = unfilt[y * stride ..][0..stride];
        const prev_row: ?[]const u8 = if (y > 0) unfilt[(y - 1) * stride ..][0..stride] else null;

        for (0..stride) |i| {
            const x = filt_data[i];
            const a: u8 = if (i >= bpp) dst_row[i - bpp] else 0;
            const b: u8 = if (prev_row) |pr| pr[i] else 0;
            const c: u8 = if (i >= bpp and prev_row != null) prev_row.?[i - bpp] else 0;

            dst_row[i] = switch (filter_type) {
                0 => x,
                1 => x +% a,
                2 => x +% b,
                3 => x +% @as(u8, @intCast((@as(u16, a) + @as(u16, b)) >> 1)),
                4 => x +% paethPredictor(a, b, c),
                else => return error.InvalidPngFilter,
            };
        }
    }

    const rgba = try allocator.alloc(u8, rgba_len);
    errdefer allocator.free(rgba);
    switch (color_type) {
        0 => {
            for (0..pixel_count) |i| {
                const g = unfilt[i];
                rgba[i * 4 + 0] = g;
                rgba[i * 4 + 1] = g;
                rgba[i * 4 + 2] = g;
                rgba[i * 4 + 3] = 255;
            }
        },
        2 => {
            for (0..pixel_count) |i| {
                rgba[i * 4 + 0] = unfilt[i * 3 + 0];
                rgba[i * 4 + 1] = unfilt[i * 3 + 1];
                rgba[i * 4 + 2] = unfilt[i * 3 + 2];
                rgba[i * 4 + 3] = 255;
            }
        },
        3 => {
            for (0..pixel_count) |i| {
                const idx: usize = unfilt[i];
                if (idx * 3 + 2 >= palette.len) return error.InvalidPngPaletteIndex;
                rgba[i * 4 + 0] = palette[idx * 3 + 0];
                rgba[i * 4 + 1] = palette[idx * 3 + 1];
                rgba[i * 4 + 2] = palette[idx * 3 + 2];
                rgba[i * 4 + 3] = if (idx < trns.len) trns[idx] else 255;
            }
        },
        4 => {
            for (0..pixel_count) |i| {
                const g = unfilt[i * 2 + 0];
                rgba[i * 4 + 0] = g;
                rgba[i * 4 + 1] = g;
                rgba[i * 4 + 2] = g;
                rgba[i * 4 + 3] = unfilt[i * 2 + 1];
            }
        },
        6 => {
            @memcpy(rgba, unfilt);
        },
        else => unreachable,
    }

    return .{
        .width = width,
        .height = height,
        .pixels = rgba,
    };
}

test "decodePng decodes 2x2 RGBA PNG" {
    const raw_scanlines = [_]u8{
        0, 255, 0, 0, 255, 0, 255, 0, 255,
        0, 0, 0, 255, 255, 255, 255, 255, 255,
    };
    const adler = std.hash.Adler32.hash(&raw_scanlines);
    const zlib_payload = [_]u8{
        0x78, 0x01, // zlib header
        0x01, // BFINAL=1, BTYPE=00 (stored)
        0x12, 0x00, // LEN = 18
        0xed, 0xff, // NLEN = ~18
    } ++ raw_scanlines ++ [_]u8{
        @intCast((adler >> 24) & 0xff),
        @intCast((adler >> 16) & 0xff),
        @intCast((adler >> 8) & 0xff),
        @intCast(adler & 0xff),
    };

    const ihdr_data = [_]u8{
        0, 0, 0, 2, // width = 2
        0, 0, 0, 2, // height = 2
        8, // bit_depth = 8
        6, // color_type = RGBA
        0, // compression
        0, // filter
        0, // interlace
    };

    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(std.testing.allocator);
    try png.appendSlice(std.testing.allocator, &png_signature);

    // IHDR
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 13 });
    try png.appendSlice(std.testing.allocator, "IHDR");
    try png.appendSlice(std.testing.allocator, &ihdr_data);
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 0 });

    // IDAT
    var idat_len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &idat_len_be, @intCast(zlib_payload.len), .big);
    try png.appendSlice(std.testing.allocator, &idat_len_be);
    try png.appendSlice(std.testing.allocator, "IDAT");
    try png.appendSlice(std.testing.allocator, &zlib_payload);
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 0 });

    // IEND
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 0 });
    try png.appendSlice(std.testing.allocator, "IEND");
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 0 });

    const decoded = try decodePng(std.testing.allocator, png.items);
    defer decoded.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 2), decoded.width);
    try std.testing.expectEqual(@as(u32, 2), decoded.height);
    try std.testing.expectEqualSlices(u8, &[_]u8{
        255, 0, 0, 255, 0, 255, 0, 255,
        0, 0, 255, 255, 255, 255, 255, 255,
    }, decoded.pixels);
}

test "decodePng rejects malformed IHDR with 0x7FFF_FFFF x 0x7FFF_FFFF dimensions" {
    const ihdr_data = [_]u8{
        0x7F, 0xFF, 0xFF, 0xFF, // width = 0x7FFF_FFFF
        0x7F, 0xFF, 0xFF, 0xFF, // height = 0x7FFF_FFFF
        8, // bit_depth = 8
        6, // color_type = RGBA
        0, // compression
        0, // filter
        0, // interlace
    };

    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(std.testing.allocator);
    try png.appendSlice(std.testing.allocator, &png_signature);

    // IHDR
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 13 });
    try png.appendSlice(std.testing.allocator, "IHDR");
    try png.appendSlice(std.testing.allocator, &ihdr_data);
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 0 });

    // IEND
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 0 });
    try png.appendSlice(std.testing.allocator, "IEND");
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 0 });

    try std.testing.expectError(error.ImageTooLarge, decodePng(std.testing.allocator, png.items));
}
