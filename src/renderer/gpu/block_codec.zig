//! CPU encoder and decoder for block-compressed textures.
//!
//! `encode` writes BC1, BC3, BC4, BC5 and BC7 from RGBA8 pixels. BC7 blocks are written in mode 6 (one RGBA line, 16
//! steps). `decode` reads every compressed format of `gpu.TextureFormat`, for devices without the format and for tools.
//! The color channels are compressed as stored: sRGB pixels stay sRGB encoded.

const std = @import("std");
const gpu = @import("gpu.zig");
const astc_codec = @import("astc_codec.zig");
const bptc_codec = @import("bptc_codec.zig");
const etc_codec = @import("etc_codec.zig");

/// The 16 texels of a block, row-major, RGBA8.
pub const Texels = [16][4]u8;

/// True for the formats `encode` writes.
pub fn canEncode(format: gpu.TextureFormat) bool {
    return switch (format) {
        .bc1_rgba_unorm, .bc1_rgba_unorm_srgb, .bc3_rgba_unorm, .bc3_rgba_unorm_srgb, .bc4_r_unorm, .bc5_rg_unorm, .bc7_rgba_unorm, .bc7_rgba_unorm_srgb => true,
        .bc6h_rgb_ufloat, .astc_4x4_unorm, .astc_4x4_unorm_srgb => true,
        else => false,
    };
}

/// Writes one LDR ASTC 4x4 void-extent block filled with `color`.
pub fn encodeAstc4x4Flat(color: [4]u8, out: *[16]u8) void {
    var word: u128 = 0x1fc;
    word |= @as(u128, 3) << 10;
    word |= @as(u128, 0x1fff) << 12;
    word |= @as(u128, 0x1fff) << 25;
    word |= @as(u128, 0x1fff) << 38;
    word |= @as(u128, 0x1fff) << 51;
    for (color, 0..) |channel, i| word |= @as(u128, channel) << @intCast(72 + i * 16);
    std.mem.writeInt(u128, out, word, .little);
}

/// Writes one unsigned BC6H block. `rgb` is three half-float bit patterns. Both endpoints store the
/// 10-bit code whose decoded half is closest to that value, and every index selects the first end.
pub fn encodeBc6hFlat(rgb: [3]u16, out: *[16]u8) void {
    var word: u128 = 0b11; // one region
    // mode bits 2..4 stay 0, selecting the 10-bit endpoint mode.
    var shift: u7 = 5;
    const ends = [6]u16{ rgb[0], rgb[1], rgb[2], rgb[0], rgb[1], rgb[2] };
    for (ends) |half| {
        word |= @as(u128, bc6hEndpoint(half)) << shift;
        shift += 10;
    }
    // Texel 0 uses a 3-bit index. The remaining indices are 4 bits and stay 0.
    std.mem.writeInt(u128, out, word, .little);
}

/// Unsigned BC6H unquantizes a 10-bit endpoint, then maps it to half bits with `(value * 31) >> 6`.
fn bc6hEndpoint(half: u16) u16 {
    const source = halfBitsToFloat(half);
    const target: f32 = if (!std.math.isFinite(source) or source <= 0)
        (if (std.math.isPositiveInf(source)) 65504 else 0)
    else
        source;
    var best: u16 = 0;
    var best_err: f32 = std.math.inf(f32);
    var q: u16 = 0;
    while (true) {
        const decoded = halfBitsToFloat(bc6hFinish(bc6hUnquantize10(q)));
        const err = @abs(decoded - target);
        if (err < best_err) {
            best_err = err;
            best = q;
        }
        if (q == 1023) break;
        q += 1;
    }
    return best;
}

fn bc6hUnquantize10(q: u16) u32 {
    if (q == 0) return 0;
    if (q == 1023) return 0xffff;
    return ((@as(u32, q) << 16) + 0x8000) >> 10;
}

fn bc6hFinish(unquantized: u32) u16 {
    return @intCast((unquantized * 31) >> 6);
}

fn halfBitsToFloat(bits: u16) f32 {
    const sign: u32 = @as(u32, bits >> 15) << 31;
    const exp: u32 = (bits >> 10) & 0x1f;
    const mant: u32 = bits & 0x3ff;
    const out: u32 = if (exp == 0) blk: {
        if (mant == 0) break :blk sign;
        var frac = mant;
        var shift: u32 = 0;
        while (frac & 0x400 == 0) {
            frac <<= 1;
            shift += 1;
        }
        frac &= 0x3ff;
        const biased: u32 = 127 - 14 - shift;
        break :blk sign | (biased << 23) | (frac << 13);
    } else if (exp == 31)
        sign | 0x7f800000 | (mant << 13)
    else
        sign | ((exp + 112) << 23) | (mant << 13);
    return @bitCast(out);
}

