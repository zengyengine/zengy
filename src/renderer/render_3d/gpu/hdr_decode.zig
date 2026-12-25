//! Radiance `.hdr` (RGBE) decoder for environment maps and other float images.
//!
//! Supports the standard `-Y <height> +X <width>` orientation, both the flat 4-byte-per-pixel layout and the
//! run-length layout of scanlines, including the old `1 1 1 count` repeat marker. The result keeps linear floats:
//! RGBE values above 1.0 are preserved, which `image_decode.DecodedImage` (RGBA8) cannot hold.

const std = @import("std");
const graphics = @import("graphics");
const image_decode = graphics.image_decode;
const image_encode = graphics.image_encode;

/// Linear RGB float image decoded from a Radiance file, row 0 at the top.
pub const HdrImage = struct {
    width: u32,
    height: u32,
    /// `width * height * 3` floats, RGB, row-major from the top row.
    pixels: []f32,

    /// Releases the pixel buffer allocated with `allocator`.
    pub fn deinit(self: HdrImage, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
    }
};

pub const DecodeError = error{
    InvalidHdrHeader,
    UnsupportedHdrFormat,
    UnsupportedHdrOrientation,
    InvalidHdrDimensions,
    TruncatedHdrData,
    InvalidHdrScanline,
} || std.mem.Allocator.Error;

