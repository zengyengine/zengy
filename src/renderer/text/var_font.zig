//! TrueType variation for the atlas baker.
//!
//! `stb_truetype` in this tree reads the default outlines only. This module reads `fvar`, `avar`,
//! and `gvar`, applies the requested axis values to `glyf` points, and returns contours the baker
//! can rasterize. A font without those tables stays on the default instance.

const std = @import("std");

pub const AxisValue = struct {
    tag: [4]u8,
    value: f32,
};

pub const Point = struct {
    x: f32,
    y: f32,
    on_curve: bool,
};

pub const Outline = struct {
    points: []Point,
    ends: []u16,
    advance: f32,

    pub fn deinit(self: *Outline, allocator: std.mem.Allocator) void {
        allocator.free(self.points);
        allocator.free(self.ends);
    }
};

const Table = struct { offset: u32, length: u32 };

fn u16be(data: []const u8, at: usize) ?u16 {
    if (at + 2 > data.len) return null;
    return std.mem.readInt(u16, data[at..][0..2], .big);
}

fn i16be(data: []const u8, at: usize) ?i16 {
    if (at + 2 > data.len) return null;
    return std.mem.readInt(i16, data[at..][0..2], .big);
}

fn u32be(data: []const u8, at: usize) ?u32 {
    if (at + 4 > data.len) return null;
    return std.mem.readInt(u32, data[at..][0..4], .big);
}

fn f2dot14(data: []const u8, at: usize) ?f32 {
    const raw = i16be(data, at) orelse return null;
    return @as(f32, @floatFromInt(raw)) / 16384.0;
}

fn fixed(data: []const u8, at: usize) ?f32 {
    const raw = u32be(data, at) orelse return null;
    return @as(f32, @floatFromInt(@as(i32, @bitCast(raw)))) / 65536.0;
}

fn findTable(data: []const u8, tag: *const [4]u8) ?Table {
    const count = u16be(data, 4) orelse return null;
    var i: u16 = 0;
    while (i < count) : (i += 1) {
        const rec = 12 + @as(usize, i) * 16;
        if (rec + 16 > data.len) return null;
        if (std.mem.eql(u8, data[rec .. rec + 4], tag)) {
            return .{ .offset = u32be(data, rec + 8) orelse return null, .length = u32be(data, rec + 12) orelse return null };
        }
    }
    return null;
}

fn tableBytes(data: []const u8, tag: *const [4]u8) ?[]const u8 {
    const table = findTable(data, tag) orelse return null;
    const start: usize = table.offset;
    const end = start + table.length;
    if (end > data.len) return null;
    return data[start..end];
}

/// True when the font has an `fvar` table.
pub fn hasVariation(data: []const u8) bool {
    return findTable(data, "fvar") != null and findTable(data, "gvar") != null and findTable(data, "glyf") != null;
}

/// Normalized coordinates in `fvar` axis order. Missing request tags keep the default.
pub fn normalizedCoords(allocator: std.mem.Allocator, data: []const u8, axes: []const AxisValue) ![]f32 {
    const fvar = tableBytes(data, "fvar") orelse return error.NoVariation;
    const axis_off = u16be(fvar, 4) orelse return error.BadFont;
    const axis_count = u16be(fvar, 8) orelse return error.BadFont;
    const axis_size = u16be(fvar, 10) orelse return error.BadFont;
    if (axis_size < 20) return error.BadFont;
    const coords = try allocator.alloc(f32, axis_count);
    errdefer allocator.free(coords);
    var i: u16 = 0;
    while (i < axis_count) : (i += 1) {
        const at = @as(usize, axis_off) + @as(usize, i) * axis_size;
        if (at + 20 > fvar.len) return error.BadFont;
        const tag = fvar[at..][0..4].*;
        const min_v = fixed(fvar, at + 4) orelse return error.BadFont;
        const def_v = fixed(fvar, at + 8) orelse return error.BadFont;
        const max_v = fixed(fvar, at + 12) orelse return error.BadFont;
        var user = def_v;
        for (axes) |axis| {
            if (std.mem.eql(u8, &axis.tag, &tag)) user = axis.value;
        }
        user = std.math.clamp(user, min_v, max_v);
        coords[i] = if (user < def_v)
            (if (def_v == min_v) 0 else (user - def_v) / (def_v - min_v))
        else if (user > def_v)
            (if (max_v == def_v) 0 else (user - def_v) / (max_v - def_v))
        else
            0;
    }
    if (tableBytes(data, "avar")) |avar| try applyAvar(avar, coords);
    return coords;
}

fn applyAvar(avar: []const u8, coords: []f32) !void {
    const axis_count = u16be(avar, 6) orelse return error.BadFont;
    if (axis_count != coords.len) return error.BadFont;
    var cursor: usize = 8;
    for (coords) |*coord| {
        const count = u16be(avar, cursor) orelse return error.BadFont;
        cursor += 2;
        var prev_from: f32 = -1;
        var prev_to: f32 = -1;
        var mapped = coord.*;
        var i: u16 = 0;
        while (i < count) : (i += 1) {
            const from = f2dot14(avar, cursor) orelse return error.BadFont;
            const to = f2dot14(avar, cursor + 2) orelse return error.BadFont;
            cursor += 4;
            if (coord.* <= from) {
                if (i == 0 or from == prev_from) mapped = to else {
                    const t = (coord.* - prev_from) / (from - prev_from);
                    mapped = prev_to + t * (to - prev_to);
                }
                break;
            }
            prev_from = from;
            prev_to = to;
            mapped = to;
        }
        coord.* = mapped;
    }
}

