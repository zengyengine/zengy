//! Decoder for ASTC texture blocks with a 2D footprint and low dynamic range.
//!
//! An invalid block, or one with a high dynamic range color, is magenta, as the ASTC specification asks for.

const std = @import("std");

/// Most texels of a block that `decode` handles (8x8).
pub const MAX_TEXELS = 64;
/// Weights and endpoint values of one block never exceed these counts.
const MAX_WEIGHTS = 64;
const MAX_ENDS = 18;

const error_color = [4]u8{ 255, 0, 255, 255 };

/// A set of values stored as bits with an optional trit or quint. The array lists every range of the format, from two
/// to 256 levels.
pub const Range = struct {
    bits: u4,
    extra: enum { none, trit, quint } = .none,

    fn levels(self: Range) u32 {
        const base: u32 = switch (self.extra) {
            .none => 1,
            .trit => 3,
            .quint => 5,
        };
        return base << self.bits;
    }

    /// Bits that `count` values take.
    fn size(self: Range, count: u32) u32 {
        return self.bits * count + switch (self.extra) {
            .none => 0,
            .trit => (count * 8 + 4) / 5,
            .quint => (count * 7 + 2) / 3,
        };
    }
};

pub const ranges = [21]Range{
    .{ .bits = 1 },                  .{ .bits = 0, .extra = .trit }, .{ .bits = 2 },
    .{ .bits = 0, .extra = .quint }, .{ .bits = 1, .extra = .trit }, .{ .bits = 3 },
    .{ .bits = 1, .extra = .quint }, .{ .bits = 2, .extra = .trit }, .{ .bits = 4 },
    .{ .bits = 2, .extra = .quint }, .{ .bits = 3, .extra = .trit }, .{ .bits = 5 },
    .{ .bits = 3, .extra = .quint }, .{ .bits = 4, .extra = .trit }, .{ .bits = 6 },
    .{ .bits = 4, .extra = .quint }, .{ .bits = 5, .extra = .trit }, .{ .bits = 7 },
    .{ .bits = 5, .extra = .quint }, .{ .bits = 6, .extra = .trit }, .{ .bits = 8 },
};

fn field(word: u128, low: u32, count: u32) u32 {
    if (count == 0 or low >= 128) return 0;
    return @intCast((word >> @intCast(low)) & ((@as(u128, 1) << @intCast(count)) - 1));
}

/// Unpacks the five trits of an eight-bit group.
fn unpackTrits(t: u32) [5]u8 {
    var out: [5]u32 = undefined;
    var c: u32 = undefined;
    if (t >> 2 & 7 == 7) {
        c = (t >> 5 & 7) << 2 | (t & 3);
        out[4] = 2;
        out[3] = 2;
    } else {
        c = t & 31;
        if (t >> 5 & 3 == 3) {
            out[4] = 2;
            out[3] = t >> 7 & 1;
        } else {
            out[4] = t >> 7 & 1;
            out[3] = t >> 5 & 3;
        }
    }
    if (c & 3 == 3) {
        out[2] = 2;
        out[1] = c >> 4 & 1;
        out[0] = (c >> 3 & 1) << 1 | (c >> 2 & 1 & ~(c >> 3));
    } else if (c >> 2 & 3 == 3) {
        out[2] = 2;
        out[1] = 2;
        out[0] = c & 3;
    } else {
        out[2] = c >> 4 & 1;
        out[1] = c >> 2 & 3;
        out[0] = (c >> 1 & 1) << 1 | (c & 1 & ~(c >> 1));
    }
    var bytes: [5]u8 = undefined;
    for (&bytes, out) |*b, v| b.* = @intCast(v);
    return bytes;
}

