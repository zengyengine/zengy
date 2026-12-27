//! Decoder for BPTC texture blocks: every mode of BC7, and unsigned BC6H.

const std = @import("std");

/// The 16 texels of a block, row-major, RGBA8.
pub const Texels = [16][4]u8;
/// The 16 texels of a BC6H block, row-major: red, green and blue as half-float bits.
pub const HalfTexels = [16][3]u16;

/// Reads bit fields from the low end of a block.
pub const Bits = struct {
    rest: u128,

    pub fn take(self: *Bits, count: u7) u32 {
        const value: u32 = @intCast(self.rest & ((@as(u128, 1) << count) - 1));
        self.rest >>= count;
        return value;
    }
};

const weights2 = [4]u8{ 0, 21, 43, 64 };
const weights3 = [8]u8{ 0, 9, 18, 27, 37, 46, 55, 64 };
const weights4 = [16]u8{ 0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64 };

fn weight(index_bits: u7, index: u32) u32 {
    return switch (index_bits) {
        2 => weights2[index],
        3 => weights3[index],
        else => weights4[index],
    };
}

fn mix(a: u32, b: u32, w: u32) u32 {
    return (a * (64 - w) + b * w + 32) >> 6;
}

/// Two-region shapes: bit `i` is the region of texel `i`. BC6H uses the first 32.
const shapes2 = [64]u16{
    0xcccc, 0x8888, 0xeeee, 0xecc8, 0xc880, 0xfeec, 0xfec8, 0xec80,
    0xc800, 0xffec, 0xfe80, 0xe800, 0xffe8, 0xff00, 0xfff0, 0xf000,
    0xf710, 0x008e, 0x7100, 0x08ce, 0x008c, 0x7310, 0x3100, 0x8cce,
    0x088c, 0x3110, 0x6666, 0x366c, 0x17e8, 0x0ff0, 0x718e, 0x399c,
    0xaaaa, 0xf0f0, 0x5a5a, 0x33cc, 0x3c3c, 0x55aa, 0x9696, 0xa55a,
    0x73ce, 0x13c8, 0x324c, 0x3bdc, 0x6996, 0xc33c, 0x9966, 0x0660,
    0x0272, 0x04e4, 0x4e40, 0x2720, 0xc936, 0x936c, 0x39c6, 0x639c,
    0x9336, 0x9cc6, 0x817e, 0xe718, 0xccf0, 0x0fcc, 0x7744, 0xee22,
};

/// Three-region shapes: bits `2 * i` and up hold the region of texel `i`.
const shapes3 = [64]u32{
    0xaa685050, 0x6a5a5040, 0x5a5a4200, 0x5450a0a8, 0xa5a50000, 0xa0a05050, 0x5555a0a0, 0x5a5a5050,
    0xaa550000, 0xaa555500, 0xaaaa5500, 0x90909090, 0x94949494, 0xa4a4a4a4, 0xa9a59450, 0x2a0a4250,
    0xa5945040, 0x0a425054, 0xa5a5a500, 0x55a0a0a0, 0xa8a85454, 0x6a6a4040, 0xa4a45000, 0x1a1a0500,
    0x0050a4a4, 0xaaa59090, 0x14696914, 0x69691400, 0xa08585a0, 0xaa821414, 0x50a4a450, 0x6a5a0200,
    0xa9a58000, 0x5090a0a8, 0xa8a09050, 0x24242424, 0x00aa5500, 0x24924924, 0x24499224, 0x50a50a50,
    0x500aa550, 0xaaaa4444, 0x66660000, 0xa5a0a5a0, 0x50a050a0, 0x69286928, 0x44aaaa44, 0x66666600,
    0xaa444444, 0x54a854a8, 0x95809580, 0x96969600, 0xa85454a8, 0x80959580, 0xaa141414, 0x96960000,
    0xaaaa1414, 0xa05050a0, 0xa0a5a5a0, 0x96000000, 0x40804080, 0xa9a8a9a8, 0xaaaaaa44, 0x2a4a5254,
};