fn glyphRange(data: []const u8, glyph: u16) !struct { start: usize, end: usize } {
    const head = tableBytes(data, "head") orelse return error.BadFont;
    const loca = tableBytes(data, "loca") orelse return error.BadFont;
    const glyf = tableBytes(data, "glyf") orelse return error.BadFont;
    const format = i16be(head, 50) orelse return error.BadFont;
    const start: usize, const end: usize = if (format == 0) .{
        @as(usize, u16be(loca, @as(usize, glyph) * 2) orelse return error.BadFont) * 2,
        @as(usize, u16be(loca, (@as(usize, glyph) + 1) * 2) orelse return error.BadFont) * 2,
    } else .{
        u32be(loca, @as(usize, glyph) * 4) orelse return error.BadFont,
        u32be(loca, (@as(usize, glyph) + 1) * 4) orelse return error.BadFont,
    };
    if (end < start or end > glyf.len) return error.BadFont;
    return .{ .start = start, .end = end };
}

fn glyphCount(data: []const u8) !u16 {
    const maxp = tableBytes(data, "maxp") orelse return error.BadFont;
    return u16be(maxp, 4) orelse error.BadFont;
}

fn hMetrics(data: []const u8, glyph: u16) !struct { advance: u16, lsb: i16 } {
    const hhea = tableBytes(data, "hhea") orelse return error.BadFont;
    const hmtx = tableBytes(data, "hmtx") orelse return error.BadFont;
    const count = u16be(hhea, 34) orelse return error.BadFont;
    if (count == 0) return error.BadFont;
    if (glyph < count) {
        const at = @as(usize, glyph) * 4;
        return .{ .advance = u16be(hmtx, at) orelse return error.BadFont, .lsb = i16be(hmtx, at + 2) orelse return error.BadFont };
    }
    const last = @as(usize, count - 1) * 4;
    const advance = u16be(hmtx, last) orelse return error.BadFont;
    const lsb_at = @as(usize, count) * 4 + @as(usize, glyph - count) * 2;
    return .{ .advance = advance, .lsb = i16be(hmtx, lsb_at) orelse return error.BadFont };
}

const RawGlyph = struct {
    xs: std.ArrayList(f32) = .empty,
    ys: std.ArrayList(f32) = .empty,
    on: std.ArrayList(bool) = .empty,
    ends: std.ArrayList(u16) = .empty,
    compound: bool = false,

    fn deinit(self: *RawGlyph, allocator: std.mem.Allocator) void {
        self.xs.deinit(allocator);
        self.ys.deinit(allocator);
        self.on.deinit(allocator);
        self.ends.deinit(allocator);
    }
};

fn readSimple(allocator: std.mem.Allocator, glyf: []const u8, contours: i16) !RawGlyph {
    var raw = RawGlyph{};
    errdefer raw.deinit(allocator);
    const count_contours: usize = @intCast(contours);
    var cursor: usize = 10;
    var last: u16 = 0;
    var c: usize = 0;
    while (c < count_contours) : (c += 1) {
        last = u16be(glyf, cursor) orelse return error.BadFont;
        try raw.ends.append(allocator, last);
        cursor += 2;
    }
    const points: usize = @as(usize, last) + 1;
    const instr = u16be(glyf, cursor) orelse return error.BadFont;
    cursor += 2 + instr;
    var flags = try allocator.alloc(u8, points);
    defer allocator.free(flags);
    var i: usize = 0;
    while (i < points) {
        if (cursor >= glyf.len) return error.BadFont;
        const flag = glyf[cursor];
        cursor += 1;
        flags[i] = flag;
        i += 1;
        if ((flag & 8) != 0) {
            if (cursor >= glyf.len) return error.BadFont;
            var repeat = glyf[cursor];
            cursor += 1;
            while (repeat > 0 and i < points) : (repeat -= 1) {
                flags[i] = flag;
                i += 1;
            }
        }
    }
    var x: i32 = 0;
    i = 0;
    while (i < points) : (i += 1) {
        const flag = flags[i];
        if ((flag & 2) != 0) {
            if (cursor >= glyf.len) return error.BadFont;
            const dx = glyf[cursor];
            cursor += 1;
            x += if ((flag & 16) != 0) @as(i32, dx) else -@as(i32, dx);
        } else if ((flag & 16) == 0) {
            x += i16be(glyf, cursor) orelse return error.BadFont;
            cursor += 2;
        }
        try raw.xs.append(allocator, @floatFromInt(x));
        try raw.on.append(allocator, (flag & 1) != 0);
    }
    var y: i32 = 0;
    i = 0;
    while (i < points) : (i += 1) {
        const flag = flags[i];
        if ((flag & 4) != 0) {
            if (cursor >= glyf.len) return error.BadFont;
            const dy = glyf[cursor];
            cursor += 1;
            y += if ((flag & 32) != 0) @as(i32, dy) else -@as(i32, dy);
        } else if ((flag & 32) == 0) {
            y += i16be(glyf, cursor) orelse return error.BadFont;
            cursor += 2;
        }
        try raw.ys.append(allocator, @floatFromInt(y));
    }
    return raw;
}