/// Unpacks the three quints of a seven-bit group.
fn unpackQuints(q: u32) [3]u8 {
    var out: [3]u32 = undefined;
    if (q >> 1 & 3 == 3 and q >> 5 & 3 == 0) {
        const low = q & 1;
        out[2] = low << 2 | (q >> 4 & 1 & ~low) << 1 | (q >> 3 & 1 & ~low);
        out[1] = 4;
        out[0] = 4;
    } else {
        var c: u32 = undefined;
        if (q >> 1 & 3 == 3) {
            out[2] = 4;
            c = (q >> 3 & 3) << 3 | (~(q >> 5) & 3) << 1 | (q & 1);
        } else {
            out[2] = q >> 5 & 3;
            c = q & 31;
        }
        if (c & 7 == 5) {
            out[1] = 4;
            out[0] = c >> 3 & 3;
        } else {
            out[1] = c >> 3 & 3;
            out[0] = c & 7;
        }
    }
    var bytes: [3]u8 = undefined;
    for (&bytes, out) |*b, v| b.* = @intCast(v);
    return bytes;
}

/// Reads `out.len` values that start at bit `start`. The trit or quint sits above the plain bits of a value.
fn readSequence(word: u128, start: u32, range: Range, out: []u8) void {
    var at = start;
    switch (range.extra) {
        .none => for (out) |*v| {
            v.* = @intCast(field(word, at, range.bits));
            at += range.bits;
        },
        inline .trit, .quint => |extra| {
            const chunks: []const u5 = if (extra == .trit) &.{ 2, 2, 1, 2, 1 } else &.{ 3, 2, 2 };
            var done: usize = 0;
            while (done < out.len) : (done += chunks.len) {
                const group = out[done..@min(done + chunks.len, out.len)];
                var packed_digits: u32 = 0;
                var shift: u5 = 0;
                // The digits that a cut group leaves out count as zero.
                for (group, chunks[0..group.len]) |*v, count| {
                    v.* = @intCast(field(word, at, range.bits));
                    packed_digits |= field(word, at + range.bits, count) << shift;
                    at += range.bits + count;
                    shift += count;
                }
                const digits = if (extra == .trit) unpackTrits(packed_digits) else unpackQuints(packed_digits);
                for (group, digits[0..group.len]) |*v, digit| v.* |= digit << @intCast(range.bits);
            }
        },
    }
}

/// Picks bits of `value` by letter, `a` being bit 0, to build a constant of the unquantization formulas.
fn pick(comptime pattern: []const u8, value: u32) u32 {
    var out: u32 = 0;
    inline for (pattern) |letter| {
        out <<= 1;
        if (letter != '0') out |= value >> (letter - 'a') & 1;
    }
    return out;
}

/// Expands an endpoint value to 0..255. `value` holds the plain bits below the trit or quint.
pub fn unquantizeEnd(range_index: usize, value: u8) u8 {
    const range = ranges[range_index];
    const bits: u32 = value & ((@as(u32, 1) << range.bits) - 1);
    if (range.extra == .none) {
        // Repeat the bits down to bit 0.
        var out: u32 = 0;
        var left: i32 = 8;
        while (left > 0) : (left -= range.bits) {
            const shift = left - range.bits;
            out |= if (shift >= 0) bits << @intCast(shift) else bits >> @intCast(-shift);
        }
        return @intCast(out);
    }
    const digit: u32 = value >> @intCast(range.bits);
    const c: u32, const b: u32 = if (range.extra == .trit) switch (range.bits) {
        1 => .{ 204, 0 },
        2 => .{ 93, pick("b000b0bb0", bits) },
        3 => .{ 44, pick("cb000cbcb", bits) },
        4 => .{ 22, pick("dcb000dcb", bits) },
        5 => .{ 11, pick("edcb000ed", bits) },
        else => .{ 5, pick("fedcb000f", bits) },
    } else switch (range.bits) {
        1 => .{ 113, 0 },
        2 => .{ 54, pick("b0000bb00", bits) },
        3 => .{ 26, pick("cb0000cbc", bits) },
        4 => .{ 13, pick("dcb0000dc", bits) },
        else => .{ 6, pick("edcb0000e", bits) },
    };
    const a: u32 = if (bits & 1 != 0) 0x1ff else 0;
    const t = (digit * c + b) ^ a;
    return @intCast((a & 0x80) | t >> 2);
}