fn floatToHalfBits(value: f32) u16 {
    if (!std.math.isFinite(value) or value <= 0) {
        if (std.math.isPositiveInf(value)) return 0x7c00;
        if (std.math.isNan(value)) return 0x7e00;
        return 0;
    }
    if (value >= 65504) return 0x7bff;
    const bits: u32 = @bitCast(value);
    const exp = (bits >> 23) & 0xff;
    const mant = bits & 0x7fffff;
    if (exp < 113) {
        // Subnormal half, including values that round to zero.
        const shift = 113 - exp;
        const rounded = (mant | 0x800000) + (@as(u32, 1) << @intCast(shift + 12));
        return @intCast(rounded >> @intCast(shift + 13));
    }
    const half_exp = exp - 112;
    var half_mant = mant >> 13;
    const round_bit = (mant >> 12) & 1;
    const sticky = mant & 0xfff;
    if (round_bit != 0 and (sticky != 0 or (half_mant & 1) != 0)) half_mant += 1;
    if (half_mant == 0x400) {
        half_mant = 0;
        return @intCast(((half_exp + 1) << 10));
    }
    return @intCast((half_exp << 10) | half_mant);
}

/// Compresses tightly packed RGBA16F pixels as BC6H. Each 4x4 block stores the average RGB.
/// The caller frees the result with `allocator`.
pub fn encodeBc6hHalf(allocator: std.mem.Allocator, width: u32, height: u32, pixels: []const u8) ![]u8 {
    if (width == 0 or height == 0 or pixels.len != @as(usize, width) * height * 8) return error.InvalidTextureData;
    const blocks_x = (width + 3) / 4;
    const blocks_y = (height + 3) / 4;
    const out = try allocator.alloc(u8, @as(usize, blocks_x) * blocks_y * 16);
    var at: usize = 0;
    var by: u32 = 0;
    while (by < height) : (by += 4) {
        var bx: u32 = 0;
        while (bx < width) : (bx += 4) {
            var sum: [3]f32 = .{ 0, 0, 0 };
            var count: f32 = 0;
            var y: u32 = 0;
            while (y < 4) : (y += 1) {
                var x: u32 = 0;
                while (x < 4) : (x += 1) {
                    const px = @min(bx + x, width - 1);
                    const py = @min(by + y, height - 1);
                    const texel = pixels[(@as(usize, py) * width + px) * 8 ..][0..8];
                    for (0..3) |c| sum[c] += halfBitsToFloat(std.mem.readInt(u16, texel[c * 2 ..][0..2], .little));
                    count += 1;
                }
            }
            var rgb: [3]u16 = undefined;
            for (0..3) |c| rgb[c] = floatToHalfBits(sum[c] / count);
            encodeBc6hFlat(rgb, out[at..][0..16]);
            at += 16;
        }
    }
    return out;
}