fn readCompoundPoints(allocator: std.mem.Allocator, glyf: []const u8) !RawGlyph {
    var raw = RawGlyph{ .compound = true };
    errdefer raw.deinit(allocator);
    var cursor: usize = 10;
    while (true) {
        const flags = u16be(glyf, cursor) orelse return error.BadFont;
        cursor += 4;
        const args_words = (flags & 1) != 0;
        const xy = (flags & 2) != 0;
        var dx: f32 = 0;
        var dy: f32 = 0;
        if (args_words) {
            dx = @floatFromInt(i16be(glyf, cursor) orelse return error.BadFont);
            dy = @floatFromInt(i16be(glyf, cursor + 2) orelse return error.BadFont);
            cursor += 4;
        } else {
            if (cursor + 2 > glyf.len) return error.BadFont;
            dx = @floatFromInt(@as(i8, @bitCast(glyf[cursor])));
            dy = @floatFromInt(@as(i8, @bitCast(glyf[cursor + 1])));
            cursor += 2;
        }
        if (!xy) {
            dx = 0;
            dy = 0;
        }
        try raw.xs.append(allocator, dx);
        try raw.ys.append(allocator, dy);
        try raw.on.append(allocator, true);
        if ((flags & 8) != 0) cursor += 2 else if ((flags & 64) != 0) cursor += 4 else if ((flags & 128) != 0) cursor += 8;
        if ((flags & 32) == 0) break;
    }
    return raw;
}

fn readGlyph(allocator: std.mem.Allocator, data: []const u8, glyph: u16) !RawGlyph {
    const glyf_table = tableBytes(data, "glyf") orelse return error.BadFont;
    const range = try glyphRange(data, glyph);
    if (range.end == range.start) return .{};
    const glyf = glyf_table[range.start..range.end];
    const contours = i16be(glyf, 0) orelse return error.BadFont;
    if (contours >= 0) return readSimple(allocator, glyf, contours);
    return readCompoundPoints(allocator, glyf);
}

fn tupleScalar(coords: []const f32, peak: []const f32, start: ?[]const f32, end: ?[]const f32) f32 {
    var scalar: f32 = 1;
    for (coords, 0..) |coord, i| {
        const p = peak[i];
        if (p == 0) continue;
        if (coord == 0) return 0;
        if ((coord < 0) != (p < 0)) return 0;
        if (start) |s| {
            const e = end.?[i];
            if (coord < s[i] or coord > e) return 0;
            if (coord < p) {
                if (p != s[i]) scalar *= (coord - s[i]) / (p - s[i]);
            } else if (coord > p) {
                if (e != p) scalar *= (e - coord) / (e - p);
            }
        } else if (@abs(coord) < @abs(p)) {
            scalar *= coord / p;
        }
    }
    return scalar;
}

const PackedCursor = struct {
    data: []const u8,
    at: usize = 0,

    fn byte(self: *PackedCursor) !u8 {
        if (self.at >= self.data.len) return error.BadFont;
        const value = self.data[self.at];
        self.at += 1;
        return value;
    }
};

fn readPointNumbers(allocator: std.mem.Allocator, cursor: *PackedCursor, point_count: usize) ![]u16 {
    const first = try cursor.byte();
    var count: usize = first & 0x7f;
    if ((first & 0x80) != 0) count = (count << 8) | try cursor.byte();
    if (count == 0) {
        const all = try allocator.alloc(u16, point_count);
        for (all, 0..) |*slot, i| slot.* = @intCast(i);
        return all;
    }
    var points = try allocator.alloc(u16, count);
    errdefer allocator.free(points);
    var filled: usize = 0;
    var current: u16 = 0;
    while (filled < count) {
        const control = try cursor.byte();
        const words = (control & 0x80) != 0;
        const run = @as(usize, control & 0x7f) + 1;
        var r: usize = 0;
        while (r < run and filled < count) : (r += 1) {
            const delta: u16 = if (words) blk: {
                const hi = try cursor.byte();
                const lo = try cursor.byte();
                break :blk (@as(u16, hi) << 8) | lo;
            } else try cursor.byte();
            current +%= delta;
            points[filled] = current;
            filled += 1;
        }
    }
    return points;
}

fn readDeltas(allocator: std.mem.Allocator, cursor: *PackedCursor, count: usize) ![]f32 {
    const deltas = try allocator.alloc(f32, count);
    errdefer allocator.free(deltas);
    var filled: usize = 0;
    while (filled < count) {
        const control = try cursor.byte();
        const run = @as(usize, control & 0x3f) + 1;
        var r: usize = 0;
        while (r < run and filled < count) : (r += 1) {
            if ((control & 0x80) != 0) {
                deltas[filled] = 0;
            } else if ((control & 0x40) != 0) {
                const hi = try cursor.byte();
                const lo = try cursor.byte();
                deltas[filled] = @floatFromInt(@as(i16, @bitCast((@as(u16, hi) << 8) | lo)));
            } else {
                deltas[filled] = @floatFromInt(@as(i8, @bitCast(try cursor.byte())));
            }
            filled += 1;
        }
    }
    return deltas;
}