/// Expands a weight to 0..64. `value` holds the plain bits below the trit or quint.
pub fn unquantizeWeight(range_index: usize, value: u8) u8 {
    const range = ranges[range_index];
    const bits: u32 = value & ((@as(u32, 1) << range.bits) - 1);
    const digit: u32 = value >> @intCast(range.bits);
    const out: u32 = switch (range.extra) {
        .none => switch (range.bits) {
            1 => bits * 63,
            2 => bits << 4 | bits << 2 | bits,
            3 => bits << 3 | bits,
            4 => bits << 2 | bits >> 2,
            else => bits << 1 | bits >> 4,
        },
        else => digits: {
            if (range.bits == 0) break :digits if (range.extra == .trit) ([3]u32{ 0, 32, 63 })[digit] else ([5]u32{ 0, 16, 32, 47, 63 })[digit];
            const c: u32, const b: u32 = if (range.extra == .trit) switch (range.bits) {
                1 => .{ 50, 0 },
                2 => .{ 23, pick("b000b0b", bits) },
                else => .{ 11, pick("cb000cb", bits) },
            } else switch (range.bits) {
                1 => .{ 28, 0 },
                else => .{ 13, pick("b0000b0", bits) },
            };
            const a: u32 = if (bits & 1 != 0) 0x7f else 0;
            const t = (digit * c + b) ^ a;
            break :digits (a & 0x20) | t >> 2;
        },
    };
    return @intCast(if (out > 32) out + 1 else out);
}

/// Region of a texel in the partition pattern `seed` with `regions` regions. `small` is true for a block of fewer than
/// 31 texels.
pub fn regionOf(seed: u32, x_in: u32, y_in: u32, regions: u32, small: bool) u32 {
    if (regions == 1) return 0;
    const x = if (small) x_in * 2 else x_in;
    const y = if (small) y_in * 2 else y_in;
    const salted = seed + (regions - 1) * 1024;
    var hash = salted;
    hash ^= hash >> 15;
    hash -%= hash << 17;
    hash +%= hash << 7;
    hash +%= hash << 4;
    hash ^= hash >> 5;
    hash +%= hash << 16;
    hash ^= hash >> 7;
    hash ^= hash >> 3;
    hash ^= hash << 6;
    hash ^= hash >> 17;

    const even: u5 = if (salted & 2 != 0) 4 else 5;
    const odd: u5 = if (regions == 3) 6 else 5;
    const shift_x = if (salted & 1 != 0) even else odd;
    const shift_y = if (salted & 1 != 0) odd else even;
    var best: u32 = 0;
    var best_value: u32 = 0;
    for ([_]u5{ 14, 10, 6, 2 }, 0..) |offset, i| {
        if (i >= regions) break;
        const nibble: u5 = @intCast(i * 8);
        const step_x = hash >> nibble & 15;
        const step_y = hash >> (nibble + 4) & 15;
        const value = ((step_x * step_x >> shift_x) * x + (step_y * step_y >> shift_y) * y + (hash >> offset)) & 63;
        // The first of equal values wins.
        if (i == 0 or value > best_value) {
            best = @intCast(i);
            best_value = value;
        }
    }
    return best;
}

/// Mixes two 8-bit ends by a weight of 0..64, as the 16-bit hardware path does.
pub fn interpolate(a: u8, b: u8, w: u32, srgb: bool) u8 {
    const low: u32 = if (srgb) @as(u32, a) << 8 | 0x80 else @as(u32, a) * 257;
    const high: u32 = if (srgb) @as(u32, b) << 8 | 0x80 else @as(u32, b) * 257;
    return @intCast((low * (64 - w) + high * w + 32) >> 14);
}

