//! Decoder for ETC2 texture blocks: RGB8, and the EAC alpha of RGBA8. ETC1 blocks are valid ETC2 blocks.

const std = @import("std");

/// The 16 texels of a block, row-major, RGBA8.
pub const Texels = [16][4]u8;

/// Small and large brightness step of each intensity table.
pub const modifiers = [8][2]i32{
    .{ 2, 8 }, .{ 5, 17 }, .{ 9, 29 }, .{ 13, 42 }, .{ 18, 60 }, .{ 24, 80 }, .{ 33, 106 }, .{ 47, 183 },
};

/// Color distances of the T and H modes.
const distances = [8]i32{ 3, 6, 11, 16, 23, 32, 41, 64 };

/// Steps down of the EAC alpha tables. The steps up are one smaller.
const alpha_modifiers = [16][4]i32{
    .{ 3, 6, 9, 15 }, .{ 3, 7, 10, 13 }, .{ 2, 5, 8, 13 }, .{ 2, 4, 6, 13 },
    .{ 3, 6, 8, 12 }, .{ 3, 7, 9, 11 },  .{ 4, 7, 8, 11 }, .{ 3, 5, 8, 11 },
    .{ 2, 6, 8, 10 }, .{ 2, 5, 8, 10 },  .{ 2, 4, 8, 10 }, .{ 2, 5, 7, 10 },
    .{ 3, 4, 7, 10 }, .{ 1, 2, 3, 10 },  .{ 4, 6, 8, 9 },  .{ 3, 5, 7, 9 },
};

fn clamp(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

/// Adds `step` to every color channel.
fn shifted(color: [3]i32, step: i32) [4]u8 {
    return .{ clamp(color[0] + step), clamp(color[1] + step), clamp(color[2] + step), 255 };
}

fn field(word: u64, low: u6, comptime T: type) i32 {
    return @as(T, @truncate(word >> low));
}

fn widen4(v: i32) i32 {
    return v * 17;
}

fn widen5(v: i32) i32 {
    return v << 3 | v >> 2;
}

fn widen6(v: i32) i32 {
    return v << 2 | v >> 4;
}

fn widen7(v: i32) i32 {
    return v << 1 | v >> 6;
}

/// Two-bit index of the texel at column `x` and row `y`. ETC stores texels by columns.
fn indexOf(word: u64, x: usize, y: usize) u2 {
    const at: u6 = @intCast(x * 4 + y);
    return @intCast((word >> at) & 1 | (word >> (at + 16) & 1) << 1);
}

/// Decodes the color of an ETC2 RGB8 block. Alpha is 255.
pub fn decodeColor(block: *const [8]u8) Texels {
    const word = std.mem.readInt(u64, block, .big);
    var ends: [2][3]i32 = undefined;
    if (word >> 33 & 1 == 0) {
        for (&ends[0], &ends[1], [3]u6{ 56, 48, 40 }) |*a, *b, low| {
            a.* = widen4(field(word, low + 4, u4));
            b.* = widen4(field(word, low, u4));
        }
    } else {
        // A second color that leaves the valid range selects one of the ETC2 modes.
        for (0..3) |c| {
            const low: u6 = @intCast(56 - c * 8);
            const base = field(word, low + 3, u5);
            const other = base + @as(i3, @bitCast(@as(u3, @truncate(word >> low))));
            if (other < 0 or other > 31) return switch (c) {
                0 => decodeT(word),
                1 => decodeH(word),
                else => decodePlanar(word),
            };
            ends[0][c] = widen5(base);
            ends[1][c] = widen5(other);
        }
    }
    const tables = [2]u3{ @truncate(word >> 37), @truncate(word >> 34) };
    const side_by_side = word >> 32 & 1 == 0;
    var out: Texels = undefined;
    for (&out, 0..) |*texel, i| {
        const x = i % 4;
        const y = i / 4;
        const half: usize = @intFromBool((if (side_by_side) x else y) >= 2);
        const index = indexOf(word, x, y);
        const step = modifiers[tables[half]][index & 1];
        texel.* = shifted(ends[half], if (index & 2 != 0) -step else step);
    }
    return out;
}

fn fromPalette(word: u64, palette: [4][4]u8) Texels {
    var out: Texels = undefined;
    for (&out, 0..) |*texel, i| texel.* = palette[indexOf(word, i % 4, i / 4)];
    return out;
}

fn decodeT(word: u64) Texels {
    const a = [3]i32{ widen4(field(word, 59, u2) << 2 | field(word, 56, u2)), widen4(field(word, 52, u4)), widen4(field(word, 48, u4)) };
    const b = [3]i32{ widen4(field(word, 44, u4)), widen4(field(word, 40, u4)), widen4(field(word, 36, u4)) };
    const d = distances[@intCast(field(word, 34, u2) << 1 | field(word, 32, u1))];
    return fromPalette(word, .{ shifted(a, 0), shifted(b, d), shifted(b, 0), shifted(b, -d) });
}

fn decodeH(word: u64) Texels {
    const a = [3]i32{
        widen4(field(word, 59, u4)),
        widen4(field(word, 56, u3) << 1 | field(word, 52, u1)),
        widen4(field(word, 51, u1) << 3 | field(word, 47, u3)),
    };
    const b = [3]i32{ widen4(field(word, 43, u4)), widen4(field(word, 39, u4)), widen4(field(word, 35, u4)) };
    // The order of the two colors holds the low bit of the distance.
    const larger = (a[0] << 16 | a[1] << 8 | a[2]) >= (b[0] << 16 | b[1] << 8 | b[2]);
    const d = distances[@intCast(field(word, 34, u1) << 2 | field(word, 32, u1) << 1 | @intFromBool(larger))];
    return fromPalette(word, .{ shifted(a, d), shifted(a, -d), shifted(b, d), shifted(b, -d) });
}

fn decodePlanar(word: u64) Texels {
    const origin = [3]i32{
        widen6(field(word, 57, u6)),
        widen7(field(word, 56, u1) << 6 | field(word, 49, u6)),
        widen6(field(word, 48, u1) << 5 | field(word, 43, u2) << 3 | field(word, 39, u3)),
    };
    const right = [3]i32{ widen6(field(word, 34, u5) << 1 | field(word, 32, u1)), widen7(field(word, 25, u7)), widen6(field(word, 19, u6)) };
    const down = [3]i32{ widen6(field(word, 13, u6)), widen7(field(word, 6, u7)), widen6(field(word, 0, u6)) };
    var out: Texels = undefined;
    for (&out, 0..) |*texel, i| {
        const x: i32 = @intCast(i % 4);
        const y: i32 = @intCast(i / 4);
        texel[3] = 255;
        for (texel[0..3], origin, right, down) |*v, o, h, d| v.* = clamp((x * (h - o) + y * (d - o) + 4 * o + 2) >> 2);
    }
    return out;
}

/// Decodes the EAC alpha block of ETC2 RGBA8 into the alpha of `texels`.
pub fn decodeAlpha(block: *const [8]u8, texels: *Texels) void {
    const word = std.mem.readInt(u64, block, .big);
    const base: i32 = block[0];
    const multiplier: i32 = block[1] >> 4;
    const table = alpha_modifiers[block[1] & 15];
    for (texels, 0..) |*texel, i| {
        const at: u6 = @intCast(45 - ((i % 4) * 4 + i / 4) * 3);
        const index: u3 = @truncate(word >> at);
        const step = table[index & 3];
        texel[3] = clamp(base + multiplier * (if (index & 4 != 0) step - 1 else -step));
    }
}