fn interpolateUntouched(orig: []const f32, deltas: []f32, touched: []const bool, start: usize, last: usize) void {
    const count = last - start + 1;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const idx = start + i;
        if (touched[idx]) continue;
        var prev: ?usize = null;
        var next: ?usize = null;
        var step: usize = 1;
        while (step <= count) : (step += 1) {
            const p = start + (i + count - (step % count)) % count;
            if (touched[p]) {
                prev = p;
                break;
            }
        }
        step = 1;
        while (step <= count) : (step += 1) {
            const n = start + (i + step) % count;
            if (touched[n]) {
                next = n;
                break;
            }
        }
        const a = prev orelse continue;
        const b = next orelse continue;
        if (a == b or orig[a] == orig[b]) {
            deltas[idx] = deltas[a];
            continue;
        }
        const t = (orig[idx] - orig[a]) / (orig[b] - orig[a]);
        deltas[idx] = deltas[a] + t * (deltas[b] - deltas[a]);
    }
}

fn applyGvar(allocator: std.mem.Allocator, data: []const u8, glyph: u16, coords: []const f32, raw: *RawGlyph, advance: *f32, lsb: i16) !void {
    const gvar = tableBytes(data, "gvar") orelse return;
    const axis_count = u16be(gvar, 4) orelse return error.BadFont;
    if (axis_count != coords.len) return error.BadFont;
    const shared_count = u16be(gvar, 6) orelse return error.BadFont;
    const shared_off = u32be(gvar, 8) orelse return error.BadFont;
    const glyphs = u16be(gvar, 12) orelse return error.BadFont;
    const flags = u16be(gvar, 14) orelse return error.BadFont;
    const data_off = u32be(gvar, 16) orelse return error.BadFont;
    if (glyph >= glyphs) return;
    const long_offsets = (flags & 1) != 0;
    const stride: usize = if (long_offsets) 4 else 2;
    const offset_at = 20 + @as(usize, glyph) * stride;
    const next_at = offset_at + stride;
    const rel: usize = if (long_offsets) u32be(gvar, offset_at) orelse return error.BadFont else @as(usize, u16be(gvar, offset_at) orelse return error.BadFont) * 2;
    const rel_next: usize = if (long_offsets) u32be(gvar, next_at) orelse return error.BadFont else @as(usize, u16be(gvar, next_at) orelse return error.BadFont) * 2;
    if (rel == rel_next) return;
    const block = gvar[data_off + rel .. data_off + rel_next];
    const tuple_count_raw = u16be(block, 0) orelse return error.BadFont;
    const tuple_count = tuple_count_raw & 0x0fff;
    const shared_points = (tuple_count_raw & 0x8000) != 0;
    const data_cursor = u16be(block, 2) orelse return error.BadFont;
    var cursor: usize = 4;
    var shared: ?[]u16 = null;
    defer if (shared) |pts| allocator.free(pts);

    const point_count = raw.xs.items.len + 4;
    const dx = try allocator.alloc(f32, point_count);
    defer allocator.free(dx);
    const dy = try allocator.alloc(f32, point_count);
    defer allocator.free(dy);
    @memset(dx, 0);
    @memset(dy, 0);

    // Phantom points sit after the outline. Their deltas change the advance.
    var min_x: f32 = 0;
    if (raw.xs.items.len > 0) {
        min_x = raw.xs.items[0];
        for (raw.xs.items) |x| min_x = @min(min_x, x);
    }
    const phantom_left = min_x - @as(f32, @floatFromInt(lsb));
    var px = try allocator.alloc(f32, point_count);
    defer allocator.free(px);
    var py = try allocator.alloc(f32, point_count);
    defer allocator.free(py);
    for (raw.xs.items, 0..) |x, i| {
        px[i] = x;
        py[i] = raw.ys.items[i];
    }
    px[raw.xs.items.len + 0] = phantom_left;
    py[raw.xs.items.len + 0] = 0;
    px[raw.xs.items.len + 1] = phantom_left + advance.*;
    py[raw.xs.items.len + 1] = 0;
    px[raw.xs.items.len + 2] = 0;
    py[raw.xs.items.len + 2] = 0;
    px[raw.xs.items.len + 3] = 0;
    py[raw.xs.items.len + 3] = 0;
    const orig_x = try allocator.dupe(f32, px);
    defer allocator.free(orig_x);
    const orig_y = try allocator.dupe(f32, py);
    defer allocator.free(orig_y);

    var serialized_at: usize = data_cursor;
    if (shared_points) {
        var shared_cursor = PackedCursor{ .data = block, .at = serialized_at };
        shared = try readPointNumbers(allocator, &shared_cursor, point_count);
        serialized_at = shared_cursor.at;
    }

    var tuple_i: u16 = 0;
    while (tuple_i < tuple_count) : (tuple_i += 1) {
        const data_size = u16be(block, cursor) orelse return error.BadFont;
        const tuple_index = u16be(block, cursor + 2) orelse return error.BadFont;
        cursor += 4;
        var peak_buf = try allocator.alloc(f32, axis_count);
        defer allocator.free(peak_buf);
        if ((tuple_index & 0x8000) != 0) {
            var a: u16 = 0;
            while (a < axis_count) : (a += 1) {
                peak_buf[a] = f2dot14(block, cursor) orelse return error.BadFont;
                cursor += 2;
            }
        } else {
            const shared_index = tuple_index & 0x0fff;
            if (shared_index >= shared_count) return error.BadFont;
            var a: u16 = 0;
            while (a < axis_count) : (a += 1) {
                peak_buf[a] = f2dot14(gvar, shared_off + (@as(usize, shared_index) * axis_count + a) * 2) orelse return error.BadFont;
            }
        }
        var start_buf: ?[]f32 = null;
        var end_buf: ?[]f32 = null;
        defer if (start_buf) |s| allocator.free(s);
        defer if (end_buf) |e| allocator.free(e);
        if ((tuple_index & 0x4000) != 0) {
            start_buf = try allocator.alloc(f32, axis_count);
            end_buf = try allocator.alloc(f32, axis_count);
            var a: u16 = 0;
            while (a < axis_count) : (a += 1) {
                start_buf.?[a] = f2dot14(block, cursor) orelse return error.BadFont;
                cursor += 2;
            }
            a = 0;
            while (a < axis_count) : (a += 1) {
                end_buf.?[a] = f2dot14(block, cursor) orelse return error.BadFont;
                cursor += 2;
            }
        }
        const scalar = tupleScalar(coords, peak_buf, start_buf, end_buf);
        if (serialized_at + data_size > block.len) return error.BadFont;
        const tuple_data = block[serialized_at .. serialized_at + data_size];
        serialized_at += data_size;
        if (scalar == 0) continue;
        var packed_cursor = PackedCursor{ .data = tuple_data };
        var points: []u16 = undefined;
        var owned_points = false;
        if ((tuple_index & 0x2000) != 0 or shared == null) {
            points = try readPointNumbers(allocator, &packed_cursor, point_count);
            owned_points = true;
        } else points = shared.?;
        defer if (owned_points) allocator.free(points);
        const deltas_x = try readDeltas(allocator, &packed_cursor, points.len);
        defer allocator.free(deltas_x);
        const deltas_y = try readDeltas(allocator, &packed_cursor, points.len);
        defer allocator.free(deltas_y);
        const tuple_dx = try allocator.alloc(f32, point_count);
        defer allocator.free(tuple_dx);
        const tuple_dy = try allocator.alloc(f32, point_count);
        defer allocator.free(tuple_dy);
        @memset(tuple_dx, 0);
        @memset(tuple_dy, 0);
        const touched = try allocator.alloc(bool, point_count);
        defer allocator.free(touched);
        @memset(touched, points.len == point_count);
        for (points, 0..) |point, i| {
            if (point >= point_count) continue;
            touched[point] = true;
            tuple_dx[point] = deltas_x[i] * scalar;
            tuple_dy[point] = deltas_y[i] * scalar;
        }
        if (points.len != point_count and !raw.compound) {
            var start: usize = 0;
            for (raw.ends.items) |end| {
                interpolateUntouched(orig_x, tuple_dx, touched, start, end);
                interpolateUntouched(orig_y, tuple_dy, touched, start, end);
                start = @as(usize, end) + 1;
            }
        }
        for (dx, tuple_dx) |*sum, delta| sum.* += delta;
        for (dy, tuple_dy) |*sum, delta| sum.* += delta;
    }
    for (raw.xs.items, 0..) |*x, i| x.* += dx[i];
    for (raw.ys.items, 0..) |*y, i| y.* += dy[i];
    const left = phantom_left + dx[raw.xs.items.len];
    const right = phantom_left + advance.* + dx[raw.xs.items.len + 1];
    advance.* = right - left;
}