/// Decodes a Radiance `.hdr` file. Dimensions above `image_decode.MAX_IMAGE_DIM` and images whose float buffer exceeds
/// `image_decode.MAX_DECODED_BYTES` are rejected before allocating.
pub fn decodeHdr(allocator: std.mem.Allocator, bytes: []const u8) DecodeError!HdrImage {
    var pos: usize = 0;
    const first = try readLine(bytes, &pos);
    if (!std.mem.startsWith(u8, first, "#?")) return error.InvalidHdrHeader;

    // Header lines run until an empty line. XYZ colour is refused; gamma and exposure lines are not applied.
    while (true) {
        const line = try readLine(bytes, &pos);
        if (line.len == 0) break;
        if (std.mem.eql(u8, line, "FORMAT=32-bit_rle_xyze")) return error.UnsupportedHdrFormat;
    }

    const resolution = try readLine(bytes, &pos);
    var parts = std.mem.tokenizeScalar(u8, resolution, ' ');
    const y_axis = parts.next() orelse return error.InvalidHdrHeader;
    const height_text = parts.next() orelse return error.InvalidHdrHeader;
    const x_axis = parts.next() orelse return error.InvalidHdrHeader;
    const width_text = parts.next() orelse return error.InvalidHdrHeader;
    if (!std.mem.eql(u8, y_axis, "-Y") or !std.mem.eql(u8, x_axis, "+X")) return error.UnsupportedHdrOrientation;

    const height = std.fmt.parseInt(u32, height_text, 10) catch return error.InvalidHdrDimensions;
    const width = std.fmt.parseInt(u32, width_text, 10) catch return error.InvalidHdrDimensions;
    if (width == 0 or height == 0 or width > image_decode.MAX_IMAGE_DIM or height > image_decode.MAX_IMAGE_DIM) {
        return error.InvalidHdrDimensions;
    }
    const float_count = @as(usize, width) * height * 3;
    if (float_count * @sizeOf(f32) > image_decode.MAX_DECODED_BYTES) return error.InvalidHdrDimensions;

    const pixels = try allocator.alloc(f32, float_count);
    errdefer allocator.free(pixels);
    const rgbe_row = try allocator.alloc(u8, @as(usize, width) * 4);
    defer allocator.free(rgbe_row);

    for (0..height) |y| {
        try readScanline(bytes, &pos, width, rgbe_row);
        for (0..width) |x| {
            const out = (y * width + x) * 3;
            rgbeToFloats(rgbe_row[x * 4 ..][0..4].*, pixels[out..][0..3]);
        }
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

/// Converts one RGBE pixel to linear floats: `mantissa * 2^(exponent - 136)`, as Radiance and common loaders do.
pub fn rgbeToFloats(rgbe: [4]u8, out: []f32) void {
    if (rgbe[3] == 0) {
        out[0] = 0;
        out[1] = 0;
        out[2] = 0;
        return;
    }
    const scale = std.math.ldexp(@as(f32, 1.0), @as(i32, rgbe[3]) - (128 + 8));
    out[0] = @as(f32, @floatFromInt(rgbe[0])) * scale;
    out[1] = @as(f32, @floatFromInt(rgbe[1])) * scale;
    out[2] = @as(f32, @floatFromInt(rgbe[2])) * scale;
}

fn readLine(bytes: []const u8, pos: *usize) DecodeError![]const u8 {
    if (pos.* >= bytes.len) return error.TruncatedHdrData;
    const start = pos.*;
    const end = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse return error.TruncatedHdrData;
    pos.* = end + 1;
    return std.mem.trimEnd(u8, bytes[start..end], "\r");
}

/// Reads one scanline into `row` as RGBE quadruples, using run-length decoding when the line starts with the
/// new-style marker `2 2 hi lo`, or the old `1 1 1 count` repeat marker in flat data.
fn readScanline(bytes: []const u8, pos: *usize, width: u32, row: []u8) DecodeError!void {
    if (pos.* + 4 <= bytes.len and bytes[pos.*] == 2 and bytes[pos.* + 1] == 2 and (bytes[pos.* + 2] & 0x80) == 0) {
        const marked_width = (@as(u32, bytes[pos.* + 2]) << 8) | bytes[pos.* + 3];
        if (marked_width != width) return error.InvalidHdrScanline;
        pos.* += 4;
        for (0..4) |channel| {
            var x: usize = 0;
            while (x < width) {
                if (pos.* >= bytes.len) return error.TruncatedHdrData;
                const count = bytes[pos.*];
                pos.* += 1;
                if (count > 128) {
                    const run = count - 128;
                    if (run == 0 or x + run > width) return error.InvalidHdrScanline;
                    if (pos.* >= bytes.len) return error.TruncatedHdrData;
                    const value = bytes[pos.*];
                    pos.* += 1;
                    for (0..run) |_| {
                        row[x * 4 + channel] = value;
                        x += 1;
                    }
                } else {
                    if (count == 0 or x + count > width) return error.InvalidHdrScanline;
                    if (pos.* + count > bytes.len) return error.TruncatedHdrData;
                    for (0..count) |_| {
                        row[x * 4 + channel] = bytes[pos.*];
                        pos.* += 1;
                        x += 1;
                    }
                }
            }
        }
        return;
    }

    // Flat layout, with the old run marker that repeats the previous pixel.
    var x: usize = 0;
    while (x < width) {
        if (pos.* + 4 > bytes.len) return error.TruncatedHdrData;
        const px = bytes[pos.*..][0..4];
        pos.* += 4;
        if (px[0] == 1 and px[1] == 1 and px[2] == 1) {
            if (x == 0) return error.InvalidHdrScanline;
            const run: usize = px[3];
            if (x + run > width) return error.InvalidHdrScanline;
            for (0..run) |_| {
                @memcpy(row[x * 4 ..][0..4], row[(x - 1) * 4 ..][0..4]);
                x += 1;
            }
        } else {
            @memcpy(row[x * 4 ..][0..4], px);
            x += 1;
        }
    }
}

fn encodeFlat(allocator: std.mem.Allocator, width: u32, height: u32, rgbe: []const [4]u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n");
    const resolution = try std.fmt.allocPrint(allocator, "-Y {d} +X {d}\n", .{ height, width });
    defer allocator.free(resolution);
    try out.appendSlice(allocator, resolution);
    for (rgbe) |px| try out.appendSlice(allocator, &px);
    return out.toOwnedSlice(allocator);
}

test "rgbe pixels decode to linear floats, including values above one" {
    var out: [3]f32 = undefined;
    rgbeToFloats(.{ 0, 0, 0, 0 }, &out);
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, out);
    // Exponent 128 + 8 gives scale 1: the mantissa is the value.
    rgbeToFloats(.{ 128, 64, 0, 136 }, &out);
    try std.testing.expectApproxEqAbs(@as(f32, 128), out[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 64), out[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), out[2], 1e-4);
    // One exponent step up doubles the value.
    rgbeToFloats(.{ 128, 0, 0, 137 }, &out);
    try std.testing.expectApproxEqAbs(@as(f32, 256), out[0], 1e-3);
}

test "flat Radiance data decodes row by row from the top" {
    const a = std.testing.allocator;
    const px = [_][4]u8{
        .{ 128, 0, 0, 136 }, .{ 0, 128, 0, 136 },
        .{ 0, 0, 128, 137 }, .{ 0, 0, 0, 0 },
    };
    const bytes = try encodeFlat(a, 2, 2, &px);
    defer a.free(bytes);
    const img = try decodeHdr(a, bytes);
    defer img.deinit(a);
    try std.testing.expectEqual(@as(u32, 2), img.width);
    try std.testing.expectEqual(@as(u32, 2), img.height);
    try std.testing.expectApproxEqAbs(@as(f32, 128), img.pixels[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 128), img.pixels[4], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 256), img.pixels[8], 1e-3);
    try std.testing.expectEqual(@as(f32, 0), img.pixels[9]);
}