/// Decodes one block into the first `width * height` entries of `out`, row-major RGBA8. `width` and `height` are the
/// footprint, at most eight each.
pub fn decode(block: *const [16]u8, width: u32, height: u32, srgb: bool, out: *[MAX_TEXELS][4]u8) void {
    std.debug.assert(width * height <= MAX_TEXELS);
    if (!tryDecode(std.mem.readInt(u128, block, .little), width, height, srgb, out)) {
        @memset(out[0 .. width * height], error_color);
    }
}

const Grid = struct { width: u32, height: u32, range: u32, dual: bool };

/// Reads the 11-bit block mode. Null when it is reserved.
fn readGrid(mode: u32) ?Grid {
    const a = mode >> 5 & 3;
    const b = mode >> 7 & 3;
    var grid: Grid = .{ .width = 0, .height = 0, .range = mode >> 4 & 1, .dual = mode >> 10 & 1 != 0 };
    var high = mode >> 9 & 1 != 0;
    if (mode & 3 != 0) {
        grid.range |= (mode & 3) << 1;
        switch (mode >> 2 & 3) {
            0 => grid = .{ .width = b + 4, .height = a + 2, .range = grid.range, .dual = grid.dual },
            1 => grid = .{ .width = b + 8, .height = a + 2, .range = grid.range, .dual = grid.dual },
            2 => grid = .{ .width = a + 2, .height = b + 8, .range = grid.range, .dual = grid.dual },
            else => grid = if (b & 2 == 0)
                .{ .width = a + 2, .height = (b & 1) + 6, .range = grid.range, .dual = grid.dual }
            else
                .{ .width = (b & 1) + 2, .height = a + 2, .range = grid.range, .dual = grid.dual },
        }
    } else {
        if (mode >> 2 & 3 == 0) return null;
        grid.range |= (mode >> 2 & 3) << 1;
        switch (b) {
            0 => {
                grid.width = 12;
                grid.height = a + 2;
            },
            1 => {
                grid.width = a + 2;
                grid.height = 12;
            },
            2 => {
                grid.width = a + 6;
                grid.height = (mode >> 9 & 3) + 6;
                grid.dual = false;
                high = false;
            },
            else => switch (a) {
                0 => {
                    grid.width = 6;
                    grid.height = 10;
                },
                1 => {
                    grid.width = 10;
                    grid.height = 6;
                },
                else => return null,
            },
        }
    }
    // Values 2 to 7 name the six ranges of the low or the high half.
    if (grid.range < 2) return null;
    grid.range = grid.range - 2 + @as(u32, if (high) 6 else 0);
    return grid;
}

