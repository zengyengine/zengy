//! CPU encoder and decoder for BC texture blocks.
//!
//! `encode` writes BC1, BC3, BC4, BC5 and BC7 from RGBA8 pixels. `decode` turns the same formats back into RGBA8, for
//! devices without BC support and for tools. BC7 blocks are written in mode 6 (one RGBA line, 16 steps), and that is
//! the only BC7 mode `decode` reads. The color channels are compressed as stored: sRGB pixels stay sRGB encoded.

const std = @import("std");
const gpu = @import("gpu.zig");

/// The 16 texels of a block, row-major, RGBA8.
pub const Texels = [16][4]u8;

/// True for the formats `encode` writes.
pub fn canEncode(format: gpu.TextureFormat) bool {
    return switch (format) {
        .bc1_rgba_unorm, .bc1_rgba_unorm_srgb, .bc3_rgba_unorm, .bc3_rgba_unorm_srgb, .bc4_r_unorm, .bc5_rg_unorm, .bc7_rgba_unorm, .bc7_rgba_unorm_srgb => true,
        else => false,
    };
}

/// Compresses `width` x `height` RGBA8 pixels. A block that crosses the right or bottom edge repeats the edge texels.
/// BC1 ignores alpha, BC4 keeps red, BC5 keeps red and green. The caller frees the result with `allocator`.
/// Errors: `UnsupportedTextureFormat`, `InvalidTextureData` when `pixels` does not match the size, `OutOfMemory`.
pub fn encode(allocator: std.mem.Allocator, format: gpu.TextureFormat, width: u32, height: u32, pixels: []const u8) ![]u8 {
    if (!canEncode(format)) return error.UnsupportedTextureFormat;
    if (width == 0 or height == 0 or pixels.len != @as(usize, width) * height * 4) return error.InvalidTextureData;
    const size = format.bytesPerBlock();
    const out = try allocator.alloc(u8, @intCast(format.imageByteSize(width, height)));
    var at: usize = 0;
    var by: u32 = 0;
    while (by < height) : (by += 4) {
        var bx: u32 = 0;
        while (bx < width) : (bx += 4) {
            var texels: Texels = undefined;
            for (&texels, 0..) |*texel, i| {
                const x = @min(bx + @as(u32, @intCast(i % 4)), width - 1);
                const y = @min(by + @as(u32, @intCast(i / 4)), height - 1);
                texel.* = pixels[(@as(usize, y) * width + x) * 4 ..][0..4].*;
            }
            encodeBlock(format, &texels, out[at..][0..size]);
            at += size;
        }
    }
    return out;
}

/// Decompresses BC1, BC3, BC4, BC5 or BC7 blocks into RGBA8. BC4 gives (r, 0, 0, 255) and BC5 gives (r, g, 0, 255),
/// as a GPU samples them. The caller frees the result with `allocator`.
/// Errors: `UnsupportedTextureFormat`, which includes a BC7 block that is not in mode 6, `InvalidTextureData`,
/// `OutOfMemory`.
pub fn decode(allocator: std.mem.Allocator, format: gpu.TextureFormat, width: u32, height: u32, blocks: []const u8) ![]u8 {
    if (!canEncode(format)) return error.UnsupportedTextureFormat;
    if (width == 0 or height == 0 or blocks.len < format.imageByteSize(width, height)) return error.InvalidTextureData;
    const size = format.bytesPerBlock();
    const out = try allocator.alloc(u8, @as(usize, width) * height * 4);
    errdefer allocator.free(out);
    var at: usize = 0;
    var by: u32 = 0;
    while (by < height) : (by += 4) {
        var bx: u32 = 0;
        while (bx < width) : (bx += 4) {
            const texels = try decodeBlock(format, blocks[at..][0..size]);
            at += size;
            for (texels, 0..) |texel, i| {
                const x = bx + @as(u32, @intCast(i % 4));
                const y = by + @as(u32, @intCast(i / 4));
                if (x < width and y < height) out[(@as(usize, y) * width + x) * 4 ..][0..4].* = texel;
            }
        }
    }
    return out;
}