test "new-style run-length scanlines decode every channel" {
    const a = std.testing.allocator;
    // One 8-pixel scanline: R is a run of 8 x 200, G literal ramp, B run of 8 x 0 (in 2 runs), E run of 8 x 136.
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    try bytes.appendSlice(a, "#?RGBE\n\n-Y 1 +X 8\n");
    try bytes.appendSlice(a, &.{ 2, 2, 0, 8 });
    try bytes.appendSlice(a, &.{ 128 + 8, 200 }); // R: run of 8 copies of 200
    try bytes.appendSlice(a, &.{ 8, 1, 2, 3, 4, 5, 6, 7, 8 }); // G: 8 literals
    try bytes.appendSlice(a, &.{ 128 + 4, 0, 128 + 4, 0 }); // B: two runs of 4 zeros
    try bytes.appendSlice(a, &.{ 128 + 8, 136 }); // E: run of 8 copies of 136

    const img = try decodeHdr(a, bytes.items);
    defer img.deinit(a);
    try std.testing.expectApproxEqAbs(@as(f32, 200), img.pixels[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 200), img.pixels[7 * 3], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 8), img.pixels[7 * 3 + 1], 1e-4);
    try std.testing.expectEqual(@as(f32, 0), img.pixels[7 * 3 + 2]);
}

test "old repeat marker copies the previous pixel" {
    const a = std.testing.allocator;
    const px = [_][4]u8{ .{ 128, 0, 0, 136 }, .{ 1, 1, 1, 3 } };
    const bytes = try encodeFlat(a, 4, 1, &px);
    defer a.free(bytes);
    const img = try decodeHdr(a, bytes);
    defer img.deinit(a);
    for (0..4) |x| try std.testing.expectApproxEqAbs(@as(f32, 128), img.pixels[x * 3], 1e-4);
}

test "a Radiance file in XYZ colour is refused instead of decoding with wrong colours" {
    const bytes = "#?RADIANCE\nFORMAT=32-bit_rle_xyze\n\n-Y 1 +X 1\n" ++ [_]u8{ 128, 128, 128, 129 };
    try std.testing.expectError(error.UnsupportedHdrFormat, decodeHdr(std.testing.allocator, bytes));
}

test "malformed Radiance files are rejected" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidHdrHeader, decodeHdr(a, "P6\n1 1\n"));
    try std.testing.expectError(error.UnsupportedHdrOrientation, decodeHdr(a, "#?RADIANCE\n\n+Y 1 +X 1\n\x00\x00\x00\x00"));
    try std.testing.expectError(error.InvalidHdrDimensions, decodeHdr(a, "#?RADIANCE\n\n-Y 0 +X 1\n"));
    try std.testing.expectError(error.InvalidHdrDimensions, decodeHdr(a, "#?RADIANCE\n\n-Y 99999 +X 1\n"));
    try std.testing.expectError(error.TruncatedHdrData, decodeHdr(a, "#?RADIANCE\n\n-Y 2 +X 2\n\x01\x02\x03\x04"));
    // A run longer than the scanline is refused instead of writing past the row.
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    try bytes.appendSlice(a, "#?RGBE\n\n-Y 1 +X 8\n");
    try bytes.appendSlice(a, &.{ 2, 2, 0, 8, 128 + 16, 9 });
    try std.testing.expectError(error.InvalidHdrScanline, decodeHdr(a, bytes.items));
}