/// Texel of region 1 of two whose index lacks its top bit.
const anchors2 = [64]u4{
    15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15,
    15, 2,  8,  2,  2,  8,  8,  15, 2,  8,  2,  2,  8,  8,  2,  2,
    15, 15, 6,  8,  2,  8,  15, 15, 2,  8,  2,  2,  2,  15, 15, 6,
    6,  2,  6,  8,  15, 15, 2,  2,  15, 15, 15, 15, 15, 2,  2,  15,
};

/// The same for region 1 of three.
const anchors3a = [64]u4{
    3, 3,  15, 15, 8, 3,  15, 15, 8,  8,  6,  6,  6,  5,  3,  3,
    3, 3,  8,  15, 3, 3,  6,  10, 5,  8,  8,  6,  8,  5,  15, 15,
    8, 15, 3,  5,  6, 10, 8,  15, 15, 3,  15, 5,  15, 15, 15, 15,
    3, 15, 5,  5,  5, 8,  5,  10, 5,  10, 8,  13, 15, 12, 3,  3,
};

/// The same for region 2 of three.
const anchors3b = [64]u4{
    15, 8, 8,  3,  15, 15, 3,  8,  15, 15, 15, 15, 15, 15, 15, 8,
    15, 8, 15, 3,  15, 8,  15, 8,  3,  15, 6,  10, 15, 15, 10, 8,
    15, 3, 15, 10, 10, 8,  9,  10, 6,  15, 8,  15, 3,  6,  6,  8,
    15, 3, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 3,  15, 15, 8,
};

/// Region of `texel` in a shape, and whether its index is stored without the top bit.
fn regionOf(regions: u32, shape: usize, texel: usize) struct { u32, bool } {
    const shift: u5 = @intCast(texel);
    return switch (regions) {
        1 => .{ 0, texel == 0 },
        2 => .{ (shapes2[shape] >> @intCast(texel)) & 1, texel == 0 or texel == anchors2[shape] },
        else => .{ (shapes3[shape] >> (shift * 2)) & 3, texel == 0 or texel == anchors3a[shape] or texel == anchors3b[shape] },
    };
}

// ---------------------------------------------------------------------------------------------
// BC7
// ---------------------------------------------------------------------------------------------

const Mode7 = struct {
    regions: u32,
    shape_bits: u7,
    rotation_bits: u7 = 0,
    selector_bits: u7 = 0,
    color_bits: u7,
    alpha_bits: u7 = 0,
    /// Extra low bits of the ends: none, one for each region, or one for each end.
    low_bits: enum { none, per_region, per_end } = .none,
    index_bits: u7,
    /// Bits of a second set of indices, for the alpha channel.
    second_index_bits: u7 = 0,
};

const bc7_modes = [8]Mode7{
    .{ .regions = 3, .shape_bits = 4, .color_bits = 4, .low_bits = .per_end, .index_bits = 3 },
    .{ .regions = 2, .shape_bits = 6, .color_bits = 6, .low_bits = .per_region, .index_bits = 3 },
    .{ .regions = 3, .shape_bits = 6, .color_bits = 5, .index_bits = 2 },
    .{ .regions = 2, .shape_bits = 6, .color_bits = 7, .low_bits = .per_end, .index_bits = 2 },
    .{ .regions = 1, .shape_bits = 0, .rotation_bits = 2, .selector_bits = 1, .color_bits = 5, .alpha_bits = 6, .index_bits = 2, .second_index_bits = 3 },
    .{ .regions = 1, .shape_bits = 0, .rotation_bits = 2, .color_bits = 7, .alpha_bits = 8, .index_bits = 2, .second_index_bits = 2 },
    .{ .regions = 1, .shape_bits = 0, .color_bits = 7, .alpha_bits = 7, .low_bits = .per_end, .index_bits = 4 },
    .{ .regions = 2, .shape_bits = 6, .color_bits = 5, .alpha_bits = 5, .low_bits = .per_end, .index_bits = 2 },
};

/// Widens a value of `bits` bits to 8 by repeating its top bits.
fn widen(value: u32, bits: u7) u32 {
    if (bits == 8) return value;
    const shifted = value << @intCast(8 - bits);
    return shifted | shifted >> @intCast(bits);
}