fn tryDecode(word: u128, width: u32, height: u32, srgb: bool, out: *[MAX_TEXELS][4]u8) bool {
    const texels = out[0 .. width * height];
    if (word & 0x1ff == 0x1fc) return decodeFlat(word, texels);
    const grid = readGrid(field(word, 0, 11)) orelse return false;
    const planes: u32 = if (grid.dual) 2 else 1;
    const weight_count = grid.width * grid.height * planes;
    if (grid.width > width or grid.height > height or weight_count > MAX_WEIGHTS) return false;
    const weight_size = ranges[grid.range].size(weight_count);
    if (weight_size < 24 or weight_size > 96) return false;

    // Color modes and partitions.
    const regions = field(word, 11, 2) + 1;
    if (regions == 4 and grid.dual) return false;
    var modes: [4]u32 = undefined;
    var seed: u32 = 0;
    var ends_at: u32 = 17;
    // The weights fill the block from the top; what does not fit in the header sits right below them.
    var below = 128 - weight_size;
    if (regions == 1) {
        modes[0] = field(word, 13, 4);
    } else {
        seed = field(word, 13, 10);
        ends_at = 29;
        var packed_modes = field(word, 23, 6);
        if (packed_modes & 3 == 0) {
            @memset(&modes, packed_modes >> 2);
        } else {
            const more = 3 * regions - 4;
            below -= more;
            packed_modes |= field(word, below, more) << 6;
            const class = (packed_modes & 3) - 1;
            for (modes[0..regions], 0..) |*mode, i| {
                const at: u5 = @intCast(i);
                mode.* = (class + (packed_modes >> (2 + at) & 1)) << 2 | (packed_modes >> @intCast(2 + regions + 2 * i) & 3);
            }
        }
    }
    var second_plane: u32 = 4;
    if (grid.dual) {
        below -= 2;
        second_plane = field(word, below, 2);
    }

    // The ends use the largest range that fits in the space that is left, and at least six levels.
    var end_count: u32 = 0;
    for (modes[0..regions]) |mode| end_count += ((mode >> 2) + 1) * 2;
    if (end_count > MAX_ENDS or below < ends_at) return false;
    var end_range: usize = ranges.len;
    while (end_range > 4) {
        end_range -= 1;
        if (ranges[end_range].size(end_count) <= below - ends_at) break;
    } else return false;
    var raw: [MAX_ENDS]u8 = undefined;
    readSequence(word, ends_at, ranges[end_range], raw[0..end_count]);
    for (raw[0..end_count]) |*v| v.* = unquantizeEnd(end_range, v.*);
    var ends: [4][2][4]u8 = undefined;
    var used: usize = 0;
    for (ends[0..regions], modes[0..regions]) |*pair, mode| {
        const count = ((mode >> 2) + 1) * 2;
        // A high dynamic range color is an error of its own region only.
        pair.* = decodeEnds(mode, raw[used..][0..count]) orelse @splat(error_color);
        used += count;
    }

    // The weights are stored in reverse bit order from the top of the block.
    var weights: [MAX_WEIGHTS]u8 = undefined;
    readSequence(@bitReverse(word), 0, ranges[grid.range], weights[0..weight_count]);
    for (weights[0..weight_count]) |*w| w.* = unquantizeWeight(grid.range, w.*);

    const small = width * height < 31;
    for (texels, 0..) |*texel, i| {
        const x: u32 = @intCast(i % width);
        const y: u32 = @intCast(i / width);
        const pair = ends[regionOf(seed, x, y, regions, small)];
        const first = infill(weights[0..weight_count], grid, planes, 0, x, y, width, height);
        const second = if (grid.dual) infill(weights[0..weight_count], grid, planes, 1, x, y, width, height) else first;
        for (texel, pair[0], pair[1], 0..) |*v, a, b, c| {
            v.* = interpolate(a, b, if (c == second_plane) second else first, srgb and c != 3);
        }
    }
    return true;
}

/// A block of one color. It may name the area that shares the color, which only a renderer can use.
fn decodeFlat(word: u128, texels: [][4]u8) bool {
    if (field(word, 9, 1) != 0 or field(word, 10, 2) != 3) return false;
    const area = [4]u32{ field(word, 12, 13), field(word, 25, 13), field(word, 38, 13), field(word, 51, 13) };
    const everywhere = std.mem.allEqual(u32, &area, 0x1fff);
    if (!everywhere and (area[0] >= area[1] or area[2] >= area[3])) return false;
    var color: [4]u8 = undefined;
    for (&color, 0..) |*v, i| v.* = @intCast(field(word, @intCast(72 + i * 16), 8));
    @memset(texels, color);
    return true;
}