/// Maps a linear HDR image to RGBA8 for the texture upload path, which has no float textures yet. Each channel
/// goes through Reinhard `v / (1 + v)` and then gamma 1/2.2, and alpha is 255. Non-finite and negative inputs
/// map to 0. Tone mapping is lossy, so an environment map that needs its radiance kept must wait for float uploads.
pub fn toneMapRgba8(allocator: std.mem.Allocator, hdr: HdrImage) !image_decode.DecodedImage {
    const count = @as(usize, hdr.width) * hdr.height;
    const pixels = try allocator.alloc(u8, count * 4);
    errdefer allocator.free(pixels);
    for (0..count) |i| {
        for (0..3) |c| {
            const v = hdr.pixels[i * 3 + c];
            const linear = if (std.math.isFinite(v) and v > 0) v / (1.0 + v) else 0.0;
            const encoded = std.math.pow(f32, linear, 1.0 / 2.2);
            pixels[i * 4 + c] = @intFromFloat(@round(std.math.clamp(encoded, 0.0, 1.0) * 255.0));
        }
        pixels[i * 4 + 3] = 255;
    }
    return .{ .width = hdr.width, .height = hdr.height, .pixels = pixels };
}

/// Decodes any image the texture loader accepts. Radiance HDR files (`#?` signature) are tone-mapped to RGBA8 with
/// `toneMapRgba8`. Every other format goes to `image_decode.decodeImage`.
pub fn decodeImageForUpload(allocator: std.mem.Allocator, bytes: []const u8) !image_decode.DecodedImage {
    if (std.mem.startsWith(u8, bytes, "#?")) {
        const hdr = try decodeHdr(allocator, bytes);
        defer hdr.deinit(allocator);
        return toneMapRgba8(allocator, hdr);
    }
    return image_decode.decodeImage(allocator, bytes);
}

test "tone mapping gives zero for black, mid grey for radiance one, and near white for bright values" {
    const a = std.testing.allocator;
    const hdr = HdrImage{
        .width = 3,
        .height = 1,
        .pixels = @constCast(&[_]f32{ 0, 0, 0, 1, 1, 1, 1000, 1000, 1000 }),
    };
    const rgba = try toneMapRgba8(a, .{ .width = hdr.width, .height = hdr.height, .pixels = hdr.pixels });
    defer rgba.deinit(a);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, rgba.pixels[0..4]);
    // v = 1 maps to 0.5 linear, which is about 186 after gamma 1/2.2.
    try std.testing.expectApproxEqAbs(@as(f32, 186), @as(f32, @floatFromInt(rgba.pixels[4])), 1.0);
    // 1000 maps to 0.999 linear: the red channel of the third pixel saturates.
    try std.testing.expectEqual(@as(u8, 255), rgba.pixels[8]);
}

test "decodeImageForUpload converts a Radiance file and still decodes PNG through image_decode" {
    const a = std.testing.allocator;
    const px = [_][4]u8{ .{ 128, 0, 0, 136 }, .{ 0, 0, 0, 0 } };
    const bytes = try encodeFlat(a, 2, 1, &px);
    defer a.free(bytes);
    const rgba = try decodeImageForUpload(a, bytes);
    defer rgba.deinit(a);
    try std.testing.expectEqual(@as(u32, 2), rgba.width);
    try std.testing.expectEqual(@as(u8, 255), rgba.pixels[3]);
    try std.testing.expectEqual(@as(u8, 0), rgba.pixels[4]);

    const png = try image_encode.encodePngRgba8(a, 1, 1, &.{ 9, 8, 7, 255 });
    defer a.free(png);
    const from_png = try decodeImageForUpload(a, png);
    defer from_png.deinit(a);
    try std.testing.expectEqualSlices(u8, &.{ 9, 8, 7, 255 }, from_png.pixels);
}