fn encodeBlock(format: gpu.TextureFormat, texels: *const Texels, out: []u8) void {
    switch (format) {
        .bc1_rgba_unorm, .bc1_rgba_unorm_srgb => encodeColor(texels, out[0..8]),
        .bc3_rgba_unorm, .bc3_rgba_unorm_srgb => {
            encodeChannel(texels, 3, out[0..8]);
            encodeColor(texels, out[8..16]);
        },
        .bc4_r_unorm => encodeChannel(texels, 0, out[0..8]),
        .bc5_rg_unorm => {
            encodeChannel(texels, 0, out[0..8]);
            encodeChannel(texels, 1, out[8..16]);
        },
        .bc7_rgba_unorm, .bc7_rgba_unorm_srgb => encodeMode6(texels, out[0..16]),
        else => unreachable, // `encode` checks `canEncode`.
    }
}

fn decodeBlock(format: gpu.TextureFormat, block: []const u8) error{UnsupportedTextureFormat}!Texels {
    var texels: Texels = @splat(.{ 0, 0, 0, 255 });
    switch (format) {
        .bc1_rgba_unorm, .bc1_rgba_unorm_srgb => decodeColor(block[0..8], true, &texels),
        .bc3_rgba_unorm, .bc3_rgba_unorm_srgb => {
            decodeColor(block[8..16], false, &texels);
            decodeChannel(block[0..8], 3, &texels);
        },
        .bc4_r_unorm => decodeChannel(block[0..8], 0, &texels),
        .bc5_rg_unorm => {
            decodeChannel(block[0..8], 0, &texels);
            decodeChannel(block[8..16], 1, &texels);
        },
        .bc7_rgba_unorm, .bc7_rgba_unorm_srgb => try decodeMode6(block[0..16], &texels),
        else => return error.UnsupportedTextureFormat,
    }
    return texels;
}

// ---------------------------------------------------------------------------------------------
// Line fit
// ---------------------------------------------------------------------------------------------

/// Two ends of a color line in 0..255 space.
fn Line(comptime n: usize) type {
    return [2]@Vector(n, f32);
}

fn texelVector(comptime n: usize, texel: [4]u8) @Vector(n, f32) {
    var v: [n]f32 = undefined;
    for (&v, texel[0..n]) |*c, t| c.* = @floatFromInt(t);
    return v;
}

fn dot(comptime n: usize, a: @Vector(n, f32), b: @Vector(n, f32)) f32 {
    return @reduce(.Add, a * b);
}

fn clampColor(comptime n: usize, v: @Vector(n, f32)) @Vector(n, f32) {
    const V = @Vector(n, f32);
    return @min(@max(v, @as(V, @splat(0))), @as(V, @splat(255)));
}

/// Line along the principal axis of the texels, cut at their outermost projections.
fn principalLine(comptime n: usize, texels: *const Texels) Line(n) {
    const V = @Vector(n, f32);
    var mean: V = @splat(0);
    for (texels) |t| mean += texelVector(n, t);
    mean /= @splat(16);
    var covariance: [n]V = @splat(@splat(0));
    for (texels) |t| {
        const d = texelVector(n, t) - mean;
        const row: [n]f32 = d;
        for (&covariance, row) |*c, r| c.* += d * @as(V, @splat(r));
    }
    // Start from the row with the largest variance: it is never orthogonal to the principal axis.
    var axis: V = covariance[0];
    var largest: f32 = -1;
    for (covariance, 0..) |row, i| {
        const values: [n]f32 = row;
        if (values[i] > largest) {
            largest = values[i];
            axis = row;
        }
    }
    if (largest <= 0) return .{ mean, mean };
    for (0..8) |_| {
        var next: [n]f32 = undefined;
        for (&next, covariance) |*c, row| c.* = dot(n, row, axis);
        const v: V = next;
        const scale = @reduce(.Max, @abs(v));
        if (scale <= 0) break;
        axis = v / @as(V, @splat(scale));
    }
    axis /= @splat(@sqrt(dot(n, axis, axis)));
    var low: f32 = std.math.inf(f32);
    var high: f32 = -std.math.inf(f32);
    for (texels) |t| {
        const p = dot(n, texelVector(n, t) - mean, axis);
        low = @min(low, p);
        high = @max(high, p);
    }
    return .{ clampColor(n, mean + axis * @as(V, @splat(low))), clampColor(n, mean + axis * @as(V, @splat(high))) };
}