/// Weight of the texel at `x`, `y`, interpolated from the grid.
fn infill(weights: []const u8, grid: Grid, planes: u32, plane: u32, x: u32, y: u32, width: u32, height: u32) u32 {
    const step_x = (1024 + width / 2) / (width - 1);
    const step_y = (1024 + height / 2) / (height - 1);
    const at_x = (step_x * x * (grid.width - 1) + 32) >> 6;
    const at_y = (step_y * y * (grid.height - 1) + 32) >> 6;
    const fx = at_x & 15;
    const fy = at_y & 15;
    const w11 = (fx * fy + 8) >> 4;
    const parts = [4]u32{ 16 + w11 - fx - fy, fx - w11, fy - w11, w11 };
    const start = (at_x >> 4) + (at_y >> 4) * grid.width;
    var sum: u32 = 8;
    for (parts, [4]u32{ 0, 1, grid.width, grid.width + 1 }) |part, offset| {
        // At the far edges the neighbor does not exist, and its part is zero.
        if (part != 0) sum += part * weights[(start + offset) * planes + plane];
    }
    return sum >> 4;
}

/// Builds the two colors of a region. Null for a high dynamic range mode.
fn decodeEnds(mode: u32, v: []const u8) ?[2][4]u8 {
    switch (mode) {
        0 => return .{ .{ v[0], v[0], v[0], 255 }, .{ v[1], v[1], v[1], 255 } },
        1 => {
            const low = v[0] >> 2 | (v[1] & 0xc0);
            const high: u8 = @intCast(@min(@as(u32, low) + (v[1] & 0x3f), 255));
            return .{ .{ low, low, low, 255 }, .{ high, high, high, 255 } };
        },
        4 => return .{ .{ v[0], v[0], v[0], v[2] }, .{ v[1], v[1], v[1], v[3] } },
        5 => {
            const base, const step = splitOffset(v[0], v[1]);
            const alpha, const alpha_step = splitOffset(v[2], v[3]);
            const low = clamp(base);
            const high = clamp(base + step);
            return .{ .{ low, low, low, clamp(alpha) }, .{ high, high, high, clamp(alpha + alpha_step) } };
        },
        6, 10 => {
            var low: [4]u8 = .{ 0, 0, 0, if (mode == 10) v[4] else 255 };
            for (low[0..3], v[0..3]) |*o, c| o.* = @intCast(@as(u32, c) * v[3] >> 8);
            return .{ low, .{ v[0], v[1], v[2], if (mode == 10) v[5] else 255 } };
        },
        8, 12 => {
            const low = [4]u8{ v[0], v[2], v[4], if (mode == 12) v[6] else 255 };
            const high = [4]u8{ v[1], v[3], v[5], if (mode == 12) v[7] else 255 };
            // Ends in falling order ask for the blue contraction.
            if (@as(u32, v[1]) + v[3] + v[5] >= @as(u32, v[0]) + v[2] + v[4]) return .{ low, high };
            return .{ contractBlue(widen(high)), contractBlue(widen(low)) };
        },
        9, 13 => {
            var base: [4]i32 = .{ 0, 0, 0, 255 };
            var end = base;
            var sum: i32 = 0;
            for (0..if (mode == 13) 4 else 3) |c| {
                base[c], const step = splitOffset(v[c * 2], v[c * 2 + 1]);
                end[c] = base[c] + step;
                if (c < 3) sum += step;
            }
            if (sum >= 0) return .{ clampAll(base), clampAll(end) };
            return .{ contractBlue(end), contractBlue(base) };
        },
        else => return null,
    }
}

fn clamp(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

fn clampAll(v: [4]i32) [4]u8 {
    return .{ clamp(v[0]), clamp(v[1]), clamp(v[2]), clamp(v[3]) };
}

fn widen(v: [4]u8) [4]i32 {
    return .{ v[0], v[1], v[2], v[3] };
}

fn contractBlue(v: [4]i32) [4]u8 {
    return clampAll(.{ (v[0] + v[2]) >> 1, (v[1] + v[2]) >> 1, v[2], v[3] });
}

/// Splits a base value and a signed 6-bit offset whose top bit is stored in the offset byte.
fn splitOffset(base: u8, offset: u8) struct { i32, i32 } {
    const step: i32 = offset >> 1 & 0x3f;
    return .{ base >> 1 | (offset & 0x80), if (step >= 32) step - 64 else step };
}