/// Decodes one BC7 block. A block with the reserved mode is transparent black, as on a GPU.
pub fn decodeBc7(block: *const [16]u8) Texels {
    var bits: Bits = .{ .rest = std.mem.readInt(u128, block, .little) };
    if (block[0] == 0) return @splat(@splat(0));
    const mode = bc7_modes[@ctz(block[0])];
    _ = bits.take(@as(u7, @ctz(block[0])) + 1);
    const shape = bits.take(mode.shape_bits);
    const rotation = bits.take(mode.rotation_bits);
    const swapped = bits.take(mode.selector_bits) == 1;

    var ends: [6][4]u32 = undefined;
    const count = mode.regions * 2;
    for (0..3) |c| for (ends[0..count]) |*end| {
        end[c] = bits.take(mode.color_bits);
    };
    for (ends[0..count]) |*end| end[3] = bits.take(mode.alpha_bits);
    var color_bits = mode.color_bits;
    var alpha_bits = mode.alpha_bits;
    if (mode.low_bits != .none) {
        var i: usize = 0;
        while (i < count) : (i += 2) {
            const first = bits.take(1);
            const second = if (mode.low_bits == .per_end) bits.take(1) else first;
            for (&ends[i]) |*v| v.* = v.* << 1 | first;
            for (&ends[i + 1]) |*v| v.* = v.* << 1 | second;
        }
        color_bits += 1;
        if (alpha_bits != 0) alpha_bits += 1;
    }
    for (ends[0..count]) |*end| {
        for (end[0..3]) |*v| v.* = widen(v.*, color_bits);
        end[3] = if (alpha_bits == 0) 255 else widen(end[3], alpha_bits);
    }

    var regions: [16]u32 = undefined;
    var first: [16]u32 = undefined;
    for (0..16) |i| {
        regions[i], const short = regionOf(mode.regions, shape, i);
        first[i] = bits.take(mode.index_bits - @intFromBool(short));
    }
    var second = first;
    if (mode.second_index_bits != 0) {
        for (&second, 0..) |*index, i| index.* = bits.take(mode.second_index_bits - @intFromBool(i == 0));
    }
    const second_bits = if (mode.second_index_bits != 0) mode.second_index_bits else mode.index_bits;

    var out: Texels = undefined;
    for (&out, 0..) |*texel, i| {
        const a = ends[regions[i] * 2];
        const b = ends[regions[i] * 2 + 1];
        const w1 = weight(mode.index_bits, first[i]);
        const w2 = weight(second_bits, second[i]);
        const color_weight = if (swapped) w2 else w1;
        const alpha_weight = if (swapped) w1 else w2;
        for (texel, 0..) |*v, c| v.* = @intCast(mix(a[c], b[c], if (c == 3) alpha_weight else color_weight));
        if (rotation != 0) std.mem.swap(u8, &texel[rotation - 1], &texel[3]);
    }
    return out;
}

// ---------------------------------------------------------------------------------------------
// BC6H
// ---------------------------------------------------------------------------------------------

/// One field of a BC6H header: bits `low` and up of channel `channel` of end `end`.
const Field = struct {
    channel: u2,
    end: u2,
    low: u4,
    count: u4,
    /// The top bit comes first.
    reversed: bool = false,
};

const Mode6 = struct {
    regions: u32,
    bits: u5,
    /// Bits of the differences to the first end, for each channel. Null when all ends are stored whole.
    delta: ?[3]u5,
    fields: []const Field,
};