fn appendTransformed(allocator: std.mem.Allocator, dst_pts: *std.ArrayList(Point), dst_ends: *std.ArrayList(u16), src: Outline, xx: f32, xy: f32, yx: f32, yy: f32, dx: f32, dy: f32) !void {
    const base: u16 = @intCast(dst_pts.items.len);
    for (src.points) |p| {
        try dst_pts.append(allocator, .{
            .x = p.x * xx + p.y * yx + dx,
            .y = p.x * xy + p.y * yy + dy,
            .on_curve = p.on_curve,
        });
    }
    for (src.ends) |end| try dst_ends.append(allocator, base + end);
}

/// Varied outline for `glyph`. Caller frees the result.
/// Compound components whose arguments are point indices are matched after the child outline is
/// varied, scaled, and rotated. The component is then translated so the child point lands on the
/// already placed parent point. XY-offset components keep the varied offset.
pub fn outlineForGlyph(allocator: std.mem.Allocator, data: []const u8, glyph: u16, coords: []const f32) !Outline {
    var raw = try readGlyph(allocator, data, glyph);
    defer raw.deinit(allocator);
    const metrics = try hMetrics(data, glyph);
    var advance: f32 = @floatFromInt(metrics.advance);
    try applyGvar(allocator, data, glyph, coords, &raw, &advance, metrics.lsb);
    if (!raw.compound) {
        const points = try allocator.alloc(Point, raw.xs.items.len);
        errdefer allocator.free(points);
        for (points, 0..) |*p, i| p.* = .{ .x = raw.xs.items[i], .y = raw.ys.items[i], .on_curve = raw.on.items[i] };
        return .{ .points = points, .ends = try raw.ends.toOwnedSlice(allocator), .advance = advance };
    }

    const glyf_table = tableBytes(data, "glyf") orelse return error.BadFont;
    const range = try glyphRange(data, glyph);
    const glyf = glyf_table[range.start..range.end];
    var pts: std.ArrayList(Point) = .empty;
    errdefer pts.deinit(allocator);
    var ends: std.ArrayList(u16) = .empty;
    errdefer ends.deinit(allocator);
    var cursor: usize = 10;
    var component: usize = 0;
    while (true) {
        const flags = u16be(glyf, cursor) orelse return error.BadFont;
        const index = u16be(glyf, cursor + 2) orelse return error.BadFont;
        cursor += 4;
        const args_words = (flags & 1) != 0;
        const args_xy = (flags & 2) != 0;
        var arg1: u16 = 0;
        var arg2: u16 = 0;
        if (args_words) {
            arg1 = u16be(glyf, cursor) orelse return error.BadFont;
            arg2 = u16be(glyf, cursor + 2) orelse return error.BadFont;
            cursor += 4;
        } else {
            if (cursor + 2 > glyf.len) return error.BadFont;
            arg1 = glyf[cursor];
            arg2 = glyf[cursor + 1];
            cursor += 2;
        }
        var xx: f32 = 1;
        var xy: f32 = 0;
        var yx: f32 = 0;
        var yy: f32 = 1;
        if ((flags & 8) != 0) {
            xx = f2dot14(glyf, cursor) orelse return error.BadFont;
            yy = xx;
            cursor += 2;
        } else if ((flags & 64) != 0) {
            xx = f2dot14(glyf, cursor) orelse return error.BadFont;
            yy = f2dot14(glyf, cursor + 2) orelse return error.BadFont;
            cursor += 4;
        } else if ((flags & 128) != 0) {
            xx = f2dot14(glyf, cursor) orelse return error.BadFont;
            xy = f2dot14(glyf, cursor + 2) orelse return error.BadFont;
            yx = f2dot14(glyf, cursor + 4) orelse return error.BadFont;
            yy = f2dot14(glyf, cursor + 6) orelse return error.BadFont;
            cursor += 8;
        }
        var child = try outlineForGlyph(allocator, data, index, coords);
        defer child.deinit(allocator);
        var dx: f32 = 0;
        var dy: f32 = 0;
        if (args_xy) {
            dx = if (component < raw.xs.items.len) raw.xs.items[component] else 0;
            dy = if (component < raw.ys.items.len) raw.ys.items[component] else 0;
        } else {
            // Point matching uses the original indices. The child point is transformed first,
            // then the component is translated so that point lands on the parent point.
            if (arg1 >= pts.items.len or arg2 >= child.points.len) return error.BadFont;
            const parent = pts.items[arg1];
            const child_pt = child.points[arg2];
            const placed_x = child_pt.x * xx + child_pt.y * yx;
            const placed_y = child_pt.x * xy + child_pt.y * yy;
            dx = parent.x - placed_x;
            dy = parent.y - placed_y;
        }
        try appendTransformed(allocator, &pts, &ends, child, xx, xy, yx, yy, dx, dy);
        component += 1;
        if ((flags & 32) == 0) break;
    }
    return .{ .points = try pts.toOwnedSlice(allocator), .ends = try ends.toOwnedSlice(allocator), .advance = advance };
}