/// Compresses `width` x `height` RGBA8 pixels. A block that crosses the right or bottom edge repeats the edge texels.
/// BC1 ignores alpha, BC4 keeps red, BC5 keeps red and green. The caller frees the result with `allocator`.
/// Errors: `UnsupportedTextureFormat`, `InvalidTextureData` when `pixels` does not match the size, `OutOfMemory`.
pub fn encode(allocator: std.mem.Allocator, format: gpu.TextureFormat, width: u32, height: u32, pixels: []const u8) ![]u8 {
    if (!canEncode(format)) return error.UnsupportedTextureFormat;
    if (width == 0 or height == 0 or pixels.len != @as(usize, width) * height * 4) return error.InvalidTextureData;
    const size = format.bytesPerBlock();
    const side = format.blockSide();
    const out = try allocator.alloc(u8, @intCast(format.imageByteSize(width, height)));
    var at: usize = 0;
    var by: u32 = 0;
    while (by < height) : (by += side) {
        var bx: u32 = 0;
        while (bx < width) : (bx += side) {
            if (format == .astc_4x4_unorm or format == .astc_4x4_unorm_srgb) {
                var sum: [4]u32 = .{ 0, 0, 0, 0 };
                var count: u32 = 0;
                var y: u32 = 0;
                while (y < 4) : (y += 1) {
                    var x: u32 = 0;
                    while (x < 4) : (x += 1) {
                        const px = @min(bx + x, width - 1);
                        const py = @min(by + y, height - 1);
                        const texel = pixels[(@as(usize, py) * width + px) * 4 ..][0..4];
                        for (0..4) |c| sum[c] += texel[c];
                        count += 1;
                    }
                }
                var color: [4]u8 = undefined;
                for (0..4) |c| color[c] = @intCast(sum[c] / count);
                encodeAstc4x4Flat(color, out[at..][0..16]);
                at += 16;
                continue;
            }
            if (format == .bc6h_rgb_ufloat) {
                var sum: [3]f32 = .{ 0, 0, 0 };
                var count: f32 = 0;
                var y: u32 = 0;
                while (y < 4) : (y += 1) {
                    var x: u32 = 0;
                    while (x < 4) : (x += 1) {
                        const px = @min(bx + x, width - 1);
                        const py = @min(by + y, height - 1);
                        const texel = pixels[(@as(usize, py) * width + px) * 4 ..][0..4];
                        for (0..3) |c| sum[c] += @as(f32, @floatFromInt(texel[c])) / 255.0;
                        count += 1;
                    }
                }
                var rgb: [3]u16 = undefined;
                for (0..3) |c| rgb[c] = floatToHalfBits(sum[c] / count);
                encodeBc6hFlat(rgb, out[at..][0..16]);
                at += 16;
                continue;
            }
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

/// Format of the texels that `decode` gives: `rgba16_float` for BC6H, else RGBA8 with the color space of `format`.
/// Null when `format` is not compressed.
pub fn decodedFormat(format: gpu.TextureFormat) ?gpu.TextureFormat {
    if (format.requiredFeature() == null) return null;
    if (format == .bc6h_rgb_ufloat) return .rgba16_float;
    return if (format.isSrgb()) .rgba8_unorm_srgb else .rgba8_unorm;
}

/// Decompresses blocks into tightly packed texels of `decodedFormat`. BC4 gives (r, 0, 0, 255) and BC5 gives
/// (r, g, 0, 255), as a GPU samples them. An invalid block gives the color that hardware shows for it, never an error.
/// The caller frees the result with `allocator`.
/// Errors: `UnsupportedTextureFormat` for an uncompressed format, `InvalidTextureData`, `OutOfMemory`.
pub fn decode(allocator: std.mem.Allocator, format: gpu.TextureFormat, width: u32, height: u32, blocks: []const u8) ![]u8 {
    const texel_size: usize = (decodedFormat(format) orelse return error.UnsupportedTextureFormat).bytesPerTexel();
    if (width == 0 or height == 0 or blocks.len < format.imageByteSize(width, height)) return error.InvalidTextureData;
    const out = try allocator.alloc(u8, @as(usize, width) * height * texel_size);
    const side = format.blockSide();
    const size = format.bytesPerBlock();
    var at: usize = 0;
    var by: u32 = 0;
    while (by < height) : (by += side) {
        var bx: u32 = 0;
        while (bx < width) : (bx += side) {
            var texels: BlockBytes = undefined;
            decodeBlock(format, blocks[at..][0..size], &texels);
            at += size;
            const row_size = @min(side, width - bx) * texel_size;
            for (0..@min(side, height - by)) |y| {
                const to = ((by + y) * @as(usize, width) + bx) * texel_size;
                @memcpy(out[to..][0..row_size], texels[y * side * texel_size ..][0..row_size]);
            }
        }
    }
    return out;
}

/// Decoded texels of the largest block, row-major.
const BlockBytes = [astc_codec.MAX_TEXELS * 4]u8;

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

fn decodeBlock(format: gpu.TextureFormat, block: []const u8, out: *BlockBytes) void {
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
        .bc6h_rgb_ufloat => {
            const one = 0x3c00; // 1.0 as a half float.
            for (bptc_codec.decodeBc6h(block[0..16]), 0..) |rgb, i| {
                for ([4]u16{ rgb[0], rgb[1], rgb[2], one }, 0..) |v, c| std.mem.writeInt(u16, out[i * 8 + c * 2 ..][0..2], v, .native);
            }
            return;
        },
        .bc7_rgba_unorm, .bc7_rgba_unorm_srgb => texels = bptc_codec.decodeBc7(block[0..16]),
        .etc2_rgb8_unorm, .etc2_rgb8_unorm_srgb => texels = etc_codec.decodeColor(block[0..8]),
        .etc2_rgba8_unorm, .etc2_rgba8_unorm_srgb => {
            texels = etc_codec.decodeColor(block[8..16]);
            etc_codec.decodeAlpha(block[0..8], &texels);
        },
        .astc_4x4_unorm, .astc_4x4_unorm_srgb, .astc_6x6_unorm, .astc_6x6_unorm_srgb, .astc_8x8_unorm, .astc_8x8_unorm_srgb => {
            return astc_codec.decode(block[0..16], format.blockSide(), format.blockSide(), format.isSrgb(), @ptrCast(out));
        },
        else => unreachable, // `decode` checks `decodedFormat`.
    }
    out[0..64].* = @bitCast(texels);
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

/// Decodes the block `hex`, one block in size, and compares a checksum of the texels.
fn expectBlock(format: gpu.TextureFormat, hex: []const u8, checksum: u32) !void {
    var block: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&block, hex);
    const side = format.blockSide();
    const texels = try decode(std.testing.allocator, format, side, side, &block);
    defer std.testing.allocator.free(texels);
    errdefer std.debug.print("{s} {s}\n", .{ @tagName(format), hex });
    try std.testing.expectEqual(checksum, std.hash.Crc32.hash(texels));
}

// The checksums below come from other decoders: texture2ddecoder for BC7 and ETC2, and astcenc for ASTC.

test "BC7 blocks of every mode decode like the reference" {
    const cases = [_]struct { []const u8, u32 }{
        .{ "a9e5b8abeeab14cef599cc052535d5ce", 0x6c7557b1 },
        .{ "c2ad06783f60ec83760457a17c472a49", 0x90ce5740 },
        .{ "ec10c2fa0a67ce0d8f02264785762462", 0xfaed9460 },
        .{ "c823399232b39168ce358d21b527970b", 0x772a5348 },
        .{ "b08a4200a5627b0c90b818268101caff", 0x8cd0fe29 },
        .{ "6036e4307fa901a76df710c04edc083c", 0xda3e169d },
        .{ "c0b5404808b9586fbf8a6343304464f9", 0x73d47d92 },
        .{ "80287f2d2133cee5d95535cc78861fd8", 0xba57b94d },
    };
    for (cases, 0..) |case, mode| {
        try std.testing.expectEqual(mode, @ctz(try std.fmt.parseInt(u8, case[0][0..2], 16)));
        try expectBlock(.bc7_rgba_unorm, case[0], case[1]);
    }
}

test "ETC2 blocks of every mode decode like the reference" {
    const cases = [_]struct { []const u8, u32 }{
        // individual
        .{ "1d64a07eaaada90ff58ee7455ce12f10", 0xc583e529 },
        // planar
        .{ "c40350eedf15d7d8745efaf3ad6635ef", 0x254afb7d },
        // differential
        .{ "448eac3d50bd32acf1afa576f7385ba4", 0x5c0b4ae1 },
        // T
        .{ "fe428c7d808db41bfbddc44770724f0e", 0x3d4dc2b8 },
        // H
        .{ "86c5b09301846592cb1c691b9dfac1b3", 0x22d5ae91 },
    };
    for (cases) |case| try expectBlock(.etc2_rgba8_unorm, case[0], case[1]);
}

test "ASTC blocks with regions and two weight planes decode like the reference" {
    const cases = [_]struct { gpu.TextureFormat, []const u8, u32 }{
        .{ .astc_4x4_unorm, "52447d501380b03a90d392e494801105", 0x78a561c5 },
        .{ .astc_4x4_unorm, "22701627d17fc643129811f5a92da52c", 0xcd740ed0 },
        .{ .astc_4x4_unorm, "22e82c1876d1b882ac0106952afce4c0", 0x4a72d470 },
        .{ .astc_4x4_unorm, "51184c89d102c21a4cc1079eaa62e1c2", 0x0dd68213 },
        .{ .astc_6x6_unorm, "438907f341005f0669d4665df409bf61", 0x76d09629 },
        .{ .astc_6x6_unorm, "04316034556a48ad70f40a919167799a", 0x339b8c73 },
        .{ .astc_6x6_unorm, "32851b382e2583f2792163e902004223", 0xd22d54f6 },
        .{ .astc_8x8_unorm, "6145892d44a31efeed577cb500299000", 0xf765f64a },
        .{ .astc_8x8_unorm, "65683878920e6fa191750e1f1fe0e0e0", 0xcfd11258 },
        .{ .astc_8x8_unorm, "24f10154a279cbee37e7c6de7f280004", 0x1ecfa733 },
        .{ .astc_8x8_unorm, "046d8ca7ddd25a1af11630cff3348de2", 0x977db2b4 },
    };
    for (cases) |case| try expectBlock(case[0], case[1], case[2]);

    // A block of one color, then a block with a reserved mode, which is magenta.
    const flat = [16]u8{ 0xfc, 0xfd, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 1, 10, 2, 20, 3, 30, 4, 40 };
    var broken = flat;
    @memset(&broken, 0);
    const want = [2][4]u8{ .{ 10, 20, 30, 40 }, .{ 255, 0, 255, 255 } };
    for ([_][16]u8{ flat, broken }, want) |block, color| {
        const back = try decode(std.testing.allocator, .astc_4x4_unorm, 1, 1, &block);
        defer std.testing.allocator.free(back);
        try std.testing.expectEqualSlices(u8, &color, back);
    }
}

test "flat ASTC and BC6H blocks decode back to the encoded color" {
    var astc: [16]u8 = undefined;
    encodeAstc4x4Flat(.{ 10, 20, 30, 40 }, &astc);
    const astc_back = try decode(std.testing.allocator, .astc_4x4_unorm, 4, 4, &astc);
    defer std.testing.allocator.free(astc_back);
    try std.testing.expectEqualSlices(u8, &.{ 10, 20, 30, 40 }, astc_back[0..4]);

    var bc6: [16]u8 = undefined;
    encodeBc6hFlat(.{ 0x3c00, 0x3c00, 0x3c00 }, &bc6);
    const bc6_back = try decode(std.testing.allocator, .bc6h_rgb_ufloat, 4, 4, &bc6);
    defer std.testing.allocator.free(bc6_back);
    // 0x3c00 is 1.0. The flat encoder stores the 10-bit endpoint of that half value.
    const red = std.mem.readInt(u16, bc6_back[0..2], .little);
    try std.testing.expect(red != 0);
    try std.testing.expectEqual(@as(u16, 0x3c00), red);
    try std.testing.expectEqual(@as(u16, 0x3c00), std.mem.readInt(u16, bc6_back[2..4], .little));
    try std.testing.expectEqual(@as(u16, 0x3c00), std.mem.readInt(u16, bc6_back[4..6], .little));
}

test "BC6H gives half floats, and black for a reserved mode" {
    // Mode 3 with one region: both ends at the largest value, and all weights 0.
    var block: [16]u8 = @splat(0);
    std.mem.writeInt(u128, &block, 3 | @as(u128, (1 << 60) - 1) << 5, .little);
    const a = std.testing.allocator;
    const bright = try decode(a, .bc6h_rgb_ufloat, 4, 4, &block);
    defer a.free(bright);
    try std.testing.expectEqual(@as(usize, 128), bright.len);
    // 0x7bff is the largest half float, 65504.
    for (0..16) |i| for ([4]u16{ 0x7bff, 0x7bff, 0x7bff, 0x3c00 }, 0..) |want, c| {
        try std.testing.expectEqual(want, std.mem.readInt(u16, bright[i * 8 + c * 2 ..][0..2], .little));
    };
    block[0] = 0b10011;
    const black = try decode(a, .bc6h_rgb_ufloat, 1, 1, &block);
    defer a.free(black);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0, 0x3c }, black);
}

test "no block makes a decoder fail" {
    const a = std.testing.allocator;
    var random = std.Random.DefaultPrng.init(3);
    var blocks: [256 * 16]u8 = undefined;
    for (0..8) |_| {
        random.random().bytes(&blocks);
        for (std.enums.values(gpu.TextureFormat)) |format| {
            if (decodedFormat(format) == null) continue;
            const side = format.blockSide() * 16;
            a.free(try decode(a, format, side, side, &blocks));
        }
    }
}

test "bad input is refused" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedTextureFormat, encode(a, .rgba8_unorm, 4, 4, &@as([64]u8, @splat(0))));
    try std.testing.expectError(error.InvalidTextureData, encode(a, .bc7_rgba_unorm, 4, 4, &.{ 1, 2, 3 }));
    try std.testing.expectError(error.InvalidTextureData, decode(a, .bc7_rgba_unorm, 4, 4, &.{ 1, 2, 3 }));
    try std.testing.expectError(error.UnsupportedTextureFormat, decode(a, .rgba8_unorm, 1, 1, &@as([64]u8, @splat(0))));
}