/// Reads a layout such as "r0:0-9 g2:4": bits 0 to 9 of red of end 0, then bit 4 of green of end 2. "15-10" is
/// stored top bit first.
fn layout(comptime text: []const u8) []const Field {
    comptime {
        @setEvalBranchQuota(20_000);
        var fields: []const Field = &.{};
        var parts = std.mem.tokenizeScalar(u8, text, ' ');
        while (parts.next()) |part| {
            const range = part[3..];
            const dash = std.mem.indexOfScalar(u8, range, '-');
            const from: u8 = std.fmt.parseInt(u8, range[0 .. dash orelse range.len], 10) catch unreachable;
            const to: u8 = if (dash) |at| std.fmt.parseInt(u8, range[at + 1 ..], 10) catch unreachable else from;
            fields = fields ++ &[_]Field{.{
                .channel = std.mem.indexOfScalar(u8, "rgb", part[0]).?,
                .end = part[1] - '0',
                .low = @min(from, to),
                .count = @as(u8, @max(from, to)) - @min(from, to) + 1,
                .reversed = from > to,
            }};
        }
        return fields;
    }
}

const bc6h_two = [10]Mode6{
    .{ .regions = 2, .bits = 10, .delta = .{ 5, 5, 5 }, .fields = layout("g2:4 b2:4 b3:4 r0:0-9 g0:0-9 b0:0-9 r1:0-4 g3:4 g2:0-3 g1:0-4 b3:0 g3:0-3 b1:0-4 b3:1 b2:0-3 r2:0-4 b3:2 r3:0-4 b3:3") },
    .{ .regions = 2, .bits = 7, .delta = .{ 6, 6, 6 }, .fields = layout("g2:5 g3:4 g3:5 r0:0-6 b3:0 b3:1 b2:4 g0:0-6 b2:5 b3:2 g2:4 b0:0-6 b3:3 b3:5 b3:4 r1:0-5 g2:0-3 g1:0-5 g3:0-3 b1:0-5 b2:0-3 r2:0-5 r3:0-5") },
    .{ .regions = 2, .bits = 11, .delta = .{ 5, 4, 4 }, .fields = layout("r0:0-9 g0:0-9 b0:0-9 r1:0-4 r0:10 g2:0-3 g1:0-3 g0:10 b3:0 g3:0-3 b1:0-3 b0:10 b3:1 b2:0-3 r2:0-4 b3:2 r3:0-4 b3:3") },
    .{ .regions = 2, .bits = 11, .delta = .{ 4, 5, 4 }, .fields = layout("r0:0-9 g0:0-9 b0:0-9 r1:0-3 r0:10 g3:4 g2:0-3 g1:0-4 g0:10 g3:0-3 b1:0-3 b0:10 b3:1 b2:0-3 r2:0-3 b3:0 b3:2 r3:0-3 g2:4 b3:3") },
    .{ .regions = 2, .bits = 11, .delta = .{ 4, 4, 5 }, .fields = layout("r0:0-9 g0:0-9 b0:0-9 r1:0-3 r0:10 b2:4 g2:0-3 g1:0-3 g0:10 b3:0 g3:0-3 b1:0-4 b0:10 b2:0-3 r2:0-3 b3:1 b3:2 r3:0-3 b3:4 b3:3") },
    .{ .regions = 2, .bits = 9, .delta = .{ 5, 5, 5 }, .fields = layout("r0:0-8 b2:4 g0:0-8 g2:4 b0:0-8 b3:4 r1:0-4 g3:4 g2:0-3 g1:0-4 b3:0 g3:0-3 b1:0-4 b3:1 b2:0-3 r2:0-4 b3:2 r3:0-4 b3:3") },
    .{ .regions = 2, .bits = 8, .delta = .{ 6, 5, 5 }, .fields = layout("r0:0-7 g3:4 b2:4 g0:0-7 b3:2 g2:4 b0:0-7 b3:3 b3:4 r1:0-5 g2:0-3 g1:0-4 b3:0 g3:0-3 b1:0-4 b3:1 b2:0-3 r2:0-5 r3:0-5") },
    .{ .regions = 2, .bits = 8, .delta = .{ 5, 6, 5 }, .fields = layout("r0:0-7 b3:0 b2:4 g0:0-7 g2:5 g2:4 b0:0-7 g3:5 b3:4 r1:0-4 g3:4 g2:0-3 g1:0-5 g3:0-3 b1:0-4 b3:1 b2:0-3 r2:0-4 b3:2 r3:0-4 b3:3") },
    .{ .regions = 2, .bits = 8, .delta = .{ 5, 5, 6 }, .fields = layout("r0:0-7 b3:1 b2:4 g0:0-7 b2:5 g2:4 b0:0-7 b3:5 b3:4 r1:0-4 g3:4 g2:0-3 g1:0-4 b3:0 g3:0-3 b1:0-5 b2:0-3 r2:0-4 b3:2 r3:0-4 b3:3") },
    .{ .regions = 2, .bits = 6, .delta = null, .fields = layout("r0:0-5 g3:4 b3:0 b3:1 b2:4 g0:0-5 g2:5 b2:5 b3:2 g2:4 b0:0-5 g3:5 b3:3 b3:5 b3:4 r1:0-5 g2:0-3 g1:0-5 g3:0-3 b1:0-5 b2:0-3 r2:0-5 r3:0-5") },
};