/// Line that minimizes the squared error for fixed texel weights (0 is the first end, 1 the second), or null when all
/// texels share one weight.
fn refineLine(comptime n: usize, texels: *const Texels, weights: *const [16]f32) ?Line(n) {
    const V = @Vector(n, f32);
    var aa: f32 = 0;
    var ab: f32 = 0;
    var bb: f32 = 0;
    var ax: V = @splat(0);
    var bx: V = @splat(0);
    for (texels, weights) |t, w| {
        const v = texelVector(n, t);
        const u = 1 - w;
        aa += u * u;
        ab += u * w;
        bb += w * w;
        ax += v * @as(V, @splat(u));
        bx += v * @as(V, @splat(w));
    }
    const det = aa * bb - ab * ab;
    if (@abs(det) < 1e-4) return null;
    const inv: V = @splat(1 / det);
    return .{
        clampColor(n, (ax * @as(V, @splat(bb)) - bx * @as(V, @splat(ab))) * inv),
        clampColor(n, (bx * @as(V, @splat(aa)) - ax * @as(V, @splat(ab))) * inv),
    };
}

fn squaredError(comptime n: usize, a: [4]u8, b: [4]u8) u32 {
    var sum: u32 = 0;
    for (a[0..n], b[0..n]) |x, y| {
        const d = @as(i32, x) - y;
        sum += @intCast(d * d);
    }
    return sum;
}

// ---------------------------------------------------------------------------------------------
// BC1 color
// ---------------------------------------------------------------------------------------------

fn to565(v: @Vector(3, f32)) u16 {
    const c: [3]f32 = v;
    const r: u16 = @intFromFloat(@round(c[0] * 31 / 255));
    const g: u16 = @intFromFloat(@round(c[1] * 63 / 255));
    const b: u16 = @intFromFloat(@round(c[2] * 31 / 255));
    return r << 11 | g << 5 | b;
}

fn from565(v: u16) [4]u8 {
    const r: u8 = @intCast(v >> 11);
    const g: u8 = @intCast((v >> 5) & 63);
    const b: u8 = @intCast(v & 31);
    return .{ r << 3 | r >> 2, g << 2 | g >> 4, b << 3 | b >> 2, 255 };
}

fn colorPalette(c0: u16, c1: u16, punch_through: bool) [4][4]u8 {
    const a = from565(c0);
    const b = from565(c1);
    var palette: [4][4]u8 = .{ a, b, .{ 0, 0, 0, 255 }, .{ 0, 0, 0, 255 } };
    if (c0 > c1 or !punch_through) {
        for (0..3) |i| {
            palette[2][i] = @intCast((2 * @as(u32, a[i]) + b[i] + 1) / 3);
            palette[3][i] = @intCast((@as(u32, a[i]) + 2 * @as(u32, b[i]) + 1) / 3);
        }
    } else {
        for (0..3) |i| palette[2][i] = @intCast((@as(u32, a[i]) + b[i] + 1) / 2);
        palette[3] = .{ 0, 0, 0, 0 };
    }
    return palette;
}

const ColorFit = struct { c0: u16, c1: u16, indices: [16]u2, err: u32 };

fn fitColor(texels: *const Texels, line: Line(3)) ColorFit {
    const a = to565(line[0]);
    const b = to565(line[1]);
    // The larger end goes first, which selects the four-color mode. Equal ends use index 0 only.
    var fit: ColorFit = .{ .c0 = @max(a, b), .c1 = @min(a, b), .indices = @splat(0), .err = 0 };
    const palette = colorPalette(fit.c0, fit.c1, false);
    const entries: usize = if (fit.c0 == fit.c1) 1 else 4;
    for (texels, &fit.indices) |t, *index| {
        var best: u32 = std.math.maxInt(u32);
        for (palette[0..entries], 0..) |p, i| {
            const e = squaredError(3, t, p);
            if (e < best) {
                best = e;
                index.* = @intCast(i);
            }
        }
        fit.err += best;
    }
    return fit;
}