/// Glyph index for a Unicode code point, using the font cmap through a small format-4 reader.
pub fn glyphIndex(data: []const u8, codepoint: u21) !u16 {
    const cmap = tableBytes(data, "cmap") orelse return error.BadFont;
    const tables = u16be(cmap, 2) orelse return error.BadFont;
    var chosen: ?usize = null;
    var i: u16 = 0;
    while (i < tables) : (i += 1) {
        const rec = 4 + @as(usize, i) * 8;
        const platform = u16be(cmap, rec) orelse return error.BadFont;
        const encoding = u16be(cmap, rec + 2) orelse return error.BadFont;
        const offset = u32be(cmap, rec + 4) orelse return error.BadFont;
        if ((platform == 3 and (encoding == 1 or encoding == 10)) or platform == 0) chosen = offset;
    }
    const map = chosen orelse return 0;
    const format = u16be(cmap, map) orelse return error.BadFont;
    if (format != 4 or codepoint > 0xffff) return 0;
    const seg_count = (u16be(cmap, map + 6) orelse return error.BadFont) / 2;
    const end_at = map + 14;
    const start_at = end_at + @as(usize, seg_count) * 2 + 2;
    const delta_at = start_at + @as(usize, seg_count) * 2;
    const range_at = delta_at + @as(usize, seg_count) * 2;
    var seg: u16 = 0;
    while (seg < seg_count) : (seg += 1) {
        const end = u16be(cmap, end_at + @as(usize, seg) * 2) orelse return error.BadFont;
        if (codepoint > end) continue;
        const start = u16be(cmap, start_at + @as(usize, seg) * 2) orelse return error.BadFont;
        if (codepoint < start) return 0;
        const delta = i16be(cmap, delta_at + @as(usize, seg) * 2) orelse return error.BadFont;
        const range = u16be(cmap, range_at + @as(usize, seg) * 2) orelse return error.BadFont;
        if (range == 0) return @intCast(@mod(@as(i32, @intCast(codepoint)) + delta, 65536));
        const glyph_at = range_at + @as(usize, seg) * 2 + range + @as(usize, codepoint - start) * 2;
        const glyph = u16be(cmap, glyph_at) orelse return error.BadFont;
        if (glyph == 0) return 0;
        return @intCast(@mod(@as(i32, glyph) + delta, 65536));
    }
    return 0;
}