const bc6h_one = [4]Mode6{
    .{ .regions = 1, .bits = 10, .delta = null, .fields = layout("r0:0-9 g0:0-9 b0:0-9 r1:0-9 g1:0-9 b1:0-9") },
    .{ .regions = 1, .bits = 11, .delta = .{ 9, 9, 9 }, .fields = layout("r0:0-9 g0:0-9 b0:0-9 r1:0-8 r0:10 g1:0-8 g0:10 b1:0-8 b0:10") },
    .{ .regions = 1, .bits = 12, .delta = .{ 8, 8, 8 }, .fields = layout("r0:0-9 g0:0-9 b0:0-9 r1:0-7 r0:11-10 g1:0-7 g0:11-10 b1:0-7 b0:11-10") },
    .{ .regions = 1, .bits = 16, .delta = .{ 4, 4, 4 }, .fields = layout("r0:0-9 g0:0-9 b0:0-9 r1:0-3 r0:15-10 g1:0-3 g0:15-10 b1:0-3 b0:15-10") },
};

/// Decodes one block of unsigned BC6H. A block with a reserved mode is black, as on a GPU.
pub fn decodeBc6h(block: *const [16]u8) HalfTexels {
    var bits: Bits = .{ .rest = std.mem.readInt(u128, block, .little) };
    const mode: Mode6 = switch (bits.take(2)) {
        0 => bc6h_two[0],
        1 => bc6h_two[1],
        2 => bc6h_two[2 + bits.take(3)],
        else => switch (bits.take(3)) {
            0...3 => |i| bc6h_one[i],
            else => return @splat(@splat(0)),
        },
    };
    var ends: [4][3]u32 = @splat(@splat(0));
    for (mode.fields) |field| {
        const raw = bits.take(field.count);
        const value = if (field.reversed) @bitReverse(raw) >> @intCast(32 - @as(u6, field.count)) else raw;
        ends[field.end][field.channel] |= value << field.low;
    }
    const shape = if (mode.regions == 2) bits.take(5) else 0;
    const count = mode.regions * 2;
    if (mode.delta) |delta| {
        const mask = (@as(u32, 1) << mode.bits) - 1;
        for (ends[1..count]) |*end| for (end, ends[0], delta) |*v, base, width| {
            // Differences are signed: extend the sign, then wrap to the size of the ends.
            const sign = @as(u32, 1) << (width - 1);
            v.* = (base +% ((v.* ^ sign) -% sign)) & mask;
        };
    }
    for (ends[0..count]) |*end| for (end) |*v| {
        v.* = unquantize(v.*, mode.bits);
    };

    const index_bits: u7 = if (mode.regions == 2) 3 else 4;
    var out: HalfTexels = undefined;
    for (&out, 0..) |*texel, i| {
        const region, const short = regionOf(mode.regions, shape, i);
        const w = weight(index_bits, bits.take(index_bits - @intFromBool(short)));
        for (texel, ends[region * 2], ends[region * 2 + 1]) |*v, a, b| v.* = @intCast(mix(a, b, w) * 31 >> 6);
    }
    return out;
}

fn unquantize(value: u32, bits: u5) u32 {
    if (bits >= 15 or value == 0) return value;
    if (value == (@as(u32, 1) << bits) - 1) return 0xffff;
    return ((value << 16) + 0x8000) >> bits;
}