fn encodeColor(texels: *const Texels, out: *[8]u8) void {
    var best = fitColor(texels, principalLine(3, texels));
    for (0..2) |_| {
        if (best.err == 0) break;
        const steps = [4]f32{ 0, 1, 1.0 / 3.0, 2.0 / 3.0 };
        var weights: [16]f32 = undefined;
        for (&weights, best.indices) |*w, i| w.* = steps[i];
        const fit = fitColor(texels, refineLine(3, texels, &weights) orelse break);
        if (fit.err >= best.err) break;
        best = fit;
    }
    std.mem.writeInt(u16, out[0..2], best.c0, .little);
    std.mem.writeInt(u16, out[2..4], best.c1, .little);
    var bits: u32 = 0;
    for (best.indices, 0..) |index, i| bits |= @as(u32, index) << @intCast(i * 2);
    std.mem.writeInt(u32, out[4..8], bits, .little);
}

fn decodeColor(block: *const [8]u8, punch_through: bool, texels: *Texels) void {
    const palette = colorPalette(std.mem.readInt(u16, block[0..2], .little), std.mem.readInt(u16, block[2..4], .little), punch_through);
    const bits = std.mem.readInt(u32, block[4..8], .little);
    for (texels, 0..) |*t, i| t.* = palette[(bits >> @intCast(i * 2)) & 3];
}

// ---------------------------------------------------------------------------------------------
// BC4 channel, also the alpha of BC3
// ---------------------------------------------------------------------------------------------

fn channelPalette(a: u8, b: u8) [8]u8 {
    var palette: [8]u8 = .{ a, b, 0, 0, 0, 0, 0, 255 };
    if (a > b) {
        for (palette[2..], 1..) |*p, i| p.* = @intCast((@as(u32, a) * (7 - i) + @as(u32, b) * i + 3) / 7);
    } else {
        for (palette[2..6], 1..) |*p, i| p.* = @intCast((@as(u32, a) * (5 - i) + @as(u32, b) * i + 2) / 5);
    }
    return palette;
}

fn encodeChannel(texels: *const Texels, channel: usize, out: *[8]u8) void {
    var low: u8 = 255;
    var high: u8 = 0;
    for (texels) |t| {
        low = @min(low, t[channel]);
        high = @max(high, t[channel]);
    }
    const palette = channelPalette(high, low);
    var bits: u48 = 0;
    // A flat block keeps index 0 everywhere; its palette would be the six-value one.
    if (high != low) for (texels, 0..) |t, i| {
        var best: u8 = 255;
        var index: u48 = 0;
        for (palette, 0..) |p, k| {
            const d = @max(p, t[channel]) - @min(p, t[channel]);
            if (d < best) {
                best = d;
                index = @intCast(k);
            }
        }
        bits |= index << @intCast(i * 3);
    };
    out[0] = high;
    out[1] = low;
    std.mem.writeInt(u48, out[2..8], bits, .little);
}

fn decodeChannel(block: *const [8]u8, channel: usize, texels: *Texels) void {
    const palette = channelPalette(block[0], block[1]);
    const bits = std.mem.readInt(u48, block[2..8], .little);
    for (texels, 0..) |*t, i| t[channel] = palette[@intCast((bits >> @intCast(i * 3)) & 7)];
}

// ---------------------------------------------------------------------------------------------
// BC7 mode 6
// ---------------------------------------------------------------------------------------------

const mode6_weights = [16]u8{ 0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64 };

const Mode6Fit = struct { ends: [2][4]u8, indices: [16]u4, err: u32 };

fn mode6Texel(ends: *const [2][4]u8, index: usize) [4]u8 {
    const w: u32 = mode6_weights[index];
    var out: [4]u8 = undefined;
    for (&out, ends[0], ends[1]) |*o, a, b| o.* = @intCast(((64 - w) * a + w * b + 32) >> 6);
    return out;
}

/// Quantizes one end to seven bits per channel plus the shared low bit.
fn quantizeEnd(v: @Vector(4, f32), low_bit: u8) [4]u8 {
    const c: [4]f32 = v;
    var out: [4]u8 = undefined;
    for (&out, c) |*o, x| {
        const q: u8 = @intFromFloat(std.math.clamp(@round((x - @as(f32, @floatFromInt(low_bit))) / 2), 0, 127));
        o.* = q << 1 | low_bit;
    }
    return out;
}