pub fn unitsPerEm(data: []const u8) !f32 {
    const head = tableBytes(data, "head") orelse return error.BadFont;
    return @floatFromInt(u16be(head, 18) orelse return error.BadFont);
}

pub fn ascender(data: []const u8) !i16 {
    const hhea = tableBytes(data, "hhea") orelse return error.BadFont;
    return i16be(hhea, 4) orelse error.BadFont;
}

pub fn descender(data: []const u8) !i16 {
    const hhea = tableBytes(data, "hhea") orelse return error.BadFont;
    return i16be(hhea, 6) orelse error.BadFont;
}

fn testU16(list: *std.ArrayList(u8), value: u16) !void {
    try list.append(std.testing.allocator, @intCast(value >> 8));
    try list.append(std.testing.allocator, @intCast(value & 0xff));
}

fn testI16(list: *std.ArrayList(u8), value: i16) !void {
    try testU16(list, @bitCast(value));
}

fn testU32(list: *std.ArrayList(u8), value: u32) !void {
    try list.append(std.testing.allocator, @intCast(value >> 24));
    try list.append(std.testing.allocator, @intCast((value >> 16) & 0xff));
    try list.append(std.testing.allocator, @intCast((value >> 8) & 0xff));
    try list.append(std.testing.allocator, @intCast(value & 0xff));
}

fn testPad(list: *std.ArrayList(u8)) !void {
    while (list.items.len % 4 != 0) try list.append(std.testing.allocator, 0);
}

