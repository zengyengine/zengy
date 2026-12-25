//! PNG encoder for 8-bit RGBA images, used for screenshots and debugging captures.
//!
//! The IDAT stream uses zlib stored blocks (no compression): the files are larger than an optimised PNG, but the
//! encoder is small, has no dependencies beyond `std`, and round-trips exactly through `image_decode.decodePng`.

const std = @import("std");
const image_decode = @import("image_decode.zig");

pub const EncodeError = error{InvalidImageSize} || std.mem.Allocator.Error;

/// Largest payload a single zlib stored block may hold.
const STORED_BLOCK_MAX: usize = 65535;

/// Encodes `pixels` (`width * height * 4` RGBA8 bytes, row 0 at the top) as a PNG file owned by the caller.
/// Dimensions above `image_decode.MAX_IMAGE_DIM` and pixel buffers larger than `image_decode.MAX_DECODED_BYTES` are
/// refused, so a capture of the wrong size fails instead of writing an unreadable file.
pub fn encodePngRgba8(allocator: std.mem.Allocator, width: u32, height: u32, pixels: []const u8) EncodeError![]u8 {
    if (width == 0 or height == 0 or width > image_decode.MAX_IMAGE_DIM or height > image_decode.MAX_IMAGE_DIM) {
        return error.InvalidImageSize;
    }
    const row_bytes = @as(usize, width) * 4;
    const pixel_bytes = row_bytes * @as(usize, height);
    if (pixel_bytes > image_decode.MAX_DECODED_BYTES or pixels.len != pixel_bytes) return error.InvalidImageSize;

    // Scanlines, each prefixed with filter type 0 (none).
    const raw = try allocator.alloc(u8, (row_bytes + 1) * @as(usize, height));
    defer allocator.free(raw);
    for (0..height) |y| {
        raw[y * (row_bytes + 1)] = 0;
        @memcpy(raw[y * (row_bytes + 1) + 1 ..][0..row_bytes], pixels[y * row_bytes ..][0..row_bytes]);
    }

    var zlib: std.ArrayList(u8) = .empty;
    defer zlib.deinit(allocator);
    try zlib.appendSlice(allocator, &.{ 0x78, 0x01 }); // deflate, 32 KiB window, no preset dictionary
    var offset: usize = 0;
    while (true) {
        const n = @min(raw.len - offset, STORED_BLOCK_MAX);
        const final = offset + n == raw.len;
        try zlib.append(allocator, if (final) 1 else 0); // BFINAL bit, BTYPE 00 (stored)
        const len: u16 = @intCast(n);
        try appendU16Le(allocator, &zlib, len);
        try appendU16Le(allocator, &zlib, ~len);
        try zlib.appendSlice(allocator, raw[offset..][0..n]);
        offset += n;
        if (final) break;
    }
    try appendU32Be(allocator, &zlib, adler32(raw));

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &.{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' });

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // colour type RGBA
    ihdr[10] = 0; // compression
    ihdr[11] = 0; // filter method
    ihdr[12] = 0; // interlace: none
    try appendChunk(allocator, &out, "IHDR", &ihdr);
    try appendChunk(allocator, &out, "IDAT", zlib.items);
    try appendChunk(allocator, &out, "IEND", &.{});
    return out.toOwnedSlice(allocator);
}

/// Encodes the image and writes it to `path`, creating parent directories and replacing any existing file
/// atomically, so a reader never sees a partly written screenshot. Size errors are reported before anything is
/// written.
pub fn writePngRgba8(allocator: std.mem.Allocator, io: std.Io, path: []const u8, width: u32, height: u32, pixels: []const u8) !void {
    const png = try encodePngRgba8(allocator, width, height, pixels);
    defer allocator.free(png);
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    var atomic_file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer atomic_file.deinit(io);
    try atomic_file.file.writeStreamingAll(io, png);
    try atomic_file.file.sync(io);
    try atomic_file.replace(io);
}

fn appendChunk(allocator: std.mem.Allocator, out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var len_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_bytes, @intCast(data.len), .big);
    try out.appendSlice(allocator, &len_bytes);
    try out.appendSlice(allocator, kind);
    try out.appendSlice(allocator, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try appendU32Be(allocator, out, crc.final());
}

fn appendU16Le(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u16) !void {
    try out.appendSlice(allocator, &.{ @intCast(value & 0xff), @intCast(value >> 8) });
}

fn appendU32Be(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .big);
    try out.appendSlice(allocator, &bytes);
}

fn adler32(bytes: []const u8) u32 {
    var a: u32 = 1;
    var b: u32 = 0;
    for (bytes) |byte| {
        a = (a + byte) % 65521;
        b = (b + a) % 65521;
    }
    return (b << 16) | a;
}

test "encoded PNG round-trips through decodePng with exact pixels" {
    const a = std.testing.allocator;
    const pixels = [_]u8{
        255, 0,   0,   255,   0,   255, 0,   255,
        0,   0,   255, 128,   10,  20,  30,  0,
        1,   2,   3,   4,     5,   6,   7,   8,
    };
    const png = try encodePngRgba8(a, 2, 3, &pixels);
    defer a.free(png);
    try std.testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G' }, png[0..4]);

    const decoded = try image_decode.decodePng(a, png);
    defer decoded.deinit(a);
    try std.testing.expectEqual(@as(u32, 2), decoded.width);
    try std.testing.expectEqual(@as(u32, 3), decoded.height);
    try std.testing.expectEqualSlices(u8, &pixels, decoded.pixels);
}

test "images larger than one stored block round-trip across block boundaries" {
    const a = std.testing.allocator;
    // 200 x 100 RGBA gives 80100 filtered bytes, which needs two stored blocks.
    const width: u32 = 200;
    const height: u32 = 100;
    const pixels = try a.alloc(u8, @as(usize, width) * height * 4);
    defer a.free(pixels);
    for (pixels, 0..) |*p, i| p.* = @truncate(i *% 31 +% (i >> 8));

    const png = try encodePngRgba8(a, width, height, pixels);
    defer a.free(png);
    const decoded = try image_decode.decodePng(a, png);
    defer decoded.deinit(a);
    try std.testing.expectEqual(width, decoded.width);
    try std.testing.expectEqual(height, decoded.height);
    try std.testing.expectEqualSlices(u8, pixels, decoded.pixels);
}

test "encoder refuses sizes that do not match the pixel buffer" {
    const a = std.testing.allocator;
    const pixels = [_]u8{ 0, 0, 0, 0 };
    try std.testing.expectError(error.InvalidImageSize, encodePngRgba8(a, 2, 1, &pixels));
    try std.testing.expectError(error.InvalidImageSize, encodePngRgba8(a, 0, 1, &pixels));
    try std.testing.expectError(error.InvalidImageSize, encodePngRgba8(a, image_decode.MAX_IMAGE_DIM + 1, 1, &pixels));
}

test "writePngRgba8 writes a file that decodes to the same pixels and creates its folder" {
    const a = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const path = try std.fs.path.join(a, &.{ ".zig-cache/tmp", &temp.sub_path, "shots", "frame.png" });
    defer a.free(path);
    const pixels = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    try writePngRgba8(a, std.testing.io, path, 2, 2, &pixels);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(1 << 20));
    defer a.free(bytes);
    const decoded = try image_decode.decodePng(a, bytes);
    defer decoded.deinit(a);
    try std.testing.expectEqualSlices(u8, &pixels, decoded.pixels);

    // A bad size is refused before the file is replaced.
    try std.testing.expectError(error.InvalidImageSize, writePngRgba8(a, std.testing.io, path, 3, 2, &pixels));
}