fn fitMode6(texels: *const Texels, line: Line(4), opaque_block: bool) Mode6Fit {
    var best: Mode6Fit = .{ .ends = undefined, .indices = @splat(0), .err = std.math.maxInt(u32) };
    // Only a set low bit reaches alpha 255, so an opaque block tries no other choice.
    for (@as(usize, if (opaque_block) 3 else 0)..4) |bits| {
        const ends = [2][4]u8{ quantizeEnd(line[0], @intCast(bits & 1)), quantizeEnd(line[1], @intCast(bits >> 1)) };
        const start = texelVector(4, ends[0]);
        const direction = texelVector(4, ends[1]) - start;
        const length = dot(4, direction, direction);
        var fit: Mode6Fit = .{ .ends = ends, .indices = @splat(0), .err = 0 };
        for (texels, &fit.indices) |t, *index| {
            const at = if (length > 0) std.math.clamp(dot(4, texelVector(4, t) - start, direction) / length, 0, 1) else 0;
            const nearest: usize = @intFromFloat(@round(at * 15));
            var closest: u32 = std.math.maxInt(u32);
            for (nearest -| 1..@min(nearest + 2, 16)) |k| {
                const e = squaredError(4, t, mode6Texel(&ends, k));
                if (e < closest) {
                    closest = e;
                    index.* = @intCast(k);
                }
            }
            fit.err += closest;
        }
        if (fit.err < best.err) best = fit;
    }
    return best;
}

fn encodeMode6(texels: *const Texels, out: *[16]u8) void {
    const opaque_block = for (texels) |t| {
        if (t[3] != 255) break false;
    } else true;
    var best = fitMode6(texels, principalLine(4, texels), opaque_block);
    for (0..2) |_| {
        if (best.err == 0) break;
        var weights: [16]f32 = undefined;
        for (&weights, best.indices) |*w, i| w.* = @as(f32, @floatFromInt(mode6_weights[i])) / 64;
        const fit = fitMode6(texels, refineLine(4, texels, &weights) orelse break, opaque_block);
        if (fit.err >= best.err) break;
        best = fit;
    }
    // The first index is stored without its top bit, so it must be below 8. The weights are symmetric.
    if (best.indices[0] >= 8) {
        std.mem.swap([4]u8, &best.ends[0], &best.ends[1]);
        for (&best.indices) |*i| i.* = 15 - i.*;
    }
    var bits: u128 = 1 << 6;
    var at: u7 = 7;
    for (0..4) |c| for (best.ends) |end| {
        bits |= @as(u128, end[c] >> 1) << at;
        at += 7;
    };
    for (best.ends) |end| {
        bits |= @as(u128, end[0] & 1) << at;
        at += 1;
    }
    for (best.indices, 0..) |index, i| {
        bits |= @as(u128, index) << at;
        if (i != 15) at += if (i == 0) 3 else 4;
    }
    std.mem.writeInt(u128, out, bits, .little);
}