fn pointMatchedFont() ![]u8 {
    const gpa = std.testing.allocator;
    var square: std.ArrayList(u8) = .empty;
    defer square.deinit(gpa);
    try testI16(&square, 1);
    try testI16(&square, 100);
    try testI16(&square, 0);
    try testI16(&square, 500);
    try testI16(&square, 400);
    try testU16(&square, 3);
    try testU16(&square, 0);
    try square.appendSlice(gpa, &.{ 1, 1, 1, 1 });
    try testI16(&square, 100);
    try testI16(&square, 400);
    try testI16(&square, 0);
    try testI16(&square, -400);
    try testI16(&square, 0);
    try testI16(&square, 0);
    try testI16(&square, 400);
    try testI16(&square, 0);
    try testPad(&square);

    var compound: std.ArrayList(u8) = .empty;
    defer compound.deinit(gpa);
    try testI16(&compound, -1);
    try testI16(&compound, 0);
    try testI16(&compound, 0);
    try testI16(&compound, 0);
    try testI16(&compound, 0);
    // First component: glyph 1 at XY offset 0,0.
    try testU16(&compound, 0x0023);
    try testU16(&compound, 1);
    try testI16(&compound, 0);
    try testI16(&compound, 0);
    // Second component: point match parent point 2 to child point 0, then rotate 90 degrees.
    try testU16(&compound, 0x0080);
    try testU16(&compound, 1);
    try compound.appendSlice(gpa, &.{ 2, 0 });
    try testI16(&compound, 0);
    try testI16(&compound, 0x4000);
    try testI16(&compound, @bitCast(@as(u16, 0xC000)));
    try testI16(&compound, 0);
    try testPad(&compound);

    var glyf: std.ArrayList(u8) = .empty;
    defer glyf.deinit(gpa);
    try glyf.appendSlice(gpa, square.items);
    const compound_at = glyf.items.len;
    try glyf.appendSlice(gpa, compound.items);

    var loca: std.ArrayList(u8) = .empty;
    defer loca.deinit(gpa);
    try testU16(&loca, 0);
    try testU16(&loca, 0);
    try testU16(&loca, @intCast(square.items.len / 2));
    try testU16(&loca, @intCast((compound_at + compound.items.len) / 2));

    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(gpa);
    try head.appendNTimes(gpa, 0, 18);
    try testU16(&head, 1000);
    try head.appendNTimes(gpa, 0, 30);
    try testI16(&head, 0);
    try head.appendNTimes(gpa, 0, 2);

    var hhea: std.ArrayList(u8) = .empty;
    defer hhea.deinit(gpa);
    try hhea.appendNTimes(gpa, 0, 4);
    try testI16(&hhea, 800);
    try testI16(&hhea, -200);
    try hhea.appendNTimes(gpa, 0, 26);
    try testU16(&hhea, 3);

    var hmtx: std.ArrayList(u8) = .empty;
    defer hmtx.deinit(gpa);
    try testU16(&hmtx, 500);
    try testI16(&hmtx, 0);
    try testU16(&hmtx, 700);
    try testI16(&hmtx, 100);
    try testU16(&hmtx, 900);
    try testI16(&hmtx, 0);

    var maxp: std.ArrayList(u8) = .empty;
    defer maxp.deinit(gpa);
    try testU32(&maxp, 0x00010000);
    try testU16(&maxp, 3);
    try maxp.appendNTimes(gpa, 0, 26);

    var cmap: std.ArrayList(u8) = .empty;
    defer cmap.deinit(gpa);
    try testU16(&cmap, 0);
    try testU16(&cmap, 1);
    try testU16(&cmap, 3);
    try testU16(&cmap, 1);
    try testU32(&cmap, 12);
    try testU16(&cmap, 4);
    try testU16(&cmap, 32);
    try testU16(&cmap, 0);
    try testU16(&cmap, 4);
    try testU16(&cmap, 4);
    try testU16(&cmap, 1);
    try testU16(&cmap, 0);
    try testU16(&cmap, 'A');
    try testU16(&cmap, 0xffff);
    try testU16(&cmap, 0);
    try testU16(&cmap, 'A');
    try testU16(&cmap, 0xffff);
    try testI16(&cmap, 1 - 'A');
    try testI16(&cmap, 1);
    try testU16(&cmap, 0);
    try testU16(&cmap, 0);

    var fvar: std.ArrayList(u8) = .empty;
    defer fvar.deinit(gpa);
    try testU16(&fvar, 1);
    try testU16(&fvar, 0);
    try testU16(&fvar, 16);
    try testU16(&fvar, 2);
    try testU16(&fvar, 1);
    try testU16(&fvar, 20);
    try testU16(&fvar, 0);
    try testU16(&fvar, 0);
    try fvar.appendSlice(gpa, "wght");
    try testU32(&fvar, 100 << 16);
    try testU32(&fvar, 400 << 16);
    try testU32(&fvar, 900 << 16);
    try testU16(&fvar, 0);
    try testU16(&fvar, 256);

    var tuple: std.ArrayList(u8) = .empty;
    defer tuple.deinit(gpa);
    try tuple.append(gpa, 0);
    try tuple.append(gpa, 0x47);
    for ([_]i16{ 0, 200, 200, 0, 0, 200, 0, 0 }) |delta| try testI16(&tuple, delta);
    try tuple.append(gpa, 0x47);
    for ([_]i16{ 0, 0, 200, 200, 0, 0, 0, 0 }) |delta| try testI16(&tuple, delta);
    if (tuple.items.len % 2 != 0) try tuple.append(gpa, 0);

    var gvar: std.ArrayList(u8) = .empty;
    defer gvar.deinit(gpa);
    try testU16(&gvar, 1);
    try testU16(&gvar, 0);
    try testU16(&gvar, 1);
    try testU16(&gvar, 0);
    try testU32(&gvar, 0);
    try testU16(&gvar, 3);
    try testU16(&gvar, 0);
    try testU32(&gvar, 28);
    try testU16(&gvar, 0);
    try testU16(&gvar, 0);
    const glyph_len: u16 = 10 + @as(u16, @intCast(tuple.items.len));
    try testU16(&gvar, glyph_len / 2);
    try testU16(&gvar, glyph_len / 2);
    try testU16(&gvar, 1);
    try testU16(&gvar, 10);
    try testU16(&gvar, @intCast(tuple.items.len));
    try testU16(&gvar, 0xA000);
    try testI16(&gvar, 0x4000);
    try gvar.appendSlice(gpa, tuple.items);
    try testPad(&gvar);

    const tables = [_]struct { tag: *const [4]u8, bytes: []const u8 }{
        .{ .tag = "cmap", .bytes = cmap.items },
        .{ .tag = "glyf", .bytes = glyf.items },
        .{ .tag = "head", .bytes = head.items },
        .{ .tag = "hhea", .bytes = hhea.items },
        .{ .tag = "hmtx", .bytes = hmtx.items },
        .{ .tag = "loca", .bytes = loca.items },
        .{ .tag = "maxp", .bytes = maxp.items },
        .{ .tag = "fvar", .bytes = fvar.items },
        .{ .tag = "gvar", .bytes = gvar.items },
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try testU32(&out, 0x00010000);
    try testU16(&out, tables.len);
    try testU16(&out, 128);
    try testU16(&out, 3);
    try testU16(&out, 16);
    var offset: u32 = 12 + tables.len * 16;
    for (tables) |table| {
        try out.appendSlice(gpa, table.tag);
        try testU32(&out, 0);
        try testU32(&out, offset);
        try testU32(&out, @intCast(table.bytes.len));
        offset += @intCast((table.bytes.len + 3) & ~@as(usize, 3));
    }
    for (tables) |table| {
        try out.appendSlice(gpa, table.bytes);
        try testPad(&out);
    }
    return out.toOwnedSlice(gpa);
}

test "compound point matching follows varied child points after rotation" {
    const font = try pointMatchedFont();
    defer std.testing.allocator.free(font);
    const coords = [_]f32{1};
    var outline = try outlineForGlyph(std.testing.allocator, font, 2, &coords);
    defer outline.deinit(std.testing.allocator);
    try std.testing.expect(outline.points.len >= 8);
    // Weight 900 moves parent point 2 to (700, 600). The rotated child point 0 must land there.
    try std.testing.expectApproxEqAbs(@as(f32, 700), outline.points[2].x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 600), outline.points[2].y, 0.01);
    try std.testing.expectApproxEqAbs(outline.points[2].x, outline.points[4].x, 0.01);
    try std.testing.expectApproxEqAbs(outline.points[2].y, outline.points[4].y, 0.01);
}