fn decodeMode6(block: *const [16]u8, texels: *Texels) error{UnsupportedTextureFormat}!void {
    var bits = std.mem.readInt(u128, block, .little);
    if (bits & 0x7f != 1 << 6) return error.UnsupportedTextureFormat;
    bits >>= 7;
    var ends: [2][4]u8 = undefined;
    for (0..4) |c| for (&ends) |*end| {
        end[c] = @as(u8, @intCast(bits & 0x7f)) << 1;
        bits >>= 7;
    };
    for (&ends) |*end| {
        for (end) |*c| c.* |= @intCast(bits & 1);
        bits >>= 1;
    }
    for (texels, 0..) |*t, i| {
        const width: u3 = if (i == 0) 3 else 4;
        t.* = mode6Texel(&ends, @intCast(bits & ((@as(u128, 1) << width) - 1)));
        bits >>= width;
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

fn meanSquaredError(comptime n: usize, a: []const u8, b: []const u8) f64 {
    var sum: f64 = 0;
    for (0..a.len / 4) |i| sum += @floatFromInt(squaredError(n, a[i * 4 ..][0..4].*, b[i * 4 ..][0..4].*));
    return sum / @as(f64, @floatFromInt(a.len / 4 * n));
}

/// A smooth 32x32 image whose channels rise and fall together, so that one line fits the colors of a block.
fn testImage() [32 * 32 * 4]u8 {
    var pixels: [32 * 32 * 4]u8 = undefined;
    for (0..32) |y| for (0..32) |x| {
        pixels[(y * 32 + x) * 4 ..][0..4].* = .{ @intCast((x + y) * 4), @intCast(40 + (x + y) * 2), @intCast(255 - (x + y) * 4), @intCast(255 - (x + y) * 3) };
    };
    return pixels;
}

test "every encoded format stays close to a smooth image" {
    const a = std.testing.allocator;
    const pixels = testImage();
    // Channels to compare and the largest accepted mean squared error.
    const cases = .{
        .{ gpu.TextureFormat.bc1_rgba_unorm, 3, 30.0 },
        .{ gpu.TextureFormat.bc3_rgba_unorm, 4, 30.0 },
        .{ gpu.TextureFormat.bc4_r_unorm, 1, 2.0 },
        .{ gpu.TextureFormat.bc5_rg_unorm, 2, 2.0 },
        .{ gpu.TextureFormat.bc7_rgba_unorm, 4, 20.0 },
    };
    inline for (cases) |case| {
        const blocks = try encode(a, case[0], 32, 32, &pixels);
        defer a.free(blocks);
        try std.testing.expectEqual(64 * case[0].bytesPerBlock(), blocks.len);
        const back = try decode(a, case[0], 32, 32, blocks);
        defer a.free(back);
        const err = meanSquaredError(case[1], &pixels, back);
        if (err > case[2]) {
            std.debug.print("{s}: mean squared error {d}\n", .{ @tagName(case[0]), err });
            return error.TestUnexpectedResult;
        }
    }
}

test "flat blocks and sizes that are not multiples of four round-trip" {
    const a = std.testing.allocator;
    var pixels: [6 * 5 * 4]u8 = undefined;
    for (0..30) |i| pixels[i * 4 ..][0..4].* = .{ 255, 0, 255, 255 };
    for ([_]gpu.TextureFormat{ .bc1_rgba_unorm_srgb, .bc3_rgba_unorm_srgb, .bc7_rgba_unorm_srgb }) |format| {
        const blocks = try encode(a, format, 6, 5, &pixels);
        defer a.free(blocks);
        try std.testing.expectEqual(4 * format.bytesPerBlock(), blocks.len);
        const back = try decode(a, format, 6, 5, blocks);
        defer a.free(back);
        for (pixels, back) |want, got| try std.testing.expect(@abs(@as(i32, want) - got) <= 1);
    }
}

test "BC7 keeps opaque texels opaque" {
    const a = std.testing.allocator;
    var random = std.Random.DefaultPrng.init(7);
    var pixels: [16 * 16 * 4]u8 = undefined;
    random.random().bytes(&pixels);
    for (0..256) |i| pixels[i * 4 + 3] = 255;
    const blocks = try encode(a, .bc7_rgba_unorm, 16, 16, &pixels);
    defer a.free(blocks);
    const back = try decode(a, .bc7_rgba_unorm, 16, 16, blocks);
    defer a.free(back);
    for (0..256) |i| try std.testing.expectEqual(@as(u8, 255), back[i * 4 + 3]);
}

test "a BC1 block with ordered ends decodes its transparent index" {
    // c0 <= c1 selects the three-color mode; index 3 is transparent black.
    const block = [8]u8{ 0, 0, 0xff, 0xff, 0b11_10_01_00, 0, 0, 0 };
    const back = try decode(std.testing.allocator, .bc1_rgba_unorm, 4, 1, &block);
    defer std.testing.allocator.free(back);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255, 255, 255, 255, 255, 128, 128, 128, 255, 0, 0, 0, 0 }, back);
}

test "bad input is refused" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedTextureFormat, encode(a, .rgba8_unorm, 4, 4, &@as([64]u8, @splat(0))));
    try std.testing.expectError(error.InvalidTextureData, encode(a, .bc7_rgba_unorm, 4, 4, &.{ 1, 2, 3 }));
    try std.testing.expectError(error.InvalidTextureData, decode(a, .bc7_rgba_unorm, 4, 4, &.{ 1, 2, 3 }));
    // Mode 0 block.
    try std.testing.expectError(error.UnsupportedTextureFormat, decode(a, .bc7_rgba_unorm, 4, 4, &@as([16]u8, @splat(1))));
}
